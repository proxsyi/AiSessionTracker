import Foundation
import Darwin

/// Errors exposed to the Settings layer are fixed and contain no account data.
enum CodexAppServerProfileStoreError: LocalizedError {
    case invalidBundleIdentifier
    case unsafeProfilePath
    case profileWriteFailed

    var errorDescription: String? {
        switch self {
        case .invalidBundleIdentifier:
            return "The isolated Codex profile identity is invalid."
        case .unsafeProfilePath:
            return "The isolated Codex profile path is not a private directory."
        case .profileWriteFailed:
            return "The isolated Codex profile could not be prepared."
        }
    }
}

/// Owns the per-bundle CODEX_HOME used by the app-server route. The folder is
/// deliberately separate from the host's `~/.codex` and uses Codex's file
/// credential backend; this type never reads Keychain or launches Codex.
struct CodexAppServerProfileStore {
    let codexHomeURL: URL
    private let applicationSupportURL: URL

    init(applicationSupportURL: URL, bundleIdentifier: String) throws {
        guard applicationSupportURL.isFileURL,
              applicationSupportURL.path.hasPrefix("/"),
              bundleIdentifier.range(
                of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#,
                options: .regularExpression
              ) != nil else {
            throw CodexAppServerProfileStoreError.invalidBundleIdentifier
        }
        self.applicationSupportURL = applicationSupportURL.standardizedFileURL
        self.codexHomeURL = applicationSupportURL
            .appendingPathComponent("Session Tracker", isDirectory: true)
            .appendingPathComponent("CodexAppServer", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .standardizedFileURL
    }

    /// Create/repair the dedicated profile directory and enforce file-backed
    /// credentials before the app-server is ever launched.
    func prepare(fileManager: FileManager = .default) throws {
        let sessionTrackerURL = applicationSupportURL
            .appendingPathComponent("Session Tracker", isDirectory: true)
            .standardizedFileURL
        let profilesURL = sessionTrackerURL
            .appendingPathComponent("CodexAppServer", isDirectory: true)
            .standardizedFileURL

        try ensureDirectory(applicationSupportURL, fileManager: fileManager, private: false)
        try ensureDirectory(sessionTrackerURL, fileManager: fileManager, private: false)
        try ensureDirectory(profilesURL, fileManager: fileManager, private: true)
        try ensureDirectory(codexHomeURL, fileManager: fileManager, private: true)
        try writePrivateConfig(fileManager: fileManager)
    }

    /// Report local app-server credentials without reading or returning their contents.
    func hasStoredCredentials() throws -> Bool {
        let directoryDescriptor = codexHomeURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        guard directoryDescriptor >= 0 else {
            if errno == ENOENT { return false }
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        defer { _ = close(directoryDescriptor) }

        var authInfo = stat()
        let lookup = "auth.json".withCString {
            fstatat(directoryDescriptor, $0, &authInfo, AT_SYMLINK_NOFOLLOW)
        }
        guard lookup == 0 else {
            if errno == ENOENT { return false }
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }
        guard authInfo.st_mode & S_IFMT == S_IFREG,
              authInfo.st_mode & 0o077 == 0 else {
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        return true
    }

    /// Remove only the per-bundle file-backed Codex credential. All other
    /// profile files and the host user's Codex configuration remain untouched.
    func clearCredentials() throws {
        let directoryDescriptor = codexHomeURL.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        }
        guard directoryDescriptor >= 0 else {
            if errno == ENOENT { return }
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        defer { _ = close(directoryDescriptor) }

        var authInfo = stat()
        let lookup = "auth.json".withCString {
            fstatat(directoryDescriptor, $0, &authInfo, AT_SYMLINK_NOFOLLOW)
        }
        guard lookup == 0 else {
            if errno == ENOENT { return }
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }
        guard authInfo.st_mode & S_IFMT == S_IFREG else {
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        let removed = "auth.json".withCString {
            unlinkat(directoryDescriptor, $0, 0)
        }
        guard removed == 0 else { throw CodexAppServerProfileStoreError.profileWriteFailed }
        guard fsync(directoryDescriptor) == 0 else {
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }
    }

    private func pathComponentsAreSafeDirectories(_ url: URL) -> Bool {
        guard url.isFileURL, url.standardizedFileURL.path.hasPrefix("/") else { return false }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(component, isDirectory: true)
            var info = stat()
            let result = current.path.withCString { lstat($0, &info) }
            if result == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { return false }
            } else if errno == ENOENT {
                // No descendant can exist until this missing component is created.
                return true
            } else {
                return false
            }
        }
        return true
    }

    private func ensureDirectory(
        _ url: URL,
        fileManager: FileManager,
        private: Bool
    ) throws {
        guard pathComponentsAreSafeDirectories(url) else {
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        var values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if values == nil {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                // Another same-user process may have created it concurrently;
                // the exact type and symlink checks below decide whether it is safe.
                values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values == nil { throw CodexAppServerProfileStoreError.unsafeProfilePath }
            }
            values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        }
        guard let values, values.isSymbolicLink != true, values.isDirectory == true,
              pathComponentsAreSafeDirectories(url) else {
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }
        if `private` {
            do {
                try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                let permissions = try fileManager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
                guard let permissions, permissions.intValue & 0o7777 == 0o700 else {
                    throw CodexAppServerProfileStoreError.unsafeProfilePath
                }
            } catch let error as CodexAppServerProfileStoreError {
                throw error
            } catch {
                throw CodexAppServerProfileStoreError.unsafeProfilePath
            }
        }
    }

    private func writePrivateConfig(fileManager: FileManager) throws {
        let configURL = codexHomeURL.appendingPathComponent("config.toml", isDirectory: false)
        if let values = try? configURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
           values.isSymbolicLink == true || values.isRegularFile != true {
            throw CodexAppServerProfileStoreError.unsafeProfilePath
        }

        let contents = Data("cli_auth_credentials_store = \"file\"\n".utf8)
        let flags = O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW
        let descriptor = configURL.path.withCString { open($0, flags, mode_t(0o600)) }
        guard descriptor >= 0 else { throw CodexAppServerProfileStoreError.profileWriteFailed }
        defer { _ = close(descriptor) }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }

        do {
            try contents.withUnsafeBytes { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(
                        descriptor,
                        baseAddress.advanced(by: offset),
                        buffer.count - offset
                    )
                    guard written > 0 else { throw CodexAppServerProfileStoreError.profileWriteFailed }
                    offset += written
                }
            }
            guard fsync(descriptor) == 0 else {
                throw CodexAppServerProfileStoreError.profileWriteFailed
            }
        } catch let error as CodexAppServerProfileStoreError {
            throw error
        } catch {
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }

        do {
            let attributes = try fileManager.attributesOfItem(atPath: configURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o7777 == 0o600 else {
                throw CodexAppServerProfileStoreError.unsafeProfilePath
            }
        } catch let error as CodexAppServerProfileStoreError {
            throw error
        } catch {
            throw CodexAppServerProfileStoreError.profileWriteFailed
        }
    }
}
