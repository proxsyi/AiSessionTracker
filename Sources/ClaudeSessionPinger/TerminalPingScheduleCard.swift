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

    // Use a stable reference day for time-only rows so today's DST gap
    // cannot silently normalize an existing 2:30 a.m. schedule.
    private static func draftTime(_ slot: CombinedTerminalPingController.DailySlot) -> DraftTime {
        let components = DateComponents(year: 2000, month: 1, day: 15, hour: slot.hour, minute: slot.minute)
        return DraftTime(time: Calendar.current.date(from: components) ?? Date())
    }

    @State private var times = [Self.draftTime(.init(hour: 9, minute: 0))]
    @State private var creditsOff = false
    @State private var message = "Reply only OK."
    @State private var editing: CombinedTerminalPingController.Saved?
    @State private var editError: String?

    private var draftSlots: [CombinedTerminalPingController.DailySlot] {
        times.compactMap {
            let pieces = Calendar.current.dateComponents([.hour, .minute], from: $0.time)
            guard let hour = pieces.hour, let minute = pieces.minute else { return nil }
            return .init(hour: hour, minute: minute)
        }
    }

    private var validTimes: Bool {
        (1...8).contains(times.count) && draftSlots.count == times.count &&
            Set(draftSlots).count == times.count
    }

    private var timeEditor: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach($times) { $entry in
                HStack {
                    DatePicker("Local time", selection: $entry.time, displayedComponents: .hourAndMinute)
                    if times.count > 1 {
                        Button("Remove") { times.removeAll { $0.id == entry.id } }
                    }
                }
            }
            Button("Add time") {
                let pieces = Calendar.current.dateComponents([.hour, .minute], from: times.last?.time ?? Date())
                let start = (pieces.hour ?? 9) * 60 + (pieces.minute ?? 0)
                let used = Set(draftSlots)
                for offset in 1...1440 {
                    let minute = (start + 300 + offset - 1) % 1440
                    let slot = CombinedTerminalPingController.DailySlot(hour: minute / 60, minute: minute % 60)
                    if !used.contains(slot) { times.append(Self.draftTime(slot)); break }
                }
            }
            .disabled(times.count >= 8)
            if !validTimes { TrackerSettingsCaption("Use a different time for each daily ping.") }
        }
    }

    private func stopEditing(use slots: [CombinedTerminalPingController.DailySlot]) {
        editing = nil
        editError = nil
        times = slots.map(Self.draftTime)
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
                    if let expected = editing {
                        timeEditor
                        HStack {
                            Button("Cancel") { stopEditing(use: saved.slots) }
                            Button("Save times") {
                                if schedules.updateTimes(provider, slots: draftSlots, expected: expected) {
                                    stopEditing(use: draftSlots)
                                } else {
                                    editError = "The schedule changed. Cancel and reopen the editor."
                                }
                            }
                            .disabled(!validTimes || Set(draftSlots) == Set(expected.slots) || editError != nil)
                        }
                        if let editError { TrackerSettingsCaption(editError) }
                    } else {
                        HStack {
                            Button("Edit times") {
                                times = saved.slots.map(Self.draftTime)
                                editing = saved
                            }
                            Button("Turn off") {
                                stopEditing(use: saved.slots)
                                schedules.disable(provider)
                                creditsOff = false
                            }
                        }
                    }
                } else {
                    timeEditor
                    TextField("Ping message", text: $message)
                        .textFieldStyle(.roundedBorder)
                    TrackerSettingsCaption("One line, up to 512 bytes. Slash commands aren’t allowed.")
                    Toggle("I turned off usage credits for this account", isOn: $creditsOff)
                    Button(schedules.checking.contains(provider) ? "Checking…" : "Enable daily ping") {
                        guard let model = selectedModel, !draftSlots.isEmpty else { return }
                        Task { await schedules.enable(provider, model: model, slots: draftSlots,
                                                      attestsCreditsOff: creditsOff, message: message) }
                    }
                    .disabled(!creditsOff || selectedModel == nil || !validTimes ||
                              CombinedTerminalPingController.normalizedMessage(message) == nil ||
                              schedules.checking.contains(provider))
                }
                if let notice = schedules.notice[provider] {
                    Text(notice).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: schedules.saved[provider]) { updated in
            if updated == nil || editing == nil {
                stopEditing(use: updated?.slots ?? draftSlots)
            }
        }
    }
}
