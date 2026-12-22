import AppKit
import Combine
import SwiftUI
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

@MainActor
final class RustPreviewCodexLoginSettingsTests: XCTestCase {
    func testCodexExecutableLookupFallsBackToProfileHomeLocalBinWhenPATHIsEmpty() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = projectRoot.appendingPathComponent(
            ".build/test-fixtures/codex-executable-\(UUID().uuidString)", isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: fixture) }
        let home = fixture.appendingPathComponent("cli-home", isDirectory: true)
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        XCTAssertEqual(
            RustPreviewCodexExecutableLocator.locate(
                path: "",
                homeDirectory: home,
                standardFallbackDirectories: [bin]
            ),
            executable.path
        )
    }

    func testStartCodexLoginPreparesProfileHomeBeforeCreatingLoginSession() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = projectRoot.appendingPathComponent(
            ".build/test-fixtures/codex-login-preparation-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let profileStore = try makeCodexProfileStore(
            applicationSupportURL: fixture.appendingPathComponent("Application Support", isDirectory: true)
        )
        let storeFile = MultiAccountStoreFile(fileURL: fixture.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "codex:prepared-before-start", provider: .codex, label: "Prepared before start",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "different-scheduler-owner"
        )
        try storeFile.save(MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [profile], selections: [], migratedProviders: []
        ))
        let expectedHome = try profileStore.directoryURL(for: profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedHome.path))
        let session = FakeLoginSession(keepOpen: true)
        var protectedHomeWasReadyAtFactory = false
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            loginSessionFactory: { requestedProfile in
                let home = try profileStore.directoryURL(for: requestedProfile)
                let attributes = try? FileManager.default.attributesOfItem(atPath: home.path)
                let mode = ((attributes?[.posixPermissions] as? NSNumber)?.intValue).map { $0 & 0o7777 }
                let resourceValues = try? home.resourceValues(forKeys: Set([URLResourceKey.isExcludedFromBackupKey]))
                protectedHomeWasReadyAtFactory = mode == 0o700 && resourceValues?.isExcludedFromBackup == true
                return session
            },
            codexPreviewCLIProfileStore: profileStore
        )
        defer { model.cancelCodexLogin() }

        model.startCodexLogin(profileID: profile.id)
        try await waitForState(model) { if case .awaitingConfirmation = $0 { true } else { false } }

        XCTAssertTrue(protectedHomeWasReadyAtFactory, "The shared private/backup-excluded home must be ready before session start.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedHome.appendingPathComponent("auth.json").path))
    }

    func testCodexLoginDoesNotStartSessionWhenProfileHomePreparationFails() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = projectRoot.appendingPathComponent(
            ".build/test-fixtures/codex-login-preparation-failure-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let applicationSupportFile = fixture.appendingPathComponent("Application Support")
        try Data("not a directory".utf8).write(to: applicationSupportFile)
        let profileStore = try makeCodexProfileStore(applicationSupportURL: applicationSupportFile)
        let storeFile = MultiAccountStoreFile(fileURL: fixture.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "codex:preparation-failure", provider: .codex, label: "Preparation failure",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-preparation-failure"
        )
        try storeFile.save(MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [profile], selections: [], migratedProviders: []
        ))
        var factoryWasCalled = false
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            loginSessionFactory: { _ in
                factoryWasCalled = true
                return FakeLoginSession(keepOpen: true)
            },
            codexPreviewCLIProfileStore: profileStore
        )
        let failed = expectation(description: "profile-home preparation failed closed")
        let observation = model.$loginError.filter { $0 }.prefix(1).sink { _ in failed.fulfill() }
        defer {
            observation.cancel()
            model.cancelCodexLogin()
        }

        model.startCodexLogin(profileID: profile.id)
        await fulfillment(of: [failed], timeout: 5)

        XCTAssertFalse(factoryWasCalled, "No login session or CLI may start when protected-home preparation fails.")
        guard let coordinator = model.loginCoordinator else {
            XCTFail("Login coordinator should be available after the preparation failure.")
            return
        }
        let cancelledState: CodexPreviewAccountLoginCoordinator.State = .cancelled
        XCTAssertEqual(coordinator.state, cancelledState)
    }

    func testMountedAccountNameUndoAndSaveUseTheGlobalFooter() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = project.appendingPathComponent(".build/test-fixtures/settings-name-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let storeFile = MultiAccountStoreFile(fileURL: fixture.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "claude:name-fixture", provider: .claude, label: "Example account",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "fixture-schedule", lastRefreshUnix: nil
        )
        try storeFile.save(.init(schemaVersion: MultiAccountStore.currentSchemaVersion,
                                 profiles: [profile], selections: [], migratedProviders: []))
        let model = RustPreviewAppModel(multiAccountStoreFile: storeFile,
                                        accountDisplaySettings: .init(fileURL: fixture.appendingPathComponent("display.json")),
                                        allowsLiveSignIn: false)
        let edits = TrackerAccountNameEdits()
        let mounted = expectation(description: "Settings mounted")
        let host = NSHostingView(rootView: RustPreviewSettingsView(model: model, accountNameEdits: edits).onAppear { mounted.fulfill() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 700),
                              styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        let previousActivationPolicy = NSApplication.shared.activationPolicy()
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            _ = NSApplication.shared.setActivationPolicy(previousActivationPolicy)
        }
        enableEnhancedAccessibilityForCurrentProcess()
        await fulfillment(of: [mounted], timeout: 5)
        _ = try await findEventually("tracker-settings-close", in: host)
        XCTAssertNil(find("rust-preview-rename-profile-\(profile.id)", in: host))
        edits.stage("Another name", for: profile)
        _ = try await findEventually("tracker-settings-save", in: host)
        _ = try await findEventually("tracker-settings-cancel", in: host)
        XCTAssertEqual(storeFile.load().profiles.first?.label, "Example account")
        edits.stage("Example account", for: profile)
        _ = try await findEventually("tracker-settings-close", in: host)
        edits.stage("New example name", for: profile)
        try await pressEventually("tracker-settings-save", in: host)
        var expected = profile
        expected.label = "New example name"
        XCTAssertEqual(storeFile.load().profiles.first, expected)
    }

    func testStaleNameDraftCannotRenameADifferentIdentity() throws {
        var profile = MultiAccountProfile(id: "codex:changed", provider: .codex, label: "Original",
                                          email: nil, providerAccountId: "initial", workspaceId: nil,
                                          workspaceDisplayName: nil, authState: .signedIn,
                                          scheduleOwner: "same-owner", lastRefreshUnix: nil)
        let draft = TrackerAccountNameDraft(original: profile, text: "Edited label")
        profile.providerAccountId = "changed"
        let current = MultiAccountStore(schemaVersion: MultiAccountStore.currentSchemaVersion,
                                        profiles: [profile], selections: [], migratedProviders: [])
        XCTAssertThrowsError(try TrackerAccountNameDraft.applying([draft], to: current))
    }

    func testMountedSettingsRequiresExplicitConfirmationBeforePublishingIdentity() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = projectRoot
            .appendingPathComponent(".build/test-fixtures", isDirectory: true)
            .appendingPathComponent("rust-preview-login-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let storeFile = MultiAccountStoreFile(fileURL: directory.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "codex:ui-fixture", provider: .codex, label: "UI fixture",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-ui-fixture", lastRefreshUnix: nil
        )
        try storeFile.save(MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [profile], selections: [], migratedProviders: []
        ))
        let session = FakeLoginSession(keepOpen: false, waitsForVerification: true)
        let verificationURL = URL(string: "https://auth.openai.com/codex/device")!
        var openedURLs: [URL] = []
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            loginSessionFactory: { _ in session },
            openExternalURL: { openedURLs.append($0) }
        )
        let appeared = expectation(description: "Codex Settings mounted")
        let rootView = RustPreviewSettingsView(model: model).onAppear { appeared.fulfill() }
        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720), styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        let previousActivationPolicy = NSApplication.shared.activationPolicy()
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            _ = NSApplication.shared.setActivationPolicy(previousActivationPolicy)
        }
        enableEnhancedAccessibilityForCurrentProcess()
        await fulfillment(of: [appeared], timeout: 5)
        XCTAssertFalse(window.isVisible)

        try await pressEventually("rust-preview-settings-service-codex", in: host)
        host.layoutSubtreeIfNeeded()
        guard let profileLoginButton = find("rust-preview-profile-sign-in-\(profile.id)", in: host) else {
            XCTFail("Mounted Settings is missing the per-profile Codex sign-in action.")
            return
        }
        XCTAssertTrue(press(profileLoginButton))
        try await waitForState(model) { if case .awaitingVerification = $0 { true } else { false } }
        XCTAssertTrue(openedURLs.isEmpty, "Login observation must not open a browser automatically.")
        try await pressEventually("rust-preview-codex-open-verification", in: host)
        XCTAssertEqual(openedURLs, [verificationURL])
        XCTAssertNotNil(find("rust-preview-codex-copy-link", in: host))
        model.openCodexVerificationPage(URL(string: "https://auth.openai.com.evil.test/codex/device")!)
        model.openCodexVerificationPage(URL(string: "http://auth.openai.com/codex/device")!)
        model.openCodexVerificationPage(URL(string: "https://user@auth.openai.com/codex/device")!)
        XCTAssertEqual(openedURLs, [verificationURL], "Only the exact HTTPS provider host may be opened.")
        XCTAssertNil(model.multiAccountStore.profiles.first?.providerAccountId)
        XCTAssertEqual(storeFile.load().profiles.first?.authState, .signedOut)

        session.completeVerification()
        try await waitForState(model) { if case .awaitingConfirmation = $0 { true } else { false } }
        _ = try await findEventually("rust-preview-codex-login-confirm", in: host)
        XCTAssertNil(find("rust-preview-codex-copy-link", in: host))
        XCTAssertNil(find("rust-preview-codex-open-verification", in: host))
        try await pressEventually("rust-preview-codex-login-confirm", in: host)
        try await waitForState(model) { $0 == .connected(session.observation) }
        XCTAssertEqual(model.multiAccountStore.profiles.first?.providerAccountId, session.observation.accountId)
        XCTAssertEqual(storeFile.load().profiles.first?.providerAccountId, session.observation.accountId)
        XCTAssertEqual(storeFile.load().profiles.first?.authState, .signedIn)
    }

    func testMountedSettingsCancellationDuringValidationCannotPersistLateIdentity() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = projectRoot
            .appendingPathComponent(".build/test-fixtures", isDirectory: true)
            .appendingPathComponent("rust-preview-login-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeFile = MultiAccountStoreFile(fileURL: directory.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "codex:cancel-fixture", provider: .codex, label: "Cancel fixture",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-cancel-fixture", lastRefreshUnix: nil
        )
        try storeFile.save(MultiAccountStore(schemaVersion: MultiAccountStore.currentSchemaVersion, profiles: [profile], selections: [], migratedProviders: []))
        let gate = AsyncValidationGate()
        let session = FakeLoginSession(keepOpen: true)
        let model = RustPreviewAppModel(multiAccountStoreFile: storeFile, loginSessionFactory: { _ in session }, loginValidationGate: { await gate.wait() })
        let appeared = expectation(description: "Codex Settings mounted for cancellation")
        let rootView = RustPreviewSettingsView(model: model).onAppear { appeared.fulfill() }
        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720), styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        let previousActivationPolicy = NSApplication.shared.activationPolicy()
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            _ = NSApplication.shared.setActivationPolicy(previousActivationPolicy)
        }
        enableEnhancedAccessibilityForCurrentProcess()
        await fulfillment(of: [appeared], timeout: 5)
        XCTAssertFalse(window.isVisible)

        try await pressEventually("rust-preview-settings-service-codex", in: host)
        host.layoutSubtreeIfNeeded()
        guard let profileLoginButton = find("rust-preview-profile-sign-in-\(profile.id)", in: host) else {
            XCTFail("Mounted Settings is missing the per-profile Codex sign-in action.")
            return
        }
        XCTAssertTrue(press(profileLoginButton))
        try await waitForState(model) { if case .awaitingConfirmation = $0 { true } else { false } }
        try await pressEventually("rust-preview-codex-login-confirm", in: host)
        await gate.waitUntilEntered()
        let confirmationTask = try XCTUnwrap(model.confirmationTask)
        try await pressEventually("rust-preview-codex-login-cancel", in: host)
        XCTAssertTrue(session.wasCancelled)
        await gate.release()
        await confirmationTask.value
        XCTAssertEqual(model.loginCoordinator?.state, .cancelled)
        XCTAssertNil(model.multiAccountStore.profiles.first?.providerAccountId)
        XCTAssertEqual(model.multiAccountStore.profiles.first?.authState, .signedOut)
        XCTAssertNil(storeFile.load().profiles.first?.providerAccountId)
        XCTAssertEqual(storeFile.load().profiles.first?.authState, .signedOut)
    }

    func testConcurrentStoreMutationDuringIdentityValidationIsNotOverwritten() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = projectRoot
            .appendingPathComponent(".build/test-fixtures", isDirectory: true)
            .appendingPathComponent("rust-preview-login-store-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeFile = MultiAccountStoreFile(fileURL: directory.appendingPathComponent("accounts.json"))
        let profile = MultiAccountProfile(
            id: "codex:race-fixture", provider: .codex, label: "Race fixture",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-race-fixture", lastRefreshUnix: nil
        )
        try storeFile.save(MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [profile], selections: [], migratedProviders: []
        ))
        let gate = AsyncValidationGate()
        let session = FakeLoginSession(keepOpen: true)
        let model = RustPreviewAppModel(
            multiAccountStoreFile: storeFile,
            loginSessionFactory: { _ in session },
            loginValidationResultGate: { await gate.wait() }
        )
        defer { model.cancelCodexLogin() }

        model.startCodexLogin(profileID: profile.id)
        try await waitForState(model) { if case .awaitingConfirmation = $0 { true } else { false } }
        model.confirmCodexLogin()
        await gate.waitUntilEntered()

        var concurrentStore = model.multiAccountStore
        concurrentStore.profiles.append(MultiAccountProfile(
            id: "codex:concurrent", provider: .codex, label: "Concurrent profile",
            email: nil, workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-concurrent", lastRefreshUnix: nil
        ))
        try MultiAccountStoreMutationCommit.persist(concurrentStore, file: storeFile) {
            model.multiAccountStore = $0
        }
        await gate.release()
        let confirmationTask = try XCTUnwrap(model.confirmationTask)
        await confirmationTask.value

        XCTAssertEqual(model.loginCoordinator?.state, .failed, "stale identity validation must fail closed")
        XCTAssertEqual(model.multiAccountStore, concurrentStore)
        XCTAssertEqual(storeFile.load(), concurrentStore)
    }

    func testThirdCodexSeatEnrollsAfterVerifyingLegacyWorkspaceMember() async throws {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/test-fixtures/shared-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MultiAccountStoreFile(fileURL: directory.appendingPathComponent("accounts.json"))
        let personal = MultiAccountProfile(id: "codex:personal", provider: .codex, label: "Personal", email: nil,
            providerAccountId: "personal-scope", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "personal-schedule", lastRefreshUnix: nil)
        let church = MultiAccountProfile(id: "codex:church", provider: .codex, label: "Church", email: nil,
            providerAccountId: "acct-ui-fixture", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "church-schedule", lastRefreshUnix: nil)
        try store.save(MultiAccountStore(schemaVersion: MultiAccountStore.currentSchemaVersion, profiles: [personal, church], selections: [], migratedProviders: []))
        let session = FakeLoginSession(keepOpen: false)
        var legacyObservations: [String] = []
        let profileStore = try makeCodexProfileStore(applicationSupportURL: directory.appendingPathComponent("Application Support"))
        let model = RustPreviewAppModel(multiAccountStoreFile: store, loginSessionFactory: { _ in session },
            codexPreviewCLIProfileStore: profileStore, legacyCodexIdentityReader: { profile in
                legacyObservations.append(profile.id)
                return ("acct-ui-fixture", "other@example.test")
            })
        defer { model.cancelCodexLogin() }
        model.enrollCodexProfile(named: "Third")
        try await waitForState(model) { if case .awaitingConfirmation = $0 { true } else { false } }
        XCTAssertEqual(store.load().profiles.count, 2, "Nothing persists without review.")
        model.confirmCodexLogin()
        try await waitForState(model) { if case .connected = $0 { true } else { false } }
        XCTAssertEqual(legacyObservations, ["codex:church"])
        let profiles = store.load().profiles
        XCTAssertEqual(profiles.count, 3)
        XCTAssertEqual(profiles[0], personal)
        XCTAssertEqual(profiles[1].providerAccountId, church.providerAccountId)
        XCTAssertEqual(profiles[1].scheduleOwner, church.scheduleOwner)
        XCTAssertEqual(profiles[1].email, "other@example.test")
        let third = try XCTUnwrap(profiles.last)
        let binding = try XCTUnwrap(third.providerAccountId.flatMap(CodexSeatBinding.init))
        XCTAssertEqual(binding.workspace, "acct-ui-fixture")
        XCTAssertEqual(binding.seatHash, CodexSeatBinding.emailHash(session.observation.email))
        XCTAssertNotEqual(RustPreviewPingDispatch.scope(for: third), RustPreviewPingDispatch.scope(for: profiles[1]))
    }

    private func waitForState(_ model: RustPreviewAppModel, matching predicate: @escaping (CodexPreviewAccountLoginCoordinator.State) -> Bool) async throws {
        let reached = expectation(description: "Codex login state reached")
        let observation = model.$loginCoordinator
            .compactMap { $0 }
            .flatMap { $0.$state }
            .filter(predicate)
            .prefix(1)
            .sink { _ in reached.fulfill() }
        defer { observation.cancel() }
        if let state = model.loginCoordinator?.state, predicate(state) { return }
        await fulfillment(of: [reached], timeout: 5)
    }

    private func findEventually(_ identifier: String, in host: NSView) async throws -> NSObject {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let element = find(identifier, in: host) { return element }
            await Task.yield()
        }
        throw NSError(domain: "RustPreviewCodexLoginSettingsTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not find accessibility element \(identifier)"])
    }

    private func pressEventually(_ identifier: String, in host: NSView) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if let element = find(identifier, in: host), press(element) { return }
            await Task.yield()
        }
        throw NSError(domain: "RustPreviewCodexLoginSettingsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not press accessibility element \(identifier)"])
    }

    private func press(_ element: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector), let implementation = element.method(for: selector) else { return false }
        typealias AccessibilityPress = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(implementation, to: AccessibilityPress.self)(element, selector)
    }

    private func enableEnhancedAccessibilityForCurrentProcess() {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(selector, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }

    private func find(_ identifier: String, in root: Any) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func walk(_ value: Any, depth: Int) -> NSObject? {
            guard depth < 40, let object = value as? NSObject,
                  visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            let getter = NSSelectorFromString("accessibilityIdentifier")
            if object.responds(to: getter), object.perform(getter)?.takeUnretainedValue() as? String == identifier { return object }
            let children = NSSelectorFromString("accessibilityChildren")
            if object.responds(to: children), let items = object.perform(children)?.takeUnretainedValue() as? [Any] {
                for child in items { if let found = walk(child, depth: depth + 1) { return found } }
            }
            return nil
        }
        return walk(root, depth: 0)
    }

    private func makeCodexProfileStore(applicationSupportURL: URL) throws -> CodexPreviewCLIProfileStore {
        CodexPreviewCLIProfileStore(storageLayout: try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupportURL,
            bundleIdentifier: "com.example.rustpreview"
        ))
    }

}

private final class FakeLoginSession: CodexPreviewAccountLoginSessionProtocol, @unchecked Sendable {
    let observation = CodexPreviewUnconfirmedAccountObservation(accountId: "acct-ui-fixture", email: "preview@example.test", workspaceName: "Preview Team", planType: "plus", observedAtUnix: 1_700_000_000, notice: "unconfirmed")
    private let lock = NSLock()
    private var cancelled = false
    private let stream: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>
    private let continuation: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>.Continuation
    private let keepOpen: Bool
    init(keepOpen: Bool, waitsForVerification: Bool = false) {
        self.keepOpen = keepOpen
        let pair = AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
        continuation.yield(.started(userCode: "ABCD-EFGH", verificationURL: URL(string: "https://auth.openai.com/codex/device")!))
        if !waitsForVerification { completeVerification() }
    }
    func completeVerification() {
        continuation.yield(.unconfirmedObservation(observation))
        if !keepOpen { continuation.finish() }
    }
    var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        continuation.finish()
    }
    var events: AsyncThrowingStream<CodexPreviewDeviceCodeLoginEvent, Error> { stream }
}

private actor AsyncValidationGate {
    private var entered = false
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        entered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        if released { return }
        await withCheckedContinuation { releaseContinuation = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }
    func release() {
        released = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
