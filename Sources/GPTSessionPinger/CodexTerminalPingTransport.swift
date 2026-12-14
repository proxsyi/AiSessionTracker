import Foundation
import TrackerDesignSystem

/// Candidate adapter for the official, locally installed CLI. It does not
/// schedule itself and has no web transport or credential fallback.
struct CodexTerminalPingTransport {
    enum Outcome: String, Equatable {
        case ready
        case delivered
        case limitReached = "skipped_limit"
        case alreadyAttempted = "already_attempted"
        case setupRequired = "blocked_setup"
        case rebindAccount = "blocked_account"
        case paidCreditsAvailable = "blocked_billing"
        case preflightUnverified = "blocked_preflight"
        case unsupportedVersion = "blocked_version"
        case managedConfiguration = "blocked_managed_config"
        case globalInstructionsPresent = "blocked_instructions"
        case sessionRecovery = "blocked_session"
        case invalidModel = "blocked_model"
        case invalidMessage = "blocked_message"
        case staleSchedule = "blocked_schedule"
        case unavailableStorage = "blocked_storage"
        case deliveryUnknown = "delivery_unknown"

        var quietSkip: Bool { self == .limitReached || self == .alreadyAttempted }
    }

    struct Edge {
        let outcome: Outcome
        /// Private stable per-provider identity used to keep the account
        /// originally approved for scheduling. Never displayed or logged.
        let accountScope: UUID?
    }

    struct Request: Encodable {
        let model: String
        let effort: String?
        let account_scope: String
        let scheduled_at: Int64
        let acknowledged_live_ping: Bool
        let message: String?

        init(model: String, effort: String?, account: UUID, slot: Date, consent: Bool, message: String?) {
            self.model = model
            self.effort = effort
            account_scope = account.uuidString.lowercased()
            scheduled_at = Int64(slot.timeIntervalSince1970.rounded(.down))
            acknowledged_live_ping = consent
            self.message = message
        }
    }

    let helper: String
    let cli: String
    let workspace: URL
    let ledger: URL
    var profile: URL? = nil

    @MainActor
    static func candidate(workspace: URL, ledger: URL) -> Self? {
        guard Bundle.main.bundleIdentifier == "com.proxsyi.sessiontracker.appserver-candidate",
              let helper = Bundle.main.path(forResource: "ais-codex-cli-ping", ofType: nil),
              let cli = CodexExecutableLocator.locate(),
              FileManager.default.isExecutableFile(atPath: helper),
              let store = CodexAppServerProductionSource.production()?.profileStore,
              (try? store.hasStoredCredentials()) == true else { return nil }
        return Self(helper: helper, cli: cli, workspace: workspace, ledger: ledger, profile: store.codexHomeURL)
    }

    private func bridge(timeout: TimeInterval) -> CodexRustBridge {
        CodexRustBridge(helperPath: helper, timeout: timeout, maxOutputBytes: 2048,
                        codexHomePath: profile?.path, usesHostHomeForMetadata: true)
    }

    func inspect() async -> Edge {
        guard let object = try? await bridge(timeout: 15).runTerminalHelper(
            arguments: ["--inspect", cli]
        ) else { return Edge(outcome: .preflightUnverified, accountScope: nil) }
        return Self.decodeInspection(object)
    }

    static func decodeInspection(_ object: [String: Any]) -> Edge {
        guard Set(object.keys).isSubset(of: ["status", "accountScope"]),
              let status = object["status"] as? String,
              let outcome = Outcome(rawValue: status),
              [.ready, .limitReached, .setupRequired, .rebindAccount, .paidCreditsAvailable,
               .preflightUnverified, .unsupportedVersion, .managedConfiguration,
               .globalInstructionsPresent].contains(outcome) else {
            return Edge(outcome: .preflightUnverified, accountScope: nil)
        }
        let scope = (object["accountScope"] as? String).flatMap(UUID.init(uuidString:))
        guard outcome != .ready && outcome != .limitReached || scope != nil else {
            return Edge(outcome: .preflightUnverified, accountScope: nil)
        }
        return Edge(outcome: outcome, accountScope: scope)
    }

    func send(_ request: Request) async -> Outcome {
        guard request.acknowledged_live_ping else { return .setupRequired }
        guard let payload = try? JSONEncoder().encode(request), payload.count <= 4096 else {
            return .invalidMessage
        }
        guard let object = try? await bridge(timeout: 70).runTerminalHelper(
            arguments: [cli, workspace.path, ledger.path], stdin: payload
        ), let status = object["status"] as? String,
              let outcome = Outcome(rawValue: status), outcome != .ready else {
            // Even if the bridge timed out, the child may already have sent
            // the prompt. Never retry or switch transports on this result.
            return .deliveryUnknown
        }
        return outcome
    }
}

/// The combined app gets only provider-scoped readiness and the scheduled
/// edge. It never needs the isolated credential file or a chat identifier.
@MainActor
public enum CodexTerminalScheduleEdge {
    public static func account(workspace: URL, ledger: URL) async -> UUID? {
        guard let transport = CodexTerminalPingTransport.candidate(workspace: workspace, ledger: ledger) else { return nil }
        let edge = await transport.inspect()
        guard edge.outcome == .ready || edge.outcome == .limitReached else { return nil }
        return edge.accountScope
    }

    public static func send(workspace: URL, ledger: URL, model: String, account: UUID,
                            slot: Date, consent: Bool, message: String? = nil,
                            effort: String? = nil) async -> TrackerTerminalPingSchedule.Result {
        guard consent, let transport = CodexTerminalPingTransport.candidate(workspace: workspace, ledger: ledger)
        else { return .blocked }
        let outcome = await transport.send(.init(model: model, effort: effort, account: account,
            slot: slot, consent: consent, message: message))
        if outcome.quietSkip { return .quietSkip }
        switch outcome {
        case .delivered: return .sent
        case .deliveryUnknown: return .deliveryUnknown
        default: return .blocked
        }
    }
}
