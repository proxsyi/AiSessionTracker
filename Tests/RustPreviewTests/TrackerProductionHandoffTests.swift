import XCTest
@testable import CombinedSessionTrackerRustPreview

final class TrackerProductionHandoffTests: XCTestCase {
    @MainActor
    func testOnlyMatchingSignedOutImportedLabelsAreMadeGeneric() {
        func profile(_ id: String, _ label: String, signedIn: Bool = false) -> MultiAccountProfile {
            MultiAccountProfile(id: id, provider: .codex, label: label, email: nil,
                providerAccountId: "verified-identity", workspaceId: nil, workspaceDisplayName: nil,
                authState: signedIn ? .signedIn : .signedOut, scheduleOwner: id, lastRefreshUnix: nil)
        }
        let source = MultiAccountStore(schemaVersion: 1, profiles: [
            profile("codex:one", "Personal"), profile("codex:two", "Work"), profile("codex:three", "Main")
        ], selections: [], migratedProviders: [])
        let destination = MultiAccountStore(schemaVersion: 1, profiles: [
            profile("codex:one", "Personal"), profile("codex:two", "Work", signedIn: true), profile("codex:three", "Custom")
        ], selections: [], migratedProviders: [])
        let repaired = TrackerProductionHandoff.anonymizingImportedLabels(in: destination, matching: source)
        XCTAssertEqual(repaired.profiles.map(\.label), ["Codex", "Work", "Custom"])
        XCTAssertEqual(repaired.profiles.map(\.id), destination.profiles.map(\.id))
        XCTAssertEqual(repaired.profiles.map(\.authState), destination.profiles.map(\.authState))
    }
}
