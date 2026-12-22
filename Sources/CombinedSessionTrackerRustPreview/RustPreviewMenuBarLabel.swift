import AppKit
import SwiftUI

/// Reads only the selected, verified account’s latest CLI results.
@MainActor
struct RustPreviewMenuBarLabel: View {
    @ObservedObject var model: RustPreviewAppModel
    @AppStorage("menuIcon", store: RustPreviewIdentity.appPreferences) private var showIcon = true
    @AppStorage("menuClaude", store: RustPreviewIdentity.appPreferences) private var showClaude = true
    @AppStorage("menuCodex", store: RustPreviewIdentity.appPreferences) private var showCodex = true
    @AppStorage("menuClaudeWindow", store: RustPreviewIdentity.appPreferences) private var claudeWindow = "session"
    @AppStorage("menuCodexWindow", store: RustPreviewIdentity.appPreferences) private var codexWindow = "session"
    @AppStorage("menuClaudeProfile", store: RustPreviewIdentity.appPreferences) private var claudeProfile = ""
    @AppStorage("menuCodexProfile", store: RustPreviewIdentity.appPreferences) private var codexProfile = ""

    @AppStorage("menuClaudeWeeklyOverride", store: RustPreviewIdentity.appPreferences) private var claudeWeeklyOverride = RustPreviewMenuBarUsage.defaultWeeklyOverride
    @AppStorage("menuCodexWeeklyOverride", store: RustPreviewIdentity.appPreferences) private var codexWeeklyOverride = RustPreviewMenuBarUsage.defaultWeeklyOverride

    var body: some View {
        let presentation = Self.presentation(
            model: model, showIcon: showIcon, showClaude: showClaude, showCodex: showCodex,
            claude: (claudeProfile, claudeWindow, claudeWeeklyOverride),
            codex: (codexProfile, codexWindow, codexWeeklyOverride)
        )
        Image(nsImage: presentation.image).accessibilityLabel(presentation.accessibilityLabel)
    }

    static func presentation(model: RustPreviewAppModel, preferences: UserDefaults) -> (image: NSImage, accessibilityLabel: String) {
        presentation(
            model: model,
            showIcon: preferences.object(forKey: "menuIcon") as? Bool ?? true,
            showClaude: preferences.object(forKey: "menuClaude") as? Bool ?? true,
            showCodex: preferences.object(forKey: "menuCodex") as? Bool ?? true,
            claude: (preferences.string(forKey: "menuClaudeProfile") ?? "",
                     preferences.string(forKey: "menuClaudeWindow") ?? "session",
                     RustPreviewMenuBarUsage.weeklyOverride("menuClaudeWeeklyOverride", in: preferences)),
            codex: (preferences.string(forKey: "menuCodexProfile") ?? "",
                    preferences.string(forKey: "menuCodexWindow") ?? "session",
                    RustPreviewMenuBarUsage.weeklyOverride("menuCodexWeeklyOverride", in: preferences))
        )
    }

    private static func presentation(
        model: RustPreviewAppModel, showIcon: Bool, showClaude: Bool, showCodex: Bool,
        claude: (profile: String, source: String, weeklyOverride: Bool),
        codex: (profile: String, source: String, weeklyOverride: Bool)
    ) -> (image: NSImage, accessibilityLabel: String) {
        func value(_ provider: MultiAccountProvider, _ choice: (profile: String, source: String, weeklyOverride: Bool)) -> Int? {
            RustPreviewMenuBarUsage.percent(
                profiles: model.multiAccountStore.profiles(for: provider),
                readings: model.profileUsage, selection: choice.profile,
                window: choice.source == "weekly" ? .weekly : .fiveHour,
                weeklyOverride: choice.weeklyOverride
            )
        }
        let claudePercent = value(.claude, claude)
        let codexPercent = value(.codex, codex)
        func accessibilityUsage(_ provider: String, _ percent: Int?, _ profile: String) -> String {
            let value = "\(provider) \(label(percent))"
            return percent != nil && profile == RustPreviewMenuBarUsage.allAccounts
                ? value + " combined, based on last reported usage" : value
        }
        return (indicator(icon: showIcon || (!showClaude && !showCodex), claude: claudePercent, codex: codexPercent,
                          showClaude: showClaude, showCodex: showCodex),
                (["Session Tracker"] + (showClaude ? [accessibilityUsage("Claude", claudePercent, claude.profile)] : [])
                    + (showCodex ? [accessibilityUsage("Codex", codexPercent, codex.profile)] : [])).joined(separator: ", "))
    }

    private static func label(_ percent: Int?) -> String { percent.map { "\($0)%" } ?? "—" }

    private static func indicator(icon: Bool, claude: Int?, codex: Int?, showClaude: Bool, showCodex: Bool) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let title = NSMutableAttributedString(string: "")
        if showClaude {
            title.append(NSAttributedString(string: label(claude),
                attributes: [.font: font, .foregroundColor: NSColor(calibratedRed: 0.80, green: 0.40, blue: 0.27, alpha: 1)]))
        }
        if showClaude && showCodex {
            title.append(NSAttributedString(string: " / ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        if showCodex {
            title.append(NSAttributedString(string: label(codex),
                attributes: [.font: font, .foregroundColor: NSColor(calibratedRed: 0.06, green: 0.58, blue: 0.40, alpha: 1)]))
        }
        let offset: CGFloat = icon ? 20 : 0
        let size = NSSize(width: max(1, offset + ceil(title.size().width)), height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            if icon {
            Self.indicatorColor(codex, warning: 50).setStroke()
            let orbit = NSBezierPath()
            orbit.appendArc(withCenter: NSPoint(x: 9, y: 9), radius: 6.4, startAngle: 38, endAngle: 326, clockwise: false)
            orbit.lineWidth = 1.8
            orbit.lineCapStyle = .round
            orbit.stroke()
            Self.indicatorColor(claude, warning: 70).setFill()
            let star = NSBezierPath()
            star.move(to: NSPoint(x: 9, y: 4.9))
            for (x, y) in [(10.1, 7.9), (13.1, 9.0), (10.1, 10.1), (9.0, 13.1),
                           (7.9, 10.1), (4.9, 9.0), (7.9, 7.9)] {
                star.line(to: NSPoint(x: x, y: y))
            }
            star.close()
            star.fill()
            }
            title.draw(at: NSPoint(x: offset, y: (18 - title.size().height) / 2))
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func indicatorColor(_ value: Int?, warning: Int) -> NSColor {
        guard let value else { return .systemGray }
        if value >= 90 { return .systemRed }
        return value >= warning ? .systemYellow : .systemGreen
    }
}
