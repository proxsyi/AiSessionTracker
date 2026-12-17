import Foundation
import GPTTrackerFeature

/// Candidate-only account metadata reader. Uses only the installed official
/// CLI and the bundled, read-only SDK bridge; no website credentials.
enum ClaudeTerminalMetadataSource {
    enum Failure: LocalizedError {
        case missingCLI, missingSupport, unavailable, unsupportedUsage

        var errorDescription: String? {
            switch self {
            case .missingCLI: "Install Claude Code, then sign in through its CLI."
            case .missingSupport: "The Claude CLI reader is missing from this build."
            case .unavailable: "Could not read Claude usage through Claude Code. Check its CLI connection and retry."
            case .unsupportedUsage: "Claude Code returned usage in a format Session Tracker couldn’t verify."
            }
        }
    }

    private static func executable(_ paths: [String]) -> String? {
        paths.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static func locatedCLI() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return executable([home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"])
    }

    private static func metadata(_ action: String) async throws -> [String: Any] {
        guard let cli = locatedCLI() else { throw Failure.missingCLI }
        guard let helper = Bundle.main.path(forResource: "ais-claude-cli", ofType: nil),
              FileManager.default.isExecutableFile(atPath: helper) else { throw Failure.missingSupport }
        do {
            return try await CodexRustBridge.readLocalJSON(executable: helper, arguments: [action, cli])
        } catch {
            throw Failure.unavailable
        }
    }

    static func usage() async throws -> ClaudeUsage {
        guard let parser = Bundle.main.path(forResource: "ais-claude-usage", ofType: nil),
              FileManager.default.isExecutableFile(atPath: parser) else { throw Failure.missingSupport }
        var raw = try await metadata("usage")
        let additional = decodeAdditionalWeekly(raw.removeValue(forKey: "additional_weekly"))
        let checked: [String: Any]
        do {
            checked = try await CodexRustBridge.readLocalJSON(
                executable: parser, arguments: [], stdin: JSONSerialization.data(withJSONObject: raw)
            )
        } catch {
            throw Failure.unsupportedUsage
        }
        var snapshot = try decodeUsage(checked, now: Date())
        snapshot.additionalWeekly = additional
        return snapshot
    }

    static func decodeAdditionalWeekly(_ raw: Any?) -> [ClaudeAdditionalLimit] {
        struct Row: Decodable {
            let family: ClaudeAdditionalLimit.Family
            let used_percent: Int
        }
        guard let values = raw as? [[String: Any]], values.count <= 3 else { return [] }
        var seen: Set<ClaudeAdditionalLimit.Family> = []
        return values.compactMap { value in
            guard let bytes = try? JSONSerialization.data(withJSONObject: value),
                  let row = try? JSONDecoder().decode(Row.self, from: bytes),
                  (0...100).contains(row.used_percent),
                  seen.insert(row.family).inserted else { return nil }
            return ClaudeAdditionalLimit(family: row.family, percent: row.used_percent)
        }
    }

    struct PingReadiness {
        let accountScope: UUID
        let usage: ClaudeUsage
    }

    static func pingReadiness() async throws -> PingReadiness {
        guard let parser = Bundle.main.path(forResource: "ais-claude-usage", ofType: nil),
              FileManager.default.isExecutableFile(atPath: parser) else { throw Failure.missingSupport }
        let proof = try await metadata("ping-check")
        let checked = try await CodexRustBridge.readLocalJSON(
            executable: parser, arguments: ["--ping-readiness"], stdin: JSONSerialization.data(withJSONObject: proof)
        )
        guard let rawScope = checked["account_scope"] as? String,
              let scope = UUID(uuidString: rawScope),
              let usage = checked["usage"] as? [String: Any] else { throw Failure.unavailable }
        return PingReadiness(accountScope: scope, usage: try decodeUsage(usage, now: Date()))
    }

    private static func decodeUsage(_ checked: [String: Any], now: Date) throws -> ClaudeUsage {
        let session = checked["session"] as? [String: Any]
        let weekly = checked["weekly"] as? [String: Any]
        guard session != nil || weekly != nil else { throw Failure.unavailable }
        return ClaudeUsage(planType: nil,
            sessionPercent: session?["used_percent"] as? Int,
            sessionResetsAt: parseReset(session?["reset_label"] as? String, now: now, weekly: false),
            weeklyPercent: weekly?["used_percent"] as? Int,
            weeklyResetsAt: parseReset(weekly?["reset_label"] as? String, now: now, weekly: true),
            fetchedAt: now)
    }

    /// Only unambiguous, future, provider-zone dates within the applicable
    /// window can become a countdown. A missing reset is not synthesized.
    static func parseReset(_ label: String?, now: Date, weekly: Bool) -> Date? {
        guard let label, label.hasSuffix(")"), let zoneStart = label.range(of: " (", options: .backwards),
              let zone = TimeZone(identifier: String(label[zoneStart.upperBound..<label.index(before: label.endIndex)]))
        else { return nil }
        let stamp = String(label[..<zoneStart.lowerBound])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.isLenient = false
        let parts = stamp.components(separatedBy: " at ")
        guard let finalPart = parts.last else { return nil }
        // The CLI can prefix a clock-only reset with "at". It still
        // needs an explicit clock and provider time zone; never guess.
        let clock = parts.count == 1 && finalPart.hasPrefix("at ")
            ? String(finalPart.dropFirst(3)) : finalPart
        let timeFormat = clock.contains(":") ? "h:mma" : "ha"
        let maxInterval: TimeInterval = weekly ? 7 * 86_400 + 3_600 : 5 * 3_600 + 120
        if parts.count == 2 {
            let year = calendar.component(.year, from: now)
            formatter.dateFormat = "yyyy MMM d 'at' " + timeFormat
            return [year, year + 1].compactMap { formatter.date(from: "\($0) " + stamp) }
                .first { $0 > now && $0.timeIntervalSince(now) <= maxInterval }
        }
        guard parts.count == 1, !weekly else { return nil }
        formatter.dateFormat = timeFormat
        guard let parsed = formatter.date(from: clock) else { return nil }
        let target = calendar.dateComponents([.hour, .minute], from: parsed)
        guard let next = calendar.nextDate(after: now, matching: target, matchingPolicy: .strict),
              next.timeIntervalSince(now) <= maxInterval else { return nil }
        return next
    }

    static func models() async -> [ClaudeObservedModel]? {
        guard let object = try? await metadata("models"), object["schema"] as? Int == 1,
              let rows = object["models"] as? [[String: Any]], (1...256).contains(rows.count) else { return nil }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let slug = row["choice"] as? String, !slug.isEmpty,
                  let title = row["name"] as? String, !title.isEmpty,
                  let effort = row["effort"] as? [String],
                  Set(effort).isSubset(of: ClaudeModelCatalog.documentedEfforts),
                  seen.insert(slug).inserted else { return nil }
            return ClaudeObservedModel(slug: slug, title: title, description: "",
                resolvedModel: row["id"] as? String, effortIDs: effort,
                effortSupportKnown: !effort.isEmpty, supportsAdaptiveThinking: nil,
                supportsFastMode: nil, supportsAutoMode: nil)
        }
    }
}
