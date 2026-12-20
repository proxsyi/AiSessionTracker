import Combine
import Foundation
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

@MainActor
final class CodexPreviewAccountLoginCoordinatorTests: XCTestCase {
    func testObservationIsNotPinnedUntilExplicitHumanConfirmation() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let session = FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ])
        var pinned: [CodexPreviewUnconfirmedAccountObservation] = []
        let coordinator = CodexPreviewAccountLoginCoordinator { identity in
            pinned.append(identity)
        }

        await coordinator.connect(using: session)

        XCTAssertEqual(coordinator.state, .awaitingConfirmation(observation))
        XCTAssertTrue(pinned.isEmpty, "an observed identity must not be pinned automatically")

        await coordinator.confirmObservedAccount(humanConfirmed: false)
        XCTAssertEqual(coordinator.state, .awaitingConfirmation(observation))
        XCTAssertTrue(pinned.isEmpty, "a negative confirmation must not pin the identity")

        await coordinator.confirmObservedAccount(humanConfirmed: true)
        XCTAssertEqual(pinned, [observation])
        XCTAssertEqual(coordinator.state, .connected(observation))
    }

    func testCanRetryAfterFailedAttempt() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let coordinator = CodexPreviewAccountLoginCoordinator { _ in }

        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: []))
        XCTAssertEqual(coordinator.state, .failed)

        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ]))

        XCTAssertEqual(coordinator.state, .awaitingConfirmation(observation))
    }

    func testPinPersistenceFailureDoesNotMarkIdentityConnected() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { _ in await Task.yield() },
            pinIdentity: { _ in throw FakePinPersistenceError.rejected }
        )
        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ]))

        await coordinator.confirmObservedAccount(humanConfirmed: true)

        XCTAssertEqual(coordinator.state, .failed)
    }

    func testPinningPreventsASecondConfirmationFromRunningConcurrently() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let gate = AsyncPinGate()
        let counter = AsyncCallCounter()
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { _ in
                let call = await counter.incrementAndGet()
                if call == 1 { await gate.wait() }
            },
            pinIdentity: { _ in }
        )
        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ]))

        let firstConfirmation = Task {
            await coordinator.confirmObservedAccount(humanConfirmed: true)
        }
        await gate.waitUntilFirstWaiter()
        XCTAssertEqual(coordinator.state, .pinning(observation))
        await coordinator.confirmObservedAccount(humanConfirmed: true)
        let pinCalls = await counter.value()
        XCTAssertEqual(pinCalls, 1)

        await gate.releaseAll()
        await firstConfirmation.value

        XCTAssertEqual(coordinator.state, .connected(observation))
    }

    func testCancellationDuringIdentityConfirmationKeepsCancelledState() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let gate = AsyncPinGate()
        var pinned: [CodexPreviewUnconfirmedAccountObservation] = []
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { _ in await gate.wait() },
            pinIdentity: { identity in pinned.append(identity) }
        )
        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ]))

        let confirmation = Task {
            await coordinator.confirmObservedAccount(humanConfirmed: true)
        }
        await gate.waitUntilFirstWaiter()
        XCTAssertEqual(coordinator.state, .pinning(observation))

        coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        await gate.releaseAll()
        await confirmation.value

        XCTAssertEqual(coordinator.state, .cancelled)
        XCTAssertTrue(pinned.isEmpty, "cancellation must prevent an in-flight confirmation from pinning identity")
    }

    func testCancellationDuringFailedIdentityConfirmationKeepsCancelledState() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let observation = CodexPreviewUnconfirmedAccountObservation(
            accountId: "acct-fixture",
            email: "fixture@example.com",
            workspaceName: "Team A",
            planType: "plus",
            observedAtUnix: 1_700_000_000,
            notice: "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
        )
        let gate = AsyncPinGate()
        var pinned: [CodexPreviewUnconfirmedAccountObservation] = []
        let coordinator = CodexPreviewAccountLoginCoordinator(
            validateIdentity: { _ in
                await gate.wait()
                throw FakePinPersistenceError.rejected
            },
            pinIdentity: { identity in pinned.append(identity) }
        )
        await coordinator.connect(using: FakeCodexPreviewLoginSession(events: [
            .started(userCode: "WXYZ-1234", verificationURL: verificationURL),
            .unconfirmedObservation(observation)
        ]))

        let confirmation = Task {
            await coordinator.confirmObservedAccount(humanConfirmed: true)
        }
        await gate.waitUntilFirstWaiter()
        XCTAssertEqual(coordinator.state, .pinning(observation))

        coordinator.cancel()
        XCTAssertEqual(coordinator.state, .cancelled)
        await gate.releaseAll()
        await confirmation.value

        XCTAssertEqual(coordinator.state, .cancelled)
        XCTAssertTrue(pinned.isEmpty, "failed validation must not reach identity persistence")
    }

    func testTaskCancellationCancelsTheLoginSession() async throws {
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        let coordinator = CodexPreviewAccountLoginCoordinator { _ in }
        let session = BlockingCodexPreviewLoginSession()
        let started = expectation(description: "device-code login starts")
        let observation = coordinator.$state.sink { state in
            if state == .awaitingVerification(userCode: "WXYZ-1234", verificationURL: verificationURL) {
                started.fulfill()
            }
        }

        let task = Task { await coordinator.connect(using: session) }
        session.yield(.started(userCode: "WXYZ-1234", verificationURL: verificationURL))
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await task.value

        XCTAssertTrue(session.wasCancelled)
        XCTAssertEqual(coordinator.state, .cancelled)
        withExtendedLifetime(observation) {}
    }
}

private final class FakeCodexPreviewLoginSession: CodexPreviewAccountLoginSessionProtocol, @unchecked Sendable {
    let events: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>
    private let lock = NSLock()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    init(events: [CodexPreviewDeviceCodeLoginEvent]) {
        self.events = AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private actor AsyncPinGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var firstWaiterReady: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if waiters.count == 1 {
                firstWaiterReady?.resume()
                firstWaiterReady = nil
            }
        }
    }

    func waitUntilFirstWaiter() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { firstWaiterReady = $0 }
    }

    func releaseAll() {
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor AsyncCallCounter {
    private var count = 0

    func incrementAndGet() -> Int {
        count += 1
        return count
    }

    func value() -> Int { count }
}

private enum FakePinPersistenceError: Error {
    case rejected
}

private final class BlockingCodexPreviewLoginSession: CodexPreviewAccountLoginSessionProtocol, @unchecked Sendable {
    let events: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>
    private let continuation: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>.Continuation
    private let lock = NSLock()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    init() {
        let stream = AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>.makeStream()
        events = stream.stream
        continuation = stream.continuation
    }

    func yield(_ event: CodexPreviewDeviceCodeLoginEvent) {
        continuation.yield(event)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        continuation.finish(throwing: CancellationError())
    }
}
