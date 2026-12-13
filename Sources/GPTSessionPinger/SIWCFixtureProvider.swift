import Foundation

/// Offline OAuth dependencies used only by the combined app's isolated preview bundle.
@MainActor
enum SIWCFixtureProvider {
    static func makeFlow() -> SIWCOAuthFlow {
        SIWCOAuthFlow(
            transport: SIWCFixtureTransport(),
            browser: SIWCFixtureBrowser(),
            callback: SIWCFixtureCallback(),
            identityVerifier: SIWCFixtureIdentityVerifier(),
            secureStore: SIWCFixtureCredentialStore(),
            hostID: "urn:uuid:11111111-2222-4333-8444-555555555555",
            appName: "Session Tracker Offline Preview"
        )
    }
}

@MainActor
private final class SIWCFixtureBrowser: SIWCBrowserOpening {
    func open(_ url: URL) async throws {
        guard url.scheme == "https", url.host == "auth.openai.com",
              url.path == "/api/accounts/authorize" else {
            throw SIWCOAuthError.invalidConfiguration
        }
    }
}

private final class SIWCFixtureCallback: SIWCLoopbackServing {
    private var state = ""
    private let redirectURI = URL(string: "http://127.0.0.1:43127/auth/callback")!

    func start(expectedState: String) async throws -> URL {
        state = expectedState
        return redirectURI
    }

    func awaitCallback() async throws -> SIWCOAuthCallback {
        SIWCOAuthCallback(
            redirectURI: redirectURI,
            state: state,
            code: "fixture-authorization-code",
            clientID: "fixture-issued-client-id",
            error: nil
        )
    }

    func stop() {}
}

private struct SIWCFixtureIdentityVerifier: SIWCIdentityVerifying {
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String {
        guard idToken == "fixture-id-token", !expectedNonce.isEmpty,
              expectedClientID == "fixture-issued-client-id" else {
            throw SIWCOAuthError.invalidIDToken
        }
        return "fixture-subject"
    }
}

private final class SIWCFixtureCredentialStore: SIWCCredentialStoring {
    private var credential: SIWCCredential?
    private var registration: SIWCRegistration?

    func load() throws -> SIWCCredential? { credential }
    func loadRegistration() throws -> SIWCRegistration? { registration }

    func save(_ credential: SIWCCredential) throws {
        self.credential = credential
        registration = SIWCRegistration(
            clientID: credential.clientID,
            subject: credential.subject,
            scopes: credential.scopes,
            selectedModelSlug: credential.selectedModelSlug
        )
    }

    func delete() throws { credential = nil }
}

private struct SIWCFixtureTransport: SIWCOAuthTransporting {
    private let scopes = SIWCOAuthFlow.requiredScopes.sorted().joined(separator: " ")

    func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse {
        guard code == "fixture-authorization-code",
              redirectURI.host == "127.0.0.1",
              clientID == "fixture-issued-client-id",
              !codeVerifier.isEmpty else {
            throw SIWCOAuthError.invalidTokenResponse
        }
        return SIWCTokenResponse(
            accessToken: "fixture-access-token",
            refreshToken: "fixture-refresh-token",
            idToken: "fixture-id-token",
            expiresIn: 3_600,
            clientID: clientID,
            scope: scopes
        )
    }

    func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse {
        SIWCTokenResponse(
            accessToken: "fixture-refreshed-access-token",
            refreshToken: "fixture-refreshed-refresh-token",
            idToken: nil,
            expiresIn: 3_600,
            clientID: credential.clientID,
            scope: scopes
        )
    }

    func discoverRevocationEndpoint() async throws -> URL? {
        URL(string: "https://auth.openai.com/oauth/revoke")
    }

    func revoke(_ credential: SIWCCredential, endpoint: URL) async throws {
        guard endpoint.host == "auth.openai.com" else { throw SIWCOAuthError.revocationUnconfirmed }
    }

    func listModels(accessToken: String) async throws -> [SIWCModelRecord] {
        guard accessToken.hasPrefix("fixture-") else { throw SIWCOAuthError.invalidTokenResponse }
        return [
            SIWCModelRecord(displayName: "GPT-5.1", slug: "fixture-model", visibility: "list"),
            SIWCModelRecord(displayName: "GPT-5.1 Fast", slug: "fixture-model-fast", visibility: "list"),
            SIWCModelRecord(displayName: "Internal", slug: "fixture-hidden-model", visibility: "private")
        ]
    }
}
