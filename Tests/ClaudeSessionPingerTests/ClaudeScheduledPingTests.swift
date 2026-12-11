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

    private func makeAppState(usage: ClaudeUsage, spy: Spy, billing: String = "included", omitSender: Bool = false) throws -> AppState {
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
            scheduledDecisionProvider: rustDecisionProvider(spy: spy, billing: billing),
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
        XCTAssertTrue(appState.stats.records.isEmpty, "quiet skip records no ping attempt")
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
        XCTAssertTrue(appState.stats.records.isEmpty, "quiet skip records no ping attempt")
        XCTAssertFalse(spy.notifications.contains("ping-failure"))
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
