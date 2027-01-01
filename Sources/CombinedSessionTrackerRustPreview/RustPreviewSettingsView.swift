import AppKit
import GPTTrackerFeature
import ServiceManagement
import SwiftUI
import TrackerDesignSystem

/// The preview keeps the shared Settings shell but manages Claude and Codex
/// profiles separately, with shared or per-account display preferences.
@MainActor
struct RustPreviewSettingsView: View {
    @ObservedObject var model: RustPreviewAppModel
    @StateObject private var pingerDraft = RustPreviewPingerDraft()
    @State private var selectedTab: TrackerSettingsTab = .general
    @State private var selectedSection: Section = .claude
    @State private var menuBarSettingsOpen = false
    @StateObject private var accountNameEdits: TrackerAccountNameEdits
    @State private var pingSaveError: String?
    @State private var appearanceDrafts: [MultiAccountProvider: GPTTerminalAppearanceDraft] = [:]

    @StateObject private var preferences = RustPreviewSettingsPreferencesDraft()
    @StateObject private var displayDraft: RustPreviewAccountDisplaySettingsModel
    @State private var loginItemDraft: Bool?
    @State private var wakeDraft: Bool?

    private var menuIcon: Binding<Bool> { previewPreference("menuIcon", default: true) }
    private var menuClaude: Binding<Bool> { previewPreference("menuClaude", default: true) }
    private var menuCodex: Binding<Bool> { previewPreference("menuCodex", default: true) }

    @State private var loginItemStatus: SMAppService.Status = .notRegistered
    @State private var loginItemError: String?

    init(model: RustPreviewAppModel, accountNameEdits: TrackerAccountNameEdits? = nil) {
        self.model = model
        _displayDraft = StateObject(wrappedValue: model.accountDisplaySettings.makeDraft())
        _accountNameEdits = StateObject(wrappedValue: accountNameEdits ?? TrackerAccountNameEdits())
    }

    private enum Section: String, CaseIterable, Identifiable {
        case system = "System", claude = "Claude", codex = "Codex"
        var id: Self { self }
        var icon: String {
            switch self {
            case .system: "gearshape"
            case .claude: "sparkle"
            case .codex: "chevron.left.forwardslash.chevron.right"
            }
        }
        var accent: Color {
            switch self {
            case .system: Color(red: 0.39, green: 0.70, blue: 0.98)
            case .claude: Color(red: 0.97, green: 0.60, blue: 0.44)
            case .codex: Color(red: 0.32, green: 0.84, blue: 0.64)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsNavigation

            switch selectedSection {
            case .system:
                systemContent
            case .claude:
                providerSettings(.claude)
            case .codex:
                providerSettings(.codex)
            }
        }
        .frame(width: 500, height: 700)
        .accessibilityHidden(menuBarSettingsOpen)
        .overlay(alignment: .top) {
            if menuBarSettingsOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.28)
                        .contentShape(Rectangle())
                        .onTapGesture { menuBarSettingsOpen = false }
                        .accessibilityHidden(true)
                    menuBarContent
                        .padding(.horizontal, 16)
                        .padding(.top, 66)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        }
        .onExitCommand {
            if menuBarSettingsOpen { menuBarSettingsOpen = false }
        }
        .background(TrackerWindowGlassBackground(clearGlass: settingsGlass).ignoresSafeArea())
        .defaultAppStorage(RustPreviewIdentity.isProduction ? RustPreviewIdentity.appPreferences : Self.fixtureDefaults)
        .onAppear { pingerDraft.loadOnce(from: model.pingScheduler.plan, defaults: RustPreviewIdentity.appPreferences) }
        .alert("Settings couldn’t be saved", isPresented: Binding(
            get: { pingSaveError != nil }, set: { if !$0 { pingSaveError = nil } }
        )) {
            Button("OK", role: .cancel) { pingSaveError = nil }
        } message: {
            Text(pingSaveError ?? "")
        }
        .onChange(of: model.multiAccountStore.profiles.map(\.id)) { ids in
            accountNameEdits.keepOnly(ids)
        }
        .onDisappear {
            pingerDraft.reset()
            preferences.reset()
            appearanceDrafts.removeAll()
            accountNameEdits.reset()
            model.cancelCodexLogin()
            model.cancelClaudeLogin()
        }
    }

    private var settingsNavigation: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(Section.allCases) { section in
                    let selected = selectedSection == section
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { selectedSection = section }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: section.icon)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(selected ? section.accent : Color.secondary)
                            Text(section.rawValue)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background {
                            if selected {
                                Capsule().fill(section.accent.opacity(0.17))
                                    .overlay(Capsule().strokeBorder(section.accent.opacity(0.34), lineWidth: 0.75))
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("rust-preview-settings-service-\(section.rawValue.lowercased())")
                }
            }
            .padding(4)
            .trackerGlassPanel(cornerRadius: 20, clearGlass: settingsGlass)

            Button {
                menuBarSettingsOpen.toggle()
            } label: {
                Label("Menu Bar", systemImage: "menubar.rectangle")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 13)
                    .frame(height: 38)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .trackerGlassPanel(cornerRadius: 20, clearGlass: settingsGlass)
            .accessibilityIdentifier("rust-preview-settings-menu-bar")
        }
        .trackerGlassContainer(spacing: 8)
        .padding(.horizontal, 17)
        .frame(width: 500, height: 56)
    }

    private func providerSettings(_ provider: MultiAccountProvider) -> some View {
        let isClaude = provider == .claude
        let adapter: GPTTerminalSettingsProvider? = isClaude ? GPTTerminalSettingsProvider(
            name: "Claude", accent: Color(red: 0.73, green: 0.36, blue: 0.25),
            sessionVisible: sharedDisplay(provider, \.showSession),
            weeklyVisible: sharedDisplay(provider, \.showWeekly),
            nextVisible: sharedDisplay(provider, \.showNextSession),
            alerts: previewPreference(TrackerTerminalPreferences.claudeAlerts),
            recordWeekly: previewPreference(TrackerTerminalPreferences.claudeHistory),
            showTrend: previewPreference("claudeShowWeeklyTrend", default: true),
            pingAlerts: ["claudePingFailure", "claudeSessionAvailable", "claudePingStarted", "claudePingSucceeded"]
                .map { previewPreference($0, default: true) },
            serviceOutage: previewPreference("claudeOutageAlerts", default: true),
            serviceDegraded: previewPreference("claudeDegradedAlerts", default: true),
            clearHistory: { model.claudeWeeklyHistory.clear() },
            refreshDisabled: model.isRefreshingUsage || !model.multiAccountStore.profiles(for: provider).contains { $0.authState == .signedIn },
            refresh: { Task { await model.refreshProfileUsage() } },
            close: { RustPreviewSettingsWindow.shared.close() }
        ) : nil
        return GPTCombinedSettingsContent(
            feature: isClaude ? model.claudeSettingsFeature : model.settingsFeature,
            tab: .codex,
            topLeadingInset: 0,
            onOpenSystemSettings: { selectedSection = .system },
            selectedTab: $selectedTab,
            terminalGeneral: AnyView(
                VStack(alignment: .leading, spacing: 14) {
                    providerAccountSettings(provider)
                }
            ),
            previewGeneralHeader: (model.allowsLiveSignIn || model.allowsClaudeSignIn) ?
                AnyView(RustPreviewPingScheduleSettings(model: model, scheduler: model.pingScheduler,
                    draft: pingerDraft, provider: provider, clearGlass: settingsGlass)) : nil,
            previewAlerts: AnyView(RustPreviewAlertSettings(model: model, provider: provider,
                accent: isClaude ? Section.claude.accent : Section.codex.accent, clearGlass: settingsGlass, preferences: preferences)),
            terminalProvider: adapter,
            previewSessionDisplay: AnyView(VStack(alignment: .leading, spacing: 8) {
                TrackerSettingsToggleRow("Next Possible", isOn: sharedDisplay(provider, \.showNextPossible),
                    accent: selectedSection.accent, clearGlass: settingsGlass,
                    helpText: "Show when the account can start a fresh session based on its usage limits.")
                TrackerSettingsToggleRow("Next Scheduled", isOn: sharedDisplay(provider, \.showNextScheduled),
                    accent: selectedSection.accent, clearGlass: settingsGlass,
                    helpText: "Show the account’s next saved ping time, including Stacked Pings.")
            }),
            previewUsage: (sharedDisplay(provider, \.showSession), sharedDisplay(provider, \.showWeekly)),
            previewShortcut: previewPreference("commandIShortcutEnabled", default: true),
            previewRefresh: { Task { await model.refreshProfileUsage() } },
            previewRefreshing: model.isRefreshingUsage,
            previewSave: saveSettings,
            previewHasChanges: hasChanges,
            previewAppearance: appearanceBinding(provider),
            previewHistory: previewPreference(TrackerTerminalPreferences.codexHistory)
        )
        .id(provider)
    }

    private var hasChanges: Bool {
        pingerNeedsSave || !appearanceDrafts.isEmpty || accountNameEdits.hasChanges ||
            preferences.hasChanges || displayDraft.hasChanges || loginItemDraft != nil || wakeDraft != nil
    }

    private func accountName(_ profile: MultiAccountProfile) -> Binding<String> {
        Binding { accountNameEdits.text(for: profile) }
        set: { accountNameEdits.stage($0, for: profile) }
    }

    private var pingerNeedsSave: Bool {
        guard model.allowsLiveSignIn || model.allowsClaudeSignIn else { return false }
        return pingerDraft.needsSave(profiles: model.multiAccountStore.profiles, plan: model.pingScheduler.plan)
    }

    private func appearanceFeature(_ provider: MultiAccountProvider) -> GPTFeatureState {
        provider == .claude ? model.claudeSettingsFeature : model.settingsFeature
    }

    private func appearanceBinding(_ provider: MultiAccountProvider) -> Binding<GPTTerminalAppearanceDraft> {
        Binding {
            appearanceDrafts[provider] ?? appearanceFeature(provider).terminalAppearance
        } set: { value in
            appearanceDrafts[provider] = value == appearanceFeature(provider).terminalAppearance ? nil : value
        }
    }

    private func saveSettings() -> Bool {
        do {
            let removed = accountNameEdits.removedIDs
            var editedStore: MultiAccountStore?
            if accountNameEdits.hasChanges {
                let file = model.multiAccountStoreFile
                try file.validateExistingRegistryBeforeReplacement()
                editedStore = try accountNameEdits.applying(to: file.load())
            }
            if wakeDraft != nil && (!model.wakeSupport.installed || model.wakeSupport.testTarget != nil) {
                pingSaveError = "Finish the wake test or install Wake Support before saving."
                return false
            }
            guard !pingerNeedsSave || savePingSettings(profiles: editedStore?.profiles) else { return false }
            if let loginItemDraft { try TrackerLoginItem.setEnabled(loginItemDraft) }
            if let editedStore {
                try model.multiAccountStoreFile.save(editedStore)
                model.multiAccountStore = editedStore
                for id in removed { displayDraft.removeProfile(id) }
                accountNameEdits.reset()
            }
        } catch {
            pingSaveError = (error as? TrackerAccountNameDraft.SaveError)?.errorDescription
                ?? "Couldn’t apply one of the changes on this Mac. Review the settings and try again."
            return false
        }
        guard model.accountDisplaySettings.saveDraft(displayDraft) else {
            pingSaveError = "Account display settings could not be saved."
            return false
        }
        preferences.commit(to: RustPreviewIdentity.appPreferences)
        if let wakeDraft { model.wakeSupport.setEnabled(wakeDraft) }
        model.objectWillChange.send()
        for (provider, appearance) in appearanceDrafts {
            appearanceFeature(provider).terminalAppearance = appearance
        }
        appearanceDrafts.removeAll()
        return true
    }

    private func savePingSettings(profiles: [MultiAccountProfile]?) -> Bool {
        guard model.allowsLiveSignIn || model.allowsClaudeSignIn else { return true }
        guard pingerDraft.stackingValid else {
            pingSaveError = "Enter 1 to 1,439 minutes between stacked accounts."
            return false
        }
        if pingerDraft.scheduleOn && model.pingScheduler.hasSignedInAccounts && TrackerProductionHandoff.olderPingerRunning {
            pingSaveError = "Quit Session Tracker Rust Dev or the older CLI candidate before enabling pings here."
            return false
        }
        guard pingerDraft.save(to: model.pingScheduler, models: model.pingModels, defaults: RustPreviewIdentity.appPreferences, profiles: profiles) else {
            pingSaveError = model.pingScheduler.message ?? "Check the models, ping message, and daily times."
            return false
        }
        return true
    }

    private func previewPreference(_ key: String, default fallback: Bool = false) -> Binding<Bool> {
        preferences.bool(key) { RustPreviewIdentity.appPreferences.object(forKey: key) as? Bool ?? fallback }
    }

    private func previewChoice(_ key: String, default fallback: String) -> Binding<String> {
        preferences.string(key) { RustPreviewIdentity.appPreferences.string(forKey: key) ?? fallback }
    }

    private func sharedDisplay(_ provider: MultiAccountProvider, _ path: WritableKeyPath<AccountDisplaySettings, Bool>) -> Binding<Bool> {
        Binding {
            displayDraft.sharedSettings(for: provider)[keyPath: path]
        } set: { value in
            var settings = displayDraft.sharedSettings(for: provider)
            settings[keyPath: path] = value
            displayDraft.setSharedSettings(settings, for: provider)
        }
    }

    private var launchEnabled: Bool { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }

    private var settingsGlass: Bool {
        let provider: MultiAccountProvider = selectedSection == .claude ? .claude : .codex
        return appearanceBinding(provider).wrappedValue.clearGlass
    }

    private var systemContent: some View {
        TrackerSettingsWindow(selectedTab: $selectedTab, accent: Color(red: 0.06, green: 0.58, blue: 0.40),
                              clearGlass: settingsGlass, topLeadingInset: 0, frameWidth: 500, frameHeight: 640,
                              showsTabRail: false) {
            VStack(alignment: .leading, spacing: 16) {
                TrackerSettingsCard(clearGlass: settingsGlass) {
                    TrackerSettingsSection("Launch at Login") {
                        Toggle("Launch Ai Session Tracker at login", isOn: Binding(
                            get: { loginItemDraft ?? launchEnabled },
                            set: { loginItemDraft = $0 == launchEnabled ? nil : $0 }
                        ))
                        .disabled(!TrackerLoginItem.canRegister)
                        if loginItemStatus == .requiresApproval {
                            Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                        }
                        if let loginItemError { TrackerSettingsCaption(loginItemError) }
                    }
                }
                TrackerSettingsCard(clearGlass: settingsGlass) {
                    RustPreviewWakeSettings(wake: model.wakeSupport, enabled: Binding(
                        get: { wakeDraft ?? model.wakeSupport.enabled },
                        set: { wakeDraft = $0 == model.wakeSupport.enabled ? nil : $0 }
                    ))
                }
                if RustPreviewIdentity.isProduction {
                    TrackerSettingsCard(clearGlass: settingsGlass) {
                        TrackerProductionUpdateSettings(updater: .shared, clearGlass: settingsGlass)
                    }
                }
            }
            .trackerSettingsCardStack()
        } footer: {
            TrackerSettingsFooter(accent: Color(red: 0.06, green: 0.58, blue: 0.40),
                                  testTitle: model.isRefreshingUsage ? "Refreshing…" : "Refresh usage",
                                  testDisabled: model.isRefreshingUsage,
                                  matchesActionButtonSize: true,
                                  hasChanges: hasChanges,
                                  onClose: { RustPreviewSettingsWindow.shared.close() },
                                  onTest: { Task { await model.refreshProfileUsage() } },
                                  onCancel: { RustPreviewSettingsWindow.shared.close() },
                                  onSave: { if saveSettings() { RustPreviewSettingsWindow.shared.close() } }) { EmptyView() }
        }
        .onAppear {
            loginItemStatus = SMAppService.mainApp.status
            loginItemError = loginItemError ?? TrackerLoginItem.initialError
            model.wakeSupport.refresh(synchronizeIfEnabled: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItemStatus = SMAppService.mainApp.status
        }
    }

    private var menuBarSample: some View {
        let presentation = RustPreviewMenuBarLabel.presentation(model: model,
            showIcon: menuIcon.wrappedValue, showClaude: menuClaude.wrappedValue, showCodex: menuCodex.wrappedValue,
            claude: (previewChoice("menuClaudeProfile", default: "").wrappedValue,
                     previewChoice("menuClaudeWindow", default: "session").wrappedValue,
                     previewPreference("menuClaudeWeeklyOverride", default: RustPreviewMenuBarUsage.defaultWeeklyOverride).wrappedValue),
            codex: (previewChoice("menuCodexProfile", default: "").wrappedValue,
                    previewChoice("menuCodexWindow", default: "session").wrappedValue,
                    previewPreference("menuCodexWeeklyOverride", default: RustPreviewMenuBarUsage.defaultWeeklyOverride).wrappedValue))
        return Image(nsImage: presentation.image).accessibilityLabel(presentation.accessibilityLabel)
    }

    private var menuBarContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "menubar.rectangle")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Menu Bar").font(.system(size: 17, weight: .semibold))
                    Text("Use the main Save button to apply changes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { menuBarSettingsOpen = false }
                    .trackerGhostButton()
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("rust-preview-menu-bar-done")
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("PREVIEW").font(.caption2.weight(.semibold)).tracking(1)
                        .foregroundStyle(.secondary)
                    menuBarSample
                        .accessibilityIdentifier("rust-preview-menu-bar-live-sample")
                }
                Spacer()
                Toggle("Show icon", isOn: menuIcon)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(menuIcon.wrappedValue && !menuClaude.wrappedValue && !menuCodex.wrappedValue)
            }
            .padding(11)
            .trackerGlassPanel(cornerRadius: 12, clearGlass: settingsGlass)

            HStack(alignment: .top, spacing: 10) {
                menuBarProvider(.claude, enabled: menuClaude,
                                windowVisible: previewPreference(PreviewProvider.claude.menuBarWindowVisibilityKey, default: true),
                                window: previewChoice("menuClaudeWindow", default: "session"),
                                profileID: previewChoice("menuClaudeProfile", default: ""),
                                weeklyOverride: previewPreference("menuClaudeWeeklyOverride", default: RustPreviewMenuBarUsage.defaultWeeklyOverride))
                menuBarProvider(.codex, enabled: menuCodex,
                                windowVisible: previewPreference(PreviewProvider.codex.menuBarWindowVisibilityKey, default: true),
                                window: previewChoice("menuCodexWindow", default: "session"),
                                profileID: previewChoice("menuCodexProfile", default: ""),
                                weeklyOverride: previewPreference("menuCodexWeeklyOverride", default: RustPreviewMenuBarUsage.defaultWeeklyOverride))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(alignment: .center) {
            RoundedRectangle(cornerRadius: 18).fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.16), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rust-preview-menu-bar-panel")
    }

    private func menuBarProvider(_ provider: MultiAccountProvider, enabled: Binding<Bool>,
                                 windowVisible: Binding<Bool>, window: Binding<String>, profileID: Binding<String>, weeklyOverride: Binding<Bool>) -> some View {
        let section: Section = provider == .claude ? .claude : .codex
        let name = section.rawValue
        let othersVisible = menuIcon.wrappedValue || (provider == .claude ? menuCodex.wrappedValue : menuClaude.wrappedValue)
        let profiles = model.multiAccountStore.profiles(for: provider).filter { $0.authState == .signedIn }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(name, systemImage: section.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(section.accent)
                Spacer()
                Toggle("Show \(name) percentage in menu bar item", isOn: enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(enabled.wrappedValue && !othersVisible)
                    .help("Show percentage in the menu bar item")
            }
            Toggle(isOn: windowVisible) {
                Text("Show in menu bar window")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("tracker-menu-window-visible-\(provider.rawValue)")
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("Usage window").font(.caption).foregroundStyle(.secondary)
                Picker("\(name) usage window", selection: window) {
                    Text("5 hours").tag("session")
                    Text("7 days").tag("weekly")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            .disabled(!enabled.wrappedValue)
            VStack(alignment: .leading, spacing: 5) {
                Toggle(isOn: Binding(
                    get: { profileID.wrappedValue == RustPreviewMenuBarUsage.allAccounts },
                    set: { profileID.wrappedValue = $0 ? RustPreviewMenuBarUsage.allAccounts : "" }
                )) {
                    Text("Show combined usage").font(.caption)
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("tracker-combined-usage-\(provider.rawValue)")
                if profileID.wrappedValue == RustPreviewMenuBarUsage.allAccounts {
                    Text("Averages signed-in accounts for the selected window.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text("Usage source").font(.caption).foregroundStyle(.secondary)
                    Picker("\(name) usage source", selection: Binding(
                        get: { profiles.contains { $0.id == profileID.wrappedValue } ? profileID.wrappedValue : "" },
                        set: { profileID.wrappedValue = $0 }
                    )) {
                        Text("First signed-in").tag("")
                        ForEach(profiles) { Text($0.label).tag($0.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .disabled(!enabled.wrappedValue)
            Divider()
            Toggle(isOn: weeklyOverride) {
                Text("Show 100% if all accounts hit their weekly limit")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .disabled(!enabled.wrappedValue)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .trackerGlassPanel(cornerRadius: 12, tint: section.accent.opacity(0.12), clearGlass: settingsGlass)
    }

    @ViewBuilder
    private func providerAccountSettings(_ provider: MultiAccountProvider) -> some View {
        RustPreviewMultiAccountSettingsSection(
            provider: provider,
            feature: model.settingsFeature,
            store: $model.multiAccountStore,
            bridge: model.multiAccountBridge,
            storeFile: model.multiAccountStoreFile,
            accountDisplaySettings: displayDraft,
            onSignIn: profileSignIn(for: provider),
            onEnroll: profileEnrollment(for: provider),
            accountName: accountName,
            accountEdits: accountNameEdits
        )
        if provider == .codex, model.allowsLiveSignIn, model.loginCoordinator != nil || model.loginError {
            RustPreviewCodexLoginSettingsSection(model: model)
        }
        if provider == .claude, let state = model.claudeLoginState {
            TrackerSettingsSection("Claude Code sign-in") {
                switch state {
                case .waiting:
                    Text("Finish signing in through Claude Code.")
                    Button("Cancel") { model.cancelClaudeLogin() }
                case let .confirm(_, identity, _):
                    Text(identity.label)
                    Button("Use This Account") { model.confirmClaudeLogin() }
                    Button("Cancel") { model.cancelClaudeLogin() }
                case .saving:
                    ProgressView("Saving account…")
                case let .failed(message):
                    Text(message).foregroundStyle(.red)
                    Button("Dismiss") { model.cancelClaudeLogin() }
                }
            }
        }
    }

    private func profileSignIn(for provider: MultiAccountProvider) -> ((String) -> Void)? {
        switch provider {
        case .claude: return model.allowsClaudeSignIn ? { model.startClaudeLogin(profileID: $0) } : nil
        case .codex: return model.allowsLiveSignIn ? { model.startCodexLogin(profileID: $0) } : nil
        }
    }

    private func profileEnrollment(for provider: MultiAccountProvider) -> ((String) -> Void)? {
        switch provider {
        case .claude: return model.allowsClaudeSignIn ? { model.enrollClaudeProfile(named: $0) } : nil
        case .codex: return model.allowsLiveSignIn ? { model.enrollCodexProfile(named: $0) } : nil
        }
    }

    private static var fixtureDefaults: UserDefaults {
        guard let defaults = UserDefaults(suiteName: GPTFeatureState.fixtureDefaultsSuiteName) else {
            preconditionFailure("Unable to create isolated Codex preview defaults.")
        }
        return defaults
    }
}

@MainActor
private struct RustPreviewCodexLoginSettingsSection: View {
    @ObservedObject var model: RustPreviewAppModel

    var body: some View {
        TrackerSettingsSection("Codex profile sign-in") {
            VStack(alignment: .leading, spacing: 8) {
                if let coordinator = model.loginCoordinator {
                    RustPreviewCodexLoginStateView(
                        coordinator: coordinator,
                        failureDetail: model.codexLoginDetail,
                        onConfirm: { model.confirmCodexLogin() },
                        onCancel: { model.cancelCodexLogin() },
                        onOpen: { model.openCodexVerificationPage($0) }
                    )
                }
                if model.loginError { TrackerSettingsCaption("Codex sign-in could not be completed.") }
            }
        }
    }
}

@MainActor
private struct RustPreviewCodexLoginStateView: View {
    @ObservedObject var coordinator: CodexPreviewAccountLoginCoordinator
    let failureDetail: String?
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onOpen: (URL) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedCode: String?
    @State private var copiedLink: String?
    @State private var linkFeedbackTask: Task<Void, Never>?
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        Group {
            switch coordinator.state {
            case .starting:
                VStack(alignment: .leading, spacing: 6) {
                    TrackerSettingsCaption("Starting Codex sign-in…")
                    Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                }
            case let .awaitingVerification(code, url):
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        NSPasteboard.general.clearContents()
                        guard NSPasteboard.general.setString(code, forType: .string) else { return }
                        copyFeedbackTask?.cancel()
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { copiedCode = code }
                        copyFeedbackTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_400_000_000)
                            guard !Task.isCancelled else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { copiedCode = nil }
                        }
                    } label: {
                        Label(copiedCode == code ? "Copied" : code,
                              systemImage: copiedCode == code ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .id(copiedCode == code)
                            .transition(.opacity)
                    }
                    .trackerGhostButton()
                    .help("Copy the Codex sign-in code")
                    .accessibilityLabel(copiedCode == code ? "Code copied" : "Copy Codex sign-in code")
                    .accessibilityIdentifier("rust-preview-codex-copy-code")
                    Text(url.absoluteString).textSelection(.enabled)
                    TrackerSettingsCaption("Use a private window or a different browser profile to choose the account or workspace.")
                    HStack {
                        Button("Open verification page") { onOpen(url) }
                            .accessibilityIdentifier("rust-preview-codex-open-verification")
                        copyLinkButton(url)
                        Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                    }
                }
            case let .awaitingConfirmation(identity):
                VStack(alignment: .leading, spacing: 6) {
                    Text("Observed account: \(identity.email)")
                    if let workspace = identity.workspaceName { Text("Workspace: \(workspace)") }
                    Text("Plan: \(identity.planType)")
                    HStack {
                        Button("Confirm this Codex account", action: onConfirm).accessibilityIdentifier("rust-preview-codex-login-confirm")
                        Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                    }
                }
            case .pinning:
                VStack(alignment: .leading, spacing: 6) {
                    TrackerSettingsCaption("Saving confirmed account…")
                    Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                }
            case .connected:
                TrackerSettingsCaption("Codex account signed in.")
            case .failed:
                TrackerSettingsCaption(failureDetail ?? "Codex sign-in could not be completed. Verify your account or try again.")
            case .cancelled:
                TrackerSettingsCaption("Codex sign-in cancelled.")
            case .idle:
                EmptyView()
            }
        }
        .font(.system(size: 12))
        .onDisappear { copyFeedbackTask?.cancel(); linkFeedbackTask?.cancel(); copiedCode = nil; copiedLink = nil }
    }

    private func copyLinkButton(_ url: URL) -> some View {
        Button {
            guard RustPreviewAppModel.isCodexVerificationURL(url) else { return }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(url.absoluteString, forType: .string) else { return }
            linkFeedbackTask?.cancel()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { copiedLink = url.absoluteString }
            linkFeedbackTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { copiedLink = nil }
            }
        } label: {
            Label(copiedLink == url.absoluteString ? "Copied" : "Copy Link",
                  systemImage: copiedLink == url.absoluteString ? "checkmark" : "doc.on.doc")
        }
        .accessibilityIdentifier("rust-preview-codex-copy-link")
        .help("Copy the official Codex verification link")
    }

}

@MainActor
private struct RustPreviewMultiAccountSettingsSection: View {
    let provider: MultiAccountProvider
    @ObservedObject var feature: GPTFeatureState
    @Binding var store: MultiAccountStore
    let bridge: MultiAccountMenuBridge
    let storeFile: MultiAccountStoreFile
    @ObservedObject var accountDisplaySettings: RustPreviewAccountDisplaySettingsModel
    let onSignIn: ((String) -> Void)?
    let onEnroll: ((String) -> Void)?
    let accountName: (MultiAccountProfile) -> Binding<String>
    @ObservedObject var accountEdits: TrackerAccountNameEdits

    var body: some View {
        MultiAccountMenuSection(
            bridge: bridge,
            storeFile: storeFile,
            store: $store,
            providers: [provider],
            presentation: .settings,
            clearGlass: feature.prefersClearGlass,
            accountDisplaySettings: accountDisplaySettings,
            onSignIn: onSignIn,
            onEnroll: onEnroll,
            accountName: accountName,
            accountEdits: accountEdits
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rust-preview-\(provider.rawValue.lowercased())-multi-account-section")
    }
}


@MainActor
private struct TrackerProductionUpdateSettings: View {
    @ObservedObject var updater: TrackerProductionUpdater
    let clearGlass: Bool
    var body: some View {
        TrackerSettingsSection("Updates") {
            if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                TrackerSettingsCaption("Version \(version)")
            }
            if let status = updater.status { TrackerSettingsCaption(status) }
            HStack {
                Button(updater.busy ? "Checking…" : "Check for Updates") { Task { await updater.check() } }
                    .trackerGhostButton().disabled(updater.busy)
                if updater.available != nil {
                    Button("Update & Restart") { Task { await updater.install() } }
                        .trackerPrimaryButton(accent: .green).disabled(updater.busy)
                }
            }
        }
    }
}
