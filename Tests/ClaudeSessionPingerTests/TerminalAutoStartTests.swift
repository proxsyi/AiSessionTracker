import Foundation
import XCTest
@testable import CombinedSessionTracker

final class TerminalAutoStartTests: XCTestCase {
    func testSearchesOnlyFreshIncludedWindowsWithSchedulePriority() {
        let now = Date()
        func may(_ age: TimeInterval = 0, _ session: Int? = 0, _ weekly: Int? = 0,
                 _ untilSchedule: TimeInterval? = 18001, _ sinceAttempt: TimeInterval? = nil) -> Bool {
            TerminalAutoStartPolicy.mayAttempt(now: now, observedAt: now.addingTimeInterval(-age),
                fiveHourPercent: session, weeklyPercent: weekly,
                nextScheduled: untilSchedule.map { now.addingTimeInterval($0) },
                lastAttempt: sinceAttempt.map { now.addingTimeInterval(-$0) })
        }
        XCTAssertTrue(may())
        XCTAssertTrue(may(0, 20, 20, 36000, 18000))
        XCTAssertFalse(may(0, 20, 20, 36000, 17999))
        XCTAssertFalse(may(-1))
        XCTAssertFalse(may(1501))
        XCTAssertFalse(may(0, nil))
        XCTAssertFalse(may(0, 100))
        XCTAssertFalse(may(0, 0, 100))
        XCTAssertFalse(may(0, 0, nil))
        XCTAssertFalse(may(0, 0, 0, 18000))
        XCTAssertFalse(may(0, 0, 0, nil))
    }

    @MainActor
    func testNeedsSeparateOptInAndPersistsUncertainAttemptAcrossRelaunch() async throws {
        let suite = "TerminalAutoStartTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = UUID()
        let path = URL(fileURLWithPath: "/isolated-test")
        let calendar = Calendar.current
        let now = Date()
        let future = calendar.dateComponents([.hour, .minute], from: now.addingTimeInterval(9 * 3600))
        let slots = [CombinedTerminalPingController.DailySlot(hour: try XCTUnwrap(future.hour),
                                                            minute: try XCTUnwrap(future.minute))]
        var sends = 0
        func controller() -> CombinedTerminalPingController {
            CombinedTerminalPingController(available: true, defaults: defaults,
                directory: { _ in .init(work: path, ledger: path) }, readAccount: { _, _ in account },
                send: { _, _, _, _ in sends += 1; return .deliveryUnknown })
        }

        let first = controller()
        await first.enable(.claude, model: "fixture", slots: slots, attestsCreditsOff: true)
        await first.attemptAutoStart(.claude, usage: (now, 0, 0), now: now)
        XCTAssertEqual(sends, 0)
        first.setAutoStart(.claude, enabled: true)
        await first.attemptAutoStart(.claude, usage: (now, 0, 0), now: now)
        XCTAssertEqual(sends, 1)
        let reloaded = controller()
        XCTAssertTrue(reloaded.autoStartEnabled.contains(.claude))
        await reloaded.attemptAutoStart(.claude, usage: (now, 0, 0), now: now)
        XCTAssertEqual(sends, 1)
        let nearScheduled = await reloaded.fire(.claude, account: account, slot: now.addingTimeInterval(300))
        XCTAssertEqual(nearScheduled, .quietSkip)
        reloaded.disable(.claude)
        XCTAssertFalse(controller().autoStartEnabled.contains(.claude))
    }
}
