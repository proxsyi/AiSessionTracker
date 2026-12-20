import Foundation
import XCTest
@testable import CombinedSessionTrackerRustPreview

final class CodexPreviewCLIProfileStoreTests: XCTestCase {
    func testProfilesReceiveStableDistinctPrivateCodexHomes() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixturesRoot = projectRoot.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fixturesRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let support = fixturesRoot.appendingPathComponent("codex-profile-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }

        let store = try CodexPreviewCLIProfileStore(
            cliHomeRootURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let first = profile(id: "codex:first", scheduleOwner: "first-schedule")
        let second = profile(id: "codex:second", scheduleOwner: "second-schedule")

        let firstHome = try store.prepare(for: first)
        let secondHome = try store.prepare(for: second)
        let configURL = firstHome.appendingPathComponent("config.toml")
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), #"cli_auth_credentials_store = "file""# + "\n")
        XCTAssertEqual(permissions(of: configURL), 0o600)

        let extraCLISetting = #"model = "gpt-5-codex""# + "\n"
        let expectedConfig = (try String(contentsOf: configURL, encoding: .utf8)) + extraCLISetting
        try expectedConfig.write(to: configURL, atomically: true, encoding: .utf8)

        let authURL = firstHome.appendingPathComponent("auth.json")
        let cliOwnedFixture = Data("fixture-owned-by-cli".utf8)
        try cliOwnedFixture.write(to: authURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
        let firstAgain = try store.prepare(for: first)

        XCTAssertEqual(firstHome, firstAgain)
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), expectedConfig, "the profile store must not overwrite CLI-owned config settings")
        XCTAssertNotEqual(firstHome, secondHome)
        XCTAssertEqual(firstHome.deletingLastPathComponent(), secondHome.deletingLastPathComponent())
        XCTAssertEqual(permissions(of: support), 0o700)
        XCTAssertEqual(permissions(of: firstHome.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(permissions(of: firstHome), 0o700)
        XCTAssertEqual(permissions(of: secondHome), 0o700)
        XCTAssertEqual(try Data(contentsOf: authURL), cliOwnedFixture, "the profile store must never overwrite CLI-owned credentials")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondHome.appendingPathComponent("auth.json").path))
    }

    func testExistingConfigRequiresOneTopLevelFileStoreDeclaration() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixturesRoot = projectRoot.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fixturesRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let support = fixturesRoot.appendingPathComponent("codex-config-declarations-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }

        let store = try CodexPreviewCLIProfileStore(
            cliHomeRootURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let duplicateConfigText = """
        cli_auth_credentials_store = "keyring"
        cli_auth_credentials_store = "file"
        """
        let nestedConfigText = """
        [profile.test]
        cli_auth_credentials_store = "file"
        """
        let multilineConfigText = #"""
        instructions = """
        cli_auth_credentials_store = "file"
        """
        """#
        let cases = [
            ("codex:duplicate", "duplicate-schedule", duplicateConfigText),
            ("codex:nested", "nested-schedule", nestedConfigText),
            ("codex:multiline", "multiline-schedule", multilineConfigText)
        ]

        for (id, scheduleOwner, configText) in cases {
            let account = profile(id: id, scheduleOwner: scheduleOwner)
            let home = try store.prepare(for: account)
            let configURL = home.appendingPathComponent("config.toml")
            let original = Data(configText.utf8)
            try original.write(to: configURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

            XCTAssertThrowsError(try store.prepare(for: account)) { error in
                XCTAssertEqual(error as? CodexPreviewCLIProfileStore.StoreError, .configConflict)
            }
            XCTAssertEqual(try Data(contentsOf: configURL), original)
        }
    }

    func testStoreRefusesLinkedAndSymlinkedExistingConfigFiles() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixturesRoot = projectRoot.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fixturesRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let support = fixturesRoot.appendingPathComponent("codex-config-safety-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }

        let store = try CodexPreviewCLIProfileStore(
            cliHomeRootURL: support,
            bundleIdentifier: "com.example.rustpreview"
        )
        let linkedProfile = profile(id: "codex:linked", scheduleOwner: "linked-schedule")
        let linkedHome = try store.prepare(for: linkedProfile)
        let linkedConfig = linkedHome.appendingPathComponent("config.toml")
        let linkedTarget = support.appendingPathComponent("linked-target.toml")
        let linkedBytes = Data("preserve linked target".utf8)
        try linkedBytes.write(to: linkedTarget)
        try FileManager.default.removeItem(at: linkedConfig)
        try FileManager.default.linkItem(at: linkedTarget, to: linkedConfig)

        XCTAssertThrowsError(try store.prepare(for: linkedProfile))
        XCTAssertEqual(try Data(contentsOf: linkedTarget), linkedBytes)

        let symlinkProfile = profile(id: "codex:symlink", scheduleOwner: "symlink-schedule")
        let symlinkHome = try store.prepare(for: symlinkProfile)
        let symlinkConfig = symlinkHome.appendingPathComponent("config.toml")
        let symlinkTarget = support.appendingPathComponent("symlink-target.toml")
        let symlinkBytes = Data("preserve symlink target".utf8)
        try symlinkBytes.write(to: symlinkTarget)
        try FileManager.default.removeItem(at: symlinkConfig)
        try FileManager.default.createSymbolicLink(at: symlinkConfig, withDestinationURL: symlinkTarget)

        XCTAssertThrowsError(try store.prepare(for: symlinkProfile))
        XCTAssertEqual(try Data(contentsOf: symlinkTarget), symlinkBytes)
    }

    private func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func profile(id: String, scheduleOwner: String) -> MultiAccountProfile {
        MultiAccountProfile(
            id: id, provider: .codex, label: id,
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: scheduleOwner
        )
    }
}
