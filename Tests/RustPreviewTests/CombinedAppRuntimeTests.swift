import XCTest
@testable import CombinedSessionTracker
@testable import GPTTrackerFeature
import TrackerDesignSystem

@MainActor
final class CombinedAppRuntimeTests: XCTestCase {
    func testOnlyPreviewBundleSelectsOfflineFixtureMode() {
        XCTAssertTrue(CombinedAppRuntime.isFixturePreview(bundleIdentifier: "com.proxsyi.sessiontracker.rustpreview"))
        XCTAssertFalse(CombinedAppRuntime.isFixturePreview(bundleIdentifier: "com.proxsyi.sessiontracker"))
        XCTAssertFalse(CombinedAppRuntime.isFixturePreview(bundleIdentifier: nil))
    }

    func testCandidateDefaultsToOfflineUnlessLiveProviderActionsAreExplicitlyEnabled() {
        XCTAssertTrue(CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker"]
        ))
        XCTAssertTrue(CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker", "--offline-side-by-side-test"]
        ))
        XCTAssertTrue(CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker", "--offline-side-by-side-test", "--allow-live-provider-actions"]
        ))
        XCTAssertFalse(CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker", "--allow-live-provider-actions"]
        ))
        XCTAssertFalse(CombinedAppRuntime.isOfflineSideBySideTest(
            bundleIdentifier: "com.proxsyi.sessiontracker",
            arguments: ["Session Tracker", "--allow-live-provider-actions"]
        ))
        XCTAssertFalse(CombinedAppRuntime.shouldReadStoredCredentials(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker"]
        ))
        XCTAssertTrue(CombinedAppRuntime.shouldReadStoredCredentials(
            bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier,
            arguments: ["Session Tracker", "--allow-live-provider-actions"]
        ))
        XCTAssertTrue(CombinedAppRuntime.shouldReadStoredCredentials(
            bundleIdentifier: "com.proxsyi.sessiontracker",
            arguments: []
        ))
    }

    func testCodexAppServerOnlyEnabledForSideBySideCandidate() {
        XCTAssertTrue(
            CombinedAppRuntime.usesCodexAppServer(
                bundleIdentifier: CombinedAppRuntime.sideBySideCandidateBundleIdentifier
            )
        )
        XCTAssertFalse(
            CombinedAppRuntime.usesCodexAppServer(bundleIdentifier: "com.proxsyi.sessiontracker")
        )
        XCTAssertFalse(CombinedAppRuntime.usesCodexAppServer(bundleIdentifier: nil))
    }

    func testOfflineCandidateCannotConfigureOrVerifyNotifications() {
        let candidate = CombinedAppRuntime.sideBySideCandidateBundleIdentifier
        let offlineArguments = ["Session Tracker"]
        var configureCallCount = 0

        XCTAssertFalse(CombinedAppRuntime.shouldConfigureNotifications(
            bundleIdentifier: candidate,
            arguments: offlineArguments
        ))
        XCTAssertFalse(CombinedAppRuntime.allowsNotificationVerification(
            bundleIdentifier: candidate,
            arguments: offlineArguments
        ))
        CombinedAppRuntime.configureNotificationsIfAllowed(
            bundleIdentifier: candidate,
            arguments: offlineArguments
        ) {
            configureCallCount += 1
        }
        XCTAssertEqual(configureCallCount, 0)

        let liveArguments = ["Session Tracker", "--allow-live-provider-actions"]
        XCTAssertTrue(CombinedAppRuntime.shouldConfigureNotifications(
            bundleIdentifier: candidate,
            arguments: liveArguments
        ))
        XCTAssertTrue(CombinedAppRuntime.allowsNotificationVerification(
            bundleIdentifier: candidate,
            arguments: liveArguments
        ))
        XCTAssertFalse(CombinedAppRuntime.shouldConfigureNotifications(
            bundleIdentifier: CombinedAppRuntime.fixturePreviewBundleIdentifier,
            arguments: []
        ))
    }

    func testPreviewDefaultsDomainIsDistinctFromProductionDomains() {
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, "com.proxsyi.claudesessionpinger")
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, "com.proxsyi.sessiontracker")
        XCTAssertNotEqual(CombinedAppRuntime.claudeDefaultsSuiteName, GPTFeatureState.fixtureDefaultsSuiteName)
    }

    func testPreviewDefaultsCreationFailsClosedWhenIsolatedSuiteIsUnavailable() {
        XCTAssertThrowsError(try CombinedAppRuntime.makeIsolatedDefaults(suiteName: "fixture-suite") { _ in nil })
    }

    func testSideBySideClaudeFixtureUsesMatchedPercentagesAndFutureResets() {
        let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = CombinedAppRuntime.sideBySideClaudeUsage(observedAt: observedAt)

        XCTAssertEqual(usage.planType, "fixture-plan")
        XCTAssertEqual(usage.sessionPercent, 34)
        XCTAssertEqual(usage.weeklyPercent, 12)
        XCTAssertEqual(usage.fetchedAt, observedAt)
        XCTAssertEqual(usage.sessionResetsAt, observedAt.addingTimeInterval(7_200))
        XCTAssertEqual(usage.weeklyResetsAt, observedAt.addingTimeInterval(259_200))
    }

    func testSideBySideCandidateHistoryUsesPrivateBundleScopedStorage() throws {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hermes/cache/scratch/session-tracker-history-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        let productionFolder = support.appendingPathComponent("ClaudeSessionPinger", isDirectory: true)
        try FileManager.default.createDirectory(at: productionFolder, withIntermediateDirectories: true)
        let productionSentinel = productionFolder.appendingPathComponent("history.json")
        let sentinelData = Data("installed-app-history".utf8)
        try sentinelData.write(to: productionSentinel)
        let productionWeeklySentinel = productionFolder.appendingPathComponent("usage-history.json")
        let weeklySentinelData = Data("installed-claude-weekly-history".utf8)
        try weeklySentinelData.write(to: productionWeeklySentinel)
        let productionGPTFolder = support.appendingPathComponent("GPTUsageTracker", isDirectory: true)
        try FileManager.default.createDirectory(at: productionGPTFolder, withIntermediateDirectories: true)
        let productionGPTSentinel = productionGPTFolder.appendingPathComponent("usage-history.json")
        let gptSentinelData = Data("installed-gpt-history".utf8)
        try gptSentinelData.write(to: productionGPTSentinel)

        let candidateRoot = support.appendingPathComponent("SessionTrackerCandidates", isDirectory: true)
        let candidateDirectory = candidateRoot
            .appendingPathComponent("com.proxsyi.sessiontracker.appserver-candidate", isDirectory: true)
        try FileManager.default.createDirectory(
            at: candidateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )

        let candidateURL = try XCTUnwrap(CombinedAppRuntime.selectedHistoryURL(
            named: "gpt-usage-history.json",
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate",
            applicationSupportURL: support
        ))
        let candidateStatsURL = try XCTUnwrap(CombinedAppRuntime.selectedHistoryURL(
            named: "claude-ping-history.json",
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate",
            applicationSupportURL: support
        ))
        let candidateWeeklyURL = try XCTUnwrap(CombinedAppRuntime.selectedHistoryURL(
            named: "claude-weekly-history.json",
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate",
            applicationSupportURL: support
        ))

        XCTAssertNil(CombinedAppRuntime.selectedHistoryURL(
            named: "gpt-usage-history.json",
            bundleIdentifier: "com.proxsyi.sessiontracker",
            applicationSupportURL: support
        ))
        XCTAssertEqual(candidateURL.deletingLastPathComponent(), candidateStatsURL.deletingLastPathComponent())
        XCTAssertEqual(candidateURL.deletingLastPathComponent(), candidateWeeklyURL.deletingLastPathComponent())
        XCTAssertNotEqual(candidateURL, candidateStatsURL)
        XCTAssertNotEqual(candidateURL, candidateWeeklyURL)
        XCTAssertEqual(candidateURL.path, support
            .appendingPathComponent("SessionTrackerCandidates", isDirectory: true)
            .appendingPathComponent("com.proxsyi.sessiontracker.appserver-candidate", isDirectory: true)
            .appendingPathComponent("gpt-usage-history.json").path)
        let now = Date()
        StatsStore(fileURL: candidateStatsURL).addRecord(success: true, summary: "candidate")
        TrackerWeeklyHistoryStore(storageFolder: "SessionTrackerCandidates", fileURL: candidateWeeklyURL)
            .record(trackID: "claude-weekly", percent: 23, reset: now.addingTimeInterval(86_400), now: now)
        UsageHistoryStore(fileURL: candidateURL)
            .record(trackID: "codex-weekly", percent: 31, reset: now.addingTimeInterval(86_400), now: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateStatsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateWeeklyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))
        XCTAssertEqual(try Data(contentsOf: productionSentinel), sentinelData)
        XCTAssertEqual(try Data(contentsOf: productionWeeklySentinel), weeklySentinelData)
        XCTAssertEqual(try Data(contentsOf: productionGPTSentinel), gptSentinelData)
        let candidatePermissions = try FileManager.default.attributesOfItem(atPath: candidateDirectory.path)[.posixPermissions] as? NSNumber
        let rootPermissions = try FileManager.default.attributesOfItem(atPath: candidateRoot.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual((candidatePermissions?.intValue ?? -1) & 0o7777, 0o700)
        XCTAssertEqual((rootPermissions?.intValue ?? -1) & 0o7777, 0o700)
    }
}
