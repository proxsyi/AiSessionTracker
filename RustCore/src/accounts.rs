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
//! - Duplicate detection only trusts **authoritative** identity: a
//!   normalized email, or a normalized `workspace_id` the provider itself
//!   issued. A `workspace_display_name` alone — a human label like "Acme
//!   Co" that two unrelated workspaces could coincidentally share — never
//!   merges two accounts. [`AccountIdentity::shares_display_name_only`]
//!   and [`AccountRegistry::ambiguous_matches`] surface that overlap as an
//!   advisory the caller can show the user, instead of silently merging
//!   or silently ignoring it.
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
/// `provider_account_id` is the provider-issued account identity and takes
/// precedence when both profiles have one; it is compared exactly after
/// trimming whitespace. `workspace_id` is also authoritative and participates
/// in duplicate detection when no shared provider account id is available.
/// `email` remains a fallback identity when provider account IDs are missing.
/// `workspace_display_name` is a human label only — shown to the user, but
/// never trusted to merge two accounts, because two different workspaces
/// can share a display name.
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

    /// When both identities have provider account IDs, only that exact
    /// provider-issued identity determines a duplicate. Otherwise fall back
    /// to the existing normalized email/workspace rules. Display names are
    /// never consulted here.
    fn matches(&self, other: &Self) -> bool {
        if let (Some(a), Some(b)) = (
            self.normalized_provider_account_id(),
            other.normalized_provider_account_id(),
        ) {
            return a == b;
        }
        if let (Some(a), Some(b)) = (self.normalized_email(), other.normalized_email()) {
            return a == b;
        }
        match (
            self.normalized_workspace_id(),
            other.normalized_workspace_id(),
        ) {
            (Some(a), Some(b)) => a == b,
            _ => false,
        }
    }

    /// True when two identities are *not* an authoritative duplicate but
    /// do share a normalized display name — the "same display name,
    /// unproven whether it's the same workspace" case that must be shown
    /// to the user as ambiguous, never auto-merged and never silently
    /// dropped.
    pub fn shares_display_name_only(&self, other: &Self) -> bool {
        if self.matches(other) {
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
        if self
            .accounts
            .iter()
            .any(|existing| existing.id == profile.id)
        {
            return Err(AddAccountError::DuplicateId);
        }
        if let Some(existing) = self.accounts.iter().find(|existing| {
            existing.provider == profile.provider && existing.identity.matches(&profile.identity)
        }) {
            return Err(AddAccountError::DuplicateIdentity {
                existing: existing.id.clone(),
            });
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

    /// Advisory only: accounts on `provider` that share only a display
    /// name with `identity` (not an authoritative match). Never blocks
    /// [`Self::add`]; the caller decides how to surface the ambiguity.
    pub fn ambiguous_matches(
        &self,
        provider: AccountProvider,
        identity: &AccountIdentity,
    ) -> Vec<AccountId> {
        self.accounts
            .iter()
            .filter(|existing| {
                existing.provider == provider
                    && existing.identity.shares_display_name_only(identity)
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
    fn distinct_provider_identities_allow_same_email_on_one_provider() {
        let mut registry = AccountRegistry::new();
        let mut first = profile(
            "codex:local-one",
            AccountProvider::Codex,
            Some("same@example.com"),
        );
        first.identity.provider_account_id = Some("account-one".into());
        registry.add(first).unwrap();

        let mut second = profile(
            "codex:local-two",
            AccountProvider::Codex,
            Some("same@example.com"),
        );
        second.identity.provider_account_id = Some("account-two".into());

        registry.add(second).unwrap();

        assert_eq!(registry.all().len(), 2);
    }

    #[test]
    fn partially_bound_provider_identity_falls_back_to_normalized_email() {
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
        assert_eq!(
            registry.add(unbound),
            Err(AddAccountError::DuplicateIdentity {
                existing: AccountId("codex:bound".into())
            })
        );
    }

    #[test]
    fn partially_bound_provider_identity_falls_back_to_normalized_workspace() {
        let mut registry = AccountRegistry::new();
        let mut bound = profile("codex:bound", AccountProvider::Codex, None);
        bound.identity.provider_account_id = Some("provider-account-one".into());
        bound.identity.workspace_id = Some("workspace-1".into());
        registry.add(bound).unwrap();

        let mut unbound = profile("codex:unbound", AccountProvider::Codex, None);
        unbound.identity.workspace_id = Some(" WORKSPACE-1 ".into());
        assert_eq!(
            registry.add(unbound),
            Err(AddAccountError::DuplicateIdentity {
                existing: AccountId("codex:bound".into())
            })
        );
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
