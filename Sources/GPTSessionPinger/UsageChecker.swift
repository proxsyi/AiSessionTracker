import Foundation

enum GPTUsageScope: String, Equatable {
    case chatGPTModel
    case chatGPTFeature
    case codex
    case workspace
}

struct GPTUsageTrack: Identifiable, Equatable {
    var id: String
    var scope: GPTUsageScope
    var title: String
    var usedPercent: Int?
    /// Exact provider-reported used percentage with fraction
    /// preserved, when the source provides one (app-server path).
    /// `usedPercent` stays the Int display value; nil for web tracks.
    var usedPercentFraction: Double? = nil
    var remaining: Int?
    var limit: Int?
    var resetsAt: Date?
    var windowSeconds: Int?
    var isBlocked: Bool
    var modelSlug: String?
    var valueText: String? = nil

    var remainingText: String? {
        if let remaining, let limit { return "\(remaining) of \(limit) remaining" }
        if let remaining { return "\(remaining) remaining" }
        return nil
    }

    /// Stable Settings/alert identity. Server payload ordering and the
    /// primary/secondary label may change, while the actual usage scope does
    /// not. Keeping this stable prevents visibility toggles from resetting.
    var preferenceID: String {
        if id.hasPrefix("codex-") {
            if windowSeconds == 604_800 { return "codex-weekly" }
            if windowSeconds == 18_000 { return "codex-rolling-5h" }
            if let windowSeconds { return "codex-window-\(windowSeconds)" }
        }
        if id.hasPrefix("code-review-") {
            if windowSeconds == 604_800 { return "code-review-weekly" }
            if windowSeconds == 18_000 { return "code-review-rolling-5h" }
            if let windowSeconds { return "code-review-window-\(windowSeconds)" }
            return "code-review"
        }
        if id.hasPrefix("model-") { return id }
        return id
    }

    var isCodexTrack: Bool {
        scope == .codex || scope == .workspace
    }
}

struct GPTUsage: Equatable {
    var tracks: [GPTUsageTrack]
    var blockedFeatures: [String]
    var planType: String?
    var fetchedAt: Date
    var sourceWarnings: [String] = []

    var rollingFiveHourTrack: GPTUsageTrack? {
        tracks.first { $0.id.hasPrefix("codex-") && $0.windowSeconds == 18_000 }
    }
    var weeklyTrack: GPTUsageTrack? {
        tracks.first { $0.id.hasPrefix("codex-") && $0.windowSeconds == 604_800 }
    }
    var rollingFiveHourPercent: Int? { rollingFiveHourTrack?.usedPercent }
    var rollingFiveHourResetsAt: Date? { rollingFiveHourTrack?.resetsAt }
    var weeklyPercent: Int? { weeklyTrack?.usedPercent }
    var weeklyResetsAt: Date? { weeklyTrack?.resetsAt }

    /// Only Codex's own rolling and weekly windows suppress Codex pings.
    /// Code review, workspace spend controls, and ChatGPT models are separate.
    var blocksCodexPing: Bool {
        [rollingFiveHourTrack, weeklyTrack].compactMap { $0 }
            .contains { $0.isBlocked || $0.usedPercent.map { $0 >= 100 } == true }
    }

    func exhaustedChatGPTTrack(for model: String) -> GPTUsageTrack? {
        tracks.first { track in
            guard track.scope == .chatGPTModel else { return false }
            let accountLimit = track.id == "chatgpt-message-usage" && track.modelSlug == nil
            let modelLimit = track.modelSlug?.caseInsensitiveCompare(model) == .orderedSame
            return (accountLimit || modelLimit)
                && (track.isBlocked || track.usedPercent.map { $0 >= 100 } == true)
        }
    }

}

struct GPTServiceStatus: Equatable {
    enum Level: Equatable { case operational, degraded, outage }
    var level: Level
    var message: String
    var checkedAt: Date
    var operational: Bool { level == .operational }
}

enum UsageError: Error, LocalizedError {
    case missingCredentials, sessionExpired, network(URLError), serverError(Int), unexpectedResponse
    var errorDescription: String? {
        switch self {
        case .missingCredentials: return "Sign in with ChatGPT in Settings to see account details."
        case .sessionExpired: return "Your ChatGPT session expired. Sign in again from Settings."
        case .network(let error): return "Network error while checking ChatGPT: \(error.localizedDescription)"
        case .serverError(let code): return "ChatGPT returned an error (HTTP \(code))."
        case .unexpectedResponse: return "ChatGPT did not report usage data for this account."
        }
    }
}

/// Which route supplies Codex usage in `UsageChecker.fetchUsage`.
/// `.web` is the production default and remains untouched/live.
/// `.rustFixture` is an explicit test-only injection of the Rust
/// bridge against a fake app-server — live production stays
/// disabled until parity is independently proven.
enum CodexUsageRoute {
    case web
    case rustFixture(bridge: CodexRustBridge, executable: String, arguments: [String])
}

/// Reads only account data returned by ChatGPT's consumer web session. Usage
/// limits vary by plan and model; absent fields remain unavailable rather than
/// being inferred from message history.
enum UsageChecker {
    static func fetchUsage(sessionKey: String, organizationID: String, cookieHeader: String? = nil, codexRoute: CodexUsageRoute = .web) async throws -> GPTUsage {
        if case .rustFixture(let bridge, let executable, let arguments) = codexRoute {
            // Offline fixture route: existing refresh entry supplies
            // the same GPTUsageTrack shapes (IDs, titles, windows)
            // the web path and history store consume. No web
            // credentials are consulted in this mode.
            let refreshed = await refreshCodexTracksFromRustBridge(
                bridge: bridge, executable: executable, arguments: arguments)
            return GPTUsage(
                tracks: refreshed.tracks,
                blockedFeatures: [],
                planType: refreshed.planType,
                fetchedAt: Date(),
                sourceWarnings: refreshed.warning.map { [$0] } ?? []
            )
        }
        guard let cookies = cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !cookies.isEmpty else {
            throw UsageError.missingCredentials
        }
        let auth: ChatGPTAuthSession
        do {
            auth = try await ChatGPTWebSession.resolve(
                savedCredential: sessionKey,
                accountID: organizationID,
                cookieHeader: cookies
            )
        } catch {
            throw UsageError.sessionExpired
        }
        var tracks: [GPTUsageTrack] = []
        var blockedFeatures: [String] = []
        var planType = auth.planType
        var successfulSourceCount = 0
        var sawSessionFailure = false
        var sourceWarnings: [String] = []

        let agenticRequest = ChatGPTWebSession.makeBackendRequest(
            path: "/wham/usage",
            auth: auth,
            cookieHeader: cookies
        )
        switch await fetchJSONSource(agenticRequest, name: "Codex usage") {
        case .success(let object):
            successfulSourceCount += 1
            tracks.append(contentsOf: parseAgenticTracks(object))
            planType = (object["plan_type"] as? String) ?? planType
        case .sessionExpired:
            sawSessionFailure = true
        case .failed(let warning):
            sourceWarnings.append(warning)
        case .unavailable:
            break
        }

        let creditRequest = auth.accountID.flatMap { accountID in
            ChatGPTWebSession.makeBackendRequest(
                path: "/accounts/\(accountID)/remaining_balance",
                auth: auth,
                cookieHeader: cookies
            )
        }
        switch await fetchJSONSource(creditRequest, name: "Purchased credits") {
        case .success(let object):
            successfulSourceCount += 1
            if let creditTrack = parseCreditBalanceTrack(object) {
                tracks.removeAll { $0.preferenceID == creditTrack.preferenceID }
                tracks.append(creditTrack)
            }
        case .sessionExpired:
            sawSessionFailure = true
        case .failed(let warning):
            sourceWarnings.append(warning)
        case .unavailable:
            break
        }

        let initBody = try JSONSerialization.data(withJSONObject: [
            "gizmo_id": NSNull(),
            "requested_default_model": NSNull(),
            "conversation_id": NSNull(),
            "timezone_offset_min": TimeZone.current.secondsFromGMT() / -60,
            "system_hints": []
        ])
        let chatGPTRequest = ChatGPTWebSession.makeBackendRequest(
            path: "/conversation/init",
            method: "POST",
            auth: auth,
            cookieHeader: cookies,
            body: initBody
        )
        switch await fetchJSONSource(chatGPTRequest, name: "ChatGPT limits") {
        case .success(let object):
            successfulSourceCount += 1
            tracks.append(contentsOf: parseChatGPTTracks(object))
            blockedFeatures = stringArray(object["blocked_features"])
        case .sessionExpired:
            sawSessionFailure = true
        case .failed(let warning):
            sourceWarnings.append(warning)
        case .unavailable:
            break
        }

        guard successfulSourceCount > 0 else {
            if sawSessionFailure { throw UsageError.sessionExpired }
            throw UsageError.unexpectedResponse
        }
        return GPTUsage(
            tracks: deduplicated(tracks),
            blockedFeatures: blockedFeatures,
            planType: planType,
            fetchedAt: Date(),
            sourceWarnings: sourceWarnings
        )
    }

    /// Injectable Codex usage-refresh entry point backed by the Rust
    /// transport bridge. Production does NOT call this yet (the web
    /// session path in `fetchUsage` remains authoritative under the
    /// default `.web` route); the explicit `.rustFixture` route and
    /// tests inject a bridge pointed at `ais-codex-transport` + a
    /// fake app-server. Failure is a warning string, matching the
    /// existing per-source partial-failure behavior — never a throw
    /// that could blank the other sources.
    ///
    /// Positive subscription proof is required before any track is
    /// eligible: the helper output must carry a `verifiedAccount`
    /// sibling (Rust proved `account/read` ChatGPT subscription
    /// auth before reading rate limits) with a known non-`unknown`
    /// plan and `usageBasedBilling == false`. Absent/malformed proof
    /// or usage-based billing yields no tracks and a fixed warning;
    /// identity, window inclusion, and per-model billing remain
    /// distinct layers (billing is proven separately in the picker).
    static func refreshCodexTracksFromRustBridge(
        bridge: CodexRustBridge,
        executable: String,
        arguments: [String] = []
    ) async -> (tracks: [GPTUsageTrack], warning: String?, planType: String?) {
        do {
            let object = try await bridge.fetchRateLimitsJSON(executable: executable, arguments: arguments)
            guard let proof = verifiedAccountProof(in: object) else {
                return ([], "Codex usage could not be verified as a ChatGPT subscription.", nil)
            }
            guard !proof.usageBasedBilling else {
                return ([], "Codex usage is on usage-based billing, not an included subscription.", nil)
            }
            let tracks = codexTracks(fromAppServerRateLimits: object)
            return (tracks, tracks.isEmpty ? "Codex usage returned no windows." : nil, proof.planType)
        } catch {
            return ([], "Codex usage could not be refreshed: \(error.localizedDescription)", nil)
        }
    }

    /// Injectable Codex catalog refresh backed by the Rust bridge
    /// `--models` mode. Returns selectable options (provider-hidden
    /// excluded, billing `.unknown` for every row) or nil when the
    /// helper fails, the subscription proof is absent/wrong, billing
    /// is usage-based, or pagination is malformed/truncated/cyclic
    /// — callers keep their existing list in every nil case.
    static func refreshCodexCatalogFromRustBridge(
        bridge: CodexRustBridge,
        executable: String,
        arguments: [String] = []
    ) async -> [ChatGPTModelOption]? {
        do {
            let object = try await bridge.fetchModelCatalogJSON(executable: executable, arguments: arguments)
            guard let proof = verifiedAccountProof(in: object), !proof.usageBasedBilling else {
                return nil
            }
            guard let catalog = object["catalog"] as? [String: Any] else { return nil }
            return ChatGPTModelCatalog.decodeCodexCatalogResult(catalog)
        } catch {
            return nil
        }
    }

    /// Injectable Codex allowance refresh backed by the Rust bridge
    /// `--allowance` mode. Not yet called by any production refresh
    /// or ping path (see `CodexRustBridge.fetchAllowance`); exercised
    /// by tests/fixtures only until feature parity is proven.
    ///
    /// Returns observations only for a bound snapshot whose
    /// response-reported account matches `expectedAccountScope`.
    /// Session-only readings, a scope mismatch, a helper failure,
    /// or malformed output all return `nil` — callers must leave any
    /// previously verified allowance untouched rather than treat
    /// `nil` as zero remaining.
    static func refreshCodexAllowanceFromRustBridge(
        bridge: CodexRustBridge,
        executable: String,
        expectedAccountScope: String,
        timeoutSecs: Int = 15,
        arguments: [String] = []
    ) async -> [CodexAllowanceReading]? {
        do {
            let object = try await bridge.fetchAllowance(
                executable: executable,
                expectedAccountScope: expectedAccountScope,
                timeoutSecs: timeoutSecs,
                arguments: arguments)
            return CodexAllowanceEnvelopeDecoder.boundObservations(
                object, expectedAccountScope: expectedAccountScope)
        } catch {
            return nil
        }
    }

    /// Pure mapping from bound allowance readings to the same Codex
    /// rolling/weekly track shape the `.web` route produces, so a
    /// future switch cannot change displayed values or format.
    /// Mirrors `parseRateLimitGroup`: used percent is rounded and
    /// clamped like the web path, a window at 100% used is blocked,
    /// and an omitted reset stays `nil`. Only the windows actually
    /// reported are returned — nothing is synthesized. Not called by
    /// any production path; see docs/FEATURE_PARITY.md for what the
    /// readings cannot supply (credits, code review, spend control,
    /// plan type, an explicit limit-reached flag).
    static func codexTracks(fromAllowance readings: [CodexAllowanceReading]) -> [GPTUsageTrack] {
        let layout: [(window: String, key: String, seconds: Int)] = [
            ("session", "primary", 18_000),
            ("weekly", "secondary", 604_800),
        ]
        return layout.compactMap { entry in
            guard let reading = readings.first(where: { $0.window == entry.window }) else { return nil }
            let used = 100 - reading.remainingPercent
            return GPTUsageTrack(
                id: "codex-\(entry.key)-\(entry.seconds)",
                scope: .codex,
                title: usageWindowTitle(prefix: "Codex / agentic", seconds: entry.seconds),
                usedPercent: clampedPercent(used),
                remaining: nil,
                limit: nil,
                resetsAt: reading.resetsAtUnix.flatMap { $0 >= 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil },
                windowSeconds: entry.seconds,
                isBlocked: used >= 100,
                modelSlug: nil
            )
        }
    }

    /// Validate the helper's `verifiedAccount` sibling proof summary
    /// (plan type + usage-based flag only; never email/account PII).
    /// Fail closed on absent, mistyped, blank, or `unknown` plan.
    private static func verifiedAccountProof(in object: [String: Any]) -> (planType: String, usageBasedBilling: Bool)? {
        guard let proof = object["verifiedAccount"] as? [String: Any],
              let planType = proof["planType"] as? String,
              !planType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              planType != "unknown",
              let rawFlag = proof["usageBasedBilling"] as? NSNumber,
              CFGetTypeID(rawFlag) == CFBooleanGetTypeID() else {
            return nil
        }
        return (planType, rawFlag.boolValue)
    }

    /// Convert an app-server `account/rateLimits/read` result
    /// (`rateLimits.primary/secondary` camelCase) into track shapes.
    ///
    /// Validation is strict — invalid windows are SKIPPED, never
    /// clamped, rounded into validity, or guessed:
    /// - `windowDurationMins` must be exactly 300 (5h session) or
    ///   10080 (weekly); anything else (missing, fraction, other) is
    ///   an unidentified/metered window and is dropped. Seconds come
    ///   from a fixed table, never untrusted multiplication.
    /// - `usedPercent` must be a finite JSON number in 0...100
    ///   (bools/strings rejected). Fractions are preserved in
    ///   `usedPercentFraction`; genuine 0 stays 0. Out-of-range is
    ///   dropped, not clamped to a reliable-looking 0/100.
    /// - `resetsAt` must be a finite non-negative epoch, else nil.
    static func codexTracks(fromAppServerRateLimits object: [String: Any]) -> [GPTUsageTrack] {
        guard let rateLimits = object["rateLimits"] as? [String: Any] else { return [] }
        return ["primary", "secondary"].compactMap { key in
            guard let window = rateLimits[key] as? [String: Any],
                  let seconds = validatedWindowSeconds(window["windowDurationMins"]),
                  let used = finiteJSONNumber(window["usedPercent"]),
                  (0.0...100.0).contains(used) else {
                return nil
            }
            let resetsAt = finiteJSONNumber(window["resetsAt"]).flatMap { $0 >= 0 ? Date(timeIntervalSince1970: $0) : nil }
            return GPTUsageTrack(
                id: "codex-\(key)-\(seconds)",
                scope: .codex,
                title: usageWindowTitle(prefix: "Codex / agentic", seconds: seconds),
                usedPercent: Int(used),
                usedPercentFraction: used,
                remaining: nil,
                limit: nil,
                resetsAt: resetsAt,
                windowSeconds: seconds,
                isBlocked: used >= 100,
                modelSlug: nil
            )
        }
    }

    /// Finite JSON number, or nil. Booleans (NSNumber-bridged) and
    /// non-numeric types are rejected; NaN/infinity cannot pass.
    private static func finiteJSONNumber(_ value: Any?) -> Double? {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// Only the two provider-known windows, via a fixed table.
    private static func validatedWindowSeconds(_ minutes: Any?) -> Int? {
        guard let minutes = finiteJSONNumber(minutes) else { return nil }
        switch minutes {
        case 300: return 18_000
        case 10080: return 604_800
        default: return nil
        }
    }

    static func fetchServiceStatus() async -> GPTServiceStatus? {
        guard let url = URL(string: "https://status.openai.com/api/v2/status.json") else { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = object["status"] as? [String: Any], let indicator = status["indicator"] as? String else { return nil }
        let level: GPTServiceStatus.Level
        switch indicator.lowercased() { case "none": level = .operational; case "minor": level = .degraded; default: level = .outage }
        let description = status["description"] as? String
        let message: String
        switch level {
        case .operational: message = "All OpenAI services operational"
        case .degraded: message = description ?? "OpenAI is reporting degraded performance"
        case .outage: message = description ?? "OpenAI is reporting a service outage"
        }
        return GPTServiceStatus(level: level, message: message, checkedAt: Date())
    }

    private static func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await URLSession.shared.data(for: request) }
        catch let error as URLError { throw UsageError.network(error) }
        catch { throw UsageError.unexpectedResponse }
    }

    private enum JSONSourceResult {
        case success([String: Any])
        case unavailable
        case sessionExpired
        case failed(String)
    }

    private static func fetchJSONSource(_ request: URLRequest?, name: String) async -> JSONSourceResult {
        guard let request else { return .unavailable }
        do {
            let (data, response) = try await perform(request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("\(name) returned an invalid response.")
            }
            if [401, 403].contains(http.statusCode) { return .sessionExpired }
            if [400, 404].contains(http.statusCode) { return .unavailable }
            guard (200...299).contains(http.statusCode) else {
                return .failed("\(name) failed with HTTP \(http.statusCode).")
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failed("\(name) returned unreadable data.")
            }
            return .success(object)
        } catch {
            return .failed("\(name) could not be refreshed: \(error.localizedDescription)")
        }
    }

    static func parseAgenticTracks(_ object: [String: Any]) -> [GPTUsageTrack] {
        var tracks: [GPTUsageTrack] = []
        if let rateLimit = object["rate_limit"] as? [String: Any] {
            tracks.append(contentsOf: parseRateLimitGroup(rateLimit, idPrefix: "codex", titlePrefix: "Codex / agentic"))
        }
        if let rateLimit = object["code_review_rate_limit"] as? [String: Any] {
            tracks.append(contentsOf: parseRateLimitGroup(rateLimit, idPrefix: "code-review", titlePrefix: "Code review"))
        }
        if let credits = object["credits"] as? [String: Any] {
            let unlimited = credits["unlimited"] as? Bool == true
            let balance = numeric(credits["balance"])
            tracks.append(GPTUsageTrack(
                id: "codex-credits",
                scope: .codex,
                title: "Purchased credits",
                usedPercent: nil,
                remaining: nil,
                limit: nil,
                resetsAt: nil,
                windowSeconds: nil,
                // A zero add-on balance does not block included plan usage.
                // Present it as an exact balance, not an account failure.
                isBlocked: false,
                modelSlug: nil,
                valueText: unlimited ? "Unlimited" : balance.map { "\(usd($0 / creditsPerUSD)) remaining" }
            ))
        }
        if let spendControl = object["spend_control"] as? [String: Any],
           let reached = spendControl["reached"] as? Bool {
            tracks.append(GPTUsageTrack(
                id: "workspace-spend-control",
                scope: .workspace,
                title: "Workspace spend control",
                usedPercent: nil,
                remaining: nil,
                limit: nil,
                resetsAt: resetDate(spendControl),
                windowSeconds: integer(spendControl["limit_window_seconds"] ?? spendControl["window_seconds"]),
                isBlocked: reached,
                modelSlug: nil,
                valueText: reached ? "Limit reached" : "Available"
            ))
        }
        return tracks
    }

    /// ChatGPT reports credit grants separately from Codex usage. Summing the
    /// server-provided grant and remaining amounts gives an exact denominator
    /// for the bar instead of guessing one from the current balance.
    static func parseCreditBalanceTrack(_ object: [String: Any]) -> GPTUsageTrack? {
        let details = (object["expiring_balance_details"] as? [[String: Any]]) ?? []
        let granted = details.compactMap { numeric($0["amount_granted"]) }.reduce(0, +)
        let detailedRemaining = details.compactMap { numeric($0["amount_remaining"]) }.reduce(0, +)
        guard let topLevelRemaining = numeric(object["balance"]), topLevelRemaining >= 0 else { return nil }
        let remaining = details.isEmpty ? topLevelRemaining : detailedRemaining
        let reset = details.compactMap { date($0["expiry_date"]) }.min()
        let total = granted > 0 ? granted : nil
        let percent = total.map { clampedPercent((1 - remaining / $0) * 100) }
        let valueText: String
        if let total {
            valueText = "\(usd(remaining / creditsPerUSD)) / \(usd(total / creditsPerUSD)) left"
        } else {
            valueText = "\(usd(remaining / creditsPerUSD)) remaining"
        }
        return GPTUsageTrack(
            id: "codex-credits",
            scope: .codex,
            title: "Purchased credits",
            usedPercent: percent,
            remaining: nil,
            limit: nil,
            resetsAt: reset,
            windowSeconds: nil,
            isBlocked: false,
            modelSlug: nil,
            valueText: valueText
        )
    }

    private static func parseRateLimitGroup(
        _ rateLimit: [String: Any],
        idPrefix: String,
        titlePrefix: String
    ) -> [GPTUsageTrack] {
        let preferredOrder = ["primary_window", "secondary_window"]
        let windowKeys = rateLimit.keys
            .filter { $0.hasSuffix("_window") && rateLimit[$0] is [String: Any] }
            .sorted { left, right in
                let leftIndex = preferredOrder.firstIndex(of: left) ?? preferredOrder.count
                let rightIndex = preferredOrder.firstIndex(of: right) ?? preferredOrder.count
                return leftIndex == rightIndex ? left < right : leftIndex < rightIndex
            }

        return windowKeys.compactMap { key in
            let name = String(key.dropLast("_window".count))
            let value = rateLimit[key]
            guard let dictionary = value as? [String: Any],
                  let percent = numeric(dictionary["used_percent"] ?? dictionary["usage_percentage"] ?? dictionary["percent"]) else {
                return nil
            }
            let seconds = windowSeconds(dictionary)
            return GPTUsageTrack(
                id: "\(idPrefix)-\(name)-\(seconds ?? 0)",
                scope: .codex,
                title: usageWindowTitle(prefix: titlePrefix, seconds: seconds),
                usedPercent: clampedPercent(percent),
                remaining: nil,
                limit: nil,
                resetsAt: resetDate(dictionary),
                windowSeconds: seconds,
                isBlocked: (rateLimit["limit_reached"] as? Bool) == true || percent >= 100,
                modelSlug: nil
            )
        }
    }

    static func parseChatGPTTracks(_ object: [String: Any], observedAt: Date? = nil) -> [GPTUsageTrack] {
        var tracks: [GPTUsageTrack] = []
        for (dictionaryKey, limitObject) in dictionaryEntries(object["limits_progress"]) {
            guard let feature = string(limitObject["feature_name"] ?? limitObject["name"] ?? limitObject["feature"])
                ?? dictionaryKey else { continue }
            let normalizedFeature = normalizedFeatureID(feature)
            let remaining = integer(limitObject["remaining"] ?? limitObject["remaining_count"])
            let total = integer(limitObject["limit"] ?? limitObject["total"] ?? limitObject["max"])
            tracks.append(GPTUsageTrack(
                id: "feature-\(normalizedFeature)",
                scope: .chatGPTFeature,
                title: featureTitle(feature),
                usedPercent: usedPercent(remaining: remaining, limit: total, explicit: limitObject),
                remaining: remaining,
                limit: total,
                resetsAt: resetDate(limitObject, observedAt: observedAt),
                windowSeconds: integer(limitObject["limit_window_seconds"] ?? limitObject["window_seconds"]),
                isBlocked: (limitObject["blocked"] as? Bool) == true || remaining == 0,
                modelSlug: nil
            ))
        }

        if let messageTrack = parseGlobalMessageTrack(object, observedAt: observedAt) {
            tracks.append(messageTrack)
        }

        for (dictionaryKey, limitObject) in dictionaryEntries(object["model_limits"]) {
            guard let slug = string(limitObject["model_slug"] ?? limitObject["slug"] ?? limitObject["model"])
                ?? dictionaryKey else { continue }
            let remaining = integer(limitObject["remaining"] ?? limitObject["remaining_messages"] ?? limitObject["messages_remaining"])
            let total = integer(limitObject["limit"] ?? limitObject["message_limit"] ?? limitObject["max_messages"])
            tracks.append(GPTUsageTrack(
                id: "model-\(slug.lowercased())",
                scope: .chatGPTModel,
                title: "\(displayModelName(slug)) messages",
                usedPercent: usedPercent(remaining: remaining, limit: total, explicit: limitObject),
                remaining: remaining,
                limit: total,
                resetsAt: resetDate(limitObject, observedAt: observedAt),
                windowSeconds: integer(limitObject["limit_window_seconds"] ?? limitObject["window_seconds"]),
                isBlocked: (limitObject["blocked"] as? Bool) == true
                    || (limitObject["limit_reached"] as? Bool) == true
                    || remaining == 0,
                modelSlug: slug
            ))
        }
        return tracks
    }

    /// Some ChatGPT plans expose one account-wide message allowance rather
    /// than model-specific rows. Only display it when the server supplies an
    /// explicit percentage or enough remaining/limit values to calculate one.
    private static func parseGlobalMessageTrack(_ object: [String: Any], observedAt: Date?) -> GPTUsageTrack? {
        let nestedKeys = ["message_usage", "messages_usage", "message_limit", "message_limits"]
        var candidates = nestedKeys.compactMap { object[$0] as? [String: Any] }
        let hasRootMessageValues = [
            "messages_remaining", "remaining_messages", "message_limit",
            "max_messages", "message_usage_percent"
        ].contains { object[$0] != nil }
        if hasRootMessageValues { candidates.append(object) }

        for value in candidates {
            let remaining = integer(value["remaining"] ?? value["remaining_messages"] ?? value["messages_remaining"])
            let total = integer(value["limit"] ?? value["message_limit"] ?? value["max_messages"] ?? value["total"])
            let explicit = numeric(value["message_usage_percent"] ?? value["used_percent"] ?? value["usage_percentage"] ?? value["percent"])
            let percent = explicit.map(clampedPercent)
                ?? usedPercent(remaining: remaining, limit: total, explicit: value)
            guard percent != nil || remaining != nil else { continue }
            return GPTUsageTrack(
                id: "chatgpt-message-usage",
                scope: .chatGPTModel,
                title: "All ChatGPT messages",
                usedPercent: percent,
                remaining: remaining,
                limit: total,
                resetsAt: resetDate(value, observedAt: observedAt),
                windowSeconds: integer(value["limit_window_seconds"] ?? value["window_seconds"]),
                isBlocked: (value["blocked"] as? Bool) == true
                    || (value["limit_reached"] as? Bool) == true
                    || remaining == 0,
                modelSlug: nil
            )
        }
        return nil
    }

    /// ChatGPT has shipped both array-shaped and slug-keyed limit payloads.
    /// Normalize both forms so plan and backend rollouts do not hide counters.
    private static func dictionaryEntries(_ value: Any?) -> [(String?, [String: Any])] {
        if let array = value as? [[String: Any]] {
            return array.map { (nil, $0) }
        }
        guard let dictionary = value as? [String: Any] else { return [] }
        let nested = dictionary.compactMap { key, value -> (String?, [String: Any])? in
            guard let value = value as? [String: Any] else { return nil }
            return (key, value)
        }
        if !nested.isEmpty { return nested.sorted { ($0.0 ?? "") < ($1.0 ?? "") } }
        return [(nil, dictionary)]
    }

    private static func windowSeconds(_ value: Any?) -> Int? {
        guard let dictionary = value as? [String: Any],
              let seconds = numeric(dictionary["limit_window_seconds"] ?? dictionary["window_seconds"]) else {
            return nil
        }
        return safeInteger(seconds, rounding: .towardZero)
    }

    private static func numeric(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let string = value as? String, let number = Double(string), number.isFinite {
            return number
        }
        return nil
    }

    private static let creditsPerUSD = 25.0

    private static func usd(_ value: Double) -> String {
        String(format: "$%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func safeInteger(_ value: Double, rounding rule: FloatingPointRoundingRule) -> Int? {
        let rounded = value.rounded(rule)
        guard rounded >= Double(Int.min), rounded < Double(Int.max) else { return nil }
        return Int(rounded)
    }

    private static func clampedPercent(_ value: Double) -> Int {
        let clamped = min(100.0, max(0.0, value.rounded()))
        return Int(clamped)
    }

    private static func date(_ value: Any?) -> Date? {
        if let epoch = numeric(value) {
            return Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
        }
        if let text = value as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        return nil
    }

    /// Backends have used `reset_after` for both an absolute ISO timestamp
    /// and a relative number of seconds. Keep the two meanings distinct so a
    /// duration never turns into a date near 1970.
    private static func resetDate(_ object: [String: Any], observedAt: Date? = nil) -> Date? {
        if let absolute = object["reset_at"] ?? object["resets_at"] ?? object["reset_time"] {
            return date(absolute)
        }
        guard let after = object["reset_after"] ?? object["reset_after_seconds"] else { return nil }
        if let seconds = numeric(after), seconds >= 0, seconds < 10_000_000 {
            return (observedAt ?? Date()).addingTimeInterval(seconds)
        }
        return date(after)
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = numeric(value) else { return nil }
        return safeInteger(number, rounding: .toNearestOrAwayFromZero)
    }
    private static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private static func stringArray(_ value: Any?) -> [String] {
        (value as? [Any])?.compactMap { item in
            string(item) ?? string((item as? [String: Any])?["feature_name"])
        } ?? []
    }
    private static func usedPercent(remaining: Int?, limit: Int?, explicit: [String: Any]) -> Int? {
        if let value = numeric(explicit["used_percent"] ?? explicit["usage_percentage"] ?? explicit["percent"]) {
            return clampedPercent(value)
        }
        guard let remaining, let limit, limit > 0 else { return nil }
        if remaining <= 0 { return 100 }
        if remaining >= limit { return 0 }
        return clampedPercent(Double(limit - remaining) / Double(limit) * 100)
    }
    private static func deduplicated(_ tracks: [GPTUsageTrack]) -> [GPTUsageTrack] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.id).inserted }
    }
    private static func usageWindowTitle(prefix: String, seconds: Int?) -> String {
        switch seconds {
        case 18_000: return "\(prefix) (5 hour)"
        case 604_800: return "\(prefix) (7 day)"
        case 2_592_000: return "\(prefix) (30 day)"
        case let seconds?: return "\(prefix) (\(durationLabel(seconds)))"
        case nil: return prefix
        }
    }
    private static func durationLabel(_ seconds: Int) -> String {
        if seconds % 604_800 == 0 { return "\(seconds / 604_800) day" }
        if seconds % 3_600 == 0 { return "\(seconds / 3_600) hour" }
        return "\(seconds / 60) min"
    }
    private static func featureTitle(_ raw: String) -> String {
        let known = [
            "deep_research": "Deep research",
            "image_gen": "Image generation",
            "file_upload": "File uploads",
            "paste_text_to_file": "Paste to file",
            "odyssey": "Agent mode",
            "voice": "Voice"
        ]
        return known[raw.lowercased()] ?? raw.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func normalizedFeatureID(_ raw: String) -> String {
        let normalized = raw.lowercased().replacingOccurrences(of: "_", with: "-")
        let aliases = [
            "deep-research": "deep-research",
            "image-gen": "image-generation",
            "image-generation": "image-generation",
            "file-upload": "file-uploads",
            "file-uploads": "file-uploads",
            "file-storage": "file-storage",
            "paste-text-to-file": "paste-to-file",
            "paste-to-file": "paste-to-file",
            "video": "video-screenshare",
            "screenshare": "video-screenshare",
            "screen-share": "video-screenshare",
            "scheduled-tasks": "scheduled-tasks",
            "tasks": "scheduled-tasks"
        ]
        return aliases[normalized] ?? normalized
    }
    private static func displayModelName(_ slug: String) -> String {
        slug.replacingOccurrences(of: "-", with: " ").uppercased()
    }

}
