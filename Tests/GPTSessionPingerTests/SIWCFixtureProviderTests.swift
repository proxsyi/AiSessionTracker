import XCTest
@testable import GPTTrackerFeature

@MainActor
final class SIWCFixtureProviderTests: XCTestCase {
    func testFixtureProviderSupportsConnectVerifyReconnectAndDisconnectOffline() async throws {
        let flow = SIWCFixtureProvider.makeFlow()

        _ = try await flow.connect()
        XCTAssertEqual(flow.state, .connected(subject: "fixture-subject"))

        _ = try await flow.verify()
        XCTAssertEqual(flow.models.map(\.slug), ["fixture-model", "fixture-model-fast"])
        try flow.selectModel(slug: "fixture-model-fast")
        XCTAssertEqual(flow.selectedModelSlug, "fixture-model-fast")

        _ = try await flow.reconnect()
        XCTAssertEqual(flow.state, .connected(subject: "fixture-subject"))

        try await flow.disconnect()
        XCTAssertEqual(flow.state, .disconnected)

        _ = try await flow.reconnect()
        XCTAssertEqual(flow.state, .connected(subject: "fixture-subject"))
    }
}
