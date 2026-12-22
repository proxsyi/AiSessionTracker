import Foundation
import GPTTrackerFeature

struct ClaudeEnrollmentIdentity {
    let id: String
    let label: String
}

enum ClaudeProfileLoginState {
    case waiting, saving
    case confirm(MultiAccountProfile, ClaudeEnrollmentIdentity, Bool)
    case failed(String)
}

/// Starts the official local CLI only after the user asks to sign in.
@MainActor
struct ClaudeProfileEnrollmentCLI {
    let executable: URL
    let layout: MultiAccountStorageLayout
    private enum Failure: Error { case rejected }

    static func locate(layout: MultiAccountStorageLayout) -> Self? {
        let fm = FileManager.default
        let candidates = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude"),
                          URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
                          URL(fileURLWithPath: "/usr/local/bin/claude")]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
            .map { Self(executable: $0, layout: layout) }
    }

    func signIn(profile: MultiAccountProfile, isNew: Bool) async throws -> ClaudeEnrollmentIdentity {
        guard profile.provider == .claude else { throw Failure.rejected }
        let home = try layout.prepareCLIProfileDirectory(for: .claude, profileKey: profile.id)
        let before = try await status(home: home)
        if let before {
            guard !isNew, before.id == profile.providerAccountId else { throw Failure.rejected }
        }
        let login = try await run(["auth", "login"], home: home, capture: false, timeout: 180)
        guard login.exit == 0, let after = try await status(home: home),
              profile.providerAccountId.map({ $0 == after.id }) ?? true else { throw Failure.rejected }
        return after
    }

    func profileDirectory(for profile: MultiAccountProfile) throws -> URL {
        guard profile.provider == .claude else { throw Failure.rejected }
        return try layout.profileDirectory(for: .claude, profileKey: profile.id)
    }

    func readUsage(profile: MultiAccountProfile) async throws -> [MultiAccountReading] {
        let directory = try profileDirectory(for: profile)
        let parser = MultiAccountMenuBridge.defaultHelperURL(name: "ais-claude-usage").path
        let runner: String
        let prefix: [String]
        if let bundled = Bundle.main.url(forResource: "ais-claude-cli", withExtension: nil),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            runner = bundled.path
            prefix = []
        } else {
            let source = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
                .first(where: FileManager.default.isExecutableFile(atPath:)) else { throw Failure.rejected }
            runner = node
            prefix = [source.appendingPathComponent("Scripts/claude-cli/read.mjs").path]
        }
        let reader = ClaudeCLIUsageReader(
            helperPath: runner, parserPath: parser, claudeExecutable: executable.path,
            helperArgumentsPrefix: prefix,
            profileConfigDirectory: { candidate in candidate.id == profile.id ? directory.path : nil }
        )
        return try await reader.read(profile: profile)
    }

    private func status(home: URL) async throws -> ClaudeEnrollmentIdentity? {
        let result = try await run(["auth", "status"], home: home, capture: true, timeout: 8)
        guard let record = try JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let directory = record["configDirectory"] as? String,
              URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
                == home.resolvingSymlinksInPath().standardizedFileURL.path,
              let loggedIn = record["loggedIn"] as? Bool else { throw Failure.rejected }
        if result.exit == 1, !loggedIn { return nil }
        guard result.exit == 0, loggedIn, record["authMethod"] as? String == "claude.ai",
              let email = record["email"] as? String,
              let id = ClaudeCLIAccountIdentity.accountID(forEmail: email) else { throw Failure.rejected }
        return ClaudeEnrollmentIdentity(id: id, label: email)
    }

    private func run(_ args: [String], home: URL, capture: Bool, timeout: TimeInterval) async throws
        -> (exit: Int32, output: Data) {
        let child = Process()
        child.executableURL = executable
        child.arguments = args
        child.currentDirectoryURL = home
        // CLAUDE_CONFIG_DIR selects the profile; HOME must remain the macOS
        // account home so the official CLI can open its login Keychain.
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                             "USER": NSUserName(), "LOGNAME": NSUserName(),
                             "CLAUDE_CONFIG_DIR": home.path,
                             "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
                             "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        let pipe = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.standardOutput = capture ? pipe : FileHandle.nullDevice
        try Task.checkCancellation()
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            try? pipe.fileHandleForReading.close()
        }
        try pipe.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while child.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.rejected }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
        guard child.terminationReason == .exit else { throw Failure.rejected }
        let output = capture ? (try pipe.fileHandleForReading.read(upToCount: 16_384) ?? Data()) : Data()
        guard output.count < 16_384 else { throw Failure.rejected }
        return (child.terminationStatus, output)
    }
}
