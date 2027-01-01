import AppKit
import SwiftUI
import TrackerDesignSystem

@MainActor
struct RustPreviewDashboardView: View {
    @ObservedObject var model: RustPreviewAppModel
    @ObservedObject var panelLayout = RustPreviewPanelLayout(isNative: false)
    var onIdealHeight: ((CGFloat, CGFloat) -> Void)? = nil
    @State private var accountHeights = RustPreviewAccountMeasurements()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(PreviewProvider.claude.menuBarWindowVisibilityKey, store: RustPreviewIdentity.appPreferences)
    private var showClaudeInWindow = true
    @AppStorage(PreviewProvider.codex.menuBarWindowVisibilityKey, store: RustPreviewIdentity.appPreferences)
    private var showCodexInWindow = true

    private var visibleProviders: [PreviewProvider] {
        PreviewProvider.visibleInMenuBarWindow(claude: showClaudeInWindow, codex: showCodexInWindow)
    }

    private var displayedProvider: PreviewProvider? {
        PreviewProvider.menuBarWindowSelection(model.selectedProvider, among: visibleProviders)
    }

    private func reconcileProviderSelection() {
        if let displayedProvider, displayedProvider != model.selectedProvider {
            model.selectedProvider = displayedProvider
        }
    }

    private static let accountListTop = "account-list-top"

    var body: some View {
        let viewportSnapshot = panelLayout.viewportHeight
        VStack(alignment: .leading, spacing: 12) {
            Text("Ai Session Tracker")
                .font(.system(size: 14, weight: .semibold))

            if visibleProviders.count > 1 {
                Picker("Provider", selection: $model.selectedProvider) {
                    ForEach(visibleProviders) { provider in
                        Text(provider.rawValue)
                            .tag(provider)
                            .accessibilityIdentifier("rust-preview-provider-tab-\(provider.rawValue.lowercased())")
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("rust-preview-provider-tabs")
            } else if let displayedProvider {
                Text(displayedProvider.rawValue)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            accountViewport

            footer
        }
        .trackerGlassContainer(spacing: 12)
        .padding(16)
        .frame(width: 360, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if onIdealHeight != nil {
                GeometryReader { geometry in
                    Color.clear.preference(key: RustPreviewPopoverHeightPreference.self,
                                           value: geometry.size.height.rounded(.up))
                }
            }
        }
        .onPreferenceChange(RustPreviewPopoverHeightPreference.self) { height in
            guard height.isFinite, height > 0 else { return }
            onIdealHeight?(height, viewportSnapshot)
        }
        .background {
            if !panelLayout.isNative {
                TrackerWindowGlassBackground(clearGlass: model.settingsFeature.prefersClearGlass).ignoresSafeArea()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rust-preview-account-dashboard")
        .onAppear { reconcileProviderSelection() }
        .onChange(of: visibleProviders) { _ in reconcileProviderSelection() }
    }

    /// Keep a single scroll view and a stable footer across both providers.
    /// The host gets one finite, animated ideal height instead of exchanging
    /// an intrinsic stack for a scroll view as the account count changes.
    private var accountViewport: some View {
        let initialHeight: CGFloat = selectedProfiles.isEmpty ? 38 : 104
        let fullHeight = accountHeights.full > 0 ? accountHeights.full : initialHeight
        let height = panelLayout.isNative ? panelLayout.viewportHeight : accountHeights.preferredViewport ?? initialHeight
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                selectedProviderContent
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(1)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: RustPreviewAccountHeightPreference.self,
                                value: .init(full: geometry.size.height.rounded(.up))
                            )
                        }
                    }
                    .id(Self.accountListTop)
            }
            .frame(height: height, alignment: .top)
            .scrollIndicators(.never)
            .scrollDisabled(fullHeight <= height)
            .clipped()
            .onChange(of: selectedAccountProvider) { _ in
                proxy.scrollTo(Self.accountListTop, anchor: .top)
            }
            .onPreferenceChange(RustPreviewAccountHeightPreference.self) { measurements in
                guard let preferred = measurements.preferredViewport, measurements != accountHeights else { return }
                if panelLayout.isNative {
                    accountHeights = measurements
                    panelLayout.requestViewport(preferred)
                } else if accountHeights.full == 0 || reduceMotion {
                    accountHeights = measurements
                } else {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        accountHeights = measurements
                    }
                }
            }
        }
    }

    private var selectedAccountProvider: MultiAccountProvider? {
        displayedProvider?.multiAccountProvider
    }

    private var selectedProfiles: [MultiAccountProfile] {
        guard let selectedAccountProvider else { return [] }
        return model.multiAccountStore.profiles(for: selectedAccountProvider)
    }

    @ViewBuilder
    private var selectedProviderContent: some View {
        if let selectedAccountProvider {
            RustPreviewProviderDashboardCard(
                provider: selectedAccountProvider,
                profiles: selectedProfiles,
                usage: model.profileUsage,
                settings: model.accountDisplaySettings,
                scheduler: model.pingScheduler,
                claudeHistory: model.claudeWeeklyHistory
            )
        } else {
            Text("No providers shown.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("rust-preview-no-visible-providers")
        }
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 8) {
            Button("Settings") { RustPreviewSettingsWindow.shared.show(model: model) }
                .trackerGhostButton()
                .accessibilityIdentifier("rust-preview-open-settings")
            if let status = model.usageRefreshStatus {
                Text(status.footerText)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("rust-preview-refresh-confirmation")
            }
            Spacer(minLength: 4)
            Button(model.isRefreshingUsage ? "Refreshing…" : "Refresh") {
                Task { await model.refreshProfileUsage() }
            }
            .disabled(model.isRefreshingUsage)
            .trackerGhostButton()
            .help("Refresh usage for signed-in accounts.")
            .accessibilityIdentifier("rust-preview-refresh")
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .trackerGhostButton()
                .accessibilityIdentifier("rust-preview-quit")
        }
    }
}

private enum RustPreviewPopoverHeightPreference: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct RustPreviewAccountMeasurements: Equatable {
    var full: CGFloat = 0
    var firstThree: CGFloat = 0

    var preferredViewport: CGFloat? {
        guard full.isFinite, full > 0, firstThree.isFinite else { return nil }
        // The scroll content adds one point of outer padding above and below.
        return firstThree > 0 ? min(full, (firstThree + 2).rounded(.up)) : full
    }
}

private enum RustPreviewAccountHeightPreference: PreferenceKey {
    static let defaultValue = RustPreviewAccountMeasurements()
    static func reduce(value: inout RustPreviewAccountMeasurements, nextValue: () -> RustPreviewAccountMeasurements) {
        let next = nextValue()
        value.full = max(value.full, next.full)
        value.firstThree = max(value.firstThree, next.firstThree)
    }
}

@MainActor
private struct RustPreviewProviderDashboardCard: View {
    let provider: MultiAccountProvider
    let profiles: [MultiAccountProfile]
    let usage: [String: [MultiAccountReading]]
    @ObservedObject var settings: RustPreviewAccountDisplaySettingsModel
    @ObservedObject var scheduler: RustPreviewPingScheduler
    @ObservedObject var claudeHistory: TrackerWeeklyHistoryStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if profiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(provider.displayName)
                        .font(.system(size: 13, weight: .semibold))
                    Text("Add an account in Settings.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityIdentifier("rust-preview-empty-provider-\(provider.rawValue)")
            } else {
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        ForEach(profiles.prefix(3)) { profile in row(profile) }
                    }
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: RustPreviewAccountHeightPreference.self,
                                                   value: .init(firstThree: geometry.size.height))
                        }
                    }
                    if profiles.count > 3 {
                        VStack(spacing: 8) {
                            ForEach(profiles.dropFirst(3)) { profile in row(profile) }
                        }
                    }
                }
            }

        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rust-preview-provider-card-\(provider.rawValue.lowercased())")
    }

    private func row(_ profile: MultiAccountProfile) -> some View {
        RustPreviewAccountDashboardRow(
            profile: profile,
            readings: usage[profile.id] ?? [],
            displaySettings: settings.displaySettings(for: profile),
            nextPossible: scheduler.nextPossibleSession(for: profile, readings: usage),
            nextScheduled: scheduler.nextScheduledSession(for: profile),
            claudeHistory: claudeHistory
        )
    }
}

@MainActor
private struct RustPreviewAccountDashboardRow: View {
    let profile: MultiAccountProfile
    let readings: [MultiAccountReading]
    let displaySettings: AccountDisplaySettings
    let nextPossible: Date?
    let nextScheduled: Date?

    @ObservedObject var claudeHistory: TrackerWeeklyHistoryStore
    @AppStorage(TrackerTerminalPreferences.claudeHistory, store: RustPreviewIdentity.appPreferences) private var recordWeekly = false
    @AppStorage("claudeShowWeeklyTrend", store: RustPreviewIdentity.appPreferences) private var showTrend = true

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.label)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(profile.label)
                    if let statusLabel {
                        Text(statusLabel)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if displaySettings.showNextSession { nextSessionBadge }
            }

            if displaySettings.showSession || displaySettings.showWeekly {
                HStack(alignment: .top, spacing: 12) {
                    if displaySettings.showSession { metricCell(title: "Session · 5h", window: .fiveHour) }
                    if displaySettings.showWeekly { metricCell(title: "Weekly", window: .weekly) }
                }
            }
            if recordWeekly, showTrend, displaySettings.showWeekly, let key = RustPreviewAppModel.claudeHistoryKey(profile) {
                TrackerWeeklyTrend(title: "Weekly trend",
                    points: claudeHistory.points(for: key, since: Date().addingTimeInterval(-7 * 86_400)), color: .orange)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .trackerGlassPanel(cornerRadius: 13)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rust-preview-dashboard-account-row-\(profile.id)")
    }

    private var statusLabel: String? {
        switch profile.authState {
        case .stub: "Not connected"
        case .signedOut: "Sign-in needed"
        case .signedIn: nil
        case .failed: "Sign-in failed"
        }
    }

    private func metricCell(title: String, window: MultiAccountWindow) -> some View {
        let reading = readings.first { $0.window == window }
        return VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                if let percent = reading?.usedPercent, percent.isFinite {
                    Text("\(Int(min(max(percent, 0), 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .accessibilityLabel("\(Int(min(max(percent, 0), 100).rounded()))% used")
                    usageBar(percent: percent)
                } else {
                    Text("—  Unavailable")
                        .font(.system(size: 10))
                        .accessibilityLabel("Usage unavailable")
                    usageBar(percent: nil)
                }
                if let timestamp = reading?.resetsAtUnix {
                    let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
                    let detail = date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                    Text("Resets \(detail)")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(date.formatted(date: .complete, time: .shortened))
                        .accessibilityLabel("\(window.displayName) resets \(detail)")
                } else {
                    Text("Reset unavailable")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .topLeading)
            .accessibilityIdentifier("rust-preview-metric-\(title.lowercased().replacingOccurrences(of: " ", with: "-") )")
    }

    private func usageBar(percent: Double?) -> some View {
        let fraction = CGFloat(min(max(percent ?? 0, 0), 100) / 100)
        let fill: Color = switch percent ?? 0 {
        case 100...: Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            // Deep Rose, matching the approved light/dark preview exactly.
            return dark
                ? NSColor(srgbRed: 212.0 / 255.0, green: 108.0 / 255.0, blue: 130.0 / 255.0, alpha: 1)
                : NSColor(srgbRed: 167.0 / 255.0, green: 70.0 / 255.0, blue: 87.0 / 255.0, alpha: 1)
        })
        case 50...: Color(red: 1.00, green: 0.82, blue: 0.36)
        default: Color(red: 0.29, green: 0.89, blue: 0.64)
        }
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.32))
                if fraction > 0 {
                    Capsule().fill(fill).frame(width: geometry.size.width * fraction)
                }
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }

    private var nextSessionBadge: some View {
        let scheduled = timingPair("Scheduled", value: relativeTiming(nextScheduled, missing: "Not scheduled"))
        let possible = timingPair("Possible", value: relativeTiming(nextPossible, missing: "Unavailable"))
        let timing: Text
        if displaySettings.showNextScheduled && displaySettings.showNextPossible {
            let separator = Text("  ·  ").foregroundColor(.secondary)
            timing = Text("\(scheduled)\(separator)\(possible)")
        } else {
            timing = displaySettings.showNextScheduled ? scheduled : possible
        }
        return timing
            .font(.system(size: 10))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .layoutPriority(1)
            .accessibilityIdentifier("rust-preview-next-session")
    }

    private func timingPair(_ label: String, value: Text) -> Text {
        let name = Text(label).fontWeight(.medium).foregroundColor(.secondary)
        let time = value.fontWeight(.semibold).monospacedDigit().foregroundColor(.primary)
        return Text("\(name) \(time)")
    }

    private func relativeTiming(_ date: Date?, missing: LocalizedStringKey) -> Text {
        guard let date else { return Text(missing) }
        return date <= Date() ? Text("Now") : Text(date, style: .relative)
    }
}
