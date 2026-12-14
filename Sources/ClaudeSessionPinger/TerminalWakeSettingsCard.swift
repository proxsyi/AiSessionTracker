import SwiftUI
import TrackerDesignSystem

struct TerminalWakeSettingsCard: View {
    @EnvironmentObject private var schedules: CombinedTerminalPingController
    @State private var installing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TrackerSettingsCaption("Keep Session Tracker open. Wake support can wake a sleeping Mac for an enabled Claude or Codex schedule; it does not turn on a powered-off Mac or start a ping schedule.")
            Button(schedules.wakeHelperInstalled ? "Wake Helper Installed" : (installing ? "Installing…" : "Install CLI wake helper")) {
                installing = true
                Task {
                    await schedules.installTerminalWakeHelper()
                    installing = false
                }
            }
            .disabled(schedules.wakeHelperInstalled || installing || !schedules.available)
            if schedules.wakeHelperInstalled {
                Toggle("Wake Mac for scheduled CLI pings", isOn: Binding(
                    get: { schedules.wakeEnabled },
                    set: { schedules.setTerminalWakeEnabled($0) }
                ))
            } else {
                TrackerSettingsCaption("One-time administrator approval is required. Installing the helper does not enable wake support.")
            }
            if let status = schedules.wakeStatus { TrackerSettingsCaption(status) }
        }
        .onAppear { schedules.refreshTerminalWakeStatus() }
    }
}
