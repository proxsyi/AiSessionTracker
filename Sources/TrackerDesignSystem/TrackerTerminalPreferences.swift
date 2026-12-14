import Foundation

/// New CLI controls never inherit legacy alert/history opt-ins implicitly.
public enum TrackerTerminalPreferences {
    public static let claudeAlerts = "terminalClaudeAlertsEnabled"
    public static let codexAlerts = "terminalCodexAlertsEnabled"
    public static let claudeHistory = "terminalClaudeWeeklyHistoryEnabled"
    public static let codexHistory = "terminalCodexWeeklyHistoryEnabled"

    public static func alertsKey(for provider: TrackerNotificationProvider) -> String? {
        switch provider {
        case .claude: claudeAlerts
        case .codex: codexAlerts
        default: nil
        }
    }

    public static func alertsEnabled(for provider: TrackerNotificationProvider, defaults: UserDefaults = .standard) -> Bool {
        alertsKey(for: provider).map(defaults.bool(forKey:)) ?? false
    }
}
