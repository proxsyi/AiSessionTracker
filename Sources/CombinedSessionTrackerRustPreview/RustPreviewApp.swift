import AppKit
import SwiftUI

#if TRACKER_PRODUCTION
@MainActor
final class TrackerProductionDelegate: NSObject, NSApplicationDelegate {
    let appModel = RustPreviewMenuBarFixtureModel.make()
    private let statusController = RustPreviewStatusItemController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard RustPreviewIdentity.isProduction, statusController.install(model: appModel) else { return }
        appModel.startPingScheduler()
        Task { await appModel.refreshProfileUsage() }
        Task { await TrackerProductionUpdater.shared.checkIfDue() }
    }

    func openMenu() { statusController.toggle() }
    func openSettings() { RustPreviewSettingsWindow.shared.show(model: appModel) }
}
#endif

@main
@MainActor
struct RustPreviewApp: App {
#if TRACKER_PRODUCTION
    @NSApplicationDelegateAdaptor(TrackerProductionDelegate.self) private var appDelegate
#else
    @StateObject private var appModel = RustPreviewMenuBarFixtureModel.make()
#if RUST_PREVIEW_DEVELOPMENT_WINDOW
    @StateObject private var statusController = RustPreviewStatusItemController()
#endif
#endif
    @AppStorage("commandIShortcutEnabled", store: RustPreviewIdentity.appPreferences) private var commandIShortcutEnabled = true

    var body: some Scene {
#if TRACKER_PRODUCTION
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
#elseif RUST_PREVIEW_DEVELOPMENT_WINDOW
        WindowGroup("Session Tracker Preview — Development Window", id: "session-tracker-preview-dashboard") {
            RustPreviewRootView(appModel: appModel)
                .task {
                    guard statusController.install(model: appModel) else { return }
                    appModel.startPingScheduler()
                    await appModel.refreshProfileUsage()
                }
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { RustPreviewSettingsWindow.shared.show(model: appModel) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appSettings) {
                Button("Open Tracker Menu") { statusController.toggle() }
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
