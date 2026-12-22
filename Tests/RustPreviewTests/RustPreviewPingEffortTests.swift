import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewPingEffortTests: XCTestCase {
    func testDefaultSelectsLowestEffortAdvertisedForTheModel() {
        let model = RustPreviewPingModel(id: "fixture", name: "Fixture", efforts: ["high", "medium", "minimal", "low"])
        XCTAssertEqual(model.resolvedEffort("", for: .claude), "low")
        XCTAssertEqual(model.resolvedEffort("", for: .codex), "minimal")
        XCTAssertEqual(model.resolvedEffort("high", for: .codex), "high")
        let noEffort = RustPreviewPingModel(id: "none", name: "None", efforts: [])
        XCTAssertNil(noEffort.resolvedEffort("", for: .claude))
    }

    func testCodexRecommendsLowestCreditRateFromDetectedModels() {
        let ids = ["gpt-6.1-terra", "gpt-5.6-luna-wm", "gpt-6-luna"]
        let models = ids.map { RustPreviewPingModel(id: $0, name: $0, efforts: []) }
        XCTAssertEqual(RustPreviewPingModel.recommendedModel(in: models, for: .codex), "gpt-6-luna")
    }
}
