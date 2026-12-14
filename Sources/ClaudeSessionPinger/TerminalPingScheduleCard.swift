import SwiftUI
import TrackerDesignSystem

struct TerminalPingScheduleCard: View {
    @EnvironmentObject private var schedules: CombinedTerminalPingController
    let provider: CombinedTerminalPingController.Provider
    let selectedModel: String?
    let modelPicker: AnyView
    let effortOptions: [(id: String, title: String)]
    let onRestoreModel: (String) -> Void
    let refreshModels: () -> Void
    let refreshingModels: Bool

    @State private var times: [TrackerScheduleTime] = [5, 10, 15, 20].map { .init(hour: $0, minute: 0) }
    @State private var message = CombinedTerminalPingController.defaultPingMessage
    @State private var effortOverride: String?
    @State private var confirmClaudeSchedule = false
    @State private var confirmManual = false

    private var draftSlots: [CombinedTerminalPingController.DailySlot] { times.map { .init(hour: $0.hour, minute: $0.minute) } }
    private var validTimes: Bool { (1...8).contains(times.count) && Set(draftSlots).count == times.count }
    private var draftMessage: String? { CombinedTerminalPingController.normalizedMessage(message) }
    private var effort: String {
        Self.displayedEffort(override: effortOverride, advertised: effortOptions.map { $0.id })
    }
    private var effortChoice: String? { effortOptions.first { $0.id == effort }?.id }

    static func displayedEffort(override: String?, advertised: [String]) -> String {
        if let override { return override }
        return advertised.contains("low") ? "low" : ""
    }

    private func enableSchedule() {
        guard validPing, validTimes, let model = selectedModel, let text = draftMessage else { return }
        Task {
            await schedules.enable(provider, model: model, slots: draftSlots,
                attestsCreditsOff: true, message: text, effort: effortChoice)
        }
    }
    private var busy: Bool { schedules.checking.contains(provider) || schedules.sendingNow.contains(provider) }
    private var saved: CombinedTerminalPingController.Saved? { schedules.saved[provider] }
    private var validPing: Bool { selectedModel != nil && draftMessage != nil && (effort.isEmpty || effortChoice != nil) }
    private var activeDraftIsChanged: Bool {
        guard let saved else { return false }
        return selectedModel != saved.model || Set(draftSlots) != Set(saved.slots)
            || draftMessage != (saved.message ?? CombinedTerminalPingController.defaultPingMessage) || effortChoice != saved.effort
    }

    var body: some View {
        TrackerSettingsSection("Ping") {
            HStack {
                Toggle("Schedule pings", isOn: Binding(
                    get: { schedules.scheduleRequested(provider) },
                    set: { schedules.setScheduleRequested(provider, $0) }
                ))
                .fixedSize()
                .disabled(busy)
                .help("Prepare a daily schedule. Pings begin only after you save and the CLI account is verified.")
                Spacer()
                Button(refreshingModels ? "Refreshing…" : "Refresh models", action: refreshModels)
                    .disabled(refreshingModels)
            }
            modelPicker
            if !effortOptions.isEmpty || !effort.isEmpty {
                Picker("Effort", selection: Binding(get: { effort }, set: { effortOverride = $0 })) {
                    Text("Model default").tag("")
                    if !effort.isEmpty && effortChoice == nil { Text("Saved effort unavailable").tag(effort) }
                    ForEach(effortOptions, id: \.id) { pick in Text(pick.title).tag(pick.id) }
                }
            }
            TextField("Ping message", text: $message)
                .textFieldStyle(.roundedBorder)
            TrackerScheduleEditor(slots: $times, accent: .accentColor, allowsDistinctTimes: true)
            if let saved {
                HStack {
                    Button("Save ping settings") {
                        guard validTimes, let model = selectedModel, let text = draftMessage else { return }
                        _ = schedules.updateConfiguration(provider, model: model, slots: draftSlots,
                            message: text, effort: effortChoice, expected: saved)
                    }
                    .disabled(busy || !validPing || !validTimes || !activeDraftIsChanged)
                    if activeDraftIsChanged {
                        Button("Discard changes") { onRestoreModel(saved.model); load(saved) }.disabled(busy)
                    }
                }
                if activeDraftIsChanged { TrackerSettingsCaption("Scheduled pings keep the saved settings until you click Save ping settings.") }
                Toggle("Start sessions when available", isOn: Binding(
                    get: { schedules.autoStartEnabled.contains(provider) },
                    set: { schedules.setAutoStart(provider, enabled: $0) }
                ))
                .help("Scheduled pings within five hours take priority.")
            } else if schedules.scheduleRequested(provider) {
                HStack {
                    Button("Save schedule") {
                        if provider == .claude { confirmClaudeSchedule = true }
                        else { enableSchedule() }
                    }
                    .disabled(busy || !validPing || !validTimes)
                    TrackerSettingsCaption("Not running until saved.")
                }
            }
            Button(schedules.sendingNow.contains(provider) ? "Pinging…" : "Ping now") { confirmManual = true }
                .disabled(!validPing || busy)
            if let notice = schedules.notice[provider] { TrackerSettingsCaption(notice) }
        }
        .confirmationDialog("Send one \(provider.label) ping?", isPresented: $confirmManual, titleVisibility: .visible) {
            Button("Send one ping") {
                guard let model = selectedModel, let text = draftMessage else { return }
                Task {
                    await schedules.pingNow(provider, model: model, message: text, effort: effortChoice,
                                            confirmsIncludedOnly: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if provider == .claude && saved == nil {
                Text("Send only with paid extra usage off for this Claude account. This won't enable a schedule.")
            } else {
                Text("This uses the model and message above. It does not change or start a schedule.")
            }
        }
        .alert("Enable Claude pings?", isPresented: $confirmClaudeSchedule) {
            Button("Enable pings", action: enableSchedule)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enable only if paid extra usage is off for your signed-in Claude account.")
        }
        .onAppear { if let saved { load(saved) } }
        .onChange(of: saved) { if let updated = $0 { load(updated) } }
        .onChange(of: selectedModel) { _ in
            if saved?.model != selectedModel { effortOverride = nil }
        }
    }

    private func load(_ saved: CombinedTerminalPingController.Saved) {
        times = saved.slots.map(\.trackerTime)
        message = saved.message ?? CombinedTerminalPingController.defaultPingMessage
        effortOverride = saved.effort ?? ""
    }
}
