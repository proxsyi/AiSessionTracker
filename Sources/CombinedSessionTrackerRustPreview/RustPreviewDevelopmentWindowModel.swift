import Foundation
import GPTTrackerFeature

/// Deterministic, non-credential sample profiles for the fixture-only menu
/// bar preview. All preview state stays under the project build directory.
@MainActor
enum RustPreviewMenuBarFixtureModel {
    static func make() -> RustPreviewAppModel {
        // Live builds have distinct bundle-scoped CLI stores. Never fall
        // back to fixture data with the public application identity.
        let liveLayout: MultiAccountStorageLayout?
#if TRACKER_PRODUCTION || (RUST_PREVIEW_DEVELOPMENT_WINDOW && RUST_PREVIEW_ENABLE_CODEX_SIGN_IN)
        if RustPreviewIdentity.isLiveBuild, let bundleID = Bundle.main.bundleIdentifier {
            liveLayout = try? MultiAccountStorageLayout(bundleIdentifier: bundleID)
        } else {
            liveLayout = nil
        }
#else
        liveLayout = nil
#endif
        if let liveLayout { TrackerProductionHandoff.repairImportedLabelsIfNeeded(in: liveLayout) }
        let productionUnavailable = RustPreviewIdentity.isProduction && liveLayout == nil
        let productionFallback = URL(fileURLWithPath: "/dev/null").appendingPathComponent("accounts.v1.json")
        let accountStoreFile = MultiAccountStoreFile(
            fileURL: liveLayout?.accountRegistryURL ?? (productionUnavailable ? productionFallback : RustPreviewProjectDataDirectory.fileURL(
                named: "preview-menu-bar-accounts.json",
                sourceFilePath: #filePath
            ))
        )
        if liveLayout == nil, !productionUnavailable, !FileManager.default.fileExists(atPath: accountStoreFile.fileURL.path) {
            try? accountStoreFile.save(sampleStore)
        }

        let displaySettings = RustPreviewAccountDisplaySettingsModel(
            fileURL: liveLayout?.rootURL.appendingPathComponent("account-display-settings.json") ?? (productionUnavailable ? productionFallback : RustPreviewProjectDataDirectory.fileURL(
                named: "preview-menu-bar-account-display-settings.json",
                sourceFilePath: #filePath
            ))
        )
        return RustPreviewAppModel(
            multiAccountStoreFile: accountStoreFile,
            accountDisplaySettings: displaySettings,
            allowsLiveSignIn: liveLayout != nil,
            codexPreviewCLIProfileStore: liveLayout.map { CodexPreviewCLIProfileStore(storageLayout: $0) },
            claudeEnrollmentCLI: liveLayout.flatMap { ClaudeProfileEnrollmentCLI.locate(layout: $0) }
        )
    }

    private static let sampleStore = MultiAccountStore(
        schemaVersion: MultiAccountStore.currentSchemaVersion,
        profiles: [
            profile("claude:preview-one", provider: .claude, label: "Claude preview account 1"),
            profile("claude:preview-two", provider: .claude, label: "Claude preview account 2"),
            profile("codex:preview-one", provider: .codex, label: "Codex preview account 1"),
            profile("codex:preview-two", provider: .codex, label: "Codex preview account 2")
        ],
        selections: [],
        migratedProviders: []
    )

    private static func profile(
        _ id: String,
        provider: MultiAccountProvider,
        label: String
    ) -> MultiAccountProfile {
        MultiAccountProfile(
            id: id,
            provider: provider,
            label: label,
            email: nil,
            workspaceId: nil,
            workspaceDisplayName: nil,
            authState: .stub,
            scheduleOwner: "\(id)-schedule",
            lastRefreshUnix: nil,
            lastRefreshFailed: false
        )
    }
}
