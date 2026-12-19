import GPTTrackerFeature
import SwiftUI
import TrackerDesignSystem

/// The standalone preview uses the same Codex Settings shell as the released
/// app, with fixture-only account management injected into General.
@MainActor
struct RustPreviewSettingsView: View {
    @ObservedObject var model: RustPreviewAppModel
    @State private var selectedTab: TrackerSettingsTab = .general

    var body: some View {
        GPTCombinedSettingsContent(
            feature: model.settingsFeature,
            tab: .codex,
            topLeadingInset: 0,
            selectedTab: $selectedTab,
            accountProviderLabel: "Codex",
            additionalGeneralContent: AnyView(
                RustPreviewMultiAccountSettingsSection(
                    feature: model.settingsFeature,
                    store: $model.multiAccountStore,
                    bridge: model.multiAccountBridge,
                    storeFile: model.multiAccountStoreFile
                )
            )
        )
        .defaultAppStorage(Self.fixtureDefaults)
    }

    private static var fixtureDefaults: UserDefaults {
        guard let defaults = UserDefaults(suiteName: GPTFeatureState.fixtureDefaultsSuiteName) else {
            preconditionFailure("Unable to create isolated Codex preview defaults.")
        }
        return defaults
    }
}

@MainActor
private struct RustPreviewMultiAccountSettingsSection: View {
    @ObservedObject var feature: GPTFeatureState
    @Binding var store: MultiAccountStore
    let bridge: MultiAccountMenuBridge
    let storeFile: MultiAccountStoreFile

    var body: some View {
        MultiAccountMenuSection(
            bridge: bridge,
            storeFile: storeFile,
            store: $store,
            providers: [.codex],
            presentation: .settings,
            clearGlass: feature.prefersClearGlass
        )
        .accessibilityIdentifier("rust-preview-codex-multi-account-section")
    }
}
