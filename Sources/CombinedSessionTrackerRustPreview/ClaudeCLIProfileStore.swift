import CryptoKit
import Foundation
import GPTTrackerFeature

/// Mirrors the private, email-derived account scope emitted by the Claude CLI
/// helper. The email is never included in the public account ID.
enum ClaudeCLIAccountIdentity {
    static func accountScope(forEmail email: String) -> String? {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = normalized.split(separator: "@", omittingEmptySubsequences: false)
        guard normalized.utf8.count <= 254,
              parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !normalized.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains) else {
            return nil
        }
        var input = Data("session-pinger.claude.account.v1\0".utf8)
        input.append(contentsOf: normalized.utf8)
        let hex = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
    }

    static func accountID(forEmail email: String) -> String? {
        accountScope(forEmail: email).map { "claude:\($0)" }
    }
}

/// Uses the shared bundle-scoped layout for one official Claude Code CLI
/// configuration directory per profile. The CLI owns all credential IO.
struct ClaudeCLIProfileStore {
    enum StoreError: Error, Equatable {
        case invalidProfile
    }

    private let storageLayout: MultiAccountStorageLayout

    init(storageLayout: MultiAccountStorageLayout) {
        self.storageLayout = storageLayout
    }

    static func defaultDirectory(for profile: MultiAccountProfile) -> String? {
        guard let layout = try? MultiAccountStorageLayout(
            bundleIdentifier: RustPreviewIdentity.bundleIdentifier
        ) else {
            return nil
        }
        let store = ClaudeCLIProfileStore(storageLayout: layout)
        guard let url = try? store.directoryURL(for: profile) else { return nil }
        return url.path
    }

    func directoryURL(for profile: MultiAccountProfile) throws -> URL {
        guard profile.provider == .claude,
              !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidProfile
        }
        do {
            return try storageLayout.profileDirectory(for: .claude, profileKey: profile.id)
        } catch {
            throw StoreError.invalidProfile
        }
    }
}
