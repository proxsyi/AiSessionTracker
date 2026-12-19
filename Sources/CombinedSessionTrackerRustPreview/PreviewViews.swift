import SwiftUI
import TrackerDesignSystem

/// Root of the preview window. It is built only from `TrackerDesignSystem`
/// components (`TrackerMenuStack`, `TrackerMenuCard`, `TrackerMenuUsageRow`,
/// `TrackerSectionHeader`) plus segmented pickers, and it reads data
/// through a `PreviewUsageSource` and, for Claude/Codex once at least one
/// account exists, through the real multi-account store below.
///
/// Production wiring, scoped to this preview app only: the main usage
/// card above the divider is the same `MultiAccountStore` the
/// `MultiAccountMenuSection` below manages, not two independent demos on
/// one screen. With no profiles for the selected provider (the default,
/// un-migrated state) the card is byte-for-byte the original
/// single-provider scenario fixture — this preserves existing behavior
/// exactly until an account is actually added or migrated. ChatGPT always
/// stays on the scenario fixture; it has no multi-account support.
struct RustPreviewRootView: View {
    let source: PreviewUsageSource
    @State private var provider: PreviewProvider
    @State private var scenario: PreviewScenario = .freshRust
    private let defaults: UserDefaults
    @StateObject private var appModel: RustPreviewAppModel

    private var multiAccountStore: MultiAccountStore { appModel.multiAccountStore }
    private var multiAccountBridge: MultiAccountMenuBridge { appModel.multiAccountBridge }
    private var multiAccountStoreFile: MultiAccountStoreFile { appModel.multiAccountStoreFile }

    init(
        source: PreviewUsageSource = FixtureUsageSource(),
        defaults: UserDefaults = RustPreviewIdentity.defaults(),
        appModel: RustPreviewAppModel? = nil,
        multiAccountBridge: MultiAccountMenuBridge? = nil,
        multiAccountStoreFile: MultiAccountStoreFile? = nil
    ) {
        self.source = source
        self.defaults = defaults
        let modelFactory = {
            appModel ?? RustPreviewAppModel(
                multiAccountBridge: multiAccountBridge ?? MultiAccountMenuBridge(),
                multiAccountStoreFile: multiAccountStoreFile
            )
        }
        _appModel = StateObject(wrappedValue: modelFactory())
        _provider = State(initialValue: PreviewProvider(rawValue: defaults.string(forKey: "selectedProvider") ?? "") ?? .claude)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fixture data only. No account, network or Keychain is used.")
                .font(.system(size: 11)).foregroundColor(.secondary)
            Picker("Provider", selection: $provider) {
                ForEach(PreviewProvider.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Picker("Scenario", selection: $scenario) {
                ForEach(PreviewScenario.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            content
            Divider()
            MultiAccountMenuSection(
                bridge: multiAccountBridge,
                storeFile: multiAccountStoreFile,
                store: $appModel.multiAccountStore
            )
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 360, height: 620)
        .onChange(of: provider) { newValue in defaults.set(newValue.rawValue, forKey: "selectedProvider") }
        .task { appModel.reloadMultiAccountStore() }
    }

    @ViewBuilder
    private var content: some View {
        if let mapped = provider.multiAccountProvider, !multiAccountStore.profiles(for: mapped).isEmpty {
            MultiAccountDrivenUsageCard(provider: mapped, store: multiAccountStore, bridge: multiAccountBridge)
        } else {
            switch Result(catching: { try source.usage(for: provider, scenario: scenario) }) {
            case .success(let usage): PreviewUsageCard(usage: usage)
            case .failure(let error):
                Text("Fixture failed to load: \(error.localizedDescription)").foregroundColor(.red)
            }
        }
    }
}

/// The main usage card once the selected provider actually has at least
/// one multi-account profile. Resolves the provider's current menu
/// selection (a specific account, or Combined) the same way
/// `MultiAccountMenuSection` does, through the same bridge and the same
/// fixture readings — this view exists so that choice drives the card a
/// user actually looks at, not only the management section below it.
struct MultiAccountDrivenUsageCard: View {
    let provider: MultiAccountProvider
    let store: MultiAccountStore
    let bridge: MultiAccountMenuBridge
    @State private var fiveHour: MultiAccountWindowResult?
    @State private var weekly: MultiAccountWindowResult?
    @State private var loadError: String?

    private var accounts: [MultiAccountProfile] { store.profiles(for: provider) }
    private var selection: MultiAccountMenuSelection { store.selection(for: provider) }

    var body: some View {
        TrackerMenuStack {
            TrackerMenuCard(clearGlass: true) {
                VStack(alignment: .leading, spacing: 10) {
                    TrackerSectionHeader(text: "\(provider.displayName) · \(selectionLabel)")
                    if let loadError {
                        Text("Fixture failed to load: \(loadError)").foregroundColor(.red).font(.system(size: 11))
                    } else if let fiveHour, let weekly {
                        usageRow(title: "Five-hour", result: fiveHour)
                        usageRow(title: "Weekly", result: weekly)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text("Account-aware via the multi-account store below — still fixture data only.")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
        }
        .task(id: "\(provider.rawValue)-\(selection.tag)-\(accounts.count)") { await load() }
    }

    private var selectionLabel: String {
        switch selection {
        case .combined: return "Combined"
        case .specific(let id): return accounts.first { $0.id == id }?.label ?? id
        }
    }

    @ViewBuilder
    private func usageRow(title: String, result: MultiAccountWindowResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            TrackerMenuUsageRow(
                title: title, value: result.value.displayLabel, percent: result.value.percentForBar,
                detail: nil, missingDetail: nil, valueColor: color(result.value.percentForBar), clearGlass: true
            )
            ForEach(result.excluded, id: \.accountId) { exclusion in
                Text("\(exclusion.accountId): \(exclusion.displayReason)")
                    .font(.system(size: 10)).foregroundColor(.secondary)
            }
        }
    }

    private func color(_ percent: Int?) -> Color {
        guard let percent else { return .secondary }
        return percent >= 90 ? .red : percent >= 70 ? .orange : .green
    }

    private func load() async {
        loadError = nil
        do {
            let result = try await bridge.resolveWindows(
                provider: provider, accounts: accounts, selection: selection,
                readings: MultiAccountFixtures.readings(for: provider, accounts: accounts)
            )
            fiveHour = result.fiveHour
            weekly = result.weekly
        } catch {
            loadError = "\(error)"
        }
    }
}

struct PreviewUsageCard: View {
    let usage: PreviewProviderUsage

    var body: some View {
        TrackerMenuStack {
            TrackerMenuCard(clearGlass: true) {
                VStack(alignment: .leading, spacing: 10) {
                    TrackerSectionHeader(text: usage.plan ?? usage.provider.rawValue)
                    ForEach(usage.meters) { meter in
                        TrackerMenuUsageRow(
                            title: "\(meter.title) · \(meter.source)",
                            value: meter.percent.map { "\($0)%" } ?? "—",
                            percent: meter.percent, detail: meter.detail,
                            missingDetail: "No data", valueColor: color(meter.percent), clearGlass: true)
                    }
                    ForEach(usage.notes, id: \.self) { note in
                        Text(note).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private func color(_ percent: Int?) -> Color {
        guard let percent else { return .secondary }
        return percent >= 90 ? .red : percent >= 70 ? .orange : .green
    }
}
