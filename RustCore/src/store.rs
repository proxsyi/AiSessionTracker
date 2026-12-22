//! Versioned, pure, in-memory multi-account store transitions.
//!
//! This module performs no file IO and owns no persistence format: every
//! public function takes a whole [`AccountStore`] value and one operation,
//! and returns a whole new value (or an error) — never a partial field
//! mutation. "Atomic persistence" is therefore the caller's job and is
//! trivial to implement correctly on top of this: write the returned value
//! to a temp file and atomically replace the real file, never edit the
//! real file in place. A `schema_version` mismatch is rejected up front so
//! a newer store format is never silently misread by older policy code.
//!
//! Isolation: every function here that doesn't target a specific profile
//! id only ever touches the one provider or profile named by its
//! operation. Selections are stored per provider; migrating, adding,
//! renaming, or removing one provider's profile never changes another
//! provider's profiles or selection.

use crate::accounts::{
    AccountId, AccountProfile, AccountProvider, AccountRegistry, AddAccountError, AuthState,
    LegacySingleAccountSettings, migrate_legacy_single_account,
};
use std::collections::HashSet;

/// The only schema version this build of the policy understands. Bump this
/// only alongside a matching migration in the CLI/store boundary; this
/// module intentionally has no upgrade logic of its own.
pub const CURRENT_SCHEMA_VERSION: u32 = 1;

/// The combined tag meaning "no specific account, blend every eligible
/// account" — shared with [`crate::combine::MenuSelection`] at the wire
/// boundary. Kept as a plain string here so this module stays decoupled
/// from the combine module's selection type.
pub const COMBINED_SELECTION_TAG: &str = "::combined::";

/// Whole persisted state: every known profile, each provider's current
/// menu selection, and which providers have already run their one-time
/// legacy migration. Profile order within a provider is user-defined and
/// remains stable across persistence and unrelated provider operations.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct AccountStore {
    pub schema_version: u32,
    pub profiles: Vec<AccountProfile>,
    pub selections: Vec<(AccountProvider, String)>,
    pub migrated_providers: Vec<AccountProvider>,
}

impl AccountStore {
    pub fn new() -> Self {
        Self {
            schema_version: CURRENT_SCHEMA_VERSION,
            ..Default::default()
        }
    }

    fn registry(&self) -> AccountRegistry {
        let mut registry = AccountRegistry::new();
        for profile in &self.profiles {
            // Every profile already in this store was accepted once by
            // `AccountRegistry::add`; rebuilding it here can't fail unless
            // the store was hand-corrupted, in which case silently
            // dropping an impossible duplicate is safer than panicking.
            let _ = registry.add(profile.clone());
        }
        registry
    }

    pub fn selection_for(&self, provider: AccountProvider) -> Option<&str> {
        self.selections
            .iter()
            .find(|(p, _)| *p == provider)
            .map(|(_, tag)| tag.as_str())
    }

    pub fn profile(&self, id: &AccountId) -> Option<&AccountProfile> {
        self.profiles.iter().find(|p| &p.id == id)
    }

    pub fn profiles_for(&self, provider: AccountProvider) -> Vec<&AccountProfile> {
        self.profiles
            .iter()
            .filter(|p| p.provider == provider)
            .collect()
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum StoreError {
    UnsupportedSchemaVersion(u32),
    DuplicateIdentity { existing: AccountId },
    AmbiguousIdentity { existing: Vec<AccountId> },
    InvalidAmbiguousReview,
    DuplicateId,
    ProfileNotFound(AccountId),
    InvalidProfileOrder,
    InvalidProviderIdentity,
    ProviderIdentityChanged,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum MigrateOutcome {
    Migrated(AccountId),
    AlreadyMigrated,
}

fn check_schema(store: &AccountStore) -> Result<(), StoreError> {
    if store.schema_version != CURRENT_SCHEMA_VERSION {
        return Err(StoreError::UnsupportedSchemaVersion(store.schema_version));
    }
    Ok(())
}

/// Add a new profile. Fails on an authoritative duplicate identity/id,
/// or requires explicit review when exactly one side has a provider account
/// ID and an email/workspace fallback overlaps. Display-name-only overlaps
/// remain advisory in the returned list.
pub fn add_profile(
    store: &AccountStore,
    profile: AccountProfile,
) -> Result<(AccountStore, Vec<AccountId>), StoreError> {
    add_profile_after_identity_review(store, profile, &[])
}

/// Add a profile after the caller has explicitly reviewed every ambiguous
/// partial provider-ID overlap. Stale or incomplete confirmations fail closed.
pub fn add_profile_after_identity_review(
    store: &AccountStore,
    profile: AccountProfile,
    reviewed_ambiguous_ids: &[AccountId],
) -> Result<(AccountStore, Vec<AccountId>), StoreError> {
    check_schema(store)?;
    let mut registry = store.registry();
    let ambiguous = registry.ambiguous_matches(profile.provider, &profile.identity);
    registry
        .add_after_identity_review(profile.clone(), reviewed_ambiguous_ids)
        .map_err(|error| match error {
            AddAccountError::DuplicateIdentity { existing } => {
                StoreError::DuplicateIdentity { existing }
            }
            AddAccountError::AmbiguousIdentity { existing } => {
                StoreError::AmbiguousIdentity { existing }
            }
            AddAccountError::InvalidAmbiguousReview => StoreError::InvalidAmbiguousReview,
            AddAccountError::DuplicateId => StoreError::DuplicateId,
        })?;
    let mut next = store.clone();
    next.profiles.push(profile);
    Ok((next, ambiguous))
}

/// Bind a provider-issued identity to an existing local profile after the
/// caller has verified it. The local profile id and schedule owner never
/// change. Rebinding an already-bound profile to a different provider
/// identity is rejected so history cannot silently move between accounts.
pub fn bind_provider_identity(
    store: &AccountStore,
    id: &AccountId,
    provider_account_id: String,
) -> Result<AccountStore, StoreError> {
    check_schema(store)?;
    let provider_account_id = provider_account_id.trim();
    if provider_account_id.is_empty()
        || provider_account_id.len() > 1024
        || provider_account_id
            .chars()
            .any(|character| character.is_control())
    {
        return Err(StoreError::InvalidProviderIdentity);
    }
    let existing = store
        .profile(id)
        .ok_or_else(|| StoreError::ProfileNotFound(id.clone()))?;
    if existing
        .identity
        .provider_account_id
        .as_deref()
        .is_some_and(|current| current != provider_account_id)
    {
        return Err(StoreError::ProviderIdentityChanged);
    }

    let mut next = store.clone();
    let profile = next
        .profiles
        .iter_mut()
        .find(|profile| &profile.id == id)
        .ok_or_else(|| StoreError::ProfileNotFound(id.clone()))?;
    profile.identity.provider_account_id = Some(provider_account_id.to_string());
    profile.auth_state = AuthState::SignedIn;

    let mut registry = AccountRegistry::new();
    for profile in next.profiles.iter().filter(|profile| &profile.id != id) {
        registry.add(profile.clone()).map_err(|error| match error {
            AddAccountError::DuplicateIdentity { existing } => {
                StoreError::DuplicateIdentity { existing }
            }
            AddAccountError::AmbiguousIdentity { existing } => {
                StoreError::AmbiguousIdentity { existing }
            }
            AddAccountError::InvalidAmbiguousReview => StoreError::InvalidAmbiguousReview,
            AddAccountError::DuplicateId => StoreError::DuplicateId,
        })?;
    }
    let bound_profile = next
        .profile(id)
        .ok_or_else(|| StoreError::ProfileNotFound(id.clone()))?;
    registry
        .add(bound_profile.clone())
        .map_err(|error| match error {
            AddAccountError::DuplicateIdentity { existing } => {
                StoreError::DuplicateIdentity { existing }
            }
            AddAccountError::AmbiguousIdentity { existing } => {
                StoreError::AmbiguousIdentity { existing }
            }
            AddAccountError::InvalidAmbiguousReview => StoreError::InvalidAmbiguousReview,
            AddAccountError::DuplicateId => StoreError::DuplicateId,
        })?;
    Ok(next)
}

/// Bind the verified Codex workspace and seat. Keep an existing raw
/// workspace binding stable (including its scheduled-chat namespace); use a
/// distinct compound key only for a second seat in that same workspace.
pub fn bind_codex_seat(
    store: &AccountStore,
    id: &AccountId,
    workspace: String,
    email: String,
) -> Result<AccountStore, StoreError> {
    use crate::codex_seat::{binding, email_hash, parts};
    check_schema(store)?;
    let (raw, component) = parts(&workspace).ok_or(StoreError::InvalidProviderIdentity)?;
    if component.is_some() {
        return Err(StoreError::InvalidProviderIdentity);
    }
    let hash = email_hash(&email).ok_or(StoreError::InvalidProviderIdentity)?;
    let current = store
        .profile(id)
        .ok_or_else(|| StoreError::ProfileNotFound(id.clone()))?;
    if current.provider != crate::accounts::AccountProvider::Codex {
        return Err(StoreError::InvalidProviderIdentity);
    }
    if let Some(ref old) = current.identity.provider_account_id {
        let (old_raw, old_hash) = parts(old).ok_or(StoreError::InvalidProviderIdentity)?;
        if old_raw != raw
            || old_hash.is_some_and(|h| h != hash)
            || current
                .identity
                .email
                .as_deref()
                .and_then(email_hash)
                .is_some_and(|h| h != hash)
        {
            return Err(StoreError::ProviderIdentityChanged);
        }
    }
    let mut shared = false;
    for other in store
        .profiles
        .iter()
        .filter(|p| p.id != *id && p.provider == current.provider)
    {
        let Some((other_workspace, embedded)) = other
            .identity
            .provider_account_id
            .as_deref()
            .and_then(parts)
        else {
            continue;
        };
        if other_workspace != raw {
            continue;
        }
        shared = true;
        let known = other.identity.email.as_deref().and_then(email_hash);
        // A legacy workspace binding must first be observed through its own
        // isolated CLI home. Do not guess which seat it represents.
        if embedded.is_none() && known.is_none() {
            return Err(StoreError::InvalidProviderIdentity);
        }
        if embedded.zip(known.as_deref()).is_some_and(|(a, b)| a != b) {
            return Err(StoreError::InvalidProviderIdentity);
        }
        if embedded.or(known.as_deref()) == Some(hash.as_str()) {
            return Err(StoreError::DuplicateIdentity {
                existing: other.id.clone(),
            });
        }
    }
    let identity = match current.identity.provider_account_id.clone() {
        Some(identity) => identity,
        None if shared => binding(raw, &hash).ok_or(StoreError::InvalidProviderIdentity)?,
        None => raw.to_owned(),
    };
    let mut next = store.clone();
    let p = next
        .profiles
        .iter_mut()
        .find(|p| p.id == *id)
        .ok_or_else(|| StoreError::ProfileNotFound(id.clone()))?;
    p.identity.provider_account_id = Some(identity);
    p.identity.email = Some(email.trim().to_owned());
    p.auth_state = AuthState::SignedIn;
    Ok(next)
}

/// Rename only changes the display label. The id, identity, auth state,
/// `schedule_owner`, and refresh timestamps are untouched, so usage
/// history and reset tracking keyed by id or `schedule_owner` stay valid
/// across a rename.
pub fn rename_profile(
    store: &AccountStore,
    id: &AccountId,
    new_label: String,
) -> Result<AccountStore, StoreError> {
    check_schema(store)?;
    let mut next = store.clone();
    let Some(profile) = next.profiles.iter_mut().find(|p| &p.id == id) else {
        return Err(StoreError::ProfileNotFound(id.clone()));
    };
    profile.label = new_label;
    Ok(next)
}

/// Remove one profile. If it was the active selection for its provider,
/// that provider's selection falls back to Combined rather than pointing
/// at a removed account; every other provider's selection and every other
/// profile (including other profiles on the same provider) is untouched.
pub fn remove_profile(store: &AccountStore, id: &AccountId) -> Result<AccountStore, StoreError> {
    check_schema(store)?;
    let mut next = store.clone();
    let before = next.profiles.len();
    next.profiles.retain(|p| &p.id != id);
    if next.profiles.len() == before {
        return Err(StoreError::ProfileNotFound(id.clone()));
    }
    for (_, tag) in next.selections.iter_mut() {
        if tag == &id.0 {
            *tag = COMBINED_SELECTION_TAG.to_string();
        }
    }
    Ok(next)
}

/// Reorder one provider's profiles without changing any profile data,
/// another provider's order, or either provider's menu selection. The
/// caller must provide an exact permutation of the provider's current ids.
pub fn reorder_profiles(
    store: &AccountStore,
    provider: AccountProvider,
    ordered_ids: &[AccountId],
) -> Result<AccountStore, StoreError> {
    check_schema(store)?;

    let current_ids: Vec<&AccountId> = store
        .profiles
        .iter()
        .filter(|profile| profile.provider == provider)
        .map(|profile| &profile.id)
        .collect();
    let current_set: HashSet<&AccountId> = current_ids.iter().copied().collect();
    let ordered_set: HashSet<&AccountId> = ordered_ids.iter().collect();
    if current_set.len() != current_ids.len()
        || ordered_set.len() != ordered_ids.len()
        || ordered_set != current_set
    {
        return Err(StoreError::InvalidProfileOrder);
    }

    let mut reordered = Vec::with_capacity(ordered_ids.len());
    for id in ordered_ids {
        let profile = store
            .profiles
            .iter()
            .find(|profile| profile.provider == provider && profile.id == *id)
            .ok_or(StoreError::InvalidProfileOrder)?;
        reordered.push(profile.clone());
    }

    let mut next = store.clone();
    let mut reordered = reordered.into_iter();
    for profile in next
        .profiles
        .iter_mut()
        .filter(|profile| profile.provider == provider)
    {
        *profile = reordered
            .next()
            .expect("validated order has one id per provider profile");
    }
    debug_assert!(reordered.next().is_none());
    Ok(next)
}

/// Set one provider's menu selection (`tag` is an account id string or
/// [`COMBINED_SELECTION_TAG`]). Never validates that `tag` names a real
/// profile — a selection pointing at a not-yet-added or just-removed
/// account is representable and the combine layer already treats an
/// unresolvable specific selection as `Unavailable`, never a crash or a
/// silent fallback to a different account.
pub fn set_selection(
    store: &AccountStore,
    provider: AccountProvider,
    tag: String,
) -> Result<AccountStore, StoreError> {
    check_schema(store)?;
    let mut next = store.clone();
    match next.selections.iter_mut().find(|(p, _)| *p == provider) {
        Some(entry) => entry.1 = tag,
        None => next.selections.push((provider, tag)),
    }
    Ok(next)
}

/// One-time idempotent legacy migration. If `legacy.provider` has already
/// migrated, this is a no-op: the returned store is unchanged (not even
/// cloned-and-equal-but-different) and the outcome is `AlreadyMigrated` —
/// never a second profile, a changed `schedule_owner`, or a triggered
/// refresh/ping.
pub fn migrate_once(
    store: &AccountStore,
    legacy: LegacySingleAccountSettings,
) -> Result<(AccountStore, MigrateOutcome), StoreError> {
    check_schema(store)?;
    if store.migrated_providers.contains(&legacy.provider) {
        return Ok((store.clone(), MigrateOutcome::AlreadyMigrated));
    }
    let profile = migrate_legacy_single_account(legacy.clone());
    let profile_id = profile.id.clone();
    let mut registry = store.registry();
    match registry.add(profile.clone()) {
        Ok(()) => {}
        Err(AddAccountError::DuplicateId) => {
            // A profile with this deterministic id already exists (for
            // example from a prior non-idempotent call before this store
            // tracked `migrated_providers`). Mark migrated without adding
            // a duplicate profile.
            let mut next = store.clone();
            next.migrated_providers.push(legacy.provider);
            return Ok((next, MigrateOutcome::AlreadyMigrated));
        }
        Err(AddAccountError::DuplicateIdentity { existing }) => {
            return Err(StoreError::DuplicateIdentity { existing });
        }
        Err(AddAccountError::AmbiguousIdentity { existing }) => {
            return Err(StoreError::AmbiguousIdentity { existing });
        }
        Err(AddAccountError::InvalidAmbiguousReview) => {
            return Err(StoreError::InvalidAmbiguousReview);
        }
    }
    let mut next = store.clone();
    next.profiles.push(profile);
    next.migrated_providers.push(legacy.provider);
    Ok((next, MigrateOutcome::Migrated(profile_id)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::{AccountIdentity, AuthState};

    fn profile(id: &str, provider: AccountProvider, email: Option<&str>) -> AccountProfile {
        AccountProfile {
            id: AccountId(id.to_string()),
            provider,
            label: id.to_string(),
            identity: AccountIdentity {
                email: email.map(str::to_string),
                ..Default::default()
            },
            auth_state: AuthState::SignedIn,
            schedule_owner: format!("{id}-schedule"),
            last_refresh_unix: None,
            last_refresh_failed: false,
        }
    }

    fn legacy(provider: AccountProvider, schedule_owner: &str) -> LegacySingleAccountSettings {
        LegacySingleAccountSettings {
            provider,
            email: Some("owner@example.com".into()),
            workspace_display_name: None,
            schedule_owner: schedule_owner.to_string(),
            signed_in: true,
        }
    }

    #[test]
    fn bind_codex_seat_allows_third_distinct_workspace_member_without_rebinding_legacy() {
        let mut store = AccountStore::new();
        let mut personal = profile("personal", AccountProvider::Codex, None);
        personal.identity.provider_account_id = Some("personal-workspace".into());
        let mut church = profile("church", AccountProvider::Codex, None);
        church.identity.provider_account_id = Some("shared-workspace".into());
        store.profiles = vec![
            personal,
            church,
            profile("third", AccountProvider::Codex, None),
        ];
        let third = AccountId("third".into());
        let church = AccountId("church".into());
        assert_eq!(
            bind_codex_seat(
                &store,
                &third,
                "shared-workspace".into(),
                "new@example.test".into()
            )
            .unwrap_err(),
            StoreError::InvalidProviderIdentity
        );
        let verified = bind_codex_seat(
            &store,
            &church,
            "shared-workspace".into(),
            "old@example.test".into(),
        )
        .unwrap();
        let added = bind_codex_seat(
            &verified,
            &third,
            "shared-workspace".into(),
            "new@example.test".into(),
        )
        .unwrap();
        assert_eq!(added.profiles.len(), 3);
        assert_eq!(
            added
                .profile(&church)
                .unwrap()
                .identity
                .provider_account_id
                .as_deref(),
            Some("shared-workspace")
        );
        assert_eq!(
            added.profile(&church).unwrap().schedule_owner,
            "church-schedule"
        );
        let binding = added
            .profile(&third)
            .unwrap()
            .identity
            .provider_account_id
            .as_deref()
            .unwrap();
        assert_eq!(
            crate::codex_seat::parts(binding).unwrap().0,
            "shared-workspace"
        );
        assert_eq!(
            crate::codex_seat::parts(binding).unwrap().1,
            crate::codex_seat::email_hash("new@example.test").as_deref()
        );
        let mut duplicate = added.clone();
        duplicate
            .profiles
            .push(profile("duplicate", AccountProvider::Codex, None));
        assert_eq!(
            bind_codex_seat(
                &duplicate,
                &AccountId("duplicate".into()),
                "shared-workspace".into(),
                "NEW@example.test".into()
            )
            .unwrap_err(),
            StoreError::DuplicateIdentity { existing: third }
        );
    }

    // --- Schema version gate ---------------------------------------------

    #[test]
    fn every_operation_rejects_an_unsupported_schema_version() {
        let mut store = AccountStore::new();
        store.schema_version = 2;
        assert_eq!(
            add_profile(&store, profile("claude:a", AccountProvider::Claude, None)).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
        assert_eq!(
            rename_profile(&store, &AccountId("x".into()), "y".into()).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
        assert_eq!(
            remove_profile(&store, &AccountId("x".into())).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
        assert_eq!(
            set_selection(&store, AccountProvider::Claude, "x".into()).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
        assert_eq!(
            reorder_profiles(&store, AccountProvider::Claude, &[]).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
        assert_eq!(
            migrate_once(&store, legacy(AccountProvider::Claude, "sched")).unwrap_err(),
            StoreError::UnsupportedSchemaVersion(2)
        );
    }

    // --- Add / rename / remove --------------------------------------

    #[test]
    fn add_profile_reports_ambiguous_display_name_without_blocking() {
        let store = AccountStore::new();
        let mut first = profile("claude:a", AccountProvider::Claude, None);
        first.identity.workspace_display_name = Some("Acme Co".into());
        let (store, _) = add_profile(&store, first).unwrap();

        let mut second = profile("claude:b", AccountProvider::Claude, None);
        second.identity.workspace_display_name = Some("acme co".into());
        let (store, ambiguous) = add_profile(&store, second).unwrap();
        assert_eq!(ambiguous, vec![AccountId("claude:a".into())]);
        assert_eq!(store.profiles.len(), 2);
    }

    #[test]
    fn add_profile_requires_explicit_review_for_partial_provider_identity() {
        let mut bound = profile(
            "codex:bound",
            AccountProvider::Codex,
            Some("shared@example.com"),
        );
        bound.identity.provider_account_id = Some("provider-account-1".into());
        let (store, _) = add_profile(&AccountStore::new(), bound).unwrap();
        let candidate = profile(
            "codex:unbound",
            AccountProvider::Codex,
            Some("SHARED@example.com"),
        );
        let existing = AccountId("codex:bound".into());

        assert_eq!(
            add_profile(&store, candidate.clone()).unwrap_err(),
            StoreError::AmbiguousIdentity {
                existing: vec![existing.clone()]
            }
        );
        assert_eq!(
            store.profiles.len(),
            1,
            "unreviewed add must leave store unchanged"
        );

        let (reviewed, matches) =
            add_profile_after_identity_review(&store, candidate, std::slice::from_ref(&existing))
                .unwrap();
        assert_eq!(reviewed.profiles.len(), 2);
        assert_eq!(matches, vec![existing]);
    }

    #[test]
    fn bind_provider_identity_preserves_local_id_and_marks_profile_signed_in() {
        let store = AccountStore::new();
        let (store, _) = add_profile(
            &store,
            profile("codex:local-profile", AccountProvider::Codex, None),
        )
        .unwrap();

        let bound = bind_provider_identity(
            &store,
            &AccountId("codex:local-profile".into()),
            " observed-account-7 ".into(),
        )
        .unwrap();

        let profile = bound
            .profile(&AccountId("codex:local-profile".into()))
            .unwrap();
        assert_eq!(profile.id, AccountId("codex:local-profile".into()));
        assert_eq!(
            profile.identity.provider_account_id.as_deref(),
            Some("observed-account-7")
        );
        assert_eq!(profile.auth_state, AuthState::SignedIn);
        assert_eq!(
            store
                .profile(&profile.id)
                .unwrap()
                .identity
                .provider_account_id,
            None
        );
    }

    #[test]
    fn rename_never_changes_id_identity_or_schedule_owner() {
        let store = AccountStore::new();
        let (store, _) = add_profile(
            &store,
            profile("claude:a", AccountProvider::Claude, Some("a@example.com")),
        )
        .unwrap();
        let renamed =
            rename_profile(&store, &AccountId("claude:a".into()), "New Label".into()).unwrap();
        let found = renamed.profile(&AccountId("claude:a".into())).unwrap();
        assert_eq!(found.label, "New Label");
        assert_eq!(found.id, AccountId("claude:a".into()));
        assert_eq!(found.schedule_owner, "claude:a-schedule");
        assert_eq!(found.identity.email.as_deref(), Some("a@example.com"));
    }

    #[test]
    fn rename_of_unknown_profile_fails_with_profile_not_found() {
        let store = AccountStore::new();
        assert_eq!(
            rename_profile(&store, &AccountId("missing".into()), "x".into()).unwrap_err(),
            StoreError::ProfileNotFound(AccountId("missing".into()))
        );
    }

    #[test]
    fn remove_falls_back_the_selection_to_combined_without_touching_other_providers() {
        let store = AccountStore::new();
        let (store, _) =
            add_profile(&store, profile("claude:a", AccountProvider::Claude, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("codex:a", AccountProvider::Codex, None)).unwrap();
        let store = set_selection(&store, AccountProvider::Claude, "claude:a".into()).unwrap();
        let store = set_selection(&store, AccountProvider::Codex, "codex:a".into()).unwrap();

        let store = remove_profile(&store, &AccountId("claude:a".into())).unwrap();
        assert_eq!(
            store.selection_for(AccountProvider::Claude),
            Some(COMBINED_SELECTION_TAG)
        );
        // Codex's profile and selection are untouched by removing Claude's.
        assert_eq!(store.selection_for(AccountProvider::Codex), Some("codex:a"));
        assert!(store.profile(&AccountId("codex:a".into())).is_some());
    }

    #[test]
    fn remove_of_unknown_profile_fails_with_profile_not_found() {
        let store = AccountStore::new();
        assert_eq!(
            remove_profile(&store, &AccountId("missing".into())).unwrap_err(),
            StoreError::ProfileNotFound(AccountId("missing".into()))
        );
    }

    #[test]
    fn reorder_profiles_changes_only_the_requested_provider_order() {
        let store = AccountStore::new();
        let (store, _) =
            add_profile(&store, profile("claude:a", AccountProvider::Claude, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("codex:a", AccountProvider::Codex, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("claude:b", AccountProvider::Claude, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("codex:b", AccountProvider::Codex, None)).unwrap();
        let store = set_selection(&store, AccountProvider::Claude, "claude:b".into()).unwrap();
        let store = set_selection(&store, AccountProvider::Codex, "codex:a".into()).unwrap();

        let reordered = reorder_profiles(
            &store,
            AccountProvider::Codex,
            &[AccountId("codex:b".into()), AccountId("codex:a".into())],
        )
        .unwrap();

        let ordered_ids: Vec<&str> = reordered
            .profiles
            .iter()
            .map(|profile| profile.id.0.as_str())
            .collect();
        assert_eq!(ordered_ids, ["claude:a", "codex:b", "claude:b", "codex:a"]);
        assert_eq!(
            reordered.selection_for(AccountProvider::Claude),
            Some("claude:b")
        );
        assert_eq!(
            reordered.selection_for(AccountProvider::Codex),
            Some("codex:a")
        );
        assert_eq!(
            reordered
                .profile(&AccountId("codex:b".into()))
                .unwrap()
                .schedule_owner,
            "codex:b-schedule"
        );
        assert_eq!(
            store.profiles_for(AccountProvider::Codex)[0].id,
            AccountId("codex:a".into()),
            "the input remains immutable"
        );
    }

    #[test]
    fn reorder_profiles_rejects_incomplete_duplicate_and_foreign_orders() {
        let store = AccountStore::new();
        let (store, _) =
            add_profile(&store, profile("codex:a", AccountProvider::Codex, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("codex:b", AccountProvider::Codex, None)).unwrap();
        let (store, _) =
            add_profile(&store, profile("claude:a", AccountProvider::Claude, None)).unwrap();
        let original = store.clone();

        let invalid_orders = [
            vec![AccountId("codex:a".into())],
            vec![AccountId("codex:a".into()), AccountId("codex:a".into())],
            vec![AccountId("codex:a".into()), AccountId("claude:a".into())],
        ];
        for order in invalid_orders {
            assert_eq!(
                reorder_profiles(&store, AccountProvider::Codex, &order).unwrap_err(),
                StoreError::InvalidProfileOrder
            );
            assert_eq!(
                store, original,
                "rejected orders never mutate the source store"
            );
        }
    }

    // --- Provider separation ---------------------------------------

    #[test]
    fn selections_are_independent_per_provider() {
        let store = AccountStore::new();
        let store = set_selection(&store, AccountProvider::Claude, "claude:a".into()).unwrap();
        assert_eq!(
            store.selection_for(AccountProvider::Claude),
            Some("claude:a")
        );
        assert_eq!(store.selection_for(AccountProvider::Codex), None);
        let store = set_selection(
            &store,
            AccountProvider::Codex,
            COMBINED_SELECTION_TAG.into(),
        )
        .unwrap();
        assert_eq!(
            store.selection_for(AccountProvider::Claude),
            Some("claude:a")
        );
        assert_eq!(
            store.selection_for(AccountProvider::Codex),
            Some(COMBINED_SELECTION_TAG)
        );
    }

    // --- Idempotent migration --------------------------------------------

    #[test]
    fn migrate_once_is_idempotent_and_never_duplicates_or_retriggers() {
        let store = AccountStore::new();
        let (store, outcome) =
            migrate_once(&store, legacy(AccountProvider::Claude, "claude-sched")).unwrap();
        assert_eq!(
            outcome,
            MigrateOutcome::Migrated(AccountId("claude:migrated-default".into()))
        );
        assert_eq!(store.profiles.len(), 1);

        let (store2, outcome2) =
            migrate_once(&store, legacy(AccountProvider::Claude, "claude-sched")).unwrap();
        assert_eq!(outcome2, MigrateOutcome::AlreadyMigrated);
        assert_eq!(
            store2, store,
            "second migrate_once leaves the store byte-for-byte unchanged"
        );
        assert_eq!(store2.profiles.len(), 1);
    }

    #[test]
    fn migrate_once_keeps_providers_independent() {
        let store = AccountStore::new();
        let (store, _) =
            migrate_once(&store, legacy(AccountProvider::Claude, "claude-sched")).unwrap();
        assert!(!store.migrated_providers.contains(&AccountProvider::Codex));
        let (store, outcome) =
            migrate_once(&store, legacy(AccountProvider::Codex, "codex-sched")).unwrap();
        assert!(matches!(outcome, MigrateOutcome::Migrated(_)));
        assert_eq!(store.profiles.len(), 2);
        assert!(store.migrated_providers.contains(&AccountProvider::Claude));
        assert!(store.migrated_providers.contains(&AccountProvider::Codex));
    }

    #[test]
    fn migrate_once_preserves_the_exact_schedule_owner() {
        let store = AccountStore::new();
        let (store, _) = migrate_once(
            &store,
            legacy(AccountProvider::Codex, "pre-existing-owner-key"),
        )
        .unwrap();
        let migrated = store
            .profile(&AccountId("codex:migrated-default".into()))
            .unwrap();
        assert_eq!(migrated.schedule_owner, "pre-existing-owner-key");
        assert_eq!(
            migrated.last_refresh_unix, None,
            "migration never triggers a refresh"
        );
    }

    // --- Restart simulation (pure, in-memory) -----------------------

    #[test]
    fn a_sequence_of_operations_replayed_on_a_fresh_store_reaches_the_same_state() {
        // Simulates "restart": the store value itself is the only state;
        // replaying the same operations on a fresh `AccountStore::new()`
        // must reach byte-for-byte the same result, proving no hidden
        // mutable state leaks between operations.
        let build = || -> AccountStore {
            let store = AccountStore::new();
            let (store, _) =
                migrate_once(&store, legacy(AccountProvider::Claude, "claude-sched")).unwrap();
            let (store, _) = add_profile(
                &store,
                profile("claude:b", AccountProvider::Claude, Some("b@example.com")),
            )
            .unwrap();
            let store = set_selection(
                &store,
                AccountProvider::Claude,
                COMBINED_SELECTION_TAG.into(),
            )
            .unwrap();
            rename_profile(&store, &AccountId("claude:b".into()), "Personal".into()).unwrap()
        };
        assert_eq!(build(), build());
    }
}
