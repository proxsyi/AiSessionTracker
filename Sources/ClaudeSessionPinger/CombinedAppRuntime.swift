import Foundation

/// Runtime guard shared by the combined app entry point and its isolated
/// fixture-preview bundle. Production behavior is unchanged for every other
/// bundle identifier.
enum CombinedAppRuntime {
    static let fixturePreviewBundleIdentifier = "com.proxsyi.sessiontracker.rustpreview"
    static let claudeDefaultsSuiteName = "com.proxsyi.sessiontracker.rustpreview.claude"
    static let previewStorageFolderName = "SessionTrackerRustPreview"

    static func isFixturePreview(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == fixturePreviewBundleIdentifier
    }

    static func allowsNotificationVerification(bundleIdentifier: String?) -> Bool {
        !isFixturePreview(bundleIdentifier: bundleIdentifier)
    }

    enum IsolatedDefaultsError: Error {
        case suiteUnavailable(String)
    }

    static func makeIsolatedDefaults(
        suiteName: String,
        factory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) throws -> UserDefaults {
        guard let defaults = factory(suiteName) else {
            throw IsolatedDefaultsError.suiteUnavailable(suiteName)
        }
        return defaults
    }

    static func claudeDefaults() -> UserDefaults {
        do {
            return try makeIsolatedDefaults(suiteName: claudeDefaultsSuiteName)
        } catch {
            preconditionFailure("Unable to create isolated Claude preview defaults: \(error)")
        }
    }

    static func historyURL(named filename: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent(previewStorageFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(filename)
    }
}
