import XCTest
@testable import GPTTrackerFeature

@MainActor
final class SIWCResponsesFlowTests: XCTestCase {
    func testScheduledResponseUsesRegisteredSIWCCredentialAndSelectedCatalogModelWithoutPreflight() async throws {
        let credential = SIWCCredential(
            clientID: "issued-client-A",
            subject: "subject-A",
            accessToken: "fixture-token-A",
            refreshToken: "fixture-refresh-A",
            expiresAt: .distantFuture,
            scopes: ["openid", "chatgpt.tokens.use.direct"],
            selectedModelSlug: "catalog-model-A"
        )
        let store = FlowCredentialStore(credential: credential)
        let oauth = FlowOAuthTransport()
        let responses = FlowResponsesTransport()
        let flow = makeFlow(store: store, oauth: oauth, responses: responses)

        let outcome = try await flow.sendScheduledPing(message: "Say 1")

        XCTAssertEqual(outcome, .completed(model: "catalog-model-A"))
        XCTAssertEqual(responses.calls, 1)
        XCTAssertEqual(responses.sentAccessToken, "fixture-token-A")
        XCTAssertEqual(responses.sentModel, "catalog-model-A")
        XCTAssertEqual(responses.sentMessage, "Say 1")
        XCTAssertEqual(oauth.refreshCalls, 0)
        XCTAssertEqual(oauth.modelCalls, 0, "scheduled sends must not preflight the model catalog")
    }

    func testRegistrationMismatchFailsBeforeSendingOrUsingAnotherAccount() async throws {
        let credential = SIWCCredential(
            clientID: "issued-client-A",
            subject: "subject-A",
            accessToken: "fixture-token-A",
            refreshToken: "fixture-refresh-A",
            expiresAt: .distantFuture,
            scopes: ["openid", "chatgpt.tokens.use.direct"],
            selectedModelSlug: "catalog-model-A"
        )
        let store = FlowCredentialStore(credential: credential)
        store.registration = SIWCRegistration(clientID: "issued-client-B", subject: "subject-B", scopes: credential.scopes, selectedModelSlug: "catalog-model-B")
        let responses = FlowResponsesTransport()
        let flow = makeFlow(store: store, oauth: FlowOAuthTransport(), responses: responses)

        do {
            _ = try await flow.sendScheduledPing(message: "Say 1")
            XCTFail("Mismatched registration identity must fail closed")
        } catch SIWCOAuthError.identityMismatch {
        }

        XCTAssertEqual(responses.calls, 0)
    }

    func testExpiredCredentialRefreshesAndRotatesBeforeSendingWithoutCatalogPreflight() async throws {
        let credential = SIWCCredential(
            clientID: "issued-client-A",
            subject: "subject-A",
            accessToken: "expired-token",
            refreshToken: "refresh-old",
            expiresAt: Date().addingTimeInterval(-1),
            scopes: ["openid", "chatgpt.tokens.use.direct"],
            selectedModelSlug: "catalog-model-A"
        )
        let store = FlowCredentialStore(credential: credential)
        let oauth = FlowOAuthTransport()
        oauth.refreshResponse = SIWCTokenResponse(
            accessToken: "refreshed-token",
            refreshToken: "refresh-new",
            idToken: nil,
            expiresIn: 3600,
            clientID: "issued-client-A",
            scope: "openid chatgpt.tokens.use.direct"
        )
        let responses = FlowResponsesTransport()
        let flow = makeFlow(store: store, oauth: oauth, responses: responses)

        _ = try await flow.sendScheduledPing(message: "Say 1")

        XCTAssertEqual(oauth.refreshCalls, 1)
        XCTAssertEqual(oauth.modelCalls, 0)
        XCTAssertEqual(responses.sentAccessToken, "refreshed-token")
        XCTAssertEqual(store.saved?.refreshToken, "refresh-new")
    }

    private func makeFlow(store: FlowCredentialStore, oauth: FlowOAuthTransport, responses: FlowResponsesTransport) -> SIWCOAuthFlow {
        SIWCOAuthFlow(
            transport: oauth,
            browser: FlowBrowser(),
            callback: FlowCallback(),
            identityVerifier: FlowIdentityVerifier(),
            secureStore: store,
            hostID: "urn:uuid:11111111-2222-4333-8444-555555555555",
            appName: "Session Tracker Test",
            responsesTransport: responses
        )
    }
}

private final class FlowCredentialStore: SIWCCredentialStoring {
    var saved: SIWCCredential?
    var registration: SIWCRegistration?

    init(credential: SIWCCredential) {
        saved = credential
        registration = SIWCRegistration(clientID: credential.clientID, subject: credential.subject, scopes: credential.scopes, selectedModelSlug: credential.selectedModelSlug)
    }

    func load() throws -> SIWCCredential? { saved }
    func loadRegistration() throws -> SIWCRegistration? { registration }
    func save(_ credential: SIWCCredential) throws {
        saved = credential
        registration = SIWCRegistration(clientID: credential.clientID, subject: credential.subject, scopes: credential.scopes, selectedModelSlug: credential.selectedModelSlug)
    }
    func delete() throws { saved = nil }
}

private final class FlowOAuthTransport: SIWCOAuthTransporting {
    var refreshResponse: SIWCTokenResponse?
    private(set) var refreshCalls = 0
    private(set) var modelCalls = 0

    func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse {
        XCTFail("Scheduled request must not perform OAuth code exchange")
        throw SIWCOAuthError.invalidTokenResponse
    }
    func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse {
        refreshCalls += 1
        guard let refreshResponse else { throw SIWCOAuthError.refreshTokenMissing }
        return refreshResponse
    }
    func discoverRevocationEndpoint() async throws -> URL? { nil }
    func revoke(_ credential: SIWCCredential, endpoint: URL) async throws {}
    func listModels(accessToken: String) async throws -> [SIWCModelRecord] {
        modelCalls += 1
        return []
    }
}

private final class FlowResponsesTransport: SIWCResponsesTransporting {
    private(set) var calls = 0
    private(set) var sentAccessToken: String?
    private(set) var sentModel: String?
    private(set) var sentMessage: String?

    func send(accessToken: String, model: String, message: String) async throws -> SIWCResponsesOutcome {
        calls += 1
        sentAccessToken = accessToken
        sentModel = model
        sentMessage = message
        return .completed(model: model)
    }
}

@MainActor
private final class FlowBrowser: SIWCBrowserOpening {
    func open(_ url: URL) async throws { XCTFail("Scheduled send must not open the browser") }
}

private final class FlowCallback: SIWCLoopbackServing {
    func start(expectedState: String) async throws -> URL { throw SIWCOAuthError.invalidConfiguration }
    func awaitCallback() async throws -> SIWCOAuthCallback { throw SIWCOAuthError.invalidConfiguration }
    func stop() {}
}

private struct FlowIdentityVerifier: SIWCIdentityVerifying {
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String {
        throw SIWCOAuthError.invalidIDToken
    }
}
