import SwiftUI

@main
struct RustPreviewApp: App {
    var body: some Scene {
        WindowGroup(RustPreviewIdentity.windowTitle) {
            RustPreviewRootView()
        }
        .windowResizability(.contentSize)
    }
}
