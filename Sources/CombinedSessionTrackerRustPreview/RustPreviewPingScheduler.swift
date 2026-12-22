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

    struct Plan: Codable, Equatable {
        let hour: Int
        let minute: Int
        let accounts: [Account]
        let claudeModel: String
        let codexModel: String
        let consent: Bool

        var valid: Bool {
            consent && (0...23).contains(hour) && (0...59).contains(minute) && !accounts.isEmpty &&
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
    private var send: @MainActor @Sendable (MultiAccountProfile, UUID, String, Date) async -> TrackerTerminalPingSchedule.Result = { _, _, _, _ in .blocked }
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
               send: @escaping @MainActor @Sendable (MultiAccountProfile, UUID, String, Date) async -> TrackerTerminalPingSchedule.Result) {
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
        guard started else { return false }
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
        let choice = Plan(hour: hour, minute: minute, accounts: accounts,
                          claudeModel: claudeModel.trimmingCharacters(in: .whitespacesAndNewlines),
                          codexModel: codexModel.trimmingCharacters(in: .whitespacesAndNewlines), consent: consent)
        guard choice.valid, let data = try? JSONEncoder().encode(choice) else {
            message = "Choose valid models for your signed-in providers and confirm included usage. Up to 16 accounts per schedule."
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
            .init(slots: [.init(hour: choice.hour, minute: choice.minute)], expectedAccount: groupID,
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
        let selected = plan.accounts.compactMap { account -> (MultiAccountProfile, UUID, String)? in
            guard let profile = current.first(where: { $0.id == account.id && $0.provider.rawValue == account.provider }),
                  RustPreviewPingDispatch.scope(for: profile) == account.scope else { return nil }
            return (profile, account.scope, profile.provider == .claude ? plan.claudeModel : plan.codexModel)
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
