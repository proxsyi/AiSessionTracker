import XCTest
@testable import CombinedSessionTracker

final class ClaudeSettingsStoreDomainTests: XCTestCase {
    func testStandaloneAppUsesStandardDefaultsDomain() {
        XCTAssertNil(SettingsStore.defaultsSuiteName(for: "com.proxsyi.claudesessionpinger"))
    }

    func testCombinedAppUsesClaudeDefaultsDomain() {
        XCTAssertEqual(
            SettingsStore.defaultsSuiteName(for: "com.proxsyi.sessiontracker"),
            "com.proxsyi.claudesessionpinger"
        )
    }

    func testSideBySideAppServerCandidateUsesItsOwnClaudeDefaultsDomain() {
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"

        XCTAssertEqual(
            SettingsStore.defaultsSuiteName(for: candidateBundleID),
            "com.proxsyi.sessiontracker.appserver-candidate.claude"
        )
        XCTAssertNotEqual(
            SettingsStore.defaultsSuiteName(for: candidateBundleID),
            SettingsStore.defaultsSuiteName(for: "com.proxsyi.sessiontracker")
        )
    }
}
