import Foundation
import GPTTrackerFeature
import TrackerDesignSystem

/// Exact-provider dispatch. No timer starts simply by constructing this edge.
struct ClaudeTerminalPingTransport {
    struct Request: Encodable {
        let scheduled_at: Int64
        let account_scope: String
        let confirmed_credits_off_for: String
        let acknowledged_live_ping: Bool
        let model: String
        let effort: String?
        let message: String?

        init(model: String, effort: String?, account: UUID, attestedAccount: UUID,
             slot: Date, consent: Bool, message: String? = nil) {
            scheduled_at = Int64(slot.timeIntervalSince1970.rounded(.down))
            account_scope = account.uuidString.lowercased()
            confirmed_credits_off_for = attestedAccount.uuidString.lowercased()
            acknowledged_live_ping = consent
            self.model = model
            self.effort = effort
            self.message = message
        }
    }

    let helper: String
    let bridge: String
    let cli: String
    let workspace: URL
    let ledger: URL

    static func candidate(workspace: URL, ledger: URL) -> Self? {
        guard Bundle.main.bundleIdentifier == CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
              let cli = ClaudeTerminalMetadataSource.locatedCLI(),
              let helper = Bundle.main.path(forResource: "ais-claude-cli-ping", ofType: nil),
              let bridge = Bundle.main.path(forResource: "ais-claude-cli", ofType: nil),
              FileManager.default.isExecutableFile(atPath: helper),
              FileManager.default.isExecutableFile(atPath: bridge) else { return nil }
        return Self(helper: helper, bridge: bridge, cli: cli, workspace: workspace, ledger: ledger)
    }

    func send(_ request: Request) async -> TrackerTerminalPingSchedule.Result {
        guard request.acknowledged_live_ping,
              request.account_scope == request.confirmed_credits_off_for,
              let input = try? JSONEncoder().encode(request) else { return .blocked }
        guard let result = try? await CodexRustBridge.runClaudePingHelper(
            executable: helper, arguments: [bridge, cli, workspace.path, ledger.path], stdin: input
        ) else { return .deliveryUnknown }
        return Self.outcome(result)
    }

    static func outcome(_ result: [String: Any]) -> TrackerTerminalPingSchedule.Result {
        guard Set(result.keys) == ["status"], let status = result["status"] as? String else { return .deliveryUnknown }
        switch status {
        case "delivered": return .sent
        case "skipped_limit", "already_attempted": return .quietSkip
        case "blocked_setup", "blocked_account", "blocked_billing", "blocked_model", "blocked_message",
             "blocked_schedule", "blocked_preflight", "blocked_storage", "blocked_session":
            return .blocked
        default: return .deliveryUnknown
        }
    }
}
