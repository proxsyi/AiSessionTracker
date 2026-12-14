//! Guarded one-shot Claude Code ping; the app owns the schedule and consent.

use ai_session_tracker_core::{
    claude_cli::parse_ping_readiness,
    cli_ping::{ClaudeCredits, LocalSessionId, UsageGate, claude_attested_usage_gate},
    ping_ledger::{PingLedger, PingProvider, PingReservation},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    io::{self, Read, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    scheduled_at: i64,
    account_scope: String,
    confirmed_credits_off_for: String,
    acknowledged_live_ping: bool,
    model: String,
    effort: Option<String>,
}

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn now() -> Option<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_secs()
        .try_into()
        .ok()
}

fn private_directory(path: &Path) -> bool {
    path.is_absolute()
        && path.canonicalize().is_ok_and(|actual| actual == path)
        && path
            .symlink_metadata()
            .is_ok_and(|info| info.is_dir() && info.permissions().mode() & 0o777 == 0o700)
}

fn run(
    bridge: &Path,
    cli: &Path,
    mode: &str,
    input: Option<&[u8]>,
    timeout: Duration,
) -> Option<(bool, Vec<u8>)> {
    let home = std::env::var_os("HOME")?;
    if !Path::new(&home).is_absolute() {
        return None;
    }
    let mut child = ChildGuard(
        Command::new(bridge)
            .arg(mode)
            .arg(cli)
            .env_clear()
            .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin")
            .env("HOME", home)
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?,
    );
    let mut output = child.0.stdout.take()?.take(4097);
    let (writer, receiver) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = output.read_to_end(&mut bytes).ok().map(|_| bytes);
        let _ = writer.send(result);
    });
    if let Some(input) = input {
        child.0.stdin.take()?.write_all(input).ok()?;
    }
    let deadline = std::time::Instant::now() + timeout;
    let output = receiver.recv_timeout(timeout).ok()??;
    if output.len() > 4096 {
        return None;
    }
    loop {
        if let Some(status) = child.0.try_wait().ok()? {
            return Some((status.success(), output));
        }
        if std::time::Instant::now() >= deadline {
            return None;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn slot_is_fresh(scheduled_at: i64, timestamp: i64) -> bool {
    timestamp
        .checked_sub(scheduled_at)
        .is_some_and(|age| (0..=120).contains(&age))
}

fn dispatch(
    bridge: &Path,
    cli: &Path,
    work: &Path,
    ledger: &Path,
    request: Request,
) -> &'static str {
    if !request.acknowledged_live_ping
        || !bridge.is_absolute()
        || bridge.file_name().and_then(|s| s.to_str()) != Some("ais-claude-cli")
        || !cli.is_absolute()
        || cli.file_name().and_then(|s| s.to_str()) != Some("claude")
        || !private_directory(work)
        || !private_directory(ledger)
        || work == ledger
    {
        return "blocked_setup";
    }
    let Some(selected) = LocalSessionId::parse(&request.account_scope) else {
        return "blocked_account";
    };
    let attestation = LocalSessionId::parse(&request.confirmed_credits_off_for);
    if attestation.as_ref() != Some(&selected) {
        return "blocked_billing";
    }
    if request.model.len() > 99
        || !["claude-haiku-", "claude-sonnet-", "claude-opus-"]
            .iter()
            .any(|p| request.model.starts_with(p))
        || !request
            .model
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"-.".contains(&b))
        || request
            .effort
            .as_deref()
            .is_some_and(|effort| !["low", "medium", "high", "xhigh", "max"].contains(&effort))
    {
        return "blocked_model";
    }
    if !now().is_some_and(|timestamp| slot_is_fresh(request.scheduled_at, timestamp)) {
        return "blocked_schedule";
    }
    let Some((true, proof)) = run(bridge, cli, "ping-check", None, Duration::from_secs(20)) else {
        return "blocked_preflight";
    };
    let Ok(readiness) = parse_ping_readiness(&proof) else {
        return "blocked_preflight";
    };
    let Some(read_at) = now() else {
        return "blocked_preflight";
    };
    match claude_attested_usage_gate(
        &readiness.usage,
        &readiness.account_scope,
        &selected,
        attestation.as_ref(),
        ClaudeCredits::Unknown,
        read_at,
        now().unwrap_or(read_at),
    ) {
        UsageGate::Ready => {}
        UsageGate::SkipLimitReached => return "skipped_limit",
        UsageGate::BlockIdentity => return "blocked_account",
        UsageGate::BlockUnverified => return "blocked_preflight",
        UsageGate::BlockCreditsAvailable => return "blocked_billing",
    }
    if !now().is_some_and(|timestamp| slot_is_fresh(request.scheduled_at, timestamp)) {
        return "blocked_schedule";
    }
    let Ok(ledger) = PingLedger::open(ledger) else {
        return "blocked_storage";
    };
    let previous = match ledger.reserve(PingProvider::Claude, &selected, request.scheduled_at) {
        Ok(PingReservation::Begin) => None,
        Ok(PingReservation::Resume(previous)) => Some(previous),
        Ok(PingReservation::AlreadyAttempted) => return "already_attempted",
        Ok(PingReservation::NeedsSessionRecovery) => return "blocked_session",
        Err(_) => return "blocked_storage",
    };
    let Some(workspace) = work.to_str() else {
        return "blocked_setup";
    };
    let input = json!({
        "accountScope": selected.as_str(), "creditsOffConfirmed": true,
        "workspace": workspace, "scheduledAt": request.scheduled_at, "model": request.model,
        "effort": request.effort, "sessionId": previous.as_ref().map(LocalSessionId::as_str),
    })
    .to_string();
    // Child re-checks same-account auth, effective tool isolation, and quota
    // in the exact process that would send. An ambiguous receipt is final.
    let Some((success, output)) = run(
        bridge,
        cli,
        "ping-send",
        Some(input.as_bytes()),
        Duration::from_secs(55),
    ) else {
        return "delivery_unknown";
    };
    let Ok(output) = serde_json::from_slice::<Value>(&output) else {
        return "delivery_unknown";
    };
    match (success, output.get("status").and_then(Value::as_str)) {
        (true, Some("skipped_limit")) => "skipped_limit",
        (true, Some("delivered")) => {
            let Some(session) = output
                .get("sessionId")
                .and_then(Value::as_str)
                .and_then(LocalSessionId::parse)
            else {
                return "delivery_unknown";
            };
            if previous
                .as_ref()
                .is_some_and(|expected| expected != &session)
            {
                return "delivery_unknown";
            }
            if previous.is_none()
                && ledger
                    .bind_first_session(PingProvider::Claude, &selected, &session)
                    .is_err()
            {
                return "delivery_unknown";
            }
            "delivered"
        }
        _ => "delivery_unknown",
    }
}

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).map(PathBuf::from).collect();
    let mut input = Vec::new();
    let request = io::stdin()
        .take(4097)
        .read_to_end(&mut input)
        .ok()
        .filter(|size| *size <= 4096)
        .and_then(|_| serde_json::from_slice::<Request>(&input).ok());
    let status = match (args.as_slice(), request) {
        ([bridge, cli, work, ledger], Some(request)) => {
            dispatch(bridge, cli, work, ledger, request)
        }
        _ => "blocked_setup",
    };
    println!("{}", json!({"status":status}));
}
