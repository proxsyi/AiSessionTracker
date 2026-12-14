import Foundation
import XCTest
@testable import CombinedSessionTracker

final class TerminalWakeSupportTests: XCTestCase {
    @MainActor
    func testInstallButtonActionSkipsAlreadyWorkingHelperAndNeverArmsWake() async throws {
        let suite = "TerminalWakeSupportTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = CombinedTerminalPingController(available: true, defaults: defaults,
            directory: { _ in XCTFail("No wake install should access a ping workspace"); return nil },
            readAccount: { _, _ in XCTFail("No provider read"); return nil },
            send: { _, _, _, _ in XCTFail("No ping"); return .blocked })
        await controller.installTerminalWakeHelper(installed: { true }, installer: {
            XCTFail("Already verified helper should never invoke administrator installation")
        })
        XCTAssertTrue(controller.wakeHelperInstalled)
        XCTAssertFalse(controller.wakeEnabled)
        XCTAssertTrue(controller.saved.isEmpty)
    }

    @MainActor
    func testInstallerReturningWithoutWorkingHelperDoesNotShowInstalled() async throws {
        let suite = "TerminalWakeSupportTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = CombinedTerminalPingController(available: true, defaults: defaults,
            directory: { _ in nil }, readAccount: { _, _ in nil }, send: { _, _, _, _ in .blocked })
        await controller.installTerminalWakeHelper(installed: { false }, installer: {})
        XCTAssertFalse(controller.wakeHelperInstalled)
        XCTAssertFalse(controller.wakeEnabled)
        XCTAssertTrue(controller.wakeStatus?.contains("without a working helper") == true)
    }

    func testFailureTextDoesNotMistakeInstallationDenialForScheduling() {
        let cancelled = TerminalWakeSupport.CommandFailure(status: 1, output: "execution error: User canceled. (-128)")
        XCTAssertTrue(cancelled.installMessage.contains("approval was cancelled"))
        let rejected = TerminalWakeSupport.CommandFailure(status: 1, output: "schedule failed (IOReturn 0xe00002c7)")
        XCTAssertEqual(rejected.scheduleMessage, "macOS rejected the wake alarm (IOReturn 0xe00002c7).")
    }

    func testOnlySelectedChannelIsPurgedAndOnlyUpcomingSlotIsRegistered() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var commands: [[String]] = []
        try TerminalWakeSupport.sync(provider: "claude", nextPing: now.addingTimeInterval(60), now: now) {
            commands.append($0)
        }
        XCTAssertEqual(commands, [["purge", "claude"], ["schedule", "claude", "2000000055"]])
        commands.removeAll()
        try TerminalWakeSupport.sync(provider: "codex", nextPing: nil, now: now) { commands.append($0) }
        XCTAssertEqual(commands, [["purge", "codex"]])
        XCTAssertNil(TerminalWakeSupport.dateToRegister(nextPing: now.addingTimeInterval(5), now: now))
    }
}
