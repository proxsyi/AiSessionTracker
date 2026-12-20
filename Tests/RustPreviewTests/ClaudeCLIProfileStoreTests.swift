import Foundation
import XCTest
@testable import GPTTrackerFeature
@testable import CombinedSessionTrackerRustPreview

final class ClaudeCLIProfileStoreTests: XCTestCase {
    func testDirectoryUsesProfileIDMatchesSharedLayoutAndCreatesNoCLIState() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let support = projectRoot
            .appendingPathComponent(".build/test-fixtures/claude-profile-target-\(UUID().uuidString)", isDirectory: true)
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let store = ClaudeCLIProfileStore(storageLayout: layout)
        let first = profile(id: "claude:profile-one", scheduleOwner: "a-different-scheduler-key")
        let second = profile(id: "claude:profile-two", scheduleOwner: "another-scheduler-key")

        let expected = try layout.profileDirectory(for: .claude, profileKey: first.id)
        let firstDirectory = try store.directoryURL(for: first)
        let secondDirectory = try store.directoryURL(for: second)

        XCTAssertEqual(firstDirectory, expected)
        XCTAssertEqual(try store.directoryURL(for: first), firstDirectory)
        XCTAssertNotEqual(firstDirectory, secondDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.rootURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.cliProfileRoot(for: .claude).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstDirectory.path))
    }

    func testAccountScopeMatchesTheCLIPrivateIdentityAndNormalizesEmail() {
        XCTAssertEqual(
            ClaudeCLIAccountIdentity.accountScope(forEmail: " Owner@Example.com "),
            "17ff4e76-17cc-a478-0bb8-ebb50db131e0"
        )
        XCTAssertEqual(
            ClaudeCLIAccountIdentity.accountScope(forEmail: "owner@example.com"),
            ClaudeCLIAccountIdentity.accountScope(forEmail: " Owner@Example.com ")
        )
        XCTAssertNil(ClaudeCLIAccountIdentity.accountScope(forEmail: "not-an-email"))
        XCTAssertNil(ClaudeCLIAccountIdentity.accountScope(forEmail: "owner\n@example.com"))
    }

    private func profile(id: String, scheduleOwner: String) -> MultiAccountProfile {
        MultiAccountProfile(
            id: id, provider: .claude, label: id,
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: scheduleOwner
        )
    }
}
