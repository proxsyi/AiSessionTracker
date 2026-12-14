import Foundation
import XCTest
@testable import CombinedSessionTracker

final class TerminalWakeSupportTests: XCTestCase {
    func testOnlySelectedChannelIsPurgedAndOnlyUpcomingSlotIsRegistered() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var commands: [[String]] = []
        try TerminalWakeSupport.sync(provider: "claude", nextPing: now.addingTimeInterval(60), now: now) {
            commands.append($0)
        }
        XCTAssertEqual(commands, [["purge", "claude"], ["schedule", "claude", "2000000055"]])
        commands.removeAll()
        try TerminalWakeSupport.sync(provider: "codex", nextPing: nil, now: now) { commands.append($0) }
        XCTAssertEqual(commands, [["purge", "codex"]])
        XCTAssertNil(TerminalWakeSupport.dateToRegister(nextPing: now.addingTimeInterval(5), now: now))
    }
}
