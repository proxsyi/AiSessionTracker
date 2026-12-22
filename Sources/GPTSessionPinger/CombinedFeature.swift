import Combine
import SwiftUI
import TrackerDesignSystem

public enum GPTCombinedTab: String, CaseIterable, Identifiable, Sendable {
    case codex = "Codex"
    case chatGPT = "ChatGPT"

    public var id: String { rawValue }
}

public struct GPTMenuBarMeterOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Owns the GPT side of the combined app while keeping its cookies, usage
/// history, preferences, and alerts isolated from Claude.
@MainActor
public final class GPTFeatureState: ObservableObject {
    public static let fixtureDefaultsSuiteName = "com.proxsyi.sessiontracker.rustpreview.gpt"

    enum FixtureDefaultsError: Error {
        case suiteUnavailable(String)
    }

    static func makeFixtureDefaults(
        suiteFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) throws -> UserDefaults {
        guard let defaults = suiteFactory(fixtureDefaultsSuiteName) else {
            throw FixtureDefaultsError.suiteUnavailable(fixtureDefaultsSuiteName)
        }
        return defaults
    }

    let settings: SettingsStore
    let history: UsageHistoryStore
    private let fixtureOnly: Bool
    private let sideBySideOfflineMode: Bool
    private let terminalMetadataOnly: Bool
    private let terminalMetadataDiagnostic: Bool
    /// Keep production app-server I/O opt-in until behavior and UI parity gates pass.
    private let codexAppServerEnabled: Bool
    static func codexLoginAllowed(
        fixtureOnly: Bool,
        sideBySideOfflineMode: Bool,
        codexAppServerEnabled: Bool
    ) -> Bool {
        codexAppServerEnabled && !fixtureOnly && !sideBySideOfflineMode
    }

    public var codexDeviceLoginAllowed: Bool {
        Self.codexLoginAllowed(
            fixtureOnly: fixtureOnly,
            sideBySideOfflineMode: sideBySideOfflineMode,
            codexAppServerEnabled: codexAppServerEnabled
        )
    }
    private let fixtureDefaults: UserDefaults?
    private let codexAppServerSource: CodexAppServerProductionSource?
    lazy var appState = AppState(
        settings: settings,
        history: history,
        updatesEnabled: false,
        codexAppServerUsageProvider: terminalMetadataOnly ? {
            await CodexTerminalMetadataSource.usage()
        } : (codexAppServerEnabled && !sideBySideOfflineMode ? { [codexAppServerSource] in
            await codexAppServerSource?.fetchUsageSnapshot()
        } : nil),
        codexCatalogProvider: terminalMetadataOnly ? {
            await CodexTerminalMetadataSource.models()
        } : (codexAppServerEnabled && !sideBySideOfflineMode ? codexAppServerSource.map { source in
            { await source.fetchModelCatalog() }
        } : nil),
        scheduleRefreshes: !fixtureOnly && !sideBySideOfflineMode && !terminalMetadataDiagnostic,
        terminalMetadataOnly: terminalMetadataOnly,
        terminalMetadataDiagnostic: terminalMetadataDiagnostic,
        fixtureOnly: fixtureOnly,
        networkActionsEnabled: !sideBySideOfflineMode,
        notificationPermissionEnabled: !sideBySideOfflineMode && !terminalMetadataOnly
    )
    private func makeSIWCPlanPingSender() -> CodexSessionPinger.PlanPingSender? {
        guard !fixtureOnly, !sideBySideOfflineMode, !terminalMetadataOnly else { return nil }
        let sender: CodexSessionPinger.PlanPingSender = { message in
            try await SIWCOAuthFlow.shared.sendScheduledPing(message: message)
        }
        return sender
    }

    lazy var codexSessionPinger = CodexSessionPinger(
        settings: settings,
        hostAllowsPinging: !fixtureOnly && !sideBySideOfflineMode && !terminalMetadataOnly,
        defaultsOverride: fixtureDefaults,
        refreshUsage: { [weak self] in
            await self?.appState.refreshUsageIfStale()
            return self?.appState.usage
        },
        planPingSender: makeSIWCPlanPingSender(),
        scheduledTransportAvailable: false
    )
    private var cancellables = Set<AnyCancellable>()

    public convenience init(
        fixtureOnly: Bool = false,
        historyFileURL: URL? = nil,
        sideBySideOfflineMode: Bool = false,
        codexAppServerEnabled: Bool = false,
        terminalMetadataOnly: Bool = false,
        terminalMetadataDiagnostic: Bool = false,
        isolatedFixtureDefaults: UserDefaults? = nil
    ) {
        self.init(
            fixtureOnly: fixtureOnly,
            codexAppServerSource: codexAppServerEnabled && !fixtureOnly ? .production() : nil,
            historyFileURL: historyFileURL,
            sideBySideOfflineMode: sideBySideOfflineMode,
            defaultsOverride: isolatedFixtureDefaults,
            codexAppServerEnabled: codexAppServerEnabled,
            terminalMetadataOnly: terminalMetadataOnly,
            terminalMetadataDiagnostic: terminalMetadataDiagnostic
        )
    }

    init(
        fixtureOnly: Bool,
        codexAppServerSource: CodexAppServerProductionSource?,
        historyFileURL: URL? = nil,
        sideBySideOfflineMode: Bool = false,
        defaultsOverride: UserDefaults? = nil,
        codexAppServerEnabled: Bool = false,
        terminalMetadataOnly: Bool = false,
        terminalMetadataDiagnostic: Bool = false
    ) {
        self.fixtureOnly = fixtureOnly
        self.sideBySideOfflineMode = sideBySideOfflineMode
        self.terminalMetadataOnly = terminalMetadataOnly
        self.terminalMetadataDiagnostic = terminalMetadataDiagnostic
        self.codexAppServerEnabled = codexAppServerEnabled
        self.codexAppServerSource = codexAppServerSource
        let defaults: UserDefaults?
        if fixtureOnly, defaultsOverride == nil {
            do {
                defaults = try Self.makeFixtureDefaults()
            } catch {
                preconditionFailure("Unable to create isolated GPT preview defaults: \\(error)")
            }
        } else {
            defaults = defaultsOverride
        }
        self.fixtureDefaults = defaults
        self.settings = SettingsStore(
            defaultsOverride: defaults,
            usesKeychain: !fixtureOnly && !sideBySideOfflineMode && !terminalMetadataOnly,
            fixtureOnly: fixtureOnly
        )
        self.history = UsageHistoryStore(
            fileURL: fixtureOnly ? (historyFileURL ?? Self.fixtureHistoryURL()) : historyFileURL
        )
        _ = appState
        if fixtureOnly || sideBySideOfflineMode { appState.usage = Self.fixtureUsage() }
        _ = codexSessionPinger
        if fixtureOnly || sideBySideOfflineMode { codexSessionPinger.updateUsage(appState.usage) }
        appState.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        settings.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        history.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        codexSessionPinger.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        appState.$usage
            .sink { [weak self] usage in self?.codexSessionPinger.updateUsage(usage) }
            .store(in: &cancellables)
    }

    private static func fixtureHistoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("SessionTrackerRustPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("gpt-usage-history.json")
    }

    private static func fixtureUsage(observedAt: Date = Date()) -> GPTUsage {
        let sessionReset = observedAt.addingTimeInterval(7_200)
        let weeklyReset = observedAt.addingTimeInterval(86_400 * 3)
        return GPTUsage(
            tracks: [
                GPTUsageTrack(id: "codex-session", scope: .codex, title: "Session (5h)",
                              usedPercent: 42, remaining: nil, limit: nil, resetsAt: sessionReset,
                              windowSeconds: 18_000, isBlocked: false, modelSlug: nil),
                GPTUsageTrack(id: "codex-weekly", scope: .codex, title: "Weekly",
                              usedPercent: 19, remaining: nil, limit: nil, resetsAt: weeklyReset,
                              windowSeconds: 604_800, isBlocked: false, modelSlug: nil),
                GPTUsageTrack(id: "chatgpt-message-usage", scope: .chatGPTModel, title: "Messages",
                              usedPercent: 22, remaining: nil, limit: nil, resetsAt: nil,
                              windowSeconds: nil, isBlocked: false, modelSlug: nil)
            ],
            blockedFeatures: [], planType: "plus", fetchedAt: observedAt
        )
    }

    public var codexWeeklyPercent: Int? {
        guard let weekly = appState.usage?.weeklyTrack,
              settings.isUsageTrackVisible(weekly.preferenceID) else { return nil }
        return weekly.usedPercent
    }

    public var menuBarMeterOptions: [GPTMenuBarMeterOption] {
        var options: [GPTMenuBarMeterOption] = []
        for track in appState.usage?.tracks ?? []
            where track.usedPercent != nil && settings.isUsageTrackVisible(track.preferenceID) {
            let option = GPTMenuBarMeterOption(id: track.preferenceID, title: track.title)
            if !options.contains(where: { $0.id == option.id }) { options.append(option) }
        }
        return options
    }

    public func menuBarPercent(for preferenceID: String) -> Int? {
        guard settings.isUsageTrackVisible(preferenceID) else { return nil }
        return appState.usage?.tracks.first(where: { $0.preferenceID == preferenceID })?.usedPercent
    }

    public var displayedPlan: String? {
        let plan = appState.usage?.planType ?? settings.accountPlanType
        guard !plan.isEmpty else { return nil }
        return plan.replacingOccurrences(of: "_", with: " ").capitalized + " account"
    }

    public func configuredThresholds(for track: String) -> [Int] {
        guard settings.alertEnabledUsageTrackIDs.contains(track) else { return [] }
        return settings.alertThresholds(for: track)
    }

    public var terminalAppearance: GPTTerminalAppearanceDraft {
        get { .init(clearGlass: settings.preferClearGlass, showHistoryChart: settings.showHistoryChart,
                    autoShowNewLimits: settings.automaticallyShowNewUsageTracks) }
        set {
            settings.preferClearGlass = newValue.clearGlass
            settings.showHistoryChart = newValue.showHistoryChart
            settings.automaticallyShowNewUsageTracks = newValue.autoShowNewLimits
        }
    }

    public var prefersClearGlass: Bool { settings.preferClearGlass }
    public var commandIEnabled: Bool { settings.enableCommandIShortcut }
    public var wakeHelperInstalled: Bool { codexSessionPinger.wakeHelperInstalled }
    public var wakeSupportStatus: String { codexSessionPinger.wakeSupportStatus }
    public var isInstallingWakeSupport: Bool { codexSessionPinger.isInstallingWakeSupport }

    public func refreshIfStale() async {
        await appState.refreshUsageIfStale()
    }

    public func refresh() async {
        await appState.refreshUsage()
    }

    public func modelCatalogReport() async -> String {
        if terminalMetadataOnly { return "Use the local Codex model picker for terminal-only builds." }
        if fixtureOnly { return "Fixture-only preview: live model catalog reads are disabled." }
        if sideBySideOfflineMode { return "Offline side-by-side test: live model catalog reads are disabled." }
        do {
            let auth = try await ChatGPTWebSession.resolve(savedCredential: settings.sessionKey,
                accountID: settings.organizationID, cookieHeader: settings.effectiveCookieHeader)
            let payload = try await ChatGPTModelCatalog.fetchPayload(auth: auth, cookieHeader: settings.effectiveCookieHeader)
            let fields = ["slug", "title", "reasoning_type", "is_work_mode_model", "thinking_efforts"]
            let models = (payload["models"] as? [[String: Any]] ?? []).map { model in
                model.filter { fields.contains($0.key) }
            }
            let data = try JSONSerialization.data(withJSONObject: models, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        } catch { return "Model catalog unavailable: \(error.localizedDescription)" }
    }

    public func verifyLowestModelPings() async -> String {
        if fixtureOnly { return "Fixture-only preview: live model lookups and pings are disabled." }
        if sideBySideOfflineMode { return "Offline side-by-side test: live model lookups and pings are disabled." }
        do {
            let auth = try await ChatGPTWebSession.resolve(savedCredential: settings.sessionKey,
                accountID: settings.organizationID, cookieHeader: settings.effectiveCookieHeader)
            let models = try await ChatGPTModelCatalog.fetch(auth: auth, cookieHeader: settings.effectiveCookieHeader)
            settings.registerAvailablePingModels(models)
            let originalWork = codexSessionPinger.conversationID
            let originalChat = settings.pingConversationID
            guard !originalWork.isEmpty, !originalChat.isEmpty, originalWork != originalChat,
                  let workModel = ChatGPTModelCatalog.lowestUsageOption(in: models, workMode: true),
                  let chatModel = ChatGPTModelCatalog.lowestUsageOption(in: models, workMode: false) else {
                return "Existing separate chats and a live model list are required."
            }
            var workPreferences = codexSessionPinger.preferences
            workPreferences.model = workModel.slug
            workPreferences.reasoningEffort = ChatGPTModelCatalog.lowestEffort(for: workModel).id
            let start = Date()
            let workStatus = await codexSessionPinger.testConnection(preferences: workPreferences)
            let record = codexSessionPinger.records.last
            let workPassed = record?.success == true && (record?.date ?? .distantPast) >= start
                && record?.model == workModel.slug && record?.conversationID == originalWork
                && codexSessionPinger.confirmedEffort == workPreferences.reasoningEffort
            let chatEffort = ChatGPTModelCatalog.lowestEffort(for: chatModel).id
            let chat = await appState.sendChatGPTPing(model: chatModel.slug, effort: chatEffort, message: "Say 1")
            // Non-reasoning models normally omit effort metadata. Do not invent a
            // confirmation, or reject a confirmed model that has no effort control.
            let chatEffortMatches = chat?.confirmedReasoningEffort == chatEffort
                || (!chatModel.usesReasoning && chatEffort == "none" && chat?.confirmedReasoningEffort == nil)
            let chatPassed = chat?.confirmedModel == chatModel.slug && chat?.conversationID == originalChat
                && chatEffortMatches
            if workPassed { codexSessionPinger.applyPreferences(workPreferences) }
            if chatPassed { settings.pingModel = chatModel.slug; settings.pingReasoningEffort = chatEffort }
            let result: [String: Any] = ["workPassed": workPassed, "chatPassed": chatPassed,
                "workModel": workModel.displayTitle, "workEffort": ChatGPTModelCatalog.lowestEffort(for: workModel).title,
                "workStatus": workStatus, "chatModel": chatModel.displayTitle,
                "confirmedWorkEffort": codexSessionPinger.confirmedEffort ?? "unconfirmed",
                "confirmedChatEffort": chat?.confirmedReasoningEffort ?? "unconfirmed",
                "chatUsesReasoning": chatModel.usesReasoning,
                "chatStatus": appState.pingStatus ?? "", "sameWorkChat": codexSessionPinger.conversationID == originalWork,
                "sameChatGPTChat": settings.pingConversationID == originalChat]
            return String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
        } catch { return "Verification failed: \(error.localizedDescription)" }
    }

    public var terminalUsageSample: (observedAt: Date?, fiveHourPercent: Int?, weeklyPercent: Int?) {
        guard terminalMetadataOnly, let usage = appState.usage else { return (nil, nil, nil) }
        func observedPercent(_ track: GPTUsageTrack?) -> Int? {
            guard let track else { return nil }
            return track.isBlocked ? 100 : track.usedPercent
        }
        return (usage.fetchedAt, observedPercent(usage.rollingFiveHourTrack), observedPercent(usage.weeklyTrack))
    }

    public var terminalCLIInstalled: Bool { CodexExecutableLocator.locate() != nil }

    public var terminalMetadataConnected: Bool { appState.usage?.tracks.isEmpty == false }
    public var terminalMetadataRefreshing: Bool { appState.isRefreshingUsage }
    public var terminalMetadataError: String? { appState.usageError }
    public var terminalModelChoices: [(id: String, title: String)] {
        settings.availablePingModels
            .filter { $0.isWorkMode && $0.discoveredViaRust }
            .map { ($0.slug, $0.title) }
    }
    public var terminalModelCount: Int { terminalModelChoices.count }

    /// Use only the exact model's reported CLI efforts. The web catalog's
    /// synthesized defaults/rankings are not evidence of CLI support.
    public func terminalModelEfforts(for model: String) -> [(id: String, title: String)] {
        Self.terminalEffortChoices(for: model, in: settings.availablePingModels)
            .map { ($0.id, $0.title) }
    }

    nonisolated static func terminalEffortChoices(for model: String, in options: [ChatGPTModelOption]) -> [ChatGPTThinkingEffort] {
        guard let exact = options.first(where: { $0.slug == model && $0.isWorkMode && $0.discoveredViaRust }) else { return [] }
        let reported = Set(exact.thinkingEfforts.map { $0.id })
        return TrackerCLIReasoningEffort.order.filter { $0 != "max" && reported.contains($0) }
            .map { ChatGPTThinkingEffort(id: $0, title: TrackerCLIReasoningEffort.label($0)) }
    }

    public func sessionTimingSnapshot(now: Date) -> [String: Any] {
        let pinger = codexSessionPinger
        return ["scheduleEnabled": pinger.enabled,
            "slots": pinger.slots.map { String(format: "%02d:%02d", $0.hour, $0.minute) },
            "nextScheduled": pinger.nextFireDate?.timeIntervalSince1970 as Any? ?? NSNull(),
            "scheduledSeconds": pinger.nextFireDate.map { max(0, $0.timeIntervalSince(now)) } as Any? ?? NSNull(),
            "nextPossible": pinger.nextPossibleSessionDate(now: now).timeIntervalSince1970,
            "possibleSeconds": max(0, pinger.nextPossibleSessionDate(now: now).timeIntervalSince(now)),
            "reportedReset": appState.usage?.rollingFiveHourResetsAt?.timeIntervalSince1970 as Any? ?? NSNull(),
            "usageLoaded": appState.usage != nil]
    }

    /// Opt-in signed-app diagnostic. It never creates or resets a chat and
    /// reports only identifiers and results, never account credentials.
    public func verifyCodexChatReuse() async -> String {
        if fixtureOnly { return "{\"passed\":false,\"error\":\"Fixture-only preview disables live pings\"}" }
        if sideBySideOfflineMode { return "{\"passed\":false,\"error\":\"Offline side-by-side test disables live pings\"}" }
        let originalID = codexSessionPinger.conversationID
        let originalChatGPTID = settings.pingConversationID
        guard !originalID.isEmpty, originalID != originalChatGPTID else {
            return "{\"passed\":false,\"error\":\"A distinct existing Codex Work chat is required\"}"
        }
        var results: [[String: Any]] = []
        for _ in 0..<2 {
            let started = Date()
            let status = await codexSessionPinger.testConnection()
            let record = codexSessionPinger.records.last
            let passed = record?.success == true && (record?.date ?? .distantPast) >= started
                && record?.conversationID == originalID
                && codexSessionPinger.conversationID == originalID
                && record?.model?.hasSuffix("-wm") == true
                && settings.pingConversationID == originalChatGPTID
            results.append(["passed": passed, "conversationID": codexSessionPinger.conversationID, "status": status])
            if !passed { break }
        }
        let report: [String: Any] = [
            "passed": results.count == 2 && results.allSatisfy { $0["passed"] as? Bool == true },
            "originalConversationID": originalID,
            "chatGPTConversationUnchanged": settings.pingConversationID == originalChatGPTID,
            "pings": results
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{\"passed\":false}" }
        return json
    }

    public func refreshWakeSupportState() {
        codexSessionPinger.refreshWakeSupportState()
    }

    public func setLaunchAtLoginPreference(_ enabled: Bool) {
        settings.launchAtLogin = enabled
    }

    public func configureWindowActions(
        close: @escaping () -> Void,
        togglePopover: @escaping () -> Void
    ) {
        appState.closeSettingsWindow = close
        appState.requestTogglePopover = togglePopover
    }

    public func configureTerminalSessionAvailability() {
        guard terminalMetadataOnly && !terminalMetadataDiagnostic else { return }
        appState.shouldNotifyTerminalSessionAvailable = { [weak self] in
            self?.codexSessionPinger.notifySessionAvailable == true
        }
    }

    public func terminalPingNotificationEnabled(result: TrackerTerminalPingSchedule.Result, automatic: Bool) -> Bool {
        switch result {
        case .sent: automatic ? codexSessionPinger.notifySessionStarted : codexSessionPinger.notifyOnSuccess
        case .blocked, .deliveryUnknown: codexSessionPinger.notifyOnFailure
        case .quietSkip: false
        }
    }

    public func saveAndCloseSettings() {
        appState.requestSaveAndCloseSettings?()
    }
}

@MainActor
public struct GPTCombinedMenuContent: View {
    @ObservedObject private var feature: GPTFeatureState
    private let tab: GPTCombinedTab

    private let terminalSchedule: (() -> Date?)?

    public init(feature: GPTFeatureState, tab: GPTCombinedTab, terminalSchedule: (() -> Date?)? = nil) {
        self.feature = feature
        self.tab = tab
        self.terminalSchedule = terminalSchedule
    }

    public var body: some View {
        MenuBarContentView(embeddedTab: tab == .codex ? .codex : .chatGPT, terminalSchedule: terminalSchedule)
            .environmentObject(feature.settings)
            .environmentObject(feature.history)
            .environmentObject(feature.appState)
            .environmentObject(feature.codexSessionPinger)
    }
}

@MainActor
public struct GPTCombinedSettingsContent: View {
    @ObservedObject private var feature: GPTFeatureState
    private let topLeadingInset: CGFloat
    private let tab: GPTCombinedTab
    private let serviceVisibility: Binding<Bool>?
    private let isActive: Bool
    private let onOpenSystemSettings: (() -> Void)?
    private let selectedTab: Binding<TrackerSettingsTab>?
    private let terminalGeneral: AnyView?
    private let previewGeneralHeader: AnyView?
    private let previewAlerts: AnyView?
    private let accountProviderLabel: String?
    private let additionalGeneralContent: AnyView?
    private let terminalProvider: GPTTerminalSettingsProvider?
    private let previewSessionDisplay: AnyView?
    private let previewUsage: (session: Binding<Bool>, weekly: Binding<Bool>)?
    private let previewShortcut: Binding<Bool>?
    private let previewRefresh: (() -> Void)?
    private let previewRefreshing: Bool
    private let previewSave: (() -> Bool)?
    private let previewHasChanges: Bool?
    private let previewAppearance: Binding<GPTTerminalAppearanceDraft>?
    private let previewHistory: Binding<Bool>?

    public init(
        feature: GPTFeatureState,
        tab: GPTCombinedTab,
        topLeadingInset: CGFloat,
        serviceVisibility: Binding<Bool>? = nil,
        isActive: Bool = true,
        onOpenSystemSettings: (() -> Void)? = nil,
        selectedTab: Binding<TrackerSettingsTab>? = nil,
        terminalGeneral: AnyView? = nil,
        previewGeneralHeader: AnyView? = nil,
        previewAlerts: AnyView? = nil,
        accountProviderLabel: String? = nil,
        additionalGeneralContent: AnyView? = nil,
        terminalProvider: GPTTerminalSettingsProvider? = nil,
        previewSessionDisplay: AnyView? = nil,
        previewUsage: (session: Binding<Bool>, weekly: Binding<Bool>)? = nil,
        previewShortcut: Binding<Bool>? = nil,
        previewRefresh: (() -> Void)? = nil,
        previewRefreshing: Bool = false,
        previewSave: (() -> Bool)? = nil,
        previewHasChanges: Bool? = nil,
        previewAppearance: Binding<GPTTerminalAppearanceDraft>? = nil,
        previewHistory: Binding<Bool>? = nil
    ) {
        self.feature = feature
        self.tab = tab
        self.topLeadingInset = topLeadingInset
        self.serviceVisibility = serviceVisibility
        self.isActive = isActive
        self.onOpenSystemSettings = onOpenSystemSettings
        self.selectedTab = selectedTab
        self.terminalGeneral = terminalGeneral
        self.previewGeneralHeader = previewGeneralHeader
        self.previewAlerts = previewAlerts
        self.accountProviderLabel = accountProviderLabel
        self.additionalGeneralContent = additionalGeneralContent
        self.terminalProvider = terminalProvider
        self.previewSessionDisplay = previewSessionDisplay
        self.previewUsage = previewUsage
        self.previewShortcut = previewShortcut
        self.previewRefresh = previewRefresh
        self.previewRefreshing = previewRefreshing
        self.previewSave = previewSave
        self.previewHasChanges = previewHasChanges
        self.previewAppearance = previewAppearance
        self.previewHistory = previewHistory
    }

    public var body: some View {
        SettingsView(
            topLeadingInset: topLeadingInset,
            saveOnDisappear: previewHasChanges == nil,
            showsUpdateControls: false,
            combinedMode: true,
            codexDeviceLoginAllowed: feature.codexDeviceLoginAllowed,
            settingsScope: tab == .codex ? .codex : .chatGPT,
            serviceVisibility: serviceVisibility,
            isActive: isActive,
            onOpenSystemSettings: onOpenSystemSettings,
            selectedTab: selectedTab,
            terminalGeneral: terminalGeneral,
            previewGeneralHeader: previewGeneralHeader,
            previewAlerts: previewAlerts,
            accountProviderLabel: accountProviderLabel,
            additionalGeneralContent: additionalGeneralContent,
            terminalProvider: terminalProvider,
            previewSessionDisplay: previewSessionDisplay,
            previewUsage: previewUsage,
            previewShortcut: previewShortcut,
            previewRefresh: previewRefresh,
            previewRefreshing: previewRefreshing,
            previewSave: previewSave,
            previewHasChanges: previewHasChanges,
            previewAppearance: previewAppearance,
            previewHistory: previewHistory
        )
            .environmentObject(feature.settings)
            .environmentObject(feature.history)
            .environmentObject(feature.appState)
            .environmentObject(feature.codexSessionPinger)
    }
}
