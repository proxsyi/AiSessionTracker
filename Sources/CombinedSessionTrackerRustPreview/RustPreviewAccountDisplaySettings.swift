import Combine
import Foundation

/// Display-only settings for the fixture-backed account dashboard. These
/// settings never contain provider credentials or usage data.
enum AccountSettingsScope: String, CaseIterable, Identifiable, Codable {
    case shared
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .shared: "Shared"
        case .custom: "Custom"
        }
    }
}

struct AccountDisplaySettings: Codable, Equatable {
    var showSession: Bool
    var showWeekly: Bool
    var showNextSession: Bool
    // Optional fields let previous archives preserve their visibility preference.
    private var sessionOptions: SessionOptions? = nil

    struct SessionOptions: Codable, Equatable {
        var possible = true
        var scheduled = true
        var any: Bool { possible || scheduled }
    }

    private var preferredSessionOptions: SessionOptions {
        guard let sessionOptions, sessionOptions.any else { return .init() }
        return sessionOptions
    }

    var showNextPossible: Bool {
        get { showNextSession && preferredSessionOptions.possible }
        set {
            guard newValue != showNextPossible else { return }
            let updated = SessionOptions(possible: newValue, scheduled: showNextScheduled)
            sessionOptions = updated.possible == updated.scheduled ? nil : updated
            showNextSession = updated.any
        }
    }

    var showNextScheduled: Bool {
        get { showNextSession && preferredSessionOptions.scheduled }
        set {
            guard newValue != showNextScheduled else { return }
            let updated = SessionOptions(possible: showNextPossible, scheduled: newValue)
            sessionOptions = updated.possible == updated.scheduled ? nil : updated
            showNextSession = updated.any
        }
    }

    init(showSession: Bool, showWeekly: Bool, showNextSession: Bool) {
        self.showSession = showSession
        self.showWeekly = showWeekly
        self.showNextSession = showNextSession
    }

    static let allVisible = AccountDisplaySettings(
        showSession: true,
        showWeekly: true,
        showNextSession: true
    )
}

/// Provider-wide defaults can be shared by all profiles; a profile can opt
/// into its own display overrides. Persistence is local to the Rust preview.
@MainActor
final class RustPreviewAccountDisplaySettingsModel: ObservableObject {
    private struct Archive: Codable, Equatable {
        var schemaVersion: Int
        var sharedByProvider: [String: AccountDisplaySettings]
        var scopeByProfile: [String: AccountSettingsScope]
        var customByProfile: [String: AccountDisplaySettings]

        static let empty = Archive(
            schemaVersion: 1,
            sharedByProvider: [:],
            scopeByProfile: [:],
            customByProfile: [:]
        )
    }

    @Published private var archive: Archive
    @Published private(set) var persistenceError: String?
    private let fileURL: URL
    private let loadFailed: Bool
    private var baseline: Archive?

    init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL()
        self.fileURL = resolvedURL
        let loaded = Self.load(from: resolvedURL)
        self.archive = loaded.archive
        self.persistenceError = loaded.error
        self.loadFailed = loaded.error != nil
    }

    private init(drafting source: RustPreviewAccountDisplaySettingsModel) {
        fileURL = source.fileURL
        archive = source.archive
        baseline = source.archive
        persistenceError = source.persistenceError
        loadFailed = source.loadFailed
    }

    func makeDraft() -> RustPreviewAccountDisplaySettingsModel { .init(drafting: self) }
    var hasChanges: Bool { baseline.map { $0 != archive } ?? false }

    func saveDraft(_ draft: RustPreviewAccountDisplaySettingsModel) -> Bool {
        guard let before = draft.baseline, draft.hasChanges else { return true }
        let disk = Self.load(from: fileURL)
        guard disk.error == nil else { return false }
        var result = disk.archive
        // Merge only the keys actually changed in Settings; a runtime
        // refresh or a separate account operation can update other keys.
        func merge<Key: Hashable, Value: Equatable>(_ old: [Key: Value], _ edited: [Key: Value],
                                                     _ current: inout [Key: Value]) {
            for key in Set(old.keys).union(edited.keys) where old[key] != edited[key] {
                current[key] = edited[key]
            }
        }
        merge(before.sharedByProvider, draft.archive.sharedByProvider, &result.sharedByProvider)
        merge(before.scopeByProfile, draft.archive.scopeByProfile, &result.scopeByProfile)
        merge(before.customByProfile, draft.archive.customByProfile, &result.customByProfile)
        persist(result)
        return persistenceError == nil
    }

    nonisolated static func defaultFileURL(sourceFilePath: String = #filePath) -> URL {
        RustPreviewProjectDataDirectory.fileURL(
            named: "rust-preview-account-display-settings.json",
            sourceFilePath: sourceFilePath
        )
    }

    func scope(forProfileID profileID: String) -> AccountSettingsScope {
        archive.scopeByProfile[profileID] ?? .shared
    }

    func sharedSettings(for provider: MultiAccountProvider) -> AccountDisplaySettings {
        archive.sharedByProvider[provider.rawValue] ?? .allVisible
    }

    func displaySettings(for profile: MultiAccountProfile) -> AccountDisplaySettings {
        guard scope(forProfileID: profile.id) == .custom else {
            return sharedSettings(for: profile.provider)
        }
        return archive.customByProfile[profile.id] ?? sharedSettings(for: profile.provider)
    }

    func setScope(_ scope: AccountSettingsScope, for profile: MultiAccountProfile) {
        var next = archive
        if scope == .custom, next.customByProfile[profile.id] == nil {
            next.customByProfile[profile.id] = next.sharedByProvider[profile.provider.rawValue] ?? .allVisible
        }
        if let baseline {
            let original = baseline.scopeByProfile[profile.id] ?? .shared
            next.scopeByProfile[profile.id] = scope == original ? baseline.scopeByProfile[profile.id] : scope
            if scope == original, original == .shared, baseline.customByProfile[profile.id] == nil,
               next.customByProfile[profile.id] == (next.sharedByProvider[profile.provider.rawValue] ?? .allVisible) {
                next.customByProfile[profile.id] = nil
            }
        } else { next.scopeByProfile[profile.id] = scope }
        persist(next)
    }

    func setSharedSettings(_ settings: AccountDisplaySettings, for provider: MultiAccountProvider) {
        var next = archive
        if let baseline, settings == (baseline.sharedByProvider[provider.rawValue] ?? .allVisible) {
            next.sharedByProvider[provider.rawValue] = baseline.sharedByProvider[provider.rawValue]
        } else { next.sharedByProvider[provider.rawValue] = settings }
        persist(next)
    }

    func setCustomSettings(_ settings: AccountDisplaySettings, forProfileID profileID: String) {
        var next = archive
        next.customByProfile[profileID] = settings
        persist(next)
    }

    func removeProfile(_ profileID: String) {
        var next = archive
        next.scopeByProfile.removeValue(forKey: profileID)
        next.customByProfile.removeValue(forKey: profileID)
        persist(next)
    }

    private func persist(_ next: Archive) {
        guard !loadFailed else { return }
        if baseline != nil { archive = next; return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(next).write(to: fileURL, options: .atomic)
            archive = next
            persistenceError = nil
        } catch {
            persistenceError = "Account display settings could not be saved."
        }
    }

    private static func load(from fileURL: URL) -> (archive: Archive, error: String?) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return (.empty, nil)
        }
        do {
            let decoded = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: fileURL))
            guard decoded.schemaVersion == Archive.empty.schemaVersion else {
                return (.empty, "Account display settings use an unsupported format.")
            }
            return (decoded, nil)
        } catch {
            return (.empty, "Account display settings could not be read.")
        }
    }
}
