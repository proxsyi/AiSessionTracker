import Foundation
import XCTest
@testable import GPTTrackerFeature

@MainActor
final class CodexDeviceCodeLoginCoordinatorTests: XCTestCase {
    func testBrowserFallbackUsesDedicatedProfileAndDoesNotStartDeviceLogin() throws {
        let profile = FakeProfile()
        let launcher = FakeLoginLauncher(session: FakeLoginSession())
        let coordinator = CodexDeviceCodeLoginCoordinator(profileStore: profile, launcher: launcher,
            browserLoginExecutable: "/usr/local/bin/codex")
        let command = try coordinator.prepareBrowserLoginCommand()
        XCTAssertTrue(command.hasPrefix("/usr/bin/env -i HOME="))
        XCTAssertTrue(command.contains("CODEX_HOME='\(profile.codexHomeURL.path)'"))
        XCTAssertTrue(command.contains("'/usr/local/bin/codex' login"))
        XCTAssertFalse(command.contains("--device-auth"))
        XCTAssertEqual(profile.prepareCount, 1)
        XCTAssertEqual(launcher.startCount, 0)
    }

    func testBrowserFallbackQuotesPathsThatContainShellCharacters() {
        let command = CodexDeviceCodeLoginCoordinator.browserLoginCommand(
            executable: "/Some Path/codex", codexHome: "/test/a'b", home: "/test/$HOME")
        XCTAssertTrue(command.contains("'/Some Path/codex'"))
        XCTAssertTrue(command.contains(#"CODEX_HOME='/test/a'\''b'"#))
        XCTAssertTrue(command.contains("HOME='/test/$HOME'"))
    }

    func testVerificationCodeIsShownBeforeVerifiedAccountBecomesConnected() async throws {
        let profile = FakeProfile()
        let session = FakeLoginSession()
        let launcher = FakeLoginLauncher(session: session)
        let coordinator = CodexDeviceCodeLoginCoordinator(profileStore: profile, launcher: launcher)
        let verificationURL = try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))

        coordinator.connect()
        XCTAssertEqual(profile.prepareCount, 1)
        XCTAssertEqual(launcher.profileURL, profile.codexHomeURL)

        session.send(.started(userCode: "WXYZ-1234", verificationURL: verificationURL))
        try await waitUntil { coordinator.state == .awaitingVerification(userCode: "WXYZ-1234", verificationURL: verificationURL) }

        session.send(.verified(planType: "plus", usageBasedBilling: false))
        await Task.yield()
        XCTAssertEqual(coordinator.state, .awaitingVerification(userCode: "WXYZ-1234", verificationURL: verificationURL))

        session.finish()
        try await waitUntil { coordinator.state == .connected(planType: "plus", usageBasedBilling: false) }
    }

    func testCancelForwardsToTheActiveLoginSession() async throws {
        let profile = FakeProfile()
        let session = FakeLoginSession()
        let coordinator = CodexDeviceCodeLoginCoordinator(
            profileStore: profile,
            launcher: FakeLoginLauncher(session: session)
        )
        coordinator.connect()
        session.send(.started(
            userCode: "WXYZ-1234",
            verificationURL: try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        ))
        try await waitUntil {
            if case .awaitingVerification = coordinator.state { return true }
            return false
        }

        coordinator.cancel()

        XCTAssertTrue(session.cancelWasCalled)
        XCTAssertEqual(coordinator.state, .cancelled)
    }

    func testProfilePreparationFailurePreventsStartingTheLoginHelper() {
        let profile = FakeProfile(shouldFailPreparation: true)
        let launcher = FakeLoginLauncher(session: FakeLoginSession())
        let coordinator = CodexDeviceCodeLoginCoordinator(profileStore: profile, launcher: launcher)

        coordinator.connect()

        XCTAssertEqual(profile.prepareCount, 1)
        XCTAssertEqual(launcher.startCount, 0)
        XCTAssertEqual(coordinator.state, .failed("Codex sign-in could not be started."))
    }

    func testOfflineCoordinatorRefusesCredentialReadsWritesAndLoginLaunches() {
        let profile = FakeProfile(hasCredentials: true)
        let launcher = FakeLoginLauncher(session: FakeLoginSession())
        let coordinator = CodexDeviceCodeLoginCoordinator(
            profileStore: profile,
            launcher: launcher,
            loginAllowed: false
        )

        coordinator.refreshLocalStatus()
        coordinator.connect()
        coordinator.disconnect()

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(profile.statusReadCount, 0)
        XCTAssertEqual(profile.prepareCount, 0)
        XCTAssertEqual(profile.disconnectCount, 0)
        XCTAssertEqual(launcher.startCount, 0)
    }

    func testStoredCredentialsAreShownAsSavedButNotYetVerified() {
        let profile = FakeProfile(hasCredentials: true)
        let coordinator = CodexDeviceCodeLoginCoordinator(
            profileStore: profile,
            launcher: FakeLoginLauncher(session: FakeLoginSession())
        )

        coordinator.refreshLocalStatus()

        XCTAssertEqual(coordinator.state, .savedCredentials)
    }

    func testDisconnectClearsTheSavedProfileAndReturnsToIdle() async throws {
        let profile = FakeProfile()
        let session = FakeLoginSession()
        let coordinator = CodexDeviceCodeLoginCoordinator(
            profileStore: profile,
            launcher: FakeLoginLauncher(session: session)
        )
        coordinator.connect()
        session.send(.started(
            userCode: "WXYZ-1234",
            verificationURL: try XCTUnwrap(URL(string: "https://auth.openai.com/codex/device"))
        ))
        session.send(.verified(planType: "plus", usageBasedBilling: false))
        session.finish()
        try await waitUntil { coordinator.state == .connected(planType: "plus", usageBasedBilling: false) }

        coordinator.disconnect()

        XCTAssertEqual(profile.disconnectCount, 1)
        XCTAssertEqual(coordinator.state, .idle)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for login state", file: file, line: line)
    }
}

@MainActor
private final class FakeProfile: CodexDeviceCodeProfilePreparing {
    let codexHomeURL = URL(fileURLWithPath: "/isolated/codex-home", isDirectory: true)
    var prepareCount = 0
    var disconnectCount = 0
    var statusReadCount = 0
    var shouldFailPreparation = false
    var hasCredentials = false

    init(shouldFailPreparation: Bool = false, hasCredentials: Bool = false) {
        self.shouldFailPreparation = shouldFailPreparation
        self.hasCredentials = hasCredentials
    }

    func prepareForLogin() throws -> URL {
        prepareCount += 1
        if shouldFailPreparation { throw FakeError.failure }
        return codexHomeURL
    }

    func hasStoredCredentials() throws -> Bool {
        statusReadCount += 1
        return hasCredentials
    }

    func disconnect() throws {
        disconnectCount += 1
    }
}

@MainActor
private final class FakeLoginLauncher: CodexDeviceCodeLoginLaunching {
    let session: FakeLoginSession
    private(set) var profileURL: URL?
    private(set) var startCount = 0

    init(session: FakeLoginSession) {
        self.session = session
    }

    func start(codexHomeURL: URL) throws -> any CodexDeviceCodeLoginSessionProtocol {
        startCount += 1
        profileURL = codexHomeURL
        return session
    }
}

private final class FakeLoginSession: CodexDeviceCodeLoginSessionProtocol, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>.Continuation
    let events: AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>
    private let lock = NSLock()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
    var cancelWasCalled: Bool { wasCancelled }

    init() {
        let pair = AsyncThrowingStream<CodexDeviceCodeLoginEvent, Error>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func send(_ event: CodexDeviceCodeLoginEvent) { continuation.yield(event) }
    func finish() { continuation.finish() }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        continuation.finish()
    }
}

private enum FakeError: Error {
    case failure
}
