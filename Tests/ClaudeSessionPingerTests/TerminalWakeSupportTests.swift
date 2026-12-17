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

    func testRealInstallerScriptPublishesBothFilesInUnprivilegedFixture() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("tracker-wake-fixture-" + UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("source helper")
        let helperDir = fixture.appendingPathComponent("helper-dir")
        let support = fixture.appendingPathComponent("support folder")
        let target = helperDir.appendingPathComponent("installed helper")
        try Data("test".utf8).write(to: source)
        // The production path in the fixed mkdir expression has no spaces.
        // Source, support and destination arguments still exercise shell quoting.
        let script = TerminalWakeSupport.installerScript
            .replacingOccurrences(of: "/Library/PrivilegedHelperTools", with: helperDir.path)
            .replacingOccurrences(of: " with administrator privileges", with: "")
            .replacingOccurrences(of: " -o root -g wheel", with: "")
            .replacingOccurrences(of: "root:wheel", with: "\(getuid()):\(getgid())")
            .replacingOccurrences(of: "/bin/chmod 4755", with: "/bin/chmod 755")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, source.path, target.path, support.path, String(getuid()),
            "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let transcript = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, transcript)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: source))
        let registration = try String(contentsOf: support.appendingPathComponent("allowed_uid"), encoding: .utf8)
        XCTAssertEqual(registration, "\(getuid())\n")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: support.path), ["allowed_uid"])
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
