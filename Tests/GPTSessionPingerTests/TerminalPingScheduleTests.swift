import Foundation
import XCTest
import TrackerDesignSystem

final class TerminalPingScheduleTests: XCTestCase {
    @MainActor
    func testExplicitConsentAndSameSlotNeverRetriedAfterUnknownDelivery() async {
        let due = Date(timeIntervalSince1970: 1000)
        var sent: [Date] = []
        let schedule = TrackerTerminalPingSchedule(clock: { due + 19 }) { _, date in
            sent.append(date)
            return .deliveryUnknown
        }
        let account = UUID()
        let slots = [TrackerScheduleTime(hour: 8, minute: 0)]
        schedule.apply(.init(slots: slots, expectedAccount: account, confirmedUseOfIncludedAllowance: false))
        XCTAssertNil(schedule.nextFireDate)
        let off = await schedule.fire(due: due)
        XCTAssertEqual(off, .quietSkip)
        schedule.apply(.init(slots: slots, expectedAccount: account, confirmedUseOfIncludedAllowance: true))
        let expired = await schedule.fire(due: due - 130)
        XCTAssertEqual(expired, .quietSkip)
        let fired = await schedule.fire(due: due)
        XCTAssertEqual(fired, .deliveryUnknown)
        let repeatResult = await schedule.fire(due: due)
        XCTAssertEqual(repeatResult, .quietSkip)
        XCTAssertEqual(sent, [due])
        schedule.apply(nil)
        XCTAssertNil(schedule.nextFireDate)
    }
}
