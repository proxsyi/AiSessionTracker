import XCTest
import TrackerDesignSystem
@testable import GPTTrackerFeature

final class TerminalCodexObservabilityTests: XCTestCase {
    @MainActor
    func testCodexHistoryRequiresItsOwnOptInAndIgnoresDiagnostics() async throws {
        let name = "terminal-codex-observation-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            prefs.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = SettingsStore(defaultsOverride: prefs, usesKeychain: false)
        let history = UsageHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        func makeApp(diagnostic: Bool) -> AppState {
            AppState(settings: settings, history: history, updatesEnabled: false,
                     scheduleRefreshes: false, terminalMetadataOnly: true, terminalMetadataDiagnostic: diagnostic,
                     terminalObservabilityDefaults: prefs, notificationPermissionEnabled: false)
        }
        let now = Date()
        let track = GPTUsageTrack(id: "codex-primary", scope: .codex, title: "Codex weekly",
            usedPercent: 42, remaining: nil, limit: nil, resetsAt: now.addingTimeInterval(86400),
            windowSeconds: 604800, isBlocked: false, modelSlug: nil)
        let usage = GPTUsage(tracks: [track], blockedFeatures: [], planType: nil, fetchedAt: now)
        let state = makeApp(diagnostic: false)
        state.processTerminalObservation(usage)
        XCTAssertTrue(history.points(for: "codex-weekly", since: .distantPast).isEmpty)
        prefs.set(true, forKey: TrackerTerminalPreferences.claudeHistory)
        state.processTerminalObservation(usage)
        XCTAssertTrue(history.points(for: "codex-weekly", since: .distantPast).isEmpty)
        prefs.set(true, forKey: TrackerTerminalPreferences.codexHistory)
        makeApp(diagnostic: true).processTerminalObservation(usage)
        XCTAssertTrue(history.points(for: "codex-weekly", since: .distantPast).isEmpty)
        state.processTerminalObservation(usage)
        XCTAssertEqual(history.points(for: "codex-weekly", since: .distantPast).first?.percent, 42)
    }
}
