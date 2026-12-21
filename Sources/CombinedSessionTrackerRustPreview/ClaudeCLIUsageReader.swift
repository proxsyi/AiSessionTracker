import Foundation
import GPTTrackerFeature

/// Reads each Claude account from its own official CLI configuration directory.
/// The reader never starts login and never copies or parses credential files.
struct ClaudeCLIUsageReader {
    typealias Runner = (String, [String], Data?, [String: String]) async throws -> [String: Any]
    typealias ProfileConfigDirectory = (MultiAccountProfile) -> String?

    let helperPath: String
    let parserPath: String
    let claudeExecutable: String
    private let helperArgumentsPrefix: [String]
    private let profileConfigDirectory: ProfileConfigDirectory
    private let temporaryDirectory: String?
    private let runner: Runner

    init(
        helperPath: String,
        parserPath: String,
        claudeExecutable: String,
        helperArgumentsPrefix: [String] = [],
        profileConfigDirectory: @escaping ProfileConfigDirectory = ClaudeCLIProfileStore.defaultDirectory(for:),
        temporaryDirectory: String? = nil,
        runner: @escaping Runner = ClaudeCLIUsageReader.runLocalJSON
    ) {
        self.helperPath = helperPath
        self.parserPath = parserPath
        self.claudeExecutable = claudeExecutable
        self.helperArgumentsPrefix = helperArgumentsPrefix
        self.profileConfigDirectory = profileConfigDirectory
        self.temporaryDirectory = temporaryDirectory
        self.runner = runner
    }

    func readings(for profiles: [MultiAccountProfile], now: Date = Date()) async throws -> [MultiAccountReading] {
        var result: [MultiAccountReading] = []
        for profile in profiles where profile.provider == .claude && profile.authState == .signedIn {
            guard let providerAccountId = profile.providerAccountId, !providerAccountId.isEmpty else {
                result.append(contentsOf: failedReadings(for: profile))
                continue
            }
            guard let configDirectory = profileConfigDirectory(profile) else {
                result.append(contentsOf: failedReadings(for: profile))
                continue
            }
            let snapshot: Snapshot
            do {
                snapshot = try await readSnapshot(configDirectory: configDirectory)
            } catch {
                result.append(contentsOf: failedReadings(for: profile))
                continue
            }
            guard snapshot.accountScope == providerAccountId || "claude:\(snapshot.accountScope)" == providerAccountId else {
                result.append(contentsOf: failedReadings(for: profile))
                continue
            }
            result.append(contentsOf: makeReadings(snapshot.usage, accountID: profile.id, now: now))
        }
        return result
    }

    /// Read an explicitly selected profile from its isolated official CLI
    /// directory. The CLI's authenticated identity, not the local draft's
    /// auth-state flag, is authoritative for attribution.
    func read(profile: MultiAccountProfile, now: Date = Date()) async throws -> [MultiAccountReading] {
        guard profile.provider == .claude else {
            throw ClaudeCLIUsageReaderError.unavailable
        }
        guard let providerAccountId = profile.providerAccountId, !providerAccountId.isEmpty else {
            throw ClaudeCLIUsageReaderError.identityUnverified
        }
        guard let configDirectory = profileConfigDirectory(profile) else {
            throw ClaudeCLIUsageReaderError.unavailable
        }
        let snapshot = try await readSnapshot(configDirectory: configDirectory)
        guard snapshot.accountScope == providerAccountId || "claude:\(snapshot.accountScope)" == providerAccountId else {
            throw ClaudeCLIUsageReaderError.profileMismatch
        }
        return makeReadings(snapshot.usage, accountID: profile.id, now: now)
    }

    /// Read the user's currently selected/default CLI profile. This is useful
    /// for one-account status checks; multi-account reads use `readings(for:)`.
    func read(now: Date = Date()) async throws -> [MultiAccountReading] {
        let snapshot = try await readSnapshot(configDirectory: nil)
        return makeReadings(
            snapshot.usage,
            accountID: "claude:\(snapshot.accountScope)",
            now: now
        )
    }

    private func readSnapshot(configDirectory: String?) async throws -> Snapshot {
        var environment: [String: String] = [:]
        if let configDirectory {
            environment["CLAUDE_CONFIG_DIR"] = configDirectory
        }
        if let temporaryDirectory { environment["TMPDIR"] = temporaryDirectory }
        let usageIdentity: [String: Any]
        do {
            usageIdentity = try await runner(
                helperPath,
                helperArgumentsPrefix + ["usage-identity", claudeExecutable],
                nil,
                environment
            )
        } catch {
            throw ClaudeCLIUsageReaderError.unavailable
        }
        if usageIdentity["error"] as? String == "subscription_sign_in_required" {
            throw ClaudeCLIUsageReaderError.notAuthenticated
        }
        guard (usageIdentity["schema"] as? NSNumber)?.intValue == 1,
              let accountScope = usageIdentity["accountScope"] as? String,
              Self.isUUID(accountScope),
              let windows = usageIdentity["windows"] as? [String],
              (1...2).contains(windows.count) else {
            throw ClaudeCLIUsageReaderError.invalidOutput
        }

        let input: Data
        do {
            input = try JSONSerialization.data(withJSONObject: usageIdentity)
        } catch {
            throw ClaudeCLIUsageReaderError.invalidOutput
        }
        let parserEnvironment = temporaryDirectory.map { ["TMPDIR": $0] } ?? [:]
        let parsed: [String: Any]
        do {
            parsed = try await runner(parserPath, ["--usage-identity"], input, parserEnvironment)
        } catch {
            throw ClaudeCLIUsageReaderError.invalidOutput
        }
        guard parsed["account_scope"] as? String == accountScope,
              let usage = parsed["usage"] as? [String: Any] else {
            throw ClaudeCLIUsageReaderError.invalidOutput
        }
        return Snapshot(accountScope: accountScope, usage: usage)
    }

    private func failedReadings(for profile: MultiAccountProfile) -> [MultiAccountReading] {
        [
            (MultiAccountWindow.fiveHour, "claude:five_hour:v1"),
            (MultiAccountWindow.weekly, "claude:weekly:v1"),
        ].map { window, scope in
            MultiAccountReading(
                accountId: profile.id,
                window: window,
                scope: scope,
                usedPercent: nil,
                totalCapacity: nil,
                resetsAtUnix: nil,
                freshness: .unknown,
                refreshFailed: true
            )
        }
    }

    private func makeReadings(
        _ usage: [String: Any],
        accountID: String,
        now: Date
    ) -> [MultiAccountReading] {
        [
            ("session", MultiAccountWindow.fiveHour, "claude:five_hour:v1"),
            ("weekly", MultiAccountWindow.weekly, "claude:weekly:v1")
        ].compactMap { key, window, scope in
            guard let entry = usage[key] as? [String: Any],
                  let number = entry["used_percent"] as? NSNumber,
                  number.doubleValue.isFinite,
                  (0...100).contains(number.doubleValue) else {
                return nil
            }
            return MultiAccountReading(
                accountId: accountID,
                window: window,
                scope: scope,
                usedPercent: number.doubleValue,
                totalCapacity: nil,
                resetsAtUnix: (entry["reset_label"] as? String).flatMap {
                    Self.resetDate($0, after: now).map { Int64($0.timeIntervalSince1970) }
                },
                freshness: .fresh,
                refreshFailed: false
            )
        }
    }

    private static func runLocalJSON(
        _ executable: String,
        _ arguments: [String],
        _ input: Data?,
        _ environment: [String: String]
    ) async throws -> [String: Any] {
        try await CodexRustBridge.readLocalJSON(
            executable: executable,
            arguments: arguments,
            stdin: input,
            temporaryDirectory: environment["TMPDIR"],
            claudeConfigDirectory: environment["CLAUDE_CONFIG_DIR"]
        )
    }

    private static func isUUID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }

    /// CLI reset labels omit the year. Resolve only an unambiguously upcoming
    /// date in the label's timezone; never manufacture a reset deadline from
    /// a label that appears to have already passed.
    private static func resetDate(_ label: String, after now: Date) -> Date? {
        guard label.hasSuffix(")"),
              let open = label.range(of: " (", options: .backwards) else { return nil }
        let dateText = String(label[..<open.lowerBound])
        let zoneText = String(label[open.upperBound..<label.index(before: label.endIndex)])
        guard let timeZone = TimeZone(identifier: zoneText) else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.isLenient = false
        let normalized = dateText
            .replacingOccurrences(
                of: "(\\d)(am|pm)$",
                with: "$1 $2",
                options: [.regularExpression, .caseInsensitive]
            )
            .replacingOccurrences(of: "am", with: "AM", options: .caseInsensitive)
            .replacingOccurrences(of: "pm", with: "PM", options: .caseInsensitive)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let year = calendar.component(.year, from: now)
        // Claude reports minute-precision resets as well as whole hours.
        let formats = ["yyyy MMM d 'at' h:mm a", "yyyy MMM d 'at' h a"]
        guard let base = formats.lazy.compactMap({ format -> Date? in
            formatter.dateFormat = format
            return formatter.date(from: "\(year) \(normalized)")
        }).first else { return nil }
        if base > now { return base }

        let nowMonth = calendar.component(.month, from: now)
        let labelMonthFormatter = DateFormatter()
        labelMonthFormatter.locale = Locale(identifier: "en_US_POSIX")
        labelMonthFormatter.timeZone = timeZone
        labelMonthFormatter.dateFormat = "MMM"
        guard let labelMonthText = dateText.split(separator: " ").first,
              let labelMonthDate = labelMonthFormatter.date(from: String(labelMonthText)) else { return nil }
        let labelMonth = calendar.component(.month, from: labelMonthDate)
        guard labelMonth < nowMonth,
              let nextYear = calendar.date(byAdding: .year, value: 1, to: base),
              nextYear > now else { return nil }
        return nextYear
    }

    private struct Snapshot {
        let accountScope: String
        let usage: [String: Any]
    }
}

enum ClaudeCLIUsageReaderError: Error, Equatable {
    case notAuthenticated
    case unavailable
    case invalidOutput
    case identityUnverified
    case profileMismatch
}
