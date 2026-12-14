import XCTest
@testable import CombinedSessionTracker

final class TerminalModelClassOrderTests: XCTestCase {
    func testClaudeSortsCanonicalClassAndNumericVersionWithoutDroppingAliases() {
        let rows: [TerminalModelClassOrder.Choice] = [
            .init(id: "default", title: "Default", canonicalID: "claude-opus-5-5"),
            .init(id: "opus", title: "Opus 5.5", canonicalID: "claude-opus-5-5"),
            .init(id: "sonnet", title: "Sonnet 5.5", canonicalID: "claude-sonnet-5-5"),
            .init(id: "haiku", title: "Haiku 5.5", canonicalID: "claude-haiku-5-5"),
            .init(id: "claude-haiku-4-5-20251001", title: "Haiku 4.5"),
            .init(id: "claude-opus-4-8", title: "Opus 4.8"),
            .init(id: "claude-opus-5-10", title: "Opus 5.10")
        ]
        let groups = TerminalModelClassOrder.grouped(rows, provider: .claude)
        XCTAssertEqual(groups.map(\.title), ["Haiku", "Sonnet", "Opus"])
        XCTAssertEqual(groups.flatMap(\.choices).map(\.id), [
            "claude-haiku-4-5-20251001", "haiku", "sonnet",
            "claude-opus-4-8", "opus", "default", "claude-opus-5-10"
        ])
    }

    func testCodexSortsReportedFamiliesThenVersionsAndLeavesUnknownLast() {
        let ids = ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol",
                   "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-luna", "custom-sol"]
        let groups = TerminalModelClassOrder.grouped(ids.map { .init(id: $0, title: $0) }, provider: .codex)
        XCTAssertEqual(groups.map(\.title), ["Luna", "Terra", "Sol", "Astra", "Unranked"])
        XCTAssertEqual(groups.flatMap(\.choices).map(\.id), [
            "gpt-5.6-luna", "gpt-6-luna", "gpt-6.1-terra", "gpt-6-sol",
            "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6-astra", "gpt-6.2-astra", "custom-sol"
        ])
    }
}
