import SwiftUI

@main
@MainActor
struct RustPreviewApp: App {
    @StateObject private var appModel = RustPreviewMenuBarFixtureModel.make()
#if RUST_PREVIEW_DEVELOPMENT_WINDOW
    @StateObject private var statusController = RustPreviewStatusItemController()
#endif
    @AppStorage("commandIShortcutEnabled", store: RustPreviewIdentity.appPreferences) private var commandIShortcutEnabled = true

    var body: some Scene {
#if RUST_PREVIEW_DEVELOPMENT_WINDOW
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
