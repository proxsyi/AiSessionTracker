import Foundation
import XCTest
@testable import CombinedSessionTracker

final class CombinedTerminalPingControllerTests: XCTestCase {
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
}
