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
                thinkingEfforts: [.init(id: "high", title: "Deeper reasoning"),
                                  .init(id: "low", title: "Fast responses with lighter reasoning"),
                                  .init(id: "minimal", title: "Minimal"),
                                  .init(id: "fast", title: "Fast"),
                                  .init(id: "future", title: "Unverified")], isWorkMode: true,
                discoveredViaRust: true)
        ]
        XCTAssertEqual(GPTFeatureState.terminalEffortChoices(for: "selected", in: options).map(\.id), ["low", "high"])
        XCTAssertEqual(GPTFeatureState.terminalEffortChoices(for: "selected", in: options).map { $0.title }, ["Low", "High"])
        XCTAssertTrue(GPTFeatureState.terminalEffortChoices(for: "missing", in: options).isEmpty)
        XCTAssertTrue(GPTFeatureState.terminalEffortChoices(for: "selected", in: [options[1]]).isEmpty)
    }
}
