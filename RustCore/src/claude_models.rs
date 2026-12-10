//! Fixture-only normalization of Claude Code model-picker observations.
//!
//! Pure parser over *documented, sanitized synthetic* observations in
//! the shape the official TypeScript Agent SDK exposes locally
//! (code.claude.com/docs/en/agent-sdk/typescript):
//!
//! - `supportedModels()` returns `ModelInfo[]`:
//!   `{ value, resolvedModel?, displayName, description,
//!   supportsEffort?, supportedEffortLevels? ("low" | "medium" |
//!   "high" | "xhigh" | "max")[], supportsAdaptiveThinking?,
//!   supportsFastMode?, supportsAutoMode? }`
//! - `initializationResult()` returns `SDKControlInitializeResponse`,
//!   which embeds the same `models: ModelInfo[]` beside an `account`
//!   block.
//!
//! Scope guarantees for this slice:
//! - No SDK/OAuth login, no provider contact, no credential reads, no
//!   dependency installs. Nothing here spawns Claude Code.
//! - Absent or unverifiable data is [`ClaudeModelsError`] (Unavailable),
//!   never fabricated models. The whole observation fails closed on
//!   any malformed or contradictory row; there is no partial parse.
//! - No ranking or inference from name, tier, price list, alias,
//!   default, capability flags, or effort alone. Every normalized
//!   model is `Billing::Unknown` with `UsageEvidence::None`, so it is
//!   display-only and never eligible for automatic selection.
//! - `account_specific_proven` is always `false` here: a sanitized
//!   documented-shape observation cannot prove the rows came from the
//!   signed-in account's live local read. The `account` block in an
//!   initialization result is deliberately not read — subscription
//!   type is not allowance evidence for individual models, and the
//!   Console model list is not subscription allowance either.
//! - `resolvedModel` is preserved as provenance only; the picker id
//!   stays the exact `value` the SDK documents as "model identifier
//!   to pass in API calls". Alias resolution is never substituted.

use crate::picker::{Billing, CatalogModel, EffortSupport, UsageEvidence};
use serde_json::{Value, json};

/// Route tag for models normalized from a Claude Code observation.
pub const CLAUDE_CODE_ROUTE: &str = "claude-code";

/// Hard bound on observation size; larger inputs are Unavailable.
const MAX_MODELS: usize = 512;

/// Conservative byte caps on copied strings, enforced on the trimmed
/// text before it is copied out of the observation. Model ids and
/// display names are short identifiers/labels; descriptions are
/// display text. Overlong values make the observation Unavailable.
const MAX_ID_BYTES: usize = 256;
const MAX_DISPLAY_NAME_BYTES: usize = 256;
const MAX_DESCRIPTION_BYTES: usize = 4096;

/// Effort levels in the documented `ModelInfo` union. Anything
/// outside this set is unverifiable and fails the observation closed.
const DOCUMENTED_EFFORT_LEVELS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

/// Which documented local read an observation claims to mirror.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClaudeModelSource {
    /// `Query.supportedModels()` → `ModelInfo[]`.
    SupportedModels,
    /// `Query.initializationResult()` → `SDKControlInitializeResponse.models`.
    InitializationResult,
}

impl ClaudeModelSource {
    pub fn label(self) -> &'static str {
        match self {
            ClaudeModelSource::SupportedModels => "sdk-supportedModels",
            ClaudeModelSource::InitializationResult => "sdk-initializationResult",
        }
    }
}

/// One normalized picker row plus the documented metadata that has no
/// `CatalogModel` field. Capability flags are preserved as observed
/// provenance only; they never influence ranking or selection.
#[derive(Clone, Debug, PartialEq)]
pub struct ClaudeModelEntry {
    pub model: CatalogModel,
    /// Documented `description`, trimmed. Display text only.
    pub description: String,
    /// Documented `resolvedModel` for alias entries; provenance only.
    pub resolved_model: Option<String>,
    pub supports_adaptive_thinking: Option<bool>,
    pub supports_fast_mode: Option<bool>,
    pub supports_auto_mode: Option<bool>,
}

/// A normalized observation. `account_specific_proven` is `false` for
/// every value these pure parsers produce (see module docs).
#[derive(Clone, Debug, PartialEq)]
pub struct ClaudeModelObservation {
    pub source: ClaudeModelSource,
    pub entries: Vec<ClaudeModelEntry>,
    pub account_specific_proven: bool,
}

/// Why an observation is Unavailable. Messages are fixed strings; no
/// observation payload is ever echoed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ClaudeModelsError {
    /// Models field absent or not an array.
    MissingModels,
    /// Zero models: completeness cannot be proven without a marker,
    /// so an empty observation is Unavailable, not authoritative.
    EmptyObservation,
    /// Observation exceeds the size bound.
    TooManyModels,
    /// A row is missing required documented fields or they are blank.
    MalformedRow,
    /// Rows contradict each other or their own effort fields.
    Contradictory,
    /// Same `value` with differing documented fields.
    ConflictingDuplicate,
}

impl std::fmt::Display for ClaudeModelsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let message = match self {
            ClaudeModelsError::MissingModels => "claude model observation has no models array",
            ClaudeModelsError::EmptyObservation => "claude model observation is empty",
            ClaudeModelsError::TooManyModels => "claude model observation exceeds size bound",
            ClaudeModelsError::MalformedRow => "claude model row is malformed",
            ClaudeModelsError::Contradictory => "claude model observation is contradictory",
            ClaudeModelsError::ConflictingDuplicate => {
                "claude model observation has conflicting duplicates"
            }
        };
        f.write_str(message)
    }
}

impl std::error::Error for ClaudeModelsError {}

fn required_text(row: &Value, field: &str, max_bytes: usize) -> Result<String, ClaudeModelsError> {
    let text = row
        .get(field)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty() && text.len() <= max_bytes)
        .ok_or(ClaudeModelsError::MalformedRow)?;
    Ok(text.to_string())
}

fn optional_text(row: &Value, field: &str) -> Result<Option<String>, ClaudeModelsError> {
    match row.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => {
            let trimmed = text.trim();
            if trimmed.is_empty() || trimmed.len() > MAX_ID_BYTES {
                Err(ClaudeModelsError::MalformedRow)
            } else {
                Ok(Some(trimmed.to_string()))
            }
        }
        Some(_) => Err(ClaudeModelsError::MalformedRow),
    }
}

fn optional_bool(row: &Value, field: &str) -> Result<Option<bool>, ClaudeModelsError> {
    match row.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(flag)) => Ok(Some(*flag)),
        Some(_) => Err(ClaudeModelsError::MalformedRow),
    }
}

fn effort_support(row: &Value) -> Result<EffortSupport, ClaudeModelsError> {
    let supports_effort = optional_bool(row, "supportsEffort")?;
    let levels: Option<Vec<String>> = match row.get("supportedEffortLevels") {
        None | Some(Value::Null) => None,
        Some(Value::Array(items)) => {
            // The documented union has five levels; bound the count
            // before allocating the normalized list.
            if items.len() > DOCUMENTED_EFFORT_LEVELS.len() {
                return Err(ClaudeModelsError::MalformedRow);
            }
            let mut levels: Vec<String> = Vec::with_capacity(items.len());
            for item in items {
                let level = item
                    .as_str()
                    .map(str::trim)
                    .filter(|level| DOCUMENTED_EFFORT_LEVELS.contains(level))
                    .ok_or(ClaudeModelsError::MalformedRow)?;
                if levels.iter().any(|seen| seen == level) {
                    return Err(ClaudeModelsError::Contradictory);
                }
                levels.push(level.to_string());
            }
            Some(levels)
        }
        Some(_) => return Err(ClaudeModelsError::MalformedRow),
    };
    match (supports_effort, levels) {
        (Some(false), Some(levels)) if !levels.is_empty() => Err(ClaudeModelsError::Contradictory),
        (Some(false), _) => Ok(EffortSupport::Known(Vec::new())),
        (_, Some(levels)) if !levels.is_empty() => Ok(EffortSupport::Known(levels)),
        _ => Ok(EffortSupport::Unknown),
    }
}

fn normalize_rows(
    rows: &[Value],
    source: ClaudeModelSource,
) -> Result<ClaudeModelObservation, ClaudeModelsError> {
    if rows.is_empty() {
        return Err(ClaudeModelsError::EmptyObservation);
    }
    if rows.len() > MAX_MODELS {
        return Err(ClaudeModelsError::TooManyModels);
    }
    let mut entries: Vec<ClaudeModelEntry> = Vec::with_capacity(rows.len());
    for row in rows {
        if !row.is_object() {
            return Err(ClaudeModelsError::MalformedRow);
        }
        let value = required_text(row, "value", MAX_ID_BYTES)?;
        let display_name = required_text(row, "displayName", MAX_DISPLAY_NAME_BYTES)?;
        // `description` is a documented required *string* (not
        // documented non-empty): an empty string is legitimate and
        // preserved; a missing/non-string or overlong value is not.
        let description = row
            .get("description")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|text| text.len() <= MAX_DESCRIPTION_BYTES)
            .map(str::to_string)
            .ok_or(ClaudeModelsError::MalformedRow)?;
        let efforts = effort_support(row)?;
        let uses_reasoning = matches!(&efforts, EffortSupport::Known(levels) if !levels.is_empty());
        let entry = ClaudeModelEntry {
            model: CatalogModel {
                slug: value,
                title: display_name,
                route: CLAUDE_CODE_ROUTE.to_string(),
                efforts,
                uses_reasoning,
                evidence: UsageEvidence::None,
                billing: Billing::Unknown,
            },
            description,
            resolved_model: optional_text(row, "resolvedModel")?,
            supports_adaptive_thinking: optional_bool(row, "supportsAdaptiveThinking")?,
            supports_fast_mode: optional_bool(row, "supportsFastMode")?,
            supports_auto_mode: optional_bool(row, "supportsAutoMode")?,
        };
        if let Some(existing) = entries.iter().find(|e| e.model.slug == entry.model.slug) {
            if *existing != entry {
                return Err(ClaudeModelsError::ConflictingDuplicate);
            }
            continue;
        }
        entries.push(entry);
    }
    Ok(ClaudeModelObservation {
        source,
        entries,
        account_specific_proven: false,
    })
}

/// Normalize a synthetic `supportedModels()` result (`ModelInfo[]`).
pub fn normalize_supported_models(
    value: &Value,
) -> Result<ClaudeModelObservation, ClaudeModelsError> {
    let rows = value.as_array().ok_or(ClaudeModelsError::MissingModels)?;
    normalize_rows(rows, ClaudeModelSource::SupportedModels)
}

/// Normalize a synthetic `initializationResult()` payload. Only its
/// documented `models` array is read; the `account` block is never
/// inspected as allowance or identity evidence.
pub fn normalize_initialization_result(
    value: &Value,
) -> Result<ClaudeModelObservation, ClaudeModelsError> {
    let rows = value
        .get("models")
        .and_then(Value::as_array)
        .ok_or(ClaudeModelsError::MissingModels)?;
    normalize_rows(rows, ClaudeModelSource::InitializationResult)
}

/// Render a normalized observation as the versioned typed result the
/// Swift shell decodes (shape-check only; all validation already
/// happened here). `effortSupport` distinguishes a known empty
/// no-knob list from unknown support; `efforts` is empty for unknown.
/// `accountSpecificProven` carries the observation's flag verbatim
/// (always `false` from the pure parsers above).
pub fn typed_catalog_result(observation: &ClaudeModelObservation) -> Value {
    let models: Vec<Value> = observation
        .entries
        .iter()
        .map(|entry| {
            let (efforts, effort_support): (Vec<String>, &str) = match &entry.model.efforts {
                EffortSupport::Known(levels) => (levels.clone(), "known"),
                EffortSupport::Unknown => (Vec::new(), "unknown"),
            };
            json!({
                "slug": entry.model.slug,
                "title": entry.model.title,
                "description": entry.description,
                "resolvedModel": entry.resolved_model,
                "efforts": efforts,
                "effortSupport": effort_support,
                "supportsAdaptiveThinking": entry.supports_adaptive_thinking,
                "supportsFastMode": entry.supports_fast_mode,
                "supportsAutoMode": entry.supports_auto_mode,
            })
        })
        .collect();
    json!({
        "schemaVersion": 1,
        "status": "complete",
        "source": observation.source.label(),
        "accountSpecificProven": observation.account_specific_proven,
        "models": models,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn good_supported_models() -> Value {
        json!([
            {
                "value": "claude-sonnet-4-5",
                "displayName": "Sonnet 4.5",
                "description": "Synthetic fixture description",
                "supportsEffort": true,
                "supportedEffortLevels": ["low", "medium", "high"],
                "supportsAdaptiveThinking": true
            },
            {
                "value": "sonnet",
                "resolvedModel": "claude-sonnet-4-5",
                "displayName": "Sonnet (alias)",
                "description": "Alias fixture entry",
                "supportsEffort": false
            }
        ])
    }

    #[test]
    fn supported_models_fixture_normalizes_exact_rows_as_unknown_billing() {
        let observation = normalize_supported_models(&good_supported_models()).unwrap();
        assert_eq!(observation.source, ClaudeModelSource::SupportedModels);
        assert_eq!(observation.source.label(), "sdk-supportedModels");
        assert!(!observation.account_specific_proven);
        assert_eq!(observation.entries.len(), 2);

        let sonnet = &observation.entries[0];
        assert_eq!(sonnet.model.slug, "claude-sonnet-4-5");
        assert_eq!(sonnet.model.title, "Sonnet 4.5");
        assert_eq!(sonnet.model.route, CLAUDE_CODE_ROUTE);
        assert_eq!(
            sonnet.model.efforts,
            EffortSupport::Known(vec![
                "low".to_string(),
                "medium".to_string(),
                "high".to_string()
            ])
        );
        assert_eq!(sonnet.model.billing, Billing::Unknown);
        assert_eq!(sonnet.model.evidence, UsageEvidence::None);
        assert_eq!(sonnet.resolved_model, None);
        assert_eq!(sonnet.supports_adaptive_thinking, Some(true));

        // Alias rows keep their exact picker `value`; resolvedModel is
        // provenance, never substituted for the slug.
        let alias = &observation.entries[1];
        assert_eq!(alias.model.slug, "sonnet");
        assert_eq!(alias.resolved_model.as_deref(), Some("claude-sonnet-4-5"));
        assert_eq!(alias.model.efforts, EffortSupport::Known(Vec::new()));
        assert!(!alias.model.uses_reasoning);
    }

    #[test]
    fn initialization_fixture_ignores_account_block_for_allowance() {
        let payload = json!({
            "commands": [],
            "agents": [],
            "output_style": "default",
            "available_output_styles": ["default"],
            "models": good_supported_models(),
            "account": {
                "subscriptionType": "synthetic-max-fixture",
                "apiKeySource": "none"
            }
        });
        let observation = normalize_initialization_result(&payload).unwrap();
        assert_eq!(observation.source, ClaudeModelSource::InitializationResult);
        assert!(!observation.account_specific_proven);
        assert!(
            observation
                .entries
                .iter()
                .all(|e| e.model.billing == Billing::Unknown
                    && e.model.evidence == UsageEvidence::None),
            "subscription-shaped fixture data must never become included-allowance evidence"
        );
    }

    #[test]
    fn absent_or_empty_observations_are_unavailable_never_fabricated() {
        assert_eq!(
            normalize_supported_models(&json!([])),
            Err(ClaudeModelsError::EmptyObservation)
        );
        assert_eq!(
            normalize_supported_models(&json!({"models": []})),
            Err(ClaudeModelsError::MissingModels)
        );
        assert_eq!(
            normalize_initialization_result(&json!({"commands": []})),
            Err(ClaudeModelsError::MissingModels)
        );
        assert_eq!(
            normalize_initialization_result(&json!({"models": []})),
            Err(ClaudeModelsError::EmptyObservation)
        );
        assert_eq!(
            normalize_initialization_result(&json!("nope")),
            Err(ClaudeModelsError::MissingModels)
        );
    }

    #[test]
    fn malformed_and_contradictory_rows_fail_the_whole_observation_closed() {
        let cases: Vec<(Value, ClaudeModelsError)> = vec![
            // Blank picker id.
            (
                json!([{"value": "  ", "displayName": "X", "description": "d"}]),
                ClaudeModelsError::MalformedRow,
            ),
            // Missing display name.
            (
                json!([{"value": "x", "description": "d"}]),
                ClaudeModelsError::MalformedRow,
            ),
            // Missing description (documented required string).
            (
                json!([{"value": "x", "displayName": "X"}]),
                ClaudeModelsError::MalformedRow,
            ),
            // Non-boolean capability flag.
            (
                json!([{"value": "x", "displayName": "X", "description": "d", "supportsFastMode": "yes"}]),
                ClaudeModelsError::MalformedRow,
            ),
            // Undocumented effort level is unverifiable.
            (
                json!([{"value": "x", "displayName": "X", "description": "d", "supportedEffortLevels": ["ultra"]}]),
                ClaudeModelsError::MalformedRow,
            ),
            // supportsEffort false contradicting listed levels.
            (
                json!([{"value": "x", "displayName": "X", "description": "d", "supportsEffort": false, "supportedEffortLevels": ["low"]}]),
                ClaudeModelsError::Contradictory,
            ),
            // Duplicate effort level.
            (
                json!([{"value": "x", "displayName": "X", "description": "d", "supportedEffortLevels": ["low", "low"]}]),
                ClaudeModelsError::Contradictory,
            ),
            // Conflicting duplicate picker id.
            (
                json!([
                    {"value": "x", "displayName": "X", "description": "d"},
                    {"value": "x", "displayName": "Y", "description": "d"}
                ]),
                ClaudeModelsError::ConflictingDuplicate,
            ),
        ];
        for (fixture, expected) in cases {
            assert_eq!(
                normalize_supported_models(&fixture),
                Err(expected),
                "fixture must fail closed: {fixture}"
            );
        }
    }

    #[test]
    fn identical_duplicates_dedupe_and_unknown_effort_stays_unknown() {
        let row = json!({"value": "x", "displayName": "X", "description": "d"});
        let fixture = json!([row.clone(), row]);
        let observation = normalize_supported_models(&fixture).unwrap();
        assert_eq!(observation.entries.len(), 1);
        assert_eq!(observation.entries[0].model.efforts, EffortSupport::Unknown);

        // supportsEffort: true without levels cannot enumerate levels:
        // honest Unknown, not an invented list.
        let fixture = json!([{
            "value": "y", "displayName": "Y", "description": "d",
            "supportsEffort": true
        }]);
        let observation = normalize_supported_models(&fixture).unwrap();
        assert_eq!(observation.entries[0].model.efforts, EffortSupport::Unknown);
        assert!(!observation.entries[0].model.uses_reasoning);
    }

    #[test]
    fn string_caps_bound_copies_and_empty_description_is_legitimate() {
        // Documented `description` type is a required string, not a
        // documented non-empty string: "" is legitimate and preserved.
        let fixture = json!([{"value": "x", "displayName": "X", "description": ""}]);
        let observation = normalize_supported_models(&fixture).unwrap();
        assert_eq!(observation.entries[0].description, "");

        // Overlong copied strings fail closed (MalformedRow).
        let long_id = "i".repeat(MAX_ID_BYTES + 1);
        let fixture = json!([{"value": long_id, "displayName": "X", "description": "d"}]);
        assert_eq!(
            normalize_supported_models(&fixture),
            Err(ClaudeModelsError::MalformedRow)
        );
        let long_display = "d".repeat(MAX_DISPLAY_NAME_BYTES + 1);
        let fixture = json!([{"value": "x", "displayName": long_display, "description": "d"}]);
        assert_eq!(
            normalize_supported_models(&fixture),
            Err(ClaudeModelsError::MalformedRow)
        );
        let long_description = "d".repeat(MAX_DESCRIPTION_BYTES + 1);
        let fixture = json!([{"value": "x", "displayName": "X", "description": long_description}]);
        assert_eq!(
            normalize_supported_models(&fixture),
            Err(ClaudeModelsError::MalformedRow)
        );
        let long_resolved = "r".repeat(MAX_ID_BYTES + 1);
        let fixture = json!([{
            "value": "x", "displayName": "X", "description": "d",
            "resolvedModel": long_resolved
        }]);
        assert_eq!(
            normalize_supported_models(&fixture),
            Err(ClaudeModelsError::MalformedRow)
        );

        // More levels than the documented five-level union fails
        // closed as malformed before any list is built.
        let fixture = json!([{
            "value": "x", "displayName": "X", "description": "d",
            "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max", "low"]
        }]);
        assert_eq!(
            normalize_supported_models(&fixture),
            Err(ClaudeModelsError::MalformedRow)
        );
    }

    #[test]
    fn typed_catalog_result_pins_the_swift_envelope_shape() {
        let observation = normalize_supported_models(&good_supported_models()).unwrap();
        let rendered = typed_catalog_result(&observation);
        // This exact shape is mirrored by the Swift playback fixture
        // (ClaudeCatalogPlaybackTests); change both together.
        let expected = json!({
            "schemaVersion": 1,
            "status": "complete",
            "source": "sdk-supportedModels",
            "accountSpecificProven": false,
            "models": [
                {
                    "slug": "claude-sonnet-4-5",
                    "title": "Sonnet 4.5",
                    "description": "Synthetic fixture description",
                    "resolvedModel": null,
                    "efforts": ["low", "medium", "high"],
                    "effortSupport": "known",
                    "supportsAdaptiveThinking": true,
                    "supportsFastMode": null,
                    "supportsAutoMode": null
                },
                {
                    "slug": "sonnet",
                    "title": "Sonnet (alias)",
                    "description": "Alias fixture entry",
                    "resolvedModel": "claude-sonnet-4-5",
                    "efforts": [],
                    "effortSupport": "known",
                    "supportsAdaptiveThinking": null,
                    "supportsFastMode": null,
                    "supportsAutoMode": null
                }
            ]
        });
        assert_eq!(rendered, expected);
    }

    #[test]
    fn normalized_rows_feed_picker_options_as_display_only_unknowns() {
        let observation = normalize_supported_models(&good_supported_models()).unwrap();
        let models: Vec<CatalogModel> = observation
            .entries
            .into_iter()
            .map(|entry| entry.model)
            .collect();
        let options = crate::picker::picker_options(&models, CLAUDE_CODE_ROUTE);
        assert_eq!(options.len(), 2);
        assert!(options.iter().all(|o| !o.auto_eligible));
        assert!(options.iter().all(|o| o.billing == Billing::Unknown));
    }
}
