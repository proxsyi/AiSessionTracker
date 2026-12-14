import Foundation
import Combine
import GPTTrackerFeature
import TrackerDesignSystem

@MainActor
final class CombinedTerminalPingController: ObservableObject {
    nonisolated static let defaultPingMessage = #"Reply only "OK""#

    enum Provider: String, CaseIterable {
        case claude, codex
        var label: String { self == .claude ? "Claude" : "Codex" }
    }

    struct DailySlot: Codable, Hashable {
        let hour: Int
        let minute: Int
        var valid: Bool { (0...23).contains(hour) && (0...59).contains(minute) }
        var label: String { String(format: "%02d:%02d", hour, minute) }
        var trackerTime: TrackerScheduleTime { .init(hour: hour, minute: minute) }
    }

    struct Saved: Codable, Equatable {
        let account: UUID
        let model: String
        let slots: [DailySlot]
        let message: String?
        var effort: String? = nil

        var valid: Bool {
            (message == nil || CombinedTerminalPingController.normalizedMessage(message) == message) &&
                CombinedTerminalPingController.validEffort(effort) && !model.isEmpty && (1...8).contains(slots.count) &&
                Set(slots).count == slots.count && slots.allSatisfy { $0.valid }
        }

        var timerConfiguration: TrackerTerminalPingSchedule.Configuration {
            .init(slots: slots.map { $0.trackerTime }, expectedAccount: account,
                  confirmedUseOfIncludedAllowance: true)
        }
    }

    struct Space {
        let work: URL
        let ledger: URL
    }

    let available: Bool
    var onPingResult: ((Provider, TrackerTerminalPingSchedule.Result, Bool) -> Void)?
    private let defaults: UserDefaults
    private let directory: (Provider) -> Space?
    private let readAccount: (Provider, Space) async -> UUID?
    private let send: (Provider, Space, Saved, Date) async -> TrackerTerminalPingSchedule.Result
    private var autoStartTask: Task<Void, Never>?
    private var inFlight: Set<Provider> = []
    @Published private(set) var autoStartEnabled: Set<Provider> = []
    private var timers: [Provider: TrackerTerminalPingSchedule] = [:]
    private var generations: [Provider: Int] = [:]
    @Published private(set) var wakeEnabled = false
    @Published private(set) var wakeHelperInstalled = false
    @Published private(set) var wakeStatus: String?
    private var wakeWasManaged = false
    private static let wakeKey = "terminal-wake-enabled-v1"

    @Published private(set) var saved: [Provider: Saved] = [:]
    /// A preference for the editor, not an armed schedule. Only explicit
    /// Save plus a verified account creates a dispatchable Saved value.
    @Published private(set) var scheduleDraftOff: Set<Provider> = []
    @Published private(set) var checking: Set<Provider> = []
    @Published private(set) var sendingNow: Set<Provider> = []
    @Published private(set) var notice: [Provider: String] = [:]

    convenience init(available: Bool) {
        self.init(available: available, defaults: .standard, directory: Self.makeSpace,
                  readAccount: { provider, space in
            switch provider {
            case .claude:
                return (try? await ClaudeTerminalMetadataSource.pingReadiness())?.accountScope
            case .codex:
                return await CodexTerminalScheduleEdge.account(workspace: space.work, ledger: space.ledger)
            }
        }, send: { provider, space, saved, slot in
            switch provider {
            case .claude:
                guard let edge = ClaudeTerminalPingTransport.candidate(workspace: space.work, ledger: space.ledger)
                else { return .blocked }
                return await edge.send(.init(model: saved.model, effort: saved.effort, account: saved.account,
                    attestedAccount: saved.account, slot: slot, consent: true, message: saved.message))
            case .codex:
                return await CodexTerminalScheduleEdge.send(workspace: space.work, ledger: space.ledger,
                    model: saved.model, account: saved.account, slot: slot, consent: true, message: saved.message, effort: saved.effort)
            }
        })
    }

    init(available: Bool, defaults: UserDefaults, directory: @escaping (Provider) -> Space?,
         readAccount: @escaping (Provider, Space) async -> UUID?,
         send: @escaping (Provider, Space, Saved, Date) async -> TrackerTerminalPingSchedule.Result) {
        self.available = available
        self.defaults = defaults
        self.directory = directory
        self.readAccount = readAccount
        self.send = send
        guard available else { return }
        refreshTerminalWakeStatus()
        wakeWasManaged = wakeEnabled
        for provider in Provider.allCases {
            if defaults.bool(forKey: key(provider) + "-editor-off") {
                scheduleDraftOff.insert(provider)
            }
            timers[provider] = TrackerTerminalPingSchedule { [weak self] configuration, slot in
                await self?.fire(provider, account: configuration.expectedAccount, slot: slot) ?? .blocked
            }
            timers[provider]?.onResult = { [weak self] result in
                guard let self else { return }
                switch result {
                case .sent: self.notice[provider] = "Last ping sent."
                case .quietSkip: break
                case .blocked: self.notice[provider] = "The ping was blocked by a safety check."
                case .deliveryUnknown: self.notice[provider] = "Delivery couldn’t be verified. It won’t be retried."
                }
            }
            timers[provider]?.onNextFireDateChange = { [weak self] _ in
                self?.synchronizeWake(provider)
            }
            if let payload = defaults.data(forKey: key(provider)), payload.count <= 2048,
               let choice = try? JSONDecoder().decode(Saved.self, from: payload), choice.valid {
                saved[provider] = choice
                if defaults.string(forKey: autoKey(provider)) == choice.account.uuidString {
                    autoStartEnabled.insert(provider)
                }
                timers[provider]?.apply(choice.timerConfiguration)
            } else {
                synchronizeWake(provider)
            }
        }
    }

    func refreshTerminalWakeStatus() {
        guard available else { return }
        wakeHelperInstalled = TerminalWakeSupport.isInstalled
        wakeEnabled = defaults.bool(forKey: Self.wakeKey) && wakeHelperInstalled
    }

    func installTerminalWakeHelper() async {
        guard available else { return }
        do {
            try await Task.detached(priority: .userInitiated) { try TerminalWakeSupport.install() }.value
            refreshTerminalWakeStatus()
            wakeStatus = "CLI wake helper installed. Turn on wake support to use it."
        } catch {
            wakeStatus = error.localizedDescription
        }
    }

    func setTerminalWakeEnabled(_ enabled: Bool) {
        guard available, !enabled || TerminalWakeSupport.isInstalled else { return }
        defaults.set(enabled, forKey: Self.wakeKey)
        refreshTerminalWakeStatus()
        for provider in Provider.allCases { synchronizeWake(provider, force: true) }
    }

    private func synchronizeWake(_ provider: Provider, force: Bool = false) {
        guard wakeHelperInstalled, force || wakeEnabled || wakeWasManaged else { return }
        do {
            try TerminalWakeSupport.sync(provider: provider.rawValue,
                nextPing: wakeEnabled ? timers[provider]?.nextFireDate : nil)
            if wakeEnabled { wakeWasManaged = true }
        } catch {
            wakeStatus = "Could not update \(provider.label) wake alarm: \(error.localizedDescription)"
        }
    }

    nonisolated static func normalizedMessage(_ text: String?) -> String? {
        let trimmed = (text ?? Self.defaultPingMessage).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !trimmed.hasPrefix("/") else { return nil }
        return trimmed
    }

    nonisolated static func validEffort(_ effort: String?) -> Bool {
        effort.map { ["minimal", "low", "medium", "high", "xhigh", "max"].contains($0) } ?? true
    }

    func enable(_ provider: Provider, model: String, slots: [DailySlot], attestsCreditsOff: Bool,
                message: String? = nil, effort: String? = nil) async {
        guard let normalized = Self.normalizedMessage(message), Self.validEffort(effort) else { return }
        guard available, attestsCreditsOff, !checking.contains(provider),
              !model.isEmpty, (1...8).contains(slots.count), Set(slots).count == slots.count,
              slots.allSatisfy({ $0.valid }), let space = directory(provider) else { return }
        let generation = generations[provider, default: 0]
        checking.insert(provider)
        defer { checking.remove(provider) }
        guard let account = await readAccount(provider, space) else {
            if generations[provider, default: 0] == generation {
                notice[provider] = "Couldn’t verify the dedicated CLI account."
            }
            return
        }
        guard generations[provider, default: 0] == generation else { return }
        let sorted = slots.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        let choice = Saved(account: account, model: model, slots: sorted, message: normalized, effort: effort)
        guard let data = try? JSONEncoder().encode(choice) else { return }
        defaults.set(data, forKey: key(provider))
        setAutoStart(provider, enabled: false)
        saved[provider] = choice
        setScheduleRequested(provider, true)
        notice[provider] = nil
        timers[provider]?.apply(choice.timerConfiguration)
    }

    /// Change only the wall-clock slots of the exact still-active schedule.
    /// Its previously verified account, model, message and opt-ins remain unchanged.
    @discardableResult
    func updateTimes(_ provider: Provider, slots: [DailySlot], expected: Saved) -> Bool {
        updateConfiguration(provider, model: expected.model, slots: slots,
                            message: expected.message, effort: expected.effort, expected: expected)
    }

    @discardableResult
    func updateConfiguration(_ provider: Provider, model: String, slots: [DailySlot],
                             message: String?, effort: String?, expected: Saved) -> Bool {
        guard available, !checking.contains(provider), saved[provider] == expected,
              message == nil || Self.normalizedMessage(message) == message else { return false }
        let sorted = slots.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        let revised = Saved(account: expected.account, model: model, slots: sorted, message: message, effort: effort)
        guard revised.valid, revised != expected,
              let data = try? JSONEncoder().encode(revised) else { return false }
        defaults.set(data, forKey: key(provider))
        saved[provider] = revised
        timers[provider]?.apply(revised.timerConfiguration)
        notice[provider] = "Daily ping settings updated."
        return true
    }

    /// Only an explicit Ping now action calls this. A one-off ping never arms
    /// a repeating timer or changes the active schedule or its opt-ins.
    @discardableResult
    func pingNow(_ provider: Provider, model: String, message: String, effort: String?,
                 confirmsIncludedOnly: Bool, expectedAccount: UUID? = nil) async -> TrackerTerminalPingSchedule.Result {
        guard available, confirmsIncludedOnly, !model.isEmpty, Self.validEffort(effort),
              let text = Self.normalizedMessage(message), !checking.contains(provider),
              let space = directory(provider), inFlight.insert(provider).inserted else { return .blocked }
        let generation = generations[provider, default: 0]
        sendingNow.insert(provider)
        defer { inFlight.remove(provider); sendingNow.remove(provider) }
        let expected = expectedAccount ?? saved[provider]?.account
        guard let account = await readAccount(provider, space),
              generations[provider, default: 0] == generation,
              expected == nil || expected == account else {
            notice[provider] = "Ping not sent. Verify the dedicated account first."
            return .blocked
        }
        let now = Date()
        let choice = Saved(account: account, model: model, slots: [], message: text, effort: effort)
        defaults.set(now, forKey: attemptKey(provider, choice: choice))
        let result = await send(provider, space, choice, now)
        switch result {
        case .sent: notice[provider] = "Ping sent using " + model + "."
        case .quietSkip: notice[provider] = "Ping skipped. The included allowance is unavailable or this attempt was already recorded."
        case .blocked: notice[provider] = "Ping not sent. A CLI or account safety check blocked it."
        case .deliveryUnknown: notice[provider] = "Ping delivery couldn’t be verified. It will not be retried."
        }
        return result
    }

    func scheduleRequested(_ provider: Provider) -> Bool {
        available && !scheduleDraftOff.contains(provider)
    }

    func setScheduleRequested(_ provider: Provider, _ enabled: Bool) {
        guard available else { return }
        if enabled {
            scheduleDraftOff.remove(provider)
            defaults.removeObject(forKey: key(provider) + "-editor-off")
        } else {
            scheduleDraftOff.insert(provider)
            defaults.set(true, forKey: key(provider) + "-editor-off")
            disable(provider)
        }
    }

    func nextFireDate(for provider: Provider) -> Date? { timers[provider]?.nextFireDate }

    typealias UsageSample = (observedAt: Date?, fiveHourPercent: Int?, weeklyPercent: Int?)

    func setAutoStart(_ provider: Provider, enabled: Bool) {
        if enabled {
            guard available, let choice = saved[provider] else { return }
            defaults.set(choice.account.uuidString, forKey: autoKey(provider))
            autoStartEnabled.insert(provider)
        } else {
            defaults.removeObject(forKey: autoKey(provider))
            autoStartEnabled.remove(provider)
        }
    }

    func observeAutoStart(usage: @escaping @MainActor (Provider) -> UsageSample) {
        guard available, autoStartTask == nil else { return }
        autoStartTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { break }
                for provider in Provider.allCases {
                    guard let self else { return }
                    guard self.autoStartEnabled.contains(provider) else { continue }
                    await self.attemptAutoStart(provider, usage: usage(provider))
                }
            }
        }
    }

    func stopObservingAutoStart() {
        autoStartTask?.cancel()
        autoStartTask = nil
    }

    func attemptAutoStart(_ provider: Provider, usage: UsageSample, now: Date = Date()) async {
        guard available, autoStartEnabled.contains(provider), let choice = saved[provider],
              defaults.string(forKey: autoKey(provider)) == choice.account.uuidString,
              TerminalAutoStartPolicy.mayAttempt(now: now, observedAt: usage.observedAt,
                fiveHourPercent: usage.fiveHourPercent, weeklyPercent: usage.weeklyPercent,
                nextScheduled: nextFireDate(for: provider), lastAttempt: lastAttempt(provider, choice: choice)),
              let space = directory(provider), inFlight.insert(provider).inserted else { return }
        defer { inFlight.remove(provider) }
        // Persist conservative reservations even if a provider skips or delivery is unknown.
        defaults.set(now, forKey: attemptKey(provider, choice: choice))
        defaults.set(now, forKey: attemptKey(provider, choice: choice) + "-auto")
        let result = await send(provider, space, choice, now)
        guard saved[provider] == choice, autoStartEnabled.contains(provider) else { return }
        onPingResult?(provider, result, true)
        switch result {
        case .sent: notice[provider] = "Auto-start ping sent."
        case .quietSkip: break
        case .blocked: notice[provider] = "Auto-start was blocked by a safety check."
        case .deliveryUnknown: notice[provider] = "Auto-start delivery couldn’t be verified. It won’t be retried."
        }
    }

    private func autoKey(_ provider: Provider) -> String { key(provider) + "-auto-consent" }

    private func attemptKey(_ provider: Provider, choice: Saved) -> String {
        key(provider) + "-last-attempt-" + choice.account.uuidString
    }

    private func lastAttempt(_ provider: Provider, choice: Saved) -> Date? {
        defaults.object(forKey: attemptKey(provider, choice: choice)) as? Date
    }

    func disable(_ provider: Provider) {
        generations[provider, default: 0] += 1
        setAutoStart(provider, enabled: false)
        defaults.removeObject(forKey: key(provider))
        saved.removeValue(forKey: provider)
        notice[provider] = nil
        timers[provider]?.apply(nil)
    }

    @discardableResult
    func fire(_ provider: Provider, account: UUID, slot: Date) async -> TrackerTerminalPingSchedule.Result {
        guard available, let choice = saved[provider], choice.account == account,
              let space = directory(provider) else { return .blocked }
        if let lastAuto = defaults.object(forKey: attemptKey(provider, choice: choice) + "-auto") as? Date,
           slot.timeIntervalSince(lastAuto) < TerminalAutoStartPolicy.protectionWindow { return .quietSkip }
        guard inFlight.insert(provider).inserted else { return .quietSkip }
        defer { inFlight.remove(provider) }
        defaults.set(Date(), forKey: attemptKey(provider, choice: choice))
        let result = await send(provider, space, choice, slot)
        if saved[provider] == choice { onPingResult?(provider, result, false) }
        return result
    }

    private func key(_ provider: Provider) -> String { "terminal-schedule-v2-" + provider.rawValue }

    private static func makeSpace(_ provider: Provider) -> Space? {
        guard let base = CombinedAppRuntime.selectedHistoryURL(named: "terminal-schedule",
            bundleIdentifier: Bundle.main.bundleIdentifier)?.deletingLastPathComponent() else { return nil }
        let resolvedBase = base.resolvingSymlinksInPath()
        let work = resolvedBase.appendingPathComponent(provider.rawValue + "-ping-work", isDirectory: true)
        let ledger = resolvedBase.appendingPathComponent(provider.rawValue + "-ping-ledger", isDirectory: true)
        let fm = FileManager.default
        for folder in [work, ledger] {
            if !fm.fileExists(atPath: folder.path) {
                try? fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            }
            guard folder.resolvingSymlinksInPath().path == folder.path,
                  let a = try? fm.attributesOfItem(atPath: folder.path),
                  a[.type] as? FileAttributeType == .typeDirectory,
                  a[.posixPermissions] as? Int == 0o700 else { return nil }
        }
        return Space(work: work, ledger: ledger)
    }
}
