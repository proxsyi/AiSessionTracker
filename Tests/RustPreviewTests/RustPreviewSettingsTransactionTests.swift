import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewSettingsTransactionTests: XCTestCase {
    @MainActor
    func testMenuAndNotificationsStayInDraftUntilSaveAndUndoReturnsClean() throws {
        let suite = "tracker.settings.transaction." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let draft = RustPreviewSettingsPreferencesDraft()
        let alert = draft.bool("codexMaster") { defaults.object(forKey: "codexMaster") as? Bool ?? true }
        let menu = draft.string("menuCodexWindow") { defaults.string(forKey: "menuCodexWindow") ?? "session" }
        let thresholds = draft.thresholds("codexFiveHourThresholds") {
            Set(defaults.array(forKey: "codexFiveHourThresholds") as? [Int] ?? [50, 90])
        }
        alert.wrappedValue = false
        menu.wrappedValue = "weekly"
        thresholds.wrappedValue = []
        XCTAssertTrue(draft.hasChanges)
        XCTAssertFalse(alert.wrappedValue)
        XCTAssertTrue(thresholds.wrappedValue.isEmpty)
        XCTAssertNil(defaults.object(forKey: "codexMaster"))
        XCTAssertNil(defaults.object(forKey: "menuCodexWindow"))
        XCTAssertNil(defaults.object(forKey: "codexFiveHourThresholds"))
        alert.wrappedValue = true
        menu.wrappedValue = "session"
        thresholds.wrappedValue = [50, 90]
        XCTAssertFalse(draft.hasChanges)
        alert.wrappedValue = false
        draft.reset()
        XCTAssertTrue(alert.wrappedValue)
        XCTAssertNil(defaults.object(forKey: "codexMaster"))
        alert.wrappedValue = false
        thresholds.wrappedValue = []
        draft.commit(to: defaults)
        XCTAssertEqual(defaults.object(forKey: "codexMaster") as? Bool, false)
        XCTAssertEqual(defaults.array(forKey: "codexFiveHourThresholds") as? [Int], [])
        XCTAssertFalse(draft.hasChanges)
    }

    @MainActor
    func testMenuBarWindowVisibilityIsIndependentAndStaged() throws {
        let suite = "tracker.menu.window.visibility." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let draft = RustPreviewSettingsPreferencesDraft()
        let claudeKey = PreviewProvider.claude.menuBarWindowVisibilityKey
        let codexKey = PreviewProvider.codex.menuBarWindowVisibilityKey
        func visible() -> [PreviewProvider] {
            PreviewProvider.visibleInMenuBarWindow(
                claude: defaults.object(forKey: claudeKey) as? Bool ?? true,
                codex: defaults.object(forKey: codexKey) as? Bool ?? true)
        }
        defaults.set(true, forKey: "menuClaude")
        defaults.set(false, forKey: "menuCodex")
        let claude = draft.bool(claudeKey) { defaults.object(forKey: claudeKey) as? Bool ?? true }
        claude.wrappedValue = false
        XCTAssertEqual(visible(), [.claude, .codex])
        draft.commit(to: defaults)
        XCTAssertEqual(visible(), [.codex])
        XCTAssertEqual(PreviewProvider.menuBarWindowSelection(.claude, among: visible()), .codex)
        XCTAssertTrue(defaults.bool(forKey: "menuClaude"))
        XCTAssertFalse(defaults.bool(forKey: "menuCodex"))
    }

    func testMenuBarWindowAllowsAllProvidersHiddenAndRestored() {
        let hidden = PreviewProvider.visibleInMenuBarWindow(claude: false, codex: false)
        XCTAssertNil(PreviewProvider.menuBarWindowSelection(.codex, among: hidden))
        let restored = PreviewProvider.visibleInMenuBarWindow(claude: true, codex: false)
        XCTAssertEqual(PreviewProvider.menuBarWindowSelection(.codex, among: restored), .claude)
    }

    @MainActor
    func testDisplayAndAccountOrderChangesDoNotMutateTheSavedModels() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let live = RustPreviewAccountDisplaySettingsModel(fileURL: fixture.appendingPathComponent("display.json"))
        let display = live.makeDraft()
        let account = MultiAccountProfile(id: "codex:a", provider: .codex, label: "A", email: nil,
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut, scheduleOwner: "a", lastRefreshUnix: nil)
        var second = account
        second.id = "codex:b"; second.label = "B"; second.scheduleOwner = "b"
        let store = MultiAccountStore(schemaVersion: MultiAccountStore.currentSchemaVersion,
            profiles: [account, second], selections: [.init(provider: "codex", tag: second.id)], migratedProviders: [])
        var hidden = AccountDisplaySettings.allVisible
        hidden.showWeekly = false
        display.setSharedSettings(hidden, for: .codex)
        XCTAssertTrue(display.hasChanges)
        XCTAssertTrue(live.sharedSettings(for: .codex).showWeekly)
        display.setSharedSettings(.allVisible, for: .codex)
        XCTAssertFalse(display.hasChanges)
        display.setScope(.custom, for: account)
        display.setScope(.shared, for: account)
        XCTAssertFalse(display.hasChanges)
        display.setSharedSettings(hidden, for: .codex)
        XCTAssertTrue(live.saveDraft(display))
        XCTAssertFalse(live.sharedSettings(for: .codex).showWeekly)

        let edits = TrackerAccountNameEdits()
        edits.stageOrder([second.id, account.id], provider: .codex, current: store.profiles)
        XCTAssertTrue(edits.hasChanges)
        XCTAssertEqual(try edits.applying(to: store).profiles.map(\.id), [second.id, account.id])
        XCTAssertEqual(store.profiles.map(\.id), [account.id, second.id])
        edits.stageOrder([account.id, second.id], provider: .codex, current: store.profiles)
        XCTAssertFalse(edits.hasChanges)
        edits.toggleRemoval(second)
        XCTAssertEqual(try edits.applying(to: store).selection(for: .codex), .combined)
        edits.reset()
        XCTAssertEqual(try edits.applying(to: store), store)
    }
}
