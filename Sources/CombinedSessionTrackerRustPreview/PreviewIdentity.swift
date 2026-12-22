import Foundation

/// Storage and bundle identifiers for the side-by-side preview. Every value
/// differs from each production constant so the preview can never read or
/// write the installed app's settings, histories or credentials.
/// `RustPreviewIsolationTests` compares these against the real production
/// constants.
enum RustPreviewIdentity {
    static let bundleIdentifier = "com.proxsyi.sessiontracker.rustpreview"
    static let liveDevBundleIdentifier = bundleIdentifier + ".menubardev.signin"
    static let productionBundleIdentifier = "com.proxsyi.sessiontracker"

    static var isProduction: Bool {
#if TRACKER_PRODUCTION
        Bundle.main.bundleIdentifier == productionBundleIdentifier
#else
        false
#endif
    }

    static var isLiveBuild: Bool {
        isProduction || Bundle.main.bundleIdentifier == liveDevBundleIdentifier
    }

    static let defaultsSuiteName = "com.proxsyi.sessiontracker.rustpreview.defaults"
    /// Reserved name only. The preview never calls a Keychain API, so this
    /// service is never read or written; it exists so the isolation test can
    /// pin a distinct value should a later pass need one.
    static let keychainService = "com.proxsyi.sessiontracker.rustpreview.keychain"
    static let windowTitle = "Session Tracker (Rust Preview) — fixture data only"
    static let menuBarTitle = "Session Tracker (Rust Preview)"
    static let menuBarSymbolName = "chart.bar.fill"

    static var appPreferences: UserDefaults {
        let id = Bundle.main.bundleIdentifier ?? bundleIdentifier
        let allowed = [bundleIdentifier, liveDevBundleIdentifier] + (isProduction ? [productionBundleIdentifier] : [])
        return UserDefaults(suiteName: (allowed.contains(id) ? id : bundleIdentifier) + ".preferences") ?? defaults()
    }

    static var featurePreferencesDomain: String {
        isProduction ? productionBundleIdentifier + ".settings" : bundleIdentifier
    }

    enum IsolatedDefaultsError: Error {
        case suiteUnavailable(String)
    }

    static func makeIsolatedDefaults(
        suiteFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) throws -> UserDefaults {
        guard let defaults = suiteFactory(defaultsSuiteName) else {
            throw IsolatedDefaultsError.suiteUnavailable(defaultsSuiteName)
        }
        return defaults
    }

    static func defaults() -> UserDefaults {
        do {
            return try makeIsolatedDefaults()
        } catch {
            preconditionFailure("Unable to create isolated Rust preview defaults: \(error)")
        }
    }
}
