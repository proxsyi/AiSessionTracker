import Foundation
import Combine
import GPTTrackerFeature
import TrackerDesignSystem

@MainActor
final class CombinedTerminalPingController: ObservableObject {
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

        var valid: Bool {
            (message == nil || CombinedTerminalPingController.normalizedMessage(message) == message) && !model.isEmpty && (1...8).contains(slots.count) &&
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
    private let defaults: UserDefaults
    private let directory: (Provider) -> Space?
    private let readAccount: (Provider, Space) async -> UUID?
    private let send: (Provider, Space, Saved, Date) async -> TrackerTerminalPingSchedule.Result
    private var timers: [Provider: TrackerTerminalPingSchedule] = [:]
    private var generations: [Provider: Int] = [:]
    @Published private(set) var saved: [Provider: Saved] = [:]
    @Published private(set) var checking: Set<Provider> = []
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
                return await edge.send(.init(model: saved.model, effort: nil, account: saved.account,
                    attestedAccount: saved.account, slot: slot, consent: true, message: saved.message))
            case .codex:
                return await CodexTerminalScheduleEdge.send(workspace: space.work, ledger: space.ledger,
                    model: saved.model, account: saved.account, slot: slot, consent: true, message: saved.message)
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
        for provider in Provider.allCases {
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
            if let payload = defaults.data(forKey: key(provider)), payload.count <= 2048,
               let choice = try? JSONDecoder().decode(Saved.self, from: payload), choice.valid {
                saved[provider] = choice
                timers[provider]?.apply(choice.timerConfiguration)
            }
        }
    }

    nonisolated static func normalizedMessage(_ text: String?) -> String? {
        let trimmed = (text ?? "Reply only OK.").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !trimmed.hasPrefix("/") else { return nil }
        return trimmed
    }

    func enable(_ provider: Provider, model: String, slots: [DailySlot], attestsCreditsOff: Bool,
                message: String? = nil) async {
        guard let normalized = Self.normalizedMessage(message) else { return }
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
        let choice = Saved(account: account, model: model, slots: sorted, message: normalized)
        guard let data = try? JSONEncoder().encode(choice) else { return }
        defaults.set(data, forKey: key(provider))
        saved[provider] = choice
        notice[provider] = "Daily schedule enabled while Session Tracker is running."
        timers[provider]?.apply(choice.timerConfiguration)
    }

    func nextFireDate(for provider: Provider) -> Date? { timers[provider]?.nextFireDate }

    func disable(_ provider: Provider) {
        generations[provider, default: 0] += 1
        defaults.removeObject(forKey: key(provider))
        saved.removeValue(forKey: provider)
        notice[provider] = nil
        timers[provider]?.apply(nil)
    }

    @discardableResult
    func fire(_ provider: Provider, account: UUID, slot: Date) async -> TrackerTerminalPingSchedule.Result {
        guard available, let choice = saved[provider], choice.account == account,
              let space = directory(provider) else { return .blocked }
        return await send(provider, space, choice, slot)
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
