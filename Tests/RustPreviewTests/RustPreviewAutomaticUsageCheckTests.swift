import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewAutomaticUsageCheckTests: XCTestCase {
    @MainActor
    func testAutomaticRefreshRepeatsEveryTwentyMinutesWithoutPingEligibility() async {
        var waits: [Duration] = []
        var reads = 0
        await RustPreviewAppModel.runAutomaticUsageChecks(sleep: { waits.append($0) }) {
            reads += 1
            return reads < 2
        }
        XCTAssertEqual(waits, [.seconds(1_200), .seconds(1_200)])
        XCTAssertEqual(reads, 2)
    }
    @MainActor
    func testAutomaticAndManualRefreshPublishCompletionFromTheSameReaders() async throws {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hermes/cache/scratch/tracker-shared-refresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = MultiAccountStoreFile(fileURL: root.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(id: "fixture", provider: .codex, label: "Fixture", email: nil,
            providerAccountId: "fixture", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "fixture")
        try file.save(.init(schemaVersion: MultiAccountStore.currentSchemaVersion,
                            profiles: [profile], selections: [], migratedProviders: []))

        var reads = 0
        var available = true
        let model = RustPreviewAppModel(multiAccountStoreFile: file, usageReaderOverride: { account in
            reads += 1
            guard available else { return [] }
            return [.init(accountId: account.id, window: .fiveHour, scope: "fixture",
                usedPercent: 10, totalCapacity: nil, resetsAtUnix: nil, freshness: .fresh, refreshFailed: false)]
        })
        XCTAssertNil(model.usageRefreshStatus)
        let before = Date()
        await model.refreshProfileUsage()
        let manual = try XCTUnwrap(model.usageRefreshStatus)
        XCTAssertEqual(manual.outcome, .succeeded)
        XCTAssertGreaterThanOrEqual(manual.completedAt, before)

        // Drive the production timer loop through its injected sleep seam. The
        // callback is the same entry point used by the production timer.
        await RustPreviewAppModel.runAutomaticUsageChecks(sleep: { _ in }) {
            await model.refreshProfileUsage()
            return false
        }
        let automatic = try XCTUnwrap(model.usageRefreshStatus)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(automatic.outcome, .succeeded)
        XCTAssertGreaterThanOrEqual(automatic.completedAt, manual.completedAt)
        XCTAssertTrue(automatic.footerText.hasPrefix("Refreshed "))
        XCTAssertTrue(automatic.includesAllAccounts)

        available = false
        await RustPreviewAppModel.runAutomaticUsageChecks(sleep: { _ in }) {
            await model.refreshProfileUsage()
            return false
        }
        let failed = try XCTUnwrap(model.usageRefreshStatus)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertGreaterThanOrEqual(failed.completedAt, automatic.completedAt)
        XCTAssertTrue(failed.footerText.hasPrefix("Refresh failed "))
    }

}
