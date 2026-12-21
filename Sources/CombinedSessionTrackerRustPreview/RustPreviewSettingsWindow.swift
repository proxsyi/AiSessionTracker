import AppKit
import SwiftUI

/// Own the exact preview window instead of relying on SettingsLink to
/// activate a menu-bar-only app. The installed app does not use this target.
@MainActor
final class RustPreviewSettingsWindow {
    static let shared = RustPreviewSettingsWindow()

    private var controller: NSWindowController?

    func close() { controller?.window?.close() }

    func show(model: RustPreviewAppModel) {
        // Let SwiftUI finish handling the menu-bar click before taking focus.
        DispatchQueue.main.async { [self] in
            if controller == nil {
                let content = NSHostingController(rootView: RustPreviewSettingsView(model: model))
                let window = NSWindow(contentViewController: content)
                window.title = "Session Tracker Settings"
                window.identifier = NSUserInterfaceItemIdentifier("rust-preview-settings")
                window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                window.isReleasedWhenClosed = false
                window.setContentSize(NSSize(width: 500, height: 700))
                window.center()
                controller = NSWindowController(window: window)
                model.settingsFeature.configureWindowActions(
                    close: { [weak window] in window?.close() },
                    togglePopover: {}
                )
            }

            guard let window = controller?.window else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }
}
