import XCTest
@testable import GPTTrackerFeature

final class MenuUsageDetailTests: XCTestCase {
    func testBlockedCodexWeeklyShowsResetWithoutRedundantSuffix() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3_600)
        var track = GPTUsageTrack(id: "codex-weekly", scope: .codex, title: "Weekly",
            usedPercent: 100, remaining: nil, limit: nil, resetsAt: reset,
            windowSeconds: 604_800, isBlocked: true, modelSlug: nil)
        XCTAssertEqual(MenuBarContentView.usageDetail(track, now: now),
            "Resets at \(reset.formatted(date: .omitted, time: .shortened))")
        XCTAssertTrue(track.isBlocked)
        XCTAssertEqual(track.usedPercent, 100)
        track.usedPercent = nil
        XCTAssertTrue(MenuBarContentView.usageDetail(track, now: now)?.hasSuffix("Currently unavailable") == true)
    }
}
