import Foundation
import XCTest
@testable import GPTTrackerFeature

/// Offline scheduled-ping slice: the real Rust `--plan` helper makes
/// the decision, an injected fixture sender "delivers" at most once.
/// No provider calls, no web session, no account usage — the only
/// process spawned is the local pure-compute plan helper.
@MainActor
final class CodexScheduledPingTests: XCTestCase {
    func testFixtureModeBlocksCodexWakeSystemActions() {
        XCTAssertFalse(CodexSessionPinger.systemWakeActionsAllowed(hostAllowsPinging: false))
        XCTAssertTrue(CodexSessionPinger.systemWakeActionsAllowed(hostAllowsPinging: true))
    }

    private final class Spy {
        var sends: [(model: String, effort: String, message: String, conversationID: String, parentMessageID: String)] = []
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

    private func fixtureUsage(sessionUsed: Double, weeklyUsed: Double) -> GPTUsage {
        let now = Date()
        func track(id: String, title: String, used: Double, seconds: Int) -> GPTUsageTrack {
            GPTUsageTrack(
                id: id, scope: .codex, title: title,
                usedPercent: Int(used), usedPercentFraction: used,
                remaining: nil, limit: nil,
                resetsAt: now.addingTimeInterval(Double(seconds)),
                windowSeconds: seconds, isBlocked: used >= 100, modelSlug: nil
            )
        }
        return GPTUsage(
            tracks: [
                track(id: "codex-primary-18000", title: "Codex / agentic · 5h", used: sessionUsed, seconds: 18_000),
                track(id: "codex-secondary-604800", title: "Codex / agentic · Weekly", used: weeklyUsed, seconds: 604_800),
            ],
            blockedFeatures: [], planType: "plus", fetchedAt: now, sourceWarnings: []
        )
    }

    /// Decision provider backed by the real Rust helper in `--plan`
    /// mode. Quotas derive from the refreshed fixture usage exactly
    /// as production tracks would; catalog billing is the caller's
    /// positively verified fixture fact for the pinned model.
    private func rustDecisionProvider(
        spy: Spy, billing: String
    ) -> CodexSessionPinger.ScheduledDecisionProvider {
        let helper = helperPath
        return { usage, preferences in
            var quotas: [[String: Any]] = []
            var nowUnix = Int(Date().timeIntervalSince1970)
            if let usage {
                nowUnix = Int(usage.fetchedAt.timeIntervalSince1970)
                for track in usage.tracks {
                    let window = track.preferenceID == "codex-weekly" ? "weekly" : "session"
                    let resets: Any = track.resetsAt.map { Int($0.timeIntervalSince1970) } ?? NSNull()
                    quotas.append([
                        "provider": "codex",
                        "window": window,
                        "remainingPercent": 100.0 - (track.usedPercentFraction ?? Double(track.usedPercent ?? 0)),
                        "observedAtUnix": nowUnix,
                        "resetsAtUnix": resets,
                        "provenance": "reported",
                    ])
                }
            }
            let input: [String: Any] = [
                "nowUnix": nowUnix,
                "maxAgeSecs": 300,
                "quotas": quotas,
                "catalog": [[
                    "slug": preferences.model,
                    "title": preferences.model,
                    "route": "codex-work",
                    "effortSupport": ["kind": "known", "efforts": ["min", "high"]],
                    "usesReasoning": true,
                    "evidence": ["kind": "verifiedWeight", "value": 1.0],
                    "billing": billing,
                ] as [String: Any]],
                "route": "codex-work",
                "pinned": ["slug": preferences.model, "effort": preferences.reasoningEffort] as [String: Any],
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
                return .cannotSend("No verified pinned model is available for scheduled Codex ping.")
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

    private func makePinger(usage: GPTUsage, spy: Spy, billing: String = "included", omitDecisionProvider: Bool = false, seedHistory: [CodexSessionPinger.PingRecord]? = nil) throws -> CodexSessionPinger {
        let suiteName = "ais-sched-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        // Existing dedicated Codex Work chat identity (stable keys).
        // Migration version 2 = upgraded install whose stored chat
        // identity the initializer loads (fresh installs migrate-clear).
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")
        defaults.set("fixture-dedicated-chat", forKey: "codexSessionPingerConversationID")
        defaults.set("fixture-parent", forKey: "codexSessionPingerParentMessageID")
        if let seedHistory {
            defaults.set(try JSONEncoder().encode(seedHistory), forKey: "codexSessionPingerHistory")
            defaults.set(1, forKey: "codexSessionPingerConfirmedModelRecordingVersion")
        }
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: { usage },
            scheduledDecisionProvider: omitDecisionProvider ? nil : rustDecisionProvider(spy: spy, billing: billing),
            fixturePingSender: { model, effort, message, conversationID, parentMessageID in
                spy.sends.append((model, effort, message, conversationID, parentMessageID))
                if let error = spy.sendError { throw error }
                return CodexSessionPinger.FixtureSendOutcome(
                    confirmedModel: model, confirmedEffort: effort,
                    conversationID: conversationID, parentMessageID: "fixture-parent"
                )
            },
            notificationHandler: { identifier, _, _ in spy.notifications.append(identifier) },
            scheduledTransportAvailable: true
        )
        pinger.model = "fixture-pinned-model"
        pinger.reasoningEffort = "high"
        return pinger
    }

    func testScheduledAttemptDoesNothingUntilApprovedTransportIsAvailable() async throws {
        let suiteName = "ais-sched-transport-gate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")
        var refreshCalls = 0
        var plannerCalls = 0
        var fixtureSenderCalls = 0
        var legacySenderCalls = 0
        var planSenderCalls = 0
        var notificationCalls = 0
        let usage = fixtureUsage(sessionUsed: 20, weeklyUsed: 30)
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: {
                refreshCalls += 1
                return usage
            },
            scheduledDecisionProvider: { _, _ in
                plannerCalls += 1
                return .send(model: "fixture-model", effort: nil)
            },
            fixturePingSender: { model, effort, message, conversationID, parentMessageID in
                fixtureSenderCalls += 1
                return CodexSessionPinger.FixtureSendOutcome(
                    confirmedModel: model,
                    confirmedEffort: effort,
                    conversationID: conversationID,
                    parentMessageID: parentMessageID
                )
            },
            legacyPingSender: { model, effort, _, conversationID, _ in
                legacySenderCalls += 1
                return ChatGPTPingOutcome(
                    conversationID: conversationID,
                    parentMessageID: "unexpected-legacy",
                    replyText: "must not send",
                    confirmedModel: model,
                    confirmedReasoningEffort: effort
                )
            },
            planPingSender: { _ in
                planSenderCalls += 1
                return .completed(model: "unexpected-plan")
            },
            notificationHandler: { _, _, _ in notificationCalls += 1 },
            scheduledTransportAvailable: false,
            systemActionsAllowed: false
        )

        XCTAssertNil(pinger.nextFireDate, "unavailable transport must not keep a scheduled timer")
        pinger.reschedule()
        XCTAssertNil(pinger.nextFireDate)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(refreshCalls, 0)
        XCTAssertEqual(plannerCalls, 0)
        XCTAssertEqual(fixtureSenderCalls, 0)
        XCTAssertEqual(legacySenderCalls, 0)
        XCTAssertEqual(planSenderCalls, 0)
        XCTAssertEqual(notificationCalls, 0)
        XCTAssertTrue(pinger.records.isEmpty)
        XCTAssertEqual(pinger.status, "Scheduled Codex pings are paused until the approved app-server transport is available.")
    }

    func testPartialFixtureConfigurationNeverFallsThrough() async throws {
        let suiteName = "ais-partial-sched-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        let spy = Spy()
        let usage = fixtureUsage(sessionUsed: 25, weeklyUsed: 60)
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: { usage },
            scheduledDecisionProvider: { _, _ in
                spy.plans.append("unexpected")
                return .send(model: "not-a-provider-model", effort: nil)
            },
            notificationHandler: { identifier, _, _ in spy.notifications.append(identifier) },
            scheduledTransportAvailable: true
        )

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertTrue(spy.plans.isEmpty)
        XCTAssertEqual(pinger.records.first?.summary, "Codex scheduled ping fixture is not configured for this attempt.")
        XCTAssertEqual(spy.notifications, ["codex-session-ping-failure"])
    }

    func testExhaustedFiveHourLimitSkipsSilently() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 40), spy: spy)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.plans, ["skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        XCTAssertEqual(pinger.records.count, 1, "quiet skip records one neutral Activity entry")
        XCTAssertEqual(pinger.records.first?.summary, "Skipped — limit reached")
        XCTAssertEqual(pinger.records.first?.isSkipped, true)
        XCTAssertEqual(pinger.records.first?.success, false)
        XCTAssertNil(pinger.records.first?.model)
        XCTAssertEqual(pinger.totalCount, 0, "skipped slot is not a ping attempt")
        XCTAssertEqual(pinger.successCount, 0)
        XCTAssertTrue(spy.notifications.isEmpty)
        XCTAssertEqual(pinger.status, "Codex's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets.")
    }

    func testExhaustedWeeklyLimitSkipsSilently() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 100), spy: spy)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.plans, ["skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        XCTAssertEqual(pinger.records.count, 1, "quiet skip records one neutral Activity entry")
        XCTAssertEqual(pinger.records.first?.summary, "Skipped — limit reached")
        XCTAssertEqual(pinger.records.first?.isSkipped, true)
        XCTAssertEqual(pinger.records.first?.success, false)
        XCTAssertEqual(pinger.totalCount, 0, "skipped slot is not a ping attempt")
        XCTAssertEqual(pinger.successCount, 0)
        XCTAssertTrue(spy.notifications.isEmpty)
    }

    /// Duplicate exhausted slots (e.g. scheduler re-fire) each record
    /// their own neutral skip — still zero sends, zero notifications,
    /// and counters never drift. A missed slot never invokes the
    /// handler, so it records nothing at all.
    func testDuplicateExhaustedSlotsRecordNeutralSkipsWithoutCounterDrift() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 100), spy: spy)

        _ = await pinger.sendScheduledPingForTesting()
        _ = await pinger.sendScheduledPingForTesting()

        XCTAssertEqual(spy.plans, ["skipQuotaExhausted", "skipQuotaExhausted"])
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        // Capacity keeps only the newest neutral result.
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertTrue(pinger.records.allSatisfy { $0.isSkipped && !$0.success })
        XCTAssertEqual(pinger.totalCount, 0)
        XCTAssertEqual(pinger.successCount, 0)
        XCTAssertTrue(spy.notifications.isEmpty)
    }

    /// Production-equivalent path: no decision provider injected
    /// (as shipped), so the preflight branch must record the same
    /// neutral skip through the shared handler.
    func testProductionPreflightExhaustedScheduledSlotRecordsNeutralSkip() async throws {
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 10), spy: spy, omitDecisionProvider: true)

        _ = await pinger.sendScheduledPingForTesting()

        XCTAssertTrue(spy.plans.isEmpty, "no decision provider in production path")
        XCTAssertTrue(spy.sends.isEmpty, "exhausted limit must never send")
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertEqual(pinger.records.first?.summary, "Skipped — limit reached")
        XCTAssertEqual(pinger.records.first?.isSkipped, true)
        XCTAssertEqual(pinger.totalCount, 0)
        XCTAssertEqual(pinger.successCount, 0)
        XCTAssertTrue(spy.notifications.isEmpty)
        XCTAssertEqual(pinger.status, "Codex's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets.")
    }

    /// Manual attempts keep the pre-existing feedback and record
    /// nothing — only scheduled slots record skips.
    func testManualExhaustedAttemptKeepsFeedbackWithoutRecord() async throws {
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 10), spy: spy)

        let result = await pinger.testConnection()

        XCTAssertEqual(result, "Codex's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets.")
        XCTAssertTrue(spy.plans.isEmpty, "manual attempts never consult the decision provider")
        XCTAssertTrue(spy.sends.isEmpty)
        XCTAssertTrue(pinger.records.isEmpty, "manual exhausted attempts record nothing")
        XCTAssertTrue(spy.notifications.isEmpty)
    }

    /// Bounded history: a skipped record evicts itself first, so
    /// exhausted slots can never push successful/failed attempts
    /// out or change the counters.
    func testSkippedRecordNeverEvictsPingAttemptsFromBoundedHistory() async throws {
        let seed = (0..<50).map { index in
            CodexSessionPinger.PingRecord(id: UUID(), date: Date(timeIntervalSince1970: TimeInterval(index)), success: true, summary: "Got reply", model: "fixture-pinned-model", conversationID: "fixture-dedicated-chat", skipped: nil)
        }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 100), spy: spy, seedHistory: seed)
        XCTAssertEqual(pinger.records.count, 50)

        _ = await pinger.sendScheduledPingForTesting()

        // Full genuine history (50 attempts) plus the single newest
        // neutral skip: visible as the last result, no attempt
        // evicted, counters unchanged.
        XCTAssertEqual(pinger.records.count, 51)
        XCTAssertEqual(pinger.records.filter { $0.isSkipped }.count, 1)
        XCTAssertEqual(pinger.successCount, 50)
        XCTAssertEqual(pinger.totalCount, 50)
        XCTAssertEqual(pinger.records.last?.isSkipped, true)
        XCTAssertEqual(pinger.lastResultText, "Skipped — limit reached")

        // Across reload: the persisted 51-entry history (exactly
        // what addRecord encodes) loads back with the same shape —
        // load must not truncate it to a suffix of 50.
        let reloaded = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 25), spy: Spy(), seedHistory: pinger.records)
        XCTAssertEqual(reloaded.records.count, 51)
        XCTAssertEqual(reloaded.successCount, 50)
        XCTAssertEqual(reloaded.totalCount, 50)
        XCTAssertEqual(reloaded.lastResultText, "Skipped — limit reached")
    }

    /// Pre-existing history JSON (written before the skipped field
    /// existed) must still decode, as ordinary ping attempts.
    func testLegacyPingRecordJSONWithoutSkippedFieldStillDecodes() throws {
        let json = #"[{"id":"00000000-0000-0000-0000-000000000001","date":0,"success":true,"summary":"Got reply","model":"fixture-pinned-model","conversationID":"fixture-dedicated-chat"}]"#
        let records = try JSONDecoder().decode([CodexSessionPinger.PingRecord].self, from: Data(json.utf8))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.isSkipped, false)
        XCTAssertEqual(records.first?.success, true)
    }

    func testEligiblePinnedSendsExactlyOnceWithPinnedModelEffortAndChatIdentity() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 60), spy: spy)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertTrue(sent)
        XCTAssertEqual(spy.plans, ["send"])
        XCTAssertEqual(spy.sends.count, 1, "due attempt sends exactly one fixture prompt")
        XCTAssertEqual(spy.sends.first?.model, "fixture-pinned-model")
        XCTAssertEqual(spy.sends.first?.effort, "high")
        XCTAssertEqual(spy.sends.first?.message, "Say 1")
        XCTAssertEqual(spy.sends.first?.conversationID, "fixture-dedicated-chat")
        XCTAssertEqual(spy.sends.first?.parentMessageID, "fixture-parent")
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertEqual(pinger.records.first?.success, true)
        XCTAssertEqual(pinger.records.first?.model, "fixture-pinned-model")
        XCTAssertNotNil(pinger.lastSuccess)
        XCTAssertFalse(spy.notifications.contains("codex-session-ping-failure"))
    }

    func testGenuineFixtureErrorStillAlertsOnce() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        spy.sendError = NSError(domain: "fixture-transport", code: 7, userInfo: nil)
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 60), spy: spy)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.sends.count, 1, "fixture delivery is exactly one attempt, never retried")
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertEqual(pinger.records.first?.success, false)
        XCTAssertTrue(spy.notifications.contains("codex-session-ping-failure"), "real errors keep the existing failure alert")
    }

    /// In-flight rejection after a ready preflight: the plan said
    /// "send", then delivery throws the production bare-throttle
    /// error (`ChatGPTPingError.rateLimited`, what ChatGPTClient
    /// raises on 429). A bare 429 is ambiguous — Rust contract
    /// classifies it `AmbiguousThrottle` → Failed, not the
    /// confirmed-exhaustion quiet skip — so the existing failure
    /// record + alert must fire exactly once, with no fixture retry
    /// (production backoff/retry timing unchanged).
    func testInFlightThrottleAfterReadyPreflightStillAlertsOnce() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        spy.sendError = ChatGPTPingError.rateLimited
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 60), spy: spy)

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.plans, ["send"], "preflight said ready before the rejection")
        XCTAssertEqual(spy.sends.count, 1, "fixture delivery is exactly one attempt, never retried")
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertEqual(pinger.records.first?.success, false)
        XCTAssertEqual(pinger.status, ChatGPTPingError.rateLimited.localizedDescription)
        XCTAssertTrue(
            spy.notifications.contains("codex-session-ping-failure"),
            "bare in-flight throttle keeps the existing failure alert"
        )
    }

    func testPaidOnlyPinCannotSendWithoutFallbackAndAlerts() async throws {
        guard helperAvailable else { throw XCTSkip("Rust helper not built") }
        let spy = Spy()
        let pinger = try makePinger(usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 60), spy: spy, billing: "paidOnly")

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.plans, ["cannotSend"])
        XCTAssertTrue(spy.sends.isEmpty, "no silent substitution for a paid-only pin")
        XCTAssertEqual(pinger.records.first?.success, false)
        XCTAssertTrue(spy.notifications.contains("codex-session-ping-failure"))
    }
}
