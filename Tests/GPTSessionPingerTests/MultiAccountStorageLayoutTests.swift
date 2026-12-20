import Foundation
import XCTest
@testable import GPTTrackerFeature

final class MultiAccountStorageLayoutTests: XCTestCase {
    private var fixtureRoot: URL!
    private var applicationSupport: URL!

    override func setUpWithError() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        fixtureRoot = projectRoot
            .appendingPathComponent(".build/test-fixtures/storage-layout-\(UUID().uuidString)", isDirectory: true)
        applicationSupport = fixtureRoot.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(
            at: applicationSupport,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let fixtureRoot {
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
    }

    func testProductionAndPreviewUseTheSameVersionedLayoutButSeparateBundleNamespaces() throws {
        let production = try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: "com.proxsyi.sessiontracker"
        )
        let preview = try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: "com.proxsyi.sessiontracker.rustpreview"
        )

        XCTAssertEqual(
            production.rootURL,
            applicationSupport
                .appendingPathComponent("com.proxsyi.sessiontracker", isDirectory: true)
                .appendingPathComponent("Profiles", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
        )
        XCTAssertEqual(
            production.accountRegistryURL,
            production.rootURL.appendingPathComponent("accounts.v1.json")
        )
        XCTAssertEqual(
            production.cliProfileRoot(for: .codex),
            production.rootURL.appendingPathComponent("cli/codex", isDirectory: true)
        )
        XCTAssertEqual(
            production.cliProfileRoot(for: .claude),
            production.rootURL.appendingPathComponent("cli/claude", isDirectory: true)
        )
        XCTAssertNotEqual(production.rootURL, preview.rootURL)
        XCTAssertNotEqual(
            try production.profileDirectory(for: .codex, profileKey: "work-owner"),
            try preview.profileDirectory(for: .codex, profileKey: "work-owner")
        )
    }

    func testProfileDirectoriesAreStableOpaqueAndProviderScoped() throws {
        let layout = try makeLayout()
        let codex = try layout.profileDirectory(for: .codex, profileKey: "account@example.com")
        let codexAgain = try layout.profileDirectory(for: .codex, profileKey: "account@example.com")
        let claude = try layout.profileDirectory(for: .claude, profileKey: "account@example.com")

        XCTAssertEqual(codex, codexAgain)
        XCTAssertNotEqual(codex, claude)
        XCTAssertFalse(codex.path.contains("account@example.com"))
        XCTAssertTrue(codex.path.hasPrefix(layout.cliProfileRoot(for: .codex).path + "/"))
        XCTAssertTrue(claude.path.hasPrefix(layout.cliProfileRoot(for: .claude).path + "/"))
    }

    func testPreparationMakesRegistryPrivateAndCLIProfilesPrivateAndBackupExcluded() throws {
        let layout = try makeLayout()
        let registryDirectory = try layout.prepareRegistryDirectory()
        let codexRoot = try layout.prepareCLIProfileRoot(for: .codex)
        let claudeProfile = try layout.prepareCLIProfileDirectory(
            for: .claude,
            profileKey: "claude-schedule-owner"
        )

        XCTAssertEqual(permissions(of: layout.rootURL), 0o700)
        XCTAssertEqual(permissions(of: registryDirectory), 0o700)
        XCTAssertEqual(permissions(of: codexRoot), 0o700)
        XCTAssertEqual(permissions(of: claudeProfile), 0o700)
        XCTAssertNotEqual(registryDirectory, codexRoot)
        XCTAssertFalse(isExcludedFromBackup(registryDirectory))
        XCTAssertTrue(isExcludedFromBackup(layout.cliDirectoryURL))
        XCTAssertTrue(isExcludedFromBackup(codexRoot))
        XCTAssertTrue(isExcludedFromBackup(claudeProfile))
    }

    func testExistingBroadPermissionsAreRestrictedBeforeProfileDirectoryIsReturned() throws {
        let layout = try makeLayout()
        let profileURL = try layout.profileDirectory(for: .codex, profileKey: "restricted-owner")
        try FileManager.default.createDirectory(
            at: profileURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: profileURL.path)

        let prepared = try layout.prepareCLIProfileDirectory(for: .codex, profileKey: "restricted-owner")

        XCTAssertEqual(prepared, profileURL)
        XCTAssertEqual(permissions(of: prepared), 0o700)
        XCTAssertTrue(isExcludedFromBackup(prepared))
    }

    func testPreparationRejectsSymlinkedApplicationSupportAncestor() throws {
        let actual = fixtureRoot.appendingPathComponent("actual", isDirectory: true)
        let linked = fixtureRoot.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: actual)
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: linked,
            bundleIdentifier: "com.example.sessiontracker"
        )

        XCTAssertThrowsError(try layout.prepareRegistryDirectory())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: actual.appendingPathComponent("com.example.sessiontracker", isDirectory: true).path
        ))
    }

    func testInvalidBundleIdentifierAndEmptyProfileKeyAreRejected() throws {
        XCTAssertThrowsError(try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: "../sessiontracker"
        ))

        let layout = try makeLayout()
        XCTAssertThrowsError(try layout.profileDirectory(for: .codex, profileKey: " \n "))
    }

    private func makeLayout() throws -> MultiAccountStorageLayout {
        try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: "com.example.sessiontracker"
        )
    }

    private func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func isExcludedFromBackup(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    }
}
