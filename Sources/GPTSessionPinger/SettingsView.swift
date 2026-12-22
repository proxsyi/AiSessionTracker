import AppKit
import SwiftUI
import TrackerDesignSystem

private struct UsageSettingRow: Identifiable {
    let id: String
    let title: String
    let detail: String
    let scope: GPTUsageScope
    let supportsPercentageAlerts: Bool
}

struct SettingsAccountPresentation: Equatable {
    let provider: String
    let isFixtureAccount: Bool
    let showsKeysControl: Bool
    let showsAdditionalGeneralContent: Bool

    static func resolve(
        settingsFixtureOnly: Bool,
        accountProviderLabel: String?,
        usesCodexAppServerLogin: Bool,
        hasAdditionalGeneralContent: Bool
    ) -> SettingsAccountPresentation {
        let fixtureProvider = settingsFixtureOnly ? accountProviderLabel : nil
        let isFixtureAccount = fixtureProvider != nil
        return SettingsAccountPresentation(
            provider: fixtureProvider ?? "ChatGPT",
            isFixtureAccount: isFixtureAccount,
            showsKeysControl: !usesCodexAppServerLogin && !isFixtureAccount,
            showsAdditionalGeneralContent: settingsFixtureOnly && hasAdditionalGeneralContent
        )
    }
}

/// Shared presentation used by the original Codex settings and providers
/// that supply their own settings data and actions.
public struct GPTProviderSettingsWindow<Content: View, Footer: View>: View {
    private let selection: Binding<TrackerSettingsTab>
    private let accent: Color
    private let clearGlass: Bool
    private let topLeadingInset: CGFloat
    private let frameWidth: CGFloat
    private let frameHeight: CGFloat
    private let content: Content
    private let footer: Footer

    public init(
        selectedTab: Binding<TrackerSettingsTab>, accent: Color, clearGlass: Bool,
        topLeadingInset: CGFloat = 0, frameWidth: CGFloat = 500, frameHeight: CGFloat = 640,
        @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer
    ) {
        selection = selectedTab
        self.accent = accent
        self.clearGlass = clearGlass
        self.topLeadingInset = topLeadingInset
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.content = content()
        self.footer = footer()
    }

    public var body: some View {
        TrackerSettingsWindow(
            selectedTab: selection, accent: accent, secondary: GPTTheme.textSecondary,
            clearGlass: clearGlass, topLeadingInset: topLeadingInset,
            frameWidth: frameWidth, frameHeight: frameHeight,
            content: { content }, footer: { footer }
        )
    }
}

/// Data and actions for another CLI provider using the actual Codex settings panels.
public struct GPTTerminalSettingsProvider {
    let name: String
    let accent: Color
    let sessionVisible: Binding<Bool>
    let weeklyVisible: Binding<Bool>
    let nextVisible: Binding<Bool>
    let alerts: Binding<Bool>
    let recordWeekly: Binding<Bool>
    let showTrend: Binding<Bool>
    let pingAlerts: [Binding<Bool>]
    let serviceOutage: Binding<Bool>
    let serviceDegraded: Binding<Bool>
    let clearHistory: () -> Void
    let refreshDisabled: Bool
    let refresh: () -> Void
    let close: () -> Void

    public init(name: String, accent: Color, sessionVisible: Binding<Bool>, weeklyVisible: Binding<Bool>,
                nextVisible: Binding<Bool>, alerts: Binding<Bool>, recordWeekly: Binding<Bool>,
                showTrend: Binding<Bool>, pingAlerts: [Binding<Bool>], serviceOutage: Binding<Bool>,
                serviceDegraded: Binding<Bool>, clearHistory: @escaping () -> Void,
                refreshDisabled: Bool, refresh: @escaping () -> Void, close: @escaping () -> Void) {
        self.name = name
        self.accent = accent
        self.sessionVisible = sessionVisible
        self.weeklyVisible = weeklyVisible
        self.nextVisible = nextVisible
        self.alerts = alerts
        self.recordWeekly = recordWeekly
        self.showTrend = showTrend
        self.pingAlerts = pingAlerts
        self.serviceOutage = serviceOutage
        self.serviceDegraded = serviceDegraded
        self.clearHistory = clearHistory
        self.refreshDisabled = refreshDisabled
        self.refresh = refresh
        self.close = close
    }
}

public struct GPTTerminalAppearanceDraft: Equatable {
    public var clearGlass: Bool
    public var showHistoryChart: Bool
    public var autoShowNewLimits: Bool

    public init(clearGlass: Bool, showHistoryChart: Bool, autoShowNewLimits: Bool) {
        self.clearGlass = clearGlass
        self.showHistoryChart = showHistoryChart
        self.autoShowNewLimits = autoShowNewLimits
    }
}

struct SettingsView: View {
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var history: UsageHistoryStore
    @EnvironmentObject var codexSessionPinger: CodexSessionPinger
    @StateObject private var codexDeviceLoginCoordinator: CodexDeviceCodeLoginCoordinator
    let topLeadingInset: CGFloat
    let saveOnDisappear: Bool
    let frameWidth: CGFloat
    let frameHeight: CGFloat
    let showsUpdateControls: Bool
    let combinedMode: Bool
    let codexDeviceLoginAllowed: Bool
    let settingsScope: UsageDisplayTab?
    let serviceVisibility: Binding<Bool>?
    let isActive: Bool
    let onOpenSystemSettings: (() -> Void)?
    let sharedSelectedTab: Binding<TrackerSettingsTab>?
    let terminalGeneral: AnyView?
    let previewGeneralHeader: AnyView?
    let previewAlerts: AnyView?
    let accountProviderLabel: String?
    let additionalGeneralContent: AnyView?
    let terminalProvider: GPTTerminalSettingsProvider?
    let previewNextSession: Binding<Bool>?
    let previewUsage: (session: Binding<Bool>, weekly: Binding<Bool>)?
    let previewShortcut: Binding<Bool>?
    let previewRefresh: (() -> Void)?
    let previewRefreshing: Bool
    let previewSave: (() -> Bool)?
    let previewHasChanges: Bool?
    let previewAppearance: Binding<GPTTerminalAppearanceDraft>?
    let previewHistory: Binding<Bool>?
    private var clearGlass: Bool { previewAppearance?.wrappedValue.clearGlass ?? preferClearGlass }
    private var accent: Color { terminalProvider?.accent ?? GPTTheme.accent }
    private var terminalMode: Bool { terminalGeneral != nil }
    @AppStorage(TrackerTerminalPreferences.codexAlerts) private var terminalAlerts = false
    @AppStorage(TrackerTerminalPreferences.codexHistory) private var terminalHistory = false

    @State private var codexDraft = CodexSessionPinger.Preferences()
    @State private var discardChanges = false
    @State private var localSelectedTab: TrackerSettingsTab = .general
    @State private var showCategoryTabs = true
    @State private var showHistoryChart = true
    @State private var automaticallyShowNewUsageTracks = true
    @State private var hiddenTrackIDs: Set<String> = []
    @State private var alertTrackIDs: Set<String> = []
    @State private var trackThresholds: [String: Set<Int>] = [:]
    @State private var enableCommandIShortcut = true
    @State private var preferClearGlass = true
    @State private var launchAtLogin = false
    @State private var notifyOnServiceOutage = true
    @State private var notifyOnServiceDegraded = true
    @State private var autoUpdate = true
    @State private var showingLogin = false
    @State private var showKeys = false
    @State private var isClearingLogin = false
    @State private var pingModel = ChatGPTModelCatalog.lowestUsageModelSlug
    @State private var pingReasoningEffort = "none"
    @State private var pingMessage = "Say 1"
    @State private var isTestingConnection = false
    @State private var connectionTestResult: String?
    @State private var providerNotificationTestStatus: String?

    init(
        topLeadingInset: CGFloat = 0,
        saveOnDisappear: Bool = false,
        frameWidth: CGFloat = 500,
        frameHeight: CGFloat = 640,
        showsUpdateControls: Bool = true,
        combinedMode: Bool = false,
        codexDeviceLoginAllowed: Bool = true,
        settingsScope: UsageDisplayTab? = nil,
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
        previewNextSession: Binding<Bool>? = nil,
        previewUsage: (session: Binding<Bool>, weekly: Binding<Bool>)? = nil,
        previewShortcut: Binding<Bool>? = nil,
        previewRefresh: (() -> Void)? = nil,
        previewRefreshing: Bool = false,
        previewSave: (() -> Bool)? = nil,
        previewHasChanges: Bool? = nil,
        previewAppearance: Binding<GPTTerminalAppearanceDraft>? = nil,
        previewHistory: Binding<Bool>? = nil,
        codexDeviceLoginCoordinator: CodexDeviceCodeLoginCoordinator? = nil
    ) {
        self.topLeadingInset = topLeadingInset
        self.saveOnDisappear = saveOnDisappear
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.showsUpdateControls = showsUpdateControls
        self.combinedMode = combinedMode
        self.codexDeviceLoginAllowed = codexDeviceLoginAllowed
        self.settingsScope = settingsScope
        self.serviceVisibility = serviceVisibility
        self.isActive = isActive
        self.onOpenSystemSettings = onOpenSystemSettings
        self.sharedSelectedTab = selectedTab
        self.terminalGeneral = terminalGeneral
        self.previewGeneralHeader = previewGeneralHeader
        self.previewAlerts = previewAlerts
        self.accountProviderLabel = accountProviderLabel
        self.additionalGeneralContent = additionalGeneralContent
        self.terminalProvider = terminalProvider
        self.previewNextSession = previewNextSession
        self.previewUsage = previewUsage
        self.previewShortcut = previewShortcut
        self.previewRefresh = previewRefresh
        self.previewRefreshing = previewRefreshing
        self.previewSave = previewSave
        self.previewHasChanges = previewHasChanges
        self.previewAppearance = previewAppearance
        self.previewHistory = previewHistory
        _codexDeviceLoginCoordinator = StateObject(
            wrappedValue: codexDeviceLoginCoordinator ?? .production(loginAllowed: codexDeviceLoginAllowed)
        )
    }

    private var selectedTab: Binding<TrackerSettingsTab> {
        sharedSelectedTab ?? $localSelectedTab
    }

    var body: some View {
        GPTProviderSettingsWindow(
            selectedTab: selectedTab,
            accent: accent,
            clearGlass: clearGlass,
            topLeadingInset: topLeadingInset,
            frameWidth: frameWidth,
            frameHeight: frameHeight,
            content: { tabContent },
            footer: { footer }
        )
        .environment(\.gptClearGlass, clearGlass)
        .onAppear {
            discardChanges = false
            loadCurrentValues()
            if !terminalMode && usesCodexAppServerLogin { codexDeviceLoginCoordinator.refreshLocalStatus() }
            installSaveActionIfActive()
        }
        .onChange(of: previewHasChanges) { _ in installSaveActionIfActive() }
        .onChange(of: isActive) { active in
            if active {
                discardChanges = false
                loadCurrentValues()
                if !terminalMode && usesCodexAppServerLogin { codexDeviceLoginCoordinator.refreshLocalStatus() }
                installSaveActionIfActive()
            } else if saveOnDisappear && !discardChanges {
                save(closeWindow: false)
            }
        }
        .onDisappear {
            if saveOnDisappear && isActive && !discardChanges { save(closeWindow: false) }
            if isActive { appState.requestSaveAndCloseSettings = nil }
        }
        .sheet(isPresented: $showingLogin) {
            if usesCodexAppServerLogin {
                CodexDeviceCodeLoginSheet(coordinator: codexDeviceLoginCoordinator)
            } else if settings.fixtureOnly {
                VStack(spacing: 12) {
                    Text("Sign-in is disabled in the fixture-only preview.")
                    Text("Your account and Keychain are not used.")
                        .foregroundStyle(.secondary)
                }
                .padding(24)
                .frame(minWidth: 320, minHeight: 140)
            } else {
                CookieLoginSheet { capture in handleLoginCapture(capture) }
            }
        }
    }

    private func installSaveActionIfActive() {
        guard isActive else { return }
        appState.requestSaveAndCloseSettings = {
            if let previewHasChanges {
                guard !previewHasChanges || previewSave?() == true else { return }
                closeSettings()
            } else {
                save(showPopoverAfterClose: true)
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch selectedTab.wrappedValue {
            case .general:
                if let terminalGeneral {
                    if let previewGeneralHeader { settingsCard { previewGeneralHeader } }
                    settingsCard { terminalGeneral }
                    if !combinedMode || (serviceVisibility != nil && settingsScope != nil) {
                        settingsCard { displaySection }
                    }
                } else {
                    settingsCard { accountSection }
                    if accountPresentation.showsAdditionalGeneralContent, let additionalGeneralContent {
                        settingsCard { additionalGeneralContent }
                    }
                    settingsCard { displaySection }
                    if combinedMode && settingsScope == .codex {
                        settingsCard { codexSessionPingerSection }
                        settingsCard { codexSessionActivitySection }
                    } else if settingsScope != .codex {
                        settingsCard { pingSection }
                    }
                    if !(combinedMode && settingsScope == .codex) { settingsCard { activitySection } }
                }
            case .usage:
                settingsCard { trackedUsageSection }
                if combinedMode && settingsScope == .codex {
                    settingsCard { codexSessionDisplaySection }
                }
                settingsCard { usageDisplaySection }
            case .alerts:
                if let previewAlerts {
                    previewAlerts
                } else {
                    if terminalMode {
                        settingsCard {
                            TrackerSettingsSection("\(terminalProvider?.name ?? "Codex") notifications") {
                                toggleRow("Enable CLI alerts", isOn: terminalProvider?.alerts ?? $terminalAlerts)
                                TrackerSettingsCaption("Off by default. macOS controls notification permission, banners, and sound.")
                            }
                        }
                    }
                    Group {
                        settingsCard { usageAlertsSection }
                        if combinedMode && settingsScope == .codex {
                            settingsCard { codexPingAlertsSection }
                        }
                        settingsCard { serviceAlertsSection }
                    }
                    .disabled(terminalMode && previewRefresh == nil && terminalProvider == nil && !terminalAlerts)
                }
            case .app:
                settingsCard { appSection }
                if showsUpdateControls {
                    settingsCard { updatesSection }
                }
            }
        }
        .trackerSettingsCardStack()
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        TrackerSettingsCard(clearGlass: clearGlass, content: content)
    }

    private var usesCodexAppServerLogin: Bool {
        combinedMode && settingsScope == .codex && !settings.fixtureOnly
    }

    private var accountPresentation: SettingsAccountPresentation {
        SettingsAccountPresentation.resolve(
            settingsFixtureOnly: settings.fixtureOnly,
            accountProviderLabel: accountProviderLabel,
            usesCodexAppServerLogin: usesCodexAppServerLogin,
            hasAdditionalGeneralContent: additionalGeneralContent != nil
        )
    }

    private var accountConnected: Bool {
        guard !accountPresentation.isFixtureAccount else { return false }
        guard usesCodexAppServerLogin else { return settings.isConfigured }
        guard codexDeviceLoginAllowed else { return false }
        if case .connected = codexDeviceLoginCoordinator.state { return true }
        if case .savedCredentials = codexDeviceLoginCoordinator.state { return true }
        return false
    }

    private var accountStatus: String? {
        if accountPresentation.isFixtureAccount { return "Fixture-only preview · sign-in disabled" }
        guard !usesCodexAppServerLogin else {
            return settings.isConfigured ? "Connected · \(planName)" : nil
        }
        guard codexDeviceLoginAllowed else { return "Offline side-by-side test · sign-in disabled" }
        switch codexDeviceLoginCoordinator.state {
        case let .connected(planType, _):
            let title = planType.replacingOccurrences(of: "_", with: " ").capitalized
            return "Connected · \(title)"
        case .savedCredentials:
            return "Saved sign-in · reconnect to verify"
        case .starting:
            return "Starting secure sign-in…"
        case .awaitingVerification:
            return "Waiting for sign-in confirmation"
        case .cancelled:
            return "Sign-in cancelled"
        case .idle, .failed:
            return nil
        }
    }

    private var accountError: String? {
        guard !accountPresentation.isFixtureAccount else { return nil }
        guard !usesCodexAppServerLogin else { return settings.credentialPersistenceError }
        if case let .failed(message) = codexDeviceLoginCoordinator.state { return message }
        return nil
    }

    private var accountSection: some View {
        TrackerAccountSettings(connected: accountConnected, provider: accountPresentation.provider,
            status: accountStatus, error: accountError,
            busy: accountPresentation.isFixtureAccount || isClearingLogin || appState.isPinging || codexSessionPinger.isPinging || isTestingConnection || codexDeviceLoginCoordinator.isBusy || (usesCodexAppServerLogin && !codexDeviceLoginAllowed),
            accent: accent, onLogin: {
                guard !accountPresentation.isFixtureAccount else { return }
                guard !usesCodexAppServerLogin || codexDeviceLoginAllowed else { return }
                showingLogin = true
            }, onLogout: {
                guard !accountPresentation.isFixtureAccount else { return }
                guard !usesCodexAppServerLogin || codexDeviceLoginAllowed else { return }
                if usesCodexAppServerLogin { codexDeviceLoginCoordinator.disconnect() }
                else { clearLogin() }
            }) {
            if accountPresentation.showsKeysControl {
                Button { showKeys.toggle() } label: {
                    Label("Keys", systemImage: showKeys ? "chevron.down" : "chevron.right")
                }.gptGhostButton()
                if showKeys {
                    VStack(alignment: .leading, spacing: 8) {
                        detailRow("Access token", settings.maskedSessionKey.isEmpty ? "Not stored" : settings.maskedSessionKey)
                        detailRow("Account ID", settings.organizationID.isEmpty ? "Not reported" : settings.organizationID)
                        detailRow("App browser cookies", settings.cookieHeader.isEmpty ? "Not stored" : "Stored in Keychain")
                    }
                }
            }
        }
    }

    private var displaySection: some View {
        TrackerSettingsSection("Menu display") {
            if let serviceVisibility, let settingsScope {
                toggleRow("Show \(settingsScope.rawValue) dashboard", isOn: serviceVisibility, help: "Also controls this provider's menu-bar meter.")
            }
            if !combinedMode {
                toggleRow("Show Codex and ChatGPT tabs", isOn: $showCategoryTabs)
            }
        }
    }

    private var pingSection: some View {
        TrackerSettingsSection("Ping") {
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("Model")
                Picker("Model", selection: $pingModel) {
                    ForEach(pingModelOptions(for: pingModel, workMode: false)) { option in
                        Text(modelPickerTitle(option)).tag(option.slug)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .tint(accent)
                .help("Uses this model for every ping in one shared ChatGPT conversation.")
                .onChange(of: pingModel) { selected in
                    pingReasoningEffort = normalizedEffort(pingReasoningEffort, for: selected, workMode: false)
                }
                modelActions(workMode: false)
            }
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("Reasoning effort")
                Picker("Reasoning effort", selection: $pingReasoningEffort) {
                    ForEach(effortOptions(for: pingModel, workMode: false)) { effort in
                        Text(TrackerModelLabels.effort(effort.id, title: effort.title)).tag(effort.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .tint(accent)
            }
            VStack(alignment: .leading, spacing: 4) {
                fieldLabel("Message")
                TextField("Say 1", text: $pingMessage)
                    .textFieldStyle(.plain)
                    .gptGlassField()
            }
            HStack {
                if let pingStatus = appState.pingStatus {
                    Text(pingStatus).font(.system(size: 9)).foregroundColor(GPTTheme.textSecondary)
                }
            }
        }
    }

    private var codexSessionPingerSection: some View {
        TrackerPingSettings(enabled: $codexDraft.enabled, message: $codexDraft.message,
                            accent: accent, clearGlass: clearGlass) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Codex model", selection: $codexDraft.model) {
                    ForEach(codexModelPickerOptions) { option in
                        Text(option.availability == .discovered ? option.title : "\(option.title) · not discovered")
                            .tag(option.slug)
                            .disabled(!option.isSelectable)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .tint(accent)
                .help("Choose a Work model discovered from the isolated Codex app-server profile.")
                .onChange(of: codexDraft.model) { selected in
                    codexDraft.reasoningEffort = normalizedEffort(codexDraft.reasoningEffort, for: selected, workMode: true)
                }

                if discoveredCodexModels.isEmpty {
                    TrackerSettingsCaption("No Codex models discovered. Connect or reconnect, then refresh. Your saved model is preserved.")
                } else {
                    TrackerSettingsCaption("The app-server catalog does not report usage cost or entitlement. Choose manually; no lowest-usage model is verified yet.")
                }
                TrackerSettingsCaption("Scheduled pings remain disabled until the app-server transport and native-tool denial are verified.")
                Button(appState.isRefreshingModelCatalog ? "Refreshing…" : "Refresh models") {
                    Task { await appState.refreshCodexModelCatalog() }
                }
                .gptGhostButton()
                .disabled(!accountConnected || settings.fixtureOnly || appState.isRefreshingUsage || appState.isRefreshingModelCatalog)
            }
        } effort: {
            if let selectedModel = discoveredCodexModels.first(where: { $0.slug == codexDraft.model }) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("Reasoning effort")
                    Picker("Reasoning effort", selection: $codexDraft.reasoningEffort) {
                        ForEach(selectedModel.selectableEfforts) { effort in
                            Text(TrackerModelLabels.effort(effort.id, title: effort.title)).tag(effort.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tint(accent)
                }
            }
        } schedule: {
            TrackerScheduleEditor(slots: Binding(
                get: { codexDraft.slots.map { .init(hour: $0.hour, minute: $0.minute) } },
                set: { codexDraft.slots = $0.map { .init(hour: $0.hour, minute: $0.minute) } }
            ), accent: accent)
        }
    }

    private var discoveredCodexModels: [ChatGPTModelOption] {
        settings.availablePingModels.filter { $0.isWorkMode && $0.discoveredViaRust }
    }

    private var codexModelPickerOptions: [CodexModelPickerOption] {
        CodexModelPickerOption.make(from: settings.availablePingModels, selectedSlug: codexDraft.model)
    }

    private var codexSessionActivitySection: some View {
        TrackerSettingsSection("Activity") {
            HStack {
                fieldLabel("Success rate")
                Spacer()
                Text(codexSessionPinger.successRateText).font(.system(size: 12, weight: .medium).monospacedDigit())
            }
            HStack(alignment: .firstTextBaseline) {
                fieldLabel("Last result")
                Spacer()
                Text(codexSessionPinger.lastResultText).font(.system(size: 11)).lineLimit(2).multilineTextAlignment(.trailing)
            }
            if let model = codexSessionPinger.activeModel {
                TrackerSettingsCaption("Last successful model: \(TrackerModelLabels.openAI(model))")
            }
            if (codexSessionPinger.records.last?.success == false && codexSessionPinger.records.last?.isSkipped != true)
                || codexSessionPinger.needsChatRecovery, let status = codexSessionPinger.status {
                Text(status).font(.system(size: 11)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
            TrackerSettingsCaption("Each plan ping is a stateless Responses request. No chat or local tools are used.")
        }
    }

    private var codexSessionDisplaySection: some View {
        TrackerSettingsSection("Session display") {
            TrackerSessionDisplaySettings(nextPossible: terminalProvider?.nextVisible ?? $codexDraft.showNextPossibleCountdown, scheduled: $codexDraft.showScheduledCountdown,
                focusScheduled: Binding(get: { codexDraft.countdownFocus == .scheduled }, set: { codexDraft.countdownFocus = $0 ? .scheduled : .nextPossible }),
                autoStart: $codexDraft.autoStartAvailableSessions, accent: accent, clearGlass: clearGlass,
                supportsAutoStart: !terminalMode, showsAutoStartHint: previewNextSession == nil)
            if let previewNextSession {
                toggleRow("Show next session", isOn: previewNextSession)
            }
        }
    }

    @ViewBuilder
    private var activitySection: some View {
        if combinedMode && settingsScope == .codex {
            EmptyView()
        } else if settingsScope == .codex {
            codexActivitySection
        } else {
            pingActivitySection
        }
    }

    private var pingActivitySection: some View {
        TrackerActivitySettings(
            successRate: "Not tracked",
            lastResult: appState.pingStatus ?? "No pings yet",
            activeModel: nil,
            hasChat: !settings.pingConversationID.isEmpty,
            canStartFresh: !settings.pingConversationID.isEmpty,
            busy: appState.isPinging,
            error: nil,
            onOpen: { openPingerChat() },
            onStartFresh: {
                settings.pingConversationID = ""
                settings.pingParentMessageID = ""
                appState.pingStatus = "The next ping will use a new shared chat."
            }
        )
    }

    private var codexActivitySection: some View {
        TrackerSettingsSection("Activity") {
            HStack(alignment: .firstTextBaseline) {
                fieldLabel("Last result")
                Spacer()
                Text(appState.usageError ?? (appState.usage == nil ? "No usage data yet" : "Usage refreshed"))
                    .font(.system(size: 10))
                    .foregroundColor(appState.usageError == nil ? GPTTheme.textPrimary : .red)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var trackedUsageSection: some View {
        TrackerSettingsSection("Tracked usage") {
            if let previewUsage {
                toggleRow("Session (Five hours)", isOn: previewUsage.session)
                toggleRow("Weekly (Seven days)", isOn: previewUsage.weekly)
            } else if scopedUsageRows.isEmpty {
                Text("No usage counters are currently reported for this section. Refresh usage after signing in to check again.")
                    .font(.system(size: 10)).foregroundColor(GPTTheme.textSecondary)
            } else {
                ForEach(scopedUsageRows) { row in usageToggle(row) }
            }
        }
    }

    private var usageDisplaySection: some View {
        TrackerSettingsSection("Usage display") {
            if settingsScope != .chatGPT {
                if terminalMode {
                    toggleRow("Record weekly usage locally", isOn: terminalProvider?.recordWeekly ?? previewHistory ?? $terminalHistory)
                    TrackerSettingsCaption("Samples are saved on this Mac only, from the signed-in CLI. Clear the trend if you switch accounts.")
                }
                toggleRow("Show weekly trend", isOn: terminalProvider?.showTrend ?? previewAppearance?.showHistoryChart ?? $showHistoryChart)
                    .disabled(terminalMode && !(terminalProvider?.recordWeekly.wrappedValue ?? previewHistory?.wrappedValue ?? terminalHistory))
            }
            toggleRow("Automatically show newly discovered limits", isOn: previewAppearance?.autoShowNewLimits ?? $automaticallyShowNewUsageTracks, help: "Shows newly reported usage counters from the connected account.")
        }
    }

    private var usageAlertsSection: some View {
        TrackerSettingsSection("Usage alerts") {
            ForEach(scopedUsageRows) { row in
                TrackerUsageAlertSetting(row.title, enabled: alertBinding(for: row.id), thresholds: thresholdBinding(for: row.id),
                    supportsPercentage: row.supportsPercentageAlerts, accent: accent, clearGlass: clearGlass)
            }
            if scopedUsageRows.isEmpty { TrackerSettingsCaption("No reported counters. Refresh after signing in.") }
        }
    }

    private var codexPingAlertsSection: some View {
        TrackerSettingsSection("Ping alerts") {
            let bindings = terminalProvider?.pingAlerts
            TrackerPingAlertSettings(failures: bindings?[0] ?? $codexDraft.notifyOnFailure,
                available: bindings?[1] ?? $codexDraft.notifySessionAvailable,
                sent: bindings?[2] ?? $codexDraft.notifySessionStarted,
                scheduled: bindings?[3] ?? $codexDraft.notifyOnSuccess,
                accent: accent, clearGlass: clearGlass)
        }
    }

    private var serviceAlertsSection: some View {
        TrackerServiceAlertSettings(provider: terminalProvider?.name ?? "OpenAI",
            outage: terminalProvider?.serviceOutage ?? $notifyOnServiceOutage,
            degraded: terminalProvider?.serviceDegraded ?? $notifyOnServiceDegraded,
            accent: accent, clearGlass: clearGlass,
            status: previewRefresh == nil && terminalProvider == nil ? appState.notificationTestStatus : providerNotificationTestStatus,
            onTest: {
                if terminalProvider != nil {
                    Task { providerNotificationTestStatus = await TrackerNotifications.shared.sendTest(provider: .claude) }
                } else {
                    if previewRefresh != nil {
                        Task { providerNotificationTestStatus = await TrackerNotifications.shared.sendTest(provider: .codex) }
                    } else {
                        appState.sendTestNotification(provider: settingsScope == .chatGPT ? .chatGPT : .codex)
                    }
                }
            })
    }

    private var appSection: some View {
        TrackerSettingsSection("App") {
            if !combinedMode { toggleRow("Launch at login", isOn: $launchAtLogin) }
            toggleRow("Command-I opens menu", isOn: previewShortcut ?? $enableCommandIShortcut)
            if terminalMode {
                TrackerSettingsCaption("Manage wake support under System. It applies to enabled CLI schedules.")
            } else if combinedMode && settingsScope == .codex {
                TrackerWakeSettings(enabled: $codexDraft.enableScheduledWake, installed: codexSessionPinger.wakeHelperInstalled,
                    status: codexSessionPinger.wakeSupportStatus, result: codexSessionPinger.wakeTestResult?.message,
                    outcome: codexSessionPinger.wakeTestResult?.outcome.rawValue, accent: accent, clearGlass: clearGlass,
                    busy: codexSessionPinger.isInstallingWakeSupport || isTestingConnection || codexSessionPinger.isPinging,
                    setupTitle: onOpenSystemSettings == nil ? "Install wake support" : "Set up in System",
                    onSetup: { if let onOpenSystemSettings { onOpenSystemSettings() } else { codexSessionPinger.installWakeSupport() } },
                    onTest: { codexSessionPinger.testWakeSupport() })
            }
            toggleRow("Use clear Liquid Glass", isOn: previewAppearance?.clearGlass ?? $preferClearGlass, help: "Changes Settings glass transparency immediately.")
            if settingsScope != .chatGPT {
                Button("Clear weekly trend history") {
                    if let terminalProvider { terminalProvider.clearHistory() }
                    else { history.clear() }
                }.gptGhostButton().help("Clears local samples only.")
            }
        }
    }

    private var updatesSection: some View {
        TrackerSettingsSection("Updates") {
            toggleRow("Install updates automatically", isOn: $autoUpdate)
            Text("Current version: \(currentVersion)").font(.system(size: 11)).foregroundColor(GPTTheme.textPrimary)
            if let update = appState.availableUpdate {
                Text("Version \(update.version) is available.").font(.system(size: 11)).foregroundColor(accent)
            } else if let error = appState.updateCheckError {
                Text(error).font(.system(size: 10)).foregroundColor(.red)
            } else {
                Text("You're on the latest version.").font(.system(size: 10)).foregroundColor(GPTTheme.textSecondary)
            }
            Button(appState.isCheckingForUpdates ? "Checking…" : "Check for updates") {
                Task { await appState.checkForUpdates() }
            }
            .gptGhostButton().disabled(appState.isCheckingForUpdates)
        }
    }

    private var footer: some View {
        TrackerSettingsFooter(
            accent: accent,
            testTitle: terminalMode ? (previewRefreshing ? "Refreshing…" : "Refresh usage") : (isTestingConnection || appState.isRefreshingUsage ? "Testing…" : "Test connection"),
            testDisabled: previewRefresh != nil ? previewRefreshing : (terminalProvider?.refreshDisabled ?? (isTestingConnection || appState.isRefreshingUsage)),
            saveDisabled: !terminalMode && combinedMode && settingsScope == .codex && CodexSessionPinger.validationMessage(for: codexDraft.slots) != nil,
            matchesActionButtonSize: previewSave != nil,
            hasChanges: previewHasChanges,
            onClose: closeSettings,
            onTest: runConnectionTest,
            onCancel: { discardChanges = true; closeSettings() },
            onSave: {
                guard previewSave?() ?? true else { return }
                if previewHasChanges != nil { closeSettings() }
                else { save() }
            }
        ) {
            if let connectionTestResult {
                Text(connectionTestResult)
                    .font(.system(size: 10))
                    .foregroundColor(connectionTestResult.lowercased().contains("sent") ? accent : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func closeSettings() {
        if let terminalProvider { terminalProvider.close() }
        else { appState.closeSettingsWindow?() }
    }

    private func runConnectionTest() {
        if let previewRefresh { previewRefresh(); return }
        if let terminalProvider { terminalProvider.refresh(); return }
        if terminalMode {
            Task { await appState.refreshUsage() }
            return
        }
        isTestingConnection = true
        connectionTestResult = nil
        if combinedMode && settingsScope == .codex {
            Task {
                let result = await codexSessionPinger.testConnection(preferences: codexDraft)
                await MainActor.run {
                    connectionTestResult = result
                    isTestingConnection = false
                }
            }
        } else {
            Task {
                await appState.refreshUsage()
                await MainActor.run {
                    connectionTestResult = appState.usageError ?? "Connection succeeded and usage refreshed."
                    isTestingConnection = false
                }
            }
        }
    }

    private var usageSettingRows: [UsageSettingRow] {
        if terminalProvider != nil {
            return [
                UsageSettingRow(id: "claude-rolling-5h", title: "Session (Five hours)", detail: "Rolling 5-hour window", scope: .codex, supportsPercentageAlerts: true),
                UsageSettingRow(id: "claude-weekly", title: "Weekly (Seven days)", detail: "Rolling 7-day window", scope: .codex, supportsPercentageAlerts: true)
            ]
        }
        var rows: [UsageSettingRow] = []
        for track in appState.usage?.tracks ?? [] where !rows.contains(where: { $0.id == track.preferenceID }) {
            rows.append(UsageSettingRow(
                id: track.preferenceID,
                title: terminalMode ? primaryUsageTitle(for: track) : track.title,
                detail: track.windowSeconds.map(windowDescription)
                    ?? track.remainingText
                    ?? track.valueText
                    ?? "Account-reported usage counter",
                scope: track.scope,
                supportsPercentageAlerts: track.usedPercent != nil
            ))
        }
        return rows
    }

    private func primaryUsageTitle(for track: GPTUsageTrack) -> String {
        // Only the stable, primary Codex counters share the Claude wording.
        // Other limits can have the same duration and keep their own names.
        switch track.preferenceID {
        case "codex-rolling-5h": return "Session (Five hours)"
        case "codex-weekly": return "Weekly (Seven days)"
        default: return track.title
        }
    }

    private var scopedUsageRows: [UsageSettingRow] {
        let scoped = usageSettingRows.filter { row in
            switch settingsScope {
            case .codex:
                return row.scope == .codex || row.scope == .workspace
            case .chatGPT:
                return row.scope == .chatGPTModel || row.scope == .chatGPTFeature
            case nil:
                return true
            }
        }
        guard terminalMode, settingsScope == .codex else { return scoped }
        let primary = ["codex-rolling-5h", "codex-weekly"]
        return primary.compactMap { id in scoped.first { $0.id == id } }
            + scoped.filter { !primary.contains($0.id) }
    }

    private func usageToggle(_ row: UsageSettingRow) -> some View {
        TrackerSettingsToggleRow(row.title, isOn: visibilityBinding(for: row.id),
            accent: accent, clearGlass: clearGlass, helpText: row.detail)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>, help: String? = nil) -> some View {
        TrackerSettingsToggleRow(
            title,
            isOn: isOn,
            accent: accent,
            clearGlass: clearGlass,
            helpText: help
        )
    }

    private func fieldLabel(_ text: String) -> some View {
        TrackerSettingsFieldLabel(text)
    }


    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.system(size: 9)).foregroundColor(GPTTheme.textSecondary)
            Spacer()
            Text(value).font(.system(size: 9, design: .monospaced)).foregroundColor(GPTTheme.textPrimary).lineLimit(1)
        }
    }

    private func groupTitle(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 9, weight: .bold)).foregroundColor(GPTTheme.textSecondary)
    }

    private func visibilityBinding(for id: String) -> Binding<Bool> {
        Binding(get: { !hiddenTrackIDs.contains(id) }, set: { visible in
            if visible { hiddenTrackIDs.remove(id) } else { hiddenTrackIDs.insert(id) }
        })
    }

    private func alertBinding(for id: String) -> Binding<Bool> {
        Binding(get: { alertTrackIDs.contains(id) }, set: { enabled in
            if enabled {
                alertTrackIDs.insert(id)
                if trackThresholds[id, default: []].isEmpty {
                    trackThresholds[id] = Set(SettingsStore.defaultWeeklyThresholds)
                }
            } else {
                alertTrackIDs.remove(id)
                trackThresholds[id] = []
            }
        })
    }

    private func thresholdBinding(for id: String) -> Binding<Set<Int>> {
        Binding(
            get: { trackThresholds[id] ?? Set(SettingsStore.defaultWeeklyThresholds) },
            set: {
                trackThresholds[id] = $0
                if $0.isEmpty { alertTrackIDs.remove(id) }
            }
        )
    }

    private func windowDescription(_ seconds: Int) -> String {
        if seconds % 86_400 == 0 { return "Rolling \(seconds / 86_400)-day window" }
        if seconds % 3_600 == 0 { return "Rolling \(seconds / 3_600)-hour window" }
        return "Rolling \(seconds / 60)-minute window"
    }

    private var planName: String {
        let value = appState.usage?.planType ?? settings.accountPlanType
        return value.isEmpty ? "Unknown" : value.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "—"
    }

    private func pingModelOptions(for selectedSlug: String, workMode: Bool) -> [ChatGPTModelOption] {
        var models = settings.availablePingModels.filter { $0.isWorkMode == workMode }
        if models.isEmpty {
            models = [ChatGPTModelOption(
                slug: workMode ? ChatGPTModelCatalog.lowestUsageWorkModelSlug : ChatGPTModelCatalog.lowestUsageModelSlug,
                title: workMode ? ChatGPTModelCatalog.lowestUsageWorkModelTitle : ChatGPTModelCatalog.lowestUsageModelTitle,
                reasoningType: workMode ? "reasoning" : "none",
                thinkingEfforts: workMode ? [ChatGPTThinkingEffort(id: "min", title: "Light")] : [],
                isWorkMode: workMode
            )]
        }
        if !models.contains(where: { $0.slug == selectedSlug }) {
            models.append(ChatGPTModelOption(
                slug: selectedSlug,
                title: ChatGPTModelCatalog.fallbackTitle(for: selectedSlug),
                reasoningType: workMode || selectedSlug.contains("thinking") || selectedSlug.contains("t-mini") ? "reasoning" : "none",
                thinkingEfforts: [],
                isWorkMode: selectedSlug.hasSuffix("-wm")
            ))
        }
        return models
    }

    private func modelPickerTitle(_ option: ChatGPTModelOption) -> String {
        option.displayTitle
    }

    private func modelActions(workMode: Bool) -> some View {
        HStack {
            Button("Use lowest usage") {
                guard let model = ChatGPTModelCatalog.lowestUsageOption(in: settings.availablePingModels, workMode: workMode) else { return }
                let effort = ChatGPTModelCatalog.lowestEffort(for: model).id
                if workMode { codexDraft.model = model.slug; codexDraft.reasoningEffort = effort }
                else { pingModel = model.slug; pingReasoningEffort = effort }
            }
            .gptGhostButton()
            .disabled(ChatGPTModelCatalog.lowestUsageOption(in: settings.availablePingModels, workMode: workMode) == nil)
            .help("Prefers the smallest available model family and lowest effort. Actual usage varies.")
            Button("Refresh models") { Task { await appState.refreshUsage() } }
                .gptGhostButton().disabled(appState.isRefreshingUsage)
        }
    }

    private func effortOptions(for slug: String, workMode: Bool) -> [ChatGPTThinkingEffort] {
        pingModelOptions(for: slug, workMode: workMode).first(where: { $0.slug == slug })?.selectableEfforts
            ?? [ChatGPTThinkingEffort(id: "default", title: "Model default")]
    }

    private func normalizedEffort(_ effort: String, for slug: String, workMode: Bool) -> String {
        let options = effortOptions(for: slug, workMode: workMode)
        return options.contains(where: { $0.id == effort }) ? effort : (options.first?.id ?? "default")
    }

    private func loadCurrentValues() {
        codexDraft = codexSessionPinger.preferences
        showCategoryTabs = settings.showCategoryTabs
        showHistoryChart = settings.showHistoryChart
        automaticallyShowNewUsageTracks = settings.automaticallyShowNewUsageTracks
        hiddenTrackIDs = settings.hiddenUsageTrackIDs
        alertTrackIDs = settings.alertEnabledUsageTrackIDs
        trackThresholds = Dictionary(uniqueKeysWithValues: usageSettingRows.map {
            ($0.id, Set(settings.alertThresholds(for: $0.id)))
        })
        enableCommandIShortcut = settings.enableCommandIShortcut
        preferClearGlass = settings.preferClearGlass
        launchAtLogin = settings.launchAtLogin
        notifyOnServiceOutage = settings.notifyOnServiceOutage
        notifyOnServiceDegraded = settings.notifyOnServiceDegraded
        autoUpdate = settings.autoUpdateEnabled
        pingModel = settings.pingModel
        pingReasoningEffort = settings.pingReasoningEffort
        pingMessage = settings.pingMessage
    }

    private func save(showPopoverAfterClose: Bool = false, closeWindow: Bool = true) {
        if terminalMode && settingsScope == .codex {
            codexSessionPinger.showNextPossibleCountdown = codexDraft.showNextPossibleCountdown
            codexSessionPinger.showScheduledCountdown = codexDraft.showScheduledCountdown
            codexSessionPinger.countdownFocus = codexDraft.countdownFocus
            codexSessionPinger.notifyOnFailure = codexDraft.notifyOnFailure
            codexSessionPinger.notifyOnSuccess = codexDraft.notifyOnSuccess
            codexSessionPinger.notifySessionStarted = codexDraft.notifySessionStarted
            codexSessionPinger.notifySessionAvailable = codexDraft.notifySessionAvailable
        } else if terminalProvider == nil && combinedMode && settingsScope == .codex {
            guard CodexSessionPinger.validationMessage(for: codexDraft.slots) == nil else {
                selectedTab.wrappedValue = .general
                return
            }
            codexSessionPinger.applyPreferences(codexDraft)
        }
        settings.showCategoryTabs = showCategoryTabs
        settings.showHistoryChart = showHistoryChart
        settings.automaticallyShowNewUsageTracks = automaticallyShowNewUsageTracks
        for row in scopedUsageRows {
            settings.setUsageTrackVisible(row.id, isVisible: !hiddenTrackIDs.contains(row.id))
            settings.setAlertEnabled(alertTrackIDs.contains(row.id), for: row.id)
        }
        for row in scopedUsageRows {
            settings.setAlertThresholds(
                Array(trackThresholds[row.id] ?? Set(SettingsStore.defaultWeeklyThresholds)),
                for: row.id
            )
        }
        settings.enableCommandIShortcut = enableCommandIShortcut
        settings.preferClearGlass = preferClearGlass
        if !combinedMode {
            settings.launchAtLogin = launchAtLogin
        }
        settings.notifyOnServiceOutage = notifyOnServiceOutage
        settings.notifyOnServiceDegraded = notifyOnServiceDegraded
        settings.autoUpdateEnabled = autoUpdate
        if !terminalMode {
            settings.pingModel = pingModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ChatGPTModelCatalog.lowestUsageModelSlug
                : pingModel.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.pingReasoningEffort = normalizedEffort(pingReasoningEffort, for: settings.pingModel, workMode: false)
            settings.pingMessage = pingMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Say 1" : pingMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !combinedMode {
            LoginItemManager.setEnabled(launchAtLogin)
        }
        if closeWindow { closeSettings() }
        if showPopoverAfterClose {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { appState.requestTogglePopover?() }
        }
    }

    private func handleLoginCapture(_ capture: ChatGPTLoginCapture) {
        settings.sessionKey = capture.sessionKey
        settings.organizationID = capture.organizationID ?? ""
        settings.cookieHeader = capture.cookieHeader
        settings.accountPlanType = capture.planType ?? ChatGPTWebSession.planType(from: capture.sessionKey) ?? ""
        appState.clearAccountData()
        Task { await appState.refreshUsage() }
    }

    private func clearLogin() {
        guard !settings.fixtureOnly, !isClearingLogin else { return }
        isClearingLogin = true
        Task {
            await ChatGPTWebsiteData.clear()
            settings.clearChatGPTLogin()
            appState.clearAccountData()
            isClearingLogin = false
        }
    }

    private func openPingerChat() {
        guard !settings.pingConversationID.isEmpty,
              let url = URL(string: "https://chatgpt.com/c/\(settings.pingConversationID)") else { return }
        NSWorkspace.shared.open(url)
    }
}
