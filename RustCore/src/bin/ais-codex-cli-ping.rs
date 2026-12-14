//! One guarded Codex terminal ping. The host owns scheduling.
//! Input is bounded JSON on stdin; the CLI prompt is never passed on argv.

use ai_session_tracker_core::cli_ping::{
    LocalSessionId, UsageGate, VERIFIED_CODEX_VERSION, account_scope, codex_arguments,
    codex_usage_gate,
};
use ai_session_tracker_core::ping_ledger::{PingLedger, PingProvider, PingReservation};
use ai_session_tracker_core::process::fetch_rate_limits_json_with_codex_home;
use ai_session_tracker_core::{Provider, codex::GetAccountRateLimitsResponse};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    io::{self, Read, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    model: String,
    effort: Option<String>,
    account_scope: String,
    scheduled_at: i64,
    acknowledged_live_ping: bool,
    message: Option<String>,
}

struct RunningChild(Child);

impl Drop for RunningChild {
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

fn command(cli: &Path, profile: &Path) -> Command {
    let mut command = Command::new(cli);
    command
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin")
        .env("CODEX_HOME", profile)
        .stderr(Stdio::null());
    if let Some(home) = std::env::var_os("HOME") {
        command.env("HOME", home);
    }
    command
}

/// Read bounded output even if the peer does not exit, and reap on timeout.
fn run(
    cli: &Path,
    profile: &Path,
    args: &[String],
    stdin: Option<&[u8]>,
    cwd: Option<&Path>,
    timeout: Duration,
) -> Option<(bool, Vec<u8>)> {
    let mut cmd = command(cli, profile);
    cmd.args(args)
        .stdout(Stdio::piped())
        .stdin(if stdin.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        });
    if let Some(cwd) = cwd {
        cmd.current_dir(cwd);
    }
    let mut child = RunningChild(cmd.spawn().ok()?);
    let mut stdout = child.0.stdout.take()?.take(262_145);
    let (writer, reader) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = stdout.read_to_end(&mut bytes).ok().map(|_| bytes);
        let _ = writer.send(result);
    });
    if let Some(stdin) = stdin {
        child.0.stdin.take()?.write_all(stdin).ok()?;
    }
    let deadline = Instant::now() + timeout;
    let bytes = reader
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .ok()??;
    if bytes.len() > 262_144 {
        return None;
    }
    loop {
        if let Some(status) = child.0.try_wait().ok()? {
            return Some((status.success(), bytes));
        }
        if Instant::now() >= deadline {
            return None;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

fn completion(bytes: &[u8], expected: Option<&LocalSessionId>) -> Option<LocalSessionId> {
    let mut reported = None;
    let mut done = false;
    let mut answered = false;
    let mut started = false;
    for line in std::str::from_utf8(bytes).ok()?.lines() {
        if done {
            return None;
        }
        let row = serde_json::from_str::<Value>(line).ok()?;
        match row.get("type")?.as_str()? {
            "thread.started" => {
                let id = LocalSessionId::parse(row.get("thread_id")?.as_str()?)?;
                if reported.is_some() || expected.is_some_and(|expected| *expected != id) {
                    return None;
                }
                reported = Some(id);
            }
            event @ ("item.started" | "item.updated" | "item.completed") => {
                if !started {
                    return None;
                }
                match row.pointer("/item/type").and_then(Value::as_str) {
                    Some("reasoning") => {}
                    Some("agent_message") => {
                        if event == "item.completed" {
                            answered |= row
                                .pointer("/item/text")
                                .and_then(Value::as_str)
                                .is_some_and(|text| !text.trim().is_empty());
                        }
                    }
                    _ => return None,
                }
            }
            "turn.completed" if started => done = true,
            "turn.started" if !started && reported.is_some() => started = true,
            // An unexpected event cannot justify a blind retry.
            _ => return None,
        }
    }
    if done && answered { reported } else { None }
}

fn ping_message(value: Option<&str>) -> Option<String> {
    let value = value.unwrap_or("Reply only OK.").trim();
    if value.is_empty()
        || value.len() > 1600
        || value.chars().any(|ch| ch.is_control() && ch != '\n')
        || value.lines().any(|line| line.trim_start().starts_with('/'))
    {
        return None;
    }
    Some(format!("{value}\n"))
}

fn inspect(
    cli: &Path,
    profile: &Path,
) -> Result<(GetAccountRateLimitsResponse, LocalSessionId), &'static str> {
    if !cli.is_absolute() || cli.file_name().and_then(|name| name.to_str()) != Some("codex") {
        return Err("blocked_setup");
    }
    let fetched = fetch_rate_limits_json_with_codex_home(
        cli,
        &[
            "app-server".to_owned(),
            "-c".to_owned(),
            "cli_auth_credentials_store=\"file\"".to_owned(),
            "-c".to_owned(),
            "model_provider=\"openai\"".to_owned(),
        ],
        Duration::from_secs(12),
        "session-tracker",
        "1.0",
        profile,
    )
    .map_err(|_| "blocked_preflight")?;
    if !fetched.account.subscription_included() {
        return Err("blocked_billing");
    }
    let usage = GetAccountRateLimitsResponse::from_json(&fetched.rate_limits_json)
        .map_err(|_| "blocked_preflight")?;
    let scope = usage
        .account_id
        .as_deref()
        .and_then(|id| account_scope(Provider::Codex, id))
        .ok_or("blocked_account")?;
    Ok((usage, scope))
}

fn inspect_result(cli: &Path, profile: &Path) -> Value {
    match inspect(cli, profile) {
        Ok((usage, scope)) => {
            let Some(read_at) = now() else {
                return json!({"status":"blocked_preflight"});
            };
            let Some(reported) = usage.account_id.as_deref() else {
                return json!({"status":"blocked_account"});
            };
            let status = match codex_usage_gate(&usage, reported, read_at, read_at) {
                UsageGate::Ready => local_ping_preflight(cli, profile, Some(profile))
                    .err()
                    .unwrap_or("ready"),
                UsageGate::SkipLimitReached => "skipped_limit",
                UsageGate::BlockIdentity => "blocked_account",
                UsageGate::BlockCreditsAvailable => "blocked_billing",
                UsageGate::BlockUnverified => "blocked_preflight",
            };
            json!({"status":status, "accountScope": scope.as_str()})
        }
        Err(status) => json!({"status":status}),
    }
}

/// The native CLI still appends a global AGENTS file to model prompts
/// even with --ignore-user-config and project_doc_max_bytes=0. It may
/// contain unrelated private instructions and is never needed here.
/// Test presence only; do not open, move, or rewrite either file.
fn instructions_are_absent(profile: &Path) -> bool {
    profile.is_absolute()
        && ["AGENTS.override.md", "AGENTS.md"].iter().all(|name| {
            matches!(profile.join(name).symlink_metadata(),
            Err(error) if error.kind() == io::ErrorKind::NotFound)
        })
}

/// Only the app's explicit, private profile can be used to inspect or send
/// through the ping runner. A missing or invalid profile never uses ~/.codex.
fn private_profile(path: PathBuf) -> Option<PathBuf> {
    if !path.is_absolute()
        || path.canonicalize().ok().as_ref() != Some(&path)
        || !path
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir() && m.permissions().mode() & 0o777 == 0o700)
    {
        return None;
    }
    Some(path)
}

/// A ready preview must pass the same local safeguards as dispatch. Keep
/// quota evaluation first so an exhausted account still skips quietly.
fn local_ping_preflight(
    cli: &Path,
    profile: &Path,
    cwd: Option<&Path>,
) -> Result<(), &'static str> {
    let Some((true, version)) = run(
        cli,
        profile,
        &["--version".to_owned()],
        None,
        cwd,
        Duration::from_secs(3),
    ) else {
        return Err("blocked_version");
    };
    if std::str::from_utf8(&version).ok().map(str::trim) != Some(VERIFIED_CODEX_VERSION) {
        return Err("blocked_version");
    }
    // Managed settings can alter effective tool options. Never override them.
    for file in [
        "/etc/codex/managed_config.toml",
        "/etc/codex/requirements.toml",
        "/etc/codex/config.toml",
    ] {
        if !matches!(Path::new(file).symlink_metadata(), Err(error) if error.kind() == io::ErrorKind::NotFound)
        {
            return Err("blocked_managed_config");
        }
    }
    if !instructions_are_absent(profile) {
        return Err("blocked_instructions");
    }
    Ok(())
}

fn dispatch(
    cli: PathBuf,
    profile: &Path,
    cwd: PathBuf,
    ledger_path: PathBuf,
    request: Request,
) -> (&'static str, Option<LocalSessionId>) {
    if !request.acknowledged_live_ping
        || !cli.is_absolute()
        || cli.file_name().and_then(|name| name.to_str()) != Some("codex")
        || !cwd.is_absolute()
        || !cwd.is_dir()
        || cwd.join(".git").exists()
        || cwd.join(".codex").exists()
        || cwd.join("AGENTS.md").exists()
    {
        return ("blocked_setup", None);
    }
    let Some(message) = ping_message(request.message.as_deref()) else {
        return ("blocked_message", None);
    };
    let Some(scope) = LocalSessionId::parse(&request.account_scope) else {
        return ("blocked_account", None);
    };
    let Some(time) = now() else {
        return ("blocked_schedule", None);
    };
    if !time
        .checked_sub(request.scheduled_at)
        .is_some_and(|age| (0..=120).contains(&age))
    {
        return ("blocked_schedule", None);
    }
    if codex_arguments(&request.model, request.effort.as_deref(), None).is_none() {
        return ("blocked_model", None);
    }
    let Ok(ledger) = PingLedger::open(&ledger_path) else {
        return ("blocked_storage", None);
    };
    let (usage, reported_scope) = match inspect(&cli, profile) {
        Ok(pair) => pair,
        Err(reason) => return (reason, None),
    };
    if reported_scope != scope {
        return ("blocked_account", None);
    };
    let Some(reported) = usage.account_id.as_deref() else {
        return ("blocked_account", None);
    };
    let Some(read_at) = now() else {
        return ("blocked_preflight", None);
    };
    match codex_usage_gate(&usage, reported, read_at, now().unwrap_or(read_at)) {
        UsageGate::Ready => {}
        UsageGate::SkipLimitReached => return ("skipped_limit", None),
        UsageGate::BlockIdentity => return ("blocked_account", None),
        UsageGate::BlockCreditsAvailable => return ("blocked_billing", None),
        UsageGate::BlockUnverified => return ("blocked_preflight", None),
    }
    if let Err(reason) = local_ping_preflight(&cli, profile, Some(&cwd)) {
        return (reason, None);
    }
    let chosen = match ledger.reserve(PingProvider::Codex, &scope, request.scheduled_at) {
        Ok(PingReservation::Begin) => None,
        Ok(PingReservation::Resume(session)) => Some(session),
        Ok(PingReservation::AlreadyAttempted) => return ("already_attempted", None),
        Ok(PingReservation::NeedsSessionRecovery) => return ("blocked_session", None),
        Err(_) => return ("blocked_storage", None),
    };
    let Some(args) = codex_arguments(&request.model, request.effort.as_deref(), chosen.as_ref())
    else {
        return ("blocked_model", None);
    };
    // The durable slot has already been consumed. Never repeat on an
    // ambiguous reply or if writing the initial local chat receipt fails.
    let Some((true, output)) = run(
        &cli,
        profile,
        &args,
        Some(message.as_bytes()),
        Some(&cwd),
        Duration::from_secs(45),
    ) else {
        return ("delivery_unknown", None);
    };
    match completion(&output, chosen.as_ref()) {
        Some(id) => {
            if chosen.is_none()
                && ledger
                    .bind_first_session(PingProvider::Codex, &scope, &id)
                    .is_err()
            {
                return ("delivery_unknown", None);
            }
            ("delivered", Some(id))
        }
        None => ("delivery_unknown", None),
    }
}

fn main() {
    let args = std::env::args_os().skip(1).collect::<Vec<_>>();
    let Some(profile) = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .and_then(private_profile)
    else {
        println!("{}", json!({"status":"blocked_setup"}));
        return;
    };
    if let [mode, cli] = args.as_slice()
        && mode == "--inspect"
    {
        println!("{}", inspect_result(Path::new(cli), &profile));
        return;
    }
    let mut bytes = Vec::new();
    let request = io::stdin()
        .take(4097)
        .read_to_end(&mut bytes)
        .ok()
        .filter(|&count| count <= 4096)
        .and_then(|_| serde_json::from_slice::<Request>(&bytes).ok());
    let result = match (args.as_slice(), request) {
        ([cli, cwd, ledger], Some(request)) => dispatch(
            PathBuf::from(cli),
            &profile,
            PathBuf::from(cwd),
            PathBuf::from(ledger),
            request,
        ),
        _ => ("blocked_setup", None),
    };
    println!(
        "{}",
        json!({"status":result.0, "sessionId":result.1.as_ref().map(LocalSessionId::as_str)})
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(id: &str) -> String {
        format!(
            "{}\n{}\n{}\n{}\n{}\n",
            json!({"type":"thread.started","thread_id":id}),
            json!({"type":"turn.started"}),
            json!({"type":"item.completed","item":{"type":"reasoning","text":"..."} }),
            json!({"type":"item.completed","item":{"type":"agent_message","text":"OK"}}),
            json!({"type":"turn.completed"})
        )
    }

    #[test]
    fn global_codex_instructions_block_transport_without_editing_the_file() {
        let workspace =
            std::env::temp_dir().join(format!("ping-instructions-test-{}", std::process::id()));
        std::fs::create_dir_all(&workspace).unwrap();
        assert!(instructions_are_absent(&workspace));
        let path = workspace.join("AGENTS.md");
        std::fs::write(&path, "private test fixture").unwrap();
        assert!(!instructions_are_absent(&workspace));
        assert_eq!(
            std::fs::read_to_string(path).unwrap(),
            "private test fixture"
        );
        std::fs::remove_dir_all(workspace).unwrap();
    }

    #[test]
    fn permits_custom_plain_text_but_not_local_slash_commands() {
        assert_eq!(
            ping_message(Some(" Say hello. ")).as_deref(),
            Some("Say hello.\n")
        );
        assert!(ping_message(Some("Say hello.\n  /usage")).is_none());
        assert!(ping_message(Some(&"x".repeat(1601))).is_none());
    }

    #[test]
    fn confirms_only_the_expected_local_conversation_and_a_completed_reply() {
        let a = LocalSessionId::parse("8e3177ba-d45d-4ced-8ffe-37183fb4e574").unwrap();
        let b = LocalSessionId::parse("8e3177ba-d45d-4ced-8ffe-37183fb4e575").unwrap();
        assert_eq!(
            completion(sample(a.as_str()).as_bytes(), Some(&a)),
            Some(a.clone())
        );
        assert!(completion(sample(a.as_str()).as_bytes(), Some(&b)).is_none());
        assert!(completion(b"{\"type\":\"turn.completed\"}", None).is_none());
        let extra = format!(
            "{}{}",
            sample(a.as_str()),
            json!({"type":"item.started","item":{"type":"command_execution"}})
        );
        assert!(completion(extra.as_bytes(), Some(&a)).is_none());
    }
}
