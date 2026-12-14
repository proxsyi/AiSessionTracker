import Foundation
import XCTest
@testable import GPTTrackerFeature

/// Offline entry-point fixtures for the internal Codex catalog
/// route: AppState (combined-app entry) -> Rust `--models` helper
/// -> synthetic fake app-server. Disposable defaults/history only;
/// no live provider contact, no real user defaults. Production
/// wiring stays nil-provider (web path), so these tests exercise
/// the injected route exclusively.
@MainActor
final class CodexCatalogConsumptionTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-catalog-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "ais-catalog-tests-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        if let suiteName { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var helperPath: String {
        if let override = ProcessInfo.processInfo.environment["AIS_CODEX_TRANSPORT_BIN"],
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RustCore/target/release/ais-codex-transport").path
    }

    private func writeFake(mode: String) throws -> String {
        let script = """
        #!/usr/bin/python3
        import sys, json
        mode = sys.argv[1] if len(sys.argv) > 1 else "good"
        def model(slug, title, hidden, efforts):
            return {"id": slug, "model": slug, "displayName": title,
                    "description": "synthetic fixture", "hidden": hidden,
                    "isDefault": slug == "gpt-fixture-a",
                    "defaultReasoningEffort": efforts[0] if efforts else "low",
                    "supportedReasoningEfforts": [
                        {"description": e, "reasoningEffort": e} for e in efforts]}
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            req = json.loads(line)
            method = req.get("method")
            if method == "initialized":
                continue
            rid = req.get("id")
            if method == "initialize":
                out = {"id": rid, "result": {}}
            elif method == "account/read":
                if mode == "apikeyacct":
                    account, requires = {"type": "apiKey"}, True
                elif mode == "usagebasedacct":
                    account = {"type": "chatgpt", "email": "a@b.example",
                               "planType": "self_serve_business_usage_based", "workspaceName": None}
                    requires = True
                else:
                    account = {"type": "chatgpt", "email": "a@b.example",
                               "planType": "plus", "workspaceName": None}
                    requires = True
                out = {"id": rid, "result": {"account": account, "requiresOpenaiAuth": requires}}
            elif method == "model/list":
                if mode == "badpage":
                    out = {"id": rid, "result": {"data": [{"model": "fixture-x"}], "nextCursor": None}}
                elif mode == "emptycatalog":
                    out = {"id": rid, "result": {"data": [], "nextCursor": None}}
                else:
                    out = {"id": rid, "result": {"data": [
                        model("gpt-fixture-a", "Fixture A", False, ["low", "high"]),
                        model("gpt-fixture-hidden", "Fixture Hidden", True, ["low"]),
                        model("gpt-fixture-b", "Fixture B", False, [])],
                        "nextCursor": None}}
            else:
                out = {"id": rid, "error": {"code": -32601, "message": "unknown method"}}
            sys.stdout.write(json.dumps(out) + "\\n")
            sys.stdout.flush()
        """
        let executable = tempDir.appendingPathComponent("fake-app-server")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return executable.path
    }

    private func makeAppState(mode: String, pinnedModel: String) throws -> (AppState, SettingsStore) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        settings.pingModel = pinnedModel
        let history = UsageHistoryStore(fileURL: tempDir.appendingPathComponent("usage-history.json"))
        let fake = try writeFake(mode: mode)
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let appState = AppState(
            settings: settings,
            history: history,
            updatesEnabled: false,
            codexCatalogProvider: {
                await UsageChecker.refreshCodexCatalogFromRustBridge(
                    bridge: bridge, executable: fake, arguments: [mode])
            },
            scheduleRefreshes: false
        )
        return (appState, settings)
    }

    /// End-to-end: combined-app entry populates the existing model
    /// store from the Rust route; hidden excluded, exact visible
    /// slugs/titles/efforts preserved, billing unknown, stored pin
    /// untouched, legacy name-rank helper cannot pick a discovered
    /// row.
    func testCatalogEntryPopulatesWorkModelsAndPreservesPin() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (appState, settings) = try makeAppState(mode: "good", pinnedModel: "my-stored-pin")
        await appState.refreshCodexModelCatalog()

        let work = settings.availablePingModels.filter { $0.isWorkMode }
        XCTAssertEqual(work.map(\.slug), ["gpt-fixture-a", "gpt-fixture-b"])
        XCTAssertEqual(work.first?.title, "Fixture A")
        XCTAssertEqual(work.first?.thinkingEfforts.map(\.id), ["low", "high"])
        XCTAssertEqual(work.last?.thinkingEfforts.map(\.id), [])
        XCTAssertTrue(work.allSatisfy { $0.catalogBilling == .unknown && $0.discoveredViaRust })
        XCTAssertEqual(settings.pingModel, "my-stored-pin")
        XCTAssertNil(ChatGPTModelCatalog.lowestUsageOption(in: settings.availablePingModels, workMode: true))
    }

    /// Wrong auth and usage-based billing: nothing registered, pin
    /// and prior (empty) list preserved.
    func testCatalogEntryRegistersNothingForBadAuthOrUsageBased() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        for mode in ["apikeyacct", "usagebasedacct"] {
            let (appState, settings) = try makeAppState(mode: mode, pinnedModel: "my-stored-pin")
            await appState.refreshCodexModelCatalog()
            XCTAssertTrue(settings.availablePingModels.isEmpty, mode)
            XCTAssertEqual(settings.pingModel, "my-stored-pin", mode)
            try FileManager.default.removeItem(at: tempDir.appendingPathComponent("fake-app-server"))
        }
    }

    /// Malformed page (helper-side schema failure): existing rows
    /// and pins survive a forced refresh untouched.
    func testCatalogEntryKeepsExistingRowsOnMalformedPage() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (appState, settings) = try makeAppState(mode: "good", pinnedModel: "my-stored-pin")
        await appState.refreshCodexModelCatalog()
        let before = settings.availablePingModels
        XCTAssertFalse(before.isEmpty)

        let badFake = try writeFake(mode: "badpage")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let second = AppState(
            settings: settings,
            history: UsageHistoryStore(fileURL: tempDir.appendingPathComponent("usage-history.json")),
            updatesEnabled: false,
            codexCatalogProvider: {
                await UsageChecker.refreshCodexCatalogFromRustBridge(
                    bridge: bridge, executable: badFake, arguments: ["badpage"])
            },
            scheduleRefreshes: false
        )
        await second.refreshCodexModelCatalog()
        XCTAssertEqual(settings.availablePingModels, before)
        XCTAssertEqual(settings.pingModel, "my-stored-pin")
    }

    /// Authoritative completed-empty catalog: clears only Codex
    /// rows; the ChatGPT (web) row and the stored pin survive.
    /// Distinct from unavailable refresh, which retains rows
    /// (covered by the malformed-page test above).
    func testAuthoritativeEmptyCatalogClearsOnlyCodexRows() async throws {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            throw XCTSkip("ais-codex-transport helper not built: \(helperPath)")
        }
        let (appState, settings) = try makeAppState(mode: "good", pinnedModel: "my-stored-pin")
        settings.registerAvailablePingModels([
            ChatGPTModelOption(slug: "web-chat-model", title: "Web Chat", reasoningType: "none", thinkingEfforts: [], isWorkMode: false)
        ])
        settings.pingModel = "my-stored-pin"
        await appState.refreshCodexModelCatalog()
        XCTAssertEqual(settings.availablePingModels.filter { $0.isWorkMode }.map(\.slug), ["gpt-fixture-a", "gpt-fixture-b"])
        XCTAssertTrue(settings.availablePingModels.contains { $0.slug == "web-chat-model" })

        let emptyFake = try writeFake(mode: "emptycatalog")
        let bridge = CodexRustBridge(helperPath: helperPath, timeout: 10)
        let second = AppState(
            settings: settings,
            history: UsageHistoryStore(fileURL: tempDir.appendingPathComponent("usage-history.json")),
            updatesEnabled: false,
            codexCatalogProvider: {
                await UsageChecker.refreshCodexCatalogFromRustBridge(
                    bridge: bridge, executable: emptyFake, arguments: ["emptycatalog"])
            },
            scheduleRefreshes: false
        )
        await second.refreshCodexModelCatalog()
        XCTAssertEqual(settings.availablePingModels.map(\.slug), ["web-chat-model"])
        XCTAssertEqual(settings.pingModel, "my-stored-pin")
    }

    /// Typed-decoder contract: wrong version/status/shape fails
    /// closed (nil = unavailable); complete-empty decodes to [].
    func testTypedDecoderRejectsWrongVersionStatusAndDuplicates() {
        let good: [String: Any] = [
            "schemaVersion": 1, "status": "complete",
            "models": [["slug": "a", "title": "A", "efforts": [["id": "low", "title": "Low"]]]]
        ]
        XCTAssertEqual(ChatGPTModelCatalog.decodeCodexCatalogResult(good)?.map(\.slug), ["a"])

        var wrongVersion = good; wrongVersion["schemaVersion"] = 2
        XCTAssertNil(ChatGPTModelCatalog.decodeCodexCatalogResult(wrongVersion))
        var boolVersion = good; boolVersion["schemaVersion"] = true as NSNumber
        XCTAssertNil(ChatGPTModelCatalog.decodeCodexCatalogResult(boolVersion))
        var wrongStatus = good; wrongStatus["status"] = "partial"
        XCTAssertNil(ChatGPTModelCatalog.decodeCodexCatalogResult(wrongStatus))
        var dupSlug = good
        dupSlug["models"] = [
            ["slug": "a", "title": "A", "efforts": []],
            ["slug": "a", "title": "A2", "efforts": []]
        ]
        XCTAssertNil(ChatGPTModelCatalog.decodeCodexCatalogResult(dupSlug))

        let empty: [String: Any] = ["schemaVersion": 1, "status": "complete", "models": [] as [[String: Any]]]
        XCTAssertEqual(ChatGPTModelCatalog.decodeCodexCatalogResult(empty), [])
    }

    func testCodexPickerUsesOnlyRustDiscoveredWorkModelsInCatalogOrder() {
        let models = [
            ChatGPTModelOption(slug: "web-chat", title: "Web Chat", reasoningType: "none", thinkingEfforts: [], isWorkMode: false),
            ChatGPTModelOption(slug: "legacy-work", title: "Legacy Work", reasoningType: "reasoning", thinkingEfforts: [], isWorkMode: true),
            ChatGPTModelOption(slug: "codex-b", title: "Codex B", reasoningType: "reasoning", thinkingEfforts: [], isWorkMode: true, discoveredViaRust: true),
            ChatGPTModelOption(slug: "codex-a", title: "Codex A", reasoningType: "reasoning", thinkingEfforts: [], isWorkMode: true, discoveredViaRust: true)
        ]

        let entries = CodexModelPickerOption.make(from: models, selectedSlug: "codex-a")

        XCTAssertEqual(entries.map(\.slug), ["codex-b", "codex-a"])
        XCTAssertTrue(entries.allSatisfy { $0.availability == .discovered })
    }

    func testCodexPickerPreservesButDisablesSavedModelAbsentFromDiscovery() {
        let discovered = ChatGPTModelOption(
            slug: "codex-current", title: "Current Codex", reasoningType: "reasoning",
            thinkingEfforts: [], isWorkMode: true, discoveredViaRust: true
        )

        let entries = CodexModelPickerOption.make(from: [discovered], selectedSlug: "saved-pin")

        XCTAssertEqual(entries.map(\.slug), ["saved-pin", "codex-current"])
        XCTAssertEqual(entries.first?.availability, .savedButNotDiscovered)
        XCTAssertFalse(entries.first?.isSelectable ?? true)
        XCTAssertEqual(entries.last?.availability, .discovered)
        XCTAssertTrue(entries.last?.isSelectable ?? false)
    }

    func testExplicitCodexCatalogRefreshBypassesHourlyCache() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        var providerCalls = 0
        let appState = AppState(
            settings: settings,
            history: UsageHistoryStore(fileURL: tempDir.appendingPathComponent("refresh-history.json")),
            updatesEnabled: false,
            codexCatalogProvider: {
                providerCalls += 1
                return []
            },
            scheduleRefreshes: false,
            fixtureOnly: true
        )

        await appState.refreshCodexModelCatalog()
        await appState.refreshCodexModelCatalog()

        XCTAssertEqual(providerCalls, 2)
        XCTAssertFalse(appState.isRefreshingModelCatalog)
    }
}
