import Foundation
import XCTest
@testable import GPTTrackerFeature

@MainActor
final class CodexAppServerProductionSourceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let scratchPath = ProcessInfo.processInfo.environment["HERMES_TEST_SCRATCH"]
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".hermes/cache/scratch", isDirectory: true)
                .path
        let scratchRoot = URL(fileURLWithPath: scratchPath, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        let scratchValues = try scratchRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard scratchValues.isSymbolicLink != true, scratchValues.isDirectory == true else {
            throw XCTSkip("test scratch root must be a non-symlink directory")
        }
        root = scratchRoot
            .appendingPathComponent("ais-production-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testModelDiscoveryUsesOnlyTheSavedIsolatedProfile() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Application Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try store.prepare()
        try savePrivateAuthFile(in: store)

        let invocationPath = root.appendingPathComponent("observed-codex-home")
        let fakeHelper = try writeFakeHelper()
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: fakeHelper,
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )

        let result = await source.fetchModelCatalog()
        let models = try XCTUnwrap(result)

        XCTAssertEqual(models.map(\.slug), ["gpt-fixture-a"])
        XCTAssertEqual(try String(contentsOf: invocationPath, encoding: .utf8), store.codexHomeURL.path)
    }

    func testCombinedFeatureRefreshUsesTheAppServerSourceWhenExplicitlyEnabled() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Feature Application Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try store.prepare()
        try savePrivateAuthFile(in: store)
        let invocationPath = root.appendingPathComponent("feature-observed-codex-home")
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: try writeFakeHelper(),
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )
        let defaults = UserDefaults(suiteName: GPTFeatureState.fixtureDefaultsSuiteName)!
        defaults.removePersistentDomain(forName: GPTFeatureState.fixtureDefaultsSuiteName)
        defer { defaults.removePersistentDomain(forName: GPTFeatureState.fixtureDefaultsSuiteName) }

        let feature = GPTFeatureState(
            fixtureOnly: true,
            codexAppServerSource: source,
            codexAppServerEnabled: true
        )
        await feature.appState.refreshCodexModelCatalog()

        XCTAssertEqual(feature.settings.availablePingModels.map(\.slug), ["gpt-fixture-a"])
        XCTAssertEqual(try String(contentsOf: invocationPath, encoding: .utf8), store.codexHomeURL.path)
    }

    func testCodexLoginRequiresProductionAppServerOptIn() {
        XCTAssertFalse(GPTFeatureState.codexLoginAllowed(
            fixtureOnly: false, sideBySideOfflineMode: false, codexAppServerEnabled: false
        ))
        XCTAssertFalse(GPTFeatureState.codexLoginAllowed(
            fixtureOnly: true, sideBySideOfflineMode: false, codexAppServerEnabled: true
        ))
        XCTAssertFalse(GPTFeatureState.codexLoginAllowed(
            fixtureOnly: false, sideBySideOfflineMode: true, codexAppServerEnabled: true
        ))
        XCTAssertTrue(GPTFeatureState.codexLoginAllowed(
            fixtureOnly: false, sideBySideOfflineMode: false, codexAppServerEnabled: true
        ))
    }

    func testCombinedFeatureKeepsAppServerCatalogDisabledByDefault() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Disabled Feature Application Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try store.prepare()
        try savePrivateAuthFile(in: store)
        let invocationPath = root.appendingPathComponent("disabled-feature-must-not-launch")
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: try writeFakeHelper(),
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )
        let defaults = UserDefaults(suiteName: GPTFeatureState.fixtureDefaultsSuiteName)!
        defaults.removePersistentDomain(forName: GPTFeatureState.fixtureDefaultsSuiteName)
        defer { defaults.removePersistentDomain(forName: GPTFeatureState.fixtureDefaultsSuiteName) }

        let feature = GPTFeatureState(fixtureOnly: true, codexAppServerSource: source)
        await feature.appState.refreshCodexModelCatalog()

        XCTAssertTrue(feature.settings.availablePingModels.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocationPath.path))
    }

    func testSideBySideOfflineCompositionUsesFixturesWithoutReadingOrWritingCredentials() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Offline Candidate Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try store.prepare()
        try savePrivateAuthFile(in: store)
        let invocationPath = root.appendingPathComponent("offline-mode-must-not-launch")
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: try writeFakeHelper(),
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )
        let suiteName = "ais-side-by-side-offline-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let historyURL = root.appendingPathComponent("offline-candidate-history.json")
        let feature = GPTFeatureState(
            fixtureOnly: false,
            codexAppServerSource: source,
            historyFileURL: historyURL,
            sideBySideOfflineMode: true,
            defaultsOverride: defaults,
            codexAppServerEnabled: true
        )

        let initialUsage = try XCTUnwrap(feature.appState.usage)
        await feature.appState.refreshUsage()
        await feature.appState.refreshCodexModelCatalog()

        XCTAssertEqual(initialUsage.tracks.map(\.preferenceID), [
            "codex-rolling-5h", "codex-weekly", "chatgpt-message-usage"
        ])
        XCTAssertEqual(feature.appState.usage, initialUsage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocationPath.path))
        XCTAssertTrue(feature.settings.sessionKey.isEmpty)
        XCTAssertTrue(feature.settings.cookieHeader.isEmpty)
        XCTAssertTrue(feature.settings.availablePingModels.isEmpty)
    }

    func testUsageRefreshReadsReportedWindowsFromTheIsolatedProfile() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Usage Application Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try store.prepare()
        try savePrivateAuthFile(in: store)
        let invocationPath = root.appendingPathComponent("usage-observed-codex-home")
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: try writeFakeHelper(),
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )

        let maybeUsage: GPTUsage? = await source.fetchUsageSnapshot()
        let usage = try XCTUnwrap(maybeUsage)

        XCTAssertEqual(usage.planType, "plus")
        XCTAssertEqual(usage.sourceWarnings, [])
        XCTAssertEqual(usage.tracks.map(\.preferenceID), ["codex-rolling-5h", "codex-weekly"])
        XCTAssertEqual(usage.tracks[0].usedPercentFraction, 23.5)
        XCTAssertEqual(usage.tracks[0].resetsAt, Date(timeIntervalSince1970: 2_000_001_000))
        XCTAssertEqual(usage.tracks[1].usedPercent, 42)
        XCTAssertEqual(usage.tracks[1].resetsAt, Date(timeIntervalSince1970: 2_000_604_800))
        XCTAssertEqual(try String(contentsOf: invocationPath, encoding: .utf8), store.codexHomeURL.path)
    }

    func testModelDiscoveryDoesNotLaunchWithoutSavedCredentials() async throws {
        let store = try CodexAppServerProfileStore(
            applicationSupportURL: root.appendingPathComponent("Application Support", isDirectory: true),
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        let invocationPath = root.appendingPathComponent("must-not-launch")
        let fakeHelper = try writeFakeHelper()
        let source = CodexAppServerProductionSource(
            profileStore: store,
            helperPath: fakeHelper,
            executablePath: "/usr/bin/true",
            arguments: [invocationPath.path]
        )

        let result = await source.fetchModelCatalog()
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: invocationPath.path))
    }

    private func savePrivateAuthFile(in store: CodexAppServerProfileStore) throws {
        let auth = store.codexHomeURL.appendingPathComponent("auth.json")
        try Data("{}".utf8).write(to: auth, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auth.path)
    }

    private func writeFakeHelper() throws -> String {
        let script = """
        #!/usr/bin/python3
        import json, os, sys
        with open(sys.argv[-1], "w") as output:
            output.write(os.environ.get("CODEX_HOME", "missing"))
        payload = {"verifiedAccount": {"planType": "plus", "usageBasedBilling": False}}
        if sys.argv[1] == "--models":
            payload["catalog"] = {"schemaVersion": 1, "status": "complete", "models": [
                {"slug": "gpt-fixture-a", "title": "Fixture A", "efforts": [
                    {"id": "low", "title": "Low"}
                ]}
            ]}
        else:
            payload["rateLimits"] = {
                "primary": {"windowDurationMins": 300, "usedPercent": 23.5, "resetsAt": 2000001000},
                "secondary": {"windowDurationMins": 10080, "usedPercent": 42, "resetsAt": 2000604800}
            }
        print(json.dumps(payload))
        """
        let helper = root.appendingPathComponent("fake-helper")
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper.path
    }
}
