import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewPingModelSortTests: XCTestCase {
    func testClaudeSortsByFamilyThenNumericVersionRegardlessOfLabel() {
        let choices: [(String, String)] = [
            ("claude-fable-5-2", "Fable 5.2"), ("claude-opus-5-10", "Opus 5.10"),
            ("claude-opus-5-5", "Default and recommended"), ("claude-opus-5", "Opus 5"),
            ("claude-sonnet-5-6", "Sonnet 5.6"), ("claude-haiku-4-5-20251001", "Haiku 4.5")
        ]
        let models = choices.map { RustPreviewPingModel(id: $0.0, name: $0.1, efforts: []) }
        XCTAssertEqual(RustPreviewPingModel.sorted(models, provider: .claude).map(\.id),
                       [choices[5], choices[4], choices[3], choices[2], choices[1], choices[0]].map { $0.0 })
    }

    func testCodexUsesRequestedFamilyOrderBeforeVersion() {
        let ids = ["gpt-6-astra", "gpt-5.10-luna", "gpt-6-sol", "gpt-6-terra", "gpt-5.5-luna", "gpt-5-luna"]
        let models = ids.map { RustPreviewPingModel(id: $0, name: $0, efforts: []) }
        XCTAssertEqual(RustPreviewPingModel.sorted(models, provider: .codex).map(\.id),
                       [ids[5], ids[4], ids[1], ids[3], ids[2], ids[0]])
    }
}
