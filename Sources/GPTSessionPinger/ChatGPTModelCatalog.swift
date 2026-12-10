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

    /// Parse Rust `--models` helper pages (`model/list` results)
    /// into selectable Codex options. Returns nil (unavailable —
    /// caller keeps its existing list) on any malformed, truncated,
    /// or cyclic pagination. Rules, mirroring the Rust discovery
    /// adapter:
    /// - Pagination must be complete: non-empty pages, distinct
    ///   non-empty cursors, final page cursor absent/null.
    /// - Only provider-`hidden` rows are excluded from selectable
    ///   display; every visible slug/title/effort is preserved
    ///   exactly (trimmed). Rows without a provable genuine-boolean
    ///   `hidden` flag, or without the required effort list, are
    ///   dropped fail-closed.
    /// - Identical duplicate slugs dedupe; conflicting duplicates
    ///   (title/hidden/efforts) are excluded entirely.
    /// - `isDefault`, naming, and order are never consulted: no
    ///   billing, allowance, or relative-use inference. Every row
    ///   is `.unknown` billing.
    static func parseCodexCatalog(pages: [[String: Any]]) -> [ChatGPTModelOption]? {
        guard !pages.isEmpty else { return nil }
        var seenCursors = Set<String>()
        for (index, page) in pages.enumerated() {
            guard page["data"] is [[String: Any]] else { return nil }
            let rawCursor = page["nextCursor"]
            let cursor: String?
            if rawCursor == nil || rawCursor is NSNull {
                cursor = nil
            } else if let text = rawCursor as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cursor = text
            } else {
                return nil
            }
            if index == pages.count - 1 {
                guard cursor == nil else { return nil }
            } else {
                guard let cursor, seenCursors.insert(cursor).inserted else { return nil }
            }
        }

        struct Row {
            var title: String
            var hidden: Bool
            var effortIDs: [String]
        }
        var order: [String] = []
        var rows: [String: Row] = [:]
        var conflicted = Set<String>()
        for page in pages {
            for model in (page["data"] as? [[String: Any]]) ?? [] {
                guard let rawSlug = model["model"] as? String else { continue }
                let slug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !slug.isEmpty else { continue }
                guard let hiddenNumber = model["hidden"] as? NSNumber,
                      CFGetTypeID(hiddenNumber) == CFBooleanGetTypeID(),
                      let effortOptions = model["supportedReasoningEfforts"] as? [[String: Any]] else {
                    // Unprovable visibility/effort support: fail
                    // closed for this slug, never guess.
                    if rows[slug] == nil, !order.contains(slug) { order.append(slug) }
                    conflicted.insert(slug)
                    continue
                }
                let titleText = ((model["displayName"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var effortIDs: [String] = []
                for effort in effortOptions {
                    guard let rawID = effort["reasoningEffort"] as? String else { continue }
                    let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !id.isEmpty, !effortIDs.contains(id) else { continue }
                    effortIDs.append(id)
                }
                let row = Row(
                    title: titleText.isEmpty ? slug : titleText,
                    hidden: hiddenNumber.boolValue,
                    effortIDs: effortIDs
                )
                if let existing = rows[slug] {
                    if existing.title != row.title || existing.hidden != row.hidden || existing.effortIDs != row.effortIDs {
                        conflicted.insert(slug)
                    }
                } else {
                    rows[slug] = row
                    order.append(slug)
                }
            }
        }
        var selectable: [ChatGPTModelOption] = []
        for slug in order {
            guard !conflicted.contains(slug), let row = rows[slug], !row.hidden else { continue }
            selectable.append(ChatGPTModelOption(
                slug: slug,
                title: row.title,
                reasoningType: row.effortIDs.isEmpty ? "none" : "reasoning",
                thinkingEfforts: row.effortIDs.map { ChatGPTThinkingEffort(id: $0, title: $0.capitalized) },
                isWorkMode: true,
                catalogBilling: .unknown,
                discoveredViaRust: true
            ))
        }
        return selectable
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
