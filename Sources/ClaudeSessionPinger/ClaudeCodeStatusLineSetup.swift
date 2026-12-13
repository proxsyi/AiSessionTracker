import Foundation

enum ClaudeCodeStatusLineSetup {
    static let title = "Claude Code status line"
    static let command = "/statusline"
    static let guideURL = URL(string: "https://code.claude.com/docs/en/statusline")!
    static let instruction = "Use the official manual setup steps to configure Claude Code's local status line."
    static let privacyBoundary = "This setup uses Claude Code's own sign-in; it never asks Tracker to read or store Claude Code credentials or status-line output."
    static let usageBoundary = "This guide configures Claude Code's local display only; Tracker does not import status-line values or use them for usage, alerts, scheduled pings, or model choices."
    static let billingBoundary = "The documented status-line script runs locally and uses no API tokens; this guide adds no API key or separate paid inference path."
    static let availabilityBoundary = "Claude Code reports 5-hour/7-day limits for Pro, Max, or Ultra; gateways may report spend limits. Data appears after the first response and fields may be absent; missing values stay unavailable, not zero."
    static let trackerBoundary = "Tracker does not yet display or import values from Claude Code's status line."
    static let existingConnectionBoundary = "This guide does not configure, remove, or replace Tracker's existing Claude connection settings."
}
