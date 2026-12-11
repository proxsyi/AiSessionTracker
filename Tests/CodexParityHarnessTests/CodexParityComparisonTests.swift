import XCTest
@testable import CodexParityHarness

/// Fixture-only checks for the comparison formatter and the preview tool's
/// command line. Nothing here starts a process or reads an account.
final class CodexParityComparisonTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func fixtureData(_ name: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("docs/codex-parity-fixtures/\(name).json"))
    }

    private func fixture(_ name: String) throws -> CodexParityFixture {
        try JSONDecoder().decode(CodexParityFixture.self, from: fixtureData(name))
    }

    private func row(_ rows: [CodexParityRow], _ field: String) throws -> CodexParityRow {
        try XCTUnwrap(rows.first { $0.field == field }, field)
    }

    func testFreshRustFixtureShowsEveryFieldWithItsSourceAndVerdict() throws {
        let rows = CodexParityComparison.rows(for: try fixture("fresh-rust"))
        XCTAssertEqual(rows.map(\.field), [
            "session used", "session resets", "session blocked",
            "weekly used", "weekly resets", "weekly blocked",
            "limit reached", "plan type", "credits",
        ])

        let sessionUsed = try row(rows, "session used")
        XCTAssertEqual(sessionUsed.shipped, "40%")
        XCTAssertEqual(sessionUsed.merged, "42%")
        XCTAssertEqual(sessionUsed.source, "rust")
        XCTAssertEqual(sessionUsed.verdict, .differs)

        let sessionResets = try row(rows, "session resets")
        XCTAssertEqual(sessionResets.shipped, "2026-12-11T17:10:00Z")
        XCTAssertEqual(sessionResets.merged, "2026-12-11T17:10:00Z")
        XCTAssertEqual(sessionResets.verdict, .same)

        XCTAssertEqual(try row(rows, "weekly used").verdict, .same)

        let credits = try row(rows, "credits")
        XCTAssertEqual(credits.shipped, "-")
        XCTAssertEqual(credits.merged, "balance 12.50")
        XCTAssertEqual(credits.source, "rust")
        XCTAssertEqual(credits.verdict, .differs)
    }

    func testStaleRustFixtureFallsBackToWebPerField() throws {
        let rows = CodexParityComparison.rows(for: try fixture("stale-rust"))

        // Stale session reading (10 000 s old) supplies nothing, even a 100% block.
        let sessionUsed = try row(rows, "session used")
        XCTAssertEqual(sessionUsed.merged, "62%")
        XCTAssertEqual(sessionUsed.source, "web")
        XCTAssertEqual(sessionUsed.verdict, .same)
        XCTAssertEqual(try row(rows, "session blocked").merged, "no")

        // Fresh weekly reading wins used percent, but its null reset keeps the web reset.
        let weeklyUsed = try row(rows, "weekly used")
        XCTAssertEqual(weeklyUsed.merged, "19%")
        XCTAssertEqual(weeklyUsed.source, "rust")
        XCTAssertEqual(weeklyUsed.verdict, .differs)
        XCTAssertEqual(try row(rows, "weekly resets").source, "web")

        // An explicit web block survives a fresh Rust reading that is not at 100%.
        let blocked = try row(rows, "weekly blocked")
        XCTAssertEqual(blocked.merged, "yes")
        XCTAssertEqual(blocked.source, "web")

        // A stale Rust snapshot's "reached" never shows.
        let reached = try row(rows, "limit reached")
        XCTAssertEqual(reached.merged, "no")
        XCTAssertEqual(reached.source, "web")
        XCTAssertEqual(try row(rows, "plan type").merged, "plus")
        XCTAssertEqual(try row(rows, "credits").merged, "none")
    }

    func testFieldNeitherSourceSuppliesStaysUnknownAndSame() throws {
        let json = """
        {"scenario":"empty","nowUnix":1797000000,"rust":{"readings":[]},"web":{}}
        """
        let empty = try JSONDecoder().decode(CodexParityFixture.self, from: Data(json.utf8))
        let rows = CodexParityComparison.rows(for: empty)
        XCTAssertEqual(rows.count, 9)
        for row in rows {
            XCTAssertEqual(row.shipped, "-", row.field)
            XCTAssertEqual(row.merged, "-", row.field)
            XCTAssertEqual(row.source, "-", row.field)
            XCTAssertEqual(row.verdict, .same, row.field)
        }
    }

    func testFutureDatedRustReadingIsNotShownAsFresh() throws {
        let json = """
        {"scenario":"future","nowUnix":1797000000,
         "rust":{"readings":[{"window":"session","remainingPercent":10,"resetsAtUnix":null,"observedAtUnix":1797005000}]},
         "web":{"session":{"usedPercent":30,"resetsAtUnix":null,"isBlocked":false}}}
        """
        let future = try JSONDecoder().decode(CodexParityFixture.self, from: Data(json.utf8))
        let used = try row(CodexParityComparison.rows(for: future), "session used")
        XCTAssertEqual(used.merged, "30%")
        XCTAssertEqual(used.source, "web")
    }

    func testRenderedTableIsAlignedAndStatesItIsFixtureOnly() throws {
        let fixture = try fixture("fresh-rust")
        let text = CodexParityComparison.render(fixture, rows: CodexParityComparison.rows(for: fixture))
        let lines = text.components(separatedBy: "\n")

        XCTAssertEqual(lines.first, "Codex parity comparison - scenario: fresh Rust readings, web slightly behind")
        XCTAssertTrue(lines.contains("Fixture time: 2026-12-11T14:40:00Z"))
        XCTAssertTrue(text.contains("2 of 9 fields differ."))
        XCTAssertTrue(text.hasSuffix("\(CodexParityComparison.fixtureOnlyNotice)\n"))

        // The merged-source column starts at the same offset on every table line.
        let tableLines = lines.filter { $0.hasPrefix("field") || $0.hasPrefix("session ") || $0.hasPrefix("weekly ") }
        XCTAssertEqual(tableLines.count, 7)
        let mergedColumn = try XCTUnwrap(tableLines[0].range(of: "merged (rust+web)")).lowerBound
        let offset = tableLines[0].distance(from: tableLines[0].startIndex, to: mergedColumn)
        for line in tableLines.dropFirst() {
            let index = line.index(line.startIndex, offsetBy: offset - 2)
            XCTAssertEqual(line[index], " ", line)
        }
    }

    // MARK: Command line

    func testCommandLineRendersAFixtureFile() throws {
        let data = try fixtureData("stale-rust")
        let output = CodexParityPreviewCLI.run(arguments: ["--fixture", "stale.json"]) { path in
            XCTAssertEqual(path, "stale.json")
            return data
        }
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.stderr, "")
        XCTAssertTrue(output.stdout.contains("scenario: stale Rust readings fall back to web per field"))
        XCTAssertTrue(output.stdout.contains("weekly blocked"))
    }

    func testCommandLineHelpAndUsageErrorsNeverReadAFile() {
        let neverRead: (String) throws -> Data = { _ in
            XCTFail("a file was read")
            return Data()
        }
        let help = CodexParityPreviewCLI.run(arguments: ["--help"], readFile: neverRead)
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(help.stdout.contains("Fixture data only"))
        XCTAssertTrue(help.stdout.contains("accepts no executable path"))

        for arguments in [[], ["--fixture"], ["--fixture", ""], ["/usr/local/bin/codex"],
                          ["--helper", "/tmp/ais-codex-transport", "--fixture", "x.json"],
                          ["--fixture", "a.json", "extra"]] {
            let result = CodexParityPreviewCLI.run(arguments: arguments, readFile: neverRead)
            XCTAssertEqual(result.exitCode, 2, "\(arguments)")
            XCTAssertEqual(result.stdout, "")
        }
    }

    func testCommandLineRejectsUnreadableAndMalformedFixtures() throws {
        struct Unreadable: Error {}
        let unreadable = CodexParityPreviewCLI.run(arguments: ["--fixture", "x"]) { _ in throw Unreadable() }
        XCTAssertEqual(unreadable.exitCode, 1)
        XCTAssertEqual(unreadable.stdout, "")

        let malformed = CodexParityPreviewCLI.run(arguments: ["--fixture", "x"]) { _ in Data("{}".utf8) }
        XCTAssertEqual(malformed.exitCode, 1)

        let badWindow = """
        {"scenario":"x","nowUnix":1,"rust":{"readings":[{"window":"codeReview","remainingPercent":1,"resetsAtUnix":null,"observedAtUnix":1}]},"web":{}}
        """
        let unknownWindow = CodexParityPreviewCLI.run(arguments: ["--fixture", "x"]) { _ in Data(badWindow.utf8) }
        XCTAssertEqual(unknownWindow.exitCode, 1)
        XCTAssertTrue(unknownWindow.stderr.contains("invalid fixture"))
    }
}
