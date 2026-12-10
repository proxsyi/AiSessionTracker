//! Scheduled-ping model-picker policy: pinned choices and **Use lowest
//! usage**.
//!
//! Pure policy over a caller-supplied catalog. Boundaries:
//!
//! - The caller supplies models discovered for the signed-in provider,
//!   each tagged with the actual route it was discovered on (for example
//!   Codex Work vs regular ChatGPT are different routes). Discovery and
//!   transport are the caller's job; this module makes no requests and
//!   never unions catalogs across routes.
//! - Usage evidence is caller-supplied per model. Only a **verified**
//!   estimated usage weight counts for automatic selection, and only when
//!   it is scoped to the route being resolved. A tier rank (the shipped
//!   catalog's nano<mini<luna<terra<sol heuristic) is unverified: it may be
//!   displayed to the user but must never trigger an automatic scheduled
//!   ping on its own. Estimated usage is an estimate, labeled as such by
//!   callers; no pricing is invented here.
//! - Billing is explicit per model. A scheduled ping deliberately spends
//!   included allowance, so only [`Billing::Included`] targets may resolve
//!   — paid-only and unknown-billing models are rejected without
//!   substitution, even when pinned.
//! - Effort support is three-state in effect: a known list (possibly
//!   empty — a valid no-knob model that sends no effort) or
//!   [`EffortSupport::Unknown`] (support not discovered: not
//!   auto-eligible, displayed honestly, never guessed).
//!
//! Resolution rules:
//!
//! - **Pinned**: the exact slug must exist on the resolved route, billing
//!   must be included, effort support must be known, and the pinned effort
//!   must match exactly (no effort only for a valid no-knob model). Any
//!   failure is [`Resolution::Unavailable`] — never a silent substitution
//!   of model or effort.
//! - **Auto** (Use lowest usage): among route-scoped, included-billing
//!   models with known effort support and verified weights, the lowest
//!   weight wins (non-reasoning preferred on ties, then catalog order),
//!   at the model's lowest supported effort — or no effort for a valid
//!   no-knob model. No eligible candidate →
//!   [`Resolution::Unavailable`], never a guess and never a paid fallback.
//!
//! `resolve` is the scheduled-ping resolver. Display ordering and labels
//! stay with the Swift shell; [`picker_options`] returns every discovered
//! model honestly labeled (route, billing, effort support) for display.

/// Whether a model is reachable on included allowance for scheduled pings.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Billing {
    /// Explicitly covered by the plan's included allowance.
    Included,
    /// Would bill beyond included allowance (paid-only target).
    PaidOnly,
    /// Billing eligibility not established; never assume included.
    Unknown,
}

/// What is known about a model's effort support on a route.
#[derive(Clone, Debug, PartialEq)]
pub enum EffortSupport {
    /// Discovered support list. An empty list is a valid no-knob model:
    /// it takes no effort parameter.
    Known(Vec<String>),
    /// Support not discovered. Display honestly; never auto-eligible.
    Unknown,
}

/// Per-model usage evidence supplied by the caller.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum UsageEvidence {
    /// Verified estimated usage weight (relative units, comparable within
    /// a route); lower is cheaper. Non-finite or negative values are
    /// treated as no evidence.
    VerifiedWeight(f64),
    /// Unverified tier heuristic. Display-only: never sufficient for an
    /// automatic scheduled ping.
    TierRank(i32),
    /// No evidence.
    None,
}

/// One discovered model, tagged with the route it was discovered on.
#[derive(Clone, Debug, PartialEq)]
pub struct CatalogModel {
    pub slug: String,
    pub title: String,
    /// Actual route this model was discovered on (for example the Codex
    /// Work route vs the regular ChatGPT route).
    pub route: String,
    pub efforts: EffortSupport,
    /// Whether this model uses reasoning (tie-break signal).
    pub uses_reasoning: bool,
    /// Caller-supplied usage evidence.
    pub evidence: UsageEvidence,
    /// Included-allowance eligibility for scheduled pings.
    pub billing: Billing,
}

/// Why a resolution could not be made.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UnavailableReason {
    /// Pinned slug is not available on the resolved route.
    PinnedModelUnavailable,
    /// Pinned billing is paid-only; scheduled pings never substitute.
    PaidOnlyBilling,
    /// Pinned billing is unknown; included allowance not established.
    UnknownBilling,
    /// Pinned model's effort support is unknown.
    EffortSupportUnknown,
    /// Pinned effort is not supported (or an effort was pinned on a valid
    /// no-knob model, or no effort was pinned on a knobbed model).
    PinnedEffortUnavailable,
    /// Auto mode found no route-scoped, included, verified candidate.
    NoEligibleModel,
}

/// Outcome of resolving a scheduled-ping model choice. `effort: None`
/// means a valid no-knob model: send no effort.
#[derive(Clone, Debug, PartialEq)]
pub enum Resolution {
    /// The user's pinned model+effort, exactly as pinned.
    Pinned {
        slug: String,
        effort: Option<String>,
    },
    /// Use-lowest-usage choice: cheapest verified model at its lowest
    /// supported effort (or no effort for a no-knob model).
    Auto {
        slug: String,
        effort: Option<String>,
    },
    /// No safe resolution; never substitute silently.
    Unavailable(UnavailableReason),
}

impl Resolution {
    pub fn is_resolved(&self) -> bool {
        !matches!(self, Self::Unavailable(_))
    }
}

/// A user's pinned choice. `effort: None` pins a no-knob model.
#[derive(Clone, Debug, PartialEq)]
pub struct PinnedChoice {
    pub slug: String,
    pub effort: Option<String>,
}

/// Effort support as shown in the picker: known lists sorted by the
/// shipped effort order, or an honest Unknown.
#[derive(Clone, Debug, PartialEq)]
pub enum PickerEfforts {
    Known(Vec<String>),
    Unknown,
}

/// One row for the picker UI: every discovered model, honestly labeled.
#[derive(Clone, Debug, PartialEq)]
pub struct PickerOption {
    pub slug: String,
    pub title: String,
    pub route: String,
    pub billing: Billing,
    pub efforts: PickerEfforts,
    /// Whether Auto may select this model for this route: verified
    /// route-scoped weight, included billing, known effort support.
    pub auto_eligible: bool,
}

/// Shipped effort ordering (`ChatGPTModelCatalog.lowestEffort`): lower
/// index is a lower supported effort. Unknown ids rank last.
fn effort_rank(id: &str) -> usize {
    const ORDER: [&str; 11] = [
        "none", "min", "minimal", "low", "standard", "medium", "high", "extended", "xhigh", "max",
        "ultra",
    ];
    ORDER.iter().position(|&known| known == id).unwrap_or(99)
}

/// The lowest supported effort id with a recognized rank. New unranked IDs remain available for explicit pins.
pub fn lowest_effort<'a>(efforts: &'a [String]) -> Option<&'a str> {
    efforts
        .iter()
        .filter(|id| effort_rank(id) < 99)
        .min_by_key(|id| effort_rank(id))
        .map(String::as_str)
}

fn verified_weight(model: &CatalogModel) -> Option<f64> {
    match model.evidence {
        UsageEvidence::VerifiedWeight(w) if w.is_finite() && w >= 0.0 => Some(w),
        _ => None,
    }
}

/// Auto-eligibility for one route: route-scoped verified comparable
/// evidence, explicit included billing, and known effort support
/// (a known empty list — a valid no-knob model — counts).
fn auto_eligible(model: &CatalogModel, route: &str) -> bool {
    model.route == route
        && model.billing == Billing::Included
        && matches!(&model.efforts, EffortSupport::Known(ids) if ids.is_empty() || lowest_effort(ids).is_some())
        && verified_weight(model).is_some()
}

/// Every discovered model for display (all routes), honestly labeled.
/// `auto_eligible` is computed for the given route.
pub fn picker_options(catalog: &[CatalogModel], route: &str) -> Vec<PickerOption> {
    catalog
        .iter()
        .map(|model| {
            let efforts = match &model.efforts {
                EffortSupport::Known(ids) => {
                    let mut sorted = ids.clone();
                    sorted.sort_by_key(|id| effort_rank(id));
                    PickerEfforts::Known(sorted)
                }
                EffortSupport::Unknown => PickerEfforts::Unknown,
            };
            PickerOption {
                slug: model.slug.clone(),
                title: model.title.clone(),
                route: model.route.clone(),
                billing: model.billing,
                efforts,
                auto_eligible: auto_eligible(model, route),
            }
        })
        .collect()
}

/// Resolve the scheduled-ping model for `route`: the pinned choice when
/// present, else Use-lowest-usage over verified route-scoped evidence.
pub fn resolve(catalog: &[CatalogModel], route: &str, pinned: Option<&PinnedChoice>) -> Resolution {
    if let Some(pin) = pinned {
        return resolve_pinned(catalog, route, pin);
    }

    let pick = catalog
        .iter()
        .filter(|m| auto_eligible(m, route))
        .min_by(|a, b| {
            verified_weight(a)
                .expect("eligible models carry verified weights")
                .partial_cmp(&verified_weight(b).expect("eligible models carry verified weights"))
                .expect("finite weights are ordered")
                .then_with(|| a.uses_reasoning.cmp(&b.uses_reasoning))
        });

    match pick {
        Some(model) => {
            let EffortSupport::Known(efforts) = &model.efforts else {
                unreachable!("auto-eligible models have known effort support");
            };
            Resolution::Auto {
                slug: model.slug.clone(),
                effort: lowest_effort(efforts).map(str::to_string),
            }
        }
        None => Resolution::Unavailable(UnavailableReason::NoEligibleModel),
    }
}

fn resolve_pinned(catalog: &[CatalogModel], route: &str, pin: &PinnedChoice) -> Resolution {
    let Some(model) = catalog
        .iter()
        .find(|m| m.slug == pin.slug && m.route == route)
    else {
        return Resolution::Unavailable(UnavailableReason::PinnedModelUnavailable);
    };
    match model.billing {
        Billing::Included => {}
        Billing::PaidOnly => {
            return Resolution::Unavailable(UnavailableReason::PaidOnlyBilling);
        }
        Billing::Unknown => {
            return Resolution::Unavailable(UnavailableReason::UnknownBilling);
        }
    }
    let EffortSupport::Known(efforts) = &model.efforts else {
        return Resolution::Unavailable(UnavailableReason::EffortSupportUnknown);
    };
    let effort_ok = match (&pin.effort, efforts.is_empty()) {
        (None, true) => true,
        (Some(wanted), false) => efforts.iter().any(|e| e == wanted),
        _ => false,
    };
    if !effort_ok {
        return Resolution::Unavailable(UnavailableReason::PinnedEffortUnavailable);
    }
    Resolution::Pinned {
        slug: pin.slug.clone(),
        effort: pin.effort.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROUTE: &str = "codex-work";

    fn model(slug: &str, efforts: EffortSupport, evidence: UsageEvidence) -> CatalogModel {
        CatalogModel {
            slug: slug.to_string(),
            title: slug.to_string(),
            route: ROUTE.to_string(),
            efforts,
            uses_reasoning: false,
            evidence,
            billing: Billing::Included,
        }
    }

    fn known(ids: &[&str]) -> EffortSupport {
        EffortSupport::Known(ids.iter().map(|s| s.to_string()).collect())
    }

    fn pin(slug: &str, effort: Option<&str>) -> PinnedChoice {
        PinnedChoice {
            slug: slug.to_string(),
            effort: effort.map(str::to_string),
        }
    }

    #[test]
    fn pinned_choice_resolves_exactly() {
        let catalog = vec![
            model("big", known(&["low", "high"]), UsageEvidence::TierRank(6)),
            model("small", known(&["low"]), UsageEvidence::TierRank(1)),
        ];
        let resolution = resolve(&catalog, ROUTE, Some(&pin("big", Some("high"))));
        assert_eq!(
            resolution,
            Resolution::Pinned {
                slug: "big".to_string(),
                effort: Some("high".to_string())
            }
        );
        assert!(resolution.is_resolved());
    }

    #[test]
    fn pinned_missing_model_is_unavailable_never_substituted() {
        let catalog = vec![model(
            "small",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(1.0),
        )];
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("gone", Some("low")))),
            Resolution::Unavailable(UnavailableReason::PinnedModelUnavailable)
        );
    }

    #[test]
    fn pinned_missing_effort_is_unavailable() {
        let catalog = vec![model(
            "big",
            known(&["low", "high"]),
            UsageEvidence::TierRank(6),
        )];
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("big", Some("max")))),
            Resolution::Unavailable(UnavailableReason::PinnedEffortUnavailable)
        );
        // Pinning "no effort" on a knobbed model is also not exact.
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("big", None))),
            Resolution::Unavailable(UnavailableReason::PinnedEffortUnavailable)
        );
    }

    #[test]
    fn tier_rank_alone_never_triggers_auto() {
        // Shipped heuristic ranks (nano 0 … reasoning 6) with no verified
        // evidence anywhere: displayable, but Auto must not pick.
        let catalog = vec![
            model("gpt-nano", known(&["low"]), UsageEvidence::TierRank(0)),
            model(
                "gpt-mini",
                known(&["minimal", "low"]),
                UsageEvidence::TierRank(1),
            ),
            model("gpt-plain", known(&["none"]), UsageEvidence::TierRank(5)),
        ];
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Unavailable(UnavailableReason::NoEligibleModel)
        );

        let options = picker_options(&catalog, ROUTE);
        assert_eq!(options.len(), 3, "all discovered models still display");
        assert!(options.iter().all(|o| !o.auto_eligible));
        assert_eq!(options[0].slug, "gpt-nano");
    }

    #[test]
    fn auto_requires_verified_evidence_scoped_to_the_route() {
        let mut other_route = model(
            "cheap-elsewhere",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(0.1),
        );
        other_route.route = "regular-chatgpt".to_string();
        let catalog = vec![
            other_route,
            model(
                "pricier-here",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(9.0),
            ),
        ];
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "pricier-here".to_string(),
                effort: Some("low".to_string())
            }
        );
        // Verifying against the other route picks the other model.
        assert_eq!(
            resolve(&catalog, "regular-chatgpt", None),
            Resolution::Auto {
                slug: "cheap-elsewhere".to_string(),
                effort: Some("low".to_string())
            }
        );
        // A pin that exists only on another route is unavailable here.
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("cheap-elsewhere", Some("low")))),
            Resolution::Unavailable(UnavailableReason::PinnedModelUnavailable)
        );
    }

    #[test]
    fn auto_picks_lowest_verified_weight_at_lowest_effort() {
        let catalog = vec![
            model(
                "heavy",
                known(&["none", "low"]),
                UsageEvidence::VerifiedWeight(9.0),
            ),
            model(
                "light",
                known(&["medium", "low", "high"]),
                UsageEvidence::VerifiedWeight(2.0),
            ),
            model("mystery", known(&["none"]), UsageEvidence::None),
        ];
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "light".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn paid_only_and_unknown_billing_rejected_even_when_pinned() {
        let mut paid = model(
            "paid-cheap",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(0.5),
        );
        paid.billing = Billing::PaidOnly;
        let mut unknown = model(
            "unknown-billing",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(0.2),
        );
        unknown.billing = Billing::Unknown;
        let included = model(
            "included",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(9.0),
        );
        let catalog = vec![paid.clone(), unknown.clone(), included];

        // Pinned paid/unknown targets are rejected, never substituted.
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("paid-cheap", Some("low")))),
            Resolution::Unavailable(UnavailableReason::PaidOnlyBilling)
        );
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("unknown-billing", Some("low")))),
            Resolution::Unavailable(UnavailableReason::UnknownBilling)
        );
        // Auto ignores the cheaper paid/unknown models entirely.
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "included".to_string(),
                effort: Some("low".to_string())
            }
        );
        // With only paid/unknown candidates, Auto finds nothing.
        let only_paid = vec![paid, unknown];
        assert_eq!(
            resolve(&only_paid, ROUTE, None),
            Resolution::Unavailable(UnavailableReason::NoEligibleModel)
        );
    }

    #[test]
    fn valid_no_knob_model_sends_no_effort() {
        let catalog = vec![
            model(
                "knobbed",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(9.0),
            ),
            model("no-knob", known(&[]), UsageEvidence::VerifiedWeight(1.0)),
        ];
        // Auto may pick the no-knob model; effort is None (send no effort).
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "no-knob".to_string(),
                effort: None
            }
        );
        // Pinning it with no effort resolves exactly.
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("no-knob", None))),
            Resolution::Pinned {
                slug: "no-knob".to_string(),
                effort: None
            }
        );
        // Pinning an effort on a no-knob model is not exact.
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("no-knob", Some("low")))),
            Resolution::Unavailable(UnavailableReason::PinnedEffortUnavailable)
        );
    }

    #[test]
    fn unknown_effort_support_is_never_auto_and_never_pinned_blind() {
        let catalog = vec![
            model(
                "mystery-support",
                EffortSupport::Unknown,
                UsageEvidence::VerifiedWeight(0.1),
            ),
            model(
                "known-support",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(9.0),
            ),
        ];
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "known-support".to_string(),
                effort: Some("low".to_string())
            }
        );
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("mystery-support", Some("low")))),
            Resolution::Unavailable(UnavailableReason::EffortSupportUnknown)
        );
        // Displayed honestly as Unknown, not as a guessed list.
        let options = picker_options(&catalog, ROUTE);
        assert_eq!(options[0].efforts, PickerEfforts::Unknown);
        assert!(!options[0].auto_eligible);
    }

    #[test]
    fn invalid_weights_are_not_evidence() {
        for weight in [f64::NAN, f64::INFINITY, -1.0] {
            let catalog = vec![model(
                "bad-evidence",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(weight),
            )];
            assert_eq!(
                resolve(&catalog, ROUTE, None),
                Resolution::Unavailable(UnavailableReason::NoEligibleModel),
                "weight {weight} must not be eligible"
            );
        }
    }

    #[test]
    fn empty_catalog_is_unavailable() {
        assert_eq!(
            resolve(&[], ROUTE, None),
            Resolution::Unavailable(UnavailableReason::NoEligibleModel)
        );
        assert_eq!(
            resolve(&[], ROUTE, Some(&pin("anything", Some("low")))),
            Resolution::Unavailable(UnavailableReason::PinnedModelUnavailable)
        );
    }

    #[test]
    fn an_unranked_effort_is_displayable_and_pinnable_but_not_guessed_by_auto() {
        let catalog = vec![model(
            "m",
            known(&["new-level"]),
            UsageEvidence::VerifiedWeight(1.0),
        )];
        assert!(!picker_options(&catalog, ROUTE)[0].auto_eligible);
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Unavailable(UnavailableReason::NoEligibleModel)
        );
        let pinned = PinnedChoice {
            slug: "m".into(),
            effort: Some("new-level".into()),
        };
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pinned)),
            Resolution::Pinned {
                slug: "m".into(),
                effort: Some("new-level".into())
            }
        );
    }

    #[test]
    fn lowest_effort_uses_shipped_ordering() {
        let efforts = |ids: &[&str]| ids.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(lowest_effort(&efforts(&["high", "none"])), Some("none"));
        assert_eq!(
            lowest_effort(&efforts(&["xhigh", "min", "low"])),
            Some("min")
        );
        assert_eq!(lowest_effort(&efforts(&["ultra", "max"])), Some("max"));
        // Unknown ids rank after every known effort.
        assert_eq!(
            lowest_effort(&efforts(&["surprise", "ultra"])),
            Some("ultra")
        );
        assert_eq!(lowest_effort(&efforts(&[])), None);
    }

    #[test]
    fn explicit_pin_is_never_displaced_by_a_cheaper_auto_candidate() {
        // Least-allowance Auto would pick the verified cheap model,
        // but an explicit pin resolves exactly and is not touched.
        let catalog = vec![
            model(
                "verified-cheap",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(0.1),
            ),
            model(
                "pinned-heavy",
                known(&["low", "high"]),
                UsageEvidence::VerifiedWeight(9.0),
            ),
        ];
        assert_eq!(
            resolve(&catalog, ROUTE, Some(&pin("pinned-heavy", Some("high")))),
            Resolution::Pinned {
                slug: "pinned-heavy".to_string(),
                effort: Some("high".to_string())
            }
        );
        // Sanity: without the pin, Auto does pick the cheap model.
        assert_eq!(
            resolve(&catalog, ROUTE, None),
            Resolution::Auto {
                slug: "verified-cheap".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn equal_verified_weights_break_ties_deterministically_without_name_order() {
        // Equal comparable weights: non-reasoning wins regardless of
        // catalog position or slug naming.
        let mut reasoning_first = model(
            "aaa-reasoning",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(1.0),
        );
        reasoning_first.uses_reasoning = true;
        let plain = model(
            "zzz-plain",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(1.0),
        );
        for catalog in [
            vec![reasoning_first.clone(), plain.clone()],
            vec![plain.clone(), reasoning_first.clone()],
        ] {
            assert_eq!(
                resolve(&catalog, ROUTE, None),
                Resolution::Auto {
                    slug: "zzz-plain".to_string(),
                    effort: Some("low".to_string())
                }
            );
        }
        // Fully equal on weight and reasoning: catalog order is the
        // documented final tie-break (first wins), never name rank.
        let first = model(
            "zzz-first",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(1.0),
        );
        let second = model(
            "aaa-second",
            known(&["low"]),
            UsageEvidence::VerifiedWeight(1.0),
        );
        assert_eq!(
            resolve(&[first, second], ROUTE, None),
            Resolution::Auto {
                slug: "zzz-first".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn picker_options_show_all_discovered_models_labeled() {
        let mut paid = model(
            "b-model",
            known(&["high", "low", "none"]),
            UsageEvidence::None,
        );
        paid.billing = Billing::PaidOnly;
        let mut other_route = model(
            "a-model",
            known(&["medium"]),
            UsageEvidence::VerifiedWeight(1.0),
        );
        other_route.route = "elsewhere".to_string();
        let catalog = vec![
            paid,
            other_route,
            model(
                "c-model",
                known(&["low"]),
                UsageEvidence::VerifiedWeight(2.0),
            ),
        ];
        let options = picker_options(&catalog, ROUTE);
        assert_eq!(options.len(), 3, "every discovered model displays");
        // Caller catalog order preserved; efforts sorted by shipped order.
        assert_eq!(options[0].slug, "b-model");
        assert_eq!(
            options[0].efforts,
            PickerEfforts::Known(vec![
                "none".to_string(),
                "low".to_string(),
                "high".to_string()
            ])
        );
        assert_eq!(options[0].billing, Billing::PaidOnly);
        assert!(!options[0].auto_eligible);
        // Verified but on another route: not eligible for this route.
        assert_eq!(options[1].route, "elsewhere");
        assert!(!options[1].auto_eligible);
        assert!(options[2].auto_eligible);
    }
}
