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

        var slots: [Slot] { [Slot(hour: hour, minute: minute)] + (additionalSlots ?? []) }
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
                (provider == .codex || ["claude-haiku-", "claude-sonnet-", "claude-opus-"].contains(where: model.hasPrefix))
        }
    }

    @Published private(set) var plan: Plan?
    @Published private(set) var next: Date?
    @Published private(set) var message: String?
    private let defaults: UserDefaults
    private let key = "preview-shared-ping-plan-v1"
    private let groupID = UUID()
    private let clock: () -> Date
    private var profiles: () -> [MultiAccountProfile] = { [] }
    private var send: @MainActor @Sendable (MultiAccountProfile, UUID, PingOptions, Date) async -> TrackerTerminalPingSchedule.Result = { _, _, _, _ in .blocked }
    var onAccountResult: ((MultiAccountProfile, Date, TrackerTerminalPingSchedule.Result) -> Void)?
    var onNextFireDateChange: ((Date?) -> Void)?
    private var started = false

    private lazy var timer: TrackerTerminalPingSchedule = {
        let timer = TrackerTerminalPingSchedule(clock: clock) { [weak self] _, due in
            await self?.dispatch(due: due) ?? .blocked
        }
        timer.onNextFireDateChange = { [weak self] point in
            self?.next = point
            self?.onNextFireDateChange?(point)
        }
        return timer
    }()

    init(defaults: UserDefaults, clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.clock = clock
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

    @discardableResult
    func save(hour: Int, minute: Int, claudeModel: String, codexModel: String, consent: Bool) -> Bool {
        save(slots: [.init(hour: hour, minute: minute)], claudeModel: claudeModel, codexModel: codexModel, consent: consent)
    }

    @discardableResult
    func save(slots: [Slot], claudeModel: String, codexModel: String, claudeEffort: String? = nil,
              codexEffort: String? = nil, text: String = defaultMessage, consent: Bool) -> Bool {
        let sorted = slots.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
        guard started, let first = sorted.first else { return false }
        let signedIn = profiles().filter { $0.authState == .signedIn }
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
                          pingText: text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard choice.valid, let data = try? JSONEncoder().encode(choice) else {
            message = "Choose valid models, a short message, and one to eight distinct times."
            return false
        }
        defaults.set(data, forKey: key)
        apply(choice)
        message = "Scheduled \(accounts.count) \(accounts.count == 1 ? "account" : "accounts")."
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
            .init(slots: choice.slots.map { .init(hour: $0.hour, minute: $0.minute) }, expectedAccount: groupID,
                  confirmedUseOfIncludedAllowance: choice.consent)
        })
    }

    @discardableResult
    func fire(due: Date) async -> TrackerTerminalPingSchedule.Result {
        await timer.fire(due: due)
    }

    private func dispatch(due: Date) async -> TrackerTerminalPingSchedule.Result {
        guard let plan, plan.valid else { return .blocked }
        let current = profiles()
        let selected = plan.accounts.compactMap { account -> (MultiAccountProfile, UUID, PingOptions)? in
            guard let profile = current.first(where: { $0.id == account.id && $0.provider.rawValue == account.provider }),
                  RustPreviewPingDispatch.scope(for: profile) == account.scope else { return nil }
            return (profile, account.scope, plan.options(for: profile.provider))
        }
        var blocked = plan.accounts.count - selected.count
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
                if self.plan == plan { onAccountResult?(profile, due, result) }
                switch result {
                case .sent: sent += 1
                case .blocked: blocked += 1
                case .deliveryUnknown: unknown += 1
                case .quietSkip: break
                }
            }
        }
        if self.plan == plan {
            message = "Last slot: \(sent) sent, \(blocked) blocked, \(unknown) unconfirmed."
        }
        if unknown > 0 { return .deliveryUnknown }
        if blocked > 0 { return .blocked }
        return sent > 0 ? .sent : .quietSkip
    }
}
