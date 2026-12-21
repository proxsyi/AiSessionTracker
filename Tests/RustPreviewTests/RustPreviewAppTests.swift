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
        let accessibility = accessibilityDescription(of: host)
        XCTAssertTrue(accessibility.contains("rust-preview-claude-multi-account-section"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-codex-multi-account-section"), accessibility)
        XCTAssertTrue(accessibility.contains("Claude fixture account"), accessibility)
        XCTAssertTrue(accessibility.contains("Codex fixture account"), accessibility)
        XCTAssertTrue(accessibility.contains("Codex secondary account"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-account-name-claude:preserve"), accessibility)
        XCTAssertTrue(accessibility.contains("rust-preview-account-settings-scope-codex:secondary"), accessibility)
        XCTAssertTrue(accessibility.contains("Shared display settings"), accessibility)
        XCTAssertTrue(accessibility.contains("Show session · 5h"), accessibility)
        XCTAssertTrue(accessibility.contains("Show weekly · 7d"), accessibility)
        XCTAssertTrue(accessibility.contains("Show next session"), accessibility)
        XCTAssertTrue(accessibility.contains("Live sign-in is disabled in this fixture-only menu-bar preview."), accessibility)
        XCTAssertTrue(accessibility.contains("Log in with Claude and Codex"), accessibility)
        XCTAssertTrue(accessibility.contains("Fixture-only preview · sign-in disabled"), accessibility)
        XCTAssertFalse(accessibility.contains("ChatGPT"), accessibility)
        XCTAssertFalse(accessibility.contains("Keys"), accessibility)
        XCTAssertFalse(accessibility.contains("App browser cookies"), accessibility)
        XCTAssertFalse(accessibility.contains("Access token"), accessibility)
        XCTAssertEqual(model.multiAccountStore.profiles(for: .claude).first?.id, "claude:preserve")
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
