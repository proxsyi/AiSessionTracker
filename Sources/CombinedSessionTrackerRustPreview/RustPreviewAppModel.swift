import Combine
import Foundation
import GPTTrackerFeature

enum RustPreviewProjectDataDirectory {
    static func fileURL(named fileName: String, sourceFilePath: String) -> URL {
        let projectRoot = URL(fileURLWithPath: sourceFilePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
        return projectRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("preview-data", isDirectory: true)
            .appendingPathComponent(fileName)
            .standardizedFileURL
    }
}

/// Shared state for the fixture-only preview's menu page and native Settings
/// scene. Settings always receives an isolated, offline feature instance.
@MainActor
final class RustPreviewAppModel: ObservableObject {
    @Published var multiAccountStore: MultiAccountStore

    let multiAccountBridge: MultiAccountMenuBridge
    let multiAccountStoreFile: MultiAccountStoreFile
    let settingsFeature: GPTFeatureState

    init(
        multiAccountBridge: MultiAccountMenuBridge = MultiAccountMenuBridge(),
        multiAccountStoreFile: MultiAccountStoreFile? = nil,
        settingsFeature: GPTFeatureState? = nil
    ) {
        let resolvedStoreFile = multiAccountStoreFile ?? Self.defaultStoreFile()
        let historyURL: URL?
        if settingsFeature == nil {
            let url = Self.defaultHistoryFileURL()
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            historyURL = url
        } else {
            historyURL = nil
        }
        self.multiAccountBridge = multiAccountBridge
        self.multiAccountStoreFile = resolvedStoreFile
        self.multiAccountStore = resolvedStoreFile.load()
        self.settingsFeature = settingsFeature ?? GPTFeatureState(
            fixtureOnly: true,
            historyFileURL: historyURL,
            sideBySideOfflineMode: true
        )
    }

    func reloadMultiAccountStore() {
        multiAccountStore = multiAccountStoreFile.load()
    }

    private static func defaultStoreFile() -> MultiAccountStoreFile {
        MultiAccountStoreFile(fileURL: MultiAccountStoreFile.defaultFileURL())
    }

    static func defaultHistoryFileURL(sourceFilePath: String) -> URL {
        RustPreviewProjectDataDirectory.fileURL(
            named: "gpt-usage-history.json",
            sourceFilePath: sourceFilePath
        )
    }

    private static func defaultHistoryFileURL() -> URL {
        defaultHistoryFileURL(sourceFilePath: #filePath)
    }
}
