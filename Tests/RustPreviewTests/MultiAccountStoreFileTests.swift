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

    func testSaveRejectsMalformedOrUnsupportedExistingRegistryWithoutReplacingOriginalBytes() throws {
        let unsupported = MultiAccountStore(
            schemaVersion: MultiAccountStore.currentSchemaVersion + 1,
            profiles: [], selections: [], migratedProviders: []
        )
        let invalidInputs = [
            Data("{ definitely not json".utf8),
            try JSONEncoder().encode(unsupported)
        ]

        for (index, original) in invalidInputs.enumerated() {
            let candidateURL = fixtureRoot.appendingPathComponent("accounts-\(index).json")
            try original.write(to: candidateURL)
            let file = MultiAccountStoreFile(fileURL: candidateURL)

            XCTAssertThrowsError(try file.save(.empty), "invalid case \(index)")
            XCTAssertEqual(try Data(contentsOf: candidateURL), original, "invalid case \(index)")
        }
    }

    func testSaveCreatesMissingRegistryParentForFirstRun() throws {
        let directory = fixtureRoot.appendingPathComponent("first-run/registry", isDirectory: true)
        let fileURL = directory.appendingPathComponent("accounts.json")
        let file = MultiAccountStoreFile(fileURL: fileURL)
        var store = MultiAccountStore.empty
        store.migratedProviders = [MultiAccountProvider.claude.rawValue]

        try file.save(store)

        XCTAssertEqual(file.load(), store)
        XCTAssertEqual(permissions(of: directory), 0o700)
        XCTAssertEqual(permissions(of: fileURL), 0o600)
    }

    func testExistingRegistryValidationRejectsMissingParentWithoutTreatingItAsFirstRun() throws {
        let fileURL = fixtureRoot
            .appendingPathComponent("not-created/registry", isDirectory: true)
            .appendingPathComponent("accounts.json")
        let file = MultiAccountStoreFile(fileURL: fileURL)

        XCTAssertThrowsError(try file.validateExistingRegistryBeforeReplacement()) { error in
            XCTAssertEqual(error as? MultiAccountStoreFileError, .unsafeParentDirectory)
        }
    }

    func testSaveRejectsUnreadableExistingRegistryWithoutReplacingOriginalBytes() throws {
        let fileURL = fixtureRoot.appendingPathComponent("unreadable-accounts.json")
        let original = Data("{ definitely not json".utf8)
        try original.write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path) }
        let file = MultiAccountStoreFile(fileURL: fileURL)

        XCTAssertThrowsError(try file.save(.empty)) { error in
            XCTAssertEqual(error as? MultiAccountStoreFileError, .unreadableExistingRegistry)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testSaveRejectsNonRegularExistingRegistryWithoutReplacingIt() throws {
        let fileURL = fixtureRoot.appendingPathComponent("accounts-as-directory.json", isDirectory: true)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        let file = MultiAccountStoreFile(fileURL: fileURL)

        XCTAssertThrowsError(try file.save(.empty)) { error in
            XCTAssertEqual(error as? MultiAccountStoreFileError, .nonRegularExistingRegistry)
        }
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    private func permissions(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
}
