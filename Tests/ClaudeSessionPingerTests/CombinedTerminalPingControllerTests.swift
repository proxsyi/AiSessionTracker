import Foundation
import XCTest
@testable import CombinedSessionTracker

final class CombinedTerminalPingControllerTests: XCTestCase {
    @MainActor
    func testDefaultScheduleIsASetupPreferenceAndCannotArmByItself() async throws {
        let name = "TerminalScheduleDefaults." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let space = URL(fileURLWithPath: "/unused-fixture", isDirectory: true)
        func make() -> CombinedTerminalPingController {
            .init(available: true, defaults: defaults, directory: { _ in .init(work: space, ledger: space) },
                  readAccount: { _, _ in XCTFail("A preference does not verify accounts"); return nil },
                  send: { _, _, _, _ in XCTFail("A preference does not send pings"); return .blocked })
        }
        let first = make()
        XCTAssertTrue(first.scheduleRequested(.claude))
        XCTAssertTrue(first.scheduleRequested(.codex))
        XCTAssertTrue(first.saved.isEmpty)
        XCTAssertNil(first.nextFireDate(for: .claude))
        XCTAssertNil(first.nextFireDate(for: .codex))
        first.setScheduleRequested(.claude, false)
        let reopened = make()
        XCTAssertFalse(reopened.scheduleRequested(.claude))
        XCTAssertTrue(reopened.scheduleRequested(.codex))
        reopened.setScheduleRequested(.claude, true)
        XCTAssertTrue(reopened.scheduleRequested(.claude))
        XCTAssertTrue(reopened.saved.isEmpty)
        XCTAssertNil(reopened.nextFireDate(for: .claude))
    }

    @MainActor
    func testSchedulesAreSeparateAndRequireAccountBoundConsent() async {
        let suite = "TerminalSchedule." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let claude = UUID()
        let codex = UUID()
        let path = URL(fileURLWithPath: "/unused-fixture", isDirectory: true)
        var reads: [CombinedTerminalPingController.Provider] = []
        var sends: [CombinedTerminalPingController.Provider] = []
        let controller = CombinedTerminalPingController(
            available: true, defaults: defaults, directory: { _ in .init(work: path, ledger: path) },
            readAccount: { provider, _ in
                reads.append(provider)
                return provider == .claude ? claude : codex
            }, send: { provider, _, _, _ in
                sends.append(provider)
                return .sent
            })

        await controller.enable(.claude, model: "claude-sonnet-fixture", slots: [.init(hour: 9, minute: 0)], attestsCreditsOff: false)
        XCTAssertTrue(reads.isEmpty)
        XCTAssertTrue(controller.saved.isEmpty)
        XCTAssertNil(controller.nextFireDate(for: .claude))
        await controller.enable(.claude, model: "claude-sonnet-fixture", slots: [.init(hour: 9, minute: 0)], attestsCreditsOff: true)
        await controller.enable(.codex, model: "gpt-fixture", slots: [.init(hour: 15, minute: 0), .init(hour: 10, minute: 0)], attestsCreditsOff: true)
        XCTAssertEqual(reads, [.claude, .codex])
        XCTAssertEqual(controller.saved[.claude]?.account, claude)
        XCTAssertEqual(controller.saved[.codex]?.account, codex)
        XCTAssertTrue(sends.isEmpty)
        XCTAssertNotNil(controller.nextFireDate(for: .claude))
        XCTAssertNotNil(controller.nextFireDate(for: .codex))

        let crossAccount = await controller.fire(.claude, account: codex, slot: Date())
        XCTAssertEqual(crossAccount, .blocked)
        controller.disable(.claude)
        XCTAssertNil(controller.saved[.claude])
        XCTAssertNil(controller.nextFireDate(for: .claude))
        XCTAssertNotNil(controller.nextFireDate(for: .codex))
        XCTAssertEqual(controller.saved[.codex]?.account, codex)
        XCTAssertEqual(controller.saved[.codex]?.slots.map { $0.hour }, [10, 15])

        let offline = CombinedTerminalPingController(
            available: false, defaults: defaults, directory: { _ in XCTFail(); return nil },
            readAccount: { _, _ in XCTFail(); return nil }, send: { _, _, _, _ in XCTFail(); return .blocked })
        XCTAssertTrue(offline.saved.isEmpty)
        let disabled = await offline.fire(.codex, account: codex, slot: Date())
        XCTAssertEqual(disabled, .blocked)
        XCTAssertTrue(sends.isEmpty)
    }
    @MainActor
    func testEditingActiveTimesPreservesAccountOptInsAndProviderIsolation() async throws {
        let suite = "TerminalTimesEdit." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = UUID()
        let work = URL(fileURLWithPath: "/unused-fixture", isDirectory: true)
        var reads = 0
        func make() -> CombinedTerminalPingController {
            .init(available: true, defaults: defaults, directory: { _ in .init(work: work, ledger: work) },
                readAccount: { _, _ in reads += 1; return account },
                send: { _, _, _, _ in XCTFail("Editing must not send a ping"); return .blocked })
        }
        let controller = make()
        let first = CombinedTerminalPingController.DailySlot(hour: 7, minute: 25)
        let second = CombinedTerminalPingController.DailySlot(hour: 18, minute: 45)
        await controller.enable(.claude, model: "claude-fixture", slots: [first], attestsCreditsOff: true, message: "Hey")
        await controller.enable(.codex, model: "codex-fixture", slots: [second], attestsCreditsOff: true)
        controller.setAutoStart(.claude, enabled: true)
        let original = try XCTUnwrap(controller.saved[.claude])
        XCTAssertFalse(controller.updateTimes(.claude, slots: [], expected: original))
        XCTAssertFalse(controller.updateTimes(.claude, slots: [first, first], expected: original))
        XCTAssertEqual(controller.saved[.claude], original)
        XCTAssertTrue(controller.updateTimes(.claude, slots: [second, first], expected: original))
        XCTAssertFalse(controller.updateTimes(.claude, slots: [second], expected: original))
        XCTAssertEqual(controller.saved[.claude]?.slots, [first, second])
        XCTAssertEqual(controller.saved[.claude]?.account, account)
        XCTAssertEqual(controller.saved[.claude]?.model, "claude-fixture")
        XCTAssertEqual(controller.saved[.claude]?.message, "Hey")
        XCTAssertEqual(controller.saved[.codex]?.slots, [second])
        XCTAssertTrue(controller.autoStartEnabled.contains(.claude))
        XCTAssertEqual(make().saved, controller.saved)
        XCTAssertEqual(reads, 2, "Editing existing times is not a new account setup")
        let current = try XCTUnwrap(controller.saved[.claude])
        controller.disable(.claude)
        XCTAssertFalse(controller.updateTimes(.claude, slots: [second], expected: current))
        XCTAssertNil(controller.saved[.claude])
    }

}
