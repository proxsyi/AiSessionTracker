import XCTest
@testable import CombinedSessionTracker
@testable import GPTTrackerFeature
@testable import CombinedSessionTrackerRustPreview

/// The preview's storage and bundle identifiers must differ from every
/// production constant. Production values are read from the real code (the
/// `defaultsSuiteName(for:)` functions, the Keychain sources, Info.plist), not
/// retyped here.
final class RustPreviewIsolationTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Read a literal static string from the production source so the test
    /// compares against the actual source of truth rather than a copied value.
    private func stringConstant(_ declaration: String, in path: String) throws -> String {
        let text = try read(path)
        let range = try XCTUnwrap(text.range(of: declaration))
        return String(text[range.upperBound...].prefix { $0 != "\"" })
    }

    private func defaultsServiceDomain(_ path: String) throws -> String {
        try stringConstant("private static let serviceDomain = \"", in: path)
    }

    private func productionBundleID() throws -> String {
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(plist["CFBundleIdentifier"] as? String)
    }

    func testPreviewDefaultsSuiteDiffersFromEveryProductionDomain() throws {
        let bundleID = try productionBundleID()
        let gptSuite = try defaultsServiceDomain("Sources/GPTSessionPinger/SettingsStore.swift")
        let claudeSuite = try defaultsServiceDomain("Sources/ClaudeSessionPinger/SettingsStore.swift")
        let production: Set<String> = [gptSuite, claudeSuite, bundleID]
        XCTAssertEqual(production.count, 3)
        XCTAssertFalse(production.contains(RustPreviewIdentity.defaultsSuiteName))
        for name in production {
            XCTAssertNotEqual(RustPreviewIdentity.defaultsSuiteName, name)
        }
    }

    func testPreviewKeychainServiceDiffersFromEveryProductionService() throws {
        let productionBundle = try productionBundleID()
        let previewBundle = RustPreviewIdentity.bundleIdentifier
        let production: Set<String> = [
            GPTKeychainService.serviceName(bundleIdentifier: productionBundle),
            ClaudeKeychainConfiguration(bundleIdentifier: productionBundle).service,
            SIWCKeychainService.serviceName(bundleIdentifier: productionBundle)
        ]
        let candidateClaude = ClaudeKeychainConfiguration(bundleIdentifier: previewBundle)
        let candidateServices = [
            RustPreviewIdentity.keychainService,
            GPTKeychainService.serviceName(bundleIdentifier: previewBundle),
            candidateClaude.service,
            SIWCKeychainService.serviceName(bundleIdentifier: previewBundle)
        ]

        XCTAssertEqual(production.count, 3)
        XCTAssertTrue(candidateClaude.legacyServices.isEmpty, "the isolated preview must not inspect or migrate legacy credentials")
        for service in candidateServices {
            XCTAssertFalse(service.isEmpty)
            XCTAssertFalse(production.contains(service), "preview credential service collided with a production service")
        }
    }

    func testPreviewBuildDefaultsOutputOutsideTheRepository() throws {
        let builder = try read("Scripts/build_rust_preview_app.sh")
        XCTAssertTrue(builder.contains("SCRATCH_ROOT=\"${HOME}/.hermes/cache/scratch\""))
        XCTAssertFalse(builder.contains("SCRATCH_ROOT=\"${TMPDIR"), "the system temporary directory is not the Hermes scratch directory")
        XCTAssertTrue(builder.contains("DIST_DIR=\"${SCRATCH_ROOT}/rust-preview-dist\""))
        XCTAssertFalse(builder.contains("${DIST_DIR:-"), "an environment override must not redirect recursive preview-bundle deletion")
    }

    func testPreviewBuilderUsesFixtureOnlyExecutableTarget() throws {
        let builder = try read("Scripts/build_rust_preview_app.sh")
        let package = try read("Package.swift")
        let expectedExecutable = "CombinedSessionTrackerRustPreview"

        XCTAssertTrue(package.contains("name: \"\(expectedExecutable)\""), "the expected executable target must exist in Package.swift")
        XCTAssertTrue(builder.contains("EXECUTABLE=\"\(expectedExecutable)\""), "the preview builder must build the fixture-only target")
    }

    func testPreviewDefaultsCreationFailsClosedWhenIsolatedSuiteIsUnavailable() {
        XCTAssertThrowsError(try RustPreviewIdentity.makeIsolatedDefaults(suiteFactory: { _ in nil }))
    }

    func testPreviewBundleIdentifierIsDistinctAndMatchesItsPlist() throws {
        XCTAssertNotEqual(RustPreviewIdentity.bundleIdentifier, try productionBundleID())
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/RustPreviewInfo.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, RustPreviewIdentity.bundleIdentifier)
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "CombinedSessionTrackerRustPreview")
        XCTAssertEqual(plist["CFBundleIconFile"] as? String, "AppIcon")
    }

    func testPreviewWritesOnlyToItsOwnDefaultsSuite() throws {
        let marker = "rustPreviewIsolationProbe.\(UUID().uuidString)"
        let preview = RustPreviewIdentity.defaults()
        defer { preview.removeObject(forKey: marker) }
        preview.set("preview-only", forKey: marker)
        XCTAssertEqual(preview.string(forKey: marker), "preview-only")

        let productionSuites = [
            try defaultsServiceDomain("Sources/GPTSessionPinger/SettingsStore.swift"),
            try defaultsServiceDomain("Sources/ClaudeSessionPinger/SettingsStore.swift"),
            try productionBundleID()
        ]
        for suite in productionSuites {
            XCTAssertNil(UserDefaults(suiteName: suite)?.object(forKey: marker), "preview marker leaked into \\(suite)")
        }
    }
}
