import XCTest
import TrackerDesignSystem
@testable import CombinedSessionTracker

final class TerminalObservabilityTests: XCTestCase {
    @MainActor
    func testClaudeHistoryRequiresExplicitTerminalOptIn() async throws {
        let name = "terminal-claude-observation-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            prefs.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = SettingsStore(defaultsOverride: prefs, usesKeychain: false, fixtureOnly: true)
        let store = TrackerWeeklyHistoryStore(storageFolder: name, fileURL: dir.appendingPathComponent("weekly.json"))
        let app = AppState(settings: settings, stats: StatsStore(fileURL: dir.appendingPathComponent("stats.json")),
            updatesEnabled: false, weeklyHistory: store, notificationHandler: { _, _, _ in XCTFail("Unexpected alert") },
            terminalMetadataOnly: true, terminalObservabilityDefaults: prefs)
        let now = Date()
        let usage = ClaudeUsage(planType: nil, sessionPercent: 20, sessionResetsAt: now.addingTimeInterval(3600),
            weeklyPercent: 50, weeklyResetsAt: now.addingTimeInterval(86400), fetchedAt: now)
        XCTAssertFalse(TrackerTerminalPreferences.alertsEnabled(for: .claude, defaults: prefs))
        app.processTerminalObservation(usage)
        XCTAssertTrue(store.points(for: "claude-weekly", since: .distantPast).isEmpty)
        prefs.set(true, forKey: TrackerTerminalPreferences.codexHistory)
        app.processTerminalObservation(usage)
        XCTAssertTrue(store.points(for: "claude-weekly", since: .distantPast).isEmpty)
        prefs.set(true, forKey: TrackerTerminalPreferences.claudeHistory)
        app.processTerminalObservation(usage)
        XCTAssertEqual(store.points(for: "claude-weekly", since: .distantPast).first?.percent, 50)
    }

    @MainActor
    func testClaudeAlertsBaselineAndNotifyOnlyOnCrossing() async throws {
        let name = "terminal-claude-alerts-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            prefs.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = SettingsStore(defaultsOverride: prefs, usesKeychain: false, fixtureOnly: true)
        settings.weeklyUsageThresholds = [60]
        settings.sessionUsageThresholds = []
        let store = TrackerWeeklyHistoryStore(storageFolder: name, fileURL: dir.appendingPathComponent("weekly.json"))
        var events: [String] = []
        let app = AppState(settings: settings, stats: StatsStore(fileURL: dir.appendingPathComponent("stats.json")),
            updatesEnabled: false, weeklyHistory: store, notificationHandler: { event, _, _ in events.append(event) },
            terminalMetadataOnly: true, terminalObservabilityDefaults: prefs)
        let now = Date()
        func sample(_ percent: Int) -> ClaudeUsage {
            ClaudeUsage(planType: nil, sessionPercent: 20, sessionResetsAt: now.addingTimeInterval(3600),
                weeklyPercent: percent, weeklyResetsAt: now.addingTimeInterval(86400), fetchedAt: now)
        }
        app.processTerminalObservation(sample(90))
        XCTAssertTrue(events.isEmpty)
        prefs.set(true, forKey: TrackerTerminalPreferences.claudeAlerts)
        XCTAssertFalse(TrackerTerminalPreferences.alertsEnabled(for: .codex, defaults: prefs))
        app.processTerminalObservation(sample(50))
        XCTAssertTrue(events.isEmpty)
        app.processTerminalObservation(sample(60))
        app.processTerminalObservation(sample(65))
        XCTAssertEqual(events, ["usage-weekly-60"])
    }
}
