import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewAutomaticUsageCheckTests: XCTestCase {
    @MainActor
    func testAutomaticRefreshRepeatsEveryTwentyMinutesWithoutPingEligibility() async {
        var waits: [Duration] = []
        var reads = 0
        await RustPreviewAppModel.runAutomaticUsageChecks(sleep: { waits.append($0) }) {
            reads += 1
            return reads < 2
        }
        XCTAssertEqual(waits, [.seconds(1_200), .seconds(1_200)])
        XCTAssertEqual(reads, 2)
    }
}
