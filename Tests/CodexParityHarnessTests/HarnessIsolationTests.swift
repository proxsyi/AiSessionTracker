import XCTest

/// The harness must stay unreachable from shipped code. These are
/// code-reading checks over the source tree and manifest.
final class HarnessIsolationTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func swiftFiles(under directory: String) throws -> [URL] {
        let base = root.appendingPathComponent(directory)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    func testNoShippedSourceReferencesTheHarness() throws {
        let files = try swiftFiles(under: "Sources")
            .filter {
                !$0.path.contains("/Sources/CodexParityHarness/")
                    && !$0.path.contains("/Sources/CombinedSessionTrackerRustPreview/")
                    && !$0.path.contains("/Sources/CodexParityPreview/")
            }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("CodexParityHarness"), file.lastPathComponent)
            XCTAssertFalse(text.contains("CodexAllowanceFallback"), file.lastPathComponent)
            XCTAssertFalse(text.contains("CodexAccountPin"), file.lastPathComponent)
            XCTAssertFalse(text.contains("observe-account"), file.lastPathComponent)
            XCTAssertFalse(text.contains("confirm-pin"), file.lastPathComponent)
        }
    }

    func testNoOtherTestTargetOrScriptReferencesTheHarness() throws {
        for directory in ["Tests/ClaudeSessionPingerTests", "Tests/GPTSessionPingerTests", "Scripts"] {
            let base = root.appendingPathComponent(directory)
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
            for case let file as URL in enumerator where !file.hasDirectoryPath {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                XCTAssertFalse(text.contains("CodexParityHarness"), file.path)
            }
        }
    }

    /// The harness may be linked only by fixture-only preview tools/apps and tests.
    func testOnlyPreviewToolsAndHarnessTestsDependOnTheHarness() throws {
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        var current: String?
        var dependents: [String] = []
        for line in manifest.components(separatedBy: "\n") {
            if let range = line.range(of: "name: \"") {
                current = String(line[range.upperBound...].prefix { $0 != "\"" })
            }
            if line.contains("dependencies:"), line.contains("\"CodexParityHarness\""), let current {
                dependents.append(current)
            }
        }
        XCTAssertEqual(dependents, ["CodexParityPreview", "CombinedSessionTrackerRustPreview", "CodexParityHarnessTests", "RustPreviewTests"])
    }

    func testPreviewToolIsNotPartOfAnyAppBuildOrReleaseScript() throws {
        for name in ["build_app.sh", "release.sh", "release_train.sh"] {
            let text = try String(contentsOf: root.appendingPathComponent("Scripts/\(name)"), encoding: .utf8)
            XCTAssertFalse(text.contains("CodexParityPreview"), name)
            XCTAssertFalse(text.contains("run_codex_parity_preview"), name)
        }
    }

    /// The formatter and its tool may only format fixtures: no process,
    /// network or helper spawning anywhere in them.
    func testFormatterAndPreviewToolNeverStartProcessesOrConnections() throws {
        let files = try swiftFiles(under: "Sources/CodexParityPreview")
            + [root.appendingPathComponent("Sources/CodexParityHarness/CodexParityComparison.swift")]
        let forbidden = ["Process(", "NSTask", "posix_spawn", "execv", "system(", "URLSession", "NWConnection", "popen"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for token in forbidden {
                XCTAssertFalse(text.contains(token), "\(file.lastPathComponent) uses \(token)")
            }
        }
    }

    func testHarnessHasNoProductionImports() throws {
        for file in try swiftFiles(under: "Sources/CodexParityHarness") {
            let imports = try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: "\n").filter { $0.hasPrefix("import ") }
            XCTAssertEqual(imports, ["import Foundation"], file.lastPathComponent)
        }
    }
}
