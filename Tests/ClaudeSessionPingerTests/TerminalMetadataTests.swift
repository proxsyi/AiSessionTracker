import XCTest
@testable import CombinedSessionTracker

final class TerminalMetadataTests: XCTestCase {
    func testOnlyExplicitLiveCandidateEnablesTerminalMetadataAndDisablesLegacyAccess() {
        let candidate = CombinedAppRuntime.sideBySideCandidateBundleIdentifier
        let live = ["--terminal-metadata", "--allow-live-provider-actions"]
        XCTAssertTrue(CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: candidate, arguments: live))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: candidate, arguments: ["--terminal-metadata"]))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: "com.proxsyi.sessiontracker", arguments: live))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: candidate, arguments: live + ["--offline-side-by-side-test"]))
        XCTAssertFalse(CombinedAppRuntime.shouldReadStoredCredentials(bundleIdentifier: candidate, arguments: live))
        XCTAssertFalse(CombinedAppRuntime.shouldConfigureNotifications(bundleIdentifier: candidate, arguments: live))
    }

    func testReportedResetUsesItsOwnTimeZoneAndDoesNotInventAReset() {
        let now = ISO8601DateFormatter().date(from: "2026-12-14T15:00:00Z")!
        let expected = ISO8601DateFormatter().date(from: "2026-12-14T21:00:00Z")!
        XCTAssertEqual(ClaudeTerminalMetadataSource.parseReset(
            "Dec 14 at 4pm (America/New_York)", now: now, weekly: true), expected)
        XCTAssertNil(ClaudeTerminalMetadataSource.parseReset(nil, now: now, weekly: false))
        XCTAssertNil(ClaudeTerminalMetadataSource.parseReset("4pm (America/New_York)", now: now, weekly: false))
        XCTAssertNil(ClaudeTerminalMetadataSource.parseReset("Dec 13 at 4pm (America/New_York)", now: now, weekly: true))
    }
}
