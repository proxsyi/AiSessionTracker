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

use crate::{
    Provenance, Provider, Quota, Window,
    transport::{LineTransport, Session},
};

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

/// Selected terminal route this seam accepts observations for.
pub const CODEX_TERMINAL_ROUTE: &str = "codex-terminal";
/// Current allowance-observation schema version; anything else
/// fails closed at acceptance.
pub const CODEX_ALLOWANCE_SCHEMA_VERSION: u32 = 1;
/// Hard freshness ceiling for accepted observations, applied on
/// top of the caller's own max-age bound.
const MAX_ALLOWANCE_FRESHNESS_SECS: i64 = 7 * 24 * 60 * 60;

/// One typed read-only allowance/reset observation for the
/// selected Codex terminal route and account scope. Built from
/// reported rate-limit windows only; missing windows stay absent,
/// never substituted.
#[derive(Clone, PartialEq)]
pub struct CodexAllowanceObservation {
    route: String,
    /// Account scope taken verbatim from the response's own
    /// validated `accountId` — never caller-stamped.
    account_scope: String,
    window: Window,
    remaining_percent: f64,
    resets_at_unix: Option<i64>,
    observed_at_unix: i64,
    schema_version: u32,
}

impl CodexAllowanceObservation {
    /// Construct from a reported quota under a validated account
    /// scope. Private: only this module's fetch path builds
    /// observations, so external callers cannot forge trusted
    /// route/account fields.
    fn from_reported(
        account_scope: &str,
        window: Window,
        remaining_percent: f64,
        resets_at_unix: Option<i64>,
        observed_at_unix: i64,
    ) -> Self {
        Self {
            route: CODEX_TERMINAL_ROUTE.to_string(),
            account_scope: account_scope.to_string(),
            window,
            remaining_percent,
            resets_at_unix,
            observed_at_unix,
            schema_version: CODEX_ALLOWANCE_SCHEMA_VERSION,
        }
    }

    pub fn route(&self) -> &str {
        &self.route
    }
    pub fn account_scope(&self) -> &str {
        &self.account_scope
    }
    pub fn window(&self) -> Window {
        self.window
    }
    pub fn remaining_percent(&self) -> f64 {
        self.remaining_percent
    }
    pub fn resets_at_unix(&self) -> Option<i64> {
        self.resets_at_unix
    }
    pub fn observed_at_unix(&self) -> i64 {
        self.observed_at_unix
    }
    pub fn schema_version(&self) -> u32 {
        self.schema_version
    }
}

/// Manual `Debug`: the account scope is an identifier and must
/// never be emitted into logs/errors.
impl std::fmt::Debug for CodexAllowanceObservation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CodexAllowanceObservation")
            .field("route", &self.route)
            .field("account_scope", &"<redacted>")
            .field("window", &self.window)
            .field("remaining_percent", &self.remaining_percent)
            .field("resets_at_unix", &self.resets_at_unix)
            .field("observed_at_unix", &self.observed_at_unix)
            .field("schema_version", &self.schema_version)
            .finish()
    }
}

/// Why an observation was rejected at acceptance. Fixed variants
/// only; no server payload content is echoed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AllowanceAcceptError {
    EmptyScope,
    RouteMismatch,
    AccountMismatch,
    SchemaVersionMismatch,
    InvalidRemaining,
    InvalidReference,
    FutureObservation,
    Stale,
}

fn allowance_is_fresh(observed_at_unix: i64, reference_time_unix: i64, max_age_secs: i64) -> bool {
    if max_age_secs <= 0 || observed_at_unix > reference_time_unix {
        return false;
    }
    // Checked subtraction: extreme signed inputs age-overflow to
    // "not fresh" instead of wrapping or panicking.
    match reference_time_unix.checked_sub(observed_at_unix) {
        Some(age) => age <= max_age_secs.min(MAX_ALLOWANCE_FRESHNESS_SECS),
        None => false,
    }
}

/// Observations accepted for one selected route + account scope.
/// Observations for any other route/account, stale or future-dated
/// observations, and wrong-schema rows are rejected without
/// overwriting what is already stored; reads return `None` for
/// absent or stale windows instead of substituting another
/// window's or account's data.
#[derive(Clone, Debug, PartialEq)]
pub struct CodexAllowanceBook {
    route: String,
    account_scope: String,
    observations: Vec<CodexAllowanceObservation>,
}

impl CodexAllowanceBook {
    pub fn new(route: &str, account_scope: &str) -> Result<Self, AllowanceAcceptError> {
        if route != CODEX_TERMINAL_ROUTE {
            return Err(AllowanceAcceptError::RouteMismatch);
        }
        let account_scope = account_scope.trim();
        if account_scope.is_empty() {
            return Err(AllowanceAcceptError::EmptyScope);
        }
        Ok(Self {
            route: route.to_string(),
            account_scope: account_scope.to_string(),
            observations: Vec::new(),
        })
    }

    fn validate(
        &self,
        observation: &CodexAllowanceObservation,
        reference_time_unix: i64,
        max_age_secs: i64,
    ) -> Result<(), AllowanceAcceptError> {
        if observation.schema_version != CODEX_ALLOWANCE_SCHEMA_VERSION {
            return Err(AllowanceAcceptError::SchemaVersionMismatch);
        }
        if observation.route != self.route {
            return Err(AllowanceAcceptError::RouteMismatch);
        }
        if observation.account_scope.trim() != self.account_scope {
            return Err(AllowanceAcceptError::AccountMismatch);
        }
        if !observation.remaining_percent.is_finite()
            || !(0.0..=100.0).contains(&observation.remaining_percent)
        {
            return Err(AllowanceAcceptError::InvalidRemaining);
        }
        if max_age_secs <= 0 {
            return Err(AllowanceAcceptError::InvalidReference);
        }
        if observation.observed_at_unix > reference_time_unix {
            return Err(AllowanceAcceptError::FutureObservation);
        }
        if !allowance_is_fresh(
            observation.observed_at_unix,
            reference_time_unix,
            max_age_secs,
        ) {
            return Err(AllowanceAcceptError::Stale);
        }
        Ok(())
    }

    /// Accept one observation. The newest observation per window
    /// wins; an older duplicate never displaces a newer stored one.
    pub fn accept(
        &mut self,
        observation: &CodexAllowanceObservation,
        reference_time_unix: i64,
        max_age_secs: i64,
    ) -> Result<(), AllowanceAcceptError> {
        self.validate(observation, reference_time_unix, max_age_secs)?;
        self.store(observation.clone());
        Ok(())
    }

    /// Accept a fetched batch atomically: every row validates
    /// before any row is stored.
    pub fn accept_all(
        &mut self,
        observations: &[CodexAllowanceObservation],
        reference_time_unix: i64,
        max_age_secs: i64,
    ) -> Result<(), AllowanceAcceptError> {
        for observation in observations {
            self.validate(observation, reference_time_unix, max_age_secs)?;
        }
        for observation in observations {
            self.store(observation.clone());
        }
        Ok(())
    }

    fn store(&mut self, observation: CodexAllowanceObservation) {
        if let Some(existing) = self
            .observations
            .iter_mut()
            .find(|stored| stored.window == observation.window)
        {
            if observation.observed_at_unix >= existing.observed_at_unix {
                *existing = observation;
            }
        } else {
            self.observations.push(observation);
        }
    }

    /// Fresh observation for `window`, or `None` when absent or
    /// stale at `reference_time_unix` — never a substitute.
    pub fn observation(
        &self,
        window: Window,
        reference_time_unix: i64,
        max_age_secs: i64,
    ) -> Option<&CodexAllowanceObservation> {
        self.observations.iter().find(|observation| {
            observation.window == window
                && allowance_is_fresh(
                    observation.observed_at_unix,
                    reference_time_unix,
                    max_age_secs,
                )
        })
    }

    pub fn observations(&self) -> &[CodexAllowanceObservation] {
        &self.observations
    }
}

/// Why allowance fetching failed. Fixed variants only; transport
/// errors keep their redacted shape and malformed payloads are
/// never echoed.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum CodexAllowanceFetchError {
    EmptyScope,
    Transport(crate::transport::SessionError),
    Malformed,
    AccountMismatch,
}

impl From<crate::transport::SessionError> for CodexAllowanceFetchError {
    fn from(error: crate::transport::SessionError) -> Self {
        Self::Transport(error)
    }
}

/// Outcome of one read-only allowance read. `Bound` snapshots are
/// tied to the account identity the response itself reported;
/// `SessionOnly` readings carry reported quotas with no account
/// binding at all — they can never be stamped, stored under a
/// selected account, or fed to ranking/auto/ping selection.
///
/// The kind is private and the only constructor is the fetch path
/// below: external callers cannot manufacture a `Bound` read (with
/// any scope, even an empty observation list) and there is no
/// public serializer that attaches an arbitrary scope. `Debug`
/// never prints the response-reported scope.
#[derive(Clone, PartialEq)]
pub struct CodexAllowanceRead {
    kind: CodexAllowanceReadKind,
}

#[derive(Clone, PartialEq)]
enum CodexAllowanceReadKind {
    Bound {
        account_scope: String,
        observations: Vec<CodexAllowanceObservation>,
    },
    SessionOnly {
        quotas: Vec<Quota>,
    },
}

impl std::fmt::Debug for CodexAllowanceRead {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.kind {
            CodexAllowanceReadKind::Bound { observations, .. } => f
                .debug_struct("CodexAllowanceRead::Bound")
                .field("account_scope", &"<redacted>")
                .field("observations", observations)
                .finish(),
            CodexAllowanceReadKind::SessionOnly { quotas } => f
                .debug_struct("CodexAllowanceRead::SessionOnly")
                .field("quotas", quotas)
                .finish(),
        }
    }
}

impl CodexAllowanceRead {
    fn bound(account_scope: String, observations: Vec<CodexAllowanceObservation>) -> Self {
        Self {
            kind: CodexAllowanceReadKind::Bound {
                account_scope,
                observations,
            },
        }
    }

    fn session_only(quotas: Vec<Quota>) -> Self {
        Self {
            kind: CodexAllowanceReadKind::SessionOnly { quotas },
        }
    }

    /// Response-reported scope for bound reads; `None` for
    /// session-only readings, which have no identity to expose.
    pub fn bound_account_scope(&self) -> Option<&str> {
        match &self.kind {
            CodexAllowanceReadKind::Bound { account_scope, .. } => Some(account_scope),
            CodexAllowanceReadKind::SessionOnly { .. } => None,
        }
    }

    /// Validated observations for bound reads; `None` for
    /// session-only readings, so unbound data cannot
    /// accidentally flow into persistence or ranking inputs.
    pub fn bound_observations(&self) -> Option<&[CodexAllowanceObservation]> {
        match &self.kind {
            CodexAllowanceReadKind::Bound { observations, .. } => Some(observations),
            CodexAllowanceReadKind::SessionOnly { .. } => None,
        }
    }

    /// Session-only quotas; `None` for bound reads.
    pub fn session_only_quotas(&self) -> Option<&[Quota]> {
        match &self.kind {
            CodexAllowanceReadKind::Bound { .. } => None,
            CodexAllowanceReadKind::SessionOnly { quotas } => Some(quotas),
        }
    }

    pub fn is_bound(&self) -> bool {
        matches!(self.kind, CodexAllowanceReadKind::Bound { .. })
    }

    /// Render the typed helper envelope consumed by the Swift
    /// decoder front-door. This is the only public serializer,
    /// and it serializes reads produced by the verified fetch
    /// path above. Bound envelopes carry the validated
    /// `accountScope`; session-only envelopes carry no identity
    /// key whatsoever.
    pub fn envelope(&self) -> serde_json::Value {
        match &self.kind {
            CodexAllowanceReadKind::Bound {
                account_scope,
                observations,
            } => bound_allowance_envelope(account_scope, observations),
            CodexAllowanceReadKind::SessionOnly { quotas } => {
                session_only_allowance_envelope(quotas)
            }
        }
    }
}

fn allowance_window_name(window: Window) -> Option<&'static str> {
    match window {
        Window::Session => Some("session"),
        Window::Weekly => Some("weekly"),
        _ => None,
    }
}

fn allowance_row(
    window: Window,
    remaining_percent: f64,
    resets_at_unix: Option<i64>,
    observed_at_unix: i64,
) -> Option<serde_json::Value> {
    let name = allowance_window_name(window)?;
    if !remaining_percent.is_finite() || !(0.0..=100.0).contains(&remaining_percent) {
        return None;
    }
    Some(serde_json::json!({
        "window": name,
        "remainingPercent": remaining_percent,
        "resetsAtUnix": resets_at_unix,
        "observedAtUnix": observed_at_unix,
    }))
}

/// Versioned envelope for validated account-bound snapshots
/// (mirrored by the Swift `CodexAllowanceEnvelopeDecoder` tests).
/// Private: public scope-attaching serialization would let
/// callers forge a bound snapshot without response verification.
fn bound_allowance_envelope(
    account_scope: &str,
    observations: &[CodexAllowanceObservation],
) -> serde_json::Value {
    serde_json::json!({
        "schemaVersion": CODEX_ALLOWANCE_SCHEMA_VERSION,
        "status": "complete",
        "route": CODEX_TERMINAL_ROUTE,
        "accountScope": account_scope,
        "observations": observations
            .iter()
            .filter_map(|o| {
                allowance_row(o.window, o.remaining_percent, o.resets_at_unix, o.observed_at_unix)
            })
            .collect::<Vec<_>>(),
    })
}

/// Versioned envelope for strictly session-only readings: same
/// row shape, `sessionOnly` status, and deliberately no
/// `accountScope` key. Private for the same reason as above —
/// only `CodexAllowanceRead::envelope` serializes reads.
fn session_only_allowance_envelope(quotas: &[Quota]) -> serde_json::Value {
    serde_json::json!({
        "schemaVersion": CODEX_ALLOWANCE_SCHEMA_VERSION,
        "status": "sessionOnly",
        "route": CODEX_TERMINAL_ROUTE,
        "observations": quotas
            .iter()
            .filter_map(|q| {
                let remaining = q.remaining_percent?;
                allowance_row(q.window, remaining, q.resets_at_unix, q.observed_at_unix)
            })
            .collect::<Vec<_>>(),
    })
}

/// Read `account/rateLimits/read` over an initialized session.
/// Identity comes from the response, never from the caller: a
/// non-blank `accountId` becomes the bound scope only after
/// matching the caller's selected scope (mismatch fails the whole
/// read); an absent or blank identity yields strictly
/// session-only readings with no account binding. No claim is
/// made that the protocol always provides an account id. Absent
/// windows stay absent. This seam does not prove subscription
/// auth — callers run the existing `account/read` verification
/// first.
pub fn fetch_codex_allowance_read<T: LineTransport>(
    session: &mut Session<T>,
    expected_account_scope: &str,
    observed_at_unix: i64,
) -> Result<CodexAllowanceRead, CodexAllowanceFetchError> {
    fetch_codex_allowance_read_at(session, expected_account_scope, || observed_at_unix)
}

/// As [`fetch_codex_allowance_read`], but the receipt timestamp is
/// taken from `clock` at the moment the rate-limits reply has been
/// received — never before the session was opened or the request
/// sent. Callers with a real clock use this so `observed_at_unix`
/// means reply-receipt time.
pub(crate) fn fetch_codex_allowance_read_at<T: LineTransport>(
    session: &mut Session<T>,
    expected_account_scope: &str,
    clock: impl FnOnce() -> i64,
) -> Result<CodexAllowanceRead, CodexAllowanceFetchError> {
    let expected_scope = expected_account_scope.trim();
    if expected_scope.is_empty() {
        return Err(CodexAllowanceFetchError::EmptyScope);
    }
    let result_json = session.rate_limits_json()?;
    // Reply received: stamp receipt time now, before any parsing
    // or further work can skew it.
    let observed_at_unix = clock();
    let response = GetAccountRateLimitsResponse::from_json(&result_json)
        .map_err(|_| CodexAllowanceFetchError::Malformed)?;
    let quotas = response.quotas(observed_at_unix);
    let reported_scope = response
        .account_id
        .as_deref()
        .map(str::trim)
        .filter(|scope| !scope.is_empty());
    let Some(account_scope) = reported_scope else {
        return Ok(CodexAllowanceRead::session_only(quotas));
    };
    if account_scope != expected_scope {
        return Err(CodexAllowanceFetchError::AccountMismatch);
    }
    Ok(CodexAllowanceRead::bound(
        account_scope.to_string(),
        quotas
            .into_iter()
            .filter_map(|quota| {
                let remaining = quota.remaining_percent?;
                remaining
                    .is_finite()
                    .then_some((quota.window, remaining, quota.resets_at_unix))
            })
            .map(|(window, remaining_percent, resets_at_unix)| {
                CodexAllowanceObservation::from_reported(
                    account_scope,
                    window,
                    remaining_percent,
                    resets_at_unix,
                    observed_at_unix,
                )
            })
            .collect(),
    ))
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

    // -- allowance seam over a deterministic fake transport ----------

    use crate::transport::{LineTransport, Session};
    use std::collections::VecDeque;

    struct ScriptedTransport {
        replies: VecDeque<String>,
        sent: Vec<String>,
    }

    impl LineTransport for ScriptedTransport {
        fn send_line(&mut self, line: &str) {
            self.sent.push(line.to_string());
        }
        fn recv_line(&mut self) -> Option<String> {
            self.replies.pop_front()
        }
    }

    fn allowance_session(rate_limits_result: &str) -> Session<ScriptedTransport> {
        let mut replies = VecDeque::new();
        replies.push_back(r#"{"id":1,"result":{}}"#.to_string());
        replies.push_back(format!(r#"{{"id":2,"result":{rate_limits_result}}}"#));
        let mut session = Session::new(
            ScriptedTransport {
                replies,
                sent: Vec::new(),
            },
            1,
        );
        session.initialize("ai-session-tracker", "0.1.0").unwrap();
        session
    }

    fn fixture_observation(
        window: Window,
        remaining_percent: f64,
        observed_at_unix: i64,
    ) -> CodexAllowanceObservation {
        CodexAllowanceObservation {
            route: CODEX_TERMINAL_ROUTE.to_string(),
            account_scope: "acct-fixture".to_string(),
            window,
            remaining_percent,
            resets_at_unix: None,
            observed_at_unix,
            schema_version: CODEX_ALLOWANCE_SCHEMA_VERSION,
        }
    }

    #[test]
    fn fetch_yields_typed_observations_for_selected_route_and_account() {
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":30,"resetsAt":4600,"windowDurationMins":300},"secondary":{"usedPercent":80,"windowDurationMins":10080}},"accountId":"acct-fixture"}"#,
        );
        let fetched = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        assert!(
            fetched.is_bound(),
            "identity-bearing response must read as Bound"
        );
        assert_eq!(fetched.bound_account_scope(), Some("acct-fixture"));
        assert!(fetched.session_only_quotas().is_none());
        let fetched = fetched.bound_observations().unwrap();
        assert_eq!(fetched.len(), 2);
        let session_obs = fetched
            .iter()
            .find(|o| o.window == Window::Session)
            .unwrap();
        assert_eq!(session_obs.route, CODEX_TERMINAL_ROUTE);
        assert_eq!(session_obs.account_scope, "acct-fixture");
        assert_eq!(session_obs.remaining_percent, 70.0);
        assert_eq!(session_obs.resets_at_unix, Some(4600));
        assert_eq!(session_obs.schema_version, CODEX_ALLOWANCE_SCHEMA_VERSION);
        let weekly_obs = fetched.iter().find(|o| o.window == Window::Weekly).unwrap();
        assert_eq!(weekly_obs.remaining_percent, 20.0);
        assert_eq!(weekly_obs.resets_at_unix, None, "absent reset stays absent");

        let mut book = CodexAllowanceBook::new(CODEX_TERMINAL_ROUTE, "acct-fixture").unwrap();
        book.accept_all(fetched, 1000, 3600).unwrap();
        assert!(book.observation(Window::Session, 1000, 3600).is_some());
        assert!(book.observation(Window::Weekly, 1000, 3600).is_some());
    }

    #[test]
    fn envelopes_pin_the_swift_decoder_contract() {
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":30,"resetsAt":4600,"windowDurationMins":300}},"accountId":"acct-fixture"}"#,
        );
        let bound = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        let envelope = bound.envelope();
        assert_eq!(envelope["schemaVersion"], 1);
        assert_eq!(envelope["status"], "complete");
        assert_eq!(envelope["route"], CODEX_TERMINAL_ROUTE);
        assert_eq!(envelope["accountScope"], "acct-fixture");
        let rows = envelope["observations"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["window"], "session");
        assert_eq!(rows[0]["remainingPercent"], 70.0);
        assert_eq!(rows[0]["resetsAtUnix"], 4600);
        assert_eq!(rows[0]["observedAtUnix"], 1000);

        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":30,"resetsAt":4600,"windowDurationMins":300}}}"#,
        );
        let session_only = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        let envelope = session_only.envelope();
        assert_eq!(envelope["schemaVersion"], 1);
        assert_eq!(envelope["status"], "sessionOnly");
        assert_eq!(envelope["route"], CODEX_TERMINAL_ROUTE);
        assert!(
            envelope.get("accountScope").is_none(),
            "session-only envelope must carry no identity key"
        );
        assert_eq!(envelope["observations"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn fetch_rejects_different_account_and_never_echoes_payload() {
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}},"accountId":"acct-other-SECRET-MARKER"}"#,
        );
        let err = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap_err();
        assert_eq!(err, CodexAllowanceFetchError::AccountMismatch);
        assert!(!format!("{err:?}").contains("SECRET-MARKER"));

        let mut session = allowance_session("{}");
        let sent_before = session.transport().sent.len();
        assert_eq!(
            fetch_codex_allowance_read(&mut session, "  ", 1000),
            Err(CodexAllowanceFetchError::EmptyScope)
        );
        assert_eq!(
            session.transport().sent.len(),
            sent_before,
            "empty selected scope must fail before sending"
        );
    }

    #[test]
    fn fetch_malformed_payload_fails_closed_without_echo() {
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":"SECRET-MARKER","windowDurationMins":300}}}"#,
        );
        let err = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap_err();
        assert_eq!(err, CodexAllowanceFetchError::Malformed);
        assert!(!format!("{err:?}").contains("SECRET-MARKER"));

        // Valid but windowless snapshot (identity present): bound
        // authoritative absence — zero observations, scope retained.
        // Without a usable identity the same payloads are strictly
        // session-only readings, never stamped with caller's scope.
        let mut session = allowance_session(r#"{"rateLimits":{},"accountId":"acct-fixture"}"#);
        let windowless = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        assert!(
            windowless.is_bound(),
            "windowless identified read must be Bound empty"
        );
        assert_eq!(windowless.bound_account_scope(), Some("acct-fixture"));
        assert!(
            windowless.bound_observations().unwrap().is_empty(),
            "authoritative absence: bound with zero observations"
        );
        for payload in [
            r#"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}}}"#,
            r#"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}},"accountId":"  "}"#,
            r#"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}},"accountId":null}"#,
        ] {
            let mut session = allowance_session(payload);
            let read = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
            assert!(
                !read.is_bound(),
                "identity-less read must be SessionOnly: {payload}"
            );
            assert_eq!(read.bound_account_scope(), None);
            assert_eq!(
                read.bound_observations(),
                None,
                "unbound readings expose no observations to persist or rank: {payload}"
            );
            // Truthful partial data, explicitly unbound: one
            // reported quota, no scope anywhere to stamp.
            let quotas = read.session_only_quotas().unwrap();
            assert_eq!(quotas.len(), 1, "payload: {payload}");
            assert_eq!(quotas[0].window, Window::Session);
            assert_eq!(quotas[0].remaining_percent, Some(90.0));
        }
        // Malformed identity type is a malformed payload, not unbound.
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300}},"accountId":12345}"#,
        );
        assert_eq!(
            fetch_codex_allowance_read(&mut session, "acct-fixture", 1000),
            Err(CodexAllowanceFetchError::Malformed)
        );
    }

    #[test]
    fn bound_read_debug_redacts_response_scope() {
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300}},"accountId":"acct-SECRET-MARKER"}"#,
        );
        let read = fetch_codex_allowance_read(&mut session, "acct-SECRET-MARKER", 1000).unwrap();
        let debug = format!("{read:?}");
        assert!(
            !debug.contains("SECRET-MARKER") && !debug.contains("acct-SECRET"),
            "read Debug must not show the response scope: {debug}"
        );
        assert!(debug.contains("<redacted>"));
        // The validated scope is available only via the explicit
        // accessor / serialized envelope, never via Debug.
        assert_eq!(read.bound_account_scope(), Some("acct-SECRET-MARKER"));
        let observations = read.bound_observations().unwrap();
        assert!(!format!("{observations:?}").contains("SECRET-MARKER"));
    }

    #[test]
    fn session_only_read_cannot_enter_book_or_ranking_inputs() {
        // Seed a book from a bound read (the only persistence path:
        // `bound_observations()` into the book).
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300}},"accountId":"acct-fixture"}"#,
        );
        let bound = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        let mut book = CodexAllowanceBook::new(CODEX_TERMINAL_ROUTE, "acct-fixture").unwrap();
        book.accept_all(bound.bound_observations().unwrap(), 1000, 3600)
            .unwrap();

        // A later identity-less read (would report 1% remaining if
        // it were wrongly trusted) exposes nothing a consumer can
        // persist or rank, so the verified book value is untouched.
        let mut session = allowance_session(
            r#"{"rateLimits":{"primary":{"usedPercent":99,"windowDurationMins":300}}}"#,
        );
        let session_only = fetch_codex_allowance_read(&mut session, "acct-fixture", 1000).unwrap();
        assert!(!session_only.is_bound());
        assert_eq!(session_only.bound_observations(), None);
        assert_eq!(session_only.bound_account_scope(), None);
        let stored = book
            .observation(Window::Session, 1000, 3600)
            .expect("bound value remains stored");
        assert_eq!(stored.remaining_percent, 70.0);
        assert_eq!(stored.account_scope, "acct-fixture");
        let envelope = session_only.envelope();
        assert_eq!(envelope["status"], "sessionOnly");
        assert!(envelope.get("accountScope").is_none());
    }

    #[test]
    fn observation_debug_redacts_account_scope() {
        let observed = fixture_observation(Window::Session, 70.0, 1000);
        let debug = format!("{observed:?}");
        assert!(
            !debug.contains("acct-fixture"),
            "scope must not be emitted: {debug}"
        );
        assert!(debug.contains("<redacted>"));
    }

    #[test]
    fn freshness_extremes_never_overflow() {
        // Age computation must not wrap/panic on extreme signed
        // inputs, in debug (checked arithmetic) or release.
        let mut book = CodexAllowanceBook::new(CODEX_TERMINAL_ROUTE, "acct-fixture").unwrap();
        let ancient = fixture_observation(Window::Session, 70.0, i64::MIN);
        assert_eq!(
            book.accept(&ancient, i64::MAX, i64::MAX),
            Err(AllowanceAcceptError::Stale)
        );
        let mut future = fixture_observation(Window::Session, 70.0, i64::MAX);
        assert_eq!(
            book.accept(&future, i64::MIN, i64::MAX),
            Err(AllowanceAcceptError::FutureObservation)
        );
        future.observed_at_unix = i64::MAX;
        assert!(
            book.observation(Window::Session, i64::MIN, i64::MAX)
                .is_none()
        );
        let good = fixture_observation(Window::Session, 70.0, 1000);
        book.accept(&good, 1000, 3600).unwrap();
        assert!(
            book.observation(Window::Session, i64::MAX, i64::MAX)
                .is_none(),
            "extreme reference ages out checked, not wrapped"
        );
        assert!(
            book.observation(Window::Session, i64::MIN, i64::MAX)
                .is_none()
        );
    }

    #[test]
    fn book_rejects_mismatches_stale_and_future_without_overwriting() {
        assert_eq!(
            CodexAllowanceBook::new("other-route", "acct-fixture"),
            Err(AllowanceAcceptError::RouteMismatch)
        );
        let mut book = CodexAllowanceBook::new(CODEX_TERMINAL_ROUTE, "acct-fixture").unwrap();
        let good = fixture_observation(Window::Session, 70.0, 1000);
        book.accept(&good, 1000, 3600).unwrap();

        let mut other_route = good.clone();
        other_route.route = "other-route".to_string();
        assert_eq!(
            book.accept(&other_route, 1000, 3600),
            Err(AllowanceAcceptError::RouteMismatch)
        );
        let mut other_account = good.clone();
        other_account.account_scope = "acct-other".to_string();
        assert_eq!(
            book.accept(&other_account, 1000, 3600),
            Err(AllowanceAcceptError::AccountMismatch)
        );
        assert_eq!(
            book.accept(&good, 1000 + 7201, 3600),
            Err(AllowanceAcceptError::Stale)
        );
        let mut future = good.clone();
        future.observed_at_unix = 1060;
        assert_eq!(
            book.accept(&future, 1000, 3600),
            Err(AllowanceAcceptError::FutureObservation)
        );
        let mut wrong_schema = good.clone();
        wrong_schema.schema_version = 99;
        assert_eq!(
            book.accept(&wrong_schema, 1000, 3600),
            Err(AllowanceAcceptError::SchemaVersionMismatch)
        );
        let mut nan_remaining = good.clone();
        nan_remaining.remaining_percent = f64::NAN;
        assert_eq!(
            book.accept(&nan_remaining, 1000, 3600),
            Err(AllowanceAcceptError::InvalidRemaining)
        );

        assert_eq!(
            book.observations(),
            std::slice::from_ref(&good),
            "stored rows untouched"
        );
        assert!(
            book.observation(Window::Weekly, 1000, 3600).is_none(),
            "absent window is never substituted"
        );
        assert!(
            book.observation(Window::Session, 1000 + 3601, 3600)
                .is_none(),
            "stale at read is absent, not substituted"
        );

        // Newest per window wins; an older duplicate never displaces it.
        let newer = fixture_observation(Window::Session, 60.0, 1100);
        book.accept(&newer, 1100, 3600).unwrap();
        book.accept(&good, 1100, 3600).unwrap();
        assert_eq!(
            book.observation(Window::Session, 1100, 3600)
                .map(|o| o.remaining_percent),
            Some(60.0)
        );
    }
}
