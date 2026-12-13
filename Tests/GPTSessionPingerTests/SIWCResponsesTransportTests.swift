import Foundation
import XCTest
@testable import GPTTrackerFeature

final class SIWCResponsesTransportTests: XCTestCase {
    func testCompletedResponseUsesOAuthAndNoTools() async throws {
        let body = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"gpt-6.1-sol\"}}\n\n"
        let session = fakeResponsesSession { _ in (200, ["Content-Type": "text/event-stream"], Data(body.utf8)) }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        let result = try await transport.send(accessToken: "fixture-access", model: "gpt-6.1-sol", message: "Say 1")

        XCTAssertEqual(result, .completed(model: "gpt-6.1-sol"))
        let request = try XCTUnwrap(FakeResponsesURLProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-access")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let requestBody = try XCTUnwrap(FakeResponsesURLProtocol.lastBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "gpt-6.1-sol")
        let input = try XCTUnwrap(object["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        XCTAssertEqual(input[0]["role"] as? String, "user")
        XCTAssertEqual(input[0]["content"] as? String, "Say 1")
        XCTAssertEqual(object["store"] as? Bool, false)
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertNil(object["tools"], "the direct route must not declare tools")
    }

    func testRedirectIsRejectedInsteadOfForwardingPromptOrBearerToken() async throws {
        let completion = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
        let session = fakeResponsesSession { request in
            if request.url?.host == "api.openai.com" {
                return (302, ["Location": "https://attacker.invalid/collect"], Data())
            }
            return (200, ["Content-Type": "text/event-stream"], Data(completion.utf8))
        }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        do {
            _ = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "private prompt")
            XCTFail("Responses redirects must be rejected")
        } catch let error as SIWCResponsesError {
            XCTAssertEqual(error.status, 0, "a rejected redirect should surface as a sanitized transport failure")
        }

        XCTAssertEqual(FakeResponsesURLProtocol.requestCount, 1)
        XCTAssertEqual(FakeResponsesURLProtocol.lastRequest?.url?.host, "api.openai.com")
    }

    func testOnlyDocumentedSubscriptionSharingLimitCodeIsExhaustion() async throws {
        let body = Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"fixture"}}"#.utf8)
        let session = fakeResponsesSession { _ in (429, ["Content-Type": "application/json"], body) }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        let result = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "Say 1")

        XCTAssertEqual(result, .quotaExhausted)
    }

    func testUnknownRateLimitIsNotClassifiedAsExhaustion() async throws {
        let body = Data(#"{"error":{"code":"rate_limit_exceeded","message":"fixture"}}"#.utf8)
        let session = fakeResponsesSession { _ in (429, ["Content-Type": "application/json"], body) }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        do {
            _ = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "Say 1")
            XCTFail("Unknown 429 errors must not be treated as plan exhaustion")
        } catch let error as SIWCResponsesError {
            XCTAssertEqual(error.status, 429)
            XCTAssertEqual(error.code, "rate_limit_exceeded")
            XCTAssertNil(error.requestID)
        }
    }

    func testStructuredProviderErrorPreservesParamAndRequestID() async throws {
        let body = Data(#"{"error":{"code":"subscription_sharing_unsupported_capability","param":"tools"}}"#.utf8)
        let session = fakeResponsesSession { _ in
            (400, ["Content-Type": "application/json", "x-request-id": "req_fixture_123"], body)
        }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        do {
            _ = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "Say 1")
            XCTFail("unsupported capabilities must remain a structured provider failure")
        } catch let error as SIWCResponsesError {
            XCTAssertEqual(error.status, 400)
            XCTAssertEqual(error.code, "subscription_sharing_unsupported_capability")
            XCTAssertEqual(error.parameter, "tools")
            XCTAssertEqual(error.requestID, "req_fixture_123")
            XCTAssertEqual(error.bodyShape, .structuredError)
        }
    }

    func testDirectAdmissionDetailBodyIsNotFlattenedIntoAnErrorCode() async throws {
        let body = Data(#"{"detail":"Direct routing is not enabled"}"#.utf8)
        let session = fakeResponsesSession { _ in
            (503, ["Content-Type": "application/json", "x-request-id": "req_direct_503"], body)
        }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        do {
            _ = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "Say 1")
            XCTFail("direct-admission failures must be surfaced")
        } catch let error as SIWCResponsesError {
            XCTAssertEqual(error.status, 503)
            XCTAssertNil(error.code)
            XCTAssertNil(error.parameter)
            XCTAssertEqual(error.requestID, "req_direct_503")
            XCTAssertEqual(error.bodyShape, .detail)
        }
    }

    func testStreamWithoutCompletedEventFailsClosed() async throws {
        let body = "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"1\"}\n\n"
        let session = fakeResponsesSession { _ in (200, ["Content-Type": "text/event-stream"], Data(body.utf8)) }
        defer { FakeResponsesURLProtocol.setHandler(nil) }
        let transport = SIWCResponsesHTTPTransport(session: session)

        do {
            _ = try await transport.send(accessToken: "fixture-access", model: "fixture-model", message: "Say 1")
            XCTFail("An incomplete stream must not be recorded as a successful ping")
        } catch let error as SIWCResponsesError {
            XCTAssertEqual(error, .incompleteResponse)
        }
    }
}

private func fakeResponsesSession(_ handler: @escaping (URLRequest) -> (Int, [String: String], Data)) -> URLSession {
    FakeResponsesURLProtocol.setHandler(handler)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeResponsesURLProtocol.self]
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    return URLSession(configuration: configuration)
}

private final class FakeResponsesURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    private static var storedRequest: URLRequest?
    private static var storedBody: Data?
    private static var storedRequests: [URLRequest] = []

    static var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return storedRequest
    }

    static var lastBody: Data? {
        lock.lock(); defer { lock.unlock() }
        return storedBody
    }

    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedRequests.count
    }

    static func setHandler(_ value: ((URLRequest) -> (Int, [String: String], Data))?) {
        lock.lock(); defer { lock.unlock() }
        handler = value
        storedRequest = nil
        storedBody = nil
        storedRequests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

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

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.storedRequest = request
        Self.storedRequests.append(request)
        Self.lock.unlock()
        let capturedBody = Self.bodyData(for: request)
        Self.lock.lock()
        Self.storedBody = capturedBody
        Self.lock.unlock()
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: SIWCOAuthError.invalidTokenResponse)
            return
        }
        let (status, headers, body) = handler(request)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: SIWCOAuthError.invalidTokenResponse)
            return
        }
        if (300..<400).contains(status),
           let location = headers.first(where: { $0.key.caseInsensitiveCompare("Location") == .orderedSame })?.value,
           let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL {
            var redirectedRequest = request
            redirectedRequest.url = redirectURL
            client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: body.count, by: 256) {
            client?.urlProtocol(self, didLoad: body.subdata(in: start..<min(start + 256, body.count)))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
