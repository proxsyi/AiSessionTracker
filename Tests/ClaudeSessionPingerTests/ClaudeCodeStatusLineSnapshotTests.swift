import XCTest
@testable import CombinedSessionTracker

final class ClaudeCodeStatusLineSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    func testMissingSnapshotDoesNotInventZeroUsage() throws {
        let url = temporaryDirectory().appendingPathComponent("missing.json")
        XCTAssertNil(ClaudeCodeStatusLineSnapshot.read(from: url, now: now))
    }

    func testFreshSnapshotKeepsReportedWindowsAndExplicitZero() throws {
        let url = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_999_000,
            "rateLimits": [
                "fiveHour": ["usedPercentage": 0.0, "resetsAtUnix": 1_900_000_500],
                "sevenDay": ["usedPercentage": 62.5, "resetsAtUnix": 1_900_060_000],
            ],
        ])
        let snapshot = ClaudeCodeStatusLineSnapshot.read(from: url, now: now)
        XCTAssertEqual(snapshot?.observedAtUnix, 1_899_999_000)
        XCTAssertEqual(snapshot?.status(for: .session, now: now), .current(usedPercentage: 0, resetsAtUnix: 1_900_000_500))
        XCTAssertEqual(snapshot?.status(for: .weekly, now: now), .current(usedPercentage: 62.5, resetsAtUnix: 1_900_060_000))
    }

    func testOldSnapshotIsStaleInsteadOfFresh() throws {
        let url = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_998_799,
            "rateLimits": ["fiveHour": ["usedPercentage": 34, "resetsAtUnix": 1_900_000_500]],
        ])
        let snapshot = ClaudeCodeStatusLineSnapshot.read(from: url, now: now)
        XCTAssertEqual(snapshot?.status(for: .session, now: now), .stale(usedPercentage: 34, resetsAtUnix: 1_900_000_500))
    }

    func testPassedResetStalesOnlyThatWindow() throws {
        let url = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_999_900,
            "rateLimits": [
                "fiveHour": ["usedPercentage": 45, "resetsAtUnix": 1_899_999_999],
                "sevenDay": ["usedPercentage": 12, "resetsAtUnix": 1_900_060_000],
            ],
        ])
        let snapshot = ClaudeCodeStatusLineSnapshot.read(from: url, now: now)
        XCTAssertEqual(snapshot?.status(for: .session, now: now), .stale(usedPercentage: 45, resetsAtUnix: 1_899_999_999))
        XCTAssertEqual(snapshot?.status(for: .weekly, now: now), .current(usedPercentage: 12, resetsAtUnix: 1_900_060_000))
    }

    func testRecentlyObservedWindowWithPassedResetMakesSummaryStale() throws {
        let url = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_999_990,
            "rateLimits": [
                "fiveHour": ["usedPercentage": 45, "resetsAtUnix": 1_899_999_999],
                "sevenDay": ["usedPercentage": 12, "resetsAtUnix": 1_900_000_500],
            ],
        ])
        let snapshot = ClaudeCodeStatusLineSnapshot.read(from: url, now: now)
        XCTAssertEqual(snapshot?.hasStaleWindow(now: now), true)
    }

    func testAbsentWindowRemainsUnavailableAndFutureOrForeignSnapshotIsRejected() throws {
        let missingWindowURL = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_999_900,
            "rateLimits": ["sevenDay": ["usedPercentage": 12]],
        ])
        let missingWindow = ClaudeCodeStatusLineSnapshot.read(from: missingWindowURL, now: now)
        XCTAssertEqual(missingWindow?.status(for: .session, now: now), .unavailable)
        XCTAssertEqual(missingWindow?.status(for: .weekly, now: now), .current(usedPercentage: 12, resetsAtUnix: nil))

        let futureURL = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_900_000_001,
            "rateLimits": ["fiveHour": ["usedPercentage": 12]],
        ])
        XCTAssertNil(ClaudeCodeStatusLineSnapshot.read(from: futureURL, now: now))

        let foreignURL = try writeSnapshot([
            "schemaVersion": 1,
            "observedAtUnix": 1_899_999_900,
            "session_id": "must-not-be-stored",
            "rateLimits": ["fiveHour": ["usedPercentage": 12]],
        ])
        XCTAssertNil(ClaudeCodeStatusLineSnapshot.read(from: foreignURL, now: now))
    }

    func testCopyLineAddsOnlyAnExporterCallToTheExistingScriptInput() {
        let line = ClaudeCodeStatusLineSetup.exportLine(helperPath: "/Applications/Session Tracker.app/Contents/Resources/ais-claude-statusline")
        XCTAssertEqual(
            line,
            "printf '%s' \"$input\" | '/Applications/Session Tracker.app/Contents/Resources/ais-claude-statusline' --export >/dev/null 2>&1 || true"
        )
        XCTAssertTrue(ClaudeCodeStatusLineSetup.exportInstruction.contains("existing"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.exportInstruction.contains("input"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.existingConnectionBoundary.contains("does not edit"))
    }

    private func writeSnapshot(_ object: [String: Any]) throws -> URL {
        let folder = temporaryDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("rate-limits.json")
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeStatusLineTests-\(UUID().uuidString)", isDirectory: true)
    }
}
