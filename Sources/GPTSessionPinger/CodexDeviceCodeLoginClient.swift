import Foundation

/// Events emitted by the persistent Rust app-server login helper.
enum CodexDeviceCodeLoginEvent: Equatable, Sendable {
    case started(userCode: String, verificationURL: URL)
    case verified(planType: String, usageBasedBilling: Bool)
}

struct CodexDeviceCodeLoginClient {
    var helperPath: String
    var codexHomePath: String
    var timeoutSecs: Int = 300
    var maxOutputBytes = 16_384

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
              profileURL.standardizedFileURL.path == codexHomePath,
              let values = try? profileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true else {
            throw CodexRustBridgeError.invalidOutput
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperPath)
        process.arguments = ["--device-code-login", executable, "\(timeoutSecs)"] + arguments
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
            maxOutputBytes: maxOutputBytes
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
        maxOutputBytes: Int
    ) {
        self.process = process
        self.inputPipe = inputPipe
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
        self.timeout = timeout
        self.maxOutputBytes = maxOutputBytes
        self.state = CodexDeviceCodeLoginStreamState(maxOutputBytes: maxOutputBytes)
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

private struct CodexDeviceCodeLoginPayload: Decodable {
    let event: String
    let userCode: String?
    let verificationUrl: String?
    let planType: String?
    let usageBasedBilling: Bool?
}

final class CodexDeviceCodeLoginStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>.Continuation
    let events: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>
    private let maxOutputBytes: Int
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

    init(maxOutputBytes: Int) {
        self.maxOutputBytes = maxOutputBytes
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
            return .verified(planType: plan, usageBasedBilling: usageBasedBilling)
        default:
            return nil
        }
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
