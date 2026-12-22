import AppKit
import SwiftUI

/// Settings only appears when invoked explicitly from the menu-bar app.
@MainActor
final class RustPreviewSettingsWindow: NSObject, NSWindowDelegate {
    static let shared = RustPreviewSettingsWindow()

    private var controller: NSWindowController?

    /// Compare actual event ownership, never the title or screen bounds.
    func owns(_ window: NSWindow?) -> Bool {
        guard let settings = controller?.window else { return false }
        return window === settings
    }

    func close() { controller?.window?.close() }

    func windowWillClose(_ notification: Notification) { controller = nil }

    func show(model: RustPreviewAppModel) {
        // Let SwiftUI finish handling the menu-bar click before taking focus.
        DispatchQueue.main.async { [self] in
            if controller == nil {
                let content = NSHostingController(rootView: RustPreviewSettingsView(model: model))
                let window = NSWindow(contentViewController: content)
                window.title = "Ai Session Tracker Settings"
                window.identifier = NSUserInterfaceItemIdentifier("rust-preview-settings")
                window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                window.isReleasedWhenClosed = false
                window.isRestorable = false
                window.delegate = self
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
