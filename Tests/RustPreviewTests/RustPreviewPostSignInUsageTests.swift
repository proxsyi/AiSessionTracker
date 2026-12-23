import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewPostSignInUsageTests: XCTestCase {
    @MainActor
    func testBothProvidersRefreshOnlyConfirmedProfileAndQueueDuringOtherReads() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hermes/cache/scratch/tracker-post-login-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = MultiAccountStoreFile(fileURL: root.appendingPathComponent("accounts.json"))
        let existing = profile("existing", .codex)
        let codex = profile("new-codex", .codex)
        let claude = profile("new-claude", .claude)
        try file.save(store([existing]))
        var requested: [String] = []
        var hold = false
        let activeRead = expectation(description: "Existing refresh starts")
        var blocked: CheckedContinuation<Void, Never>?
        let model = RustPreviewAppModel(multiAccountStoreFile: file, usageReaderOverride: { p in
            requested.append(p.id)
            if hold && p.id == existing.id {
                await withCheckedContinuation { continuation in
                    blocked = continuation
                    activeRead.fulfill()
                }
            }
            return [.init(accountId: p.id, window: .fiveHour, scope: "fixture",
                          usedPercent: 10, totalCapacity: nil, resetsAtUnix: nil,
                          freshness: .fresh, refreshFailed: false)]
        })
        await model.refreshProfileUsage()
        XCTAssertEqual(requested, [existing.id])
        try file.save(store([existing, codex]))
        requested.removeAll()
        await model.refreshProfileUsageAfterSignIn(profileID: codex.id)
        XCTAssertEqual(requested, [codex.id])
        XCTAssertEqual(model.profileUsage[existing.id]?.first?.usedPercent, 10)

        hold = true
        requested.removeAll()
        let ordinary = Task { await model.refreshProfileUsage() }
        await fulfillment(of: [activeRead], timeout: 2)
        // Keep the same-account reading available while its replacement is in flight.
        XCTAssertEqual(model.profileUsage[existing.id]?.first?.usedPercent, 10)
        XCTAssertEqual(model.profileUsage[codex.id]?.first?.usedPercent, 10)
        try file.save(store([existing, codex, claude]))
        await model.refreshProfileUsageAfterSignIn(profileID: claude.id)
        XCTAssertFalse(requested.contains(claude.id))
        hold = false
        blocked?.resume()
        await ordinary.value
        XCTAssertEqual(requested.filter { $0 == claude.id }.count, 1)
        XCTAssertEqual(model.profileUsage[claude.id]?.first?.usedPercent, 10)
        XCTAssertEqual(model.profileUsage[existing.id]?.first?.usedPercent, 10)
        XCTAssertEqual(model.profileUsage[codex.id]?.first?.usedPercent, 10)

        var changed = existing
        changed.providerAccountId = "different-account"
        try file.save(store([changed, codex, claude]))
        model.reloadMultiAccountStore()
        XCTAssertNil(model.profileUsage[existing.id])
        XCTAssertEqual(model.profileUsage[codex.id]?.first?.usedPercent, 10)
    }

    private func profile(_ id: String, _ provider: MultiAccountProvider) -> MultiAccountProfile {
        .init(id: id, provider: provider, label: id, email: nil, providerAccountId: id,
              workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: id)
    }

    private func store(_ profiles: [MultiAccountProfile]) -> MultiAccountStore {
        .init(schemaVersion: MultiAccountStore.currentSchemaVersion,
              profiles: profiles, selections: [], migratedProviders: [])
    }
}
