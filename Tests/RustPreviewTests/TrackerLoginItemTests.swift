import XCTest
@testable import CombinedSessionTrackerRustPreview

final class TrackerLoginItemTests: XCTestCase {
    @MainActor
    func testFreshDefaultRegistersOnlyOnceAndPreservesOptOut() throws {
        let name = "tracker.login-item.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var attempts = 0
        try TrackerLoginItem.applyFreshDefault(defaults: defaults, status: .notRegistered) { attempts += 1 }
        try TrackerLoginItem.applyFreshDefault(defaults: defaults, status: .notRegistered) { attempts += 1 }
        XCTAssertEqual(attempts, 1)
        defaults.set(false, forKey: TrackerLoginItem.preferenceKey)
        try TrackerLoginItem.applyFreshDefault(defaults: defaults, status: .notRegistered) { attempts += 1 }
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(defaults.bool(forKey: TrackerLoginItem.preferenceKey))
    }
}
