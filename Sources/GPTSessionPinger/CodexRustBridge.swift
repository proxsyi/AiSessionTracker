import Foundation

/// Errors are FIXED, sanitized values only: no case carries helper
/// stderr, child output, or any other untrusted string. Child stderr
/// is discarded by the helper (`Stdio::null`) and never forwarded;
/// helper stderr is drained and dropped here (byte count only).
enum CodexRustBridgeError: Error, Equatable {
    case helperMissing
    case launchFailed
    case timedOut
    case outputTooLarge
    case helperFailed
    case invalidOutput
}

extension CodexRustBridgeError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .helperMissing: return "Rust transport helper is not bundled."
        case .launchFailed: return "Rust transport helper could not be launched."
        case .timedOut: return "Rust transport helper timed out."
        case .outputTooLarge: return "Rust transport helper output exceeded its bound."
        case .helperFailed: return "Rust transport helper failed."
        case .invalidOutput: return "Rust transport helper returned unreadable output."
        }
    }
}

/// Swift bridge to the Rust `ais-codex-transport` helper — the real
/// build boundary for the Rust app-server transport.
///
/// Safety contract, enforced here in addition to the helper's own:
/// - Output capture is byte-bounded; exceeding the cap terminates
///   the helper and fails closed.
/// - A watchdog terminates the helper (which also self-terminates
///   its app-server child); no unbounded wait anywhere. The
///   watchdog stays ACTIVE until completion is claimed — it is
///   cancelled only by the claiming path, never merely because the
///   process exited.
/// - Completion is event-driven: BOTH process termination and
///   stdout EOF must have been observed before returning, so final
///   buffered output cannot be dropped by racing termination, and
///   a descendant holding stdout open cannot hang the bridge (the
///   watchdog fires instead). No polling, no blocking reads in
///   handlers.
/// - The inherited helper environment is an ALLOWLIST (PATH/LANG/LC_ALL/TMPDIR).
///   Explicit profile variables are added only after path and permission checks;
///   Claude's private profile uses CLAUDE_CONFIG_DIR while keeping host HOME
///   so the CLI's home-level account metadata is isolated too. The helper also
///   spawns its SDK child with a cleared environment.
/// - Errors returned to callers are fixed sanitized cases; no
///   helper/child stderr content ever reaches the UI layer.
///
/// Production default is NOT this bridge: `UsageChecker.fetchUsage`
/// defaults to the `.web` route and the web session path remains
/// authoritative. The explicit `.rustFixture` route (tests only,
/// live production disabled) and the injectable entry point
/// `UsageChecker.refreshCodexTracksFromRustBridge` exercise this
/// bridge against offline fakes.
public struct CodexRustBridge {
    var helperPath: String
    var timeout: TimeInterval = 15
    var maxOutputBytes = 1_048_576
    /// Set only from an app-owned, per-bundle profile store. Ambient
    /// `CODEX_HOME` is deliberately never read or forwarded.
    var codexHomePath: String?
    var usesHostHomeForMetadata = false
    var temporaryDirectoryOverride: String? = nil
    var claudeConfigDirectoryOverride: String? = nil

    /// Allowlist (not denylist): the helper sees ONLY these inherited
    /// keys. Everything else — API keys, tokens, endpoints — is
    /// dropped, so no environment-based API billing fallback can be
    /// triggered through the bridge.
    private static let environmentAllowlist = ["PATH", "LANG", "LC_ALL", "TMPDIR"]

    /// Bundled helper location installed by Scripts/build_app.sh
    /// (`Contents/Resources/ais-codex-transport`, beside the wake
    /// helper). Nil when running unbundled (tests point elsewhere).
    static func bundledHelperPath() -> String? {
        Bundle.main.path(forResource: "ais-codex-transport", ofType: nil)
    }

    func fetchRateLimitsJSON(executable: String, arguments: [String] = []) async throws -> [String: Any] {
        try await runHelper(arguments: [executable, "\(max(1, Int(timeout)))"] + arguments)
    }

    /// Auth-gated paginated `model/list` discovery via the helper's
    /// `--models` mode. The helper proves ChatGPT subscription auth
    /// (`account/read`, non-usage-based) before any model call and
    /// validates every page against the catalog schema; Swift
    /// re-validates proof + pagination in `UsageChecker`.
    func fetchModelCatalogJSON(executable: String, arguments: [String] = []) async throws -> [String: Any] {
        try await runHelper(arguments: ["--models", executable, "\(max(1, Int(timeout)))"] + arguments)
    }

    /// Explicit read-only `--allowance` mode. The selected account
    /// scope and timeout travel ONLY as bounded typed JSON on the
    /// helper's stdin — never in `arguments`/argv, where any other
    /// local process could observe them via `ps`. The helper itself
    /// re-validates this payload before spawning anything; this
    /// bridge does not relax that contract by pre-trimming or
    /// coercing the scope.
    ///
    /// Not yet wired to any production refresh or ping path — see
    /// `UsageChecker.refreshCodexAllowanceFromRustBridge`, which is
    /// an injectable entry point exercised by tests/fixtures only.
    func fetchAllowance(
        executable: String,
        expectedAccountScope: String,
        timeoutSecs: Int,
        arguments: [String] = [],
        expectedSeatHash: String? = nil
    ) async throws -> [String: Any] {
        guard (1...300).contains(timeoutSecs) else {
            throw CodexRustBridgeError.invalidOutput
        }
        var input: [String: Any] = ["expectedAccountScope": expectedAccountScope, "timeoutSecs": timeoutSecs]
        if let expectedSeatHash { input["expectedSeatHash"] = expectedSeatHash }
        let stdinPayload = try JSONSerialization.data(withJSONObject: input)
        return try await runHelper(
            arguments: ["--allowance", executable] + arguments,
            stdin: stdinPayload)
    }

    /// Read only an already-verified account in an explicitly supplied
    /// isolated profile. Never falls back to the default CLI account.
    public static func readBoundProfileAllowance(
        helperPath: String, executable: String, profileHome: URL, expectedAccountScope: String, expectedEmail: String? = nil
    ) async throws -> [CodexAllowanceReading] {
        let path = profileHome.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        guard profileHome.isFileURL,
              path != home, !path.hasPrefix(home + "/"),
              profileHome.resolvingSymlinksInPath().path == path,
              ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue == 0o700
        else { throw CodexRustBridgeError.invalidOutput }
        guard let binding = CodexSeatBinding(expectedAccountScope) else { throw CodexRustBridgeError.invalidOutput }
        if let email = expectedEmail {
            guard let hash = CodexSeatBinding.emailHash(email), binding.seatHash == nil || binding.seatHash == hash else { throw CodexRustBridgeError.invalidOutput }
        }
        let result = try await Self(helperPath: helperPath, timeout: 20, codexHomePath: path)
            .fetchAllowance(executable: executable, expectedAccountScope: binding.workspace, timeoutSecs: 15,
                            arguments: ["app-server"], expectedSeatHash: binding.expectedHash(email: expectedEmail))
        guard let readings = CodexAllowanceEnvelopeDecoder.boundObservations(result, expectedAccountScope: binding.workspace)
        else { throw CodexRustBridgeError.invalidOutput }
        return readings
    }

    /// Read only the verified identity of a legacy isolated profile; no login or
    /// ping, no token reads, and no fallback to the normal Codex CLI home.
    public static func observeProfileIdentity(helperPath: String, executable: String, profileHome: URL) async throws -> (workspace: String, email: String) {
        let path = profileHome.standardizedFileURL.path
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        guard profileHome.isFileURL, path != defaultHome, !path.hasPrefix(defaultHome + "/"),
              profileHome.resolvingSymlinksInPath().path == path,
              ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue == 0o700
        else { throw CodexRustBridgeError.invalidOutput }
        let input = try JSONSerialization.data(withJSONObject: ["timeoutSecs": 15])
        let result = try await Self(helperPath: helperPath, timeout: 20, codexHomePath: path)
            .runHelper(arguments: ["--read-profile-identity", executable, "app-server"], stdin: input)
        guard result["schemaVersion"] as? Int == 1, result["status"] as? String == "unconfirmedObservation",
              result["confirmed"] as? Bool == false,
              let workspace = result["accountId"] as? String, let email = result["email"] as? String,
              let observed = CodexSeatBinding(workspace), observed.seatHash == nil, CodexSeatBinding.emailHash(email) != nil
        else { throw CodexRustBridgeError.invalidOutput }
        return (workspace, email)
    }

    /// Query the official catalog using an already-bound preview profile.
    public struct PreviewModelChoice: Sendable {
        public let id: String
        public let name: String
        public let efforts: [String]
    }

    public static func previewProfileModels(helperPath: String, executable: String, profileHome: URL,
                                            expectedAccountScope: String, expectedEmail: String? = nil) async throws -> [PreviewModelChoice] {
        // This both verifies the existing binding and rejects the default CLI home.
        _ = try await readBoundProfileAllowance(helperPath: helperPath, executable: executable,
            profileHome: profileHome, expectedAccountScope: expectedAccountScope, expectedEmail: expectedEmail)
        let bridge = Self(helperPath: helperPath, timeout: 20, codexHomePath: profileHome.path)
        guard let models = await UsageChecker.refreshCodexCatalogFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["app-server"]
        ) else { throw CodexRustBridgeError.invalidOutput }
        return models.map { PreviewModelChoice(id: $0.slug, name: $0.displayTitle, efforts: $0.selectableEfforts.map(\.id)) }
    }

    /// Shared bounded subprocess reader for the two CLI metadata adapters.
    /// Callers supply fixed executable paths and arguments, not shell text.
    public static func readLocalJSON(
        executable: String,
        arguments: [String],
        stdin: Data? = nil,
        temporaryDirectory: String? = nil,
        claudeConfigDirectory: String? = nil
    ) async throws -> [String: Any] {
        try await Self(
            helperPath: executable,
            timeout: 20,
            maxOutputBytes: 65_536,
            usesHostHomeForMetadata: true,
            temporaryDirectoryOverride: temporaryDirectory,
            claudeConfigDirectoryOverride: claudeConfigDirectory
        ).runHelper(arguments: arguments, stdin: stdin)
    }

    /// Bounded I/O for the packaged Claude ping runner. The caller must
    /// prepare explicit account-scoped consent and a provider-local slot.
    public static func runClaudePingHelper(executable: String, arguments: [String], stdin: Data, claudeConfigDirectory: String? = nil) async throws -> [String: Any] {
        guard URL(fileURLWithPath: executable).lastPathComponent == "ais-claude-cli-ping",
              stdin.count <= 4096 else { throw CodexRustBridgeError.invalidOutput }
        return try await Self(helperPath: executable, timeout: 80, maxOutputBytes: 2048,
                              usesHostHomeForMetadata: true,
                              claudeConfigDirectoryOverride: claudeConfigDirectory).runHelper(arguments: arguments, stdin: stdin)
    }

    public static func runBoundCodexPingHelper(executable: String, arguments: [String], stdin: Data,
                                              profileHome: URL) async throws -> [String: Any] {
        let path = profileHome.standardizedFileURL.path
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        guard URL(fileURLWithPath: executable).lastPathComponent == "ais-codex-cli-ping",
              stdin.count <= 4096, profileHome.isFileURL, path != defaultHome,
              !path.hasPrefix(defaultHome + "/"),
              profileHome.resolvingSymlinksInPath().path == path,
              ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue == 0o700
        else { throw CodexRustBridgeError.invalidOutput }
        return try await Self(helperPath: executable, timeout: 70, maxOutputBytes: 2048,
                              codexHomePath: path, usesHostHomeForMetadata: true)
            .runHelper(arguments: arguments, stdin: stdin)
    }

    /// Candidate-only terminal ping transport uses the same bounded subprocess I/O.
    func runTerminalHelper(arguments: [String], stdin: Data? = nil) async throws -> [String: Any] {
        try await runHelper(arguments: arguments, stdin: stdin)
    }

    private func runHelper(arguments: [String], stdin: Data? = nil) async throws -> [String: Any] {
        if let temporaryDirectoryOverride {
            let temporaryURL = URL(fileURLWithPath: temporaryDirectoryOverride, isDirectory: true)
            guard temporaryDirectoryOverride.hasPrefix("/"),
                  temporaryURL.standardizedFileURL.path == temporaryDirectoryOverride,
                  temporaryURL.resolvingSymlinksInPath().path == temporaryDirectoryOverride,
                  let values = try? temporaryURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else {
                throw CodexRustBridgeError.invalidOutput
            }
        }
        if let claudeConfigDirectoryOverride {
            let configURL = URL(fileURLWithPath: claudeConfigDirectoryOverride, isDirectory: true)
            let hostClaudeConfig = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude", isDirectory: true)
                .standardizedFileURL.path
            let attributes = try? FileManager.default.attributesOfItem(atPath: claudeConfigDirectoryOverride)
            let permissions = attributes?[.posixPermissions] as? NSNumber
            guard claudeConfigDirectoryOverride.hasPrefix("/"),
                  configURL.standardizedFileURL.path == claudeConfigDirectoryOverride,
                  configURL.resolvingSymlinksInPath().path == claudeConfigDirectoryOverride,
                  configURL.path != hostClaudeConfig,
                  !configURL.path.hasPrefix(hostClaudeConfig + "/"),
                  let values = try? configURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true,
                  permissions?.intValue == 0o700 else {
                throw CodexRustBridgeError.invalidOutput
            }
        }
        if let codexHomePath {
            let profileURL = URL(fileURLWithPath: codexHomePath, isDirectory: true)
            guard codexHomePath.hasPrefix("/"),
                  profileURL.standardizedFileURL.path == codexHomePath,
                  let values = try? profileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else {
                throw CodexRustBridgeError.invalidOutput
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = arguments

            var environment: [String: String] = [:]
            for key in Self.environmentAllowlist {
                if let value = ProcessInfo.processInfo.environment[key] {
                    environment[key] = value
                }
            }
            if let temporaryDirectoryOverride {
                environment["TMPDIR"] = temporaryDirectoryOverride
            }
            if let claudeConfigDirectoryOverride {
                environment["CLAUDE_CONFIG_DIR"] = claudeConfigDirectoryOverride
            }
            if let codexHomePath {
                environment["CODEX_HOME"] = codexHomePath
            }
            if usesHostHomeForMetadata {
                // Source these from the OS user, not ambient auth configuration.
                // The provider config override is not a login home. A synthetic
                // HOME prevents macOS CLI Keychain access for isolated profiles.
                environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
                environment["USER"] = NSUserName()
            }
            process.environment = environment

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            let stdinPipe: Pipe? = stdin != nil ? Pipe() : nil
            if let stdinPipe {
                process.standardInput = stdinPipe
            }

            let state = BridgeState()
            let maxOutput = maxOutputBytes

            // Event-driven completion: resume only once BOTH exit and
            // stdout EOF have been observed (claimed atomically in
            // BridgeState), or when the watchdog/launch path claims
            // first. The watchdog is cancelled exclusively by the
            // claiming path. Completion lives in BridgeFinisher (a
            // Sendable class) rather than concurrently-executed
            // local functions, which Swift 6 rejects.
            let finisher = BridgeFinisher(
                state: state,
                continuation: continuation,
                stdoutPipe: stdoutPipe,
                stderrPipe: stderrPipe
            )

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    state.markStdoutEOF()
                    finisher.finishFromEvent()
                    return
                }
                if case .tooLarge = state.appendStdout(chunk, cap: maxOutput) {
                    process.terminate()
                }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                // Drain so a verbose helper cannot wedge on a full
                // stderr pipe; count bytes only, retain nothing.
                let chunk = handle.availableData
                if !chunk.isEmpty {
                    state.discardStderr(chunk.count)
                }
            }

            let deadline = DispatchWorkItem {
                process.terminate()
                finisher.finishNow(.timedOut)
            }
            finisher.setDeadline(deadline)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + timeout + 5, execute: deadline)

            process.terminationHandler = { finished in
                // Do NOT cancel the watchdog here: if a descendant
                // keeps stdout open, EOF never arrives and the
                // watchdog must still fire. Completion requires
                // both events; whichever arrives second claims it.
                state.markTerminated(status: finished.terminationStatus)
                finisher.finishFromEvent()
            }

            do {
                try process.run()
            } catch {
                finisher.finishNow(.launchFailed)
                return
            }
            if let stdinPipe, let stdin {
                // Written off the pipe-handler queues, after launch,
                // so a non-trivial payload can never deadlock against
                // the child's own stdout backpressure. Closed
                // immediately after so the helper's bounded stdin
                // read sees EOF rather than hanging.
                let writeHandle = stdinPipe.fileHandleForWriting
                DispatchQueue.global(qos: .userInitiated).async {
                    writeHandle.write(stdin)
                    writeHandle.closeFile()
                }
            }
        }
    }
}

private final class BridgeState: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var finished = false
    private var tooLarge = false
    private var stdoutEOF = false
    private var terminated = false
    private var status: Int32 = -1

    /// Bytes of helper stderr discarded unread. Content is never
    /// retained, so it can never be forwarded to the UI layer.
    /// Written only via `discardStderr` under the lock.
    private(set) var discardedStderrBytes = 0

    /// All shared flags are lock-synchronized; no unsynchronized
    /// reads of mutable state anywhere.
    var stdoutTooLarge: Bool {
        lock.lock(); defer { lock.unlock() }
        return tooLarge
    }

    var terminationStatus: Int32 {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func discardStderr(_ byteCount: Int) {
        lock.lock(); defer { lock.unlock() }
        discardedStderrBytes += byteCount
    }

    func markStdoutEOF() {
        lock.lock(); defer { lock.unlock() }
        stdoutEOF = true
    }

    func markTerminated(status: Int32) {
        lock.lock(); defer { lock.unlock() }
        terminated = true
        self.status = status
    }

    /// Claim completion for the watchdog/launch paths (single-shot).
    func claimFinish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }

    /// Claim completion for the event path: only once BOTH process
    /// termination and stdout EOF have been observed (single-shot).
    func claimEventFinish() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard terminated, stdoutEOF, !finished else { return false }
        finished = true
        return true
    }

    enum AppendOutcome { case ok, tooLarge }

    func appendStdout(_ chunk: Data, cap: Int) -> AppendOutcome {
        lock.lock(); defer { lock.unlock() }
        if stdout.count + chunk.count > cap {
            tooLarge = true
            return .tooLarge
        }
        stdout.append(chunk)
        return .ok
    }

    var stdoutData: Data {
        lock.lock(); defer { lock.unlock() }
        return stdout
    }
}

/// Single-shot completion for one bridge invocation. A class (not
/// concurrently-executed local functions, which Swift 6 rejects):
/// readability handlers, the termination handler, and the watchdog
/// may all call in concurrently; `BridgeState` claims exactly one
/// finish, and only the claiming path cancels the watchdog.
private final class BridgeFinisher: @unchecked Sendable {
    private let state: BridgeState
    private let continuation: CheckedContinuation<[String: Any], Error>
    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let lock = NSLock()
    private var deadline: DispatchWorkItem?

    init(
        state: BridgeState,
        continuation: CheckedContinuation<[String: Any], Error>,
        stdoutPipe: Pipe,
        stderrPipe: Pipe
    ) {
        self.state = state
        self.continuation = continuation
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
    }

    func setDeadline(_ item: DispatchWorkItem) {
        lock.lock(); defer { lock.unlock() }
        deadline = item
    }

    private func cancelDeadline() {
        lock.lock()
        let item = deadline
        lock.unlock()
        item?.cancel()
    }

    private func detachHandlers() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
    }

    func finishFromEvent() {
        guard state.claimEventFinish() else { return }
        cancelDeadline()
        detachHandlers()
        if state.stdoutTooLarge {
            continuation.resume(throwing: CodexRustBridgeError.outputTooLarge)
        } else if state.terminationStatus == 0 {
            if let object = try? JSONSerialization.jsonObject(with: state.stdoutData) as? [String: Any] {
                continuation.resume(returning: object)
            } else {
                continuation.resume(throwing: CodexRustBridgeError.invalidOutput)
            }
        } else {
            // Fixed case only — helper stderr content is
            // never surfaced (not even sanitized).
            continuation.resume(throwing: CodexRustBridgeError.helperFailed)
        }
    }

    func finishNow(_ error: CodexRustBridgeError) {
        guard state.claimFinish() else { return }
        cancelDeadline()
        detachHandlers()
        continuation.resume(throwing: error)
    }
}
