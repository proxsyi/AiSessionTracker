import XCTest

/// Checks the human-run preview script's argument parsing and confirmation
/// gate. Every run uses a fake "codex" that only writes a marker file when it
/// is started, and no test ever answers `yes`, so none can reach the script's
/// live observation step. The marker proves the executable was never started.
final class ParityPreviewScriptTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private var script: URL { root.appendingPathComponent("Scripts/run_codex_parity_preview.sh") }

    private struct Fake {
        var executable: URL
        var marker: URL
        var started: Bool { FileManager.default.fileExists(atPath: marker.path) }
    }

    private func makeFake() throws -> Fake {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("parity-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("started")
        let executable = dir.appendingPathComponent("fake-codex")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return Fake(executable: executable, marker: marker)
    }

    private struct Result {
        var status: Int32
        var output: String
    }

    /// Runs `launch` with the given arguments, stdin fed from `input` (a pipe).
    private func run(
        _ launch: String, _ arguments: [String], input: String = ""
    ) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch)
        process.arguments = arguments
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment["CARGO_NET_OFFLINE"] = "true"
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try? stdin.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    private func runScript(_ arguments: [String], input: String = "") throws -> Result {
        try run(script.path, arguments, input: input)
    }

    func testHelpWarnsThatItContactsARealAccountAndNeedsATerminal() throws {
        let result = try runScript(["--help"])
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("--codex-executable"))
        XCTAssertTrue(result.output.contains("real signed-in Codex account"))
        XCTAssertTrue(result.output.contains("does not run"))
        XCTAssertTrue(result.output.contains("interactive terminal"))
    }

    func testArgumentErrorsExitBeforeBuildingOrRunningAnything() throws {
        let fake = try makeFake()
        let notExecutable = fake.executable.deletingLastPathComponent().appendingPathComponent("plain")
        try "x".write(to: notExecutable, atomically: true, encoding: .utf8)

        let cases: [[String]] = [
            [],
            ["--codex-executable"],
            ["--codex-executable", "/nonexistent/codex"],
            ["--codex-executable", notExecutable.path],
            ["--codex-executable", fake.executable.path, "--timeout-secs", "0"],
            ["--codex-executable", fake.executable.path, "--timeout-secs", "301"],
            ["--codex-executable", fake.executable.path, "--timeout-secs", "ten"],
            ["--codex-executable", fake.executable.path, "--unknown"],
        ]
        for arguments in cases {
            let result = try runScript(arguments)
            XCTAssertEqual(result.status, 2, "\(arguments)\n\(result.output)")
            XCTAssertFalse(result.output.contains("Helper built"), "\(arguments)")
        }
        XCTAssertFalse(fake.started)
    }

    func testDryRunDescribesThePlanWithoutBuildingOrContacting() throws {
        let fake = try makeFake()
        let result = try runScript(["--codex-executable", fake.executable.path, "--dry-run"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("nothing was built and nothing was contacted"))
        XCTAssertTrue(result.output.contains("--observe-account"))
        XCTAssertTrue(result.output.contains("REAL signed-in Codex account"))
        XCTAssertFalse(result.output.contains("Helper built"))
        XCTAssertFalse(result.output.contains("UNCONFIRMED observation"))
        XCTAssertFalse(fake.started)
    }

    func testPipedInputIsRefusedEvenWhenItSaysYes() throws {
        let fake = try makeFake()
        let result = try runScript(["--codex-executable", fake.executable.path], input: "yes\nyes\n")
        XCTAssertEqual(result.status, 3, result.output)
        XCTAssertTrue(result.output.contains("interactive terminal"))
        XCTAssertFalse(result.output.contains("Helper built"))
        XCTAssertFalse(fake.started)
    }

    /// Anything other than the exact word `yes` typed at a real terminal
    /// aborts. A pseudo-terminal from `script` stands in for the person, and
    /// only negative answers are ever sent.
    func testAnythingButExactYesAtATerminalAborts() throws {
        let pty = "/usr/bin/script"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: pty), "script(1) unavailable")

        for answer in ["no\n", "YES\n", "y\n", "yes please\n", "\n", " yes\n"] {
            let fake = try makeFake()
            let result = try run(pty, ["-q", "/dev/null", script.path, "--codex-executable", fake.executable.path], input: answer)
            try XCTSkipIf(result.output.contains("cargo is required"), "cargo unavailable")
            XCTAssertTrue(result.output.contains("Type yes (exactly)"), "\(answer.debugDescription)\n\(result.output)")
            XCTAssertTrue(result.output.contains("Aborted. Nothing was contacted."), "\(answer.debugDescription)\n\(result.output)")
            XCTAssertNotEqual(result.status, 0)
            XCTAssertFalse(result.output.contains("UNCONFIRMED observation"))
            XCTAssertFalse(fake.started, "fake codex was started for \(answer.debugDescription)")
        }
    }

    func testScriptHasExactlyOneHelperInvocationAndNeverRunsConfirmPin() throws {
        let lines = try String(contentsOf: script, encoding: .utf8).components(separatedBy: "\n")
        let invocations = lines.filter { $0.contains("\"${HELPER}\" ") && !$0.contains("[ -x") }
        XCTAssertEqual(invocations.count, 1, "\(invocations)")
        XCTAssertTrue(invocations[0].contains("--observe-account"))

        // `--confirm-pin` may only be printed for the person, never executed.
        for line in lines where line.contains("--confirm-pin") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let printed = trimmed.hasPrefix("echo") || trimmed.hasPrefix("printf") || trimmed.hasPrefix("#")
            XCTAssertTrue(printed,"possible execution of confirm-pin: \(line)")
        }
    }

    func testScriptIsNotReferencedByBuildTestOrReleaseScripts() throws {
        let scripts = root.appendingPathComponent("Scripts")
        let entries = try XCTUnwrap(FileManager.default.enumerator(
            at: scripts, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ))
        for case let file as URL in entries {
            // Build-time dependencies are not project-authored scripts.
            if file.lastPathComponent == "node_modules" {
                entries.skipDescendants()
                continue
            }
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  file.lastPathComponent != "run_codex_parity_preview.sh" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("run_codex_parity_preview"), file.lastPathComponent)
        }
    }
}
