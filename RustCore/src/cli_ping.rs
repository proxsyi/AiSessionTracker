//! Strict inputs to the terminal ping transports. Preparing an invocation is
//! not permission to send. The caller still has to prove the executable,
//! account, allowance, tool isolation, and scheduled slot at dispatch time.

use crate::{Provider, Reading, Window, codex::GetAccountRateLimitsResponse};
use sha2::{Digest, Sha256};

#[derive(Clone, Eq, PartialEq)]
pub struct LocalSessionId(String);

impl std::fmt::Debug for LocalSessionId {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        output.write_str("LocalSessionId(<redacted>)")
    }
}

impl LocalSessionId {
    pub fn parse(value: &str) -> Option<Self> {
        let bytes = value.as_bytes();
        if bytes.len() != 36
            || bytes.iter().enumerate().any(|(i, b)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    *b != b'-'
                } else {
                    !b.is_ascii_hexdigit()
                }
            })
        {
            return None;
        }
        if bytes.iter().all(|b| matches!(*b, b'-' | b'0')) {
            return None;
        }
        Some(Self(value.to_ascii_lowercase()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Stable internal key derived from a provider account identifier. This
/// keeps raw account IDs out of app state and paths; it is not a credential
/// and should not be shown in UI or logs.
pub fn account_scope(provider: Provider, reported_id: &str) -> Option<LocalSessionId> {
    let namespace: &[u8] = match provider {
        Provider::Codex => b"session-pinger.codex.account.v1",
        Provider::Claude => b"session-pinger.claude.account.v1",
        _ => return None,
    };
    if reported_id.is_empty()
        || reported_id.len() > 256
        || reported_id.chars().any(char::is_control)
    {
        return None;
    }
    let mut hash = Sha256::new();
    hash.update(namespace);
    hash.update([0]);
    hash.update(reported_id.as_bytes());
    let bytes = hash.finalize()[..16].to_vec();
    let hex = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    LocalSessionId::parse(&format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    ))
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UsageGate {
    Ready,
    SkipLimitReached,
    BlockIdentity,
    BlockUnverified,
    BlockCreditsAvailable,
}

/// Return readiness only with matching account scope and current provider
/// proof of ordinary usage plus no credits balance. Percentages never
/// override a provider's ordinary usage block or an unknown billing state.
pub fn codex_usage_gate(
    payload: &GetAccountRateLimitsResponse,
    expected_scope: &str,
    read_at: i64,
    now: i64,
) -> UsageGate {
    if expected_scope.is_empty() || payload.account_id.as_deref() != Some(expected_scope) {
        return UsageGate::BlockIdentity;
    }
    if now
        .checked_sub(read_at)
        .is_none_or(|age| !(0..=60).contains(&age))
    {
        return UsageGate::BlockUnverified;
    }
    let windows = payload.quotas(read_at);
    if windows
        .iter()
        .any(|quota| quota.remaining_at(now, 60) == Reading::Known(0.0))
        || payload.rate_limits.limit_reached() == Some(true)
    {
        return UsageGate::SkipLimitReached;
    }
    let has_fresh = |window| {
        windows.iter().any(|q| {
            q.provider == Provider::Codex
                && q.window == window
                && matches!(q.remaining_at(now, 60), Reading::Known(p) if p > 0.0)
        })
    };
    if payload.ordinary_usage_allowed != Some(true)
        || !has_fresh(Window::Session)
        || !has_fresh(Window::Weekly)
    {
        return UsageGate::BlockUnverified;
    }
    match payload.rate_limits.credits.value() {
        Some(credits) if !credits.has_credits && !credits.unlimited => UsageGate::Ready,
        Some(credits) if credits.has_credits || credits.unlimited => {
            UsageGate::BlockCreditsAvailable
        }
        _ => UsageGate::BlockUnverified,
    }
}

/// Billing evidence independent of the usage percentage; unknown stays
/// unknown unless the exact account's owner explicitly confirms the setting.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClaudeCredits {
    DisabledByProvider,
    Available,
    Unknown,
}

/// Decide without touching the account or sending a prompt. A rate-limit
/// skip is neutral even where credits are enabled: the app opted not to use
/// them. Unknown credit settings or partial quota readings block other sends.
pub fn claude_usage_gate(
    usage: &crate::claude_cli::CliUsage,
    account_matches: bool,
    credits: ClaudeCredits,
    read_at: i64,
    now: i64,
) -> UsageGate {
    let quota = claude_quota_gate(usage, account_matches, read_at, now);
    if quota != UsageGate::Ready {
        return quota;
    }
    match credits {
        ClaudeCredits::DisabledByProvider => UsageGate::Ready,
        ClaudeCredits::Available => UsageGate::BlockCreditsAvailable,
        ClaudeCredits::Unknown => UsageGate::BlockUnverified,
    }
}

/// Validate matching identity and fresh included quota independently of
/// manual attestations. A live caller must still check provider credit flags
/// on the exact connection before transmitting a prompt.
pub fn claude_quota_gate(
    usage: &crate::claude_cli::CliUsage,
    account_matches: bool,
    read_at: i64,
    now: i64,
) -> UsageGate {
    if !account_matches {
        return UsageGate::BlockIdentity;
    }
    if now
        .checked_sub(read_at)
        .is_none_or(|age| !(0..=60).contains(&age))
    {
        return UsageGate::BlockUnverified;
    }
    let percent =
        |window: &Option<crate::claude_cli::Window>| window.as_ref().map(|w| w.used_percent);
    match (percent(&usage.session), percent(&usage.weekly)) {
        (Some(100), _) | (_, Some(100)) => return UsageGate::SkipLimitReached,
        (Some(0..=99), Some(0..=99)) => {}
        _ => return UsageGate::BlockUnverified,
    }
    UsageGate::Ready
}

/// Separate an owner's explicitly account-bound confirmation from the
/// provider's observed state. Unlike general permission to run, it cannot
/// transfer to a new account or override observed available credits.
pub fn claude_attested_usage_gate(
    usage: &crate::claude_cli::CliUsage,
    reported_account: &LocalSessionId,
    selected_account: &LocalSessionId,
    confirmed_credits_off_for: Option<&LocalSessionId>,
    observed_credits: ClaudeCredits,
    read_at: i64,
    now: i64,
) -> UsageGate {
    let account_matches = reported_account == selected_account;
    if observed_credits == ClaudeCredits::Unknown
        && confirmed_credits_off_for == Some(reported_account)
    {
        // The account-bound confirmation substitutes only for missing
        // billing evidence. Account match, freshness and quotas still apply.
        return claude_quota_gate(usage, account_matches, read_at, now);
    }
    claude_usage_gate(usage, account_matches, observed_credits, read_at, now)
}

/// Exact installed-runtime candidate profile compared with a loopback-only
/// catalog witness. A later version requires separate validation. The
/// model prompt is passed on stdin only, never embedded in arguments.
pub const VERIFIED_CODEX_VERSION: &str = "codex-cli 0.166.0";

pub fn codex_arguments(
    model: &str,
    effort: Option<&str>,
    session: Option<&LocalSessionId>,
) -> Option<Vec<String>> {
    if model.is_empty()
        || model.len() > 100
        || !model
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        || model.starts_with('-')
    {
        return None;
    }
    let allowed_effort = ["minimal", "low", "medium", "high", "xhigh"];
    if effort.is_some_and(|e| !allowed_effort.contains(&e)) {
        return None;
    }
    let mut args = [
        "exec",
        "--ignore-user-config",
        "--skip-git-repo-check",
        "--strict-config",
        "--sandbox",
        "read-only",
        "--json",
        "--model",
        model,
    ]
    .into_iter()
    .map(String::from)
    .collect::<Vec<_>>();
    for setting in [
        "model_provider=\"openai\"",
        "cli_auth_credentials_store=\"file\"",
        "approval_policy=\"never\"",
        "features.fast_mode=false",
        "service_tier=\"default\"",
        "web_search=\"disabled\"",
        "project_doc_max_bytes=0",
        "skills.include_instructions=false",
        "features.shell_tool=false",
        "features.multi_agent=false",
        "features.enable_mcp_apps=false",
        "features.goals=false",
        "features.view_image=false",
        "features.image_generation=false",
        "tools.experimental_request_user_input.enabled=false",
    ] {
        args.extend(["-c".to_owned(), setting.to_owned()]);
    }
    if let Some(effort) = effort {
        args.extend([
            "-c".to_owned(),
            format!("model_reasoning_effort=\"{effort}\""),
        ]);
    }
    if let Some(session) = session {
        args.extend(["resume".to_owned(), session.as_str().to_owned()]);
    }
    args.push("-".to_owned());
    Some(args)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn payload(used: u8, credits: Option<bool>, ordinary: bool) -> GetAccountRateLimitsResponse {
        let mut value = json!({
            "accountId":"fixture-scope", "ordinaryUsageAllowed":ordinary,
            "rateLimits":{"primary":{"usedPercent":used,"resetsAt":1300,"windowDurationMins":300},
                          "secondary":{"usedPercent":12,"resetsAt":3000,"windowDurationMins":10080}}
        });
        if let Some(credits) = credits {
            value["rateLimits"]["credits"] = json!({"hasCredits":credits,"unlimited":false});
        }
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn account_namespaces_are_stable_and_do_not_reuse_scopes() {
        let a = account_scope(Provider::Codex, "example-account").unwrap();
        assert_eq!(
            a,
            account_scope(Provider::Codex, "example-account").unwrap()
        );
        assert_ne!(
            a,
            account_scope(Provider::Codex, "different-account").unwrap()
        );
        assert_ne!(
            a,
            account_scope(Provider::Claude, "example-account").unwrap()
        );
        assert!(account_scope(Provider::Codex, "oops\n").is_none());
        assert!(account_scope(Provider::ChatGpt, "example-account").is_none());
    }

    #[test]
    fn pauses_or_skips_on_ambiguous_or_exhausted_provider_state() {
        let check =
            |p: &GetAccountRateLimitsResponse| codex_usage_gate(p, "fixture-scope", 1000, 1010);
        assert_eq!(
            check(&payload(100, Some(false), false)),
            UsageGate::SkipLimitReached
        );
        assert_eq!(
            check(&payload(20, Some(true), true)),
            UsageGate::BlockCreditsAvailable
        );
        assert_eq!(check(&payload(20, None, true)), UsageGate::BlockUnverified);
        assert_eq!(
            check(&payload(20, Some(false), false)),
            UsageGate::BlockUnverified
        );
        assert_eq!(check(&payload(20, Some(false), true)), UsageGate::Ready);
        assert_eq!(
            codex_usage_gate(&payload(20, Some(false), true), "other", 1000, 1010),
            UsageGate::BlockIdentity
        );
        assert_eq!(
            codex_usage_gate(&payload(20, Some(false), true), "fixture-scope", 1000, 1061),
            UsageGate::BlockUnverified
        );
    }

    #[test]
    fn claude_limit_exhaustion_is_quiet_but_usage_is_not_billing_proof() {
        let parse = |week: &str| {
            crate::claude_cli::parse(
            format!(r#"{{"schema":1,"windows":["Current session: 0% used","Current week (all models): {week}% used"]}}"#).as_bytes()
        ).unwrap()
        };
        let included = parse("50");
        assert_eq!(
            claude_usage_gate(&included, true, ClaudeCredits::Unknown, 100, 101),
            UsageGate::BlockUnverified
        );
        assert_eq!(
            claude_usage_gate(&included, true, ClaudeCredits::Available, 100, 101),
            UsageGate::BlockCreditsAvailable
        );
        assert_eq!(
            claude_usage_gate(
                &included,
                false,
                ClaudeCredits::DisabledByProvider,
                100,
                101
            ),
            UsageGate::BlockIdentity
        );
        assert_eq!(
            claude_usage_gate(&parse("100"), true, ClaudeCredits::Available, 100, 101),
            UsageGate::SkipLimitReached
        );
        assert_eq!(
            claude_usage_gate(&included, true, ClaudeCredits::DisabledByProvider, 100, 161),
            UsageGate::BlockUnverified
        );
        assert_eq!(
            claude_usage_gate(&included, true, ClaudeCredits::DisabledByProvider, 100, 101),
            UsageGate::Ready
        );
    }

    #[test]
    fn owner_credit_confirmation_is_bound_to_one_account_and_never_overrides_available_credits() {
        let usage = crate::claude_cli::parse(
            br#"{"schema":1,"windows":["Current session: 10% used","Current week (all models): 50% used"]}"#,
        ).unwrap();
        let selected = account_scope(Provider::Claude, "selected@example.com").unwrap();
        let other = account_scope(Provider::Claude, "other@example.com").unwrap();
        let gate = |reported, attestation, credit, now| {
            claude_attested_usage_gate(&usage, reported, &selected, attestation, credit, 100, now)
        };
        assert_eq!(
            gate(&selected, Some(&selected), ClaudeCredits::Unknown, 101),
            UsageGate::Ready
        );
        assert_eq!(
            gate(&other, Some(&selected), ClaudeCredits::Unknown, 101),
            UsageGate::BlockIdentity
        );
        assert_eq!(
            gate(&selected, Some(&other), ClaudeCredits::Unknown, 101),
            UsageGate::BlockUnverified
        );
        assert_eq!(
            gate(&selected, Some(&selected), ClaudeCredits::Available, 101),
            UsageGate::BlockCreditsAvailable
        );
        assert_eq!(
            gate(&selected, Some(&selected), ClaudeCredits::Unknown, 161),
            UsageGate::BlockUnverified
        );
    }

    #[test]
    fn exact_local_id_and_stdin_prompt_never_fall_back_to_another_conversation() {
        let id = LocalSessionId::parse("8E3177BA-D45D-4CED-8FFE-37183FB4E574").unwrap();
        assert!(LocalSessionId::parse("--last").is_none());
        assert!(LocalSessionId::parse("00000000-0000-0000-0000-000000000000").is_none());
        let args = codex_arguments("gpt-5.4", Some("low"), Some(&id)).unwrap();
        assert_eq!(
            &args[args.len() - 3..],
            ["resume", "8e3177ba-d45d-4ced-8ffe-37183fb4e574", "-"]
        );
        assert!(args.contains(&"--ignore-user-config".to_owned()));
        assert!(args.contains(&"features.fast_mode=false".to_owned()));
        assert!(args.contains(&"service_tier=\"default\"".to_owned()));
        assert!(!args.contains(&"--last".to_owned()));
        assert!(codex_arguments("--model", None, None).is_none());
        assert!(codex_arguments("gpt-5.4", Some("fast"), None).is_none());
    }
}
