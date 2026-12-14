import SwiftUI
import TrackerDesignSystem

/// The menu sends only a saved, explicitly account-confirmed ping profile.
/// If none exists, Settings has the separate one-off confirmation flow.
struct TerminalMenuPingButton: View {
    @ObservedObject var schedules: CombinedTerminalPingController
    let provider: CombinedTerminalPingController.Provider

    var body: some View {
        if let saved = schedules.saved[provider] {
            VStack(alignment: .leading, spacing: 4) {
                Button(schedules.sendingNow.contains(provider) ? "Pinging…" : "Ping now") {
                    Task {
                        await schedules.pingNow(provider, model: saved.model, message: saved.message ?? CombinedTerminalPingController.defaultPingMessage,
                            effort: saved.effort, confirmsIncludedOnly: true, expectedAccount: saved.account)
                    }
                }
                .claudeGhostButton()
                .disabled(schedules.sendingNow.contains(provider) || schedules.checking.contains(provider))
                .help("Send one ping using your saved \(provider.label) model and message.")
                if let result = schedules.notice[provider] {
                    TrackerSettingsCaption(result)
                }
            }
        }
    }
}
