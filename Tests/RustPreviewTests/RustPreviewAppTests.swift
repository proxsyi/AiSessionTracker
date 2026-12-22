import AppKit
import SwiftUI
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

final class RustPreviewAppTests: XCTestCase {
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
        func capture(_ name: String) throws {
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), export.appendingPathComponent(name).path]
            try capture.run()
            capture.waitUntilExit()
            XCTAssertEqual(capture.terminationStatus, 0)
        }
        try await Task.sleep(for: .milliseconds(400))
        try capture("session-pinger-settings.png")
        XCTAssertTrue(pressAccessibilityButton("rust-preview-settings-menu-bar", in: host))
        try await Task.sleep(for: .milliseconds(400))
        try capture("menu-bar-settings.png")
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

    private func pressAccessibilityButton(_ identifier: String, in root: Any) -> Bool {
        var visited = Set<ObjectIdentifier>()
        func walk(_ value: Any) -> Bool {
            guard let object = value as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { return false }
            let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
            let pressSelector = NSSelectorFromString("accessibilityPerformPress")
            if object.responds(to: identifierSelector),
               object.perform(identifierSelector)?.takeUnretainedValue() as? String == identifier,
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
