import Foundation

/// One validated allowance reading decoded from the Rust helper
/// envelope. Timing is preserved exactly as reported: `observedAtUnix`
/// is the receipt time stamped by the Rust read, `resetsAtUnix` stays
/// `nil` when the provider omitted it — missing data is never filled
/// with a guess, and stale readings are distinguished by callers via
/// `observedAtUnix`, not silently rewritten here.
struct CodexAllowanceReading: Equatable {
    let window: String
    let remainingPercent: Double
    let resetsAtUnix: Int64?
    let observedAtUnix: Int64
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
