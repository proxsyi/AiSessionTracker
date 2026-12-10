//! Codex app-server usage adapter: `account/rateLimits/read`
//! (`GetAccountRateLimitsResponse`) converted into provider-neutral [`Quota`]s.
//!
//! Field names and shapes mirror the app-server JSON schema generated locally
//! from the installed Codex binary (`codex app-server generate-json-schema`,
//! codex-cli 0.166.0, verified 2026-12-09):
//!
//! - `rateLimits` — required single-bucket `RateLimitSnapshot`, described by
//!   the schema as the backward-compatible account view.
//! - `rateLimitsByLimitId` — optional map of metered buckets keyed by
//!   `limit_id`. Buckets other than the account view may be model- or
//!   feature-scoped, so they are deliberately **not** mapped to account-wide
//!   quotas in this slice.
//! - Each `RateLimitWindow` requires `usedPercent` (int32) and optionally
//!   carries `resetsAt` (unix seconds) and `windowDurationMins`.
//!
//! # Parsing
//!
//! The mirror structs carry serde derives, so the caller (see
//! `transport`) deserializes response JSON directly into them; the
//! conversion API below is unchanged. Envelope-level strictness
//! (duplicate/unknown keys, id correlation, line limits) lives in
//! `transport`, not here. No provider request is made by this module.
//!
//! # Conversion rules
//!
//! - A window becomes an account-wide [`Quota`] only when its
//!   `windowDurationMins` identifies it: 300 (five-hour rolling) →
//!   [`Window::Session`], 10080 (weekly) → [`Window::Weekly`]. Position
//!   (`primary`/`secondary`) is never trusted for classification, and any
//!   other or missing duration is skipped rather than assumed account-wide.
//! - `remaining = 100 - usedPercent`. Values outside `0..=100` are invalid
//!   and the window is skipped (`Quota::remaining_at` re-validates anyway).
//! - `resetsAt` is propagated as-is; staleness and reset expiry stay the job
//!   of [`Quota::remaining_at`] and the quota gate, not this adapter.
//! - The response carries no observation timestamp, so the caller stamps
//!   `observed_at_unix` (provenance [`Provenance::Reported`]).
//! - Credits, spend-control limits, and upsells are not allowance windows and
//!   are ignored. Token activity is never derived from rate-limit data.

use std::collections::BTreeMap;

use serde::Deserialize;

use crate::{Provenance, Provider, Quota, Window};

/// Five-hour rolling window duration reported by the backend, in minutes.
const SESSION_WINDOW_MINS: i64 = 300;
/// Weekly window duration reported by the backend, in minutes.
const WEEKLY_WINDOW_MINS: i64 = 10080;

/// Schema-shaped mirror of one `RateLimitWindow`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RateLimitWindow {
    /// Percent of the window already used. Required by the schema.
    pub used_percent: i32,
    /// Unix reset time in seconds, when the backend reports one.
    pub resets_at: Option<i64>,
    /// Window length in minutes, when the backend reports one.
    pub window_duration_mins: Option<i64>,
}

/// Schema-shaped mirror of `RateLimitSnapshot`. Every field is optional in
/// the schema; absent fields stay absent rather than being defaulted.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RateLimitSnapshot {
    pub primary: Option<RateLimitWindow>,
    pub secondary: Option<RateLimitWindow>,
    /// Metered bucket identifier (for example `codex`), when supplied.
    pub limit_id: Option<String>,
    pub limit_name: Option<String>,
}

/// Schema-shaped mirror of `GetAccountRateLimitsResponse`.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GetAccountRateLimitsResponse {
    /// Backward-compatible single-bucket account view.
    pub rate_limits: RateLimitSnapshot,
    /// Multi-bucket view; intentionally not converted to account-wide quotas.
    pub rate_limits_by_limit_id: Option<BTreeMap<String, RateLimitSnapshot>>,
    /// Account associated with the snapshot, when supplied by the backend.
    pub account_id: Option<String>,
}

impl RateLimitSnapshot {
    /// Convert the account-wide rolling/weekly windows of this snapshot.
    /// `observed_at_unix` is the caller's read time; the schema has none.
    pub fn quotas(&self, observed_at_unix: i64) -> Vec<Quota> {
        [self.primary, self.secondary]
            .into_iter()
            .flatten()
            .filter_map(|window| window_quota(window, observed_at_unix))
            .collect()
    }
}

impl GetAccountRateLimitsResponse {
    /// Deserialize a `GetAccountRateLimitsResponse` result payload.
    pub fn from_json(result_json: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(result_json)
    }

    /// Convert the single-bucket account view (`rateLimits`) to quotas.
    /// Buckets in `rateLimitsByLimitId` are not account-wide by assumption
    /// and are left unmapped in this slice.
    pub fn quotas(&self, observed_at_unix: i64) -> Vec<Quota> {
        self.rate_limits.quotas(observed_at_unix)
    }
}

fn window_quota(window: RateLimitWindow, observed_at_unix: i64) -> Option<Quota> {
    let window_kind = match window.window_duration_mins {
        Some(SESSION_WINDOW_MINS) => Window::Session,
        Some(WEEKLY_WINDOW_MINS) => Window::Weekly,
        // Missing or unrecognized duration: never assume account-wide.
        _ => return None,
    };
    if !(0..=100).contains(&window.used_percent) {
        return None;
    }
    Some(Quota {
        provider: Provider::Codex,
        window: window_kind,
        remaining_percent: Some(f64::from(100 - window.used_percent)),
        observed_at_unix,
        resets_at_unix: window.resets_at,
        provenance: Provenance::Reported,
    })
}

// ---------------------------------------------------------------------------
// Subscription-auth proof: `account/read` (`GetAccountResponse`)
// ---------------------------------------------------------------------------
//
// Schema evidence (local `generate-json-schema`, codex-cli 0.166.0,
// `v2/GetAccountResponse.json`): the response requires
// `requiresOpenaiAuth` (bool) and carries nullable `account`, a
// `oneOf` of `apiKey` | `chatgpt` {|email, planType, type|} |
// `amazonBedrock` | `gcp`. `GetAccountParams` has only an optional
// `refreshToken`, so the request needs no params. Usage/models from
// the app-server route are treated as verified ONLY when this proof
// yields a real ChatGPT subscription account; API-key, other-provider,
// null, unknown-plan, and contradictory responses are rejected
// before any rate-limit result is read.

/// Schema-shaped mirror of `GetAccountResponse`. No derived `Debug`:
/// the account identity may carry an email, which must never be
/// printed in logs or error values (see manual `Debug` below).
#[derive(Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GetAccountResponse {
    pub account: Option<Account>,
    pub requires_openai_auth: bool,
}

impl std::fmt::Debug for GetAccountResponse {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GetAccountResponse")
            .field("account", &self.account)
            .field("requires_openai_auth", &self.requires_openai_auth)
            .finish()
    }
}

/// Schema `Account` oneOf, discriminated by `type`.
/// `rename_all` names the variants; `rename_all_fields` camelCases
/// variant fields (`planType`, `workspaceName`, …) — serde does not
/// apply the former to the latter.
#[derive(Clone, PartialEq, Deserialize)]
#[serde(
    tag = "type",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum Account {
    ApiKey,
    Chatgpt {
        email: Option<String>,
        plan_type: String,
        #[serde(default)]
        workspace_name: Option<String>,
    },
    AmazonBedrock {
        #[serde(default)]
        uses_codex_managed_credentials: bool,
    },
    Gcp,
}

impl std::fmt::Debug for Account {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            // Email is PII: presence may be noted, content never printed.
            Self::Chatgpt {
                email,
                plan_type,
                workspace_name,
            } => f
                .debug_struct("Chatgpt")
                .field("email", &email.as_ref().map(|_| "<redacted>"))
                .field("plan_type", plan_type)
                .field("workspace_name", workspace_name)
                .finish(),
            Self::ApiKey => write!(f, "ApiKey"),
            Self::AmazonBedrock {
                uses_codex_managed_credentials,
            } => f
                .debug_struct("AmazonBedrock")
                .field(
                    "uses_codex_managed_credentials",
                    uses_codex_managed_credentials,
                )
                .finish(),
            Self::Gcp => write!(f, "Gcp"),
        }
    }
}

/// Plan types the schema enumerates, excluding `unknown`: a verified
/// subscription must name a real plan.
const KNOWN_PLAN_TYPES: &[&str] = &[
    "free",
    "go",
    "plus",
    "pro",
    "prolite",
    "promax",
    "team",
    "self_serve_business_prolite",
    "self_serve_business_usage_based",
    "business",
    "ent26",
    "enterprise_cbp_automation",
    "enterprise_cbp_usage_based",
    "enterprise",
    "edu",
    "edu_plus",
    "edu_pro",
    "sci",
    "sci_plus",
];

/// Schema-enumerated plan types billed by usage rather than by an
/// included subscription allowance. Identity is still ChatGPT, but
/// these are excluded from automatic/ping eligibility at the picker
/// layer — usage-based billing is never treated as included quota.
const USAGE_BASED_PLAN_TYPES: &[&str] = &[
    "self_serve_business_usage_based",
    "enterprise_cbp_usage_based",
];

/// A ChatGPT account proven by `account/read`. Account identity,
/// window inclusion, and per-model billing inclusion are distinct
/// facts: this type proves ONLY identity (and distinguishes
/// subscription vs usage-based billing). It carries no email (PII)
/// and no per-model billing claim.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct VerifiedChatGptAccount {
    pub plan_type: String,
    /// True for usage-based plans: identity verified, but NOT an
    /// included-allowance subscription.
    pub usage_based_billing: bool,
}

impl VerifiedChatGptAccount {
    /// Included-subscription eligibility basis: only non-usage-based
    /// plans may ever enter automatic/ping selection (per-model
    /// billing inclusion is still proven separately in `picker`).
    pub fn subscription_included(&self) -> bool {
        !self.usage_based_billing
    }
}

/// Why `account/read` did not prove a ChatGPT subscription. Fixed
/// variants only; nothing here echoes server payload content.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum AuthRejection {
    /// Response did not match the schema shape.
    Malformed,
    /// `account` was null (signed out).
    NotSignedIn,
    /// API-key authentication — metered billing route, never
    /// eligible for the subscription usage path.
    ApiKey,
    /// `amazonBedrock`/`gcp` account — not a ChatGPT subscription.
    OtherAccountType(&'static str),
    /// `chatgpt` type contradicted by `requiresOpenaiAuth: false`.
    Contradictory,
    /// `chatgpt` account without a usable email identity.
    IncompleteIdentity,
    /// Plan type missing from the schema's known plans (incl. `unknown`).
    UnknownPlan,
}

impl std::fmt::Display for AuthRejection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Malformed => write!(f, "account response did not match the expected schema"),
            Self::NotSignedIn => write!(f, "no account is signed in"),
            Self::ApiKey => write!(f, "API-key authentication is not a ChatGPT subscription"),
            Self::OtherAccountType(kind) => {
                write!(f, "account type {kind} is not a ChatGPT subscription")
            }
            Self::Contradictory => write!(f, "account response is contradictory"),
            Self::IncompleteIdentity => write!(f, "ChatGPT account lacks a usable identity"),
            Self::UnknownPlan => write!(f, "ChatGPT account plan is not a known subscription plan"),
        }
    }
}

impl GetAccountResponse {
    /// Deserialize an `account/read` result payload.
    pub fn from_json(result_json: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(result_json)
    }

    /// Prove a ChatGPT subscription, fail-closed on every other
    /// shape (see module section above).
    pub fn verified_chatgpt_subscription(&self) -> Result<VerifiedChatGptAccount, AuthRejection> {
        match &self.account {
            None => Err(AuthRejection::NotSignedIn),
            Some(Account::ApiKey) => Err(AuthRejection::ApiKey),
            Some(Account::AmazonBedrock { .. }) => {
                Err(AuthRejection::OtherAccountType("amazonBedrock"))
            }
            Some(Account::Gcp) => Err(AuthRejection::OtherAccountType("gcp")),
            Some(Account::Chatgpt {
                email, plan_type, ..
            }) => {
                if !self.requires_openai_auth {
                    return Err(AuthRejection::Contradictory);
                }
                match email {
                    Some(email) if !email.trim().is_empty() => {}
                    _ => return Err(AuthRejection::IncompleteIdentity),
                }
                if !KNOWN_PLAN_TYPES.contains(&plan_type.as_str()) {
                    return Err(AuthRejection::UnknownPlan);
                }
                Ok(VerifiedChatGptAccount {
                    plan_type: plan_type.clone(),
                    usage_based_billing: USAGE_BASED_PLAN_TYPES.contains(&plan_type.as_str()),
                })
            }
        }
    }
}

/// Deserialize-and-prove in one step for the transport/process layer.
pub fn verified_chatgpt_subscription(
    result_json: &str,
) -> Result<VerifiedChatGptAccount, AuthRejection> {
    GetAccountResponse::from_json(result_json)
        .map_err(|_| AuthRejection::Malformed)?
        .verified_chatgpt_subscription()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Reading;

    fn window(used_percent: i32, resets_at: Option<i64>, mins: Option<i64>) -> RateLimitWindow {
        RateLimitWindow {
            used_percent,
            resets_at,
            window_duration_mins: mins,
        }
    }

    fn snapshot(
        primary: Option<RateLimitWindow>,
        secondary: Option<RateLimitWindow>,
    ) -> RateLimitSnapshot {
        RateLimitSnapshot {
            primary,
            secondary,
            limit_id: None,
            limit_name: None,
        }
    }

    fn response(snap: RateLimitSnapshot) -> GetAccountRateLimitsResponse {
        GetAccountRateLimitsResponse {
            rate_limits: snap,
            rate_limits_by_limit_id: None,
            account_id: None,
        }
    }

    #[test]
    fn rolling_and_weekly_windows_become_quotas() {
        let resp = response(snapshot(
            Some(window(25, Some(2000), Some(300))),
            Some(window(90, Some(9000), Some(10080))),
        ));
        let quotas = resp.quotas(1000);
        assert_eq!(quotas.len(), 2);

        let session = quotas[0];
        assert_eq!(session.provider, Provider::Codex);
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
    fn classification_uses_duration_not_position() {
        // Weekly in `primary`, rolling in `secondary`: duration decides.
        let quotas = snapshot(
            Some(window(40, None, Some(10080))),
            Some(window(40, None, Some(300))),
        )
        .quotas(1000);
        assert_eq!(quotas.len(), 2);
        assert_eq!(quotas[0].window, Window::Weekly);
        assert_eq!(quotas[1].window, Window::Session);
    }

    #[test]
    fn fully_used_window_is_zero_remaining_not_absent() {
        let quotas = snapshot(Some(window(100, Some(2000), Some(300))), None).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_percent, Some(0.0));
        assert_eq!(quotas[0].remaining_at(1005, 60), Reading::Known(0.0));
    }

    #[test]
    fn unused_window_is_full_remaining() {
        let quotas = snapshot(None, Some(window(0, Some(9000), Some(10080)))).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].remaining_percent, Some(100.0));
    }

    #[test]
    fn out_of_range_used_percent_is_skipped() {
        let quotas = snapshot(
            Some(window(-5, Some(2000), Some(300))),
            Some(window(101, Some(9000), Some(10080))),
        )
        .quotas(1000);
        assert!(quotas.is_empty());
    }

    #[test]
    fn missing_duration_is_not_assumed_account_wide() {
        let quotas = snapshot(
            Some(window(50, Some(2000), None)),
            Some(window(50, Some(9000), None)),
        )
        .quotas(1000);
        assert!(quotas.is_empty());
    }

    #[test]
    fn unsupported_durations_are_skipped() {
        for mins in [60_i64, 1440, 4320, 20160] {
            let quotas = snapshot(Some(window(50, Some(2000), Some(mins))), None).quotas(1000);
            assert!(quotas.is_empty(), "{mins} mins must not map account-wide");
        }
    }

    #[test]
    fn absent_windows_yield_no_quotas() {
        assert!(snapshot(None, None).quotas(1000).is_empty());
    }

    #[test]
    fn missing_reset_time_is_preserved_as_none() {
        let quotas = snapshot(Some(window(80, None, Some(300))), None).quotas(1000);
        assert_eq!(quotas.len(), 1);
        assert_eq!(quotas[0].resets_at_unix, None);
        // Freshness then depends only on age.
        assert_eq!(quotas[0].remaining_at(1005, 60), Reading::Known(20.0));
        assert_eq!(quotas[0].remaining_at(2000, 60), Reading::Stale);
    }

    #[test]
    fn reset_and_age_staleness_stay_with_the_core_reading() {
        // Adapter propagates fields; remaining_at decides staleness.
        let quotas = snapshot(Some(window(100, Some(140), Some(300))), None).quotas(100);
        assert_eq!(quotas.len(), 1);
        // Fresh and exhausted before reset...
        assert_eq!(quotas[0].remaining_at(120, 60), Reading::Known(0.0));
        // ...stale once the reset time has passed.
        assert_eq!(quotas[0].remaining_at(140, 60), Reading::Stale);
        // ...and stale once older than max_age.
        let quotas = snapshot(Some(window(100, Some(9000), Some(300))), None).quotas(100);
        assert_eq!(quotas[0].remaining_at(500, 60), Reading::Stale);
    }

    #[test]
    fn multi_bucket_view_is_not_mapped_account_wide() {
        let mut by_limit_id = BTreeMap::new();
        by_limit_id.insert(
            "codex".to_string(),
            snapshot(Some(window(100, Some(2000), Some(300))), None),
        );
        let mut resp = response(snapshot(Some(window(10, Some(2000), Some(300))), None));
        resp.rate_limits_by_limit_id = Some(by_limit_id);
        resp.account_id = Some("acct_synthetic".to_string());

        let quotas = resp.quotas(1000);
        assert_eq!(
            quotas.len(),
            1,
            "only the single-bucket account view converts"
        );
        assert_eq!(quotas[0].remaining_percent, Some(90.0));
    }

    fn account_json(account: &str, requires: bool) -> String {
        format!("{{\"account\":{account},\"requiresOpenaiAuth\":{requires}}}")
    }

    #[test]
    fn chatgpt_subscription_account_is_verified() {
        // Exact shape of the locally generated GetAccountResponse
        // schema (chatgpt variant: email/planType/type required,
        // workspaceName optional-nullable).
        let json = account_json(
            "{\"type\":\"chatgpt\",\"email\":\"a@b.example\",\"planType\":\"plus\",\"workspaceName\":null}",
            true,
        );
        let verified = verified_chatgpt_subscription(&json).unwrap();
        assert_eq!(verified.plan_type, "plus");
        assert!(!verified.usage_based_billing);
        assert!(verified.subscription_included());
    }

    #[test]
    fn usage_based_plan_verifies_identity_but_is_not_included_subscription() {
        for plan in [
            "self_serve_business_usage_based",
            "enterprise_cbp_usage_based",
        ] {
            let json = account_json(
                &format!(
                    "{{\"type\":\"chatgpt\",\"email\":\"a@b.example\",\"planType\":\"{plan}\"}}"
                ),
                true,
            );
            let verified = verified_chatgpt_subscription(&json).unwrap();
            assert_eq!(verified.plan_type, plan);
            assert!(verified.usage_based_billing, "{plan} is usage-based");
            assert!(
                !verified.subscription_included(),
                "{plan} must be excluded from automatic/ping eligibility"
            );
        }
    }

    #[test]
    fn account_debug_never_prints_email_pii() {
        let json = account_json(
            "{\"type\":\"chatgpt\",\"email\":\"secret-person@example.com\",\"planType\":\"pro\"}",
            true,
        );
        let response = GetAccountResponse::from_json(&json).unwrap();
        let rendered = format!("{response:?}");
        assert!(
            !rendered.contains("secret-person@example.com"),
            "email leaked: {rendered}"
        );
        assert!(rendered.contains("<redacted>"));
    }

    #[test]
    fn api_key_and_other_provider_accounts_are_rejected() {
        assert_eq!(
            verified_chatgpt_subscription(&account_json("{\"type\":\"apiKey\"}", true)),
            Err(AuthRejection::ApiKey)
        );
        assert_eq!(
            verified_chatgpt_subscription(&account_json("{\"type\":\"amazonBedrock\"}", true)),
            Err(AuthRejection::OtherAccountType("amazonBedrock"))
        );
        assert_eq!(
            verified_chatgpt_subscription(&account_json("{\"type\":\"gcp\"}", true)),
            Err(AuthRejection::OtherAccountType("gcp"))
        );
        assert_eq!(
            verified_chatgpt_subscription(&account_json("null", true)),
            Err(AuthRejection::NotSignedIn)
        );
    }

    #[test]
    fn contradictory_or_incomplete_chatgpt_accounts_are_rejected() {
        // chatgpt type but OpenAI auth not required: contradiction.
        assert_eq!(
            verified_chatgpt_subscription(&account_json(
                "{\"type\":\"chatgpt\",\"email\":\"a@b.example\",\"planType\":\"plus\"}",
                false,
            )),
            Err(AuthRejection::Contradictory)
        );
        // Null / blank / absent email identity. (Absent deserializes
        // as None for Option fields; still incomplete identity.)
        for account in [
            "{\"type\":\"chatgpt\",\"email\":null,\"planType\":\"pro\"}",
            "{\"type\":\"chatgpt\",\"email\":\"\",\"planType\":\"pro\"}",
            "{\"type\":\"chatgpt\",\"planType\":\"pro\"}",
        ] {
            let json = account_json(account, true);
            assert_eq!(
                verified_chatgpt_subscription(&json),
                Err(AuthRejection::IncompleteIdentity),
                "account {account} must not verify"
            );
        }
        // Schema `unknown` plan and unlisted plans never verify.
        for plan in ["unknown", "lifetime-plus"] {
            let json = account_json(
                &format!(
                    "{{\"type\":\"chatgpt\",\"email\":\"a@b.example\",\"planType\":\"{plan}\"}}"
                ),
                true,
            );
            assert_eq!(
                verified_chatgpt_subscription(&json),
                Err(AuthRejection::UnknownPlan),
                "plan {plan} must not verify"
            );
        }
    }

    #[test]
    fn malformed_account_responses_are_rejected() {
        for json in [
            "{}",
            "{\"account\":{\"type\":\"oauth\"},\"requiresOpenaiAuth\":true}",
            "not json",
        ] {
            assert_eq!(
                verified_chatgpt_subscription(json),
                Err(AuthRejection::Malformed),
                "must reject: {json}"
            );
        }
    }
}
