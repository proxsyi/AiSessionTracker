import Foundation
import GPTTrackerFeature

/// Isolated Codex CLI homes for preview profiles. Preparation is explicit and
/// happens only when the user starts sign-in; Codex remains the sole owner of
/// authentication and credential files.
struct CodexPreviewCLIProfileStore {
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
        let store = CodexPreviewCLIProfileStore(storageLayout: layout)
        return try? store.directoryURL(for: profile).path
    }

    /// Return the stable target for this app-owned profile without creating
    /// directories or reading/modifying any CLI-owned files.
    func directoryURL(for profile: MultiAccountProfile) throws -> URL {
        guard profile.provider == .codex,
              !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidProfile
        }
        do {
            return try storageLayout.profileDirectory(for: .codex, profileKey: profile.id)
        } catch {
            throw StoreError.invalidProfile
        }
    }

    /// Prepare the shared private, backup-excluded layout before launching
    /// Codex. The official CLI remains responsible for its own auth files.
    func prepareDirectory(for profile: MultiAccountProfile) throws -> URL {
        guard profile.provider == .codex,
              !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidProfile
        }
        return try storageLayout.prepareCLIProfileDirectory(for: .codex, profileKey: profile.id)
    }
}
