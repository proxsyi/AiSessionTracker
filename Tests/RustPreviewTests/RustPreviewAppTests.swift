import AppKit
import SwiftUI
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

final class RustPreviewAppTests: XCTestCase {
    func testSessionDisplayOptionsKeepLegacyVisibilityAndRoundTripIndependently() throws {
        func legacy(_ visible: Bool) throws -> AccountDisplaySettings {
            try JSONDecoder().decode(AccountDisplaySettings.self, from: Data(
                "{\"showSession\":true,\"showWeekly\":true,\"showNextSession\":\(visible)}".utf8
            ))
        }
        var visible = try legacy(true)
        XCTAssertTrue(visible.showNextPossible && visible.showNextScheduled)
        visible.showNextScheduled = false
        XCTAssertTrue(visible.showNextPossible)
        XCTAssertFalse(visible.showNextScheduled)
        XCTAssertEqual(try JSONDecoder().decode(AccountDisplaySettings.self,
                                                from: JSONEncoder().encode(visible)), visible)
        visible.showNextScheduled = true
        XCTAssertEqual(visible, try legacy(true))

        var hidden = try legacy(false)
        XCTAssertFalse(hidden.showNextPossible || hidden.showNextScheduled)
        hidden.showNextScheduled = true
        XCTAssertFalse(hidden.showNextPossible)
        XCTAssertTrue(hidden.showNextScheduled)
        hidden.showNextScheduled = false
        XCTAssertEqual(hidden, try legacy(false))
    }

    @MainActor
    func testPreviewUsageHistoryRemainsProjectLocal() {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let previewDataDirectory = projectRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("preview-data", isDirectory: true)
        let expectedHistory = previewDataDirectory.appendingPathComponent("gpt-usage-history.json")

        XCTAssertEqual(
            RustPreviewAppModel.defaultHistoryFileURL(sourceFilePath: #filePath).standardizedFileURL.path,
            expectedHistory.standardizedFileURL.path
        )
    }

    func testMenuBarEntryUsesExplicitPreviewIdentity() {
        XCTAssertEqual(RustPreviewIdentity.menuBarTitle, "Session Tracker (Rust Preview)")
        XCTAssertEqual(RustPreviewIdentity.menuBarSymbolName, "chart.bar.fill")
        XCTAssertEqual(RustPreviewIdentity.bundleIdentifier, "com.proxsyi.sessiontracker.rustpreview")
    }

    @MainActor
    func testMountedPopupFitsThreeWholeAccountsThenKeepsTheFourthBelowTheFold() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = project.appendingPathComponent(".build/test-fixtures/popup-fit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let storeFile = MultiAccountStoreFile(fileURL: fixture.appendingPathComponent("accounts.json"))
        let profiles = (1...4).map { index in
            MultiAccountProfile(id: "codex:fixture-\(index)", provider: .codex,
                                label: index == 3 ? String(repeating: "Long account label ", count: 8) : "Account \(index)",
                                email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn,
                                scheduleOwner: "fixture-\(index)", lastRefreshUnix: nil)
        }
        func store(_ indices: Range<Int>) -> MultiAccountStore {
            MultiAccountStore(schemaVersion: MultiAccountStore.currentSchemaVersion,
                              profiles: Array(profiles[indices]), selections: [], migratedProviders: [])
        }
        try storeFile.save(store(0..<2))
        let model = RustPreviewAppModel(multiAccountStoreFile: storeFile,
            accountDisplaySettings: .init(fileURL: fixture.appendingPathComponent("display.json")),
            allowsLiveSignIn: false)
        model.selectedProvider = .codex
        let layout = RustPreviewPanelLayout(isNative: true)
        var requested: [CGFloat] = []
        var heights: [CGFloat] = []
        layout.resize = { height in
            DispatchQueue.main.async {
                requested.append(height)
                layout.viewportHeight = height
            }
        }
        defer { layout.resize = nil }
        let hosted = NSHostingView(rootView: RustPreviewDashboardView(model: model, panelLayout: layout) { total, _ in
            heights.append(total)
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 800),
                              styleMask: [], backing: .buffered, defer: false)
        window.contentView = hosted
        defer { window.orderOut(nil); window.contentView = nil }
        func wait(_ predicate: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(3)
            while !predicate(), ContinuousClock.now < deadline {
                hosted.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        await wait { !requested.isEmpty }
        let two = try XCTUnwrap(requested.last)
        try storeFile.save(store(0..<3))
        model.reloadMultiAccountStore()
        await wait { requested.last.map { $0 > two } == true }
        let three = try XCTUnwrap(requested.last)
        XCTAssertGreaterThan(three, two + 50)
        XCTAssertGreaterThan(three, 280, "Three measured cards can exceed the former fixed cap")
        await wait { heights.last.map { $0 > three } == true }
        let chrome = try XCTUnwrap(heights.last) - three
        XCTAssertGreaterThan(chrome, 60, "Title, provider tabs, and footer remain outside scrolling")
        let measurements = requested.count

        try storeFile.save(store(0..<4))
        model.reloadMultiAccountStore()
        await wait { requested.count > measurements }
        XCTAssertGreaterThan(requested.count, measurements, "The view remeasured the fourth card")
        XCTAssertEqual(try XCTUnwrap(requested.last), three, accuracy: 1,
                       "Adding card four must not make the visible account area taller")
        XCTAssertEqual(RustPreviewStatusItemController.fittedViewport(three, availableHeight: three + chrome - 40,
                                                                     chromeHeight: chrome), three - 44, accuracy: 1)
    }

    @MainActor
    func testDashboardStacksProfilesWithoutInventingUsageOrLegacyOptions() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureDirectory = projectRoot.appendingPathComponent(
            ".build/test-fixtures/rust-preview-dashboard-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }

        let storeFile = MultiAccountStoreFile(fileURL: fixtureDirectory.appendingPathComponent("accounts.json"))
        let profiles = [
            MultiAccountProfile(
                id: "claude:first", provider: .claude, label: "Claude preview one",
                email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .stub,
                scheduleOwner: "claude-first-schedule", lastRefreshUnix: nil
            ),
            MultiAccountProfile(
                id: "codex:first", provider: .codex, label: "Codex preview one",
                email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .stub,
                scheduleOwner: "codex-first-schedule", lastRefreshUnix: nil
            ),
            MultiAccountProfile(
                id: "codex:second", provider: .codex, label: "Codex preview two",
                email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .stub,
                scheduleOwner: "codex-second-schedule", lastRefreshUnix: nil
            )
        ]
        try storeFile.save(MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: profiles,
            selections: [],
            migratedProviders: []
        ))
        let preferencesFile = fixtureDirectory.appendingPathComponent("account-display-settings.json")
        let preferences = RustPreviewAccountDisplaySettingsModel(fileURL: preferencesFile)
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            accountDisplaySettings: preferences,
            allowsLiveSignIn: false
        )
        let appeared = expectation(description: "fixture dashboard mounted")
        let rootView = RustPreviewRootView(appModel: model)
            .onAppear { appeared.fulfill() }
        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720),
            styleMask: [], backing: .buffered, defer: false
        )
        window.contentView = host
        let previousActivationPolicy = NSApplication.shared.activationPolicy()
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            _ = NSApplication.shared.setActivationPolicy(previousActivationPolicy)
        }
        enableEnhancedAccessibilityForCurrentProcess()

        await fulfillment(of: [appeared], timeout: 5)

        XCTAssertEqual(PreviewProvider.allCases.map(\.rawValue), ["Claude", "Codex"])
        let accessibility = accessibilityDescription(of: host)
        XCTAssertFalse(accessibility.contains("Fresh Rust readings"), accessibility)
        XCTAssertFalse(accessibility.contains("Stale Rust readings"), accessibility)
        XCTAssertFalse(accessibility.contains("Migrate legacy single-account settings"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-provider-tab-codex"), accessibility)
        XCTAssertFalse(accessibility.contains("ChatGPT"), accessibility)
        XCTAssertFalse(accessibility.contains("rust-preview-provider-tab-chatgpt"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-provider-card-codex"), accessibility)

        XCTAssertFalse(accessibility.contains("rust-preview-provider-card-claude"), accessibility)
        XCTAssertFalse(accessibility.contains("rust-preview-dashboard-account-row-claude:first"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-dashboard-account-row-codex:first"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-dashboard-account-row-codex:second"), accessibility)
        let firstAccount = try XCTUnwrap(accessibility.range(of: "rust-preview-dashboard-account-row-codex:first"))
        let secondAccount = try XCTUnwrap(accessibility.range(of: "rust-preview-dashboard-account-row-codex:second"))
        XCTAssertLessThan(firstAccount.lowerBound, secondAccount.lowerBound, accessibility)
        XCTAssertTrue(accessibility.contains("Usage unavailable"), accessibility)
        XCTAssertFalse(accessibility.contains("%"), accessibility)

        XCTAssertEqual(preferences.scope(forProfileID: "codex:second"), .shared)
        preferences.setScope(.custom, for: profiles[2])
        preferences.setCustomSettings(
            AccountDisplaySettings(showSession: false, showWeekly: true, showNextSession: false),
            forProfileID: "codex:second"
        )
        let reopenedPreferences = RustPreviewAccountDisplaySettingsModel(fileURL: preferencesFile)
        XCTAssertEqual(reopenedPreferences.scope(forProfileID: "codex:second"), .custom)
        XCTAssertEqual(
            reopenedPreferences.displaySettings(for: profiles[2]),
            AccountDisplaySettings(showSession: false, showWeekly: true, showNextSession: false)
        )
    }

    @MainActor
    func testSettingsShowsBothProvidersAndAccountDisplayScopeControls() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureDirectory = projectRoot.appendingPathComponent(
            ".build/test-fixtures/rust-preview-settings-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }

        let storeFile = MultiAccountStoreFile(fileURL: fixtureDirectory.appendingPathComponent("accounts.json"))
        let fixtureStore = MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [
                MultiAccountProfile(
                    id: "claude:preserve", provider: .claude, label: "Claude fixture account",
                    email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
                    scheduleOwner: "claude-schedule", lastRefreshUnix: nil
                ),
                MultiAccountProfile(
                    id: "codex:fixture", provider: .codex, label: "Codex fixture account",
                    email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
                    scheduleOwner: "codex-schedule", lastRefreshUnix: nil
                ),
                MultiAccountProfile(
                    id: "codex:secondary", provider: .codex, label: "Codex secondary account",
                    email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
                    scheduleOwner: "codex-secondary-schedule", lastRefreshUnix: nil
                )
            ],
            selections: [],
            migratedProviders: []
        )
        try storeFile.save(fixtureStore)
        let preferences = RustPreviewAccountDisplaySettingsModel(
            fileURL: fixtureDirectory.appendingPathComponent("account-display-settings.json")
        )
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            accountDisplaySettings: preferences,
            allowsLiveSignIn: false
        )

        XCTAssertTrue(model.settingsFeature.settings.fixtureOnly)
        XCTAssertFalse(model.settingsFeature.codexDeviceLoginAllowed)
        XCTAssertFalse(model.allowsLiveSignIn)

        let appeared = expectation(description: "fixture-only account Settings mounted")
        let rootView = RustPreviewSettingsView(model: model)
            .onAppear { appeared.fulfill() }
        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 760),
            styleMask: [], backing: .buffered, defer: false
        )
        window.contentView = host
        let previousActivationPolicy = NSApplication.shared.activationPolicy()
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            _ = NSApplication.shared.setActivationPolicy(previousActivationPolicy)
        }
        enableEnhancedAccessibilityForCurrentProcess()

        await fulfillment(of: [appeared], timeout: 5)

        XCTAssertFalse(window.isVisible, "The mounted test window must stay hidden.")
        XCTAssertFalse(NSApplication.shared.windows.contains(where: \.isVisible))
        let claude = accessibilityDescription(of: host)
        XCTAssertTrue(claude.contains("rust-preview-claude-multi-account-section"), claude)
        XCTAssertTrue(claude.contains("rust-preview-settings-service-codex"), claude)
        XCTAssertTrue(claude.contains("Claude fixture account"), claude)
        XCTAssertTrue(claude.contains("rust-preview-account-name-claude:preserve"), claude)
        XCTAssertFalse(claude.contains("rust-preview-codex-multi-account-section"), claude)
        XCTAssertTrue(pressAccessibilityButton("rust-preview-settings-service-codex", in: host))
        let deadline = ContinuousClock.now + .seconds(3)
        var codex = ""
        repeat {
            host.layoutSubtreeIfNeeded()
            codex = accessibilityDescription(of: host)
            if codex.contains("rust-preview-codex-multi-account-section") { break }
            await Task.yield()
        } while ContinuousClock.now < deadline
        XCTAssertTrue(codex.contains("rust-preview-codex-multi-account-section"), codex)
        XCTAssertTrue(codex.contains("Codex fixture account"), codex)
        XCTAssertTrue(codex.contains("Codex secondary account"), codex)
        XCTAssertTrue(codex.contains("rust-preview-account-settings-scope-codex:secondary"), codex)
        for accessibility in [claude, codex] {
            for label in ["Shared display settings", "Show Session", "Show Weekly", "Show Next Session"] {
                XCTAssertTrue(accessibility.contains(label), accessibility)
            }
            for unwanted in ["ChatGPT", "App browser cookies", "Access token", "Live sign-in is disabled in this fixture-only menu-bar preview."] {
                XCTAssertFalse(accessibility.contains(unwanted), accessibility)
            }
        }
        XCTAssertEqual(model.multiAccountStore.profiles(for: .claude).first?.id, "claude:preserve")
    }

    /// Opt-in documentation export; uses an empty temporary profile registry.
    @MainActor
    func testExportDocumentationScreenshots() async throws {
        guard let destination = ProcessInfo.processInfo.environment["TRACKER_DOC_SCREENSHOTS"] else {
            throw XCTSkip("Only used when refreshing the README screenshots.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let export = URL(fileURLWithPath: destination, isDirectory: true)
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        let model = RustPreviewAppModel(
            multiAccountStoreFile: MultiAccountStoreFile(fileURL: root.appendingPathComponent("accounts.json")),
            accountDisplaySettings: RustPreviewAccountDisplaySettingsModel(fileURL: root.appendingPathComponent("display.json")),
            allowsLiveSignIn: true
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: RustPreviewSettingsView(model: model).preferredColorScheme(.dark))
        window.contentView = host
        window.setContentSize(NSSize(width: 500, height: 700))
        window.center()
        window.orderFront(nil)
        enableEnhancedAccessibilityForCurrentProcess()
        func capture(_ name: String, _ arrows: [(String, CGPoint, CGPoint)]) throws {
            let overlay = DocumentationCallouts(frame: host.bounds, arrows: arrows)
            host.addSubview(overlay, positioned: .above, relativeTo: nil)
            overlay.displayIfNeeded()
            host.displayIfNeeded()
            defer { overlay.removeFromSuperview() }
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), export.appendingPathComponent(name).path]
            try capture.run()
            capture.waitUntilExit()
            XCTAssertEqual(capture.terminationStatus, 0)
        }
        func scrollContents(toBottom bottom: Bool) throws {
            func findScroll(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap(findScroll).first
            }
            let scroll = try XCTUnwrap(findScroll(host))
            let document = try XCTUnwrap(scroll.documentView)
            let maxY = max(0, document.bounds.height - scroll.contentView.bounds.height)
            let point = NSPoint(x: 0, y: bottom == document.isFlipped ? maxY : 0)
            scroll.contentView.scroll(to: point)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        try await Task.sleep(for: .milliseconds(400))
        try capture("session-pinger-settings.png", [
            ("1", CGPoint(x: 155, y: 222), CGPoint(x: 113, y: 222)),
            ("2", CGPoint(x: 397, y: 251), CGPoint(x: 432, y: 284)),
            ("3", CGPoint(x: 316, y: 388), CGPoint(x: 291, y: 423)),
            ("4", CGPoint(x: 383, y: 632), CGPoint(x: 425, y: 661))
        ])
        XCTAssertTrue(pressAccessibilityButton("rust-preview-settings-menu-bar", in: host))
        try await Task.sleep(for: .milliseconds(400))
        try capture("menu-bar-settings.png", [
            ("1", CGPoint(x: 369, y: 29), CGPoint(x: 406, y: 29)),
            ("2", CGPoint(x: 201, y: 266), CGPoint(x: 176, y: 282)),
            ("3", CGPoint(x: 205, y: 333), CGPoint(x: 174, y: 315))
        ])
        XCTAssertTrue(pressAccessibilityButton("Done", in: host, alsoMatchLabel: true))
        try await Task.sleep(for: .milliseconds(250))
        try scrollContents(toBottom: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(accessibilityDescription(of: host).contains("Add Profile"))
        try capture("connect-account.png", [
            ("1", CGPoint(x: 271, y: 60), CGPoint(x: 239, y: 43)),
            ("2", CGPoint(x: 179, y: 591), CGPoint(x: 139, y: 594))
        ])
        XCTAssertTrue(pressAccessibilityButton("Alerts", in: host, alsoMatchLabel: true))
        try await Task.sleep(for: .milliseconds(400))
        try scrollContents(toBottom: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(accessibilityDescription(of: host).contains("Enable notifications"))
        try capture("alert-settings.png", [
            ("1", CGPoint(x: 392, y: 177), CGPoint(x: 427, y: 183)),
            ("2", CGPoint(x: 390, y: 337), CGPoint(x: 350, y: 348)),
            ("3", CGPoint(x: 391, y: 492), CGPoint(x: 427, y: 497))
        ])
    }

    @MainActor
    private func enableEnhancedAccessibilityForCurrentProcess() {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(
            selector,
            with: NSNumber(value: true),
            with: "AXEnhancedUserInterface"
        )
    }

    private func pressAccessibilityButton(_ identifier: String, in root: Any, alsoMatchLabel: Bool = false) -> Bool {
        var visited = Set<ObjectIdentifier>()
        func walk(_ value: Any) -> Bool {
            guard let object = value as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return false }
            let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
            let pressSelector = NSSelectorFromString("accessibilityPerformPress")
            let matchesIdentifier = object.responds(to: identifierSelector) &&
                object.perform(identifierSelector)?.takeUnretainedValue() as? String == identifier
            let matchesLabel = alsoMatchLabel && ["accessibilityLabel", "accessibilityTitle"].contains { attribute in
                let selector = NSSelectorFromString(attribute)
                return object.responds(to: selector) &&
                    object.perform(selector)?.takeUnretainedValue() as? String == identifier
            }
            if matchesIdentifier || matchesLabel,
               object.responds(to: pressSelector), let implementation = object.method(for: pressSelector) {
                typealias Press = @convention(c) (AnyObject, Selector) -> Bool
                return unsafeBitCast(implementation, to: Press.self)(object, pressSelector)
            }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let values = object.perform(children)?.takeUnretainedValue() as? [Any] {
                return values.contains(where: walk)
            }
            return false
        }
        return walk(root)
    }

    private func accessibilityDescription(of root: Any) -> String {
        var visited = Set<ObjectIdentifier>()

        func collect(_ value: Any, depth: Int) -> [String] {
            guard depth < 40, let object = value as? NSObject else { return [] }
            let identity = ObjectIdentifier(object)
            guard visited.insert(identity).inserted else { return [] }

            var values: [String] = []
            for name in ["accessibilityIdentifier", "accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
                let selector = NSSelectorFromString(name)
                if object.responds(to: selector),
                   let result = object.perform(selector)?.takeUnretainedValue() {
                    values.append(String(describing: result))
                }
            }

            let childrenSelector = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: childrenSelector),
               let children = object.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
                for child in children { values.append(contentsOf: collect(child, depth: depth + 1)) }
            }
            return values
        }

        return collect(root, depth: 0).joined(separator: "\n")
    }
}

/// On-screen labels for the opt-in README captures. The live views underneath
/// stay unchanged, and no user storage or desktop pixels are captured.
@MainActor
private final class DocumentationCallouts: NSView {
    private let arrows: [(String, CGPoint, CGPoint)]
    override var isFlipped: Bool { true }

    init(frame: NSRect, arrows: [(String, CGPoint, CGPoint)]) {
        self.arrows = arrows
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let ink = NSColor(srgbRed: 0.56, green: 0.95, blue: 0.88, alpha: 1)
        let dark = NSColor(srgbRed: 0.07, green: 0.15, blue: 0.16, alpha: 1)
        for (number, start, end) in arrows {
            let angle = atan2(end.y - start.y, end.x - start.x)
            let path = NSBezierPath()
            path.move(to: start)
            path.line(to: end)
            for direction in [-0.54, 0.54] {
                path.move(to: end)
                path.line(to: CGPoint(x: end.x - 9 * cos(angle + direction),
                                      y: end.y - 9 * sin(angle + direction)))
            }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            dark.setStroke()
            path.lineWidth = 5
            path.stroke()
            ink.setStroke()
            path.lineWidth = 2.5
            path.stroke()
            let badge = NSBezierPath(ovalIn: NSRect(x: start.x - 11, y: start.y - 11, width: 22, height: 22))
            ink.setFill()
            badge.fill()
            dark.setStroke()
            badge.lineWidth = 1
            badge.stroke()
            let label = NSAttributedString(string: number, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold), .foregroundColor: dark
            ])
            let size = label.size()
            label.draw(at: CGPoint(x: start.x - size.width / 2, y: start.y - size.height / 2))
        }
    }
}
