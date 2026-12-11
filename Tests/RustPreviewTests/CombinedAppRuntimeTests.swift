import XCTest
@testable import CombinedSessionTracker
import GPTTrackerFeature

@MainActor
final class CombinedAppRuntimeTests: XCTestCase {
    func testOnlyPreviewBundleSelectsOfflineFixtureMode() {
        XCTAssertTrue(CombinedAppRuntime.isFixturePreview(bundleIdentifier: "com.proxsyi.sessiontracker.rustpreview"))
        XCTAssertFalse(CombinedAppRuntime.isFixturePreview(bundleIdentifier: "com.proxsyi.sessiontracker"))
        XCTAssertFalse(CombinedAppRuntime.isFixturePreview(bundleIdentifier: nil))
    }

    func testNotificationVerificationIsDisabledForPreviewBundle() {
        XCTAssertFalse(CombinedAppRuntime.allowsNotificationVerification(
            bundleIdentifier: "com.proxsyi.sessiontracker.rustpreview"
        ))
        XCTAssertTrue(CombinedAppRuntime.allowsNotificationVerification(
            bundleIdentifier: "com.proxsyi.sessiontracker"
        ))
    }

    func testPreviewDefaultsDomainIsDistinctFromProductionDomains() {
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, "com.proxsyi.claudesessionpinger")
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, "com.proxsyi.sessiontracker")
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, GPTFeatureState.fixtureDefaultsSuiteName)
    }

    func testPreviewDefaultsCreationFailsClosedWhenIsolatedSuiteIsUnavailable() {
        XCTAssertThrowsError(try CombinedAppRuntime.makeIsolatedDefaults(suiteName: "fixture-suite") { _ in nil })
    }
}
