import AppKit
import Foundation
import GPTTrackerFeature

@MainActor
enum TrackerProductionHandoff {
    private static let candidateBundle = "com.proxsyi.sessiontracker.appserver-candidate"
    private static let migrationFlag = "cli-profile-metadata-imported-v1"

    static var olderPingerRunning: Bool {
        guard RustPreviewIdentity.isProduction else { return false }
        return [candidateBundle, RustPreviewIdentity.liveDevBundleIdentifier].contains {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).filter { !$0.isTerminated }.isEmpty
        }
    }

    /// The first 0.2.0 build copied names from the private development registry.
    /// Repair only matching, still-signed-out imports. Keep accounts and settings
    /// the user configured in production; never create profiles on a fresh install.
    static func repairImportedLabelsIfNeeded(in destination: MultiAccountStorageLayout) {
        guard RustPreviewIdentity.isProduction,
              destination.bundleIdentifier == RustPreviewIdentity.productionBundleIdentifier,
              RustPreviewIdentity.appPreferences.bool(forKey: migrationFlag),
              let preview = try? MultiAccountStorageLayout(bundleIdentifier: RustPreviewIdentity.liveDevBundleIdentifier),
              let registry = readPrivateMetadata(preview.accountRegistryURL),
              let source = try? JSONDecoder().decode(MultiAccountStore.self, from: registry),
              source.schemaVersion == MultiAccountStore.currentSchemaVersion,
              readPrivateMetadata(destination.accountRegistryURL) != nil
        else { return }

        let file = MultiAccountStoreFile(fileURL: destination.accountRegistryURL)
        let existing = file.load()
        let repaired = anonymizingImportedLabels(in: existing, matching: source)
        if repaired.profiles.map(\.label) != existing.profiles.map(\.label) {
            try? file.save(repaired)
        }
    }

    static func anonymizingImportedLabels(in existing: MultiAccountStore, matching source: MultiAccountStore) -> MultiAccountStore {
        var result = existing
        result.profiles = existing.profiles.map { profile in
            guard profile.authState == .signedOut,
                  source.profiles.contains(where: { $0.id == profile.id && $0.provider == profile.provider &&
                      $0.label == profile.label }) else { return profile }
            var cleaned = profile
            cleaned.label = profile.provider.displayName
            return cleaned
        }
        return result
    }

    private static func readPrivateMetadata(_ location: URL) -> Data? {
        let file = location.standardizedFileURL
        guard file.resolvingSymlinksInPath().path == file.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue, permissions & 0o022 == 0,
              let bytes = (attributes[.size] as? NSNumber)?.intValue, (1...1_000_000).contains(bytes)
        else { return nil }
        return try? Data(contentsOf: file)
    }
}
