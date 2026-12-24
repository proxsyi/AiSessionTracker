import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewMenuBarUsageTests: XCTestCase {
    func testWeeklyOverrideDefaultsOnAndPreservesOptOut() throws {
        let suite = "tracker.weekly-override.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for key in ["menuClaudeWeeklyOverride", "menuCodexWeeklyOverride"] {
            XCTAssertTrue(RustPreviewMenuBarUsage.weeklyOverride(key, in: defaults))
            defaults.set(false, forKey: key)
            XCTAssertFalse(RustPreviewMenuBarUsage.weeklyOverride(key, in: defaults))
        }
    }

    private func profile(_ id: String) -> MultiAccountProfile {
        MultiAccountProfile(id: id, provider: .codex, label: id, email: nil,
                            workspaceId: nil, workspaceDisplayName: nil,
                            authState: .signedIn, scheduleOwner: id)
    }

    private func reading(_ id: String, _ window: MultiAccountWindow, _ usage: Double) -> MultiAccountReading {
        MultiAccountReading(accountId: id, window: window, scope: "test", usedPercent: usage,
                            totalCapacity: nil, resetsAtUnix: nil, freshness: .fresh, refreshFailed: false)
    }

    func testCombinedUsesTheSelectedWindowAcrossEveryAccount() {
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [reading("first", .fiveHour, 10), reading("first", .weekly, 40)],
                        "second": [reading("second", .fiveHour, 60), reading("second", .weekly, 100)]]
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .weekly, weeklyOverride: false), 70)
    }

    func testCombinedSessionAppliesWeeklyExhaustionPerAccountAndHonorsOptOut() {
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [reading("first", .fiveHour, 0), reading("first", .weekly, 99.9)],
                        "second": [reading("second", .fiveHour, 20), reading("second", .weekly, 100)]]
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true), 50)
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: false), 10)
    }

    func testCombinedSessionUsesVerifiedWeeklyExhaustionWithoutInventingOtherReadings() {
        let profiles = [profile("first"), profile("second")]
        var readings = ["first": [reading("first", .weekly, 100)],
                        "second": [reading("second", .fiveHour, 20)]]
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true), 60)
        readings["second"] = [reading("second", .weekly, 99)]
        XCTAssertNil(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true))
    }

    func testCombinedSessionDoesNotOverrideFromExpiredWeeklyReading() {
        let now = Date(timeIntervalSince1970: 1_000)
        var expiredWeekly = reading("second", .weekly, 100)
        expiredWeekly.resetsAtUnix = 900
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [reading("first", .fiveHour, 0)],
                        "second": [reading("second", .fiveHour, 20), expiredWeekly]]
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true, now: now), 10)
    }

    func testCombinedCountsZeroAndKeepsLastReportedReadingAfterReset() {
        let now = Date(timeIntervalSince1970: 1_000)
        var current = reading("first", .fiveHour, 0)
        current.resetsAtUnix = 2_000
        var lastReported = reading("second", .fiveHour, 21)
        lastReported.resetsAtUnix = 900
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [current], "second": [lastReported]]

        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true, now: now), 11)
        XCTAssertNil(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: "second", window: .fiveHour, weeklyOverride: false, now: now))
    }

    func testCombinedDoesNotTreatAnUnavailableReadingAsZero() {
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [reading("first", .fiveHour, 0)]]
        XCTAssertNil(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: RustPreviewMenuBarUsage.allAccounts, window: .fiveHour, weeklyOverride: true))
    }

    func testWeeklyOverrideShowsFullUsageEvenInSessionMode() {
        let profiles = [profile("first"), profile("second")]
        let readings = ["first": [reading("first", .fiveHour, 10), reading("first", .weekly, 100)],
                        "second": [reading("second", .weekly, 100)]]
        XCTAssertEqual(RustPreviewMenuBarUsage.percent(profiles: profiles, readings: readings,
            selection: "", window: .fiveHour, weeklyOverride: true), 100)
    }
}
