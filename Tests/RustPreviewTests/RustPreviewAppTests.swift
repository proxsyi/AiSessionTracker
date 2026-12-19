import AppKit
import SwiftUI
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

final class RustPreviewAppTests: XCTestCase {
    @MainActor
    func testPreviewPersistentStateFilesResolveInsideProjectBuildDirectory() {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let previewDataDirectory = projectRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("preview-data", isDirectory: true)
        let expectedStore = previewDataDirectory.appendingPathComponent("multi-account-store.v1.json")
        let expectedHistory = previewDataDirectory.appendingPathComponent("gpt-usage-history.json")

        XCTAssertEqual(
            MultiAccountStoreFile.defaultFileURL(sourceFilePath: #filePath).standardizedFileURL.path,
            expectedStore.standardizedFileURL.path
        )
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
    func testCodexSettingsShowsOnlyCodexProfilesInTheExistingSettingsShell() async throws {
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
        let model = RustPreviewAppModel(multiAccountStoreFile: storeFile)

        XCTAssertTrue(model.settingsFeature.settings.fixtureOnly)
        XCTAssertFalse(model.settingsFeature.codexDeviceLoginAllowed)

        let appeared = expectation(description: "fixture-only Codex Settings mounted")
        let rootView = RustPreviewSettingsView(model: model)
            .onAppear { appeared.fulfill() }
        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 640),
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
        XCTAssertTrue(accessibility.contains("rust-preview-codex-multi-account-section"), accessibility)
        XCTAssertTrue(accessibility.contains("Codex fixture account"), accessibility)
        XCTAssertTrue(accessibility.contains("Codex secondary account"), accessibility)
        XCTAssertTrue(accessibility.contains("Move Codex secondary account up"), accessibility)
        XCTAssertTrue(accessibility.contains("Move Codex fixture account down"), accessibility)
        XCTAssertFalse(accessibility.contains("Claude fixture account"), accessibility)
        XCTAssertTrue(accessibility.contains("Log in with Codex"), accessibility)
        XCTAssertTrue(accessibility.contains("Fixture-only preview · sign-in disabled"), accessibility)
        XCTAssertFalse(accessibility.contains("Log in with ChatGPT"), accessibility)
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
