import Foundation

/// Fixture-only comparison formatter for the side-by-side Codex build.
///
/// It prints, field by field, what the shipped `.web` route supplies next to
/// what `CodexAllowanceFallback` merges from the Rust readings and `.web`.
/// It is a formatter, not a data source: its only input is a fixture file a
/// developer wrote or saved, and it starts no process, opens no connection
/// and reads no account state. That is also why it takes no helper path:
/// a path to run would turn a formatter into a live reader.

// MARK: - Fixture

/// One comparison scenario, decoded from JSON.
public struct CodexParityFixture: Decodable, Equatable, Sendable {
    public struct Reading: Decodable, Equatable, Sendable {
        public var window: String
        public var remainingPercent: Double
        public var resetsAtUnix: Int64?
        public var observedAtUnix: Int64
    }

    public struct Credits: Decodable, Equatable, Sendable {
        public var hasCredits: Bool
        public var unlimited: Bool
        public var balance: String?
    }

    public struct RustSnapshot: Decodable, Equatable, Sendable {
        public var limitReached: Bool?
        public var planType: String?
        public var credits: Credits?
        public var observedAtUnix: Int64
    }

    public struct Rust: Decodable, Equatable, Sendable {
        public var readings: [Reading]
        public var snapshot: RustSnapshot?
    }

    public struct WebWindow: Decodable, Equatable, Sendable {
        public var usedPercent: Int?
        public var resetsAtUnix: Int64?
        public var isBlocked: Bool
    }

    public struct WebSnapshot: Decodable, Equatable, Sendable {
        public var limitReached: Bool?
        public var planType: String?
        public var credits: Credits?
    }

    public struct Web: Decodable, Equatable, Sendable {
        public var session: WebWindow?
        public var weekly: WebWindow?
        public var snapshot: WebSnapshot?
    }

    public var scenario: String
    public var nowUnix: Int64
    public var rust: Rust
    public var web: Web
}

// MARK: - Rows

public enum CodexParityVerdict: String, Equatable, Sendable {
    case same = "same"
    case differs = "DIFFERS"
}

/// One compared field. `shipped` is what `.web` shows today; `merged` is the
/// harness result; `source` names the route that supplied the merged value.
public struct CodexParityRow: Equatable, Sendable {
    public var field: String
    public var shipped: String
    public var merged: String
    public var source: String
    public var verdict: CodexParityVerdict
}

public enum CodexParityComparison {
    public static let unknown = "-"
    public static let fixtureOnlyNotice =
        "Fixture data only. No helper was run and no account was contacted."

    public static func rows(
        for fixture: CodexParityFixture,
        policy: CodexAllowanceStalenessPolicy = CodexAllowanceStalenessPolicy()
    ) -> [CodexParityRow] {
        let now = Date(timeIntervalSince1970: TimeInterval(fixture.nowUnix))

        let readings = fixture.rust.readings.compactMap { reading -> CodexRustReading? in
            guard let window = CodexAllowanceWindow(rawValue: reading.window) else { return nil }
            return CodexRustReading(
                window: window, remainingPercent: reading.remainingPercent,
                resetsAtUnix: reading.resetsAtUnix, observedAtUnix: reading.observedAtUnix
            )
        }
        var webWindows: [CodexAllowanceWindow: CodexWebWindow] = [:]
        for (window, value) in [(CodexAllowanceWindow.session, fixture.web.session),
                                (CodexAllowanceWindow.weekly, fixture.web.weekly)] {
            guard let value else { continue }
            webWindows[window] = CodexWebWindow(
                usedPercent: value.usedPercent,
                resetsAt: value.resetsAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                isBlocked: value.isBlocked
            )
        }
        let merged = CodexAllowanceFallback.merge(rust: readings, web: webWindows, now: now, policy: policy)

        var rows: [CodexParityRow] = []
        for window in CodexAllowanceWindow.allCases {
            let web = webWindows[window]
            let result = merged.first { $0.window == window }
            rows.append(row(
                "\(window.rawValue) used", shipped: web?.usedPercent.map(percent),
                merged: result?.usedPercent.map(percent), source: result?.usedPercentSource
            ))
            rows.append(row(
                "\(window.rawValue) resets", shipped: web?.resetsAt.map(timestamp),
                merged: result?.resetsAt.map(timestamp), source: result?.resetsAtSource
            ))
            rows.append(row(
                "\(window.rawValue) blocked", shipped: web.map { yesNo($0.isBlocked) },
                merged: result.map { yesNo($0.isBlocked) }, source: result?.isBlockedSource
            ))
        }

        let rustSnapshot = fixture.rust.snapshot.map {
            CodexRustSnapshot(
                limitReached: $0.limitReached, planType: $0.planType,
                credits: $0.credits.map(credits), observedAtUnix: $0.observedAtUnix
            )
        }
        let webSnapshot = fixture.web.snapshot.map {
            CodexWebSnapshot(limitReached: $0.limitReached, planType: $0.planType, credits: $0.credits.map(credits))
        }
        let snapshot = CodexAllowanceFallback.mergeSnapshot(
            rust: rustSnapshot, web: webSnapshot, now: now, policy: policy
        )
        rows.append(row(
            "limit reached", shipped: webSnapshot?.limitReached.map(yesNo),
            merged: snapshot.limitReached.map(yesNo), source: snapshot.limitReachedSource
        ))
        rows.append(row(
            "plan type", shipped: webSnapshot?.planType,
            merged: snapshot.planType, source: snapshot.planTypeSource
        ))
        rows.append(row(
            "credits", shipped: webSnapshot?.credits.map(creditsText),
            merged: snapshot.credits.map(creditsText), source: snapshot.creditsSource
        ))
        return rows
    }

    /// An aligned plain-text table, one line per field.
    public static func render(_ fixture: CodexParityFixture, rows: [CodexParityRow]) -> String {
        let header = ["field", "shipped (.web)", "merged (rust+web)", "merged source", "verdict"]
        let table = [header] + rows.map { [$0.field, $0.shipped, $0.merged, $0.source, $0.verdict.rawValue] }
        let widths = (0..<header.count).map { column in table.map { $0[column].count }.max() ?? 0 }
        let lines = table.map { cells in
            zip(cells, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ")
                .trimmingCharacters(in: .whitespaces)
        }
        let differing = rows.filter { $0.verdict == .differs }.count
        return ([
            "Codex parity comparison - scenario: \(fixture.scenario)",
            "Fixture time: \(timestamp(Date(timeIntervalSince1970: TimeInterval(fixture.nowUnix))))",
            "",
        ] + lines + [
            "",
            "\(differing) of \(rows.count) fields differ. '\(unknown)' means neither source supplied the field.",
            fixtureOnlyNotice,
        ]).joined(separator: "\n") + "\n"
    }

    // MARK: Formatting

    private static func row(
        _ field: String, shipped: String?, merged: String?, source: CodexAllowanceSource?
    ) -> CodexParityRow {
        let shippedText = shipped ?? unknown
        let mergedText = merged ?? unknown
        return CodexParityRow(
            field: field, shipped: shippedText, merged: mergedText,
            source: source?.rawValue ?? unknown,
            verdict: shippedText == mergedText ? .same : .differs
        )
    }

    private static func percent(_ value: Int) -> String { "\(value)%" }
    private static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func credits(_ value: CodexParityFixture.Credits) -> CodexCredits {
        CodexCredits(hasCredits: value.hasCredits, unlimited: value.unlimited, balance: value.balance)
    }

    private static func creditsText(_ value: CodexCredits) -> String {
        if value.unlimited { return "unlimited" }
        if !value.hasCredits { return "none" }
        return value.balance.map { "balance \($0)" } ?? "has credits"
    }
}

// MARK: - Command line

/// The preview tool's whole behavior, with file reading injected so tests
/// can drive it without touching the disk, a process or the network.
public enum CodexParityPreviewCLI {
    public struct Output: Equatable, Sendable {
        public var exitCode: Int32
        public var stdout: String
        public var stderr: String
    }

    public static let usage = """
        usage: codex-parity-preview --fixture <path.json>

        Prints the shipped .web values next to the harness's merged Rust+web
        values for one fixture scenario, field by field.

        Fixture data only. It runs no helper, starts no process and contacts
        no account, so it accepts no executable path. See
        docs/codex-parity-fixtures/ for examples.

        """

    public static func run(arguments: [String], readFile: (String) throws -> Data) -> Output {
        if arguments.contains("--help") || arguments.contains("-h") {
            return Output(exitCode: 0, stdout: usage, stderr: "")
        }
        guard arguments.count == 2, arguments[0] == "--fixture", !arguments[1].isEmpty else {
            return Output(exitCode: 2, stdout: "", stderr: usage)
        }
        let data: Data
        do { data = try readFile(arguments[1]) } catch {
            return Output(exitCode: 1, stdout: "", stderr: "cannot read fixture file\n")
        }
        guard let fixture = try? JSONDecoder().decode(CodexParityFixture.self, from: data),
              fixture.rust.readings.allSatisfy({ CodexAllowanceWindow(rawValue: $0.window) != nil })
        else {
            return Output(exitCode: 1, stdout: "", stderr: "invalid fixture: unknown shape or window name\n")
        }
        let rows = CodexParityComparison.rows(for: fixture)
        return Output(exitCode: 0, stdout: CodexParityComparison.render(fixture, rows: rows), stderr: "")
    }
}
