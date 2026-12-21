import Foundation

/// One validated allowance reading decoded from the Rust helper
/// envelope. Timing is preserved exactly as reported: `observedAtUnix`
/// is the receipt time stamped by the Rust read, `resetsAtUnix` stays
/// `nil` when the provider omitted it — missing data is never filled
/// with a guess, and stale readings are distinguished by callers via
/// `observedAtUnix`, not silently rewritten here.
public struct CodexAllowanceReading: Equatable, Sendable {
    public let window: String
    public let remainingPercent: Double
    public let resetsAtUnix: Int64?
    public let observedAtUnix: Int64
}

/// Envelope outcome kept deliberately separate: only `.bound` snapshots
/// carry a validated account identity and may be stored or used under
/// the selected account; `.sessionOnly` readings are current-session
/// values with no stable identity and must never be persisted under a
/// guessed account or fed into ranking/auto/ping decisions.
enum CodexAllowanceEnvelope: Equatable {
    case bound(accountScope: String, observations: [CodexAllowanceReading])
    case sessionOnly(observations: [CodexAllowanceReading])
}

/// Strict decoder front-door for the Rust terminal allowance envelope,
/// mirroring the existing versioned catalog decoders: any deviation
/// (wrong schema version, route, status, identity shape, duplicate
/// window, out-of-range value) fails closed as `nil` rather than
/// guessing. Unavailable stays distinct from authoritative absence:
/// a bound envelope with zero observations decodes as `.bound` with
/// an empty list, while a malformed or identity-less "complete"
/// envelope decodes as `nil`.
enum CodexAllowanceEnvelopeDecoder {
    static let schemaVersion = 1
    static let route = "codex-terminal"
    static let maxObservations = 512
    static let maxAccountScopeCharacters = 1024
    static let allowedWindows: Set<String> = ["session", "weekly"]

    static func decode(_ object: [String: Any]) -> CodexAllowanceEnvelope? {
        guard genuineVersion(object["schemaVersion"]) == Int64(schemaVersion),
              object["route"] as? String == route,
              let status = object["status"] as? String,
              let observations = decodeObservations(object["observations"])
        else { return nil }

        switch status {
        case "complete":
            // Bound snapshots require the identity the response
            // itself reported; absent/blank scope is ambiguous and
            // fails closed — never substitute the caller's scope.
            guard let scope = object["accountScope"] as? String,
                  !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  scope.count <= maxAccountScopeCharacters
            else { return nil }
            return .bound(accountScope: scope, observations: observations)
        case "sessionOnly":
            // Strictly unbound: any identity key makes the envelope
            // ambiguous and rejects the whole decode.
            guard object["accountScope"] == nil else { return nil }
            return .sessionOnly(observations: observations)
        default:
            return nil
        }
    }

    /// Front-door for the selected terminal account: returns
    /// observations only for a validated bound snapshot whose
    /// response-reported scope matches the selected account.
    /// Session-only, mismatched, malformed, and unavailable all
    /// return `nil` and leave any previously verified values
    /// untouched.
    static func boundObservations(
        _ object: [String: Any],
        expectedAccountScope: String
    ) -> [CodexAllowanceReading]? {
        let expected = expectedAccountScope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty,
              case .bound(let scope, let observations) = decode(object),
              scope == expected
        else { return nil }
        return observations
    }

    private static func decodeObservations(_ value: Any?) -> [CodexAllowanceReading]? {
        guard let rows = value as? [Any], rows.count <= maxObservations else { return nil }
        var readings: [CodexAllowanceReading] = []
        var seenWindows = Set<String>()
        for row in rows {
            guard let row = row as? [String: Any],
                  let window = row["window"] as? String,
                  allowedWindows.contains(window),
                  seenWindows.insert(window).inserted,
                  let remaining = genuineNumber(row["remainingPercent"]),
                  remaining.isFinite, (0...100).contains(remaining),
                  let observed = genuineInteger(row["observedAtUnix"])
            else { return nil }
            let resets: Int64?
            if let raw = row["resetsAtUnix"], !(raw is NSNull) {
                guard let value = genuineInteger(raw) else { return nil }
                resets = value
            } else {
                resets = nil
            }
            readings.append(CodexAllowanceReading(
                window: window,
                remainingPercent: remaining,
                resetsAtUnix: resets,
                observedAtUnix: observed
            ))
        }
        return readings
    }

    /// Genuine JSON number only: booleans (bridged as NSNumber) and
    /// strings are rejected, matching the catalog decoders.
    private static func genuineNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number.doubleValue
    }

    /// Exact integer conversion: the source `NSNumber` storage
    /// type decides the path, never a blanket `Double` round-trip.
    /// Signed/unsigned integer storage converts exactly (unsigned
    /// values above `Int64.max`, e.g. 2^63, fail closed instead of
    /// trapping); only genuine floating storage goes through
    /// `Double`, and then only when the value is integral and lies
    /// in `[Int64.min, 2^63)` — where `Double(Int64.max)` itself
    /// rounds up to 2^63, so `<= Double(Int64.max)` accepts values
    /// that would trap. Values beyond 2^53 therefore never
    /// silently round: they arrive as integer storage from real
    /// JSON parsers, or not at all.
    private static func genuineInteger(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        switch String(cString: number.objCType) {
        case "f", "d":
            let double = number.doubleValue
            guard double.isFinite,
                  double.rounded(.towardZero) == double,
                  double >= -9223372036854775808.0, // -2^63 exactly
                  double < 9223372036854775808.0 // 2^63 exactly
            else { return nil }
            return Int64(double)
        case "Q", "L", "I", "S", "C":
            let unsigned = number.uint64Value
            guard unsigned <= UInt64(Int64.max) else { return nil }
            return Int64(unsigned)
        default:
            // Signed integer storage (c/s/i/l/q): exact by construction.
            return number.int64Value
        }
    }

    private static func genuineVersion(_ value: Any?) -> Int64? {
        genuineInteger(value)
    }
}

/// Workspace credits as reported beside the allowance windows.
struct CodexCreditsSignal: Equatable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
}

/// Workspace spend-control limit as reported beside the allowance windows.
struct CodexSpendLimitSignal: Equatable {
    let limit: String
    let remainingPercent: Int32
    let resetsAtUnix: Int64
    let used: String
}

/// Snapshot-level signals from the same read as the window rows. A `nil`
/// field means the helper reported nothing for it: unknown, never a guess.
/// `limitReached` is the Rust tri-state (`true` for any reported reached
/// type, `false` only for an explicit null with every window below 100,
/// otherwise `nil`). `observedAtUnix` is the same receipt time as the rows.
struct CodexAllowanceSnapshotSignals: Equatable {
    let limitReached: Bool?
    let rateLimitReachedType: String?
    let planType: String?
    let credits: CodexCreditsSignal?
    let individualLimit: CodexSpendLimitSignal?
    let ordinaryUsageAllowed: Bool?
    let observedAtUnix: Int64
}

extension CodexAllowanceEnvelopeDecoder {
    static let maxSignalStringCharacters = 64
    static let allowedReachedTypes: Set<String> = [
        "rate_limit_reached", "workspace_owner_credits_depleted",
        "workspace_member_credits_depleted", "workspace_owner_usage_limit_reached",
        "workspace_member_usage_limit_reached", "other",
    ]
    static let allowedPlanTypes: Set<String> = [
        "free", "go", "plus", "pro", "prolite", "promax", "team",
        "self_serve_business_prolite", "self_serve_business_usage_based", "business",
        "ent26", "enterprise_cbp_automation", "enterprise_cbp_usage_based", "enterprise",
        "edu", "edu_plus", "edu_pro", "sci", "sci_plus", "unknown",
    ]
    private static let signalKeys: Set<String> = [
        "limitReached", "rateLimitReachedType", "planType", "credits",
        "individualLimit", "ordinaryUsageAllowed", "observedAtUnix",
    ]

    /// Front-door for the snapshot signals of the selected terminal account.
    /// Same gate as `boundObservations`: only a valid bound envelope whose
    /// response-reported scope matches returns anything. A missing or
    /// malformed `snapshot` object, a session-only envelope and a scope
    /// mismatch all return `nil`.
    static func boundSnapshotSignals(
        _ object: [String: Any],
        expectedAccountScope: String
    ) -> CodexAllowanceSnapshotSignals? {
        guard boundObservations(object, expectedAccountScope: expectedAccountScope) != nil,
              let snapshot = object["snapshot"] as? [String: Any]
        else { return nil }
        return decodeSnapshotSignals(snapshot)
    }

    private static func decodeSnapshotSignals(_ snapshot: [String: Any]) -> CodexAllowanceSnapshotSignals? {
        guard Set(snapshot.keys).isSubset(of: signalKeys),
              let observed = genuineInteger(snapshot["observedAtUnix"]),
              let limitReached = optional(snapshot["limitReached"], genuineBool),
              let ordinary = optional(snapshot["ordinaryUsageAllowed"], genuineBool),
              let reachedType = optional(snapshot["rateLimitReachedType"], { allowedString($0, in: allowedReachedTypes) }),
              let planType = optional(snapshot["planType"], { allowedString($0, in: allowedPlanTypes) }),
              let credits = optional(snapshot["credits"], decodeCredits),
              let individual = optional(snapshot["individualLimit"], decodeSpendLimit)
        else { return nil }
        // A reached type and an explicit "not reached" contradict each other.
        if reachedType.value != nil, limitReached.value == false { return nil }
        return CodexAllowanceSnapshotSignals(
            limitReached: limitReached.value,
            rateLimitReachedType: reachedType.value,
            planType: planType.value,
            credits: credits.value,
            individualLimit: individual.value,
            ordinaryUsageAllowed: ordinary.value,
            observedAtUnix: observed
        )
    }

    /// Wraps a decoded optional so a malformed value (outer `nil`) stays
    /// distinct from a legitimately null or absent one (`.value == nil`).
    private struct Decoded<T> { let value: T? }

    private static func optional<T>(_ raw: Any?, _ decode: (Any?) -> T?) -> Decoded<T>? {
        guard let raw, !(raw is NSNull) else { return Decoded(value: nil) }
        guard let value = decode(raw) else { return nil }
        return Decoded(value: value)
    }

    private static func genuineBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    private static func allowedString(_ value: Any?, in allowed: Set<String>) -> String? {
        guard let string = value as? String, allowed.contains(string) else { return nil }
        return string
    }

    private static func boundedString(_ value: Any?) -> String? {
        guard let string = value as? String, string.count <= maxSignalStringCharacters else { return nil }
        return string
    }

    private static func decodeCredits(_ value: Any?) -> CodexCreditsSignal? {
        guard let row = value as? [String: Any],
              Set(row.keys).isSubset(of: ["hasCredits", "unlimited", "balance"]),
              let hasCredits = genuineBool(row["hasCredits"]),
              let unlimited = genuineBool(row["unlimited"]),
              let balance = optional(row["balance"], boundedString)
        else { return nil }
        return CodexCreditsSignal(hasCredits: hasCredits, unlimited: unlimited, balance: balance.value)
    }

    private static func decodeSpendLimit(_ value: Any?) -> CodexSpendLimitSignal? {
        guard let row = value as? [String: Any],
              Set(row.keys) == ["limit", "remainingPercent", "resetsAtUnix", "used"],
              let limit = boundedString(row["limit"]),
              let used = boundedString(row["used"]),
              let remaining = genuineInteger(row["remainingPercent"]),
              let narrowed = Int32(exactly: remaining),
              let resets = genuineInteger(row["resetsAtUnix"])
        else { return nil }
        return CodexSpendLimitSignal(limit: limit, remainingPercent: narrowed, resetsAtUnix: resets, used: used)
    }
}
