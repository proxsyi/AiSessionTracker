import Foundation
import XCTest
@testable import CombinedSessionTrackerRustPreview
@testable import GPTTrackerFeature

final class MultiAccountStoreFileTests: XCTestCase {
    private var fixtureRoot: URL!
    private var applicationSupport: URL!

    override func setUpWithError() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        fixtureRoot = projectRoot
            .appendingPathComponent(".build/test-fixtures/account-registry-\(UUID().uuidString)", isDirectory: true)
        applicationSupport = fixtureRoot.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(
            at: applicationSupport,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let fixtureRoot {
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
    }

    func testDefaultRegistryURLUsesTheSharedBundleScopedLayout() throws {
        let bundleIdentifier = "com.proxsyi.sessiontracker.rustpreview"
        let layout = try MultiAccountStorageLayout(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: bundleIdentifier
        )

        let registryURL = try MultiAccountStoreFile.defaultFileURL(
            applicationSupportURL: applicationSupport,
            bundleIdentifier: bundleIdentifier
        )

        XCTAssertEqual(registryURL, layout.accountRegistryURL)
        XCTAssertFalse(registryURL.path.contains("/preview-data/"))
        XCTAssertTrue(registryURL.path.contains("com.proxsyi.sessiontracker.rustpreview"))
    }

    func testSaveCreatesPrivateRegistryDirectoryAndFile() throws {
        let directory = fixtureRoot.appendingPathComponent("registry", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let fileURL = directory.appendingPathComponent("accounts.v1.json")
        let file = MultiAccountStoreFile(fileURL: fileURL)
        let store = MultiAccountStore.empty

        try file.save(store)

        XCTAssertEqual(permissions(of: directory), 0o700)
        XCTAssertEqual(permissions(of: fileURL), 0o600)
        XCTAssertEqual(file.load(), store)
    }

    private func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
}
