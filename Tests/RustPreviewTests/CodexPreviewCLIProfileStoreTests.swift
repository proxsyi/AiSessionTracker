import Foundation
import XCTest
@testable import GPTTrackerFeature
@testable import CombinedSessionTrackerRustPreview

final class CodexPreviewCLIProfileStoreTests: XCTestCase {
    func testDirectoryUsesProfileIDMatchesSharedLayoutAndCreatesNoCLIState() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let support = projectRoot
            .appendingPathComponent(".build/test-fixtures/codex-profile-target-\(UUID().uuidString)", isDirectory: true)
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let store = CodexPreviewCLIProfileStore(storageLayout: layout)
        let first = profile(id: "codex:profile-one", scheduleOwner: "a-different-scheduler-key")
        let second = profile(id: "codex:profile-two", scheduleOwner: "another-scheduler-key")

        let expected = try layout.profileDirectory(for: .codex, profileKey: first.id)
        let firstDirectory = try store.directoryURL(for: first)
        let secondDirectory = try store.directoryURL(for: second)

        XCTAssertEqual(firstDirectory, expected)
        XCTAssertEqual(try store.directoryURL(for: first), firstDirectory)
        XCTAssertNotEqual(firstDirectory, secondDirectory)
        XCTAssertEqual(firstDirectory.deletingLastPathComponent(), secondDirectory.deletingLastPathComponent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.rootURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.cliProfileRoot(for: .codex).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstDirectory.path))
    }

    func testPrepareDirectoryUsesSharedLayoutAndCreatesPrivateBackupExcludedCodexHome() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureRoot = projectRoot
            .appendingPathComponent(".build/test-fixtures/codex-profile-prepare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fixtureRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }
        let applicationSupport = fixtureRoot.appendingPathComponent("Application Support", isDirectory: true)
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: "com.example.rustpreview"
        )
        let store = CodexPreviewCLIProfileStore(storageLayout: layout)
        let account = profile(id: "codex:prepare-fixture", scheduleOwner: "different-scheduler-owner")
        let expected = try store.directoryURL(for: account)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expected.path))

        let prepared = try store.prepareDirectory(for: account)

        XCTAssertEqual(prepared, expected)
        let mode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: prepared.path)[.posixPermissions] as? NSNumber
        ).intValue
        XCTAssertEqual(mode & 0o7777, 0o700)
        let resourceValues = try prepared.resourceValues(forKeys: Set([URLResourceKey.isExcludedFromBackupKey]))
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.appendingPathComponent("auth.json").path))
    }

    func testDirectoryRejectsProfilesForAnotherProviderWithoutCreatingState() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let support = projectRoot
            .appendingPathComponent(".build/test-fixtures/codex-wrong-provider-\(UUID().uuidString)", isDirectory: true)
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let store = CodexPreviewCLIProfileStore(storageLayout: layout)

        XCTAssertThrowsError(try store.directoryURL(for: MultiAccountProfile(
            id: "claude:profile-one", provider: .claude, label: "Claude",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "scheduler-owner"
        )))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path))
    }

    private func profile(id: String, scheduleOwner: String) -> MultiAccountProfile {
        MultiAccountProfile(
            id: id, provider: .codex, label: id,
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: scheduleOwner
        )
    }
}
