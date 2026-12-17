import SwiftUI
import TrackerDesignSystem

/// Root of the preview window. It is built only from `TrackerDesignSystem`
/// components (`TrackerMenuStack`, `TrackerMenuCard`, `TrackerMenuUsageRow`,
/// `TrackerSectionHeader`) plus segmented pickers, and it reads data only
/// through a `PreviewUsageSource`.
struct RustPreviewRootView: View {
    let source: PreviewUsageSource
    @State private var provider: PreviewProvider
    @State private var scenario: PreviewScenario = .freshRust
    private let defaults: UserDefaults

    init(source: PreviewUsageSource = FixtureUsageSource(), defaults: UserDefaults = RustPreviewIdentity.defaults()) {
        self.source = source
        self.defaults = defaults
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
            MultiAccountMenuSection()
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 360, height: 620)
        .onChange(of: provider) { newValue in defaults.set(newValue.rawValue, forKey: "selectedProvider") }
    }

    @ViewBuilder
    private var content: some View {
        switch Result(catching: { try source.usage(for: provider, scenario: scenario) }) {
        case .success(let usage): PreviewUsageCard(usage: usage)
        case .failure(let error):
            Text("Fixture failed to load: \(error.localizedDescription)").foregroundColor(.red)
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
