import XCTest
@testable import GPTTrackerFeature

@MainActor
final class FixtureOnlyFeatureTests: XCTestCase {
    func testFixtureModeBlocksNetworkAndSystemSideEffects() {
        XCTAssertFalse(AppState.fixtureSideEffectsAllowed(fixtureOnly: true))
        XCTAssertTrue(AppState.fixtureSideEffectsAllowed(fixtureOnly: false))
    }

    func testFixtureDefaultsCreationFailsClosedWhenIsolatedSuiteIsUnavailable() {
        XCTAssertThrowsError(try GPTFeatureState.makeFixtureDefaults(suiteFactory: { _ in nil }))
    }

    func testFixtureOnlyStateKeepsFixtureDataAndRefusesNetworkOperations() async {
        let feature = GPTFeatureState(fixtureOnly: true)
        let initialUsage = feature.appState.usage

        XCTAssertNotNil(initialUsage)
        XCTAssertTrue(feature.settings.sessionKey.isEmpty)
        XCTAssertTrue(feature.settings.cookieHeader.isEmpty)
        XCTAssertTrue(feature.settings.fixtureOnly)

        await feature.refresh()
        XCTAssertEqual(feature.appState.usage, initialUsage)

        let outcome = await feature.appState.sendChatGPTPing()
        XCTAssertNil(outcome)
        XCTAssertEqual(feature.appState.usage, initialUsage)
    }
}
