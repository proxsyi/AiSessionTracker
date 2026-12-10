//! Claude Code status-line usage adapter: the `rate_limits` object of the
//! status-line JSON input converted into provider-neutral [`Quota`]s.
//!
//! Field names and presence semantics mirror the status-line schema embedded
//! in the locally installed Claude Code binary (verified against 2.1.302,
//! 2026-12-09):
//!
//! - `rate_limits` is optional — present only for subscribers (or behind a
//!   gateway spend limit) after the first API response, while at least one
//!   window is present.
//! - `five_hour` — optional 5-hour session window: `used_percentage`
//!   (number, 0–100) and `resets_at` (unix epoch seconds). Present only while
//!   the API reports it and its reset has not passed.
//! - `seven_day` — optional weekly window with the same shape.
//! - `spend_limit` — gateway USD spend limit. It is a spend meter, not a
//!   subscription allowance window, so it is deliberately not mapped here.
//!
//! # Parsing
//!
//! Serde mirrors parse the status-line JSON (`RateLimits::from_status_line_json`);
//! this module owns window classification/conversion only. The strict
//! envelope rules for any transport live with the caller. No provider
//! request is made by this module, and status-line data is only ever
//! what a Claude Code session reported about its own account — never
//! estimated from token totals.
//!
//! # Conversion rules
//!
//! - `five_hour` → [`Window::Session`], `seven_day` → [`Window::Weekly`],
//!   provider [`Provider::Claude`].
//! - `remaining = 100 - used_percentage`. Non-finite or out-of-range values
//!   are invalid and the window is skipped (`Quota::remaining_at`
//!   re-validates anyway).
//! - `resets_at` is propagated as-is; staleness and reset expiry stay the job
//!   of [`Quota::remaining_at`] and the quota gate, not this adapter.
//! - The status-line payload carries no observation timestamp for limits, so
//!   the caller stamps `observed_at_unix` (provenance
//!   [`Provenance::Reported`]).

use crate::{Provenance, Provider, Quota, Window};
use serde::Deserialize;

/// Schema-shaped mirror of one status-line rate-limit window
/// (`five_hour` / `seven_day`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct StatusWindow {
    /// Percentage of the limit used (0–100), as reported.
    pub used_percentage: f64,
    /// Unix epoch seconds when this window resets, when reported.
    pub resets_at: Option<i64>,
}

/// Schema-shaped mirror of the status-line `rate_limits` object. The
/// gateway `spend_limit` is intentionally absent: it is not an account
/// allowance window.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RateLimits {
    /// Five-hour session window, when reported.
    pub five_hour: Option<StatusWindow>,
    /// Seven-day weekly window, when reported.
    pub seven_day: Option<StatusWindow>,
}

impl RateLimits {
    /// Parse a status-line JSON payload into typed limits. Returns
    /// `None` only for malformed JSON; a well-formed payload without
    /// `rate_limits` (or with a window absent) yields `None` windows,
    /// matching the schema's presence semantics. Unknown fields —
    /// including the gateway `spend_limit` — are ignored.
    pub fn from_status_line_json(json: &str) -> Option<Self> {
        #[derive(Deserialize)]
        struct StatusWindowPayload {
            used_percentage: f64,
            #[serde(default)]
            resets_at: Option<i64>,
        }
        #[derive(Deserialize)]
        struct RateLimitsPayload {
            #[serde(default)]
            five_hour: Option<StatusWindowPayload>,
            #[serde(default)]
            seven_day: Option<StatusWindowPayload>,
        }
        #[derive(Deserialize)]
        struct StatusLinePayload {
            #[serde(default)]
            rate_limits: Option<RateLimitsPayload>,
        }
        let payload: StatusLinePayload = serde_json::from_str(json).ok()?;
        let (five_hour, seven_day) = match payload.rate_limits {
            Some(limits) => (limits.five_hour, limits.seven_day),
            None => (None, None),
        };
        let convert = |window: Option<StatusWindowPayload>| {
            window.map(|w| StatusWindow {
                used_percentage: w.used_percentage,
                resets_at: w.resets_at,
            })
        };
        Some(RateLimits {
            five_hour: convert(five_hour),
            seven_day: convert(seven_day),
        })
    }

    /// Convert whichever subscription windows are present to quotas.
    /// `observed_at_unix` is the caller's read time; the payload has none
    /// for limits.
    pub fn quotas(&self, observed_at_unix: i64) -> Vec<Quota> {
        [
            (self.five_hour, Window::Session),
            (self.seven_day, Window::Weekly),
        ]
        .into_iter()
        .filter_map(|(window, kind)| {
            window.and_then(|window| window_quota(window, kind, observed_at_unix))
        })
        .collect()
    }
}

fn window_quota(window: StatusWindow, kind: Window, observed_at_unix: i64) -> Option<Quota> {
    let used = window.used_percentage;
    if !used.is_finite() || !(0.0..=100.0).contains(&used) {
        return None;
    }
    Some(Quota {
        provider: Provider::Claude,
        window: kind,
        remaining_percent: Some(100.0 - used),
        observed_at_unix,
        resets_at_unix: window.resets_at,
        provenance: Provenance::Reported,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Reading;

    #[test]
    fn status_line_json_parses_windows_and_ignores_spend_limit() {
        let limits = RateLimits::from_status_line_json(
            r#"{"model":{"id":"fixture"},"rate_limits":{"five_hour":{"used_percentage":25.0,"resets_at":2000},"seven_day":{"used_percentage":90.0,"resets_at":9000},"spend_limit":{"used_percentage":100.0}}}"#,
        )
        .unwrap();
        assert_eq!(limits.five_hour, Some(window(25.0, Some(2000))));
        assert_eq!(limits.seven_day, Some(window(90.0, Some(9000))));
        let quotas = limits.quotas(1000);
        assert_eq!(quotas.len(), 2, "spend_limit must never become a quota");
        assert_eq!(quotas[0].window, crate::Window::Session);
        assert_eq!(quotas[0].remaining_percent, Some(75.0));
        assert_eq!(quotas[1].window, crate::Window::Weekly);
        assert_eq!(quotas[1].remaining_percent, Some(10.0));
    }

    #[test]
    fn status_line_json_absent_or_malformed() {
        let absent = RateLimits::from_status_line_json(r#"{"model":{"id":"x"}}"#).unwrap();
        assert_eq!(absent, limits(None, None));
        assert!(absent.quotas(1000).is_empty());
        assert_eq!(RateLimits::from_status_line_json("not json"), None);
        // Out-of-range used percentage is skipped by quotas(), never clamped.
        let invalid = RateLimits::from_status_line_json(
            r#"{"rate_limits":{"five_hour":{"used_percentage":150.0}}}"#,
        )
        .unwrap();
        assert!(invalid.quotas(1000).is_empty());
    }

    fn window(used_percentage: f64, resets_at: Option<i64>) -> StatusWindow {
        StatusWindow {
            used_percentage,
            resets_at,
        }
    }

    fn limits(five_hour: Option<StatusWindow>, seven_day: Option<StatusWindow>) -> RateLimits {
        RateLimits {
            five_hour,
            seven_day,
        }
    }

    #[test]
    fn session_and_weekly_windows_become_quotas() {
        let quotas = limits(
            Some(window(25.0, Some(2000))),
            Some(window(90.0, Some(9000))),
        )
        .quotas(1000);
        assert_eq!(quotas.len(), 2);

        let session = quotas[0];
        assert_eq!(session.provider, Provider::Claude);
        assert_eq!(session.window, Window::Session);
        assert_eq!(session.remaining_percent, Some(75.0));
        assert_eq!(session.observed_at_unix, 1000);
        assert_eq!(session.resets_at_unix, Some(2000));
        assert_eq!(session.provenance, Provenance::Reported);
        assert_eq!(session.remaining_at(1005, 60), Reading::Known(75.0));

        let weekly = quotas[1];
        assert_eq!(weekly.window, Window::Weekly);
        assert_eq!(weekly.remaining_percent, Some(10.0));
        assert_eq!(weekly.remaining_at(1005, 60), Reading::Known(10.0));
    }

    #[test]
    fn fractional_percentages_are_preserved() {
        let quotas = limits(Some(window(12.5, Some(2000))), None).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_percent, Some(87.5));
    }

    #[test]
    fn fully_used_window_is_zero_remaining_not_absent() {
        let quotas = limits(Some(window(100.0, Some(2000))), None).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_percent, Some(0.0));
        assert_eq!(quotas[0].remaining_at(1005, 60), Reading::Known(0.0));
    }

    #[test]
    fn unused_window_is_full_remaining() {
        let quotas = limits(None, Some(window(0.0, Some(9000)))).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_percent, Some(100.0));
    }

    #[test]
    fn invalid_percentages_are_skipped() {
        for used in [
            f64::NAN,
            f64::INFINITY,
            f64::NEG_INFINITY,
            -0.5,
            100.5,
            250.0,
        ] {
            let quotas = limits(Some(window(used, Some(2000))), None).quotas(1000);
            assert!(quotas.is_empty(), "used_percentage {used} must be skipped");
        }
    }

    #[test]
    fn absent_windows_yield_no_quotas() {
        assert!(limits(None, None).quotas(1000).is_empty());
    }

    #[test]
    fn only_reported_window_converts() {
        let quotas = limits(None, Some(window(50.0, Some(9000)))).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].window, Window::Weekly);
    }

    #[test]
    fn missing_reset_time_is_preserved_as_none() {
        let quotas = limits(Some(window(80.0, None)), None).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].resets_at_unix, None);
        // Freshness then depends only on age.
        assert_eq!(quotas[0].remaining_at(1005, 60), Reading::Known(20.0));
        assert_eq!(quotas[0].remaining_at(2000, 60), Reading::Stale);
    }

    #[test]
    fn reset_and_age_staleness_stay_with_the_core_reading() {
        // The payload only reports a window while its reset has not passed,
        // but a stored sample can still go stale afterwards; remaining_at
        // decides, the adapter only propagates fields.
        let quotas = limits(Some(window(100.0, Some(140))), None).quotas(100);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_at(120, 60), Reading::Known(0.0));
        assert_eq!(quotas[0].remaining_at(140, 60), Reading::Stale);

        let quotas = limits(Some(window(100.0, Some(9000))), None).quotas(100);
        assert_eq!(quotas[0].remaining_at(500, 60), Reading::Stale);
    }
}
