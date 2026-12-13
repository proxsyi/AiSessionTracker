import XCTest
@testable import CombinedSessionTracker

final class ClaudeCodeStatusLineSetupTests: XCTestCase {
    func testSetupPointsToTheOfficialClaudeCodeStatusLineGuide() {
        XCTAssertEqual(
            ClaudeCodeStatusLineSetup.guideURL.absoluteString,
            "https://code.claude.com/docs/en/statusline"
        )
        XCTAssertEqual(ClaudeCodeStatusLineSetup.command, "/statusline")
        XCTAssertTrue(ClaudeCodeStatusLineSetup.instruction.contains("Claude Code"))
    }

    func testGuidanceKeepsCliCredentialsAndUsageOutsideTrackerDecisions() {
        XCTAssertTrue(ClaudeCodeStatusLineSetup.privacyBoundary.contains("never asks Tracker to read or store"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.usageBoundary.contains("does not import"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.billingBoundary.contains("runs locally and uses no API tokens"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.billingBoundary.contains("no API key"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.billingBoundary.contains("paid inference"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.availabilityBoundary.contains("missing values stay unavailable, not zero"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.trackerBoundary.contains("does not yet display"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.existingConnectionBoundary.contains("does not configure"))
    }
}
