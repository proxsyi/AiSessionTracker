import XCTest
@testable import TrackerDesignSystem

final class ProviderCLIConnectionStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    func testMissingCLITakesPrecedenceAndRequestsInstallation() {
        XCTAssertEqual(
            ProviderCLIConnectionState.evaluate(
                cliAvailable: false,
                authenticated: false,
                lastUsageObservedAt: nil,
                now: now,
                maxAge: 300
            ),
            .missingCLI
        )
    }

    func testInstalledButSignedOutRequestsProviderSignIn() {
        XCTAssertEqual(
            ProviderCLIConnectionState.evaluate(
                cliAvailable: true,
                authenticated: false,
                lastUsageObservedAt: nil,
                now: now,
                maxAge: 300
            ),
            .needsSignIn
        )
    }

    func testSignedInWithoutUsageWaitsForFirstStatusFeed() {
        XCTAssertEqual(
            ProviderCLIConnectionState.evaluate(
                cliAvailable: true,
                authenticated: true,
                lastUsageObservedAt: nil,
                now: now,
                maxAge: 300
            ),
            .waitingForUsage
        )
    }

    func testFreshUsageIsConnectedAndPreservesObservationTime() {
        let observedAt = now.addingTimeInterval(-299)
        XCTAssertEqual(
            ProviderCLIConnectionState.evaluate(
                cliAvailable: true,
                authenticated: true,
                lastUsageObservedAt: observedAt,
                now: now,
                maxAge: 300
            ),
            .connected(observedAt: observedAt)
        )
    }

    func testExpiredOrFutureUsageIsStale() {
        for observedAt in [now.addingTimeInterval(-301), now.addingTimeInterval(1)] {
            XCTAssertEqual(
                ProviderCLIConnectionState.evaluate(
                    cliAvailable: true,
                    authenticated: true,
                    lastUsageObservedAt: observedAt,
                    now: now,
                    maxAge: 300
                ),
                .stale(observedAt: observedAt)
            )
        }
    }

    func testEachUnavailableStateHasAnActionableNextStep() {
        XCTAssertTrue(ProviderCLIConnectionState.missingCLI.nextStep.contains("Install"))
        XCTAssertTrue(ProviderCLIConnectionState.needsSignIn.nextStep.contains("Sign in"))
        XCTAssertTrue(ProviderCLIConnectionState.waitingForUsage.nextStep.contains("Start"))
        XCTAssertTrue(ProviderCLIConnectionState.stale(observedAt: now).nextStep.contains("stale"))
    }
}
