import XCTest
@testable import CombinedSessionTrackerRustPreview

final class TrackerPingReceiptTests: XCTestCase {
    func testReceiptsDistinguishDeliveryFromUnknownWithoutWritingPersonalFields() throws {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".tracker-ping-receipt-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = MultiAccountProfile(id: "codex:" + UUID().uuidString, provider: .codex, label: "Do Not Record",
            email: "private@example.test", providerAccountId: "secret-identity", workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "other-private-value", lastRefreshUnix: nil)
        let now = Date(timeIntervalSince1970: 600)
        TrackerPingReceipts.append(profile: profile, due: now, result: .sent, automatic: false, in: folder, now: now)
        TrackerPingReceipts.append(profile: profile, due: now, result: .deliveryUnknown, automatic: true, in: folder, now: now)
        let data = try Data(contentsOf: folder.appendingPathComponent(TrackerPingReceipts.fileName))
        XCTAssertEqual(try JSONDecoder().decode([TrackerPingReceipts.Entry].self, from: data).map(\.outcome), ["delivered", "unconfirmed"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
    }
}
