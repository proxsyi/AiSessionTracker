import SwiftUI
import TrackerDesignSystem

struct RustPreviewPingScheduleSettings: View {
    @ObservedObject var scheduler: RustPreviewPingScheduler
    let profiles: [MultiAccountProfile]
    @State private var time = Date()
    @State private var claudeModel = ""
    @State private var codexModel = ""
    @State private var consent = false

    var body: some View {
        let eligible = profiles.filter { $0.authState == .signedIn }
        TrackerSettingsSection("Scheduled pings") {
            VStack(alignment: .leading, spacing: 10) {
                TrackerSettingsCaption("Send a short ping to all signed-in Claude and Codex accounts at the same local time. Save again to include newly signed-in accounts.")
                DatePicker("Daily time", selection: $time, displayedComponents: .hourAndMinute)
                if eligible.contains(where: { $0.provider == .claude }) {
                    TextField("Claude model ID", text: $claudeModel, prompt: Text("Full Claude model ID"))
                }
                if eligible.contains(where: { $0.provider == .codex }) {
                    TextField("Codex model ID", text: $codexModel, prompt: Text("Full Codex model ID"))
                }
                Toggle("Paid extra usage is off for these accounts. I approve one scheduled ping per account.", isOn: $consent)
                HStack {
                    Button("Save schedule") {
                        let fields = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: time)
                        guard let hour = fields.hour, let minute = fields.minute else { return }
                        if scheduler.save(hour: hour, minute: minute, claudeModel: claudeModel, codexModel: codexModel, consent: consent) {
                            consent = false
                        }
                    }
                    .disabled(eligible.isEmpty || !consent)
                    if scheduler.plan != nil { Button("Turn off schedule") { scheduler.stop() } }
                }
                if let plan = scheduler.plan, let next = scheduler.next {
                    Text("Next: \(next.formatted(date: .abbreviated, time: .shortened)) · \(plan.accounts.count) accounts")
                        .font(.caption)
                }
                if let status = scheduler.message { TrackerSettingsCaption(status) }
            }
            .onAppear {
                guard let plan = scheduler.plan else { return }
                time = Calendar.autoupdatingCurrent.date(bySettingHour: plan.hour, minute: plan.minute, second: 0, of: Date()) ?? Date()
                claudeModel = plan.claudeModel
                codexModel = plan.codexModel
            }
        }
    }
}
