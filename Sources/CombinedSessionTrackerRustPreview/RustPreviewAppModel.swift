import Combine
import Foundation
import GPTTrackerFeature
import TrackerDesignSystem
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
    @Published var selectedProvider: PreviewProvider = .codex
    @Published private(set) var loginCoordinator: CodexPreviewAccountLoginCoordinator?
    @Published private(set) var loginError = false
    @Published private(set) var profileUsage: [String: [MultiAccountReading]] = [:]
    @Published private(set) var isRefreshingUsage = false
    @Published private(set) var claudeLoginState: ClaudeProfileLoginState?
    lazy var pingScheduler = RustPreviewPingScheduler(defaults: RustPreviewIdentity.appPreferences)
    private var claudeLoginTask: Task<Void, Never>?
    private let claudeEnrollmentCLI: ClaudeProfileEnrollmentCLI?
    var allowsClaudeSignIn: Bool { claudeEnrollmentCLI != nil }

    let multiAccountBridge: MultiAccountMenuBridge
    let multiAccountStoreFile: MultiAccountStoreFile
    let accountDisplaySettings: RustPreviewAccountDisplaySettingsModel
    let settingsFeature: GPTFeatureState
    lazy var claudeSettingsFeature: GPTFeatureState = {
        // Separate preferences, with all legacy GPT provider I/O disabled.
        let suite = "\(RustPreviewIdentity.bundleIdentifier).claude-settings"
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("Unable to open isolated Claude Settings preferences.")
        }
        let history = multiAccountStoreFile.fileURL.deletingLastPathComponent().appendingPathComponent("claude-settings-history.json")
        return GPTFeatureState(fixtureOnly: true, historyFileURL: history, sideBySideOfflineMode: true,
                               isolatedFixtureDefaults: defaults)
    }()
    lazy var claudeWeeklyHistory = TrackerWeeklyHistoryStore(
        storageFolder: "SessionTrackerRustPreview",
        fileURL: multiAccountStoreFile.fileURL.deletingLastPathComponent().appendingPathComponent("claude-weekly-samples.json")
    )
    private var previousClaudeStatus: String?
    let allowsLiveSignIn: Bool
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
        accountDisplaySettings: RustPreviewAccountDisplaySettingsModel? = nil,
        settingsFeature: GPTFeatureState? = nil,
        allowsLiveSignIn: Bool = true,
        loginSessionFactory: ((MultiAccountProfile) throws -> any CodexPreviewAccountLoginSessionProtocol)? = nil,
        codexPreviewCLIProfileStore: CodexPreviewCLIProfileStore? = nil,
        claudeEnrollmentCLI: ClaudeProfileEnrollmentCLI? = nil,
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
        self.selectedProvider = RustPreviewIdentity.appPreferences.bool(forKey: "claudeStartup") ? .claude : .codex
        self.accountDisplaySettings = accountDisplaySettings ?? RustPreviewAccountDisplaySettingsModel()
        self.settingsFeature = settingsFeature ?? GPTFeatureState(
            fixtureOnly: true,
            historyFileURL: historyURL,
            sideBySideOfflineMode: true
        )
        self.allowsLiveSignIn = allowsLiveSignIn
        self.loginSessionFactory = loginSessionFactory
        self.codexPreviewCLIProfileStore = codexPreviewCLIProfileStore
        self.claudeEnrollmentCLI = claudeEnrollmentCLI
        self.loginValidationGate = loginValidationGate
        self.loginValidationResultGate = loginValidationResultGate
        self.openExternalURL = openExternalURL ?? { _ = NSWorkspace.shared.open($0) }
    }

    func startPingScheduler() {
        guard Bundle.main.bundleIdentifier == "com.proxsyi.sessiontracker.rustpreview.menubardev.signin" else { return }
        pingScheduler.start(profiles: { [weak self] in
            guard let self else { return [] }
            return self.multiAccountStoreFile.load().profiles
        }, send: { [weak self] profile, account, model, due in
            guard let self else { return .blocked }
            let executable = switch profile.provider {
            case .claude: self.claudeEnrollmentCLI?.executable.path
            case .codex: try? Self.codexExecutablePath()
            }
            guard let executable else { return .blocked }
            return await RustPreviewPingDispatch.send(profile: profile, expected: account, model: model,
                date: due, storage: self.multiAccountStoreFile.fileURL.deletingLastPathComponent(), cli: executable)
        })
    }

    func reloadMultiAccountStore() {
        multiAccountStore = multiAccountStoreFile.load()
    }

    func refreshProfileUsage() async {
        guard !isRefreshingUsage else { return }
        reloadMultiAccountStore()
        let profiles = multiAccountStore.profiles.filter { $0.authState == .signedIn && $0.providerAccountId != nil }
        let claude = claudeEnrollmentCLI
        let codexStore = codexPreviewCLIProfileStore
        guard claude != nil || codexStore != nil else { return }
        isRefreshingUsage = true
        let previousUsage = profileUsage
        profileUsage = [:]
        defer { isRefreshingUsage = false }

        // Use small batches so every saved profile is queried independently
        // without dispatching an unbounded number of CLI subprocesses.
        for start in stride(from: 0, to: profiles.count, by: 3) {
            guard !Task.isCancelled else { return }
            let batch = profiles[start..<min(start + 3, profiles.count)]
            await withTaskGroup(of: (MultiAccountProfile, [MultiAccountReading]).self) { group in
                for profile in batch {
                    group.addTask { @MainActor in
                        (profile, await Self.readVerifiedUsage(profile, claude: claude, codexStore: codexStore))
                    }
                }
                for await (profile, readings) in group {
                    guard !Task.isCancelled,
                          self.multiAccountStore.profiles.contains(where: {
                              $0.id == profile.id && $0.provider == profile.provider
                                  && $0.providerAccountId == profile.providerAccountId && $0.authState == .signedIn
                          }) else { continue }
                    self.profileUsage[profile.id] = readings
                    if profile.provider == .claude {
                        self.processClaudeReadings(profile, readings: readings, previous: previousUsage[profile.id] ?? [])
                    }
                }
            }
        }
        if claude != nil && !Task.isCancelled { await refreshClaudeServiceAlerts() }
    }

    static func claudeHistoryKey(_ profile: MultiAccountProfile) -> String? {
        guard profile.provider == .claude, profile.authState == .signedIn,
              let identity = profile.providerAccountId, !identity.isEmpty else { return nil }
        return "claude:\(profile.id):\(identity)"
    }

    private func processClaudeReadings(_ profile: MultiAccountProfile, readings: [MultiAccountReading], previous: [MultiAccountReading]) {
        guard let key = Self.claudeHistoryKey(profile) else { return }
        let preferences = RustPreviewIdentity.appPreferences
        let alertsEnabled = preferences.bool(forKey: TrackerTerminalPreferences.claudeAlerts)
        for reading in readings where reading.accountId == profile.id && reading.freshness == .fresh && !reading.refreshFailed {
            guard let percent = reading.usedPercent, percent.isFinite, (0...100).contains(percent) else { continue }
            if reading.window == .weekly, preferences.bool(forKey: TrackerTerminalPreferences.claudeHistory) {
                claudeWeeklyHistory.record(trackID: key, percent: Int(percent.rounded()),
                    reset: reading.resetsAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) })
            }
            guard alertsEnabled,
                  let prior = previous.first(where: {
                      $0.accountId == profile.id && $0.window == reading.window && $0.scope == reading.scope
                          && $0.freshness == .fresh && !$0.refreshFailed
                  }), let before = prior.usedPercent else { continue }
            let track = reading.window == .weekly ? "claude-weekly" : "claude-rolling-5h"
            if prior.resetsAtUnix == reading.resetsAtUnix,
               let threshold = claudeSettingsFeature.configuredThresholds(for: track)
                    .filter({ before < Double($0) && percent >= Double($0) }).max() {
                TrackerNotifications.shared.send(provider: .claude,
                    event: "usage-\(profile.id)-\(track)-\(threshold)", title: "Claude usage reached \(threshold)%",
                    body: "\(profile.label) · \(reading.window.displayName) usage")
            }
            if reading.window == .fiveHour, before >= 100, percent < 100,
               prior.resetsAtUnix != reading.resetsAtUnix,
               preferences.object(forKey: "claudeSessionAvailable") as? Bool ?? true {
                TrackerNotifications.shared.send(provider: .claude, event: "available-\(profile.id)",
                    title: "Claude session available", body: profile.label)
            }
        }
    }

    /// Public status check only, without provider credentials. Runs on Refresh,
    /// not as background traffic. A failed check does not imply an outage.
    private func refreshClaudeServiceAlerts() async {
        let preferences = RustPreviewIdentity.appPreferences
        guard preferences.bool(forKey: TrackerTerminalPreferences.claudeAlerts),
              let url = URL(string: "https://status.claude.com/api/v2/status.json") else {
            previousClaudeStatus = nil
            return
        }
        let request = URLRequest(url: url, timeoutInterval: 5)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = json["status"] as? [String: Any],
              let state = status["indicator"] as? String,
              ["none", "minor", "major", "critical"].contains(state),
              preferences.bool(forKey: TrackerTerminalPreferences.claudeAlerts) else { return }
        let category = state == "none" ? "none" : state == "minor" ? "degraded" : "outage"
        defer { previousClaudeStatus = category }
        guard category != "none", category != previousClaudeStatus else { return }
        let key = category == "outage" ? "claudeOutageAlerts" : "claudeDegradedAlerts"
        guard preferences.object(forKey: key) as? Bool ?? true else { return }
        TrackerNotifications.shared.send(provider: .claude, event: "service-\(category)",
            title: category == "outage" ? "Claude service outage" : "Claude service degraded",
            body: "Reported by the Claude status page.")
    }

    private static func readVerifiedUsage(
        _ profile: MultiAccountProfile, claude: ClaudeProfileEnrollmentCLI?, codexStore: CodexPreviewCLIProfileStore?
    ) async -> [MultiAccountReading] {
        do {
            switch profile.provider {
            case .claude:
                guard let claude else { return [] }
                return try await claude.readUsage(profile: profile)
            case .codex:
                guard let codexStore, let expected = profile.providerAccountId else { return [] }
                let dir = try codexStore.directoryURL(for: profile)
                let helper = MultiAccountMenuBridge.defaultHelperURL(name: "ais-codex-transport")
                return try await CodexRustBridge.readBoundProfileAllowance(
                    helperPath: helper.path, executable: codexExecutablePath(),
                    profileHome: dir, expectedAccountScope: expected
                ).map { reading in
                    let window: MultiAccountWindow = reading.window == "session" ? .fiveHour : .weekly
                    return MultiAccountReading(
                        accountId: profile.id, window: window, scope: "codex:\(reading.window):v1",
                        usedPercent: 100 - reading.remainingPercent, totalCapacity: nil,
                        resetsAtUnix: reading.resetsAtUnix, freshness: .fresh, refreshFailed: false
                    )
                }
            }
        } catch { return [] }
    }

    func startCodexLogin(profileID: String) {
        guard allowsLiveSignIn else { return }
        guard let profile = multiAccountStore.profiles.first(where: { $0.id == profileID && $0.provider == .codex }) else { return }
        startCodexLogin(profile: profile, isNew: false)
    }

    func enrollCodexProfile(named label: String) {
        guard allowsLiveSignIn else { return }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = "codex:\(UUID().uuidString.lowercased())"
        startCodexLogin(profile: MultiAccountProfile(
            id: id, provider: .codex, label: name,
            email: nil, workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedOut, scheduleOwner: "\(id)-schedule", lastRefreshUnix: nil
        ), isNew: true)
    }

    private func startCodexLogin(profile: MultiAccountProfile, isNew: Bool) {
        cancelClaudeLogin()
        cancelCodexLogin()
        loginError = false
        nextLoginStore = nil
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { [weak self] observation in
                guard let self else { throw PreviewLoginError.unavailable }
                await self.loginValidationGate?()
                guard !Task.isCancelled else { throw CancellationError() }
                let baseStore = self.multiAccountStore
                // A new profile exists only in memory until account
                // verification succeeds and the user confirms the identity.
                let bindingBase: MultiAccountStore
                if isNew {
                    let added = try await self.multiAccountBridge.applyStoreOperation(.addProfile(profile), to: baseStore)
                    guard added.ok, let pending = added.store else { throw PreviewLoginError.rejected }
                    bindingBase = pending
                } else {
                    bindingBase = baseStore
                }
                let result = try await self.multiAccountBridge.applyStoreOperation(
                    .bindProviderIdentity(id: profile.id, providerAccountId: observation.accountId),
                    to: bindingBase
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
                Task { await self.refreshProfileUsage() }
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

    func enrollClaudeProfile(named label: String) {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let id = "claude:\(UUID().uuidString.lowercased())"
        startClaudeLogin(profile: MultiAccountProfile(
            id: id, provider: .claude, label: name, email: nil,
            workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedOut, scheduleOwner: "\(id)-schedule", lastRefreshUnix: nil
        ), isNew: true)
    }

    func startClaudeLogin(profileID: String) {
        guard let profile = multiAccountStore.profiles.first(where: { $0.id == profileID && $0.provider == .claude })
        else { return }
        startClaudeLogin(profile: profile, isNew: false)
    }

    private func startClaudeLogin(profile: MultiAccountProfile, isNew: Bool) {
        guard let cli = claudeEnrollmentCLI else { return }
        cancelCodexLogin()
        cancelClaudeLogin()
        claudeLoginState = .waiting
        claudeLoginTask = Task { [weak self] in
            do {
                let identity = try await cli.signIn(profile: profile, isNew: isNew)
                try Task.checkCancellation()
                self?.claudeLoginState = .confirm(profile, identity, isNew)
            } catch {
                guard !Task.isCancelled else { return }
                self?.claudeLoginState = .failed("Claude Code couldn't verify a separate sign-in for this profile.")
            }
        }
    }

    func confirmClaudeLogin() {
        guard case let .confirm(profile, identity, isNew) = claudeLoginState else { return }
        claudeLoginState = .saving
        claudeLoginTask = Task { [weak self] in
            guard let self else { return }
            do {
                let base = self.multiAccountStore
                var target = base
                if isNew {
                    let added = try await self.multiAccountBridge.applyStoreOperation(.addProfile(profile), to: base)
                    guard added.ok, let next = added.store else { throw PreviewLoginError.rejected }
                    target = next
                }
                let bound = try await self.multiAccountBridge.applyStoreOperation(
                    .bindProviderIdentity(id: profile.id, providerAccountId: identity.id), to: target
                )
                try Task.checkCancellation()
                guard bound.ok, let verified = bound.store,
                      self.multiAccountStore == base, self.multiAccountStoreFile.load() == base else {
                    throw PreviewLoginError.rejected
                }
                try MultiAccountStoreMutationCommit.persist(verified, file: self.multiAccountStoreFile) {
                    self.multiAccountStore = $0
                }
                self.claudeLoginState = nil
                Task { await self.refreshProfileUsage() }
            } catch {
                guard !Task.isCancelled else { return }
                self.claudeLoginState = .failed("This Claude account couldn't be saved. It may already be linked to a profile.")
            }
        }
    }

    func cancelClaudeLogin() {
        claudeLoginTask?.cancel()
        claudeLoginTask = nil
        claudeLoginState = nil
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
