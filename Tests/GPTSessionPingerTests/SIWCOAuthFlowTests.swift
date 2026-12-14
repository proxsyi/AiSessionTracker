import XCTest
import CryptoKit
@testable import GPTTrackerFeature

@MainActor
final class SIWCOAuthFlowTests: XCTestCase {
    func testCredentialServiceKeepsProductionIdentityAndIsolatesSideBySideCandidate() {
        XCTAssertEqual(
            SIWCKeychainService.serviceName(bundleIdentifier: "com.proxsyi.sessiontracker"),
            "com.proxsyi.sessiontracker.siwc"
        )
        XCTAssertEqual(
            SIWCKeychainService.serviceName(bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"),
            "com.proxsyi.sessiontracker.appserver-candidate.siwc"
        )
        XCTAssertEqual(
            GPTKeychainService.serviceName(bundleIdentifier: "com.proxsyi.sessiontracker"),
            "com.proxsyi.gptsessionpinger"
        )
        XCTAssertEqual(
            GPTKeychainService.serviceName(bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"),
            "com.proxsyi.gptsessionpinger.appserver-candidate"
        )
    }

    func testModelCatalogPresentationDescribesDiscoveryWithoutPromisingEntitlement() {
        let models = [SIWCModel(displayName: "Sol", slug: "gpt-5.6-sol")]
        let presentation = SIWCModelCatalogPresentation(models: models)

        XCTAssertEqual(presentation.models, models)
        XCTAssertEqual(presentation.title, "Model catalog")
        XCTAssertTrue(presentation.notice.contains("does not guarantee account access"))
        XCTAssertTrue(presentation.notice.contains("successful use"))
    }

    func testModelCatalogReadsModelsArrayFiltersVisibilityAndPreservesOrder() throws {
        let json = #"{"models":[{"slug":"second","display_name":"Second","visibility":"list"},{"slug":"private","display_name":"Private","visibility":"private"},{"slug":"first","display_name":"First","visibility":"list"}]}"#

        let models = try SIWCModel.parseCatalogJSON(Data(json.utf8))

        XCTAssertEqual(models, [SIWCModel(displayName: "Second", slug: "second"), SIWCModel(displayName: "First", slug: "first")])
    }

    func testHTTPRefreshSendsOAuthResourceAndAcceptsOmittedScopeAndRotationToken() async throws {
        let session = fakeSIWCSession { _ in
            (200, Data(#"{"access_token":"access-refreshed","expires_in":3600}"#.utf8))
        }
        defer { FakeSIWCURLProtocol.setHandler(nil) }
        let transport = SIWCHTTPTransport(session: session)
        let credential = SIWCCredential(clientID: "issued-client-id", subject: "sub", accessToken: "old", refreshToken: "refresh", expiresAt: Date(), scopes: SIWCOAuthFlow.requiredScopes)

        let token = try await transport.refresh(credential)

        let request = try XCTUnwrap(FakeSIWCURLProtocol.lastRequest)
        let body = String(data: try XCTUnwrap(FakeSIWCURLProtocol.lastBody), encoding: .utf8) ?? ""
        let items = URLComponents(string: "https://fixture.invalid/?\(body)")?.queryItems ?? []
        let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(request.url, SIWCOAuthFlow.tokenURL)
        XCTAssertEqual(fields["resource"], SIWCOAuthFlow.resource)
        XCTAssertEqual(fields["refresh_token"], "refresh")
        XCTAssertEqual(token.scope, nil)
        XCTAssertEqual(token.refreshToken, nil)
        XCTAssertEqual(token.accessToken, "access-refreshed")
    }

    func testHTTPCodeExchangeUsesExactLoopbackRedirectAndResource() async throws {
        let response = Data(#"{"access_token":"fixture-access","refresh_token":"fixture-refresh","id_token":"fixture-id-token","expires_in":3600,"scope":"openid offline_access resource.invoke chatgpt.tokens.use.direct","client_id":"issued-client-id"}"#.utf8)
        let session = fakeSIWCSession { _ in (200, response) }
        defer { FakeSIWCURLProtocol.setHandler(nil) }
        let transport = SIWCHTTPTransport(session: session)
        let redirect = URL(string: "http://127.0.0.1:43127/auth/callback")!

        let token = try await transport.exchangeCode("fixture-code", redirectURI: redirect, codeVerifier: "fixture-verifier", clientID: "issued-client-id")

        let request = try XCTUnwrap(FakeSIWCURLProtocol.lastRequest)
        let body = String(data: try XCTUnwrap(FakeSIWCURLProtocol.lastBody), encoding: .utf8) ?? ""
        let items = URLComponents(string: "https://fixture.invalid/?\(body)")?.queryItems ?? []
        let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(request.url, SIWCOAuthFlow.tokenURL)
        XCTAssertEqual(fields["redirect_uri"], redirect.absoluteString)
        XCTAssertEqual(fields["resource"], SIWCOAuthFlow.resource)
        XCTAssertEqual(fields["client_id"], "issued-client-id")
        XCTAssertEqual(token.clientID, "issued-client-id")
    }

    func testHTTPModelCatalogUsesBearerTokenAndVisibleOrderedModels() async throws {
        let fixture = Data(#"{"models":[{"slug":"alpha","display_name":"Alpha","visibility":"list"},{"slug":"hidden","display_name":"Hidden","visibility":"private"},{"slug":"beta","display_name":"Beta","visibility":"list"}]}"#.utf8)
        let session = fakeSIWCSession { _ in (200, fixture) }
        defer { FakeSIWCURLProtocol.setHandler(nil) }
        let transport = SIWCHTTPTransport(session: session)

        let models = try await transport.listModels(accessToken: "fixture-access")

        let request = try XCTUnwrap(FakeSIWCURLProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        XCTAssertEqual(models.map(\.slug), ["alpha", "beta"])
        XCTAssertEqual(models.map(\.displayName), ["Alpha", "Beta"])
    }

    func testConnectUsesFreshLoopbackChallengeAndStoresIssuedRegistrationAfterVerification() async throws {
        let transport = FakeSIWCTransport()
        let browser = FakeSIWCBrowser()
        let callback = FakeSIWCCallback()
        let verifier = FakeSIWCIdentityVerifier(subject: "subject-123")
        let store = FakeSIWCCredentialStore()
        let flow = SIWCOAuthFlow(
            transport: transport,
            browser: browser,
            callback: callback,
            identityVerifier: verifier,
            secureStore: store,
            hostID: "urn:uuid:11111111-2222-4333-8444-555555555555",
            appName: "Session Tracker"
        )

        let result = try await flow.connect()

        XCTAssertEqual(result.state, .connected(subject: "subject-123"))
        XCTAssertEqual(transport.exchangedRedirectURIs, ["http://127.0.0.1:43127/auth/callback"])
        XCTAssertEqual(transport.exchangedCodes, ["authorization-code"])
        XCTAssertEqual(transport.exchangedClientIDs, ["issued-client-id"])
        XCTAssertEqual(transport.exchangedCodeVerifiers.first?.count, 64)
        let codeVerifier = try XCTUnwrap(transport.exchangedCodeVerifiers.first)
        let digest = Data(SHA256.hash(data: Data(codeVerifier.utf8)))
        let expectedChallenge = digest.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(browser.openedURLs.count, 1)
        let authorization = try XCTUnwrap(URLComponents(url: browser.openedURLs[0], resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (authorization.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["code_challenge"], expectedChallenge)
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["ext_agent_host_id"], "urn:uuid:11111111-2222-4333-8444-555555555555")
        XCTAssertTrue(Set((query["scope"] ?? "").split(separator: " ").map(String.init)).isSuperset(of: SIWCOAuthFlow.requiredScopes))
        XCTAssertEqual(query["client_id"], "dynamic_agent_client")
        XCTAssertEqual(query["agent_name_hint"], "Session Tracker")
        XCTAssertEqual(query["redirect_uri"], "http://127.0.0.1:43127/auth/callback")
        XCTAssertEqual(query["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertNotNil(query["state"])
        XCTAssertNotNil(query["nonce"])
        XCTAssertNotNil(query["code_challenge"])
        XCTAssertTrue(query["scope"]?.contains("chatgpt.tokens.use.direct") == true)
        XCTAssertEqual(store.saved?.clientID, "issued-client-id")
        XCTAssertEqual(store.saved?.refreshToken, "refresh-1")
        XCTAssertNotEqual(store.saved?.clientID, "dynamic_agent_client")
    }

    func testCallbackStateMismatchStopsBeforeTokenExchange() async throws {
        let transport = FakeSIWCTransport()
        let callback = FakeSIWCCallback()
        callback.stateOverride = "attacker-state"
        let store = FakeSIWCCredentialStore()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: callback, identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        do { _ = try await flow.connect(); XCTFail("Mismatched state must be rejected") }
        catch SIWCOAuthError.callbackStateMismatch { }

        XCTAssertTrue(transport.exchangedCodes.isEmpty)
        XCTAssertNil(store.saved)
        XCTAssertTrue(callback.didStop)
    }

    func testIdentityOnlyReconnectDoesNotRequestPlanUseConsent() async throws {
        let identityScopes: Set<String> = ["openid", "profile", "email", "offline_access"]
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "old-access", refreshToken: "old-refresh", expiresAt: Date().addingTimeInterval(3600), scopes: identityScopes)
        let transport = FakeSIWCTransport(scopes: identityScopes.sorted().joined(separator: " "))
        let browser = FakeSIWCBrowser()
        let flow = SIWCOAuthFlow(transport: transport, browser: browser, callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: FakeSIWCCredentialStore(saved: prior), hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        _ = try await flow.reconnect()

        let authorization = try XCTUnwrap(URLComponents(url: browser.openedURLs.last!, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (authorization.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "issued-client-id")
        XCTAssertNil(query["id_token_hint"], "tokens must never be embedded in authorization URLs")
        XCTAssertNil(query["access_token"])
        XCTAssertNil(query["refresh_token"])
        XCTAssertNil(query["agent_name_hint"])
        XCTAssertNil(query["prompt"])
        XCTAssertFalse(Set((query["scope"] ?? "").split(separator: " ").map(String.init)).contains("chatgpt.tokens.use.direct"))
        XCTAssertFalse(flow.planUsageEnabled)
    }

    func testReconnectRejectsDifferentVerifiedSubjectWithoutReplacingSavedCredential() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "old-access", refreshToken: "old-refresh", expiresAt: Date().addingTimeInterval(3600), scopes: SIWCOAuthFlow.requiredScopes)
        let store = FakeSIWCCredentialStore(saved: prior)
        let transport = FakeSIWCTransport()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "other-subject"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        do {
            _ = try await flow.reconnect()
            XCTFail("A different verified subject must be rejected")
        } catch SIWCOAuthError.identityMismatch {
        }

        XCTAssertEqual(store.saved, prior)
        XCTAssertEqual(transport.exchangedCodes.count, 1)
    }

    func testReconnectRejectsChangedIssuedClientIDBeforeTokenExchange() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "old-access", refreshToken: "old-refresh", expiresAt: Date().addingTimeInterval(3600), scopes: SIWCOAuthFlow.requiredScopes)
        let store = FakeSIWCCredentialStore(saved: prior)
        let transport = FakeSIWCTransport()
        let callback = FakeSIWCCallback()
        callback.clientIDOverride = "different-client-id"
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: callback, identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        do { _ = try await flow.reconnect(); XCTFail("A changed registration ID must be rejected") }
        catch SIWCOAuthError.identityMismatch { }

        XCTAssertTrue(transport.exchangedCodes.isEmpty)
        XCTAssertEqual(store.saved, prior)
    }

    func testVerifyRotatesRefreshTokenAndPreservesServerModelOrder() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "expired-access", refreshToken: "refresh-old", expiresAt: Date().addingTimeInterval(-10), scopes: SIWCOAuthFlow.requiredScopes)
        let store = FakeSIWCCredentialStore(saved: prior)
        let transport = FakeSIWCTransport()
        transport.refreshResponse = SIWCTokenResponse(accessToken: "access-new", refreshToken: "refresh-new", idToken: nil, expiresIn: 3600, clientID: "issued-client-id", scope: SIWCOAuthFlow.requiredScopes.sorted().joined(separator: " "))
        transport.models = [SIWCModelRecord(displayName: "Second", slug: "second", visibility: "list"), SIWCModelRecord(displayName: "Hidden", slug: "hidden", visibility: "private"), SIWCModelRecord(displayName: "First", slug: "first", visibility: "list")]
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        _ = try await flow.verify()
        try flow.selectModel(slug: "first")
        XCTAssertThrowsError(try flow.selectModel(slug: "hidden"))

        XCTAssertEqual(store.saved?.accessToken, "access-new")
        XCTAssertEqual(store.saved?.refreshToken, "refresh-new")
        XCTAssertEqual(flow.models.map(\.slug), ["second", "first"])
        XCTAssertEqual(flow.selectedModelSlug, "first")
        XCTAssertEqual(store.saved?.selectedModelSlug, "first")
        XCTAssertEqual(transport.modelAccessToken, "access-new")
    }

    func testDisconnectClearsLocallyWhenRemoteRevocationFails() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "access", refreshToken: "refresh", expiresAt: Date().addingTimeInterval(3600), scopes: SIWCOAuthFlow.requiredScopes)
        let store = FakeSIWCCredentialStore(saved: prior)
        let transport = FakeSIWCTransport()
        transport.revocationEndpoint = URL(string: "https://auth.openai.com/revoke")
        transport.revocationError = FakeProviderFailure.offline
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        do { try await flow.disconnect(); XCTFail("Remote failure must be reported") }
        catch SIWCOAuthError.revocationUnconfirmed { }

        XCTAssertNil(store.saved)
        XCTAssertEqual(flow.state, .disconnected)
    }

    func testDisconnectReportsUnconfirmedWhenMetadataHasNoRevocationEndpoint() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "access", refreshToken: "refresh", expiresAt: Date().addingTimeInterval(3600), scopes: SIWCOAuthFlow.requiredScopes)
        let store = FakeSIWCCredentialStore(saved: prior)
        let transport = FakeSIWCTransport()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        do { try await flow.disconnect(); XCTFail("Missing revocation metadata must be reported") }
        catch SIWCOAuthError.revocationUnconfirmed { }

        XCTAssertNil(store.saved)
        XCTAssertEqual(flow.state, .disconnected)
    }

    func testFailedModelRefreshClearsPreviouslyVerifiedChoices() async throws {
        let prior = SIWCCredential(clientID: "issued-client-id", subject: "subject-123", accessToken: "access", refreshToken: "refresh", expiresAt: Date().addingTimeInterval(3600), scopes: SIWCOAuthFlow.requiredScopes)
        let transport = FakeSIWCTransport()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: FakeSIWCCredentialStore(saved: prior), hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")
        _ = try await flow.verify()
        XCTAssertFalse(flow.models.isEmpty)
        transport.modelError = FakeProviderFailure.offline

        do { _ = try await flow.verify(); XCTFail("Offline catalog refresh should fail") }
        catch { }

        XCTAssertTrue(flow.models.isEmpty)
    }

    func testDisconnectRetainsRegistrationAndReconnectsWithoutCreatingANewClient() async throws {
        let store = FakeSIWCCredentialStore()
        let firstTransport = FakeSIWCTransport()
        firstTransport.revocationError = FakeProviderFailure.offline
        let first = SIWCOAuthFlow(transport: firstTransport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")
        _ = try await first.connect()
        do { try await first.disconnect(); XCTFail("Remote revocation failure must be reported") }
        catch SIWCOAuthError.revocationUnconfirmed { }
        XCTAssertNil(store.saved)
        XCTAssertEqual(store.registration?.clientID, "issued-client-id")

        let browser = FakeSIWCBrowser()
        let second = SIWCOAuthFlow(transport: FakeSIWCTransport(), browser: browser, callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")
        _ = try await second.connect()
        let authorization = try XCTUnwrap(URLComponents(url: browser.openedURLs.last!, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (authorization.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["client_id"], "issued-client-id")
        XCTAssertNil(query["agent_name_hint"])
    }

    func testMissingDirectUseGrantRetainsVerifiedSignInButDisablesPlanUse() async throws {
        let transport = FakeSIWCTransport(scopes: "openid profile email offline_access resource.invoke")
        let store = FakeSIWCCredentialStore()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")

        _ = try await flow.connect()

        XCTAssertEqual(store.saved?.subject, "subject-123")
        XCTAssertFalse(flow.planUsageEnabled)
        XCTAssertEqual(flow.state, .connected(subject: "subject-123"))
        XCTAssertTrue(flow.models.isEmpty)
        XCTAssertNil(transport.modelAccessToken)
    }

    func testExplicitEnablePlanUseReportsMissingGrantWithoutLosingIdentity() async throws {
        let identityScopes: Set<String> = ["openid", "profile", "email", "offline_access", "resource.invoke"]
        let transport = FakeSIWCTransport(scopes: identityScopes.sorted().joined(separator: " "))
        let store = FakeSIWCCredentialStore()
        let flow = SIWCOAuthFlow(transport: transport, browser: FakeSIWCBrowser(), callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")
        _ = try await flow.connect()

        do { _ = try await flow.enablePlanUse(); XCTFail("Missing direct-use grant must be reported") }
        catch SIWCOAuthError.requiredScopeMissing { }

        XCTAssertEqual(store.saved?.subject, "subject-123")
        XCTAssertFalse(flow.planUsageEnabled)
        XCTAssertEqual(flow.state, .connected(subject: "subject-123"))
        XCTAssertTrue(flow.models.isEmpty)
    }

    func testExplicitEnablePlanUseRequestsConsentWithIssuedClientID() async throws {
        let transport = FakeSIWCTransport(scopes: "openid profile email offline_access resource.invoke")
        let store = FakeSIWCCredentialStore()
        let browser = FakeSIWCBrowser()
        let flow = SIWCOAuthFlow(transport: transport, browser: browser, callback: FakeSIWCCallback(), identityVerifier: FakeSIWCIdentityVerifier(subject: "subject-123"), secureStore: store, hostID: "urn:uuid:11111111-2222-4333-8444-555555555555", appName: "Session Tracker")
        _ = try await flow.connect()
        transport.scopes = SIWCOAuthFlow.requiredScopes.sorted().joined(separator: " ")

        _ = try await flow.enablePlanUse()

        XCTAssertTrue(flow.planUsageEnabled)
        XCTAssertEqual(transport.exchangedClientIDs, ["issued-client-id", "issued-client-id"])
        let authorization = try XCTUnwrap(URLComponents(url: browser.openedURLs.last!, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (authorization.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["prompt"], "consent")
        XCTAssertNil(query["agent_name_hint"])
    }
}

private final class FakeSIWCBrowser: SIWCBrowserOpening {
    private(set) var openedURLs: [URL] = []
    func open(_ url: URL) async throws { openedURLs.append(url) }
}

private final class FakeSIWCCallback: SIWCLoopbackServing {
    private(set) var uri: URL?
    func start(expectedState: String) async throws -> URL {
        let value = URL(string: "http://127.0.0.1:43127/auth/callback")!; uri = value; self.expectedState = expectedState; return value
    }
    private var expectedState = ""
    var stateOverride: String?
    var clientIDOverride: String?
    private(set) var didStop = false
    func awaitCallback() async throws -> SIWCOAuthCallback {
        SIWCOAuthCallback(redirectURI: uri!, state: stateOverride ?? expectedState, code: "authorization-code", clientID: clientIDOverride ?? "issued-client-id", error: nil)
    }
    func stop() { didStop = true }
}

private final class FakeSIWCIdentityVerifier: SIWCIdentityVerifying {
    let subject: String
    init(subject: String) { self.subject = subject }
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String { subject }
}

private final class FakeSIWCCredentialStore: SIWCCredentialStoring {
    var saved: SIWCCredential?
    var registration: SIWCRegistration?
    init(saved: SIWCCredential? = nil, registration: SIWCRegistration? = nil) {
        self.saved = saved
        self.registration = registration ?? saved.map { SIWCRegistration(clientID: $0.clientID, subject: $0.subject, scopes: $0.scopes, selectedModelSlug: $0.selectedModelSlug) }
    }
    func load() throws -> SIWCCredential? { saved }
    func loadRegistration() throws -> SIWCRegistration? { registration }
    func save(_ credential: SIWCCredential) throws {
        saved = credential
        registration = SIWCRegistration(clientID: credential.clientID, subject: credential.subject, scopes: credential.scopes, selectedModelSlug: credential.selectedModelSlug)
    }
    func delete() throws { saved = nil }
}

private enum FakeProviderFailure: Error { case offline }

private final class FakeSIWCTransport: SIWCOAuthTransporting {
    var scopes = SIWCOAuthFlow.requiredScopes.sorted().joined(separator: " ")
    var refreshResponse: SIWCTokenResponse?
    var models: [SIWCModelRecord] = [SIWCModelRecord(displayName: "Listed", slug: "listed", visibility: "list")]
    var modelAccessToken: String?
    var modelError: Error?
    var revocationEndpoint: URL?
    var revocationError: Error?
    init(scopes: String = SIWCOAuthFlow.requiredScopes.sorted().joined(separator: " ")) { self.scopes = scopes }
    private(set) var exchangedRedirectURIs: [String] = []
    private(set) var exchangedClientIDs: [String] = []
    private(set) var exchangedCodeVerifiers: [String] = []
    private(set) var exchangedCodes: [String] = []
    func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse {
        exchangedCodes.append(code)
        exchangedRedirectURIs.append(redirectURI.absoluteString)
        exchangedClientIDs.append(clientID)
        exchangedCodeVerifiers.append(codeVerifier)
        return SIWCTokenResponse(accessToken: "access-1", refreshToken: "refresh-1", idToken: "opaque-fake-id-token", expiresIn: 3600, clientID: clientID, scope: scopes)
    }
    func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse {
        guard let refreshResponse else { throw FakeProviderFailure.offline }
        return refreshResponse
    }
    func discoverRevocationEndpoint() async throws -> URL? { revocationEndpoint }
    func revoke(_ credential: SIWCCredential, endpoint: URL) async throws { if let revocationError { throw revocationError } }
    func listModels(accessToken: String) async throws -> [SIWCModelRecord] {
        modelAccessToken = accessToken
        if let modelError { throw modelError }
        return models
    }
}

private func fakeSIWCSession(_ handler: @escaping (URLRequest) -> (Int, Data)) -> URLSession {
    FakeSIWCURLProtocol.setHandler(handler)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeSIWCURLProtocol.self]
    return URLSession(configuration: configuration)
}

private final class FakeSIWCURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> (Int, Data))?
    private static var storedRequest: URLRequest?
    private static var storedBody: Data?

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return storedRequest
    }
    static var lastBody: Data? {
        lock.lock(); defer { lock.unlock() }
        return storedBody
    }

    static func setHandler(_ value: ((URLRequest) -> (Int, Data))?) {
        lock.lock(); defer { lock.unlock() }
        handler = value
        storedRequest = nil
        storedBody = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func bodyData(for request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: $0.count) }
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            if data.count > 65_536 { return nil }
        }
        return data
    }

    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.storedRequest = request
        Self.storedBody = Self.bodyData(for: request)
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: SIWCOAuthError.invalidTokenResponse)
            return
        }
        let (statusCode, data) = handler(request)
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: SIWCOAuthError.invalidTokenResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
