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
    @AppStorage("menuCodexWindow", store: RustPreviewIdentity.appPreferences) private var codexWindow = "weekly"
    @AppStorage("menuClaudeProfile", store: RustPreviewIdentity.appPreferences) private var claudeProfile = ""
    @AppStorage("menuCodexProfile", store: RustPreviewIdentity.appPreferences) private var codexProfile = ""

    var body: some View {
        let claude = percent(for: .claude, selectedID: claudeProfile, source: claudeWindow)
        let codex = percent(for: .codex, selectedID: codexProfile, source: codexWindow)
        Image(nsImage: Self.indicator(icon: showIcon || (!showClaude && !showCodex), claude: claude, codex: codex,
                                      showClaude: showClaude, showCodex: showCodex))
            .accessibilityLabel(([ "Session Tracker" ] + (showClaude ? ["Claude \(Self.label(claude))"] : [])
                                 + (showCodex ? ["Codex \(Self.label(codex))"] : [])).joined(separator: ", "))
    }

    private func percent(for provider: MultiAccountProvider, selectedID: String, source: String) -> Int? {
        let signedIn = model.multiAccountStore.profiles(for: provider).filter { $0.authState == .signedIn }
        let selected = selectedID.isEmpty ? (signedIn.count == 1 ? signedIn.first : nil)
                                         : signedIn.first { $0.id == selectedID }
        guard let selected else { return nil }
        let window: MultiAccountWindow = source == "weekly" ? .weekly : .fiveHour
        return model.profileUsage[selected.id]?.first { $0.window == window }?.usedPercent.map { Int($0.rounded()) }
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
