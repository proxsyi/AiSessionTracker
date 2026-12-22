//! Fixture-only CLI entry point for the multi-account menu-bar preview.
//!
//! This binary is the actual entry point the multi-account preview UI
//! calls into. It never starts a child process, never contacts a
//! provider, and never reads a credential or Keychain item: every mode
//! decodes a bounded JSON payload from stdin, runs pure
//! [`ai_session_tracker_core`] policy, and prints a versioned JSON result
//! to stdout.
//!
//! Modes:
//! - `--fixture-menu`: combine per-account usage readings for one
//!   provider/selection (see [`run_fixture_menu`]).
//! - `--fixture-accounts`: run the real duplicate-identity registry check
//!   over a batch of candidate profiles (see [`run_fixture_accounts`]).
//! - `--fixture-migrate`: migrate one legacy single-account setting (see
//!   [`run_fixture_migrate`]).
//! - `--fixture-store`: apply one versioned, atomic-ready store operation
//!   (add/rename/remove/select/migrate-once) to a whole caller-supplied
//!   store value and return the whole next value (see
//!   [`run_fixture_store`]). This is the one the preview's persistence
//!   layer calls; the caller is responsible for atomically writing the
//!   returned `store` to disk.

use ai_session_tracker_core::accounts::{
    AccountId, AccountIdentity, AccountProfile, AccountProvider, AccountRegistry, AddAccountError,
    AuthState, LegacySingleAccountSettings,
};
use ai_session_tracker_core::combine::{
    AccountWindowReading, CombineMethod, CombinedValue, ExclusionReason, MenuSelection,
    QuotaWindow, ReadingFreshness, combine_window,
};
use ai_session_tracker_core::store::{self, AccountStore, MigrateOutcome, StoreError};
use serde::Deserialize;
use std::io::Read;

const MAX_INPUT_BYTES: usize = 64 * 1024;

// =========================================================================
// --fixture-menu
// =========================================================================

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Input {
    schema_version: u32,
    provider: String,
    selection: InputSelection,
    accounts: Vec<InputAccount>,
    readings: Vec<InputReading>,
}

#[derive(Deserialize)]
#[serde(tag = "kind")]
enum InputSelection {
    #[serde(rename = "specific")]
    Specific {
        #[serde(rename = "accountId")]
        account_id: String,
    },
    #[serde(rename = "combined")]
    Combined,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct InputAccount {
    id: String,
    #[allow(dead_code)]
    label: String,
    #[allow(dead_code)]
    auth_state: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct InputReading {
    account_id: String,
    window: String,
    scope: String,
    used_percent: Option<f64>,
    total_capacity: Option<f64>,
    resets_at_unix: Option<i64>,
    freshness: String,
    refresh_failed: bool,
}

fn parse_window(value: &str) -> Result<QuotaWindow, String> {
    match value {
        "fiveHour" => Ok(QuotaWindow::FiveHour),
        "weekly" => Ok(QuotaWindow::Weekly),
        _ => Err(format!("unknown window: {value}")),
    }
}

fn parse_freshness(value: &str) -> Result<ReadingFreshness, String> {
    match value {
        "fresh" => Ok(ReadingFreshness::Fresh),
        "stale" => Ok(ReadingFreshness::Stale),
        "unknown" => Ok(ReadingFreshness::Unknown),
        _ => Err(format!("unknown freshness: {value}")),
    }
}

/// Run the fixture menu computation. Pulled out of `main` so it is unit
/// testable without a process boundary.
pub fn run_fixture_menu(input_json: &str) -> Result<String, String> {
    let input: Input = serde_json::from_str(input_json)
        .map_err(|_| "invalid multi-account menu input".to_string())?;
    if input.schema_version != 1 {
        return Err("invalid multi-account menu input".to_string());
    }
    let provider = AccountProvider::from_key(&input.provider)
        .ok_or_else(|| format!("unknown provider: {}", input.provider))?;

    let known_accounts: Vec<AccountId> = input
        .accounts
        .iter()
        .map(|a| AccountId(a.id.clone()))
        .collect();

    let mut readings = Vec::with_capacity(input.readings.len());
    for reading in &input.readings {
        readings.push(AccountWindowReading {
            account: AccountId(reading.account_id.clone()),
            window: parse_window(&reading.window)?,
            scope: reading.scope.clone(),
            used_percent: reading.used_percent,
            total_capacity: reading.total_capacity,
            resets_at_unix: reading.resets_at_unix,
            freshness: parse_freshness(&reading.freshness)?,
            refresh_failed: reading.refresh_failed,
        });
    }

    let selection = match &input.selection {
        InputSelection::Specific { account_id } => {
            MenuSelection::Specific(AccountId(account_id.clone()))
        }
        InputSelection::Combined => MenuSelection::Combined,
    };

    let five_hour = combine_window(
        provider,
        QuotaWindow::FiveHour,
        &selection,
        &known_accounts,
        &readings,
    );
    let weekly = combine_window(
        provider,
        QuotaWindow::Weekly,
        &selection,
        &known_accounts,
        &readings,
    );

    let output = serde_json::json!({
        "schemaVersion": 1,
        "provider": input.provider,
        "fiveHour": window_json(&five_hour.value, &five_hour.account_reset_times, &five_hour.excluded),
        "weekly": window_json(&weekly.value, &weekly.account_reset_times, &weekly.excluded),
    });
    serde_json::to_string(&output).map_err(|_| "internal: menu encoding failed".to_string())
}

// =========================================================================
// --fixture-accounts
// =========================================================================

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AccountsInput {
    schema_version: u32,
    accounts: Vec<AccountsInputProfile>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AccountsInputProfile {
    id: String,
    provider: String,
    label: String,
    provider_account_id: Option<String>,
    email: Option<String>,
    workspace_id: Option<String>,
    workspace_display_name: Option<String>,
    auth_state: String,
    schedule_owner: String,
}

fn parse_auth_state(value: &str) -> Result<AuthState, String> {
    match value {
        "stub" => Ok(AuthState::Stub),
        "signedOut" => Ok(AuthState::SignedOut),
        "signedIn" => Ok(AuthState::SignedIn),
        "failed" => Ok(AuthState::Failed),
        _ => Err(format!("unknown authState: {value}")),
    }
}

fn auth_state_label(state: AuthState) -> &'static str {
    match state {
        AuthState::Stub => "stub",
        AuthState::SignedOut => "signedOut",
        AuthState::SignedIn => "signedIn",
        AuthState::Failed => "failed",
    }
}

/// Grouped wire fields for one profile, shared by `--fixture-accounts` and
/// `--fixture-store` (both decode the same shape from different structs).
struct ProfileWireFields<'a> {
    id: &'a str,
    provider: &'a str,
    label: &'a str,
    provider_account_id: Option<String>,
    email: Option<String>,
    workspace_id: Option<String>,
    workspace_display_name: Option<String>,
    auth_state: &'a str,
    schedule_owner: &'a str,
}

fn account_profile_from_wire(fields: ProfileWireFields<'_>) -> Result<AccountProfile, String> {
    let provider = AccountProvider::from_key(fields.provider)
        .ok_or_else(|| format!("unknown provider: {}", fields.provider))?;
    let auth_state = parse_auth_state(fields.auth_state)?;
    Ok(AccountProfile {
        id: AccountId(fields.id.to_string()),
        provider,
        label: fields.label.to_string(),
        identity: AccountIdentity {
            provider_account_id: fields.provider_account_id,
            email: fields.email,
            workspace_id: fields.workspace_id,
            workspace_display_name: fields.workspace_display_name,
        },
        auth_state,
        schedule_owner: fields.schedule_owner.to_string(),
        last_refresh_unix: None,
        last_refresh_failed: false,
    })
}

/// Add each caller-supplied profile to a fresh registry, in order, and
/// report per-profile whether it was accepted or rejected as a duplicate,
/// plus ambiguous normalized-email or provider-issued-workspace-ID overlaps
/// when exactly one profile has a provider account ID. Different IDs on both
/// profiles remain distinct; display names are advisory only. This fixture
/// exercises [`AccountRegistry::add`] with identity fields, never credentials.
pub fn run_fixture_accounts(input_json: &str) -> Result<String, String> {
    let input: AccountsInput = serde_json::from_str(input_json)
        .map_err(|_| "invalid multi-account accounts input".to_string())?;
    if input.schema_version != 1 {
        return Err("invalid multi-account accounts input".to_string());
    }

    let mut registry = AccountRegistry::new();
    let mut results = Vec::with_capacity(input.accounts.len());
    for profile in &input.accounts {
        let account = account_profile_from_wire(ProfileWireFields {
            id: &profile.id,
            provider: &profile.provider,
            label: &profile.label,
            provider_account_id: profile.provider_account_id.clone(),
            email: profile.email.clone(),
            workspace_id: profile.workspace_id.clone(),
            workspace_display_name: profile.workspace_display_name.clone(),
            auth_state: &profile.auth_state,
            schedule_owner: &profile.schedule_owner,
        })?;
        let ambiguous = registry.ambiguous_matches(account.provider, &account.identity);
        match registry.add(account) {
            Ok(()) => results.push(serde_json::json!({
                "id": profile.id,
                "accepted": true,
                "ambiguousIdentityMatches": ambiguous.into_iter().map(|a| a.0).collect::<Vec<_>>(),
            })),
            Err(AddAccountError::DuplicateIdentity { existing }) => results.push(serde_json::json!({
                "id": profile.id,
                "accepted": false,
                "reason": "duplicateIdentity",
                "existingId": existing.0,
            })),
            Err(AddAccountError::DuplicateId) => results.push(serde_json::json!({
                "id": profile.id,
                "accepted": false,
                "reason": "duplicateId",
                "existingId": serde_json::Value::Null,
            })),
            Err(AddAccountError::AmbiguousIdentity { existing }) => results.push(serde_json::json!({
                "id": profile.id,
                "accepted": false,
                "reason": "ambiguousIdentity",
                "existingIds": existing.into_iter().map(|account| account.0).collect::<Vec<_>>(),
            })),
            Err(AddAccountError::InvalidAmbiguousReview) => results.push(serde_json::json!({
                "id": profile.id,
                "accepted": false,
                "reason": "invalidAmbiguousReview",
                "existingIds": [],
            })),
        }
    }

    let output = serde_json::json!({"schemaVersion": 1, "results": results});
    serde_json::to_string(&output).map_err(|_| "internal: accounts encoding failed".to_string())
}

// =========================================================================
// --fixture-migrate
// =========================================================================

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct MigrateInput {
    schema_version: u32,
    provider: String,
    email: Option<String>,
    workspace_display_name: Option<String>,
    schedule_owner: String,
    signed_in: bool,
}

/// Migrate one legacy single-account provider setting into its first
/// account profile. Never triggers a refresh or ping and never changes
/// `scheduleOwner`; the caller is responsible for persisting the result
/// without reassigning or firing the existing scheduled ping. Prefer
/// `--fixture-store`'s `migrateOnce` operation when persistence must stay
/// idempotent across restarts; this mode recomputes the migration fresh
/// every call and does not itself track whether migration already ran.
pub fn run_fixture_migrate(input_json: &str) -> Result<String, String> {
    let input: MigrateInput = serde_json::from_str(input_json)
        .map_err(|_| "invalid multi-account migrate input".to_string())?;
    if input.schema_version != 1 {
        return Err("invalid multi-account migrate input".to_string());
    }
    let provider = AccountProvider::from_key(&input.provider)
        .ok_or_else(|| format!("unknown provider: {}", input.provider))?;
    let migrated = ai_session_tracker_core::accounts::migrate_legacy_single_account(
        LegacySingleAccountSettings {
            provider,
            email: input.email,
            workspace_display_name: input.workspace_display_name,
            schedule_owner: input.schedule_owner,
            signed_in: input.signed_in,
        },
    );
    let output = serde_json::json!({
        "schemaVersion": 1,
        "id": migrated.id.0,
        "provider": input.provider,
        "label": migrated.label,
        "email": migrated.identity.email,
        "workspaceDisplayName": migrated.identity.workspace_display_name,
        "authState": auth_state_label(migrated.auth_state),
        "scheduleOwner": migrated.schedule_owner,
        "lastRefreshUnix": migrated.last_refresh_unix,
    });
    serde_json::to_string(&output).map_err(|_| "internal: migrate encoding failed".to_string())
}

// =========================================================================
// --fixture-store
// =========================================================================

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct StoreInput {
    schema_version: u32,
    store: WireStore,
    operation: WireOperation,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireStore {
    schema_version: u32,
    profiles: Vec<WireProfile>,
    selections: Vec<WireSelection>,
    migrated_providers: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireProfile {
    id: String,
    provider: String,
    label: String,
    provider_account_id: Option<String>,
    email: Option<String>,
    workspace_id: Option<String>,
    workspace_display_name: Option<String>,
    auth_state: String,
    schedule_owner: String,
    last_refresh_unix: Option<i64>,
    last_refresh_failed: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WireSelection {
    provider: String,
    tag: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields, tag = "kind")]
enum WireOperation {
    #[serde(rename = "addProfile")]
    AddProfile {
        profile: WireProfile,
        #[serde(default, rename = "reviewedAmbiguousIds")]
        reviewed_ambiguous_ids: Vec<String>,
    },
    #[serde(rename = "renameProfile")]
    RenameProfile {
        #[serde(rename = "accountId")]
        account_id: String,
        #[serde(rename = "newLabel")]
        new_label: String,
    },
    #[serde(rename = "removeProfile")]
    RemoveProfile {
        #[serde(rename = "accountId")]
        account_id: String,
    },
    #[serde(rename = "bindProviderIdentity")]
    BindProviderIdentity {
        #[serde(rename = "accountId")]
        account_id: String,
        #[serde(rename = "providerAccountId")]
        provider_account_id: String,
    },
    #[serde(rename = "bindCodexSeat")]
    BindCodexSeat {
        #[serde(rename = "accountId")]
        account_id: String,
        #[serde(rename = "workspaceScope")]
        workspace_scope: String,
        email: String,
    },
    #[serde(rename = "reorderProfiles")]
    ReorderProfiles {
        provider: String,
        #[serde(rename = "accountIds")]
        account_ids: Vec<String>,
    },
    #[serde(rename = "setSelection")]
    SetSelection { provider: String, tag: String },
    #[serde(rename = "migrateOnce")]
    MigrateOnce {
        provider: String,
        email: Option<String>,
        #[serde(rename = "workspaceDisplayName")]
        workspace_display_name: Option<String>,
        #[serde(rename = "scheduleOwner")]
        schedule_owner: String,
        #[serde(rename = "signedIn")]
        signed_in: bool,
    },
}

fn wire_profile_to_domain(profile: &WireProfile) -> Result<AccountProfile, String> {
    account_profile_from_wire(ProfileWireFields {
        id: &profile.id,
        provider: &profile.provider,
        label: &profile.label,
        provider_account_id: profile.provider_account_id.clone(),
        email: profile.email.clone(),
        workspace_id: profile.workspace_id.clone(),
        workspace_display_name: profile.workspace_display_name.clone(),
        auth_state: &profile.auth_state,
        schedule_owner: &profile.schedule_owner,
    })
    .map(|mut built| {
        built.last_refresh_unix = profile.last_refresh_unix;
        built.last_refresh_failed = profile.last_refresh_failed;
        built
    })
}

fn domain_store_from_wire(wire: &WireStore) -> Result<AccountStore, String> {
    let mut profiles = Vec::with_capacity(wire.profiles.len());
    for profile in &wire.profiles {
        profiles.push(wire_profile_to_domain(profile)?);
    }
    let mut selections = Vec::with_capacity(wire.selections.len());
    for selection in &wire.selections {
        let provider = AccountProvider::from_key(&selection.provider)
            .ok_or_else(|| format!("unknown provider: {}", selection.provider))?;
        selections.push((provider, selection.tag.clone()));
    }
    let mut migrated_providers = Vec::with_capacity(wire.migrated_providers.len());
    for key in &wire.migrated_providers {
        migrated_providers.push(
            AccountProvider::from_key(key).ok_or_else(|| format!("unknown provider: {key}"))?,
        );
    }
    Ok(AccountStore {
        schema_version: wire.schema_version,
        profiles,
        selections,
        migrated_providers,
    })
}

fn store_to_json(store: &AccountStore) -> serde_json::Value {
    serde_json::json!({
        "schemaVersion": store.schema_version,
        "profiles": store.profiles.iter().map(profile_json).collect::<Vec<_>>(),
        "selections": store.selections.iter().map(|(provider, tag)| serde_json::json!({
            "provider": provider.as_key(),
            "tag": tag,
        })).collect::<Vec<_>>(),
        "migratedProviders": store.migrated_providers.iter().map(|p| p.as_key()).collect::<Vec<_>>(),
    })
}

fn profile_json(profile: &AccountProfile) -> serde_json::Value {
    serde_json::json!({
        "id": profile.id.0,
        "provider": profile.provider.as_key(),
        "label": profile.label,
        "providerAccountId": profile.identity.provider_account_id,
        "email": profile.identity.email,
        "workspaceId": profile.identity.workspace_id,
        "workspaceDisplayName": profile.identity.workspace_display_name,
        "authState": auth_state_label(profile.auth_state),
        "scheduleOwner": profile.schedule_owner,
        "lastRefreshUnix": profile.last_refresh_unix,
        "lastRefreshFailed": profile.last_refresh_failed,
    })
}

fn store_error_json(error: &StoreError) -> serde_json::Value {
    match error {
        StoreError::UnsupportedSchemaVersion(version) => {
            serde_json::json!({"kind": "unsupportedSchemaVersion", "schemaVersion": version})
        }
        StoreError::DuplicateIdentity { existing } => {
            serde_json::json!({"kind": "duplicateIdentity", "existingId": existing.0})
        }
        StoreError::AmbiguousIdentity { existing } => serde_json::json!({
            "kind": "ambiguousIdentity",
            "existingIds": existing.iter().map(|account| account.0.clone()).collect::<Vec<_>>(),
        }),
        StoreError::InvalidAmbiguousReview => {
            serde_json::json!({"kind": "invalidAmbiguousReview"})
        }
        StoreError::DuplicateId => serde_json::json!({"kind": "duplicateId"}),
        StoreError::ProfileNotFound(id) => {
            serde_json::json!({"kind": "profileNotFound", "accountId": id.0})
        }
        StoreError::InvalidProfileOrder => serde_json::json!({"kind": "invalidProfileOrder"}),
        StoreError::InvalidProviderIdentity => {
            serde_json::json!({"kind": "invalidProviderIdentity"})
        }
        StoreError::ProviderIdentityChanged => {
            serde_json::json!({"kind": "providerIdentityChanged"})
        }
    }
}

/// Apply exactly one versioned store operation to a whole caller-supplied
/// store value and return the whole next value. The caller atomically
/// persists the returned `store`; this function never touches a file.
pub fn run_fixture_store(input_json: &str) -> Result<String, String> {
    let input: StoreInput = serde_json::from_str(input_json)
        .map_err(|_| "invalid multi-account store input".to_string())?;
    if input.schema_version != 1 {
        return Err("invalid multi-account store input".to_string());
    }
    let store = domain_store_from_wire(&input.store)?;

    let (next_store, outcome_json) = match input.operation {
        WireOperation::AddProfile {
            profile,
            reviewed_ambiguous_ids,
        } => {
            let profile = wire_profile_to_domain(&profile)?;
            let reviewed_ambiguous_ids = reviewed_ambiguous_ids
                .into_iter()
                .map(AccountId)
                .collect::<Vec<_>>();
            match store::add_profile_after_identity_review(&store, profile, &reviewed_ambiguous_ids)
            {
                Ok((next, ambiguous)) => (
                    next,
                    serde_json::json!({"kind": "added", "ambiguousIdentityMatches":
                        ambiguous.into_iter().map(|a| a.0).collect::<Vec<_>>()}),
                ),
                Err(error) => return Ok(error_result(&error)),
            }
        }
        WireOperation::RenameProfile {
            account_id,
            new_label,
        } => match store::rename_profile(&store, &AccountId(account_id), new_label) {
            Ok(next) => (next, serde_json::json!({"kind": "renamed"})),
            Err(error) => return Ok(error_result(&error)),
        },
        WireOperation::RemoveProfile { account_id } => {
            match store::remove_profile(&store, &AccountId(account_id)) {
                Ok(next) => (next, serde_json::json!({"kind": "removed"})),
                Err(error) => return Ok(error_result(&error)),
            }
        }
        WireOperation::BindProviderIdentity {
            account_id,
            provider_account_id,
        } => {
            match store::bind_provider_identity(&store, &AccountId(account_id), provider_account_id)
            {
                Ok(next) => (next, serde_json::json!({"kind": "identityBound"})),
                Err(error) => return Ok(error_result(&error)),
            }
        }
        WireOperation::BindCodexSeat {
            account_id,
            workspace_scope,
            email,
        } => match store::bind_codex_seat(&store, &AccountId(account_id), workspace_scope, email) {
            Ok(next) => (next, serde_json::json!({"kind":"identityBound"})),
            Err(error) => return Ok(error_result(&error)),
        },
        WireOperation::ReorderProfiles {
            provider,
            account_ids,
        } => {
            let provider = AccountProvider::from_key(&provider)
                .ok_or_else(|| format!("unknown provider: {provider}"))?;
            let account_ids = account_ids.into_iter().map(AccountId).collect::<Vec<_>>();
            match store::reorder_profiles(&store, provider, &account_ids) {
                Ok(next) => (next, serde_json::json!({"kind": "reordered"})),
                Err(error) => return Ok(error_result(&error)),
            }
        }
        WireOperation::SetSelection { provider, tag } => {
            let provider = AccountProvider::from_key(&provider)
                .ok_or_else(|| format!("unknown provider: {provider}"))?;
            match store::set_selection(&store, provider, tag) {
                Ok(next) => (next, serde_json::json!({"kind": "selectionSet"})),
                Err(error) => return Ok(error_result(&error)),
            }
        }
        WireOperation::MigrateOnce {
            provider,
            email,
            workspace_display_name,
            schedule_owner,
            signed_in,
        } => {
            let provider = AccountProvider::from_key(&provider)
                .ok_or_else(|| format!("unknown provider: {provider}"))?;
            let legacy = LegacySingleAccountSettings {
                provider,
                email,
                workspace_display_name,
                schedule_owner,
                signed_in,
            };
            match store::migrate_once(&store, legacy) {
                Ok((next, outcome)) => {
                    let outcome_json = match outcome {
                        MigrateOutcome::Migrated(id) => {
                            serde_json::json!({"kind": "migrated", "accountId": id.0})
                        }
                        MigrateOutcome::AlreadyMigrated => {
                            serde_json::json!({"kind": "alreadyMigrated"})
                        }
                    };
                    (next, outcome_json)
                }
                Err(error) => return Ok(error_result(&error)),
            }
        }
    };

    let output = serde_json::json!({
        "schemaVersion": 1,
        "ok": true,
        "store": store_to_json(&next_store),
        "outcome": outcome_json,
    });
    serde_json::to_string(&output).map_err(|_| "internal: store encoding failed".to_string())
}

/// Store operation failures are reported as a normal (exit-0) JSON result
/// with `"ok": false`, not a process failure: a rejected add/rename/remove/
/// reorder is an expected, callable outcome the UI must display, not a crash.
fn error_result(error: &StoreError) -> String {
    serde_json::to_string(&serde_json::json!({
        "schemaVersion": 1,
        "ok": false,
        "error": store_error_json(error),
    }))
    .unwrap_or_else(|_| {
        "{\"schemaVersion\":1,\"ok\":false,\"error\":{\"kind\":\"internal\"}}".to_string()
    })
}

// =========================================================================
// Shared menu/window JSON helpers
// =========================================================================

fn window_json(
    value: &CombinedValue,
    account_reset_times: &[(AccountId, Option<i64>)],
    excluded: &[(AccountId, ExclusionReason)],
) -> serde_json::Value {
    let value_json = match value {
        CombinedValue::Unavailable => serde_json::json!({"state": "unavailable"}),
        CombinedValue::Partial {
            used_percent,
            method,
            covered,
            total,
        } => serde_json::json!({
            "state": "partial",
            "usedPercent": used_percent,
            "method": method_label(*method),
            "covered": covered,
            "total": total,
        }),
        CombinedValue::Full {
            used_percent,
            method,
            covered,
        } => serde_json::json!({
            "state": "full",
            "usedPercent": used_percent,
            "method": method_label(*method),
            "covered": covered,
        }),
    };
    serde_json::json!({
        "value": value_json,
        "accountResetTimes": account_reset_times.iter().map(|(id, reset)| serde_json::json!({
            "accountId": id.0,
            "resetsAtUnix": reset,
        })).collect::<Vec<_>>(),
        "excluded": excluded.iter().map(|(id, reason)| serde_json::json!({
            "accountId": id.0,
            "reason": exclusion_label(reason.clone()),
        })).collect::<Vec<_>>(),
    })
}

fn method_label(method: CombineMethod) -> &'static str {
    match method {
        CombineMethod::Weighted => "weighted",
        CombineMethod::Average => "average",
    }
}

fn exclusion_label(reason: ExclusionReason) -> &'static str {
    match reason {
        ExclusionReason::Stale => "stale",
        ExclusionReason::Unknown => "unknown",
        ExclusionReason::RefreshFailed => "refreshFailed",
        ExclusionReason::DifferentScope => "differentScope",
        ExclusionReason::DuplicateAccount => "duplicateAccount",
        ExclusionReason::InvalidValue => "invalidValue",
    }
}

fn read_bounded_stdin(max_bytes: usize) -> Option<String> {
    let mut buffer = Vec::new();
    let mut handle = std::io::stdin().take((max_bytes + 1) as u64);
    handle.read_to_end(&mut buffer).ok()?;
    if buffer.len() > max_bytes {
        return None;
    }
    String::from_utf8(buffer).ok()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mode = args.get(1).map(String::as_str);
    let known_modes = [
        "--fixture-menu",
        "--fixture-accounts",
        "--fixture-migrate",
        "--fixture-store",
    ];
    if args.len() != 2 || !known_modes.contains(&mode.unwrap_or("")) {
        eprintln!(
            "usage: ais-multi-account-menu --fixture-menu | --fixture-accounts | --fixture-migrate | --fixture-store"
        );
        std::process::exit(2);
    }
    let Some(input) = read_bounded_stdin(MAX_INPUT_BYTES) else {
        eprintln!("invalid multi-account menu input");
        std::process::exit(2);
    };
    let outcome = match mode {
        Some("--fixture-menu") => run_fixture_menu(&input),
        Some("--fixture-accounts") => run_fixture_accounts(&input),
        Some("--fixture-migrate") => run_fixture_migrate(&input),
        Some("--fixture-store") => run_fixture_store(&input),
        _ => unreachable!("validated above"),
    };
    match outcome {
        Ok(output) => println!("{output}"),
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn combined_selection_reports_partial_coverage_and_excluded_reasons() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "provider": "claude",
            "selection": {"kind": "combined"},
            "accounts": [
                {"id": "claude:a", "label": "A", "authState": "signedIn"},
                {"id": "claude:b", "label": "B", "authState": "signedIn"}
            ],
            "readings": [
                {"accountId": "claude:a", "window": "fiveHour", "scope": "claude:five_hour:v1",
                 "usedPercent": 20.0, "totalCapacity": null, "resetsAtUnix": 111,
                 "freshness": "fresh", "refreshFailed": false},
                {"accountId": "claude:b", "window": "fiveHour", "scope": "claude:five_hour:v1",
                 "usedPercent": 90.0, "totalCapacity": null, "resetsAtUnix": 222,
                 "freshness": "stale", "refreshFailed": false}
            ]
        })
        .to_string();

        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_menu(&input).unwrap()).unwrap();
        assert_eq!(result["fiveHour"]["value"]["state"], "partial");
        assert_eq!(result["fiveHour"]["value"]["usedPercent"], 20.0);
        assert_eq!(result["fiveHour"]["value"]["covered"], 1);
        assert_eq!(result["fiveHour"]["value"]["total"], 2);
        assert_eq!(result["fiveHour"]["excluded"][0]["accountId"], "claude:b");
        assert_eq!(result["fiveHour"]["excluded"][0]["reason"], "stale");
        assert_eq!(result["weekly"]["value"]["state"], "unavailable");
        assert_eq!(
            result["fiveHour"]["accountResetTimes"][0]["accountId"],
            "claude:a"
        );
        assert_eq!(
            result["fiveHour"]["accountResetTimes"][0]["resetsAtUnix"],
            111
        );
        assert_eq!(
            result["fiveHour"]["accountResetTimes"][1]["accountId"],
            "claude:b"
        );
        assert_eq!(
            result["fiveHour"]["accountResetTimes"][1]["resetsAtUnix"],
            222
        );
    }

    #[test]
    fn specific_selection_ignores_the_other_accounts_reading() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "provider": "codex",
            "selection": {"kind": "specific", "accountId": "codex:a"},
            "accounts": [
                {"id": "codex:a", "label": "A", "authState": "signedIn"},
                {"id": "codex:b", "label": "B", "authState": "signedIn"}
            ],
            "readings": [
                {"accountId": "codex:a", "window": "weekly", "scope": "codex:weekly:v1",
                 "usedPercent": 15.0, "totalCapacity": null, "resetsAtUnix": 500,
                 "freshness": "fresh", "refreshFailed": false},
                {"accountId": "codex:b", "window": "weekly", "scope": "codex:weekly:v1",
                 "usedPercent": 99.0, "totalCapacity": null, "resetsAtUnix": 600,
                 "freshness": "fresh", "refreshFailed": false}
            ]
        })
        .to_string();

        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_menu(&input).unwrap()).unwrap();
        assert_eq!(result["weekly"]["value"]["state"], "full");
        assert_eq!(result["weekly"]["value"]["usedPercent"], 15.0);
        assert_eq!(result["weekly"]["value"]["covered"], 1);
    }

    #[test]
    fn rejects_unknown_schema_version_and_malformed_json() {
        assert!(run_fixture_menu("not json").is_err());
        let bad = serde_json::json!({"schemaVersion": 2, "provider": "codex",
            "selection": {"kind": "combined"}, "accounts": [], "readings": []})
        .to_string();
        assert!(run_fixture_menu(&bad).is_err());
    }

    #[test]
    fn claude_and_codex_run_the_same_pipeline() {
        for provider in ["claude", "codex"] {
            let input = serde_json::json!({
                "schemaVersion": 1,
                "provider": provider,
                "selection": {"kind": "combined"},
                "accounts": [{"id": "x:a", "label": "A", "authState": "signedIn"}],
                "readings": [
                    {"accountId": "x:a", "window": "fiveHour", "scope": "scope:v1",
                     "usedPercent": 5.0, "totalCapacity": null, "resetsAtUnix": 1,
                     "freshness": "fresh", "refreshFailed": false}
                ]
            })
            .to_string();
            let result: serde_json::Value =
                serde_json::from_str(&run_fixture_menu(&input).unwrap()).unwrap();
            assert_eq!(result["fiveHour"]["value"]["state"], "full", "{provider}");
            assert_eq!(
                result["fiveHour"]["value"]["usedPercent"], 5.0,
                "{provider}"
            );
        }
    }

    #[test]
    fn accounts_mode_rejects_duplicate_identity_and_duplicate_id_and_reports_ambiguous() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "accounts": [
                {"id": "claude:a", "provider": "claude", "label": "A", "email": "me@example.com",
                 "workspaceId": null, "workspaceDisplayName": "Acme Co", "authState": "signedIn", "scheduleOwner": "a-sched"},
                {"id": "claude:b", "provider": "claude", "label": "B (dup email)", "email": "ME@example.com ",
                 "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn", "scheduleOwner": "b-sched"},
                {"id": "claude:a", "provider": "claude", "label": "A again", "email": null,
                 "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn", "scheduleOwner": "a2-sched"},
                {"id": "codex:a", "provider": "codex", "label": "Codex A", "email": "me@example.com",
                 "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn", "scheduleOwner": "codex-a-sched"},
                {"id": "claude:c", "provider": "claude", "label": "C (same display name, no id)", "email": "distinct@example.com",
                 "workspaceId": null, "workspaceDisplayName": "acme co", "authState": "signedIn", "scheduleOwner": "c-sched"}
            ]
        })
        .to_string();
        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_accounts(&input).unwrap()).unwrap();
        let results = result["results"].as_array().unwrap();
        assert_eq!(results[0]["accepted"], true);
        assert_eq!(results[1]["accepted"], false);
        assert_eq!(results[1]["reason"], "duplicateIdentity");
        assert_eq!(results[1]["existingId"], "claude:a");
        assert_eq!(results[2]["accepted"], false);
        assert_eq!(results[2]["reason"], "duplicateId");
        assert_eq!(results[3]["accepted"], true);
        // Same display name as claude:a, no authoritative id: added, but
        // flagged as ambiguous rather than merged or silently accepted.
        assert_eq!(results[4]["accepted"], true);
        assert_eq!(results[4]["ambiguousIdentityMatches"][0], "claude:a");
    }

    #[test]
    fn migrate_mode_preserves_schedule_owner_and_triggers_no_refresh() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "provider": "codex",
            "email": "owner@example.com",
            "workspaceDisplayName": "Acme",
            "scheduleOwner": "codex-existing-schedule-owner",
            "signedIn": true
        })
        .to_string();
        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_migrate(&input).unwrap()).unwrap();
        assert_eq!(result["scheduleOwner"], "codex-existing-schedule-owner");
        assert_eq!(result["authState"], "signedIn");
        assert_eq!(result["lastRefreshUnix"], serde_json::Value::Null);
        assert_eq!(result["id"], "codex:migrated-default");
    }

    #[test]
    fn migrate_mode_rejects_wrong_schema_version() {
        let input = serde_json::json!({
            "schemaVersion": 2, "provider": "claude", "email": null, "workspaceDisplayName": null,
            "scheduleOwner": "x", "signedIn": false
        })
        .to_string();
        assert!(run_fixture_migrate(&input).is_err());
    }

    // --- --fixture-store ---------------------------------------------

    fn empty_store_json() -> serde_json::Value {
        serde_json::json!({"schemaVersion": 1, "profiles": [], "selections": [], "migratedProviders": []})
    }

    #[test]
    fn store_mode_add_rename_remove_round_trip_preserves_schedule_owner() {
        let add_input = serde_json::json!({
            "schemaVersion": 1,
            "store": empty_store_json(),
            "operation": {"kind": "addProfile", "profile": {
                "id": "claude:a", "provider": "claude", "label": "Work", "email": "a@example.com",
                "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn",
                "scheduleOwner": "claude-a-sched", "lastRefreshUnix": null, "lastRefreshFailed": false
            }}
        })
        .to_string();
        let added: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&add_input).unwrap()).unwrap();
        assert_eq!(added["ok"], true);
        assert_eq!(added["outcome"]["kind"], "added");
        let store_after_add = added["store"].clone();

        let rename_input = serde_json::json!({
            "schemaVersion": 1,
            "store": store_after_add,
            "operation": {"kind": "renameProfile", "accountId": "claude:a", "newLabel": "Renamed"}
        })
        .to_string();
        let renamed: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&rename_input).unwrap()).unwrap();
        assert_eq!(renamed["store"]["profiles"][0]["label"], "Renamed");
        assert_eq!(
            renamed["store"]["profiles"][0]["scheduleOwner"],
            "claude-a-sched"
        );

        let remove_input = serde_json::json!({
            "schemaVersion": 1,
            "store": renamed["store"].clone(),
            "operation": {"kind": "removeProfile", "accountId": "claude:a"}
        })
        .to_string();
        let removed: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&remove_input).unwrap()).unwrap();
        assert_eq!(removed["store"]["profiles"].as_array().unwrap().len(), 0);
    }

    #[test]
    fn store_mode_binds_verified_provider_identity_without_replacing_local_id() {
        let store = serde_json::json!({
            "schemaVersion": 1,
            "profiles": [{
                "id": "codex:local-profile", "provider": "codex", "label": "Work",
                "providerAccountId": null, "email": null, "workspaceId": null,
                "workspaceDisplayName": null, "authState": "signedOut",
                "scheduleOwner": "codex-local-schedule", "lastRefreshUnix": null,
                "lastRefreshFailed": false
            }],
            "selections": [], "migratedProviders": []
        });
        let input = serde_json::json!({
            "schemaVersion": 1,
            "store": store,
            "operation": {
                "kind": "bindProviderIdentity",
                "accountId": "codex:local-profile",
                "providerAccountId": "observed-account-7"
            }
        })
        .to_string();

        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&input).unwrap()).unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(result["store"]["profiles"][0]["id"], "codex:local-profile");
        assert_eq!(
            result["store"]["profiles"][0]["providerAccountId"],
            "observed-account-7"
        );
        assert_eq!(result["store"]["profiles"][0]["authState"], "signedIn");
        assert_eq!(
            result["store"]["profiles"][0]["scheduleOwner"],
            "codex-local-schedule"
        );
    }

    #[test]
    fn store_mode_duplicate_identity_is_reported_as_ok_false_not_a_process_failure() {
        let store_with_a = serde_json::json!({"schemaVersion": 1, "profiles": [{
            "id": "claude:a", "provider": "claude", "label": "A", "email": "shared@example.com",
            "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn",
            "scheduleOwner": "a-sched", "lastRefreshUnix": null, "lastRefreshFailed": false
        }], "selections": [], "migratedProviders": []});
        let input = serde_json::json!({
            "schemaVersion": 1,
            "store": store_with_a,
            "operation": {"kind": "addProfile", "profile": {
                "id": "claude:b", "provider": "claude", "label": "B", "email": "shared@example.com",
                "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn",
                "scheduleOwner": "b-sched", "lastRefreshUnix": null, "lastRefreshFailed": false
            }}
        })
        .to_string();
        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&input).unwrap()).unwrap();
        assert_eq!(result["ok"], false);
        assert_eq!(result["error"]["kind"], "duplicateIdentity");
        assert_eq!(result["error"]["existingId"], "claude:a");
    }

    #[test]
    fn store_mode_reorders_only_the_requested_providers_profiles() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "store": {
                "schemaVersion": 1,
                "profiles": [
                    {"id": "claude:only", "provider": "claude", "label": "Claude", "email": null,
                     "workspaceId": null, "workspaceDisplayName": null, "authState": "signedOut",
                     "scheduleOwner": "claude-sched", "lastRefreshUnix": null, "lastRefreshFailed": false},
                    {"id": "codex:first", "provider": "codex", "label": "First", "email": null,
                     "workspaceId": null, "workspaceDisplayName": null, "authState": "signedOut",
                     "scheduleOwner": "codex-first-sched", "lastRefreshUnix": null, "lastRefreshFailed": false},
                    {"id": "codex:second", "provider": "codex", "label": "Second", "email": null,
                     "workspaceId": null, "workspaceDisplayName": null, "authState": "signedOut",
                     "scheduleOwner": "codex-second-sched", "lastRefreshUnix": null, "lastRefreshFailed": false}
                ],
                "selections": [{"provider": "claude", "tag": "claude:only"}],
                "migratedProviders": ["claude"]
            },
            "operation": {
                "kind": "reorderProfiles",
                "provider": "codex",
                "accountIds": ["codex:second", "codex:first"]
            }
        }).to_string();

        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&input).unwrap()).unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(result["outcome"]["kind"], "reordered");
        let profiles = result["store"]["profiles"].as_array().unwrap();
        assert_eq!(profiles[0]["id"], "claude:only");
        assert_eq!(profiles[1]["id"], "codex:second");
        assert_eq!(profiles[2]["id"], "codex:first");
        assert_eq!(
            result["store"]["selections"],
            serde_json::json!([
                {"provider": "claude", "tag": "claude:only"}
            ])
        );
        assert_eq!(
            result["store"]["migratedProviders"],
            serde_json::json!(["claude"])
        );
    }

    #[test]
    fn store_mode_migrate_once_is_idempotent_across_two_calls() {
        let migrate_op = serde_json::json!({
            "kind": "migrateOnce", "provider": "claude", "email": "owner@example.com",
            "workspaceDisplayName": null, "scheduleOwner": "claude-sched", "signedIn": true
        });
        let first_input = serde_json::json!({"schemaVersion": 1, "store": empty_store_json(), "operation": migrate_op.clone()}).to_string();
        let first: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&first_input).unwrap()).unwrap();
        assert_eq!(first["outcome"]["kind"], "migrated");

        let second_input = serde_json::json!({"schemaVersion": 1, "store": first["store"].clone(), "operation": migrate_op}).to_string();
        let second: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&second_input).unwrap()).unwrap();
        assert_eq!(second["outcome"]["kind"], "alreadyMigrated");
        assert_eq!(second["store"]["profiles"].as_array().unwrap().len(), 1);
        assert_eq!(
            second["store"], first["store"],
            "a no-op migration leaves the store unchanged"
        );
    }

    #[test]
    fn store_mode_set_selection_keeps_providers_independent() {
        let input = serde_json::json!({
            "schemaVersion": 1,
            "store": empty_store_json(),
            "operation": {"kind": "setSelection", "provider": "claude", "tag": "claude:a"}
        })
        .to_string();
        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&input).unwrap()).unwrap();
        let selections = result["store"]["selections"].as_array().unwrap();
        assert_eq!(selections.len(), 1);
        assert_eq!(selections[0]["provider"], "claude");
        assert_eq!(selections[0]["tag"], "claude:a");
    }

    #[test]
    fn store_mode_rejects_unsupported_schema_version() {
        let mut store = empty_store_json();
        store["schemaVersion"] = serde_json::json!(2);
        let input = serde_json::json!({
            "schemaVersion": 1, "store": store,
            "operation": {"kind": "setSelection", "provider": "claude", "tag": "::combined::"}
        })
        .to_string();
        let result: serde_json::Value =
            serde_json::from_str(&run_fixture_store(&input).unwrap()).unwrap();
        assert_eq!(result["ok"], false);
        assert_eq!(result["error"]["kind"], "unsupportedSchemaVersion");
    }

    #[test]
    fn store_mode_restart_simulation_replays_the_same_sequence_to_the_same_state() {
        // "Restart" = the process exits between every call; only the JSON
        // `store` value carries state forward, exactly like a real restart
        // reading a persisted file back in.
        let run_sequence = || -> serde_json::Value {
            let migrate_input = serde_json::json!({
                "schemaVersion": 1, "store": empty_store_json(),
                "operation": {"kind": "migrateOnce", "provider": "claude", "email": "a@example.com",
                    "workspaceDisplayName": null, "scheduleOwner": "claude-sched", "signedIn": true}
            })
            .to_string();
            let after_migrate: serde_json::Value =
                serde_json::from_str(&run_fixture_store(&migrate_input).unwrap()).unwrap();

            let select_input = serde_json::json!({
                "schemaVersion": 1, "store": after_migrate["store"].clone(),
                "operation": {"kind": "setSelection", "provider": "claude", "tag": "::combined::"}
            })
            .to_string();
            let after_select: serde_json::Value =
                serde_json::from_str(&run_fixture_store(&select_input).unwrap()).unwrap();
            after_select["store"].clone()
        };
        assert_eq!(run_sequence(), run_sequence());
    }
}
