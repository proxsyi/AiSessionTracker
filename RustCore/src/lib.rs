//! Provider-neutral usage data. No API calls and no dependency on app credentials.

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
}
