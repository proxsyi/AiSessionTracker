import Foundation
import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewWakeSupportTests: XCTestCase {
    func testNextPingUsesOnlyThePreviewChannelAndWakesBeforeItsSlot() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(RustPreviewWakeAlarm.commands(nextPing: now.addingTimeInterval(120), now: now),
                       [["purge", "shared"], ["schedule", "shared", "1800000100"]])
    }

    func testWakeIsNotArmedForAnImminentSlot() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(RustPreviewWakeAlarm.commands(nextPing: now.addingTimeInterval(25), now: now),
                       [["purge", "shared"]])
    }
}
