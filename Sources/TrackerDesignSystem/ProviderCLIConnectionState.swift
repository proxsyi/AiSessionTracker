import Foundation

/// Local readiness for a provider CLI-backed usage feed.
/// This is presentation state only; it never performs sign-in or usage I/O.
public enum ProviderCLIConnectionState: Equatable {
    case missingCLI
    case needsSignIn
    case waitingForUsage
    case connected(observedAt: Date)
    case stale(observedAt: Date)

    public static func evaluate(
        cliAvailable: Bool,
        authenticated: Bool,
        lastUsageObservedAt: Date?,
        now: Date = Date(),
        maxAge: TimeInterval
    ) -> Self {
        guard cliAvailable else { return .missingCLI }
        guard authenticated else { return .needsSignIn }
        guard let observedAt = lastUsageObservedAt else { return .waitingForUsage }

        let age = now.timeIntervalSince(observedAt)
        guard maxAge >= 0, age >= 0, age <= maxAge else {
            return .stale(observedAt: observedAt)
        }
        return .connected(observedAt: observedAt)
    }
}
