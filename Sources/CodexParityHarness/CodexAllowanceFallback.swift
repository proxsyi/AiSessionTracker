import Foundation

/// Opt-in harness for a separate, side-by-side Codex allowance build.
///
/// Nothing in the shipped app depends on this target or calls it. It has
/// no dependencies of its own, so it cannot reach production state; a
/// developer-only build or test wires readings and `.web` windows into it.
///
/// Rules, applied per field and never as an all-or-nothing choice:
/// - A Rust reading is used for a field only when it is present for that
///   field and fresh under `CodexAllowanceStalenessPolicy`.
/// - Otherwise the `.web` value for that exact field is used.
/// - A field neither source supplies stays `nil`; nothing is guessed.
/// - Every merged field reports which source supplied it.
public enum CodexAllowanceWindow: String, CaseIterable, Sendable {
    case session
    case weekly
}

public enum CodexAllowanceSource: String, Equatable, Sendable {
    case rust
    case web
}

/// One decoded Rust allowance reading. Mirrors the helper envelope row:
/// `remainingPercent` and `observedAtUnix` are always present, the reset
/// stays `nil` when the provider omitted it.
public struct CodexRustReading: Equatable, Sendable {
    public var window: CodexAllowanceWindow
    public var remainingPercent: Double
    public var resetsAtUnix: Int64?
    public var observedAtUnix: Int64

    public init(
        window: CodexAllowanceWindow,
        remainingPercent: Double,
        resetsAtUnix: Int64?,
        observedAtUnix: Int64
    ) {
        self.window = window
        self.remainingPercent = remainingPercent
        self.resetsAtUnix = resetsAtUnix
        self.observedAtUnix = observedAtUnix
    }
}

/// What the `.web` route supplies for one window. `isBlocked` includes the
/// route's explicit `limit_reached` flag, which Rust cannot express.
public struct CodexWebWindow: Equatable, Sendable {
    public var usedPercent: Int?
    public var resetsAt: Date?
    public var isBlocked: Bool

    public init(usedPercent: Int?, resetsAt: Date?, isBlocked: Bool) {
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.isBlocked = isBlocked
    }
}

/// A reading older than `maxAge`, or stamped in the future, is unavailable.
/// The default equals the 20-minute usage refresh timer in the shipped
/// `GPTSessionPinger` app state, so a reading that has missed a whole
/// refresh cycle is never shown as fresh.
public struct CodexAllowanceStalenessPolicy: Equatable, Sendable {
    public static let defaultMaxAge: TimeInterval = 20 * 60

    public var maxAge: TimeInterval

    public init(maxAge: TimeInterval = CodexAllowanceStalenessPolicy.defaultMaxAge) {
        self.maxAge = maxAge
    }

    public func isFresh(observedAtUnix: Int64, now: Date) -> Bool {
        guard maxAge > 0, maxAge.isFinite else { return false }
        let age = now.timeIntervalSince1970 - TimeInterval(observedAtUnix)
        return age >= 0 && age <= maxAge
    }
}

/// Merged result for one window. Each field carries its own source.
public struct CodexMergedWindow: Equatable, Sendable {
    public var window: CodexAllowanceWindow
    public var usedPercent: Int?
    public var usedPercentSource: CodexAllowanceSource?
    public var resetsAt: Date?
    public var resetsAtSource: CodexAllowanceSource?
    public var isBlocked: Bool
    public var isBlockedSource: CodexAllowanceSource?
}

public enum CodexAllowanceFallback {
    /// Rust reports only a used percentage, so the only honest blocked
    /// signal is `used >= 100`, the same rule the dormant Rust mapping in
    /// the app uses. Rust cannot say a window below 100 percent is
    /// reached, so an absent Rust signal never lowers a `.web` block.
    public static func merge(
        rust: [CodexRustReading],
        web: [CodexAllowanceWindow: CodexWebWindow],
        now: Date,
        policy: CodexAllowanceStalenessPolicy = CodexAllowanceStalenessPolicy()
    ) -> [CodexMergedWindow] {
        CodexAllowanceWindow.allCases.compactMap { window in
            let fresh = rust
                .filter { $0.window == window }
                .max { $0.observedAtUnix < $1.observedAtUnix }
                .flatMap { reading in
                    isUsable(reading) && policy.isFresh(observedAtUnix: reading.observedAtUnix, now: now)
                        ? reading : nil
                }
            return mergeWindow(window, rust: fresh, web: web[window])
        }
    }

    private static func isUsable(_ reading: CodexRustReading) -> Bool {
        reading.remainingPercent.isFinite && (0...100).contains(reading.remainingPercent)
    }

    private static func mergeWindow(
        _ window: CodexAllowanceWindow,
        rust: CodexRustReading?,
        web: CodexWebWindow?
    ) -> CodexMergedWindow? {
        if rust == nil && web == nil { return nil }

        var merged = CodexMergedWindow(
            window: window, usedPercent: nil, usedPercentSource: nil,
            resetsAt: nil, resetsAtSource: nil, isBlocked: false, isBlockedSource: nil
        )

        let rustUsed = rust.map { 100 - $0.remainingPercent }

        if let rustUsed {
            merged.usedPercent = min(100, max(0, Int(rustUsed.rounded())))
            merged.usedPercentSource = .rust
        } else if let used = web?.usedPercent {
            merged.usedPercent = used
            merged.usedPercentSource = .web
        }

        if let reset = rust?.resetsAtUnix.flatMap({ $0 >= 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }) {
            merged.resetsAt = reset
            merged.resetsAtSource = .rust
        } else if let reset = web?.resetsAt {
            merged.resetsAt = reset
            merged.resetsAtSource = .web
        }

        if web?.isBlocked == true {
            merged.isBlocked = true
            merged.isBlockedSource = .web
        } else if let rustUsed {
            merged.isBlocked = rustUsed >= 100
            merged.isBlockedSource = .rust
        } else if web != nil {
            merged.isBlocked = false
            merged.isBlockedSource = .web
        }
        return merged
    }
}
