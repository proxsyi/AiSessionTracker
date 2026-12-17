import Foundation

/// Production read-only access to Codex usage and catalog through the app-owned
/// app-server profile. The host Codex profile and web-cookie account are never
/// used as implicit fallback identities.
@MainActor
struct CodexAppServerProductionSource {
    let profileStore: CodexAppServerProfileStore
    let helperPath: String
    let executablePath: String
    var arguments: [String] = []

    static func production(
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> CodexAppServerProductionSource? {
        guard let bundleIdentifier = bundle.bundleIdentifier,
              let helperPath = CodexRustBridge.bundledHelperPath(),
              FileManager.default.isExecutableFile(atPath: helperPath),
              let executablePath = CodexExecutableLocator.locate(fileManager: fileManager) else {
            return nil
        }
        let supportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support", isDirectory: true)
        guard let profileStore = try? CodexAppServerProfileStore(
            applicationSupportURL: supportURL,
            bundleIdentifier: bundleIdentifier
        ) else {
            return nil
        }
        return CodexAppServerProductionSource(
            profileStore: profileStore,
            helperPath: helperPath,
            executablePath: executablePath
        )
    }

    func fetchUsageSnapshot() async -> GPTUsage? {
        guard (try? profileStore.hasStoredCredentials()) == true else { return nil }
        let bridge = CodexRustBridge(
            helperPath: helperPath,
            codexHomePath: profileStore.codexHomeURL.path
        )
        let refreshed = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge,
            executable: executablePath,
            arguments: arguments
        )
        return GPTUsage(
            tracks: refreshed.tracks,
            blockedFeatures: [],
            planType: refreshed.planType,
            fetchedAt: Date(),
            sourceWarnings: refreshed.warning.map { [$0] } ?? []
        )
    }

    func fetchModelCatalog() async -> [ChatGPTModelOption]? {
        guard (try? profileStore.hasStoredCredentials()) == true else { return nil }
        let bridge = CodexRustBridge(
            helperPath: helperPath,
            codexHomePath: profileStore.codexHomeURL.path
        )
        return await UsageChecker.refreshCodexCatalogFromRustBridge(
            bridge: bridge,
            executable: executablePath,
            arguments: arguments
        )
    }
}
