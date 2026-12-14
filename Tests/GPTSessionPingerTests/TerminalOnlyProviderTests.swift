import Foundation
import XCTest
@testable import GPTTrackerFeature

final class TerminalOnlyProviderTests: XCTestCase {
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
