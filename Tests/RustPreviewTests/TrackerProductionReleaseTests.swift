import XCTest
@testable import CombinedSessionTrackerRustPreview

final class TrackerProductionReleaseTests: XCTestCase {
    func testOnlyNewestStableCombinedReleaseWithPinnedAssetIsSelected() throws {
        let rows: [(String, Bool, Bool, String, String)] = [
            ("v9.0.0", false, false, "SessionTracker.app.zip", "https://api.github.com/repos/proxsyi/AiSessionTracker/releases/assets/1"),
            ("tracker-v8.0.0", false, true, "SessionTracker.app.zip", "https://api.github.com/repos/proxsyi/AiSessionTracker/releases/assets/2"),
            ("tracker-v7.0.0", false, false, "SessionTracker.app.zip", "https://api.github.com/repos/other/AiSessionTracker/releases/assets/3"),
            ("tracker-v0.9.0", false, false, "SessionTracker.app.zip", "https://api.github.com/repos/proxsyi/AiSessionTracker/releases/assets/4"),
            ("tracker-v0.10.0", false, false, "SessionTracker.app.zip", "https://api.github.com/repos/proxsyi/AiSessionTracker/releases/assets/5")
        ]
        let objects: [[String: Any]] = rows.map { tag, draft, prerelease, name, url in
            ["tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": [["name": name, "url": url]]]
        }
        let json = try JSONSerialization.data(withJSONObject: objects)
        XCTAssertEqual(try TrackerProductionRelease.latest(in: json, over: "0.1.7")?.version, "0.10.0")
    }
}
