import Combine
import Foundation
import TrackerDesignSystem

@MainActor
final class RustPreviewPingScheduler: ObservableObject {
    struct Account: Codable, Equatable {
        let id: String
        let provider: String
        let scope: UUID
    }

    struct Slot: Codable, Equatable, Hashable {
        let hour: Int
        let minute: Int
        var valid: Bool { (0...23).contains(hour) && (0...59).contains(minute) }
        var minutesSinceMidnight: Int { hour * 60 + minute }
        var scheduleTime: TrackerScheduleTime { .init(hour: hour, minute: minute) }

        func shifted(by minutes: Int) -> Self {
            let shifted = (minutesSinceMidnight + minutes) % (24 * 60)
            return .init(hour: shifted / 60, minute: shifted % 60)
        }
    }

    struct Stacking: Codable, Equatable {
        static let validMinutes = 1...1439
        var enabled = false
        var spacingMinutes = 120
        var valid: Bool { Self.validMinutes.contains(spacingMinutes) }

        func offset(for index: Int) -> Int {
            enabled && valid ? index * spacingMinutes : 0
        }
    }

    struct PingOptions: Sendable {
        let model: String
        let effort: String?
        let text: String
    }

    nonisolated static let defaultMessage = #"Reply only "OK""#

    struct Plan: Codable, Equatable {
        let hour: Int
        let minute: Int
        let accounts: [Account]
        let claudeModel: String
        let codexModel: String
        let consent: Bool
        var additionalSlots: [Slot]? = nil
        var claudeEffort: String? = nil
        var codexEffort: String? = nil
        var pingText: String? = nil
        var autoStart: Bool? = nil
        var claudeStacking: Stacking? = nil
        var codexStacking: Stacking? = nil

        var slots: [Slot] { [Slot(hour: hour, minute: minute)] + (additionalSlots ?? []) }
        func stacking(for provider: MultiAccountProvider) -> Stacking {
            (provider == .claude ? claudeStacking : codexStacking) ?? .init()
        }

        var hasStackedAccounts: Bool {
            MultiAccountProvider.allCases.contains { provider in
                stacking(for: provider).enabled &&
                    accounts.filter { $0.provider == provider.rawValue }.count > 1
            }
        }

        // Up to 8 daily starts × 16 verified accounts. A clock-time collision
        // shares a timer slot; the same account can only occur there once.
        var timeline: [Slot: [Account]] {
            var timeline: [Slot: [Account]] = [:]
            var order: [MultiAccountProvider: Int] = [:]
            for account in accounts {
                guard let provider = MultiAccountProvider(rawValue: account.provider) else { continue }
                let index = order[provider, default: 0]
                order[provider] = index + 1
                let offset = stacking(for: provider).offset(for: index)
                for start in slots {
                    let due = start.shifted(by: offset)
                    if !timeline[due, default: []].contains(where: {
                        $0.provider == account.provider && $0.scope == account.scope
                    }) {
                        timeline[due, default: []].append(account)
                    }
                }
            }
            return timeline
        }

        func options(for provider: MultiAccountProvider) -> PingOptions {
            let isClaude = provider == .claude
            return PingOptions(model: isClaude ? claudeModel : codexModel, effort: isClaude ? claudeEffort : codexEffort,
                               text: pingText ?? RustPreviewPingScheduler.defaultMessage)
        }

        var valid: Bool {
            let text = pingText ?? RustPreviewPingScheduler.defaultMessage
            return consent && (1...8).contains(slots.count) && Set(slots).count == slots.count && slots.allSatisfy(\.valid) &&
                !text.isEmpty && text.utf8.count <= 512 && !text.hasPrefix("/") &&
                !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
                (claudeEffort.map { ["low", "medium", "high", "xhigh", "max"].contains($0) } ?? true) &&
                (codexEffort.map { ["minimal", "low", "medium", "high", "xhigh"].contains($0) } ?? true) &&
                (claudeStacking?.valid ?? true) && (codexStacking?.valid ?? true) &&
                !accounts.isEmpty &&
                accounts.count <= 16 && Set(accounts.map(\.id)).count == accounts.count &&
                accounts.allSatisfy { account in
                    guard !account.id.isEmpty, let provider = MultiAccountProvider(rawValue: account.provider)
                    else { return false }
                    let model = provider == .claude ? claudeModel : codexModel
                    return Self.validModel(model, for: provider)
                }
        }

        private static func validModel(_ model: String, for provider: MultiAccountProvider) -> Bool {
            let characters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-._")
            return (1...99).contains(model.utf8.count) && model.unicodeScalars.allSatisfy(characters.contains) &&
                (provider == .codex || ["claude-haiku-", "claude-sonnet-", "claude-opus-", "claude-fable-"].contains(where: model.hasPrefix))
        }
    }

    @Published private(set) var plan: Plan?
    @Published private(set) var next: Date?
    @Published private(set) var message: String?
    private let defaults: UserDefaults
    private let key = "preview-shared-ping-plan-v1"
    private let groupID = UUID()
    private let lastAttemptKey = "preview-shared-ping-last-attempt-v1"
    private let protectionWindow: TimeInterval = 5 * 3600
    private var dispatching = false
    private let clock: () -> Date
    private let calendar: Calendar
    private var profiles: () -> [MultiAccountProfile] = { [] }
    private var send: @MainActor @Sendable (MultiAccountProfile, UUID, PingOptions, Date) async -> TrackerTerminalPingSchedule.Result = { _, _, _, _ in .blocked }
    var onAccountResult: ((MultiAccountProfile, Date, TrackerTerminalPingSchedule.Result, Bool) -> Void)?
    var onNextFireDateChange: ((Date?) -> Void)?
    private var started = false

    private lazy var timer: TrackerTerminalPingSchedule = {
        let timer = TrackerTerminalPingSchedule(clock: clock, calendar: calendar, matchingPolicy: .strict) { [weak self] _, due in
            await self?.dispatch(due: due) ?? .blocked
        }
        timer.onNextFireDateChange = { [weak self] point in
            self?.next = point
            self?.onNextFireDateChange?(point)
        }
        return timer
    }()

    init(defaults: UserDefaults, clock: @escaping () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent) {
        self.defaults = defaults
        self.clock = clock
        self.calendar = calendar
    }

    func nextEvent(for provider: MultiAccountProvider) -> (date: Date, accounts: [Account])? {
        guard let plan else { return nil }
        let timeline = plan.timeline
        let times = timeline.filter { $0.value.contains { $0.provider == provider.rawValue } }
        guard let date = TrackerSessionTiming.nextScheduledDate(after: clock(),
            slots: times.keys.map(\.scheduleTime), calendar: calendar, matchingPolicy: .strict) else { return nil }
        let accounts = (timeline[slot(at: date)] ?? []).filter { $0.provider == provider.rawValue }
        return accounts.isEmpty ? nil : (date, accounts)
    }

    enum AccountNextSession: Equatable {
        case scheduled(Date)
        case available(Date)
        case unavailable
    }

    func nextPossibleSession(for profile: MultiAccountProfile,
                             readings: [String: [MultiAccountReading]]) -> Date? {
        guard RustPreviewPingDispatch.scope(for: profile) != nil else { return nil }
        return Self.availability(for: profile.id, readings: readings, now: clock())
    }

    func nextScheduledSession(for profile: MultiAccountProfile) -> Date? {
        guard let plan, let scope = RustPreviewPingDispatch.scope(for: profile),
              let account = plan.accounts.first(where: {
                  $0.id == profile.id && $0.provider == profile.provider.rawValue && $0.scope == scope
              }) else { return nil }
        let slots = plan.timeline.filter { $0.value.contains(account) }.keys.map(\.scheduleTime)
        return TrackerSessionTiming.nextScheduledDate(after: clock(), slots: slots, calendar: calendar, matchingPolicy: .strict)
    }

    func nextSession(for profile: MultiAccountProfile, readings: [String: [MultiAccountReading]]) -> AccountNextSession {
        let now = clock()
        guard let scope = RustPreviewPingDispatch.scope(for: profile) else { return .unavailable }
        let available = Self.availability(for: profile.id, readings: readings, now: now)
        guard let plan,
              let account = plan.accounts.first(where: {
                  $0.id == profile.id && $0.provider == profile.provider.rawValue && $0.scope == scope
              })
        else { return available.map(AccountNextSession.available) ?? .unavailable }

        let timeline = plan.timeline
        let slots = timeline.filter { $0.value.contains(account) }.keys.map(\.scheduleTime)
        guard let scheduled = TrackerSessionTiming.nextScheduledDate(after: now, slots: slots,
                                                                      calendar: calendar, matchingPolicy: .strict)
        else { return available.map(AccountNextSession.available) ?? .unavailable }
        guard plan.autoStart == true, !plan.hasStackedAccounts, !dispatching,
              let next = TrackerSessionTiming.nextScheduledDate(after: now, slots: timeline.keys.map(\.scheduleTime),
                                                               calendar: calendar, matchingPolicy: .strict)
        else { return .scheduled(scheduled) }

        // Auto-start still operates on the whole saved, verified group. This
        // is an eligibility estimate, never a promise to send before a fresh read.
        let current = profiles()
        var earliest = max(now, (defaults.object(forKey: lastAttemptKey) as? Date)?
            .addingTimeInterval(protectionWindow) ?? now)
        for member in plan.accounts {
            guard current.contains(where: {
                $0.id == member.id && $0.provider.rawValue == member.provider &&
                RustPreviewPingDispatch.scope(for: $0) == member.scope
            }), let date = Self.availability(for: member.id, readings: readings, now: now, needsWeekly: true)
            else { return .scheduled(scheduled) }
            earliest = max(earliest, date)
        }
        return next.timeIntervalSince(earliest) > protectionWindow ? .available(earliest) : .scheduled(scheduled)
    }

    private static func availability(for id: String, readings: [String: [MultiAccountReading]], now: Date,
                                     needsWeekly: Bool = false) -> Date? {
        let fresh = readings[id, default: []].filter { $0.accountId == id && $0.freshness == .fresh && !$0.refreshFailed }
        func nextOpening(_ window: MultiAccountWindow, at limit: Double) -> Date? {
            let rows = fresh.filter { $0.window == window }
            guard rows.count == 1, let row = rows.first, let used = row.usedPercent,
                  used.isFinite, (0...100).contains(used) else { return nil }
            if used < limit || (window == .fiveHour && used == 0) { return now }
            guard let reset = row.resetsAtUnix, reset > 0 else { return nil }
            return max(now, Date(timeIntervalSince1970: TimeInterval(reset)))
        }
        guard let session = nextOpening(.fiveHour, at: 0) else { return nil }
        if let weekly = nextOpening(.weekly, at: 100) { return max(session, weekly) }
        // If we know a quota is exhausted but lack its reset, don't claim
        // availability. Auto-start additionally requires fresh weekly evidence.
        let weeklyBlocked = fresh.contains { $0.window == .weekly && ($0.usedPercent ?? 0) >= 100 }
        return needsWeekly || weeklyBlocked ? nil : session
    }

    private func slot(at date: Date) -> Slot {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return .init(hour: parts.hour ?? -1, minute: parts.minute ?? -1)
    }

    func start(profiles: @escaping () -> [MultiAccountProfile],
               send: @escaping @MainActor @Sendable (MultiAccountProfile, UUID, PingOptions, Date) async -> TrackerTerminalPingSchedule.Result) {
        guard !started else { return }
        started = true
        self.profiles = profiles
        self.send = send
        if let value = defaults.data(forKey: key), value.count <= 16_384,
           let stored = try? JSONDecoder().decode(Plan.self, from: value), stored.valid {
            apply(stored)
        }
    }

    var hasSignedInAccounts: Bool { profiles().contains { $0.authState == .signedIn } }

    @discardableResult
    func save(hour: Int, minute: Int, claudeModel: String, codexModel: String, consent: Bool) -> Bool {
        save(slots: [.init(hour: hour, minute: minute)], claudeModel: claudeModel, codexModel: codexModel, consent: consent)
    }

    @discardableResult
    func save(slots: [Slot], claudeModel: String, codexModel: String, claudeEffort: String? = nil,
              codexEffort: String? = nil, text: String = defaultMessage, autoStart: Bool = false,
              claudeStacking: Stacking? = nil, codexStacking: Stacking? = nil, consent: Bool, accountProfiles: [MultiAccountProfile]? = nil) -> Bool {
        let sorted = slots.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        guard started, let first = sorted.first else { return false }
        let signedIn = (accountProfiles ?? profiles()).filter { $0.authState == .signedIn }
        let accounts: [Account] = signedIn.compactMap { profile in
            RustPreviewPingDispatch.scope(for: profile).map {
                Account(id: profile.id, provider: profile.provider.rawValue, scope: $0)
            }
        }
        guard accounts.count == signedIn.count else {
            message = "Sign in again to verify every profile before scheduling."
            return false
        }
        let choice = Plan(hour: first.hour, minute: first.minute, accounts: accounts,
                          claudeModel: claudeModel.trimmingCharacters(in: .whitespacesAndNewlines),
                          codexModel: codexModel.trimmingCharacters(in: .whitespacesAndNewlines), consent: consent,
                          additionalSlots: Array(sorted.dropFirst()), claudeEffort: claudeEffort, codexEffort: codexEffort,
                          pingText: text.trimmingCharacters(in: .whitespacesAndNewlines), autoStart: autoStart,
                          claudeStacking: claudeStacking, codexStacking: codexStacking)
        guard choice.valid, let data = try? JSONEncoder().encode(choice) else {
            message = "Choose valid models, a short message, and one to eight distinct times."
            return false
        }
        defaults.set(data, forKey: key)
        apply(choice)
        message = nil
        return true
    }

    func stop() {
        defaults.removeObject(forKey: key)
        apply(nil)
        message = "Schedule off."
    }

    private func apply(_ nextPlan: Plan?) {
        plan = nextPlan
        timer.apply(nextPlan.map { choice in
            .init(slots: choice.timeline.keys.sorted { $0.minutesSinceMidnight < $1.minutesSinceMidnight }.map(\.scheduleTime), expectedAccount: groupID,
                  confirmedUseOfIncludedAllowance: choice.consent)
        })
    }

    @discardableResult
    func fire(due: Date) async -> TrackerTerminalPingSchedule.Result {
        await timer.fire(due: due)
    }

    var mayRefreshForAutoStart: Bool {
        let now = clock()
        guard let plan, plan.autoStart == true, !plan.hasStackedAccounts, !dispatching,
              let next, next.timeIntervalSince(now) > protectionWindow else { return false }
        return (defaults.object(forKey: lastAttemptKey) as? Date)
            .map { now.timeIntervalSince($0) >= protectionWindow } ?? true
    }

    @discardableResult
    func attemptAutoStart(readings: [String: [MultiAccountReading]], observedAt: Date) async -> TrackerTerminalPingSchedule.Result {
        let now = clock()
        guard mayRefreshForAutoStart, let plan,
              (0...120).contains(now.timeIntervalSince(observedAt)) else { return .quietSkip }
        let current = profiles()
        for account in plan.accounts {
            guard let profile = current.first(where: { $0.id == account.id && $0.provider.rawValue == account.provider }),
                  RustPreviewPingDispatch.scope(for: profile) == account.scope
            else { return .quietSkip }
            let fresh = readings[profile.id, default: []].filter {
                $0.accountId == profile.id && $0.freshness == .fresh && !$0.refreshFailed &&
                    ($0.resetsAtUnix.map { Double($0) > now.timeIntervalSince1970 } ?? true)
            }
            let session = fresh.filter { $0.window == .fiveHour }
            let weekly = fresh.filter { $0.window == .weekly }
            guard session.count == 1, session[0].usedPercent == 0, weekly.count == 1,
                  let used = weekly[0].usedPercent, used.isFinite, (0..<100).contains(used)
            else { return .quietSkip }
        }
        return await dispatch(due: now, automatic: true)
    }

    private func dispatch(due: Date, automatic: Bool = false) async -> TrackerTerminalPingSchedule.Result {
        guard let plan, plan.valid else { return .blocked }
        guard !dispatching else { return .quietSkip }
        dispatching = true
        defer { dispatching = false }
        let current = profiles()
        let dueAccounts = automatic ? plan.accounts : (plan.timeline[slot(at: due)] ?? [])
        let selected = dueAccounts.compactMap { account -> (MultiAccountProfile, UUID, PingOptions)? in
            guard let profile = current.first(where: { $0.id == account.id && $0.provider.rawValue == account.provider }),
                  RustPreviewPingDispatch.scope(for: profile) == account.scope else { return nil }
            return (profile, account.scope, plan.options(for: profile.provider))
        }
        var blocked = dueAccounts.count - selected.count
        if automatic && blocked > 0 { return .quietSkip }
        // Persist before launch, including ambiguous results, so restart or
        // a late refresh cannot resend during the same protected interval.
        if !selected.isEmpty { defaults.set(clock(), forKey: lastAttemptKey) }
        var sent = 0
        var unknown = 0
        let send = self.send
        await withTaskGroup(of: (MultiAccountProfile, TrackerTerminalPingSchedule.Result).self) { group in
            for (profile, account, model) in selected {
                group.addTask { @MainActor in
                    (profile, await send(profile, account, model, due))
                }
            }
            for await (profile, result) in group {
                if self.plan == plan { onAccountResult?(profile, due, result, automatic) }
                switch result {
                case .sent: sent += 1
                case .blocked: blocked += 1
                case .deliveryUnknown: unknown += 1
                case .quietSkip: break
                }
            }
        }
        if self.plan == plan {
            message = "\(automatic ? "Auto-start" : "Last slot"): \(sent) sent, \(blocked) blocked, \(unknown) unconfirmed."
        }
        if unknown > 0 { return .deliveryUnknown }
        if blocked > 0 { return .blocked }
        return sent > 0 ? .sent : .quietSkip
    }
}
