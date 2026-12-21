import Foundation
import GPTTrackerFeature

/// Deterministic, non-credential sample profiles for the fixture-only menu
/// bar preview. All preview state stays under the project build directory.
@MainActor
enum RustPreviewMenuBarFixtureModel {
    static func make() -> RustPreviewAppModel {
        // Only the explicitly opted-in development bundle can run the
        // official Codex sign-in. Never share its registry or CLI home
        // with the installed app or the ordinary fixture build.
        let liveLayout: MultiAccountStorageLayout?
#if RUST_PREVIEW_DEVELOPMENT_WINDOW && RUST_PREVIEW_ENABLE_CODEX_SIGN_IN
        let liveBundleID = "com.proxsyi.sessiontracker.rustpreview.menubardev.signin"
        if Bundle.main.bundleIdentifier == liveBundleID,
           let layout = try? MultiAccountStorageLayout(bundleIdentifier: liveBundleID) {
            liveLayout = layout
        } else {
            liveLayout = nil
        }
#else
        liveLayout = nil
#endif
        let accountStoreFile = MultiAccountStoreFile(
            fileURL: liveLayout?.accountRegistryURL ?? RustPreviewProjectDataDirectory.fileURL(
                named: "preview-menu-bar-accounts.json",
                sourceFilePath: #filePath
            )
        )
        if liveLayout == nil, !FileManager.default.fileExists(atPath: accountStoreFile.fileURL.path) {
            try? accountStoreFile.save(sampleStore)
        }

        let displaySettings = RustPreviewAccountDisplaySettingsModel(
            fileURL: liveLayout?.rootURL.appendingPathComponent("account-display-settings.json") ?? RustPreviewProjectDataDirectory.fileURL(
                named: "preview-menu-bar-account-display-settings.json",
                sourceFilePath: #filePath
            )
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
