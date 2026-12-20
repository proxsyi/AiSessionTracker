import Foundation

public struct CodexPreviewUnconfirmedAccountObservation: Equatable, Sendable {
    public let accountId: String
    public let email: String
    public let workspaceName: String?
    public let planType: String
    public let observedAtUnix: Int64
    public let notice: String
}

enum CodexDeviceCodeLoginEvent: Equatable, Sendable {
    case started(userCode: String, verificationURL: URL)
    case verified(planType: String, usageBasedBilling: Bool)
    case unconfirmedObservation(CodexPreviewUnconfirmedAccountObservation)
}

public enum CodexPreviewDeviceCodeLoginEvent: Equatable, Sendable {
    case started(userCode: String, verificationURL: URL)
    case unconfirmedObservation(CodexPreviewUnconfirmedAccountObservation)
}

/// Preview-only access to Codex's official device-code flow. The app-server
/// owns credentials in the caller-supplied isolated CODEX_HOME; this adapter
/// exposes only an unconfirmed account identity for explicit user review.
public struct CodexPreviewDeviceCodeLoginClient {
    private let helperPath: String
    private let codexHomePath: String
    private let timeoutSecs: Int
    private let maxOutputBytes: Int

    public init(
        helperPath: String,
        codexHomePath: String,
        timeoutSecs: Int = 300,
        maxOutputBytes: Int = 16_384
    ) {
        self.helperPath = helperPath
        self.codexHomePath = codexHomePath
        self.timeoutSecs = timeoutSecs
        self.maxOutputBytes = maxOutputBytes
    }

    public func start(executable: String, arguments: [String] = ["app-server"]) throws -> CodexPreviewDeviceCodeLoginSession {
        var client = CodexDeviceCodeLoginClient(
            helperPath: helperPath,
            codexHomePath: codexHomePath,
            timeoutSecs: timeoutSecs,
            maxOutputBytes: maxOutputBytes
        )
        client.previewIdentityLogin = true
        return CodexPreviewDeviceCodeLoginSession(
            try client.start(executable: executable, arguments: arguments)
        )
    }
}

public final class CodexPreviewDeviceCodeLoginSession: @unchecked Sendable {
    private let session: CodexDeviceCodeLoginSession
    public let events: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>

    fileprivate init(_ session: CodexDeviceCodeLoginSession) {
        self.session = session
        let pair = AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(2)
        )
        self.events = pair.stream
        pair.continuation.onTermination = { [weak session] termination in
            guard case .cancelled = termination else { return }
            session?.cancel()
        }
        Task {
            do {
                for try await event in session.events {
                    switch event {
                    case let .started(userCode, verificationURL):
                        _ = pair.continuation.yield(.started(userCode: userCode, verificationURL: verificationURL))
                    case let .unconfirmedObservation(observation):
                        _ = pair.continuation.yield(.unconfirmedObservation(observation))
                    case .verified:
                        session.cancel()
                        pair.continuation.finish(throwing: CodexRustBridgeError.invalidOutput)
                        return
                    }
                }
                pair.continuation.finish()
            } catch {
                pair.continuation.finish(throwing: error)
            }
        }
    }

    public var wasCancelled: Bool { session.wasCancelled }

    public func cancel() { session.cancel() }
}

struct CodexDeviceCodeLoginClient {
    var helperPath: String
    var codexHomePath: String
    var timeoutSecs: Int = 300
    var maxOutputBytes = 16_384
    var previewIdentityLogin = false

    private static let environmentAllowlist = ["PATH", "LANG", "LC_ALL", "TMPDIR"]

    func start(executable: String, arguments: [String] = []) throws -> CodexDeviceCodeLoginSession {
        guard (1...900).contains(timeoutSecs),
              maxOutputBytes >= 1024,
              FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw FileManager.default.isExecutableFile(atPath: helperPath)
                ? CodexRustBridgeError.invalidOutput
                : CodexRustBridgeError.helperMissing
        }
        let profileURL = URL(fileURLWithPath: codexHomePath, isDirectory: true)
        guard codexHomePath.hasPrefix("/"),
              profileURL.standardizedFileURL.path == codexHomePath else {
            throw CodexRustBridgeError.invalidOutput
        }
        if previewIdentityLogin {
            // The official CLI may create a new isolated profile home. Check
            // existing path components without creating or following links.
            guard MultiAccountStorageLayout.pathComponentsAreSafeDirectories(profileURL) else {
                throw CodexRustBridgeError.invalidOutput
            }
        } else {
            guard let values = try? profileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else {
                throw CodexRustBridgeError.invalidOutput
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperPath)
        let loginMode = previewIdentityLogin ? "--preview-device-code-login" : "--device-code-login"
        process.arguments = [loginMode, executable, "\(timeoutSecs)"] + arguments
        var environment: [String: String] = [:]
        for key in Self.environmentAllowlist {
            if let value = ProcessInfo.processInfo.environment[key] {
                environment[key] = value
            }
        }
        environment["CODEX_HOME"] = codexHomePath
        process.environment = environment

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let session = CodexDeviceCodeLoginSession(
            process: process,
            inputPipe: inputPipe,
            outputPipe: outputPipe,
            errorPipe: errorPipe,
            timeout: TimeInterval(timeoutSecs + 5),
            maxOutputBytes: maxOutputBytes,
            previewIdentityLogin: previewIdentityLogin
        )
        try session.launch()
        return session
    }
}

/// Owns the helper process and the one-use event stream for an interactive login.
/// Cancellation is cooperative first: send `cancel\n`, let Rust drop/reap its
/// app-server child, then force-stop only if the helper ignores that boundary.
final class CodexDeviceCodeLoginSession: @unchecked Sendable {
    private let process: Process
    private let inputPipe: Pipe
    private let outputPipe: Pipe
    private let errorPipe: Pipe
    private let state: CodexDeviceCodeLoginStreamState
    private let inputLock = NSLock()
    private let deadlineLock = NSLock()
    private var inputClosed = false
    private var deadline: DispatchWorkItem?
    private let timeout: TimeInterval
    private let maxOutputBytes: Int

    var events: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error> { state.events }
    var wasCancelled: Bool { state.wasCancelled }

    fileprivate init(
        process: Process,
        inputPipe: Pipe,
        outputPipe: Pipe,
        errorPipe: Pipe,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        previewIdentityLogin: Bool
    ) {
        self.process = process
        self.inputPipe = inputPipe
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.timeout = timeout
        self.maxOutputBytes = maxOutputBytes
        self.state = CodexDeviceCodeLoginStreamState(
            maxOutputBytes: maxOutputBytes,
            previewIdentityLogin: previewIdentityLogin
        )
        state.setConsumerCancellationHandler { [weak self] in self?.cancel() }
    }

    deinit {
        if process.isRunning { requestStop(error: nil, userInitiated: true) }
    }

    fileprivate func launch() throws {
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                self?.outputEnded()
                return
            }
            if let error = self?.state.append(chunk) {
                self?.requestStop(error: error, userInitiated: false)
            }
        }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil }
            // Never retain or forward helper stderr.
        }
        process.terminationHandler = { [weak self] process in
            self?.state.processTerminated(status: process.terminationStatus)
            self?.cancelDeadline()
            self?.closeInput()
        }

        let item = DispatchWorkItem { [weak self] in
            self?.requestStop(error: .timedOut, userInitiated: false)
        }
        deadlineLock.lock()
        deadline = item
        deadlineLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + timeout,
            execute: item
        )

        do {
            try process.run()
        } catch {
            cancelDeadline()
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            state.failImmediately(.launchFailed)
            closeInput()
            throw CodexRustBridgeError.launchFailed
        }
    }

    func cancel() {
        requestStop(error: nil, userInitiated: true)
    }

    private func requestStop(error: CodexRustBridgeError?, userInitiated: Bool) {
        guard state.beginStop(error: error, userInitiated: userInitiated) else { return }
        inputLock.lock()
        if !inputClosed {
            inputClosed = true
            let handle = inputPipe.fileHandleForWriting
            try? handle.write(contentsOf: Data("cancel\n".utf8))
            try? handle.close()
        }
        inputLock.unlock()

        let process = self.process
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { process.terminate() }
        }
    }

    private func outputEnded() {
        if let error = state.stdoutEnded() {
            requestStop(error: error, userInitiated: false)
        }
    }

    private func closeInput() {
        inputLock.lock()
        defer { inputLock.unlock() }
        guard !inputClosed else { return }
        inputClosed = true
        try? inputPipe.fileHandleForWriting.close()
    }

    private func cancelDeadline() {
        deadlineLock.lock()
        let item = deadline
        deadline = nil
        deadlineLock.unlock()
        item?.cancel()
    }
}

private struct CodexAccountObservationPayload: Decodable {
    let schemaVersion: Int
    let status: String
    let confirmed: Bool
    let notice: String
    let accountId: String
    let email: String
    let workspaceName: String?
    let planType: String
    let observedAtUnix: Int64

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case status
        case confirmed
        case notice
        case accountId
        case email
        case workspaceName
        case planType
        case observedAtUnix
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.workspaceName) else {
            throw DecodingError.keyNotFound(
                CodingKeys.workspaceName,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing workspaceName")
            )
        }
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        status = try container.decode(String.self, forKey: .status)
        confirmed = try container.decode(Bool.self, forKey: .confirmed)
        notice = try container.decode(String.self, forKey: .notice)
        accountId = try container.decode(String.self, forKey: .accountId)
        email = try container.decode(String.self, forKey: .email)
        workspaceName = try container.decodeIfPresent(String.self, forKey: .workspaceName)
        planType = try container.decode(String.self, forKey: .planType)
        observedAtUnix = try container.decode(Int64.self, forKey: .observedAtUnix)
    }
}

private struct CodexDeviceCodeLoginPayload: Decodable {
    let event: String
    let userCode: String?
    let verificationUrl: String?
    let planType: String?
    let usageBasedBilling: Bool?
    let accountObservation: CodexAccountObservationPayload?
}

final class CodexDeviceCodeLoginStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>.Continuation
    let events: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>
    private let maxOutputBytes: Int
    private let previewIdentityLogin: Bool
    private let maxLineBytes = 4096
    private var buffer = Data()
    private var outputBytes = 0
    private var sawStarted = false
    private var sawVerified = false
    private var userCancelled = false
    private var stopSent = false
    private var terminalError: CodexRustBridgeError?
    private var outputEOF = false
    private var terminationStatus: Int32?
    private var finished = false
    private var consumerCancellationHandler: (() -> Void)?

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userCancelled
    }

    init(maxOutputBytes: Int, previewIdentityLogin: Bool = false) {
        self.maxOutputBytes = maxOutputBytes
        self.previewIdentityLogin = previewIdentityLogin
        let pair = AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(2)
        )
        self.events = pair.stream
        self.continuation = pair.continuation
    }

    func setConsumerCancellationHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        consumerCancellationHandler = handler
        lock.unlock()
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            self?.runConsumerCancellationHandler()
        }
    }

    func append(_ chunk: Data) -> CodexRustBridgeError? {
        var parsedEvents: [CodexDeviceCodeLoginEvent] = []
        var failure: CodexRustBridgeError?

        lock.lock()
        guard !finished, terminalError == nil else {
            lock.unlock()
            return nil
        }
        guard chunk.count <= maxOutputBytes - outputBytes else {
            terminalError = .outputTooLarge
            lock.unlock()
            return .outputTooLarge
        }
        outputBytes += chunk.count
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            guard newline <= maxLineBytes else {
                failure = .outputTooLarge
                break
            }
            var line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if line.last == 0x0D { line.removeLast() }
            guard let event = decode(line) else {
                failure = .invalidOutput
                break
            }
            switch event {
            case .started:
                guard !sawStarted, !sawVerified else {
                    failure = .invalidOutput
                    break
                }
                sawStarted = true
            case .verified:
                guard sawStarted, !sawVerified else {
                    failure = .invalidOutput
                    break
                }
                sawVerified = true
            case .unconfirmedObservation:
                guard previewIdentityLogin, sawStarted, !sawVerified else {
                    failure = .invalidOutput
                    break
                }
                sawVerified = true
            }
            if failure != nil { break }
            parsedEvents.append(event)
        }
        if failure == nil, buffer.count > maxLineBytes {
            failure = .outputTooLarge
        }
        if let failure { terminalError = failure }
        lock.unlock()

        for event in parsedEvents { _ = continuation.yield(event) }
        return failure
    }

    func stdoutEnded() -> CodexRustBridgeError? {
        lock.lock()
        if !buffer.isEmpty && terminalError == nil { terminalError = .invalidOutput }
        outputEOF = true
        let error = terminalError
        lock.unlock()
        finishIfReady()
        return error
    }

    func processTerminated(status: Int32) {
        lock.lock()
        terminationStatus = status
        lock.unlock()
        finishIfReady()
    }

    func beginStop(error: CodexRustBridgeError?, userInitiated: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        if userInitiated && sawVerified { return false }
        if userInitiated { userCancelled = true }
        if let error, terminalError == nil, !userCancelled { terminalError = error }
        guard !stopSent else { return false }
        stopSent = true
        return true
    }

    func failImmediately(_ error: CodexRustBridgeError) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        continuation.finish(throwing: error)
    }

    private func decode(_ line: Data) -> CodexDeviceCodeLoginEvent? {
        guard !line.isEmpty,
              let payload = try? JSONDecoder().decode(CodexDeviceCodeLoginPayload.self, from: line) else {
            return nil
        }
        switch payload.event {
        case "loginStarted":
            guard let code = payload.userCode,
                  !code.isEmpty,
                  code.utf8.count <= 128,
                  let rawURL = payload.verificationUrl,
                  rawURL.utf8.count <= 2048,
                  let url = URL(string: rawURL),
                  url.scheme == "https",
                  url.host == "auth.openai.com",
                  url.user == nil,
                  url.password == nil,
                  url.port == nil else { return nil }
            return .started(userCode: code, verificationURL: url)
        case "loginCompleted":
            guard let plan = payload.planType,
                  !plan.isEmpty,
                  plan.utf8.count <= 128,
                  let usageBasedBilling = payload.usageBasedBilling else { return nil }
            if previewIdentityLogin {
                guard let observation = payload.accountObservation,
                      usageBasedBilling == false,
                      observation.schemaVersion == 1,
                      observation.status == "unconfirmedObservation",
                      observation.confirmed == false,
                      observation.notice == "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned.",
                      observation.planType == plan,
                      observation.observedAtUnix > 0,
                      isValidIdentityField(observation.accountId, maximumUTF8Length: 1024),
                      isValidIdentityField(observation.email, maximumUTF8Length: 320),
                      observation.workspaceName.map({ isValidIdentityField($0, maximumUTF8Length: 256) }) ?? true else {
                    return nil
                }
                return .unconfirmedObservation(
                    CodexPreviewUnconfirmedAccountObservation(
                        accountId: observation.accountId,
                        email: observation.email,
                        workspaceName: observation.workspaceName,
                        planType: observation.planType,
                        observedAtUnix: observation.observedAtUnix,
                        notice: observation.notice
                    )
                )
            }
            guard payload.accountObservation == nil else { return nil }
            return .verified(planType: plan, usageBasedBilling: usageBasedBilling)
        default:
            return nil
        }
    }

    private func isValidIdentityField(_ value: String, maximumUTF8Length: Int) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maximumUTF8Length
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func runConsumerCancellationHandler() {
        lock.lock()
        let handler = consumerCancellationHandler
        lock.unlock()
        handler?()
    }

    private func finishIfReady() {
        lock.lock()
        guard !finished, outputEOF, let status = terminationStatus else {
            lock.unlock()
            return
        }
        finished = true
        let error = terminalError
        let completed = sawVerified
        let cancelled = userCancelled
        lock.unlock()

        if let error {
            continuation.finish(throwing: error)
        } else if cancelled || (status == 0 && completed) {
            continuation.finish()
        } else if status == 0 {
            continuation.finish(throwing: CodexRustBridgeError.invalidOutput)
        } else {
            continuation.finish(throwing: CodexRustBridgeError.helperFailed)
        }
    }
}
