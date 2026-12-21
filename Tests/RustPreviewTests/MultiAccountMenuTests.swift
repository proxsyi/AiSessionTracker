import XCTest
import SwiftUI
@testable import CombinedSessionTrackerRustPreview

/// Exercises the actual preview menu entry point: `MultiAccountMenuBridge`
/// spawning the real built `ais-multi-account-menu` binary, the same path
/// `MultiAccountMenuSection` uses inside `RustPreviewRootView`, plus the
/// versioned atomic `MultiAccountStoreFile` persistence layer. Build the
/// helper first with `cargo build --offline` in `RustCore/`;
/// `testHelperMissingFailsClosedWithoutThrowingAProcessCrash` and the
/// timeout test instead inject a bogus/slow helper and need no build.
final class MultiAccountMenuTests: XCTestCase {
    private var bridge: MultiAccountMenuBridge { MultiAccountMenuBridge() }

    private var projectFixturesDirectory: URL {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return projectRoot.appendingPathComponent(".build/test-fixtures/multi-account-menu", isDirectory: true)
    }

    private func requireHelperBuilt() throws {
        let path = MultiAccountMenuBridge.defaultHelperURL().path
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: path),
            "ais-multi-account-menu not built; run `cargo build --offline` in RustCore/ first (path: \(path))"
        )
    }

    /// A disposable store file under a per-test project-local fixture directory.
    /// Never the real Application Support location; removed in `tearDown`.
    private func disposableStoreFile() -> MultiAccountStoreFile {
        let dir = projectFixturesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let url = dir.appendingPathComponent("multi-account-store.v1.json")
        disposableDirectories.append(dir)
        return MultiAccountStoreFile(fileURL: url)
    }

    private var disposableDirectories: [URL] = []

    func testDisposableStoreFilesStayInsideProjectFixtures() {
        let file = disposableStoreFile()
        let expectedRoot = projectFixturesDirectory.standardizedFileURL.path + "/"
        XCTAssertTrue(file.fileURL.standardizedFileURL.path.hasPrefix(expectedRoot))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.fileURL.deletingLastPathComponent().path))
    }

    override func tearDown() {
        for dir in disposableDirectories { try? FileManager.default.removeItem(at: dir) }
        disposableDirectories = []
        super.tearDown()
    }

    private func fixtureProfiles(for provider: MultiAccountProvider) -> [MultiAccountProfile] {
        let prefix = provider.rawValue
        return [
            MultiAccountProfile(
                id: "\(prefix):work", provider: provider, label: "Work", email: "work@example.com",
                workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn,
                scheduleOwner: "\(prefix)-work-schedule"
            ),
            MultiAccountProfile(
                id: "\(prefix):personal", provider: provider, label: "Personal", email: "me@example.com",
                workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn,
                scheduleOwner: "\(prefix)-personal-schedule"
            )
        ]
    }

    private func fixtureReadings(for provider: MultiAccountProvider) -> [MultiAccountReading] {
        let prefix = provider.rawValue
        return [
            MultiAccountReading(
                accountId: "\(prefix):work", window: .fiveHour, scope: "\(prefix):five_hour:v1",
                usedPercent: 24, totalCapacity: nil, resetsAtUnix: 1_797_009_000, freshness: .fresh, refreshFailed: false
            ),
            MultiAccountReading(
                accountId: "\(prefix):personal", window: .fiveHour, scope: "\(prefix):five_hour:v1",
                usedPercent: 91, totalCapacity: nil, resetsAtUnix: 1_797_012_600, freshness: .stale, refreshFailed: false
            ),
            MultiAccountReading(
                accountId: "\(prefix):work", window: .weekly, scope: "\(prefix):weekly:v1",
                usedPercent: 40, totalCapacity: nil, resetsAtUnix: 1_797_600_000, freshness: .fresh, refreshFailed: false
            )
        ]
    }

    // MARK: - Missing helper fails closed

    func testHelperMissingFailsClosedWithoutThrowingAProcessCrash() async {
        let bogus = MultiAccountMenuBridge(helperURL: URL(fileURLWithPath: "/nonexistent/ais-multi-account-menu"))
        do {
            _ = try await bogus.resolveWindows(provider: .claude, accounts: [], selection: .combined, readings: [])
            XCTFail("expected helperMissing")
        } catch {
            XCTAssertEqual(error as? MultiAccountBridgeError, .helperMissing(bogus.helperURL.path))
        }
    }

    // MARK: - Bounded / nonblocking: a hanging helper is killed, not awaited forever

    func testSlowHelperIsTerminatedAtTheBoundAndNeverHangsTheCaller() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("ais-multi-account-menu-slow-\(UUID().uuidString)")
        try "#!/bin/sh\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }

        let bounded = MultiAccountMenuBridge(helperURL: script, timeout: 0.3)
        let start = Date()
        do {
            _ = try await bounded.resolveWindows(provider: .claude, accounts: [], selection: .combined, readings: [])
            XCTFail("expected timedOut")
        } catch {
            XCTAssertEqual(error as? MultiAccountBridgeError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "a bounded helper call must not wait anywhere near the full hang duration")
    }

    // MARK: - Combined: partial coverage, never zero

    func testCombinedSelectionReportsPartialCoverageForBothWindowsWithoutFakingZero() async throws {
        try requireHelperBuilt()
        for provider in MultiAccountProvider.allCases {
            let accounts = fixtureProfiles(for: provider)
            let readings = fixtureReadings(for: provider)
            let result = try await bridge.resolveWindows(
                provider: provider, accounts: accounts, selection: .combined, readings: readings
            )
            XCTAssertEqual(result.fiveHour.value.state, .partial, "\(provider)")
            XCTAssertEqual(result.fiveHour.value.usedPercent, 24, "\(provider)")
            XCTAssertEqual(result.fiveHour.value.covered, 1, "\(provider)")
            XCTAssertEqual(result.fiveHour.value.total, 2, "\(provider)")
            XCTAssertTrue(
                result.fiveHour.excluded.contains { $0.accountId == "\(provider.rawValue):personal" && $0.reason == "stale" },
                "\(provider)"
            )
            XCTAssertEqual(result.weekly.value.state, .partial, "\(provider)")
            XCTAssertEqual(result.weekly.value.usedPercent, 40, "\(provider)")
            XCTAssertEqual(result.weekly.value.covered, 1, "\(provider)")
            XCTAssertNotEqual(result.weekly.value.displayLabel, "0%", "\(provider)")
        }
    }

    // MARK: - Specific selection ignores every other account

    func testSpecificSelectionNeverBlendsInTheOtherAccount() async throws {
        try requireHelperBuilt()
        let accounts = fixtureProfiles(for: .claude)
        let readings = fixtureReadings(for: .claude)
        let result = try await bridge.resolveWindows(
            provider: .claude, accounts: accounts, selection: .specific("claude:work"), readings: readings
        )
        XCTAssertEqual(result.fiveHour.value.state, .full)
        XCTAssertEqual(result.fiveHour.value.usedPercent, 24)
        XCTAssertEqual(result.weekly.value.state, .full)
        XCTAssertEqual(result.weekly.value.usedPercent, 40)
    }

    // MARK: - Independent per-account reset times

    func testAccountResetTimesStayIndependentAcrossAccounts() async throws {
        try requireHelperBuilt()
        let accounts = fixtureProfiles(for: .codex)
        let readings = fixtureReadings(for: .codex)
        let result = try await bridge.resolveWindows(provider: .codex, accounts: accounts, selection: .combined, readings: readings)
        XCTAssertEqual(result.fiveHour.accountResetTimes["codex:work"] ?? nil, 1_797_009_000)
        XCTAssertEqual(result.fiveHour.accountResetTimes["codex:personal"] ?? nil, 1_797_012_600)
    }

    // MARK: - Duplicate identity / ambiguous display name only

    func testCheckAccountsFlagsDuplicateEmailWithinTheSameProvider() async throws {
        try requireHelperBuilt()
        let first = MultiAccountProfile(
            id: "claude:a", provider: .claude, label: "A", email: "shared@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "a-sched"
        )
        let duplicate = MultiAccountProfile(
            id: "claude:b", provider: .claude, label: "B", email: "Shared@Example.com ",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "b-sched"
        )
        let sameEmailOtherProvider = MultiAccountProfile(
            id: "codex:a", provider: .codex, label: "Codex A", email: "shared@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "codex-a-sched"
        )
        let results = try await bridge.checkAccounts([first, duplicate, sameEmailOtherProvider])
        XCTAssertTrue(results[0].accepted)
        XCTAssertFalse(results[1].accepted)
        XCTAssertEqual(results[1].reason, "duplicateIdentity")
        XCTAssertEqual(results[1].existingId, "claude:a")
        XCTAssertTrue(results[2].accepted)
    }

    func testCheckAccountsNeverMergesOnDisplayNameAloneButFlagsItAsAmbiguous() async throws {
        try requireHelperBuilt()
        let first = MultiAccountProfile(
            id: "claude:a", provider: .claude, label: "A", email: nil,
            workspaceId: nil, workspaceDisplayName: "Acme Co", authState: .signedIn, scheduleOwner: "a-sched"
        )
        let sameDisplayNameDistinctWorkspace = MultiAccountProfile(
            id: "claude:b", provider: .claude, label: "B", email: "distinct@example.com",
            workspaceId: nil, workspaceDisplayName: "acme co", authState: .signedIn, scheduleOwner: "b-sched"
        )
        let results = try await bridge.checkAccounts([first, sameDisplayNameDistinctWorkspace])
        XCTAssertTrue(results[0].accepted)
        XCTAssertTrue(results[1].accepted, "a shared display name alone must never block add or merge")
        XCTAssertEqual(results[1].ambiguousIdentityMatches, ["claude:a"])
    }

    // MARK: - Migration preserves schedule ownership

    func testMigrateLegacySingleAccountNeverReassignsScheduleOwnerOrRefreshes() async throws {
        try requireHelperBuilt()
        let migrated = try await bridge.migrateLegacySingleAccount(
            provider: .codex, email: "owner@example.com", workspaceDisplayName: "Acme",
            scheduleOwner: "pre-existing-codex-schedule-owner", signedIn: true
        )
        XCTAssertEqual(migrated.scheduleOwner, "pre-existing-codex-schedule-owner")
        XCTAssertEqual(migrated.authState, .signedIn)
        XCTAssertEqual(migrated.id, "codex:migrated-default")
    }

    // MARK: - Display label never fakes a number

    func testDisplayLabelForUnavailableIsNeverAPercent() {
        let value = MultiAccountWindowValue(state: .unavailable, usedPercent: nil, method: nil, covered: nil, total: nil)
        XCTAssertEqual(value.displayLabel, "Unavailable")
        XCTAssertNil(value.percentForBar)
    }

    func testDisplayLabelLabelsAPlainAverageAsSuchRatherThanAWeightedTotal() {
        let value = MultiAccountWindowValue(state: .full, usedPercent: 30, method: "average", covered: 2, total: 2)
        XCTAssertTrue(value.displayLabel.contains("average"), value.displayLabel)
    }

    // MARK: - Selection tag round-trip

    func testMenuSelectionTagRoundTripsForSpecificAndCombined() {
        XCTAssertEqual(MultiAccountMenuSelection(tag: MultiAccountMenuSelection.combinedTag), .combined)
        XCTAssertEqual(MultiAccountMenuSelection(tag: "claude:work"), .specific("claude:work"))
    }

    // MARK: - Mutation failure categories (what MultiAccountMenuSection now surfaces instead of swallowing)

    /// Process-boundary failure on a store mutation: the bridge throws
    /// rather than returning any result, so the caller has a real error
    /// to show — this is the category `MultiAccountMenuSection.
    /// applyMutation` catches and puts in `mutationError`.
    func testApplyStoreOperationThrowsOnAProcessBoundaryFailureRatherThanReturningAFalseResult() async {
        let bogus = MultiAccountMenuBridge(helperURL: URL(fileURLWithPath: "/nonexistent/ais-multi-account-menu"))
        do {
            _ = try await bogus.applyStoreOperation(.removeProfile(id: "claude:a"), to: .empty)
            XCTFail("expected helperMissing")
        } catch {
            XCTAssertEqual(error as? MultiAccountBridgeError, .helperMissing(bogus.helperURL.path))
        }
    }

    /// Expected domain rejection on a store mutation: `ok == false`
    /// with a named reason, not a thrown error and not a silently
    /// discarded attempt — the other category `applyMutation` surfaces.
    func testApplyStoreOperationReturnsOkFalseWithANamedReasonOnADuplicateIdRatherThanThrowing() async throws {
        try requireHelperBuilt()
        var storeWithOneProfile = MultiAccountStore.empty
        storeWithOneProfile.profiles.append(MultiAccountProfile(
            id: "claude:dup", provider: .claude, label: "Existing", email: "existing@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "existing-sched"
        ))
        let duplicateIdProfile = MultiAccountProfile(
            id: "claude:dup", provider: .claude, label: "Different label, same id", email: "other@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "other-sched"
        )
        let result = try await bridge.applyStoreOperation(.addProfile(duplicateIdProfile), to: storeWithOneProfile)
        XCTAssertFalse(result.ok)
        XCTAssertNotNil(result.error?.kind, "a rejected mutation must carry a reason the UI can show")
        XCTAssertEqual(storeWithOneProfile.profiles.count, 1, "a rejected add must never have been persisted by the caller")
    }

    func testPartialProviderIdentityRequiresReviewBeforeStoreAdd() async throws {
        try requireHelperBuilt()
        let reviewBridge = bridge
        let bound = MultiAccountProfile(
            id: "codex:bound", provider: .codex, label: "Bound", email: "shared@example.com",
            providerAccountId: "provider-account-1", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "bound-schedule"
        )
        let candidate = MultiAccountProfile(
            id: "codex:unbound", provider: .codex, label: "Unbound", email: "SHARED@example.com",
            providerAccountId: nil, workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "unbound-schedule"
        )
        let added = try await reviewBridge.applyStoreOperation(.addProfile(bound), to: .empty)
        let existingStore = try XCTUnwrap(added.store)

        let blocked = try await reviewBridge.applyStoreOperation(.addProfile(candidate), to: existingStore)
        XCTAssertFalse(blocked.ok)
        XCTAssertEqual(blocked.error?.kind, "ambiguousIdentity")
        XCTAssertEqual(blocked.error?.existingIDs, [bound.id])
        XCTAssertEqual(existingStore.profiles.count, 1)

        let confirmed = try await reviewBridge.applyStoreOperation(
            .addProfileAfterIdentityReview(candidate, reviewedIDs: [bound.id]),
            to: existingStore
        )
        XCTAssertTrue(confirmed.ok)
        XCTAssertEqual(confirmed.store?.profiles.map(\.id), [bound.id, candidate.id])
        XCTAssertEqual(confirmed.outcome?.ambiguousIdentityMatches, [bound.id])
    }

    // MARK: - Versioned atomic persistence

    @MainActor
    func testFailedStoreWriteDoesNotPublishMutationToInMemoryState() throws {
        let disposableFile = disposableStoreFile()
        let failingFile = MultiAccountStoreFile(
            fileURL: disposableFile.fileURL.deletingLastPathComponent()
        )
        let nextStore = MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: fixtureProfiles(for: .codex),
            selections: [],
            migratedProviders: []
        )
        var inMemoryStore = MultiAccountStore.empty
        let binding = Binding(
            get: { inMemoryStore },
            set: { inMemoryStore = $0 }
        )
        let section = MultiAccountMenuSection(
            bridge: MultiAccountMenuBridge(helperURL: URL(fileURLWithPath: "/nonexistent/helper")),
            storeFile: failingFile,
            store: binding,
            providers: [.codex]
        )

        XCTAssertThrowsError(try section.persist(nextStore))
        XCTAssertEqual(inMemoryStore, .empty, "a failed disk write must not publish an in-memory mutation")
    }

    func testStoreFileRoundTripsThroughSaveAndLoad() throws {
        let file = disposableStoreFile()
        XCTAssertEqual(file.load(), .empty, "a missing file loads as empty, never crashes")
        var store = MultiAccountStore.empty
        store.profiles.append(MultiAccountProfile(
            id: "claude:a", provider: .claude, label: "A", email: "a@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "a-sched"
        ))
        try file.save(store)
        XCTAssertEqual(file.load(), store)
    }

    func testProviderIdentityRoundTripsWithoutReplacingStableLocalProfileID() async throws {
        try requireHelperBuilt()
        let profile = MultiAccountProfile(
            id: "claude:local-profile-7", provider: .claude, label: "Work", email: nil,
            providerAccountId: "private-account-scope-7", workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "work-schedule"
        )

        let result = try await bridge.applyStoreOperation(.addProfile(profile), to: .empty)
        let savedProfile = try XCTUnwrap(result.store?.profiles.first)

        XCTAssertTrue(result.ok)
        XCTAssertEqual(savedProfile.id, profile.id)
        XCTAssertEqual(savedProfile.providerAccountId, "private-account-scope-7")
    }

    func testBindingObservedProviderIdentityPreservesLocalProfileAndScheduleIDs() async throws {
        try requireHelperBuilt()
        let profile = MultiAccountProfile(
            id: "codex:local-profile", provider: .codex, label: "Work", email: nil,
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "codex-local-schedule"
        )
        var store = MultiAccountStore.empty
        store.profiles = [profile]

        let result = try await bridge.applyStoreOperation(
            .bindProviderIdentity(id: profile.id, providerAccountId: "observed-account-7"),
            to: store
        )
        let saved = try XCTUnwrap(result.store?.profiles.first)

        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.outcome?.kind, "identityBound")
        XCTAssertEqual(saved.id, profile.id)
        XCTAssertEqual(saved.scheduleOwner, profile.scheduleOwner)
        XCTAssertEqual(saved.providerAccountId, "observed-account-7")
        XCTAssertEqual(saved.authState, .signedIn)
    }

    func testCodexProfileOrderCanBeChangedAndSurvivesStoreReload() async throws {
        try requireHelperBuilt()
        let file = disposableStoreFile()
        let claudeProfiles = fixtureProfiles(for: .claude)
        let codexProfiles = fixtureProfiles(for: .codex)
        let initial = MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [claudeProfiles[0], codexProfiles[0], claudeProfiles[1], codexProfiles[1]],
            selections: [
                MultiAccountSelectionEntry(provider: "codex", tag: "codex:work"),
                MultiAccountSelectionEntry(provider: "claude", tag: "claude:personal")
            ],
            migratedProviders: ["claude"]
        )
        try file.save(initial)

        let result = try await bridge.applyStoreOperation(
            .reorderProfiles(provider: .codex, accountIDs: ["codex:personal", "codex:work"]),
            to: file.load()
        )
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.outcome?.kind, "reordered")
        try file.save(try XCTUnwrap(result.store))

        let reloaded = file.load()
        XCTAssertEqual(reloaded.profiles(for: .codex).map(\.id), ["codex:personal", "codex:work"])
        XCTAssertEqual(reloaded.profiles(for: .claude).map(\.id), ["claude:work", "claude:personal"])
        XCTAssertEqual(reloaded.selection(for: .codex), .specific("codex:work"))
        XCTAssertEqual(reloaded.selection(for: .claude), .specific("claude:personal"))
        XCTAssertEqual(reloaded.migratedProviders, ["claude"])
    }

    func testCodexProfileOrderRejectsAnIncompleteListWithoutPersistingIt() async throws {
        try requireHelperBuilt()
        let file = disposableStoreFile()
        let profiles = fixtureProfiles(for: .codex)
        let initial = MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: profiles,
            selections: [],
            migratedProviders: []
        )
        try file.save(initial)

        let result = try await bridge.applyStoreOperation(
            .reorderProfiles(provider: .codex, accountIDs: ["codex:work"]),
            to: file.load()
        )
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error?.kind, "invalidProfileOrder")
        XCTAssertEqual(file.load(), initial, "a rejected reorder must never be written")
    }

    func testStoreFileFailsClosedToEmptyOnUnsupportedSchemaVersionRatherThanMisreadingIt() throws {
        let file = disposableStoreFile()
        let corrupted = """
        {"schemaVersion":99,"profiles":[],"selections":[],"migratedProviders":[]}
        """
        try corrupted.write(to: file.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(file.load(), .empty)
    }

    func testStoreFileFailsClosedToEmptyOnCorruptJsonRatherThanCrashing() throws {
        let file = disposableStoreFile()
        try "{not valid json".write(to: file.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(file.load(), .empty)
    }

    // MARK: - Disposable-profile acceptance: add, migrate, "restart", provider separation

    /// Full offline flow against the real `--fixture-store` process
    /// boundary and a disposable on-disk store file: migrate Claude,
    /// "restart" (a fresh `MultiAccountStoreFile`/bridge pair reading the
    /// same file back, exactly like relaunching the app), add and remove
    /// a second disposable Claude profile, and migrate Codex — verifying
    /// Claude's profiles, selection, and schedule owner are untouched by
    /// every Codex-only step.
    func testDisposableProfileAcceptanceAddMigrateRestartAndProviderSeparation() async throws {
        try requireHelperBuilt()
        let file = disposableStoreFile()

        // Step 1: one-time legacy migration for Claude only, then persist.
        let migrateOp = MultiAccountStoreOperation.migrateOnce(
            provider: .claude, email: "owner@example.com", workspaceDisplayName: "Acme",
            scheduleOwner: "pre-existing-claude-schedule-owner", signedIn: true
        )
        let afterMigrate = try await bridge.applyStoreOperation(migrateOp, to: file.load())
        XCTAssertTrue(afterMigrate.ok)
        XCTAssertEqual(afterMigrate.outcome?.kind, "migrated")
        try file.save(XCTUnwrap(afterMigrate.store))

        // Step 2 ("restart"): fresh bridge + store-file instances reading
        // the same persisted file back in, exactly like a relaunch.
        let restartedFile = MultiAccountStoreFile(fileURL: file.fileURL)
        let restartedBridge = MultiAccountMenuBridge()
        let reloaded = restartedFile.load()
        XCTAssertEqual(reloaded.profiles.count, 1)
        XCTAssertTrue(reloaded.hasMigrated(.claude))

        // Step 3: add a disposable second Claude profile after "restart".
        let secondProfile = MultiAccountProfile(
            id: "claude:second", provider: .claude, label: "Second (disposable)", email: "second@example.com",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "claude-second-schedule"
        )
        let afterAdd = try await restartedBridge.applyStoreOperation(.addProfile(secondProfile), to: reloaded)
        XCTAssertTrue(afterAdd.ok)
        try restartedFile.save(try XCTUnwrap(afterAdd.store))
        XCTAssertEqual(restartedFile.load().profiles(for: .claude).count, 2)

        // Step 4 (provider separation): migrate Codex independently.
        let codexOp = MultiAccountStoreOperation.migrateOnce(
            provider: .codex, email: "codex-owner@example.com", workspaceDisplayName: nil,
            scheduleOwner: "pre-existing-codex-schedule-owner", signedIn: true
        )
        let afterCodex = try await restartedBridge.applyStoreOperation(codexOp, to: restartedFile.load())
        XCTAssertTrue(afterCodex.ok)
        let finalStore = try XCTUnwrap(afterCodex.store)
        try restartedFile.save(finalStore)

        XCTAssertEqual(finalStore.profiles(for: .claude).count, 2, "Codex migration never touched Claude's profiles")
        XCTAssertEqual(finalStore.profiles(for: .codex).count, 1)
        let migratedClaude = try XCTUnwrap(finalStore.profiles.first { $0.id == "claude:migrated-default" })
        XCTAssertEqual(migratedClaude.scheduleOwner, "pre-existing-claude-schedule-owner", "Claude's schedule owner survived the later Codex-only step")
        let migratedCodex = try XCTUnwrap(finalStore.profiles.first { $0.id == "codex:migrated-default" })
        XCTAssertEqual(migratedCodex.scheduleOwner, "pre-existing-codex-schedule-owner")

        // Step 5: remove the disposable second Claude profile.
        let afterRemove = try await restartedBridge.applyStoreOperation(.removeProfile(id: "claude:second"), to: finalStore)
        XCTAssertTrue(afterRemove.ok)
        let afterRemoveStore = try XCTUnwrap(afterRemove.store)
        try restartedFile.save(afterRemoveStore)
        XCTAssertEqual(afterRemoveStore.profiles(for: .claude).count, 1)
        XCTAssertEqual(afterRemoveStore.profiles(for: .codex).count, 1, "removing a Claude profile never touches Codex's")

        // Step 6: one more "restart", replaying the already-applied Claude
        // migration — idempotent, never a duplicate, never retriggered.
        let secondRestartFile = MultiAccountStoreFile(fileURL: file.fileURL)
        let replay = try await restartedBridge.applyStoreOperation(migrateOp, to: secondRestartFile.load())
        XCTAssertEqual(replay.outcome?.kind, "alreadyMigrated")
        XCTAssertEqual(replay.store?.profiles(for: .claude).count, 1)
    }

    // MARK: - Production wiring: the main usage card is driven by real accounts

    /// `MultiAccountFixtures.readings` is what the main usage card (not
    /// just the management section) now resolves through. Every actual
    /// profile must get its own reading keyed by its own id — not a
    /// single hardcoded stand-in — and that reading's shape must reflect
    /// the profile's own auth state honestly: signedIn is fresh and
    /// eligible, failed is fresh-but-refreshFailed (excluded, not
    /// combined), stub/signedOut is unknown (no fabricated reading for
    /// an account with no real session).
    func testFixtureReadingsAreKeyedToEachRealProfileAndReflectItsOwnAuthStateHonestly() async throws {
        try requireHelperBuilt()
        let profiles = [
            MultiAccountProfile(id: "claude:work", provider: .claude, label: "Work", email: "work@example.com",
                                 workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn, scheduleOwner: "work-sched"),
            MultiAccountProfile(id: "claude:broken", provider: .claude, label: "Broken", email: "broken@example.com",
                                 workspaceId: nil, workspaceDisplayName: nil, authState: .failed, scheduleOwner: "broken-sched"),
            MultiAccountProfile(id: "claude:new", provider: .claude, label: "New", email: nil,
                                 workspaceId: nil, workspaceDisplayName: nil, authState: .stub, scheduleOwner: "new-sched")
        ]
        let readings = MultiAccountFixtures.readings(for: .claude, accounts: profiles)

        let workReadings = readings.filter { $0.accountId == "claude:work" }
        XCTAssertEqual(workReadings.count, 2, "one reading per window for a real profile, not a shared stand-in id")
        XCTAssertTrue(workReadings.allSatisfy { $0.freshness == .fresh && !$0.refreshFailed && $0.usedPercent != nil })

        let brokenReadings = readings.filter { $0.accountId == "claude:broken" }
        XCTAssertTrue(brokenReadings.allSatisfy { $0.refreshFailed }, "a failed account's reading must be marked refreshFailed, not silently dropped or combined")

        let newReadings = readings.filter { $0.accountId == "claude:new" }
        XCTAssertTrue(newReadings.allSatisfy { $0.freshness == .unknown && $0.usedPercent == nil }, "a stub account with no real session must not get a fabricated percentage")

        // Feed it through the real combine pipeline exactly like the
        // main usage card does: the signed-in account contributes, the
        // failed and stub accounts are excluded with named reasons, and
        // coverage is reported as partial across all three known
        // accounts — never silently folded into a misleadingly-full result.
        let result = try await bridge.resolveWindows(
            provider: .claude, accounts: profiles, selection: .combined, readings: readings
        )
        XCTAssertEqual(result.fiveHour.value.state, .partial, "expected partial coverage with one eligible account out of three known")
        XCTAssertEqual(result.fiveHour.value.covered, 1)
        XCTAssertEqual(result.fiveHour.value.total, 3)
        XCTAssertTrue(result.fiveHour.excluded.contains { $0.accountId == "claude:broken" && $0.reason == "refreshFailed" })
        XCTAssertTrue(result.fiveHour.excluded.contains { $0.accountId == "claude:new" && $0.reason == "unknown" })
    }

    /// A profile with no reading at all (not represented by
    /// `MultiAccountFixtures` for some other provider, or simply not
    /// covered yet) must resolve Unavailable for that provider rather
    /// than crash or silently show a 0%.
    func testFixtureReadingsForAProviderWithNoAccountsYetResolveUnavailableNotZero() async throws {
        try requireHelperBuilt()
        let result = try await bridge.resolveWindows(
            provider: .codex, accounts: [], selection: .combined,
            readings: MultiAccountFixtures.readings(for: .codex, accounts: [])
        )
        XCTAssertEqual(result.fiveHour.value.state, .unavailable, "expected unavailable with zero known accounts")
    }
}
