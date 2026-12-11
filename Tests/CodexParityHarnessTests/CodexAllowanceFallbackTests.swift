import XCTest
@testable import CodexParityHarness
@testable import GPTTrackerFeature

final class CodexAllowanceFallbackTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var freshObserved: Int64 { Int64(now.timeIntervalSince1970) - 60 }
    private var staleObserved: Int64 { Int64(now.timeIntervalSince1970) - 21 * 60 }
    private let webReset = Date(timeIntervalSince1970: 3_000_000_000)
    private let rustReset = Date(timeIntervalSince1970: 2_000_000_000)

    private func reading(
        _ window: CodexAllowanceWindow, remaining: Double, reset: Int64? = 2_000_000_000, observed: Int64
    ) -> CodexRustReading {
        CodexRustReading(window: window, remainingPercent: remaining, resetsAtUnix: reset, observedAtUnix: observed)
    }

    private func webWindow(used: Int?, reset: Date? = Date(timeIntervalSince1970: 3_000_000_000), blocked: Bool = false) -> CodexWebWindow {
        CodexWebWindow(usedPercent: used, resetsAt: reset, isBlocked: blocked)
    }

    private func merged(
        _ window: CodexAllowanceWindow, rust: [CodexRustReading], web: [CodexAllowanceWindow: CodexWebWindow]
    ) -> CodexMergedWindow? {
        CodexAllowanceFallback.merge(rust: rust, web: web, now: now).first { $0.window == window }
    }

    // MARK: staleness policy

    func testStalenessBoundaries() {
        let policy = CodexAllowanceStalenessPolicy()
        XCTAssertEqual(policy.maxAge, 20 * 60)
        let n = Int64(now.timeIntervalSince1970)
        XCTAssertTrue(policy.isFresh(observedAtUnix: n, now: now))
        XCTAssertTrue(policy.isFresh(observedAtUnix: n - 1200, now: now))
        XCTAssertFalse(policy.isFresh(observedAtUnix: n - 1201, now: now))
        XCTAssertFalse(policy.isFresh(observedAtUnix: n + 1, now: now), "future stamps are not fresh")
        XCTAssertFalse(CodexAllowanceStalenessPolicy(maxAge: 0).isFresh(observedAtUnix: n, now: now))
        XCTAssertFalse(CodexAllowanceStalenessPolicy(maxAge: .nan).isFresh(observedAtUnix: n, now: now))
    }

    // MARK: per-field fallback

    func testFreshRustWinsEveryFieldItSupplies() throws {
        let result = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 70, observed: freshObserved)],
            web: [.session: webWindow(used: 10)]))
        XCTAssertEqual(result.usedPercent, 30)
        XCTAssertEqual(result.usedPercentSource, .rust)
        XCTAssertEqual(result.resetsAt, rustReset)
        XCTAssertEqual(result.resetsAtSource, .rust)
        XCTAssertFalse(result.isBlocked)
        XCTAssertEqual(result.isBlockedSource, .rust)
    }

    func testStaleRustFallsBackToWebForEveryField() throws {
        let result = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 70, observed: staleObserved)],
            web: [.session: webWindow(used: 55)]))
        XCTAssertEqual(result.usedPercent, 55)
        XCTAssertEqual(result.usedPercentSource, .web)
        XCTAssertEqual(result.resetsAt, webReset)
        XCTAssertEqual(result.resetsAtSource, .web)
        XCTAssertEqual(result.isBlockedSource, .web)
    }

    func testStaleRustWithoutWebIsUnavailableNotShownAsFresh() {
        XCTAssertNil(merged(.session, rust: [reading(.session, remaining: 70, observed: staleObserved)], web: [:]))
    }

    func testFallbackIsPerFieldNotAllOrNothing() throws {
        // Fresh Rust has no reset: percent stays Rust, only the reset comes from web.
        let result = try XCTUnwrap(merged(.weekly,
            rust: [reading(.weekly, remaining: 40, reset: nil, observed: freshObserved)],
            web: [.weekly: webWindow(used: 5)]))
        XCTAssertEqual(result.usedPercent, 60)
        XCTAssertEqual(result.usedPercentSource, .rust)
        XCTAssertEqual(result.resetsAt, webReset)
        XCTAssertEqual(result.resetsAtSource, .web)
    }

    func testWindowsAreDecidedIndependently() {
        let rust = [
            reading(.session, remaining: 80, observed: freshObserved),
            reading(.weekly, remaining: 20, observed: staleObserved),
        ]
        let web: [CodexAllowanceWindow: CodexWebWindow] = [.session: webWindow(used: 1), .weekly: webWindow(used: 77)]
        let results = CodexAllowanceFallback.merge(rust: rust, web: web, now: now)
        XCTAssertEqual(results.map(\.window), [.session, .weekly])
        XCTAssertEqual(results[0].usedPercentSource, .rust)
        XCTAssertEqual(results[1].usedPercentSource, .web)
        XCTAssertEqual(results[1].usedPercent, 77)
    }

    func testFieldNeitherSourceSuppliesStaysNil() throws {
        let result = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 50, reset: nil, observed: freshObserved)],
            web: [.session: webWindow(used: nil, reset: nil)]))
        XCTAssertNil(result.resetsAt)
        XCTAssertNil(result.resetsAtSource)
        let webOnly = try XCTUnwrap(merged(.weekly, rust: [], web: [.weekly: webWindow(used: nil, reset: nil)]))
        XCTAssertNil(webOnly.usedPercent)
        XCTAssertNil(webOnly.usedPercentSource)
    }

    func testWebOnlyAndAbsentWindows() throws {
        let webOnly = try XCTUnwrap(merged(.session, rust: [], web: [.session: webWindow(used: 42)]))
        XCTAssertEqual(webOnly.usedPercentSource, .web)
        XCTAssertNil(merged(.weekly, rust: [], web: [.session: webWindow(used: 42)]))
    }

    func testInvalidRustValueCountsAsAbsent() throws {
        for bad in [-1.0, 101.0, -Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude,
                    Double.nan, Double.infinity] {
            let result = try XCTUnwrap(merged(.session,
                rust: [reading(.session, remaining: bad, observed: freshObserved)],
                web: [.session: webWindow(used: 9)]))
            XCTAssertEqual(result.usedPercentSource, .web, "remaining \(bad)")
        }
    }

    func testNewestFreshReadingWinsAndStaleDuplicateIsIgnored() throws {
        let result = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 10, observed: freshObserved - 30),
                   reading(.session, remaining: 60, observed: freshObserved),
                   reading(.session, remaining: 99, observed: staleObserved)],
            web: [:]))
        XCTAssertEqual(result.usedPercent, 40)
    }

    // MARK: blocked state / limit_reached

    func testRustBlocksOnlyAtFullUsage() throws {
        let full = try XCTUnwrap(merged(.session, rust: [reading(.session, remaining: 0, observed: freshObserved)], web: [:]))
        XCTAssertTrue(full.isBlocked)
        XCTAssertEqual(full.isBlockedSource, .rust)
        let almost = try XCTUnwrap(merged(.session, rust: [reading(.session, remaining: 0.4, observed: freshObserved)], web: [:]))
        XCTAssertFalse(almost.isBlocked, "same rule as the app's Rust mapping: used >= 100")
    }

    func testWebLimitReachedIsNeverLoweredByFreshRust() throws {
        // Rust reports 60 percent used; web says the explicit flag is set.
        let result = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 40, observed: freshObserved)],
            web: [.session: webWindow(used: 60, blocked: true)]))
        XCTAssertEqual(result.usedPercentSource, .rust)
        XCTAssertTrue(result.isBlocked)
        XCTAssertEqual(result.isBlockedSource, .web)
    }

    func testStaleRustCannotSetBlocked() throws {
        let staleFull = try XCTUnwrap(merged(.session,
            rust: [reading(.session, remaining: 0, observed: staleObserved)],
            web: [.session: webWindow(used: 20)]))
        XCTAssertFalse(staleFull.isBlocked)
        XCTAssertEqual(staleFull.isBlockedSource, .web)
    }

    // MARK: parity with the app's mappings (read-only use of production code)

    func testAllFreshRustMatchesTheAppsAllowanceMapping() throws {
        for remaining in [100.0, 70.4, 50.5, 0.4, 0.0] {
            let appTracks = UsageChecker.codexTracks(fromAllowance: [
                CodexAllowanceReading(window: "session", remainingPercent: remaining,
                                      resetsAtUnix: 2_000_000_000, observedAtUnix: freshObserved)
            ])
            let track = try XCTUnwrap(appTracks.first)
            let result = try XCTUnwrap(merged(.session,
                rust: [reading(.session, remaining: remaining, observed: freshObserved)], web: [:]))
            XCTAssertEqual(result.usedPercent, track.usedPercent, "remaining \(remaining)")
            XCTAssertEqual(result.resetsAt, track.resetsAt)
            XCTAssertEqual(result.isBlocked, track.isBlocked)
        }
    }

    func testWebOnlyMatchesTheAppsWebParsing() throws {
        let tracks = UsageChecker.parseAgenticTracks([
            "rate_limit": [
                "limit_reached": true,
                "primary_window": ["used_percent": 42.0, "limit_window_seconds": 18_000, "reset_at": 2_000_000_000],
            ] as [String: Any],
        ])
        let track = try XCTUnwrap(tracks.first)
        let result = try XCTUnwrap(merged(.session, rust: [],
            web: [.session: webWindow(used: track.usedPercent, reset: track.resetsAt, blocked: track.isBlocked)]))
        XCTAssertEqual(result.usedPercent, track.usedPercent)
        XCTAssertEqual(result.resetsAt, track.resetsAt)
        XCTAssertTrue(result.isBlocked)
    }

    // MARK: snapshot signals: limitReached, planType, credits

    private let rustCredits = CodexCredits(hasCredits: true, unlimited: false, balance: "5")
    private let webCredits = CodexCredits(hasCredits: false, unlimited: false, balance: "0")

    private func rustSnapshot(
        reached: Bool? = nil, plan: String? = nil, credits: CodexCredits? = nil, observed: Int64? = nil
    ) -> CodexRustSnapshot {
        CodexRustSnapshot(limitReached: reached, planType: plan, credits: credits,
                          observedAtUnix: observed ?? freshObserved)
    }

    private func mergedSnapshot(rust: CodexRustSnapshot?, web: CodexWebSnapshot?) -> CodexMergedSnapshot {
        CodexAllowanceFallback.mergeSnapshot(rust: rust, web: web, now: now)
    }

    func testFreshRustSnapshotSuppliesEveryFieldItReports() {
        let result = mergedSnapshot(
            rust: rustSnapshot(reached: false, plan: "pro", credits: rustCredits),
            web: CodexWebSnapshot(limitReached: false, planType: "plus", credits: webCredits))
        XCTAssertEqual(result.limitReached, false)
        XCTAssertEqual(result.limitReachedSource, .rust)
        XCTAssertEqual(result.planType, "pro")
        XCTAssertEqual(result.planTypeSource, .rust)
        XCTAssertEqual(result.credits, rustCredits)
        XCTAssertEqual(result.creditsSource, .rust)
    }

    func testEachSnapshotFieldFallsBackToWebIndependently() {
        // Rust reports only the plan; the other two fields come from .web.
        let result = mergedSnapshot(
            rust: rustSnapshot(plan: "pro"),
            web: CodexWebSnapshot(limitReached: false, planType: "plus", credits: webCredits))
        XCTAssertEqual(result.planType, "pro")
        XCTAssertEqual(result.planTypeSource, .rust)
        XCTAssertEqual(result.limitReached, false)
        XCTAssertEqual(result.limitReachedSource, .web)
        XCTAssertEqual(result.credits, webCredits)
        XCTAssertEqual(result.creditsSource, .web)
        // Rust reports only credits; plan and reached come from .web.
        let other = mergedSnapshot(
            rust: rustSnapshot(credits: rustCredits),
            web: CodexWebSnapshot(limitReached: true, planType: "plus", credits: webCredits))
        XCTAssertEqual(other.credits, rustCredits)
        XCTAssertEqual(other.creditsSource, .rust)
        XCTAssertEqual(other.planType, "plus")
        XCTAssertEqual(other.planTypeSource, .web)
        XCTAssertEqual(other.limitReached, true)
        XCTAssertEqual(other.limitReachedSource, .web)
    }

    func testStaleOrFutureRustSnapshotSuppliesNothing() {
        let web = CodexWebSnapshot(limitReached: false, planType: "plus", credits: webCredits)
        for observed in [staleObserved, Int64(now.timeIntervalSince1970) + 60] {
            let result = mergedSnapshot(
                rust: rustSnapshot(reached: true, plan: "pro", credits: rustCredits, observed: observed), web: web)
            XCTAssertEqual(result.limitReached, false, "stale Rust 'reached' cannot block")
            XCTAssertEqual(result.limitReachedSource, .web)
            XCTAssertEqual(result.planType, "plus")
            XCTAssertEqual(result.planTypeSource, .web)
            XCTAssertEqual(result.credits, webCredits)
            XCTAssertEqual(result.creditsSource, .web)
        }
    }

    func testFieldNeitherSourceSuppliesStaysUnknown() {
        let result = mergedSnapshot(rust: rustSnapshot(), web: CodexWebSnapshot(limitReached: nil, planType: nil, credits: nil))
        XCTAssertEqual(result, CodexMergedSnapshot())
        XCTAssertEqual(mergedSnapshot(rust: nil, web: nil), CodexMergedSnapshot())
        let webOnly = mergedSnapshot(rust: nil, web: CodexWebSnapshot(limitReached: true, planType: nil, credits: nil))
        XCTAssertEqual(webOnly.limitReached, true)
        XCTAssertEqual(webOnly.limitReachedSource, .web)
        XCTAssertNil(webOnly.planType)
        XCTAssertNil(webOnly.planTypeSource)
    }

    func testLimitReachedNeverLosesAReportedBlock() {
        // Fresh Rust "reached" shows even when .web says not reached.
        let rustBlocks = mergedSnapshot(rust: rustSnapshot(reached: true),
                                        web: CodexWebSnapshot(limitReached: false, planType: nil, credits: nil))
        XCTAssertEqual(rustBlocks.limitReached, true)
        XCTAssertEqual(rustBlocks.limitReachedSource, .rust)
        // An explicit .web block survives a fresh Rust "not reached".
        let webBlocks = mergedSnapshot(rust: rustSnapshot(reached: false),
                                       web: CodexWebSnapshot(limitReached: true, planType: nil, credits: nil))
        XCTAssertEqual(webBlocks.limitReached, true)
        XCTAssertEqual(webBlocks.limitReachedSource, .web)
    }

    func testRustEnvelopeThroughDecoderReachesTheMerge() throws {
        let envelope: [String: Any] = [
            "schemaVersion": 1,
            "status": "complete",
            "route": "codex-terminal",
            "accountScope": "acct-fixture",
            "observations": [] as [[String: Any]],
            "snapshot": [
                "limitReached": true,
                "rateLimitReachedType": "workspace_owner_usage_limit_reached",
                "planType": "business",
                "credits": ["hasCredits": true, "unlimited": false, "balance": "7"],
                "individualLimit": NSNull(),
                "ordinaryUsageAllowed": NSNull(),
                "observedAtUnix": freshObserved,
            ] as [String: Any],
        ]
        let decoded = try XCTUnwrap(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            envelope, expectedAccountScope: "acct-fixture"))
        let credits = try XCTUnwrap(decoded.credits)
        let rust = CodexRustSnapshot(
            limitReached: decoded.limitReached, planType: decoded.planType,
            credits: CodexCredits(hasCredits: credits.hasCredits, unlimited: credits.unlimited, balance: credits.balance),
            observedAtUnix: decoded.observedAtUnix)
        let result = mergedSnapshot(
            rust: rust, web: CodexWebSnapshot(limitReached: false, planType: "plus", credits: nil))
        XCTAssertEqual(result.limitReached, true)
        XCTAssertEqual(result.limitReachedSource, .rust)
        XCTAssertEqual(result.planType, "business")
        XCTAssertEqual(result.planTypeSource, .rust)
        XCTAssertEqual(result.credits, CodexCredits(hasCredits: true, unlimited: false, balance: "7"))
        XCTAssertEqual(result.creditsSource, .rust)
    }
}
