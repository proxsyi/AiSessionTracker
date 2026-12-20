//! Multi-account identity for Claude and Codex.
//!
//! Pure policy over caller-supplied profiles. Boundaries:
//!
//! - This module holds no credentials, makes no requests, and reads no
//!   Keychain item. Callers own credential storage; a profile only carries
//!   non-secret provider identity (account id, email/workspace) for duplicate
//!   detection and account labeling.
//! - Each [`AccountProfile`] owns its own `schedule_owner` key. Migration
//!   and registration never invent, reassign, or trigger a schedule; they
//!   only carry the caller-supplied owner key forward unchanged.
//! - When both profiles have provider-issued account IDs, only equal IDs
//!   identify a duplicate; different IDs remain distinct even if email or
//!   workspace data overlaps. When neither has a provider ID, normalized
//!   email or provider-issued `workspace_id` can identify a duplicate. If
//!   exactly one profile has a provider ID and either fallback field
//!   overlaps, the match is ambiguous: add is blocked until the caller
//!   explicitly confirms that the profiles should remain separate.
//! - A `workspace_display_name` alone — a human label like "Acme Co" that
//!   two unrelated workspaces could coincidentally share — never merges or
//!   blocks two accounts. [`AccountRegistry::ambiguous_matches`] surfaces
//!   display-name overlaps as an advisory the caller can show the user.
//! - Nothing here is wired into a production sign-in, refresh, or ping
//!   path. It is fixture/preview policy for the multi-account addition.

/// Which provider an account belongs to. Scoped to the two providers that
/// support multiple independent logins in this addition.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash, Ord, PartialOrd)]
pub enum AccountProvider {
    Claude,
    Codex,
}

impl AccountProvider {
    /// Parse the lowercase wire key used by the fixture CLI/JSON boundary
    /// (`"claude"` / `"codex"`). Returns `None` for anything else rather
    /// than guessing a default provider.
    pub fn from_key(key: &str) -> Option<Self> {
        match key {
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            _ => None,
        }
    }

    pub fn as_key(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
        }
    }
}

/// Opaque, stable account identifier. Callers mint this; this module never
/// derives one from a live response.
#[derive(Clone, Debug, Eq, PartialEq, Hash, Ord, PartialOrd)]
pub struct AccountId(pub String);

/// Non-secret identity used only to label an account and detect duplicates.
/// Never a credential, token, or session cookie.
///
/// If both identities have provider-issued account IDs, they must match
/// exactly after trimming whitespace; a mismatch makes the accounts distinct
/// even when their email or workspace data matches. If neither has an ID,
/// normalized email or provider-issued `workspace_id` can identify a
/// duplicate. If exactly one has an ID and either fallback field matches,
/// the relationship is ambiguous and requires explicit review before add.
/// `workspace_display_name` is a human label only — shown to the user, but
/// never trusted to merge or block two accounts.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct AccountIdentity {
    pub provider_account_id: Option<String>,
    pub email: Option<String>,
    pub workspace_id: Option<String>,
    pub workspace_display_name: Option<String>,
}

impl AccountIdentity {
    fn normalize(value: &Option<String>) -> Option<String> {
        value
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_lowercase)
    }

    fn normalized_email(&self) -> Option<String> {
        Self::normalize(&self.email)
    }

    fn normalized_provider_account_id(&self) -> Option<String> {
        self.provider_account_id
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_string)
    }

    fn normalized_workspace_id(&self) -> Option<String> {
        Self::normalize(&self.workspace_id)
    }

    fn normalized_display_name(&self) -> Option<String> {
        Self::normalize(&self.workspace_display_name)
    }

    fn shares_fallback_identity(&self, other: &Self) -> bool {
        matches!(
            (self.normalized_email(), other.normalized_email()),
            (Some(a), Some(b)) if a == b
        ) || matches!(
            (
                self.normalized_workspace_id(),
                other.normalized_workspace_id()
            ),
            (Some(a), Some(b)) if a == b
        )
    }

    fn requires_identity_review(&self, other: &Self) -> bool {
        matches!(
            (
                self.normalized_provider_account_id(),
                other.normalized_provider_account_id()
            ),
            (Some(_), None) | (None, Some(_))
        ) && self.shares_fallback_identity(other)
    }

    /// Provider-issued IDs are authoritative when both sides have them. A
    /// partial ID binding never falls back to email/workspace for a merge;
    /// the overlapping fallback is handled as an explicit review instead.
    /// Email/workspace fallback applies only when neither side has an ID.
    fn matches(&self, other: &Self) -> bool {
        match (
            self.normalized_provider_account_id(),
            other.normalized_provider_account_id(),
        ) {
            (Some(a), Some(b)) => a == b,
            (Some(_), None) | (None, Some(_)) => false,
            (None, None) => self.shares_fallback_identity(other),
        }
    }

    /// True when two identities are *not* an authoritative duplicate but
    /// do share a normalized display name — the "same display name,
    /// unproven whether it's the same workspace" case that must be shown
    /// to the user as ambiguous, never auto-merged and never silently
    /// dropped.
    pub fn shares_display_name_only(&self, other: &Self) -> bool {
        if self.matches(other) || self.requires_identity_review(other) {
            return false;
        }
        matches!(
            (self.normalized_display_name(), other.normalized_display_name()),
            (Some(a), Some(b)) if a == b
        )
    }
}

/// Sign-in lifecycle for one account. `Stub` is a placeholder profile
/// created before any provider contact (for example while building fixture
/// coverage); it carries no session and is never eligible for a live
/// refresh or ping.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AuthState {
    Stub,
    SignedOut,
    SignedIn,
    Failed,
}

/// One independent provider account. `schedule_owner` must stay unique per
/// account and is the only thing a ping scheduler keys off; this module
/// never reads or writes a schedule itself.
#[derive(Clone, Debug, PartialEq)]
pub struct AccountProfile {
    pub id: AccountId,
    pub provider: AccountProvider,
    pub label: String,
    pub identity: AccountIdentity,
    pub auth_state: AuthState,
    pub schedule_owner: String,
    pub last_refresh_unix: Option<i64>,
    pub last_refresh_failed: bool,
}

impl AccountProfile {
    pub fn is_eligible_for_refresh(&self) -> bool {
        matches!(self.auth_state, AuthState::SignedIn)
    }
}

/// Why an account could not be added to a [`AccountRegistry`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum AddAccountError {
    /// Another account on the same provider already carries a matching
    /// authoritative identity (email or `workspace_id`). Returns the
    /// existing account's id so the caller can point the user at it
    /// instead of silently merging.
    DuplicateIdentity { existing: AccountId },
    /// A fallback email/workspace match exists while only one profile has a
    /// provider-issued account ID. The listed profiles must be explicitly
    /// reviewed as separate accounts before this profile can be added.
    AmbiguousIdentity { existing: Vec<AccountId> },
    /// A confirmation named profiles that no longer require identity review.
    InvalidAmbiguousReview,
    /// `id` collides with an account already registered (regardless of
    /// provider or identity). Ids must be unique across the registry.
    DuplicateId,
}

/// Holds every known account across both providers. Isolated per account:
/// adding, removing, or migrating one account never touches another's
/// credentials, history, schedule owner, or auth state.
#[derive(Debug, Default)]
pub struct AccountRegistry {
    accounts: Vec<AccountProfile>,
}

impl AccountRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, profile: AccountProfile) -> Result<(), AddAccountError> {
        self.add_after_identity_review(profile, &[])
    }

    /// Add a profile only after explicit review of every partial provider-ID
    /// overlap. If the identity set changed after the review prompt was
    /// shown, the caller must review the newly returned ids before retrying.
    pub fn add_after_identity_review(
        &mut self,
        profile: AccountProfile,
        reviewed_ambiguous_ids: &[AccountId],
    ) -> Result<(), AddAccountError> {
        if self
            .accounts
            .iter()
            .any(|existing| existing.id == profile.id)
        {
            return Err(AddAccountError::DuplicateId);
        }
        let mut ambiguous = Vec::new();
        for existing in self
            .accounts
            .iter()
            .filter(|existing| existing.provider == profile.provider)
        {
            if existing.identity.matches(&profile.identity) {
                return Err(AddAccountError::DuplicateIdentity {
                    existing: existing.id.clone(),
                });
            }
            if existing
                .identity
                .requires_identity_review(&profile.identity)
            {
                ambiguous.push(existing.id.clone());
            }
        }
        let unreviewed: Vec<AccountId> = ambiguous
            .iter()
            .filter(|id| !reviewed_ambiguous_ids.contains(id))
            .cloned()
            .collect();
        if !unreviewed.is_empty() {
            return Err(AddAccountError::AmbiguousIdentity {
                existing: ambiguous,
            });
        }
        if reviewed_ambiguous_ids
            .iter()
            .any(|id| !ambiguous.contains(id))
        {
            return Err(AddAccountError::InvalidAmbiguousReview);
        }
        self.accounts.push(profile);
        Ok(())
    }

    pub fn remove(&mut self, id: &AccountId) -> Option<AccountProfile> {
        let index = self.accounts.iter().position(|account| &account.id == id)?;
        Some(self.accounts.remove(index))
    }

    pub fn find(&self, id: &AccountId) -> Option<&AccountProfile> {
        self.accounts.iter().find(|account| &account.id == id)
    }

    pub fn accounts_for(&self, provider: AccountProvider) -> Vec<&AccountProfile> {
        self.accounts
            .iter()
            .filter(|account| account.provider == provider)
            .collect()
    }

    pub fn all(&self) -> &[AccountProfile] {
        &self.accounts
    }

    /// Accounts on `provider` that either share only a workspace display
    /// name (advisory) or overlap on email/workspace while only one side has
    /// a provider ID (add-blocking until explicit review).
    pub fn ambiguous_matches(
        &self,
        provider: AccountProvider,
        identity: &AccountIdentity,
    ) -> Vec<AccountId> {
        self.accounts
            .iter()
            .filter(|existing| {
                existing.provider == provider
                    && (existing.identity.requires_identity_review(identity)
                        || existing.identity.shares_display_name_only(identity))
            })
            .map(|existing| existing.id.clone())
            .collect()
    }

    /// Record a refresh result for one account without touching any other
    /// account's state.
    pub fn record_refresh(&mut self, id: &AccountId, observed_at_unix: i64, failed: bool) -> bool {
        let Some(account) = self.accounts.iter_mut().find(|account| &account.id == id) else {
            return false;
        };
        account.last_refresh_failed = failed;
        if !failed {
            account.last_refresh_unix = Some(observed_at_unix);
        }
        true
    }
}

/// Legacy single-account settings this addition migrates from. One per
/// provider; a provider the user never signed into has no legacy entry.
/// The legacy single-account model never tracked an authoritative
/// workspace id, only a display name, so migration never fabricates one.
#[derive(Clone, Debug, PartialEq)]
pub struct LegacySingleAccountSettings {
    pub provider: AccountProvider,
    pub email: Option<String>,
    pub workspace_display_name: Option<String>,
    /// The existing schedule owner key already driving that provider's
    /// scheduled pings. Carried forward verbatim.
    pub schedule_owner: String,
    pub signed_in: bool,
}

/// Migrate one legacy single-account provider setting into the first
/// account profile for that provider.
///
/// This never triggers a refresh or a ping, never changes
/// `schedule_owner`, and never invents an identity the legacy settings did
/// not have. The migrated account's id is deterministic
/// (`"<provider>:migrated-default"`) so running migration twice on the same
/// input is idempotent at the call site (the second `add` call fails with
/// [`AddAccountError::DuplicateId`] rather than creating a second profile;
/// [`crate::store::migrate_once`] makes this explicit and persisted).
pub fn migrate_legacy_single_account(legacy: LegacySingleAccountSettings) -> AccountProfile {
    let provider_key = match legacy.provider {
        AccountProvider::Claude => "claude",
        AccountProvider::Codex => "codex",
    };
    AccountProfile {
        id: AccountId(format!("{provider_key}:migrated-default")),
        provider: legacy.provider,
        label: "Default".to_string(),
        identity: AccountIdentity {
            provider_account_id: None,
            email: legacy.email,
            workspace_id: None,
            workspace_display_name: legacy.workspace_display_name,
        },
        auth_state: if legacy.signed_in {
            AuthState::SignedIn
        } else {
            AuthState::SignedOut
        },
        schedule_owner: legacy.schedule_owner,
        last_refresh_unix: None,
        last_refresh_failed: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn profile(id: &str, provider: AccountProvider, email: Option<&str>) -> AccountProfile {
        AccountProfile {
            id: AccountId(id.to_string()),
            provider,
            label: id.to_string(),
            identity: AccountIdentity {
                provider_account_id: None,
                email: email.map(str::to_string),
                workspace_id: None,
                workspace_display_name: None,
            },
            auth_state: AuthState::SignedIn,
            schedule_owner: format!("{id}-schedule"),
            last_refresh_unix: None,
            last_refresh_failed: false,
        }
    }

    // --- Sign-in separation / stubs -----------------------------------

    #[test]
    fn stub_accounts_stay_isolated_and_ineligible_for_refresh() {
        let mut registry = AccountRegistry::new();
        let mut stub_a = profile("claude:a", AccountProvider::Claude, Some("a@example.com"));
        stub_a.auth_state = AuthState::Stub;
        let mut stub_b = profile("claude:b", AccountProvider::Claude, Some("b@example.com"));
        stub_b.auth_state = AuthState::Stub;

        registry.add(stub_a).unwrap();
        registry.add(stub_b).unwrap();

        for account in registry.accounts_for(AccountProvider::Claude) {
            assert!(!account.is_eligible_for_refresh());
        }
        registry.record_refresh(&AccountId("claude:a".into()), 100, false);
        let a = registry.find(&AccountId("claude:a".into())).unwrap();
        let b = registry.find(&AccountId("claude:b".into())).unwrap();
        assert_eq!(a.last_refresh_unix, Some(100));
        assert_eq!(b.last_refresh_unix, None);
    }

    #[test]
    fn different_providers_keep_separate_credential_identity_even_with_same_email() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "claude:shared",
                AccountProvider::Claude,
                Some("shared@example.com"),
            ))
            .unwrap();
        registry
            .add(profile(
                "codex:shared",
                AccountProvider::Codex,
                Some("shared@example.com"),
            ))
            .unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    // --- Duplicate identities -------------------------------------------

    #[test]
    fn duplicate_email_on_same_provider_is_rejected() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "claude:first",
                AccountProvider::Claude,
                Some("Same@Example.com "),
            ))
            .unwrap();
        let err = registry
            .add(profile(
                "claude:second",
                AccountProvider::Claude,
                Some(" same@example.com"),
            ))
            .unwrap_err();
        assert_eq!(
            err,
            AddAccountError::DuplicateIdentity {
                existing: AccountId("claude:first".into())
            }
        );
        assert_eq!(registry.all().len(), 1);
    }

    #[test]
    fn duplicate_provider_identity_is_rejected_without_changing_local_profile_ids() {
        let mut registry = AccountRegistry::new();
        let mut first = profile("claude:local-one", AccountProvider::Claude, None);
        first.identity.provider_account_id = Some("provider-account-7".into());
        registry.add(first).unwrap();

        let mut second = profile("claude:local-two", AccountProvider::Claude, None);
        second.identity.provider_account_id = Some(" provider-account-7 ".into());
        let error = registry.add(second).unwrap_err();

        assert_eq!(
            error,
            AddAccountError::DuplicateIdentity {
                existing: AccountId("claude:local-one".into())
            }
        );
        assert_eq!(registry.all()[0].id, AccountId("claude:local-one".into()));
    }

    #[test]
    fn distinct_provider_identities_allow_overlapping_fallback_identity_on_one_provider() {
        let mut registry = AccountRegistry::new();
        let mut first = profile(
            "codex:local-one",
            AccountProvider::Codex,
            Some("same@example.com"),
        );
        first.identity.provider_account_id = Some("account-one".into());
        first.identity.workspace_id = Some("shared-workspace".into());
        registry.add(first).unwrap();

        let mut second = profile(
            "codex:local-two",
            AccountProvider::Codex,
            Some("same@example.com"),
        );
        second.identity.provider_account_id = Some("account-two".into());
        second.identity.workspace_id = Some(" SHARED-WORKSPACE ".into());

        registry.add(second).unwrap();

        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn partially_bound_provider_identity_requires_review_for_normalized_email() {
        let mut registry = AccountRegistry::new();
        let mut bound = profile(
            "codex:bound",
            AccountProvider::Codex,
            Some("shared@example.com"),
        );
        bound.identity.provider_account_id = Some("provider-account-one".into());
        registry.add(bound).unwrap();

        let unbound = profile(
            "codex:unbound",
            AccountProvider::Codex,
            Some(" Shared@Example.com "),
        );
        let existing = AccountId("codex:bound".into());
        assert_eq!(
            registry.add(unbound.clone()),
            Err(AddAccountError::AmbiguousIdentity {
                existing: vec![existing.clone()]
            })
        );
        assert_eq!(registry.all().len(), 1);
        registry
            .add_after_identity_review(unbound, &[existing])
            .unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn partially_bound_provider_identity_requires_review_when_bound_profile_is_added_second() {
        let mut registry = AccountRegistry::new();
        let unbound = profile(
            "codex:unbound",
            AccountProvider::Codex,
            Some("shared@example.com"),
        );
        registry.add(unbound).unwrap();

        let mut bound = profile(
            "codex:bound",
            AccountProvider::Codex,
            Some(" SHARED@example.com "),
        );
        bound.identity.provider_account_id = Some("provider-account-one".into());
        let existing = AccountId("codex:unbound".into());

        assert_eq!(
            registry.add(bound.clone()),
            Err(AddAccountError::AmbiguousIdentity {
                existing: vec![existing.clone()]
            })
        );
        assert_eq!(registry.all().len(), 1);
        registry
            .add_after_identity_review(bound, &[existing])
            .unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn partially_bound_provider_identity_requires_review_for_normalized_workspace() {
        let mut registry = AccountRegistry::new();
        let mut bound = profile("codex:bound", AccountProvider::Codex, None);
        bound.identity.provider_account_id = Some("provider-account-one".into());
        bound.identity.workspace_id = Some("workspace-1".into());
        registry.add(bound).unwrap();

        let mut unbound = profile("codex:unbound", AccountProvider::Codex, None);
        unbound.identity.workspace_id = Some(" WORKSPACE-1 ".into());
        let existing = AccountId("codex:bound".into());
        assert_eq!(
            registry.add(unbound.clone()),
            Err(AddAccountError::AmbiguousIdentity {
                existing: vec![existing.clone()]
            })
        );
        assert_eq!(registry.all().len(), 1);
        registry
            .add_after_identity_review(unbound, &[existing])
            .unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn partially_bound_email_identity_is_reported_as_ambiguous() {
        let mut registry = AccountRegistry::new();
        let mut bound = profile(
            "codex:bound",
            AccountProvider::Codex,
            Some("shared@example.com"),
        );
        bound.identity.provider_account_id = Some("provider-account-one".into());
        registry.add(bound).unwrap();

        let candidate = AccountIdentity {
            email: Some("SHARED@example.com".into()),
            ..Default::default()
        };
        assert_eq!(
            registry.ambiguous_matches(AccountProvider::Codex, &candidate),
            vec![AccountId("codex:bound".into())]
        );
    }

    #[test]
    fn partially_bound_workspace_identity_is_reported_as_ambiguous() {
        let mut registry = AccountRegistry::new();
        let mut bound = profile("codex:bound", AccountProvider::Codex, None);
        bound.identity.provider_account_id = Some("provider-account-one".into());
        bound.identity.workspace_id = Some("workspace-1".into());
        registry.add(bound).unwrap();

        let candidate = AccountIdentity {
            workspace_id: Some(" WORKSPACE-1 ".into()),
            ..Default::default()
        };
        assert_eq!(
            registry.ambiguous_matches(AccountProvider::Codex, &candidate),
            vec![AccountId("codex:bound".into())]
        );
    }

    #[test]
    fn partially_bound_identity_blocks_add_until_every_match_is_reviewed() {
        let mut registry = AccountRegistry::new();
        for (id, provider_id) in [
            ("codex:bound-one", "provider-account-one"),
            ("codex:bound-two", "provider-account-two"),
        ] {
            let mut bound = profile(id, AccountProvider::Codex, Some("shared@example.com"));
            bound.identity.provider_account_id = Some(provider_id.into());
            registry.add(bound).unwrap();
        }
        let candidate = profile(
            "codex:unbound",
            AccountProvider::Codex,
            Some("SHARED@example.com"),
        );
        let first = AccountId("codex:bound-one".into());
        let second = AccountId("codex:bound-two".into());

        assert_eq!(
            registry.add(candidate.clone()),
            Err(AddAccountError::AmbiguousIdentity {
                existing: vec![first.clone(), second.clone()]
            })
        );
        assert_eq!(
            registry.all().len(),
            2,
            "unreviewed accounts must not be added"
        );
        assert_eq!(
            registry.add_after_identity_review(candidate.clone(), std::slice::from_ref(&first)),
            Err(AddAccountError::AmbiguousIdentity {
                existing: vec![first.clone(), second.clone()]
            })
        );
        assert_eq!(
            registry.add_after_identity_review(
                candidate.clone(),
                &[
                    first.clone(),
                    second.clone(),
                    AccountId("codex:stale".into())
                ]
            ),
            Err(AddAccountError::InvalidAmbiguousReview)
        );
        assert_eq!(
            registry.all().len(),
            2,
            "partial review must not add the profile"
        );
        registry
            .add_after_identity_review(candidate, &[first, second])
            .unwrap();
        assert_eq!(registry.all().len(), 3);
    }

    #[test]
    fn duplicate_id_is_rejected_even_with_different_identity() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "claude:a",
                AccountProvider::Claude,
                Some("a@example.com"),
            ))
            .unwrap();
        let err = registry
            .add(profile(
                "claude:a",
                AccountProvider::Claude,
                Some("different@example.com"),
            ))
            .unwrap_err();
        assert_eq!(err, AddAccountError::DuplicateId);
    }

    #[test]
    fn accounts_with_no_identity_fields_never_collide() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile("claude:a", AccountProvider::Claude, None))
            .unwrap();
        registry
            .add(profile("claude:b", AccountProvider::Claude, None))
            .unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    // --- Workspace display name must never merge members ----------------

    #[test]
    fn shared_workspace_display_name_alone_never_blocks_add_or_merges() {
        let mut registry = AccountRegistry::new();
        let mut a = profile("claude:a", AccountProvider::Claude, None);
        a.identity.workspace_display_name = Some("Acme Co".into());
        let mut b = profile("claude:b", AccountProvider::Claude, None);
        b.identity.workspace_display_name = Some("ACME CO ".into());
        registry.add(a).unwrap();
        registry.add(b).unwrap();
        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn shared_authoritative_workspace_id_is_rejected_as_duplicate() {
        let mut registry = AccountRegistry::new();
        let mut a = profile("claude:a", AccountProvider::Claude, None);
        a.identity.workspace_id = Some("ws_123".into());
        a.identity.workspace_display_name = Some("Acme Co".into());
        let mut b = profile("claude:b", AccountProvider::Claude, None);
        b.identity.workspace_id = Some(" WS_123 ".into());
        b.identity.workspace_display_name = Some("Totally Different Label".into());
        registry.add(a).unwrap();
        let err = registry.add(b).unwrap_err();
        assert_eq!(
            err,
            AddAccountError::DuplicateIdentity {
                existing: AccountId("claude:a".into())
            }
        );
    }

    #[test]
    fn ambiguous_matches_surfaces_display_name_overlap_without_blocking() {
        let mut registry = AccountRegistry::new();
        let mut a = profile("claude:a", AccountProvider::Claude, None);
        a.identity.workspace_display_name = Some("Acme Co".into());
        registry.add(a).unwrap();

        let candidate = AccountIdentity {
            workspace_display_name: Some("acme co".into()),
            ..Default::default()
        };
        let ambiguous = registry.ambiguous_matches(AccountProvider::Claude, &candidate);
        assert_eq!(ambiguous, vec![AccountId("claude:a".into())]);

        let distinct = AccountIdentity {
            workspace_display_name: Some("Totally Different".into()),
            ..Default::default()
        };
        assert!(
            registry
                .ambiguous_matches(AccountProvider::Claude, &distinct)
                .is_empty()
        );

        let authoritative = AccountIdentity {
            email: Some("not-set-above@example.com".into()),
            ..Default::default()
        };
        assert!(
            registry
                .ambiguous_matches(AccountProvider::Claude, &authoritative)
                .is_empty()
        );
    }

    #[test]
    fn display_name_overlap_is_not_reported_when_already_an_authoritative_duplicate() {
        let a = AccountIdentity {
            email: Some("same@example.com".into()),
            workspace_display_name: Some("Acme Co".into()),
            ..Default::default()
        };
        let b = AccountIdentity {
            email: Some("same@example.com".into()),
            workspace_display_name: Some("Acme Co".into()),
            ..Default::default()
        };
        assert!(!a.shares_display_name_only(&b));
    }

    // --- Migration --------------------------------------------------------

    #[test]
    fn migration_preserves_schedule_owner_and_triggers_nothing() {
        let legacy = LegacySingleAccountSettings {
            provider: AccountProvider::Codex,
            email: Some("owner@example.com".into()),
            workspace_display_name: Some("Acme Workspace".into()),
            schedule_owner: "codex-existing-schedule-owner".into(),
            signed_in: true,
        };
        let migrated = migrate_legacy_single_account(legacy);
        assert_eq!(migrated.schedule_owner, "codex-existing-schedule-owner");
        assert_eq!(migrated.auth_state, AuthState::SignedIn);
        assert_eq!(migrated.last_refresh_unix, None);
        assert!(!migrated.last_refresh_failed);
        assert_eq!(migrated.id, AccountId("codex:migrated-default".into()));
        assert_eq!(migrated.identity.workspace_id, None);
    }

    #[test]
    fn migration_of_signed_out_legacy_settings_keeps_signed_out_state() {
        let legacy = LegacySingleAccountSettings {
            provider: AccountProvider::Claude,
            email: None,
            workspace_display_name: None,
            schedule_owner: "claude-existing-schedule-owner".into(),
            signed_in: false,
        };
        let migrated = migrate_legacy_single_account(legacy);
        assert_eq!(migrated.auth_state, AuthState::SignedOut);
        assert_eq!(migrated.schedule_owner, "claude-existing-schedule-owner");
    }

    #[test]
    fn migrating_twice_and_adding_both_is_rejected_as_duplicate_id_not_duplicated_silently() {
        let legacy = LegacySingleAccountSettings {
            provider: AccountProvider::Claude,
            email: Some("solo@example.com".into()),
            workspace_display_name: None,
            schedule_owner: "claude-schedule".into(),
            signed_in: true,
        };
        let mut registry = AccountRegistry::new();
        registry
            .add(migrate_legacy_single_account(legacy.clone()))
            .unwrap();
        let err = registry
            .add(migrate_legacy_single_account(legacy))
            .unwrap_err();
        assert_eq!(err, AddAccountError::DuplicateId);
        assert_eq!(registry.all().len(), 1);
    }

    // --- Failed refresh isolation ------------------------------------

    #[test]
    fn failed_refresh_on_one_account_does_not_mark_others_failed() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "codex:a",
                AccountProvider::Codex,
                Some("a@example.com"),
            ))
            .unwrap();
        registry
            .add(profile(
                "codex:b",
                AccountProvider::Codex,
                Some("b@example.com"),
            ))
            .unwrap();
        registry.record_refresh(&AccountId("codex:a".into()), 500, true);
        let a = registry.find(&AccountId("codex:a".into())).unwrap();
        let b = registry.find(&AccountId("codex:b".into())).unwrap();
        assert!(a.last_refresh_failed);
        assert_eq!(
            a.last_refresh_unix, None,
            "a failed refresh never backdates a success timestamp"
        );
        assert!(!b.last_refresh_failed);
    }

    #[test]
    fn record_refresh_on_unknown_id_is_a_no_op_reported_as_false() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "codex:a",
                AccountProvider::Codex,
                Some("a@example.com"),
            ))
            .unwrap();
        assert!(!registry.record_refresh(&AccountId("codex:missing".into()), 1, false));
    }

    // --- Removal isolation ----------------------------------------------

    #[test]
    fn removing_one_account_leaves_the_other_providers_accounts_untouched() {
        let mut registry = AccountRegistry::new();
        registry
            .add(profile(
                "claude:a",
                AccountProvider::Claude,
                Some("a@example.com"),
            ))
            .unwrap();
        registry
            .add(profile(
                "codex:a",
                AccountProvider::Codex,
                Some("a@example.com"),
            ))
            .unwrap();
        registry.remove(&AccountId("claude:a".into()));
        assert!(registry.find(&AccountId("claude:a".into())).is_none());
        assert!(registry.find(&AccountId("codex:a".into())).is_some());
    }
}
