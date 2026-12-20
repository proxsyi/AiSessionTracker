import CryptoKit
import Darwin
import Foundation

/// Owns one isolated CODEX_HOME per preview profile beneath a caller-supplied
/// root. Production callers must provide a provider-owned CLI state directory.
/// The official Codex CLI owns authentication and all auth.json reads/writes;
/// this store creates only private profile directories and credential config.
struct CodexPreviewCLIProfileStore {
    enum StoreError: Error, Equatable {
        case invalidRoot
        case invalidProfile
        case unsafeDirectory
        case configWriteFailed
        case configConflict
    }

    private let cliHomeRootURL: URL
    private let bundleIdentifier: String
    private let fileManager: FileManager

    init(
        cliHomeRootURL: URL,
        bundleIdentifier: String,
        fileManager: FileManager = .default
    ) throws {
        guard cliHomeRootURL.isFileURL,
              cliHomeRootURL.standardizedFileURL == cliHomeRootURL,
              cliHomeRootURL.resolvingSymlinksInPath() == cliHomeRootURL,
              bundleIdentifier.range(
                of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#,
                options: .regularExpression
              ) != nil else {
            throw StoreError.invalidRoot
        }
        self.cliHomeRootURL = cliHomeRootURL
        self.bundleIdentifier = bundleIdentifier
        self.fileManager = fileManager
    }

    func directoryURL(for profile: MultiAccountProfile) throws -> URL {
        guard profile.provider == .codex,
              !profile.scheduleOwner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StoreError.invalidProfile
        }
        let key = Data("session-tracker.codex-profile.v1\0\(profile.scheduleOwner)".utf8)
        let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return cliHomeRootURL
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
            .standardizedFileURL
    }

    /// Prepare the home for the official CLI without reading, creating, or
    /// modifying its auth.json. Only the config file is app-prepared.
    func prepare(for profile: MultiAccountProfile) throws -> URL {
        let homeURL = try directoryURL(for: profile)
        let bundleURL = cliHomeRootURL.appendingPathComponent(bundleIdentifier, isDirectory: true)
        try ensurePrivateDirectory(cliHomeRootURL)
        try ensurePrivateDirectory(bundleURL)
        try ensurePrivateDirectory(homeURL)
        try writeCredentialStoreConfig(in: homeURL)
        return homeURL
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        guard pathComponentsAreSafeDirectories(url) else { throw StoreError.unsafeDirectory }
        do {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            guard fileManager.fileExists(atPath: url.path) else { throw StoreError.unsafeDirectory }
        }
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true,
              pathComponentsAreSafeDirectories(url) else {
            throw StoreError.unsafeDirectory
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            let permissions = try fileManager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            guard let permissions, permissions.intValue & 0o7777 == 0o700 else {
                throw StoreError.unsafeDirectory
            }
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.unsafeDirectory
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
                return true
            } else {
                return false
            }
        }
        return true
    }

    private func writeCredentialStoreConfig(in homeURL: URL) throws {
        let configURL = homeURL.appendingPathComponent("config.toml", isDirectory: false)
        let descriptor = configURL.path.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else {
            if errno == EEXIST {
                try verifyExistingCredentialStoreConfig(at: configURL)
                return
            }
            throw StoreError.configWriteFailed
        }
        defer { _ = close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == getuid(),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw StoreError.configWriteFailed
        }
        let contents = Data("cli_auth_credentials_store = \"file\"\n".utf8)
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
                    guard written > 0 else { throw StoreError.configWriteFailed }
                    offset += written
                }
            }
            guard fsync(descriptor) == 0 else { throw StoreError.configWriteFailed }
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.configWriteFailed
        }
    }

    private func verifyExistingCredentialStoreConfig(at configURL: URL) throws {
        let descriptor = configURL.path.withCString {
            open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw StoreError.configConflict }
        defer { _ = close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0,
              info.st_size <= off_t(64 * 1024) else {
            throw StoreError.configConflict
        }

        var contents = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw StoreError.configConflict
            }
            guard contents.count + count <= 64 * 1024 else { throw StoreError.configConflict }
            contents.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: contents, encoding: .utf8) else {
            throw StoreError.configConflict
        }
        // The line-based check below cannot distinguish assignment-looking
        // content inside TOML multiline strings, so refuse those configs.
        guard !text.contains("\"\"\""), !text.contains("'''") else {
            throw StoreError.configConflict
        }
        // This intentionally does not parse the whole TOML file; the Codex CLI
        // remains responsible for general syntax. Here we enforce only the
        // required top-level credential-store setting and reject duplicates.
        var isInsideTable = false
        var credentialStoreSettings: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("[") {
                isInsideTable = true
                continue
            }
            guard let equalsIndex = line.firstIndex(of: "=") else { continue }
            let key = line[..<equalsIndex].trimmingCharacters(in: .whitespaces)
            guard key == "cli_auth_credentials_store" else { continue }
            guard !isInsideTable else { throw StoreError.configConflict }

            let value = line[line.index(after: equalsIndex)...]
                .split(separator: "#", maxSplits: 1)
                .first
                .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            credentialStoreSettings.append(value)
        }
        guard credentialStoreSettings.count == 1,
              credentialStoreSettings[0] == #""file""# else {
            throw StoreError.configConflict
        }
    }
}
