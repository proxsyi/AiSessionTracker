import XCTest
@testable import GPTTrackerFeature

final class GPTSettingsStoreDomainTests: XCTestCase {
    func testStandaloneAppUsesStandardDefaultsDomain() {
        XCTAssertNil(SettingsStore.defaultsSuiteName(for: "com.proxsyi.gptsessionpinger"))
    }

    func testCombinedAppUsesGPTDefaultsDomain() {
        XCTAssertEqual(
            SettingsStore.defaultsSuiteName(for: "com.proxsyi.sessiontracker"),
            "com.proxsyi.gptsessionpinger"
        )
    }

    func testSideBySideAppServerCandidateUsesItsOwnDefaultsDomain() {
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"

        XCTAssertEqual(
            SettingsStore.defaultsSuiteName(for: candidateBundleID),
            "com.proxsyi.sessiontracker.appserver-candidate.gpt"
        )
        XCTAssertNotEqual(
            SettingsStore.defaultsSuiteName(for: candidateBundleID),
            SettingsStore.defaultsSuiteName(for: "com.proxsyi.sessiontracker")
        )
    }

    func testSideBySideAppServerCandidateUsesItsOwnCodexPingerDomain() {
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"

        XCTAssertEqual(
            CodexSessionPinger.defaultsSuiteName(for: candidateBundleID),
            "com.proxsyi.sessiontracker.appserver-candidate.codex"
        )
        XCTAssertNotEqual(
            CodexSessionPinger.defaultsSuiteName(for: candidateBundleID),
            CodexSessionPinger.defaultsSuiteName(for: "com.proxsyi.sessiontracker")
        )
    }
}
