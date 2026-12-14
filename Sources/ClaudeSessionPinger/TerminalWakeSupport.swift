import Foundation
import TrackerDesignSystem

/// The local CLI build deliberately never uses the installed web build's helper.
enum TerminalWakeSupport {
    static let candidateIdentifier = "com.proxsyi.sessiontracker.appserver-candidate"
    private static let installPath = "/Library/PrivilegedHelperTools/com.proxsyi.sessiontracker.cli-wake"
    private static let supportPath = "/Library/Application Support/SessionTrackerCLI"

    static func dateToRegister(nextPing: Date?, now: Date) -> Date? {
        guard let nextPing else { return nil }
        // Only the next real slot is registered. Wait around the slot rather
        // than creating additional ping attempts or a catch-up timer.
        let wake = nextPing.addingTimeInterval(-5)
        return wake.timeIntervalSince(now) > 5 ? wake : nil
    }

    private static var bundledURL: URL? {
        guard Bundle.main.bundleIdentifier == candidateIdentifier else { return nil }
        return Bundle.main.url(forResource: "SessionTrackerCLIWakeHelper", withExtension: nil)
    }

    static var isInstalled: Bool {
        guard bundledURL != nil,
              let attrs = try? FileManager.default.attributesOfItem(atPath: installPath),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0,
              (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o4755,
              (try? run(["version"])) == "cli-wake-2",
              (try? run(["status"])) == "ready" else { return false }
        return true
    }

    static func install() throws {
        if isInstalled { return }
        guard let source = bundledURL else { throw WakeSupportError.bundledHelperMissing }
        let script = #"""
        on run argv
            set sourcePath to item 1 of argv
            set targetPath to item 2 of argv
            set supportPath to item 3 of argv
            set uid to item 4 of argv
            set hashValue to item 5 of argv
            set cmd to "set -eu; d=" & quoted form of supportPath & "; target=" & quoted form of targetPath & "; source=" & quoted form of sourcePath & "; /bin/mkdir -p /Library/PrivilegedHelperTools; test ! -L /Library/PrivilegedHelperTools; test ! -L \"$target\"; test ! -L \"$d\"; /usr/bin/install -d -o root -g wheel -m 755 \"$d\"; tmp=$(/usr/bin/mktemp -d \"$d/.install.XXXXXX\"); trap '/bin/rm -rf -- \"$tmp\"' EXIT; /bin/cp \"$source\" \"$tmp/helper\"; actual=$(/usr/bin/shasum -a 256 \"$tmp/helper\"); actual=${actual%% *}; test \"$actual\" = " & quoted form of hashValue & "; /usr/bin/printf '%s\\n' " & quoted form of uid & " > \"$tmp/uid\"; /bin/chown root:wheel \"$tmp/uid\"; /bin/chmod 600 \"$tmp/uid\"; /bin/chown root:wheel \"$tmp/helper\"; /bin/chmod 4755 \"$tmp/helper\"; /bin/mv -f \"$tmp/uid\" \"$d/allowed_uid\"; /bin/mv -f \"$tmp/helper\" \"$target\""
            do shell script cmd with administrator privileges
        end run
        """#
        let digest = try runProcess("/usr/bin/shasum", ["-a", "256", source.path]).split(separator: " ").first
        guard let digest, digest.count == 64 else { throw WakeSupportError.bundledHelperMissing }
        do {
            _ = try runProcess("/usr/bin/osascript", ["-e", script, source.path, installPath, supportPath, String(getuid()), String(digest)])
        } catch let error as CommandFailure {
            throw WakeSupportError.installationFailed(error.installMessage)
        } catch {
            throw WakeSupportError.installationFailed("Could not start the macOS installer. Try again from Applications.")
        }
        guard isInstalled else { throw WakeSupportError.installationFailed("CLI wake helper verification failed.") }
    }

    static func sync(provider: String, nextPing: Date?) throws {
        guard isInstalled else { throw WakeSupportError.helperNotInstalled }
        precondition(provider == "claude" || provider == "codex")
        do {
            try sync(provider: provider, nextPing: nextPing, now: Date(), run: { _ = try run($0) })
        } catch let error as CommandFailure {
            throw WakeSupportError.helperFailed(error.scheduleMessage)
        }
    }

    static func sync(provider: String, nextPing: Date?, now: Date, run: ([String]) throws -> Void) throws {
        try run(["purge", provider])
        if let date = dateToRegister(nextPing: nextPing, now: now) {
            try run(["schedule", provider, String(format: "%.0f", date.timeIntervalSince1970)])
        }
    }

    private static func run(_ arguments: [String]) throws -> String { try runProcess(installPath, arguments) }

    struct CommandFailure: Error {
        let status: Int32
        let output: String

        var installMessage: String {
            if output.contains("(-128)") || output.localizedCaseInsensitiveContains("user canceled") {
                return "Administrator approval was cancelled. The helper was not installed."
            }
            if output.contains("(-60005)") || output.localizedCaseInsensitiveContains("not authorized") {
                return "macOS did not grant administrator approval."
            }
            return "The macOS installer exited with code \(status). No working helper was verified."
        }

        var scheduleMessage: String {
            if status == 77 { return "The helper rejected its privilege or user registration. Reopen Settings and reinstall it." }
            if let code = output.range(of: #"IOReturn 0x[0-9A-Fa-f]{8}"#, options: .regularExpression) {
                return "macOS rejected the wake alarm (\(output[code]))."
            }
            return "The wake helper exited with code \(status)."
        }
    }

    private static func runProcess(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw CommandFailure(status: process.terminationStatus, output: output)
        }
        return output
    }
}
