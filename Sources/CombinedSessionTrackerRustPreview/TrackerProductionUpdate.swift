import AppKit
import Foundation
import TrackerDesignSystem

struct TrackerProductionRelease: Equatable {
    static let apiURL = URL(string: "https://api.github.com/repos/proxsyi/AiSessionTracker/releases?per_page=50")!
    static let assetName = "SessionTracker.app.zip"

    let version: String
    let download: URL

    private struct Release: Decodable {
        struct Asset: Decodable { let name: String; let url: URL }
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    static func latest(in data: Data, over current: String) throws -> Self? {
        guard let baseline = components(current) else { return nil }
        return try JSONDecoder().decode([Release].self, from: data).compactMap { row -> Self? in
            let prefix = "tracker-v"
            guard !row.draft, !row.prerelease, row.tag_name.hasPrefix(prefix) else { return nil }
            let version = String(row.tag_name.dropFirst(prefix.count))
            guard let numbers = components(version), baseline.lexicographicallyPrecedes(numbers),
                  let asset = row.assets.first(where: { $0.name == assetName }),
                  (try? TrackerSecureUpdate.validateAssetURL(asset.url)) != nil,
                  !asset.url.lastPathComponent.isEmpty, asset.url.lastPathComponent.allSatisfy(\.isASCII),
                  asset.url.lastPathComponent.allSatisfy(\.isNumber),
                  asset.url.path == TrackerSecureUpdate.expectedGitHubRepositoryPath + asset.url.lastPathComponent
            else { return nil }
            return Self(version: version, download: asset.url)
        }.max {
            (components($0.version) ?? []).lexicographicallyPrecedes(components($1.version) ?? [])
        }
    }

    private static func components(_ value: String) -> [Int]? {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = segments.compactMap { part in part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) ? Int(part) : nil }
        return segments.count == 3 && numbers.count == 3 ? numbers : nil
    }
}

@MainActor
final class TrackerProductionUpdater: ObservableObject {
    static let shared = TrackerProductionUpdater()
    @Published private(set) var available: TrackerProductionRelease?
    @Published private(set) var busy = false
    @Published private(set) var status: String?
    private let checkedKey = "production-last-update-check"
    private enum Failure: LocalizedError {
        case response, archive, version
        var errorDescription: String? {
            switch self {
            case .response: "GitHub didn’t return a release download."
            case .archive: "The release download couldn’t be unpacked."
            case .version: "The downloaded app version didn’t match the release."
            }
        }
    }

    func checkIfDue() async {
        let preferences = RustPreviewIdentity.appPreferences
        if let previous = preferences.object(forKey: checkedKey) as? Date,
           Date().timeIntervalSince(previous) < 86_400 { return }
        await check()
    }

    func check() async {
        guard RustPreviewIdentity.isProduction, !busy,
              let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        busy = true
        defer { busy = false }
        do {
            var request = URLRequest(url: TrackerProductionRelease.apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.response }
            available = try TrackerProductionRelease.latest(in: data, over: current)
            status = available.map { "Version \($0.version) is available." } ?? "Ai Session Tracker is up to date."
            RustPreviewIdentity.appPreferences.set(Date(), forKey: checkedKey)
        } catch { status = error.localizedDescription }
    }

    func install() async {
        guard RustPreviewIdentity.isProduction, !busy, let release = available else { return }
        busy = true
        defer { busy = false }
        do {
            var request = URLRequest(url: release.download, timeoutInterval: 180)
            try TrackerSecureUpdate.validateAssetURL(release.download)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            let (downloaded, response) = try await URLSession.shared.download(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.response }
            let fileManager = FileManager.default
            let work = fileManager.temporaryDirectory.appendingPathComponent("SessionTrackerUpdate-\(UUID())", isDirectory: true)
            try fileManager.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var handedOff = false
            defer { if !handedOff { try? fileManager.removeItem(at: work) } }
            let zip = work.appendingPathComponent(TrackerProductionRelease.assetName)
            try fileManager.moveItem(at: downloaded, to: zip)
            let current = Bundle.main.bundleURL
            try await Task.detached(priority: .utility) {
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zip.path, work.path]
                unzip.standardOutput = FileHandle.nullDevice
                unzip.standardError = FileHandle.nullDevice
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else { throw Failure.archive }
                let app = try TrackerSecureUpdate.locateTopLevelApp(in: work)
                try TrackerSecureUpdate.verifyApp(at: app, expectedBundleIdentifier: RustPreviewIdentity.productionBundleIdentifier)
                guard Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String == release.version
                else { throw Failure.version }
                try TrackerSecureUpdate.launchInstaller(currentApp: current, newApp: app,
                    workDirectory: work, processIdentifier: ProcessInfo.processInfo.processIdentifier)
            }.value
            handedOff = true
            NSApp.terminate(nil)
        } catch { status = error.localizedDescription }
    }
}
