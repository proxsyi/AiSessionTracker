import Foundation
import XCTest
@testable import GPTTrackerFeature

final class CodexRustBridgeLocalJSONTests: XCTestCase {
    func testReadLocalJSONPassesExplicitProjectTemporaryDirectoryToChild() async throws {
        let root = projectRoot()
        let fixtureDirectory = root.appendingPathComponent(".build/test-fixtures/claude-local-json", isDirectory: true)
        let temporaryDirectory = fixtureDirectory.appendingPathComponent("tmp", isDirectory: true)
        let executable = fixtureDirectory.appendingPathComponent("report-tmpdir.sh")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        try Data("#!/bin/sh\nprintf '{\"tmpdir\":\"%s\"}' \"$TMPDIR\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let result = try await CodexRustBridge.readLocalJSON(
            executable: executable.path,
            arguments: [],
            temporaryDirectory: temporaryDirectory.path
        )

        XCTAssertEqual(result["tmpdir"] as? String, temporaryDirectory.path)
    }

    func testReadLocalJSONPassesIsolatedClaudeConfigDirectoryToChild() async throws {
        let fixtureDirectory = projectRoot().appendingPathComponent(".build/test-fixtures/claude-config-env", isDirectory: true)
        let configDirectory = fixtureDirectory.appendingPathComponent("account-a", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDirectory.path)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }

        let result = try await CodexRustBridge.readLocalJSON(
            executable: "/bin/sh",
            arguments: ["-c", #"printf '{"config":"%s","home":"%s"}' "$CLAUDE_CONFIG_DIR" "$HOME""#],
            claudeConfigDirectory: configDirectory.path
        )

        XCTAssertEqual(result["config"] as? String, configDirectory.path)
        XCTAssertEqual(result["home"] as? String, FileManager.default.homeDirectoryForCurrentUser.path,
                       "macOS must retain the real home to resolve the login Keychain")
    }

    func testReadLocalJSONRejectsMissingExplicitTemporaryDirectory() async {
        let root = projectRoot()
        let missingDirectory = root.appendingPathComponent(".build/test-fixtures/missing-claude-tmp", isDirectory: true)
        do {
            _ = try await CodexRustBridge.readLocalJSON(
                executable: "/usr/bin/true",
                arguments: [],
                temporaryDirectory: missingDirectory.path
            )
            XCTFail("missing temp directory must fail closed")
        } catch let error as CodexRustBridgeError {
            XCTAssertEqual(error, .invalidOutput)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
    }
}
