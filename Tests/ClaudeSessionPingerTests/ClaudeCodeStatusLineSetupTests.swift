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

    func testGuidanceKeepsCredentialsAndUnapprovedUsageDecisionsOutsideTracker() {
        XCTAssertTrue(ClaudeCodeStatusLineSetup.privacyBoundary.contains("does not read or store Claude Code credentials"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.usageBoundary.contains("not account-bound"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.usageBoundary.contains("do not replace Claude web usage"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.pathBoundary.contains("same macOS user"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.pathBoundary.contains("custom HOME"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.billingBoundary.contains("no provider requests"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.billingBoundary.contains("no paid inference path"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.availabilityBoundary.contains("Missing values stay unavailable, not zero"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.trackerBoundary.contains("cannot be verified"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.existingConnectionBoundary.contains("does not edit"))
    }

    func testExportLineShellQuotesPathsWithoutReplacingExistingOutput() {
        let line = ClaudeCodeStatusLineSetup.exportLine(helperPath: "/tmp/Cash's Session.app/ais-claude-statusline")
        XCTAssertEqual(
            line,
            "printf '%s' \"$input\" | '/tmp/Cash'\\''s Session.app/ais-claude-statusline' --export >/dev/null 2>&1 || true"
        )
        XCTAssertTrue(ClaudeCodeStatusLineSetup.exportInstruction.contains("existing"))
        XCTAssertTrue(ClaudeCodeStatusLineSetup.exportInstruction.contains("input"))
    }
}
