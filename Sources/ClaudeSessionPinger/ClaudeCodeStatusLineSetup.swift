import Foundation

enum ClaudeCodeStatusLineSetup {
    static let title = "Claude Code status line"
    static let command = "/statusline"
    static let guideURL = URL(string: "https://code.claude.com/docs/en/statusline")!
    static let instruction = "Follow the official guide's manual steps, or run /statusline in Claude Code to generate a script."
    static let privacyBoundary = "This setup uses Claude Code's own sign-in; it never asks Tracker to read or store Claude Code credentials or status-line output."
    static let usageBoundary = "This guide configures Claude Code's local display only; Tracker does not import status-line values or use them for usage, alerts, scheduled pings, or model choices."
    static let billingBoundary = "No API key or separate paid inference path is added; the status-line command runs locally when Claude Code refreshes it."
    static let availabilityBoundary = "Claude Code may omit rate limits by account type or until the session's first response; missing values remain unavailable, not zero."
    static let trackerBoundary = "Tracker does not yet display or import values from Claude Code's status line."
    static let existingConnectionBoundary = "This guide does not configure, remove, or replace Tracker's existing Claude connection settings."
}
