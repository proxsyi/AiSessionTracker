import Foundation
import TrackerDesignSystem

struct RustPreviewAlerts {
    enum Category: String { case usage, ping, service }
    static let defaultUsageThresholds: Set<Int> = [50, 90]
    let provider: MultiAccountProvider
    let defaults: UserDefaults

    var notificationProvider: TrackerNotificationProvider { provider == .claude ? .claude : .codex }
    var masterKey: String {
        provider == .claude ? TrackerTerminalPreferences.claudeAlerts : TrackerTerminalPreferences.codexAlerts
    }

    var enabled: Bool { flag(masterKey) }

    func categoryKey(_ category: Category) -> String { "preview.\(provider.rawValue).alerts.\(category.rawValue)" }
    func optionKey(_ suffix: String) -> String { "\(provider.rawValue)\(suffix)" }
    func usageKey(_ window: MultiAccountWindow) -> String { optionKey("UsageAlerts.\(window.rawValue)") }
    func thresholdKey(_ window: MultiAccountWindow) -> String { optionKey("UsageThresholds.\(window.rawValue)") }

    func flag(_ key: String, default fallback: Bool = true) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    func allows(_ category: Category, option: String? = nil, optionDefault: Bool = true) -> Bool {
        enabled && flag(categoryKey(category)) &&
            (option.map { flag($0, default: optionDefault) } ?? true)
    }

    func thresholds(for window: MultiAccountWindow, fallback: Set<Int> = Self.defaultUsageThresholds) -> Set<Int> {
        guard let values = defaults.array(forKey: thresholdKey(window)) as? [Int] else { return fallback }
        return Set(values.filter { [25, 50, 75, 90, 95, 100].contains($0) })
    }
}
