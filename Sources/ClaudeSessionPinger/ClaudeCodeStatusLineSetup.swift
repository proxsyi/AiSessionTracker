import Foundation

/// Presentation and opt-in local export instructions for Claude Code's
/// user-owned status-line command. Tracker never edits Claude settings.
enum ClaudeCodeStatusLineSetup {
    static let title = "Claude Code status line"
    static let command = "/statusline"
    static let guideURL = URL(string: "https://code.claude.com/docs/en/statusline")!
    static let instruction = "Add the local exporter to your existing Claude Code status-line script; Tracker never configures it for you."
    static let exportInstruction = "After your existing script reads the JSON into a variable named input, add this line. Keep the existing rendering and output logic unchanged."
    static let privacyBoundary = "The exporter stores only reported 5-hour and 7-day rate-limit fields. Tracker does not read or store Claude Code credentials or other status-line fields."
    static let usageBoundary = "These local readings are displayed here only. They are not account-bound and do not replace Claude web usage or affect alerts, scheduled pings, or model choices."
    static let pathBoundary = "The exporter writes under the status-line process's $HOME, while Tracker reads the current user's Application Support folder. Run both as the same macOS user with matching home directories; a custom HOME can prevent this snapshot from appearing."
    static let billingBoundary = "Export is local, makes no provider requests, uses no API token, and adds no paid inference path."
    static let availabilityBoundary = "Claude Code may omit rate limits until a response and when a window is unavailable. Missing values stay unavailable, not zero; expired or older-than-20-minute readings are marked stale."
    static let trackerBoundary = "The local status-line reading is supplementary and cannot be verified as the same account as Tracker's Claude connection."
    static let existingConnectionBoundary = "Tracker does not edit, remove, or replace your existing status-line command or Claude connection settings."

    static func exportLine(helperPath: String) -> String {
        "printf '%s' \"$input\" | \(shellQuote(helperPath)) --export >/dev/null 2>&1 || true"
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
