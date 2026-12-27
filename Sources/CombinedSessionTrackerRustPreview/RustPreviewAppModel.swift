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
    @Published private(set) var codexLoginDetail: String?
    @Published private(set) var profileUsage: [String: [MultiAccountReading]] = [:]
    @Published private(set) var isRefreshingUsage = false
    @Published private(set) var usageRefreshStatus: UsageRefreshStatus?

    struct UsageRefreshStatus: Equatable {
        enum Outcome: Equatable { case succeeded, partial, failed, noAccounts }
        let completedAt: Date
        let outcome: Outcome
        let includesAllAccounts: Bool

        var footerText: String {
            let time = completedAt.formatted(date: .omitted, time: .shortened)
            switch outcome {
            case .succeeded: return includesAllAccounts ? "Refreshed \(time)" : "Account refreshed \(time)"
            case .partial: return "Partially refreshed \(time)"
            case .failed: return "Refresh failed \(time)"
            case .noAccounts: return "No signed-in accounts"
            }
        }
    }
    @Published private(set) var pingModels: [MultiAccountProvider: [RustPreviewPingModel]] = [:]
    @Published private(set) var modelCatalogLoading = false
    @Published private(set) var modelCatalogNote: String?
    @Published private(set) var claudeLoginState: ClaudeProfileLoginState?
    lazy var wakeSupport = RustPreviewWakeSupport(defaults: RustPreviewIdentity.appPreferences)
    lazy var pingScheduler = RustPreviewPingScheduler(defaults: RustPreviewIdentity.appPreferences)
    private var automaticUsageCheck: Task<Void, Never>?
    private var serviceAlertsRefreshTask: Task<Void, Never>?
    private var displayedUsageIdentity: [String: UsageIdentity] = [:]

    private struct UsageIdentity: Equatable {
        let provider: MultiAccountProvider
        let scope: String?
        let email: String?

        init(_ profile: MultiAccountProfile) {
            provider = profile.provider
            scope = profile.providerAccountId
            email = profile.email
        }
    }
    private var pendingSignInRefresh: Set<String> = []
    private let usageReaderOverride: (@MainActor (MultiAccountProfile) async -> [MultiAccountReading])?
    private var claudeLoginTask: Task<Void, Never>?
    private let claudeEnrollmentCLI: ClaudeProfileEnrollmentCLI?
    var allowsClaudeSignIn: Bool { claudeEnrollmentCLI != nil }

    let multiAccountBridge: MultiAccountMenuBridge
    let multiAccountStoreFile: MultiAccountStoreFile
    let accountDisplaySettings: RustPreviewAccountDisplaySettingsModel
    let settingsFeature: GPTFeatureState
    lazy var claudeSettingsFeature: GPTFeatureState = {
        // Separate preferences, with all legacy GPT provider I/O disabled.
        let suite = "\(RustPreviewIdentity.featurePreferencesDomain).claude-settings"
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
    private var previousProviderStatus: [MultiAccountProvider: String] = [:]
    let allowsLiveSignIn: Bool
    private let loginSessionFactory: ((MultiAccountProfile) throws -> any CodexPreviewAccountLoginSessionProtocol)?
    private let codexPreviewCLIProfileStore: CodexPreviewCLIProfileStore?
    private let loginValidationGate: (() async -> Void)?
    private let loginValidationResultGate: (() async -> Void)?
    private let legacyCodexIdentityReader: ((MultiAccountProfile) async throws -> (workspace: String, email: String))?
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
        legacyCodexIdentityReader: ((MultiAccountProfile) async throws -> (workspace: String, email: String))? = nil,
        openExternalURL: ((URL) -> Void)? = nil,
        usageReaderOverride: (@MainActor (MultiAccountProfile) async -> [MultiAccountReading])? = nil
    ) {
        let resolvedStoreFile = multiAccountStoreFile ?? Self.defaultStoreFile()
        let historyURL: URL?
        if settingsFeature == nil {
            let url = RustPreviewIdentity.isProduction
                ? resolvedStoreFile.fileURL.deletingLastPathComponent().appendingPathComponent("codex-settings-history.json")
                : Self.defaultHistoryFileURL()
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
            sideBySideOfflineMode: true,
            isolatedFixtureDefaults: RustPreviewIdentity.isProduction ? UserDefaults(suiteName: RustPreviewIdentity.featurePreferencesDomain + ".codex") : nil
        )
        self.allowsLiveSignIn = allowsLiveSignIn
        self.loginSessionFactory = loginSessionFactory
        self.codexPreviewCLIProfileStore = codexPreviewCLIProfileStore
        self.claudeEnrollmentCLI = claudeEnrollmentCLI
        self.loginValidationGate = loginValidationGate
        self.loginValidationResultGate = loginValidationResultGate
        self.legacyCodexIdentityReader = legacyCodexIdentityReader
        self.openExternalURL = openExternalURL ?? { _ = NSWorkspace.shared.open($0) }
        self.usageReaderOverride = usageReaderOverride
    }

    func refreshPingModels(for requestedProvider: MultiAccountProvider) async {
        guard !modelCatalogLoading, !isRefreshingUsage else { return }
        modelCatalogLoading = true
        modelCatalogNote = nil
        defer { modelCatalogLoading = false }
        let candidates = multiAccountStore.profiles.filter { $0.authState == .signedIn && $0.providerAccountId != nil }
        var updated = 0
        for provider in [requestedProvider] {
            guard let profile = candidates.first(where: { $0.provider == provider }) else {
                pingModels[provider] = nil
                continue
            }
            do {
                let choices: [RustPreviewPingModel]
                switch provider {
                case .claude:
                    guard let cli = claudeEnrollmentCLI, let bridge = Bundle.main.path(forResource: "ais-claude-cli", ofType: nil),
                          let config = try? cli.profileDirectory(for: profile) else { continue }
                    let result = try await CodexRustBridge.readLocalJSON(executable: bridge,
                        arguments: ["models-identity", cli.executable.path], claudeConfigDirectory: config.path)
                    guard result["schema"] as? Int == 1, let scope = result["accountScope"] as? String,
                          profile.providerAccountId == "claude:" + scope, let records = result["models"] as? [[String: Any]],
                          (1...256).contains(records.count) else { continue }
                    choices = records.compactMap { row in
                        guard let id = (row["id"] as? String) ?? (row["choice"] as? String),
                              ["claude-haiku-", "claude-sonnet-", "claude-opus-", "claude-fable-"].contains(where: id.hasPrefix),
                              let name = row["name"] as? String else { return nil }
                        return RustPreviewPingModel(id: id, name: name, efforts: row["effort"] as? [String] ?? [])
                    }
                case .codex:
                    guard let identity = profile.providerAccountId,
                          let directory = try codexPreviewCLIProfileStore?.directoryURL(for: profile) else { continue }
                    let helper = MultiAccountMenuBridge.defaultHelperURL(name: "ais-codex-transport")
                    choices = try await CodexRustBridge.previewProfileModels(helperPath: helper.path,
                        executable: Self.codexExecutablePath(), profileHome: directory, expectedAccountScope: identity, expectedEmail: profile.email)
                        .map { RustPreviewPingModel(id: $0.id, name: $0.name, efforts: $0.efforts) }
                }
                guard multiAccountStore.profiles.contains(where: { $0.id == profile.id &&
                    $0.providerAccountId == profile.providerAccountId && $0.authState == .signedIn }),
                      !choices.isEmpty else { continue }
                pingModels[provider] = RustPreviewPingModel.sorted(choices, provider: provider)
                updated += 1
            } catch { continue }
        }
        if updated == 0 && candidates.contains(where: { $0.provider == requestedProvider }) {
            modelCatalogNote = "\(requestedProvider.displayName) models couldn’t refresh. Existing choices were kept."
        }
    }

    func startPingScheduler() {
        guard RustPreviewIdentity.isLiveBuild else { return }
        wakeSupport.start()
        pingScheduler.onNextFireDateChange = { [weak self] next in self?.wakeSupport.update(next: next) }
        pingScheduler.onAccountResult = { [weak self] profile, due, result, automatic in
            guard let self else { return }
            TrackerPingReceipts.append(profile: profile, due: due, result: result, automatic: automatic,
                in: self.multiAccountStoreFile.fileURL.deletingLastPathComponent())
            self.notifyPingResult(profile, due: due, result: result, automatic: automatic)
        }
        pingScheduler.start(profiles: { [weak self] in
            guard let self else { return [] }
            return self.multiAccountStoreFile.load().profiles
        }, send: { [weak self] profile, account, model, due in
            guard let self, !TrackerProductionHandoff.olderPingerRunning else { return .blocked }
            let executable: String
            let directory: URL
            switch profile.provider {
            case .claude:
                guard let cli = self.claudeEnrollmentCLI,
                      let bound = try? cli.profileDirectory(for: profile) else { return .blocked }
                executable = cli.executable.path
                directory = bound
            case .codex:
                guard let cli = try? Self.codexExecutablePath(), let store = self.codexPreviewCLIProfileStore,
                      let bound = try? store.directoryURL(for: profile) else { return .blocked }
                executable = cli
                directory = bound
            }
            return await RustPreviewPingDispatch.send(profile: profile, expected: account, options: model, date: due,
                storage: self.multiAccountStoreFile.fileURL.deletingLastPathComponent(), cli: executable, profileDirectory: directory)
        })
        if automaticUsageCheck == nil {
            automaticUsageCheck = Task { @MainActor [weak self] in
                await Self.runAutomaticUsageChecks {
                    guard let self else { return false }
                    await self.refreshProfileUsage()
                    return true
                }
            }
        }
    }

    /// Usage checks are read-only and independent of scheduled-ping consent.
    /// Auto-start still has its own eligibility checks inside refreshProfileUsage.
    static func runAutomaticUsageChecks(
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        refresh: () async -> Bool
    ) async {
        while !Task.isCancelled {
            do { try await sleep(.seconds(20 * 60)) }
            catch { return }
            guard !Task.isCancelled, await refresh() else { return }
        }
    }

    func reloadMultiAccountStore() {
        multiAccountStore = multiAccountStoreFile.load()
        discardUnboundDisplayReadings()
    }

    private func discardUnboundDisplayReadings() {
        let valid = Dictionary(signedInUsageProfiles.map {
            ($0.id, UsageIdentity($0))
        }, uniquingKeysWith: { first, _ in first })
        for id in Array(displayedUsageIdentity.keys) where displayedUsageIdentity[id] != valid[id] {
            displayedUsageIdentity[id] = nil
            profileUsage[id] = nil
        }
    }

    func refreshProfileUsage() async {
        await refreshUsage(includeAll: true)
    }

    /// A confirmed login needs only its own usage. In particular, never
    /// clear other accounts or silently lose this request to an active read.
    func refreshProfileUsageAfterSignIn(profileID: String) async {
        pendingSignInRefresh.insert(profileID)
        profileUsage[profileID] = nil
        displayedUsageIdentity[profileID] = nil
        await refreshUsage(includeAll: false)
    }

    private func refreshUsage(includeAll: Bool) async {
        guard !isRefreshingUsage else { return }
        let claude = claudeEnrollmentCLI
        let codexStore = codexPreviewCLIProfileStore
        guard claude != nil || codexStore != nil || usageReaderOverride != nil else {
            pendingSignInRefresh.removeAll()
            return
        }
        isRefreshingUsage = true
        defer {
            isRefreshingUsage = false
            // A sign-in may finish immediately before quota completion.
            if !Task.isCancelled, !pendingSignInRefresh.isEmpty {
                Task { [weak self] in await self?.refreshUsage(includeAll: false) }
            }
        }

        var completedReads: [String: [MultiAccountReading]] = [:]
        var attemptedProfiles: [String: MultiAccountProfile] = [:]
        if includeAll {
            reloadMultiAccountStore()
            let profiles = signedInUsageProfiles
            attemptedProfiles = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pendingSignInRefresh.subtract(profiles.map(\.id))
            let observations = await readUsage(for: profiles)
            completedReads = observations
            if !Task.isCancelled, pingScheduler.mayRefreshForAutoStart {
                let observedAt = Date()
                Task { [weak self] in
                    _ = await self?.pingScheduler.attemptAutoStart(readings: observations, observedAt: observedAt)
                }
            }
        }

        // Drain immediately after any active usage workers finish. Targeted
        // reads deliberately never drive auto-start using cached peers.
        while !Task.isCancelled, !pendingSignInRefresh.isEmpty {
            let requested = pendingSignInRefresh
            pendingSignInRefresh.removeAll()
            reloadMultiAccountStore()
            let profiles = signedInUsageProfiles.filter { requested.contains($0.id) }
            for profile in profiles {
                attemptedProfiles[profile.id] = profile
                completedReads[profile.id] = nil
            }
            let observations = await readUsage(for: profiles)
            completedReads.merge(observations) { _, latest in latest }
        }

        if !Task.isCancelled {
            let current = signedInUsageProfiles.filter { profile in
                attemptedProfiles[profile.id].map { UsageIdentity($0) == UsageIdentity(profile) } ?? false
            }
            if !current.isEmpty || includeAll {
                let readings = current.map { completedReads[$0.id] ?? [] }
                let valid: (MultiAccountReading) -> Bool = {
                    $0.freshness == .fresh && !$0.refreshFailed &&
                        ($0.usedPercent.map { $0.isFinite && (0...100).contains($0) } ?? false)
                }
                let success = readings.filter { !$0.isEmpty && $0.allSatisfy(valid) }.count
                let anySuccess = readings.contains { $0.contains(where: valid) }
                let outcome: UsageRefreshStatus.Outcome = current.isEmpty ? .noAccounts
                    : success == current.count ? .succeeded : anySuccess ? .partial : .failed
                usageRefreshStatus = .init(completedAt: Date(), outcome: outcome, includesAllAccounts: includeAll)
            }
        }

        if includeAll, !Task.isCancelled, serviceAlertsRefreshTask == nil,
           claude != nil || codexStore != nil {
            // Independent public status endpoints must never delay the
            // usage footer, account reads or a newly confirmed sign-in.
            let checkClaude = claude != nil
            let checkCodex = codexStore != nil
            serviceAlertsRefreshTask = Task { [weak self] in
                guard let self else { return }
                defer { self.serviceAlertsRefreshTask = nil }
                if checkClaude { await self.refreshServiceAlerts(.claude) }
                if checkCodex { await self.refreshServiceAlerts(.codex) }
            }
        }
    }

    private var signedInUsageProfiles: [MultiAccountProfile] {
        multiAccountStore.profiles.filter { $0.authState == .signedIn && $0.providerAccountId != nil }
    }

    /// Prior verified readings remain visible while their replacement is in
    /// flight. The returned observations contain only this round's results;
    /// retained display data must not reach the auto-start scheduler.
    private func readUsage(for profiles: [MultiAccountProfile]) async -> [String: [MultiAccountReading]] {
        let previousUsage = profileUsage
        var observations: [String: [MultiAccountReading]] = [:]
        let preferredProvider: MultiAccountProvider = selectedProvider == .claude ? .claude : .codex
        let claude = claudeEnrollmentCLI
        let codexStore = codexPreviewCLIProfileStore
        let reader = usageReaderOverride
        await Self.readProfilesConcurrently(profiles, preferredProvider: preferredProvider, read: { profile in
            if let reader { return await reader(profile) }
            return await Self.readVerifiedUsage(profile, claude: claude, codexStore: codexStore)
        }) { profile, readings in
            guard !Task.isCancelled, !self.pendingSignInRefresh.contains(profile.id),
                  self.multiAccountStore.profiles.contains(where: {
                      $0.id == profile.id && UsageIdentity($0) == UsageIdentity(profile)
                          && $0.authState == .signedIn
                  }) else { return }
            observations[profile.id] = readings
            self.displayedUsageIdentity[profile.id] = UsageIdentity(profile)
            self.profileUsage[profile.id] = readings
            self.processUsageAlerts(profile, readings: readings, previous: previousUsage[profile.id] ?? [])
            if profile.provider == .claude { self.recordClaudeHistory(profile, readings: readings) }
        }
        return observations.filter { id, _ in
            !pendingSignInRefresh.contains(id) && signedInUsageProfiles.contains {
                $0.id == id && displayedUsageIdentity[id] == UsageIdentity($0)
            }
        }
    }

    /// Start the currently visible provider first, and refill each of the
    /// four available subprocess slots immediately when a read finishes.
    /// A slow unrelated account no longer blocks the next entire batch.
    static func readProfilesConcurrently(
        _ profiles: [MultiAccountProfile], preferredProvider: MultiAccountProvider,
        read: @escaping @MainActor (MultiAccountProfile) async -> [MultiAccountReading],
        receive: (MultiAccountProfile, [MultiAccountReading]) -> Void
    ) async {
        let ordered = profiles.filter { $0.provider == preferredProvider }
            + profiles.filter { $0.provider != preferredProvider }
        var queue = ordered.makeIterator()
        await withTaskGroup(of: (MultiAccountProfile, [MultiAccountReading]).self) { group in
            for _ in 0..<4 {
                guard !Task.isCancelled, let profile = queue.next() else { break }
                group.addTask { @MainActor in (profile, await read(profile)) }
            }
            for await (profile, readings) in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if let next = queue.next() {
                    group.addTask { @MainActor in (next, await read(next)) }
                }
                receive(profile, readings)
            }
        }
    }

    static func claudeHistoryKey(_ profile: MultiAccountProfile) -> String? {
        guard profile.provider == .claude, profile.authState == .signedIn,
              let identity = profile.providerAccountId, !identity.isEmpty else { return nil }
        return "claude:\(profile.id):\(identity)"
    }

    func alertSettings(_ provider: MultiAccountProvider) -> RustPreviewAlerts {
        RustPreviewAlerts(provider: provider, defaults: RustPreviewIdentity.appPreferences)
    }

    func defaultAlertThresholds(_ provider: MultiAccountProvider, window: MultiAccountWindow) -> Set<Int> {
        let feature = provider == .claude ? claudeSettingsFeature : settingsFeature
        let track = provider.rawValue + (window == .weekly ? "-weekly" : "-rolling-5h")
        return feature.persistedAlertThresholds(for: track).map { Set($0) } ?? RustPreviewAlerts.defaultUsageThresholds
    }

    private func recordClaudeHistory(_ profile: MultiAccountProfile, readings: [MultiAccountReading]) {
        guard let key = Self.claudeHistoryKey(profile),
              RustPreviewIdentity.appPreferences.bool(forKey: TrackerTerminalPreferences.claudeHistory) else { return }
        for reading in readings where reading.accountId == profile.id && reading.window == .weekly &&
            reading.freshness == .fresh && !reading.refreshFailed {
            guard let percent = reading.usedPercent, percent.isFinite, (0...100).contains(percent) else { continue }
            claudeWeeklyHistory.record(trackID: key, percent: Int(percent.rounded()),
                reset: reading.resetsAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) })
        }
    }

    private func processUsageAlerts(_ profile: MultiAccountProfile, readings: [MultiAccountReading], previous: [MultiAccountReading]) {
        let alerts = alertSettings(profile.provider)
        guard alerts.enabled else { return }
        for reading in readings where reading.accountId == profile.id && reading.freshness == .fresh && !reading.refreshFailed {
            guard let percent = reading.usedPercent, percent.isFinite, (0...100).contains(percent),
                  let prior = previous.first(where: {
                      $0.accountId == profile.id && $0.window == reading.window && $0.scope == reading.scope
                          && $0.freshness == .fresh && !$0.refreshFailed
                  }), let before = prior.usedPercent, before.isFinite else { continue }
            let fallback = defaultAlertThresholds(profile.provider, window: reading.window)
            if alerts.allows(.usage, option: alerts.usageKey(reading.window)),
               prior.resetsAtUnix == reading.resetsAtUnix,
               let threshold = alerts.thresholds(for: reading.window, fallback: fallback)
                    .filter({ before < Double($0) && percent >= Double($0) }).max() {
                TrackerNotifications.shared.send(provider: alerts.notificationProvider,
                    event: "usage-\(profile.id)-\(reading.window.rawValue)-\(threshold)",
                    title: "\(profile.provider.displayName) usage reached \(threshold)%",
                    body: "\(profile.label) · \(reading.window.displayName) usage")
            }
            if reading.window == .fiveHour, before >= 100, percent < 100,
               prior.resetsAtUnix != reading.resetsAtUnix,
               alerts.allows(.ping, option: alerts.optionKey("SessionAvailable")) {
                TrackerNotifications.shared.send(provider: alerts.notificationProvider, event: "available-\(profile.id)",
                    title: "\(profile.provider.displayName) session available", body: profile.label)
            }
        }
    }

    private func notifyPingResult(_ profile: MultiAccountProfile, due: Date, result: TrackerTerminalPingSchedule.Result, automatic: Bool) {
        let alerts = alertSettings(profile.provider)
        let name = profile.provider.displayName
        let title: String
        switch result {
        case .sent:
            guard alerts.allows(.ping, option: alerts.optionKey("PingSucceeded")) ||
                  alerts.allows(.ping, option: alerts.optionKey("PingStarted")) else { return }
            title = automatic ? "\(name) auto-start ping sent" : "\(name) scheduled ping sent"
        case .blocked, .deliveryUnknown:
            guard alerts.allows(.ping, option: alerts.optionKey("PingFailure")) else { return }
            title = result == .blocked ? "\(name) scheduled ping blocked" : "\(name) ping delivery unconfirmed"
        case .quietSkip:
            return
        }
        TrackerNotifications.shared.send(provider: alerts.notificationProvider,
            event: "ping-\(profile.id)-\(Int64(due.timeIntervalSince1970))", title: title, body: profile.label)
    }

    /// Public status checks use no CLI credentials and only run while service alerts are enabled.
    private func refreshServiceAlerts(_ provider: MultiAccountProvider) async {
        let alerts = alertSettings(provider)
        guard alerts.allows(.service),
              let url = URL(string: provider == .claude ? "https://status.claude.com/api/v2/status.json"
                : "https://status.openai.com/api/v2/status.json") else {
            previousProviderStatus[provider] = nil
            return
        }
        let request = URLRequest(url: url, timeoutInterval: 5)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = json["status"] as? [String: Any],
              let state = status["indicator"] as? String,
              ["none", "minor", "major", "critical"].contains(state), alerts.allows(.service) else { return }
        let category = state == "none" ? "none" : state == "minor" ? "degraded" : "outage"
        defer { previousProviderStatus[provider] = category }
        guard category != "none", category != previousProviderStatus[provider],
              alerts.allows(.service, option: alerts.optionKey(category == "outage" ? "OutageAlerts" : "DegradedAlerts")) else { return }
        let name = provider == .claude ? "Claude" : "OpenAI"
        TrackerNotifications.shared.send(provider: alerts.notificationProvider, event: "service-\(category)",
            title: category == "outage" ? "\(name) service outage" : "\(name) service degraded",
            body: "Reported by the \(name) status page.")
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
                    profileHome: dir, expectedAccountScope: expected, expectedEmail: profile.email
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
        codexLoginDetail = nil
        nextLoginStore = nil
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { [weak self] observation in
                guard let self else { throw PreviewLoginError.unavailable }
                await self.loginValidationGate?()
                guard !Task.isCancelled else { throw CancellationError() }
                let baseStore = self.multiAccountStore
                // A new profile exists only in memory until account
                // verification succeeds and the user confirms the identity.
                var bindingBase = baseStore
                // The account/read email is independently verified for each
                // legacy profile sharing the workspace, never inferred.
                let matching = baseStore.profiles.filter {
                    $0.id != profile.id && $0.provider == .codex &&
                    $0.providerAccountId.flatMap(CodexSeatBinding.init)?.workspace == observation.accountId &&
                    $0.email == nil
                }
                for legacy in matching {
                    guard legacy.authState == .signedIn else {
                        self.codexLoginDetail = "Sign in again to the existing workspace profile first so Tracker can verify its seat."
                        throw PreviewLoginError.rejected
                    }
                    do {
                        let verified: (workspace: String, email: String)
                        if let reader = self.legacyCodexIdentityReader {
                            verified = try await reader(legacy)
                        } else {
                            let home = try self.codexPreviewCLIProfileStore ?? CodexPreviewCLIProfileStore(storageLayout: MultiAccountStorageLayout(bundleIdentifier: RustPreviewIdentity.bundleIdentifier))
                            let helper = MultiAccountMenuBridge.defaultHelperURL(name: "ais-codex-transport")
                            verified = try await CodexRustBridge.observeProfileIdentity(helperPath: helper.path,
                                executable: Self.codexExecutablePath(), profileHome: try home.directoryURL(for: legacy))
                        }
                        guard verified.workspace == observation.accountId else { throw PreviewLoginError.rejected }
                        let update = try await self.multiAccountBridge.applyStoreOperation(
                            .bindCodexSeat(id: legacy.id, workspaceScope: verified.workspace, email: verified.email), to: bindingBase)
                        guard update.ok, let updated = update.store else { throw PreviewLoginError.rejected }
                        bindingBase = updated
                    } catch {
                        self.codexLoginDetail = "Tracker couldn't verify the existing workspace seat. Sign in again to that profile and retry."
                        throw error
                    }
                }
                if isNew {
                    let added = try await self.multiAccountBridge.applyStoreOperation(.addProfile(profile), to: bindingBase)
                    guard added.ok, let pending = added.store else { throw PreviewLoginError.rejected }
                    bindingBase = pending
                }
                let result = try await self.multiAccountBridge.applyStoreOperation(
                    .bindCodexSeat(id: profile.id, workspaceScope: observation.accountId, email: observation.email), to: bindingBase)
                guard result.ok, let next = result.store else {
                    if let id = result.error?.existingId,
                       let existing = bindingBase.profiles.first(where: { $0.id == id }) {
                        self.codexLoginDetail = "This seat is already connected as \(existing.label). Choose a different account or workspace."
                    } else {
                        self.codexLoginDetail = "This sign-in couldn't be matched to the intended profile. Check the observed account and try again."
                    }
                    throw PreviewLoginError.rejected
                }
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
                Task { await self.refreshProfileUsageAfterSignIn(profileID: profile.id) }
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
                Task { await self.refreshProfileUsageAfterSignIn(profileID: profile.id) }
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

    static func isCodexVerificationURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "auth.openai.com" &&
        url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    func openCodexVerificationPage(_ url: URL) {
        guard Self.isCodexVerificationURL(url) else { return }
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
