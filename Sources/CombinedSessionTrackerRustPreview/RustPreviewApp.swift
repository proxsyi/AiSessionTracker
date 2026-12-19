import SwiftUI

@main
@MainActor
struct RustPreviewApp: App {
    @StateObject private var appModel = RustPreviewAppModel()

    var body: some Scene {
        MenuBarExtra(RustPreviewIdentity.menuBarTitle, systemImage: RustPreviewIdentity.menuBarSymbolName) {
            RustPreviewRootView(appModel: appModel)
        }
        .menuBarExtraStyle(.window)

        Settings {
            RustPreviewSettingsView(model: appModel)
        }
    }
}
