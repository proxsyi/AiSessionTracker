//! Scheduled-ping decision engine: quota gate + picker resolution +
//! transport outcome, classified for Activity recording and alerts.
//!
//! Pure policy over caller-supplied inputs; this module performs no IO,
//! sends no ping, and knows nothing about transports. The caller executes
//! the send (through the existing dedicated provider chats) only for
//! [`PingPlan::Send`], then reports what the transport observed.
//!
//! # Scheduled providers only: Claude and Codex
//!
//! Scheduled pings exist only for Claude and Codex. ChatGPT is
//! manual-only and Dot is unsupported, so the scheduled entry point takes
//! a validated [`ScheduledProvider`] (Claude/Codex only).
//! [`plan_ping_for_provider`] is the [`Provider`]-facing boundary: for
//! ChatGPT or Dot it returns [`PingPlan::UnsupportedProvider`] regardless
//! of quota or catalog data — no send, no quota-skip Activity record, and
//! no failure notification eligibility. Manual ChatGPT pings are a
//! separate, non-scheduled path and never pass through here.
//!
//! Rules, mirroring the shipped behavior contract:
//!
//! - The quota gate runs first: a fresh applicable exhausted session or
//!   weekly quota means [`PingPlan::SkipQuotaExhausted`] — a quiet skip
//!   recorded in Activity with no failure notification, whatever the
//!   picker would have said. Stale, unknown, or nonbinding readings never
//!   skip (see [`QuotaGate`]).
//! - Picker unavailability (pinned model/effort gone, paid-only or
//!   unknown billing, unknown effort support, no verified auto candidate)
//!   is a real configuration error: [`PingPlan::CannotSend`] classifies as
//!   [`PingOutcome::Failed`], preserving the user's failure-alert
//!   preference. Nothing is substituted.
//! - A confirmed provider quota block in the transport response also
//!   classifies as a quiet skip. An ambiguous throttle (for example a
//!   bare 429) is not proof of exhaustion and classifies as failure.
//! - A delivered ping is [`PingOutcome::Confirmed`] only as a delivery
//!   outcome; it is never treated as proof that a usage window reset.
//!   Window rollover is verified by re-reading reported limits, which is
//!   the adapters'/gate's job on the next cycle.

use crate::picker::{self, CatalogModel, PinnedChoice, Resolution, UnavailableReason};
use crate::{PingOutcome, Provider, Quota, QuotaGate};

/// A provider with scheduled pings: Claude and Codex only. ChatGPT is
/// manual-only; Dot is unsupported. The scheduled entry point accepts
/// only this validated type.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ScheduledProvider {
    Claude,
    Codex,
}

impl ScheduledProvider {
    /// Validate a general provider for scheduled pinging. Returns `None`
    /// for ChatGPT (manual-only) and Dot (unsupported).
    pub fn from_provider(provider: Provider) -> Option<Self> {
        match provider {
            Provider::Claude => Some(Self::Claude),
            Provider::Codex => Some(Self::Codex),
            Provider::ChatGpt | Provider::Dot => None,
        }
    }

    pub fn provider(self) -> Provider {
        match self {
            Self::Claude => Provider::Claude,
            Self::Codex => Provider::Codex,
        }
    }
}

/// What the caller/transport observed when attempting a planned send.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TransportOutcome {
    /// The provider accepted and answered the minimal prompt.
    Delivered,
    /// The provider specifically confirmed quota exhaustion (its reported
    /// limits or an explicit exhaustion response) — not a bare 429.
    ConfirmedQuotaBlocked,
    /// Throttling-like response with no confirmation of exhaustion.
    AmbiguousThrottle,
    /// Delivery, authentication, or other real error.
    Error,
}

/// Pre-send decision for one scheduled ping slot.
#[derive(Clone, Debug, PartialEq)]
pub enum PingPlan {
    /// Send the minimal prompt to this model (effort `None` = no-knob
    /// model, send no effort).
    Send {
        slug: String,
        effort: Option<String>,
    },
    /// Fresh applicable quota is exhausted: record a quiet skip, send
    /// nothing, notify nobody.
    SkipQuotaExhausted,
    /// No safe target exists (picker unavailable). Classifies as a
    /// failure so the user's failure-alert preference still applies.
    CannotSend(UnavailableReason),
    /// Provider has no scheduled pings (ChatGPT is manual-only; Dot is
    /// unsupported). Send nothing, record nothing, notify nobody.
    UnsupportedProvider,
}

/// What to record in Activity for a scheduled slot, and whether it may
/// raise a failure notification under the user's existing preference.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ActivityRecord {
    pub provider: Provider,
    pub at_unix: i64,
    pub outcome: PingOutcome,
}

impl ActivityRecord {
    /// The quiet quota skip: recorded, never a failure notification.
    pub fn is_quiet_skip(&self) -> bool {
        self.outcome == PingOutcome::SkippedQuotaExhausted
    }

    /// Defers to the caller's existing failure-alert preference switch:
    /// only [`PingOutcome::Failed`] is eligible.
    pub fn eligible_for_failure_notification(&self) -> bool {
        self.outcome.eligible_for_failure_notification()
    }
}

/// Plan one scheduled ping for a validated scheduled provider: quota gate
/// first, then picker resolution for the actual route.
pub fn plan_ping(
    provider: ScheduledProvider,
    quotas: impl IntoIterator<Item = Quota> + Clone,
    now_unix: i64,
    max_age_secs: u64,
    catalog: &[CatalogModel],
    route: &str,
    pinned: Option<&PinnedChoice>,
) -> PingPlan {
    if QuotaGate::evaluate(provider.provider(), quotas, now_unix, max_age_secs).should_skip() {
        return PingPlan::SkipQuotaExhausted;
    }
    match picker::resolve(catalog, route, pinned) {
        Resolution::Pinned { slug, effort } | Resolution::Auto { slug, effort } => {
            PingPlan::Send { slug, effort }
        }
        Resolution::Unavailable(reason) => PingPlan::CannotSend(reason),
    }
}

/// [`Provider`]-facing scheduled entry point. Providers without scheduled
/// pings (ChatGPT: manual-only; Dot: unsupported) always yield
/// [`PingPlan::UnsupportedProvider`], whatever the quota or catalog data.
pub fn plan_ping_for_provider(
    provider: Provider,
    quotas: impl IntoIterator<Item = Quota> + Clone,
    now_unix: i64,
    max_age_secs: u64,
    catalog: &[CatalogModel],
    route: &str,
    pinned: Option<&PinnedChoice>,
) -> PingPlan {
    match ScheduledProvider::from_provider(provider) {
        Some(scheduled) => plan_ping(
            scheduled,
            quotas,
            now_unix,
            max_age_secs,
            catalog,
            route,
            pinned,
        ),
        None => PingPlan::UnsupportedProvider,
    }
}

/// Classify a planned slot after the attempt. `transport` is `None` when
/// nothing was sent (skip or cannot-send plans). Returns `None` for
/// unsupported providers: no Activity record, no notification.
pub fn classify_outcome(
    plan: &PingPlan,
    transport: Option<TransportOutcome>,
) -> Option<PingOutcome> {
    match plan {
        PingPlan::UnsupportedProvider => None,
        PingPlan::SkipQuotaExhausted => Some(PingOutcome::SkippedQuotaExhausted),
        PingPlan::CannotSend(_) => Some(PingOutcome::Failed),
        PingPlan::Send { .. } => Some(match transport {
            Some(TransportOutcome::Delivered) => PingOutcome::Confirmed,
            Some(TransportOutcome::ConfirmedQuotaBlocked) => PingOutcome::SkippedQuotaExhausted,
            Some(TransportOutcome::AmbiguousThrottle | TransportOutcome::Error) | None => {
                PingOutcome::Failed
            }
        }),
    }
}

/// Build the Activity record for a completed slot of a validated scheduled
/// provider. `None` only for unsupported-provider plans, which validated
/// callers never produce.
pub fn activity_record(
    provider: ScheduledProvider,
    at_unix: i64,
    plan: &PingPlan,
    transport: Option<TransportOutcome>,
) -> Option<ActivityRecord> {
    classify_outcome(plan, transport).map(|outcome| ActivityRecord {
        provider: provider.provider(),
        at_unix,
        outcome,
    })
}

/// [`Provider`]-facing record builder: unsupported providers (ChatGPT,
/// Dot) never produce an Activity record and are never eligible for a
/// failure notification.
pub fn activity_record_for_provider(
    provider: Provider,
    at_unix: i64,
    plan: &PingPlan,
    transport: Option<TransportOutcome>,
) -> Option<ActivityRecord> {
    ScheduledProvider::from_provider(provider)
        .and_then(|scheduled| activity_record(scheduled, at_unix, plan, transport))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::picker::{Billing, EffortSupport, UsageEvidence};
    use crate::{Provenance, Window};

    const ROUTE: &str = "codex-work";

    fn quota(
        provider: Provider,
        window: Window,
        remaining_percent: Option<f64>,
        observed_at_unix: i64,
        resets_at_unix: Option<i64>,
        provenance: Provenance,
    ) -> Quota {
        Quota {
            provider,
            window,
            remaining_percent,
            observed_at_unix,
            resets_at_unix,
            provenance,
        }
    }

    fn fresh_quota(remaining: f64) -> Quota {
        quota(
            Provider::Codex,
            Window::Session,
            Some(remaining),
            100,
            Some(2000),
            Provenance::Reported,
        )
    }

    fn model(slug: &str, evidence: UsageEvidence) -> CatalogModel {
        CatalogModel {
            slug: slug.to_string(),
            title: slug.to_string(),
            route: ROUTE.to_string(),
            efforts: EffortSupport::Known(vec!["low".to_string()]),
            uses_reasoning: false,
            evidence,
            billing: Billing::Included,
        }
    }

    fn good_catalog() -> Vec<CatalogModel> {
        vec![model("small", UsageEvidence::VerifiedWeight(1.0))]
    }

    fn plan_with(
        quotas: Vec<Quota>,
        catalog: &[CatalogModel],
        pinned: Option<&PinnedChoice>,
    ) -> PingPlan {
        plan_ping(
            ScheduledProvider::Codex,
            quotas,
            110,
            60,
            catalog,
            ROUTE,
            pinned,
        )
    }

    fn record(plan: &PingPlan, transport: Option<TransportOutcome>) -> ActivityRecord {
        activity_record(ScheduledProvider::Codex, 110, plan, transport)
            .expect("supported provider produces a record")
    }

    #[test]
    fn exhausted_quota_skips_quietly_before_picker() {
        // Even with a broken pin, the quota skip wins and sends nothing.
        let pin = PinnedChoice {
            slug: "gone".to_string(),
            effort: Some("low".to_string()),
        };
        let plan = plan_with(vec![fresh_quota(0.0)], &good_catalog(), Some(&pin));
        assert_eq!(plan, PingPlan::SkipQuotaExhausted);

        let record = record(&plan, None);
        assert_eq!(record.outcome, PingOutcome::SkippedQuotaExhausted);
        assert!(record.is_quiet_skip());
        assert!(!record.eligible_for_failure_notification());
    }

    #[test]
    fn stale_or_derived_exhaustion_does_not_skip() {
        // Stale by age: observed 100, now 110, max_age 5.
        let stale_plan = plan_ping(
            ScheduledProvider::Codex,
            vec![fresh_quota(0.0)],
            110,
            5,
            &good_catalog(),
            ROUTE,
            None,
        );
        assert!(matches!(stale_plan, PingPlan::Send { .. }));

        let derived = quota(
            Provider::Codex,
            Window::Weekly,
            Some(0.0),
            100,
            Some(9000),
            Provenance::Derived,
        );
        let plan = plan_with(vec![derived], &good_catalog(), None);
        assert!(matches!(plan, PingPlan::Send { .. }));
    }

    #[test]
    fn send_plan_carries_resolved_model_and_effort() {
        let pin = PinnedChoice {
            slug: "small".to_string(),
            effort: Some("low".to_string()),
        };
        let plan = plan_with(vec![fresh_quota(40.0)], &good_catalog(), Some(&pin));
        assert_eq!(
            plan,
            PingPlan::Send {
                slug: "small".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn picker_unavailable_is_a_real_failure_not_a_skip() {
        let mut paid = model("paid", UsageEvidence::VerifiedWeight(0.1));
        paid.billing = Billing::PaidOnly;
        let pin = PinnedChoice {
            slug: "paid".to_string(),
            effort: Some("low".to_string()),
        };
        let plan = plan_with(vec![fresh_quota(40.0)], &[paid], Some(&pin));
        assert_eq!(
            plan,
            PingPlan::CannotSend(UnavailableReason::PaidOnlyBilling)
        );

        let record = record(&plan, None);
        assert_eq!(record.outcome, PingOutcome::Failed);
        assert!(!record.is_quiet_skip());
        assert!(record.eligible_for_failure_notification());
    }

    #[test]
    fn transport_outcomes_classify_per_contract() {
        let plan = PingPlan::Send {
            slug: "small".to_string(),
            effort: Some("low".to_string()),
        };
        let cases = [
            (Some(TransportOutcome::Delivered), PingOutcome::Confirmed),
            (
                Some(TransportOutcome::ConfirmedQuotaBlocked),
                PingOutcome::SkippedQuotaExhausted,
            ),
            (
                Some(TransportOutcome::AmbiguousThrottle),
                PingOutcome::Failed,
            ),
            (Some(TransportOutcome::Error), PingOutcome::Failed),
            (None, PingOutcome::Failed),
        ];
        for (transport, expected) in cases {
            let record = record(&plan, transport);
            assert_eq!(record.outcome, expected, "transport {transport:?}");
            assert_eq!(record.provider, Provider::Codex);
            assert_eq!(record.at_unix, 110);
        }
        // Confirmed delivery and confirmed block are both silent.
        assert!(
            !record(&plan, Some(TransportOutcome::Delivered)).eligible_for_failure_notification()
        );
        assert!(
            !record(&plan, Some(TransportOutcome::ConfirmedQuotaBlocked))
                .eligible_for_failure_notification()
        );
    }

    #[test]
    fn delivery_is_not_claimed_as_window_reset() {
        // Confirmed only means the ping was accepted; there is no reset
        // claim anywhere in the outcome/record types.
        let plan = PingPlan::Send {
            slug: "small".to_string(),
            effort: None,
        };
        let record = record(&plan, Some(TransportOutcome::Delivered));
        assert_eq!(record.outcome, PingOutcome::Confirmed);
        assert!(!record.is_quiet_skip());
        assert!(!record.eligible_for_failure_notification());
    }

    #[test]
    fn scheduled_provider_validation_accepts_only_claude_and_codex() {
        assert_eq!(
            ScheduledProvider::from_provider(Provider::Claude),
            Some(ScheduledProvider::Claude)
        );
        assert_eq!(
            ScheduledProvider::from_provider(Provider::Codex),
            Some(ScheduledProvider::Codex)
        );
        assert_eq!(ScheduledProvider::from_provider(Provider::ChatGpt), None);
        assert_eq!(ScheduledProvider::from_provider(Provider::Dot), None);
        assert_eq!(ScheduledProvider::Claude.provider(), Provider::Claude);
        assert_eq!(ScheduledProvider::Codex.provider(), Provider::Codex);
    }

    #[test]
    fn claude_scheduled_ping_plans_and_records_normally() {
        let claude_quota = quota(
            Provider::Claude,
            Window::Weekly,
            Some(50.0),
            100,
            Some(9000),
            Provenance::Reported,
        );
        let mut claude_model = model("claude-small", UsageEvidence::VerifiedWeight(1.0));
        claude_model.route = "claude-code".to_string();
        let plan = plan_ping(
            ScheduledProvider::Claude,
            vec![claude_quota],
            110,
            60,
            &[claude_model],
            "claude-code",
            None,
        );
        assert_eq!(
            plan,
            PingPlan::Send {
                slug: "claude-small".to_string(),
                effort: Some("low".to_string())
            }
        );
        let record = activity_record(
            ScheduledProvider::Claude,
            110,
            &plan,
            Some(TransportOutcome::Delivered),
        )
        .expect("Claude is a scheduled provider");
        assert_eq!(record.provider, Provider::Claude);
        assert_eq!(record.outcome, PingOutcome::Confirmed);
    }

    #[test]
    fn chatgpt_and_dot_are_ineligible_for_any_scheduled_send() {
        // Otherwise-valid data: included billing, verified weight on this
        // route, and both exhausted and fresh quotas. ChatGPT is
        // manual-only and Dot is unsupported, so nothing may send.
        for provider in [Provider::ChatGpt, Provider::Dot] {
            for remaining in [0.0, 50.0] {
                let quotas = vec![quota(
                    provider,
                    Window::Session,
                    Some(remaining),
                    100,
                    Some(2000),
                    Provenance::Reported,
                )];
                let plan =
                    plan_ping_for_provider(provider, quotas, 110, 60, &good_catalog(), ROUTE, None);
                assert_eq!(
                    plan,
                    PingPlan::UnsupportedProvider,
                    "{provider:?} at {remaining}% must never plan a scheduled send \
                     (and must not masquerade as a quota skip)"
                );
                assert_eq!(classify_outcome(&plan, None), None);
                assert_eq!(
                    classify_outcome(&plan, Some(TransportOutcome::Delivered)),
                    None
                );
                assert_eq!(
                    activity_record_for_provider(provider, 110, &plan, None),
                    None,
                    "{provider:?} must produce no Activity record \
                     (no false quota-skip history, no failure notification)"
                );
            }
        }
    }
}
