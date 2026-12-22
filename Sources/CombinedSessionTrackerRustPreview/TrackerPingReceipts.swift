import Foundation
import GPTTrackerFeature
import TrackerDesignSystem

enum TrackerPingReceipts {
    struct Entry: Codable, Equatable {
        let provider: String
        let profile: String
        let scheduledAt: Int64
        let recordedAt: Int64
        let outcome: String
        let automatic: Bool
    }

    static let fileName = "ping-result-receipts.v1.json"
    private static let limit = 64

    static func append(profile: MultiAccountProfile, due: Date, result: TrackerTerminalPingSchedule.Result,
                       automatic: Bool, in directory: URL, now: Date = Date()) {
        let outcome: String
        switch result {
        case .sent: outcome = "delivered"
        case .quietSkip: outcome = "skipped"
        case .blocked: outcome = "blocked"
        case .deliveryUnknown: outcome = "unconfirmed"
        }
        let id = profile.id.split(separator: ":", maxSplits: 1).last.flatMap { UUID(uuidString: String($0)) }
        guard let id else { return }
        let path = directory.appendingPathComponent(fileName)
        let fm = FileManager.default
        do {
            try MultiAccountStorageLayout.preparePrivateDirectory(at: directory)
            var existing: [Entry] = []
            if let attrs = try? fm.attributesOfItem(atPath: path.path) {
                guard attrs[.type] as? FileAttributeType == .typeRegular,
                      (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                      path.resolvingSymlinksInPath().path == path.standardizedFileURL.path,
                      (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= 65_536 else { return }
                existing = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: path))
            }
            existing.append(Entry(provider: profile.provider.rawValue, profile: id.uuidString.lowercased(),
                scheduledAt: Int64(due.timeIntervalSince1970), recordedAt: Int64(now.timeIntervalSince1970),
                outcome: outcome, automatic: automatic))
            try JSONEncoder().encode(Array(existing.suffix(limit))).write(to: path, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        } catch {
            // Failure to record a diagnostic must never send or retry a ping.
        }
    }
}
