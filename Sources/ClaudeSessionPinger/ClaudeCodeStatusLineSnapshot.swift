import CoreFoundation
import Foundation

enum ClaudeCodeStatusLineWindowKind {
    case session
    case weekly
}

enum ClaudeCodeStatusLineWindowStatus: Equatable {
    case unavailable
    case current(usedPercentage: Double, resetsAtUnix: Int64?)
    case stale(usedPercentage: Double, resetsAtUnix: Int64?)
}

/// A sanitized, local snapshot from the optional Claude Code status-line bridge.
/// It is intentionally not account-bound and is not used by usage gates.
struct ClaudeCodeStatusLineSnapshot: Equatable {
    struct Window: Equatable {
        let usedPercentage: Double
        let resetsAtUnix: Int64?
    }

    static let maxAge: TimeInterval = 20 * 60
    static let maxFileBytes = 16 * 1024

    let observedAtUnix: Int64
    let fiveHour: Window?
    let sevenDay: Window?

    static var defaultFileURL: URL? {
        guard let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return appSupport
            .appendingPathComponent("SessionTracker", isDirectory: true)
            .appendingPathComponent("ClaudeCodeStatusLine", isDirectory: true)
            .appendingPathComponent("rate-limits.json", isDirectory: false)
    }

    static func read(from url: URL, now: Date = Date()) -> Self? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxFileBytes + 1),
              !data.isEmpty, data.count <= maxFileBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == Set(["schemaVersion", "observedAtUnix", "rateLimits"]),
              integer(root["schemaVersion"]) == 1,
              let observedAt = integer(root["observedAtUnix"]),
              observedAt >= 0,
              TimeInterval(observedAt) <= now.timeIntervalSince1970,
              let limits = root["rateLimits"] as? [String: Any],
              Set(limits.keys).isSubset(of: ["fiveHour", "sevenDay"]) else {
            return nil
        }

        do {
            let fiveHour = try decodeWindow(limits["fiveHour"])
            let sevenDay = try decodeWindow(limits["sevenDay"])
            guard fiveHour != nil || sevenDay != nil else { return nil }
            return Self(observedAtUnix: observedAt, fiveHour: fiveHour, sevenDay: sevenDay)
        } catch {
            return nil
        }
    }

    func status(for kind: ClaudeCodeStatusLineWindowKind, now: Date = Date()) -> ClaudeCodeStatusLineWindowStatus {
        let window: Window?
        switch kind {
        case .session: window = fiveHour
        case .weekly: window = sevenDay
        }
        guard let window else { return .unavailable }

        let age = now.timeIntervalSince1970 - TimeInterval(observedAtUnix)
        let resetHasPassed = window.resetsAtUnix.map { TimeInterval($0) <= now.timeIntervalSince1970 } ?? false
        guard age >= 0, age <= Self.maxAge, !resetHasPassed else {
            return .stale(usedPercentage: window.usedPercentage, resetsAtUnix: window.resetsAtUnix)
        }
        return .current(usedPercentage: window.usedPercentage, resetsAtUnix: window.resetsAtUnix)
    }

    func hasStaleWindow(now: Date = Date()) -> Bool {
        for kind in [ClaudeCodeStatusLineWindowKind.session, .weekly] {
            if case .stale = status(for: kind, now: now) { return true }
        }
        return false
    }

    private static func decodeWindow(_ raw: Any?) throws -> Window? {
        guard let raw else { return nil }
        guard let value = raw as? [String: Any],
              Set(value.keys).isSubset(of: ["usedPercentage", "resetsAtUnix"]),
              let used = number(value["usedPercentage"]),
              (0...100).contains(used) else {
            throw SnapshotError.invalid
        }

        let reset: Int64?
        if let rawReset = value["resetsAtUnix"], !(rawReset is NSNull) {
            guard let parsed = integer(rawReset), parsed >= 0 else { throw SnapshotError.invalid }
            reset = parsed
        } else {
            reset = nil
        }
        return Window(usedPercentage: used, resetsAtUnix: reset)
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func integer(_ raw: Any?) -> Int64? {
        guard let value = number(raw), value >= 0,
              value.rounded(.towardZero) == value,
              value < 9_223_372_036_854_775_808 else { return nil }
        let parsed = Int64(value)
        return Double(parsed) == value ? parsed : nil
    }

    private enum SnapshotError: Error {
        case invalid
    }
}
