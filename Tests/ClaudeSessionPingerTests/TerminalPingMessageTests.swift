import Foundation
import XCTest
@testable import CombinedSessionTracker

final class TerminalPingMessageTests: XCTestCase {
    func testNormalizesBoundedOneLineMessages() {
        XCTAssertEqual(CombinedTerminalPingController.normalizedMessage(nil), #"Reply only "OK""#)
        XCTAssertEqual(CombinedTerminalPingController.normalizedMessage(" Reply READY. "), "Reply READY.")
        XCTAssertNil(CombinedTerminalPingController.normalizedMessage("  "))
        XCTAssertNil(CombinedTerminalPingController.normalizedMessage(" /usage"))
        XCTAssertNil(CombinedTerminalPingController.normalizedMessage("hello\n/usage"))
        XCTAssertNil(CombinedTerminalPingController.normalizedMessage(String(repeating: "é", count: 257)))
    }

    func testPreviouslyEnabledScheduleCanDecodeWithoutMessage() throws {
        let old = """
        {"account":"00112233-4455-6677-8899-aabbccddeeff","model":"model","slots":[{"hour":9,"minute":0}]}
        """
        let restored = try JSONDecoder().decode(CombinedTerminalPingController.Saved.self, from: Data(old.utf8))
        XCTAssertNil(restored.message)
        XCTAssertTrue(restored.valid)
    }
}
