import AppKit
import Foundation
import GPTTrackerFeature

@MainActor
enum TrackerProductionHandoff {
    private static let candidateBundle = "com.proxsyi.sessiontracker.appserver-candidate"
    private static let migrationFlag = "cli-profile-metadata-imported-v1"
    private static let displayFilename = "account-display-settings.json"

    static var olderPingerRunning: Bool {
        guard RustPreviewIdentity.isProduction else { return false }
        return [candidateBundle, RustPreviewIdentity.liveDevBundleIdentifier].contains {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).filter { !$0.isTerminated }.isEmpty
        }
    }

    static func migrateIfNeeded(to destination: MultiAccountStorageLayout) {
        guard RustPreviewIdentity.isProduction,
              destination.bundleIdentifier == RustPreviewIdentity.productionBundleIdentifier,
              let preview = try? MultiAccountStorageLayout(bundleIdentifier: RustPreviewIdentity.liveDevBundleIdentifier),
              let previous = UserDefaults(suiteName: RustPreviewIdentity.liveDevBundleIdentifier + ".preferences")
        else { return }
        let preferences = RustPreviewIdentity.appPreferences
        guard !preferences.bool(forKey: migrationFlag) else { return }

        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.accountRegistryURL.path),
              !fm.fileExists(atPath: destination.rootURL.appendingPathComponent(displayFilename).path)
        else { return }
        if let registryData = readPrivateMetadata(preview.accountRegistryURL),
           let existing = try? JSONDecoder().decode(MultiAccountStore.self, from: registryData),
           existing.schemaVersion == MultiAccountStore.currentSchemaVersion, !existing.profiles.isEmpty {
            do {
                _ = try destination.prepareRegistryDirectory()
                // Only local profile metadata crosses the boundary. Official
                // provider login creates a new CLI state directory as usual.
                try MultiAccountStoreFile(fileURL: destination.accountRegistryURL).save(signedOutCopy(existing))
                let displayFrom = preview.rootURL.appendingPathComponent(displayFilename)
                let displayTo = destination.rootURL.appendingPathComponent(displayFilename)
                if !fm.fileExists(atPath: displayTo.path), let data = readPrivateMetadata(displayFrom) {
                    try data.write(to: displayTo, options: [.withoutOverwriting])
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: displayTo.path)
                }
                for key in ["menuIcon", "menuClaude", "menuCodex", "menuClaudeWindow", "menuCodexWindow",
                            "menuClaudeProfile", "menuCodexProfile", "menuClaudeWeeklyOverride", "menuCodexWeeklyOverride",
                            "commandIShortcutEnabled"] where preferences.object(forKey: key) == nil {
                    if let value = previous.object(forKey: key), value is String || value is Bool { preferences.set(value, forKey: key) }
                }
                if let pending = previous.data(forKey: "preview-shared-ping-plan-v1"),
                   let plan = try? JSONDecoder().decode(RustPreviewPingScheduler.Plan.self, from: pending), plan.valid {
                    RustPreviewPingerDraft.keepImportedPlanInactive(plan, defaults: preferences)
                }
                preferences.set(true, forKey: migrationFlag)
            } catch {
                // A subsequent launch never overwrites a production registry.
            }
        }
    }

    static func signedOutCopy(_ existing: MultiAccountStore) -> MultiAccountStore {
        var result = existing
        result.profiles = existing.profiles.map { previous in
            var profile = previous
            profile.authState = .signedOut
            profile.lastRefreshUnix = nil
            profile.lastRefreshFailed = false
            return profile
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
