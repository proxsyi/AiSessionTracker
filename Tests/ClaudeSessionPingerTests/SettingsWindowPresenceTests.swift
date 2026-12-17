import AppKit
import GPTTrackerFeature
import TrackerDesignSystem
import XCTest
@testable import CombinedSessionTracker

@MainActor
final class SettingsWindowPresenceTests: XCTestCase {
    func testTerminalSettingsOnlyOfferClaudeCodexAndSystem() {
        XCTAssertEqual(CombinedSettingsSection.available(terminalMetadataOnly: true), [.system, .claude, .codex])
        XCTAssertEqual(CombinedSettingsSection.available(terminalMetadataOnly: false), [.system, .claude, .codex, .chatGPT])
    }

    func testSettingsWindowStaysAboveNormalWindowsWhenMenuBarActivates() {
        let window = NSWindow()

        SettingsWindowController.configureWindowPresence(window)

        XCTAssertEqual(window.level, .floating)
        XCTAssertFalse(window.hidesOnDeactivate)
        XCTAssertTrue(window.collectionBehavior.contains(.auxiliary))
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenDisallowsTiling))
    }

    func testMenuSettingsActionClosesPopoverThenShowsTerminalSettings() async throws {
        _ = NSApplication.shared
        let suite = "TrackerSettingsPresentation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: temp) }
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false, fixtureOnly: true)
        let stats = StatsStore(fileURL: temp.appendingPathComponent("stats.json"))
        let appState = AppState(settings: settings, stats: stats, updatesEnabled: false,
            weeklyHistory: TrackerWeeklyHistoryStore(storageFolder: suite, fileURL: temp.appendingPathComponent("weekly.json")),
            terminalMetadataOnly: true, terminalMetadataDiagnostic: true)
        let controller = SettingsWindowController(settings: settings, stats: stats, appState: appState,
            gptFeature: GPTFeatureState(historyFileURL: temp.appendingPathComponent("gpt.json"),
                sideBySideOfflineMode: true, terminalMetadataOnly: true, terminalMetadataDiagnostic: true),
            selection: CombinedSelectionStore(terminalMetadataOnly: true),
            terminalPings: CombinedTerminalPingController(available: false))
        defer { appState.closeSettingsWindow?() }

        var didDismissPopover = false
        appState.requestClosePopover = {
            XCTAssertFalse(controller.isShowing)
            didDismissPopover = true
        }
        try XCTUnwrap(appState.requestShowSettings)()
        XCTAssertTrue(didDismissPopover)
        XCTAssertFalse(controller.isShowing)
        await withCheckedContinuation { nextTurn in
            DispatchQueue.main.async { nextTurn.resume() }
        }
        XCTAssertTrue(controller.isShowing)
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Settings" && $0.isVisible })
        XCTAssertGreaterThanOrEqual(window.contentLayoutRect.height, 420)
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
    }

    func testFocusIsRestoredOnlyForAnUnclickedMenuBarHover() {
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)

        XCTAssertTrue(SettingsWindowController.shouldRestoreFocusForMenuBarHover(
            mouseLocation: NSPoint(x: 960, y: 1078),
            pressedMouseButtons: 0,
            screenFrames: [screen]
        ))
        XCTAssertFalse(SettingsWindowController.shouldRestoreFocusForMenuBarHover(
            mouseLocation: NSPoint(x: 960, y: 900),
            pressedMouseButtons: 0,
            screenFrames: [screen]
        ))
        XCTAssertFalse(SettingsWindowController.shouldRestoreFocusForMenuBarHover(
            mouseLocation: NSPoint(x: 960, y: 1078),
            pressedMouseButtons: 1,
            screenFrames: [screen]
        ))
    }
}
