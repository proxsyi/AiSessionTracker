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

    func testTerminalSchedulesRequireCandidateOptInAndStayOffInDiagnostics() {
        let candidate = CombinedAppRuntime.sideBySideCandidateBundleIdentifier
        let base = ["--terminal-metadata", "--allow-live-provider-actions"]
        let enabled = base + ["--terminal-ping-schedules"]
        XCTAssertTrue(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: candidate, arguments: enabled))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: candidate, arguments: base))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: candidate,
            arguments: enabled + ["--verify-terminal-metadata"]))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: "com.proxsyi.sessiontracker",
            arguments: enabled))
    }

    func testInstalledTerminalBundleOpensFromFinderWithoutLegacyRoute() {
        let candidate = CombinedAppRuntime.sideBySideCandidateBundleIdentifier
        let plain = ["/Applications/Session Tracker.app/Contents/MacOS/CombinedSessionTracker"]
        let installed = CombinedAppRuntime.effectiveArguments(bundleIdentifier: candidate,
            installedTerminalCandidate: true, arguments: plain)
        XCTAssertTrue(CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: candidate, arguments: installed))
        XCTAssertTrue(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: candidate, arguments: installed))
        XCTAssertFalse(CombinedAppRuntime.shouldReadStoredCredentials(bundleIdentifier: candidate, arguments: installed))
        let offline = CombinedAppRuntime.effectiveArguments(bundleIdentifier: candidate,
            installedTerminalCandidate: true, arguments: plain + ["--offline-side-by-side-test"])
        XCTAssertTrue(CombinedAppRuntime.isOfflineSideBySideTest(bundleIdentifier: candidate, arguments: offline))
        XCTAssertFalse(CombinedAppRuntime.usesTerminalSchedules(bundleIdentifier: candidate, arguments: offline))
        XCTAssertEqual(CombinedAppRuntime.effectiveArguments(bundleIdentifier: candidate,
            installedTerminalCandidate: false, arguments: plain), plain)
        XCTAssertEqual(CombinedAppRuntime.effectiveArguments(bundleIdentifier: "com.proxsyi.sessiontracker",
            installedTerminalCandidate: true, arguments: plain), plain)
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
