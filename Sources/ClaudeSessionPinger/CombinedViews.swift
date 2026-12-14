import AppKit
import GPTTrackerFeature
import SwiftUI
import TrackerDesignSystem

enum CombinedServiceTab: String, CaseIterable, Identifiable {
    case claude = "Claude"
    case codex = "Codex"
    case chatGPT = "ChatGPT"

    var id: String { rawValue }
}

private enum CombinedSettingsSection: String, CaseIterable, Identifiable {
    case system = "System"
    case claude = "Claude"
    case codex = "Codex"
    case chatGPT = "ChatGPT"

    var id: String { rawValue }
}

enum ClaudeMenuBarMeterSource: String, CaseIterable, Identifiable {
    case session
    case weekly

    var id: String { rawValue }
    var title: String {
        switch self {
        case .session: return "Claude session (5 hour)"
        case .weekly: return "Claude weekly (7 day)"
        }
    }
}

@MainActor
final class CombinedSelectionStore: ObservableObject {
    private static let selectedTabKey = "combinedSelectedServiceTab"
    private static let claudeVisibleKey = "combinedClaudeVisible"
    private static let codexVisibleKey = "combinedCodexVisible"
    private static let chatGPTVisibleKey = "combinedChatGPTVisible"
    private static let menuBarIconVisibleKey = "combinedMenuBarIconVisible"
    private static let claudePercentVisibleKey = "combinedClaudePercentVisible"
    private static let gptPercentVisibleKey = "combinedGPTPercentVisible"
    private static let claudeMeterSourceKey = "combinedClaudeMeterSource"
    private static let gptMeterSourceKey = "combinedGPTMeterSource"

    @Published var selectedTab: CombinedServiceTab {
        didSet {
            ensureSelectedTabIsVisible()
            UserDefaults.standard.set(selectedTab.rawValue, forKey: Self.selectedTabKey)
        }
    }
    @Published var claudeVisible: Bool { didSet { saveVisibility() } }
    @Published var codexVisible: Bool { didSet { saveVisibility() } }
    @Published var chatGPTVisible: Bool { didSet { saveVisibility() } }
    @Published var menuBarIconVisible: Bool { didSet { saveMenuBarPresentation() } }
    @Published var claudePercentVisible: Bool { didSet { saveMenuBarPresentation() } }
    @Published var gptPercentVisible: Bool { didSet { saveMenuBarPresentation() } }
    @Published var claudeMeterSource: ClaudeMenuBarMeterSource {
        didSet { UserDefaults.standard.set(claudeMeterSource.rawValue, forKey: Self.claudeMeterSourceKey) }
    }
    @Published var gptMeterSourceID: String {
        didSet { UserDefaults.standard.set(gptMeterSourceID, forKey: Self.gptMeterSourceKey) }
    }

    let terminalMetadataOnly: Bool

    init(terminalMetadataOnly: Bool = false) {
        self.terminalMetadataOnly = terminalMetadataOnly
        let defaults = UserDefaults.standard
        selectedTab = CombinedServiceTab(
            rawValue: defaults.string(forKey: Self.selectedTabKey) ?? ""
        ) ?? .claude
        claudeVisible = defaults.object(forKey: Self.claudeVisibleKey) as? Bool ?? true
        codexVisible = defaults.object(forKey: Self.codexVisibleKey) as? Bool ?? true
        chatGPTVisible = defaults.object(forKey: Self.chatGPTVisibleKey) as? Bool ?? true
        menuBarIconVisible = defaults.object(forKey: Self.menuBarIconVisibleKey) as? Bool ?? true
        claudePercentVisible = defaults.object(forKey: Self.claudePercentVisibleKey) as? Bool ?? true
        gptPercentVisible = defaults.object(forKey: Self.gptPercentVisibleKey) as? Bool ?? true
        claudeMeterSource = ClaudeMenuBarMeterSource(
            rawValue: defaults.string(forKey: Self.claudeMeterSourceKey) ?? ""
        ) ?? .session
        gptMeterSourceID = defaults.string(forKey: Self.gptMeterSourceKey) ?? "codex-weekly"
        ensureSelectedTabIsVisible()
        ensureMenuBarItemIsReachable()
    }

    var visibleTabs: [CombinedServiceTab] {
        CombinedServiceTab.allCases.filter(isVisible)
    }

    func isVisible(_ tab: CombinedServiceTab) -> Bool {
        switch tab {
        case .claude: return claudeVisible
        case .codex: return codexVisible
        case .chatGPT: return !terminalMetadataOnly && chatGPTVisible
        }
    }

    private func saveVisibility() {
        // A tracker with no visible dashboard cannot be opened or configured.
        if !claudeVisible && !codexVisible && !chatGPTVisible { claudeVisible = true }
        let defaults = UserDefaults.standard
        defaults.set(claudeVisible, forKey: Self.claudeVisibleKey)
        defaults.set(codexVisible, forKey: Self.codexVisibleKey)
        defaults.set(chatGPTVisible, forKey: Self.chatGPTVisibleKey)
        ensureSelectedTabIsVisible()
    }

    private func saveMenuBarPresentation() {
        ensureMenuBarItemIsReachable()
        let defaults = UserDefaults.standard
        defaults.set(menuBarIconVisible, forKey: Self.menuBarIconVisibleKey)
        defaults.set(claudePercentVisible, forKey: Self.claudePercentVisibleKey)
        defaults.set(gptPercentVisible, forKey: Self.gptPercentVisibleKey)
    }

    private func ensureMenuBarItemIsReachable() {
        if !menuBarIconVisible && !claudePercentVisible && !gptPercentVisible {
            menuBarIconVisible = true
        }
    }

    func claudePercent(from usage: ClaudeUsage?) -> Int? {
        switch claudeMeterSource {
        case .session: return usage?.sessionPercent
        case .weekly: return usage?.weeklyPercent
        }
    }

    func gptSourceIsVisible() -> Bool {
        if gptMeterSourceID.hasPrefix("model-")
            || gptMeterSourceID.hasPrefix("feature-")
            || gptMeterSourceID.hasPrefix("chatgpt-") {
            return chatGPTVisible
        }
        return codexVisible
    }

    private func ensureSelectedTabIsVisible() {
        if !isVisible(selectedTab), let firstVisible = visibleTabs.first {
            selectedTab = firstVisible
        }
    }
}

struct CombinedMenuBarContentView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var selection: CombinedSelectionStore
    @ObservedObject var gptFeature: GPTFeatureState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            serviceTabs
            ScrollView {
                selectedContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .frame(height: 410)
            actionsSection
        }
        .claudeGlassContainer(spacing: 12)
        .environment(\.claudeClearGlass, settings.preferClearGlass)
        .padding(16)
        .frame(width: 360)
        .background(WindowGlassBackground(clearGlass: settings.preferClearGlass).ignoresSafeArea())
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(nsImage: StatusBarController.dualUsageImage(
                claudePercent: selection.claudePercent(from: appState.usage),
                gptPercent: gptFeature.menuBarPercent(for: selection.gptMeterSourceID)
            ))
            .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("Session Tracker")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ClaudeTheme.textPrimary)
                Text(headerSubtitle)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(ClaudeTheme.textSecondary)
            }
            Spacer()
        }
    }

    private var headerSubtitle: String {
        switch selection.selectedTab {
        case .claude: return claudeAccountLabel
        case .codex: return gptFeature.displayedPlan ?? "Codex usage"
        case .chatGPT: return gptFeature.displayedPlan ?? "ChatGPT usage"
        }
    }

    private var claudeAccountLabel: String {
        guard let rawPlan = appState.usage?.planType?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPlan.isEmpty else { return "Claude account" }
        let plan = rawPlan
            .replacingOccurrences(of: "claude_", with: "", options: [.caseInsensitive])
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
        return "\(plan) account"
    }

    private var serviceTabs: some View {
        Picker("Service", selection: $selection.selectedTab) {
            ForEach(selection.visibleTabs) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch selection.selectedTab {
        case .claude:
            MenuBarContentView(embedded: true)
        case .codex:
            GPTCombinedMenuContent(feature: gptFeature, tab: .codex)
        case .chatGPT:
            GPTCombinedMenuContent(feature: gptFeature, tab: .chatGPT)
        }
    }

    private var actionsSection: some View {
        HStack {
            Button("Settings") {
                appState.requestShowSettings?()
                appState.requestClosePopover?()
            }
            .claudeGhostButton()
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .claudeGhostButton()
        }
    }
}

struct CombinedSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var selection: CombinedSelectionStore
    @EnvironmentObject private var terminalPings: CombinedTerminalPingController
    @ObservedObject var gptFeature: GPTFeatureState
    @State private var showingMenuBarSettings = false
    @State private var selectedSection: CombinedSettingsSection = .claude
    @State private var selectedSettingsTab: TrackerSettingsTab = .general
    @State private var initializedSelection = false
    @State private var launchAtLogin = false

    @ViewBuilder var body: some View {
        if selection.terminalMetadataOnly {
            ScrollView { terminalSettings }
        } else {
            ordinarySettings
        }
    }

    @AppStorage("terminalClaudeModel") private var terminalClaudeModel = ""
    @AppStorage("terminalCodexModel") private var terminalCodexModel = ""

    private var terminalSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Terminal connections").font(.title2.bold())
            Text("Sign in with the provider’s own CLI. Session Tracker never asks for a web cookie or API key.")
                .foregroundStyle(.secondary)
            terminalCard(
                name: "Claude Code", signIn: "claude auth login",
                install: URL(string: "https://code.claude.com/docs/en/setup")!,
                connected: appState.usage != nil, models: appState.observedModels.count,
                refreshing: appState.isRefreshingUsage, error: appState.usageError,
                refresh: { await appState.refreshUsage() }
            )
            terminalModelPicker(
                "Claude ping model", choices: appState.observedModels.filter {
                    !$0.slug.localizedCaseInsensitiveContains("fable")
                }.map { ($0.slug, $0.title) },
                selected: $terminalClaudeModel
            )
            terminalCard(
                name: "Codex", signIn: "codex login",
                install: URL(string: "https://developers.openai.com/codex/cli")!,
                connected: gptFeature.terminalMetadataConnected, models: gptFeature.terminalModelCount,
                refreshing: gptFeature.terminalMetadataRefreshing, error: gptFeature.terminalMetadataError,
                refresh: { await gptFeature.refresh() }
            )
            terminalModelPicker(
                "Codex ping model", choices: gptFeature.terminalModelChoices,
                selected: $terminalCodexModel
            )
            Text("Auto selection is unavailable until model usage can be verified. Select a model for each schedule.")
                .foregroundStyle(.secondary)
            if terminalPings.available {
                CodexTerminalProfileConnectView {
                    terminalPings.disable(.codex)
                }
                TerminalPingScheduleCard(provider: .claude, selectedModel: claudePingSelection)
                TerminalPingScheduleCard(provider: .codex, selectedModel:
                    gptFeature.terminalModelChoices.first { $0.id == terminalCodexModel }?.id)
            } else {
                Text("Scheduled pings are off in this build’s current mode.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private var claudePingSelection: String? {
        guard !terminalClaudeModel.isEmpty,
              let match = appState.observedModels.first(where: { $0.slug == terminalClaudeModel }) else { return nil }
        let resolved = match.resolvedModel ?? match.slug
        return ["claude-haiku-", "claude-sonnet-", "claude-opus-"].contains(where: resolved.hasPrefix) ? resolved : nil
    }

    private func terminalModelPicker(_ label: String, choices: [(id: String, title: String)],
                                     selected: Binding<String>) -> some View {
        Picker(label, selection: selected) {
            Text("Auto (when verified)").tag("")
            if !selected.wrappedValue.isEmpty && !choices.contains(where: { $0.id == selected.wrappedValue }) {
                Text("Saved model unavailable").tag(selected.wrappedValue)
            }
            ForEach(choices, id: \.id) { option in
                Text(option.title).tag(option.id)
            }
        }
        .disabled(choices.isEmpty)
    }

    private func terminalCard(name: String, signIn: String, install: URL, connected: Bool,
                              models: Int, refreshing: Bool, error: String?,
                              refresh: @escaping () async -> Void) -> some View {
        GroupBox(name) {
            VStack(alignment: .leading, spacing: 8) {
                Text(connected ? "Connected · \(models) detected models" : (error ?? "Not connected"))
                HStack(spacing: 14) {
                    Link("Install CLI", destination: install)
                    Text(signIn).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button(refreshing ? "Refreshing…" : "Refresh") { Task { await refresh() } }
                        .disabled(refreshing)
                }
            }
            .padding(8)
        }
    }

    private var ordinarySettings: some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                systemSettings
                    .settingsLayer(isActive: selectedSection == .system)

                SettingsView(
                    topLeadingInset: 0,
                    saveOnDisappear: true,
                    frameWidth: 500,
                    frameHeight: 640,
                    showsUpdateControls: false,
                    serviceVisibility: $selection.claudeVisible,
                    serviceDisplayName: "Claude",
                    isActive: selectedSection == .claude,
                    onOpenSystemSettings: { selectedSection = .system },
                    selectedTab: $selectedSettingsTab
                )
                .settingsLayer(isActive: selectedSection == .claude)

                GPTCombinedSettingsContent(
                    feature: gptFeature,
                    tab: .codex,
                    topLeadingInset: 0,
                    serviceVisibility: $selection.codexVisible,
                    isActive: selectedSection == .codex,
                    onOpenSystemSettings: { selectedSection = .system },
                    selectedTab: $selectedSettingsTab
                )
                .settingsLayer(isActive: selectedSection == .codex)

                GPTCombinedSettingsContent(
                    feature: gptFeature,
                    tab: .chatGPT,
                    topLeadingInset: 0,
                    serviceVisibility: $selection.chatGPTVisible,
                    isActive: selectedSection == .chatGPT,
                    selectedTab: $selectedSettingsTab
                )
                .settingsLayer(isActive: selectedSection == .chatGPT)
            }
            .padding(.top, 52)

            HStack(spacing: 8) {
                Picker("Settings service", selection: $selectedSection) {
                    ForEach(CombinedSettingsSection.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Button {
                    showingMenuBarSettings = true
                } label: {
                    Label("Menu Bar", systemImage: "menubar.rectangle")
                }
                .claudeGhostButton()
            }
            .frame(width: 484, height: 34)
            .padding(8)
        }
        .frame(width: 500, height: 700)
        .background(WindowGlassBackground(clearGlass: true).ignoresSafeArea())
        .onAppear {
            if !initializedSelection {
                selectedSection = settingsSection(for: selection.selectedTab)
                initializedSelection = true
            }
            gptFeature.configureWindowActions(
                close: { appState.closeSettingsWindow?() },
                togglePopover: { appState.requestTogglePopover?() }
            )
            refreshWakeSetupState()
            launchAtLogin = settings.fixtureOnly ? settings.launchAtLogin : LoginItemManager.isEnabled
        }
        .onChange(of: selectedSection) { section in
            if let service = serviceTab(for: section) { selection.selectedTab = service }
            refreshWakeSetupState()
        }
        .onChange(of: appState.isInstallingWakeSupport) { installing in
            if !installing { refreshWakeSetupState() }
        }
        .sheet(isPresented: $showingMenuBarSettings) {
            menuBarSettingsSheet
        }
    }

    private var systemSettings: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.2")
                Text("System setup")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }
            .foregroundColor(ClaudeTheme.textPrimary)
            .padding(.horizontal, 20)
            .frame(height: 58)

            Divider()

            ScrollView {
                TrackerSettingsCard(clearGlass: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionHeader(text: "Wake support")
                        Label(
                            appState.wakeHelperInstalled ? "Ready for Claude and Codex" : "Setup required",
                            systemImage: appState.wakeHelperInstalled ? "checkmark.circle.fill" : "exclamationmark.circle"
                        )
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(appState.wakeHelperInstalled ? ClaudeTheme.accent : .orange)

                        if !appState.wakeHelperInstalled {
                            Button(appState.isInstallingWakeSupport ? "Installing…" : "Install wake support") {
                                appState.installWakeSupport()
                            }
                            .claudePrimaryButton()
                            .disabled(appState.isInstallingWakeSupport)
                            .help("Installs one restricted helper used by both Claude and Codex schedules. Each provider is enabled separately in its App settings.")
                        }

                        if appState.isInstallingWakeSupport {
                            Text(appState.wakeSupportStatus)
                                .font(.system(size: 10))
                                .foregroundColor(ClaudeTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Divider()
                        HStack {
                            Text("Launch at login")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Toggle("", isOn: $launchAtLogin)
                                .labelsHidden()
                                .toggleStyle(TrackerGlassToggleStyle(accent: ClaudeTheme.accent, clearGlass: true))
                                .disabled(settings.fixtureOnly)
                        }
                        .help("Starts Session Tracker automatically after you sign in to this Mac.")

                        Divider()
                        SectionHeader(text: "Updates")
                        Text("Current version: \(currentVersion)")
                            .font(.system(size: 11))
                            .foregroundColor(ClaudeTheme.textSecondary)

                        HStack {
                            Text("Install updates automatically")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { settings.autoUpdateEnabled },
                                set: { settings.autoUpdateEnabled = $0 }
                            ))
                            .labelsHidden()
                            .toggleStyle(TrackerGlassToggleStyle(accent: ClaudeTheme.accent, clearGlass: true))
                        }
                        .help("When enabled, a daily check installs a new version automatically. Turn this off to review and install updates yourself.")

                        Text("Checks once a day while Session Tracker is running.")
                            .font(.system(size: 10))
                            .foregroundColor(ClaudeTheme.textSecondary)

                        if let update = appState.availableUpdate {
                            Text("Version \(update.version) is available.")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(ClaudeTheme.accent)
                            if let error = appState.installUpdateError {
                                Text(error)
                                    .font(.system(size: 10))
                                    .foregroundColor(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button(appState.isInstallingUpdate ? "Installing…" : "Update & Restart") {
                                appState.installUpdate()
                            }
                            .claudePrimaryButton()
                            .disabled(appState.isInstallingUpdate)
                        } else if let error = appState.updateCheckError {
                            Text(error)
                                .font(.system(size: 10))
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if appState.hasCheckedForUpdates {
                            Text("You're up to date.")
                                .font(.system(size: 10))
                                .foregroundColor(ClaudeTheme.textSecondary)
                        }

                        Button(appState.isCheckingForUpdates ? "Checking…" : "Check for Updates") {
                            Task { await appState.checkForUpdates() }
                        }
                        .claudeGhostButton()
                        .disabled(appState.isCheckingForUpdates || appState.isInstallingUpdate)
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.hidden)

            Divider()
            TrackerSettingsFooter(
                accent: ClaudeTheme.accent,
                testTitle: "Refresh status",
                onTest: refreshWakeSetupState,
                onCancel: { appState.closeSettingsWindow?() },
                onSave: {
                    settings.launchAtLogin = launchAtLogin
                    gptFeature.setLaunchAtLoginPreference(launchAtLogin)
                    if !settings.fixtureOnly {
                        LoginItemManager.setEnabled(launchAtLogin)
                    }
                    appState.closeSettingsWindow?()
                }
            ) { EmptyView() }
        }
        .frame(width: 500, height: 640)
        .background(WindowGlassBackground(clearGlass: true).ignoresSafeArea())
    }

    private func refreshWakeSetupState() {
        appState.refreshWakeTestResult()
        gptFeature.refreshWakeSupportState()
    }

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }

    private func settingsSection(for service: CombinedServiceTab) -> CombinedSettingsSection {
        switch service {
        case .claude: return .claude
        case .codex: return .codex
        case .chatGPT: return .chatGPT
        }
    }

    private func serviceTab(for section: CombinedSettingsSection) -> CombinedServiceTab? {
        switch section {
        case .system: return nil
        case .claude: return .claude
        case .codex: return .codex
        case .chatGPT: return .chatGPT
        }
    }

    private var menuBarSettingsSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Menu Bar")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("Done") { showingMenuBarSettings = false }
                    .keyboardShortcut(.defaultAction)
            }

            VStack(alignment: .leading, spacing: 12) {
                Toggle("Show combined star-and-ring icon", isOn: $selection.menuBarIconVisible)

                Divider()

                Toggle("Show Claude percentage", isOn: $selection.claudePercentVisible)
                Picker("Claude percentage source", selection: $selection.claudeMeterSource) {
                    ForEach(ClaudeMenuBarMeterSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .disabled(!selection.claudePercentVisible && !selection.menuBarIconVisible)

                Divider()

                Toggle("Show GPT percentage", isOn: $selection.gptPercentVisible)
                if gptMenuBarMeterOptions.isEmpty {
                    Text("No visible GPT percentage counters are currently reported.")
                        .font(.system(size: 11))
                        .foregroundColor(ClaudeTheme.textSecondary)
                } else {
                    Picker("GPT percentage source", selection: $selection.gptMeterSourceID) {
                        ForEach(gptMenuBarMeterOptions) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .disabled(!selection.gptPercentVisible && !selection.menuBarIconVisible)
                }
            }
            .padding(16)
            .glassPanel()
            .help("Uses only real account-reported counters. Unavailable counters stay hidden, and at least one menu-bar element remains enabled.")
        }
        .padding(20)
        .frame(width: 440)
        .background(WindowGlassBackground(clearGlass: true).ignoresSafeArea())
        .onAppear { selectFirstAvailableGPTMeterIfNeeded() }
        .onChange(of: gptMenuBarMeterOptions) { _ in selectFirstAvailableGPTMeterIfNeeded() }
    }

    private var gptMenuBarMeterOptions: [GPTMenuBarMeterOption] {
        gptFeature.menuBarMeterOptions
    }

    private func selectFirstAvailableGPTMeterIfNeeded() {
        guard !gptMenuBarMeterOptions.contains(where: { $0.id == selection.gptMeterSourceID }),
              let first = gptMenuBarMeterOptions.first else { return }
        selection.gptMeterSourceID = first.id
    }
}

private extension View {
    func settingsLayer(isActive: Bool) -> some View {
        opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}
