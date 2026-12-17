import Foundation
import XCTest
@testable import CombinedSessionTracker
import TrackerDesignSystem

/// Offline Claude scheduled-ping slice: the real Rust `--plan`
/// helper decides from a synthetic Claude Code status-line payload
/// (parsed by the Rust `claude` adapter), an injected fixture
/// sender "delivers" at most once. No provider calls, no prompts,
/// no credentials, no notifications, no timers, no real history —
/// every injected path fails closed to local fixtures.
@MainActor
final class ClaudeScheduledPingTests: XCTestCase {
    private final class Spy {
        var sends: [(model: String, effort: String, message: String, conversationID: String)] = []
        var notifications: [String] = []
        var plans: [String] = []
        var sendError: Error?
    }

    private var helperPath: String {
        if let override = ProcessInfo.processInfo.environment["AIS_CODEX_TRANSPORT_BIN"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let source = URL(fileURLWithPath: #filePath)
        return source
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("RustCore/target/release/ais-codex-transport")
            .path
    }

    private var helperAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: helperPath)
    }

    private func fixtureUsage(sessionUsed: Int, weeklyUsed: Int) -> ClaudeUsage {
        let now = Date()
        return ClaudeUsage(
            planType: "fixture-plan",
            sessionPercent: sessionUsed,
            sessionResetsAt: now.addingTimeInterval(18_000),
            weeklyPercent: weeklyUsed,
            weeklyResetsAt: now.addingTimeInterval(604_800),
            fetchedAt: now
        )
    }

    /// Decision provider backed by the real Rust helper in `--plan`
    /// mode. Quotas come exclusively from the synthetic status-line
    /// JSON parsed by the Rust `claude` adapter — no Swift-side
    /// window mapping. The Claude completion route carries model
    /// only, so the catalog effort support is known-empty (no-knob).
    private func rustDecisionProvider(
        spy: Spy, billing: String
    ) -> AppState.ScheduledDecisionProvider {
        let helper = helperPath
        return { usage, model, _ in
            guard let usage,
                  let sessionPercent = usage.sessionPercent,
                  let weeklyPercent = usage.weeklyPercent,
                  let sessionReset = usage.sessionResetsAt,
                  let weeklyReset = usage.weeklyResetsAt else {
                spy.plans.append("plannerFailure")
                return .cannotSend("fixture planner unavailable")
            }
            let statusLine: [String: Any] = [
                "model": ["id": model],
                "rate_limits": [
                    "five_hour": [
                        "used_percentage": Double(sessionPercent),
                        "resets_at": Int(sessionReset.timeIntervalSince1970),
                    ],
                    "seven_day": [
                        "used_percentage": Double(weeklyPercent),
                        "resets_at": Int(weeklyReset.timeIntervalSince1970),
                    ],
                    "spend_limit": ["used_percentage": 0.0],
                ] as [String: Any],
            ]
            guard let statusLineData = try? JSONSerialization.data(withJSONObject: statusLine),
                  let statusLineJson = String(data: statusLineData, encoding: .utf8) else {
                spy.plans.append("plannerFailure")
                return .cannotSend("fixture planner unavailable")
            }
            let input: [String: Any] = [
                "provider": "claude",
                "nowUnix": Int(Date().timeIntervalSince1970),
                "claudeStatusLineObservedAtUnix": Int(usage.fetchedAt.timeIntervalSince1970),
                "maxAgeSecs": 300,
                "claudeStatusLineJson": statusLineJson,
                "route": "claude-dedicated-chat",
                "catalog": [[
                    "slug": model,
                    "title": model,
                    "route": "claude-dedicated-chat",
                    "effortSupport": ["kind": "known", "efforts": [String]()] as [String: Any],
                    "usesReasoning": false,
                    "evidence": ["kind": "verifiedWeight", "value": 1.0],
                    "billing": billing,
                ] as [String: Any]],
                "pinned": ["slug": model, "effort": NSNull()] as [String: Any],
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: input),
                  let output = Self.runPlanHelper(helper: helper, input: data),
                  let kind = output["kind"] as? String else {
                spy.plans.append("plannerFailure")
                return .cannotSend("fixture planner unavailable")
            }
            spy.plans.append(kind)
            switch kind {
            case "send":
                return .send(model: output["slug"] as? String ?? "", effort: output["effort"] as? String)
            case "skipQuotaExhausted":
                return .skipQuotaExhausted
            default:
                return .cannotSend("No verified pinned model is available for scheduled Claude ping.")
            }
        }
    }

    private static func runPlanHelper(helper: String, input: Data) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["--plan"]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
            stdin.fileHandleForWriting.write(input)
            try? stdin.fileHandleForWriting.close()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func makeAppState(usage: ClaudeUsage, spy: Spy, billing: String = "included", omitSender: Bool = false, omitDecisionProvider: Bool = false) throws -> AppState {
        let suiteName = "ais-claude-sched-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-claude-sched-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        // Existing dedicated Claude chat identity + pinned model
        // (stable preference keys). Scheduled pings/wake stay off in
        // the fixture suite: no timers, no wake-helper contact.
        defaults.set("fixture-claude-dedicated-chat", forKey: "conversationID")
        defaults.set("fixture-claude-pin", forKey: "model")
        defaults.set(false, forKey: "scheduledPingsEnabled")
        defaults.set(false, forKey: "enableScheduledWake")

        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        let stats = StatsStore(fileURL: tempDir.appendingPathComponent("history.json"))
        let weeklyHistory = TrackerWeeklyHistoryStore(
            storageFolder: "ClaudeScheduledPingTests",
            fileURL: tempDir.appendingPathComponent("usage-history.json")
        )
        return AppState(
            settings: settings,
            stats: stats,
            updatesEnabled: false,
            weeklyHistory: weeklyHistory,
            scheduledDecisionProvider: omitDecisionProvider ? nil : rustDecisionProvider(spy: spy, billing: billing),
            fixturePingSender: omitSender ? nil : { model, effort, message, conversationID in
                spy.sends.append((model, effort, message, conversationID))
                if let error = spy.sendError { throw error }
                return AppState.FixtureSendOutcome(conversationID: conversationID, matchedExpected: true)
            },
            notificationHandler: { identifier, _, _ in spy.notifications.append(identifier) },
            usageRefreshOverride: { usage }
        )
    }

    func testPartialFixtureCannotFallThroughToLivePath() async throws {
        let spy = Spy()
        let state = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 50),
                                     spy: spy, omitSender: true)
        let sent = await state.sendScheduledPingForTesting()
        XCTAssertFalse(sent)
        XCTAssertEqual(state.lastError, "Claude scheduled ping fixture is not configured for this attempt.")
        XCTAssertTrue(spy.sends.isEmpty)
        XCTAssertTrue(spy.notifications.isEmpty)
        XCTAssertTrue(state.stats.records.isEmpty)
    }

    func testExhaustedFiveHourStatusLineSkipsSilently() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 10), spy: spy)

        let attempted = await appState.sendScheduledPingForTesting()

        XCTAssertFalse(attempted)
        XCTAssertEqual(spy.plans, ["skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        XCTAssertEqual(appState.stats.records.count, 1, "quiet skip records one neutral Activity entry")
        XCTAssertEqual(appState.stats.records.first?.summary, "Skipped — limit reached")
        XCTAssertEqual(appState.stats.records.first?.isSkipped, true)
        XCTAssertEqual(appState.stats.records.first?.success, false)
        XCTAssertEqual(appState.stats.totalCount, 0, "skipped slot is not a ping attempt")
        XCTAssertEqual(appState.stats.successCount, 0)
        XCTAssertFalse(spy.notifications.contains("ping-failure"))
        XCTAssertEqual(appState.lastError, "Claude's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets.")
    }

    func testExhaustedWeeklyStatusLineSkipsSilently() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 100), spy: spy)

        let attempted = await appState.sendScheduledPingForTesting()

        XCTAssertFalse(attempted)
        XCTAssertEqual(spy.plans, ["skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        XCTAssertEqual(appState.stats.records.count, 1, "quiet skip records one neutral Activity entry")
        XCTAssertEqual(appState.stats.records.first?.summary, "Skipped — limit reached")
        XCTAssertEqual(appState.stats.records.first?.isSkipped, true)
        XCTAssertEqual(appState.stats.records.first?.success, false)
        XCTAssertEqual(appState.stats.totalCount, 0, "skipped slot is not a ping attempt")
        XCTAssertEqual(appState.stats.successCount, 0)
        XCTAssertFalse(spy.notifications.contains("ping-failure"))
    }

    /// Duplicate exhausted slots (e.g. scheduler re-fire) each record
    /// their own neutral skip — still zero sends, zero notifications,
    /// and counters never drift. A missed slot never invokes the
    /// handler, so it records nothing at all.
    func testDuplicateExhaustedSlotsRecordNeutralSkipsWithoutCounterDrift() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 100), spy: spy)

        _ = await appState.sendScheduledPingForTesting()
        _ = await appState.sendScheduledPingForTesting()

        XCTAssertEqual(spy.plans, ["skipQuotaExhausted", "skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        // Capacity keeps only the newest neutral result.
        XCTAssertEqual(appState.stats.records.count, 1)
        XCTAssertTrue(appState.stats.records.allSatisfy { $0.isSkipped && !$0.success })
        XCTAssertEqual(appState.stats.totalCount, 0)
        XCTAssertEqual(appState.stats.successCount, 0)
        XCTAssertTrue(spy.notifications.isEmpty)
    }

    /// Production-equivalent preflight classification (no decision
    /// provider injected, as shipped) is pure: confirmed exhaustion
    /// in either window separates scheduled neutral skips from
    /// manual failure feedback; unknown/sub-100 evidence proceeds.
    /// The recording/status half is covered end-to-end by the
    /// decision-branch exhausted tests above through the same
    /// shared handler.
    func testLegacyPreflightClassificationSeparatesScheduledSkipFromManualFeedback() {
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: false, sessionPercent: 100, weeklyPercent: 10), .scheduledExhaustedSkip)
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: false, sessionPercent: 10, weeklyPercent: 100), .scheduledExhaustedSkip)
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: true, sessionPercent: 100, weeklyPercent: 100), .manualExhaustedFeedback)
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: false, sessionPercent: 99, weeklyPercent: 99), .proceed)
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: false, sessionPercent: nil, weeklyPercent: nil), .proceed)
        XCTAssertEqual(ClaudeQuotaPreflight.evaluate(manual: true, sessionPercent: nil, weeklyPercent: 50), .proceed)
    }

    /// The real no-credential fixture guard is preserved: in
    /// fixture mode a scheduled attempt without the decision
    /// provider, and any manual attempt, are blocked before
    /// sending — nothing recorded, nothing sent, no notification.
    func testFixtureGuardBlocksScheduledAndManualAttemptsWithoutProvider() async throws {
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 10), spy: spy, omitDecisionProvider: true)

        _ = await appState.sendScheduledPingForTesting()

        XCTAssertEqual(appState.status, .failure)
        XCTAssertEqual(appState.lastError, "Claude scheduled ping fixture is not configured for this attempt.")
        XCTAssertTrue(appState.stats.records.isEmpty)
        XCTAssertTrue(spy.plans.isEmpty)
        XCTAssertTrue(spy.sends.isEmpty)
        XCTAssertTrue(spy.notifications.isEmpty)

        let manualResult = await appState.testConnection(configuration: AppState.PingConfiguration(
            sessionKey: "", organizationID: "", cookieHeader: "",
            model: "fixture-claude-pin", message: "fixture message"))
        XCTAssertEqual(manualResult, "Claude scheduled ping fixture is not configured for this attempt.")
        XCTAssertEqual(appState.status, .failure)
        XCTAssertTrue(appState.stats.records.isEmpty)
        XCTAssertTrue(spy.plans.isEmpty, "manual attempts never consult the decision provider")
        XCTAssertTrue(spy.sends.isEmpty)
        XCTAssertTrue(spy.notifications.isEmpty)
    }

    /// Bounded history: 50 genuine attempts plus the single newest
    /// neutral skip, so exhausted slots never evict attempts or
    /// change the counters, even across reload.
    func testSkippedRecordsNeverEvictPingAttemptsFromBoundedHistory() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-claude-history-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: fileURL) }
        let store = StatsStore(fileURL: fileURL)
        for _ in 0..<50 { store.addRecord(success: true, summary: "Got reply") }
        for _ in 0..<10 { store.addRecord(success: false, summary: "Skipped — limit reached", skipped: true) }

        // Full genuine history (50 attempts) plus the single newest
        // neutral skip: the skip stays visible as the last result
        // without evicting or counting as an attempt.
        XCTAssertEqual(store.records.count, 51)
        XCTAssertEqual(store.records.filter { $0.isSkipped }.count, 1)
        XCTAssertEqual(store.successCount, 50)
        XCTAssertEqual(store.totalCount, 50)
        XCTAssertEqual(store.lastRecord?.isSkipped, true)
        XCTAssertEqual(store.lastRecord?.summary, "Skipped — limit reached")

        // Across reload: same bounded shape reconstructed from disk.
        let reloaded = StatsStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.records.count, 51)
        XCTAssertEqual(reloaded.successCount, 50)
        XCTAssertEqual(reloaded.totalCount, 50)
        XCTAssertEqual(reloaded.lastRecord?.summary, "Skipped — limit reached")

        store.addRecord(success: false, summary: "Claude request failed")
        XCTAssertEqual(store.records.count, 51)
        XCTAssertEqual(store.records.filter { $0.isSkipped }.count, 1)
        XCTAssertEqual(store.totalCount, 50)
        XCTAssertEqual(store.successCount, 49, "oldest attempt evicts only when attempts alone exceed the bound")
        XCTAssertEqual(store.lastRecord?.summary, "Claude request failed")
    }

    /// Pre-existing history JSON (written before the skipped field
    /// existed) must still decode, as ordinary ping attempts.
    func testLegacyPingRecordJSONWithoutSkippedFieldStillDecodes() throws {
        let json = #"[{"id":"00000000-0000-0000-0000-000000000001","date":0,"success":true,"summary":"Got reply"}]"#
        let records = try JSONDecoder().decode([PingRecord].self, from: Data(json.utf8))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.isSkipped, false)
        XCTAssertEqual(records.first?.success, true)
    }

    func testEligiblePinnedSendsExactlyOnceWithPinnedModelAndChatIdentity() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 90), spy: spy)

        let attempted = await appState.sendScheduledPingForTesting()

        XCTAssertTrue(attempted)
        XCTAssertEqual(spy.plans, ["send"])
        XCTAssertEqual(spy.sends.count, 1, "due attempt sends exactly one fixture prompt")
        XCTAssertEqual(spy.sends.first?.model, "fixture-claude-pin")
        XCTAssertEqual(spy.sends.first?.effort, "none", "Claude route has no effort knob; pin resolves no-knob exactly")
        XCTAssertEqual(spy.sends.first?.message, "Say 1")
        XCTAssertEqual(spy.sends.first?.conversationID, "fixture-claude-dedicated-chat")
        XCTAssertEqual(appState.settings.conversationID, "fixture-claude-dedicated-chat")
        XCTAssertEqual(appState.stats.records.count, 1)
        XCTAssertEqual(appState.stats.records.first?.success, true)
        XCTAssertEqual(appState.activeModel, "fixture-claude-pin")
        XCTAssertEqual(appState.status, .success)
        XCTAssertFalse(spy.notifications.contains("ping-failure"))
    }

    func testGenuineFixtureErrorStillAlertsOnce() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        spy.sendError = NSError(domain: "fixture-transport", code: 7, userInfo: nil)
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 90), spy: spy)

        _ = await appState.sendScheduledPingForTesting()

        XCTAssertEqual(spy.sends.count, 1, "fixture delivery is exactly one attempt, never retried or substituted")
        XCTAssertEqual(appState.stats.records.count, 1)
        XCTAssertEqual(appState.stats.records.first?.success, false)
        XCTAssertTrue(spy.notifications.contains("ping-failure"), "real errors keep the existing failure alert")
    }

    /// In-flight rejection after a ready preflight: the plan said
    /// "send", then delivery throws the production bare-throttle
    /// error (`PingError.rateLimited`, what ClaudeClient raises on
    /// 429). A bare 429 is ambiguous — Rust contract classifies it
    /// `AmbiguousThrottle` → Failed, not the confirmed-exhaustion
    /// quiet skip — so the existing failure record + alert must
    /// fire exactly once, with no fixture retry (production
    /// backoff/retry timing unchanged).
    func testInFlightThrottleAfterReadyPreflightStillAlertsOnce() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        spy.sendError = PingError.rateLimited
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 90), spy: spy)

        _ = await appState.sendScheduledPingForTesting()

        XCTAssertEqual(spy.plans, ["send"], "preflight said ready before the rejection")
        XCTAssertEqual(spy.sends.count, 1, "fixture delivery is exactly one attempt, never retried")
        XCTAssertEqual(appState.stats.records.count, 1)
        XCTAssertEqual(appState.stats.records.first?.success, false)
        XCTAssertEqual(appState.lastError, PingError.rateLimited.localizedDescription)
        XCTAssertTrue(
            spy.notifications.contains("ping-failure"),
            "bare in-flight throttle keeps the existing failure alert"
        )
    }

    func testFixtureSystemActionsAreBlockedOnlyForOfflineFixtures() {
        XCTAssertFalse(AppState.fixtureSystemActionsAllowed(isOfflineFixture: true))
        XCTAssertTrue(AppState.fixtureSystemActionsAllowed(isOfflineFixture: false))
    }

    func testInjectedFixtureDependenciesEnableOfflineModeAtInitialization() throws {
        let state = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 50), spy: Spy())
        XCTAssertTrue(state.isOfflineFixture)
        XCTAssertFalse(AppState.fixtureSystemActionsAllowed(isOfflineFixture: state.isOfflineFixture))
    }

    func testOfflineCandidateCompositionBlocksClaudeRefreshAndManualConnection() async throws {
        let suiteName = "ais-claude-candidate-offline-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-claude-candidate-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        let stats = StatsStore(fileURL: tempDir.appendingPathComponent("history.json"))
        let weeklyHistory = TrackerWeeklyHistoryStore(
            storageFolder: "SessionTrackerCandidates",
            fileURL: tempDir.appendingPathComponent("usage-history.json")
        )
        let displayedUsage = CombinedAppRuntime.sideBySideClaudeUsage()
        var usageRefreshCalls = 0
        var notifications = 0
        let state = AppState(
            settings: settings,
            stats: stats,
            updatesEnabled: false,
            weeklyHistory: weeklyHistory,
            notificationHandler: { _, _, _ in notifications += 1 },
            usageRefreshOverride: {
                usageRefreshCalls += 1
                return displayedUsage
            }
        )

        XCTAssertTrue(state.isOfflineFixture)
        XCTAssertFalse(state.wakeHelperInstalled)
        await state.refreshUsage()
        XCTAssertEqual(state.usage, displayedUsage, "side-by-side test must use synthetic usage")
        XCTAssertNil(state.serviceStatus, "side-by-side startup must not fetch Claude service status")
        XCTAssertEqual(usageRefreshCalls, 1)
        XCTAssertTrue(stats.records.isEmpty)

        let result = await state.testConnection(configuration: AppState.PingConfiguration(
            sessionKey: "offline-test-only",
            organizationID: "offline-test-only",
            cookieHeader: "offline-test-only",
            model: "offline-test-only",
            message: "offline test"
        ))
        XCTAssertEqual(result, "Claude scheduled ping fixture is not configured for this attempt.")
        XCTAssertTrue(stats.records.isEmpty)
        XCTAssertTrue(weeklyHistory.samples.isEmpty)
        XCTAssertEqual(notifications, 0)
    }

    func testPaidOnlyPinCannotSendWithoutFallbackAndAlerts() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let appState = try makeAppState(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 90), spy: spy, billing: "paidOnly")

        _ = await appState.sendScheduledPingForTesting()

        XCTAssertEqual(spy.plans, ["cannotSend"])
        XCTAssertTrue(spy.sends.isEmpty, "no silent substitution for a paid-only pin")
        XCTAssertEqual(appState.stats.records.first?.success, false)
        XCTAssertTrue(spy.notifications.contains("ping-failure"))
    }
}
