import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewAutoStartTests: XCTestCase {
    @MainActor
    func testAllFreshAccountsStartTogetherAndDoNotRepeat() async {
        let delivered = await exercise(secondAccountPercent: 0, nextInHours: 7)
        XCTAssertEqual(delivered, ["a", "b"])
    }

    @MainActor
    func testAutoStartDoesNotCrowdTheNextDailyPing() async {
        let delivered = await exercise(secondAccountPercent: 0, nextInHours: 2)
        XCTAssertTrue(delivered.isEmpty)
    }

    @MainActor
    private func exercise(secondAccountPercent: Double, nextInHours: Int) async -> [String] {
        let suite = "tracker.autostart.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        let upcoming = now.addingTimeInterval(Double(nextInHours * 3600))
        let local = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: upcoming)
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { now })
        let profiles = [profile("a"), profile("b")]
        var sent: [String] = []
        scheduler.start(profiles: { profiles }, send: { p, _, _, _ in sent.append(p.id); return .sent })
        scheduler.save(slots: [.init(hour: local.hour!, minute: local.minute!)],
                       claudeModel: "", codexModel: "fixture-codex", autoStart: true, consent: true)
        let readings = ["a": [reading("a", .fiveHour, 0), reading("a", .weekly, 25)],
                        "b": [reading("b", .fiveHour, secondAccountPercent), reading("b", .weekly, 10)]]
        _ = await scheduler.attemptAutoStart(readings: readings, observedAt: now)
        _ = await scheduler.attemptAutoStart(readings: readings, observedAt: now)
        return sent.sorted()
    }

    private func profile(_ id: String) -> MultiAccountProfile {
        .init(id: id, provider: .codex, label: id, email: nil, providerAccountId: id,
              workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: id)
    }

    private func reading(_ id: String, _ window: MultiAccountWindow, _ percent: Double) -> MultiAccountReading {
        .init(accountId: id, window: window, scope: "fixture", usedPercent: percent,
              totalCapacity: nil, resetsAtUnix: nil, freshness: .fresh, refreshFailed: false)
    }
}
