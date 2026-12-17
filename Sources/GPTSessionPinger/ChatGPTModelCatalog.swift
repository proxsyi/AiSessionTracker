import Foundation
import TrackerDesignSystem

struct ChatGPTThinkingEffort: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
}

/// Billing/eligibility knowledge for one catalog row. Discovery
/// (`model/list`) carries no billing data, so Rust-discovered rows
/// are `.unknown` — preserved for display, never selectable proof
/// for Auto. Only a per-model caller-verified included set for the
/// exact route may ever produce `.verifiedIncluded`.
enum CatalogBillingState: String, Equatable, Sendable {
    case unknown
    case verifiedIncluded
}

struct ChatGPTModelOption: Equatable, Identifiable, Sendable {
    let slug: String
    let title: String
    let reasoningType: String
    let thinkingEfforts: [ChatGPTThinkingEffort]
    let isWorkMode: Bool
    let catalogBilling: CatalogBillingState
    /// True only for rows discovered via the Rust `model/list`
    /// route. Such rows are display/selectable-by-explicit-pin
    /// only: the legacy name-ranked "lowest usage" helper must
    /// never pick one (naming is not usage evidence).
    let discoveredViaRust: Bool

    // Explicit initializer: synthesized memberwise init omits
    // properties with defaults, which would hide the two fields
    // above. Defaults preserve every existing call site.
    init(
        slug: String,
        title: String,
        reasoningType: String,
        thinkingEfforts: [ChatGPTThinkingEffort],
        isWorkMode: Bool,
        catalogBilling: CatalogBillingState = .unknown,
        discoveredViaRust: Bool = false
    ) {
        self.slug = slug
        self.title = title
        self.reasoningType = reasoningType
        self.thinkingEfforts = thinkingEfforts
        self.isWorkMode = isWorkMode
        self.catalogBilling = catalogBilling
        self.discoveredViaRust = discoveredViaRust
    }

    var id: String { slug }
    var usesReasoning: Bool { reasoningType != "none" }
    var displayTitle: String {
        let name = TrackerModelLabels.openAI(slug, title: title)
        if slug.hasSuffix("-thinking"), !name.localizedCaseInsensitiveContains("Thinking") { return name + " Thinking" }
        if slug.hasSuffix("-instant"), !name.localizedCaseInsensitiveContains("Instant") { return name + " Instant" }
        if slug.contains("t-mini"), !name.localizedCaseInsensitiveContains("Thinking") { return name + " Thinking" }
        return name
    }

    var selectableEfforts: [ChatGPTThinkingEffort] {
        if !usesReasoning {
            return [ChatGPTThinkingEffort(id: "none", title: "None")]
        }
        if !thinkingEfforts.isEmpty { return thinkingEfforts }
        return [ChatGPTThinkingEffort(id: "default", title: "Model default")]
    }
}

struct CodexModelPickerOption: Equatable, Identifiable {
    enum Availability: Equatable {
        case discovered
        case savedButNotDiscovered
    }

    let slug: String
    let title: String
    let availability: Availability

    var id: String { slug }
    var isSelectable: Bool { availability == .discovered }

    static func make(from models: [ChatGPTModelOption], selectedSlug: String) -> [Self] {
        var discoveredSlugs = Set<String>()
        let discovered = models.compactMap { model -> Self? in
            guard model.isWorkMode,
                  model.discoveredViaRust,
                  discoveredSlugs.insert(model.slug).inserted else { return nil }
            return Self(slug: model.slug, title: model.displayTitle, availability: .discovered)
        }

        guard !selectedSlug.isEmpty, !discoveredSlugs.contains(selectedSlug) else { return discovered }
        let saved = Self(
            slug: selectedSlug,
            title: ChatGPTModelCatalog.fallbackTitle(for: selectedSlug),
            availability: .savedButNotDiscovered
        )
        return [saved] + discovered
    }
}

enum ChatGPTModelCatalog {
    static let lowestUsageModelSlug = "gpt-5-3-mini"
    static let lowestUsageModelTitle = "GPT-5.3 Mini"
    static let lowestUsageWorkModelSlug = "gpt-5.6-luna-wm"
    static let lowestUsageWorkModelTitle = "GPT-5.6 Luna"

    static func fetch(
        auth: ChatGPTAuthSession,
        cookieHeader: String
    ) async throws -> [ChatGPTModelOption] {
        parse(try await fetchPayload(auth: auth, cookieHeader: cookieHeader))
    }

    static func fetchPayload(auth: ChatGPTAuthSession, cookieHeader: String) async throws -> [String: Any] {
        guard let request = ChatGPTWebSession.makeBackendRequest(
            path: "/models?history_and_training_disabled=false",
            auth: auth,
            cookieHeader: cookieHeader
        ) else {
            throw ChatGPTPingError.serverError(0, "Invalid ChatGPT model catalog URL")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ChatGPTPingError.serverError(0, "ChatGPT model catalog returned no HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            if [401, 403].contains(http.statusCode) { throw ChatGPTPingError.sessionExpired }
            throw ChatGPTPingError.serverError(http.statusCode, "ChatGPT model catalog unavailable")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChatGPTPingError.serverError(http.statusCode, "ChatGPT model catalog was invalid")
        }
        return object
    }

    static func parse(_ object: [String: Any]) -> [ChatGPTModelOption] {
        guard let models = object["models"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return models.compactMap { model in
            guard let rawSlug = (model["slug"] as? String) ?? (model["id"] as? String) else { return nil }
            let slug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty,
                  slug != "research",
                  seen.insert(slug).inserted else { return nil }
            let title = ((model["title"] as? String) ?? (model["display_name"] as? String) ?? slug)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let reasoningType = ((model["reasoning_type"] as? String) ?? "none").lowercased()
            var efforts = ((model["thinking_efforts"] as? [[String: Any]]) ?? []).compactMap { effort -> ChatGPTThinkingEffort? in
                guard let rawID = effort["thinking_effort"] as? String else { return nil }
                let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                let label = ((effort["short_label"] as? String) ?? (effort["full_label"] as? String) ?? id.capitalized)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return ChatGPTThinkingEffort(id: id, title: label)
            }
            let isWorkMode = model["is_work_mode_model"] as? Bool == true
            if isWorkMode, !efforts.contains(where: { $0.id == "min" }) {
                efforts.insert(ChatGPTThinkingEffort(id: "min", title: "Light"), at: 0)
            }
            return ChatGPTModelOption(
                slug: slug,
                title: title,
                reasoningType: reasoningType,
                thinkingEfforts: efforts,
                isWorkMode: isWorkMode
            )
        }
    }

    /// Decode the Rust helper's versioned typed catalog result
    /// (`catalog` object from `--models`). Rust is the single source
    /// of validation/normalization; Swift performs no raw provider
    /// payload rules here — it only checks the contract shape:
    /// `schemaVersion == 1` (genuine number), `status == "complete"`,
    /// unique non-empty slugs/titles, well-formed effort id/title
    /// pairs. Any deviation returns nil (unavailable — caller keeps
    /// last-known rows). A complete result with zero models returns
    /// `[]`: the authoritative-empty case, distinct from nil.
    /// Every row is billing `.unknown`; no ranking/selection logic.
    static func decodeCodexCatalogResult(_ catalog: [String: Any]) -> [ChatGPTModelOption]? {
        guard let version = catalog["schemaVersion"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == 1,
              version.intValue == 1,
              (catalog["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "complete",
              let models = catalog["models"] as? [[String: Any]] else {
            return nil
        }
        var options: [ChatGPTModelOption] = []
        var seenSlugs = Set<String>()
        for model in models {
            guard let slug = (model["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !slug.isEmpty,
                  seenSlugs.insert(slug).inserted,
                  let title = (model["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty,
                  let efforts = model["efforts"] as? [[String: Any]] else {
                return nil
            }
            var thinkingEfforts: [ChatGPTThinkingEffort] = []
            for effort in efforts {
                guard let id = (effort["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty,
                      !thinkingEfforts.contains(where: { $0.id == id }),
                      let effortTitle = (effort["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !effortTitle.isEmpty else {
                    return nil
                }
                thinkingEfforts.append(ChatGPTThinkingEffort(id: id, title: effortTitle))
            }
            options.append(ChatGPTModelOption(
                slug: slug,
                title: title,
                reasoningType: thinkingEfforts.isEmpty ? "none" : "reasoning",
                thinkingEfforts: thinkingEfforts,
                isWorkMode: true,
                catalogBilling: .unknown,
                discoveredViaRust: true
            ))
        }
        return options
    }

    static func fallbackTitle(for slug: String) -> String {
        if slug == lowestUsageModelSlug { return lowestUsageModelTitle }
        if slug == lowestUsageWorkModelSlug { return lowestUsageWorkModelTitle }
        return TrackerModelLabels.openAI(slug)
    }

    static func lowestUsageOption(in models: [ChatGPTModelOption], workMode: Bool) -> ChatGPTModelOption? {
        // Legacy name-rank helper for web rows only. Rust-discovered
        // rows carry no usage evidence, so naming/order must never
        // let this helper select one (explicit pinning still can).
        models.filter { $0.isWorkMode == workMode && !$0.discoveredViaRust }.min {
            if usageRank($0) != usageRank($1) { return usageRank($0) < usageRank($1) }
            return !$0.usesReasoning && $1.usesReasoning
        }
    }

    private static func usageRank(_ model: ChatGPTModelOption) -> Int {
        let name = model.slug.lowercased()
        if name.contains("nano") { return 0 }
        if name.contains("mini") { return 1 }
        if name.contains("luna") { return 2 }
        if name.contains("terra") { return 3 }
        if name.contains("sol") { return 4 }
        return model.usesReasoning ? 6 : 5
    }

    static func lowestEffort(for model: ChatGPTModelOption) -> ChatGPTThinkingEffort {
        let order = ["none", "min", "minimal", "low", "standard", "medium", "high", "extended", "xhigh", "max", "ultra"]
        return model.selectableEfforts.min {
            (order.firstIndex(of: $0.id) ?? 99) < (order.firstIndex(of: $1.id) ?? 99)
        } ?? .init(id: "default", title: "Default")
    }

    static func normalizedSelection(_ value: String) -> String {
        value.lowercased().unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map(String.init)
            .joined()
    }
}
