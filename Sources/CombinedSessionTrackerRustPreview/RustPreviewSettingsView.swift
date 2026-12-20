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
                VStack(alignment: .leading, spacing: 12) {
                    RustPreviewMultiAccountSettingsSection(
                        feature: model.settingsFeature,
                        store: $model.multiAccountStore,
                        bridge: model.multiAccountBridge,
                        storeFile: model.multiAccountStoreFile
                    )
                    RustPreviewCodexLoginSettingsSection(model: model)
                }
            )
        )
        .defaultAppStorage(Self.fixtureDefaults)
        .onDisappear { model.cancelCodexLogin() }
    }

    private static var fixtureDefaults: UserDefaults {
        guard let defaults = UserDefaults(suiteName: GPTFeatureState.fixtureDefaultsSuiteName) else {
            preconditionFailure("Unable to create isolated Codex preview defaults.")
        }
        return defaults
    }
}

@MainActor
private struct RustPreviewCodexLoginSettingsSection: View {
    @ObservedObject var model: RustPreviewAppModel

    var body: some View {
        TrackerSettingsSection("Codex profile sign-in") {
            VStack(alignment: .leading, spacing: 8) {
                TrackerSettingsCaption("This starts the official CLI sign-in in the selected profile's isolated home. Credentials stay CLI-owned; the shared-app sign-in remains disabled. Identity is saved only after you confirm it.")
                ForEach(model.multiAccountStore.profiles.filter { $0.provider == .codex }) { profile in
                    HStack {
                        Text(profile.label).font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button("Log in") { model.startCodexLogin(profileID: profile.id) }
                            .accessibilityIdentifier("rust-preview-codex-login-profile-\(profile.id)")
                    }
                }
                if let coordinator = model.loginCoordinator {
                    RustPreviewCodexLoginStateView(
                        coordinator: coordinator,
                        onConfirm: { model.confirmCodexLogin() },
                        onCancel: { model.cancelCodexLogin() },
                        onOpen: { model.openCodexVerificationPage($0) }
                    )
                }
                if model.loginError { TrackerSettingsCaption("Codex sign-in could not be completed.") }
            }
        }
    }
}

@MainActor
private struct RustPreviewCodexLoginStateView: View {
    @ObservedObject var coordinator: CodexPreviewAccountLoginCoordinator
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onOpen: (URL) -> Void

    var body: some View {
        Group {
            switch coordinator.state {
            case .starting:
                VStack(alignment: .leading, spacing: 6) {
                    TrackerSettingsCaption("Starting Codex sign-in…")
                    Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                }
            case let .awaitingVerification(code, url):
                VStack(alignment: .leading, spacing: 6) {
                    Text("Code: \(code)").textSelection(.enabled)
                    Text(url.absoluteString).textSelection(.enabled)
                    HStack {
                        Button("Open verification page") { onOpen(url) }
                            .accessibilityIdentifier("rust-preview-codex-open-verification")
                        Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                    }
                }
            case let .awaitingConfirmation(identity):
                VStack(alignment: .leading, spacing: 6) {
                    Text("Observed account: \(identity.email)")
                    if let workspace = identity.workspaceName { Text("Workspace: \(workspace)") }
                    Text("Plan: \(identity.planType)")
                    HStack {
                        if let url = coordinator.verificationURL {
                            Button("Open verification page") { onOpen(url) }
                                .accessibilityIdentifier("rust-preview-codex-open-verification")
                        }
                        Button("Confirm this Codex account", action: onConfirm).accessibilityIdentifier("rust-preview-codex-login-confirm")
                        Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                    }
                }
            case .pinning:
                VStack(alignment: .leading, spacing: 6) {
                    TrackerSettingsCaption("Saving confirmed account…")
                    Button("Cancel", action: onCancel).accessibilityIdentifier("rust-preview-codex-login-cancel")
                }
            case .connected:
                TrackerSettingsCaption("Codex account signed in.")
            case .failed:
                TrackerSettingsCaption("Codex sign-in could not be completed.")
            case .cancelled:
                TrackerSettingsCaption("Codex sign-in cancelled.")
            case .idle:
                EmptyView()
            }
        }
        .font(.system(size: 12))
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
