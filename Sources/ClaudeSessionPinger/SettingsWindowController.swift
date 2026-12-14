import AppKit
import GPTTrackerFeature
import SwiftUI
import TrackerDesignSystem

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let settings: SettingsStore
    private let stats: StatsStore
    private let appState: AppState
    private let gptFeature: GPTFeatureState
    private let selection: CombinedSelectionStore
    private let terminalPings: CombinedTerminalPingController
    private var deactivationObserver: TrackerNotificationObservation?

    init(
        settings: SettingsStore,
        stats: StatsStore,
        appState: AppState,
        gptFeature: GPTFeatureState,
        selection: CombinedSelectionStore,
        terminalPings: CombinedTerminalPingController
    ) {
        self.settings = settings
        self.stats = stats
        self.appState = appState
        self.gptFeature = gptFeature
        self.selection = selection
        self.terminalPings = terminalPings
        super.init()
        appState.requestShowSettings = { [weak self] in
            self?.showFromPopover()
        }
        appState.closeSettingsWindow = { [weak self] in
            self?.window?.close()
        }
        appState.toggleSettingsWindow = { [weak self] in
            self?.toggle()
        }
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.restoreFocusAfterMenuBarHover()
            }
        }
        deactivationObserver = TrackerNotificationObservation(token: token)
    }

    var isShowing: Bool {
        window != nil
    }

    /// Opens Settings if it's closed, or closes it if it's already open.
    /// Used by the Cmd+, keyboard shortcut.
    func toggle() {
        if window != nil {
            if let saveAndClose = appState.requestSaveAndCloseSettings {
                saveAndClose()
            } else {
                window?.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.appState.requestTogglePopover?()
                }
            }
        } else {
            showFromPopover()
        }
    }

    private func showFromPopover() {
        appState.requestClosePopover?()
        // Let AppKit finish the popover's focus handoff before making the
        // Settings window key. Both the menu button and shortcut use this path.
        DispatchQueue.main.async { [weak self] in self?.show() }
    }

    func show() {
        if let window {
            present(window)
            return
        }

        let rootView = CombinedSettingsView(gptFeature: gptFeature)
            .environmentObject(settings)
            .environmentObject(stats)
            .environmentObject(appState)
            .environmentObject(selection)
            .environmentObject(terminalPings)
        let hosting = NSHostingController(rootView: rootView)
        let newWindow = NSWindow(contentViewController: hosting)
        newWindow.title = "Settings"
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // The view draws its own "Settings" header, so hide the system
        // title text; fullSizeContentView lets the glass background extend
        // under the title bar instead of leaving a raw transparent strip
        // with a duplicated title.
        newWindow.titleVisibility = .hidden
        newWindow.titlebarAppearsTransparent = true
        // The legacy SwiftUI settings shell supplies its own glass backdrop.
        // Terminal Settings is a plain scroll view and needs opaque chrome
        // behind both the scroll view and the traffic-light/titlebar area.
        newWindow.isOpaque = selection.terminalMetadataOnly
        newWindow.backgroundColor = selection.terminalMetadataOnly ? .windowBackgroundColor : .clear
        newWindow.contentMinSize = NSSize(width: 500, height: 420)
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 800
        newWindow.setContentSize(NSSize(width: 520, height: max(420, min(740, visibleHeight - 48))))
        newWindow.isReleasedWhenClosed = false
        Self.configureWindowPresence(newWindow)
        newWindow.delegate = self
        newWindow.center()
        window = newWindow

        present(newWindow)
    }

    private func present(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Accessory apps may still be activating after a status-item click.
        // Ordering regardless keeps the window visible during that handoff.
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }

    /// A menu-bar-only app does not own the system menu bar. Keep Settings at
    /// utility-window level so revealing that menu bar cannot place the
    /// previously active app's normal windows above it.
    static func configureWindowPresence(_ window: NSWindow) {
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior.formUnion([
            .auxiliary,
            .moveToActiveSpace,
            .fullScreenAuxiliary,
            .fullScreenDisallowsTiling
        ])
    }

    static func shouldRestoreFocusForMenuBarHover(
        mouseLocation: NSPoint,
        pressedMouseButtons: Int,
        screenFrames: [NSRect]
    ) -> Bool {
        guard pressedMouseButtons == 0 else { return false }
        return screenFrames.contains { frame in
            mouseLocation.x >= frame.minX
                && mouseLocation.x <= frame.maxX
                && mouseLocation.y >= frame.maxY - 48
                && mouseLocation.y <= frame.maxY
        }
    }

    private func restoreFocusAfterMenuBarHover() {
        guard let window, window.isVisible,
              Self.shouldRestoreFocusForMenuBarHover(
                mouseLocation: NSEvent.mouseLocation,
                pressedMouseButtons: NSEvent.pressedMouseButtons,
                screenFrames: NSScreen.screens.map(\.frame)
              ) else { return }

        // The prior full-screen app finishes revealing its menu bar after the
        // resign-active notification. Wait one run-loop turn, then restore
        // only if the pointer is still hovering at the menu-bar edge.
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible,
                  Self.shouldRestoreFocusForMenuBarHover(
                    mouseLocation: NSEvent.mouseLocation,
                    pressedMouseButtons: NSEvent.pressedMouseButtons,
                    screenFrames: NSScreen.screens.map(\.frame)
                  ) else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }
}
