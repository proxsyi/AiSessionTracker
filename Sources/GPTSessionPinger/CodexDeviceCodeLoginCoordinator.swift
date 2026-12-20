import Combine
import Foundation

@MainActor
protocol CodexDeviceCodeProfilePreparing {
    func prepareForLogin() throws -> URL
    func hasStoredCredentials() throws -> Bool
    func disconnect() throws
}

@MainActor
protocol CodexDeviceCodeLoginLaunching {
    func start(codexHomeURL: URL) throws -> any CodexDeviceCodeLoginSessionProtocol
}

protocol CodexDeviceCodeLoginSessionProtocol: AnyObject, Sendable {
    var events: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error> { get }
    var wasCancelled: Bool { get }
    func cancel()
}

extension CodexDeviceCodeLoginSession: CodexDeviceCodeLoginSessionProtocol {}

@MainActor
struct CodexAppServerLoginProfilePreparer: CodexDeviceCodeProfilePreparing {
    let applicationSupportURL: URL
    let bundleIdentifier: String?

    func prepareForLogin() throws -> URL {
        guard let bundleIdentifier else {
            throw CodexAppServerProfileStoreError.invalidBundleIdentifier
        }
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier
        )
        try profile.prepare()
        return profile.codexHomeURL
    }

    func hasStoredCredentials() throws -> Bool {
        guard let bundleIdentifier else {
            throw CodexAppServerProfileStoreError.invalidBundleIdentifier
        }
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier
        )
        return try profile.hasStoredCredentials()
    }

    func disconnect() throws {
        guard let bundleIdentifier else {
            throw CodexAppServerProfileStoreError.invalidBundleIdentifier
        }
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier
        )
        try profile.clearCredentials()
    }
}

@MainActor
struct CodexDeviceCodeLoginLauncher: CodexDeviceCodeLoginLaunching {
    let helperPath: String
    let executablePath: String
    var arguments = ["app-server"]
    var timeoutSecs = 300

    func start(codexHomeURL: URL) throws -> any CodexDeviceCodeLoginSessionProtocol {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw CodexRustBridgeError.invalidOutput
        }
        let client = CodexDeviceCodeLoginClient(
            helperPath: helperPath,
            codexHomePath: codexHomeURL.path,
            timeoutSecs: timeoutSecs
        )
        return try client.start(executable: executablePath, arguments: arguments)
    }
}

@MainActor
final class CodexDeviceCodeLoginCoordinator: ObservableObject {
    enum State: Equatable {
        case idle
        case savedCredentials
        case starting
        case awaitingVerification(userCode: String, verificationURL: URL)
        case connected(planType: String, usageBasedBilling: Bool)
        case failed(String)
        case cancelled
    }

    @Published private(set) var state: State = .idle

    private let profileStore: any CodexDeviceCodeProfilePreparing
    private let launcher: any CodexDeviceCodeLoginLaunching
    private let loginAllowed: Bool
    private let browserLoginExecutable: String?
    private var session: (any CodexDeviceCodeLoginSessionProtocol)?
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(
        profileStore: any CodexDeviceCodeProfilePreparing,
        launcher: any CodexDeviceCodeLoginLaunching,
        loginAllowed: Bool = true,
        browserLoginExecutable: String? = nil
    ) {
        self.profileStore = profileStore
        self.launcher = launcher
        self.loginAllowed = loginAllowed
        self.browserLoginExecutable = browserLoginExecutable
    }

    static func production(
        loginAllowed: Bool = true,
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> CodexDeviceCodeLoginCoordinator {
        let supportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let profileStore = CodexAppServerLoginProfilePreparer(
            applicationSupportURL: supportURL,
            bundleIdentifier: bundle.bundleIdentifier
        )
        let launcher = CodexDeviceCodeLoginLauncher(
            helperPath: CodexRustBridge.bundledHelperPath() ?? "",
            executablePath: CodexExecutableLocator.locate(fileManager: fileManager) ?? ""
        )
        return CodexDeviceCodeLoginCoordinator(
            profileStore: profileStore,
            launcher: launcher,
            loginAllowed: loginAllowed,
            browserLoginExecutable: launcher.executablePath
        )
    }

    /// Generate, but never run, the supported local browser login command.
    /// Keeping the profile path here prevents an app or user from accidentally
    /// repurposing the normal Codex config or copying its credentials.
    func prepareBrowserLoginCommand() throws -> String {
        guard loginAllowed, !isBusy, let executable = browserLoginExecutable,
              executable.hasPrefix("/") else { throw CodexRustBridgeError.invalidOutput }
        let profile = try profileStore.prepareForLogin()
        return Self.browserLoginCommand(executable: executable,
            codexHome: profile.path, home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    static func browserLoginCommand(executable: String, codexHome: String, home: String) -> String {
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "/usr/bin/env -i HOME=" + quote(home)
            + " PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
            + " CODEX_HOME=" + quote(codexHome) + " " + quote(executable)
            + " login -c " + quote("cli_auth_credentials_store=\"file\"")
    }

    func connect() {
        guard loginAllowed, !isBusy else { return }
        generation &+= 1
        let currentGeneration = generation
        state = .starting
        do {
            let codexHomeURL = try profileStore.prepareForLogin()
            let session = try launcher.start(codexHomeURL: codexHomeURL)
            self.session = session
            task = Task { [weak self] in
                await self?.consume(session, generation: currentGeneration)
            }
        } catch {
            state = .failed("Codex sign-in could not be started.")
        }
    }

    func cancel() {
        guard let session else { return }
        generation &+= 1
        session.cancel()
        task?.cancel()
        task = nil
        self.session = nil
        state = .cancelled
    }

    func disconnect() {
        guard loginAllowed, !isBusy else { return }
        generation &+= 1
        do {
            try profileStore.disconnect()
            state = .idle
        } catch {
            state = .failed("Saved Codex sign-in could not be cleared.")
        }
    }

    func refreshLocalStatus() {
        guard loginAllowed, !isBusy else { return }
        if case .connected = state { return }
        do {
            state = try profileStore.hasStoredCredentials() ? .savedCredentials : .idle
        } catch {
            state = .failed("Saved Codex sign-in could not be checked.")
        }
    }

    var isBusy: Bool {
        switch state {
        case .starting, .awaitingVerification: true
        default: false
        }
    }

    private func consume(_ session: any CodexDeviceCodeLoginSessionProtocol, generation token: UInt64) async {
        var sawStart = false
        var verifiedAccount: (planType: String, usageBasedBilling: Bool)?
        do {
            for try await event in session.events {
                guard token == generation, !Task.isCancelled else { return }
                switch event {
                case let .started(userCode, verificationURL):
                    guard !sawStart, verifiedAccount == nil else {
                        state = .failed("Codex sign-in could not be verified.")
                        session.cancel()
                        self.session = nil
                        task = nil
                        return
                    }
                    sawStart = true
                    state = .awaitingVerification(userCode: userCode, verificationURL: verificationURL)
                case let .verified(planType, usageBasedBilling):
                    guard sawStart, verifiedAccount == nil else {
                        state = .failed("Codex sign-in could not be verified.")
                        session.cancel()
                        self.session = nil
                        task = nil
                        return
                    }
                    verifiedAccount = (planType, usageBasedBilling)
                case .unconfirmedObservation:
                    state = .failed("Codex sign-in could not be verified.")
                    session.cancel()
                    self.session = nil
                    task = nil
                    return
                }
            }
            guard token == generation, !Task.isCancelled else { return }
            if let verifiedAccount {
                state = .connected(planType: verifiedAccount.planType, usageBasedBilling: verifiedAccount.usageBasedBilling)
            } else if session.wasCancelled {
                state = .cancelled
            } else {
                state = .failed("Codex sign-in could not be verified.")
            }
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            state = session.wasCancelled ? .cancelled : .failed("Codex sign-in could not be verified.")
        }
        guard token == generation else { return }
        self.session = nil
        task = nil
    }
}

enum CodexExecutableLocator {
    static func locate(fileManager: FileManager = .default) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [
            environment["PATH"].map { path in
                path.split(separator: ":").map { "\($0)/codex" }
            } ?? [],
            ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", "\(home)/.local/bin/codex"]
        ].flatMap { $0 }
        var seen = Set<String>()
        return candidates.first { path in
            seen.insert(path).inserted && fileManager.isExecutableFile(atPath: path)
        }
    }
}
