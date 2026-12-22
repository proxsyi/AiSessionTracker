import XCTest
@testable import CombinedSessionTrackerRustPreview

final class TrackerProductionHandoffTests: XCTestCase {
    @MainActor
    func testMigrationKeepsNamesAndIdentityButNeverMarksTheNewCLIHomeSignedIn() {
        let profile = MultiAccountProfile(id: "codex:one", provider: .codex, label: "Personal", email: nil,
            providerAccountId: "verified-identity", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "codex:one-schedule", lastRefreshUnix: 60)
        let previous = MultiAccountStore(schemaVersion: 1, profiles: [profile], selections: [], migratedProviders: [])
        let imported = TrackerProductionHandoff.signedOutCopy(previous)
        XCTAssertEqual(imported.profiles.first?.label, "Personal")
        XCTAssertEqual(imported.profiles.first?.providerAccountId, "verified-identity")
        XCTAssertEqual(imported.profiles.first?.authState, .signedOut)
        XCTAssertNil(imported.profiles.first?.lastRefreshUnix)
        XCTAssertEqual(previous.profiles.first?.authState, .signedIn)
    }
}
