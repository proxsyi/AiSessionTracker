import Foundation

final class StatsStore: ObservableObject {
    @Published private(set) var records: [PingRecord] = []

    private let maxRecords = 50
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
            load()
            return
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let folder = appSupport?.appendingPathComponent("ClaudeSessionPinger", isDirectory: true)
        if let folder = folder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        self.fileURL = folder?.appendingPathComponent("history.json") ?? URL(fileURLWithPath: "/tmp/claude-session-pinger-history.json")
        load()
    }

    var successCount: Int { records.filter { $0.success }.count }
    /// Ping attempts only: neutral skipped records never enter the
    /// counters, so an exhausted slot leaves them unchanged.
    var totalCount: Int { records.filter { !$0.isSkipped }.count }
    var successRate: Double {
        guard totalCount > 0 else { return 0 }
        return Double(successCount) / Double(totalCount)
    }
    var lastRecord: PingRecord? { records.last }

    func addRecord(success: Bool, summary: String, skipped: Bool = false) {
        let record = PingRecord(id: UUID(), date: Date(), success: success, summary: summary, skipped: skipped ? true : nil)
        records.append(record)
        trimRecords()
        save()
    }

    /// Bounded history: at most `maxRecords` genuine ping attempts
    /// plus the single newest neutral skip. A skip therefore stays
    /// visible as the last result even when genuine history is
    /// full, and skips never evict or displace attempts; counters
    /// exclude skips entirely.
    private func trimRecords() {
        while records.filter({ !$0.isSkipped }).count > maxRecords {
            if let oldest = records.firstIndex(where: { !$0.isSkipped }) {
                records.remove(at: oldest)
            }
        }
        while records.filter({ $0.isSkipped }).count > 1 {
            if let oldestSkip = records.firstIndex(where: { $0.isSkipped }) {
                records.remove(at: oldestSkip)
            }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        if let decoded = try? JSONDecoder().decode([PingRecord].self, from: data) {
            records = decoded
            // Same bound on reload: genuine attempts preserved,
            // only the newest neutral skip retained.
            trimRecords()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
