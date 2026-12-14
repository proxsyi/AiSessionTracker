import SwiftUI
import TrackerDesignSystem

struct TerminalPingScheduleCard: View {
    @EnvironmentObject private var schedules: CombinedTerminalPingController
    let provider: CombinedTerminalPingController.Provider
    let selectedModel: String?
    private struct DraftTime: Identifiable {
        let id = UUID()
        var time: Date
    }

    @State private var times = [DraftTime(time:
        Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date())]
    @State private var creditsOff = false
    @State private var message = "Reply only OK."

    private var draftSlots: [CombinedTerminalPingController.DailySlot] {
        times.compactMap {
            let pieces = Calendar.current.dateComponents([.hour, .minute], from: $0.time)
            guard let hour = pieces.hour, let minute = pieces.minute else { return nil }
            return .init(hour: hour, minute: minute)
        }
    }

    var body: some View {
        GroupBox("\(provider.label) daily ping") {
            VStack(alignment: .leading, spacing: 7) {
                if let saved = schedules.saved[provider] {
                    let stamp = saved.slots.map { $0.label }.joined(separator: ", ")
                    Text("On · " + stamp + " · " + saved.model)
                    Text("Message: " + (saved.message ?? "Reply only OK.")).foregroundStyle(.secondary)
                    if selectedModel != saved.model {
                        Text("To use the newly selected model, turn this schedule off and enable it again.")
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Start sessions when available", isOn: Binding(
                        get: { schedules.autoStartEnabled.contains(provider) },
                        set: { schedules.setAutoStart(provider, enabled: $0) }
                    ))
                    .help("Opt in to extra pings on this verified account, only while the app is open. A scheduled ping within five hours always takes priority.")
                    Button("Turn off") { schedules.disable(provider); creditsOff = false }
                } else {
                    ForEach($times) { $entry in
                        HStack {
                            DatePicker("Local time", selection: $entry.time, displayedComponents: .hourAndMinute)
                            if times.count > 1 {
                                Button("Remove") { times.removeAll { $0.id == entry.id } }
                            }
                        }
                    }
                    Button("Add time") { times.append(DraftTime(time:
                        (times.last?.time ?? Date()).addingTimeInterval(5 * 3600))) }
                        .disabled(times.count >= 8)
                    TextField("Ping message", text: $message)
                        .textFieldStyle(.roundedBorder)
                    TrackerSettingsCaption("One line, up to 512 bytes. Slash commands aren’t allowed.")
                    Toggle("I turned off usage credits for this account", isOn: $creditsOff)
                    Button(schedules.checking.contains(provider) ? "Checking…" : "Enable daily ping") {
                        guard let model = selectedModel, !draftSlots.isEmpty else { return }
                        Task { await schedules.enable(provider, model: model, slots: draftSlots,
                                                      attestsCreditsOff: creditsOff, message: message) }
                    }
                    .disabled(!creditsOff || selectedModel == nil || Set(draftSlots).count != times.count ||
                              CombinedTerminalPingController.normalizedMessage(message) == nil ||
                              schedules.checking.contains(provider))
                }
                if let notice = schedules.notice[provider] {
                    Text(notice).foregroundStyle(.secondary)
                }
            }
        }
    }
}
