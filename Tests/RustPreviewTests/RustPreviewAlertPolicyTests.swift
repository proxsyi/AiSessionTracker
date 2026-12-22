import XCTest
import GPTTrackerFeature
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewAlertPolicyTests: XCTestCase {
    func testBothProvidersDefaultTo50And90AndKeepSavedChoices() {
        let name = "tracker.alerts.thresholds." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        for provider in [MultiAccountProvider.claude, .codex] {
            let alerts = RustPreviewAlerts(provider: provider, defaults: defaults)
            for window in [MultiAccountWindow.fiveHour, .weekly] {
                XCTAssertEqual(alerts.thresholds(for: window), [50, 90])
                XCTAssertNil(defaults.object(forKey: alerts.thresholdKey(window)))
            }
            defaults.set([25, 95], forKey: alerts.thresholdKey(.fiveHour))
            defaults.set([Int](), forKey: alerts.thresholdKey(.weekly))
            XCTAssertEqual(alerts.thresholds(for: .fiveHour), [25, 95])
            XCTAssertEqual(alerts.thresholds(for: .weekly), [])
        }
    }

    @MainActor
    func testSynthesizedLegacyFallbackDoesNotOverrideNewDefaults() throws {
        let name = "tracker.alerts.legacy-thresholds." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let feature = GPTFeatureState(fixtureOnly: true, isolatedFixtureDefaults: defaults)
        XCTAssertNil(feature.persistedAlertThresholds(for: "codex-weekly"))
        defaults.set(try JSONEncoder().encode(["codex-weekly": [25, 75]]), forKey: "trackerUsageThresholdsByTrack")
        XCTAssertEqual(feature.persistedAlertThresholds(for: "codex-weekly"), [25, 75])
        XCTAssertNil(feature.persistedAlertThresholds(for: "codex-rolling-5h"))
    }

    func testMasterOffSuppressesEnabledCategories() {
        let key = "tracker.alerts.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        let alerts = RustPreviewAlerts(provider: .claude, defaults: defaults)
        XCTAssertTrue(alerts.allows(.usage, option: alerts.usageKey(.fiveHour)))
        XCTAssertTrue(alerts.allows(.usage, option: alerts.usageKey(.weekly)))
        XCTAssertTrue(alerts.allows(.ping))
        XCTAssertTrue(alerts.allows(.service))
        defaults.set(false, forKey: alerts.masterKey)
        defaults.set(true, forKey: alerts.categoryKey(.ping))
        XCTAssertFalse(alerts.allows(.usage, option: alerts.usageKey(.weekly)))
        XCTAssertFalse(alerts.allows(.ping, option: alerts.optionKey("PingSucceeded")))
    }

    func testCategoryOffSuppressesItsEnabledOptions() {
        let key = "tracker.alerts.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        defer { defaults.removePersistentDomain(forName: key) }
        let alerts = RustPreviewAlerts(provider: .codex, defaults: defaults)
        defaults.set(true, forKey: alerts.masterKey)
        defaults.set(false, forKey: alerts.categoryKey(.usage))
        defaults.set(true, forKey: alerts.usageKey(.weekly))
        XCTAssertFalse(alerts.allows(.usage, option: alerts.usageKey(.weekly)))
    }
}
