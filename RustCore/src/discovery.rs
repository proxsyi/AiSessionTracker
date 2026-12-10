//! Codex model-discovery adapter: app-server `model/list` values into
//! picker catalog entries, for the actual route the models were
//! discovered on.
//!
//! Field shapes verified against the locally generated schema for the
//! installed Codex CLI (0.166.0, `app-server generate-json-schema`,
//! `v2/ModelListResponse.json`); no provider request was made. Like the
//! other adapters in this crate, this is a typed mirror with serde
//! derives for the fields the conversion consumes; unmodeled optional
//! response fields (service tiers, upgrade info, access programs,
//! modalities, …) are tolerated by serde and do not affect catalog
//! conversion. Envelope-level strictness (duplicate/unknown keys, id
//! correlation, line limits) lives in `transport`, not here.
//!
//! # `model/list` is neither billing nor usage evidence
//!
//! The schema provides identity/display data only: canonical slug
//! (`model`), `displayName`, `hidden`, `isDefault`, and
//! `supportedReasoningEfforts` (a required array of
//! `{description, reasoningEffort}`), plus pagination via `nextCursor`.
//! It carries NO billing/allowance eligibility and NO usage evidence,
//! and none is invented here:
//!
//! - Included-allowance eligibility is **per model**, caller-verified
//!   for this exact route, and passed in as a set of slugs
//!   (`verified_included`). There is deliberately no route-wide billing
//!   value to apply to every discovered model. Absent from the set
//!   fails closed to [`Billing::Unknown`].
//! - Usage evidence comes only from a caller-supplied verified-weight
//!   map keyed by slug; unmapped models get [`UsageEvidence::None`],
//!   which the picker treats as display-only (never sufficient for
//!   Auto). See `picker` for the eligibility rules.
//!
//! # Fail-closed safeguards
//!
//! - **Hidden models** are preserved as honestly labeled catalog rows
//!   (display shows all discovered models), but discovery alone never
//!   makes one selectable: any `hidden` row fails closed to
//!   [`Billing::Unknown`] even if its slug is in `verified_included`.
//!   Safe selection of a hidden model would need independent
//!   verification, which this adapter does not claim.
//! - **Duplicate slugs** (within a page or across paginated pages) are
//!   collapsed to one row. Identical duplicates dedupe cleanly.
//!   Conflicting duplicates (disagreeing display name, hidden flag, or
//!   effort support) fail closed: billing `Unknown`, effort support
//!   `Unknown`, and no evidence — the row stays visible for display but
//!   can never be auto-selected or pinned through this conversion.
//! - Empty slugs are skipped (no identity to display or pin).
//!
//! Effort support: `supportedReasoningEfforts` is required by the schema,
//! so its presence is known evidence. An empty array is a valid
//! known-no-knob model ([`EffortSupport::Known`] with no efforts — the
//! picker sends no effort for it). Blank effort strings are filtered; a
//! non-empty list that filters down to nothing is garbage metadata and
//! becomes [`EffortSupport::Unknown`] (displayed honestly, never
//! auto-eligible).

use std::collections::{BTreeMap, BTreeSet};

use crate::picker::{Billing, CatalogModel, EffortSupport, UsageEvidence};

/// One `supportedReasoningEfforts` entry (`ReasoningEffortOption`).
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReasoningEffortOption {
    pub description: String,
    pub reasoning_effort: String,
}

/// One discovered model (`Model` in the schema). Only the fields the
/// catalog conversion consumes are modeled.
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredModel {
    /// Canonical slug (`model` field), e.g. `gpt-5.3-mini`.
    pub model: String,
    pub display_name: String,
    pub description: String,
    pub hidden: bool,
    pub is_default: bool,
    pub default_reasoning_effort: String,
    pub supported_reasoning_efforts: Vec<ReasoningEffortOption>,
}

/// One `model/list` response page (`ModelListResponse`).
#[derive(Clone, Debug, PartialEq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelListPage {
    pub data: Vec<DiscoveredModel>,
    /// Opaque pagination cursor; the caller passes it to the next call.
    pub next_cursor: Option<String>,
}

fn effort_support(model: &DiscoveredModel) -> EffortSupport {
    if model.supported_reasoning_efforts.is_empty() {
        // Required field present but empty: valid known-no-knob model.
        return EffortSupport::Known(Vec::new());
    }
    let mut efforts: Vec<String> = Vec::new();
    for option in &model.supported_reasoning_efforts {
        let effort = option.reasoning_effort.trim();
        if !effort.is_empty() && !efforts.iter().any(|e| e == effort) {
            efforts.push(effort.to_string());
        }
    }
    if efforts.is_empty() {
        // Non-empty metadata that is all blank/garbage: support unknown.
        EffortSupport::Unknown
    } else {
        EffortSupport::Known(efforts)
    }
}

/// Convert discovered models from one route into picker catalog entries.
///
/// - `verified_included`: slugs whose included-allowance eligibility the
///   caller has verified **for this route**, per model. Absent slugs
///   fail closed to [`Billing::Unknown`]; hidden or conflicting-slug
///   rows fail closed regardless of membership.
/// - `verified_weights`: the only source of Auto evidence, keyed by
///   slug for this route.
pub fn catalog_from_discovered(
    models: &[DiscoveredModel],
    route: &str,
    verified_included: &BTreeSet<String>,
    verified_weights: &BTreeMap<String, f64>,
) -> Vec<CatalogModel> {
    // Group by slug, preserving first-seen order, so duplicate slugs
    // (within the input or across concatenated pages) collapse to one
    // row with conflicts detected instead of silently doubled.
    let mut groups: Vec<(String, Vec<&DiscoveredModel>)> = Vec::new();
    for model in models {
        let slug = model.model.trim();
        if slug.is_empty() {
            continue;
        }
        match groups.iter_mut().find(|(existing, _)| existing == slug) {
            Some((_, rows)) => rows.push(model),
            None => groups.push((slug.to_string(), vec![model])),
        }
    }

    groups
        .into_iter()
        .map(|(slug, rows)| {
            let first = rows[0];
            let hidden_any = rows.iter().any(|row| row.hidden);
            let first_efforts = effort_support(first);
            let conflicted = rows.iter().any(|row| {
                row.display_name.trim() != first.display_name.trim()
                    || row.hidden != first.hidden
                    || effort_support(row) != first_efforts
            });
            let efforts = if conflicted {
                EffortSupport::Unknown
            } else {
                first_efforts
            };
            let uses_reasoning = matches!(&efforts, EffortSupport::Known(list) if !list.is_empty());
            let title = if first.display_name.trim().is_empty() {
                slug.clone()
            } else {
                first.display_name.trim().to_string()
            };
            let title = if hidden_any || conflicted {
                format!(
                    "{title} ({})",
                    if conflicted {
                        "conflicting discovery"
                    } else {
                        "hidden"
                    }
                )
            } else {
                title
            };
            let billing = if !hidden_any && !conflicted && verified_included.contains(&slug) {
                Billing::Included
            } else {
                Billing::Unknown
            };
            let evidence = if conflicted {
                UsageEvidence::None
            } else {
                match verified_weights.get(&slug) {
                    Some(weight) => UsageEvidence::VerifiedWeight(*weight),
                    None => UsageEvidence::None,
                }
            };
            CatalogModel {
                slug,
                title,
                route: route.to_string(),
                efforts,
                uses_reasoning,
                evidence,
                billing,
            }
        })
        .collect()
}

/// Convert one `model/list` page. For multi-page discovery prefer
/// [`catalog_from_pages`], which also dedupes/conflict-checks slugs
/// repeated across pages.
pub fn catalog_from_page(
    page: &ModelListPage,
    route: &str,
    verified_included: &BTreeSet<String>,
    verified_weights: &BTreeMap<String, f64>,
) -> Vec<CatalogModel> {
    catalog_from_pages(
        std::slice::from_ref(page),
        route,
        verified_included,
        verified_weights,
    )
}

/// Convert a fully paginated discovery result (pages in cursor order)
/// into one catalog. The caller walks `next_cursor` to collect the
/// pages; duplicate/conflicting slugs across pages are safeguarded
/// exactly as within a single conversion.
pub fn catalog_from_pages(
    pages: &[ModelListPage],
    route: &str,
    verified_included: &BTreeSet<String>,
    verified_weights: &BTreeMap<String, f64>,
) -> Vec<CatalogModel> {
    let mut all: Vec<DiscoveredModel> = Vec::new();
    for page in pages {
        all.extend(page.data.iter().cloned());
    }
    // Partial pages can be displayed, but cannot prove that the complete
    // query contains no conflicting binding for a discovered slug.
    let mut cursors = BTreeSet::new();
    let complete = !pages.is_empty()
        && pages.iter().enumerate().all(|(index, page)| {
            if index + 1 == pages.len() {
                page.next_cursor.is_none()
            } else {
                page.next_cursor
                    .as_deref()
                    .is_some_and(|cursor| !cursor.is_empty() && cursors.insert(cursor))
            }
        });
    if complete {
        catalog_from_discovered(&all, route, verified_included, verified_weights)
    } else {
        catalog_from_discovered(&all, route, &BTreeSet::new(), &BTreeMap::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::picker::{self, Resolution};

    const ROUTE: &str = "codex-app-server";

    fn discovered(slug: &str, efforts: &[&str]) -> DiscoveredModel {
        DiscoveredModel {
            model: slug.to_string(),
            display_name: format!("{slug} display"),
            description: "synthetic".to_string(),
            hidden: false,
            is_default: false,
            default_reasoning_effort: efforts.first().map(|e| e.to_string()).unwrap_or_default(),
            supported_reasoning_efforts: efforts
                .iter()
                .map(|e| ReasoningEffortOption {
                    description: format!("{e} effort"),
                    reasoning_effort: e.to_string(),
                })
                .collect(),
        }
    }

    fn included(slugs: &[&str]) -> BTreeSet<String> {
        slugs.iter().map(|s| s.to_string()).collect()
    }

    fn weights(pairs: &[(&str, f64)]) -> BTreeMap<String, f64> {
        pairs.iter().map(|(k, v)| (k.to_string(), *v)).collect()
    }

    fn pin(slug: &str) -> picker::PinnedChoice {
        picker::PinnedChoice {
            slug: slug.to_string(),
            effort: Some("low".to_string()),
        }
    }

    #[test]
    fn converts_slug_title_efforts_and_route() {
        let models = vec![discovered("gpt-5.3-mini", &["low", "high"])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["gpt-5.3-mini"]),
            &BTreeMap::new(),
        );
        assert_eq!(catalog.len(), 1);
        let entry = &catalog[0];
        assert_eq!(entry.slug, "gpt-5.3-mini");
        assert_eq!(entry.title, "gpt-5.3-mini display");
        assert_eq!(entry.route, ROUTE);
        assert_eq!(
            entry.efforts,
            EffortSupport::Known(vec!["low".to_string(), "high".to_string()])
        );
        assert!(entry.uses_reasoning);
        assert_eq!(entry.billing, Billing::Included);
        // No verified weight supplied: no evidence invented.
        assert_eq!(entry.evidence, UsageEvidence::None);
    }

    #[test]
    fn billing_is_per_model_verified_not_route_wide() {
        // Only "small" is verified included for this route. "big" has a
        // lower (cheaper) verified weight but absent eligibility must
        // fail closed — Auto picks the eligible model, never "big".
        let models = vec![discovered("small", &["low"]), discovered("big", &["low"])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["small"]),
            &weights(&[("small", 1.0), ("big", 0.1)]),
        );
        assert_eq!(catalog[0].billing, Billing::Included);
        assert_eq!(catalog[1].billing, Billing::Unknown);
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "small".to_string(),
                effort: Some("low".to_string())
            }
        );
        // Pinning the unverified-billing model is rejected too.
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, Some(&pin("big"))),
            Resolution::Unavailable(_)
        ));
    }

    #[test]
    fn verified_weight_map_is_the_only_evidence_source() {
        let models = vec![discovered("small", &["low"]), discovered("big", &["low"])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["small", "big"]),
            &weights(&[("small", 1.0)]),
        );
        assert_eq!(catalog[0].evidence, UsageEvidence::VerifiedWeight(1.0));
        assert_eq!(catalog[1].evidence, UsageEvidence::None);

        // End-to-end through the picker: Auto may pick the verified one.
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "small".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn hidden_models_are_labeled_rows_but_fail_closed_for_selection() {
        // Hidden row stays visible for display, but even with the slug
        // in the verified-included set and a verified weight, discovery
        // alone must not make it selectable.
        let mut hidden = discovered("hidden-model", &["low"]);
        hidden.hidden = true;
        let models = vec![discovered("visible", &["low"]), hidden];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["visible", "hidden-model"]),
            &weights(&[("hidden-model", 0.1), ("visible", 1.0)]),
        );
        let slugs: Vec<&str> = catalog.iter().map(|m| m.slug.as_str()).collect();
        assert_eq!(slugs, ["visible", "hidden-model"]);
        assert_eq!(catalog[1].billing, Billing::Unknown);
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, Some(&pin("hidden-model"))),
            Resolution::Unavailable(_)
        ));
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "visible".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn empty_effort_list_is_valid_known_no_knob() {
        let models = vec![discovered("plain", &[])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["plain"]),
            &weights(&[("plain", 1.0)]),
        );
        assert_eq!(catalog[0].efforts, EffortSupport::Known(Vec::new()));
        assert!(!catalog[0].uses_reasoning);

        // Auto resolves it and sends no effort.
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "plain".to_string(),
                effort: None
            }
        );
    }

    #[test]
    fn all_blank_effort_strings_become_unknown_support() {
        let models = vec![discovered("weird", &["", "  "])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["weird"]),
            &weights(&[("weird", 1.0)]),
        );
        assert_eq!(catalog[0].efforts, EffortSupport::Unknown);
        // Displayed honestly, but never auto-selected.
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Unavailable(_)
        ));
    }

    #[test]
    fn duplicate_and_blank_efforts_are_normalized() {
        let models = vec![discovered("dup", &["low", "", "low", " high "])];
        let catalog =
            catalog_from_discovered(&models, ROUTE, &included(&["dup"]), &BTreeMap::new());
        assert_eq!(
            catalog[0].efforts,
            EffortSupport::Known(vec!["low".to_string(), "high".to_string()])
        );
    }

    #[test]
    fn empty_slug_skipped_and_empty_display_name_falls_back() {
        let mut unnamed = discovered("named-by-slug", &["low"]);
        unnamed.display_name = "  ".to_string();
        let models = vec![discovered("  ", &["low"]), unnamed];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["named-by-slug"]),
            &BTreeMap::new(),
        );
        assert_eq!(catalog.len(), 1);
        assert_eq!(catalog[0].slug, "named-by-slug");
        assert_eq!(catalog[0].title, "named-by-slug");
    }

    #[test]
    fn absent_included_entry_fails_closed_even_when_pinned() {
        // Discovery carries no billing data; a slug absent from the
        // caller-verified included set is Unknown, and the picker must
        // reject it for Auto and for an exact pin alike.
        let models = vec![discovered("small", &["low"])];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &BTreeSet::new(),
            &weights(&[("small", 1.0)]),
        );
        assert_eq!(catalog[0].billing, Billing::Unknown);
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Unavailable(_)
        ));
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, Some(&pin("small"))),
            Resolution::Unavailable(_)
        ));
    }

    #[test]
    fn identical_duplicate_slugs_dedupe_without_conflict() {
        let models = vec![
            discovered("a", &["low"]),
            discovered("a", &["low"]),
            discovered("b", &["low"]),
        ];
        let catalog = catalog_from_discovered(
            &models,
            ROUTE,
            &included(&["a", "b"]),
            &weights(&[("a", 1.0), ("b", 2.0)]),
        );
        assert_eq!(catalog.len(), 2);
        assert_eq!(catalog[0].billing, Billing::Included);
        assert_eq!(catalog[0].evidence, UsageEvidence::VerifiedWeight(1.0));
    }

    #[test]
    fn conflicting_duplicate_slugs_fail_closed() {
        // Same slug, disagreeing effort support across rows: one honest
        // display row, but Unknown billing/efforts and no evidence,
        // despite the slug being in the included set and weight map.
        let models = vec![discovered("x", &["low"]), discovered("x", &["high"])];
        let catalog =
            catalog_from_discovered(&models, ROUTE, &included(&["x"]), &weights(&[("x", 1.0)]));
        assert_eq!(catalog.len(), 1);
        assert_eq!(catalog[0].billing, Billing::Unknown);
        assert_eq!(catalog[0].efforts, EffortSupport::Unknown);
        assert_eq!(catalog[0].evidence, UsageEvidence::None);
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, Some(&pin("x"))),
            Resolution::Unavailable(_)
        ));
    }

    #[test]
    fn full_paginated_fixture_converts_with_cross_page_safeguards() {
        // Three pages walked via nextCursor, as a transport would
        // deliver them: an identical slug repeated on page 2 dedupes,
        // a hidden model on page 3 stays a fail-closed row, and every
        // discovered model appears exactly once in discovery order.
        let mut hidden = discovered("e-hidden", &["low"]);
        hidden.hidden = true;
        let pages = vec![
            ModelListPage {
                data: vec![discovered("a", &["low"]), discovered("b", &["low"])],
                next_cursor: Some("cursor-2".to_string()),
            },
            ModelListPage {
                data: vec![discovered("c", &["high"]), discovered("a", &["low"])],
                next_cursor: Some("cursor-3".to_string()),
            },
            ModelListPage {
                data: vec![discovered("d", &[]), hidden],
                next_cursor: None,
            },
        ];
        assert_eq!(pages[0].next_cursor.as_deref(), Some("cursor-2"));
        assert_eq!(pages[1].next_cursor.as_deref(), Some("cursor-3"));
        assert_eq!(pages[2].next_cursor, None);

        let catalog = catalog_from_pages(
            &pages,
            ROUTE,
            &included(&["a", "b", "c", "d", "e-hidden"]),
            &weights(&[
                ("a", 1.0),
                ("b", 2.0),
                ("c", 3.0),
                ("d", 4.0),
                ("e-hidden", 0.1),
            ]),
        );
        let slugs: Vec<&str> = catalog.iter().map(|m| m.slug.as_str()).collect();
        assert_eq!(slugs, ["a", "b", "c", "d", "e-hidden"]);
        // Identical cross-page duplicate "a" did not conflict.
        assert_eq!(catalog[0].billing, Billing::Included);
        assert_eq!(catalog[0].evidence, UsageEvidence::VerifiedWeight(1.0));
        // Known no-knob "d" from the last page.
        assert_eq!(catalog[3].efforts, EffortSupport::Known(Vec::new()));
        // Hidden "e-hidden": present, honestly Unknown, never cheapest-Auto.
        assert_eq!(catalog[4].billing, Billing::Unknown);
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "a".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn conflicting_slug_across_pages_fails_closed() {
        // Page 1 and page 3 disagree about slug "x" efforts: the merged
        // row must not inherit page 1's eligibility.
        let pages = vec![
            ModelListPage {
                data: vec![discovered("x", &["low"])],
                next_cursor: Some("cursor-2".to_string()),
            },
            ModelListPage {
                data: vec![discovered("y", &["low"])],
                next_cursor: Some("cursor-3".to_string()),
            },
            ModelListPage {
                data: vec![discovered("x", &["high"])],
                next_cursor: None,
            },
        ];
        let catalog = catalog_from_pages(
            &pages,
            ROUTE,
            &included(&["x", "y"]),
            &weights(&[("x", 0.5), ("y", 1.0)]),
        );
        assert_eq!(catalog.len(), 2);
        let x = &catalog[0];
        assert_eq!(x.slug, "x");
        assert_eq!(x.billing, Billing::Unknown);
        assert_eq!(x.efforts, EffortSupport::Unknown);
        assert_eq!(x.evidence, UsageEvidence::None);
        // Auto falls to the unconflicted verified model.
        assert_eq!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "y".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn page_conversion_carries_pagination_cursor_for_the_caller() {
        let page = ModelListPage {
            data: vec![discovered("a", &["low"])],
            next_cursor: Some("opaque-cursor".to_string()),
        };
        let catalog = catalog_from_page(&page, ROUTE, &included(&["a"]), &BTreeMap::new());
        assert_eq!(catalog.len(), 1);
        assert_eq!(catalog[0].billing, Billing::Unknown);
        assert_eq!(page.next_cursor.as_deref(), Some("opaque-cursor"));
    }

    #[test]
    fn truncated_or_stale_pagination_downgrades_everything() {
        // Walk stopped early (last page still has a cursor): rows
        // stay visible, but no billing/evidence may be inherited —
        // an unseen later page could conflict with any of them.
        let pages = vec![
            ModelListPage {
                data: vec![discovered("a", &["low"])],
                next_cursor: Some("cursor-2".to_string()),
            },
            ModelListPage {
                data: vec![discovered("b", &["low"])],
                next_cursor: Some("cursor-3".to_string()),
            },
        ];
        let catalog = catalog_from_pages(
            &pages,
            ROUTE,
            &included(&["a", "b"]),
            &weights(&[("a", 1.0), ("b", 2.0)]),
        );
        assert_eq!(catalog.len(), 2);
        for entry in &catalog {
            assert_eq!(entry.billing, Billing::Unknown, "{}", entry.slug);
            assert_eq!(entry.evidence, UsageEvidence::None, "{}", entry.slug);
        }
        assert!(matches!(
            picker::resolve(&catalog, ROUTE, None),
            Resolution::Unavailable(_)
        ));

        // Empty walk: no pages, no completeness claim, empty catalog.
        let empty = catalog_from_pages(&[], ROUTE, &included(&["a"]), &weights(&[("a", 1.0)]));
        assert!(empty.is_empty());

        // Repeated cursor across pages is also incomplete/cyclic:
        // the completeness check requires distinct non-empty cursors.
        let cyclic = vec![
            ModelListPage {
                data: vec![discovered("a", &["low"])],
                next_cursor: Some("same".to_string()),
            },
            ModelListPage {
                data: vec![discovered("b", &["low"])],
                next_cursor: Some("same".to_string()),
            },
            ModelListPage {
                data: vec![discovered("c", &["low"])],
                next_cursor: None,
            },
        ];
        let catalog = catalog_from_pages(
            &cyclic,
            ROUTE,
            &included(&["a", "b", "c"]),
            &weights(&[("a", 1.0), ("b", 2.0), ("c", 3.0)]),
        );
        assert_eq!(catalog.len(), 3);
        assert!(catalog.iter().all(|m| m.billing == Billing::Unknown));
    }
}
