import Combine
import Foundation
import GPTTrackerFeature
import AppKit

enum RustPreviewProjectDataDirectory {
    static func fileURL(named fileName: String, sourceFilePath: String) -> URL {
        let projectRoot = URL(fileURLWithPath: sourceFilePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
        return projectRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("preview-data", isDirectory: true)
            .appendingPathComponent(fileName)
            .standardizedFileURL
    }
}

/// Shared state for the fixture-only preview's menu page and native Settings
/// scene. Settings always receives an isolated, offline feature instance.
@MainActor
final class RustPreviewAppModel: ObservableObject {
    @Published var multiAccountStore: MultiAccountStore
    @Published private(set) var loginCoordinator: CodexPreviewAccountLoginCoordinator?
    @Published private(set) var loginError = false

    let multiAccountBridge: MultiAccountMenuBridge
    let multiAccountStoreFile: MultiAccountStoreFile
    let settingsFeature: GPTFeatureState
    private let loginSessionFactory: ((MultiAccountProfile) throws -> any CodexPreviewAccountLoginSessionProtocol)?
    private let codexPreviewCLIProfileStore: CodexPreviewCLIProfileStore?
    private let loginValidationGate: (() async -> Void)?
    private let loginValidationResultGate: (() async -> Void)?
    private let openExternalURL: (URL) -> Void
    private var nextLoginStore: (base: MultiAccountStore, next: MultiAccountStore)?
    private var loginTask: Task<Void, Never>?
    private(set) var confirmationTask: Task<Void, Never>?

    init(
        multiAccountBridge: MultiAccountMenuBridge = MultiAccountMenuBridge(),
        multiAccountStoreFile: MultiAccountStoreFile? = nil,
        settingsFeature: GPTFeatureState? = nil,
        loginSessionFactory: ((MultiAccountProfile) throws -> any CodexPreviewAccountLoginSessionProtocol)? = nil,
        codexPreviewCLIProfileStore: CodexPreviewCLIProfileStore? = nil,
        loginValidationGate: (() async -> Void)? = nil,
        loginValidationResultGate: (() async -> Void)? = nil,
        openExternalURL: ((URL) -> Void)? = nil
    ) {
        let resolvedStoreFile = multiAccountStoreFile ?? Self.defaultStoreFile()
        let historyURL: URL?
        if settingsFeature == nil {
            let url = Self.defaultHistoryFileURL()
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            historyURL = url
        } else {
            historyURL = nil
        }
        self.multiAccountBridge = multiAccountBridge
        self.multiAccountStoreFile = resolvedStoreFile
        self.multiAccountStore = resolvedStoreFile.load()
        self.loginSessionFactory = loginSessionFactory
        self.codexPreviewCLIProfileStore = codexPreviewCLIProfileStore
        self.loginValidationGate = loginValidationGate
        self.loginValidationResultGate = loginValidationResultGate
        self.openExternalURL = openExternalURL ?? { _ = NSWorkspace.shared.open($0) }
        self.settingsFeature = settingsFeature ?? GPTFeatureState(
            fixtureOnly: true,
            historyFileURL: historyURL,
            sideBySideOfflineMode: true
        )
    }

    func reloadMultiAccountStore() {
        multiAccountStore = multiAccountStoreFile.load()
    }

    func startCodexLogin(profileID: String) {
        guard let profile = multiAccountStore.profiles.first(where: { $0.id == profileID && $0.provider == .codex }) else { return }
        cancelCodexLogin()
        loginError = false
        nextLoginStore = nil
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { [weak self] observation in
                guard let self else { throw PreviewLoginError.unavailable }
                await self.loginValidationGate?()
                guard !Task.isCancelled else { throw CancellationError() }
                let baseStore = self.multiAccountStore
                let result = try await self.multiAccountBridge.applyStoreOperation(
                    .bindProviderIdentity(id: profile.id, providerAccountId: observation.accountId),
                    to: baseStore
                )
                guard result.ok, let next = result.store else { throw PreviewLoginError.rejected }
                await self.loginValidationResultGate?()
                guard !Task.isCancelled else { throw CancellationError() }
                self.nextLoginStore = (base: baseStore, next: next)
            },
            pinIdentity: { [weak self] _ in
                guard let self, let pending = self.nextLoginStore else { throw PreviewLoginError.rejected }
                guard self.multiAccountStore == pending.base,
                      self.multiAccountStoreFile.load() == pending.base else {
                    self.nextLoginStore = nil
                    throw PreviewLoginError.rejected
                }
                try MultiAccountStoreMutationCommit.persist(pending.next, file: self.multiAccountStoreFile) {
                    self.multiAccountStore = $0
                }
                self.nextLoginStore = nil
            }
        )
        loginCoordinator = coordinator
        loginTask = Task { @MainActor [weak self] in
            do {
                guard let self else { throw PreviewLoginError.unavailable }
                try Task.checkCancellation()
                let profileStore: CodexPreviewCLIProfileStore
                if let injectedStore = self.codexPreviewCLIProfileStore {
                    profileStore = injectedStore
                } else {
                    profileStore = CodexPreviewCLIProfileStore(
                        storageLayout: try MultiAccountStorageLayout(
                            bundleIdentifier: RustPreviewIdentity.bundleIdentifier
                        )
                    )
                }
                let home = try profileStore.prepareDirectory(for: profile)
                try Task.checkCancellation()

                let session: any CodexPreviewAccountLoginSessionProtocol
                if let factory = self.loginSessionFactory {
                    session = try factory(profile)
                } else {
                    let helper = MultiAccountMenuBridge.defaultHelperURL(name: "ais-codex-transport")
                    let client = CodexPreviewDeviceCodeLoginClient(helperPath: helper.path, codexHomePath: home.path)
                    session = try client.start(executable: Self.codexExecutablePath())
                }
                await coordinator.connect(using: session)
            } catch {
                if !Task.isCancelled { self?.loginError = true }
                coordinator.cancel()
            }
        }
    }

    func confirmCodexLogin() {
        guard let loginCoordinator else { return }
        confirmationTask = Task { await loginCoordinator.confirmObservedAccount(humanConfirmed: true) }
    }

    func cancelCodexLogin() {
        loginTask?.cancel()
        loginTask = nil
        confirmationTask?.cancel()
        confirmationTask = nil
        loginCoordinator?.cancel()
        nextLoginStore = nil
    }

    func openCodexVerificationPage(_ url: URL) {
        guard url.scheme == "https",
              url.host == "auth.openai.com",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443 else { return }
        openExternalURL(url)
    }

    private static func codexExecutablePath() throws -> String {
        if let executable = RustPreviewCodexExecutableLocator.locate(
            path: ProcessInfo.processInfo.environment["PATH"],
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        ) { return executable }
        throw PreviewLoginError.unavailable
    }

    private enum PreviewLoginError: Error { case unavailable, rejected }

    private static func defaultStoreFile() -> MultiAccountStoreFile {
        MultiAccountStoreFile(fileURL: MultiAccountStoreFile.defaultFileURL())
    }

    static func defaultHistoryFileURL(sourceFilePath: String) -> URL {
        RustPreviewProjectDataDirectory.fileURL(
            named: "gpt-usage-history.json",
            sourceFilePath: sourceFilePath
        )
    }

    private static func defaultHistoryFileURL() -> URL {
        defaultHistoryFileURL(sourceFilePath: #filePath)
    }
}

enum RustPreviewCodexExecutableLocator {
    static func locate(
        path: String?,
        homeDirectory: URL,
        fileManager: FileManager = .default,
        standardFallbackDirectories: [URL]? = nil
    ) -> String? {
        let pathCandidates = path?.split(separator: ":").map { directory in
            URL(fileURLWithPath: String(directory), isDirectory: true)
                .appendingPathComponent("codex").path
        } ?? []
        let fallbackDirectories = standardFallbackDirectories ?? [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true)
        ]
        var seen = Set<String>()
        return (pathCandidates + fallbackDirectories.map { $0.appendingPathComponent("codex").path })
            .first { seen.insert($0).inserted && fileManager.isExecutableFile(atPath: $0) }
    }
}
