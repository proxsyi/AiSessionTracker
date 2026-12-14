import Foundation
import XCTest
@testable import GPTTrackerFeature

final class TerminalOnlyProviderTests: XCTestCase {
    func testQuietSkipAndRequiredAccountScope() {
        let scope = "a3de8f23-b5a8-4d86-9cc0-000000000007"
        let limited = CodexTerminalPingTransport.decodeInspection(["status":"skipped_limit", "accountScope":scope])
        XCTAssertEqual(limited.accountScope?.uuidString.lowercased(), scope)
        XCTAssertTrue(limited.outcome.quietSkip)
        XCTAssertEqual(CodexTerminalPingTransport.decodeInspection(["status":"ready"]).outcome, .preflightUnverified)
        XCTAssertFalse(CodexTerminalPingTransport.Outcome.paidCreditsAvailable.quietSkip)
    }

    func testReadinessReportsLocalSafetyBlocksWithoutMarkingThemQuiet() {
        for outcome in [CodexTerminalPingTransport.Outcome.unsupportedVersion, .managedConfiguration,
                        .globalInstructionsPresent] {
            XCTAssertEqual(CodexTerminalPingTransport.decodeInspection(["status": outcome.rawValue]).outcome, outcome)
            XCTAssertFalse(outcome.quietSkip)
        }
    }

    func testDisabledScheduleDoesNotStartAChild() async {
        let fixture = URL(fileURLWithPath: "/nonexistent-action-fixture")
        let transport = CodexTerminalPingTransport(
            helper: fixture.path, cli: fixture.path, workspace: fixture, ledger: fixture
        )
        let request = CodexTerminalPingTransport.Request(model: "test", effort: nil, account: UUID(),
            slot: Date(), consent: false, message: nil)
        let result = await transport.send(request)
        XCTAssertEqual(result, .setupRequired)
    }

    @MainActor
    func testOldWebPingCannotRunInTerminalMode() async {
        let name = "TrackerTerminalTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState(
            settings: SettingsStore(defaultsOverride: defaults, usesKeychain: false),
            history: UsageHistoryStore(),
            updatesEnabled: false,
            codexAppServerUsageProvider: {
                XCTFail("The old web ping must exit before even reading usage")
                return nil
            },
            scheduleRefreshes: false,
            terminalMetadataOnly: true,
            notificationPermissionEnabled: false
        )
        let result = await state.sendChatGPTPing()
        XCTAssertNil(result)
        XCTAssertEqual(state.pingStatus, "ChatGPT web pings are unavailable in terminal-only mode.")
    }
}
