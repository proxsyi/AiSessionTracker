import Foundation

/// Shared scheduling policy for local CLI adapters. Connecting a provider,
/// refreshing usage, and opening settings do not arm a ping.
@MainActor
public final class TrackerTerminalPingSchedule {
    public enum Result: Equatable {
        case sent
        case quietSkip
        case blocked
        case deliveryUnknown
    }

    public struct Configuration: Equatable {
        public let slots: [TrackerScheduleTime]
        public let expectedAccount: UUID
        public let confirmedUseOfIncludedAllowance: Bool

        public init(slots: [TrackerScheduleTime], expectedAccount: UUID, confirmedUseOfIncludedAllowance: Bool) {
            self.slots = slots
            self.expectedAccount = expectedAccount
            self.confirmedUseOfIncludedAllowance = confirmedUseOfIncludedAllowance
        }
    }

    public typealias Send = @MainActor (Configuration, Date) async -> Result

    private let timer: TrackerDailyScheduler
    private let now: () -> Date
    private let calendar: Calendar
    private let send: Send
    private var configuration: Configuration?
    private var sending = false
    private var lastClaim: Date?
    private var generation = 0
    public var onResult: ((Result) -> Void)?
    public var onNextFireDateChange: ((Date?) -> Void)? {
        get { timer.onNextFireDateChange }
        set { timer.onNextFireDateChange = newValue }
    }
    public var nextFireDate: Date? { timer.nextFireDate }

    public init(clock: @escaping () -> Date = Date.init, calendar: Calendar = .autoupdatingCurrent,
                matchingPolicy: Calendar.MatchingPolicy = .nextTime, send: @escaping Send) {
        now = clock
        self.calendar = calendar
        self.send = send
        timer = TrackerDailyScheduler(clock: clock, calendar: calendar, matchingPolicy: matchingPolicy)
        timer.onFireSlot = { [weak self] due in
            guard let self else { return }
            let expectedGeneration = self.generation
            Task { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                _ = await self.fire(due: due)
            }
        }
    }

    public func apply(_ configuration: Configuration?) {
        generation += 1
        if let configuration, configuration.confirmedUseOfIncludedAllowance, !configuration.slots.isEmpty {
            if self.configuration?.expectedAccount != configuration.expectedAccount {
                lastClaim = nil
            }
            self.configuration = configuration
            timer.schedule(slots: configuration.slots)
        } else {
            self.configuration = nil
            timer.stop()
        }
    }

    /// Existing wake support can hand off the original due date too. A stale
    /// slot is not a command to catch up and a late/unconfirmed outcome does
    /// not retry. The Rust helper persists deduplication across app restarts.
    @discardableResult
    public func fire(due: Date) async -> Result {
        let age = now().timeIntervalSince(due)
        let time = calendar.dateComponents([.hour, .minute, .second], from: due)
        guard let configuration, (0...120).contains(age), time.second == 0,
              configuration.slots.contains(where: { $0.hour == time.hour && $0.minute == time.minute }),
              !sending,
              lastClaim.map({ due > $0 }) ?? true else { return .quietSkip }
        sending = true
        lastClaim = due
        let expectedGeneration = generation
        defer { sending = false }
        let result = await send(configuration, due)
        if expectedGeneration == generation { onResult?(result) }
        return result
    }
}
