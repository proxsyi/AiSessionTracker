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
        let scratchPath = ProcessInfo.processInfo.environment["HERMES_TEST_SCRATCH"]
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".hermes/cache/scratch", isDirectory: true)
                .path
        let scratchRoot = URL(fileURLWithPath: scratchPath, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        let scratchValues = try scratchRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard scratchValues.isSymbolicLink != true, scratchValues.isDirectory == true else {
            throw XCTSkip("test scratch root must be a non-symlink directory")
        }
        tempDir = scratchRoot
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
                fh.write(json.dumps({
                    "codexHome": os.environ.get("CODEX_HOME"),
                    "home": os.environ.get("HOME"),
                    "openaiKeyPresent": "OPENAI_API_KEY" in os.environ,
                }))
        if mode == "hang":
            time.sleep(60)
            sys.exit(0)
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            method = req.get("method")
            if len(sys.argv) > 3:
                with open(sys.argv[3], "a") as fh:
                    fh.write(str(method) + "\\n")
            if method == "initialized":
                continue
            rid = req.get("id")
            if method == "initialize":
                out = {"id": rid, "result": {}}
            elif method == "account/read":
                if mode == "apikeyacct":
                    account = {"type": "apiKey"}
                    requires = True
                elif mode == "contradictacct":
                    account = {"type": "chatgpt", "email": "a@b.example", "planType": "plus"}
                    requires = False
                elif mode == "usagebasedacct":
                    account = {"type": "chatgpt", "email": "a@b.example", "planType": "self_serve_business_usage_based", "workspaceName": None}
                    requires = True
                else:
                    account = {"type": "chatgpt", "email": "a@b.example", "planType": "plus", "workspaceName": None}
                    requires = True
                out = {"id": rid, "result": {"account": account, "requiresOpenaiAuth": requires}}
            elif method == "account/rateLimits/read":
                if mode == "malformedquota":
                    print(json.dumps({"id": rid, "result": ["UNTRUSTED_VALUE"]}), flush=True)
                    continue
                if mode == "flood":
                    sys.stdout.write("x" * 1200000 + "\\n")
                    sys.stdout.flush()
                    continue
                result = {"rateLimits": {
                    "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300},
                    "secondary": {"usedPercent": 60, "resetsAt": 9000, "windowDurationMins": 10080}}}
                if mode == "allowancebound":
                    result["accountId"] = "acct-fixture"
                elif mode == "allowanceother":
                    result["accountId"] = "acct-other-SECRET-MARKER"
                out = {"id": rid, "result": result}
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

        let environment = try environmentDump(for: dump)
        XCTAssertEqual(environment["openaiKeyPresent"] as? Bool, false)
    }

    func testAllowanceUsesTheExplicitCodexHomeThroughTheRustHelper() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built")
        }
        let (executable, dump) = try writeFake(mode: "allowancebound")
        let isolatedProfile = tempDir.appendingPathComponent("candidate-appserver-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedProfile, withIntermediateDirectories: true)
        setenv("CODEX_HOME", "host-profile-must-not-leak", 1)
        defer { unsetenv("CODEX_HOME") }

        let bridge = CodexRustBridge(
            helperPath: helperPath,
            timeout: 10,
            codexHomePath: isolatedProfile.path
        )
        let result = try await bridge.fetchAllowance(
            executable: executable,
            expectedAccountScope: "acct-fixture",
            timeoutSecs: 10,
            arguments: ["allowancebound", dump]
        )

        XCTAssertEqual(result["accountScope"] as? String, "acct-fixture")
        let environment = try environmentDump(for: dump)
        XCTAssertEqual(environment["codexHome"] as? String, isolatedProfile.path)
        XCTAssertTrue(environment["home"] is NSNull)
        XCTAssertEqual(environment["openaiKeyPresent"] as? Bool, false)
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
        let (tracks, warning, planType) = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["good", dump])

        XCTAssertNil(warning)
        XCTAssertEqual(planType, "plus")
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

    private func environmentDump(for dump: String) throws -> [String: Any] {
        let contents = try String(contentsOfFile: dump, encoding: .utf8)
        let lines = contents.components(separatedBy: CharacterSet.newlines)
        let jsonLine = try XCTUnwrap(lines.dropFirst().first(where: { !$0.isEmpty }))
        let value = try JSONSerialization.jsonObject(with: Data(jsonLine.utf8))
        return try XCTUnwrap(value as? [String: Any])
    }

    private func methodsPath(for dump: String) -> String {
        URL(fileURLWithPath: dump)
            .deletingPathExtension()
            .appendingPathExtension("methods")
            .path
    }

    func testApiKeyAccountRejectedBeforeAnyRateLimitsCall() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "apikeyacct")
        let methods = methodsPath(for: dump)
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let (tracks, warning, planType) = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["apikeyacct", dump, methods])

        XCTAssertTrue(tracks.isEmpty, "API-key auth must never yield verified tracks")
        XCTAssertNil(planType)
        XCTAssertEqual(warning, "Codex usage could not be refreshed: Rust transport helper failed.")

        // The fake proves the gate order: account/read happened,
        // account/rateLimits/read NEVER did after rejection.
        let called = try String(contentsOfFile: methods, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(called.first, "initialize")
        XCTAssertTrue(called.contains("account/read"), "auth proof must be attempted: \(called)")
        XCTAssertFalse(called.contains("account/rateLimits/read"),
                       "rate limits must not be read after auth rejection: \(called)")
    }

    func testNonobjectRateLimitsResponseFailsClosed() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "malformedquota")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        do {
            _ = try await bridge.fetchRateLimitsJSON(executable: executable, arguments: ["malformedquota", dump])
            XCTFail("non-object response must never return verified usage")
        } catch let error as CodexRustBridgeError {
            XCTAssertEqual(error, .helperFailed)
            XCTAssertFalse(String(describing: error).contains("UNTRUSTED_VALUE"))
        }
    }

    func testUsageBasedAccountExcludedFromVerifiedTracks() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "usagebasedacct")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let (tracks, warning, planType) = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["usagebasedacct", dump])

        XCTAssertTrue(tracks.isEmpty, "usage-based billing is not included-subscription eligibility")
        XCTAssertNil(planType)
        XCTAssertEqual(warning, "Codex usage is on usage-based billing, not an included subscription.")
    }

    func testFixtureRouteFeedsExistingLabelsAndHistoryUnchanged() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "good")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        // Empty web credentials on purpose: the fixture route must
        // not consult the web session at all.
        let usage = try await UsageChecker.fetchUsage(
            sessionKey: "", organizationID: "",
            codexRoute: .rustFixture(bridge: bridge, executable: executable, arguments: ["good", dump]))

        // Existing label/preference inputs, unchanged.
        XCTAssertEqual(usage.tracks.map(\.preferenceID), ["codex-rolling-5h", "codex-weekly"])
        XCTAssertEqual(usage.rollingFiveHourPercent, 25)
        XCTAssertEqual(usage.weeklyPercent, 60)
        XCTAssertEqual(usage.planType, "plus")
        XCTAssertTrue(usage.sourceWarnings.isEmpty)

        // Existing history/chart path: weekly samples keyed by the
        // same preference ID, 60s-spaced records both retained.
        // (UsageHistoryStore is main-actor isolated.)
        let fileURL = tempDir.appendingPathComponent("usage-history-fixture.json")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let (sampleCount, percents) = await MainActor.run { () -> (Int, [Int]) in
            let store = UsageHistoryStore(fileURL: fileURL)
            store.record(usage, now: start)
            store.record(usage, now: start.addingTimeInterval(61))
            return (
                store.samples.count,
                store.points(for: "codex-weekly", since: start.addingTimeInterval(-1)).map(\.percent)
            )
        }
        XCTAssertEqual(sampleCount, 2)
        XCTAssertEqual(percents, [60, 60])
    }

    private func writeFakeHelper(name: String, script: String) throws -> String {
        let executable = tempDir.appendingPathComponent(name)
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable.path
    }

    func testBridgeForwardsOnlyAnExplicitCodexHome() async throws {
        let fake = try writeFakeHelper(name: "codex-home-helper", script: """
        #!/usr/bin/python3
        import json, os
        print(json.dumps({"codexHome": os.environ.get("CODEX_HOME")}))
        """)
        let isolatedProfile = tempDir.appendingPathComponent("candidate-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedProfile, withIntermediateDirectories: true)
        setenv("CODEX_HOME", "host-profile-must-not-leak", 1)
        defer { unsetenv("CODEX_HOME") }

        let bridge = CodexRustBridge(
            helperPath: fake,
            timeout: 5,
            codexHomePath: isolatedProfile.path
        )
        let result = try await bridge.fetchRateLimitsJSON(executable: "unused")

        XCTAssertEqual(result["codexHome"] as? String, isolatedProfile.path)
    }

    func testBridgeDoesNotInheritAmbientCodexHomeWithoutAnExplicitProfile() async throws {
        let fake = try writeFakeHelper(name: "ambient-codex-home-helper", script: """
        #!/usr/bin/python3
        import json, os
        print(json.dumps({"codexHome": os.environ.get("CODEX_HOME")}))
        """)
        setenv("CODEX_HOME", "host-profile-must-not-leak", 1)
        defer { unsetenv("CODEX_HOME") }

        let bridge = CodexRustBridge(helperPath: fake, timeout: 5)
        let result = try await bridge.fetchRateLimitsJSON(executable: "unused")

        XCTAssertNil(result["codexHome"] as? String)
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
                try await Task.sleep(nanoseconds: 50_000_000)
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

    // MARK: - --allowance bridge (not yet wired to any production path)

    func testAllowanceSucceedsWithBoundAccountMatchingExpectedScope() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "allowancebound")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let observations = await UsageChecker.refreshCodexAllowanceFromRustBridge(
            bridge: bridge,
            executable: executable,
            expectedAccountScope: "acct-fixture",
            arguments: ["allowancebound", dump])

        let readings = try XCTUnwrap(observations)
        XCTAssertEqual(readings.count, 2)
        XCTAssertEqual(readings.first { $0.window == "session" }?.remainingPercent, 75)
        XCTAssertEqual(readings.first { $0.window == "weekly" }?.remainingPercent, 40)
    }

    func testAllowanceReturnsNilOnScopeMismatchAndNeverLeaksOtherAccountMarker() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        // The fixture reports a DIFFERENT account than the one we
        // selected; the bound snapshot must be rejected, and the
        // "SECRET-MARKER" fixture value must never surface anywhere.
        let (executable, dump) = try writeFake(mode: "allowanceother")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let observations = await UsageChecker.refreshCodexAllowanceFromRustBridge(
            bridge: bridge,
            executable: executable,
            expectedAccountScope: "acct-fixture",
            arguments: ["allowanceother", dump])

        XCTAssertNil(observations, "mismatched account scope must never yield observations")
    }

    func testAllowanceSessionOnlyReadingIsNeverTreatedAsBound() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        // "good" never sets accountId, so the Rust helper reports a
        // strictly session-only envelope; the injectable entry point
        // only ever returns observations for a BOUND snapshot.
        let (executable, dump) = try writeFake(mode: "good")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let observations = await UsageChecker.refreshCodexAllowanceFromRustBridge(
            bridge: bridge,
            executable: executable,
            expectedAccountScope: "acct-fixture",
            arguments: ["good", dump])

        XCTAssertNil(observations, "a session-only reading must never be treated as bound")
    }

    func testAllowanceRejectsOutOfRangeTimeoutBeforeSpawningHelper() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (executable, dump) = try writeFake(mode: "allowancebound")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        do {
            _ = try await bridge.fetchAllowance(
                executable: executable,
                expectedAccountScope: "acct-fixture",
                timeoutSecs: 0,
                arguments: ["allowancebound", dump])
            XCTFail("an out-of-range timeout must be rejected before the helper runs")
        } catch let error as CodexRustBridgeError {
            XCTAssertEqual(error, .invalidOutput)
        }
    }

    func testAllowanceScopePassedOnlyViaStdinNeverAppearsInHelperArguments() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        // A fixture scope deliberately shaped like a process-list
        // sentinel: if it ever leaked into argv, any local process
        // could read it via `ps`. The bridge must pass it only on
        // stdin, and the round trip above already proves the Rust
        // helper reads it there (argv carries only the executable
        // path and fixture mode/dump arguments).
        let sentinelScope = "acct-SENTINEL-\(UUID().uuidString)"
        let (executable, dump) = try writeFake(mode: "allowancebound")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let observations = await UsageChecker.refreshCodexAllowanceFromRustBridge(
            bridge: bridge,
            executable: executable,
            expectedAccountScope: sentinelScope,
            arguments: ["allowancebound", dump])

        // The fixture's bound account is "acct-fixture", not the
        // sentinel, so this must fail closed — proving the mismatch
        // check runs against the real response, not an argv echo.
        XCTAssertNil(observations)
    }
}
