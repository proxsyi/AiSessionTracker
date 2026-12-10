//! `ais-codex-transport` — one-shot Codex app-server rate-limits read.
//!
//! Usage: `ais-codex-transport <executable> <timeout_secs> [executable args...]`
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

use ai_session_tracker_core::process::fetch_rate_limits_json;
use std::path::PathBuf;
use std::time::Duration;

fn main() {
    let args: Vec<String> = std::env::args().collect();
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
