import AppKit
import Foundation
import Network
import Security
import CryptoKit
import Combine

struct SIWCCredential: Codable, Equatable {
    var clientID: String
    var subject: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scopes: Set<String>
    var selectedModelSlug: String? = nil
}

struct SIWCRegistration: Codable, Equatable {
    var clientID: String
    var subject: String
    var scopes: Set<String>
    var selectedModelSlug: String?
}

struct SIWCTokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    let expiresIn: TimeInterval
    let clientID: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
        case expiresIn = "expires_in", clientID = "client_id", scope
    }
}

struct SIWCModel: Equatable, Identifiable {
    var displayName: String
    var slug: String
    var id: String { slug }

    static func parseCatalogJSON(_ data: Data) throws -> [SIWCModel] {
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = document["models"] as? [[String: Any]] else {
            throw SIWCOAuthError.invalidTokenResponse
        }
        return rows.compactMap { row in
            guard row["visibility"] as? String == "list",
                  let slug = row["slug"] as? String, !slug.isEmpty,
                  let displayName = row["display_name"] as? String, !displayName.isEmpty else { return nil }
            return SIWCModel(displayName: displayName, slug: slug)
        }
    }
}

struct SIWCModelRecord: Equatable {
    var displayName: String
    var slug: String
    var visibility: String
}

struct SIWCOAuthCallback {
    let redirectURI: URL
    let state: String
    let code: String?
    let clientID: String?
    let error: String?
}

enum SIWCOAuthError: Error, LocalizedError {
    case invalidConfiguration, callbackStateMismatch, authorizationDenied(String), missingCode
    case missingIssuedClientID, identityMismatch, requiredScopeMissing, modelNotSelected, invalidTokenResponse
    case invalidIDToken, refreshTokenMissing, noCredential, transport(String), revocationUnconfirmed

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "The sign-in callback could not be configured."
        case .callbackStateMismatch: return "The sign-in response did not match this attempt. Please reconnect."
        case .authorizationDenied(let reason): return "Sign-in was not completed: \(reason)."
        case .missingCode: return "The sign-in response did not contain an authorization code."
        case .missingIssuedClientID: return "OpenAI did not return a registered client ID. Please try again."
        case .identityMismatch: return "This sign-in belongs to a different ChatGPT account. Existing credentials were kept."
        case .requiredScopeMissing: return "The account did not grant direct ChatGPT plan use."
        case .modelNotSelected: return "Choose a model from the ChatGPT plan model catalog before scheduling pings."
        case .invalidTokenResponse: return "The sign-in response was incomplete."
        case .invalidIDToken: return "The account identity could not be verified."
        case .refreshTokenMissing: return "OpenAI did not return a rotating refresh token."
        case .noCredential: return "No ChatGPT plan connection is stored."
        case .transport(let detail): return detail
        case .revocationUnconfirmed: return "Connection cleared locally; remote revocation could not be confirmed."
        }
    }
}

@MainActor protocol SIWCBrowserOpening: AnyObject { func open(_ url: URL) async throws }
protocol SIWCLoopbackServing: AnyObject { func start(expectedState: String) async throws -> URL; func awaitCallback() async throws -> SIWCOAuthCallback; func stop() }
protocol SIWCIdentityVerifying {
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String
}
protocol SIWCCredentialStoring: AnyObject {
    func load() throws -> SIWCCredential?
    func loadRegistration() throws -> SIWCRegistration?
    func save(_ credential: SIWCCredential) throws
    func delete() throws
}
protocol SIWCOAuthTransporting {
    func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse
    func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse
    func discoverRevocationEndpoint() async throws -> URL?
    func revoke(_ credential: SIWCCredential, endpoint: URL) async throws
    func listModels(accessToken: String) async throws -> [SIWCModelRecord]
}

enum SIWCConnectionState: Equatable {
    case disconnected, connecting, connected(subject: String), verifying, reconnecting, disconnecting, error(String)
}

struct SIWCConnectionResult { let state: SIWCConnectionState }

@MainActor final class SIWCOAuthFlow: ObservableObject {
    static let shared = SIWCOAuthFlow()

    nonisolated static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    nonisolated static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    nonisolated static let resource = "https://api.openai.com/v1"
    nonisolated static let requiredScopes: Set<String> = ["openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"]
    nonisolated static let identityScopes: Set<String> = ["openid", "profile", "email", "offline_access"]

    @Published private(set) var state: SIWCConnectionState = .disconnected
    @Published private(set) var models: [SIWCModel] = []
    @Published private(set) var planUsageEnabled = false
    @Published private(set) var selectedModelSlug: String?
    private let transport: SIWCOAuthTransporting
    private let responsesTransport: SIWCResponsesTransporting
    private let browser: SIWCBrowserOpening
    private let callback: SIWCLoopbackServing
    private let identityVerifier: SIWCIdentityVerifying
    private let secureStore: SIWCCredentialStoring
    private let hostID: String
    private let appName: String

    init(transport: SIWCOAuthTransporting = SIWCHTTPTransport(), browser: SIWCBrowserOpening? = nil, callback: SIWCLoopbackServing = SIWCLoopbackServer(), identityVerifier: SIWCIdentityVerifying = SIWCOIDCVerifier(), secureStore: SIWCCredentialStoring = SIWCKeychainStore(), hostID: String = SIWCHostIdentity.value, appName: String = "Session Tracker", responsesTransport: SIWCResponsesTransporting = SIWCResponsesHTTPTransport()) {
        self.transport = transport; self.responsesTransport = responsesTransport; self.browser = browser ?? SIWCSystemBrowser(); self.callback = callback
        self.identityVerifier = identityVerifier; self.secureStore = secureStore
        self.hostID = hostID; self.appName = appName
        if let credential = try? secureStore.load() {
            state = .connected(subject: credential.subject)
            planUsageEnabled = credential.scopes.contains("chatgpt.tokens.use.direct")
            selectedModelSlug = credential.selectedModelSlug
        } else if let registration = try? secureStore.loadRegistration() {
            selectedModelSlug = registration.selectedModelSlug
        }
    }

    func connect() async throws -> SIWCConnectionResult {
        try await authorize(reconnecting: secureStore.loadRegistration() != nil)
    }
    func reconnect() async throws -> SIWCConnectionResult {
        guard try secureStore.loadRegistration() != nil || secureStore.load() != nil else { throw SIWCOAuthError.noCredential }
        return try await authorize(reconnecting: true)
    }
    func enablePlanUse() async throws -> SIWCConnectionResult {
        guard try secureStore.loadRegistration() != nil || secureStore.load() != nil else { throw SIWCOAuthError.noCredential }
        return try await authorize(reconnecting: true, requestConsent: true)
    }

    private func authorize(reconnecting: Bool, requestConsent: Bool = false) async throws -> SIWCConnectionResult {
        defer { callback.stop() }
        let prior = try secureStore.load()
        let savedRegistration = try secureStore.loadRegistration()
        let priorRegistration = prior.map { SIWCRegistration(clientID: $0.clientID, subject: $0.subject, scopes: $0.scopes, selectedModelSlug: $0.selectedModelSlug) } ?? savedRegistration
        if reconnecting && priorRegistration == nil { throw SIWCOAuthError.noCredential }
        state = reconnecting ? .reconnecting : .connecting
        do {
            let verifier = try Self.randomURLSafe(count: 48), stateValue = try Self.randomURLSafe(count: 32), nonce = try Self.randomURLSafe(count: 32)
            let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            let redirect = try await callback.start(expectedState: stateValue)
            guard redirect.scheme == "http", redirect.host == "127.0.0.1", redirect.path == "/auth/callback", redirect.port != nil else { throw SIWCOAuthError.invalidConfiguration }
            let issuedID = priorRegistration?.clientID
            let requestedScopes = (!reconnecting || requestConsent || priorRegistration?.scopes.contains("chatgpt.tokens.use.direct") == true) ? Self.requiredScopes : Self.identityScopes
            var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
            var queryItems: [URLQueryItem] = [
                .init(name: "client_id", value: issuedID ?? "dynamic_agent_client"), .init(name: "redirect_uri", value: redirect.absoluteString),
                .init(name: "response_type", value: "code"), .init(name: "scope", value: requestedScopes.sorted().joined(separator: " ")),
                .init(name: "resource", value: Self.resource), .init(name: "state", value: stateValue), .init(name: "nonce", value: nonce),
                .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
                .init(name: "ext_agent_host_id", value: hostID)
            ]
            if issuedID == nil { queryItems.append(.init(name: "agent_name_hint", value: appName)) }
            if requestConsent { queryItems.append(.init(name: "prompt", value: "consent")) }
            components.queryItems = queryItems
            guard let url = components.url else { throw SIWCOAuthError.invalidConfiguration }
            async let received = callback.awaitCallback()
            try await browser.open(url)
            let response = try await received
            guard response.redirectURI.absoluteString == redirect.absoluteString, response.state == stateValue else { throw SIWCOAuthError.callbackStateMismatch }
            if let error = response.error { throw SIWCOAuthError.authorizationDenied(error) }
            guard let code = response.code, !code.isEmpty else { throw SIWCOAuthError.missingCode }
            let clientID = response.clientID ?? issuedID
            guard let clientID, !clientID.isEmpty, clientID != "dynamic_agent_client" else { throw SIWCOAuthError.missingIssuedClientID }
            if let priorRegistration, clientID != priorRegistration.clientID { throw SIWCOAuthError.identityMismatch }
            let token = try await transport.exchangeCode(code, redirectURI: redirect, codeVerifier: verifier, clientID: clientID)
            guard let idToken = token.idToken, !idToken.isEmpty else { throw SIWCOAuthError.invalidTokenResponse }
            let subject = try await identityVerifier.verifiedSubject(idToken: idToken, expectedNonce: nonce, expectedClientID: clientID)
            if let priorRegistration, subject != priorRegistration.subject { throw SIWCOAuthError.identityMismatch }
            let scopes = Set((token.scope ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
            guard let refresh = token.refreshToken, !refresh.isEmpty, !token.accessToken.isEmpty else { throw SIWCOAuthError.invalidTokenResponse }
            let planUseGranted = scopes.contains("chatgpt.tokens.use.direct")
            let credential = SIWCCredential(clientID: clientID, subject: subject, accessToken: token.accessToken, refreshToken: refresh, expiresAt: Date().addingTimeInterval(token.expiresIn), scopes: scopes, selectedModelSlug: planUseGranted ? priorRegistration?.selectedModelSlug : nil)
            try secureStore.save(credential)
            planUsageEnabled = planUseGranted
            selectedModelSlug = credential.selectedModelSlug
            models = []
            state = .connected(subject: subject)
            if requestConsent && !planUseGranted { throw SIWCOAuthError.requiredScopeMissing }
            return SIWCConnectionResult(state: state)
        } catch {
            planUsageEnabled = prior?.scopes.contains("chatgpt.tokens.use.direct") ?? false
            selectedModelSlug = prior?.selectedModelSlug
            state = prior.map { .connected(subject: $0.subject) } ?? .error(error.localizedDescription)
            throw error
        }
    }

    func verify() async throws -> SIWCCredential {
        guard var credential = try secureStore.load() else { throw SIWCOAuthError.noCredential }
        state = .verifying
        models = []
        do {
            if credential.expiresAt <= Date().addingTimeInterval(60) {
                let token = try await transport.refresh(credential)
                if let refreshedClientID = token.clientID, refreshedClientID != credential.clientID { throw SIWCOAuthError.identityMismatch }
                if let refreshedScope = token.scope {
                    credential.scopes = Set(refreshedScope.split(whereSeparator: \.isWhitespace).map(String.init))
                }
                guard !token.accessToken.isEmpty else { throw SIWCOAuthError.refreshTokenMissing }
                credential.accessToken = token.accessToken
                if let refresh = token.refreshToken, !refresh.isEmpty { credential.refreshToken = refresh }
                credential.expiresAt = Date().addingTimeInterval(token.expiresIn)
                if !credential.scopes.contains("chatgpt.tokens.use.direct") { credential.selectedModelSlug = nil }
                try secureStore.save(credential)
            }
            planUsageEnabled = credential.scopes.contains("chatgpt.tokens.use.direct")
            if planUsageEnabled {
                let records = try await transport.listModels(accessToken: credential.accessToken)
                models = records.filter { $0.visibility == "list" }.map { SIWCModel(displayName: $0.displayName, slug: $0.slug) }
                if let selected = credential.selectedModelSlug, !models.contains(where: { $0.slug == selected }) {
                    credential.selectedModelSlug = nil
                    try secureStore.save(credential)
                }
            } else {
                models = []
                credential.selectedModelSlug = nil
                try secureStore.save(credential)
            }
            selectedModelSlug = credential.selectedModelSlug
            state = .connected(subject: credential.subject)
            return credential
        } catch {
            state = .connected(subject: credential.subject)
            throw error
        }
    }

    func selectModel(slug: String) throws {
        guard planUsageEnabled, models.contains(where: { $0.slug == slug }), var credential = try secureStore.load() else {
            throw SIWCOAuthError.invalidTokenResponse
        }
        credential.selectedModelSlug = slug
        try secureStore.save(credential)
        selectedModelSlug = slug
    }

    /// Send one direct Responses request using only the credential registered
    /// through this app's Sign in with ChatGPT flow. This deliberately does not
    /// refresh the model catalog or query account/rate-limit endpoints.
    func sendScheduledPing(message: String) async throws -> SIWCResponsesOutcome {
        guard var credential = try secureStore.load() else { throw SIWCOAuthError.noCredential }
        guard let registration = try secureStore.loadRegistration(),
              registration.clientID == credential.clientID,
              registration.subject == credential.subject else {
            throw SIWCOAuthError.identityMismatch
        }
        guard credential.scopes.contains("chatgpt.tokens.use.direct") else {
            throw SIWCOAuthError.requiredScopeMissing
        }
        guard let selectedModel = credential.selectedModelSlug, !selectedModel.isEmpty else {
            throw SIWCOAuthError.modelNotSelected
        }
        if credential.expiresAt <= Date().addingTimeInterval(60) {
            let refreshed = try await transport.refresh(credential)
            if let clientID = refreshed.clientID, clientID != credential.clientID {
                throw SIWCOAuthError.identityMismatch
            }
            if let scope = refreshed.scope {
                credential.scopes = Set(scope.split(whereSeparator: \.isWhitespace).map(String.init))
            }
            guard !refreshed.accessToken.isEmpty else { throw SIWCOAuthError.refreshTokenMissing }
            credential.accessToken = refreshed.accessToken
            if let refreshToken = refreshed.refreshToken, !refreshToken.isEmpty {
                credential.refreshToken = refreshToken
            }
            credential.expiresAt = Date().addingTimeInterval(refreshed.expiresIn)
            if !credential.scopes.contains("chatgpt.tokens.use.direct") {
                credential.selectedModelSlug = nil
                try secureStore.save(credential)
                planUsageEnabled = false
                selectedModelSlug = nil
                throw SIWCOAuthError.requiredScopeMissing
            }
            try secureStore.save(credential)
        }
        return try await responsesTransport.send(
            accessToken: credential.accessToken,
            model: selectedModel,
            message: message
        )
    }

    func disconnect() async throws {
        state = .disconnecting
        let prior = try secureStore.load()
        try secureStore.delete()
        state = .disconnected
        models = []
        planUsageEnabled = false
        selectedModelSlug = nil
        guard let prior else { return }
        do {
            guard let endpoint = try await transport.discoverRevocationEndpoint() else { throw SIWCOAuthError.revocationUnconfirmed }
            try await transport.revoke(prior, endpoint: endpoint)
        } catch { throw SIWCOAuthError.revocationUnconfirmed }
    }

    private static func randomURLSafe(count: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw SIWCOAuthError.invalidConfiguration }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func base64URL(_ data: Data) -> String { data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}

private enum SIWCHostIdentity {
    static let value: String = {
        let key = "com.proxsyi.sessiontracker.siwc.ext_agent_host_id"
        if let existing = UserDefaults.standard.string(forKey: key), existing.hasPrefix("urn:uuid:"),
           UUID(uuidString: String(existing.dropFirst("urn:uuid:".count))) != nil { return existing }
        let created = "urn:uuid:" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: key)
        return created
    }()
}

@MainActor private final class SIWCSystemBrowser: SIWCBrowserOpening {
    func open(_ url: URL) async throws { guard NSWorkspace.shared.open(url) else { throw SIWCOAuthError.transport("Could not open the system browser.") } }
}

private final class SIWCLoopbackServer: SIWCLoopbackServing {
    private var listener: NWListener?
    private var redirectURI: URL?
    private var expectedState = ""
    private var callbackContinuation: CheckedContinuation<SIWCOAuthCallback, Error>?
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var pendingCallback: SIWCOAuthCallback?

    func start(expectedState: String) async throws -> URL {
        self.expectedState = expectedState
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.receive(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            startContinuation = continuation
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)/auth/callback") else {
                        self.failStart(SIWCOAuthError.invalidConfiguration); return
                    }
                    self.redirectURI = url
                    let ready = self.startContinuation; self.startContinuation = nil
                    ready?.resume(returning: url)
                case .failed(let error):
                    if self.startContinuation != nil { self.failStart(error) } else { self.finish(.failure(error)) }
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func awaitCallback() async throws -> SIWCOAuthCallback {
        if let pendingCallback { self.pendingCallback = nil; return pendingCallback }
        return try await withCheckedThrowingContinuation { callbackContinuation = $0 }
    }

    func stop() {
        listener?.cancel(); listener = nil; redirectURI = nil
        if let startContinuation { self.startContinuation = nil; startContinuation.resume(throwing: SIWCOAuthError.invalidConfiguration) }
        if let callbackContinuation { self.callbackContinuation = nil; callbackContinuation.resume(throwing: SIWCOAuthError.invalidConfiguration) }
    }

    private func failStart(_ error: Error) {
        listener?.cancel(); listener = nil
        if let startContinuation { self.startContinuation = nil; startContinuation.resume(throwing: error) }
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            guard let self else { connection.cancel(); return }
            if let error { self.finish(.failure(error)); connection.cancel(); return }
            guard let data, let request = String(data: data, encoding: .utf8), let line = request.components(separatedBy: "\r\n").first,
                  let target = line.split(separator: " ").dropFirst().first,
                  let components = URLComponents(string: "http://127.0.0.1" + target), components.path == "/auth/callback",
                  let redirectURI = self.redirectURI else {
                self.finish(.failure(SIWCOAuthError.invalidConfiguration)); connection.cancel(); return
            }
            let values = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
            let received = SIWCOAuthCallback(redirectURI: redirectURI, state: values["state"] ?? "", code: values["code"], clientID: values["client_id"], error: values["error"])
            let html = received.state == self.expectedState ? "Sign-in received. You may return to Session Tracker." : "Sign-in could not be verified."
            let body = Data("<html><body>\(html)</body></html>".utf8)
            let header = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            connection.send(content: header + body, completion: .contentProcessed { _ in connection.cancel() })
            self.finish(.success(received))
        }
    }

    private func finish(_ result: Result<SIWCOAuthCallback, Error>) {
        if let callbackContinuation { self.callbackContinuation = nil; callbackContinuation.resume(with: result) }
        else if case .success(let value) = result { pendingCallback = value }
        listener?.cancel(); listener = nil
    }
}

enum SIWCKeychainService {
    static func serviceName(bundleIdentifier: String?) -> String {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return "com.proxsyi.sessiontracker.siwc"
        }
        if bundleIdentifier == "com.proxsyi.sessiontracker" {
            return "com.proxsyi.sessiontracker.siwc"
        }
        return "\(bundleIdentifier).siwc"
    }
}

private final class SIWCKeychainStore: SIWCCredentialStoring {
    private let service: String

    init(bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        service = SIWCKeychainService.serviceName(bundleIdentifier: bundleIdentifier)
    }
    func load() throws -> SIWCCredential? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "credential", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }; guard status == errSecSuccess, let data = item as? Data else { throw SIWCOAuthError.invalidTokenResponse }
        return try JSONDecoder().decode(SIWCCredential.self, from: data)
    }
    func loadRegistration() throws -> SIWCRegistration? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "registration", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }; guard status == errSecSuccess, let data = item as? Data else { throw SIWCOAuthError.invalidTokenResponse }
        return try JSONDecoder().decode(SIWCRegistration.self, from: data)
    }
    func save(_ credential: SIWCCredential) throws {
        let registration = SIWCRegistration(clientID: credential.clientID, subject: credential.subject, scopes: credential.scopes, selectedModelSlug: credential.selectedModelSlug)
        try saveRegistration(registration)
        try saveData(JSONEncoder().encode(credential), account: "credential")
    }
    private func saveRegistration(_ registration: SIWCRegistration) throws {
        try saveData(JSONEncoder().encode(registration), account: "registration")
    }
    private func saveData(_ data: Data, account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query; insert[kSecValueData as String] = data; insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw SIWCOAuthError.invalidTokenResponse }
        } else if status != errSecSuccess { throw SIWCOAuthError.invalidTokenResponse }
    }
    func delete() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "credential"]
        let status = SecItemDelete(query as CFDictionary); guard status == errSecSuccess || status == errSecItemNotFound else { throw SIWCOAuthError.invalidTokenResponse }
    }
}

final class SIWCHTTPTransport: SIWCOAuthTransporting {
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse {
        try await post(["grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI.absoluteString, "code_verifier": codeVerifier, "client_id": clientID, "resource": SIWCOAuthFlow.resource])
    }
    func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse {
        try await post(["grant_type": "refresh_token", "refresh_token": credential.refreshToken, "client_id": credential.clientID, "resource": SIWCOAuthFlow.resource])
    }
    private func post(_ fields: [String: String]) async throws -> SIWCTokenResponse {
        var request = URLRequest(url: SIWCOAuthFlow.tokenURL); request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(fields)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw SIWCOAuthError.transport("OpenAI token service returned an unsuccessful response.") }
        do { return try JSONDecoder().decode(SIWCTokenResponse.self, from: data) } catch { throw SIWCOAuthError.invalidTokenResponse }
    }
    private static func formBody(_ fields: [String: String]) -> Data? {
        var components = URLComponents()
        components.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.percentEncodedQuery?.replacingOccurrences(of: "%20", with: "+").data(using: .utf8)
    }
    func discoverRevocationEndpoint() async throws -> URL? {
        let url = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let endpoint = object["revocation_endpoint"] as? String,
              let parsed = URL(string: endpoint), parsed.scheme == "https", parsed.host == "auth.openai.com" else { return nil }
        return parsed
    }
    func revoke(_ credential: SIWCCredential, endpoint: URL) async throws {
        var request = URLRequest(url: endpoint); request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formBody(["token": credential.refreshToken, "token_type_hint": "refresh_token", "client_id": credential.clientID])
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw SIWCOAuthError.revocationUnconfirmed }
    }
    func listModels(accessToken: String) async throws -> [SIWCModelRecord] {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SIWCOAuthError.transport("Could not verify the ChatGPT plan connection.")
        }
        return try SIWCModel.parseCatalogJSON(data).map {
            SIWCModelRecord(displayName: $0.displayName, slug: $0.slug, visibility: "list")
        }
    }
}

private struct SIWCOIDCVerifier: SIWCIdentityVerifying {
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String {
        let parts = idToken.split(separator: "."); guard parts.count == 3, let headerData = Self.decode(parts[0]), let payloadData = Self.decode(parts[1]), let signature = Self.decode(parts[2]),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any], let kid = header["kid"] as? String,
              let algorithm = header["alg"] as? String, let claims = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else { throw SIWCOAuthError.invalidIDToken }
        guard algorithm == "RS256" else { throw SIWCOAuthError.invalidIDToken }
        let (jwksData, jwksResponse) = try await URLSession.shared.data(from: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        guard let jwksHTTP = jwksResponse as? HTTPURLResponse, (200..<300).contains(jwksHTTP.statusCode),
              let jwks = try? JSONSerialization.jsonObject(with: jwksData) as? [String: Any], let keys = jwks["keys"] as? [[String: Any]],
              let key = keys.first(where: { $0["kid"] as? String == kid && $0["kty"] as? String == "RSA" && ($0["use"] as? String == nil || $0["use"] as? String == "sig") && ($0["alg"] as? String == nil || $0["alg"] as? String == "RS256") }),
              let modulus = key["n"] as? String, let exponent = key["e"] as? String,
              let n = Self.decodeURL(modulus), n.count >= 256, let e = Self.decodeURL(exponent) else { throw SIWCOAuthError.invalidIDToken }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic, kSecAttrKeySizeInBits: n.count * 8]
        var error: Unmanaged<CFError>?
        guard let publicKey = SecKeyCreateWithData(Self.rsaDER(modulus: n, exponent: e) as CFData, attributes as CFDictionary, &error) else { throw SIWCOAuthError.invalidIDToken }
        let secAlgorithm: SecKeyAlgorithm = .rsaSignatureMessagePKCS1v15SHA256
        guard SecKeyVerifySignature(publicKey, secAlgorithm, Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, &error),
              claims["iss"] as? String == "https://auth.openai.com", claims["nonce"] as? String == expectedNonce,
              ((claims["aud"] as? String == expectedClientID) || ((claims["aud"] as? [String])?.contains(expectedClientID) == true)),
              let expiry = claims["exp"] as? TimeInterval, expiry > Date().timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw SIWCOAuthError.invalidIDToken }
        return subject
    }
    private static func decode(_ value: Substring) -> Data? { decodeURL(String(value)) }
    private static func decodeURL(_ value: String) -> Data? {
        var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text.append("=") }; return Data(base64Encoded: text)
    }
    private static func rsaDER(modulus: Data, exponent: Data) -> Data {
        func integer(_ data: Data) -> Data { var bytes = Data([0x02]); var value = data; if value.first.map({ $0 & 0x80 != 0 }) == true { value.insert(0, at: 0) }; bytes.append(length(value.count)); bytes.append(value); return bytes }
        let body = integer(modulus) + integer(exponent); var sequence = Data([0x30]); sequence.append(length(body.count)); sequence.append(body)
        return sequence
    }
    private static func length(_ count: Int) -> Data {
        if count < 128 { return Data([UInt8(count)]) }; var value = count.bigEndian; let bytes = withUnsafeBytes(of: &value) { Data($0) }.drop { $0 == 0 }
        return Data([0x80 | UInt8(bytes.count)]) + bytes
    }
}
