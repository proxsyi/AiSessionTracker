//! Provider-neutral usage data. No API calls and no dependency on app credentials.

pub mod account_pin;
pub mod accounts;
pub mod chatgpt;
pub mod claude;
pub mod claude_cli;
pub mod claude_models;
pub mod cli_child;
pub mod cli_ping;
pub mod codex;
pub mod combine;
pub mod discovery;
pub mod history;
pub mod picker;
pub mod ping;
pub mod ping_ledger;
pub mod process;
pub mod schedule;
pub mod store;
pub mod transport;
pub mod usage_refresh;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Provider {
    Claude,
    Codex,
    ChatGpt,
    Dot,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Window {
    Session,
    Weekly,
    Model,
    Feature,
    CodeReview,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Provenance {
    Reported,
    Derived,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Quota {
    pub provider: Provider,
    pub window: Window,
    pub remaining_percent: Option<f64>,
    pub observed_at_unix: i64,
    pub resets_at_unix: Option<i64>,
    pub provenance: Provenance,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Reading {
    Known(f64),
    Stale,
    Unknown,
}

impl Quota {
    /// A reset timestamp expires the sample; it does not refill a quota.
    pub fn remaining_at(self, now_unix: i64, max_age_secs: u64) -> Reading {
        let Some(age) = now_unix.checked_sub(self.observed_at_unix) else {
            return Reading::Unknown;
        };
        if age < 0 {
            return Reading::Unknown;
        }
        let Some(percent) = self
            .remaining_percent
            .filter(|p| p.is_finite() && (0.0..=100.0).contains(p))
        else {
            return Reading::Unknown;
        };
        if age as u64 > max_age_secs || self.resets_at_unix.is_some_and(|reset| reset <= now_unix) {
            return Reading::Stale;
        }
        Reading::Known(percent)
    }
}

/// Token activity is never interchangeable with account-wide allowance.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct TokenActivity {
    pub provider: Provider,
    pub input: u64,
    pub output: u64,
    pub cached_input: Option<u64>,
}

/// A confirmed quota block is an expected skip, not a failed delivery.
/// Classify based on the provider's limits or a specific exhaustion response,
/// not a bare 429, which may be a different retryable throttling condition.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PingOutcome {
    Confirmed,
    SkippedQuotaExhausted,
    Failed,
}

/// Decision from evaluating provider quotas before a scheduled ping.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QuotaGate {
    /// A fresh, applicable session or weekly quota is exhausted.
    /// The scheduled ping must be skipped silently (no failure notification).
    Exhausted,
    /// No reported exhaustion was confirmed. This does not authorize a ping.
    /// The scheduler still decides whether to refresh, defer, or send.
    NoConfirmedExhaustion,
}

impl QuotaGate {
    /// Evaluate whether a scheduled ping should be skipped due to quota exhaustion.
    ///
    /// Only `Session` and `Weekly` windows are binding for ping decisions;
    /// `Model`, `Feature`, and `CodeReview` readings are ignored.
    /// Only fresh, known readings count—`Stale` and `Unknown` readings never
    /// trigger a skip. If any binding quota for the given provider shows
    /// exactly 0% remaining, the gate returns `Exhausted`.
    pub fn evaluate(
        provider: Provider,
        quotas: impl IntoIterator<Item = Quota>,
        now_unix: i64,
        max_age_secs: u64,
    ) -> Self {
        for quota in quotas {
            if quota.provider != provider || quota.provenance != Provenance::Reported {
                continue;
            }
            if !matches!(quota.window, Window::Session | Window::Weekly) {
                continue;
            }
            if let Reading::Known(percent) = quota.remaining_at(now_unix, max_age_secs)
                && percent == 0.0
            {
                return Self::Exhausted;
            }
        }
        Self::NoConfirmedExhaustion
    }

    /// Whether this gate decision means the ping should be skipped silently.
    pub fn should_skip(self) -> bool {
        matches!(self, Self::Exhausted)
    }
}

impl PingOutcome {
    /// The caller still applies the user's existing failure-alert preference.
    pub fn eligible_for_failure_notification(self) -> bool {
        matches!(self, Self::Failed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quota(remaining_percent: Option<f64>) -> Quota {
        Quota {
            provider: Provider::Codex,
            window: Window::Weekly,
            remaining_percent,
            observed_at_unix: 100,
            resets_at_unix: Some(140),
            provenance: Provenance::Reported,
        }
    }

    #[test]
    fn zero_is_reported_exhaustion_not_missing_data() {
        assert_eq!(quota(Some(0.0)).remaining_at(105, 60), Reading::Known(0.0));
        assert_eq!(quota(None).remaining_at(105, 60), Reading::Unknown);
    }

    #[test]
    fn exhausted_quota_does_not_alert_as_a_failure() {
        assert!(!PingOutcome::SkippedQuotaExhausted.eligible_for_failure_notification());
        assert!(!PingOutcome::Confirmed.eligible_for_failure_notification());
        assert!(PingOutcome::Failed.eligible_for_failure_notification());
    }

    #[test]
    fn invalid_and_future_values_are_unknown() {
        for value in [f64::NAN, f64::INFINITY, -1.0, 101.0] {
            assert_eq!(quota(Some(value)).remaining_at(105, 60), Reading::Unknown);
        }
        assert_eq!(quota(Some(30.0)).remaining_at(99, 60), Reading::Unknown);
    }

    #[test]
    fn old_and_reset_windows_require_a_fresh_read() {
        assert_eq!(quota(Some(12.0)).remaining_at(130, 20), Reading::Stale);
        assert_eq!(quota(Some(12.0)).remaining_at(140, 60), Reading::Stale);
        assert_eq!(
            quota(Some(12.0)).remaining_at(120, 20),
            Reading::Known(12.0)
        );
    }

    fn quota_with(
        provider: Provider,
        window: Window,
        remaining_percent: Option<f64>,
        observed_at_unix: i64,
        resets_at_unix: Option<i64>,
    ) -> Quota {
        Quota {
            provider,
            window,
            remaining_percent,
            observed_at_unix,
            resets_at_unix,
            provenance: Provenance::Reported,
        }
    }

    #[test]
    fn fresh_exhausted_session_quota_skips_silently() {
        let now = 105;
        let max_age = 60;
        let quotas = [quota_with(
            Provider::Codex,
            Window::Session,
            Some(0.0),
            100,
            Some(200),
        )];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::Exhausted);
        assert!(gate.should_skip());
    }

    #[test]
    fn derived_zero_does_not_silence_a_ping() {
        let mut quota = quota_with(Provider::Codex, Window::Session, Some(0.0), 100, Some(200));
        quota.provenance = Provenance::Derived;
        assert_eq!(
            QuotaGate::evaluate(Provider::Codex, [quota], 105, 60),
            QuotaGate::NoConfirmedExhaustion
        );
    }

    #[test]
    fn fresh_exhausted_weekly_quota_skips_silently() {
        let now = 105;
        let max_age = 60;
        let quotas = [quota_with(
            Provider::Claude,
            Window::Weekly,
            Some(0.0),
            100,
            Some(200),
        )];
        let gate = QuotaGate::evaluate(Provider::Claude, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::Exhausted);
        assert!(gate.should_skip());
    }

    #[test]
    fn fresh_non_exhausted_quota_allows_ping() {
        let now = 105;
        let max_age = 60;
        let quotas = [
            quota_with(Provider::Codex, Window::Session, Some(25.0), 100, Some(200)),
            quota_with(Provider::Codex, Window::Weekly, Some(50.0), 100, Some(200)),
        ];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn stale_exhausted_quota_allows_ping() {
        let now = 200;
        let max_age = 60;
        // Observed at 100, now is 200 -> age 100 > max_age 60 -> Stale
        let quotas = [quota_with(
            Provider::Codex,
            Window::Session,
            Some(0.0),
            100,
            Some(300),
        )];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn reset_window_passed_allows_ping() {
        let now = 150;
        let max_age = 60;
        // Reset at 140, now is 150 -> Stale (window expired)
        let quotas = [quota_with(
            Provider::Codex,
            Window::Weekly,
            Some(0.0),
            100,
            Some(140),
        )];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn unknown_quota_allows_ping() {
        let now = 105;
        let max_age = 60;
        let quotas = [
            quota_with(Provider::Codex, Window::Session, None, 100, Some(200)),
            quota_with(Provider::Codex, Window::Weekly, None, 100, Some(200)),
        ];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn invalid_values_allow_ping() {
        let now = 105;
        let max_age = 60;
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0, 101.0] {
            let quotas = [quota_with(
                Provider::Codex,
                Window::Session,
                Some(value),
                100,
                Some(200),
            )];
            let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
            assert_eq!(
                gate,
                QuotaGate::NoConfirmedExhaustion,
                "value {value} should not skip"
            );
            assert!(!gate.should_skip());
        }
    }

    #[test]
    fn future_observation_allows_ping() {
        let now = 99;
        let max_age = 60;
        // Observed at 100, now is 99 -> Unknown (future timestamp)
        let quotas = [quota_with(
            Provider::Codex,
            Window::Session,
            Some(0.0),
            100,
            Some(200),
        )];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn nonbinding_windows_do_not_skip() {
        let now = 105;
        let max_age = 60;
        for window in [Window::Model, Window::Feature, Window::CodeReview] {
            let quotas = [quota_with(
                Provider::Codex,
                window,
                Some(0.0),
                100,
                Some(200),
            )];
            let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
            assert_eq!(
                gate,
                QuotaGate::NoConfirmedExhaustion,
                "{window:?} should not skip"
            );
            assert!(!gate.should_skip());
        }
    }

    #[test]
    fn other_provider_exhaustion_does_not_skip() {
        let now = 105;
        let max_age = 60;
        let quotas = [quota_with(
            Provider::Claude,
            Window::Session,
            Some(0.0),
            100,
            Some(200),
        )];
        // Evaluating for Codex should ignore Claude's exhausted quota
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn any_applicable_exhaustion_skips() {
        let now = 105;
        let max_age = 60;
        let quotas = [
            quota_with(Provider::Codex, Window::Session, Some(10.0), 100, Some(200)),
            quota_with(Provider::Codex, Window::Weekly, Some(0.0), 100, Some(200)),
        ];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::Exhausted);
        assert!(gate.should_skip());
    }

    #[test]
    fn empty_quotas_allow_ping() {
        let gate = QuotaGate::evaluate(Provider::Codex, [].iter().copied(), 100, 60);
        assert_eq!(gate, QuotaGate::NoConfirmedExhaustion);
        assert!(!gate.should_skip());
    }

    #[test]
    fn mixed_stale_and_fresh_exhausted_skips() {
        let now = 110;
        let max_age = 30;
        let quotas = [
            // Stale: observed at 50, age 60 > 30
            quota_with(Provider::Codex, Window::Session, Some(0.0), 50, Some(200)),
            // Fresh and exhausted: observed at 100, age 10 <= 30
            quota_with(Provider::Codex, Window::Weekly, Some(0.0), 100, Some(200)),
        ];
        let gate = QuotaGate::evaluate(Provider::Codex, quotas, now, max_age);
        assert_eq!(gate, QuotaGate::Exhausted);
        assert!(gate.should_skip());
    }
}

pub mod codex_seat;
