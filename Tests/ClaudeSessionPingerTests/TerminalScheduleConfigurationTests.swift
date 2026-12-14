import XCTest
import TrackerDesignSystem
@testable import CombinedSessionTracker

final class TerminalScheduleConfigurationTests: XCTestCase {
    @MainActor
    func testEditingConfigurationDoesNotSendAndKeepsAccount() async throws {
        let name = "TerminalScheduleConfiguration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let path = URL(fileURLWithPath: "/unused-fixture", isDirectory: true)
        let account = UUID()
        var sends: [CombinedTerminalPingController.Saved] = []
        let controller = CombinedTerminalPingController(
            available: true, defaults: defaults, directory: { _ in .init(work: path, ledger: path) },
            readAccount: { _, _ in account },
            send: { _, _, configuration, _ in sends.append(configuration); return .deliveryUnknown })

        await controller.enable(.claude, model: "sonnet", slots: [.init(hour: 10, minute: 0)],
            attestsCreditsOff: true, message: "Scheduled", effort: "medium")
        let scheduled = try XCTUnwrap(controller.saved[.claude])
        XCTAssertTrue(controller.updateConfiguration(.claude, model: "haiku", slots: scheduled.slots,
            message: "New scheduled text", effort: "low", expected: scheduled))
        XCTAssertEqual(controller.saved[.claude]?.account, account)
        XCTAssertEqual(controller.saved[.claude]?.effort, "low")
        XCTAssertEqual(controller.saved[.claude]?.message, "New scheduled text")
        XCTAssertTrue(sends.isEmpty)
    }
}
