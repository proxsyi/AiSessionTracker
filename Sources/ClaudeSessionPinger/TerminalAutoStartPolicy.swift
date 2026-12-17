import Foundation

/// Conservative admission only. Usage displayed by the app is never a substitute
/// for the isolated provider adapter's fresh, account-scoped billing preflight.
enum TerminalAutoStartPolicy {
    static let protectionWindow: TimeInterval = 5 * 3600
    static let usageFreshness: TimeInterval = 25 * 60

    static func mayAttempt(now: Date, observedAt: Date?, fiveHourPercent: Int?,
                           weeklyPercent: Int?, nextScheduled: Date?, lastAttempt: Date?) -> Bool {
        guard let observedAt, (0...usageFreshness).contains(now.timeIntervalSince(observedAt)),
              let fiveHourPercent, (0..<100).contains(fiveHourPercent),
              let weeklyPercent, (0..<100).contains(weeklyPercent),
              let nextScheduled, nextScheduled.timeIntervalSince(now) > protectionWindow else { return false }
        return lastAttempt.map { now.timeIntervalSince($0) >= protectionWindow } ?? true
    }
}
