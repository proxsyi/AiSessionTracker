import XCTest
import TrackerDesignSystem
@testable import CombinedSessionTracker

final class TerminalManualPingTests: XCTestCase {
    @MainActor
    func testManualActionUsesDraftAndDoesNotEnableOrChangeSchedule() async throws {
        let name = "TerminalManual." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let path = URL(fileURLWithPath: "/unused-fixture", isDirectory: true)
        let account = UUID()
        var currentAccount = account
        var reads = 0
        var sends: [CombinedTerminalPingController.Saved] = []
        let controller = CombinedTerminalPingController(
            available: true, defaults: defaults, directory: { _ in .init(work: path, ledger: path) },
            readAccount: { _, _ in reads += 1; return currentAccount },
            send: { _, _, configuration, _ in sends.append(configuration); return .deliveryUnknown })

        let blocked = await controller.pingNow(.claude, model: "haiku", message: "Hi",
            effort: nil, confirmsIncludedOnly: false)
        XCTAssertEqual(blocked, .blocked)
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(sends.isEmpty)

        let manual = await controller.pingNow(.claude, model: "haiku", message: "Hi",
            effort: "low", confirmsIncludedOnly: true)
        XCTAssertEqual(manual, .deliveryUnknown)
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.effort, "low")
        XCTAssertEqual(sends.first?.message, "Hi")
        XCTAssertNil(controller.saved[.claude])
        XCTAssertNil(controller.nextFireDate(for: .claude))

        await controller.enable(.claude, model: "sonnet", slots: [.init(hour: 10, minute: 0)],
            attestsCreditsOff: true, message: "Scheduled", effort: "medium")
        let scheduled = try XCTUnwrap(controller.saved[.claude])
        currentAccount = UUID()
        let changed = await controller.pingNow(.claude, model: "opus", message: "Test",
            effort: "high", confirmsIncludedOnly: true)
        XCTAssertEqual(changed, .blocked)
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(controller.saved[.claude], scheduled)

        XCTAssertTrue(controller.updateConfiguration(.claude, model: "haiku", slots: scheduled.slots,
            message: "New scheduled text", effort: "low", expected: scheduled))
        XCTAssertEqual(controller.saved[.claude]?.account, account)
        XCTAssertEqual(controller.saved[.claude]?.effort, "low")
        XCTAssertEqual(controller.saved[.claude]?.message, "New scheduled text")
        XCTAssertEqual(sends.count, 1)
    }
}
