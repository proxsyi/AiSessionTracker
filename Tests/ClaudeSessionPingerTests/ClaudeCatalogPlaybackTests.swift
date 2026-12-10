import XCTest
@testable import CombinedSessionTracker
import TrackerDesignSystem

/// Offline playback of a Rust-rendered Claude observed-model
/// catalog (synthetic fixture only; no provider contact). The
/// fixture JSON mirrors `claude_models::typed_catalog_result` —
/// pinned by the Rust test `typed_catalog_result_pins_the_swift_envelope_shape`.
@MainActor
final class ClaudeCatalogPlaybackTests: XCTestCase {
    private final class Box {
        var value: [ClaudeObservedModel]?
    }

    private func typedFixture() throws -> [String: Any] {
        let json = """
        {"schemaVersion":1,"status":"complete","source":"sdk-supportedModels","accountSpecificProven":false,"models":[
          {"slug":"claude-sonnet-4-5","title":"Sonnet 4.5","description":"Synthetic fixture description","resolvedModel":null,"efforts":["low","medium","high"],"effortSupport":"known","supportsAdaptiveThinking":true,"supportsFastMode":null,"supportsAutoMode":null},
          {"slug":"sonnet","title":"Sonnet (alias)","description":"Alias fixture entry","resolvedModel":"claude-sonnet-4-5","efforts":[],"effortSupport":"known","supportsAdaptiveThinking":null,"supportsFastMode":null,"supportsAutoMode":null}
        ]}
        """
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return object
    }

    private func makeAppState(
        pinnedModel: String = "my-stored-pin",
        provider: @escaping () async -> [ClaudeObservedModel]?
    ) throws -> (AppState, SettingsStore) {
        let suiteName = "ais-claude-catalog-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ais-claude-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
            defaults.removePersistentDomain(forName: suiteName)
        }
        // Stored pin must survive every refresh untouched.
        defaults.set(pinnedModel, forKey: "model")
        defaults.set(false, forKey: "scheduledPingsEnabled")
        defaults.set(false, forKey: "enableScheduledWake")
        let settings = SettingsStore(defaultsOverride: defaults, usesKeychain: false)
        let stats = StatsStore(fileURL: tempDir.appendingPathComponent("history.json"))
        let weeklyHistory = TrackerWeeklyHistoryStore(
            storageFolder: "ClaudeCatalogPlaybackTests",
            fileURL: tempDir.appendingPathComponent("usage-history.json")
        )
        let appState = AppState(
            settings: settings,
            stats: stats,
            updatesEnabled: false,
            weeklyHistory: weeklyHistory,
            claudeCatalogProvider: provider
        )
        return (appState, settings)
    }

    func testInjectedFixturePopulatesObservedModelsPreservingPinAndCandidates() async throws {
        let fixture = try typedFixture()
        let (appState, settings) = try makeAppState {
            ClaudeModelCatalog.decode(fixture)
        }
        XCTAssertEqual(settings.model, "my-stored-pin")

        await appState.refreshClaudeCatalogForTesting()

        XCTAssertEqual(appState.observedModels.map(\.slug), ["claude-sonnet-4-5", "sonnet"])
        XCTAssertEqual(appState.observedModels.map(\.title), ["Sonnet 4.5", "Sonnet (alias)"])
        XCTAssertEqual(appState.observedModels[0].effortIDs, ["low", "medium", "high"])
        XCTAssertTrue(appState.observedModels[0].effortSupportKnown)
        XCTAssertEqual(appState.observedModels[0].supportsAdaptiveThinking, true)
        XCTAssertEqual(appState.observedModels[1].resolvedModel, "claude-sonnet-4-5")
        XCTAssertEqual(appState.observedModels[1].effortIDs, [])
        XCTAssertTrue(appState.observedModels[1].effortSupportKnown)
        // Pin and outgoing candidate pool are untouched: observed
        // rows are playback/display data only.
        XCTAssertEqual(settings.model, "my-stored-pin")
        XCTAssertEqual(appState.availableModels, [])
    }

    func testUnavailableAndEmptyRefreshesPreserveObservedRows() async throws {
        let fixture = try typedFixture()
        let box = Box()
        box.value = ClaudeModelCatalog.decode(fixture)
        let (appState, settings) = try makeAppState { box.value }

        await appState.refreshClaudeCatalogForTesting()
        let populated = appState.observedModels
        XCTAssertEqual(populated.map(\.slug), ["claude-sonnet-4-5", "sonnet"])

        box.value = nil
        await appState.refreshClaudeCatalogForTesting()
        XCTAssertEqual(appState.observedModels, populated)

        box.value = []
        await appState.refreshClaudeCatalogForTesting()
        XCTAssertEqual(appState.observedModels, populated)
        XCTAssertEqual(settings.model, "my-stored-pin")
        XCTAssertEqual(appState.availableModels, [])
    }

    func testTypedDecoderRejectsMalformedEnvelopes() throws {
        let base = try typedFixture()
        XCTAssertNotNil(ClaudeModelCatalog.decode(base))

        func mutated(_ mutate: (inout [String: Any]) -> Void) -> [String: Any] {
            var copy = base
            mutate(&copy)
            return copy
        }
        func mutatedModel(_ mutate: (inout [String: Any]) -> Void) -> [String: Any] {
            var copy = base
            var models = copy["models"] as? [[String: Any]] ?? []
            mutate(&models[0])
            copy["models"] = models
            return copy
        }

        XCTAssertNil(ClaudeModelCatalog.decode(mutated { $0["schemaVersion"] = 2 }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutated { $0["schemaVersion"] = true as NSNumber }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutated { $0["status"] = "partial" }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutated { $0["source"] = "console-model-list" }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutated { $0["accountSpecificProven"] = true as NSNumber }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutatedModel { model in
            model["efforts"] = ["ultra"]
        }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutatedModel { model in
            model["effortSupport"] = "unknown"
        }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutatedModel { model in
            model["slug"] = String(repeating: "x", count: 257)
        }))
        XCTAssertNil(ClaudeModelCatalog.decode(mutated { copy in
            var models = copy["models"] as? [[String: Any]] ?? []
            models.append(models[0])
            copy["models"] = models
        }))
    }

    /// Review blocker regression: an observed-only haiku must never
    /// reach the legacy "Use lowest usage" pick or outgoing
    /// candidates, even though it appears in the display union.
    func testObservedOnlyHaikuNeverEntersLegacyCandidatesOrButtonPick() async throws {
        let observed = ClaudeObservedModel(
            slug: "haiku-fixture-unknown",
            title: "Haiku Fixture Unknown",
            description: "synthetic",
            resolvedModel: nil,
            effortIDs: [],
            effortSupportKnown: false,
            supportsAdaptiveThinking: nil,
            supportsFastMode: nil,
            supportsAutoMode: nil
        )
        let (appState, settings) = try makeAppState { [observed] }
        await appState.refreshClaudeCatalogForTesting()

        XCTAssertEqual(appState.observedModels.map(\.slug), ["haiku-fixture-unknown"])
        XCTAssertEqual(settings.model, "my-stored-pin")
        // Outgoing candidates derive from availableModels + fallback
        // only; playback must not write availableModels.
        XCTAssertEqual(appState.availableModels, [])

        let legacy = ClaudeModelPickerCandidates.legacyOptions(
            selected: settings.model,
            availableModels: appState.availableModels,
            fallbackModels: ["legacy-sonnet", "legacy-haiku"]
        )
        XCTAssertFalse(legacy.contains("haiku-fixture-unknown"))
        // The button pick (lowestUsagePick over legacy candidates)
        // lands on the known legacy haiku, never the observed one.
        XCTAssertEqual(
            ClaudeModelPickerCandidates.lowestUsagePick(
                selected: settings.model,
                availableModels: appState.availableModels,
                fallbackModels: ["legacy-sonnet", "legacy-haiku"],
                observedSlugs: appState.observedModels.map(\.slug)
            ),
            "legacy-haiku"
        )
        // With no legacy haiku at all, the pick is nil (button keeps
        // the pin) despite the observed haiku in the display union.
        XCTAssertNil(
            ClaudeModelPickerCandidates.lowestUsagePick(
                selected: settings.model,
                availableModels: appState.availableModels,
                fallbackModels: ["legacy-sonnet"],
                observedSlugs: appState.observedModels.map(\.slug)
            )
        )

        let display = ClaudeModelPickerCandidates.displayOptions(
            selected: settings.model,
            availableModels: appState.availableModels,
            observedSlugs: appState.observedModels.map(\.slug),
            fallbackModels: ["legacy-sonnet"]
        )
        XCTAssertTrue(display.contains("haiku-fixture-unknown"))
        XCTAssertEqual(display.first, "my-stored-pin")
        XCTAssertEqual(settings.model, "my-stored-pin")
    }

    /// Remaining case: the person explicitly pinned the fixture-only
    /// slug. Legacy display still prepends it, but the button search
    /// must skip it (observed-only) and choose an eligible legacy
    /// haiku — without changing the saved pin itself.
    func testPinnedObservedOnlyHaikuIsSkippedByLowestUsagePick() async throws {
        let observed = ClaudeObservedModel(
            slug: "haiku-fixture-unknown",
            title: "Haiku Fixture Unknown",
            description: "synthetic",
            resolvedModel: nil,
            effortIDs: [],
            effortSupportKnown: false,
            supportsAdaptiveThinking: nil,
            supportsFastMode: nil,
            supportsAutoMode: nil
        )
        let (appState, settings) = try makeAppState(
            pinnedModel: "haiku-fixture-unknown"
        ) { [observed] }
        await appState.refreshClaudeCatalogForTesting()

        XCTAssertEqual(settings.model, "haiku-fixture-unknown")
        XCTAssertEqual(appState.availableModels, [])
        // Display order unchanged: pin still prepended there.
        XCTAssertEqual(
            ClaudeModelPickerCandidates.legacyOptions(
                selected: settings.model,
                availableModels: appState.availableModels,
                fallbackModels: ["legacy-sonnet", "legacy-haiku"]
            ).first,
            "haiku-fixture-unknown"
        )
        // Eligible legacy row exists: button pick skips the
        // observed-only pin and chooses it.
        XCTAssertEqual(
            ClaudeModelPickerCandidates.lowestUsagePick(
                selected: settings.model,
                availableModels: appState.availableModels,
                fallbackModels: ["legacy-sonnet", "legacy-haiku"],
                observedSlugs: appState.observedModels.map(\.slug)
            ),
            "legacy-haiku"
        )
        // No legacy haiku: pick is nil, so the button keeps the pin.
        XCTAssertNil(
            ClaudeModelPickerCandidates.lowestUsagePick(
                selected: settings.model,
                availableModels: appState.availableModels,
                fallbackModels: ["legacy-sonnet"],
                observedSlugs: appState.observedModels.map(\.slug)
            )
        )
        // Pure helper: pin and candidate pool untouched throughout.
        XCTAssertEqual(settings.model, "haiku-fixture-unknown")
        XCTAssertEqual(appState.availableModels, [])
    }

    func testDecoderCapsModelsArrayAtRustBoundBeforeIterating() throws {
        func envelope(modelCount: Int) -> [String: Any] {
            let models: [[String: Any]] = (0..<modelCount).map { index in
                [
                    "slug": "model-\(index)",
                    "title": "Model \(index)",
                    "description": "synthetic",
                    "resolvedModel": NSNull(),
                    "efforts": [String](),
                    "effortSupport": "known",
                    "supportsAdaptiveThinking": NSNull(),
                    "supportsFastMode": NSNull(),
                    "supportsAutoMode": NSNull(),
                ]
            }
            return [
                "schemaVersion": 1,
                "status": "complete",
                "source": "sdk-supportedModels",
                "accountSpecificProven": false as NSNumber,
                "models": models,
            ]
        }
        XCTAssertEqual(ClaudeModelCatalog.decode(envelope(modelCount: 512))?.count, 512)
        XCTAssertNil(ClaudeModelCatalog.decode(envelope(modelCount: 513)))
    }
}
