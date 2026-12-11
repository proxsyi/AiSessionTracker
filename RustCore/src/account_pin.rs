//! Explicit two-step Codex account pin: observe, then confirm.
//!
//! Trust model (see `docs/FEATURE_PARITY.md`, "Codex account pin"):
//!
//! 1. **Observe (no trust).** [`UnconfirmedAccountObservation`] pairs
//!    the raw `accountId` from an UNSCOPED `account/rateLimits/read`
//!    with the human-readable identity (`email`, `workspaceName`,
//!    `planType`) from `account/read` on the SAME live session. It is
//!    observation only: it is never an `expectedAccountScope`, its
//!    envelope has no `accountScope` key and a different `status`, so
//!    the bound-allowance decoder rejects it, and it carries the
//!    notice [`UNCONFIRMED_NOTICE`].
//! 2. **Confirm (human).** [`confirm_account_pin`] is the only way to
//!    obtain a [`ConfirmedAccountPin`]. Its input
//!    ([`PinConfirmation`]) must repeat every identity field the
//!    human was shown plus an explicit `humanConfirmed: true`; a bare
//!    id, a missing field or a `false` flag is refused.
//! 3. **Switch.** A later observation with a different `accountId`
//!    does not match the pin ([`ConfirmedAccountPin::matches`]); it
//!    never replaces it. Only a fresh observe + confirm does.
//!
//! This module never persists anything and never spawns a process;
//! storage of the pin is the caller's decision. Nothing in the shipped
//! app calls it.

use crate::codex::{
    Account, AuthRejection, GetAccountRateLimitsResponse, GetAccountResponse,
    is_known_subscription_plan,
};
use serde::{Deserialize, Deserializer};

pub const PIN_SCHEMA_VERSION: u32 = 1;

/// Printed with every unconfirmed observation, verbatim.
pub const UNCONFIRMED_NOTICE: &str = "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned.";

const MAX_ACCOUNT_ID_CHARS: usize = 1024;
const MAX_EMAIL_CHARS: usize = 320;
const MAX_WORKSPACE_CHARS: usize = 256;

/// Fixed variants only: nothing here echoes an id, email or payload.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum PinError {
    /// `account/read` did not prove a ChatGPT subscription.
    Auth(AuthRejection),
    /// Usage-based billing is never an included-allowance account.
    UsageBasedBilling,
    /// The rate-limits response reported no usable `accountId`, so
    /// there is nothing to pin.
    AccountIdMissing,
    /// A field is blank, oversized or contains control characters.
    InvalidField(&'static str),
    /// `humanConfirmed` was not exactly `true`.
    NotConfirmed,
    Malformed,
}

impl std::fmt::Display for PinError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Auth(rejection) => write!(f, "ChatGPT subscription not proven: {rejection}"),
            Self::UsageBasedBilling => write!(
                f,
                "ChatGPT subscription not proven: usage-based billing is not included allowance"
            ),
            Self::AccountIdMissing => write!(f, "the response reported no account id to pin"),
            Self::InvalidField(name) => write!(f, "invalid account pin field: {name}"),
            Self::NotConfirmed => write!(f, "account pin was not confirmed by a human"),
            Self::Malformed => write!(f, "invalid account pin payload"),
        }
    }
}

impl std::error::Error for PinError {}

/// The human-readable fields a person is shown before confirming.
#[derive(Clone, Eq, PartialEq)]
pub struct ShownIdentity {
    pub email: String,
    pub workspace_name: Option<String>,
    pub plan_type: String,
}

// Email is PII: never printed.
impl std::fmt::Debug for ShownIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ShownIdentity")
            .field("email", &"<redacted>")
            .field("workspace_name", &self.workspace_name)
            .field("plan_type", &self.plan_type)
            .finish()
    }
}

fn clean_field(value: &str, max: usize, name: &'static str) -> Result<String, PinError> {
    let trimmed = value.trim();
    if trimmed.is_empty() || trimmed.chars().count() > max || trimmed.chars().any(char::is_control)
    {
        return Err(PinError::InvalidField(name));
    }
    Ok(trimmed.to_owned())
}

impl ShownIdentity {
    fn validated(
        email: &str,
        workspace_name: Option<&str>,
        plan_type: &str,
    ) -> Result<Self, PinError> {
        let workspace_name = match workspace_name {
            Some(name) => Some(clean_field(name, MAX_WORKSPACE_CHARS, "workspaceName")?),
            None => None,
        };
        let plan_type = plan_type.trim();
        if !is_known_subscription_plan(plan_type) {
            return Err(PinError::InvalidField("planType"));
        }
        Ok(Self {
            email: clean_field(email, MAX_EMAIL_CHARS, "email")?,
            workspace_name,
            plan_type: plan_type.to_owned(),
        })
    }

    fn envelope(&self) -> serde_json::Value {
        serde_json::json!({
            "email": self.email,
            "workspaceName": self.workspace_name,
            "planType": self.plan_type,
        })
    }

    /// Extract and validate the identity from an `account/read`
    /// response, proving a ChatGPT subscription first (same gate as
    /// every other read). Usage-based plans are refused.
    pub fn from_account_response(response: &GetAccountResponse) -> Result<Self, PinError> {
        let verified = response
            .verified_chatgpt_subscription()
            .map_err(PinError::Auth)?;
        if !verified.subscription_included() {
            return Err(PinError::UsageBasedBilling);
        }
        match &response.account {
            Some(Account::Chatgpt {
                email,
                plan_type,
                workspace_name,
            }) => Self::validated(
                email.as_deref().unwrap_or(""),
                workspace_name.as_deref(),
                plan_type,
            ),
            _ => Err(PinError::Auth(AuthRejection::Malformed)),
        }
    }
}

/// Raw `accountId` plus the identity shown for it, from one live
/// session. **Unconfirmed**: not a scope, not trusted, cannot be
/// built outside the fetch path.
#[derive(Clone, Eq, PartialEq)]
pub struct UnconfirmedAccountObservation {
    account_id: String,
    identity: ShownIdentity,
    observed_at_unix: i64,
}

impl std::fmt::Debug for UnconfirmedAccountObservation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UnconfirmedAccountObservation")
            .field("account_id", &"<redacted>")
            .field("identity", &self.identity)
            .field("observed_at_unix", &self.observed_at_unix)
            .finish()
    }
}

impl UnconfirmedAccountObservation {
    /// Combine an already-validated identity with the `accountId` of
    /// an unscoped rate-limits response. No scope is enforced: this
    /// is the one place the id is read as unbound, by design.
    pub fn from_responses(
        identity: ShownIdentity,
        rate_limits: &GetAccountRateLimitsResponse,
        observed_at_unix: i64,
    ) -> Result<Self, PinError> {
        let account_id = rate_limits
            .account_id
            .as_deref()
            .ok_or(PinError::AccountIdMissing)?;
        let account_id = match clean_field(account_id, MAX_ACCOUNT_ID_CHARS, "accountId") {
            Ok(id) => id,
            Err(_) => return Err(PinError::AccountIdMissing),
        };
        Ok(Self {
            account_id,
            identity,
            observed_at_unix,
        })
    }

    pub fn account_id(&self) -> &str {
        &self.account_id
    }

    pub fn identity(&self) -> &ShownIdentity {
        &self.identity
    }

    pub fn observed_at_unix(&self) -> i64 {
        self.observed_at_unix
    }

    /// Typed helper output. Deliberately has no `accountScope` and no
    /// `route`, and a distinct `status`, so the bound-allowance
    /// decoder can never accept it as a snapshot.
    pub fn envelope(&self) -> serde_json::Value {
        serde_json::json!({
            "schemaVersion": PIN_SCHEMA_VERSION,
            "status": "unconfirmedObservation",
            "confirmed": false,
            "notice": UNCONFIRMED_NOTICE,
            "accountId": self.account_id,
            "email": self.identity.email,
            "workspaceName": self.identity.workspace_name,
            "planType": self.identity.plan_type,
            "observedAtUnix": self.observed_at_unix,
        })
    }
}

/// Require the key to be present (null allowed), so a confirmation
/// cannot silently omit a field the human was shown.
fn present<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    Option::<String>::deserialize(deserializer)
}

/// Everything the human was shown, repeated, plus the flag. There is
/// no constructor that takes a bare id.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PinConfirmation {
    account_id: String,
    email: String,
    #[serde(deserialize_with = "present")]
    workspace_name: Option<String>,
    plan_type: String,
    human_confirmed: bool,
}

impl PinConfirmation {
    pub fn new(observation: &UnconfirmedAccountObservation, human_confirmed: bool) -> Self {
        Self {
            account_id: observation.account_id.clone(),
            email: observation.identity.email.clone(),
            workspace_name: observation.identity.workspace_name.clone(),
            plan_type: observation.identity.plan_type.clone(),
            human_confirmed,
        }
    }
}

/// A human-confirmed trusted scope. Only [`confirm_account_pin`]
/// builds one.
#[derive(Clone, Eq, PartialEq)]
pub struct ConfirmedAccountPin {
    expected_account_scope: String,
    identity: ShownIdentity,
    confirmed_at_unix: i64,
}

impl std::fmt::Debug for ConfirmedAccountPin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ConfirmedAccountPin")
            .field("expected_account_scope", &"<redacted>")
            .field("identity", &self.identity)
            .field("confirmed_at_unix", &self.confirmed_at_unix)
            .finish()
    }
}

/// The only way to obtain a [`ConfirmedAccountPin`]: fails closed
/// unless `human_confirmed` is `true` and every shown field is valid.
pub fn confirm_account_pin(
    confirmation: &PinConfirmation,
    confirmed_at_unix: i64,
) -> Result<ConfirmedAccountPin, PinError> {
    if !confirmation.human_confirmed {
        return Err(PinError::NotConfirmed);
    }
    let identity = ShownIdentity::validated(
        &confirmation.email,
        confirmation.workspace_name.as_deref(),
        &confirmation.plan_type,
    )?;
    Ok(ConfirmedAccountPin {
        expected_account_scope: clean_field(
            &confirmation.account_id,
            MAX_ACCOUNT_ID_CHARS,
            "accountId",
        )?,
        identity,
        confirmed_at_unix,
    })
}

impl ConfirmedAccountPin {
    pub fn expected_account_scope(&self) -> &str {
        &self.expected_account_scope
    }

    pub fn identity(&self) -> &ShownIdentity {
        &self.identity
    }

    pub fn confirmed_at_unix(&self) -> i64 {
        self.confirmed_at_unix
    }

    /// True only when a later observation reports the pinned id. A
    /// different id is an account switch: it never re-pins.
    pub fn matches(&self, observation: &UnconfirmedAccountObservation) -> bool {
        observation.account_id == self.expected_account_scope
    }

    pub fn envelope(&self) -> serde_json::Value {
        serde_json::json!({
            "schemaVersion": PIN_SCHEMA_VERSION,
            "status": "confirmedPin",
            "expectedAccountScope": self.expected_account_scope,
            "confirmedIdentity": self.identity.envelope(),
            "confirmedAtUnix": self.confirmed_at_unix,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account(json: &str) -> GetAccountResponse {
        GetAccountResponse::from_json(json).unwrap()
    }

    fn plus_account() -> GetAccountResponse {
        account(
            r#"{"account":{"type":"chatgpt","email":"a@b.example","planType":"plus","workspaceName":"Team A"},"requiresOpenaiAuth":true}"#,
        )
    }

    fn limits(account_id: Option<&str>) -> GetAccountRateLimitsResponse {
        let mut value = serde_json::json!({
            "rateLimits": {"primary": {"usedPercent": 10, "windowDurationMins": 300}},
        });
        if let Some(id) = account_id {
            value["accountId"] = serde_json::json!(id);
        }
        GetAccountRateLimitsResponse::from_json(&value.to_string()).unwrap()
    }

    fn observe(account_id: &str) -> UnconfirmedAccountObservation {
        let identity = ShownIdentity::from_account_response(&plus_account()).unwrap();
        UnconfirmedAccountObservation::from_responses(identity, &limits(Some(account_id)), 100)
            .unwrap()
    }

    #[test]
    fn observation_pairs_id_with_identity_and_is_labeled_unconfirmed() {
        let observation = observe("acct-1");
        let envelope = observation.envelope();
        assert_eq!(envelope["status"], "unconfirmedObservation");
        assert_eq!(envelope["confirmed"], false);
        assert_eq!(envelope["notice"], UNCONFIRMED_NOTICE);
        assert_eq!(envelope["accountId"], "acct-1");
        assert_eq!(envelope["email"], "a@b.example");
        assert_eq!(envelope["workspaceName"], "Team A");
        assert_eq!(envelope["planType"], "plus");
    }

    #[test]
    fn observation_envelope_cannot_pass_as_a_bound_snapshot() {
        let envelope = observe("acct-1").envelope();
        for key in [
            "accountScope",
            "route",
            "observations",
            "expectedAccountScope",
        ] {
            assert!(envelope.get(key).is_none(), "unexpected key {key}");
        }
    }

    #[test]
    fn observation_requires_an_account_id() {
        let identity = ShownIdentity::from_account_response(&plus_account()).unwrap();
        for response in [limits(None), limits(Some("  ")), limits(Some("a\u{7}b"))] {
            assert_eq!(
                UnconfirmedAccountObservation::from_responses(identity.clone(), &response, 1),
                Err(PinError::AccountIdMissing)
            );
        }
    }

    #[test]
    fn identity_requires_an_included_chatgpt_subscription() {
        for (json, expected) in [
            (
                r#"{"account":null,"requiresOpenaiAuth":true}"#,
                PinError::Auth(AuthRejection::NotSignedIn),
            ),
            (
                r#"{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}"#,
                PinError::Auth(AuthRejection::ApiKey),
            ),
            (
                r#"{"account":{"type":"chatgpt","email":null,"planType":"plus"},"requiresOpenaiAuth":true}"#,
                PinError::Auth(AuthRejection::IncompleteIdentity),
            ),
            (
                r#"{"account":{"type":"chatgpt","email":"a@b.example","planType":"self_serve_business_usage_based"},"requiresOpenaiAuth":true}"#,
                PinError::UsageBasedBilling,
            ),
        ] {
            assert_eq!(
                ShownIdentity::from_account_response(&account(json)),
                Err(expected)
            );
        }
    }

    #[test]
    fn confirmation_requires_the_human_flag() {
        let observation = observe("acct-1");
        assert_eq!(
            confirm_account_pin(&PinConfirmation::new(&observation, false), 5),
            Err(PinError::NotConfirmed)
        );
        let pin = confirm_account_pin(&PinConfirmation::new(&observation, true), 5).unwrap();
        assert_eq!(pin.expected_account_scope(), "acct-1");
        assert_eq!(pin.identity().email, "a@b.example");
        assert_eq!(pin.confirmed_at_unix(), 5);
        let envelope = pin.envelope();
        assert_eq!(envelope["status"], "confirmedPin");
        assert_eq!(envelope["expectedAccountScope"], "acct-1");
        assert_eq!(envelope["confirmedIdentity"]["planType"], "plus");
    }

    #[test]
    fn confirmation_json_requires_every_shown_field_and_rejects_extras() {
        let full = r#"{"accountId":"acct-1","email":"a@b.example","workspaceName":null,"planType":"plus","humanConfirmed":true}"#;
        let parsed: PinConfirmation = serde_json::from_str(full).unwrap();
        assert!(confirm_account_pin(&parsed, 1).is_ok());
        for broken in [
            r#"{"accountId":"acct-1","humanConfirmed":true}"#,
            r#"{"accountId":"acct-1","email":"a@b.example","planType":"plus","humanConfirmed":true}"#,
            r#"{"email":"a@b.example","workspaceName":null,"planType":"plus","humanConfirmed":true}"#,
            r#"{"accountId":"acct-1","email":"a@b.example","workspaceName":null,"planType":"plus"}"#,
            r#"{"accountId":"acct-1","email":"a@b.example","workspaceName":null,"planType":"plus","humanConfirmed":"yes"}"#,
            r#"{"accountId":"acct-1","email":"a@b.example","workspaceName":null,"planType":"plus","humanConfirmed":true,"x":1}"#,
        ] {
            assert!(
                serde_json::from_str::<PinConfirmation>(broken).is_err(),
                "{broken}"
            );
        }
    }

    #[test]
    fn confirmation_rejects_blank_or_invalid_shown_fields() {
        for (id, email, plan) in [
            ("  ", "a@b.example", "plus"),
            ("acct-1", "  ", "plus"),
            ("acct-1", "a@b.example", "unknown"),
            ("acct-1", "a@b.example", ""),
            ("acct-1", "a\n@b.example", "plus"),
        ] {
            let json = serde_json::json!({
                "accountId": id, "email": email, "workspaceName": null,
                "planType": plan, "humanConfirmed": true,
            })
            .to_string();
            let parsed: PinConfirmation = serde_json::from_str(&json).unwrap();
            assert!(
                matches!(
                    confirm_account_pin(&parsed, 1),
                    Err(PinError::InvalidField(_))
                ),
                "{json}"
            );
        }
    }

    #[test]
    fn account_switch_does_not_match_and_does_not_repin() {
        let pin = confirm_account_pin(&PinConfirmation::new(&observe("acct-1"), true), 1).unwrap();
        assert!(pin.matches(&observe("acct-1")));
        assert!(!pin.matches(&observe("acct-2")));
        // The pin is unchanged by observing another account.
        assert_eq!(pin.expected_account_scope(), "acct-1");
    }

    #[test]
    fn debug_output_never_prints_ids_or_email() {
        let observation = observe("acct-SECRET-MARKER");
        let pin = confirm_account_pin(&PinConfirmation::new(&observation, true), 1).unwrap();
        for text in [format!("{observation:?}"), format!("{pin:?}")] {
            assert!(!text.contains("SECRET-MARKER"), "{text}");
            assert!(!text.contains("a@b.example"), "{text}");
        }
    }
}
