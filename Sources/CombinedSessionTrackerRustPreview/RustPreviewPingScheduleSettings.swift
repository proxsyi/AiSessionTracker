import SwiftUI
import TrackerDesignSystem

struct RustPreviewPingModel: Identifiable, Sendable {
    let id: String
    let name: String
    let efforts: [String]

    func availableEfforts(for provider: MultiAccountProvider) -> [String] {
        let order = provider == .claude ? ["low", "medium", "high", "xhigh", "max"] : ["minimal", "low", "medium", "high", "xhigh"]
        return order.filter(efforts.contains)
    }

    func resolvedEffort(_ preferred: String, for provider: MultiAccountProvider) -> String? {
        let available = availableEfforts(for: provider)
        return available.contains(preferred) ? preferred : available.first
    }

    // Public Anthropic input/output rates for short pings are the proxy here;
    // these are not measured Claude Code subscription usage percentages.
    static func recommendedModel(in models: [Self], for provider: MultiAccountProvider) -> String? {
        // The Codex order uses OpenAI's Standard credits per input/output token,
        // not model age or the display sort order.
        let cheapest = provider == .claude
            ? ["claude-haiku-5-5", "claude-haiku-4-5"]
            : ["gpt-6-luna", "gpt-5.6-luna", "gpt-6.1-terra", "gpt-6-sol", "gpt-6.1-sol", "gpt-6.2-sol",
               "gpt-6.2-astra", "gpt-6.3-astra", "gpt-6-astra"]
        for family in cheapest {
            if let model = models.first(where: { $0.id == family || $0.id.hasPrefix(family + "-") }) {
                return model.id
            }
        }
        return nil
    }

    var claudePickerName: String {
        let cleaned = name.replacingOccurrences(
            of: #"(?i)\s*\((?:default(?:\s*(?:,|/|and)\s*recommended)?|recommended)\)"#,
            with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && !["default", "recommended", "default and recommended", "default recommended"].contains(cleaned.lowercased()) {
            return cleaned
        }
        let model = id.split(separator: "-")
        guard model.count >= 4 else { return id }
        return "Claude \(model[1].capitalized) \(model[2]).\(model[3])"
    }

    static func sorted(_ models: [Self], provider: MultiAccountProvider) -> [Self] {
        let families = provider == .claude ? ["haiku", "sonnet", "opus", "fable"] : ["luna", "terra", "sol", "astra"]
        func words(_ value: String) -> [String] {
            value.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        func version(_ value: String) -> [Int] {
            // Versions are compact numeric components. Dated model IDs use
            // a longer suffix, which must not be mistaken for a version.
            let parts = words(value).drop(while: { Int($0) == nil })
            return parts.prefix(while: { $0.count <= 3 && Int($0) != nil }).compactMap { Int($0) }
        }
        var seen = Set<String>()
        return models.filter { seen.insert($0.id).inserted }.map { model in
            let names = words(model.id) + words(model.name)
            let rank = families.firstIndex(where: names.contains) ?? families.count
            let idVersion = version(model.id)
            return (model: model, rank: rank, version: idVersion.isEmpty ? version(model.name) : idVersion)
        }.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            for index in 0..<max(lhs.version.count, rhs.version.count) {
                let left = index < lhs.version.count ? lhs.version[index] : 0
                let right = index < rhs.version.count ? rhs.version[index] : 0
                if left != right { return left < right }
            }
            let order = lhs.model.name.localizedStandardCompare(rhs.model.name)
            if order == .orderedSame { return lhs.model.id < rhs.model.id }
            return order == .orderedAscending
        }.map(\.model)
    }
}

@MainActor
final class RustPreviewPingerDraft: ObservableObject {
    struct Time: Identifiable {
        let id = UUID()
        var date: Date
    }
    @Published var times: [Time] = RustPreviewPingerDraft.makeTimes(from: [5, 10, 15, 20].map {
        RustPreviewPingScheduler.Slot(hour: $0, minute: 0)
    })
    @Published var claudeModel = ""
    @Published var codexModel = ""
    @Published var claudeEffort = ""
    @Published var codexEffort = ""
    @Published var text = RustPreviewPingScheduler.defaultMessage
    @Published var scheduleOn = true
    @Published var autoStart = false
    @Published var accountSyncRequested = false
    @Published var claudeStacking = RustPreviewPingScheduler.Stacking()
    @Published var codexStacking = RustPreviewPingScheduler.Stacking()

    func stacking(for provider: MultiAccountProvider) -> RustPreviewPingScheduler.Stacking {
        provider == .claude ? claudeStacking : codexStacking
    }
    private var loaded = false
    private static let scheduleEnabledKey = "tracker-ping-schedule-enabled"
    private static let inactiveKey = "rust-preview-inactive-ping-settings-v1"

    private struct InactiveSettings: Codable, Equatable {
        let slots: [RustPreviewPingScheduler.Slot]
        let claudeModel: String
        let codexModel: String
        let claudeEffort: String
        let codexEffort: String
        let text: String
        let autoStart: Bool
        let claudeStacking: RustPreviewPingScheduler.Stacking?
        let codexStacking: RustPreviewPingScheduler.Stacking?
    }

    private var baseline: InactiveSettings?
    private var baselineEnabled = true

    var dailySlots: [RustPreviewPingScheduler.Slot] {
        times.map { time in
            let fields = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: time.date)
            return .init(hour: fields.hour ?? -1, minute: fields.minute ?? -1)
        }
    }

    var stackingValid: Bool { claudeStacking.valid && codexStacking.valid }

    private var snapshot: InactiveSettings {
        .init(slots: dailySlots, claudeModel: claudeModel, codexModel: codexModel, claudeEffort: claudeEffort,
              codexEffort: codexEffort, text: text, autoStart: autoStart,
              claudeStacking: claudeStacking, codexStacking: codexStacking)
    }

    func needsAccountSync(profiles: [MultiAccountProfile], plan: RustPreviewPingScheduler.Plan?) -> Bool {
        guard scheduleOn else { return false }
        let current = profiles.compactMap { profile in
            RustPreviewPingDispatch.scope(for: profile).map {
                RustPreviewPingScheduler.Account(id: profile.id, provider: profile.provider.rawValue, scope: $0)
            }
        }
        let saved = plan?.accounts ?? []
        if current.count != saved.count || current.contains(where: { !saved.contains($0) }) { return true }
        return MultiAccountProvider.allCases.contains { provider in
            stacking(for: provider).enabled &&
                current.filter { $0.provider == provider.rawValue } != saved.filter { $0.provider == provider.rawValue }
        }
    }

    func needsSave(profiles: [MultiAccountProfile], plan: RustPreviewPingScheduler.Plan?) -> Bool {
        hasChanges || accountSyncRequested && needsAccountSync(profiles: profiles, plan: plan)
    }

    var hasChanges: Bool { baseline.map { $0 != snapshot || baselineEnabled != scheduleOn } ?? false }

    func reset() { loaded = false; baseline = nil }

    private static func makeTimes(from slots: [RustPreviewPingScheduler.Slot]) -> [Time] {
        let now = Date()
        let calendar = Calendar.autoupdatingCurrent
        return slots.map {
            .init(date: calendar.date(bySettingHour: $0.hour, minute: $0.minute, second: 0, of: now) ?? now)
        }
    }

    func loadOnce(from plan: RustPreviewPingScheduler.Plan?, defaults: UserDefaults) {
        guard !loaded else { return }
        loaded = true
        defer { baseline = snapshot; baselineEnabled = scheduleOn }
        times = Self.makeTimes(from: [5, 10, 15, 20].map { .init(hour: $0, minute: 0) })
        claudeModel = ""; codexModel = ""; claudeEffort = ""; codexEffort = ""
        text = RustPreviewPingScheduler.defaultMessage
        autoStart = false
        accountSyncRequested = false
        claudeStacking = .init()
        codexStacking = .init()
        guard let plan else {
            scheduleOn = defaults.object(forKey: Self.scheduleEnabledKey) as? Bool ?? (defaults.data(forKey: Self.inactiveKey) == nil)
            if let data = defaults.data(forKey: Self.inactiveKey),
               let saved = try? JSONDecoder().decode(InactiveSettings.self, from: data) {
                if !saved.slots.isEmpty { times = Self.makeTimes(from: saved.slots) }
                claudeModel = saved.claudeModel
                codexModel = saved.codexModel
                claudeEffort = saved.claudeEffort
                codexEffort = saved.codexEffort
                text = saved.text
                autoStart = saved.autoStart
                claudeStacking = saved.claudeStacking.flatMap { $0.valid ? $0 : nil } ?? .init()
                codexStacking = saved.codexStacking.flatMap { $0.valid ? $0 : nil } ?? .init()
            }
            return
        }
        scheduleOn = true
        times = Self.makeTimes(from: plan.slots)
        claudeModel = plan.claudeModel
        codexModel = plan.codexModel
        claudeEffort = plan.claudeEffort ?? ""
        codexEffort = plan.codexEffort ?? ""
        text = plan.pingText ?? RustPreviewPingScheduler.defaultMessage
        autoStart = plan.autoStart ?? false
        claudeStacking = plan.stacking(for: .claude)
        codexStacking = plan.stacking(for: .codex)
    }

    @discardableResult
    func save(to scheduler: RustPreviewPingScheduler, models: [MultiAccountProvider: [RustPreviewPingModel]], defaults: UserDefaults,
              profiles: [MultiAccountProfile]? = nil) -> Bool {
        guard stackingValid else { return false }
        let slots = dailySlots
        func effortToSave(provider: MultiAccountProvider, modelID: String, preferred: String) -> String? {
            guard let entry = models[provider]?.first(where: { $0.id == modelID }) else {
                return preferred.isEmpty ? nil : preferred
            }
            return entry.resolvedEffort(preferred, for: provider)
        }
        let claude = effortToSave(provider: .claude, modelID: claudeModel, preferred: claudeEffort)
        let codex = effortToSave(provider: .codex, modelID: codexModel, preferred: codexEffort)
        if !scheduleOn || !(profiles?.contains { $0.authState == .signedIn } ?? scheduler.hasSignedInAccounts) {
            let snapshot = InactiveSettings(slots: slots, claudeModel: claudeModel, codexModel: codexModel,
                claudeEffort: claude ?? "", codexEffort: codex ?? "", text: text, autoStart: autoStart,
                claudeStacking: claudeStacking, codexStacking: codexStacking)
            guard let data = try? JSONEncoder().encode(snapshot) else { return false }
            defaults.set(data, forKey: Self.inactiveKey)
            defaults.set(scheduleOn, forKey: Self.scheduleEnabledKey)
            if scheduler.plan != nil { scheduler.stop() }
            return true
        }
        guard scheduler.save(slots: slots, claudeModel: claudeModel, codexModel: codexModel,
                             claudeEffort: claude, codexEffort: codex, text: text,
                             autoStart: autoStart, claudeStacking: claudeStacking, codexStacking: codexStacking, consent: true, accountProfiles: profiles) else { return false }
        defaults.removeObject(forKey: Self.inactiveKey)
        defaults.set(true, forKey: Self.scheduleEnabledKey)
        return true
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
    @State private var hoveringStackingHelp = false
    @State private var pinnedStackingHelp = false
    private var profiles: [MultiAccountProfile] { model.multiAccountStore.profiles.filter { $0.authState == .signedIn } }
    private var providerProfiles: [MultiAccountProfile] { profiles.filter { $0.provider == provider } }
    private var stacking: Binding<RustPreviewPingScheduler.Stacking> {
        provider == .claude ? $draft.claudeStacking : $draft.codexStacking
    }
    private var stacksMultipleAccounts: Bool {
        MultiAccountProvider.allCases.contains { candidate in
            draft.stacking(for: candidate).enabled &&
                profiles.filter { $0.provider == candidate && RustPreviewPingDispatch.scope(for: $0) != nil }.count > 1
        }
    }

    private var accent: Color { provider == .claude ? .orange : .mint }
    private var providerIcon: String { provider == .claude ? "sparkle" : "chevron.left.forwardslash.chevron.right" }
    private var missingModel: Bool {
        profiles.contains { $0.provider == .claude && draft.claudeModel.isEmpty } ||
            profiles.contains { $0.provider == .codex && draft.codexModel.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            header

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Ping model").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button(model.modelCatalogLoading ? "Refreshing…" : "Refresh Models") {
                        Task { await model.refreshPingModels(for: provider) }
                    }.trackerGhostButton()
                        .disabled(model.modelCatalogLoading || model.isRefreshingUsage || providerProfiles.isEmpty)
                }
                if providerProfiles.isEmpty {
                    TrackerSettingsCaption("Sign in below to choose a model.")
                } else if provider == .claude {
                    modelFields(selected: $draft.claudeModel, effort: $draft.claudeEffort)
                } else {
                    modelFields(selected: $draft.codexModel, effort: $draft.codexEffort)
                }
                if let note = model.modelCatalogNote, note.hasPrefix(provider.displayName) {
                    TrackerSettingsCaption(note)
                }
            }
            .padding(11)
            .trackerGlassPanel(cornerRadius: 12, tint: accent.opacity(0.08), clearGlass: clearGlass)

            schedulePanel
        }
        .accessibilityIdentifier("rust-preview-shared-ping-settings")
        .onChange(of: providerProfiles.map(\.id)) { _ in attemptedCatalogRefresh = false }
        .task(id: providerProfiles.map(\.id).joined(separator: "|") + ":" + String(model.isRefreshingUsage)) {
            guard !attemptedCatalogRefresh, !model.isRefreshingUsage, !providerProfiles.isEmpty,
                  model.pingModels[provider] == nil else { return }
            attemptedCatalogRefresh = true
            await model.refreshPingModels(for: provider)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: providerIcon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 32, height: 32)
                .trackerGlassPanel(cornerRadius: 9, tint: accent.opacity(0.15), clearGlass: clearGlass)
            VStack(alignment: .leading, spacing: 3) {
                Text("Session Pinger").font(.system(size: 15, weight: .semibold))
                Text(connectionSummary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.isRefreshingUsage ? "Refreshing…" : "Refresh Usage") {
                Task { await model.refreshProfileUsage() }
            }
            .trackerGhostButton()
            .disabled(model.isRefreshingUsage || providerProfiles.isEmpty)
        }
    }

    private var connectionSummary: String {
        let ready = providerProfiles.filter { model.profileUsage[$0.id]?.contains { $0.usedPercent != nil } == true }.count
        let models = model.pingModels[provider]?.count ?? 0
        return "\(provider.displayName) · \(ready)/\(providerProfiles.count) reading usage · \(models) models"
    }

    private var schedulePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Shared schedule", systemImage: "link").font(.subheadline.weight(.semibold))
                Spacer()
                Toggle("Schedule pings", isOn: $draft.scheduleOn).toggleStyle(.switch).controlSize(.small)
            }
            TrackerSettingsCaption("Daily start times are shared across Claude and Codex.")

            VStack(alignment: .leading, spacing: 9) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ping message").font(.caption).foregroundStyle(.secondary)
                    TextField("Ping message", text: $draft.text).labelsHidden()
                }
                HStack {
                    Text("Daily times").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button { addTime() } label: { Label("Add time", systemImage: "plus.circle") }
                        .trackerGhostButton().disabled(draft.times.count >= 8)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
                    ForEach($draft.times) { $slot in
                        HStack(spacing: 7) {
                            DatePicker("Scheduled time", selection: $slot.date, displayedComponents: .hourAndMinute).labelsHidden()
                            Spacer(minLength: 0)
                            Button { draft.times.removeAll { $0.id == slot.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).accessibilityLabel("Remove time").disabled(draft.times.count == 1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .trackerGlassPanel(cornerRadius: 8, clearGlass: clearGlass)
                    }
                }
                Divider()
                stackingControls.zIndex(1)
                Divider()
                Toggle("Start sessions when available", isOn: $draft.autoStart)
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(stacksMultipleAccounts)
                if stacksMultipleAccounts {
                    TrackerSettingsCaption("Auto-start pauses while stacking multiple accounts, so it can’t send them all together.")
                } else if draft.autoStart {
                    TrackerSettingsCaption("Waits until every account has a fresh session and the next scheduled ping is more than five hours away.")
                }
            }
            .disabled(!draft.scheduleOn)
            .opacity(draft.scheduleOn ? 1 : 0.55)

            Divider()
            HStack {
                if let event = scheduler.nextEvent(for: provider) {
                    Label(nextPingDescription(event.date, accounts: event.accounts), systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(draft.scheduleOn ? "Sign in, choose a model, and save to start pings." : "Schedule off")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if draft.needsAccountSync(profiles: profiles, plan: scheduler.plan) && !missingModel {
                Button(draft.accountSyncRequested ? "Undo account update" : "Use current accounts") {
                    draft.accountSyncRequested.toggle()
                }
                .trackerGhostButton()
                .accessibilityIdentifier("tracker-ping-sync-accounts")
                TrackerSettingsCaption(draft.accountSyncRequested
                    ? "Save to update which accounts are scheduled."
                    : "The saved schedule does not match your current accounts or their stacking order.")
            }
            if draft.scheduleOn && missingModel && !profiles.isEmpty {
                TrackerSettingsCaption("Choose a model on each connected provider’s tab before saving.")
            }
            if let status = scheduler.message { TrackerSettingsCaption(status) }
        }
        .padding(11)
        .trackerGlassPanel(cornerRadius: 12, clearGlass: clearGlass)
    }

    private var stackingControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Toggle("Stacked Pings", isOn: stacking.enabled)
                    .toggleStyle(.switch).controlSize(.small)
                    .accessibilityIdentifier("tracker-ping-stacking-\(provider.rawValue)")
                Button {
                    pinnedStackingHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("About Stacked Pings")
                .accessibilityHint(stackingHelp)
                .accessibilityIdentifier("tracker-ping-stacking-help-\(provider.rawValue)")
                .onHover { hoveringStackingHelp = $0 }
                .onExitCommand { pinnedStackingHelp = false; hoveringStackingHelp = false }
                .overlay(alignment: .bottomLeading) {
                    if hoveringStackingHelp || pinnedStackingHelp {
                        Text(stackingHelp)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .padding(10)
                            .frame(width: 220, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.secondary.opacity(0.4), lineWidth: 1) }
                            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                            .offset(y: -26)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            TrackerSettingsCaption(stacking.wrappedValue.enabled
                ? "Stagger signed-in \(provider.displayName) accounts in the order shown below."
                : "\(provider.displayName) accounts ping together at each daily start time.")
            if stacking.wrappedValue.enabled {
                HStack {
                    Text("Minutes between accounts").font(.caption)
                    Spacer()
                    TextField("Minutes between accounts", value: stacking.spacingMinutes, format: .number)
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 62)
                        .accessibilityIdentifier("tracker-ping-stacking-minutes-\(provider.rawValue)")
                }
                if !stacking.wrappedValue.valid {
                    TrackerSettingsCaption("Enter a whole number from 1 to 1,439.")
                } else if let example = stackingExample {
                    TrackerSettingsCaption("First start: \(example)")
                }
            }
        }
    }

    private var stackingHelp: String {
        "Stagger each signed-in \(provider.displayName) account’s scheduled ping by the selected interval, in account order. With a two-hour interval, a 5 AM start becomes 5, 7, 9 and 11 AM for four accounts."
    }

    private var stackingExample: String? {
        let eligibleCount = providerProfiles.filter { RustPreviewPingDispatch.scope(for: $0) != nil }.count
        guard eligibleCount >= 2,
              let first = draft.dailySlots.filter(\.valid).min(by: { $0.minutesSinceMidnight < $1.minutesSinceMidnight })
        else { return nil }
        // A fixed reference avoids a preview jumping on a daylight-saving day.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let format = DateFormatter()
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.timeStyle = .short
        let shown = (0..<min(eligibleCount, 4)).map { index -> String in
            let absolute = first.minutesSinceMidnight + stacking.wrappedValue.offset(for: index)
            let day = absolute / 1440
            let time = format.string(from: Date(timeIntervalSince1970: TimeInterval(absolute * 60)))
            return day == 0 ? time : "\(time) (+\(day)d)"
        }.joined(separator: " → ")
        return shown + (eligibleCount > 4 ? " …" : "")
    }

    private func nextPingDescription(_ date: Date, accounts: [RustPreviewPingScheduler.Account]) -> String {
        let today = Calendar.autoupdatingCurrent.isDateInToday(date)
        let time = date.formatted(date: today ? .omitted : .abbreviated, time: .shortened)
        if accounts.count == 1, let account = accounts.first,
           let current = providerProfiles.first(where: {
               $0.id == account.id && RustPreviewPingDispatch.scope(for: $0) == account.scope
           }) {
            return "Next ping: \(time) · \(current.label)"
        }
        return "Next ping: \(time)"
    }

    private func modelFields(selected: Binding<String>, effort: Binding<String>) -> some View {
        let choices = model.pingModels[provider] ?? []
        let recommended = RustPreviewPingModel.recommendedModel(in: choices, for: provider)
        let current = choices.first(where: { $0.id == selected.wrappedValue })
        let available = current?.availableEfforts(for: provider) ?? []
        let effectiveEffort = Binding(
            get: { current?.resolvedEffort(effort.wrappedValue, for: provider) ?? "" },
            set: { effort.wrappedValue = $0 }
        )
        // Reset effort only when the user selects another model; loading a
        // saved draft must not turn a clean Settings open into an edit.
        let modelChoice = Binding(
            get: { selected.wrappedValue },
            set: { newValue in
                guard newValue != selected.wrappedValue else { return }
                selected.wrappedValue = newValue
                effort.wrappedValue = ""
            }
        )
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Model").font(.caption).foregroundStyle(.secondary)
                if choices.isEmpty {
                    TextField("\(provider.displayName) model ID", text: modelChoice, prompt: Text("Full model ID"))
                } else {
                    Picker("\(provider.displayName) model", selection: modelChoice) {
                        Text("Choose a model").tag("")
                        ForEach(choices) { choice in
                            let name = provider == .claude ? choice.claudePickerName : choice.name
                            Text(choice.id == recommended ? "\(name) (recommended)" : name).tag(choice.id)
                        }
                        if !selected.wrappedValue.isEmpty && current == nil { Text(selected.wrappedValue).tag(selected.wrappedValue) }
                    }.labelsHidden()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text("Effort").font(.caption).foregroundStyle(.secondary)
                Picker("\(provider.displayName) effort", selection: effectiveEffort) {
                    if available.isEmpty { Text("Unavailable").tag("") }
                    ForEach(available, id: \.self) { level in
                        Text(level == available.first ? "\(level.capitalized) (recommended)" : level.capitalized).tag(level)
                    }
                }.labelsHidden().disabled(available.isEmpty)
            }
            .frame(width: 182, alignment: .leading)
        }
    }

    private func addTime() {
        let calendar = Calendar.autoupdatingCurrent
        let existing = Set(draft.times.map { calendar.component(.hour, from: $0.date) * 60 + calendar.component(.minute, from: $0.date) })
        let start = draft.times.last.map { calendar.component(.hour, from: $0.date) * 60 + calendar.component(.minute, from: $0.date) } ?? 0
        guard let point = (1...24).map({ (start + $0 * 60) % 1440 }).first(where: { !existing.contains($0) }),
              let value = calendar.date(bySettingHour: point / 60, minute: point % 60, second: 0, of: Date()) else { return }
        draft.times.append(.init(date: value))
    }

}
