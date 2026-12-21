import SwiftUI
import TrackerDesignSystem

@MainActor
struct RustPreviewAlertSettings: View {
    @ObservedObject var model: RustPreviewAppModel
    let provider: MultiAccountProvider
    let accent: Color
    let clearGlass: Bool
    @State private var testStatus: String?
    private var alerts: RustPreviewAlerts { model.alertSettings(provider) }
    private var enabled: Bool { alerts.flag(alerts.masterKey, default: false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TrackerSettingsCard(clearGlass: clearGlass) {
                TrackerSettingsSection("\(provider.displayName) notifications") {
                    row("Enable notifications", alerts.masterKey, default: false)
                        .accessibilityIdentifier("rust-preview-notifications-master-\(provider.rawValue)")
                    TrackerSettingsCaption("Turn off to mute all \(provider.displayName) notifications without changing your alert choices.")
                }
            }

            category("Usage alerts", .usage) {
                usage("Session (Five hours)", .fiveHour)
                usage("Weekly (Seven days)", .weekly)
            }
            category("Ping alerts", .ping) {
                TrackerPingAlertSettings(failures: binding(alerts.optionKey("PingFailure")),
                    available: binding(alerts.optionKey("SessionAvailable")),
                    sent: binding(alerts.optionKey("PingStarted")),
                    scheduled: binding(alerts.optionKey("PingSucceeded")),
                    accent: accent, clearGlass: clearGlass)
            }
            category("Service alerts", .service) {
                row("Service outages", alerts.optionKey("OutageAlerts"))
                row("Degraded performance", alerts.optionKey("DegradedAlerts"))
                Button("Send test notification") {
                    guard alerts.allows(.service) else { return }
                    Task { testStatus = await TrackerNotifications.shared.sendTest(provider: alerts.notificationProvider) }
                }.trackerGhostButton()
                if let testStatus { TrackerSettingsCaption(testStatus) }
            }
        }
    }

    private func category<Content: View>(_ title: String, _ category: RustPreviewAlerts.Category,
                                         @ViewBuilder content: () -> Content) -> some View {
        let key = alerts.categoryKey(category)
        let isOn = alerts.flag(key)
        return TrackerSettingsCard(clearGlass: clearGlass) {
            TrackerSettingsSection(title) {
                row("Enable " + title.lowercased(), key)
                VStack(alignment: .leading, spacing: 10, content: content)
                    .disabled(!isOn)
                    .opacity(isOn ? 1 : 0.48)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.48)
        .accessibilityIdentifier("rust-preview-alert-group-\(category.rawValue)")
    }

    private func usage(_ title: String, _ window: MultiAccountWindow) -> some View {
        let fallback = model.defaultAlertThresholds(provider, window: window)
        return TrackerUsageAlertSetting(title,
            enabled: binding(alerts.usageKey(window), default: !fallback.isEmpty),
            thresholds: Binding(
                get: { alerts.thresholds(for: window, fallback: fallback.isEmpty ? [75, 90] : fallback) },
                set: { new in
                    model.objectWillChange.send()
                    alerts.defaults.set(new.sorted(), forKey: alerts.thresholdKey(window))
                }),
            accent: accent, clearGlass: clearGlass)
    }

    private func row(_ title: String, _ key: String, default fallback: Bool = true) -> some View {
        TrackerSettingsToggleRow(title, isOn: binding(key, default: fallback), accent: accent, clearGlass: clearGlass)
    }

    private func binding(_ key: String, default fallback: Bool = true) -> Binding<Bool> {
        Binding(get: { alerts.flag(key, default: fallback) }, set: { value in
            model.objectWillChange.send()
            alerts.defaults.set(value, forKey: key)
            if !value { testStatus = nil }
        })
    }
}
