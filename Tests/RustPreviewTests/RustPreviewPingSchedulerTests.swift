import XCTest
@testable import CombinedSessionTrackerRustPreview

final class RustPreviewPingSchedulerTests: XCTestCase {
    @MainActor
    func testSharedSlotDispatchesBothProvidersWithTheirOwnProfiles() async {
        let name = "tracker.scheduler.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let due = Calendar.autoupdatingCurrent.startOfDay(for: Date()).addingTimeInterval(60 * 60)
        let when = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: due)
        let accounts = [profile("a", .claude, "claude:5a82d134-30d7-4bd0-9d61-787ccded8a1f"), profile("b", .codex, "fixture-codex-id")]
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { due })
        var called: Set<String> = []
        scheduler.start(profiles: { accounts }, send: { account, _, model, slot in
            called.insert("\(account.id):\(model.model):\(slot == due)")
            return .sent
        })
        _ = scheduler.save(hour: when.hour!, minute: when.minute!, claudeModel: "claude-haiku-fixture", codexModel: "codex-fixture", consent: true)
        _ = await scheduler.fire(due: due)
        XCTAssertEqual(called, ["a:claude-haiku-fixture:true", "b:codex-fixture:true"])
    }

    @MainActor
    func testAccountSwitchCannotSendUsingNewIdentity() async {
        let name = "tracker.scheduler.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let due = Calendar.autoupdatingCurrent.startOfDay(for: Date()).addingTimeInterval(60 * 60)
        let when = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: due)
        var accounts = [profile("a", .codex, "fixture-first-id")]
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { due })
        var called = false
        scheduler.start(profiles: { accounts }, send: { _, _, _, _ in called = true; return .sent })
        _ = scheduler.save(hour: when.hour!, minute: when.minute!, claudeModel: "", codexModel: "codex-fixture", consent: true)
        accounts = [profile("a", .codex, "fixture-replacement-id")]
        _ = await scheduler.fire(due: due)
        XCTAssertFalse(called)
    }

    @MainActor
    func testEditedDailySlotsUseSavedPingTextAndEffort() async {
        let suite = "tracker.scheduler.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Calendar.autoupdatingCurrent.startOfDay(for: Date()).addingTimeInterval(60 * 60)
        let second = first.addingTimeInterval(60 * 60)
        var clock = first
        var observed: [String] = []
        let accounts = [profile("a", .codex, "fixture-codex")]
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { clock })
        scheduler.start(profiles: { accounts }, send: { _, _, options, _ in
            observed.append(options.text + ":" + (options.effort ?? "default"))
            return .sent
        })
        let slots = [first, second].map {
            let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: $0)
            return RustPreviewPingScheduler.Slot(hour: parts.hour!, minute: parts.minute!)
        }
        scheduler.save(slots: slots, claudeModel: "", codexModel: "codex-fixture",
                       codexEffort: "low", text: "Reply READY.", consent: true)
        _ = await scheduler.fire(due: first)
        clock = second
        _ = await scheduler.fire(due: second)
        XCTAssertEqual(observed, ["Reply READY.:low", "Reply READY.:low"])
    }

    @MainActor
    func testStackedDispatchUsesSavedOrderAndWrapsAcrossMidnight() async throws {
        let suite = "tracker.scheduler.stacking." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 1, day: 20)))
        let at: (Int) -> Date = { start.addingTimeInterval(TimeInterval($0 * 3600)) }
        var clock = at(4)
        let fixed = (1...4).map { number in
            profile("claude-\(number)", .claude, "claude:08bd014a-b8b4-4630-bfb7-c8198143af0\(number)")
        } + [profile("codex-1", .codex, "workspace-seat-1")]
        var current = fixed
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { clock }, calendar: calendar)
        var sent: [String] = []
        var wakeDate: Date?
        scheduler.onNextFireDateChange = { wakeDate = $0 }
        scheduler.start(profiles: { current }, send: { profile, _, _, _ in sent.append(profile.id); return .sent })
        XCTAssertTrue(scheduler.save(slots: [5, 14, 23].map { .init(hour: $0, minute: 0) },
            claudeModel: "claude-haiku-fixture", codexModel: "codex-fixture", autoStart: true,
            claudeStacking: .init(enabled: true, spacingMinutes: 120), consent: true))
        let plan = try XCTUnwrap(scheduler.plan)
        XCTAssertGreaterThan(plan.timeline.count, 8)
        XCTAssertTrue(plan.hasStackedAccounts)
        XCTAssertFalse(plan.stacking(for: .codex).enabled)
        XCTAssertEqual(wakeDate, at(5))
        XCTAssertEqual(scheduler.nextEvent(for: .claude)?.date, at(5))
        XCTAssertEqual(scheduler.nextEvent(for: .codex)?.date, at(5))
        current.reverse() // Not saved; this must not change the verified schedule order.
        clock = at(5)
        let first = await scheduler.fire(due: clock)
        let duplicate = await scheduler.fire(due: clock)
        XCTAssertEqual(first, .sent)
        XCTAssertEqual(duplicate, .quietSkip)
        XCTAssertEqual(Set(sent), ["claude-1", "claude-4", "codex-1"])
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(scheduler.nextEvent(for: .claude)?.date, at(7))
        XCTAssertEqual(scheduler.nextEvent(for: .codex)?.date, at(14))
        sent.removeAll()
        clock = at(7)
        let second = await scheduler.fire(due: clock)
        XCTAssertEqual(second, .sent)
        XCTAssertEqual(sent, ["claude-2"])
        sent.removeAll()
        clock = at(25)
        let afterMidnight = await scheduler.fire(due: clock)
        XCTAssertEqual(afterMidnight, .sent)
        XCTAssertEqual(sent, ["claude-2"])
    }

    @MainActor
    func testStackingDraftPersistsIndependentlyAndOldPlansDefaultOff() throws {
        let suite = "tracker.scheduler.compatibility." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let oldPlan = """
        {"hour":5,"minute":0,"accounts":[{"id":"codex","provider":"codex","scope":"51eeae5d-754b-4e91-b715-84631e61990b"}],
        "claudeModel":"","codexModel":"fixture-codex","consent":true}
        """
        let decoded = try JSONDecoder().decode(RustPreviewPingScheduler.Plan.self, from: Data(oldPlan.utf8))
        XCTAssertTrue(decoded.valid)
        XCTAssertEqual(decoded.stacking(for: .codex), .init())
        XCTAssertEqual(decoded.timeline[.init(hour: 5, minute: 0)]?.map(\.id), ["codex"])

        let scheduler = RustPreviewPingScheduler(defaults: defaults)
        let draft = RustPreviewPingerDraft()
        draft.loadOnce(from: nil, defaults: defaults)
        XCTAssertFalse(draft.hasChanges)
        draft.codexStacking.enabled = true
        draft.codexStacking.spacingMinutes = 95
        XCTAssertTrue(draft.hasChanges)
        draft.codexStacking = .init()
        XCTAssertFalse(draft.hasChanges)
        draft.claudeStacking.enabled = true
        draft.claudeStacking.spacingMinutes = 65
        XCTAssertTrue(draft.save(to: scheduler, models: [:], defaults: defaults))
        let reloaded = RustPreviewPingerDraft()
        reloaded.loadOnce(from: nil, defaults: defaults)
        XCTAssertEqual(reloaded.claudeStacking, .init(enabled: true, spacingMinutes: 65))
        XCTAssertEqual(reloaded.codexStacking, .init())
        XCTAssertFalse(reloaded.hasChanges)
    }

    @MainActor
    func testUnscheduledAccountsDoNotDirtyANewOrReopenedDraft() throws {
        let suite = "tracker.scheduler.clean-draft." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accounts = [profile("codex-1", .codex, "fixture-codex")]
        let draft = RustPreviewPingerDraft()
        draft.loadOnce(from: nil, defaults: defaults)
        XCTAssertTrue(draft.scheduleOn)
        XCTAssertTrue(draft.needsAccountSync(profiles: accounts, plan: nil))
        XCTAssertFalse(draft.needsSave(profiles: accounts, plan: nil))
        draft.accountSyncRequested = true
        XCTAssertTrue(draft.needsSave(profiles: accounts, plan: nil))
        draft.accountSyncRequested = false
        XCTAssertFalse(draft.needsSave(profiles: accounts, plan: nil))
        draft.codexStacking.enabled = true
        XCTAssertTrue(draft.needsSave(profiles: accounts, plan: nil))
        draft.codexStacking.enabled = false
        XCTAssertFalse(draft.needsSave(profiles: accounts, plan: nil))
        draft.accountSyncRequested = true
        draft.reset()
        draft.loadOnce(from: nil, defaults: defaults)
        XCTAssertFalse(draft.needsSave(profiles: accounts, plan: nil))
    }

    @MainActor
    func testNextSessionUsesTheAccountsEffectiveStackedTime() throws {
        let suite = "tracker.scheduler.badge." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 1, day: 20, hour: 4)))
        let accounts = [profile("one", .codex, "codex-one"), profile("two", .codex, "codex-two")]
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { now }, calendar: calendar)
        scheduler.start(profiles: { accounts }, send: { _, _, _, _ in .blocked })
        XCTAssertTrue(scheduler.save(slots: [.init(hour: 5, minute: 0)], claudeModel: "",
            codexModel: "codex-fixture", autoStart: true,
            codexStacking: .init(enabled: true, spacingMinutes: 120), consent: true))
        XCTAssertEqual(scheduler.nextSession(for: accounts[0], readings: [:]), .scheduled(now.addingTimeInterval(3600)))
        XCTAssertEqual(scheduler.nextSession(for: accounts[1], readings: [:]), .scheduled(now.addingTimeInterval(3 * 3600)))
        let changed = profile("two", .codex, "different-codex-seat")
        XCTAssertEqual(scheduler.nextSession(for: changed, readings: [:]), .unavailable)
    }

    @MainActor
    func testNextSessionUsesAvailableWindowOnlyWhenAllowed() throws {
        let suite = "tracker.scheduler.badge." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 1, day: 20, hour: 1)))
        let reset = now.addingTimeInterval(2 * 3600)
        let weeklyReset = now.addingTimeInterval(11 * 3600)
        let account = profile("one", .codex, "codex-one")
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { now }, calendar: calendar)
        scheduler.start(profiles: { [account] }, send: { _, _, _, _ in .blocked })
        func reading(_ window: MultiAccountWindow, used: Double, reset: Date) -> MultiAccountReading {
            .init(accountId: account.id, window: window, scope: "fixture", usedPercent: used,
                  resetsAtUnix: Int64(reset.timeIntervalSince1970), freshness: .fresh, refreshFailed: false)
        }
        let session = reading(.fiveHour, used: 23, reset: reset)
        let healthy = [account.id: [session, reading(.weekly, used: 10, reset: weeklyReset)]]
        let exhausted = [account.id: [session, reading(.weekly, used: 100, reset: weeklyReset)]]
        XCTAssertEqual(scheduler.nextSession(for: account, readings: healthy), .available(reset))
        XCTAssertEqual(scheduler.nextSession(for: account, readings: exhausted), .available(weeklyReset))
        XCTAssertTrue(scheduler.save(slots: [.init(hour: 10, minute: 0)], claudeModel: "", codexModel: "codex-fixture",
                                     autoStart: true, consent: true))
        XCTAssertEqual(scheduler.nextSession(for: account, readings: healthy), .available(reset))
        XCTAssertEqual(scheduler.nextSession(for: account, readings: exhausted), .scheduled(now.addingTimeInterval(9 * 3600)))
        XCTAssertEqual(scheduler.nextSession(for: account, readings: [:]), .scheduled(now.addingTimeInterval(9 * 3600)))
    }

    @MainActor
    func testExplicitSessionTimingsKeepAvailabilitySeparateFromWaterfallSchedule() throws {
        let suite = "tracker.scheduler.display-mode." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 12, day: 21, hour: 4)))
        let profiles = [profile("one", .codex, "codex-1"), profile("two", .codex, "codex-2")]
        let scheduler = RustPreviewPingScheduler(defaults: defaults, clock: { now }, calendar: calendar)
        scheduler.start(profiles: { profiles }, send: { _, _, _, _ in .blocked })
        let reset = now.addingTimeInterval(1200)
        let readings = ["two": [MultiAccountReading(accountId: "two", window: .fiveHour, scope: "fixture",
            usedPercent: 27, resetsAtUnix: Int64(reset.timeIntervalSince1970), freshness: .fresh, refreshFailed: false)]]
        XCTAssertNil(scheduler.nextScheduledSession(for: profiles[1]))
        XCTAssertEqual(scheduler.nextPossibleSession(for: profiles[1], readings: readings), reset)
        XCTAssertTrue(scheduler.save(slots: [.init(hour: 5, minute: 0)], claudeModel: "", codexModel: "codex-fixture",
            autoStart: true, codexStacking: .init(enabled: true, spacingMinutes: 120), consent: true))
        XCTAssertEqual(scheduler.nextScheduledSession(for: profiles[1]), now.addingTimeInterval(3 * 3600))
        XCTAssertEqual(scheduler.nextPossibleSession(for: profiles[1], readings: readings), reset)
    }

    private func profile(_ id: String, _ provider: MultiAccountProvider, _ identity: String) -> MultiAccountProfile {
        MultiAccountProfile(id: id, provider: provider, label: id, email: nil,
                            providerAccountId: identity, workspaceId: nil, workspaceDisplayName: nil,
                            authState: .signedIn, scheduleOwner: id)
    }
}
