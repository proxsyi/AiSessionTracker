import AppKit
import SwiftUI

#if TRACKER_PRODUCTION || RUST_PREVIEW_DEVELOPMENT_WINDOW
@MainActor
final class TrackerMenuBarDelegate: NSObject, NSApplicationDelegate {
    let appModel = RustPreviewMenuBarFixtureModel.make()
    private let statusController = RustPreviewStatusItemController()
#if RUST_PREVIEW_DEVELOPMENT_WINDOW && !TRACKER_PRODUCTION
    private var developmentWindow: NSWindow?
#endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard RustPreviewIdentity.isLiveBuild, statusController.install(model: appModel) else { return }
        appModel.startPingScheduler()
        Task { await appModel.refreshProfileUsage() }
#if TRACKER_PRODUCTION
        Task { await TrackerProductionUpdater.shared.checkIfDue() }
#elseif RUST_PREVIEW_DEVELOPMENT_WINDOW
        if ProcessInfo.processInfo.arguments.contains("--show-dev-window") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 460),
                                  styleMask: [.titled, .closable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Session Tracker — Development Window"
            window.contentViewController = NSHostingController(rootView: RustPreviewRootView(appModel: appModel))
            window.isReleasedWhenClosed = false
            developmentWindow = window
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
#endif
    }

    func openMenu() { statusController.toggle() }
    func openSettings() { RustPreviewSettingsWindow.shared.show(model: appModel) }
}
#endif

@main
@MainActor
struct RustPreviewApp: App {
#if TRACKER_PRODUCTION || RUST_PREVIEW_DEVELOPMENT_WINDOW
    @NSApplicationDelegateAdaptor(TrackerMenuBarDelegate.self) private var appDelegate
#else
    @StateObject private var appModel = RustPreviewMenuBarFixtureModel.make()
#endif
    @AppStorage("commandIShortcutEnabled", store: RustPreviewIdentity.appPreferences) private var commandIShortcutEnabled = true

    var body: some Scene {
#if TRACKER_PRODUCTION || RUST_PREVIEW_DEVELOPMENT_WINDOW
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { appDelegate.openSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
                CommandGroup(after: .appSettings) {
                    Button("Open Tracker Menu") { appDelegate.openMenu() }
                        .keyboardShortcut("i", modifiers: .command)
                        .disabled(!commandIShortcutEnabled)
                }
            }
#else
        MenuBarExtra {
            RustPreviewRootView(appModel: appModel)
        } label: {
            RustPreviewMenuBarLabel(model: appModel)
        }
        .menuBarExtraStyle(.window)
#endif
    }
}
