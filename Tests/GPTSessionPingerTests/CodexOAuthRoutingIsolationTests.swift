import Foundation
import XCTest
@testable import GPTTrackerFeature

@MainActor
final class CodexOAuthRoutingIsolationTests: XCTestCase {
    private final class LegacySenderSpy {
        var models: [String] = []
        var calls = 0
    }

    private final class NotificationSpy {
        var identifiers: [String] = []
    }

    private final class CredentialStore: SIWCCredentialStoring {
        let credential: SIWCCredential
        init(credential: SIWCCredential) { self.credential = credential }
        func load() throws -> SIWCCredential? { credential }
        func loadRegistration() throws -> SIWCRegistration? { nil }
        func save(_ credential: SIWCCredential) throws { XCTFail("Read-only credential fixture") }
        func delete() throws { XCTFail("Read-only credential fixture") }
    }

    @MainActor
    private final class Browser: SIWCBrowserOpening {
        var openCalls = 0
        func open(_ url: URL) async throws {
            openCalls += 1
            throw SIWCOAuthError.transport("Unexpected browser access in isolation test")
        }
    }

    private final class Callback: SIWCLoopbackServing {
        var startCalls = 0
        var stopCalls = 0
        func start(expectedState: String) async throws -> URL {
            startCalls += 1
            throw SIWCOAuthError.transport("Unexpected loopback listener in isolation test")
        }
        func awaitCallback() async throws -> SIWCOAuthCallback {
            throw SIWCOAuthError.transport("Unexpected OAuth callback in isolation test")
        }
        func stop() { stopCalls += 1 }
    }

    private final class OAuthTransport: SIWCOAuthTransporting {
        var calls = 0
        func exchangeCode(_ code: String, redirectURI: URL, codeVerifier: String, clientID: String) async throws -> SIWCTokenResponse {
            calls += 1
            throw SIWCOAuthError.transport("Unexpected token exchange in isolation test")
        }
        func refresh(_ credential: SIWCCredential) async throws -> SIWCTokenResponse {
            calls += 1
            throw SIWCOAuthError.transport("Unexpected token refresh in isolation test")
        }
        func discoverRevocationEndpoint() async throws -> URL? {
            calls += 1
            throw SIWCOAuthError.transport("Unexpected revocation discovery in isolation test")
        }
        func revoke(_ credential: SIWCCredential, endpoint: URL) async throws {
            calls += 1
            throw SIWCOAuthError.transport("Unexpected revocation in isolation test")
        }
        func listModels(accessToken: String) async throws -> [SIWCModelRecord] {
            calls += 1
            throw SIWCOAuthError.transport("Unexpected model request in isolation test")
        }
    }

    private func makeOAuthFlow(selectedModel: String) -> (SIWCOAuthFlow, Browser, Callback, OAuthTransport) {
        let credential = SIWCCredential(
            clientID: "fixture-client-id",
            subject: "fixture-subject",
            accessToken: "fixture-access-token",
            refreshToken: "fixture-refresh-token",
            expiresAt: .distantFuture,
            scopes: ["openid", "chatgpt.tokens.use.direct"],
            selectedModelSlug: selectedModel
        )
        let browser = Browser()
        let callback = Callback()
        let transport = OAuthTransport()
        let flow = SIWCOAuthFlow(
            transport: transport,
            browser: browser,
            callback: callback,
            identityVerifier: SIWCOIDCVerifierFixture(),
            secureStore: CredentialStore(credential: credential),
            hostID: "urn:uuid:11111111-2222-4333-8444-555555555555",
            appName: "Session Tracker Offline Test"
        )
        return (flow, browser, callback, transport)
    }

    private func makePinger(
        usage: GPTUsage,
        sender: @escaping CodexSessionPinger.LegacyPingSender,
        notifications: NotificationSpy
    ) throws -> CodexSessionPinger {
        let suiteName = "codex-oauth-route-isolation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: "codexSessionPingerEnabled")
        defaults.set(false, forKey: "codexSessionPingerEnableScheduledWake")
        defaults.set(false, forKey: "codexSessionPingerAutoStartAvailableSessions")
        defaults.set(false, forKey: "codexSessionPingerNotifyOnSuccess")
        defaults.set(false, forKey: "codexSessionPingerNotifyOnFailure")
        defaults.set(false, forKey: "codexSessionPingerNotifySessionAvailable")
        defaults.set(false, forKey: "codexSessionPingerNotifySessionStarted")
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")
        defaults.set(ChatGPTModelCatalog.lowestUsageWorkModelSlug, forKey: "codexSessionPingerModel")
        defaults.set("fixture-dedicated-chat", forKey: "codexSessionPingerConversationID")
        defaults.set("fixture-parent", forKey: "codexSessionPingerParentMessageID")

        return CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: { usage },
            legacyPingSender: sender,
            notificationHandler: { identifier, _, _ in notifications.identifiers.append(identifier) },
            scheduledTransportAvailable: true,
            systemActionsAllowed: false
        )
    }

    private func fixtureUsage(sessionUsed: Double, weeklyUsed: Double) -> GPTUsage {
        let now = Date()
        func track(id: String, title: String, used: Double, seconds: Int) -> GPTUsageTrack {
            GPTUsageTrack(
                id: id, scope: .codex, title: title,
                usedPercent: Int(used), usedPercentFraction: used,
                remaining: nil, limit: nil,
                resetsAt: now.addingTimeInterval(Double(seconds)),
                windowSeconds: seconds, isBlocked: used >= 100, modelSlug: nil
            )
        }
        return GPTUsage(
            tracks: [
                track(id: "codex-primary-18000", title: "Codex / agentic · 5h", used: sessionUsed, seconds: 18_000),
                track(id: "codex-secondary-604800", title: "Codex / agentic · Weekly", used: weeklyUsed, seconds: 604_800)
            ],
            blockedFeatures: [], planType: "plus", fetchedAt: now, sourceWarnings: []
        )
    }

    func testOAuthSelectedModelCannotReachLegacySender() async throws {
        let oauthModel = "fixture-oauth-catalog-model"
        let (flow, browser, callback, transport) = makeOAuthFlow(selectedModel: oauthModel)
        XCTAssertEqual(flow.selectedModelSlug, oauthModel)

        let spy = LegacySenderSpy()
        let notices = NotificationSpy()
        let pinger = try makePinger(
            usage: fixtureUsage(sessionUsed: 25, weeklyUsed: 40),
            sender: { model, effort, _, conversationID, _ in
                spy.calls += 1
                spy.models.append(model)
                return ChatGPTPingOutcome(
                    conversationID: conversationID,
                    parentMessageID: "fixture-next-parent",
                    replyText: "fixture reply",
                    confirmedModel: model,
                    confirmedReasoningEffort: effort
                )
            },
            notifications: notices
        )

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertTrue(sent)
        XCTAssertEqual(spy.calls, 1)
        XCTAssertEqual(spy.models, [ChatGPTModelCatalog.lowestUsageWorkModelSlug])
        XCTAssertFalse(spy.models.contains(oauthModel))
        XCTAssertTrue(notices.identifiers.isEmpty)
        XCTAssertEqual(browser.openCalls, 0)
        XCTAssertEqual(callback.startCalls, 0)
        XCTAssertEqual(callback.stopCalls, 0)
        XCTAssertEqual(transport.calls, 0)
    }

    func testPlanPingSenderWinsBeforeUsagePreflightAndLegacySender() async throws {
        let suiteName = "codex-plan-responses-route-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: "codexSessionPingerEnabled")
        defaults.set(false, forKey: "codexSessionPingerEnableScheduledWake")
        defaults.set(false, forKey: "codexSessionPingerNotifyOnSuccess")
        defaults.set(false, forKey: "codexSessionPingerNotifyOnFailure")
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")

        var usageRefreshCalls = 0
        var planCalls = 0
        var legacyCalls = 0
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: {
                usageRefreshCalls += 1
                return nil
            },
            legacyPingSender: { model, effort, _, conversationID, _ in
                legacyCalls += 1
                return ChatGPTPingOutcome(conversationID: conversationID, parentMessageID: "legacy", replyText: "wrong route", confirmedModel: model, confirmedReasoningEffort: effort)
            },
            planPingSender: { message in
                planCalls += 1
                XCTAssertEqual(message, "Say 1")
                return .completed(model: "catalog-selected-model")
            },
            scheduledTransportAvailable: true,
            systemActionsAllowed: false
        )

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertTrue(sent)
        XCTAssertEqual(planCalls, 1)
        XCTAssertEqual(usageRefreshCalls, 0)
        XCTAssertEqual(legacyCalls, 0)
        XCTAssertEqual(pinger.activeModel, "catalog-selected-model")
        XCTAssertTrue(pinger.conversationID.isEmpty)
        XCTAssertNil(pinger.conversationURL)
    }

    func testManualPlanConnectionTestUsesDraftMessage() async throws {
        let suiteName = "codex-plan-test-draft-message-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: "codexSessionPingerEnabled")
        defaults.set(false, forKey: "codexSessionPingerEnableScheduledWake")
        defaults.set(false, forKey: "codexSessionPingerNotifyOnSuccess")
        defaults.set(false, forKey: "codexSessionPingerNotifySessionStarted")
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")

        var sentMessage: String?
        var notificationCalls = 0
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            planPingSender: { message in
                sentMessage = message
                return .completed(model: "catalog-selected-model")
            },
            notificationHandler: { _, _, _ in notificationCalls += 1 },
            scheduledTransportAvailable: true,
            systemActionsAllowed: false
        )
        var draft = pinger.preferences
        draft.message = "Draft message for one-time test"

        let result = await pinger.testConnection(preferences: draft)

        XCTAssertEqual(sentMessage, draft.message)
        XCTAssertTrue(result.contains("sent"))
        XCTAssertEqual(pinger.message, "Say 1", "Testing an unsaved draft must not persist it")
        XCTAssertEqual(notificationCalls, 0)
    }

    func testPlanResponsesExhaustionSkipsBeforeUsagePreflightAndNeverFallsBack() async throws {
        let suiteName = "codex-appserver-exhaustion-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: "codexSessionPingerEnabled")
        defaults.set(false, forKey: "codexSessionPingerEnableScheduledWake")
        defaults.set(2, forKey: "codexSessionPingerWorkComposerMigrationVersion")

        var usageRefreshCalls = 0
        var planCalls = 0
        var legacyCalls = 0
        var notifications: [String] = []
        let pinger = CodexSessionPinger(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            hostAllowsPinging: true,
            defaultsOverride: defaults,
            refreshUsage: {
                usageRefreshCalls += 1
                return nil
            },
            legacyPingSender: { model, effort, _, conversationID, _ in
                legacyCalls += 1
                return ChatGPTPingOutcome(
                    conversationID: conversationID,
                    parentMessageID: "legacy-parent",
                    replyText: "unexpected fallback",
                    confirmedModel: model,
                    confirmedReasoningEffort: effort
                )
            },
            planPingSender: { message in
                planCalls += 1
                XCTAssertEqual(message, "Say 1")
                return .quotaExhausted
            },
            notificationHandler: { identifier, _, _ in notifications.append(identifier) },
            scheduledTransportAvailable: true,
            systemActionsAllowed: false
        )

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(planCalls, 1)
        XCTAssertEqual(usageRefreshCalls, 0, "the provider does not expose a preflight for this route")
        XCTAssertEqual(legacyCalls, 0, "an exhausted app-server request must not fall back to web-session identity")
        XCTAssertEqual(pinger.records.first?.summary, "Skipped — limit reached")
        XCTAssertTrue(pinger.records.first?.isSkipped == true)
        XCTAssertEqual(pinger.totalCount, 0)
        XCTAssertTrue(notifications.isEmpty)
    }

    func testFixtureExhaustionSkipsWithoutSenderOrNotificationCalls() async throws {
        let spy = LegacySenderSpy()
        let notices = NotificationSpy()
        let pinger = try makePinger(
            usage: fixtureUsage(sessionUsed: 100, weeklyUsed: 25),
            sender: { model, effort, _, conversationID, _ in
                spy.calls += 1
                spy.models.append(model)
                return ChatGPTPingOutcome(
                    conversationID: conversationID,
                    parentMessageID: "fixture-next-parent",
                    replyText: "unexpected fixture reply",
                    confirmedModel: model,
                    confirmedReasoningEffort: effort
                )
            },
            notifications: notices
        )

        let sent = await pinger.sendScheduledPingForTesting()

        XCTAssertFalse(sent)
        XCTAssertEqual(spy.calls, 0)
        XCTAssertTrue(spy.models.isEmpty)
        XCTAssertTrue(notices.identifiers.isEmpty)
        XCTAssertEqual(pinger.records.count, 1)
        XCTAssertEqual(pinger.records.first?.summary, "Skipped — limit reached")
        XCTAssertTrue(pinger.records.first?.isSkipped == true)
        XCTAssertEqual(pinger.totalCount, 0)
        XCTAssertEqual(pinger.successCount, 0)
    }
}

private struct SIWCOIDCVerifierFixture: SIWCIdentityVerifying {
    func verifiedSubject(idToken: String, expectedNonce: String, expectedClientID: String) async throws -> String {
        throw SIWCOAuthError.invalidIDToken
    }
}
