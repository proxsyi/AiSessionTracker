import SwiftUI
import TrackerDesignSystem

struct RustPreviewPingModel: Identifiable, Sendable {
    let id: String
    let name: String
    let efforts: [String]

    static func sorted(_ models: [Self], provider: MultiAccountProvider) -> [Self] {
        let families = provider == .claude ? ["haiku", "sonnet", "opus"] : ["nano", "mini", "luna", "terra", "sol", "astra"]
        func rank(_ model: Self) -> Int { families.firstIndex(where: model.id.lowercased().contains) ?? families.count }
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }.sorted {
            rank($0) == rank($1) ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : rank($0) < rank($1)
        }
    }
}

@MainActor
final class RustPreviewPingerDraft: ObservableObject {
    struct Time: Identifiable {
        let id = UUID()
        var date: Date
    }
    @Published var times: [Time] = [.init(date: Date())]
    @Published var claudeModel = ""
    @Published var codexModel = ""
    @Published var claudeEffort = ""
    @Published var codexEffort = ""
    @Published var text = RustPreviewPingScheduler.defaultMessage
    @Published var scheduleOn = false
    @Published var autoStart = false
    private var loaded = false

    func loadOnce(from plan: RustPreviewPingScheduler.Plan?) {
        guard !loaded else { return }
        loaded = true
        guard let plan else { return }
        scheduleOn = true
        times = plan.slots.map {
            .init(date: Calendar.autoupdatingCurrent.date(bySettingHour: $0.hour, minute: $0.minute, second: 0, of: Date()) ?? Date())
        }
        claudeModel = plan.claudeModel
        codexModel = plan.codexModel
        claudeEffort = plan.claudeEffort ?? ""
        codexEffort = plan.codexEffort ?? ""
        text = plan.pingText ?? RustPreviewPingScheduler.defaultMessage
        autoStart = plan.autoStart ?? false
    }
}

@MainActor
struct RustPreviewPingScheduleSettings: View {
    @ObservedObject var model: RustPreviewAppModel
    @ObservedObject var scheduler: RustPreviewPingScheduler
    @ObservedObject var draft: RustPreviewPingerDraft
    let provider: MultiAccountProvider
    let clearGlass: Bool
    @State private var attemptedCatalogRefresh = false
    private var profiles: [MultiAccountProfile] { model.multiAccountStore.profiles.filter { $0.authState == .signedIn } }
    private var providerProfiles: [MultiAccountProfile] { profiles.filter { $0.provider == provider } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Session Pinger").font(.headline)
                    Text(connectionSummary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.isRefreshingUsage ? "Refreshing…" : "Refresh Usage") {
                    Task { await model.refreshProfileUsage() }
                }.trackerGhostButton().disabled(model.isRefreshingUsage || profiles.isEmpty)
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle("Schedule pings", isOn: $draft.scheduleOn).toggleStyle(.switch).controlSize(.small)
                    Spacer()
                    Button(model.modelCatalogLoading ? "Refreshing…" : "Refresh Models") {
                        Task { await model.refreshPingModels(for: provider) }
                    }.trackerGhostButton().disabled(model.modelCatalogLoading || model.isRefreshingUsage || providerProfiles.isEmpty)
                }
                if let note = model.modelCatalogNote, note.hasPrefix(provider.displayName) { TrackerSettingsCaption(note) }

                VStack(alignment: .leading, spacing: 10) {
                    if providerProfiles.isEmpty {
                        TrackerSettingsCaption("Connect a \(provider.displayName) account to choose its ping model.")
                    } else if provider == .claude {
                        modelCard(.claude, selected: $draft.claudeModel, effort: $draft.claudeEffort)
                    } else {
                        modelCard(.codex, selected: $draft.codexModel, effort: $draft.codexEffort)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Ping message").font(.caption).foregroundStyle(.secondary)
                        TextField("Ping message", text: $draft.text).labelsHidden()
                    }
                    HStack {
                        Text("Daily times").font(.subheadline.weight(.semibold))
                        Spacer()
                        Button { addTime() } label: { Label("Add time", systemImage: "plus.circle") }
                            .trackerGhostButton().disabled(draft.times.count >= 8)
                    }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach($draft.times) { $slot in
                            HStack(spacing: 8) {
                                DatePicker("Scheduled time", selection: $slot.date, displayedComponents: .hourAndMinute).labelsHidden()
                                Spacer(minLength: 0)
                                Button { draft.times.removeAll { $0.id == slot.id } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.plain).accessibilityLabel("Remove time").disabled(draft.times.count == 1)
                            }
                            .padding(7)
                            .trackerGlassPanel(cornerRadius: 8, clearGlass: clearGlass)
                        }
                    }
                    Toggle("Start sessions when available", isOn: $draft.autoStart)
                        .toggleStyle(.switch).controlSize(.small)
                    if draft.autoStart {
                        TrackerSettingsCaption("Starts together when every scheduled account has a fresh session and the next scheduled ping is more than five hours away.")
                    }
                }
                .disabled(!draft.scheduleOn)
                .opacity(draft.scheduleOn ? 1 : 0.55)
                HStack {
                    if let next = scheduler.next {
                        Text("Next: \(next.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Save ping settings", action: save).trackerGhostButton()
                        .disabled(profiles.isEmpty || (!draft.scheduleOn && scheduler.plan == nil))
                }
                if let status = scheduler.message { TrackerSettingsCaption(status) }
            }
            .padding(11)
            .trackerGlassPanel(cornerRadius: 12, clearGlass: clearGlass)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("rust-preview-shared-ping-settings")
        .onAppear { draft.loadOnce(from: scheduler.plan) }
        .onChange(of: providerProfiles.map(\.id)) { _ in attemptedCatalogRefresh = false }
        .task(id: providerProfiles.map(\.id).joined(separator: "|") + ":" + String(model.isRefreshingUsage)) {
            guard !attemptedCatalogRefresh, !model.isRefreshingUsage, !providerProfiles.isEmpty,
                  model.pingModels[provider] == nil else { return }
            attemptedCatalogRefresh = true
            await model.refreshPingModels(for: provider)
        }
    }

    private var connectionSummary: String {
        let ready = providerProfiles.filter { model.profileUsage[$0.id]?.contains { $0.usedPercent != nil } == true }.count
        let models = model.pingModels[provider]?.count ?? 0
        return "\(ready)/\(providerProfiles.count) accounts reporting usage · \(models) models"
    }

    private func modelCard(_ provider: MultiAccountProvider, selected: Binding<String>, effort: Binding<String>) -> some View {
        let choices = model.pingModels[provider] ?? []
        let current = choices.first(where: { $0.id == selected.wrappedValue })
        let allowed = provider == .claude ? ["low", "medium", "high", "xhigh", "max"] : ["minimal", "low", "medium", "high", "xhigh"]
        let available = allowed.filter { current?.efforts.contains($0) == true }
        return VStack(alignment: .leading, spacing: 6) {
            Label(provider.displayName, systemImage: provider == .claude ? "sparkle" : "chevron.left.forwardslash.chevron.right")
                .font(.subheadline.weight(.semibold))
            if choices.isEmpty {
                TextField("\(provider.displayName) model ID", text: selected, prompt: Text("Full model ID"))
                    .onChange(of: selected.wrappedValue) { _ in effort.wrappedValue = "" }
            } else {
                Picker("\(provider.displayName) model", selection: selected) {
                    Text("Choose a model").tag("")
                    ForEach(choices) { Text($0.name).tag($0.id) }
                    if !selected.wrappedValue.isEmpty && current == nil { Text(selected.wrappedValue).tag(selected.wrappedValue) }
                }.labelsHidden()
                    .onChange(of: selected.wrappedValue) { _ in effort.wrappedValue = "" }
            }
            Picker("\(provider.displayName) effort", selection: effort) {
                Text("Model default").tag("")
                ForEach(available, id: \.self) { Text($0.capitalized).tag($0) }
                if !effort.wrappedValue.isEmpty && !available.contains(effort.wrappedValue) {
                    Text(effort.wrappedValue.capitalized).tag(effort.wrappedValue)
                }
            }.labelsHidden().disabled(available.isEmpty && effort.wrappedValue.isEmpty)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .trackerGlassPanel(cornerRadius: 8, tint: (provider == .claude ? Color.orange : Color.mint).opacity(0.10), clearGlass: clearGlass)
    }

    private func addTime() {
        let calendar = Calendar.autoupdatingCurrent
        let existing = Set(draft.times.map { calendar.component(.hour, from: $0.date) * 60 + calendar.component(.minute, from: $0.date) })
        let start = draft.times.last.map { calendar.component(.hour, from: $0.date) * 60 + calendar.component(.minute, from: $0.date) } ?? 0
        guard let point = (1...24).map({ (start + $0 * 60) % 1440 }).first(where: { !existing.contains($0) }),
              let value = calendar.date(bySettingHour: point / 60, minute: point % 60, second: 0, of: Date()) else { return }
        draft.times.append(.init(date: value))
    }

    private func save() {
        if !draft.scheduleOn { scheduler.stop(); return }
        let slots = draft.times.map { time -> RustPreviewPingScheduler.Slot in
            let fields = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: time.date)
            return .init(hour: fields.hour ?? -1, minute: fields.minute ?? -1)
        }
        scheduler.save(slots: slots, claudeModel: draft.claudeModel, codexModel: draft.codexModel,
                       claudeEffort: draft.claudeEffort.isEmpty ? nil : draft.claudeEffort,
                       codexEffort: draft.codexEffort.isEmpty ? nil : draft.codexEffort, text: draft.text,
                       autoStart: draft.autoStart, consent: true)
    }
}
