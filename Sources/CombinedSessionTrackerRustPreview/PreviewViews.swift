import SwiftUI
import TrackerDesignSystem

/// Root of the fixture-only menu-bar content. Claude and Codex
/// remain separate tabs; each provider shows only its own saved
/// profiles, and unavailable readings stay unavailable rather than borrowed.
@MainActor
struct RustPreviewRootView: View {
    @ObservedObject var appModel: RustPreviewAppModel

    var body: some View {
        RustPreviewDashboardView(model: appModel)
            .task { appModel.reloadMultiAccountStore() }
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
