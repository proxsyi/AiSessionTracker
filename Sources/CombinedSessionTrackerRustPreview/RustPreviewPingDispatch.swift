import CryptoKit
import Foundation
import GPTTrackerFeature
import TrackerDesignSystem

/// Dispatch only through the shipped, bounded quota-gated CLI runners.
enum RustPreviewPingDispatch {
    static func scope(for profile: MultiAccountProfile) -> UUID? {
        guard profile.authState == .signedIn, let identity = profile.providerAccountId else { return nil }
        switch profile.provider {
        case .claude:
            guard identity.hasPrefix("claude:") else { return nil }
            return UUID(uuidString: String(identity.dropFirst("claude:".count)))
        case .codex:
            guard !identity.isEmpty, identity.utf8.count <= 256,
                  !identity.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            var input = Data("session-pinger.codex.account.v1\0".utf8)
            input.append(contentsOf: identity.utf8)
            let hex = SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
            return UUID(uuidString: "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))")
        }
    }

    static func send(profile: MultiAccountProfile, expected: UUID, options: RustPreviewPingScheduler.PingOptions, date: Date,
                     storage: URL, cli: String, profileDirectory: URL) async -> TrackerTerminalPingSchedule.Result {
        guard scope(for: profile) == expected,
              RustPreviewIdentity.isLiveBuild
        else { return .blocked }
        let provider = profile.provider
        let helperName = provider == .claude ? "ais-claude-cli-ping" : "ais-codex-cli-ping"
        guard let helper = Bundle.main.path(forResource: helperName, ofType: nil),
              FileManager.default.isExecutableFile(atPath: helper)
        else { return .blocked }
        let config = profileDirectory.standardizedFileURL.path
        guard profileDirectory.isFileURL, profileDirectory.resolvingSymlinksInPath().path == config else { return .blocked }
        let workspace: URL
        let ledger: URL
        do {
            let key = "\(provider.rawValue)-\(expected.uuidString.lowercased())"
            let base = storage.appendingPathComponent("ScheduledPings", isDirectory: true)
            let root = base.appendingPathComponent(key, isDirectory: true)
            workspace = root.appendingPathComponent("Workspace", isDirectory: true)
            ledger = root.appendingPathComponent("Ledger", isDirectory: true)
            for directory in [base, root, workspace, ledger] {
                if !FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
                guard directory.resolvingSymlinksInPath().path == directory.path,
                      attrs[.type] as? FileAttributeType == .typeDirectory,
                      (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700
                else { return .blocked }
            }
        } catch { return .blocked }
        var request: [String: Any] = [
            "scheduled_at": Int64(date.timeIntervalSince1970.rounded(.down)),
            "account_scope": expected.uuidString.lowercased(), "acknowledged_live_ping": true,
            "model": options.model, "message": options.text, "chat_per_model": true
        ]
        if let effort = options.effort { request["effort"] = effort }
        let result: [String: Any]?
        if provider == .claude {
            guard let bridge = Bundle.main.path(forResource: "ais-claude-cli", ofType: nil) else { return .blocked }
            guard let data = try? JSONSerialization.data(withJSONObject: request) else { return .blocked }
            result = try? await CodexRustBridge.runClaudePingHelper(executable: helper,
                arguments: [bridge, cli, workspace.path, ledger.path], stdin: data, claudeConfigDirectory: config)
        } else {
            guard let identity = profile.providerAccountId, let binding = CodexSeatBinding(identity) else { return .blocked }
            if let email = profile.email {
                guard let hash = CodexSeatBinding.emailHash(email), binding.seatHash == nil || binding.seatHash == hash else { return .blocked }
            }
            if let hash = binding.expectedHash(email: profile.email) { request["expected_seat_hash"] = hash }
            if binding.seatHash != nil { request["seat_binding"] = identity }
            guard let data = try? JSONSerialization.data(withJSONObject: request) else { return .blocked }
            result = try? await CodexRustBridge.runBoundCodexPingHelper(executable: helper,
                arguments: [cli, workspace.path, ledger.path], stdin: data, profileHome: profileDirectory)
        }
        switch result?["status"] as? String {
        case "delivered": return .sent
        case "skipped_limit", "already_attempted": return .quietSkip
        case let status? where status.hasPrefix("blocked_"): return .blocked
        default: return .deliveryUnknown
        }
    }
}
