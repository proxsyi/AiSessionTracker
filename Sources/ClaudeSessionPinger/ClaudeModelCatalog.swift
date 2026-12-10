import Foundation

/// One row of a Rust-rendered Claude observed-model catalog.
///
/// Display/playback data only: billing is unknown for every row
/// (the Rust observation carries no allowance evidence), so rows
/// are never Auto-eligible and never feed lowest-usage ranking.
struct ClaudeObservedModel: Equatable {
    /// Exact documented picker `value`; never alias-substituted.
    var slug: String
    var title: String
    /// Documented description; may legitimately be empty.
    var description: String
    /// Documented `resolvedModel` for alias entries; provenance only.
    var resolvedModel: String?
    var effortIDs: [String]
    /// False means effort support is unknown (effortIDs is empty);
    /// true with an empty list is a known no-knob model.
    var effortSupportKnown: Bool
    var supportsAdaptiveThinking: Bool?
    var supportsFastMode: Bool?
    var supportsAutoMode: Bool?
}

/// Pure picker-candidate construction for the Claude settings
/// Model control, split so fixture playback can never leak into
/// legacy behavior:
///
/// - `legacyOptions` is the pre-playback candidate list (selected
///   pin first, then available + fallback ranked by the existing
///   `modelRank` rules). The "Use lowest usage" button and any
///   legacy pick read ONLY this list.
/// - `displayOptions` is the picker display union: the legacy pool
///   plus observed playback slugs. Display only — observed rows
///   carry unknown billing and must never affect the button pick,
///   ranking, or outgoing candidates.
enum ClaudeModelPickerCandidates {
    static func legacyOptions(selected: String, availableModels: [String], fallbackModels: [String]) -> [String] {
        options(selected: selected, pool: availableModels + fallbackModels)
    }

    /// The "Use lowest usage" button pick, kept separate from
    /// legacy display order. Normally this is the first haiku in
    /// `legacyOptions` (selected pin first). One exception: if the
    /// selected slug is present ONLY in the observed set (not in
    /// the actual legacy available/fallback pool), it is excluded
    /// from the search so an observed-only fixture slug can never
    /// be chosen as the lowest pick. The saved pin itself is not
    /// modified here — only an explicit button click writes it —
    /// and nothing here feeds automatic/send candidates.
    static func lowestUsagePick(selected: String, availableModels: [String], fallbackModels: [String], observedSlugs: [String]) -> String? {
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyPool = availableModels + fallbackModels
        let observedOnly = !trimmed.isEmpty
            && observedSlugs.contains(trimmed)
            && !legacyPool.contains(trimmed)
        let searchList = observedOnly
            ? options(selected: "", pool: legacyPool)
            : legacyOptions(selected: trimmed, availableModels: availableModels, fallbackModels: fallbackModels)
        return searchList.first(where: { $0.contains("haiku") })
    }

    static func displayOptions(selected: String, availableModels: [String], observedSlugs: [String], fallbackModels: [String]) -> [String] {
        options(
            selected: selected,
            pool: availableModels + observedSlugs + fallbackModels
        )
    }

    private static func options(selected rawSelected: String, pool: [String]) -> [String] {
        let selected = rawSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        var options = selected.isEmpty ? [] : [selected]
        for slug in pool.sorted(by: { modelRank($0) < modelRank($1) }) where !options.contains(slug) {
            options.append(slug)
        }
        return options
    }

    private static func modelRank(_ slug: String) -> Int {
        if slug.contains("haiku") { return 0 }
        if slug.contains("sonnet") { return 1 }
        if slug.contains("opus") { return 2 }
        return 3
    }
}

/// Strict shape decoder for the Rust typed catalog envelope
/// (`claude_models::typed_catalog_result`). Rust is the single
/// source of validation/normalization; this decoder performs no
/// provider-payload rules — it only checks the contract shape:
/// genuine-number `schemaVersion == 1`, `status == "complete"`,
/// a documented source label, `accountSpecificProven == false`
/// (the pure Rust parsers never prove account provenance; a true
/// value cannot come from this boundary and fails closed), unique
/// bounded slugs/titles, documented effort levels, and boolean or
/// null capability flags. Any deviation returns nil (unavailable —
/// callers keep prior rows). A complete result with zero models
/// decodes to `[]`.
enum ClaudeModelCatalog {
    static let documentedEfforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]
    static let documentedSources: Set<String> = ["sdk-supportedModels", "sdk-initializationResult"]
    // Mirror the Rust copy caps (claude_models.rs).
    static let maxIDBytes = 256
    static let maxTitleBytes = 256
    static let maxDescriptionBytes = 4096
    static let maxEfforts = 5
    /// Mirror the Rust observation bound (`MAX_MODELS`).
    static let maxModels = 512

    static func decode(_ catalog: [String: Any]) -> [ClaudeObservedModel]? {
        guard let version = catalog["schemaVersion"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == 1,
              version.intValue == 1,
              (catalog["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "complete",
              let source = (catalog["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              documentedSources.contains(source),
              let proven = catalog["accountSpecificProven"] as? NSNumber,
              CFGetTypeID(proven) == CFBooleanGetTypeID(),
              proven.boolValue == false,
              let models = catalog["models"] as? [[String: Any]],
              models.count <= maxModels else {
            return nil
        }
        var rows: [ClaudeObservedModel] = []
        var seenSlugs = Set<String>()
        for model in models {
            guard let slug = bounded(model["slug"], maxBytes: maxIDBytes, allowEmpty: false),
                  seenSlugs.insert(slug).inserted,
                  let title = bounded(model["title"], maxBytes: maxTitleBytes, allowEmpty: false),
                  let description = bounded(model["description"], maxBytes: maxDescriptionBytes, allowEmpty: true) else {
                return nil
            }
            let resolvedModel: String?
            switch model["resolvedModel"] {
            case nil, is NSNull:
                resolvedModel = nil
            case let raw?:
                guard let resolved = bounded(raw, maxBytes: maxIDBytes, allowEmpty: false) else { return nil }
                resolvedModel = resolved
            }
            guard let effortSupport = (model["effortSupport"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  effortSupport == "known" || effortSupport == "unknown",
                  let rawEfforts = model["efforts"] as? [String],
                  rawEfforts.count <= maxEfforts else {
                return nil
            }
            var effortIDs: [String] = []
            for raw in rawEfforts {
                let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard documentedEfforts.contains(id), !effortIDs.contains(id) else { return nil }
                effortIDs.append(id)
            }
            if effortSupport == "unknown" && !effortIDs.isEmpty { return nil }
            let adaptive = optionalFlag(model["supportsAdaptiveThinking"])
            let fast = optionalFlag(model["supportsFastMode"])
            let auto = optionalFlag(model["supportsAutoMode"])
            guard adaptive.present, fast.present, auto.present else { return nil }
            rows.append(ClaudeObservedModel(
                slug: slug,
                title: title,
                description: description,
                resolvedModel: resolvedModel,
                effortIDs: effortIDs,
                effortSupportKnown: effortSupport == "known",
                supportsAdaptiveThinking: adaptive.value,
                supportsFastMode: fast.value,
                supportsAutoMode: auto.value
            ))
        }
        return rows
    }

    private static func bounded(_ raw: Any?, maxBytes: Int, allowEmpty: Bool) -> String? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              allowEmpty || !text.isEmpty,
              text.utf8.count <= maxBytes else {
            return nil
        }
        return text
    }

    /// Absent/null flag: `present` is true with a nil `value`.
    /// A present value of the wrong type: `present` is false.
    private static func optionalFlag(_ raw: Any?) -> (present: Bool, value: Bool?) {
        switch raw {
        case nil, is NSNull:
            return (true, nil)
        case let number as NSNumber:
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return (false, nil) }
            return (true, number.boolValue)
        default:
            return (false, nil)
        }
    }
}
