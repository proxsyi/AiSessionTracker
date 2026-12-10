import Foundation
import XCTest
@testable import GPTTrackerFeature

/// Offline integration: Swift -> Rust helper binary -> fake
/// app-server executable. No live provider contact. The helper is
/// located from the repo layout (RustCore/target/release) or the
/// AIS_CODEX_TRANSPORT_BIN override; run
/// `cargo build --release --manifest-path RustCore/Cargo.toml` first.
final class CodexRustBridgeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-bridge-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var helperPath: String {
        if let override = ProcessInfo.processInfo.environment["AIS_CODEX_TRANSPORT_BIN"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // Tests/GPTSessionPingerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        return repoRoot
            .appendingPathComponent("RustCore/target/release/ais-codex-transport")
            .path
    }

    private func writeFake(mode: String) throws -> (executable: String, dump: String) {
        let script = """
        #!/usr/bin/python3
        import sys, json, os, time
        mode = sys.argv[1] if len(sys.argv) > 1 else "good"
        if len(sys.argv) > 2:
            with open(sys.argv[2], "w") as fh:
                fh.write(str(os.getpid()) + "\\n")
                fh.write("\\n".join(sorted(os.environ)))
        if mode == "hang":
            time.sleep(60)
            sys.exit(0)
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            method = req.get("method")
            if method == "initialized":
                continue
            rid = req.get("id")
            if method == "initialize":
                out = {"id": rid, "result": {}}
            elif method == "account/rateLimits/read":
                if mode == "flood":
                    sys.stdout.write("x" * 1200000 + "\\n")
                    sys.stdout.flush()
                    continue
                out = {"id": rid, "result": {"rateLimits": {
                    "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300},
                    "secondary": {"usedPercent": 60, "resetsAt": 9000, "windowDurationMins": 10080}}}}
            else:
                out = {"id": rid, "error": {"code": -32601, "message": "unknown method"}}
            sys.stdout.write(json.dumps(out) + "\\n")
            sys.stdout.flush()
        """
        let executable = tempDir.appendingPathComponent("fake-app-server")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)
        _ = mode
        return (executable.path, tempDir.appendingPathComponent("dump.txt").path)
    }

    func testBridgeReadsRateLimitsFromFakeAppServerWithoutAPIKeyFallback() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        // Sentinel that must never reach the helper or its child.
        setenv("OPENAI_API_KEY", "sentinel-must-not-leak", 1)
        defer { unsetenv("OPENAI_API_KEY") }

        let (executable, dump) = try writeFake(mode: "good")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let result = try await bridge.fetchRateLimitsJSON(
            executable: executable, arguments: ["good", dump])

        let rateLimits = try XCTUnwrap(result["rateLimits"] as? [String: Any])
        let primary = try XCTUnwrap(rateLimits["primary"] as? [String: Any])
        let secondary = try XCTUnwrap(rateLimits["secondary"] as? [String: Any])
        XCTAssertEqual(primary["usedPercent"] as? Int, 25)
        XCTAssertEqual(primary["resetsAt"] as? Int, 2000)
        XCTAssertEqual(secondary["usedPercent"] as? Int, 60)
        XCTAssertEqual(secondary["resetsAt"] as? Int, 9000)

        let dumpContents = try String(contentsOfFile: dump, encoding: .utf8)
        XCTAssertFalse(
            dumpContents.contains("OPENAI_API_KEY"),
            "app-server child inherited API-key environment: \(dumpContents)")
    }

    func testBridgeDeadlineKillsHangingFakeAndHelperChain() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "hang")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 1)
        let started = Date()
        do {
            _ = try await bridge.fetchRateLimitsJSON(
                executable: executable, arguments: ["hang", dump])
            XCTFail("hanging fake must fail closed at the deadline")
        } catch {
            // Expected: helper deadline (1s) closes the session.
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)

        // The fake child must have been killed and reaped, not orphaned.
        let dumpContents = try String(contentsOfFile: dump, encoding: .utf8)
        let pid = try XCTUnwrap(Int32(dumpContents.split(separator: "\n").first ?? ""))
        XCTAssertEqual(kill(pid, 0), -1, "fake app-server pid \(pid) still alive")
    }

    func testBridgeFailsClosedOnOverlongChildOutput() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "flood")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        do {
            _ = try await bridge.fetchRateLimitsJSON(
                executable: executable, arguments: ["flood", dump])
            XCTFail("overlong output must fail closed")
        } catch let error as CodexRustBridgeError {
            switch error {
            case .helperFailed:
                // Fixed sanitized case: no helper stderr content
                // ("line exceeds…") may ride along in the error.
                XCTAssertFalse(error.errorDescription?.contains("exceeds") ?? true)
            case .outputTooLarge:
                break
            default:
                XCTFail("unexpected bridge error: \(error)")
            }
        }

        // Cap teardown leaves no child behind (the helper kills and
        // reaps its flooding app-server child).
        let dumpContents = try String(contentsOfFile: dump, encoding: .utf8)
        if let pid = Int32(dumpContents.split(separator: "\n").first ?? "") {
            XCTAssertEqual(kill(pid, 0), -1, "flooding fake pid \(pid) still alive after cap")
        }
    }

    func testInjectableUsageRefreshEntryPointConvertsFakeAppServerTracks() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "good")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let (tracks, warning) = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["good", dump])

        XCTAssertNil(warning)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].preferenceID, "codex-rolling-5h")
        XCTAssertEqual(tracks[0].usedPercent, 25)
        XCTAssertEqual(tracks[0].windowSeconds, 18_000)
        XCTAssertEqual(tracks[0].resetsAt, Date(timeIntervalSince1970: 2000))
        XCTAssertEqual(tracks[1].preferenceID, "codex-weekly")
        XCTAssertEqual(tracks[1].usedPercent, 60)
        XCTAssertEqual(tracks[1].windowSeconds, 604_800)

        // Same semantics the shipped ping gate reads.
        let usage = GPTUsage(tracks: tracks, blockedFeatures: [], planType: nil, fetchedAt: Date())
        XCTAssertEqual(usage.rollingFiveHourPercent, 25)
        XCTAssertEqual(usage.weeklyPercent, 60)
        XCTAssertFalse(usage.blocksCodexPing)
    }

    private func writeFakeHelper(name: String, script: String) throws -> String {
        let executable = tempDir.appendingPathComponent(name)
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable.path
    }

    func testHelperStderrSecretNeverReachesErrorValue() async throws {
        let fake = try writeFakeHelper(name: "secret-helper", script: """
        #!/usr/bin/python3
        import sys
        print("SECRET-TOKEN-VALUE", file=sys.stderr)
        sys.exit(3)
        """)
        let bridge = CodexRustBridge(helperPath: fake, timeout: 5)
        do {
            _ = try await bridge.fetchRateLimitsJSON(executable: "unused")
            XCTFail("failing helper must throw")
        } catch let error as CodexRustBridgeError {
            XCTAssertEqual(error, .helperFailed)
            XCTAssertFalse(error.errorDescription?.contains("SECRET") ?? true)
            XCTAssertFalse(String(describing: error).contains("SECRET"))
        }
    }

    func testDescendantHoldingStdoutOpenCannotHangBridge() async throws {
        // Fake helper exits immediately, but its `sleep` descendant
        // inherits stdout and keeps the pipe open: EOF never
        // arrives. The watchdog (still active after exit because
        // completion requires BOTH events) must fire timedOut.
        let pidFile = tempDir.appendingPathComponent("descendant.pid").path
        let fake = try writeFakeHelper(name: "descendant-helper", script: """
        #!/usr/bin/python3
        import subprocess, sys
        child = subprocess.Popen(["sleep", "30"])
        with open(sys.argv[-1], "w") as fh:
            fh.write(str(child.pid))
        sys.exit(0)
        """)
        let bridge = CodexRustBridge(helperPath: fake, timeout: 1)
        let started = Date()
        do {
            _ = try await bridge.fetchRateLimitsJSON(
                executable: "unused", arguments: [pidFile])
            XCTFail("descendant holding stdout must not complete the bridge")
        } catch let error as CodexRustBridgeError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 12)

        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
        if let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            kill(pid, SIGKILL)
            // The descendant is reparented on helper exit; poll
            // briefly for the zombie to be reaped.
            var reaped = (kill(pid, 0) == -1)
            var attempts = 0
            while !reaped && attempts < 40 {
                Thread.sleep(forTimeInterval: 0.05)
                reaped = (kill(pid, 0) == -1)
                attempts += 1
            }
            XCTAssertTrue(reaped, "test descendant left alive")
        }
    }

    func testMapperAcceptsOnlyValidatedProviderWindows() {
        func tracks(_ primary: [String: Any]) -> [GPTUsageTrack] {
            UsageChecker.codexTracks(fromAppServerRateLimits: [
                "rateLimits": ["primary": primary],
            ])
        }

        // Valid: fraction preserved, genuine zero kept as zero.
        let valid = UsageChecker.codexTracks(fromAppServerRateLimits: [
            "rateLimits": [
                "primary": ["usedPercent": 25.5, "resetsAt": 2000, "windowDurationMins": 300],
                "secondary": ["usedPercent": 0, "resetsAt": 9000, "windowDurationMins": 10080],
            ],
        ])
        XCTAssertEqual(valid.count, 2)
        XCTAssertEqual(valid[0].usedPercentFraction, 25.5)
        XCTAssertEqual(valid[0].usedPercent, 25)
        XCTAssertEqual(valid[1].usedPercent, 0)
        XCTAssertEqual(valid[1].usedPercentFraction, 0.0)
        XCTAssertFalse(valid[1].isBlocked)

        // Out-of-range / mistyped percents: dropped, never clamped.
        for bad in [150.0, -1.0, 100.1] as [Any] {
            XCTAssertTrue(tracks(["usedPercent": bad, "windowDurationMins": 300]).isEmpty,
                          "percent \(bad) must be rejected")
        }
        XCTAssertTrue(tracks(["usedPercent": "25", "windowDurationMins": 300]).isEmpty)
        XCTAssertTrue(tracks(["usedPercent": true, "windowDurationMins": 300]).isEmpty)

        // Exactly 100 is valid and blocked.
        let full = tracks(["usedPercent": 100, "windowDurationMins": 300])
        XCTAssertEqual(full.count, 1)
        XCTAssertTrue(full[0].isBlocked)

        // Only exact 300/10080 durations map (fixed table, no
        // untrusted multiplication, no guessed windows).
        for badDuration in [301, 60, 1440, 0, -300] as [Any] {
            XCTAssertTrue(
                tracks(["usedPercent": 10, "windowDurationMins": badDuration]).isEmpty,
                "duration \(badDuration) must be rejected")
        }
        XCTAssertTrue(tracks(["usedPercent": 10]).isEmpty)
        XCTAssertTrue(tracks(["usedPercent": 10, "windowDurationMins": "300"]).isEmpty)

        // Negative reset: track kept, reset treated as unknown.
        let noReset = tracks(["usedPercent": 10, "resetsAt": -5, "windowDurationMins": 300])
        XCTAssertEqual(noReset.count, 1)
        XCTAssertNil(noReset[0].resetsAt)
    }
}
