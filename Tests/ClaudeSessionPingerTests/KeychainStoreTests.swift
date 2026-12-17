import Foundation
import XCTest
@testable import CombinedSessionTracker

final class ClaudeKeychainStoreTests: XCTestCase {
    func testSideBySideCandidateUsesIsolatedServiceWithoutLegacyMigrationSources() {
        let candidate = ClaudeKeychainConfiguration(bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate")

        XCTAssertEqual(candidate.service, "com.proxsyi.claudesessionpinger.appserver-candidate")
        XCTAssertTrue(candidate.legacyServices.isEmpty)
    }

    func testWebSessionRecordRoundTripsBothCredentialParts() throws {
        let session = KeychainStore.WebSession(
            sessionKey: "claude-session",
            cookieHeader: "sessionKey=claude-session; other=value"
        )

        let encoded = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(KeychainStore.WebSession.self, from: encoded)

        XCTAssertEqual(decoded, session)
    }
}
