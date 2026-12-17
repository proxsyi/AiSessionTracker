import CodexParityHarness
import Foundation

enum PreviewProvider: String, CaseIterable, Identifiable {
    case claude = "Claude"
    case codex = "Codex"
    case chatGPT = "ChatGPT"

    var id: String { rawValue }

    /// Claude and Codex have real multi-account identity/combine
    /// support (`MultiAccountProvider`); ChatGPT does not — it is
    /// manual-ping-only with no five-hour window, out of scope for the
    /// multi-account work. `nil` here is what keeps ChatGPT's display
    /// on the single-provider fixture path unconditionally.
    var multiAccountProvider: MultiAccountProvider? {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .chatGPT: return nil
        }
    }
}

struct PreviewMeter: Equatable, Identifiable {
    var id: String
    var title: String
    var percent: Int?
    var detail: String?
    var source: String
}

struct PreviewProviderUsage: Equatable {
    var provider: PreviewProvider
    var plan: String?
    var meters: [PreviewMeter]
    var notes: [String]
}

/// The only data source the preview has. Production code reaches a live
/// endpoint through `UsageChecker`; the preview reads values computed from
/// compiled-in fixtures, so no conforming type here opens a connection.
/// `FixtureUsageSource` is the sole conformer.
protocol PreviewUsageSource {
    func usage(for provider: PreviewProvider, scenario: PreviewScenario) throws -> PreviewProviderUsage
}

struct FixtureUsageSource: PreviewUsageSource {
    func usage(for provider: PreviewProvider, scenario: PreviewScenario) throws -> PreviewProviderUsage {
        switch provider {
        case .claude: return claude(scenario)
        case .codex: return try codex(scenario)
        case .chatGPT: return chatGPT(scenario)
        }
    }

    private func claude(_ scenario: PreviewScenario) -> PreviewProviderUsage {
        let fixture = scenario.claude
        let now = scenario.nowUnix
        return PreviewProviderUsage(
            provider: .claude, plan: "\(fixture.plan) account",
            meters: [
                PreviewMeter(id: "claude-session", title: "Session (5h)", percent: fixture.sessionPercent,
                             detail: Self.resetText(fixture.sessionResetsAtUnix, now: now), source: "fixture"),
                PreviewMeter(id: "claude-weekly", title: "Weekly", percent: fixture.weeklyPercent,
                             detail: Self.resetText(fixture.weeklyResetsAtUnix, now: now), source: "fixture")
            ],
            notes: ["Claude has no Rust path yet; this stands in for the shipped web reading."]
        )
    }

    private func chatGPT(_ scenario: PreviewScenario) -> PreviewProviderUsage {
        let fixture = scenario.chatGPT
        return PreviewProviderUsage(
            provider: .chatGPT, plan: "\(fixture.plan) account",
            meters: [PreviewMeter(id: "chatgpt-messages", title: "Messages", percent: fixture.messagePercent,
                                  detail: nil, source: "fixture")],
            notes: ["ChatGPT supports manual pings only and has no five-hour window."]
        )
    }

    /// Codex runs the harness's own per-field merge, so every number shown
    /// here carries the source that supplied it (`rust` or `web`).
    private func codex(_ scenario: PreviewScenario) throws -> PreviewProviderUsage {
        let fixture = try scenario.codexFixture()
        let now = Date(timeIntervalSince1970: TimeInterval(fixture.nowUnix))

        let readings = fixture.rust.readings.compactMap { reading -> CodexRustReading? in
            guard let window = CodexAllowanceWindow(rawValue: reading.window) else { return nil }
            return CodexRustReading(window: window, remainingPercent: reading.remainingPercent,
                                    resetsAtUnix: reading.resetsAtUnix, observedAtUnix: reading.observedAtUnix)
        }
        var web: [CodexAllowanceWindow: CodexWebWindow] = [:]
        for (window, value) in [(CodexAllowanceWindow.session, fixture.web.session),
                                (CodexAllowanceWindow.weekly, fixture.web.weekly)] {
            guard let value else { continue }
            web[window] = CodexWebWindow(
                usedPercent: value.usedPercent,
                resetsAt: value.resetsAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                isBlocked: value.isBlocked)
        }
        let windows = CodexAllowanceFallback.merge(rust: readings, web: web, now: now)

        let rustSnapshot = fixture.rust.snapshot.map {
            CodexRustSnapshot(limitReached: $0.limitReached, planType: $0.planType,
                              credits: $0.credits.map(Self.credits), observedAtUnix: $0.observedAtUnix)
        }
        let webSnapshot = fixture.web.snapshot.map {
            CodexWebSnapshot(limitReached: $0.limitReached, planType: $0.planType,
                             credits: $0.credits.map(Self.credits))
        }
        let snapshot = CodexAllowanceFallback.mergeSnapshot(rust: rustSnapshot, web: webSnapshot, now: now)

        var meters: [PreviewMeter] = []
        for merged in windows {
            let title = merged.window == .session ? "Session (5h)" : "Weekly"
            var detail = merged.resetsAt.map { Self.resetText(Int64($0.timeIntervalSince1970), now: fixture.nowUnix) }
                ?? "Reset unknown"
            if merged.isBlocked { detail += " · limit reached" }
            let sources = [merged.usedPercentSource, merged.resetsAtSource, merged.isBlockedSource]
                .compactMap { $0?.rawValue }
            meters.append(PreviewMeter(
                id: "codex-\(merged.window.rawValue)", title: title, percent: merged.usedPercent, detail: detail,
                source: Set(sources).sorted().joined(separator: "+")))
        }

        var notes: [String] = []
        if let reached = snapshot.limitReached, let source = snapshot.limitReachedSource {
            notes.append("Limit reached: \(reached ? "yes" : "no") (\(source.rawValue))")
        }
        if let credits = snapshot.credits, let source = snapshot.creditsSource {
            let text = credits.unlimited ? "unlimited" : (credits.balance ?? (credits.hasCredits ? "available" : "none"))
            notes.append("Credits: \(text) (\(source.rawValue))")
        }
        let plan = snapshot.planType.map { "\($0.capitalized) account" }
        return PreviewProviderUsage(provider: .codex, plan: plan, meters: meters, notes: notes)
    }

    private static func credits(_ value: CodexParityFixture.Credits) -> CodexCredits {
        CodexCredits(hasCredits: value.hasCredits, unlimited: value.unlimited, balance: value.balance)
    }

    /// Relative to the fixture's own clock so the screen never changes with
    /// the real time.
    static func resetText(_ resetUnix: Int64, now: Int64) -> String {
        let seconds = resetUnix - now
        guard seconds > 0 else { return "Resets now" }
        let hours = seconds / 3600, minutes = (seconds % 3600) / 60
        return hours >= 24 ? "Resets in \(hours / 24)d \(hours % 24)h" : "Resets in \(hours)h \(minutes)m"
    }
}
