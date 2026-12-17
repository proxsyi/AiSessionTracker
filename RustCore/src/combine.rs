//! Combined usage policy for the per-provider "specific account or
//! Combined" menu selection.
//!
//! Pure policy over caller-supplied readings. Boundaries:
//!
//! - This module never fetches a quota, never retries, and never picks
//!   which account's provider connection to use for anything other than
//!   display. There is no routing or rotation here: combining readings for
//!   display never changes which account would send a ping.
//! - Only fresh, non-failed readings that share the same comparable scope
//!   are combined. A stale, unknown, failed, or differently scoped reading
//!   is excluded and reported as excluded — never silently folded in and
//!   never silently dropped without a reason.
//! - No eligible reading means [`CombinedValue::Unavailable`], never a
//!   displayed `0`. Partial coverage (some but not all of a provider's
//!   accounts contributed) is reported, not hidden.
//! - When every eligible reading carries a real `total_capacity`, the
//!   combination is capacity-weighted. Otherwise it is a plain average,
//!   and the result says so explicitly (`CombineMethod::Average`) so the
//!   caller can label it "Average across eligible accounts" rather than
//!   implying a weighted true total.
//! - Each account's own reset time is carried through independently in
//!   [`CombinedWindowResult::account_reset_times`]; this module never
//!   merges or picks a single reset time for a Combined view.

use crate::accounts::{AccountId, AccountProvider};

/// Which quota window is being combined. Five-hour and weekly are always
/// computed and displayed separately; this module never merges them.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum QuotaWindow {
    FiveHour,
    Weekly,
}

/// Freshness of one account's reading for one window.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReadingFreshness {
    Fresh,
    Stale,
    Unknown,
}

/// One account's reported reading for one provider/window. `scope` is a
/// caller-defined identity for what is actually being measured (for
/// example `"claude:five_hour:v1"`); two readings only combine when their
/// scopes are equal, so a future provider change to what a window measures
/// can never get silently blended with the old meaning.
#[derive(Clone, Debug, PartialEq)]
pub struct AccountWindowReading {
    pub account: AccountId,
    pub window: QuotaWindow,
    pub scope: String,
    pub used_percent: Option<f64>,
    /// Real known capacity in the provider's own units, when available.
    /// `None` means no real total is known, not that the account has no
    /// quota.
    pub total_capacity: Option<f64>,
    pub resets_at_unix: Option<i64>,
    pub freshness: ReadingFreshness,
    pub refresh_failed: bool,
}

impl AccountWindowReading {
    fn is_eligible(&self) -> bool {
        self.freshness == ReadingFreshness::Fresh
            && !self.refresh_failed
            && self
                .used_percent
                .is_some_and(|value| value.is_finite() && (0.0..=100.0).contains(&value))
    }
}

/// The user's per-provider menu-bar choice. Selection is independent per
/// provider; picking Combined for Claude never affects Codex's selection.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum MenuSelection {
    Specific(AccountId),
    Combined,
}

/// Why one account's reading did not contribute to a Combined value.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ExclusionReason {
    Stale,
    Unknown,
    RefreshFailed,
    /// The reading's `scope` differs from the scope the Combined value is
    /// reporting for (the first eligible reading's scope, in account
    /// order). Comparing genuinely different quota meanings is refused
    /// rather than guessed at.
    DifferentScope,
    /// Two readings named the same account for the same window; only the
    /// first is kept.
    DuplicateAccount,
    /// `used_percent` was missing or out of the valid `0..=100` range.
    InvalidValue,
}

/// How a `Full`/`Partial` combined percent was derived.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CombineMethod {
    /// Every eligible reading carried a real `total_capacity`; the result
    /// is capacity-weighted, not a plain average of percents.
    Weighted,
    /// At least one eligible reading had no known real capacity; the
    /// result is a plain average across eligible accounts and must be
    /// labeled as such, never presented as a weighted true total.
    Average,
}

/// The computed Combined (or Specific) value for one provider/window.
#[derive(Clone, Debug, PartialEq)]
pub enum CombinedValue {
    /// No eligible reading. Never substitute `0`.
    Unavailable,
    /// Not every known account for this provider/window contributed.
    Partial {
        used_percent: f64,
        method: CombineMethod,
        covered: usize,
        total: usize,
    },
    /// Every known account for this provider/window contributed.
    Full {
        used_percent: f64,
        method: CombineMethod,
        covered: usize,
    },
}

/// Full result of resolving one provider/window under one menu selection.
#[derive(Clone, Debug, PartialEq)]
pub struct CombinedWindowResult {
    pub window: QuotaWindow,
    pub value: CombinedValue,
    /// Every known account's own reset time for this window, kept
    /// independent. Never collapsed into one merged reset time.
    pub account_reset_times: Vec<(AccountId, Option<i64>)>,
    pub excluded: Vec<(AccountId, ExclusionReason)>,
}

/// Resolve one provider/window for the given selection.
///
/// `readings` should already be filtered or not — this function ignores
/// any reading whose `window` does not match `window`, so callers may pass
/// a mixed list for convenience.
pub fn combine_window(
    provider: AccountProvider,
    window: QuotaWindow,
    selection: &MenuSelection,
    known_accounts: &[AccountId],
    readings: &[AccountWindowReading],
) -> CombinedWindowResult {
    let _ = provider; // reserved for future provider-specific scope defaults
    let relevant: Vec<&AccountWindowReading> = readings
        .iter()
        .filter(|reading| reading.window == window)
        .collect();

    let account_reset_times = known_accounts
        .iter()
        .map(|id| {
            let resets_at = relevant
                .iter()
                .find(|reading| &reading.account == id)
                .and_then(|reading| reading.resets_at_unix);
            (id.clone(), resets_at)
        })
        .collect();

    match selection {
        MenuSelection::Specific(id) => {
            let mut excluded = Vec::new();
            let reading = relevant.iter().find(|reading| &reading.account == id);
            let value = match reading {
                None => CombinedValue::Unavailable,
                Some(reading) if reading.refresh_failed => {
                    excluded.push((id.clone(), ExclusionReason::RefreshFailed));
                    CombinedValue::Unavailable
                }
                Some(reading) if reading.freshness == ReadingFreshness::Stale => {
                    excluded.push((id.clone(), ExclusionReason::Stale));
                    CombinedValue::Unavailable
                }
                Some(reading) if reading.freshness == ReadingFreshness::Unknown => {
                    excluded.push((id.clone(), ExclusionReason::Unknown));
                    CombinedValue::Unavailable
                }
                Some(reading) if !reading.is_eligible() => {
                    excluded.push((id.clone(), ExclusionReason::InvalidValue));
                    CombinedValue::Unavailable
                }
                Some(reading) => CombinedValue::Full {
                    used_percent: reading.used_percent.expect("checked by is_eligible"),
                    method: CombineMethod::Weighted,
                    covered: 1,
                },
            };
            CombinedWindowResult {
                window,
                value,
                account_reset_times,
                excluded,
            }
        }
        MenuSelection::Combined => {
            combine_many(window, known_accounts, &relevant, account_reset_times)
        }
    }
}

fn combine_many(
    window: QuotaWindow,
    known_accounts: &[AccountId],
    relevant: &[&AccountWindowReading],
    account_reset_times: Vec<(AccountId, Option<i64>)>,
) -> CombinedWindowResult {
    let mut excluded = Vec::new();
    let mut seen_accounts: Vec<&AccountId> = Vec::new();
    let mut canonical_scope: Option<&str> = None;
    let mut eligible: Vec<&AccountWindowReading> = Vec::new();

    for reading in relevant {
        if seen_accounts.contains(&&reading.account) {
            excluded.push((reading.account.clone(), ExclusionReason::DuplicateAccount));
            continue;
        }
        seen_accounts.push(&reading.account);

        if reading.refresh_failed {
            excluded.push((reading.account.clone(), ExclusionReason::RefreshFailed));
            continue;
        }
        if reading.freshness == ReadingFreshness::Stale {
            excluded.push((reading.account.clone(), ExclusionReason::Stale));
            continue;
        }
        if reading.freshness == ReadingFreshness::Unknown {
            excluded.push((reading.account.clone(), ExclusionReason::Unknown));
            continue;
        }
        if !reading.is_eligible() {
            excluded.push((reading.account.clone(), ExclusionReason::InvalidValue));
            continue;
        }
        match canonical_scope {
            None => canonical_scope = Some(reading.scope.as_str()),
            Some(scope) if scope != reading.scope => {
                excluded.push((reading.account.clone(), ExclusionReason::DifferentScope));
                continue;
            }
            Some(_) => {}
        }
        eligible.push(reading);
    }

    let total = known_accounts.len().max(seen_accounts.len());
    let covered = eligible.len();

    let value = if eligible.is_empty() {
        CombinedValue::Unavailable
    } else {
        let all_have_capacity = eligible.iter().all(|reading| {
            reading
                .total_capacity
                .is_some_and(|cap| cap.is_finite() && cap > 0.0)
        });
        let (used_percent, method) = if all_have_capacity {
            let total_capacity: f64 = eligible
                .iter()
                .map(|reading| reading.total_capacity.expect("checked above"))
                .sum();
            let weighted_used: f64 = eligible
                .iter()
                .map(|reading| {
                    let cap = reading.total_capacity.expect("checked above");
                    reading.used_percent.expect("checked by is_eligible") * cap
                })
                .sum();
            (weighted_used / total_capacity, CombineMethod::Weighted)
        } else {
            let sum: f64 = eligible
                .iter()
                .map(|reading| reading.used_percent.expect("checked by is_eligible"))
                .sum();
            (sum / eligible.len() as f64, CombineMethod::Average)
        };
        if covered < total {
            CombinedValue::Partial {
                used_percent,
                method,
                covered,
                total,
            }
        } else {
            CombinedValue::Full {
                used_percent,
                method,
                covered,
            }
        }
    };

    CombinedWindowResult {
        window,
        value,
        account_reset_times,
        excluded,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reading(account: &str, used_percent: f64, capacity: Option<f64>) -> AccountWindowReading {
        AccountWindowReading {
            account: AccountId(account.to_string()),
            window: QuotaWindow::FiveHour,
            scope: "claude:five_hour:v1".to_string(),
            used_percent: Some(used_percent),
            total_capacity: capacity,
            resets_at_unix: Some(1_000),
            freshness: ReadingFreshness::Fresh,
            refresh_failed: false,
        }
    }

    fn ids(names: &[&str]) -> Vec<AccountId> {
        names.iter().map(|n| AccountId(n.to_string())).collect()
    }

    // --- Specific selection -----------------------------------------

    #[test]
    fn specific_selection_never_combines_other_accounts() {
        let readings = vec![reading("a", 10.0, None), reading("b", 90.0, None)];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Specific(AccountId("a".into())),
            &ids(&["a", "b"]),
            &readings,
        );
        assert_eq!(
            result.value,
            CombinedValue::Full {
                used_percent: 10.0,
                method: CombineMethod::Weighted,
                covered: 1
            }
        );
    }

    #[test]
    fn specific_selection_missing_reading_is_unavailable_not_zero() {
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Specific(AccountId("missing".into())),
            &ids(&["missing"]),
            &[],
        );
        assert_eq!(result.value, CombinedValue::Unavailable);
    }

    // --- Combined: weighting and averaging -------------------------------

    #[test]
    fn combined_weights_by_real_capacity_when_known() {
        // a: 10% used of 100 capacity -> 10 used units
        // b: 50% used of 300 capacity -> 150 used units
        // weighted = (10 + 150) / 400 = 40%
        let readings = vec![
            reading("a", 10.0, Some(100.0)),
            reading("b", 50.0, Some(300.0)),
        ];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a", "b"]),
            &readings,
        );
        match result.value {
            CombinedValue::Full {
                used_percent,
                method,
                covered,
            } => {
                assert!((used_percent - 40.0).abs() < 1e-9);
                assert_eq!(method, CombineMethod::Weighted);
                assert_eq!(covered, 2);
            }
            other => panic!("expected Full/Weighted, got {other:?}"),
        }
    }

    #[test]
    fn combined_labels_plain_average_when_any_capacity_unknown() {
        let readings = vec![reading("a", 10.0, Some(100.0)), reading("b", 50.0, None)];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a", "b"]),
            &readings,
        );
        match result.value {
            CombinedValue::Full {
                used_percent,
                method,
                ..
            } => {
                assert!((used_percent - 30.0).abs() < 1e-9);
                assert_eq!(method, CombineMethod::Average);
            }
            other => panic!("expected Full/Average, got {other:?}"),
        }
    }

    // --- Partial coverage / unknown / stale / mixed ----------------------

    #[test]
    fn stale_and_unknown_readings_are_excluded_with_partial_coverage_not_zero() {
        let mut stale = reading("b", 50.0, None);
        stale.freshness = ReadingFreshness::Stale;
        let mut unknown = reading("c", 50.0, None);
        unknown.freshness = ReadingFreshness::Unknown;
        let readings = vec![reading("a", 20.0, None), stale, unknown];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a", "b", "c"]),
            &readings,
        );
        match &result.value {
            CombinedValue::Partial {
                used_percent,
                covered,
                total,
                ..
            } => {
                assert!((*used_percent - 20.0).abs() < 1e-9);
                assert_eq!(*covered, 1);
                assert_eq!(*total, 3);
            }
            other => panic!("expected Partial, got {other:?}"),
        }
        assert!(
            result
                .excluded
                .contains(&(AccountId("b".into()), ExclusionReason::Stale))
        );
        assert!(
            result
                .excluded
                .contains(&(AccountId("c".into()), ExclusionReason::Unknown))
        );
    }

    #[test]
    fn no_eligible_reading_is_unavailable_never_zero() {
        let mut stale = reading("a", 0.0, None);
        stale.freshness = ReadingFreshness::Stale;
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a"]),
            &[stale],
        );
        assert_eq!(result.value, CombinedValue::Unavailable);
    }

    // --- Failed account refresh -----------------------------------------

    #[test]
    fn failed_refresh_excludes_that_account_but_combines_the_rest() {
        let mut ok = reading("a", 30.0, None);
        ok.window = QuotaWindow::Weekly;
        let mut failed = reading("b", 99.0, None);
        failed.window = QuotaWindow::Weekly;
        failed.refresh_failed = true;
        let readings = vec![ok, failed];
        let result = combine_window(
            AccountProvider::Codex,
            QuotaWindow::Weekly,
            &MenuSelection::Combined,
            &ids(&["a", "b"]),
            &readings,
        );
        match &result.value {
            CombinedValue::Partial {
                used_percent,
                covered,
                total,
                ..
            } => {
                assert!((*used_percent - 30.0).abs() < 1e-9);
                assert_eq!(*covered, 1);
                assert_eq!(*total, 2);
            }
            other => panic!("expected Partial, got {other:?}"),
        }
        assert!(
            result
                .excluded
                .contains(&(AccountId("b".into()), ExclusionReason::RefreshFailed))
        );
    }

    // --- Comparable scope only --------------------------------------

    #[test]
    fn different_scopes_are_never_silently_combined() {
        let mut different_scope = reading("b", 80.0, None);
        different_scope.scope = "claude:five_hour:v2-redefined".to_string();
        let readings = vec![reading("a", 20.0, None), different_scope];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a", "b"]),
            &readings,
        );
        match &result.value {
            CombinedValue::Partial {
                used_percent,
                covered,
                ..
            } => {
                assert!((*used_percent - 20.0).abs() < 1e-9);
                assert_eq!(*covered, 1);
            }
            other => panic!("expected Partial, got {other:?}"),
        }
        assert!(
            result
                .excluded
                .contains(&(AccountId("b".into()), ExclusionReason::DifferentScope))
        );
    }

    #[test]
    fn duplicate_account_reading_for_the_same_window_keeps_only_the_first() {
        let readings = vec![reading("a", 10.0, None), reading("a", 90.0, None)];
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a"]),
            &readings,
        );
        match &result.value {
            CombinedValue::Full {
                used_percent,
                covered,
                ..
            } => {
                assert!((*used_percent - 10.0).abs() < 1e-9);
                assert_eq!(*covered, 1);
            }
            other => panic!("expected Full, got {other:?}"),
        }
        assert!(
            result
                .excluded
                .contains(&(AccountId("a".into()), ExclusionReason::DuplicateAccount))
        );
    }

    // --- Independent reset times ----------------------------------------

    #[test]
    fn account_reset_times_stay_independent_in_a_combined_result() {
        let mut a = reading("a", 10.0, None);
        a.resets_at_unix = Some(111);
        let mut b = reading("b", 20.0, None);
        b.resets_at_unix = Some(222);
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a", "b"]),
            &[a, b],
        );
        assert_eq!(
            result.account_reset_times,
            vec![
                (AccountId("a".into()), Some(111)),
                (AccountId("b".into()), Some(222)),
            ]
        );
    }

    #[test]
    fn invalid_values_are_excluded_not_treated_as_zero() {
        let mut invalid = reading("a", f64::NAN, None);
        invalid.used_percent = Some(f64::NAN);
        let result = combine_window(
            AccountProvider::Claude,
            QuotaWindow::FiveHour,
            &MenuSelection::Combined,
            &ids(&["a"]),
            &[invalid],
        );
        assert_eq!(result.value, CombinedValue::Unavailable);
    }

    // --- Parity between Claude and Codex ---------------------------------

    #[test]
    fn claude_and_codex_combine_identically_given_the_same_shape_of_input() {
        for provider in [AccountProvider::Claude, AccountProvider::Codex] {
            let readings = vec![
                reading("a", 25.0, Some(50.0)),
                reading("b", 75.0, Some(150.0)),
            ];
            let result = combine_window(
                provider,
                QuotaWindow::Weekly,
                &MenuSelection::Combined,
                &ids(&["a", "b"]),
                &readings
                    .into_iter()
                    .map(|mut r| {
                        r.window = QuotaWindow::Weekly;
                        r
                    })
                    .collect::<Vec<_>>(),
            );
            match result.value {
                CombinedValue::Full {
                    used_percent,
                    method,
                    covered,
                } => {
                    // (25*50 + 75*150) / 200 = (1250 + 11250) / 200 = 62.5
                    assert!((used_percent - 62.5).abs() < 1e-9, "{provider:?}");
                    assert_eq!(method, CombineMethod::Weighted, "{provider:?}");
                    assert_eq!(covered, 2, "{provider:?}");
                }
                other => panic!("{provider:?}: expected Full/Weighted, got {other:?}"),
            }
        }
    }
}
