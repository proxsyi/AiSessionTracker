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

/// Current allowance-observation schema version. Anything else fails
/// closed in [`validate_allowance_set`].
pub const ALLOWANCE_SCHEMA_VERSION: u32 = 1;
/// Current allowance-evidence version. Anything else fails closed.
pub const ALLOWANCE_EVIDENCE_VERSION: u32 = 1;
/// Hard cap on observations per validated set, independent of caller
/// context. Larger sets fail closed before any row is examined.
pub const MAX_ALLOWANCE_OBSERVATIONS: usize = 512;
/// Hard freshness ceiling (7 days) applied on top of the caller's
/// `max_age_secs`: the effective bound is the smaller of the two, so
/// no context can make an older observation valid.
pub const MAX_ALLOWANCE_AGE_SECS: i64 = 7 * 24 * 60 * 60;

/// One provider-reported included-allowance observation for one model,
/// measured under one exact selected configuration. Pure fixture /
/// future-source boundary type: nothing constructs these from a live
/// provider yet, and no CLI or transport wiring exists. `account_scope`
/// is an opaque, non-secret identifier for the account the measure was
/// reported for; it must never carry credentials.
#[derive(Clone, Debug, PartialEq)]
pub struct AllowanceObservation {
    pub route: String,
    pub account_scope: String,
    pub model_id: String,
    /// Exact effort/config the weight was measured at; `None` only for
    /// a valid no-knob model measured with no effort.
    pub effort: Option<String>,
    /// Measure unit label (for example a percent-of-limit unit). Only
    /// equality with the selected context is meaningful — mixed units
    /// are never converted or averaged.
    pub unit: String,
    /// Quota window the measure belongs to (for example "session" or
    /// "weekly"). Windows are never mixed within a set.
    pub window: String,
    /// Caller-defined comparability group: observations are mutually
    /// comparable only within one group.
    pub comparability_group: String,
    /// Provider-reported included-allowance weight in `unit` terms;
    /// lower is the lesser allowance draw. Must be finite and >= 0.
    pub weight: f64,
    pub billing: Billing,
    pub observed_at_unix: i64,
    pub schema_version: u32,
    pub evidence_version: u32,
}

/// The selected measure every observation in a set must match exactly,
/// plus the freshness bound checked against an injected reference time.
#[derive(Clone, Debug, PartialEq)]
pub struct AllowanceSetContext {
    pub route: String,
    pub account_scope: String,
    pub effort: Option<String>,
    pub unit: String,
    pub window: String,
    pub comparability_group: String,
    /// Injected "now" for freshness checks; never read from the clock.
    pub reference_time_unix: i64,
    /// Maximum observation age relative to `reference_time_unix`.
    pub max_age_secs: i64,
    pub schema_version: u32,
    pub evidence_version: u32,
}

/// Why an allowance observation set was rejected. Every variant is
/// fail-closed: a rejected set yields no evidence at all, never a
/// partially usable subset.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AllowanceSetError {
    EmptySet,
    InvalidContext,
    MissingField,
    DuplicateModel,
    RouteMismatch,
    AccountScopeMismatch,
    EffortMismatch,
    UnitMismatch,
    WindowMismatch,
    ComparabilityGroupMismatch,
    BillingNotIncluded,
    InvalidWeight,
    SchemaVersionMismatch,
    EvidenceVersionMismatch,
    NotYetValid,
    Stale,
    TooManyObservations,
}

fn allowance_field_missing(value: &str) -> bool {
    value.trim().is_empty()
}

/// An allowance observation set that has passed
/// [`validate_allowance_set`]. The rows are private and there is no
/// public constructor: the only way to obtain one is successful
/// validation, so downstream conversion can never be fed raw,
/// unvalidated rows (paid-only, stale, mismatched, or otherwise
/// invalid observations cannot enter this type by construction).
#[derive(Clone, Debug, PartialEq)]
pub struct AllowanceSet {
    observations: Vec<AllowanceObservation>,
}

impl AllowanceSet {
    /// Read-only access to the validated rows.
    pub fn observations(&self) -> &[AllowanceObservation] {
        &self.observations
    }

    pub fn len(&self) -> usize {
        self.observations.len()
    }

    pub fn is_empty(&self) -> bool {
        self.observations.is_empty()
    }
}

/// Validate that every observation belongs to the one selected
/// route/account/effort/unit/window/group, carries included billing
/// and a finite non-negative weight, matches the current
/// schema/evidence versions, and is fresh at the injected reference
/// time. Any deviation rejects the whole set. On success the rows are
/// returned inside an opaque [`AllowanceSet`] — the only type
/// [`catalog_models_from_allowance_set`] accepts — so unvalidated
/// rows can never be converted into picker evidence.
pub fn validate_allowance_set(
    observations: &[AllowanceObservation],
    context: &AllowanceSetContext,
) -> Result<AllowanceSet, AllowanceSetError> {
    if allowance_field_missing(&context.route)
        || allowance_field_missing(&context.account_scope)
        || allowance_field_missing(&context.unit)
        || allowance_field_missing(&context.window)
        || allowance_field_missing(&context.comparability_group)
        || matches!(&context.effort, Some(effort) if allowance_field_missing(effort))
        || context.max_age_secs < 0
    {
        return Err(AllowanceSetError::InvalidContext);
    }
    if context.schema_version != ALLOWANCE_SCHEMA_VERSION {
        return Err(AllowanceSetError::SchemaVersionMismatch);
    }
    if context.evidence_version != ALLOWANCE_EVIDENCE_VERSION {
        return Err(AllowanceSetError::EvidenceVersionMismatch);
    }
    if observations.is_empty() {
        return Err(AllowanceSetError::EmptySet);
    }
    if observations.len() > MAX_ALLOWANCE_OBSERVATIONS {
        return Err(AllowanceSetError::TooManyObservations);
    }
    // Hard ceiling on top of the caller's bound: whichever is smaller.
    let effective_max_age = context.max_age_secs.min(MAX_ALLOWANCE_AGE_SECS);
    let mut seen_models = std::collections::BTreeSet::new();
    for observation in observations {
        if allowance_field_missing(&observation.route)
            || allowance_field_missing(&observation.account_scope)
            || allowance_field_missing(&observation.model_id)
            || allowance_field_missing(&observation.unit)
            || allowance_field_missing(&observation.window)
            || allowance_field_missing(&observation.comparability_group)
            || matches!(&observation.effort, Some(effort) if allowance_field_missing(effort))
        {
            return Err(AllowanceSetError::MissingField);
        }
        if observation.route != context.route {
            return Err(AllowanceSetError::RouteMismatch);
        }
        if observation.account_scope != context.account_scope {
            return Err(AllowanceSetError::AccountScopeMismatch);
        }
        if observation.effort != context.effort {
            return Err(AllowanceSetError::EffortMismatch);
        }
        if observation.unit != context.unit {
            return Err(AllowanceSetError::UnitMismatch);
        }
        if observation.window != context.window {
            return Err(AllowanceSetError::WindowMismatch);
        }
        if observation.comparability_group != context.comparability_group {
            return Err(AllowanceSetError::ComparabilityGroupMismatch);
        }
        if observation.billing != Billing::Included {
            return Err(AllowanceSetError::BillingNotIncluded);
        }
        if !observation.weight.is_finite() || observation.weight < 0.0 {
            return Err(AllowanceSetError::InvalidWeight);
        }
        if observation.schema_version != context.schema_version {
            return Err(AllowanceSetError::SchemaVersionMismatch);
        }
        if observation.evidence_version != context.evidence_version {
            return Err(AllowanceSetError::EvidenceVersionMismatch);
        }
        if observation.observed_at_unix > context.reference_time_unix {
            return Err(AllowanceSetError::NotYetValid);
        }
        match context
            .reference_time_unix
            .checked_sub(observation.observed_at_unix)
        {
            Some(age) if age <= effective_max_age => {}
            _ => return Err(AllowanceSetError::Stale),
        }
        if !seen_models.insert(observation.model_id.clone()) {
            return Err(AllowanceSetError::DuplicateModel);
        }
    }
    Ok(AllowanceSet {
        observations: observations.to_vec(),
    })
}

/// Convert a validated allowance set into picker catalog models for
/// the selected route/effort: included billing with the verified
/// weight, exact effort known (or valid no-knob). Titles fall back to
/// the model ID — observations carry no display name. Accepts only
/// [`AllowanceSet`], which can solely be produced by successful
/// validation; raw observation slices are not accepted here.
pub fn catalog_models_from_allowance_set(set: &AllowanceSet) -> Vec<CatalogModel> {
    set.observations()
        .iter()
        .map(|observation| CatalogModel {
            slug: observation.model_id.clone(),
            title: observation.model_id.clone(),
            route: observation.route.clone(),
            efforts: match &observation.effort {
                Some(effort) => EffortSupport::Known(vec![effort.clone()]),
                None => EffortSupport::Known(Vec::new()),
            },
            uses_reasoning: observation.effort.is_some(),
            evidence: UsageEvidence::VerifiedWeight(observation.weight),
            billing: Billing::Included,
        })
        .collect()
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

    fn allowance_context() -> AllowanceSetContext {
        AllowanceSetContext {
            route: "codex-work".to_string(),
            account_scope: "acct-fixture-1".to_string(),
            effort: Some("low".to_string()),
            unit: "percent-of-window-limit".to_string(),
            window: "weekly".to_string(),
            comparability_group: "included-weekly-low".to_string(),
            reference_time_unix: 1_700_000_000,
            max_age_secs: 3_600,
            schema_version: ALLOWANCE_SCHEMA_VERSION,
            evidence_version: ALLOWANCE_EVIDENCE_VERSION,
        }
    }

    fn allowance_observation(model_id: &str, weight: f64) -> AllowanceObservation {
        AllowanceObservation {
            route: "codex-work".to_string(),
            account_scope: "acct-fixture-1".to_string(),
            model_id: model_id.to_string(),
            effort: Some("low".to_string()),
            unit: "percent-of-window-limit".to_string(),
            window: "weekly".to_string(),
            comparability_group: "included-weekly-low".to_string(),
            weight,
            billing: Billing::Included,
            observed_at_unix: 1_700_000_000 - 60,
            schema_version: ALLOWANCE_SCHEMA_VERSION,
            evidence_version: ALLOWANCE_EVIDENCE_VERSION,
        }
    }

    #[test]
    fn allowance_set_validates_and_feeds_picker_without_rewriting_pin() {
        let context = allowance_context();
        let observations = vec![
            allowance_observation("heavy", 9.0),
            allowance_observation("light", 1.0),
        ];
        let validated = validate_allowance_set(&observations, &context)
            .expect("matching fresh included set must validate");
        assert_eq!(
            validated.observations(),
            observations.as_slice(),
            "validation wraps rows unchanged"
        );
        assert_eq!(validated.len(), 2);
        assert!(!validated.is_empty());

        let catalog = catalog_models_from_allowance_set(&validated);
        // Existing picker logic: Auto picks the lowest comparable
        // included weight at the exact measured effort.
        assert_eq!(
            resolve(&catalog, "codex-work", None),
            Resolution::Auto {
                slug: "light".to_string(),
                effort: Some("low".to_string())
            }
        );
        // An explicit pin is never rewritten by the cheaper evidence.
        assert_eq!(
            resolve(&catalog, "codex-work", Some(&pin("heavy", Some("low")))),
            Resolution::Pinned {
                slug: "heavy".to_string(),
                effort: Some("low".to_string())
            }
        );
    }

    #[test]
    fn allowance_set_fails_closed_on_every_mismatch() {
        let context = allowance_context();
        let base = allowance_observation("light", 1.0);

        // Each mutator breaks exactly one comparability requirement;
        // every one must reject the whole set with its exact error.
        let cases: Vec<(&str, AllowanceObservation, AllowanceSetError)> = vec![
            (
                "route",
                AllowanceObservation {
                    route: "regular-chatgpt".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::RouteMismatch,
            ),
            (
                "account",
                AllowanceObservation {
                    account_scope: "acct-other".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::AccountScopeMismatch,
            ),
            (
                "effort",
                AllowanceObservation {
                    effort: Some("high".to_string()),
                    ..base.clone()
                },
                AllowanceSetError::EffortMismatch,
            ),
            (
                "no-effort-vs-effort",
                AllowanceObservation {
                    effort: None,
                    ..base.clone()
                },
                AllowanceSetError::EffortMismatch,
            ),
            (
                "unit",
                AllowanceObservation {
                    unit: "requests".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::UnitMismatch,
            ),
            (
                "window",
                AllowanceObservation {
                    window: "session".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::WindowMismatch,
            ),
            (
                "group",
                AllowanceObservation {
                    comparability_group: "other-group".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::ComparabilityGroupMismatch,
            ),
            (
                "paid",
                AllowanceObservation {
                    billing: Billing::PaidOnly,
                    ..base.clone()
                },
                AllowanceSetError::BillingNotIncluded,
            ),
            (
                "unknown-billing",
                AllowanceObservation {
                    billing: Billing::Unknown,
                    ..base.clone()
                },
                AllowanceSetError::BillingNotIncluded,
            ),
            (
                "nan-weight",
                AllowanceObservation {
                    weight: f64::NAN,
                    ..base.clone()
                },
                AllowanceSetError::InvalidWeight,
            ),
            (
                "negative-weight",
                AllowanceObservation {
                    weight: -1.0,
                    ..base.clone()
                },
                AllowanceSetError::InvalidWeight,
            ),
            (
                "missing-model",
                AllowanceObservation {
                    model_id: "  ".to_string(),
                    ..base.clone()
                },
                AllowanceSetError::MissingField,
            ),
            (
                "schema-version",
                AllowanceObservation {
                    schema_version: ALLOWANCE_SCHEMA_VERSION + 1,
                    ..base.clone()
                },
                AllowanceSetError::SchemaVersionMismatch,
            ),
            (
                "evidence-version",
                AllowanceObservation {
                    evidence_version: ALLOWANCE_EVIDENCE_VERSION + 1,
                    ..base.clone()
                },
                AllowanceSetError::EvidenceVersionMismatch,
            ),
            (
                "stale",
                AllowanceObservation {
                    observed_at_unix: 1_700_000_000 - 3_601,
                    ..base.clone()
                },
                AllowanceSetError::Stale,
            ),
            (
                "future",
                AllowanceObservation {
                    observed_at_unix: 1_700_000_000 + 1,
                    ..base.clone()
                },
                AllowanceSetError::NotYetValid,
            ),
        ];
        for (label, observation, expected) in cases {
            assert_eq!(
                validate_allowance_set(&[observation], &context),
                Err(expected),
                "case {label}"
            );
        }

        // Mixed measures within one set reject the whole set.
        let mixed = vec![
            base.clone(),
            AllowanceObservation {
                model_id: "heavy".to_string(),
                unit: "requests".to_string(),
                ..base.clone()
            },
        ];
        assert_eq!(
            validate_allowance_set(&mixed, &context),
            Err(AllowanceSetError::UnitMismatch)
        );
        // Duplicate model rows are ambiguous evidence.
        let duplicates = vec![base.clone(), base];
        assert_eq!(
            validate_allowance_set(&duplicates, &context),
            Err(AllowanceSetError::DuplicateModel)
        );
        // Empty set and invalid contexts fail closed too.
        assert_eq!(
            validate_allowance_set(&[], &context),
            Err(AllowanceSetError::EmptySet)
        );
        let mut bad_age = context.clone();
        bad_age.max_age_secs = -1;
        assert_eq!(
            validate_allowance_set(&[allowance_observation("light", 1.0)], &bad_age),
            Err(AllowanceSetError::InvalidContext)
        );
        let mut bad_version = context.clone();
        bad_version.schema_version = ALLOWANCE_SCHEMA_VERSION + 1;
        assert_eq!(
            validate_allowance_set(&[allowance_observation("light", 1.0)], &bad_version),
            Err(AllowanceSetError::SchemaVersionMismatch)
        );
    }

    #[test]
    fn allowance_set_cannot_be_manufactured_from_unvalidated_rows() {
        let context = allowance_context();

        // Regression: conversion accepts only AllowanceSet, which has
        // private fields and no public constructor — raw paid/stale
        // rows have no path to catalog models. Validation is the sole
        // gate, and it rejects them here.
        let paid = AllowanceObservation {
            billing: Billing::PaidOnly,
            ..allowance_observation("light", 0.1)
        };
        assert_eq!(
            validate_allowance_set(&[paid], &context),
            Err(AllowanceSetError::BillingNotIncluded)
        );
        let stale_paid = AllowanceObservation {
            billing: Billing::PaidOnly,
            observed_at_unix: 0,
            ..allowance_observation("light", 0.1)
        };
        assert!(validate_allowance_set(&[stale_paid], &context).is_err());

        // Hard count cap, independent of caller context.
        let base = allowance_observation("light", 1.0);
        let too_many: Vec<AllowanceObservation> = (0..=MAX_ALLOWANCE_OBSERVATIONS)
            .map(|index| AllowanceObservation {
                model_id: format!("model-{index}"),
                ..base.clone()
            })
            .collect();
        assert_eq!(too_many.len(), MAX_ALLOWANCE_OBSERVATIONS + 1);
        assert_eq!(
            validate_allowance_set(&too_many, &context),
            Err(AllowanceSetError::TooManyObservations)
        );
        let at_cap: Vec<AllowanceObservation> = too_many
            .iter()
            .take(MAX_ALLOWANCE_OBSERVATIONS)
            .cloned()
            .collect();
        assert!(validate_allowance_set(&at_cap, &context).is_ok());

        // Hard freshness ceiling on top of a permissive caller bound:
        // an observation older than MAX_ALLOWANCE_AGE_SECS is stale
        // even when the context would allow it; exactly at the
        // ceiling still passes.
        let mut permissive = context.clone();
        permissive.max_age_secs = MAX_ALLOWANCE_AGE_SECS + 10_000;
        let reference = permissive.reference_time_unix;
        let beyond_ceiling = AllowanceObservation {
            observed_at_unix: reference - MAX_ALLOWANCE_AGE_SECS - 1,
            ..base.clone()
        };
        assert_eq!(
            validate_allowance_set(&[beyond_ceiling], &permissive),
            Err(AllowanceSetError::Stale)
        );
        let at_ceiling = AllowanceObservation {
            observed_at_unix: reference - MAX_ALLOWANCE_AGE_SECS,
            ..base.clone()
        };
        assert!(validate_allowance_set(&[at_ceiling], &permissive).is_ok());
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
