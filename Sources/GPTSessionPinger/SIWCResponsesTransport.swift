import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum SIWCResponsesOutcome: Equatable {
    case completed(model: String)
    case quotaExhausted
}

enum SIWCResponsesBodyShape: Equatable {
    case structuredError
    case detail
    case unknown
}

enum SIWCResponsesError: Error, LocalizedError, Equatable {
    case invalidRequest
    case responseTooLarge
    case incompleteResponse
    case providerFailure(status: Int, code: String?, parameter: String?, bodyShape: SIWCResponsesBodyShape, requestID: String?)

    var status: Int? {
        guard case .providerFailure(let status, _, _, _, _) = self else { return nil }
        return status
    }

    var code: String? {
        guard case .providerFailure(_, let code, _, _, _) = self else { return nil }
        return code
    }

    var parameter: String? {
        guard case .providerFailure(_, _, let parameter, _, _) = self else { return nil }
        return parameter
    }

    var bodyShape: SIWCResponsesBodyShape? {
        guard case .providerFailure(_, _, _, let bodyShape, _) = self else { return nil }
        return bodyShape
    }

    var requestID: String? {
        guard case .providerFailure(_, _, _, _, let requestID) = self else { return nil }
        return requestID
    }

    var errorDescription: String? {
        switch self {
        case .invalidRequest:
            return "The ChatGPT plan request is invalid."
        case .responseTooLarge:
            return "The ChatGPT plan response exceeded the safe size limit."
        case .incompleteResponse:
            return "ChatGPT did not complete the plan request. It was not retried."
        case .providerFailure(let status, let code, let parameter, let bodyShape, _):
            let fields = [code, parameter].compactMap { $0 }.joined(separator: " · ")
            let suffix = fields.isEmpty ? "" : " · \(fields)"
            let shape = bodyShape == .detail ? " · provider detail" : ""
            return "ChatGPT plan request failed (HTTP \(status)\(suffix)\(shape))."
        }
    }
}

protocol SIWCResponsesTransporting {
    func send(accessToken: String, model: String, message: String) async throws -> SIWCResponsesOutcome
}

final class SIWCResponsesHTTPTransport: SIWCResponsesTransporting {
    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    static let maximumResponseBytes = 1_048_576
    static let maximumLineBytes = 65_536
    static let maximumTokenBytes = 8_192
    static let maximumModelBytes = 256
    static let maximumMessageBytes = 16_384
    static let exhaustedCode = "subscription_sharing_usage_limit_exceeded"

    private struct RequestBody: Encodable {
        let model: String
        let input: [InputMessage]
        let store = false
        let stream = true

        init(model: String, message: String) {
            self.model = model
            self.input = [InputMessage(role: "user", content: message)]
        }
    }

    private struct InputMessage: Encodable {
        let role: String
        let content: String
    }

    private struct ProviderErrorDetails {
        let code: String?
        let parameter: String?
        let bodyShape: SIWCResponsesBodyShape
    }

    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func send(accessToken: String, model: String, message: String) async throws -> SIWCResponsesOutcome {
        guard !accessToken.isEmpty, accessToken.utf8.count <= Self.maximumTokenBytes,
              !model.isEmpty, model.utf8.count <= Self.maximumModelBytes,
              !message.isEmpty, message.utf8.count <= Self.maximumMessageBytes else {
            throw SIWCResponsesError.invalidRequest
        }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(RequestBody(model: model, message: message))

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: SIWCRejectRedirects())
        } catch {
            throw SIWCResponsesError.providerFailure(status: 0, code: nil, parameter: nil, bodyShape: .unknown, requestID: nil)
        }
        guard let http = response as? HTTPURLResponse else {
            throw SIWCResponsesError.providerFailure(status: 0, code: nil, parameter: nil, bodyShape: .unknown, requestID: nil)
        }
        let requestID = Self.safeHeaderValue(http.value(forHTTPHeaderField: "x-request-id"))
        var totalBytes = 0
        var responseBody = Data()
        var stream = EventStreamDecoder(requestedModel: model, requestID: requestID)

        for try await byte in bytes {
            totalBytes += 1
            guard totalBytes <= Self.maximumResponseBytes else { throw SIWCResponsesError.responseTooLarge }
            if (200..<300).contains(http.statusCode) {
                if let outcome = try stream.append(byte) { return outcome }
            } else {
                responseBody.append(byte)
            }
        }

        guard (200..<300).contains(http.statusCode) else {
            let details = Self.providerErrorDetails(in: responseBody)
            if http.statusCode == 429, details.code == Self.exhaustedCode { return .quotaExhausted }
            throw SIWCResponsesError.providerFailure(
                status: http.statusCode,
                code: details.code,
                parameter: details.parameter,
                bodyShape: details.bodyShape,
                requestID: requestID
            )
        }
        if let outcome = try stream.finish() { return outcome }
        throw SIWCResponsesError.incompleteResponse
    }

    private static func providerErrorDetails(in data: Data) -> ProviderErrorDetails {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ProviderErrorDetails(code: nil, parameter: nil, bodyShape: .unknown)
        }
        if let error = object["error"] as? [String: Any] {
            return ProviderErrorDetails(
                code: safeCode(error["code"] as? String),
                parameter: safeParameter(error["param"] as? String),
                bodyShape: .structuredError
            )
        }
        if object["detail"] != nil {
            return ProviderErrorDetails(code: nil, parameter: nil, bodyShape: .detail)
        }
        return ProviderErrorDetails(code: nil, parameter: nil, bodyShape: .unknown)
    }

    private static func safeCode(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 128,
              value.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }) else {
            return nil
        }
        return value
    }

    private static func safeParameter(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 128,
              value.utf8.allSatisfy({
                  ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) ||
                  $0 == 45 || $0 == 95 || $0 == 46 || $0 == 91 || $0 == 93
              }) else { return nil }
        return value
    }

    private static func safeHeaderValue(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 128,
              value.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }) else {
            return nil
        }
        return value
    }

    private final class SIWCRejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct EventStreamDecoder {
        let requestedModel: String
        let requestID: String?
        private var line = Data()
        private var eventData = Data()
        private var result: SIWCResponsesOutcome?

        mutating func append(_ byte: UInt8) throws -> SIWCResponsesOutcome? {
            guard result == nil else { return result }
            if byte == 0x0A {
                try processLine()
                return result
            }
            guard line.count < maximumLineBytes else { throw SIWCResponsesError.responseTooLarge }
            line.append(byte)
            return nil
        }

        mutating func finish() throws -> SIWCResponsesOutcome? {
            if !line.isEmpty { try processLine() }
            if !eventData.isEmpty { try processEvent() }
            return result
        }

        private var maximumLineBytes: Int { SIWCResponsesHTTPTransport.maximumLineBytes }

        private mutating func processLine() throws {
            var current = line
            line.removeAll(keepingCapacity: true)
            if current.last == 0x0D { current.removeLast() }
            if current.isEmpty {
                try processEvent()
                return
            }
            guard current.starts(with: Data("data:".utf8)) else { return }
            var payload = current.dropFirst(5)
            if payload.first == 0x20 { payload = payload.dropFirst() }
            if !eventData.isEmpty { eventData.append(0x0A) }
            guard eventData.count + payload.count <= maximumLineBytes else { throw SIWCResponsesError.responseTooLarge }
            eventData.append(contentsOf: payload)
        }

        private mutating func processEvent() throws {
            guard !eventData.isEmpty else { return }
            defer { eventData.removeAll(keepingCapacity: true) }
            guard let object = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any],
                  let type = object["type"] as? String else { return }
            switch type {
            case "response.completed":
                let response = object["response"] as? [String: Any]
                if let status = response?["status"] as? String, status != "completed" {
                    throw SIWCResponsesError.incompleteResponse
                }
                let model = response?["model"] as? String
                result = .completed(model: model.flatMap { $0.isEmpty ? nil : $0 } ?? requestedModel)
            case "response.failed", "error":
                let response = object["response"] as? [String: Any]
                let error = (object["error"] as? [String: Any]) ?? (response?["error"] as? [String: Any])
                let code = SIWCResponsesHTTPTransport.safeCode(error?["code"] as? String)
                let parameter = SIWCResponsesHTTPTransport.safeParameter(error?["param"] as? String)
                if code == SIWCResponsesHTTPTransport.exhaustedCode {
                    result = .quotaExhausted
                } else {
                    let bodyShape: SIWCResponsesBodyShape = error != nil
                        ? .structuredError
                        : ((object["detail"] != nil) ? .detail : .unknown)
                    throw SIWCResponsesError.providerFailure(
                        status: 200,
                        code: code,
                        parameter: parameter,
                        bodyShape: bodyShape,
                        requestID: requestID
                    )
                }
            case "response.incomplete":
                throw SIWCResponsesError.incompleteResponse
            default:
                break
            }
        }
    }
}
