import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewAlertPolicyTests: XCTestCase {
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
