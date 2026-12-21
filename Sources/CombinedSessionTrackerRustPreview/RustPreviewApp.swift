import SwiftUI

@main
@MainActor
struct RustPreviewApp: App {
    @StateObject private var appModel = RustPreviewMenuBarFixtureModel.make()
    @Environment(\.openWindow) private var openWindow
    @AppStorage("commandIShortcutEnabled", store: RustPreviewIdentity.appPreferences) private var commandIShortcutEnabled = true

    var body: some Scene {
#if RUST_PREVIEW_DEVELOPMENT_WINDOW
        WindowGroup("Session Tracker Preview — Development Window", id: "session-tracker-preview-dashboard") {
            RustPreviewRootView(appModel: appModel)
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { RustPreviewSettingsWindow.shared.show(model: appModel) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appSettings) {
                Button("Open Tracker Menu") {
                    if let dashboard = NSApplication.shared.windows.first(where: { $0.title == "Session Tracker Preview — Development Window" }) {
                        if dashboard.isMiniaturized { dashboard.deminiaturize(nil) }
                        dashboard.makeKeyAndOrderFront(nil)
                    } else {
                        openWindow(id: "session-tracker-preview-dashboard")
                    }
                }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!commandIShortcutEnabled)
            }
        }
#endif

        MenuBarExtra {
            RustPreviewRootView(appModel: appModel)
        } label: {
            RustPreviewMenuBarLabel(model: appModel)
        }
        .menuBarExtraStyle(.window)
    }
}
