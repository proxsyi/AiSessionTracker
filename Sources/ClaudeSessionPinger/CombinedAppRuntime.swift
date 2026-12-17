import Foundation

/// Runtime guard shared by the combined app entry point and its isolated
/// fixture-preview bundle. Production behavior is unchanged for every other
/// bundle identifier.
enum CombinedAppRuntime {
    static let fixturePreviewBundleIdentifier = "com.proxsyi.sessiontracker.rustpreview"
    static let claudeDefaultsSuiteName = "com.proxsyi.sessiontracker.rustpreview.claude"
    static let previewStorageFolderName = "SessionTrackerRustPreview"
    static let sideBySideCandidateBundleIdentifier = "com.proxsyi.sessiontracker.appserver-candidate"

    /// The signed, local CLI candidate must work when opened from Finder.
    /// Unmarked bundles keep their existing flags-only and offline behavior.
    static func effectiveArguments(bundleIdentifier: String?, installedTerminalCandidate: Bool,
                                   arguments: [String]) -> [String] {
        guard bundleIdentifier == sideBySideCandidateBundleIdentifier, installedTerminalCandidate,
              !arguments.contains("--offline-side-by-side-test") else { return arguments }
        let installedFlags = ["--terminal-metadata", "--allow-live-provider-actions", "--terminal-ping-schedules"]
        return arguments + installedFlags.filter { !arguments.contains($0) }
    }

    static func isFixturePreview(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == fixturePreviewBundleIdentifier
    }

    static func isOfflineSideBySideTest(bundleIdentifier: String?, arguments: [String]) -> Bool {
        bundleIdentifier == sideBySideCandidateBundleIdentifier
            && (arguments.contains("--offline-side-by-side-test")
                || !arguments.contains("--allow-live-provider-actions"))
    }

    static func usesCodexAppServer(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == sideBySideCandidateBundleIdentifier
    }

    static func usesTerminalMetadata(bundleIdentifier: String?, arguments: [String]) -> Bool {
        bundleIdentifier == sideBySideCandidateBundleIdentifier
            && arguments.contains("--terminal-metadata")
            && arguments.contains("--allow-live-provider-actions")
            && !arguments.contains("--offline-side-by-side-test")
    }

    static func usesTerminalSchedules(bundleIdentifier: String?, arguments: [String]) -> Bool {
        usesTerminalMetadata(bundleIdentifier: bundleIdentifier, arguments: arguments)
            && arguments.contains("--terminal-ping-schedules")
            && !arguments.contains("--verify-terminal-metadata")
    }

    static func shouldReadStoredCredentials(bundleIdentifier: String?, arguments: [String]) -> Bool {
        !isFixturePreview(bundleIdentifier: bundleIdentifier)
            && !isOfflineSideBySideTest(bundleIdentifier: bundleIdentifier, arguments: arguments)
            && !usesTerminalMetadata(bundleIdentifier: bundleIdentifier, arguments: arguments)
    }

    static func sideBySideClaudeUsage(observedAt: Date = Date()) -> ClaudeUsage {
        ClaudeUsage(
            planType: "fixture-plan",
            sessionPercent: 34,
            sessionResetsAt: observedAt.addingTimeInterval(7_200),
            weeklyPercent: 12,
            weeklyResetsAt: observedAt.addingTimeInterval(259_200),
            fetchedAt: observedAt
        )
    }

    static func selectedHistoryURL(
        named filename: String,
        bundleIdentifier: String?,
        applicationSupportURL: URL? = nil
    ) -> URL? {
        if isFixturePreview(bundleIdentifier: bundleIdentifier) {
            return historyURL(named: filename)
        }
        guard bundleIdentifier == sideBySideCandidateBundleIdentifier else { return nil }
        do {
            return try sideBySideCandidateHistoryURL(
                named: filename,
                bundleIdentifier: bundleIdentifier,
                applicationSupportURL: applicationSupportURL
            )
        } catch {
            preconditionFailure("Side-by-side history isolation could not be prepared.")
        }
    }

    static func sideBySideCandidateHistoryURL(
        named filename: String,
        bundleIdentifier: String?,
        applicationSupportURL: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        guard bundleIdentifier == sideBySideCandidateBundleIdentifier,
              !filename.isEmpty,
              filename != ".",
              filename != "..",
              URL(fileURLWithPath: filename).lastPathComponent == filename else {
            throw SideBySideHistoryError.invalidIdentityOrFilename
        }
        let supportURL = applicationSupportURL
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(
                "Library/Application Support", isDirectory: true)
        guard supportURL.isFileURL,
              supportURL.path.hasPrefix("/"),
              directoryIsSafe(supportURL) else {
            throw SideBySideHistoryError.unsafeStorageDirectory
        }
        let root = supportURL.appendingPathComponent("SessionTrackerCandidates", isDirectory: true)
        let candidateDirectory = root.appendingPathComponent(sideBySideCandidateBundleIdentifier, isDirectory: true)
        try ensurePrivateDirectory(root, fileManager: fileManager)
        try ensurePrivateDirectory(candidateDirectory, fileManager: fileManager)
        return candidateDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    enum SideBySideHistoryError: Error {
        case invalidIdentityOrFilename
        case unsafeStorageDirectory
    }

    private static func directoryIsSafe(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true else { return false }
        return true
    }

    private static func ensurePrivateDirectory(_ url: URL, fileManager: FileManager) throws {
        var values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if values == nil {
            do {
                try fileManager.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
            } catch {
                values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values == nil { throw SideBySideHistoryError.unsafeStorageDirectory }
            }
            values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        }
        guard let values, values.isSymbolicLink != true, values.isDirectory == true else {
            throw SideBySideHistoryError.unsafeStorageDirectory
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            let permissions = try fileManager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            guard let permissions, permissions.intValue & 0o7777 == 0o700 else {
                throw SideBySideHistoryError.unsafeStorageDirectory
            }
        } catch let error as SideBySideHistoryError {
            throw error
        } catch {
            throw SideBySideHistoryError.unsafeStorageDirectory
        }
    }

    static func shouldConfigureNotifications(bundleIdentifier: String?, arguments: [String]) -> Bool {
        !isFixturePreview(bundleIdentifier: bundleIdentifier)
            && !isOfflineSideBySideTest(bundleIdentifier: bundleIdentifier, arguments: arguments)
            && !usesTerminalMetadata(bundleIdentifier: bundleIdentifier, arguments: arguments)
    }

    static func configureNotificationsIfAllowed(
        bundleIdentifier: String?,
        arguments: [String],
        configure: () -> Void
    ) {
        guard shouldConfigureNotifications(bundleIdentifier: bundleIdentifier, arguments: arguments) else { return }
        configure()
    }

    static func allowsNotificationVerification(bundleIdentifier: String?, arguments: [String]) -> Bool {
        shouldConfigureNotifications(bundleIdentifier: bundleIdentifier, arguments: arguments)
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
