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
            called.insert("\(account.id):\(model):\(slot == due)")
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

    private func profile(_ id: String, _ provider: MultiAccountProvider, _ identity: String) -> MultiAccountProfile {
        MultiAccountProfile(id: id, provider: provider, label: id, email: nil,
                            providerAccountId: identity, workspaceId: nil, workspaceDisplayName: nil,
                            authState: .signedIn, scheduleOwner: id)
    }
}
