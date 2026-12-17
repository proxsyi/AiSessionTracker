import XCTest
@testable import GPTTrackerFeature

final class CodexAppServerProfileStoreTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        let scratchPath = ProcessInfo.processInfo.environment["HERMES_TEST_SCRATCH"]
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(".hermes/cache/scratch", isDirectory: true)
                .path
        let scratchRoot = URL(fileURLWithPath: scratchPath, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: scratchRoot, withIntermediateDirectories: true)
        let scratchValues = try scratchRoot.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard scratchValues.isSymbolicLink != true, scratchValues.isDirectory == true else {
            throw XCTSkip("test scratch root must be a non-symlink directory")
        }
        temporaryDirectory = scratchRoot
            .appendingPathComponent("codex-profile-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testCandidateProfileLivesUnderItsOwnApplicationSupportDirectoryAndUsesFileAuth() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"
        let expected = support
            .appendingPathComponent("Session Tracker", isDirectory: true)
            .appendingPathComponent("CodexAppServer", isDirectory: true)
            .appendingPathComponent(candidateBundleID, isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: candidateBundleID
        )

        XCTAssertEqual(profile.codexHomeURL.standardizedFileURL, expected.standardizedFileURL)
        XCTAssertFalse(profile.codexHomeURL.standardizedFileURL.path.hasSuffix("/.codex"))

        try profile.prepare()

        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: profile.codexHomeURL.path)
        let directoryPermissions = (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(directoryPermissions.map { $0 & 0o7777 }, 0o700)

        let configURL = profile.codexHomeURL.appendingPathComponent("config.toml")
        XCTAssertEqual(
            try String(contentsOf: configURL, encoding: .utf8),
            "cli_auth_credentials_store = \"file\"\n"
        )
        let configAttributes = try FileManager.default.attributesOfItem(atPath: configURL.path)
        let configPermissions = (configAttributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(configPermissions.map { $0 & 0o7777 }, 0o600)
    }

    func testPrepareRestrictsAnExistingProfileDirectoryBeforeWritingConfig() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"
        let profileURL = support
            .appendingPathComponent("Session Tracker", isDirectory: true)
            .appendingPathComponent("CodexAppServer", isDirectory: true)
            .appendingPathComponent(candidateBundleID, isDirectory: true)
        try FileManager.default.createDirectory(at: profileURL, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: profileURL.path)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: candidateBundleID
        )

        try profile.prepare()

        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: profileURL.path)
        let directoryPermissions = (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(directoryPermissions.map { $0 & 0o7777 }, 0o700)
    }

    func testPrepareRejectsAProfilePathThatIsASymlink() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let parent = support
            .appendingPathComponent("Session Tracker", isDirectory: true)
            .appendingPathComponent("CodexAppServer", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let candidateBundleID = "com.proxsyi.sessiontracker.appserver-candidate"
        let profileURL = parent.appendingPathComponent(candidateBundleID, isDirectory: true)
        let external = temporaryDirectory.appendingPathComponent("external-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profileURL, withDestinationURL: external)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: candidateBundleID
        )

        XCTAssertThrowsError(try profile.prepare())
        XCTAssertFalse(FileManager.default.fileExists(atPath: external.appendingPathComponent("config.toml").path))
    }

    func testPrepareRejectsSymlinkedApplicationSupportAncestorWithoutWritingProfile() throws {
        let actualRoot = temporaryDirectory.appendingPathComponent("actual-library", isDirectory: true)
        let linkedParent = temporaryDirectory.appendingPathComponent("linked-library", isDirectory: true)
        try FileManager.default.createDirectory(at: actualRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: actualRoot)
        let support = linkedParent.appendingPathComponent("Application Support", isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )

        XCTAssertThrowsError(try profile.prepare())
        XCTAssertFalse(FileManager.default.fileExists(atPath: actualRoot
            .appendingPathComponent("Application Support/Session Tracker/CodexAppServer/com.proxsyi.sessiontracker.appserver-candidate/config.toml")
            .path))
    }

    func testDisconnectRemovesOnlyTheIsolatedCodexAuthFile() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try profile.prepare()
        let authFile = profile.codexHomeURL.appendingPathComponent("auth.json")
        let unrelatedFile = profile.codexHomeURL.appendingPathComponent("unrelated.json")
        try Data("{\"fixture\":true}".utf8).write(to: authFile)
        try Data("keep".utf8).write(to: unrelatedFile)

        try profile.clearCredentials()

        XCTAssertFalse(FileManager.default.fileExists(atPath: authFile.path))
        XCTAssertEqual(try String(contentsOf: unrelatedFile, encoding: .utf8), "keep")
    }

    func testDisconnectRejectsAuthSymlinkWithoutTouchingItsTarget() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try profile.prepare()
        let target = temporaryDirectory.appendingPathComponent("external-auth.json")
        try Data("external".utf8).write(to: target)
        let authFile = profile.codexHomeURL.appendingPathComponent("auth.json")
        try FileManager.default.createSymbolicLink(at: authFile, withDestinationURL: target)

        XCTAssertThrowsError(try profile.clearCredentials())
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "external")
    }

    func testStoredCredentialDetectionRequiresPrivateRegularAuthFile() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try profile.prepare()
        let authFile = profile.codexHomeURL.appendingPathComponent("auth.json")

        XCTAssertFalse(try profile.hasStoredCredentials())
        try Data("{\"fixture\":true}".utf8).write(to: authFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFile.path)
        XCTAssertTrue(try profile.hasStoredCredentials())
    }

    func testStoredCredentialDetectionRejectsAnAuthSymlink() throws {
        let support = temporaryDirectory.appendingPathComponent("Application Support", isDirectory: true)
        let profile = try CodexAppServerProfileStore(
            applicationSupportURL: support,
            bundleIdentifier: "com.proxsyi.sessiontracker.appserver-candidate"
        )
        try profile.prepare()
        let target = temporaryDirectory.appendingPathComponent("external-auth.json")
        try Data("external".utf8).write(to: target)
        let authFile = profile.codexHomeURL.appendingPathComponent("auth.json")
        try FileManager.default.createSymbolicLink(at: authFile, withDestinationURL: target)

        XCTAssertThrowsError(try profile.hasStoredCredentials())
    }
}
