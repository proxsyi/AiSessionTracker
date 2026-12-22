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
        NSApp.mainMenu = makeMenu()
#if RUST_PREVIEW_DEVELOPMENT_WINDOW && !TRACKER_PRODUCTION
        // Physical click review: do not refresh accounts or schedule pings.
        if ProcessInfo.processInfo.arguments.contains("--trace-status-clicks") { return }
#endif
#if TRACKER_PRODUCTION
        TrackerLoginItem.registerDefaultIfNeeded()
#endif
        appModel.startPingScheduler()
        Task { await appModel.refreshProfileUsage() }
#if TRACKER_PRODUCTION
        Task { await TrackerProductionUpdater.shared.checkIfDue() }
#elseif RUST_PREVIEW_DEVELOPMENT_WINDOW
        if ProcessInfo.processInfo.arguments.contains("--show-dev-window") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 460),
                                  styleMask: [.titled, .closable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Ai Session Tracker — Development Window"
            window.contentViewController = NSHostingController(rootView: RustPreviewRootView(appModel: appModel))
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            developmentWindow = window
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        // Smoke-test the actual app launch loop, not a view mounted in a test host.
        if ProcessInfo.processInfo.arguments.contains("--check-windowless-launch") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let visible = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
                print("Visible titled windows at launch: \(visible.count)")
                exit(visible.isEmpty ? 0 : 1)
            }
        }
#endif
    }

    // This is a menu-bar app. Reopening the application or an old restoration
    // record must not create a window. The real Settings is opened by an action.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }
    func applicationShouldRestoreSecureApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldSaveSecureApplicationState(_ app: NSApplication) -> Bool { false }

    @objc private func openMenu() {
        guard RustPreviewIdentity.appPreferences.object(forKey: "commandIShortcutEnabled") as? Bool ?? true else { return }
        statusController.toggle()
    }

    @objc private func openSettings() { RustPreviewSettingsWindow.shared.show(model: appModel) }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu(title: "Ai Session Tracker")
        appItem.submenu = appMenu
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        let open = NSMenuItem(title: "Open Tracker Menu", action: #selector(openMenu), keyEquivalent: "i")
        open.target = self
        appMenu.addItem(open)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Ai Session Tracker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }
}

@main
@MainActor
enum RustPreviewApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = TrackerMenuBarDelegate()
        app.delegate = delegate
        // NSApplication does not retain its delegate.
        withExtendedLifetime(delegate) { app.run() }
    }
}
#else

@main
@MainActor
struct RustPreviewApp: App {
    @StateObject private var appModel = RustPreviewMenuBarFixtureModel.make()

    var body: some Scene {
        MenuBarExtra {
            RustPreviewRootView(appModel: appModel)
        } label: {
            RustPreviewMenuBarLabel(model: appModel)
        }
        .menuBarExtraStyle(.window)
    }
}
#endif
