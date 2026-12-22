import CryptoKit
import Foundation

/// A provider workspace ID is not a unique member identity. A second
/// verified seat uses a compound key; legacy raw bindings stay stable.
public struct CodexSeatBinding: Sendable {
    public let workspace: String
    public let seatHash: String?
    public static let prefix = "codex-seat-v1:"

    public init?(_ identity: String) {
        guard !identity.isEmpty, identity.utf8.count <= 1024,
              !identity.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if identity.hasPrefix(Self.prefix) {
            let rest = identity.dropFirst(Self.prefix.count)
            guard let last = rest.lastIndex(of: ":") else { return nil }
            let workspace = String(rest[..<last])
            let hash = String(rest[rest.index(after: last)...])
            guard !workspace.isEmpty, Self.validHash(hash) else { return nil }
            self.workspace = workspace
            self.seatHash = hash
        } else {
            self.workspace = identity
            self.seatHash = nil
        }
    }

    public static func emailHash(_ email: String) -> String? {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, normalized.utf8.count <= 320,
              !normalized.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func validHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public func expectedHash(email: String?) -> String? {
        seatHash ?? email.flatMap(Self.emailHash)
    }
}
