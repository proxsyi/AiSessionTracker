import XCTest
@testable import GPTTrackerFeature

/// Equivalence between the dormant Rust allowance path and the
/// authoritative `.web` Codex usage path. Fixtures only: no provider
/// contact, no helper process for the value comparisons.
final class CodexAllowanceParityTests: XCTestCase {
    private func webTracks(
        sessionUsed: Double, sessionReset: Int?,
        weeklyUsed: Double, weeklyReset: Int?,
        limitReached: Bool = false
    ) -> [GPTUsageTrack] {
        func window(_ used: Double, _ seconds: Int, _ reset: Int?) -> [String: Any] {
            var value: [String: Any] = ["used_percent": used, "limit_window_seconds": seconds]
            if let reset { value["reset_at"] = reset }
            return value
        }
        return UsageChecker.parseAgenticTracks([
            "rate_limit": [
                "limit_reached": limitReached,
                "primary_window": window(sessionUsed, 18_000, sessionReset),
                "secondary_window": window(weeklyUsed, 604_800, weeklyReset),
            ] as [String: Any],
        ])
    }

    private func rustTracks(
        sessionRemaining: Double, sessionReset: Int64?,
        weeklyRemaining: Double, weeklyReset: Int64?
    ) -> [GPTUsageTrack] {
        UsageChecker.codexTracks(fromAllowance: [
            CodexAllowanceReading(window: "session", remainingPercent: sessionRemaining,
                                  resetsAtUnix: sessionReset, observedAtUnix: 1_000),
            CodexAllowanceReading(window: "weekly", remainingPercent: weeklyRemaining,
                                  resetsAtUnix: weeklyReset, observedAtUnix: 1_000),
        ])
    }

    /// Everything the menu bar, settings, history and alerts read.
    private func displayed(_ track: GPTUsageTrack) -> [String] {
        [track.preferenceID, track.title, "\(String(describing: track.usedPercent))",
         "\(String(describing: track.resetsAt))", "\(String(describing: track.windowSeconds))",
         "\(track.isBlocked)", "\(track.scope)", "\(String(describing: track.remainingText))",
         "\(String(describing: track.valueText))"]
    }

    func testReportedWindowsMatchWebForPercentagesAndResets() {
        let cases: [(used: Double, weeklyUsed: Double)] = [
            (0, 0), (30, 12), (29.6, 50.4), (50.5, 74.49), (89.9, 99.4), (100, 100),
        ]
        for (used, weeklyUsed) in cases {
            let web = webTracks(sessionUsed: used, sessionReset: 2_000_000_000,
                                weeklyUsed: weeklyUsed, weeklyReset: 2_000_500_000)
            let rust = rustTracks(sessionRemaining: 100 - used, sessionReset: 2_000_000_000,
                                  weeklyRemaining: 100 - weeklyUsed, weeklyReset: 2_000_500_000)
            XCTAssertEqual(web.map(displayed), rust.map(displayed), "used \(used)/\(weeklyUsed)")
            XCTAssertEqual(web.map(\.id), rust.map(\.id))
        }
    }

    func testRoundingBlockingAndPingSuppressionMatchWeb() {
        // 99.6 used rounds to 100 on the web path; the Rust mapping
        // must reach the identical blocked state and ping decision.
        let web = webTracks(sessionUsed: 99.6, sessionReset: nil, weeklyUsed: 10, weeklyReset: nil)
        let rust = rustTracks(sessionRemaining: 0.4, sessionReset: nil, weeklyRemaining: 90, weeklyReset: nil)
        XCTAssertEqual(web.map(displayed), rust.map(displayed))
        func usage(_ tracks: [GPTUsageTrack]) -> GPTUsage {
            GPTUsage(tracks: tracks, blockedFeatures: [], planType: nil, fetchedAt: Date())
        }
        XCTAssertTrue(usage(web).blocksCodexPing)
        XCTAssertEqual(usage(web).blocksCodexPing, usage(rust).blocksCodexPing)
        XCTAssertEqual(usage(rust).rollingFiveHourPercent, usage(web).rollingFiveHourPercent)
        XCTAssertEqual(usage(rust).weeklyResetsAt, usage(web).weeklyResetsAt)

        let healthy = rustTracks(sessionRemaining: 40, sessionReset: nil, weeklyRemaining: 60, weeklyReset: nil)
        XCTAssertFalse(usage(healthy).blocksCodexPing)
    }

    func testMissingResetStaysUnknownOnBothPaths() {
        let web = webTracks(sessionUsed: 20, sessionReset: nil, weeklyUsed: 20, weeklyReset: nil)
        let rust = rustTracks(sessionRemaining: 80, sessionReset: nil, weeklyRemaining: 80, weeklyReset: nil)
        XCTAssertTrue(web.allSatisfy { $0.resetsAt == nil })
        XCTAssertTrue(rust.allSatisfy { $0.resetsAt == nil })
        // A negative reported epoch is never turned into a date.
        let negative = rustTracks(sessionRemaining: 80, sessionReset: -5, weeklyRemaining: 80, weeklyReset: nil)
        XCTAssertNil(negative.first?.resetsAt)
    }

    func testNoLimitsAreFabricated() {
        XCTAssertEqual(UsageChecker.codexTracks(fromAllowance: []), [])
        // One reported window yields exactly one track: the other
        // window, credits, and code review are never invented.
        let only = UsageChecker.codexTracks(fromAllowance: [
            CodexAllowanceReading(window: "weekly", remainingPercent: 55, resetsAtUnix: nil, observedAtUnix: 1),
        ])
        XCTAssertEqual(only.map(\.preferenceID), ["codex-weekly"])
        XCTAssertNil(only.first?.limit)
        XCTAssertNil(only.first?.remaining)
        // A bound envelope with zero windows is authoritative absence
        // and maps to no tracks, not to zero usage.
        let object: [String: Any] = [
            "schemaVersion": 1, "status": "complete", "route": "codex-terminal",
            "accountScope": "acct", "observations": [] as [[String: Any]],
        ]
        let readings = CodexAllowanceEnvelopeDecoder.boundObservations(object, expectedAccountScope: "acct")
        XCTAssertEqual(readings.map(UsageChecker.codexTracks(fromAllowance:)), [])
    }

    func testFailuresYieldNilNeverZeroRemaining() async {
        // Helper cannot launch: nil, so a caller keeps its last
        // verified usage exactly as the web path keeps `usage` when
        // a refresh throws.
        let bridge = CodexRustBridge(helperPath: "/nonexistent/ais-codex-transport", timeout: 2)
        let result = await UsageChecker.refreshCodexAllowanceFromRustBridge(
            bridge: bridge, executable: "/nonexistent/codex", expectedAccountScope: "acct", timeoutSecs: 2)
        XCTAssertNil(result)

        func envelope(status: String, scope: Any?) -> [String: Any] {
            var object: [String: Any] = [
                "schemaVersion": 1, "status": status, "route": "codex-terminal",
                "observations": [["window": "session", "remainingPercent": 10.0, "observedAtUnix": 5]] as [[String: Any]],
            ]
            if let scope { object["accountScope"] = scope }
            return object
        }
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(envelope(status: "complete", scope: "other"), expectedAccountScope: "acct"))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(envelope(status: "sessionOnly", scope: nil), expectedAccountScope: "acct"))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(envelope(status: "complete", scope: "acct"), expectedAccountScope: " "))
    }

    func testStaleReadingsKeepTheirOwnReceiptTime() {
        let object: [String: Any] = [
            "schemaVersion": 1, "status": "complete", "route": "codex-terminal", "accountScope": "acct",
            "observations": [["window": "session", "remainingPercent": 25.0, "resetsAtUnix": 4_600,
                              "observedAtUnix": 1_000]] as [[String: Any]],
        ]
        let readings = CodexAllowanceEnvelopeDecoder.boundObservations(object, expectedAccountScope: "acct")
        XCTAssertEqual(readings?.first?.observedAtUnix, 1_000)
        // The track shape has no observation time, so staleness is
        // not representable after mapping — the documented gap that
        // keeps this path unwired.
        let mirror = Mirror(reflecting: UsageChecker.codexTracks(fromAllowance: readings ?? [])[0])
        XCTAssertNil(mirror.children.first { $0.label == "observedAt" })
    }

    func testAllowanceCannotSupplyWhatWebDisplaysSoItIsNotInterchangeable() {
        let full = UsageChecker.parseAgenticTracks([
            "rate_limit": ["primary_window": ["used_percent": 10, "limit_window_seconds": 18_000]] as [String: Any],
            "code_review_rate_limit": ["primary_window": ["used_percent": 5, "limit_window_seconds": 604_800]] as [String: Any],
            "credits": ["balance": 250, "unlimited": false] as [String: Any],
            "spend_control": ["reached": false] as [String: Any],
        ])
        let fromAllowance = Set(rustTracks(sessionRemaining: 90, sessionReset: nil,
                                           weeklyRemaining: 90, weeklyReset: nil).map(\.preferenceID))
        let webOnly = Set(full.map(\.preferenceID)).subtracting(fromAllowance)
        XCTAssertEqual(webOnly, ["code-review-weekly", "codex-credits", "workspace-spend-control"])
    }
}
