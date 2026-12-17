import Foundation

/// Reads the account signed in to the installed Codex CLI. Never loads
/// the Tracker's website cookie or app-owned device-login profile.
enum CodexTerminalMetadataSource {
    private static func locate() -> (CodexRustBridge, String)? {
        guard let helper = CodexRustBridge.bundledHelperPath(),
              let executable = CodexExecutableLocator.locate(),
              FileManager.default.isExecutableFile(atPath: helper) else { return nil }
        return (CodexRustBridge(helperPath: helper), executable)
    }

    static func usage() async -> GPTUsage? {
        guard let (bridge, executable) = locate() else { return nil }
        let snapshot = await UsageChecker.refreshCodexTracksFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["app-server"]
        )
        guard !snapshot.tracks.isEmpty else { return nil }
        return GPTUsage(tracks: snapshot.tracks, blockedFeatures: [], planType: snapshot.planType,
                        fetchedAt: Date(), sourceWarnings: snapshot.warning.map { [$0] } ?? [])
    }

    static func models() async -> [ChatGPTModelOption]? {
        guard let (bridge, executable) = locate() else { return nil }
        return await UsageChecker.refreshCodexCatalogFromRustBridge(
            bridge: bridge, executable: executable, arguments: ["app-server"]
        )
    }
}
