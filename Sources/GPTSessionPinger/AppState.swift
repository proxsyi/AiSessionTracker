import AppKit
import Foundation
import TrackerDesignSystem
import UserNotifications

@MainActor
final class AppState: ObservableObject {
    @Published var availableUpdate: UpdateInfo?
    @Published var isCheckingForUpdates = false
    @Published var updateCheckError: String?
    @Published var isInstallingUpdate = false
    @Published var installUpdateError: String?
    @Published var usage: GPTUsage?
    @Published var usageError: String?
    @Published var isRefreshingUsage = false
    @Published var isRefreshingModelCatalog = false
    @Published var serviceStatus: GPTServiceStatus?
    @Published var notificationTestStatus: String?
    @Published var pingStatus: String?
    @Published var isPinging = false

    let settings: SettingsStore
    let history: UsageHistoryStore
    var requestClosePopover: (() -> Void)?
    var requestTogglePopover: (() -> Void)?
    var requestTogglePopoverFromShortcut: (() -> Void)?
    var completePopoverShortcutPress: (() -> Void)?
    var requestShowSettings: (() -> Void)?
    var closeSettingsWindow: (() -> Void)?
    var toggleSettingsWindow: (() -> Void)?
    var requestSaveAndCloseSettings: (() -> Void)?

    private let updateTimer = TrackerInvalidatingTimer()
    private let usageTimer = TrackerInvalidatingTimer()
    private var usageAlerts: [String: TrackerUsageAlertState] = [:]
    private var terminalSessionAvailability = TrackerSessionAvailabilityState()
    var shouldNotifyTerminalSessionAvailable: (() -> Bool)?
    private var serviceAlerts = TrackerServiceAlertState()
    private var autoUpdateAttemptedVersions: Set<String> = []
    private var lastModelCatalogRefreshAt: Date?
    private static let modelCatalogRefreshInterval: TimeInterval = 60 * 60
    private let updatesEnabled: Bool
    private let fixtureOnly: Bool
    private let networkActionsEnabled: Bool
    private let notificationPermissionEnabled: Bool
    private let notificationPermissionRequester: (() -> Void)?
    private let notificationTestSender: (() async -> String)?
    /// Nil keeps the existing legacy web route. A configured provider is
    /// authoritative for Codex; missing app-server data never borrows web
    /// Codex rows whose account binding was not established.
    private let codexAppServerUsageProvider: (() async -> GPTUsage?)?
    private let terminalMetadataOnly: Bool
    private let terminalObservabilityDefaults: UserDefaults
    private let terminalMetadataDiagnostic: Bool
    private var terminalAlertsEnabled: Bool {
        terminalMetadataOnly && !terminalMetadataDiagnostic
            && TrackerTerminalPreferences.alertsEnabled(for: .codex, defaults: terminalObservabilityDefaults)
    }
    private let codexCatalogProvider: (() async -> [ChatGPTModelOption]?)?

    init(
        settings: SettingsStore,
        history: UsageHistoryStore,
        updatesEnabled: Bool = true,
        codexAppServerUsageProvider: (() async -> GPTUsage?)? = nil,
        codexCatalogProvider: (() async -> [ChatGPTModelOption]?)? = nil,
        scheduleRefreshes: Bool = true,
        terminalMetadataOnly: Bool = false,
        terminalMetadataDiagnostic: Bool = false,
        terminalObservabilityDefaults: UserDefaults = .standard,
        fixtureOnly: Bool = false,
        networkActionsEnabled: Bool = true,
        notificationPermissionEnabled: Bool = true,
        notificationPermissionRequester: (() -> Void)? = nil,
        notificationTestSender: (() async -> String)? = nil
    ) {
        self.settings = settings
        self.history = history
        self.updatesEnabled = updatesEnabled
        self.fixtureOnly = fixtureOnly
        self.networkActionsEnabled = networkActionsEnabled
        self.notificationPermissionEnabled = notificationPermissionEnabled
        self.notificationPermissionRequester = notificationPermissionRequester
        self.notificationTestSender = notificationTestSender
        self.codexAppServerUsageProvider = codexAppServerUsageProvider
        self.codexCatalogProvider = codexCatalogProvider
        self.terminalMetadataOnly = terminalMetadataOnly
        self.terminalMetadataDiagnostic = terminalMetadataDiagnostic
        self.terminalObservabilityDefaults = terminalObservabilityDefaults
        if updatesEnabled { scheduleUpdateChecks() }
        if scheduleRefreshes { scheduleUsageRefreshes() }
        // Fixture-injected instances stay fully offline: no timers,
        // no permission prompt, no provider traffic from init.
        if Self.fixtureSideEffectsAllowed(fixtureOnly: fixtureOnly) && notificationPermissionEnabled {
            if let notificationPermissionRequester {
                notificationPermissionRequester()
            } else {
                requestNotificationPermission()
            }
        }
    }

    static func fixtureSideEffectsAllowed(fixtureOnly: Bool) -> Bool {
        !fixtureOnly
    }

    private func scheduleUsageRefreshes() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            await self?.refreshUsage()
        }
        usageTimer.timer?.invalidate()
        usageTimer.timer = Timer.scheduledTimer(withTimeInterval: 20 * 60, repeats: true) { [weak self] _ in
            Task { await self?.refreshUsage() }
        }
    }

    func refreshUsageIfStale() async {
        if let fetched = usage?.fetchedAt, Date().timeIntervalSince(fetched) < 60 { return }
        await refreshUsage()
    }

    func refreshUsage() async {
        guard networkActionsEnabled,
              Self.fixtureSideEffectsAllowed(fixtureOnly: fixtureOnly) else { return }
        guard !isRefreshingUsage else { return }
        isRefreshingUsage = true
        defer { isRefreshingUsage = false }
        if terminalMetadataOnly {
            if let snapshot = await codexAppServerUsageProvider?(), !snapshot.tracks.isEmpty {
                usage = snapshot
                usageError = Self.partialUsageMessage(for: snapshot.sourceWarnings)
                if let plan = snapshot.planType { settings.accountPlanType = plan }
                settings.registerUsageTracks(snapshot.tracks)
                processTerminalObservation(snapshot)
            } else {
                // Clear the meter rather than showing old numbers as current.
                usage = nil
                usageError = "Codex usage unavailable. Install Codex or sign in through the Codex CLI."
            }
            if terminalAlertsEnabled && (settings.notifyOnServiceOutage || settings.notifyOnServiceDegraded),
               let status = await UsageChecker.fetchServiceStatus() {
                notifyServiceChangeIfNeeded(newStatus: status)
                serviceStatus = status
            } else if !terminalAlertsEnabled {
                serviceStatus = nil
                serviceAlerts = TrackerServiceAlertState()
            }
            await refreshModelCatalog()
            return
        }
        let credential = settings.sessionKey
        let organization = settings.organizationID
        async let statusCheck = UsageChecker.fetchServiceStatus()

        var webUsage: GPTUsage?
        var webError: Error?
        do {
            webUsage = try await UsageChecker.fetchUsage(
                sessionKey: settings.sessionKey,
                organizationID: settings.organizationID,
                cookieHeader: settings.effectiveCookieHeader
            )
        } catch {
            webError = error
        }
        let codexAppServerUsage = await codexAppServerUsageProvider?()
        guard credential == settings.sessionKey, organization == settings.organizationID else { return }

        if let fetched = Self.mergeUsage(
            webUsage: webUsage,
            codexAppServerUsage: codexAppServerUsage,
            codexAppServerConfigured: codexAppServerUsageProvider != nil
        ) {
            usage = fetched
            let webWarning = webError.map { error in
                (error as? UsageError)?.localizedDescription ?? error.localizedDescription
            }
            usageError = Self.partialUsageMessage(for: fetched.sourceWarnings) ?? webWarning
            if let plan = fetched.planType, !plan.isEmpty {
                settings.accountPlanType = plan
            }
            settings.registerUsageTracks(fetched.tracks)
            history.record(fetched)
            notifyUsageThresholdsIfNeeded(for: fetched)
        } else if let webError {
            usageError = (webError as? UsageError)?.localizedDescription ?? webError.localizedDescription
        }

        if let status = await statusCheck {
            notifyServiceChangeIfNeeded(newStatus: status)
            serviceStatus = status
        }
        await refreshModelCatalog()
    }

    private func refreshModelCatalog(force: Bool = false) async {
        guard networkActionsEnabled, !isRefreshingModelCatalog else { return }
        let now = Date()
        guard force || lastModelCatalogRefreshAt.map({ now.timeIntervalSince($0) >= Self.modelCatalogRefreshInterval }) ?? true else { return }
        isRefreshingModelCatalog = true
        defer { isRefreshingModelCatalog = false }
        if let codexCatalogProvider {
            // Internal Rust route: no web credentials, no configured
            // check. Nil (unavailable/malformed/wrong proof) keeps
            // last-known rows untouched. A non-nil empty result is
            // an authoritative completed-empty catalog: clear only
            // Codex rows, preserving ChatGPT rows and all pins.
            guard let models = await codexCatalogProvider() else { return }
            if models.isEmpty {
                settings.clearCodexCatalogModels()
            } else {
                settings.registerCodexCatalogModels(models)
            }
            lastModelCatalogRefreshAt = now
            return
        }
        guard !terminalMetadataOnly, settings.isConfigured,
              let auth = try? await ChatGPTWebSession.resolve(
                savedCredential: settings.sessionKey,
                accountID: settings.organizationID,
                cookieHeader: settings.effectiveCookieHeader
              ),
              let models = try? await ChatGPTModelCatalog.fetch(
                auth: auth,
                cookieHeader: settings.effectiveCookieHeader
              ),
              !models.isEmpty else { return }
        settings.registerAvailablePingModels(models)
        lastModelCatalogRefreshAt = now
    }

    /// Explicit Settings action: refresh the app-server catalog only,
    /// bypassing the periodic cache without touching web usage/status.
    func refreshCodexModelCatalog() async {
        guard networkActionsEnabled,
              codexCatalogProvider != nil,
              !isRefreshingUsage else { return }
        await refreshModelCatalog(force: true)
    }

    func clearAccountData() {
        usage = nil
        usageError = nil
        lastModelCatalogRefreshAt = nil
        usageAlerts.removeAll()
        pingStatus = nil
    }

    nonisolated static func mergeUsage(
        webUsage: GPTUsage?,
        codexAppServerUsage: GPTUsage?,
        codexAppServerConfigured: Bool
    ) -> GPTUsage? {
        guard codexAppServerConfigured else { return webUsage }
        guard webUsage != nil || codexAppServerUsage != nil else { return nil }

        let webTracks = (webUsage?.tracks ?? []).filter { !$0.isCodexTrack }
        let codexTracks = (codexAppServerUsage?.tracks ?? []).filter(\.isCodexTrack)
        var warnings = (webUsage?.sourceWarnings ?? []) + (codexAppServerUsage?.sourceWarnings ?? [])
        if codexAppServerUsage == nil {
            warnings.append("Codex app-server usage is unavailable; web Codex values were withheld.")
        }
        let fetchedAt = [webUsage?.fetchedAt, codexAppServerUsage?.fetchedAt]
            .compactMap { $0 }
            .max() ?? Date()
        return GPTUsage(
            tracks: codexTracks + webTracks,
            blockedFeatures: webUsage?.blockedFeatures ?? [],
            planType: codexAppServerUsage?.planType ?? webUsage?.planType,
            fetchedAt: fetchedAt,
            sourceWarnings: warnings
        )
    }

    nonisolated static func partialUsageMessage(for warnings: [String]) -> String? {
        guard !warnings.isEmpty else { return nil }
        return "Some usage sources could not be refreshed. " + warnings.joined(separator: " ")
    }

    func pingChatGPT(model: String? = nil, effort: String? = nil, message: String? = nil) {
        Task { [weak self] in
            _ = await self?.sendChatGPTPing(model: model, effort: effort, message: message)
        }
    }

    func sendChatGPTPing(model: String? = nil, effort: String? = nil, message: String? = nil) async -> ChatGPTPingOutcome? {
        guard !terminalMetadataOnly else {
            pingStatus = "ChatGPT web pings are unavailable in terminal-only mode."
            return nil
        }
        if fixtureOnly {
            pingStatus = "Fixture-only preview: ChatGPT ping is disabled."
            return nil
        }
        guard networkActionsEnabled else {
            pingStatus = "Offline side-by-side test: network actions are disabled."
            return nil
        }
        guard !isPinging else { return nil }
        isPinging = true
        let wakeActivity = TrackerWakeActivity.shared.begin()
        defer { TrackerWakeActivity.shared.end(wakeActivity) }
        pingStatus = nil
        defer { isPinging = false }
        let requestedModel = model ?? settings.pingModel
        let requestedEffort = effort ?? settings.pingReasoningEffort
        await refreshUsageIfStale()
        if let blockedTrack = usage?.exhaustedChatGPTTrack(for: requestedModel) {
            pingStatus = "\(blockedTrack.title) is exhausted. ChatGPT ping skipped until it resets."
            return nil
        }
        do {
            let auth = try await ChatGPTWebSession.resolve(savedCredential: settings.sessionKey,
                accountID: settings.organizationID, cookieHeader: settings.effectiveCookieHeader)
            let outcome = try await ChatGPTClient.sendPing(
                auth: auth, cookieHeader: settings.effectiveCookieHeader,
                model: requestedModel, modelTitle: settings.pingModelTitle(for: requestedModel),
                mode: .chat, reasoningEffort: requestedEffort, message: message ?? settings.pingMessage,
                conversationID: settings.pingConversationID, parentMessageID: settings.pingParentMessageID
            )
            settings.pingConversationID = outcome.conversationID
            settings.pingParentMessageID = outcome.parentMessageID
            let confirmation = CodexSessionPinger.modelConfirmationText(requestedModel: requestedModel,
                requestedEffort: requestedEffort, confirmedModel: outcome.confirmedModel,
                confirmedEffort: outcome.confirmedReasoningEffort)
            pingStatus = "Ping sent · \(confirmation)"
            return outcome
        } catch {
            pingStatus = (error as? ChatGPTPingError)?.localizedDescription ?? error.localizedDescription
            return nil
        }
    }

    func processTerminalObservation(_ snapshot: GPTUsage) {
        guard terminalMetadataOnly && !terminalMetadataDiagnostic && networkActionsEnabled && !fixtureOnly else { return }
        if terminalObservabilityDefaults.bool(forKey: TrackerTerminalPreferences.codexHistory) {
            history.record(snapshot)
        }
        if terminalAlertsEnabled {
            notifyUsageThresholdsIfNeeded(for: snapshot)
            if terminalSessionAvailability.observe(percent: snapshot.rollingFiveHourPercent,
                                                  reset: snapshot.rollingFiveHourResetsAt),
               shouldNotifyTerminalSessionAvailable?() == true {
                sendNotification(identifier: "session-available", title: "A new Codex session is available",
                                 body: "Your previous 5-hour window reset.", provider: .codex)
            }
        } else {
            usageAlerts.removeAll()
            terminalSessionAvailability = TrackerSessionAvailabilityState()
        }
    }

    private func notifyUsageThresholdsIfNeeded(for fetched: GPTUsage) {
        var newlyCrossed: [(GPTUsageTrack, Int)] = []
        var newlyUnavailable: [GPTUsageTrack] = []

        for track in fetched.tracks {
            let id = track.preferenceID
            let events = usageAlerts[id, default: TrackerUsageAlertState()].observe(
                percent: track.usedPercent, reset: track.resetsAt, remaining: track.remaining,
                blocked: track.isBlocked, enabled: settings.isAlertEnabled(for: id),
                thresholds: settings.alertThresholds(for: id)
            )
            for event in events {
                switch event {
                case .threshold(let value): newlyCrossed.append((track, value))
                case .exhausted: newlyUnavailable.append(track)
                }
            }
        }

        for (track, threshold) in newlyCrossed {
            let reset = track.resetsAt.map { " Resets \(Self.resetDescription($0))." } ?? ""
            sendNotification(
                identifier: "usage-\(track.preferenceID)-\(threshold)",
                title: "\(track.title) reached \(threshold)%",
                body: "Current usage is \(track.usedPercent ?? threshold)%.\(reset)",
                provider: (track.scope == .codex || track.scope == .workspace) ? .codex : .chatGPT
            )
        }
        for track in newlyUnavailable {
            let reset = track.resetsAt.map { " It resets \(Self.resetDescription($0))." } ?? ""
            sendNotification(
                identifier: "usage-unavailable-\(track.preferenceID)",
                title: "\(track.title) is unavailable",
                body: "The reported allowance has been exhausted.\(reset)",
                provider: (track.scope == .codex || track.scope == .workspace) ? .codex : .chatGPT
            )
        }
    }

    private static func resetDescription(_ date: Date) -> String {
        if date.timeIntervalSinceNow > 86_400 {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        return "at " + date.formatted(date: .omitted, time: .shortened)
    }

    private func notifyServiceChangeIfNeeded(newStatus: GPTServiceStatus) {
        let level: TrackerServiceAlertState.Level
        switch newStatus.level {
        case .outage: level = .outage
        case .degraded: level = .degraded
        case .operational: level = .operational
        }
        guard serviceAlerts.observe(level, outages: settings.notifyOnServiceOutage, degraded: settings.notifyOnServiceDegraded) else { return }
        switch newStatus.level {
        case .outage:
            guard settings.notifyOnServiceOutage else { return }
            sendNotification(identifier: "service-outage", title: "OpenAI services are down", body: newStatus.message)
        case .degraded:
            guard settings.notifyOnServiceDegraded else { return }
            sendNotification(identifier: "service-degraded", title: "OpenAI services are degraded", body: newStatus.message)
        case .operational:
            guard settings.notifyOnServiceOutage || settings.notifyOnServiceDegraded else { return }
            sendNotification(identifier: "service-recovered", title: "OpenAI services recovered", body: "All OpenAI services are operational again.")
        }
    }

    private func scheduleUpdateChecks() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await self?.checkForUpdates()
        }
        updateTimer.timer?.invalidate()
        updateTimer.timer = Timer.scheduledTimer(withTimeInterval: 60 * 60 * 24, repeats: true) { [weak self] _ in
            Task { await self?.checkForUpdates() }
        }
    }

    func checkForUpdates() async {
        guard updatesEnabled else { return }
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        updateCheckError = nil
        let currentVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
        switch await UpdateChecker.check(currentVersion: currentVersion) {
        case .upToDate:
            availableUpdate = nil
        case .updateAvailable(let info):
            availableUpdate = info
            if settings.autoUpdateEnabled && !autoUpdateAttemptedVersions.contains(info.version) {
                autoUpdateAttemptedVersions.insert(info.version)
                installUpdate()
            }
        case .failed(let message):
            availableUpdate = nil
            updateCheckError = message
        }
        isCheckingForUpdates = false
    }

    func installUpdate() {
        guard networkActionsEnabled,
              Self.fixtureSideEffectsAllowed(fixtureOnly: fixtureOnly) else { return }
        guard let update = availableUpdate, !isInstallingUpdate else { return }
        isInstallingUpdate = true
        installUpdateError = nil
        Task {
            do {
                try await Updater.downloadAndInstall(update)
            } catch {
                self.isInstallingUpdate = false
                self.installUpdateError = (error as? UpdaterError)?.localizedDescription ?? error.localizedDescription
            }
        }
    }

    func sendTestNotification(provider: TrackerNotificationProvider = .codex) {
        guard networkActionsEnabled else {
            notificationTestStatus = "Offline side-by-side test: notifications are disabled."
            return
        }
        guard Self.fixtureSideEffectsAllowed(fixtureOnly: fixtureOnly) else {
            notificationTestStatus = "Notifications are disabled in the fixture-only preview."
            return
        }
        notificationTestStatus = nil
        Task { [weak self] in
            if let sender = self?.notificationTestSender {
                self?.notificationTestStatus = await sender()
            } else {
                self?.notificationTestStatus = await TrackerNotifications.shared.sendTest(provider: provider)
            }
        }
    }

    private func requestNotificationPermission() {
        TrackerNotifications.shared.requestPermission()
    }

    private func sendNotification(identifier: String, title: String, body: String, provider: TrackerNotificationProvider = .openAI) {
        guard Self.fixtureSideEffectsAllowed(fixtureOnly: fixtureOnly) else { return }
        if terminalMetadataOnly && !terminalAlertsEnabled { return }
        TrackerNotifications.shared.send(provider: terminalMetadataOnly ? .codex : provider,
                                         event: identifier, title: title, body: body)
    }
}
