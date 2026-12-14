import XCTest
import TrackerDesignSystem
@testable import CombinedSessionTracker

final class TerminalMetadataTests: XCTestCase {
    func testAdditionalClaudeLimitsAreBoundedAndAllowlisted() {
        let rows: [[String: Any]] = [
            ["family": "sonnet", "used_percent": 32],
            ["family": "opus", "used_percent": 101],
            ["family": "unexpected", "used_percent": 27]
        ]
        XCTAssertEqual(ClaudeTerminalMetadataSource.decodeAdditionalWeekly(rows),
                       [ClaudeAdditionalLimit(family: .sonnet, percent: 32)])
        XCTAssertTrue(ClaudeTerminalMetadataSource.decodeAdditionalWeekly(rows + rows).isEmpty)
    }

    @MainActor
    func testClaudeAutomaticLimitsOptOutPreservesExistingVisibility() {
        let domain = "ClaudeAdditionalLimits." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        settings.registerAdditionalLimits([.init(family: .sonnet, percent: 17)])
        XCTAssertTrue(settings.showAdditionalLimit(.sonnet))
        settings.automaticallyShowNewLimits = false
        settings.registerAdditionalLimits([.init(family: .sonnet, percent: 20), .init(family: .opus, percent: 8)])
        XCTAssertTrue(settings.showAdditionalLimit(.sonnet))
        XCTAssertFalse(settings.showAdditionalLimit(.opus))
        settings.setAdditionalLimit(.opus, visible: true)
        let reopened = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        XCTAssertFalse(reopened.automaticallyShowNewLimits)
        XCTAssertTrue(reopened.showAdditionalLimit(.opus))
    }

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

    func testClaudeFiveHourResetUsesSharedMenuDetailWhenReported() {
        let now = ISO8601DateFormatter().date(from: "2026-12-14T18:00:00Z")!
        let expected = ISO8601DateFormatter().date(from: "2026-12-14T22:50:00Z")!
        for label in ["5:50pm (America/New_York)", "at 5:50pm (America/New_York)"] {
            let decoded = ClaudeTerminalMetadataSource.parseReset(label, now: now, weekly: false)
            XCTAssertEqual(decoded, expected)
            XCTAssertEqual(TrackerUsageResetText.detail(for: decoded, now: now),
                "Resets at \(expected.formatted(date: .omitted, time: .shortened))")
        }
        XCTAssertNil(TrackerUsageResetText.detail(for: nil, now: now))
        XCTAssertEqual(TrackerUsageResetText.detail(for: nil, now: now, missing: "Reset time not reported"),
            "Reset time not reported")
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
