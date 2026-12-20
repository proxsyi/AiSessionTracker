import Combine
import Foundation
import GPTTrackerFeature

protocol CodexPreviewAccountLoginSessionProtocol: AnyObject, Sendable {
    var events: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error> { get }
    var wasCancelled: Bool { get }
    func cancel()
}

extension CodexPreviewDeviceCodeLoginSession: CodexPreviewAccountLoginSessionProtocol {}

/// Preview-only state machine for Codex login identity review. The provider
/// observation remains untrusted until the caller explicitly confirms it.
/// Async validation is pre-commit; identity persistence is a synchronous MainActor
/// callback run only after the current generation is rechecked.
@MainActor
final class CodexPreviewAccountLoginCoordinator: ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case awaitingVerification(userCode: String, verificationURL: URL)
        case awaitingConfirmation(CodexPreviewUnconfirmedAccountObservation)
        case pinning(CodexPreviewUnconfirmedAccountObservation)
        case connected(CodexPreviewUnconfirmedAccountObservation)
        case failed
        case cancelled
    }

    @Published private(set) var state: State = .idle
    private(set) var verificationURL: URL?

    private let validateIdentity: (CodexPreviewUnconfirmedAccountObservation) async throws -> Void
    private let pinIdentity: (CodexPreviewUnconfirmedAccountObservation) throws -> Void
    private var session: (any CodexPreviewAccountLoginSessionProtocol)?
    private var generation: UInt64 = 0

    init(
        validateIdentity: @escaping (CodexPreviewUnconfirmedAccountObservation) async throws -> Void = { _ in },
        pinIdentity: @escaping (CodexPreviewUnconfirmedAccountObservation) throws -> Void
    ) {
        self.validateIdentity = validateIdentity
        self.pinIdentity = pinIdentity
    }

    var isBusy: Bool {
        switch state {
        case .starting, .awaitingVerification, .pinning: true
        default: false
        }
    }

    func connect(using session: any CodexPreviewAccountLoginSessionProtocol) async {
        guard !isBusy else { return }
        switch state {
        case .idle, .failed, .cancelled:
            break
        default:
            return
        }
        generation &+= 1
        let token = generation
        verificationURL = nil
        self.session = session
        state = .starting

        var sawStart = false
        var observation: CodexPreviewUnconfirmedAccountObservation?
        do {
            try await withTaskCancellationHandler {
                for try await event in session.events {
                    guard token == generation else { return }
                    switch event {
                    case let .started(userCode, verificationURL):
                        guard !sawStart, observation == nil else {
                            fail(session: session, generation: token)
                            return
                        }
                        sawStart = true
                        self.verificationURL = verificationURL
                        state = .awaitingVerification(userCode: userCode, verificationURL: verificationURL)
                    case let .unconfirmedObservation(value):
                        guard sawStart, observation == nil else {
                            fail(session: session, generation: token)
                            return
                        }
                        observation = value
                        state = .awaitingConfirmation(value)
                    }
                }
            } onCancel: {
                session.cancel()
            }
            guard token == generation else { return }
            if Task.isCancelled || session.wasCancelled {
                state = .cancelled
            } else if observation == nil {
                state = .failed
            }
        } catch {
            guard token == generation else { return }
            state = Task.isCancelled || session.wasCancelled ? .cancelled : .failed
        }
        guard token == generation else { return }
        self.session = nil
    }

    func confirmObservedAccount(humanConfirmed: Bool) async {
        guard humanConfirmed,
              case let .awaitingConfirmation(observation) = state else { return }
        let token = generation
        state = .pinning(observation)
        do {
            try await validateIdentity(observation)
            guard token == generation else { return }
            guard !Task.isCancelled else {
                cancel()
                return
            }
            try pinIdentity(observation)
            guard token == generation else { return }
            state = .connected(observation)
        } catch {
            guard token == generation else { return }
            if Task.isCancelled {
                cancel()
                return
            }
            state = .failed
        }
    }

    func cancel() {
        generation &+= 1
        session?.cancel()
        session = nil
        state = .cancelled
    }

    private func fail(
        session: any CodexPreviewAccountLoginSessionProtocol,
        generation token: UInt64
    ) {
        guard token == generation else { return }
        session.cancel()
        self.session = nil
        state = .failed
    }
}
