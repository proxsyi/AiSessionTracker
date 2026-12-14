import XCTest
@testable import GPTTrackerFeature

final class TerminalReasoningEffortTests: XCTestCase {
    func testOnlyExactCLIModelReportedEffortsAreSelectable() {
        let options = [
            ChatGPTModelOption(slug: "other-cli", title: "Other", reasoningType: "reasoning",
                thinkingEfforts: [.init(id: "xhigh", title: "Extra high")], isWorkMode: true,
                discoveredViaRust: true),
            ChatGPTModelOption(slug: "selected", title: "Web", reasoningType: "reasoning",
                thinkingEfforts: [.init(id: "minimal", title: "Web alias")], isWorkMode: true),
            ChatGPTModelOption(slug: "selected", title: "CLI", reasoningType: "reasoning",
                thinkingEfforts: [.init(id: "low", title: "Low"), .init(id: "high", title: "High"),
                                  .init(id: "future", title: "Unverified")], isWorkMode: true,
                discoveredViaRust: true)
        ]
        XCTAssertEqual(GPTFeatureState.terminalEffortChoices(for: "selected", in: options).map(\.id), ["low", "high"])
        XCTAssertTrue(GPTFeatureState.terminalEffortChoices(for: "missing", in: options).isEmpty)
        XCTAssertTrue(GPTFeatureState.terminalEffortChoices(for: "selected", in: [options[1]]).isEmpty)
    }
}
