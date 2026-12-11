import Foundation
import XCTest
@testable import GPTTrackerFeature

/// Offline scheduled-ping slice: the real Rust `--plan` helper makes
/// the decision, an injected fixture sender "delivers" at most once.
/// No provider calls, no web session, no account usage — the only
/// process spawned is the local pure-compute plan helper.
@MainActor
final class CodexScheduledPingTests: XCTestCase {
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

    private func makePinger(usage: GPTUsage, spy: Spy, billing: String = "included") throws -> CodexSessionPinger {
        let suiteName = "ais-sched-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        // Existing dedicated Codex Work chat identity (stable keys).
        // Migration version 2 = upgraded install whose stored chat
        // identity the initializer loads (fresh installs migrate-clear).
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")
        defaults.set("fixture-dedicated-chat", forKey: "codexSessionPingerConversationID")
        defaults.set("fixture-parent", forKey: "codexSessionPingerParentMessageID")
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: { usage },
            scheduledDecisionProvider: rustDecisionProvider(spy: spy, billing: billing),
            fixturePingSender: { model, effort, message, conversationID, parentMessageID in
                spy.sends.append((model, effort, message, conversationID, parentMessageID))
                if let error = spy.sendError { throw error }
                return CodexSessionPinger.FixtureSendOutcome(
                    confirmedModel: model, confirmedEffort: effort,
                    conversationID: conversationID, parentMessageID: "fixture-parent"
                )
            },
            notificationHandler: { identifier, _, _ in spy.notifications.append(identifier) }
        )
        pinger.model = "fixture-pinned-model"
        pinger.reasoningEffort = "high"
        return pinger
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
            notificationHandler: { identifier, _, _ in spy.notifications.append(identifier) }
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
        XCTAssertTrue(pinger.records.isEmpty, "quiet skip records no ping attempt")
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
        XCTAssertTrue(pinger.records.isEmpty, "quiet skip records no ping attempt")
        XCTAssertTrue(spy.notifications.isEmpty)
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
