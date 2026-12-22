//! Production process ownership for the app-server stdio transport.
//!
//! [`ChildTransport`] is the real `LineTransport` implementation the
//! Swift shell reaches through the `ais-codex-transport` helper
//! binary. It exists to satisfy the transport contract documented on
//! `LineTransport`:
//!
//! - **Bounded lines before allocation**: the reader thread assembles
//!   each line chunk-by-chunk and stops accumulating past
//!   [`MAX_LINE_BYTES`]; an overlong line is delivered downstream as a
//!   synthetic over-cap line so the strict parser rejects it as
//!   `TooLong` instead of the reader buffering unboundedly.
//! - **Real deadline**: every receive waits at most until one overall
//!   deadline (`recv_timeout`); expiry surfaces as EOF (`Closed` in
//!   the session, which then poisons itself).
//! - **Child cleanup**: the child is held in a guard whose `Drop`
//!   kills and reaps it, on success, error, and panic paths alike.
//! - **No environment-based API billing fallback**: the child is
//!   spawned with `env_clear()` plus a minimal `PATH` only. No API
//!   keys or provider endpoints are inherited, so a missing local
//!   sign-in can never silently become metered API usage.
//!
//! Production routing stays OFF: nothing in the shipped app calls
//! this yet. It is exercised offline against fake app-server
//! executables in tests (and by one Swift bridge test).

use crate::transport::{
    DeviceCodeLoginStart, LineTransport, MAX_LINE_BYTES, Session, SessionError,
};
use std::io::{BufReader, Read, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

/// Frames per in-flight queue between reader thread and session.
/// The queue is BOUNDED (backpressure): a child flooding lines
/// faster than the session consumes cannot grow memory; the reader
/// thread blocks instead, and the overall deadline still applies.
const MAX_QUEUED_FRAMES: usize = 64;

/// Strict cumulative outbound bound for this one-shot protocol:
/// total bytes ever written to the child across the whole session.
/// 8 KiB is far below OS pipe capacity (16 KiB+), so writes can
/// never block on a wedged peer — the bound is enforced BEFORE any
/// bytes of an over-budget line are written (no partial lines).
/// One-shot usage (initialize + initialized + one read) needs
/// ~200 bytes; even 100 model/list pages fit comfortably.
const MAX_OUTBOUND_BYTES: usize = 8192;

/// Failures from owning a child process. Session variants are already
/// redacted (see `transport::SessionError`); spawn failures carry only
/// the OS error, never environment or payload contents.
#[derive(Debug)]
pub enum ProcessError {
    Spawn(std::io::Error),
    Session(SessionError),
    /// `account/read` did not prove a ChatGPT subscription; no
    /// rate-limit result was read or returned.
    AuthRejected(crate::codex::AuthRejection),
    /// Identity verified, but billing is usage-based: not included
    /// allowance, so no catalog (or usage) discovery for eligibility
    /// may proceed from this account.
    UsageBasedBilling,
    /// A `model/list` page did not match the catalog schema. Fixed
    /// message only — the payload is never echoed (may be private).
    InvalidPayload(&'static str),
    /// The typed allowance read failed after (or during) identity
    /// binding. Variants are fixed/redacted only — no scope or
    /// payload content is echoed.
    Allowance(crate::codex::CodexAllowanceFetchError),
    /// The receipt clock could not produce a timestamp; no
    /// observation was stamped or returned.
    ClockUnavailable,
    /// The account-pin observation failed; fixed/redacted only.
    Pin(crate::account_pin::PinError),
    /// The explicitly selected Codex profile is not an absolute UTF-8
    /// path; never fall back to the host `~/.codex`.
    InvalidCodexHome,
}

impl std::fmt::Display for ProcessError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Spawn(error) => write!(f, "failed to launch app-server process: {error}"),
            Self::Session(error) => write!(f, "{error}"),
            Self::AuthRejected(rejection) => {
                write!(f, "ChatGPT subscription not proven: {rejection}")
            }
            Self::UsageBasedBilling => {
                write!(
                    f,
                    "ChatGPT subscription not proven: usage-based billing is not included allowance"
                )
            }
            Self::InvalidPayload(what) => write!(f, "invalid catalog payload: {what}"),
            Self::ClockUnavailable => write!(f, "clock unavailable"),
            Self::Pin(error) => write!(f, "{error}"),
            Self::InvalidCodexHome => write!(f, "invalid isolated Codex profile"),
            Self::Allowance(error) => match error {
                crate::codex::CodexAllowanceFetchError::EmptyScope => {
                    write!(f, "empty selected account scope")
                }
                crate::codex::CodexAllowanceFetchError::Malformed => {
                    write!(f, "invalid allowance payload")
                }
                crate::codex::CodexAllowanceFetchError::AccountMismatch => {
                    write!(f, "allowance account does not match the selected account")
                }
                crate::codex::CodexAllowanceFetchError::Transport(session) => {
                    write!(f, "{session}")
                }
            },
        }
    }
}

impl std::error::Error for ProcessError {}

impl From<SessionError> for ProcessError {
    fn from(error: SessionError) -> Self {
        Self::Session(error)
    }
}

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        // Bounded reap: a killed child exits promptly; never wait
        // forever in teardown. SIGKILL cannot be caught, so the
        // deadline is defensive only.
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            match self.0.try_wait() {
                Ok(Some(_)) | Err(_) => return,
                Ok(None) => thread::sleep(Duration::from_millis(10)),
            }
        }
    }
}

pub struct ChildTransport {
    stdin: ChildStdin,
    lines: Receiver<Frame>,
    deadline: Instant,
    broken: bool,
    outbound_bytes: usize,
    cancellation: Option<Arc<AtomicBool>>,
    _child: ChildGuard,
}

/// Cumulative-outbound accounting: a line (plus its newline) may be
/// written only if it fits ENTIRELY within the remaining budget.
fn outbound_fits(used: usize, line_len: usize) -> bool {
    used.saturating_add(line_len).saturating_add(1) <= MAX_OUTBOUND_BYTES
}

impl LineTransport for ChildTransport {
    fn send_line(&mut self, line: &str) {
        if self.broken {
            return;
        }
        // Writes obey the same overall deadline as reads: never
        // start a write at/past it (a wedged peer on the other end
        // of a full pipe must not extend the session unboundedly).
        if Instant::now() >= self.deadline {
            self.broken = true;
            return;
        }
        // Cumulative bound, checked before writing anything: an
        // over-budget line writes zero bytes (never a partial
        // line), keeping total outbound strictly below pipe
        // capacity so write_all cannot block on a wedged peer.
        if !outbound_fits(self.outbound_bytes, line.len()) {
            self.broken = true;
            return;
        }
        self.outbound_bytes += line.len() + 1;
        if self.stdin.write_all(line.as_bytes()).is_err()
            || self.stdin.write_all(b"\n").is_err()
            || self.stdin.flush().is_err()
        {
            self.broken = true;
        }
    }

    fn recv_line(&mut self) -> Option<String> {
        if self.broken {
            return None;
        }
        loop {
            if self
                .cancellation
                .as_ref()
                .is_some_and(|flag| flag.load(Ordering::SeqCst))
            {
                return None;
            }
            let remaining = self.deadline.checked_duration_since(Instant::now())?;
            let wait = if self.cancellation.is_some() {
                remaining.min(Duration::from_millis(50))
            } else {
                remaining
            };
            match self.lines.recv_timeout(wait) {
                Ok(frame) => return Some(frame.into_line()),
                Err(RecvTimeoutError::Timeout) if self.cancellation.is_some() => continue,
                Err(RecvTimeoutError::Timeout) | Err(RecvTimeoutError::Disconnected) => {
                    return None;
                }
            }
        }
    }
}

/// One framed unit from the reader thread. Failure frames are
/// terminal: the reader stops after sending one, and the session
/// poisons on the resulting strict-parse error.
#[derive(Clone, Debug, Eq, PartialEq)]
enum Frame {
    Line(String),
    /// Cap exceeded — returned IMMEDIATELY when accumulation crosses
    /// the cap, without waiting for a newline.
    TooLong,
    /// Line bytes were not valid UTF-8. Never lossily repaired.
    InvalidUtf8,
    /// EOF arrived mid-line (no terminating newline): an incomplete
    /// final frame is rejected, never accepted as a short line.
    Incomplete,
}

impl Frame {
    /// Map to the string handed to the strict envelope parser.
    /// Failure frames become lines the parser rejects on sight
    /// (`TooLong` via the pre-parse length cap; the others as
    /// malformed JSON), so no invalid content is ever trusted.
    fn into_line(self) -> String {
        match self {
            Frame::Line(line) => line,
            Frame::TooLong => "x".repeat(MAX_LINE_BYTES + 1),
            Frame::InvalidUtf8 | Frame::Incomplete => "{\"id\":".to_string(),
        }
    }
}

/// Read one frame, accumulating at most `cap` bytes. Returns `None`
/// only on clean EOF at a frame boundary. Fails IMMEDIATELY at the
/// cap (no waiting for a newline), rejects invalid UTF-8, and
/// rejects an unterminated final frame at EOF.
fn read_line_bounded(reader: &mut BufReader<impl Read>, cap: usize) -> Option<Frame> {
    use std::io::BufRead;
    let mut out: Vec<u8> = Vec::new();
    loop {
        let chunk = reader.fill_buf().ok()?;
        if chunk.is_empty() {
            // EOF: clean only at a frame boundary.
            return if out.is_empty() {
                None
            } else {
                Some(Frame::Incomplete)
            };
        }
        match chunk.iter().position(|&byte| byte == b'\n') {
            Some(pos) => {
                out.extend_from_slice(&chunk[..pos]);
                reader.consume(pos + 1);
                if out.len() > cap {
                    return Some(Frame::TooLong);
                }
                return Some(match String::from_utf8(out) {
                    Ok(text) => Frame::Line(text.trim_end_matches('\r').to_string()),
                    Err(_) => Frame::InvalidUtf8,
                });
            }
            None => {
                let len = chunk.len();
                out.extend_from_slice(chunk);
                reader.consume(len);
                if out.len() > cap {
                    // Fail immediately at the cap; do not wait for
                    // a newline (or EOF) that may never come.
                    return Some(Frame::TooLong);
                }
            }
        }
    }
}

/// Verified account plus the `account/rateLimits/read` result
/// payload as JSON (for `codex::GetAccountRateLimitsResponse`).
/// Account identity is proven BEFORE any rate-limit read; the
/// account value distinguishes subscription vs usage-based billing
/// (see `codex::VerifiedChatGptAccount`) and carries no email PII.
#[derive(Debug)]
pub struct RateLimitsFetch {
    pub account: crate::codex::VerifiedChatGptAccount,
    pub rate_limits_json: String,
}

// Test-only record of the most recently spawned child PID on this
// thread, set by `open_verified_session` immediately after a
// successful `Command::spawn`. Lets deadline/cleanup tests assert
// on the exact parent-observed PID instead of relying on the child
// writing a `.pid` file first — under load a short deadline can
// kill the child before Python starts, making the file race. This
// changes no production behavior (compiled out of release builds).
// (Plain comments, not doc comments: `thread_local!` items cannot
// carry doc comments without an unused-doc-comment warning.)
#[cfg(test)]
thread_local! {
    static LAST_SPAWNED_CHILD_PID: std::cell::Cell<Option<u32>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn reset_observed_child_pid() {
    LAST_SPAWNED_CHILD_PID.with(|pid| pid.set(None));
}

#[cfg(test)]
fn observed_child_pid() -> Option<u32> {
    LAST_SPAWNED_CHILD_PID.with(|pid| pid.get())
}

/// Spawn an app-server executable, initialize, and prove ChatGPT
/// account identity via `account/read`. Shared auth gate for the
/// rate-limits and catalog reads: rejection poisons through
/// `ProcessError` and the transport drops (child killed/reaped by
/// the guard) before any further method is sent.
fn open_verified_session(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
) -> Result<
    (
        Session<ChildTransport>,
        crate::codex::VerifiedChatGptAccount,
    ),
    ProcessError,
> {
    open_verified_session_at(executable, args, timeout, client_name, client_version, None)
}

fn open_verified_session_at(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: Option<&Path>,
) -> Result<
    (
        Session<ChildTransport>,
        crate::codex::VerifiedChatGptAccount,
    ),
    ProcessError,
> {
    let (session, account_json) = open_session_with_account_json_at(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        codex_home,
    )?;
    // Auth gate: prove ChatGPT subscription identity before any
    // usage or catalog read. Rejection poisons through
    // ProcessError and the transport drops (child killed/reaped).
    let account = crate::codex::verified_chatgpt_subscription(&account_json)
        .map_err(ProcessError::AuthRejected)?;
    Ok((session, account))
}

/// Spawn, initialize and run `account/read`, returning the raw
/// result for the caller to verify. Never reads rate limits.
fn open_session_with_account_json(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
) -> Result<(Session<ChildTransport>, String), ProcessError> {
    open_session_with_account_json_at(executable, args, timeout, client_name, client_version, None)
}

fn open_session_with_account_json_at(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: Option<&Path>,
) -> Result<(Session<ChildTransport>, String), ProcessError> {
    let mut session = open_initialized_session_at(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        codex_home,
    )?;
    let account_json = session.account_json()?;
    Ok((session, account_json))
}

/// Start a device-code login on a live app-server process. The returned
/// session owns that same child and must be retained until the matching
/// `account/login/completed` notification arrives or the caller cancels by
/// dropping it. `CODEX_HOME` is explicit and never falls back to the host
/// profile.
pub fn begin_codex_device_code_login_with_codex_home(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: &Path,
) -> Result<(Session<ChildTransport>, DeviceCodeLoginStart), ProcessError> {
    begin_codex_device_code_login_with_codex_home_and_cancel(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        codex_home,
        None,
    )
}

/// Start a persistent device-code login with an optional cooperative
/// cancellation flag. When set, the transport returns promptly and the
/// session's child guard kills and reaps the app-server before returning.
pub fn begin_codex_device_code_login_with_codex_home_and_cancel(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: &Path,
    cancellation: Option<Arc<AtomicBool>>,
) -> Result<(Session<ChildTransport>, DeviceCodeLoginStart), ProcessError> {
    if !codex_home.is_absolute() || codex_home.to_str().is_none() {
        return Err(ProcessError::InvalidCodexHome);
    }
    let mut session = open_initialized_session_at_with_cancellation(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        Some(codex_home),
        cancellation,
    )?;
    let login = session.begin_device_code_login()?;
    Ok((session, login))
}

/// Spawn and initialize an app-server process, returning the live session
/// without making an account or usage request. Shared by the interactive
/// login flow and verified read-only account flows.
fn open_initialized_session_at(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: Option<&Path>,
) -> Result<Session<ChildTransport>, ProcessError> {
    open_initialized_session_at_with_cancellation(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        codex_home,
        None,
    )
}

fn open_initialized_session_at_with_cancellation(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: Option<&Path>,
    cancellation: Option<Arc<AtomicBool>>,
) -> Result<Session<ChildTransport>, ProcessError> {
    let mut command = Command::new(executable);
    command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        // No environment-based API billing fallback: nothing is
        // inherited except a minimal PATH for executable lookup.
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin");
    if let Some(codex_home) = codex_home {
        command.env("CODEX_HOME", codex_home);
    }
    let mut child = command.spawn().map_err(ProcessError::Spawn)?;
    #[cfg(test)]
    LAST_SPAWNED_CHILD_PID.with(|pid| pid.set(Some(child.id())));
    let stdin = child.stdin.take().expect("stdin piped");
    let stdout = child.stdout.take().expect("stdout piped");

    let (sender, receiver) = std::sync::mpsc::sync_channel::<Frame>(MAX_QUEUED_FRAMES);
    thread::spawn(move || {
        let mut reader = BufReader::with_capacity(8192, stdout);
        while let Some(frame) = read_line_bounded(&mut reader, MAX_LINE_BYTES) {
            let terminal = !matches!(frame, Frame::Line(_));
            if sender.send(frame).is_err() {
                break;
            }
            if terminal {
                // Failure frames end the stream: the session will
                // poison on the parse error; reading on would only
                // queue bytes nobody may trust.
                break;
            }
        }
    });

    let transport = ChildTransport {
        stdin,
        lines: receiver,
        deadline: Instant::now() + timeout,
        broken: false,
        outbound_bytes: 0,
        cancellation,
        _child: ChildGuard(child),
    };
    let mut session = Session::new(transport, 1);
    session.initialize(client_name, client_version)?;
    Ok(session)
}

/// Spawn an app-server executable and run one verified rate-limits
/// read over it: initialize, prove ChatGPT subscription auth via
/// `account/read`, and only then `account/rateLimits/read`.
/// API-key, unknown, and contradictory auth are rejected before
/// any usage is returned (see `codex::AuthRejection`).
///
/// `args` are passed verbatim to the executable (the real binary
/// needs none; test fakes use them for mode selection). `timeout`
/// bounds the whole session: handshake plus both reads.
pub fn fetch_rate_limits_json(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
) -> Result<RateLimitsFetch, ProcessError> {
    fetch_rate_limits_json_at(executable, args, timeout, client_name, client_version, None)
}

/// Read limits through a specifically selected isolated Codex profile.
/// An invalid profile fails before launch and cannot fall back to the
/// host user's default `~/.codex` directory.
pub fn fetch_rate_limits_json_with_codex_home(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: &Path,
) -> Result<RateLimitsFetch, ProcessError> {
    if !codex_home.is_absolute() || !codex_home.is_dir() || codex_home.to_str().is_none() {
        return Err(ProcessError::InvalidCodexHome);
    }
    fetch_rate_limits_json_at(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        Some(codex_home),
    )
}

fn fetch_rate_limits_json_at(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    codex_home: Option<&Path>,
) -> Result<RateLimitsFetch, ProcessError> {
    let (mut session, account) = open_verified_session_at(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        codex_home,
    )?;
    let rate_limits_json = session.rate_limits_json()?;
    Ok(RateLimitsFetch {
        account,
        rate_limits_json,
    })
}

/// Spawn an app-server executable and run one explicit, read-only
/// typed allowance read over it: initialize, prove ChatGPT
/// subscription auth via `account/read`, require included
/// (non-usage-based) billing, and only then
/// `account/rateLimits/read`, bound to the response-reported
/// account identity (see `codex::fetch_codex_allowance_read`).
///
/// This sends NO prompt, auth-mutation, thread, or ping command —
/// the only methods ever issued are `initialize`, `initialized`,
/// `account/read`, and `account/rateLimits/read`. Auth
/// mismatch/timeout/provider unavailability fail closed through
/// `ProcessError` with no invented data. A response without a
/// usable account id yields a strictly session-only read: no
/// scope, nothing to persist, rank, wake, or ping from.
///
/// `expected_account_scope` is the caller-selected account the
/// bound snapshot must match; it is a cross-check only, never a
/// source of identity, and a blank scope fails before spawning.
/// `clock` supplies the reply-receipt timestamp: it is evaluated
/// only after the rate-limits reply arrives (never before the
/// session opens), and `None` fails the read closed with nothing
/// stamped.
///
/// Explicit helper path only: nothing calls this automatically.
pub fn fetch_codex_allowance(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    expected_account_scope: &str,
    clock: impl FnOnce() -> Option<i64>,
) -> Result<crate::codex::CodexAllowanceRead, ProcessError> {
    fetch_codex_allowance_at(
        executable,
        args,
        timeout,
        AllowanceClientIdentity {
            name: client_name,
            version: client_version,
        },
        expected_account_scope,
        clock,
        None,
        None,
    )
}

#[derive(Clone, Copy)]
pub struct AllowanceClientIdentity<'a> {
    pub name: &'a str,
    pub version: &'a str,
}

/// Read a bound allowance through the explicitly selected isolated
/// Codex profile. Invalid profile paths fail before any child is spawned.
pub fn fetch_codex_allowance_with_codex_home(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client: AllowanceClientIdentity<'_>,
    expected_account_scope: &str,
    clock: impl FnOnce() -> Option<i64>,
    codex_home: &Path,
) -> Result<crate::codex::CodexAllowanceRead, ProcessError> {
    if !codex_home.is_absolute() || !codex_home.is_dir() || codex_home.to_str().is_none() {
        return Err(ProcessError::InvalidCodexHome);
    }
    fetch_codex_allowance_at(
        executable,
        args,
        timeout,
        client,
        expected_account_scope,
        clock,
        Some(codex_home),
        None,
    )
}

pub fn fetch_codex_seat_allowance_with_codex_home(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client: AllowanceClientIdentity<'_>,
    expected_account_scope: &str,
    expected_seat_hash: &str,
    clock: impl FnOnce() -> Option<i64>,
    codex_home: &Path,
) -> Result<crate::codex::CodexAllowanceRead, ProcessError> {
    if !codex_home.is_absolute()
        || !codex_home.is_dir()
        || codex_home.to_str().is_none()
        || !crate::codex_seat::valid_hash(expected_seat_hash)
    {
        return Err(ProcessError::InvalidCodexHome);
    }
    fetch_codex_allowance_at(
        executable,
        args,
        timeout,
        client,
        expected_account_scope,
        clock,
        Some(codex_home),
        Some(expected_seat_hash),
    )
}
fn fetch_codex_allowance_at(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client: AllowanceClientIdentity<'_>,
    expected_account_scope: &str,
    clock: impl FnOnce() -> Option<i64>,
    codex_home: Option<&Path>,
    expected_seat_hash: Option<&str>,
) -> Result<crate::codex::CodexAllowanceRead, ProcessError> {
    // Fail closed before spawning on a blank selected scope.
    if expected_account_scope.trim().is_empty() {
        return Err(ProcessError::Allowance(
            crate::codex::CodexAllowanceFetchError::EmptyScope,
        ));
    }
    let (mut session, account) = open_verified_session_at(
        executable,
        args,
        timeout,
        client.name,
        client.version,
        codex_home,
    )?;
    if !account.subscription_included() {
        return Err(ProcessError::UsageBasedBilling);
    }
    if expected_seat_hash.is_some_and(|hash| hash != account.seat_email_hash) {
        return Err(ProcessError::Allowance(
            crate::codex::CodexAllowanceFetchError::AccountMismatch,
        ));
    }
    // The clock is evaluated inside the read, at reply receipt.
    // Its Option travels back through a cell so `None` discards
    // the read instead of stamping an invented time.
    let receipt = std::cell::Cell::new(None::<Option<i64>>);
    let read =
        crate::codex::fetch_codex_allowance_read_at(&mut session, expected_account_scope, || {
            let value = clock();
            receipt.set(Some(value));
            value.unwrap_or(0)
        })
        .map_err(ProcessError::Allowance)?;
    match receipt.take() {
        Some(Some(_)) => Ok(read),
        // None: clock never evaluated (early failure above already
        // returned). Some(None): clock failed at receipt — fail
        // closed, discard the unstamped read.
        _ => Err(ProcessError::ClockUnavailable),
    }
}

/// Observe the live account for the explicit pin flow: initialize,
/// prove an included ChatGPT subscription via `account/read` (which
/// also supplies the human-readable identity), and only then read
/// `account/rateLimits/read` WITHOUT any expected-scope enforcement,
/// taking its `accountId` as unbound. The result is an
/// [`UnconfirmedAccountObservation`](crate::account_pin::UnconfirmedAccountObservation):
/// observation only, never a trusted scope, with no quota data.
///
/// Only the same four read-only methods as `--allowance` are issued.
/// `clock` is evaluated at reply receipt; `None` discards the read.
pub fn observe_codex_account(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    clock: impl FnOnce() -> Option<i64>,
) -> Result<crate::account_pin::UnconfirmedAccountObservation, ProcessError> {
    use crate::account_pin::{PinError, ShownIdentity, UnconfirmedAccountObservation};
    let (mut session, account_json) =
        open_session_with_account_json(executable, args, timeout, client_name, client_version)?;
    let account = crate::codex::GetAccountResponse::from_json(&account_json)
        .map_err(|_| ProcessError::Pin(PinError::Malformed))?;
    // Auth and identity are proven before any rate-limit read.
    let identity = ShownIdentity::from_account_response(&account).map_err(ProcessError::Pin)?;
    let rate_limits_json = session.rate_limits_json()?;
    let observed_at = clock().ok_or(ProcessError::ClockUnavailable)?;
    let rate_limits = crate::codex::GetAccountRateLimitsResponse::from_json(&rate_limits_json)
        .map_err(|_| ProcessError::Pin(PinError::Malformed))?;
    UnconfirmedAccountObservation::from_responses(identity, &rate_limits, observed_at)
        .map_err(ProcessError::Pin)
}

pub fn observe_codex_account_with_codex_home(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
    clock: impl FnOnce() -> Option<i64>,
    codex_home: &Path,
) -> Result<crate::account_pin::UnconfirmedAccountObservation, ProcessError> {
    use crate::account_pin::{PinError, ShownIdentity, UnconfirmedAccountObservation};
    if !codex_home.is_absolute() || !codex_home.is_dir() {
        return Err(ProcessError::InvalidCodexHome);
    }
    let mut session = open_initialized_session_at(
        executable,
        args,
        timeout,
        client_name,
        client_version,
        Some(codex_home),
    )?;
    let account_json = session.account_json()?;
    let account = crate::codex::GetAccountResponse::from_json(&account_json)
        .map_err(|_| ProcessError::Pin(PinError::Malformed))?;
    let identity = ShownIdentity::from_account_response(&account).map_err(ProcessError::Pin)?;
    let rate_limits_json = session.rate_limits_json()?;
    let now = clock().ok_or(ProcessError::ClockUnavailable)?;
    let limits = crate::codex::GetAccountRateLimitsResponse::from_json(&rate_limits_json)
        .map_err(|_| ProcessError::Pin(PinError::Malformed))?;
    UnconfirmedAccountObservation::from_responses(identity, &limits, now).map_err(ProcessError::Pin)
}

/// Verified account plus every `model/list` page result payload as
/// JSON (for `discovery::ModelListPage` deserialization).
#[derive(Debug)]
pub struct ModelCatalogFetch {
    pub account: crate::codex::VerifiedChatGptAccount,
    pub pages_json: Vec<String>,
}

/// Spawn an app-server executable and run one verified catalog
/// discovery over it: initialize, prove ChatGPT subscription auth
/// via `account/read`, require included (non-usage-based) billing,
/// and only then walk `model/list` (hidden included for display)
/// to exhaustion. API-key/unknown/contradictory auth and
/// usage-based billing are rejected BEFORE any `model/list` call.
/// `model/list` carries identity/display data only — no billing or
/// cost is inferred from it here or in `discovery` conversion.
pub fn fetch_model_catalog_json(
    executable: &Path,
    args: &[String],
    timeout: Duration,
    client_name: &str,
    client_version: &str,
) -> Result<ModelCatalogFetch, ProcessError> {
    let (mut session, account) =
        open_verified_session(executable, args, timeout, client_name, client_version)?;
    if !account.subscription_included() {
        return Err(ProcessError::UsageBasedBilling);
    }
    let pages_json = session.model_list_pages_json()?;
    // Validate every page against the discovery schema before
    // returning it: a malformed/stale-shape page fails closed
    // with a fixed message, never a partial catalog.
    for page in &pages_json {
        serde_json::from_str::<crate::discovery::ModelListPage>(page).map_err(|_| {
            ProcessError::InvalidPayload("model/list page does not match the catalog schema")
        })?;
    }
    Ok(ModelCatalogFetch {
        account,
        pages_json,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codex::GetAccountRateLimitsResponse;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::{AtomicU64, Ordering};

    const FAKE_SCRIPT: &str = r#"#!/usr/bin/python3
import sys, json, os, time
mode = sys.argv[1] if len(sys.argv) > 1 else "good"
if len(sys.argv) > 2:
    with open(sys.argv[2], "w") as fh:
        fh.write(str(os.getpid()) + "\n")
        fh.write(json.dumps(dict(os.environ)))
if mode == "hang":
    time.sleep(60)
    sys.exit(0)
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    req = json.loads(line)
    method = req.get("method")
    if len(sys.argv) > 3:
        cursor = (req.get("params") or {}).get("cursor")
        with open(sys.argv[3], "a") as fh:
            fh.write(str(method) + " cursor=" + str(cursor) + "\n")
    if method == "initialized":
        continue
    rid = req.get("id")
    if method == "initialize":
        out = {"id": rid, "result": {}}
    elif method == "account/read":
        if mode == "apikeyacct":
            account = {"type": "apiKey"}
            requires = True
        elif mode == "contradictacct":
            account = {"type": "chatgpt", "email": "a@b.example", "planType": "plus"}
            requires = False
        elif mode == "usagebasedacct":
            account = {"type": "chatgpt", "email": "a@b.example", "planType": "self_serve_business_usage_based", "workspaceName": None}
            requires = True
        else:
            account = {"type": "chatgpt", "email": "a@b.example", "planType": "plus", "workspaceName": None}
            requires = True
        out = {"id": rid, "result": {"account": account, "requiresOpenaiAuth": requires}}
    elif method == "account/rateLimits/read":
        if mode == "badutf8":
            sys.stdout.buffer.write(b"\xff\xfe\n")
            sys.stdout.flush()
            continue
        if mode == "partial":
            sys.stdout.write('{"id":%s,"result":{' % rid)
            sys.stdout.flush()
            sys.exit(0)
        if mode == "flood":
            sys.stdout.write("x" * 1200000 + "\n")
            sys.stdout.flush()
            continue
        result = {"rateLimits": {
            "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300},
            "secondary": {"usedPercent": 60, "resetsAt": 9000, "windowDurationMins": 10080}}}
        if mode == "allowancebound":
            result["accountId"] = "acct-fixture"
        elif mode == "allowanceother":
            result["accountId"] = "acct-other-SECRET-MARKER"
        out = {"id": rid, "result": result}
    elif method == "model/list":
        def model(slug, title, hidden, efforts, is_default=False):
            return {"id": slug, "model": slug, "displayName": title,
                    "description": "synthetic fixture", "hidden": hidden,
                    "isDefault": is_default,
                    "defaultReasoningEffort": efforts[0] if efforts else "low",
                    "supportedReasoningEfforts": [
                        {"description": e + " effort", "reasoningEffort": e} for e in efforts]}
        cursor = (req.get("params") or {}).get("cursor")
        if mode == "badpage":
            out = {"id": rid, "result": {"data": [{"model": "fixture-x"}], "nextCursor": None}}
        elif mode == "badcursor":
            out = {"id": rid, "result": {"data": [model("fixture-a", "Fixture A", False, ["low"])], "nextCursor": 123}}
        elif mode == "loopcursor":
            out = {"id": rid, "result": {"data": [model("fixture-a", "Fixture A", False, ["low"])], "nextCursor": "same-cursor"}}
        elif cursor is None:
            out = {"id": rid, "result": {"data": [
                model("fixture-a", "Fixture A", False, ["low", "high"], True),
                model("fixture-hidden", "Fixture Hidden", True, ["low"])],
                "nextCursor": "cursor-2"}}
        elif cursor == "cursor-2":
            out = {"id": rid, "result": {"data": [
                model("fixture-b", "Fixture B", False, []),
                model("fixture-a", "Fixture A", False, ["low", "high"], True)],
                "nextCursor": None}}
        else:
            out = {"id": rid, "result": {"data": [], "nextCursor": None}}
    else:
        out = {"id": rid, "error": {"code": -32601, "message": "unknown method"}}
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
"#;

    // Each fake-script creation gets its own unique directory.
    // Parallel tests previously shared `ais-<pid>-<tag>` (same tag
    // across tests), so a concurrent rewrite could truncate the
    // script while another test was executing it (nondeterministic
    // "malformed line" failures). Monotonic counter + create_dir
    // retry makes every fixture path private to its test.
    static FAKE_DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

    fn write_fake(tag: &str) -> std::path::PathBuf {
        let dir = loop {
            let n = FAKE_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
            let candidate =
                std::env::temp_dir().join(format!("ais-{}-{tag}-{}", std::process::id(), n));
            match std::fs::create_dir(&candidate) {
                Ok(()) => break candidate,
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => panic!("create fake dir {}: {error}", candidate.display()),
            }
        };
        let path = dir.join("fake-app-server");
        std::fs::write(&path, FAKE_SCRIPT).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn fetch(
        fake: &std::path::Path,
        mode: &str,
        dump: &std::path::Path,
        timeout: Duration,
    ) -> Result<RateLimitsFetch, ProcessError> {
        fetch_rate_limits_json(
            fake,
            &[mode.to_string(), dump.display().to_string()],
            timeout,
            "ai-session-tracker-core",
            "0.1.0",
        )
    }

    fn write_fake_device_login() -> std::path::PathBuf {
        let dir = loop {
            let n = FAKE_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
            let candidate =
                std::env::temp_dir().join(format!("ais-{}-device-login-{n}", std::process::id()));
            match std::fs::create_dir(&candidate) {
                Ok(()) => break candidate,
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => panic!("create fake dir {}: {error}", candidate.display()),
            }
        };
        let path = dir.join("fake-app-server");
        std::fs::write(
            &path,
            r#"#!/usr/bin/python3
import json, sys
complete = len(sys.argv) < 2 or sys.argv[1] != "wait"
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "initialized":
        continue
    if method == "initialize":
        response = {"id": request["id"], "result": {}}
    elif method == "account/login/start":
        response = {"id": request["id"], "result": {
            "type": "chatgptDeviceCode",
            "loginId": "login-process-1",
            "userCode": "ABCD-EFGH",
            "verificationUrl": "https://auth.openai.com/codex/device"}}
    else:
        response = {"id": request["id"], "error": {"code": -32601, "message": "unsupported"}}
    sys.stdout.write(json.dumps(response) + "\n")
    sys.stdout.flush()
    if method == "account/login/start" and complete:
        sys.stdout.write(json.dumps({"method": "account/login/completed", "params": {
            "success": True, "loginId": "login-process-1"}}) + "\n")
        sys.stdout.flush()
"#,
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn write_fake_device_login_env() -> std::path::PathBuf {
        let dir = loop {
            let n = FAKE_DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
            let candidate = std::env::temp_dir()
                .join(format!("ais-{}-device-login-env-{n}", std::process::id()));
            match std::fs::create_dir(&candidate) {
                Ok(()) => break candidate,
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => panic!("create fake dir {}: {error}", candidate.display()),
            }
        };
        let path = dir.join("fake-app-server");
        std::fs::write(
            &path,
            r#"#!/usr/bin/python3
import json, os, sys
with open(sys.argv[1], "w") as fh:
    json.dump(dict(os.environ), fh)
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    if method == "initialized":
        continue
    if method == "initialize":
        response = {"id": request["id"], "result": {}}
    elif method == "account/login/start":
        response = {"id": request["id"], "result": {
            "type": "chatgptDeviceCode", "loginId": "login-env-1",
            "userCode": "ABCD-EFGH",
            "verificationUrl": "https://auth.openai.com/codex/device"}}
    else:
        response = {"id": request["id"], "error": {"code": -32601, "message": "unsupported"}}
    sys.stdout.write(json.dumps(response) + "\n")
    sys.stdout.flush()
    if method == "account/login/start":
        sys.stdout.write(json.dumps({"method": "account/login/completed", "params": {
            "success": True, "loginId": "login-env-1"}}) + "\n")
        sys.stdout.flush()
"#,
        )
        .unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    #[test]
    fn device_code_login_deadline_exhaustion_kills_and_reaps_pending_child() {
        let fake = write_fake_device_login();
        let profile_home = fake.parent().unwrap().join("deadline-codex-home");
        std::fs::create_dir(&profile_home).unwrap();
        reset_observed_child_pid();
        let started = Instant::now();

        let (mut session, login) = begin_codex_device_code_login_with_codex_home(
            &fake,
            &["wait".to_string()],
            Duration::from_secs(1),
            "ai-session-tracker",
            "0.1.7",
            &profile_home,
        )
        .unwrap();
        assert_eq!(login.login_id, "login-process-1");
        let error = session
            .wait_for_device_code_login_completion(&login.login_id)
            .unwrap_err();
        assert!(
            matches!(error, SessionError::Closed),
            "expected the shared deadline to close login wait, got: {error}"
        );
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "device-code login wait ignored the shared deadline"
        );

        let child_pid = observed_child_pid()
            .expect("spawn must record the device-login child PID")
            .to_string();
        drop(session);
        let probe = Command::new("/bin/kill")
            .args(["-0", &child_pid])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(
            !probe.success(),
            "deadline-expired device-login child {child_pid} is still alive"
        );
    }

    #[test]
    fn device_code_login_child_receives_only_the_explicit_codex_home() {
        let fake = write_fake_device_login_env();
        let environment_path = fake.with_extension("login-env.json");
        let profile_home = fake.parent().unwrap().join("explicit-login-codex-home");
        let host_home = fake.parent().unwrap().join("host-home");
        std::fs::create_dir(&profile_home).unwrap();
        std::fs::create_dir(&host_home).unwrap();
        std::fs::create_dir(host_home.join(".codex")).unwrap();

        let (session, _login) = begin_codex_device_code_login_with_codex_home(
            &fake,
            &[environment_path.display().to_string()],
            Duration::from_secs(10),
            "ai-session-tracker",
            "0.1.7",
            &profile_home,
        )
        .unwrap();
        drop(session);

        let environment: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&environment_path).unwrap()).unwrap();
        assert_eq!(
            environment
                .get("CODEX_HOME")
                .and_then(serde_json::Value::as_str),
            profile_home.to_str()
        );
        assert!(environment.get("HOME").is_none());
        assert!(
            !environment
                .to_string()
                .contains(host_home.join(".codex").to_str().unwrap())
        );
    }

    #[test]
    fn device_code_login_keeps_the_app_server_session_open_until_completion() {
        let fake = write_fake_device_login();
        let profile_home = fake.parent().unwrap().join("isolated-codex-home");
        std::fs::create_dir(&profile_home).unwrap();

        let (mut session, login) = begin_codex_device_code_login_with_codex_home(
            &fake,
            &[],
            Duration::from_secs(10),
            "ai-session-tracker",
            "0.1.7",
            &profile_home,
        )
        .unwrap();

        assert_eq!(login.login_id, "login-process-1");
        assert_eq!(login.user_code, "ABCD-EFGH");
        session
            .wait_for_device_code_login_completion(&login.login_id)
            .unwrap();
    }

    #[test]
    fn dropping_pending_device_login_terminates_and_reaps_the_child() {
        let fake = write_fake_device_login();
        let profile_home = fake.parent().unwrap().join("cancel-codex-home");
        std::fs::create_dir(&profile_home).unwrap();
        reset_observed_child_pid();

        let (session, login) = begin_codex_device_code_login_with_codex_home(
            &fake,
            &["wait".to_string()],
            Duration::from_secs(10),
            "ai-session-tracker",
            "0.1.7",
            &profile_home,
        )
        .unwrap();
        assert_eq!(login.login_id, "login-process-1");
        let child_pid = observed_child_pid()
            .expect("child must have started")
            .to_string();

        drop(session);

        let probe = Command::new("/bin/kill")
            .args(["-0", &child_pid])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(
            !probe.success(),
            "cancelled login child {child_pid} is still alive"
        );
    }

    #[test]
    fn rate_limits_against_fake_executable_without_inherited_environment() {
        // SAFETY (test-only): the child is spawned with env_clear(),
        // so no other test's subprocess can observe this variable;
        // mutation window is confined to this test.
        unsafe { std::env::set_var("AIS_TEST_SENTINEL_API_KEY", "must-not-reach-child") };
        let fake = write_fake("good");
        let dump = fake.with_extension("env");
        let fetched = fetch(&fake, "good", &dump, Duration::from_secs(10)).unwrap();
        assert_eq!(fetched.account.plan_type, "plus");
        assert!(fetched.account.subscription_included());
        let response = GetAccountRateLimitsResponse::from_json(&fetched.rate_limits_json).unwrap();
        let quotas = response.quotas(100);
        assert_eq!(quotas.len(), 2);
        assert_eq!(quotas[0].window, crate::Window::Session);
        assert_eq!(quotas[0].remaining_percent, Some(75.0));
        assert_eq!(quotas[1].window, crate::Window::Weekly);
        assert_eq!(quotas[1].remaining_percent, Some(40.0));

        let contents = std::fs::read_to_string(&dump).unwrap();
        assert!(
            !contents.contains("AIS_TEST_SENTINEL_API_KEY"),
            "child environment leaked parent env: {contents}"
        );
        unsafe { std::env::remove_var("AIS_TEST_SENTINEL_API_KEY") };
    }

    #[test]
    fn side_by_side_candidate_passes_only_its_isolated_codex_home() {
        let fake = write_fake("candidate-profile");
        let dump = fake.with_extension("env.json");
        let profile_home = fake.parent().unwrap().join("candidate-codex-home");
        let host_home = fake.parent().unwrap().join("host-home");
        std::fs::create_dir(&profile_home).unwrap();
        std::fs::create_dir(&host_home).unwrap();
        std::fs::create_dir(host_home.join(".codex")).unwrap();

        fetch_rate_limits_json_with_codex_home(
            &fake,
            &["good".to_string(), dump.display().to_string()],
            Duration::from_secs(10),
            "ai-session-tracker-core",
            "0.1.0",
            &profile_home,
        )
        .unwrap();

        let dump_text = std::fs::read_to_string(&dump).unwrap();
        let environment_json = dump_text.lines().nth(1).unwrap();
        let environment: serde_json::Value = serde_json::from_str(environment_json).unwrap();
        assert_eq!(
            environment
                .get("CODEX_HOME")
                .and_then(serde_json::Value::as_str),
            profile_home.to_str()
        );
        assert!(environment.get("HOME").is_none());
        assert!(!dump_text.contains(host_home.join(".codex").to_str().unwrap()));
    }

    #[test]
    fn shared_workspace_wrong_seat_is_rejected_before_allowance_read() {
        let fake = write_fake("seat-allowance");
        let dump = fake.with_extension("seat-env.json");
        let home = fake.parent().unwrap().join("seat-home");
        std::fs::create_dir(&home).unwrap();
        let wrong_hash = crate::codex_seat::email_hash("different@example.test").unwrap();
        let result = fetch_codex_seat_allowance_with_codex_home(
            &fake,
            &["allowancebound".into(), dump.display().to_string()],
            Duration::from_secs(10),
            AllowanceClientIdentity {
                name: "test",
                version: "1",
            },
            "acct-fixture",
            &wrong_hash,
            || Some(100),
            &home,
        );
        assert!(matches!(
            result,
            Err(ProcessError::Allowance(
                crate::codex::CodexAllowanceFetchError::AccountMismatch
            ))
        ));
    }

    #[test]
    fn isolated_codex_home_applies_to_the_allowance_read() {
        let fake = write_fake("allowancebound");
        let dump = fake.with_extension("allowance-env.json");
        let profile_home = fake
            .parent()
            .unwrap()
            .join("candidate-allowance-codex-home");
        std::fs::create_dir(&profile_home).unwrap();

        fetch_codex_allowance_with_codex_home(
            &fake,
            &["allowancebound".to_string(), dump.display().to_string()],
            Duration::from_secs(10),
            AllowanceClientIdentity {
                name: "ai-session-tracker-core",
                version: "0.1.0",
            },
            "acct-fixture",
            || Some(1_000),
            &profile_home,
        )
        .unwrap();

        let dump_text = std::fs::read_to_string(&dump).unwrap();
        let environment_json = dump_text.lines().nth(1).unwrap();
        let environment: serde_json::Value = serde_json::from_str(environment_json).unwrap();
        assert_eq!(
            environment
                .get("CODEX_HOME")
                .and_then(serde_json::Value::as_str),
            profile_home.to_str()
        );
        assert!(environment.get("HOME").is_none());
    }

    #[test]
    fn deadline_times_out_and_kills_hanging_child() {
        let fake = write_fake("hang");
        let dump = fake.with_extension("pid");
        reset_observed_child_pid();
        let started = Instant::now();
        let error = fetch(&fake, "hang", &dump, Duration::from_millis(300)).unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::Closed)),
            "expected closed-by-deadline, got: {error}"
        );
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "deadline not enforced"
        );

        // Child cleanup: the parent-observed PID from spawn (same
        // thread) must be gone, not orphaned. Not read from the
        // child's .pid file: under load the 300ms deadline can kill
        // the child before Python writes it.
        let pid = observed_child_pid()
            .expect("spawn must record the child PID for this test")
            .to_string();
        let probe = Command::new("/bin/kill")
            .args(["-0", &pid])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(!probe.success(), "child {pid} still alive after deadline");
    }

    #[test]
    fn outbound_bound_is_below_pipe_capacity_and_never_partials() {
        // Strictly below OS pipe capacity (16 KiB on macOS): with a
        // wedged reader, cumulative writes within this bound can
        // never fill the pipe, so write_all cannot block.
        const { assert!(MAX_OUTBOUND_BYTES < 16 * 1024) };
        // A line fits only entirely within the remaining budget…
        assert!(outbound_fits(0, MAX_OUTBOUND_BYTES - 1));
        assert!(!outbound_fits(0, MAX_OUTBOUND_BYTES));
        // …accounting accumulates across lines (one-shot protocol).
        assert!(outbound_fits(MAX_OUTBOUND_BYTES - 10, 9));
        assert!(!outbound_fits(MAX_OUTBOUND_BYTES - 10, 10));
        // Saturation-safe at the top of the range.
        assert!(!outbound_fits(usize::MAX, usize::MAX));
    }

    fn frame_from(bytes: &[u8], cap: usize) -> Option<Frame> {
        let mut reader = BufReader::new(std::io::Cursor::new(bytes.to_vec()));
        read_line_bounded(&mut reader, cap)
    }

    #[test]
    fn reader_frames_clean_lines_and_clean_eof() {
        assert_eq!(
            frame_from(b"abc\ndef\n", 16),
            Some(Frame::Line("abc".to_string()))
        );
        assert_eq!(frame_from(b"", 16), None);
    }

    #[test]
    fn reader_fails_immediately_at_cap_without_newline() {
        // No newline and no EOF needed beyond the cap: accumulation
        // crossing the cap returns TooLong at once.
        assert_eq!(frame_from(b"abcdef", 4), Some(Frame::TooLong));
        assert_eq!(frame_from(b"abcde\n", 4), Some(Frame::TooLong));
        assert_eq!(
            frame_from(b"abcd\n", 4),
            Some(Frame::Line("abcd".to_string()))
        );
    }

    #[test]
    fn reader_rejects_invalid_utf8_and_incomplete_final_frame() {
        assert_eq!(frame_from(b"\xff\xfe\n", 16), Some(Frame::InvalidUtf8));
        assert_eq!(frame_from(b"{\"id\":1", 16), Some(Frame::Incomplete));
    }

    #[test]
    fn api_key_and_contradictory_auth_rejected_before_any_usage_read() {
        use crate::codex::AuthRejection;
        for (mode, expected) in [
            ("apikeyacct", AuthRejection::ApiKey),
            ("contradictacct", AuthRejection::Contradictory),
        ] {
            let fake = write_fake(mode);
            let dump = fake.with_extension(mode);
            let error = fetch(&fake, mode, &dump, Duration::from_secs(10)).unwrap_err();
            assert!(
                matches!(&error, ProcessError::AuthRejected(rejection) if *rejection == expected),
                "mode {mode}: {error}"
            );
            // No usage payload rides along in the error surface.
            let rendered = format!("{error}");
            assert!(
                !rendered.contains("usedPercent"),
                "usage leaked: {rendered}"
            );
            let _ = expected;
        }
    }

    #[test]
    fn usage_based_account_identity_verified_but_not_subscription_included() {
        let fake = write_fake("usagebasedacct");
        let dump = fake.with_extension("usagebasedacct");
        let fetched = fetch(&fake, "usagebasedacct", &dump, Duration::from_secs(10)).unwrap();
        assert_eq!(fetched.account.plan_type, "self_serve_business_usage_based");
        assert!(fetched.account.usage_based_billing);
        assert!(!fetched.account.subscription_included());
        // Rate-limit payload still readable for display; eligibility
        // exclusion is applied by callers via subscription_included().
        let response = GetAccountRateLimitsResponse::from_json(&fetched.rate_limits_json).unwrap();
        assert_eq!(response.quotas(100).len(), 2);
    }

    #[test]
    fn invalid_utf8_child_output_is_rejected_never_lossily_accepted() {
        let fake = write_fake("badutf8");
        let dump = fake.with_extension("badutf8");
        let error = fetch(&fake, "badutf8", &dump, Duration::from_secs(10)).unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::Malformed(_))),
            "expected Malformed, got: {error}"
        );
    }

    #[test]
    fn incomplete_final_frame_from_child_is_rejected() {
        let fake = write_fake("partial");
        let dump = fake.with_extension("partial");
        let started = Instant::now();
        let error = fetch(&fake, "partial", &dump, Duration::from_secs(10)).unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::Malformed(_))),
            "expected Malformed, got: {error}"
        );
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "incomplete frame not detected promptly"
        );
    }

    #[test]
    fn overlong_child_line_is_rejected_by_strict_parser() {
        let fake = write_fake("flood");
        let dump = fake.with_extension("flood");
        let error = fetch(&fake, "flood", &dump, Duration::from_secs(10)).unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::TooLong { .. })),
            "expected TooLong, got: {error}"
        );

        // Output-cap teardown must also leave no child behind: the
        // session poisons on TooLong, the transport drops, and the
        // guard kills + reaps the flooding child.
        let pid = std::fs::read_to_string(&dump)
            .unwrap()
            .lines()
            .next()
            .unwrap()
            .trim()
            .to_string();
        let probe = Command::new("/bin/kill")
            .args(["-0", &pid])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(
            !probe.success(),
            "flooding child {pid} still alive after cap"
        );
    }

    fn fetch_models(
        fake: &std::path::Path,
        mode: &str,
        dump: &std::path::Path,
        methods: &std::path::Path,
    ) -> Result<ModelCatalogFetch, ProcessError> {
        fetch_model_catalog_json(
            fake,
            &[
                mode.to_string(),
                dump.display().to_string(),
                methods.display().to_string(),
            ],
            Duration::from_secs(10),
            "ai-session-tracker-core",
            "0.1.0",
        )
    }

    fn recorded_methods(path: &std::path::Path) -> String {
        std::fs::read_to_string(path).unwrap_or_default()
    }

    fn fetch_allowance(
        fake: &std::path::Path,
        mode: &str,
        dump: &std::path::Path,
        methods: &std::path::Path,
        expected_scope: &str,
    ) -> Result<crate::codex::CodexAllowanceRead, ProcessError> {
        fetch_codex_allowance(
            fake,
            &[
                mode.to_string(),
                dump.display().to_string(),
                methods.display().to_string(),
            ],
            Duration::from_secs(10),
            "ai-session-tracker-core",
            "0.1.0",
            expected_scope,
            || Some(1000),
        )
    }

    /// The complete read-only method sequence, exact: no prompt,
    /// thread, auth-mutation, or ping command is ever sent.
    const READ_ONLY_METHODS: &str = "initialize cursor=None\ninitialized cursor=None\naccount/read cursor=None\naccount/rateLimits/read cursor=None\n";

    #[test]
    fn allowance_bound_read_sends_only_reads_and_requires_matching_scope() {
        let fake = write_fake("allowancebound");
        let dump = fake.with_extension("allowance-bound-env");
        let methods = fake.with_extension("allowance-bound-methods");
        let read =
            fetch_allowance(&fake, "allowancebound", &dump, &methods, "acct-fixture").unwrap();

        assert_eq!(recorded_methods(&methods), READ_ONLY_METHODS);
        assert!(read.is_bound());
        assert_eq!(read.bound_account_scope(), Some("acct-fixture"));
        assert!(read.session_only_quotas().is_none());
        let observations = read.bound_observations().unwrap();
        assert_eq!(observations.len(), 2);

        let envelope = read.envelope();
        assert_eq!(envelope["schemaVersion"], 1);
        assert_eq!(envelope["status"], "complete");
        assert_eq!(envelope["route"], "codex-terminal");
        assert_eq!(envelope["accountScope"], "acct-fixture");
        let rows = envelope["observations"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["window"], "session");
        assert_eq!(rows[0]["remainingPercent"], 75.0);
        assert_eq!(rows[0]["resetsAtUnix"], 2000);
        assert_eq!(rows[0]["observedAtUnix"], 1000);
        assert_eq!(rows[1]["window"], "weekly");
        assert_eq!(rows[1]["remainingPercent"], 40.0);
        assert_eq!(rows[1]["resetsAtUnix"], 9000);
    }

    #[test]
    fn allowance_session_only_read_is_ephemeral_and_unscoped() {
        // Default fake response carries no accountId: strictly
        // session-only — quotas reported, but no scope, no
        // observations any consumer could persist or rank from.
        let fake = write_fake("good");
        let dump = fake.with_extension("allowance-session-env");
        let methods = fake.with_extension("allowance-session-methods");
        let read = fetch_allowance(&fake, "good", &dump, &methods, "acct-fixture").unwrap();

        assert_eq!(recorded_methods(&methods), READ_ONLY_METHODS);
        assert!(!read.is_bound());
        assert_eq!(read.bound_account_scope(), None);
        assert_eq!(read.bound_observations(), None);
        assert_eq!(read.session_only_quotas().unwrap().len(), 2);

        let envelope = read.envelope();
        assert_eq!(envelope["status"], "sessionOnly");
        assert!(
            envelope.get("accountScope").is_none(),
            "session-only envelope must carry no identity key"
        );
        assert_eq!(envelope["observations"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn allowance_read_fails_closed_on_mismatch_auth_usage_and_timeout() {
        use crate::codex::CodexAllowanceFetchError;

        // Response identity != selected scope: whole read fails,
        // no scope/payload echo in the error.
        let fake = write_fake("allowanceother");
        let dump = fake.with_extension("allowance-other-env");
        let methods = fake.with_extension("allowance-other-methods");
        let error =
            fetch_allowance(&fake, "allowanceother", &dump, &methods, "acct-fixture").unwrap_err();
        assert!(
            matches!(
                &error,
                ProcessError::Allowance(CodexAllowanceFetchError::AccountMismatch)
            ),
            "expected Allowance(AccountMismatch), got: {error}"
        );
        assert!(!format!("{error}").contains("SECRET-MARKER"));
        assert!(!format!("{error:?}").contains("SECRET-MARKER"));
        assert_eq!(recorded_methods(&methods), READ_ONLY_METHODS);

        // Blank selected scope: fails before the allowance read.
        let fake = write_fake("allowancebound");
        let dump = fake.with_extension("allowance-empty-env");
        let methods = fake.with_extension("allowance-empty-methods");
        let error = fetch_allowance(&fake, "allowancebound", &dump, &methods, "  ").unwrap_err();
        assert!(
            matches!(
                &error,
                ProcessError::Allowance(CodexAllowanceFetchError::EmptyScope)
            ),
            "expected Allowance(EmptyScope), got: {error}"
        );
        let recorded = recorded_methods(&methods);
        assert_eq!(
            recorded, "",
            "blank scope must fail before spawning anything: {recorded}"
        );

        // Auth gates: no allowance read after rejection or for
        // usage-based (non-included) billing.
        for (mode, _) in [("apikeyacct", ()), ("contradictacct", ())] {
            let fake = write_fake(mode);
            let dump = fake.with_extension(format!("allowance-{mode}-env"));
            let methods = fake.with_extension(format!("allowance-{mode}-methods"));
            let error = fetch_allowance(&fake, mode, &dump, &methods, "acct-fixture").unwrap_err();
            assert!(
                matches!(&error, ProcessError::AuthRejected(_)),
                "mode {mode}: {error}"
            );
            let recorded = recorded_methods(&methods);
            assert!(recorded.contains("account/read"), "mode {mode}: {recorded}");
            assert!(
                !recorded.contains("account/rateLimits/read"),
                "mode {mode} sent allowance read after auth rejection: {recorded}"
            );
        }
        let fake = write_fake("usagebasedacct");
        let dump = fake.with_extension("allowance-usagebased-env");
        let methods = fake.with_extension("allowance-usagebased-methods");
        let error =
            fetch_allowance(&fake, "usagebasedacct", &dump, &methods, "acct-fixture").unwrap_err();
        assert!(
            matches!(error, ProcessError::UsageBasedBilling),
            "expected UsageBasedBilling, got: {error}"
        );
        let recorded = recorded_methods(&methods);
        assert!(
            !recorded.contains("account/rateLimits/read"),
            "usage-based account reached allowance read: {recorded}"
        );

        // Receipt clock failure: read is discarded, nothing stamped.
        let fake = write_fake("allowancebound");
        let dump = fake.with_extension("allowance-clock-env");
        let methods = fake.with_extension("allowance-clock-methods");
        let error = fetch_codex_allowance(
            &fake,
            &[
                "allowancebound".to_string(),
                dump.display().to_string(),
                methods.display().to_string(),
            ],
            Duration::from_secs(10),
            "ai-session-tracker-core",
            "0.1.0",
            "acct-fixture",
            || None,
        )
        .unwrap_err();
        assert!(
            matches!(error, ProcessError::ClockUnavailable),
            "expected ClockUnavailable, got: {error}"
        );

        // Provider never answers: deadline fails closed as a
        // session error, no invented observations.
        let fake = write_fake("hang");
        let dump = fake.with_extension("allowance-hang-env");
        let methods = fake.with_extension("allowance-hang-methods");
        let error = fetch_codex_allowance(
            &fake,
            &[
                "hang".to_string(),
                dump.display().to_string(),
                methods.display().to_string(),
            ],
            Duration::from_millis(300),
            "ai-session-tracker-core",
            "0.1.0",
            "acct-fixture",
            || Some(1000),
        )
        .unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(_)),
            "expected Session failure on deadline, got: {error}"
        );
    }

    #[test]
    fn catalog_discovery_walks_cursors_and_preserves_every_model() {
        use crate::discovery::{ModelListPage, catalog_from_pages};
        use crate::picker::{Billing, EffortSupport, Resolution, UsageEvidence};

        let fake = write_fake("good");
        let dump = fake.with_extension("models-env");
        let methods = fake.with_extension("models-methods");
        let fetched = fetch_models(&fake, "good", &dump, &methods).unwrap();

        assert_eq!(fetched.account.plan_type, "plus");
        assert!(fetched.account.subscription_included());
        assert_eq!(fetched.pages_json.len(), 2);
        // Exact verified request order + cursor handling.
        assert_eq!(
            recorded_methods(&methods),
            "initialize cursor=None\ninitialized cursor=None\naccount/read cursor=None\nmodel/list cursor=None\nmodel/list cursor=cursor-2\n"
        );

        let pages: Vec<ModelListPage> = fetched
            .pages_json
            .iter()
            .map(|page| serde_json::from_str(page).unwrap())
            .collect();
        // No caller-verified included set and no verified weights
        // exist for this route: model/list proves neither billing
        // nor usage, and isDefault proves nothing either.
        let catalog = catalog_from_pages(
            &pages,
            "codex-app-server",
            &std::collections::BTreeSet::new(),
            &std::collections::BTreeMap::new(),
        );
        let slugs: Vec<&str> = catalog.iter().map(|m| m.slug.as_str()).collect();
        assert_eq!(slugs, ["fixture-a", "fixture-hidden", "fixture-b"]);
        assert_eq!(catalog[0].title, "Fixture A");
        assert_eq!(
            catalog[0].efforts,
            EffortSupport::Known(vec!["low".to_string(), "high".to_string()])
        );
        // Hidden row preserved for display, honestly labeled.
        assert_eq!(catalog[1].title, "Fixture Hidden (hidden)");
        assert_eq!(catalog[2].title, "Fixture B");
        assert_eq!(catalog[2].efforts, EffortSupport::Known(Vec::new()));
        for entry in &catalog {
            assert_eq!(entry.billing, Billing::Unknown, "{}", entry.slug);
            assert_eq!(entry.evidence, UsageEvidence::None, "{}", entry.slug);
            assert_eq!(entry.route, "codex-app-server");
        }
        // Unknown billing/evidence: never Auto-eligible, even for
        // the isDefault model.
        assert!(matches!(
            crate::picker::resolve(&catalog, "codex-app-server", None),
            Resolution::Unavailable(_)
        ));
    }

    #[test]
    fn catalog_discovery_makes_no_model_call_for_wrong_or_usage_based_auth() {
        use crate::codex::AuthRejection;
        for (mode, expected) in [
            ("apikeyacct", AuthRejection::ApiKey),
            ("contradictacct", AuthRejection::Contradictory),
        ] {
            let fake = write_fake(mode);
            let dump = fake.with_extension(format!("models-{mode}"));
            let methods = fake.with_extension(format!("models-{mode}-methods"));
            let error = fetch_models(&fake, mode, &dump, &methods).unwrap_err();
            assert!(
                matches!(&error, ProcessError::AuthRejected(reason) if *reason == expected),
                "mode {mode}: {error}"
            );
            let recorded = recorded_methods(&methods);
            assert!(recorded.contains("account/read"), "mode {mode}: {recorded}");
            assert!(
                !recorded.contains("model/list"),
                "mode {mode} sent model/list after auth rejection: {recorded}"
            );
        }

        let fake = write_fake("usagebasedacct");
        let dump = fake.with_extension("models-usagebased");
        let methods = fake.with_extension("models-usagebased-methods");
        let error = fetch_models(&fake, "usagebasedacct", &dump, &methods).unwrap_err();
        assert!(
            matches!(error, ProcessError::UsageBasedBilling),
            "expected UsageBasedBilling, got: {error}"
        );
        let recorded = recorded_methods(&methods);
        assert!(
            !recorded.contains("model/list"),
            "usage-based account reached model/list: {recorded}"
        );
    }

    #[test]
    fn catalog_discovery_fails_closed_on_bad_cursor_loop_and_bad_page() {
        // Non-string cursor: transport rejects before any catalog.
        let fake = write_fake("badcursor");
        let error = fetch_models(
            &fake,
            "badcursor",
            &fake.with_extension("badcursor-env"),
            &fake.with_extension("badcursor-methods"),
        )
        .unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::Malformed(_))),
            "badcursor: {error}"
        );
        assert!(
            !format!("{error}").contains("fixture"),
            "payload leaked into error: {error}"
        );

        // Repeating cursor: bounded by MAX_MODEL_LIST_PAGES.
        let fake = write_fake("loopcursor");
        let error = fetch_models(
            &fake,
            "loopcursor",
            &fake.with_extension("loopcursor-env"),
            &fake.with_extension("loopcursor-methods"),
        )
        .unwrap_err();
        assert!(
            matches!(error, ProcessError::Session(SessionError::PaginationLimit)),
            "loopcursor: {error}"
        );

        // Schema-invalid page (missing required Model fields):
        // fixed message, no payload echo, no partial catalog.
        let fake = write_fake("badpage");
        let error = fetch_models(
            &fake,
            "badpage",
            &fake.with_extension("badpage-env"),
            &fake.with_extension("badpage-methods"),
        )
        .unwrap_err();
        assert!(
            matches!(error, ProcessError::InvalidPayload(_)),
            "badpage: {error}"
        );
        assert!(
            !format!("{error}").contains("fixture-x"),
            "payload leaked into error: {error}"
        );
    }
}
