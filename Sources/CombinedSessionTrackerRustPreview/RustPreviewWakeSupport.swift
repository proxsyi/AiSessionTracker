import AppKit
import Combine
import CryptoKit
import Foundation

enum RustPreviewWakeAlarm {
#if TRACKER_PRODUCTION
    static let binary = "/Library/PrivilegedHelperTools/com.proxsyi.sessiontracker.production-wake"
    static let support = "/Library/Application Support/SessionTrackerProductionWake"
    static let version = "tracker-cli-wake-1"
#else
    static let binary = "/Library/PrivilegedHelperTools/com.proxsyi.sessiontracker.rustpreview-wake"
    static let support = "/Library/Application Support/SessionTrackerRustPreviewWake"
    static let version = "preview-wake-1"
#endif
    static let channel = "shared"

    static func commands(nextPing: Date?, now: Date) -> [[String]] {
        var actions = [["purge", channel]]
        if let nextPing {
            let alarm = nextPing.addingTimeInterval(-20)
            if alarm.timeIntervalSince(now) > 5 {
                actions.append(["schedule", channel, String(Int64(alarm.timeIntervalSince1970.rounded()))])
            }
        }
        return actions
    }
}

private actor RustPreviewWakeDriver {
    private enum Failure: Error { case unavailable, commandFailed }

    func installed() -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: RustPreviewWakeAlarm.binary),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0,
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o4755 else { return false }
        return (try? run(RustPreviewWakeAlarm.binary, ["version"])) == RustPreviewWakeAlarm.version &&
            (try? run(RustPreviewWakeAlarm.binary, ["status"])) == "ready"
    }

    func replace(nextPing: Date?) throws -> Bool {
        guard installed() else { throw Failure.unavailable }
        let actions = RustPreviewWakeAlarm.commands(nextPing: nextPing, now: Date())
        for command in actions { _ = try run(RustPreviewWakeAlarm.binary, command) }
        return actions.count > 1
    }

    func install(bundled source: URL) throws {
        if installed() { return }
        let digest = SHA256.hash(data: try Data(contentsOf: source)).map { String(format: "%02x", $0) }.joined()
        let script = #"""
        on run argv
            set sourcePath to item 1 of argv
            set targetPath to item 2 of argv
            set supportPath to item 3 of argv
            set uid to item 4 of argv
            set digest to item 5 of argv
            set commandText to "set -eu; d=" & quoted form of supportPath & "; target=" & quoted form of targetPath & "; source=" & quoted form of sourcePath & "; /bin/mkdir -p /Library/PrivilegedHelperTools; test ! -L /Library/PrivilegedHelperTools; test ! -L \"$target\"; test ! -L \"$d\"; /usr/bin/install -d -o root -g wheel -m 755 \"$d\"; test ! -L \"$d/allowed_uid\"; tmp=$(/usr/bin/mktemp -d \"$d/.install.XXXXXX\"); trap '/bin/rm -rf -- \"$tmp\"' EXIT; /bin/cp \"$source\" \"$tmp/helper\"; actual=$(/usr/bin/shasum -a 256 \"$tmp/helper\"); actual=${actual%% *}; test \"$actual\" = " & quoted form of digest & "; /usr/bin/printf '%s\\n' " & quoted form of uid & " > \"$tmp/uid\"; /usr/sbin/chown root:wheel \"$tmp/uid\" \"$tmp/helper\"; /bin/chmod 600 \"$tmp/uid\"; /bin/chmod 4755 \"$tmp/helper\"; /bin/mv -f \"$tmp/uid\" \"$d/allowed_uid\"; /bin/mv -f \"$tmp/helper\" \"$target\""
            do shell script commandText with administrator privileges
        end run
        """#
        _ = try run("/usr/bin/osascript", ["-e", script, source.path, RustPreviewWakeAlarm.binary,
                                           RustPreviewWakeAlarm.support, String(getuid()), digest])
        guard installed() else { throw Failure.unavailable }
    }

    private func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.commandFailed }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class RustPreviewWakeSupport: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var installed = false
    @Published private(set) var busy = false
    @Published private(set) var testTarget: Date?
    @Published private(set) var status = "Not installed for this build"
    private let driver = RustPreviewWakeDriver()
    private let defaults: UserDefaults
    private let key = "preview-wake-enabled-v1"
    private var nextPing: Date?
    private var sleepObserved = false
    private var observers: Set<AnyCancellable> = []
    private var tests: Task<Void, Never>?
    private var alarms: Task<Void, Never>?
    private var started = false

    init(defaults: UserDefaults) { self.defaults = defaults }

    func start() {
        guard !started else { return }
        started = true
        enabled = defaults.bool(forKey: key)
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.willSleepNotification).sink { [weak self] _ in
            Task { @MainActor in self?.sleepObserved = self?.testTarget != nil }
        }.store(in: &observers)
        center.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            Task { @MainActor in self?.observedWake() }
        }.store(in: &observers)
        refresh()
    }

    func update(next: Date?) {
        nextPing = next
        if enabled && installed && testTarget == nil { synchronize() }
    }

    func refresh(synchronizeIfEnabled: Bool = true) {
        Task {
            installed = await driver.installed()
            if !installed { status = "Not installed for this build" }
            else if enabled && testTarget == nil {
                if synchronizeIfEnabled { synchronize() }
            } else if testTarget == nil { status = "Installed; wake is off" }
        }
    }

    func install() {
        guard !busy, RustPreviewIdentity.isLiveBuild,
              let source = Bundle.main.url(forResource: "SessionTrackerPreviewWakeHelper", withExtension: nil)
        else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await driver.install(bundled: source); installed = true; status = "Installed; wake is off" }
            catch { status = "Install cancelled or macOS could not authorize it." }
        }
    }

    func setEnabled(_ value: Bool) {
        guard installed, testTarget == nil else { return }
        enabled = value
        defaults.set(value, forKey: key)
        synchronize()
    }

    func beginTest() {
        guard installed, !busy, testTarget == nil else { return }
        let now = Date()
        guard nextPing.map({ $0.timeIntervalSince(now) > 300 }) ?? true else {
            status = "The next ping is too close. Try again after it runs."
            return
        }
        let target = now.addingTimeInterval(90)
        testTarget = target
        sleepObserved = false
        alarms?.cancel()
        status = "Arming a 90-second wake test…"
        tests = Task {
            do {
                // The driver requests an alarm 20 seconds before the supplied ping date.
                let armed = try await driver.replace(nextPing: target.addingTimeInterval(20))
                if !armed && !Task.isCancelled { finishTest("The wake test slot expired before it could be armed."); return }
                guard !Task.isCancelled else { return }
                status = "Wake test armed. Plug in your Mac, then put it to sleep now. This test sends no pings."
                try await Task.sleep(nanoseconds: 170_000_000_000)
                if testTarget == target { finishTest("No qualifying sleep and wake was observed.") }
            } catch {
                if !Task.isCancelled && testTarget == target { finishTest("macOS could not schedule the test alarm.") }
            }
        }
    }

    func cancelTest() {
        if testTarget != nil { finishTest("Wake test cancelled.") }
    }

    private func observedWake() {
        guard let target = testTarget, sleepObserved else { return }
        let offset = Date().timeIntervalSince(target)
        if (-5...70).contains(offset) { finishTest("Sleep and wake observed near the test time. No pings sent.") }
    }

    private func finishTest(_ result: String) {
        tests?.cancel()
        tests = nil
        testTarget = nil
        synchronize(report: result)
    }

    private func synchronize(report: String? = nil) {
        guard installed else { return }
        alarms?.cancel()
        let next = enabled ? nextPing : nil
        alarms = Task {
            guard !Task.isCancelled else { return }
            do {
                let armed = try await driver.replace(nextPing: next)
                guard !Task.isCancelled else { return }
                status = report ?? (armed ? "Wake scheduled for the next ping" :
                    next != nil ? "Next ping is too close to arm a wake alarm" :
                    enabled ? "Ready; no ping schedule saved" : "Installed; wake is off")
            } catch {
                if !Task.isCancelled { status = report.map { $0 + " The wake alarm could not be updated." } ?? "macOS rejected the wake alarm." }
            }
        }
    }
}
