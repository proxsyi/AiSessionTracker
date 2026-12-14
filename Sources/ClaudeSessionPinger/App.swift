import SwiftUI
import KeyboardShortcuts
import GPTTrackerFeature
import TrackerDesignSystem

private extension KeyboardShortcuts.Name {
    static let toggleClaudePinger = Self(
        "toggleClaudePinger",
        default: .init(.u, modifiers: [.command])
    )
    static let toggleCombinedGPTTracker = Self(
        "toggleCombinedGPTTracker",
        default: .init(.i, modifiers: [.command])
    )
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var launchArguments: [String] {
        CombinedAppRuntime.effectiveArguments(bundleIdentifier: Bundle.main.bundleIdentifier,
            installedTerminalCandidate: Bundle.main.object(forInfoDictionaryKey: "TrackerInstalledTerminalCandidate") as? Bool == true,
            arguments: ProcessInfo.processInfo.arguments)
    }

    private let isFixturePreview = CombinedAppRuntime.isFixturePreview(bundleIdentifier: Bundle.main.bundleIdentifier)
    private let isOfflineSideBySideTest = CombinedAppRuntime.isOfflineSideBySideTest(
        bundleIdentifier: Bundle.main.bundleIdentifier,
        arguments: AppDelegate.launchArguments
    )
    let settings: SettingsStore = {
        let fixtureOnly = CombinedAppRuntime.isFixturePreview(bundleIdentifier: Bundle.main.bundleIdentifier)
        return SettingsStore(
            defaultsOverride: fixtureOnly ? CombinedAppRuntime.claudeDefaults() : nil,
            usesKeychain: CombinedAppRuntime.shouldReadStoredCredentials(
                bundleIdentifier: Bundle.main.bundleIdentifier,
                arguments: AppDelegate.launchArguments
            ),
            fixtureOnly: fixtureOnly
        )
    }()
    let stats = StatsStore(fileURL: CombinedAppRuntime.selectedHistoryURL(
        named: "claude-ping-history.json",
        bundleIdentifier: Bundle.main.bundleIdentifier
    ))
    private static var terminalMetadataOnly: Bool {
        CombinedAppRuntime.usesTerminalMetadata(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                arguments: AppDelegate.launchArguments)
    }
    private static var terminalMetadataDiagnostic: Bool {
        terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-terminal-metadata")
    }
    let selection = CombinedSelectionStore(terminalMetadataOnly: AppDelegate.terminalMetadataOnly)
    let gptFeature = GPTFeatureState(
        fixtureOnly: CombinedAppRuntime.isFixturePreview(bundleIdentifier: Bundle.main.bundleIdentifier),
        historyFileURL: CombinedAppRuntime.selectedHistoryURL(
            named: "gpt-usage-history.json",
            bundleIdentifier: Bundle.main.bundleIdentifier
        ),
        sideBySideOfflineMode: CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            arguments: AppDelegate.launchArguments
        ),
        codexAppServerEnabled: CombinedAppRuntime.usesCodexAppServer(
            bundleIdentifier: Bundle.main.bundleIdentifier
        ) && !AppDelegate.terminalMetadataOnly,
        terminalMetadataOnly: AppDelegate.terminalMetadataOnly,
        terminalMetadataDiagnostic: AppDelegate.terminalMetadataDiagnostic
    )
    lazy var appState = makeAppState()
    lazy var terminalPings = CombinedTerminalPingController(available: CombinedAppRuntime.usesTerminalSchedules(
        bundleIdentifier: Bundle.main.bundleIdentifier, arguments: AppDelegate.launchArguments
    ))
    private var statusBarController: StatusBarController?
    private var settingsWindowController: SettingsWindowController?
    private var settingsShortcutMonitor: Any?
    private var menuShortcutSettingObserver: NSObjectProtocol?
    private var gptShortcutSettingObserver: NSObjectProtocol?
    private var menuShortcutTask: Task<Void, Never>?
    private var gptShortcutTask: Task<Void, Never>?
    private var menuShortcutPressCycle = ShortcutPressCycle()
    private var gptShortcutPressCycle = ShortcutPressCycle()
    private var menuTestWindow: NSWindow?

    private func makeAppState() -> AppState {
        guard !isFixturePreview else {
            let fixtureUsage = Self.fixtureClaudeUsage()
            let weeklyHistory = TrackerWeeklyHistoryStore(
                storageFolder: CombinedAppRuntime.previewStorageFolderName,
                fileURL: CombinedAppRuntime.historyURL(named: "claude-weekly-history.json")
            )
            let state = AppState(
                settings: settings,
                stats: stats,
                updatesEnabled: false,
                weeklyHistory: weeklyHistory,
                scheduledDecisionProvider: { _, _, _ in .skipQuotaExhausted },
                fixturePingSender: { _, _, _, conversationID in
                    AppState.FixtureSendOutcome(conversationID: conversationID, matchedExpected: true)
                },
                notificationHandler: { _, _, _ in },
                usageRefreshOverride: { fixtureUsage }
            )
            state.usage = fixtureUsage
            return state
        }

        let candidateWeeklyHistoryURL = CombinedAppRuntime.selectedHistoryURL(
            named: "claude-weekly-history.json",
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
        let candidateWeeklyHistory = candidateWeeklyHistoryURL.map {
            TrackerWeeklyHistoryStore(storageFolder: "SessionTrackerCandidates", fileURL: $0)
        }
        let state = AppState(
            settings: settings,
            stats: stats,
            updatesEnabled: !isOfflineSideBySideTest && !Self.terminalMetadataOnly,
            weeklyHistory: candidateWeeklyHistory,
            notificationHandler: isOfflineSideBySideTest ? { _, _, _ in } : nil,
            usageRefreshOverride: isOfflineSideBySideTest
                ? { CombinedAppRuntime.sideBySideClaudeUsage() }
                : nil,
            terminalMetadataOnly: Self.terminalMetadataOnly,
            terminalMetadataDiagnostic: Self.terminalMetadataDiagnostic
        )
        if isOfflineSideBySideTest {
            state.usage = CombinedAppRuntime.sideBySideClaudeUsage()
        }
        return state
    }

    private static func fixtureClaudeUsage() -> ClaudeUsage {
        let fetchedAt = Date(timeIntervalSince1970: 1_797_000_000)
        return ClaudeUsage(
            planType: "max",
            sessionPercent: 34,
            sessionResetsAt: fetchedAt.addingTimeInterval(7_200),
            weeklyPercent: 12,
            weeklyResetsAt: fetchedAt.addingTimeInterval(86_400 * 3),
            fetchedAt: fetchedAt
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        CombinedAppRuntime.configureNotificationsIfAllowed(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            arguments: AppDelegate.launchArguments
        ) {
            TrackerNotifications.shared.configure()
        }
        if Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-terminal-metadata") {
            Task {
                await appState.refreshUsage()
                await gptFeature.refresh()
                let claudePingReadiness = try? await ClaudeTerminalMetadataSource.pingReadiness()
                let report: [String: Any] = [
                    "terminalSchedulingEnabled": terminalPings.available,
                    "claudeToolIsolationVerified": claudePingReadiness != nil,
                    "claudeWeeklyExhausted": claudePingReadiness?.usage.weeklyPercent == 100,
                    "claudeUsageAvailable": appState.usage != nil,
                    "claudeError": appState.usageError as Any? ?? NSNull(),
                    "codexError": gptFeature.terminalMetadataError as Any? ?? NSNull(),
                    "bothLiveReadsPassed": appState.usage != nil && gptFeature.terminalMetadataConnected,
                    "claudeModelCount": appState.observedModels.count,
                    "codexModelCount": gptFeature.terminalModelCount,
                    "codex": gptFeature.sessionTimingSnapshot(now: Date()),
                ]
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
                   let text = String(data: data, encoding: .utf8) { print(text) }
                NSApp.terminate(nil)
            }
            return
        }
        if !Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-lowest-model-pings") {
            Task {
                print(await gptFeature.verifyLowestModelPings())
                NSApp.terminate(nil)
            }
            return
        }
        if !Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-model-catalog") {
            Task {
                print(await gptFeature.modelCatalogReport())
                NSApp.terminate(nil)
            }
            return
        }
        if !Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-session-timing") {
            Task {
                await appState.refreshUsage()
                await gptFeature.refresh()
                var snapshots: [[String: Any]] = []
                for index in 0..<2 {
                    if index > 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                    let now = Date()
                    let claude: [String: Any] = ["scheduleEnabled": settings.scheduledPingsEnabled,
                        "slots": settings.scheduleSlots.map { String(format: "%02d:%02d", $0.hour, $0.minute) },
                        "nextScheduled": appState.nextFireDate?.timeIntervalSince1970 as Any? ?? NSNull(),
                        "scheduledSeconds": appState.nextFireDate.map { max(0, $0.timeIntervalSince(now)) } as Any? ?? NSNull(),
                        "nextPossible": appState.nextPossibleSessionDate(now: now).timeIntervalSince1970,
                        "possibleSeconds": max(0, appState.nextPossibleSessionDate(now: now).timeIntervalSince(now)),
                        "reportedReset": appState.usage?.sessionResetsAt?.timeIntervalSince1970 as Any? ?? NSNull(),
                        "usageLoaded": appState.usage != nil]
                    snapshots.append(["at": now.timeIntervalSince1970, "claude": claude,
                        "codex": gptFeature.sessionTimingSnapshot(now: now)])
                }
                if let data = try? JSONSerialization.data(withJSONObject: snapshots, options: [.sortedKeys]),
                   let text = String(data: data, encoding: .utf8) { print(text) }
                NSApp.terminate(nil)
            }
            return
        }
        if AppDelegate.launchArguments.contains("--verify-notifications") {
            Task {
                guard CombinedAppRuntime.allowsNotificationVerification(
                    bundleIdentifier: Bundle.main.bundleIdentifier,
                    arguments: AppDelegate.launchArguments
                ) else {
                    print("Notification verification is disabled in offline candidate and fixture modes.")
                    NSApp.terminate(nil)
                    return
                }
                print(await TrackerNotifications.shared.verifyDelivery())
                NSApp.terminate(nil)
            }
            return
        }
        if !Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-codex-chat-reuse") {
            Task {
                print(await gptFeature.verifyCodexChatReuse())
                NSApp.terminate(nil)
            }
            return
        }
        if !Self.terminalMetadataOnly && AppDelegate.launchArguments.contains("--verify-provider-pings") {
            Task {
                let claude = await appState.testConnection(configuration: .init(
                    sessionKey: settings.sessionKey, organizationID: settings.organizationID,
                    cookieHeader: settings.effectiveCookieHeader, model: settings.model, message: settings.message
                ))
                let codex = await gptFeature.verifyCodexChatReuse()
                let report: [String: Any] = ["claudePassed": appState.status == .success,
                    "claudeResult": claude, "claudeConversationID": settings.conversationID,
                    "codex": (try? JSONSerialization.jsonObject(with: Data(codex.utf8))) ?? codex]
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
                   let text = String(data: data, encoding: .utf8) { print(text) }
                NSApp.terminate(nil)
            }
            return
        }
        settingsWindowController = SettingsWindowController(
            settings: settings,
            stats: stats,
            appState: appState,
            gptFeature: gptFeature,
            selection: selection,
            terminalPings: terminalPings
        )
        statusBarController = StatusBarController(
            settings: settings,
            stats: stats,
            appState: appState,
            gptFeature: gptFeature,
            selection: selection,
            terminalPings: terminalPings
        )
        gptFeature.configureTerminalSessionAvailability()
        terminalPings.onPingResult = { [weak self] provider, result, automatic in
            guard let self else { return }
            let channel: TrackerNotificationProvider = provider == .claude ? .claude : .codex
            guard TrackerTerminalPreferences.alertsEnabled(for: channel) else { return }
            let enabled: Bool
            if provider == .claude {
                switch result {
                case .sent: enabled = automatic ? settings.notifySessionStarted : settings.notifyOnSuccess
                case .blocked, .deliveryUnknown: enabled = settings.notifyOnFailure
                case .quietSkip: enabled = false
                }
            } else {
                enabled = gptFeature.terminalPingNotificationEnabled(result: result, automatic: automatic)
            }
            guard enabled else { return }
            let title: String
            let body: String
            switch result {
            case .sent:
                title = "Session ping sent"
                body = automatic ? "The opted-in auto-start sent a ping." : "Your scheduled ping was sent."
            case .blocked:
                title = "Session ping blocked"
                body = "A safety check blocked this ping. View Settings for status."
            case .deliveryUnknown:
                title = "Session ping delivery unverified"
                body = "Delivery could not be confirmed. This attempt will not be retried."
            case .quietSkip: return
            }
            TrackerNotifications.shared.send(provider: channel, event: "terminal-ping-result", title: title, body: body)
        }
        terminalPings.observeAutoStart { [weak self] provider in
            guard let self else { return (nil, nil, nil) }
            if provider == .codex { return self.gptFeature.terminalUsageSample }
            let usage = self.appState.usage
            return (usage?.fetchedAt, usage?.sessionPercent, usage?.weeklyPercent)
        }
        installSettingsShortcut()
        observeMenuShortcutSetting()
        updateMenuShortcutListener()
        updateGPTShortcutListener()
        closeStraySwiftUIWindows()
        if AppDelegate.launchArguments.contains("--show-menu-window-for-testing") {
            showMenuTestWindow()
        }
        if AppDelegate.launchArguments.contains("--show-settings-window-for-testing") {
            NSApp.setActivationPolicy(.regular)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.settingsWindowController?.show()
            }
        }
        if AppDelegate.launchArguments.contains("--show-popover-for-testing") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.appState.requestTogglePopoverFromShortcut?()
                self?.appState.completePopoverShortcutPress?()
            }
        }
    }

    /// Presents the exact menu content in a normal window so automated and
    /// accessibility testing can exercise every tab and button. Production
    /// launches never enter this path.
    private func showMenuTestWindow() {
        // A regular activation policy makes the opt-in preview discoverable
        // to macOS accessibility tools. Production launches remain accessory
        // menu-bar apps because this method only runs with the test argument.
        NSApp.setActivationPolicy(.regular)
        let root = CombinedMenuBarContentView(gptFeature: gptFeature, terminalPings: terminalPings)
            .environmentObject(settings)
            .environmentObject(stats)
            .environmentObject(appState)
            .environmentObject(selection)
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Session Tracker Menu Preview"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 360, height: 540))
        window.center()
        menuTestWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The SwiftUI `Settings { EmptyView() }` scene below only exists to
    /// satisfy the `App` protocol -- we drive our real Settings window from
    /// `SettingsWindowController`. Because it's the app's only SwiftUI scene,
    /// macOS can open (or restore) it as a blank "<App Name> Settings" window
    /// on launch. Close only that specific window -- its title ends in
    /// " Settings" -- so we never touch the status item's own window or the
    /// popover (both have empty titles) or our real Settings window (titled
    /// exactly "Settings"). Closing those by mistake made the menu bar item
    /// stop opening.
    private func closeStraySwiftUIWindows() {
        DispatchQueue.main.async {
            for window in NSApp.windows where window.title.hasSuffix(" Settings") {
                window.close()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminalPings.stopObservingAutoStart()
        if let settingsShortcutMonitor {
            NSEvent.removeMonitor(settingsShortcutMonitor)
        }
        if let menuShortcutSettingObserver {
            NotificationCenter.default.removeObserver(menuShortcutSettingObserver)
        }
        if let gptShortcutSettingObserver {
            NotificationCenter.default.removeObserver(gptShortcutSettingObserver)
        }
        menuShortcutTask?.cancel()
        menuShortcutTask = nil
        gptShortcutTask?.cancel()
        gptShortcutTask = nil
    }

    /// A menu-bar app has no ordinary document window to restore. Reopening it
    /// from Finder, Spotlight, or `open` must therefore present the same
    /// popover as clicking its status item.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            appState.requestTogglePopover?()
        }
        return true
    }

    /// Cmd+, (the standard macOS Settings shortcut) opens Settings when it's
    /// closed and closes it when it's already open, whenever this app --
    /// the menu bar popover or the Settings window itself -- is active.
    /// Only fires for that exact key combo so normal typing (e.g. a comma
    /// in the message field) is never intercepted.
    private func installSettingsShortcut() {
        settingsShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard flags == .command else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case ",":
                self.appState.toggleSettingsWindow?()
                return nil
            default:
                return event
            }
        }
    }

    private func observeMenuShortcutSetting() {
        menuShortcutSettingObserver = NotificationCenter.default.addObserver(
            forName: .commandUShortcutSettingChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateMenuShortcutListener() }
        }
        gptShortcutSettingObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("commandIShortcutSettingChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateGPTShortcutListener() }
        }
    }

    /// Toggle once on the first key-down of each physical Command-U press.
    /// Key-up only arms the next press, so duplicate callbacks cannot open
    /// and immediately close the menu.
    private func updateMenuShortcutListener() {
        menuShortcutTask?.cancel()
        menuShortcutTask = nil
        menuShortcutPressCycle.reset()
        guard settings.enableCommandUShortcut else { return }

        menuShortcutTask = Task { [weak self] in
            for await eventType in KeyboardShortcuts.events(for: .toggleClaudePinger) {
                guard !Task.isCancelled else { break }
                guard let self else { break }
                let event: ShortcutPressCycle.Event = eventType == .keyDown ? .keyDown : .keyUp
                if self.menuShortcutPressCycle.handle(event) {
                    self.handleMenuShortcut()
                }
                if eventType == .keyUp {
                    self.appState.completePopoverShortcutPress?()
                }
            }
        }
    }

    private func handleMenuShortcut() {
        selection.selectedTab = .claude
        if settingsWindowController?.isShowing == true {
            appState.toggleSettingsWindow?()
        } else {
            appState.requestTogglePopoverFromShortcut?()
        }
    }

    /// Command-I opens the GPT half of the combined tracker. It uses the
    /// same one-activation-per-physical-press guard as Command-U.
    private func updateGPTShortcutListener() {
        gptShortcutTask?.cancel()
        gptShortcutTask = nil
        gptShortcutPressCycle.reset()
        guard gptFeature.commandIEnabled else { return }

        gptShortcutTask = Task { [weak self] in
            for await eventType in KeyboardShortcuts.events(for: .toggleCombinedGPTTracker) {
                guard !Task.isCancelled else { break }
                guard let self else { break }
                let event: ShortcutPressCycle.Event = eventType == .keyDown ? .keyDown : .keyUp
                if self.gptShortcutPressCycle.handle(event) {
                    self.handleGPTShortcut()
                }
                if eventType == .keyUp {
                    self.appState.completePopoverShortcutPress?()
                }
            }
        }
    }

    private func handleGPTShortcut() {
        if selection.selectedTab == .claude {
            selection.selectedTab = .codex
        }
        if settingsWindowController?.isShowing == true {
            appState.toggleSettingsWindow?()
        } else {
            appState.requestTogglePopoverFromShortcut?()
        }
    }
}

@main
struct CombinedSessionTrackerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
