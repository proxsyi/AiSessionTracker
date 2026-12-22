import SwiftUI
import TrackerDesignSystem

struct RustPreviewWakeSettings: View {
    @ObservedObject var wake: RustPreviewWakeSupport
    @Binding var enabled: Bool

    var body: some View {
        TrackerSettingsSection("Wake Support") {
            TrackerSettingsCaption(wake.status)
            if wake.installed {
                Toggle("Wake this Mac for scheduled pings", isOn: $enabled)
                    .disabled(wake.testTarget != nil)
                if wake.testTarget == nil {
                    Button("Run wake test") { wake.beginTest() }.trackerGhostButton()
                } else {
                    Button("Cancel wake test") { wake.cancelTest() }.trackerGhostButton()
                }
            } else {
                Button(wake.busy ? "Installing…" : "Install Wake Support") { wake.install() }
                    .trackerGhostButton().disabled(wake.busy)
            }
            TrackerSettingsCaption("Uses a separate alarm. Keep Ai Session Tracker running and your Mac connected to power.")
        }
    }
}
