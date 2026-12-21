import XCTest
@testable import CombinedSessionTrackerRustPreview

final class ClaudeCLIUsageReaderTests: XCTestCase {
    private let accountScope = "8e3177ba-d45d-4ced-8ffe-37183fb4e574"

    func testReadingsBindToCurrentCLIIdentityAndPreserveSeparateWindowsAndResets() async throws {
        let now = date("2026-12-17T20:00:00-05:00")
        var calls: [[String]] = []
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/current" },
            runner: { executable, arguments, input, _ in
                calls.append([executable] + arguments)
                if executable == "/fixture/ais-claude-cli" {
                    return [
                        "schema": 1,
                        "accountScope": self.accountScope,
                        "windows": [
                            "Current session: 20% used · resets Dec 17 at 10pm (America/New_York)",
                            "Current week (all models): 40% used · resets Dec 21 at 4pm (America/New_York)"
                        ],
                    ]
                }
                XCTAssertEqual(arguments, ["--usage-identity"])
                XCTAssertNotNil(input)
                return [
                    "account_scope": self.accountScope,
                    "usage": [
                        "session": ["used_percent": 20, "reset_label": "Dec 17 at 10pm (America/New_York)"],
                        "weekly": ["used_percent": 40, "reset_label": "Dec 21 at 4pm (America/New_York)"]
                    ]
                ]
            }
        )
        let matching = MultiAccountProfile(
            id: "claude:local-current", provider: .claude, label: "Current CLI",
            email: nil, providerAccountId: accountScope, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedIn,
            scheduleOwner: "claude-current-schedule"
        )
        let other = MultiAccountProfile(
            id: "claude:other", provider: .claude, label: "Other",
            email: "other@example.com", providerAccountId: "other-account", workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "claude-other-schedule"
        )

        let readings = try await reader.readings(for: [matching, other], now: now)

        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0], ["/fixture/ais-claude-cli", "usage-identity", "/fixture/claude"])
        guard readings.count == 2 else {
            XCTFail("expected both quota windows from the usage-identity path")
            return
        }
        XCTAssertEqual(readings.map(\.accountId), [matching.id, matching.id])
        XCTAssertEqual(readings.map(\.window), [.fiveHour, .weekly])
        XCTAssertEqual(readings.map(\.usedPercent), [20, 40])
        XCTAssertTrue(readings.allSatisfy { $0.freshness == .fresh && !$0.refreshFailed })
        XCTAssertNotNil(readings[0].resetsAtUnix)
        XCTAssertNotNil(readings[1].resetsAtUnix)
        XCTAssertGreaterThan(readings[0].resetsAtUnix ?? 0, Int64(now.timeIntervalSince1970))
        XCTAssertGreaterThan(readings[1].resetsAtUnix ?? 0, Int64(now.timeIntervalSince1970))
    }

    func testDoesNotAttributeCurrentUsageToAnUnmatchedProfile() async throws {
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/other" },
            runner: { executable, _, _, _ in
                executable == "/fixture/ais-claude-cli"
                    ? ["schema": 1, "accountScope": self.accountScope, "windows": ["Current session: 12% used"]]
                    : ["account_scope": self.accountScope, "usage": ["session": ["used_percent": 12]]]
            }
        )
        let other = MultiAccountProfile(
            id: "claude:other", provider: .claude, label: "Other",
            email: nil, providerAccountId: "11111111-1111-4111-8111-111111111111",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedIn,
            scheduleOwner: "other-schedule"
        )

        let readings = try await reader.readings(for: [other], now: date("2026-12-17T20:00:00-05:00"))

        XCTAssertEqual(readings.map(\.accountId), [other.id, other.id])
        XCTAssertEqual(readings.map(\.window), [.fiveHour, .weekly])
        XCTAssertTrue(readings.allSatisfy { $0.refreshFailed })
        XCTAssertTrue(readings.allSatisfy { $0.usedPercent == nil })
    }

    func testVerifiedProviderIdentityBindsToStableLocalProfileID() async throws {
        let profile = MultiAccountProfile(
            id: "claude:local-profile-7", provider: .claude, label: "Work",
            email: nil, providerAccountId: accountScope, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "work-schedule"
        )
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { "/profiles/\($0.id)" },
            runner: { executable, _, _, _ in
                executable == "/fixture/ais-claude-cli"
                    ? ["schema": 1, "accountScope": self.accountScope, "windows": ["Current session: 33% used"]]
                    : ["account_scope": self.accountScope, "usage": ["session": ["used_percent": 33]]]
            }
        )

        let readings = try await reader.read(profile: profile, now: date("2026-12-17T20:00:00-05:00"))

        XCTAssertEqual(readings.map(\.accountId), [profile.id])
        XCTAssertEqual(readings.map(\.usedPercent), [33])
    }

    func testUnboundProfileCannotTriggerReadOrReceiveProviderUsage() async throws {
        let profile = MultiAccountProfile(
            id: "claude:local-unbound", provider: .claude, label: "Unbound",
            email: nil, workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedIn, scheduleOwner: "unbound-schedule"
        )
        var calls = 0
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/unbound" },
            runner: { _, _, _, _ in
                calls += 1
                return ["schema": 1, "accountScope": self.accountScope,
                        "windows": ["Current session: 33% used"]]
            }
        )

        let readings = try await reader.readings(for: [profile])

        XCTAssertEqual(calls, 0)
        XCTAssertEqual(readings.map(\.accountId), [profile.id, profile.id])
        XCTAssertTrue(readings.allSatisfy { $0.refreshFailed && $0.usedPercent == nil })
    }

    func testDirectReadRejectsUnboundProfileBeforeCallingTheCLI() async {
        let profile = MultiAccountProfile(
            id: "claude:local-unbound", provider: .claude, label: "Unbound",
            email: nil, workspaceId: nil, workspaceDisplayName: nil,
            authState: .signedOut, scheduleOwner: "unbound-schedule"
        )
        var calls = 0
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/unbound" },
            runner: { _, _, _, _ in
                calls += 1
                return [:]
            }
        )

        do {
            _ = try await reader.read(profile: profile)
            XCTFail("an unbound profile cannot read provider usage")
        } catch {
            XCTAssertEqual(error as? ClaudeCLIUsageReaderError, .identityUnverified)
        }
        XCTAssertEqual(calls, 0)
    }

    func testEachSignedInProfileUsesItsOwnClaudeConfigDirectory() async throws {
        let scopeA = "11111111-1111-4111-8111-111111111111"
        let scopeB = "22222222-2222-4222-8222-222222222222"
        let profileA = MultiAccountProfile(
            id: "claude:local-a", provider: .claude, label: "A",
            email: nil, providerAccountId: scopeA, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedIn,
            scheduleOwner: "schedule-a"
        )
        let profileB = MultiAccountProfile(
            id: "claude:local-b", provider: .claude, label: "B",
            email: nil, providerAccountId: scopeB, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedIn,
            scheduleOwner: "schedule-b"
        )
        var configDirectories: [String] = []
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { profile in "/profiles/\(profile.id)" },
            runner: { executable, _, input, environment in
                if executable == "/fixture/ais-claude-cli" {
                    guard let directory = environment["CLAUDE_CONFIG_DIR"] else {
                        XCTFail("each account read must select its own Claude CLI profile")
                        return [:]
                    }
                    configDirectories.append(directory)
                    XCTAssertNil(environment["HOME"], "the isolated config directory must not replace the macOS login home")
                    let scope = directory == "/profiles/claude:local-a" ? scopeA : scopeB
                    return [
                        "schema": 1,
                        "accountScope": scope,
                        "windows": ["Current session: 30% used"],
                    ]
                }
                XCTAssertNil(environment["CLAUDE_CONFIG_DIR"], "the pure Rust parser must not receive account auth configuration")
                let input = try XCTUnwrap(input)
                let readiness = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
                let directory = try XCTUnwrap(configDirectories.last)
                let scope = directory == "/profiles/claude:local-a" ? scopeA : scopeB
                XCTAssertEqual(readiness["accountScope"] as? String, scope)
                return [
                    "account_scope": scope,
                    "usage": ["session": ["used_percent": directory == "/profiles/claude:local-a" ? 30 : 70]]
                ]
            }
        )

        let readings = try await reader.readings(
            for: [profileA, profileB],
            now: date("2026-12-17T20:00:00-05:00")
        )

        XCTAssertEqual(readings.map(\.accountId), [profileA.id, profileB.id])
        XCTAssertEqual(readings.map(\.usedPercent), [30, 70])
        XCTAssertEqual(configDirectories, [
            "/profiles/claude:local-a", "/profiles/claude:local-b"
        ])
    }

    func testReadProfileUsesIsolatedDirectoryAndReturnsVerifiedUsageForSignedOutDraft() async throws {
        let profile = MultiAccountProfile(
            id: "claude:local-work", provider: .claude, label: "Work",
            email: nil, providerAccountId: accountScope, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "work-schedule"
        )
        var observedConfig: String?
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/work" },
            runner: { executable, _, _, environment in
                if executable == "/fixture/ais-claude-cli" {
                    observedConfig = environment["CLAUDE_CONFIG_DIR"]
                    return ["schema": 1, "accountScope": self.accountScope,
                            "windows": ["Current session: 25% used"]]
                }
                return ["account_scope": self.accountScope,
                        "usage": ["session": ["used_percent": 25]]]
            }
        )

        let readings = try await reader.read(profile: profile, now: date("2026-12-17T20:00:00-05:00"))

        XCTAssertEqual(observedConfig, "/profiles/work")
        XCTAssertEqual(readings.map(\.accountId), [profile.id])
        XCTAssertEqual(readings.map(\.usedPercent), [25])
    }

    func testReadProfileRejectsAConfigSignedIntoAnotherAccount() async throws {
        let profile = MultiAccountProfile(
            id: "claude:local-wrong", provider: .claude, label: "Wrong account",
            email: nil, providerAccountId: "11111111-1111-4111-8111-111111111111",
            workspaceId: nil, workspaceDisplayName: nil, authState: .signedOut,
            scheduleOwner: "wrong-schedule"
        )
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/wrong" },
            runner: { executable, _, _, _ in
                executable == "/fixture/ais-claude-cli"
                    ? ["schema": 1, "accountScope": self.accountScope, "windows": ["Current session: 10% used"]]
                    : ["account_scope": self.accountScope, "usage": ["session": ["used_percent": 10]]]
            }
        )

        do {
            _ = try await reader.read(profile: profile, now: date("2026-12-17T20:00:00-05:00"))
            XCTFail("an identity mismatch must fail closed")
        } catch {
            XCTAssertEqual(error as? ClaudeCLIUsageReaderError, .profileMismatch)
        }
    }

    func testUnauthenticatedCLIUsageFailsClosedWithoutStartingLogin() async {
        var calls: [[String]] = []
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/empty" },
            runner: { executable, arguments, _, _ in
                calls.append([executable] + arguments)
                return ["error": "subscription_sign_in_required"]
            }
        )

        do {
            _ = try await reader.read(now: date("2026-12-17T20:00:00-05:00"))
            XCTFail("expected an unauthenticated result")
        } catch {
            XCTAssertEqual(error as? ClaudeCLIUsageReaderError, .notAuthenticated)
        }
        XCTAssertEqual(calls, [["/fixture/ais-claude-cli", "usage-identity", "/fixture/claude"]])
    }

    func testFailedProfileRefreshProducesExplicitFailedReadings() async throws {
        let profile = MultiAccountProfile(
            id: "claude:local-work", provider: .claude, label: "Work",
            email: nil, providerAccountId: accountScope, workspaceId: nil,
            workspaceDisplayName: nil, authState: .signedIn,
            scheduleOwner: "work-schedule"
        )
        let reader = ClaudeCLIUsageReader(
            helperPath: "/fixture/ais-claude-cli",
            parserPath: "/fixture/ais-claude-usage",
            claudeExecutable: "/fixture/claude",
            profileConfigDirectory: { _ in "/profiles/work" },
            runner: { _, _, _, _ in ["error": "subscription_sign_in_required"] }
        )

        let readings = try await reader.readings(for: [profile], now: date("2026-12-17T20:00:00-05:00"))

        XCTAssertEqual(readings.map(\.accountId), [profile.id, profile.id])
        XCTAssertEqual(readings.map(\.window), [.fiveHour, .weekly])
        XCTAssertTrue(readings.allSatisfy { $0.refreshFailed })
        XCTAssertTrue(readings.allSatisfy { $0.usedPercent == nil && $0.resetsAtUnix == nil })
        XCTAssertTrue(readings.allSatisfy { $0.freshness == .unknown })
    }

    private func date(_ iso8601: String) -> Date {
        ISO8601DateFormatter().date(from: iso8601)!
    }
}
