import Foundation

enum RustPreviewMenuBarUsage {
    static let defaultWeeklyOverride = true

    static func weeklyOverride(_ key: String, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultWeeklyOverride
    }

    static let allAccounts = "all-signed-in-accounts"

    static func percent(
        profiles: [MultiAccountProfile], readings: [String: [MultiAccountReading]],
        selection: String, window: MultiAccountWindow, weeklyOverride: Bool, now: Date = Date()
    ) -> Int? {
        let signedIn = profiles.filter { $0.authState == .signedIn }
        guard !signedIn.isEmpty else { return nil }

        func used(_ id: String, _ window: MultiAccountWindow, allowLastReported: Bool = false) -> Double? {
            let matches = readings[id, default: []].filter { $0.accountId == id && $0.window == window }
            guard matches.count == 1, let reading = matches.first,
                  reading.freshness == .fresh, !reading.refreshFailed,
                  let percent = reading.usedPercent, percent.isFinite, (0...100).contains(percent),
                  allowLastReported || (reading.resetsAtUnix.map { Double($0) > now.timeIntervalSince1970 } ?? true)
            else { return nil }
            return percent
        }

        if weeklyOverride && signedIn.allSatisfy({ used($0.id, .weekly) == 100 }) { return 100 }

        if selection == allAccounts {
            // Match the last successful readings shown on the account cards.
            // A reset timestamp alone is not a new reading, so keep its last
            // reported percentage until the provider returns a replacement.
            let values = signedIn.compactMap { profile -> Double? in
                // Only a current, verified exhausted weekly quota overrides
                // the five-hour value for this account. Preserve the explicit
                // per-provider override preference and ordinary missing data.
                if weeklyOverride && window == .fiveHour && used(profile.id, .weekly) == 100 {
                    return 100
                }
                return used(profile.id, window, allowLastReported: true)
            }
            guard values.count == signedIn.count else { return nil }
            // The providers do not expose comparable quota sizes here.
            // Average the percentages rather than summing or implying capacity weighting.
            let average = values.reduce(0, +) / Double(values.count)
            return average == 100 ? 100 : min(99, Int(average.rounded()))
        }

        let selected = selection.isEmpty ? signedIn.first : signedIn.first { $0.id == selection }
        return selected.flatMap { used($0.id, window) }.map { Int($0.rounded()) }
    }
}
