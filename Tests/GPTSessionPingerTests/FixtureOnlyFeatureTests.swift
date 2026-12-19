import XCTest
@testable import GPTTrackerFeature

@MainActor
final class FixtureOnlyFeatureTests: XCTestCase {
    func testFixtureModeBlocksNetworkAndSystemSideEffects() {
        XCTAssertFalse(AppState.fixtureSideEffectsAllowed(fixtureOnly: true))
        XCTAssertTrue(AppState.fixtureSideEffectsAllowed(fixtureOnly: false))
    }

    func testNonFixtureSettingsIgnorePreviewAccountCustomizations() {
        let presentation = SettingsAccountPresentation.resolve(
            settingsFixtureOnly: false,
            accountProviderLabel: "Codex",
            usesCodexAppServerLogin: false,
            hasAdditionalGeneralContent: true
        )

        XCTAssertEqual(presentation.provider, "ChatGPT")
        XCTAssertFalse(presentation.isFixtureAccount)
        XCTAssertTrue(presentation.showsKeysControl)
        XCTAssertFalse(presentation.showsAdditionalGeneralContent)
    }

    func testFixtureSettingsUseCustomProviderAndExposeFixtureContent() {
        let presentation = SettingsAccountPresentation.resolve(
            settingsFixtureOnly: true,
            accountProviderLabel: "Codex",
            usesCodexAppServerLogin: false,
            hasAdditionalGeneralContent: true
        )

        XCTAssertEqual(presentation.provider, "Codex")
        XCTAssertTrue(presentation.isFixtureAccount)
        XCTAssertFalse(presentation.showsKeysControl)
        XCTAssertTrue(presentation.showsAdditionalGeneralContent)
    }

    func testCodexAppServerAccountStillHidesAPIKeyControls() {
        let presentation = SettingsAccountPresentation.resolve(
            settingsFixtureOnly: false,
            accountProviderLabel: nil,
            usesCodexAppServerLogin: true,
            hasAdditionalGeneralContent: false
        )

        XCTAssertFalse(presentation.isFixtureAccount)
        XCTAssertFalse(presentation.showsKeysControl)
    }

    func testFixtureDefaultsCreationFailsClosedWhenIsolatedSuiteIsUnavailable() {
        XCTAssertThrowsError(try GPTFeatureState.makeFixtureDefaults(suiteFactory: { _ in nil }))
    }

    func testOfflineSideBySideModeBlocksProvidersAndNotificationPermission() async {
        let suiteName = "offline-side-by-side-\(UUID().uuidString)"
        let defaults = try! XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        let historyURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hermes/cache/scratch/offline-side-by-side-\(UUID().uuidString).json")
        let history = UsageHistoryStore(fileURL: historyURL)
        var usageCalls = 0
        var catalogCalls = 0
        var permissionRequests = 0
        var notificationTestCalls = 0
        let appState = AppState(
            settings: settings,
            history: history,
            updatesEnabled: false,
            codexAppServerUsageProvider: {
                usageCalls += 1
                return nil
            },
            codexCatalogProvider: {
                catalogCalls += 1
                return nil
            },
            scheduleRefreshes: false,
            networkActionsEnabled: false,
            notificationPermissionEnabled: false,
            notificationPermissionRequester: { permissionRequests += 1 },
            notificationTestSender: {
                notificationTestCalls += 1
                return "notification sent"
            }
        )

        appState.sendTestNotification()
        await appState.refreshUsage()
        await appState.refreshCodexModelCatalog()
        let ping = await appState.sendChatGPTPing()

        XCTAssertEqual(usageCalls, 0)
        XCTAssertEqual(catalogCalls, 0)
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertEqual(notificationTestCalls, 0)
        XCTAssertEqual(appState.notificationTestStatus, "Offline side-by-side test: notifications are disabled.")
        XCTAssertNil(ping)
        XCTAssertEqual(appState.pingStatus, "Offline side-by-side test: network actions are disabled.")

        let offlineFeature = GPTFeatureState(
            fixtureOnly: false,
            codexAppServerSource: nil,
            historyFileURL: historyURL,
            sideBySideOfflineMode: true,
            defaultsOverride: defaults
        )
        XCTAssertFalse(offlineFeature.codexDeviceLoginAllowed)

        try? FileManager.default.removeItem(at: historyURL)
    }

    func testFixtureOnlyStateKeepsFixtureDataAndRefusesNetworkOperations() async {
        let feature = GPTFeatureState(fixtureOnly: true)
        let initialUsage = feature.appState.usage

        XCTAssertNotNil(initialUsage)
        XCTAssertTrue(feature.settings.sessionKey.isEmpty)
        XCTAssertTrue(feature.settings.cookieHeader.isEmpty)
        XCTAssertTrue(feature.settings.fixtureOnly)

        await feature.refresh()
        XCTAssertEqual(feature.appState.usage, initialUsage)

        let outcome = await feature.appState.sendChatGPTPing()
        XCTAssertNil(outcome)
        XCTAssertEqual(feature.appState.usage, initialUsage)
    }

    func testFixtureOnlyFeaturePersistsHistoryAtAnExplicitFixtureURL() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let historyDirectory = projectRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("fixture-history-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: historyDirectory) }
        let historyURL = historyDirectory.appendingPathComponent("gpt-usage-history.json")
        let feature = GPTFeatureState(fixtureOnly: true, historyFileURL: historyURL)
        let usage = try XCTUnwrap(feature.appState.usage)

        feature.history.record(usage, now: Date(timeIntervalSince1970: 1_700_000_000))

        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
    }
}
