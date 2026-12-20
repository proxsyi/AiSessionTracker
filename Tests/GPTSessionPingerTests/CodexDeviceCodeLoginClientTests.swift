import Foundation
import XCTest
@testable import GPTTrackerFeature

final class CodexDeviceCodeLoginClientTests: XCTestCase {
    private var scratchRoot: URL!
    private var fixtureRoot: URL!

    override func setUpWithError() throws {
        let path = ProcessInfo.processInfo.environment["HERMES_TEST_SCRATCH"]
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".hermes/cache/scratch", isDirectory: true)
                .path
        scratchRoot = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        let values = try scratchRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw XCTSkip("test scratch root must be a non-symlink directory")
        }
        fixtureRoot = scratchRoot.appendingPathComponent("codex-device-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixtureRoot)
    }

    private var helperPath: String {
        if let override = ProcessInfo.processInfo.environment["AIS_CODEX_TRANSPORT_BIN"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return root.appendingPathComponent("RustCore/target/release/ais-codex-transport").path
    }

    private func writeFake(mode: String) throws -> (executable: String, processInfo: URL) {
        let processInfo = fixtureRoot.appendingPathComponent("fake-process.json")
        let executable = fixtureRoot.appendingPathComponent("fake-app-server")
        let script = """
        #!/usr/bin/python3
        import json, os, sys, time
        mode = sys.argv[2]
        with open(sys.argv[1], "w") as out:
            json.dump({"pid": os.getpid(), "codexHome": os.environ.get("CODEX_HOME"), "homePresent": "HOME" in os.environ}, out)
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            if method == "initialized":
                continue
            if method == "initialize":
                if mode == "preview-create-home":
                    os.makedirs(os.environ["CODEX_HOME"], mode=0o700, exist_ok=True)
                result = {"id": request["id"], "result": {}}
            elif method == "account/login/start":
                result = {"id": request["id"], "result": {"type": "chatgptDeviceCode", "loginId": "swift-login", "userCode": "WXYZ-1234", "verificationUrl": "https://auth.openai.com/codex/device"}}
            elif method == "account/read":
                result = {"id": request["id"], "result": {"account": {"type": "chatgpt", "email": "fixture@example.com", "planType": "plus", "workspaceName": None}, "requiresOpenaiAuth": True}}
            elif method == "account/rateLimits/read":
                result = {"id": request["id"], "result": {"accountId": "acct-fixture", "rateLimits": {}}}
            else:
                sys.exit(30)
            sys.stdout.write(json.dumps(result) + "\\n")
            sys.stdout.flush()
            if method == "account/login/start":
                if mode == "pending":
                    time.sleep(60)
                else:
                    time.sleep(0.1)
                    sys.stdout.write(json.dumps({"method": "account/login/completed", "params": {"success": True, "loginId": "swift-login"}}) + "\\n")
                    sys.stdout.flush()
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (executable.path, processInfo)
    }

    private func makeClient(profileURL: URL) -> CodexDeviceCodeLoginClient {
        CodexDeviceCodeLoginClient(
            helperPath: helperPath,
            codexHomePath: profileURL.path,
            timeoutSecs: 10
        )
    }

    func testPreviewIdentityModeDecodesUnconfirmedAccountObservation() async throws {
        let state = CodexDeviceCodeLoginStreamState(
            maxOutputBytes: 4096,
            previewIdentityLogin: true
        )
        var iterator = state.events.makeAsyncIterator()
        let startedJSON = #"{"event":"loginStarted","userCode":"WXYZ-1234","verificationUrl":"https://auth.openai.com/codex/device"}"#
        XCTAssertNil(state.append(Data((startedJSON + "\n").utf8)))
        let started = try await iterator.next()
        XCTAssertEqual(
            started,
            .started(
                userCode: "WXYZ-1234",
                verificationURL: try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
            )
        )

        let completedJSON = #"{"event":"loginCompleted","planType":"plus","usageBasedBilling":false,"accountObservation":{"schemaVersion":1,"status":"unconfirmedObservation","confirmed":false,"notice":"unconfirmed -- requires a human to confirm this is the intended account before it can be pinned.","accountId":"acct-fixture","email":"fixture@example.com","workspaceName":null,"planType":"plus","observedAtUnix":1700000000}}"#
        XCTAssertNil(state.append(Data((completedJSON + "\n").utf8)))
        let completed = try await iterator.next()
        XCTAssertEqual(
            completed,
            .unconfirmedObservation(
                CodexPreviewUnconfirmedAccountObservation(
                    accountId: "acct-fixture",
                    email: "fixture@example.com",
                    workspaceName: nil,
                    planType: "plus",
                    observedAtUnix: 1_700_000_000,
                    notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
                )
            )
        )
    }

    func testStandardLoginModeRejectsPreviewAccountObservation() {
        let state = CodexDeviceCodeLoginStreamState(maxOutputBytes: 4096)
        let startedJSON = #"{"event":"loginStarted","userCode":"WXYZ-1234","verificationUrl":"https://auth.openai.com/codex/device"}"#
        XCTAssertNil(state.append(Data((startedJSON + "\n").utf8)))
        let completedJSON = #"{"event":"loginCompleted","planType":"plus","usageBasedBilling":false,"accountObservation":{"schemaVersion":1,"status":"unconfirmedObservation","confirmed":false,"notice":"unconfirmed -- requires a human to confirm this is the intended account before it can be pinned.","accountId":"acct-fixture","email":"fixture@example.com","workspaceName":null,"planType":"plus","observedAtUnix":1700000000}}"#
        XCTAssertEqual(state.append(Data((completedJSON + "\n").utf8)), .invalidOutput)
    }

    func testPreviewClientStreamsAnUnconfirmedIdentityFromItsDedicatedHelperMode() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let profile = fixtureRoot.appendingPathComponent("isolated-preview-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let (fake, processInfo) = try writeFake(mode: "preview")
        let client = CodexPreviewDeviceCodeLoginClient(
            helperPath: helperPath,
            codexHomePath: profile.path,
            timeoutSecs: 10
        )
        let session = try client.start(
            executable: fake,
            arguments: [processInfo.path, "preview"]
        )

        var received: [CodexPreviewDeviceCodeLoginEvent] = []
        for try await event in session.events {
            received.append(event)
        }

        guard received.count == 2 else {
            XCTFail("expected start and unconfirmed identity events")
            return
        }
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        XCTAssertEqual(received[0], .started(userCode: "WXYZ-1234", verificationURL: verificationURL))
        guard case let .unconfirmedObservation(observation) = received[1] else {
            XCTFail("expected an unconfirmed identity observation")
            return
        }
        XCTAssertEqual(observation.accountId, "acct-fixture")
        XCTAssertEqual(observation.email, "fixture@example.com")
        XCTAssertNil(observation.workspaceName)
        XCTAssertEqual(observation.planType, "plus")
        XCTAssertGreaterThan(observation.observedAtUnix, 0)
        XCTAssertEqual(
            observation.notice,
            "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let childEnvironment = try JSONSerialization.jsonObject(
            with: Data(contentsOf: processInfo)
        ) as? [String: Any]
        XCTAssertEqual(childEnvironment?["codexHome"] as? String, profile.path)
        XCTAssertEqual(childEnvironment?["homePresent"] as? Bool, false)
    }

    func testPreviewLoginAllowsOfficialCLIToCreateMissingProfileHome() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let profile = fixtureRoot.appendingPathComponent("missing-isolated-preview-codex-home", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        let (fake, processInfo) = try writeFake(mode: "preview-create-home")
        let client = CodexPreviewDeviceCodeLoginClient(
            helperPath: helperPath,
            codexHomePath: profile.path,
            timeoutSecs: 10
        )
        let session = try client.start(
            executable: fake,
            arguments: [processInfo.path, "preview-create-home"]
        )

        var received: [CodexPreviewDeviceCodeLoginEvent] = []
        for try await event in session.events {
            received.append(event)
        }

        XCTAssertEqual(received.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profile.path))
        let childEnvironment = try JSONSerialization.jsonObject(
            with: Data(contentsOf: processInfo)
        ) as? [String: Any]
        XCTAssertEqual(childEnvironment?["codexHome"] as? String, profile.path)
        XCTAssertEqual(childEnvironment?["homePresent"] as? Bool, false)
    }

    func testStandardLoginStillRequiresAnExistingProfileHome() throws {
        let helper = fixtureRoot.appendingPathComponent("unused-login-helper")
        try "#!/bin/sh\nexit 0\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let missingProfile = fixtureRoot.appendingPathComponent("missing-standard-codex-home", isDirectory: true)
        let client = CodexDeviceCodeLoginClient(
            helperPath: helper.path,
            codexHomePath: missingProfile.path,
            timeoutSecs: 10
        )

        XCTAssertThrowsError(try client.start(executable: "/bin/true")) { error in
            XCTAssertEqual(error as? CodexRustBridgeError, .invalidOutput)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingProfile.path))
    }

    func testClientStreamsValidatedStartAndVerifiedAccountEvents() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let profile = fixtureRoot.appendingPathComponent("isolated-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let (fake, processInfo) = try writeFake(mode: "success")
        let session = try makeClient(profileURL: profile).start(
            executable: fake,
            arguments: [processInfo.path, "success"]
        )

        var received: [CodexDeviceCodeLoginEvent] = []
        for try await event in session.events {
            received.append(event)
        }

        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        XCTAssertEqual(received, [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .verified(planType: "plus", usageBasedBilling: false),
        ])
        let childEnvironment = try JSONSerialization.jsonObject(with: Data(contentsOf: processInfo)) as? [String: Any]
        XCTAssertEqual(childEnvironment?["codexHome"] as? String, profile.path)
        XCTAssertEqual(childEnvironment?["homePresent"] as? Bool, false)
    }

    func testCancelStopsTheHelperAndItsPendingAppServerChild() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let profile = fixtureRoot.appendingPathComponent("isolated-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let (fake, processInfo) = try writeFake(mode: "pending")
        let session = try makeClient(profileURL: profile).start(
            executable: fake,
            arguments: [processInfo.path, "pending"]
        )
        var iterator = session.events.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first, .started(
            userCode: "WXYZ-1234",
            verificationURL: try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        ))

        session.cancel()
        while try await iterator.next() != nil {}

        XCTAssertTrue(session.wasCancelled)
        let childEnvironment = try JSONSerialization.jsonObject(with: Data(contentsOf: processInfo)) as? [String: Any]
        let pid = try XCTUnwrap((childEnvironment?["pid"] as? NSNumber)?.int32Value)
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/kill")
        probe.arguments = ["-0", "\(pid)"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        probe.waitUntilExit()
        XCTAssertNotEqual(probe.terminationStatus, 0, "pending app-server child must be reaped on cancel")
    }

    func testStreamStateRejectsSingleChunkOverItsConfiguredOutputLimit() {
        let state = CodexDeviceCodeLoginStreamState(maxOutputBytes: 1024)
        XCTAssertEqual(state.append(Data(repeating: 0, count: 2048)), .outputTooLarge)
    }

    func testOversizedHelperOutputFailsClosed() async throws {
        let profile = fixtureRoot.appendingPathComponent("isolated-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let helper = fixtureRoot.appendingPathComponent("oversized-helper")
        let script = """
        #!/usr/bin/python3
        import sys
        sys.stdout.buffer.write(b"x" * 2048)
        sys.stdout.flush()
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var client = CodexDeviceCodeLoginClient(
            helperPath: helper.path,
            codexHomePath: profile.path,
            timeoutSecs: 1
        )
        client.maxOutputBytes = 1024
        let session = try client.start(executable: "/bin/true")
        var failure: CodexRustBridgeError?
        do {
            for try await _ in session.events {}
        } catch let error as CodexRustBridgeError {
            failure = error
        }

        XCTAssertEqual(failure, .outputTooLarge)
    }

    func testTimeoutAfterVerifiedEventStillStopsTheHelper() async throws {
        let profile = fixtureRoot.appendingPathComponent("isolated-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let helper = fixtureRoot.appendingPathComponent("delayed-helper")
        let script = """
        #!/usr/bin/python3
        import json, select, sys
        print(json.dumps({"event":"loginStarted","userCode":"WXYZ-1234","verificationUrl":"https://auth.openai.com/codex/device"}), flush=True)
        print(json.dumps({"event":"loginCompleted","planType":"plus","usageBasedBilling":False}), flush=True)
        readable, _, _ = select.select([sys.stdin], [], [], 7)
        if readable:
            sys.stdin.readline()
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let client = CodexDeviceCodeLoginClient(
            helperPath: helper.path,
            codexHomePath: profile.path,
            timeoutSecs: 1
        )
        let session = try client.start(executable: "/bin/true")
        var failure: CodexRustBridgeError?
        do {
            for try await _ in session.events {}
        } catch let error as CodexRustBridgeError {
            failure = error
        }

        XCTAssertEqual(failure, .timedOut)
    }
}
