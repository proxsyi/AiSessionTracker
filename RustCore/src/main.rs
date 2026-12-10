//! `ais-codex-transport` — one-shot Codex app-server rate-limits read.
//!
//! Usage: `ais-codex-transport <executable> <timeout_secs> [executable args...]`
//!    or `ais-codex-transport --plan` (plan JSON on stdin, plan JSON
//!    on stdout; no child process, no provider contact).
//!
//! Prints the `account/rateLimits/read` result JSON on stdout and
//! exits 0. Any failure prints a redacted one-line error to stderr
//! and exits 1. The child app-server is spawned with a cleared
//! environment (see `process` module) — no API-key billing fallback.
//!
//! This helper is the real build boundary between the Swift shell
//! and the Rust transport: the app build copies it into
//! `Contents/Resources` next to the wake helper. It is NOT yet wired
//! into the production usage refresh path; offline parity must be
//! proven first (Swift bridge test).

use ai_session_tracker_core::picker::{
    Billing, CatalogModel, EffortSupport, PinnedChoice, UsageEvidence,
};
use ai_session_tracker_core::ping::{PingPlan, plan_ping_for_provider};
use ai_session_tracker_core::process::fetch_rate_limits_json;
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
    now_unix: i64,
    max_age_secs: u64,
    quotas: Vec<QuotaInput>,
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

/// Compute one Codex scheduled-ping plan from stdin JSON. Pure:
/// quota gate (fresh 0% session/weekly → quiet skip) runs before
/// picker resolution; pinned choices resolve exactly or not at all
/// (no silent substitution, no paid fallback).
fn run_plan(input_json: &str) -> Result<serde_json::Value, String> {
    let input: PlanInput =
        serde_json::from_str(input_json).map_err(|_| "invalid plan input".to_owned())?;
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
            Provider::Codex,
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
}
