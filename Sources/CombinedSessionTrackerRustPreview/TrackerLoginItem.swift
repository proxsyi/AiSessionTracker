import AppKit
import ServiceManagement

@MainActor
enum TrackerLoginItem {
    static let preferenceKey = "tracker-launch-at-login"
    private(set) static var initialError: String?

    static var canRegister: Bool {
        guard RustPreviewIdentity.isLiveBuild else { return false }
        let location = Bundle.main.bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications").resolvingSymlinksInPath().path
        return location == "/Applications" || location == userApps
    }

    static func registerDefaultIfNeeded() {
        guard canRegister else { return }
        do {
            try applyFreshDefault(defaults: RustPreviewIdentity.appPreferences, status: SMAppService.mainApp.status) {
                try SMAppService.mainApp.register()
            }
        } catch {
            initialError = "macOS couldn’t enable Launch at Login automatically. You can try again here."
        }
    }

    // Run once. Never re-enable an explicitly saved choice, or override
    // macOS when the user has revoked approval in System Settings.
    static func applyFreshDefault(defaults: UserDefaults, status: SMAppService.Status, register: () throws -> Void) throws {
        guard defaults.object(forKey: preferenceKey) == nil else { return }
        defaults.set(true, forKey: preferenceKey)
        if status == .notRegistered || status == .notFound { try register() }
    }

    static func setEnabled(_ value: Bool) throws {
        let service = SMAppService.mainApp
        initialError = nil
        if value, service.status == .notRegistered || service.status == .notFound { try service.register() }
        if !value, service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
        RustPreviewIdentity.appPreferences.set(value, forKey: preferenceKey)
    }
}
