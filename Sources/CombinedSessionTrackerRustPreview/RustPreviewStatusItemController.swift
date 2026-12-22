import AppKit
import Combine
import SwiftUI

@MainActor
final class RustPreviewPanelLayout: ObservableObject {
    let isNative: Bool
    @Published var viewportHeight: CGFloat = 104
    var resize: ((CGFloat) -> Void)?

    init(isNative: Bool) { self.isNative = isNative }

    func requestViewport(_ height: CGFloat) { resize?(height) }
}

private final class RustPreviewAnchoredPanel: NSPanel {
    var didEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { didEscape?() }
}

/// Own the outer frame so its upper edge never moves. The native frame and
/// the SwiftUI viewport advance from the same animation, not competing ones.
@MainActor
final class RustPreviewStatusItemController: NSObject, ObservableObject {
    private let width: CGFloat = 360
    private let layout = RustPreviewPanelLayout(isNative: true)
    private var statusItem: NSStatusItem?
    private var panel: RustPreviewAnchoredPanel?
    private var observers = Set<AnyCancellable>()
    private var monitors: [Any] = []
    private var dismissGeneration = UUID()
    private var resizeTask: Task<Void, Never>?
    private weak var model: RustPreviewAppModel?
    private var anchor: NSPoint?
    private var chromeHeight: CGFloat = 130
    private var targetHeight: CGFloat = 104

    func install(model: RustPreviewAppModel) -> Bool {
        guard statusItem == nil else { return false }
        self.model = model
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(didPressStatusItem)
        item.button?.imagePosition = .imageOnly

        let panel = RustPreviewAnchoredPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: chromeHeight + layout.viewportHeight),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = "Session Tracker Menu"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.didEscape = { [weak self] in self?.close() }

        let material = NSVisualEffectView()
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 12
        material.layer?.masksToBounds = true
        material.layer?.borderWidth = 0.5
        material.layer?.borderColor = NSColor.separatorColor.cgColor

        let hosted = NSHostingView(rootView: RustPreviewDashboardView(model: model, panelLayout: layout) { [weak self] total, viewport in
            self?.measureChrome(total: total, viewport: viewport)
        })
        hosted.sizingOptions = []
        hosted.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(hosted)
        NSLayoutConstraint.activate([
            hosted.topAnchor.constraint(equalTo: material.topAnchor),
            hosted.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            hosted.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            hosted.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        panel.contentView = material
        self.panel = panel
        layout.resize = { [weak self] requested in
            DispatchQueue.main.async { self?.resize(to: requested) }
        }
        updateButton()

        model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateButton() }
        }.store(in: &observers)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &observers)
        return true
    }

    @objc private func didPressStatusItem() { toggle() }

    func toggle() {
        guard let panel, let button = statusItem?.button, let window = button.window else { return }
        if panel.isVisible { close(); return }
        let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let x = max(visible.minX + 4, min(buttonRect.midX - width / 2, visible.maxX - width - 4))
        anchor = NSPoint(x: x, y: min(buttonRect.minY - 3, visible.maxY - 3))
        model?.reloadMultiAccountStore()
        draw(height: layout.viewportHeight)
        panel.makeKeyAndOrderFront(nil)
        addDismissMonitors()
    }

    private func close() {
        dismissGeneration = UUID()
        resizeTask?.cancel()
        layout.viewportHeight = targetHeight
        panel?.orderOut(nil)
        anchor = nil
        for token in monitors { NSEvent.removeMonitor(token) }
        monitors.removeAll()
    }

    private func addDismissMonitors() {
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let generation = dismissGeneration
        if let token = NSEvent.addLocalMonitorForEvents(matching: buttons, handler: { [weak self] event in
            if let self, event.window !== self.panel, event.window !== self.statusItem?.button?.window {
                let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                self.dismissIfOutside(at: point, generation: generation)
            }
            return event
        }) { monitors.append(token) }
        if let token = NSEvent.addGlobalMonitorForEvents(matching: buttons, handler: { [weak self] event in
            // Global mouse events have no associated window: the point is
            // already in AppKit screen coordinates. Capture it before hopping.
            let point = event.locationInWindow
            Task { @MainActor in self?.dismissIfOutside(at: point, generation: generation) }
        }) { monitors.append(token) }
    }

    private func dismissIfOutside(at point: NSPoint, generation: UUID) {
        guard generation == dismissGeneration, let panel, panel.isVisible else { return }
        let buttonFrame = statusItem?.button.flatMap { button in
            button.window?.convertToScreen(button.convert(button.bounds, to: nil))
        }
        // Some status-item clicks arrive without the button's NSWindow,
        // including via the global monitor. Leave those to the button's
        // action on mouse-up instead of closing and then reopening the panel.
        if Self.shouldDismiss(at: point, panelFrame: panel.frame, buttonFrame: buttonFrame) { close() }
    }

    nonisolated static func shouldDismiss(at point: NSPoint, panelFrame: NSRect, buttonFrame: NSRect?) -> Bool {
        !panelFrame.contains(point) && buttonFrame?.contains(point) != true
    }

    private func measureChrome(total: CGFloat, viewport: CGFloat) {
        let height = total - viewport
        guard (60...180).contains(height), abs(chromeHeight - height) >= 1 else { return }
        chromeHeight = height
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.draw(height: self.layout.viewportHeight)
        }
    }

    private func draw(height: CGFloat) {
        if let panel, let anchor {
            let total = chromeHeight + height
            panel.setFrame(NSRect(x: anchor.x, y: anchor.y - total, width: width, height: total),
                           display: true, animate: false)
        }
        if layout.viewportHeight != height { layout.viewportHeight = height }
    }

    private func resize(to requested: CGFloat) {
        guard requested.isFinite, (20...280).contains(requested), abs(targetHeight - requested) >= 1 else { return }
        targetHeight = requested
        resizeTask?.cancel()
        let start = layout.viewportHeight
        guard panel?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            draw(height: requested)
            return
        }
        resizeTask = Task { @MainActor [weak self] in
            let startTime = ProcessInfo.processInfo.systemUptime
            let duration = 0.24
            while !Task.isCancelled {
                guard let self else { return }
                let t = min((ProcessInfo.processInfo.systemUptime - startTime) / duration, 1)
                let eased = t * t * (3 - 2 * t)
                self.draw(height: start + (requested - start) * eased)
                if t >= 1 { return }
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
        }
    }

    private func updateButton() {
        guard let model, let button = statusItem?.button else { return }
        let presentation = RustPreviewMenuBarLabel.presentation(model: model, preferences: RustPreviewIdentity.appPreferences)
        button.image = presentation.image
        button.toolTip = presentation.accessibilityLabel
        button.setAccessibilityLabel(presentation.accessibilityLabel)
    }
}
