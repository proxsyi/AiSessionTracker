import Darwin
import Foundation
import SwiftUI
import GPTTrackerFeature
import TrackerDesignSystem

/// Multi-account identity, persistence, and menu-bar selection for Claude
/// and Codex.
///
/// This file is the Swift side of the multi-account addition. It never
/// recomputes identity, duplicate-detection, migration, or combination
/// policy itself — every number, duplicate rejection, migration result,
/// and exclusion reason shown here comes from the Rust
/// `ai_session_tracker_core::accounts` / `combine` / `store` modules via
/// the `ais-multi-account-menu` fixture CLI
/// (`RustCore/src/bin/ais-multi-account-menu.rs`), invoked as a
/// short-lived, bounded (timeout + output cap), off-main-thread child
/// process on stdin/stdout. No account, network, Keychain, or production
/// settings store is touched here. Non-credential metadata uses the shared,
/// bundle-scoped Application Support layout; provider CLI state is separate
/// and remains owned by each official CLI. Writes are atomic.

// MARK: - Models

enum MultiAccountProvider: String, CaseIterable, Identifiable, Codable {
    case claude, codex

    var id: String { rawValue }
    var displayName: String { self == .claude ? "Claude" : "Codex" }
}

enum MultiAccountAuthState: String, Codable {
    case stub, signedOut, signedIn, failed

    var displayName: String {
        switch self {
        case .stub: return "Stub"
        case .signedOut: return "Signed out"
        case .signedIn: return "Signed in"
        case .failed: return "Sign-in failed"
        }
    }
}

/// One account profile. `workspaceId` is authoritative (provider-issued)
/// and participates in duplicate detection like `email`;
/// `workspaceDisplayName` is a human label only, shown to the user but
/// never trusted to merge two accounts — matching
/// `ai_session_tracker_core::accounts::AccountIdentity`.
struct MultiAccountProfile: Identifiable, Equatable, Codable {
    var id: String
    var provider: MultiAccountProvider
    var label: String
    var email: String?
    /// Provider-issued account identity, stored only after an explicit
    /// verification step; distinct from the stable local profile `id`.
    var providerAccountId: String? = nil
    var workspaceId: String?
    var workspaceDisplayName: String?
    var authState: MultiAccountAuthState
    var scheduleOwner: String
    var lastRefreshUnix: Int64?
    var lastRefreshFailed: Bool = false
}

/// The per-provider menu-bar choice. Independent per provider: selecting
/// Combined for Claude never changes Codex's selection, and vice versa.
enum MultiAccountMenuSelection: Equatable, Hashable {
    case specific(String)
    case combined

    static let combinedTag = "::combined::"

    var tag: String {
        switch self {
        case .specific(let id): return id
        case .combined: return Self.combinedTag
        }
    }

    init(tag: String) {
        self = tag == Self.combinedTag ? .combined : .specific(tag)
    }
}

enum MultiAccountWindow: String {
    case fiveHour, weekly

    var displayName: String { self == .fiveHour ? "Five-hour" : "Weekly" }
}

struct MultiAccountReading {
    var accountId: String
    var window: MultiAccountWindow
    var scope: String
    var usedPercent: Double?
    var totalCapacity: Double?
    var resetsAtUnix: Int64?
    var freshness: Freshness
    var refreshFailed: Bool

    enum Freshness: String { case fresh, stale, unknown }
}

struct MultiAccountWindowValue: Equatable {
    enum State: String { case unavailable, partial, full }

    var state: State
    var usedPercent: Double?
    var method: String?
    var covered: Int?
    var total: Int?

    /// Honest display label: never shows a bare `0%` for an unavailable or
    /// partially covered window, and marks an averaged value as such
    /// rather than implying a weighted true total.
    var displayLabel: String {
        switch state {
        case .unavailable:
            return "Unavailable"
        case .partial:
            let percentText = usedPercent.map { String(format: "%.0f%%", $0) } ?? "—"
            let coverageText = covered.flatMap { covered in total.map { "\(covered)/\($0) accounts" } }
            let methodText = method == "average" ? "average" : "weighted"
            return [percentText, "partial coverage", coverageText, "(\(methodText))"]
                .compactMap { $0 }.joined(separator: " · ")
        case .full:
            let percentText = usedPercent.map { String(format: "%.0f%%", $0) } ?? "—"
            return method == "average" ? "\(percentText) (average across eligible accounts)" : percentText
        }
    }

    var percentForBar: Int? {
        guard state != .unavailable else { return nil }
        return usedPercent.map { Int($0.rounded()) }
    }
}

struct MultiAccountExclusion: Equatable {
    var accountId: String
    var reason: String

    var displayReason: String {
        switch reason {
        case "stale": return "stale reading"
        case "unknown": return "freshness unknown"
        case "refreshFailed": return "refresh failed"
        case "differentScope": return "different quota scope"
        case "duplicateAccount": return "duplicate account reading"
        case "invalidValue": return "invalid value"
        default: return reason
        }
    }
}

struct MultiAccountWindowResult: Equatable {
    var window: MultiAccountWindow
    var value: MultiAccountWindowValue
    var accountResetTimes: [String: Int64?]
    var excluded: [MultiAccountExclusion]
}

// MARK: - Versioned persisted store

struct MultiAccountSelectionEntry: Equatable, Codable {
    var provider: String
    var tag: String
}

/// Whole versioned persisted state. Mirrors
/// `ai_session_tracker_core::store::AccountStore`'s wire shape exactly, so
/// round-tripping through the Rust `--fixture-store` CLI never needs a
/// translation layer beyond `Codable`. The filtered profile order for each
/// provider is the user-defined order shown in Settings and account pickers.
struct MultiAccountStore: Equatable, Codable {
    var schemaVersion: Int
    var profiles: [MultiAccountProfile]
    var selections: [MultiAccountSelectionEntry]
    var migratedProviders: [String]

    static let currentSchemaVersion = 1
    static let empty = MultiAccountStore(schemaVersion: currentSchemaVersion, profiles: [], selections: [], migratedProviders: [])

    func profiles(for provider: MultiAccountProvider) -> [MultiAccountProfile] {
        profiles.filter { $0.provider == provider }
    }

    func selection(for provider: MultiAccountProvider) -> MultiAccountMenuSelection {
        guard let tag = selections.first(where: { $0.provider == provider.rawValue })?.tag else { return .combined }
        return MultiAccountMenuSelection(tag: tag)
    }

    func hasMigrated(_ provider: MultiAccountProvider) -> Bool {
        migratedProviders.contains(provider.rawValue)
    }
}

enum MultiAccountStoreFileError: Error, Equatable {
    case invalidExistingRegistry
    case nonRegularExistingRegistry
    case unreadableExistingRegistry
    case unsafeParentDirectory
}

/// Versioned, atomic persistence for non-credential account metadata. The
/// Rust preview uses its own bundle namespace; production callers can use the
/// same layout with their production bundle identifier. Provider credentials
/// never pass through this store.
struct MultiAccountStoreFile {
    var fileURL: URL

    static func defaultFileURL() -> URL {
        do {
            return try MultiAccountStorageLayout(
                bundleIdentifier: RustPreviewIdentity.bundleIdentifier
            ).accountRegistryURL
        } catch {
            preconditionFailure("Unable to resolve isolated Rust preview account storage: \(error)")
        }
    }

    static func defaultFileURL(applicationSupportURL: URL, bundleIdentifier: String) throws -> URL {
        try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: bundleIdentifier
        ).accountRegistryURL
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// A fresh empty store if the file is missing, unreadable, or fails to
    /// decode, or carries an unsupported `schemaVersion` — never crashes,
    /// never silently invents an account, and never half-applies a
    /// corrupt file.
    func load() -> MultiAccountStore {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(MultiAccountStore.self, from: data),
              decoded.schemaVersion == MultiAccountStore.currentSchemaVersion else {
            return .empty
        }
        return decoded
    }

    /// Atomically replace the file's whole contents with `store`. A missing
    /// file is valid for first-run creation; an existing corrupt, unreadable,
    /// or non-regular target is never replaced by a fresh empty store. The
    /// preflight confirms the parent directory identity before and after its
    /// checks, but the final path-based atomic write is not a cross-process
    /// compare-and-swap and can still race a later replacement. An `ENOENT`
    /// target is first-run only when its parent stayed present and unchanged
    /// throughout this preflight.
    func save(_ store: MultiAccountStore) throws {
        let data = try JSONEncoder().encode(store)
        let directory = fileURL.deletingLastPathComponent()
        try MultiAccountStorageLayout.preparePrivateDirectory(at: directory)
        try validateExistingRegistryBeforeReplacement()
        try data.write(to: fileURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o7777 == 0o600 else {
            throw MultiAccountStorageLayout.StorageError.unsafeDirectory
        }
    }

    func validateExistingRegistryBeforeReplacement() throws {
        let parentIdentity = try registryParentIdentity()
        var fileInfo = stat()
        let status = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &fileInfo)
        }
        guard status == 0 else {
            let failure = errno
            guard failure == ENOENT else { throw MultiAccountStoreFileError.unreadableExistingRegistry }
            try validateRegistryParentDirectory(matches: parentIdentity)
            return
        }
        guard (fileInfo.st_mode & S_IFMT) == S_IFREG else {
            throw MultiAccountStoreFileError.nonRegularExistingRegistry
        }

        let existingData: Data
        do {
            existingData = try Data(contentsOf: fileURL)
        } catch {
            throw MultiAccountStoreFileError.unreadableExistingRegistry
        }
        guard let existingStore = try? JSONDecoder().decode(MultiAccountStore.self, from: existingData),
              existingStore.schemaVersion == MultiAccountStore.currentSchemaVersion else {
            throw MultiAccountStoreFileError.invalidExistingRegistry
        }
        try validateRegistryParentDirectory(matches: parentIdentity)
    }

    private func registryParentIdentity() throws -> (device: dev_t, inode: ino_t) {
        var parentInfo = stat()
        let parentURL = fileURL.deletingLastPathComponent()
        let status = parentURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &parentInfo)
        }
        guard status == 0, (parentInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw MultiAccountStoreFileError.unsafeParentDirectory
        }
        return (parentInfo.st_dev, parentInfo.st_ino)
    }

    private func validateRegistryParentDirectory(matches expected: (device: dev_t, inode: ino_t)) throws {
        let actual = try registryParentIdentity()
        guard actual.device == expected.device, actual.inode == expected.inode else {
            throw MultiAccountStoreFileError.unsafeParentDirectory
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// Commit a validated store mutation to disk before publishing it to the UI.
/// A failed file write leaves the caller's current in-memory state unchanged.
enum MultiAccountStoreMutationCommit {
    static func persist(
        _ nextStore: MultiAccountStore,
        file: MultiAccountStoreFile,
        publish: (MultiAccountStore) -> Void
    ) throws {
        try file.save(nextStore)
        publish(nextStore)
    }
}

// MARK: - Bridge errors

enum MultiAccountBridgeError: Error, Equatable {
    case helperMissing(String)
    case processFailed(Int32, String)
    case invalidOutput
    case outputTooLarge
    /// The helper did not exit within the bounded deadline and was
    /// terminated. Never hangs the caller indefinitely.
    case timedOut
}

// MARK: - Store operation outcomes

struct MultiAccountStoreOutcome: Equatable {
    var kind: String
    var accountId: String?
    var ambiguousIdentityMatches: [String]
}

struct MultiAccountStoreOperationError: Equatable {
    var kind: String
    var existingId: String?
    var existingIDs: [String]
    var accountId: String?
    var schemaVersion: Int?
}

/// Result of one `--fixture-store` call. `ok == false` is an expected,
/// displayable outcome (a rejected duplicate, an unknown profile, a
/// schema mismatch) — not a process failure; only a genuine process/IO
/// problem throws [`MultiAccountBridgeError`].
struct MultiAccountStoreApplyResult: Equatable {
    var ok: Bool
    var store: MultiAccountStore?
    var outcome: MultiAccountStoreOutcome?
    var error: MultiAccountStoreOperationError?
}

enum MultiAccountStoreOperation {
    case addProfile(MultiAccountProfile)
    case addProfileAfterIdentityReview(MultiAccountProfile, reviewedIDs: [String])
    case renameProfile(id: String, newLabel: String)
    case removeProfile(id: String)
    case bindProviderIdentity(id: String, providerAccountId: String)
    case reorderProfiles(provider: MultiAccountProvider, accountIDs: [String])
    case setSelection(provider: MultiAccountProvider, tag: String)
    case migrateOnce(provider: MultiAccountProvider, email: String?, workspaceDisplayName: String?, scheduleOwner: String, signedIn: Bool)

    var json: [String: Any] {
        switch self {
        case .addProfile(let profile):
            return [
                "kind": "addProfile", "profile": MultiAccountStoreOperation.profileJSON(profile),
                "reviewedAmbiguousIds": []
            ]
        case .addProfileAfterIdentityReview(let profile, let reviewedIDs):
            return [
                "kind": "addProfile", "profile": MultiAccountStoreOperation.profileJSON(profile),
                "reviewedAmbiguousIds": reviewedIDs
            ]
        case .renameProfile(let id, let newLabel):
            return ["kind": "renameProfile", "accountId": id, "newLabel": newLabel]
        case .removeProfile(let id):
            return ["kind": "removeProfile", "accountId": id]
        case .bindProviderIdentity(let id, let providerAccountId):
            return [
                "kind": "bindProviderIdentity",
                "accountId": id,
                "providerAccountId": providerAccountId
            ]
        case .reorderProfiles(let provider, let accountIDs):
            return ["kind": "reorderProfiles", "provider": provider.rawValue, "accountIds": accountIDs]
        case .setSelection(let provider, let tag):
            return ["kind": "setSelection", "provider": provider.rawValue, "tag": tag]
        case .migrateOnce(let provider, let email, let workspaceDisplayName, let scheduleOwner, let signedIn):
            return [
                "kind": "migrateOnce", "provider": provider.rawValue,
                "email": email as Any, "workspaceDisplayName": workspaceDisplayName as Any,
                "scheduleOwner": scheduleOwner, "signedIn": signedIn
            ]
        }
    }

    static func profileJSON(_ profile: MultiAccountProfile) -> [String: Any] {
        [
            "id": profile.id, "provider": profile.provider.rawValue, "label": profile.label,
            "providerAccountId": profile.providerAccountId as Any,
            "email": profile.email as Any, "workspaceId": profile.workspaceId as Any,
            "workspaceDisplayName": profile.workspaceDisplayName as Any,
            "authState": profile.authState.rawValue, "scheduleOwner": profile.scheduleOwner,
            "lastRefreshUnix": profile.lastRefreshUnix as Any, "lastRefreshFailed": profile.lastRefreshFailed
        ]
    }
}

// MARK: - Bridge (process boundary to the Rust CLI)

/// Thin process boundary. Every method is pure given its inputs: no
/// caching, no singleton state, nothing persisted (persistence is
/// [`MultiAccountStoreFile`]'s job, one layer up). Every call is bounded
/// by a wall-clock timeout and runs off whatever actor/thread the caller
/// is on via `Task.detached`, so the UI never blocks waiting on it. Tests
/// inject a fake `helperURL` to exercise the missing-helper failure path
/// without depending on a build having happened.
struct MultiAccountMenuBridge {
    var helperURL: URL
    var timeout: TimeInterval

    private static let maxOutputBytes = 256 * 1024
    /// Five release runs of `ais-multi-account-menu --fixture-menu` with
    /// synthetic two-account input on this machine: 283.79ms on the first
    /// invocation and 5.40–6.86ms on the next four. This is a local,
    /// pure-compute, no-network, no-account process — unlike the real
    /// app-server/network calls in `CodexRustBridge`, which use a 15s
    /// timeout for comparison. The 5s preview bound is 17.6x the slowest
    /// measured run, leaving headroom for process-spawn jitter without
    /// leaving the UI waiting for a stuck helper. This has no empirical
    /// basis against a real usage source; re-measure before this bridge's
    /// `--fixture-menu` mode is ever backed by anything beyond fixtures.
    static let defaultTimeout: TimeInterval = 5

    /// Locate the repository root by walking up from a source file path
    /// until `Package.swift` is found, then the debug build of the named
    /// Rust binary. Dev-only: this preview never ships, so the binary is
    /// never bundled or signed.
    static func defaultHelperURL(name: String = "ais-multi-account-menu", from filePath: String = #filePath) -> URL {
        var url = URL(fileURLWithPath: filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
                return url.appendingPathComponent("RustCore/target/debug/\(name)")
            }
        }
        return URL(fileURLWithPath: filePath)
    }

    init(helperURL: URL = MultiAccountMenuBridge.defaultHelperURL(), timeout: TimeInterval = MultiAccountMenuBridge.defaultTimeout) {
        self.helperURL = helperURL
        self.timeout = timeout
    }

    /// Synchronous process call: spawn, write bounded input, read bounded
    /// output, enforce the wall-clock deadline by terminating the child if
    /// it runs over. Never called directly from the UI; always through
    /// `run(mode:input:)` below, which hops off-thread first.
    private func runSync(mode: String, input: [String: Any]) throws -> [String: Any] {
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw MultiAccountBridgeError.helperMissing(helperURL.path)
        }
        let inputData = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])

        let process = Process()
        process.executableURL = helperURL
        process.arguments = [mode]
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        var timedOut = false
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut = true
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        try process.run()
        stdin.fileHandleForWriting.write(inputData)
        try stdin.fileHandleForWriting.close()

        let outData = readBounded(stdout.fileHandleForReading)
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        if timedOut {
            throw MultiAccountBridgeError.timedOut
        }
        guard outData.count <= Self.maxOutputBytes else { throw MultiAccountBridgeError.outputTooLarge }
        guard process.terminationStatus == 0 else {
            let message = String(data: errData, encoding: .utf8) ?? ""
            throw MultiAccountBridgeError.processFailed(process.terminationStatus, message)
        }
        guard let json = try? JSONSerialization.jsonObject(with: outData) as? [String: Any] else {
            throw MultiAccountBridgeError.invalidOutput
        }
        return json
    }

    /// Async, bounded, nonblocking entry point every public method uses.
    /// Hops to a detached background task so a caller on the main actor
    /// (SwiftUI's `.task`) never blocks on `Process.waitUntilExit()`.
    private func run(mode: String, input: [String: Any]) async throws -> [String: Any] {
        try await Task.detached(priority: .utility) {
            try runSync(mode: mode, input: input)
        }.value
    }

    private func readBounded(_ handle: FileHandle) -> Data {
        var data = Data()
        while data.count <= Self.maxOutputBytes {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }

    /// Resolve both windows for one provider under one selection. Always
    /// returns both five-hour and weekly results, independent of which
    /// window the caller cares about right now.
    func resolveWindows(
        provider: MultiAccountProvider,
        accounts: [MultiAccountProfile],
        selection: MultiAccountMenuSelection,
        readings: [MultiAccountReading]
    ) async throws -> (fiveHour: MultiAccountWindowResult, weekly: MultiAccountWindowResult) {
        let selectionJSON: [String: Any]
        switch selection {
        case .specific(let id): selectionJSON = ["kind": "specific", "accountId": id]
        case .combined: selectionJSON = ["kind": "combined"]
        }
        let input: [String: Any] = [
            "schemaVersion": 1,
            "provider": provider.rawValue,
            "selection": selectionJSON,
            "accounts": accounts.map { ["id": $0.id, "label": $0.label, "authState": $0.authState.rawValue] },
            "readings": readings.map { reading -> [String: Any] in
                [
                    "accountId": reading.accountId,
                    "window": reading.window.rawValue,
                    "scope": reading.scope,
                    "usedPercent": reading.usedPercent as Any,
                    "totalCapacity": reading.totalCapacity as Any,
                    "resetsAtUnix": reading.resetsAtUnix as Any,
                    "freshness": reading.freshness.rawValue,
                    "refreshFailed": reading.refreshFailed
                ]
            }
        ]
        let json = try await run(mode: "--fixture-menu", input: input)
        guard let fiveHourJSON = json["fiveHour"] as? [String: Any],
              let weeklyJSON = json["weekly"] as? [String: Any] else {
            throw MultiAccountBridgeError.invalidOutput
        }
        return (
            try Self.decodeWindow(.fiveHour, fiveHourJSON),
            try Self.decodeWindow(.weekly, weeklyJSON)
        )
    }

    private static func decodeWindow(_ window: MultiAccountWindow, _ json: [String: Any]) throws -> MultiAccountWindowResult {
        guard let valueJSON = json["value"] as? [String: Any],
              let stateRaw = valueJSON["state"] as? String,
              let state = MultiAccountWindowValue.State(rawValue: stateRaw) else {
            throw MultiAccountBridgeError.invalidOutput
        }
        let value = MultiAccountWindowValue(
            state: state,
            usedPercent: valueJSON["usedPercent"] as? Double,
            method: valueJSON["method"] as? String,
            covered: valueJSON["covered"] as? Int,
            total: valueJSON["total"] as? Int
        )
        var resetTimes: [String: Int64?] = [:]
        for entry in (json["accountResetTimes"] as? [[String: Any]]) ?? [] {
            guard let id = entry["accountId"] as? String else { continue }
            if let reset = entry["resetsAtUnix"] as? NSNumber {
                resetTimes[id] = reset.int64Value
            } else {
                resetTimes[id] = Int64?.none
            }
        }
        let excluded = ((json["excluded"] as? [[String: Any]]) ?? []).compactMap { entry -> MultiAccountExclusion? in
            guard let id = entry["accountId"] as? String, let reason = entry["reason"] as? String else { return nil }
            return MultiAccountExclusion(accountId: id, reason: reason)
        }
        return MultiAccountWindowResult(window: window, value: value, accountResetTimes: resetTimes, excluded: excluded)
    }

    /// Account add result for duplicate-identity / duplicate-id checks.
    struct AddResult: Equatable {
        var id: String
        var accepted: Bool
        var reason: String?
        var existingId: String?
        var ambiguousIdentityMatches: [String]
    }

    /// Run the real [`ai_session_tracker_core::accounts::AccountRegistry`]
    /// duplicate check over a batch of candidate profiles, in order.
    func checkAccounts(_ candidates: [MultiAccountProfile]) async throws -> [AddResult] {
        let input: [String: Any] = [
            "schemaVersion": 1,
            "accounts": candidates.map { profile -> [String: Any] in
                [
                    "id": profile.id, "provider": profile.provider.rawValue, "label": profile.label,
                    "providerAccountId": profile.providerAccountId as Any,
                    "email": profile.email as Any, "workspaceId": profile.workspaceId as Any,
                    "workspaceDisplayName": profile.workspaceDisplayName as Any,
                    "authState": profile.authState.rawValue, "scheduleOwner": profile.scheduleOwner
                ]
            }
        ]
        let json = try await run(mode: "--fixture-accounts", input: input)
        guard let results = json["results"] as? [[String: Any]] else { throw MultiAccountBridgeError.invalidOutput }
        return results.compactMap { entry in
            guard let id = entry["id"] as? String, let accepted = entry["accepted"] as? Bool else { return nil }
            return AddResult(
                id: id, accepted: accepted,
                reason: entry["reason"] as? String,
                existingId: entry["existingId"] as? String,
                ambiguousIdentityMatches: (entry["ambiguousIdentityMatches"] as? [String]) ?? []
            )
        }
    }

    /// Migrate one legacy single-account provider setting without
    /// persisting or tracking idempotency. Prefer `applyStoreOperation`
    /// with `.migrateOnce` for the real one-time, persisted flow; this
    /// recomputes the migration fresh every call.
    func migrateLegacySingleAccount(
        provider: MultiAccountProvider, email: String?, workspaceDisplayName: String?, scheduleOwner: String, signedIn: Bool
    ) async throws -> MultiAccountProfile {
        let input: [String: Any] = [
            "schemaVersion": 1,
            "provider": provider.rawValue,
            "email": email as Any,
            "workspaceDisplayName": workspaceDisplayName as Any,
            "scheduleOwner": scheduleOwner,
            "signedIn": signedIn
        ]
        let json = try await run(mode: "--fixture-migrate", input: input)
        guard let id = json["id"] as? String,
              let label = json["label"] as? String,
              let authStateRaw = json["authState"] as? String,
              let authState = MultiAccountAuthState(rawValue: authStateRaw),
              let resolvedScheduleOwner = json["scheduleOwner"] as? String else {
            throw MultiAccountBridgeError.invalidOutput
        }
        return MultiAccountProfile(
            id: id, provider: provider, label: label,
            email: json["email"] as? String, workspaceId: nil,
            workspaceDisplayName: json["workspaceDisplayName"] as? String,
            authState: authState, scheduleOwner: resolvedScheduleOwner,
            lastRefreshUnix: nil, lastRefreshFailed: false
        )
    }

    /// Apply one store operation (add/rename/remove/reorder/select/
    /// migrate-once) to `store` and return the whole next value. This
    /// function never writes a file; the caller persists the returned
    /// `store` with [`MultiAccountStoreFile.save`].
    func applyStoreOperation(_ operation: MultiAccountStoreOperation, to store: MultiAccountStore) async throws -> MultiAccountStoreApplyResult {
        let storeData = try JSONEncoder().encode(store)
        guard let storeJSON = try JSONSerialization.jsonObject(with: storeData) as? [String: Any] else {
            throw MultiAccountBridgeError.invalidOutput
        }
        let input: [String: Any] = ["schemaVersion": 1, "store": storeJSON, "operation": operation.json]
        let json = try await run(mode: "--fixture-store", input: input)
        guard let ok = json["ok"] as? Bool else { throw MultiAccountBridgeError.invalidOutput }

        var decodedStore: MultiAccountStore?
        if let storeField = json["store"] {
            let data = try JSONSerialization.data(withJSONObject: storeField)
            decodedStore = try? JSONDecoder().decode(MultiAccountStore.self, from: data)
        }
        var outcome: MultiAccountStoreOutcome?
        if let outcomeJSON = json["outcome"] as? [String: Any], let kind = outcomeJSON["kind"] as? String {
            outcome = MultiAccountStoreOutcome(
                kind: kind, accountId: outcomeJSON["accountId"] as? String,
                ambiguousIdentityMatches: (outcomeJSON["ambiguousIdentityMatches"] as? [String]) ?? []
            )
        }
        var error: MultiAccountStoreOperationError?
        if let errorJSON = json["error"] as? [String: Any], let kind = errorJSON["kind"] as? String {
            error = MultiAccountStoreOperationError(
                kind: kind, existingId: errorJSON["existingId"] as? String,
                existingIDs: errorJSON["existingIds"] as? [String] ?? [],
                accountId: errorJSON["accountId"] as? String, schemaVersion: errorJSON["schemaVersion"] as? Int
            )
        }
        return MultiAccountStoreApplyResult(ok: ok, store: decodedStore, outcome: outcome, error: error)
    }
}

// MARK: - Fixture usage readings for the preview

/// Caller-supplied fixture usage readings only — accounts themselves come
/// from the persisted [`MultiAccountStore`], not a fixture list, so adding
/// a profile through the UI is real profile management, not a relabeled
/// fixture. Every profile actually present gets its own deterministic
/// reading keyed by its own id and current auth state — not one hardcoded
/// stand-in account — so Combined/Specific resolution and the exclusion
/// reasons it reports are genuinely exercised across however many
/// accounts the user has actually added or migrated, the same way real
/// per-account readings would arrive. A profile with no matching reading
/// is shown honestly as Unavailable, never a false 0%.
enum MultiAccountFixtures {
    static func readings(for provider: MultiAccountProvider, accounts: [MultiAccountProfile]) -> [MultiAccountReading] {
        accounts.flatMap { windows(for: $0, provider: provider) }
    }

    private static func windows(for profile: MultiAccountProfile, provider: MultiAccountProvider) -> [MultiAccountReading] {
        let prefix = provider.rawValue
        let seed = stableSeed(profile.id)
        let fiveHourPercent = Double(5 + seed % 80)
        let weeklyPercent = Double(5 + (seed / 7) % 80)
        let baseNow: Int64 = 1_797_000_000
        let fiveHourReset = baseNow + 3_600 * Int64(1 + seed % 5)
        let weeklyReset = baseNow + 86_400 * Int64(1 + seed % 6)

        switch profile.authState {
        case .signedIn:
            return [
                MultiAccountReading(accountId: profile.id, window: .fiveHour, scope: "\(prefix):five_hour:v1",
                                     usedPercent: fiveHourPercent, totalCapacity: nil, resetsAtUnix: fiveHourReset,
                                     freshness: .fresh, refreshFailed: false),
                MultiAccountReading(accountId: profile.id, window: .weekly, scope: "\(prefix):weekly:v1",
                                     usedPercent: weeklyPercent, totalCapacity: nil, resetsAtUnix: weeklyReset,
                                     freshness: .fresh, refreshFailed: false)
            ]
        case .failed:
            // A real failed refresh: the account has a last-known reading
            // shape but the current attempt failed, so it must be
            // excluded as refreshFailed rather than silently combined.
            return [
                MultiAccountReading(accountId: profile.id, window: .fiveHour, scope: "\(prefix):five_hour:v1",
                                     usedPercent: fiveHourPercent, totalCapacity: nil, resetsAtUnix: fiveHourReset,
                                     freshness: .fresh, refreshFailed: true),
                MultiAccountReading(accountId: profile.id, window: .weekly, scope: "\(prefix):weekly:v1",
                                     usedPercent: weeklyPercent, totalCapacity: nil, resetsAtUnix: weeklyReset,
                                     freshness: .fresh, refreshFailed: true)
            ]
        case .stub, .signedOut:
            // Nothing to read yet: report unknown freshness honestly
            // instead of fabricating a 0% or a fresh-looking reading for
            // an account with no real session.
            return [
                MultiAccountReading(accountId: profile.id, window: .fiveHour, scope: "\(prefix):five_hour:v1",
                                     usedPercent: nil, totalCapacity: nil, resetsAtUnix: nil,
                                     freshness: .unknown, refreshFailed: false),
                MultiAccountReading(accountId: profile.id, window: .weekly, scope: "\(prefix):weekly:v1",
                                     usedPercent: nil, totalCapacity: nil, resetsAtUnix: nil,
                                     freshness: .unknown, refreshFailed: false)
            ]
        }
    }

    /// Stable only within one process run (`Hasher` is seeded per
    /// launch), which is all this needs: the same account keeps the same
    /// fixture percentage for as long as the preview stays open, without
    /// the whole provider sharing one literal constant.
    private static func stableSeed(_ id: String) -> Int {
        var hasher = Hasher()
        hasher.combine(id)
        return abs(hasher.finalize())
    }
}

// MARK: - View

/// Self-contained multi-account section. Added beneath the main usage
/// card; its `store` is a binding onto the same [`MultiAccountStore`]
/// that drives the main card above (see `RustPreviewRootView`), so an
/// add/remove/select/migrate here updates the real displayed usage, not
/// just this section's own list — this is the actual wiring, not two
/// independent demos sharing a screen.
enum MultiAccountMenuPresentation: Equatable {
    case menu
    case settings
}

private struct PendingAmbiguousProfileAdd: Identifiable {
    let profile: MultiAccountProfile
    let existingIDs: [String]

    var id: String { profile.id }
}

struct MultiAccountMenuSection: View {
    @State private var provider: MultiAccountProvider
    @Binding var store: MultiAccountStore
    @State private var fiveHour: [MultiAccountProvider: MultiAccountWindowResult] = [:]
    @State private var weekly: [MultiAccountProvider: MultiAccountWindowResult] = [:]
    @State private var loadError: String?
    /// Set by the most recent add/rename/remove/reorder/select/migrate attempt,
    /// whether it failed at the process boundary (helper missing, timed
    /// out, bad output) or was an expected domain rejection (`ok ==
    /// false`, e.g. duplicate id, unknown profile, schema mismatch).
    /// Cleared on the next attempt, success or failure, so it never
    /// shows a stale message after a later action.
    @State private var mutationError: String?
    @State private var newProfileLabel: String = ""
    @State private var newProfileEmail: String = ""
    @State private var pendingAmbiguousProfileAdd: PendingAmbiguousProfileAdd?
    let bridge: MultiAccountMenuBridge
    let storeFile: MultiAccountStoreFile
    private let providers: [MultiAccountProvider]
    private let presentation: MultiAccountMenuPresentation
    private let clearGlass: Bool

    init(
        bridge: MultiAccountMenuBridge = MultiAccountMenuBridge(),
        storeFile: MultiAccountStoreFile = MultiAccountStoreFile(fileURL: MultiAccountStoreFile.defaultFileURL()),
        store: Binding<MultiAccountStore>,
        providers: [MultiAccountProvider] = MultiAccountProvider.allCases,
        presentation: MultiAccountMenuPresentation = .menu,
        clearGlass: Bool = true
    ) {
        self.bridge = bridge
        self.storeFile = storeFile
        self.providers = providers.isEmpty ? MultiAccountProvider.allCases : providers
        self.presentation = presentation
        self.clearGlass = clearGlass
        self._provider = State(initialValue: providers.first ?? .claude)
        self._store = store
    }

    private var accounts: [MultiAccountProfile] { store.profiles(for: provider) }
    private var selection: MultiAccountMenuSelection { store.selection(for: provider) }

    var body: some View {
        Group {
            switch presentation {
            case .menu:
                menuPresentation
            case .settings:
                settingsPresentation
            }
        }
        .task { store = storeFile.load() }
        .task(id: "\(provider.rawValue)-\(selection.tag)-\(accounts.count)") {
            guard presentation == .menu else { return }
            await loadUsage()
        }
    }

    private var menuPresentation: some View {
        TrackerMenuStack {
            TrackerMenuCard(clearGlass: true) {
                VStack(alignment: .leading, spacing: 10) {
                    TrackerSectionHeader(text: "Multi-account")
                    if providers.count > 1 {
                        Picker("Provider", selection: $provider) {
                            ForEach(providers) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                    }

                    accountPicker
                    migrationRow
                    addProfileRow
                    identityReviewPanel

                    if let mutationError {
                        Text(mutationError).foregroundColor(.red).font(.system(size: 11))
                    }

                    if let loadError {
                        Text("Fixture failed to load: \(loadError)").foregroundColor(.red).font(.system(size: 11))
                    } else {
                        row(for: .fiveHour)
                        row(for: .weekly)
                    }
                }
            }
        }
    }

    private var settingsPresentation: some View {
        TrackerSettingsSection("Codex accounts") {
            VStack(alignment: .leading, spacing: 10) {
                TrackerSettingsCaption(
                    "Fixture profiles only. Sign-in, network access, and Keychain are disabled in this preview."
                )

                if accounts.isEmpty {
                    TrackerSettingsCaption("No Codex profiles yet.")
                } else {
                    ForEach(accounts) { profile in
                        settingsAccountRow(profile)
                    }
                }

                if !accounts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        TrackerSettingsFieldLabel("Usage account")
                        accountPicker
                    }
                }

                HStack(spacing: 8) {
                    TextField("Codex profile name", text: $newProfileLabel)
                        .textFieldStyle(.plain)
                        .modifier(TrackerGlassField(clearGlass: clearGlass))
                    Button("Add profile") { Task { await addProfile(signedIn: false) } }
                        .trackerPrimaryButton(accent: Color(red: 0.06, green: 0.58, blue: 0.40))
                        .disabled(newProfileLabel.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                identityReviewPanel

                if let mutationError {
                    Text(mutationError).foregroundColor(.red).font(.system(size: 11))
                }
            }
        }
    }

    private func settingsAccountRow(_ profile: MultiAccountProfile) -> some View {
        let index = accounts.firstIndex(where: { $0.id == profile.id }) ?? 0
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.label).font(.system(size: 12, weight: .medium))
                TrackerSettingsCaption("Fixture profile · \(profile.authState.displayName)")
            }
            Spacer(minLength: 4)
            Button {
                Task { await moveProfile(profile.id, by: -1) }
            } label: {
                Image(systemName: "chevron.up").font(.system(size: 10, weight: .semibold))
            }
            .help("Move account up")
            .accessibilityLabel("Move \(profile.label) up")
            .accessibilityHint("Moves this account closer to the top of the list.")
            .accessibilityIdentifier("rust-preview-codex-profile-move-up-\(profile.id)")
            .disabled(index == 0)
            .trackerGhostButton()

            Button {
                Task { await moveProfile(profile.id, by: 1) }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .help("Move account down")
            .accessibilityLabel("Move \(profile.label) down")
            .accessibilityHint("Moves this account farther from the top of the list.")
            .accessibilityIdentifier("rust-preview-codex-profile-move-down-\(profile.id)")
            .disabled(index == accounts.count - 1)
            .trackerGhostButton()

            Button("Remove") { Task { await removeProfile(profile.id) } }
                .trackerGhostButton()
        }
        .accessibilityIdentifier("rust-preview-codex-profile-\(profile.id)")
    }

    private var accountPickerSelection: Binding<String> {
        Binding(
            get: { selection.tag },
            set: { newTag in Task { await setSelection(newTag) } }
        )
    }

    @ViewBuilder
    private var accountPickerOptions: some View {
        ForEach(accounts) { Text($0.label).tag($0.id) }
        Text("Combined").tag(MultiAccountMenuSelection.combinedTag)
    }

    @ViewBuilder
    private var accountPicker: some View {
        if presentation == .settings {
            Picker("Account", selection: accountPickerSelection) {
                accountPickerOptions
            }
            .pickerStyle(.menu).labelsHidden()
        } else {
            Picker("Account", selection: accountPickerSelection) {
                accountPickerOptions
            }
            .pickerStyle(.segmented).labelsHidden()
        }
    }

    @ViewBuilder
    private var migrationRow: some View {
        if store.hasMigrated(provider) {
            Text("Legacy single-account settings already migrated.")
                .font(.system(size: 10)).foregroundColor(.secondary)
        } else {
            Button("Migrate legacy single-account settings") {
                Task { await migrateLegacy() }
            }
            .font(.system(size: 11))
        }
    }

    private var addProfileRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Label", text: $newProfileLabel)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
                    .accessibilityIdentifier("rust-preview-add-profile-label")
                TextField("Email (optional)", text: $newProfileEmail)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
                    .accessibilityIdentifier("rust-preview-add-profile-email")
                Button("Add") { Task { await addProfile(signedIn: true) } }.font(.system(size: 11))
                    .disabled(newProfileLabel.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("rust-preview-add-profile")
                Button("Add stub") { Task { await addProfile(signedIn: false) } }.font(.system(size: 11))
                    .disabled(newProfileLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(accounts) { profile in
                HStack(spacing: 6) {
                    Text("\(profile.label) · \(profile.authState.displayName)").font(.system(size: 10))
                    Spacer()
                    Button("Remove") { Task { await removeProfile(profile.id) } }
                        .font(.system(size: 10)).foregroundColor(.red)
                }
            }
        }
    }

    @ViewBuilder
    private var identityReviewPanel: some View {
        if let pending = pendingAmbiguousProfileAdd {
            VStack(alignment: .leading, spacing: 6) {
                Text("Possible account match")
                    .font(.system(size: 11, weight: .semibold))
                Text("Only one profile has a provider account ID, while email or workspace information overlaps. Review every match before adding this as a separate account.")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                ForEach(pending.existingIDs, id: \.self) { id in
                    let label = store.profiles.first(where: { $0.id == id })?.label ?? "Unavailable profile"
                    Text("• \(label) · \(id)")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
                HStack(spacing: 6) {
                    Button("Add as separate profile") {
                        Task { await confirmAmbiguousProfileAdd() }
                    }
                    .trackerPrimaryButton(accent: Color(red: 0.06, green: 0.58, blue: 0.40))
                    .accessibilityIdentifier("rust-preview-confirm-separate-profile")

                    Button("Cancel", role: .cancel) {
                        pendingAmbiguousProfileAdd = nil
                    }
                    .trackerGhostButton()
                    .accessibilityIdentifier("rust-preview-cancel-identity-review")
                }
            }
            .accessibilityIdentifier("rust-preview-ambiguous-identity-review")
        }
    }

    @ViewBuilder
    private func row(for window: MultiAccountWindow) -> some View {
        let result = window == .fiveHour ? fiveHour[provider] : weekly[provider]
        if let result {
            VStack(alignment: .leading, spacing: 2) {
                TrackerMenuUsageRow(
                    title: window.displayName,
                    value: result.value.displayLabel,
                    percent: result.value.percentForBar,
                    detail: nil, missingDetail: nil,
                    valueColor: color(result.value.percentForBar),
                    clearGlass: true
                )
                ForEach(result.excluded, id: \.accountId) { exclusion in
                    Text("\(exclusion.accountId): \(exclusion.displayReason)")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func color(_ percent: Int?) -> Color {
        guard let percent else { return .secondary }
        return percent >= 90 ? .red : percent >= 70 ? .orange : .green
    }

    private func loadUsage() async {
        loadError = nil
        do {
            let result = try await bridge.resolveWindows(
                provider: provider, accounts: accounts, selection: selection,
                readings: MultiAccountFixtures.readings(for: provider, accounts: accounts)
            )
            fiveHour[provider] = result.fiveHour
            weekly[provider] = result.weekly
        } catch {
            loadError = "\(error)"
        }
    }

    func persist(_ nextStore: MultiAccountStore) throws {
        try MultiAccountStoreMutationCommit.persist(nextStore, file: storeFile) {
            store = $0
        }
    }

    /// Applies one store operation, surfacing any failure — whether a
    /// process-boundary problem (helper missing, timed out, bad output)
    /// or an expected domain rejection (`ok == false`) — in
    /// `mutationError` instead of silently discarding it. Persists and
    /// clears `mutationError` only on an accepted (`ok == true`) result.
    private func applyMutation(_ operation: MultiAccountStoreOperation, label: String) async {
        do {
            let result = try await bridge.applyStoreOperation(operation, to: store)
            guard result.ok, let nextStore = result.store else {
                mutationError = "\(label) failed: \(result.error?.kind ?? "rejected")"
                return
            }
            try persist(nextStore)
            mutationError = nil
        } catch {
            mutationError = "\(label) failed: \(error)"
        }
    }

    private func setSelection(_ tag: String) async {
        await applyMutation(.setSelection(provider: provider, tag: tag), label: "Selection")
    }

    private func migrateLegacy() async {
        let op = MultiAccountStoreOperation.migrateOnce(
            provider: provider, email: "owner@example.com", workspaceDisplayName: nil,
            scheduleOwner: "\(provider.rawValue)-legacy-schedule", signedIn: true
        )
        await applyMutation(op, label: "Migration")
    }

    private func addProfile(signedIn: Bool) async {
        let label = newProfileLabel.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return }
        let id = "\(provider.rawValue):\(UUID().uuidString.prefix(8))"
        let profile = MultiAccountProfile(
            id: id, provider: provider, label: label,
            email: newProfileEmail.isEmpty ? nil : newProfileEmail,
            workspaceId: nil, workspaceDisplayName: nil,
            authState: signedIn ? .signedIn : .signedOut,
            scheduleOwner: "\(id)-schedule", lastRefreshUnix: nil, lastRefreshFailed: false
        )
        pendingAmbiguousProfileAdd = nil
        mutationError = nil
        do {
            let result = try await bridge.applyStoreOperation(.addProfile(profile), to: store)
            if !result.ok, result.error?.kind == "ambiguousIdentity",
               let existingIDs = result.error?.existingIDs, !existingIDs.isEmpty {
                pendingAmbiguousProfileAdd = PendingAmbiguousProfileAdd(
                    profile: profile,
                    existingIDs: existingIDs
                )
                return
            }
            guard result.ok, let nextStore = result.store else {
                mutationError = "Add account failed: \(result.error?.kind ?? "rejected")"
                return
            }
            try persist(nextStore)
            mutationError = nil
            newProfileLabel = ""
            newProfileEmail = ""
        } catch {
            mutationError = "Add account failed: \(error)"
        }
    }

    private func confirmAmbiguousProfileAdd() async {
        guard let pending = pendingAmbiguousProfileAdd else { return }
        mutationError = nil
        do {
            let result = try await bridge.applyStoreOperation(
                .addProfileAfterIdentityReview(pending.profile, reviewedIDs: pending.existingIDs),
                to: store
            )
            if !result.ok, result.error?.kind == "ambiguousIdentity",
               let existingIDs = result.error?.existingIDs, !existingIDs.isEmpty {
                pendingAmbiguousProfileAdd = PendingAmbiguousProfileAdd(
                    profile: pending.profile,
                    existingIDs: existingIDs
                )
                mutationError = "The possible matches changed. Review the updated list before adding."
                return
            }
            guard result.ok, let nextStore = result.store else {
                pendingAmbiguousProfileAdd = nil
                mutationError = "Add account failed: \(result.error?.kind ?? "rejected")"
                return
            }
            try persist(nextStore)
            pendingAmbiguousProfileAdd = nil
            mutationError = nil
            newProfileLabel = ""
            newProfileEmail = ""
        } catch {
            mutationError = "Add account failed: \(error)"
        }
    }

    private func removeProfile(_ id: String) async {
        await applyMutation(.removeProfile(id: id), label: "Remove account")
    }

    private func moveProfile(_ id: String, by offset: Int) async {
        var orderedIds = accounts.map(\.id)
        guard let index = orderedIds.firstIndex(of: id) else { return }
        let destination = index + offset
        guard orderedIds.indices.contains(destination) else { return }
        orderedIds.swapAt(index, destination)
        await applyMutation(
            .reorderProfiles(provider: provider, accountIDs: orderedIds),
            label: "Reorder accounts"
        )
    }
}
