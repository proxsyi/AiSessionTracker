import CryptoKit
import Darwin
import Foundation

/// Shared, app-scoped storage layout for non-secret account metadata and
/// provider-owned CLI homes. Production and preview callers pass their own
/// bundle identifier, so they share the layout without sharing credentials.
public struct MultiAccountStorageLayout {
    public enum Provider: String, CaseIterable {
        case codex
        case claude
    }

    public enum StorageError: Error, Equatable {
        case invalidApplicationSupportURL
        case invalidBundleIdentifier
        case invalidProfileKey
        case unsafeDirectory
        case backupExclusionFailed
    }

    public let bundleIdentifier: String
    public let rootURL: URL
    public let accountRegistryURL: URL
    public let cliDirectoryURL: URL

    private let fileManager: FileManager
    private let appScopedURL: URL

    public init(
        applicationSupportURL: URL,
        bundleIdentifier: String,
        fileManager: FileManager = .default
    ) throws {
        let supportURL = applicationSupportURL.standardizedFileURL
        guard supportURL.isFileURL,
              supportURL.path.hasPrefix("/"),
              bundleIdentifier.range(
                of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#,
                options: .regularExpression
              ) != nil else {
            if !supportURL.isFileURL || !supportURL.path.hasPrefix("/") {
                throw StorageError.invalidApplicationSupportURL
            }
            throw StorageError.invalidBundleIdentifier
        }

        self.bundleIdentifier = bundleIdentifier
        self.fileManager = fileManager
        self.appScopedURL = supportURL.appendingPathComponent(bundleIdentifier, isDirectory: true)
        self.rootURL = appScopedURL
            .appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .standardizedFileURL
        self.accountRegistryURL = rootURL.appendingPathComponent("accounts.v1.json", isDirectory: false)
        self.cliDirectoryURL = rootURL.appendingPathComponent("cli", isDirectory: true)
    }

    /// Resolve the user's Application Support directory dynamically, matching
    /// the location used by both sandboxed and ordinary macOS app builds.
    public init(bundleIdentifier: String, fileManager: FileManager = .default) throws {
        let supportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        try self.init(
            applicationSupportURL: supportURL,
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        )
    }

    public func cliProfileRoot(for provider: Provider) -> URL {
        cliDirectoryURL.appendingPathComponent(provider.rawValue, isDirectory: true)
    }

    /// Derive a deterministic, non-identifying directory from a stable profile
    /// key. The key itself is never written into the path.
    public func profileDirectory(for provider: Provider, profileKey: String) throws -> URL {
        guard !profileKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StorageError.invalidProfileKey
        }
        let material = Data("session-tracker.profile-storage.v1\0\(provider.rawValue)\0\(profileKey)".utf8)
        let digest = SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
        return cliProfileRoot(for: provider).appendingPathComponent(digest, isDirectory: true)
    }

    /// Create the account-registry directory tree with private permissions.
    /// The registry remains eligible for normal Application Support backups.
    @discardableResult
    public func prepareRegistryDirectory() throws -> URL {
        try prepareCommonDirectories()
        return rootURL
    }

    /// Prepare a provider root for official CLI state and exclude that subtree
    /// from backups. Credentials remain owned by the official CLI.
    @discardableResult
    public func prepareCLIProfileRoot(for provider: Provider) throws -> URL {
        try prepareCommonDirectories()
        try ensurePrivateDirectory(cliDirectoryURL)
        let providerRoot = cliProfileRoot(for: provider)
        try ensurePrivateDirectory(providerRoot)
        try excludeFromBackup(cliDirectoryURL)
        try excludeFromBackup(providerRoot)
        return providerRoot
    }

    /// Prepare one private provider home. Each profile directory is also
    /// excluded explicitly so its backup policy does not depend on inheritance.
    @discardableResult
    public func prepareCLIProfileDirectory(for provider: Provider, profileKey: String) throws -> URL {
        _ = try prepareCLIProfileRoot(for: provider)
        let profileURL = try profileDirectory(for: provider, profileKey: profileKey)
        try ensurePrivateDirectory(profileURL)
        try excludeFromBackup(profileURL)
        return profileURL
    }

    private func prepareCommonDirectories() throws {
        let directories = [
            appScopedURL,
            appScopedURL.appendingPathComponent("Profiles", isDirectory: true),
            rootURL
        ]
        for directory in directories {
            try ensurePrivateDirectory(directory)
        }
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        try Self.preparePrivateDirectory(at: url, fileManager: fileManager)
    }

    /// Create one app-owned directory without following any existing symlink
    /// component and enforce private POSIX permissions on the leaf.
    public static func preparePrivateDirectory(
        at url: URL,
        fileManager: FileManager = .default
    ) throws {
        guard Self.pathComponentsAreSafeDirectories(url) else { throw StorageError.unsafeDirectory }
        do {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            guard fileManager.fileExists(atPath: url.path) else { throw StorageError.unsafeDirectory }
        }
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true,
              Self.pathComponentsAreSafeDirectories(url) else {
            throw StorageError.unsafeDirectory
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            let permissions = try fileManager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            guard let permissions, permissions.intValue & 0o7777 == 0o700 else {
                throw StorageError.unsafeDirectory
            }
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.unsafeDirectory
        }
    }

    static func pathComponentsAreSafeDirectories(_ url: URL) -> Bool {
        guard url.isFileURL, url.standardizedFileURL.path.hasPrefix("/") else { return false }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(component, isDirectory: true)
            var info = stat()
            let result = current.path.withCString { lstat($0, &info) }
            if result == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { return false }
            } else if errno == ENOENT {
                return true
            } else {
                return false
            }
        }
        return true
    }

    private func excludeFromBackup(_ url: URL) throws {
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var targetURL = url
            try targetURL.setResourceValues(values)
            let readback = try targetURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            guard readback.isExcludedFromBackup == true else {
                throw StorageError.backupExclusionFailed
            }
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.backupExclusionFailed
        }
    }
}
