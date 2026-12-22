//! `ais-codex-transport` — one-shot Codex app-server rate-limits read.
//!
//! Usage: `ais-codex-transport <executable> <timeout_secs> [executable args...]`
//!    or `ais-codex-transport --models <executable> <timeout_secs> [args...]`
//!       (auth-gated paginated model/list; prints the versioned
//!        typed catalog result — Rust owns validation/normalization)
//!    or `ais-codex-transport --allowance <executable> [args...]`
//!       (stdin: bounded typed JSON {expectedAccountScope,
//!        timeoutSecs} — the selected account id never appears in
//!        argv; explicit read-only typed allowance envelope; bound
//!        snapshots require the response-reported account to match
//!        the selected scope, identity-less responses stay
//!        session-only with no scope — not yet wired to the app)
//!    or `ais-codex-transport --observe-account <executable> [args...]`
//!       (stdin: {timeoutSecs}; prints the live account id plus its
//!        human-readable identity labeled UNCONFIRMED — never a scope)
//!    or `ais-codex-transport --read-profile-identity <executable> [args...]`
//!       (same read-only observation, but requires an explicit private,
//!        canonical CODEX_HOME; never uses the default CLI home)
//!    or `ais-codex-transport --device-code-login <executable> <timeout_secs> [args...]`
//!       (persistent event stream; requires explicit isolated CODEX_HOME;
//!        retains one session through login completion and verifies the account)
//!    or `ais-codex-transport --confirm-pin` (stdin: every shown
//!        field plus humanConfirmed:true; pure, no child process;
//!        prints the confirmed pin to use as expectedAccountScope)
//!    or `ais-codex-transport --plan` (plan JSON on stdin, plan JSON
//!    on stdout; no child process, no provider contact).
//!
//! One-shot reads print their result on stdout and exit 0. The
//! interactive login mode emits one JSON event per line, then exits 0
//! after verified completion. Failures print a redacted one-line error
//! to stderr and exit nonzero. The child app-server is spawned with a
//! cleared environment (see `process` module) — no API-key billing fallback.
//!
//! This helper is the real build boundary between the Swift shell
//! and the Rust transport: the app build copies it into
//! `Contents/Resources` next to the wake helper. It is NOT yet wired
//! into the production usage refresh path; offline parity must be
//! proven first (Swift bridge test).

use ai_session_tracker_core::account_pin::{PinConfirmation, confirm_account_pin};
use ai_session_tracker_core::discovery::{ModelListPage, complete_catalog_result};
use ai_session_tracker_core::picker::{
    Billing, CatalogModel, EffortSupport, PinnedChoice, UsageEvidence,
};
use ai_session_tracker_core::ping::{PingPlan, plan_ping_for_provider};
use ai_session_tracker_core::process::{
    fetch_codex_allowance, fetch_codex_allowance_with_codex_home, fetch_model_catalog_json,
    fetch_rate_limits_json, observe_codex_account,
};
use ai_session_tracker_core::{Provenance, Provider, Quota, Window};
use serde::Deserialize;
use std::io::Read;
use std::path::PathBuf;
use std::time::Duration;

/// Bounded plan-input JSON (mirrors the documented stdin shapes in
/// `run_plan`). Unknown provider/window/billing strings are errors,
/// never guesses.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PlanInput {
    /// Target provider ("claude"/"codex"); absent = legacy Codex input.
    provider: Option<String>,
    now_unix: i64,
    max_age_secs: u64,
    #[serde(default)]
    quotas: Vec<QuotaInput>,
    /// Raw Claude Code status-line JSON. When present, quotas derive
    /// from the Rust status-line adapter (`RateLimits::quotas`,
    /// observed at its acquisition time) instead of the `quotas` array.
    claude_status_line_json: Option<String>,
    claude_status_line_observed_at_unix: Option<i64>,
    catalog: Vec<CatalogInput>,
    route: String,
    pinned: Option<PinnedInput>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QuotaInput {
    provider: String,
    window: String,
    remaining_percent: Option<f64>,
    observed_at_unix: i64,
    resets_at_unix: Option<i64>,
    provenance: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogInput {
    slug: String,
    title: String,
    route: String,
    effort_support: EffortSupportInput,
    #[serde(default)]
    uses_reasoning: bool,
    evidence: EvidenceInput,
    billing: String,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum EffortSupportInput {
    Known { efforts: Vec<String> },
    Unknown,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum EvidenceInput {
    VerifiedWeight { value: f64 },
    TierRank { value: i32 },
    None,
}

#[derive(Deserialize)]
struct PinnedInput {
    slug: String,
    effort: Option<String>,
}

fn parse_provider(s: &str) -> Result<Provider, String> {
    match s {
        "claude" => Ok(Provider::Claude),
        "codex" => Ok(Provider::Codex),
        "chatgpt" => Ok(Provider::ChatGpt),
        "dot" => Ok(Provider::Dot),
        _ => Err("unknown provider".to_owned()),
    }
}

fn parse_window(s: &str) -> Result<Window, String> {
    match s {
        "session" => Ok(Window::Session),
        "weekly" => Ok(Window::Weekly),
        "model" => Ok(Window::Model),
        "feature" => Ok(Window::Feature),
        "codeReview" => Ok(Window::CodeReview),
        _ => Err("unknown window".to_owned()),
    }
}

fn parse_provenance(s: &str) -> Result<Provenance, String> {
    match s {
        "reported" => Ok(Provenance::Reported),
        "derived" => Ok(Provenance::Derived),
        _ => Err("unknown provenance".to_owned()),
    }
}

fn parse_billing(s: &str) -> Result<Billing, String> {
    match s {
        "included" => Ok(Billing::Included),
        "paidOnly" => Ok(Billing::PaidOnly),
        "unknown" => Ok(Billing::Unknown),
        _ => Err("unknown billing".to_owned()),
    }
}

/// Compute one scheduled-ping plan from stdin JSON. Pure:
/// quota gate (fresh 0% session/weekly → quiet skip) runs before
/// picker resolution; pinned choices resolve exactly or not at all
/// (no silent substitution, no paid fallback).
fn run_plan(input_json: &str) -> Result<serde_json::Value, String> {
    let input: PlanInput =
        serde_json::from_str(input_json).map_err(|_| "invalid plan input".to_owned())?;
    let provider = match &input.provider {
        Some(name) => parse_provider(name)?,
        None => Provider::Codex,
    };
    let quotas = if let Some(status_line) = &input.claude_status_line_json {
        if provider != Provider::Claude || !input.quotas.is_empty() {
            return Err("invalid plan input".to_owned());
        }
        let observed_at = input
            .claude_status_line_observed_at_unix
            .filter(|observed| {
                *observed <= input.now_unix
                    && input.now_unix.abs_diff(*observed) <= input.max_age_secs
            })
            .ok_or_else(|| "invalid plan input".to_owned())?;
        ai_session_tracker_core::claude::RateLimits::from_status_line_json(status_line)
            .map(|limits| limits.quotas(observed_at))
            .ok_or_else(|| "invalid plan input".to_owned())?
    } else {
        let mut quotas = Vec::with_capacity(input.quotas.len());
        for q in &input.quotas {
            quotas.push(Quota {
                provider: parse_provider(&q.provider)?,
                window: parse_window(&q.window)?,
                remaining_percent: q.remaining_percent,
                observed_at_unix: q.observed_at_unix,
                resets_at_unix: q.resets_at_unix,
                provenance: parse_provenance(&q.provenance)?,
            });
        }
        quotas
    };
    let mut catalog = Vec::with_capacity(input.catalog.len());
    for m in &input.catalog {
        catalog.push(CatalogModel {
            slug: m.slug.clone(),
            title: m.title.clone(),
            route: m.route.clone(),
            efforts: match &m.effort_support {
                EffortSupportInput::Known { efforts } => EffortSupport::Known(efforts.clone()),
                EffortSupportInput::Unknown => EffortSupport::Unknown,
            },
            uses_reasoning: m.uses_reasoning,
            evidence: match &m.evidence {
                EvidenceInput::VerifiedWeight { value } => UsageEvidence::VerifiedWeight(*value),
                EvidenceInput::TierRank { value } => UsageEvidence::TierRank(*value),
                EvidenceInput::None => UsageEvidence::None,
            },
            billing: parse_billing(&m.billing)?,
        });
    }
    let pinned = input.pinned.as_ref().map(|p| PinnedChoice {
        slug: p.slug.clone(),
        effort: p.effort.clone(),
    });
    Ok(
        match plan_ping_for_provider(
            provider,
            quotas,
            input.now_unix,
            input.max_age_secs,
            &catalog,
            &input.route,
            pinned.as_ref(),
        ) {
            PingPlan::Send { slug, effort } => serde_json::json!({
                "kind": "send", "slug": slug, "effort": effort,
            }),
            PingPlan::SkipQuotaExhausted => serde_json::json!({"kind": "skipQuotaExhausted"}),
            PingPlan::CannotSend(reason) => serde_json::json!({
                "kind": "cannotSend", "reason": format!("{reason:?}"),
            }),
            PingPlan::UnsupportedProvider => serde_json::json!({"kind": "unsupportedProvider"}),
        },
    )
}

/// Render the `--models` typed result from already-validated page
/// JSON. Rust owns validation/normalization (`complete_catalog_result`);
/// Swift only decodes this versioned shape. Any normalization failure
/// is an error (helper exits 1, Swift retains last-known rows) —
/// never a partial or guessed catalog. Error strings are fixed and
/// carry no provider payload.
fn render_models_output(
    plan_type: &str,
    usage_based_billing: bool,
    pages_json: &[String],
) -> Result<String, String> {
    let mut pages = Vec::with_capacity(pages_json.len());
    for page in pages_json {
        pages.push(
            serde_json::from_str::<ModelListPage>(page)
                .map_err(|_| "internal: unreadable catalog payload".to_string())?,
        );
    }
    let catalog =
        complete_catalog_result(&pages).map_err(|error| format!("invalid catalog: {error}"))?;
    Ok(serde_json::json!({
        "verifiedAccount": {
            "planType": plan_type,
            "usageBasedBilling": usage_based_billing,
        },
        "catalog": serde_json::to_value(catalog).map_err(|_| "internal: unreadable catalog payload".to_string())?,
    })
    .to_string())
}

/// Read all of stdin up to `max` bytes; `None` on error or overflow.
fn read_bounded_stdin(max: usize) -> Option<String> {
    let mut raw = String::new();
    let read = std::io::stdin()
        .take((max + 1) as u64)
        .read_to_string(&mut raw);
    (read.is_ok() && raw.len() <= max).then_some(raw)
}

fn now_unix() -> Option<i64> {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| i64::try_from(elapsed.as_secs()).ok())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(String::as_str) == Some("--plan") {
        let mut input = String::new();
        const MAX_PLAN_BYTES: usize = 1 << 20;
        if std::io::stdin()
            .take((MAX_PLAN_BYTES + 1) as u64)
            .read_to_string(&mut input)
            .is_err()
            || input.len() > MAX_PLAN_BYTES
        {
            eprintln!("invalid plan input");
            std::process::exit(1);
        }
        match run_plan(&input) {
            Ok(plan) => println!("{plan}"),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    if args.get(1).map(String::as_str) == Some("--allowance") {
        // Explicit read-only helper command. The selected account
        // scope and timeout arrive ONLY as bounded typed JSON on
        // stdin — never in argv (visible to other processes) —
        // and are fully validated before anything is spawned.
        if args.len() < 3 {
            eprintln!("usage: ais-codex-transport --allowance <executable> [args...]");
            std::process::exit(2);
        }
        const MAX_ALLOWANCE_INPUT_BYTES: usize = 64 * 1024;
        const MIN_TIMEOUT_SECS: u64 = 1;
        const MAX_TIMEOUT_SECS: u64 = 300;
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct AllowanceInput {
            expected_account_scope: String,
            expected_seat_hash: Option<String>,
            timeout_secs: u64,
        }
        let mut raw = String::new();
        if std::io::stdin()
            .take((MAX_ALLOWANCE_INPUT_BYTES + 1) as u64)
            .read_to_string(&mut raw)
            .is_err()
            || raw.len() > MAX_ALLOWANCE_INPUT_BYTES
        {
            eprintln!("invalid allowance input");
            std::process::exit(2);
        }
        let input: AllowanceInput = match serde_json::from_str(&raw) {
            Ok(input) => input,
            Err(_) => {
                // Fixed message only: never echo input (it carries
                // the selected account scope).
                eprintln!("invalid allowance input");
                std::process::exit(2);
            }
        };
        let expected_account_scope = input.expected_account_scope.trim();
        if expected_account_scope.is_empty()
            || !(MIN_TIMEOUT_SECS..=MAX_TIMEOUT_SECS).contains(&input.timeout_secs)
        {
            eprintln!("invalid allowance input");
            std::process::exit(2);
        }
        let executable = PathBuf::from(&args[2]);
        let child_args = &args[3..];
        let clock = || {
            // Evaluated at reply receipt inside the read.
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .ok()
                .and_then(|elapsed| i64::try_from(elapsed.as_secs()).ok())
        };
        let result = if let Some(codex_home) = std::env::var_os("CODEX_HOME").map(PathBuf::from) {
            if let Some(hash) = input.expected_seat_hash.as_deref() {
                ai_session_tracker_core::process::fetch_codex_seat_allowance_with_codex_home(
                    &executable,
                    child_args,
                    Duration::from_secs(input.timeout_secs),
                    ai_session_tracker_core::process::AllowanceClientIdentity {
                        name: env!("CARGO_PKG_NAME"),
                        version: env!("CARGO_PKG_VERSION"),
                    },
                    expected_account_scope,
                    hash,
                    clock,
                    &codex_home,
                )
            } else {
                fetch_codex_allowance_with_codex_home(
                    &executable,
                    child_args,
                    Duration::from_secs(input.timeout_secs),
                    ai_session_tracker_core::process::AllowanceClientIdentity {
                        name: env!("CARGO_PKG_NAME"),
                        version: env!("CARGO_PKG_VERSION"),
                    },
                    expected_account_scope,
                    clock,
                    &codex_home,
                )
            }
        } else {
            if input.expected_seat_hash.is_some() {
                eprintln!("isolated Codex profile required");
                std::process::exit(2);
            }
            fetch_codex_allowance(
                &executable,
                child_args,
                Duration::from_secs(input.timeout_secs),
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION"),
                expected_account_scope,
                clock,
            )
        };
        match result {
            Ok(read) => println!("{}", read.envelope()),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    let reads_profile_identity = args.get(1).map(String::as_str) == Some("--read-profile-identity");
    if reads_profile_identity || args.get(1).map(String::as_str) == Some("--observe-account") {
        // Observation only: reads the live account's id (unscoped)
        // and human-readable identity and prints them labeled
        // unconfirmed. Takes no scope and never produces a trusted
        // one. Timeout arrives only as bounded typed JSON on stdin.
        if args.len() < 3 {
            eprintln!("missing account observation executable");
            std::process::exit(2);
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct ObserveInput {
            timeout_secs: u64,
        }
        let Some(raw) = read_bounded_stdin(64 * 1024) else {
            eprintln!("invalid observe input");
            std::process::exit(2);
        };
        let input: ObserveInput = match serde_json::from_str::<ObserveInput>(&raw) {
            Ok(input) if (1..=300).contains(&input.timeout_secs) => input,
            _ => {
                eprintln!("invalid observe input");
                std::process::exit(2);
            }
        };
        let profile_home = std::env::var_os("CODEX_HOME").map(PathBuf::from);
        if reads_profile_identity {
            use std::os::unix::fs::PermissionsExt;
            let private_home = profile_home.as_ref().is_some_and(|home| {
                home.is_absolute()
                    && home
                        .canonicalize()
                        .is_ok_and(|canonical| canonical == *home)
                    && home.metadata().is_ok_and(|metadata| {
                        metadata.is_dir() && metadata.permissions().mode() & 0o777 == 0o700
                    })
            });
            if !private_home {
                eprintln!("profile identity read requires a private explicit CODEX_HOME");
                std::process::exit(2);
            }
        }
        let result = if let Some(home) = profile_home {
            ai_session_tracker_core::process::observe_codex_account_with_codex_home(
                &PathBuf::from(&args[2]),
                &args[3..],
                Duration::from_secs(input.timeout_secs),
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION"),
                now_unix,
                &home,
            )
        } else {
            observe_codex_account(
                &PathBuf::from(&args[2]),
                &args[3..],
                Duration::from_secs(input.timeout_secs),
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION"),
                now_unix,
            )
        };
        match result {
            Ok(observation) => println!("{}", observation.envelope()),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    if args.get(1).map(String::as_str) == Some("--confirm-pin") {
        // Pure: no child process, no provider contact. Stdin must
        // repeat every field the human was shown plus
        // `humanConfirmed: true`; anything less exits non-zero.
        let Some(raw) = read_bounded_stdin(64 * 1024) else {
            eprintln!("invalid pin input");
            std::process::exit(2);
        };
        let confirmation: PinConfirmation = match serde_json::from_str(&raw) {
            Ok(confirmation) => confirmation,
            Err(_) => {
                eprintln!("invalid pin input");
                std::process::exit(2);
            }
        };
        let Some(confirmed_at) = now_unix() else {
            eprintln!("clock unavailable");
            std::process::exit(1);
        };
        match confirm_account_pin(&confirmation, confirmed_at) {
            Ok(pin) => println!("{}", pin.envelope()),
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    let login_mode = args.get(1).map(String::as_str);
    let preview_identity_login = login_mode == Some("--preview-device-code-login");
    if preview_identity_login || login_mode == Some("--device-code-login") {
        // Interactive, persistent login: this process emits the validated
        // user code immediately, retains the same app-server session until
        // account/login/completed, then verifies the resulting account.
        // The preview-only variant also pairs account/read identity with an
        // unscoped rate-limits account id for explicit human confirmation.
        // CODEX_HOME is mandatory so neither route touches the host profile.
        use std::io::Write;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        if args.len() < 4 {
            eprintln!(
                "usage: ais-codex-transport --device-code-login <executable> <timeout_secs> [args...]"
            );
            std::process::exit(2);
        }
        let Some(codex_home) = std::env::var_os("CODEX_HOME").map(PathBuf::from) else {
            eprintln!("isolated Codex profile required");
            std::process::exit(2);
        };
        let timeout_secs = args[3]
            .parse::<u64>()
            .ok()
            .filter(|value| (1..=900).contains(value));
        let Some(timeout_secs) = timeout_secs else {
            eprintln!("invalid device-code login timeout");
            std::process::exit(2);
        };
        let cancellation = Arc::new(AtomicBool::new(false));
        let input_cancellation = Arc::clone(&cancellation);
        std::thread::spawn(move || {
            use std::io::BufRead;
            let mut command = String::new();
            let _ = std::io::stdin().lock().read_line(&mut command);
            // The helper's stdin is a one-command control channel. Any
            // input or EOF cancels; it is never forwarded to the provider.
            input_cancellation.store(true, Ordering::SeqCst);
        });

        let executable = PathBuf::from(&args[2]);
        let (mut session, login_id) =
            match ai_session_tracker_core::process::begin_codex_device_code_login_with_codex_home_and_cancel(
                &executable,
                &args[4..],
                Duration::from_secs(timeout_secs),
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION"),
                &codex_home,
                Some(Arc::clone(&cancellation)),
            ) {
                Ok((session, login)) => {
                    let event = serde_json::json!({
                        "event": "loginStarted",
                        "userCode": login.user_code,
                        "verificationUrl": login.verification_url,
                    });
                    let mut stdout = std::io::stdout().lock();
                    let encoded = serde_json::to_vec(&event).expect("event is serializable");
                    if stdout.write_all(&encoded).is_err()
                        || stdout.write_all(b"\n").is_err()
                        || stdout.flush().is_err()
                    {
                        drop(session);
                        return;
                    }
                    (session, login.login_id)
                }
                Err(_) if cancellation.load(Ordering::SeqCst) => return,
                Err(_) => {
                    eprintln!("device-code login could not be started");
                    std::process::exit(1);
                }
            };
        if session
            .wait_for_device_code_login_completion(&login_id)
            .is_err()
        {
            let cancelled = cancellation.load(Ordering::SeqCst);
            drop(session);
            if cancelled {
                return;
            }
            eprintln!("device-code login did not complete");
            std::process::exit(1);
        }
        let account_json = match session.account_json() {
            Ok(account) => account,
            Err(_) => {
                let cancelled = cancellation.load(Ordering::SeqCst);
                drop(session);
                if cancelled {
                    return;
                }
                eprintln!("account verification failed");
                std::process::exit(1);
            }
        };
        let account =
            match ai_session_tracker_core::codex::verified_chatgpt_subscription(&account_json) {
                Ok(account) => account,
                Err(_) => {
                    drop(session);
                    eprintln!("account verification failed");
                    std::process::exit(1);
                }
            };
        if cancellation.load(Ordering::SeqCst) {
            drop(session);
            return;
        }
        let account_observation = if preview_identity_login {
            let observation = (|| {
                use ai_session_tracker_core::account_pin::{
                    ShownIdentity, UnconfirmedAccountObservation,
                };
                use ai_session_tracker_core::codex::{
                    GetAccountRateLimitsResponse, GetAccountResponse,
                };

                let response = GetAccountResponse::from_json(&account_json).map_err(|_| ())?;
                let identity = ShownIdentity::from_account_response(&response).map_err(|_| ())?;
                let rate_limits_json = session.rate_limits_json().map_err(|_| ())?;
                let rate_limits =
                    GetAccountRateLimitsResponse::from_json(&rate_limits_json).map_err(|_| ())?;
                let observed_at = now_unix().ok_or(())?;
                UnconfirmedAccountObservation::from_responses(identity, &rate_limits, observed_at)
                    .map_err(|_| ())
            })();
            match observation {
                Ok(observation) => Some(observation.envelope()),
                Err(()) => {
                    let cancelled = cancellation.load(Ordering::SeqCst);
                    drop(session);
                    if cancelled {
                        return;
                    }
                    eprintln!("account verification failed");
                    std::process::exit(1);
                }
            }
        } else {
            None
        };
        let event = if let Some(account_observation) = account_observation {
            serde_json::json!({
                "event": "loginCompleted",
                "planType": account.plan_type,
                "usageBasedBilling": account.usage_based_billing,
                "accountObservation": account_observation,
            })
        } else {
            serde_json::json!({
                "event": "loginCompleted",
                "planType": account.plan_type,
                "usageBasedBilling": account.usage_based_billing,
            })
        };
        let mut stdout = std::io::stdout().lock();
        let encoded = serde_json::to_vec(&event).expect("event is serializable");
        if stdout.write_all(&encoded).is_err()
            || stdout.write_all(b"\n").is_err()
            || stdout.flush().is_err()
        {
            drop(session);
            std::process::exit(1);
        }
        return;
    }
    if args.get(1).map(String::as_str) == Some("--models") {
        if args.len() < 4 {
            eprintln!("usage: ais-codex-transport --models <executable> <timeout_secs> [args...]");
            std::process::exit(2);
        }
        let executable = PathBuf::from(&args[2]);
        let timeout_secs: u64 = args[3].parse().unwrap_or(30);
        let child_args = &args[4..];
        match fetch_model_catalog_json(
            &executable,
            child_args,
            Duration::from_secs(timeout_secs.max(1)),
            env!("CARGO_PKG_NAME"),
            env!("CARGO_PKG_VERSION"),
        ) {
            Ok(fetched) => {
                match render_models_output(
                    &fetched.account.plan_type,
                    fetched.account.usage_based_billing,
                    &fetched.pages_json,
                ) {
                    Ok(output) => println!("{output}"),
                    Err(error) => {
                        eprintln!("{error}");
                        std::process::exit(1);
                    }
                }
            }
            Err(error) => {
                eprintln!("{error}");
                std::process::exit(1);
            }
        }
        return;
    }
    if args.len() < 3 {
        eprintln!("usage: ais-codex-transport <executable> <timeout_secs> [args...]");
        std::process::exit(2);
    }
    let executable = PathBuf::from(&args[1]);
    let timeout_secs: u64 = args[2].parse().unwrap_or(30);
    let child_args = &args[3..];
    match fetch_rate_limits_json(
        &executable,
        child_args,
        Duration::from_secs(timeout_secs.max(1)),
        env!("CARGO_PKG_NAME"),
        env!("CARGO_PKG_VERSION"),
    ) {
        Ok(fetched) => {
            // Emit the rate-limits result plus a sibling proof summary
            // (plan + usage-based flag only — never email or other
            // account PII). Swift fails closed if the proof summary
            // is absent or marks usage-based billing.
            match serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(
                &fetched.rate_limits_json,
            ) {
                Ok(mut fields) => {
                    fields.insert(
                        "verifiedAccount".to_owned(),
                        serde_json::json!({
                            "planType": fetched.account.plan_type,
                            "usageBasedBilling": fetched.account.usage_based_billing,
                        }),
                    );
                    println!("{}", serde_json::Value::Object(fields));
                }
                Err(_) => {
                    eprintln!("internal: unreadable rate-limits payload");
                    std::process::exit(1);
                }
            }
        }
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(session_remaining: f64, weekly_remaining: f64, billing: &str) -> String {
        format!(
            "{{\"nowUnix\":1000,\"maxAgeSecs\":300,\"route\":\"codex-work\",\
             \"quotas\":[\
               {{\"provider\":\"codex\",\"window\":\"session\",\"remainingPercent\":{session_remaining},\"observedAtUnix\":1000,\"resetsAtUnix\":null,\"provenance\":\"reported\"}},\
               {{\"provider\":\"codex\",\"window\":\"weekly\",\"remainingPercent\":{weekly_remaining},\"observedAtUnix\":1000,\"resetsAtUnix\":null,\"provenance\":\"reported\"}}],\
             \"catalog\":[{{\"slug\":\"fixture-pinned\",\"title\":\"Fixture Pinned\",\"route\":\"codex-work\",\
               \"effortSupport\":{{\"kind\":\"known\",\"efforts\":[\"min\",\"high\"]}},\
               \"usesReasoning\":true,\"evidence\":{{\"kind\":\"verifiedWeight\",\"value\":1.0}},\"billing\":\"{billing}\"}}],\
             \"pinned\":{{\"slug\":\"fixture-pinned\",\"effort\":\"high\"}}}}"
        )
    }

    #[test]
    fn plan_mode_sends_exactly_the_verified_pinned_choice() {
        let plan = run_plan(&input(75.0, 40.0, "included")).unwrap();
        assert_eq!(plan["kind"], "send");
        assert_eq!(plan["slug"], "fixture-pinned");
        assert_eq!(plan["effort"], "high");
    }

    #[test]
    fn plan_mode_quiet_skips_on_exhausted_session_or_weekly() {
        for (session, weekly) in [(0.0, 40.0), (75.0, 0.0)] {
            let plan = run_plan(&input(session, weekly, "included")).unwrap();
            assert_eq!(
                plan["kind"], "skipQuotaExhausted",
                "session={session} weekly={weekly}"
            );
        }
    }

    #[test]
    fn plan_mode_never_substitutes_for_paid_only_pinned() {
        let plan = run_plan(&input(75.0, 40.0, "paidOnly")).unwrap();
        assert_eq!(plan["kind"], "cannotSend");
        assert_eq!(plan["reason"], "PaidOnlyBilling");
    }

    #[test]
    fn plan_mode_rejects_unknown_strings_and_malformed_json() {
        assert!(run_plan("not json").is_err());
        let bad = input(75.0, 40.0, "included").replace("\"codex\"", "\"mystery\"");
        assert!(run_plan(&bad).is_err());
    }

    fn claude_plan_input(quota_provider: &str, session_remaining: f64) -> String {
        serde_json::json!({
            "provider": "claude",
            "nowUnix": 1000,
            "maxAgeSecs": 300,
            "route": "claude-dedicated-chat",
            "quotas": [{
                "provider": quota_provider,
                "window": "session",
                "remainingPercent": session_remaining,
                "observedAtUnix": 1000,
                "resetsAtUnix": null,
                "provenance": "reported",
            }],
            "catalog": [{
                "slug": "fixture-claude-pin",
                "title": "Fixture Claude Pin",
                "route": "claude-dedicated-chat",
                "effortSupport": {"kind": "known", "efforts": []},
                "usesReasoning": false,
                "evidence": {"kind": "verifiedWeight", "value": 1.0},
                "billing": "included",
            }],
            "pinned": {"slug": "fixture-claude-pin", "effort": null},
        })
        .to_string()
    }

    #[test]
    fn plan_mode_claude_skips_on_exhausted_claude_session() {
        let plan = run_plan(&claude_plan_input("claude", 0.0)).unwrap();
        assert_eq!(plan["kind"], "skipQuotaExhausted");
    }

    #[test]
    fn plan_mode_claude_ignores_codex_exhaustion() {
        // Provider distinction: a Codex 0% session never exhausts a
        // Claude plan; the positively included pin sends exactly.
        let plan = run_plan(&claude_plan_input("codex", 0.0)).unwrap();
        assert_eq!(plan["kind"], "send");
        assert_eq!(plan["slug"], "fixture-claude-pin");
        assert_eq!(plan["effort"], serde_json::Value::Null);
    }

    fn claude_statusline_input(session_used: f64, weekly_used: f64) -> String {
        let status_line = serde_json::json!({
            "model": {"id": "fixture-model"},
            "rate_limits": {
                "five_hour": {"used_percentage": session_used, "resets_at": 2000},
                "seven_day": {"used_percentage": weekly_used, "resets_at": 9000},
                "spend_limit": {"used_percentage": 100.0},
            },
        })
        .to_string();
        serde_json::json!({
            "provider": "claude",
            "nowUnix": 1000,
            "maxAgeSecs": 300,
            "claudeStatusLineJson": status_line,
            "claudeStatusLineObservedAtUnix": 1000,
            "route": "claude-dedicated-chat",
            "catalog": [{
                "slug": "fixture-claude-pin",
                "title": "Fixture Claude Pin",
                "route": "claude-dedicated-chat",
                "effortSupport": {"kind": "known", "efforts": []},
                "usesReasoning": false,
                "evidence": {"kind": "verifiedWeight", "value": 1.0},
                "billing": "included",
            }],
            "pinned": {"slug": "fixture-claude-pin", "effort": null},
        })
        .to_string()
    }

    #[test]
    fn plan_mode_claude_statusline_windows_gate_and_spend_limit_ignored() {
        // Spend limit at 100% is reported in the fixture but is not an
        // allowance window: only five_hour/seven_day may skip or send.
        let skip_session = run_plan(&claude_statusline_input(100.0, 10.0)).unwrap();
        assert_eq!(skip_session["kind"], "skipQuotaExhausted");
        let skip_weekly = run_plan(&claude_statusline_input(25.0, 100.0)).unwrap();
        assert_eq!(skip_weekly["kind"], "skipQuotaExhausted");
        let send = run_plan(&claude_statusline_input(25.0, 90.0)).unwrap();
        assert_eq!(send["kind"], "send");
        assert_eq!(send["slug"], "fixture-claude-pin");
        assert_eq!(send["effort"], serde_json::Value::Null);
    }

    #[test]
    fn plan_mode_malformed_statusline_fails_closed() {
        let broken = serde_json::json!({
            "provider": "claude", "nowUnix": 1000, "maxAgeSecs": 300,
            "claudeStatusLineJson": "{broken",
            "claudeStatusLineObservedAtUnix": 1000,
            "route": "claude-dedicated-chat", "catalog": [], "pinned": null,
        })
        .to_string();
        assert!(run_plan(&broken).is_err());
    }
    #[test]
    fn plan_mode_statusline_requires_fresh_observation_and_matching_provider() {
        let original = claude_statusline_input(25.0, 90.0);
        for observed in [0, 1001] {
            let mut input: serde_json::Value = serde_json::from_str(&original).unwrap();
            input["claudeStatusLineObservedAtUnix"] = serde_json::json!(observed);
            assert!(run_plan(&input.to_string()).is_err());
        }
        let mut input: serde_json::Value = serde_json::from_str(&original).unwrap();
        input["provider"] = serde_json::json!("codex");
        assert!(run_plan(&input.to_string()).is_err());
    }

    #[test]
    fn models_output_is_versioned_typed_and_excludes_hidden() {
        let page = r#"{"data":[
            {"id":"a","model":"fixture-a","displayName":"Fixture A","description":"d","hidden":false,"isDefault":true,"defaultReasoningEffort":"low","supportedReasoningEfforts":[{"description":"Low","reasoningEffort":"low"}]},
            {"id":"h","model":"fixture-hidden","displayName":"Hidden","description":"d","hidden":true,"isDefault":false,"defaultReasoningEffort":"low","supportedReasoningEfforts":[{"description":"Low","reasoningEffort":"low"}]}
        ],"nextCursor":null}"#;
        let output = render_models_output("plus", false, &[page.to_string()]).expect("render");
        let value: serde_json::Value = serde_json::from_str(&output).expect("json");
        assert_eq!(value["verifiedAccount"]["planType"], "plus");
        assert_eq!(value["catalog"]["schemaVersion"], 1);
        assert_eq!(value["catalog"]["status"], "complete");
        assert_eq!(
            value["catalog"]["models"].as_array().expect("models").len(),
            1
        );
        assert_eq!(value["catalog"]["models"][0]["slug"], "fixture-a");
        assert_eq!(value["catalog"]["models"][0]["efforts"][0]["id"], "low");
        assert!(value.get("pages").is_none());
    }

    #[test]
    fn models_output_empty_catalog_is_complete_and_conflicts_error() {
        let empty = r#"{"data":[],"nextCursor":null}"#;
        let output = render_models_output("plus", false, &[empty.to_string()]).expect("render");
        let value: serde_json::Value = serde_json::from_str(&output).expect("json");
        assert_eq!(value["catalog"]["status"], "complete");
        assert_eq!(
            value["catalog"]["models"].as_array().expect("models").len(),
            0
        );

        let conflict_a = r#"{"data":[{"id":"x","model":"x","displayName":"X","description":"d","hidden":false,"isDefault":false,"defaultReasoningEffort":"low","supportedReasoningEfforts":[{"description":"Low","reasoningEffort":"low"}]}],"nextCursor":"c2"}"#;
        let conflict_b = r#"{"data":[{"id":"x","model":"x","displayName":"X","description":"d","hidden":false,"isDefault":false,"defaultReasoningEffort":"high","supportedReasoningEfforts":[{"description":"High","reasoningEffort":"high"}]}],"nextCursor":null}"#;
        let error = render_models_output(
            "plus",
            false,
            &[conflict_a.to_string(), conflict_b.to_string()],
        )
        .expect_err("conflict must fail");
        assert!(error.contains("conflict"), "{error}");
        assert!(render_models_output("plus", false, &[]).is_err());
    }
}
