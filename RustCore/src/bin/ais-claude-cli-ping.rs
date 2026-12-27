//! Guarded one-shot Claude Code ping; the app owns the schedule and consent.

use ai_session_tracker_core::{
    claude_cli::parse_ping_readiness,
    cli_child::{epoch_seconds as now, restricted_command, run_bounded},
    cli_ping::{
        ClaudeCredits, LocalSessionId, UsageGate, claude_attested_usage_gate, claude_quota_gate,
    },
    ping_ledger::{PingLedger, PingProvider, PingReservation},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    io::{self, Read},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::Duration,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    scheduled_at: i64,
    account_scope: String,
    confirmed_credits_off_for: Option<String>,
    acknowledged_live_ping: bool,
    model: String,
    #[serde(default)]
    chat_per_model: bool,
    effort: Option<String>,
    message: Option<String>,
}

fn ping_message(message: Option<&str>) -> Option<&str> {
    let value = message.unwrap_or(r#"Reply only "OK""#).trim();
    (!value.is_empty()
        && value.len() <= 512
        && !value.starts_with('/')
        && !value.chars().any(char::is_control))
    .then_some(value)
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
    let mut command = restricted_command(bridge);
    command.arg(mode).arg(cli).env("HOME", home);
    // The app supplies the macOS account name with its host HOME for
    // official-CLI Keychain access. Dropping USER at this second isolation
    // boundary makes a signed-in subscription appear unauthenticated.
    // Keep the narrow restricted environment; never forward auth/API keys.
    if let Some(user) = std::env::var_os("USER").filter(|value| !value.is_empty()) {
        command.env("USER", user);
    }
    if let Some(config) = std::env::var_os("CLAUDE_CONFIG_DIR") {
        let config = PathBuf::from(config);
        if !private_directory(&config)
            || std::env::var_os("HOME")
                .is_some_and(|home| config.starts_with(PathBuf::from(home).join(".claude")))
        {
            return None;
        }
        command.env("CLAUDE_CONFIG_DIR", config);
    }
    run_bounded(command, input, timeout, 4096)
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
    let Some(message) = ping_message(request.message.as_deref()) else {
        return "blocked_message";
    };
    let Some(selected) = LocalSessionId::parse(&request.account_scope) else {
        return "blocked_account";
    };
    let profile_mode = std::env::var_os("CLAUDE_CONFIG_DIR").is_some();
    let attestation = request
        .confirmed_credits_off_for
        .as_deref()
        .and_then(LocalSessionId::parse);
    if !profile_mode && attestation.as_ref() != Some(&selected) {
        return "blocked_billing";
    }
    if request.model.len() > 99
        || ![
            "claude-haiku-",
            "claude-sonnet-",
            "claude-opus-",
            "claude-fable-",
        ]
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
    let clock = now().unwrap_or(read_at);
    let gate = if profile_mode {
        claude_quota_gate(
            &readiness.usage,
            readiness.account_scope == selected,
            read_at,
            clock,
        )
    } else {
        claude_attested_usage_gate(
            &readiness.usage,
            &readiness.account_scope,
            &selected,
            attestation.as_ref(),
            ClaudeCredits::Unknown,
            read_at,
            clock,
        )
    };
    match gate {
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
    let chat_model = request.chat_per_model.then_some(request.model.as_str());
    let previous = match ledger.reserve(
        PingProvider::Claude,
        &selected,
        request.scheduled_at,
        chat_model,
    ) {
        Ok(PingReservation::Begin) => None,
        Ok(PingReservation::Resume(previous)) => Some(previous),
        Ok(PingReservation::AlreadyAttempted) => return "already_attempted",
        Ok(PingReservation::NeedsSessionRecovery) => return "blocked_session",
        Err(_) => return "blocked_storage",
    };
    let Some(workspace) = work.to_str() else {
        return "blocked_setup";
    };
    let mut input = json!({
        "accountScope": selected.as_str(),
        "workspace": workspace, "scheduledAt": request.scheduled_at, "model": request.model,
        "effort": request.effort, "message": message, "sessionId": previous.as_ref().map(LocalSessionId::as_str),
    });
    if !profile_mode {
        input["creditsOffConfirmed"] = json!(true);
    }
    let input = input.to_string();
    // Child re-checks same-account auth, effective tool isolation, and quota
    // in the exact process that would send. An ambiguous receipt is final.
    let Some((success, output)) = run(
        bridge,
        cli,
        if profile_mode {
            "ping-send-profile"
        } else {
            "ping-send"
        },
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
                    .bind_first_session(PingProvider::Claude, &selected, &session, chat_model)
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

#[cfg(test)]
mod message_tests {
    use super::ping_message;

    #[test]
    fn message_defaults_and_rejects_cli_commands_or_controls() {
        assert_eq!(ping_message(None), Some(r#"Reply only "OK""#));
        assert_eq!(ping_message(Some(" Reply READY. ")), Some("Reply READY."));
        assert_eq!(ping_message(Some(" /usage")), None);
        assert_eq!(ping_message(Some("First\nSecond")), None);
        assert_eq!(ping_message(Some(&"é".repeat(257))), None);
    }
}
