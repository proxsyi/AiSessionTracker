import Foundation
import TrackerDesignSystem

struct PingRecord: Codable, Identifiable {
    let id: UUID
    let date: Date
    let success: Bool
    let summary: String
    /// Neutral quiet-skip marker (confirmed quota exhaustion on a
    /// scheduled slot): neither a successful nor a failed ping.
    /// Optional so pre-existing history JSON without the key still
    /// decodes; counters exclude skipped records.
    let skipped: Bool?

    var isSkipped: Bool { skipped ?? false }
}

struct ScheduleSlot: Codable, Equatable, Sendable {
    var hour: Int
    var minute: Int
}

enum ScheduleRules {
    static let minimumSpacingMinutes = 5 * 60

    static func validationMessage(for slots: [ScheduleSlot]) -> String? {
        TrackerScheduleRules.validationMessage(slots.map { .init(hour: $0.hour, minute: $0.minute) })
    }

    static func isValid(_ slots: [ScheduleSlot]) -> Bool {
        validationMessage(for: slots) == nil
    }

    static func firstAvailableHour(addingTo slots: [ScheduleSlot]) -> Int? {
        for hour in 0...23 {
            let candidate = slots + [ScheduleSlot(hour: hour, minute: 0)]
            if isValid(candidate) { return hour }
        }
        return nil
    }

    private static func minutesSinceMidnight(_ slot: ScheduleSlot) -> Int {
        slot.hour * 60 + slot.minute
    }
}

enum PingStatus: Equatable {
    case idle
    case sending
    case success
    case failure
    /// Confirmed quota exhaustion on a scheduled slot: neutral,
    /// neither success nor failure (quiet skip).
    case skipped
}

/// Pure classification of the production-equivalent Claude
/// preflight (used when no scheduled decision provider is
/// injected). Confirmed exhaustion (either window at 100%) on a
/// scheduled attempt is a neutral skip; the same evidence on a
/// manual attempt keeps the existing failure feedback. Unknown
/// or partial usage evidence never blocks. Pure and credential-
/// free so offline tests exercise it directly; the no-credential
/// fixture guard in `runPing` still protects every send path.
enum ClaudeQuotaPreflight: Equatable {
    case proceed
    case scheduledExhaustedSkip
    case manualExhaustedFeedback

    static func evaluate(manual: Bool, sessionPercent: Int?, weeklyPercent: Int?) -> ClaudeQuotaPreflight {
        let exhausted = sessionPercent.map { $0 >= 100 } == true
            || weeklyPercent.map { $0 >= 100 } == true
        guard exhausted else { return .proceed }
        return manual ? .manualExhaustedFeedback : .scheduledExhaustedSkip
    }
}

struct PingOutcome {
    let conversationID: String
    let replyText: String
    let matchedExpected: Bool
}
