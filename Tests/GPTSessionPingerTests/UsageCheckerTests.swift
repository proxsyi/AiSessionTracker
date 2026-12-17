import Foundation
import XCTest
@testable import GPTTrackerFeature

final class UsageCheckerTests: XCTestCase {
    func testConfiguredCodexAppServerReplacesWebCodexWithoutDroppingChatGPTTracks() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func track(_ id: String, scope: GPTUsageScope, percent: Int, seconds: Int? = nil) -> GPTUsageTrack {
            GPTUsageTrack(id: id, scope: scope, title: id, usedPercent: percent, remaining: nil,
                          limit: nil, resetsAt: nil, windowSeconds: seconds, isBlocked: false, modelSlug: nil)
        }
        let web = GPTUsage(
            tracks: [
                track("codex-web-session", scope: .codex, percent: 91, seconds: 18_000),
                track("chatgpt-message-usage", scope: .chatGPTModel, percent: 14),
            ], blockedFeatures: ["web-search"], planType: "web-plan", fetchedAt: now,
            sourceWarnings: ["ChatGPT feature source warning."]
        )
        let appServer = GPTUsage(
            tracks: [
                track("codex-primary-18000", scope: .codex, percent: 23, seconds: 18_000),
                track("codex-secondary-604800", scope: .codex, percent: 42, seconds: 604_800),
            ], blockedFeatures: [], planType: "plus", fetchedAt: now.addingTimeInterval(5),
            sourceWarnings: []
        )

        let merged = try XCTUnwrap(AppState.mergeUsage(
            webUsage: web,
            codexAppServerUsage: appServer,
            codexAppServerConfigured: true
        ))

        XCTAssertEqual(merged.tracks.map(\.id), [
            "codex-primary-18000", "codex-secondary-604800", "chatgpt-message-usage"
        ])
        XCTAssertEqual(merged.planType, "plus")
        XCTAssertEqual(merged.blockedFeatures, ["web-search"])
        XCTAssertEqual(merged.sourceWarnings, ["ChatGPT feature source warning."])
        XCTAssertEqual(merged.fetchedAt, now.addingTimeInterval(5))
    }

    func testConfiguredCodexAppServerNeverFallsBackToWebCodexRows() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let web = GPTUsage(
            tracks: [
                GPTUsageTrack(id: "codex-web-session", scope: .codex, title: "Web Codex", usedPercent: 10,
                              remaining: nil, limit: nil, resetsAt: nil, windowSeconds: 18_000,
                              isBlocked: false, modelSlug: nil),
                GPTUsageTrack(id: "chatgpt-message-usage", scope: .chatGPTModel, title: "ChatGPT", usedPercent: 7,
                              remaining: nil, limit: nil, resetsAt: nil, windowSeconds: nil,
                              isBlocked: false, modelSlug: nil),
            ], blockedFeatures: [], planType: nil, fetchedAt: now
        )

        let merged = try XCTUnwrap(AppState.mergeUsage(
            webUsage: web,
            codexAppServerUsage: nil,
            codexAppServerConfigured: true
        ))

        XCTAssertEqual(merged.tracks.map(\.id), ["chatgpt-message-usage"])
        XCTAssertEqual(merged.sourceWarnings, ["Codex app-server usage is unavailable; web Codex values were withheld."])
    }

    func testUnconfiguredCodexAppServerPreservesExistingWebUsage() throws {
        let web = GPTUsage(tracks: [
            GPTUsageTrack(id: "codex-web-session", scope: .codex, title: "Web Codex", usedPercent: 10,
                          remaining: nil, limit: nil, resetsAt: nil, windowSeconds: 18_000,
                          isBlocked: false, modelSlug: nil)
        ], blockedFeatures: [], planType: nil, fetchedAt: Date())

        XCTAssertEqual(AppState.mergeUsage(
            webUsage: web,
            codexAppServerUsage: nil,
            codexAppServerConfigured: false
        ), web)
    }

    func testPingLimitChecksStayWithinTheirAIAndModel() {
        func track(_ id: String, scope: GPTUsageScope, percent: Int, seconds: Int? = nil, model: String? = nil) -> GPTUsageTrack {
            GPTUsageTrack(id: id, scope: scope, title: id, usedPercent: percent, remaining: nil,
                          limit: nil, resetsAt: nil, windowSeconds: seconds, isBlocked: false, modelSlug: model)
        }
        let usage = GPTUsage(tracks: [
            track("codex-rolling", scope: .codex, percent: 100, seconds: 18_000),
            track("code-review-weekly", scope: .codex, percent: 100, seconds: 604_800),
            track("model-gpt-5-mini", scope: .chatGPTModel, percent: 100, model: "gpt-5-mini"),
            track("model-gpt-5-pro", scope: .chatGPTModel, percent: 20, model: "gpt-5-pro")
        ], blockedFeatures: [], planType: nil, fetchedAt: Date())

        XCTAssertTrue(usage.blocksCodexPing)
        XCTAssertEqual(usage.exhaustedChatGPTTrack(for: "GPT-5-MINI")?.id, "model-gpt-5-mini")
        XCTAssertNil(usage.exhaustedChatGPTTrack(for: "gpt-5-pro"))
    }

    func testChatGPTAccountWideLimitAppliesWithoutBlockingCodex() {
        let usage = GPTUsage(tracks: [
            GPTUsageTrack(id: "chatgpt-message-usage", scope: .chatGPTModel, title: "All ChatGPT messages",
                          usedPercent: 100, remaining: 0, limit: 100, resetsAt: nil,
                          windowSeconds: 3_600, isBlocked: true, modelSlug: nil)
        ], blockedFeatures: [], planType: nil, fetchedAt: Date())

        XCTAssertFalse(usage.blocksCodexPing)
        XCTAssertNotNil(usage.exhaustedChatGPTTrack(for: "any-model"))
    }

    func testPartialUsageWarningsAreNeverSilent() {
        XCTAssertNil(AppState.partialUsageMessage(for: []))
        XCTAssertEqual(
            AppState.partialUsageMessage(for: ["Codex usage failed with HTTP 500."]),
            "Some usage sources could not be refreshed. Codex usage failed with HTTP 500."
        )
    }
    func testAgenticWindowsAreMatchedAndLabeledByDuration() {
        let object: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 25,
                    "limit_window_seconds": 18_000,
                    "reset_at": 2_000_000_000
                ],
                "secondary_window": [
                    "used_percent": 50,
                    "limit_window_seconds": 604_800,
                    "reset_at": 2_000_100_000
                ]
            ]
        ]

        let tracks = UsageChecker.parseAgenticTracks(object)

        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].title, "Codex / agentic (5 hour)")
        XCTAssertEqual(tracks[0].usedPercent, 25)
        XCTAssertEqual(tracks[1].title, "Codex / agentic (7 day)")
        XCTAssertEqual(tracks[1].usedPercent, 50)
    }

    func testThirtyDayWindowIsNeverPresentedAsFiveHourSession() throws {
        let object: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 2_592_000,
                    "reset_at": 2_000_000_000
                ]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseAgenticTracks(object).first)

        XCTAssertEqual(track.scope, .codex)
        XCTAssertEqual(track.title, "Codex / agentic (30 day)")
        XCTAssertNotEqual(track.windowSeconds, 18_000)
    }

    func testFeatureRemainingDoesNotFabricatePercentWithoutTotal() throws {
        let object: [String: Any] = [
            "limits_progress": [[
                "feature_name": "deep_research",
                "remaining": 17,
                "reset_after": "2026-08-30T12:34:56.123456+00:00"
            ]]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first)

        XCTAssertEqual(track.title, "Deep research")
        XCTAssertEqual(track.remaining, 17)
        XCTAssertNil(track.usedPercent)
        XCTAssertNotNil(track.resetsAt)
    }

    func testFeaturePercentIsDerivedOnlyWhenServerProvidesTotal() throws {
        let object: [String: Any] = [
            "limits_progress": [[
                "feature_name": "image_gen",
                "remaining": 20,
                "limit": 80
            ]]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first)

        XCTAssertEqual(track.usedPercent, 75)
        XCTAssertEqual(track.remainingText, "20 of 80 remaining")
    }

    func testChatGPTISO8601ResetDateAcceptsLowercaseZuluFallback() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56z"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first)
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296, accuracy: 0.000001)
    }

    func testChatGPTISO8601ResetRejectsLowercaseTMarker() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30t12:34:56Z"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        XCTAssertNil(track.resetsAt)
    }

    func testChatGPTISO8601ResetAcceptsNumericOffsetForms() throws {
        let values = [
            "2026-08-30T14:34:56+02:00",
            "2026-08-30T07:34:56-05:00",
            "2026-08-30T12:34:56+0000"
        ]

        for value in values {
            let object: [String: Any] = [
                "model_limits": [
                    "gpt-5": ["remaining": 1, "reset_at": value]
                ]
            ]

            let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }), value)
            let reset = try XCTUnwrap(track.resetsAt, value)
            XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296, accuracy: 0.000001, value)
        }
    }

    func testChatGPTISO8601FractionalResetRetainsMillisecondPrecision() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56.123456+00:00"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296.123, accuracy: 0.000001)
    }

    func testChatGPTISO8601FractionalResetUsesMillisecondPrecisionForVariableDigitCounts() throws {
        for (fraction, expectedFraction) in [("1", 0.1), ("12", 0.12), ("123", 0.123), ("1234", 0.123)] {
            let object: [String: Any] = [
                "model_limits": [
                    "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56.\(fraction)+00:00"]
                ]
            ]

            let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }), fraction)
            let reset = try XCTUnwrap(track.resetsAt, fraction)
            XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296 + expectedFraction, accuracy: 0.000001, fraction)
        }
    }

    func testChatGPTISO8601ResetNormalizesFebruary30IntoMarch() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-02-30T12:34:56Z"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_772_454_896, accuracy: 0.000001)
    }

    func testChatGPTISO8601ResetNormalizesPlus2400OffsetToSourceInstant() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56+24:00"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_788_086_096, accuracy: 0.000001)
    }

    func testChatGPTISO8601ResetNormalizesSixtyMinuteOffsetToSourceInstant() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56+00:60"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296, accuracy: 0.000001)
    }

    func testChatGPTISO8601ResetAfterFallbackNormalizesInvalidCalendarDate() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_after": "2026-02-30T12:34:56Z"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_772_454_896, accuracy: 0.000001)
    }

    func testChatGPTISO8601ResetRejectsMalformedFraction() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": "2026-08-30T12:34:56.badZ"]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        XCTAssertNil(track.resetsAt)
    }

    func testChatGPTISO8601ResetAcceptsWhitespacePaddingLikeSwift() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": " 2026-08-30T12:34:56Z "]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first(where: { $0.id == "model-gpt-5" }))
        let reset = try XCTUnwrap(track.resetsAt)

        XCTAssertEqual(reset.timeIntervalSince1970, 1_788_093_296, accuracy: 0.000001)
    }

    func testChatGPTWhitespaceNumericStringsAreRejectedLikeSwift() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": " 1", "limit": "2 "]
            ]
        ]

        let track = try XCTUnwrap(UsageChecker.parseChatGPTTracks(object).first)

        XCTAssertNil(track.remaining)
        XCTAssertNil(track.limit)
        XCTAssertNil(track.usedPercent)
    }

    func testChatGPTRejectsNonFiniteNumericStringsWithoutCrashing() throws {
        let data = Data(#"{"model_limits":{"gpt-5":{"remaining":"NaN","limit":4},"gpt-5-mini":{"remaining":1,"limit":4,"used_percent":"Infinity"},"gpt-4o":{"remaining":1,"limit":4,"reset_at":"NaN"},"gpt-4o-mini":{"remaining":1,"limit":4,"reset_after":"Infinity"}}}"#.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let tracks = UsageChecker.parseChatGPTTracks(object)
        let nanRemaining = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5" }))
        let infinitePercent = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5-mini" }))
        let nanAbsoluteReset = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4o" }))
        let infiniteRelativeReset = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4o-mini" }))

        XCTAssertNil(nanRemaining.remaining)
        XCTAssertNil(nanRemaining.usedPercent)
        XCTAssertEqual(infinitePercent.remaining, 1)
        XCTAssertEqual(infinitePercent.usedPercent, 75)
        XCTAssertNil(nanAbsoluteReset.resetsAt)
        XCTAssertNil(infiniteRelativeReset.resetsAt)

        let agenticTracks = UsageChecker.parseAgenticTracks([
            "rate_limit": ["primary_window": ["used_percent": "NaN", "reset_at": "Infinity"]],
            "credits": ["unlimited": false, "balance": "Infinity"]
        ])
        XCTAssertFalse(agenticTracks.contains(where: { $0.id == "codex-primary-0" }))
        XCTAssertNil(agenticTracks.first(where: { $0.id == "codex-credits" })?.valueText)
    }

    func testChatGPTOutOfRangeFiniteNumbersAreHandledWithoutTrapping() throws {
        let data = Data(#"{"model_limits":{"gpt-5":{"remaining":1e300,"limit":4},"gpt-5-mini":{"remaining":1,"limit":4,"used_percent":"1e300"},"gpt-4o":{"remaining":-9e18,"limit":9e18}},"rate_limit":{"primary_window":{"used_percent":1e300,"limit_window_seconds":1e300}},"code_review_rate_limit":{"primary_window":{"used_percent":"1e300","limit_window_seconds":604800}}}"#.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let chatGPTTracks = UsageChecker.parseChatGPTTracks(object)
        let outOfRangeRemaining = try XCTUnwrap(chatGPTTracks.first(where: { $0.id == "model-gpt-5" }))
        let largePercent = try XCTUnwrap(chatGPTTracks.first(where: { $0.id == "model-gpt-5-mini" }))
        let overflowingDifference = try XCTUnwrap(chatGPTTracks.first(where: { $0.id == "model-gpt-4o" }))

        XCTAssertNil(outOfRangeRemaining.remaining)
        XCTAssertNil(outOfRangeRemaining.usedPercent)
        XCTAssertEqual(largePercent.usedPercent, 100)
        XCTAssertEqual(overflowingDifference.usedPercent, 100)

        let agenticTracks = UsageChecker.parseAgenticTracks(object)
        let codex = try XCTUnwrap(agenticTracks.first(where: { $0.id == "codex-primary-0" }))
        let codeReview = try XCTUnwrap(agenticTracks.first(where: { $0.id == "code-review-primary-604800" }))
        XCTAssertEqual(codex.usedPercent, 100)
        XCTAssertNil(codex.windowSeconds)
        XCTAssertEqual(codeReview.usedPercent, 100)
        XCTAssertEqual(codeReview.windowSeconds, 604_800)
    }

    func testChatGPTBooleanCounterBridgesAsNSNumber() throws {
        let data = Data(#"{"model_limits":{"gpt-5":{"remaining":true,"limit":4},"gpt-5-mini":{"remaining":false,"limit":4}}}"#.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let tracks = UsageChecker.parseChatGPTTracks(object)
        let trueTrack = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5" }))
        let falseTrack = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5-mini" }))

        XCTAssertEqual(trueTrack.remaining, 1)
        XCTAssertEqual(trueTrack.usedPercent, 75)
        XCTAssertEqual(falseTrack.remaining, 0)
        XCTAssertEqual(falseTrack.usedPercent, 100)
    }

    func testChatGPTRelativeResetsCanShareAnInjectedObservationTime() throws {
        let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "limit": 4, "reset_after": 30]
            ],
            "limits_progress": [[
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after_seconds": 90
            ]],
            "message_usage": [
                "remaining_messages": 1,
                "message_limit": 4,
                "reset_after": 120
            ]
        ]

        let tracks = UsageChecker.parseChatGPTTracks(object, observedAt: observedAt)
        let modelReset = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5" })?.resetsAt)
        let featureReset = try XCTUnwrap(tracks.first(where: { $0.id == "feature-deep-research" })?.resetsAt)
        let globalReset = try XCTUnwrap(tracks.first(where: { $0.id == "chatgpt-message-usage" })?.resetsAt)

        XCTAssertEqual(modelReset, observedAt.addingTimeInterval(30))
        XCTAssertEqual(featureReset, observedAt.addingTimeInterval(90))
        XCTAssertEqual(globalReset, observedAt.addingTimeInterval(120))
    }

    func testChatGPTBooleanRelativeResetAliasesShareAnInjectedObservationTime() throws {
        let observedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let fixtures = [
            Data(#"{"model_limits":{"gpt-5":{"remaining":1,"limit":4,"reset_after":true}},"limits_progress":[{"feature_name":"deep_research","remaining":1,"reset_after_seconds":false}],"message_usage":{"remaining_messages":1,"message_limit":4,"reset_after":true}}"#.utf8),
            Data(#"{"model_limits":{"gpt-5-mini":{"remaining":1,"limit":4,"reset_after_seconds":false}},"limits_progress":[{"feature_name":"image_gen","remaining":1,"reset_after":true}],"messages_usage":{"remaining_messages":1,"message_limit":4,"reset_after_seconds":false}}"#.utf8)
        ]
        let expected: [(String, TimeInterval)] = [
            ("model-gpt-5", 1),
            ("feature-deep-research", 0),
            ("chatgpt-message-usage", 1),
            ("model-gpt-5-mini", 0),
            ("feature-image-generation", 1),
            ("chatgpt-message-usage", 0)
        ]

        let tracks = try fixtures.flatMap { data in
            UsageChecker.parseChatGPTTracks(
                try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]),
                observedAt: observedAt
            )
        }

        XCTAssertEqual(tracks.count, expected.count)
        for (id, offset) in expected {
            XCTAssertEqual(
                tracks.filter { $0.id == id && $0.resetsAt == observedAt.addingTimeInterval(offset) }.count,
                1
            )
        }
    }

    func testChatGPTBooleanResetValuesUseNSNumberAndWallClockDates() throws {
        let data = Data(#"{"model_limits":{"gpt-5":{"remaining":1,"limit":4,"reset_at":true},"gpt-5-mini":{"remaining":1,"limit":4,"reset_at":false},"gpt-4.1":{"remaining":1,"limit":4,"reset_after":true},"gpt-4.1-mini":{"remaining":1,"limit":4,"reset_after":false},"gpt-4o":{"remaining":1,"limit":4,"resets_at":true},"gpt-4o-mini":{"remaining":1,"limit":4,"reset_time":false},"gpt-4.1-nano":{"remaining":1,"limit":4,"reset_after_seconds":true}}}"#.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let beforeParsing = Date()
        let tracks = UsageChecker.parseChatGPTTracks(object)
        let afterParsing = Date()

        let resetAtTrue = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5" })?.resetsAt)
        let resetAtFalse = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5-mini" })?.resetsAt)
        let resetAfterTrue = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4.1" })?.resetsAt)
        let resetAfterFalse = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4.1-mini" })?.resetsAt)
        let resetsAtAlias = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4o" })?.resetsAt)
        let resetTimeAlias = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4o-mini" })?.resetsAt)
        let resetAfterSecondsAlias = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-4.1-nano" })?.resetsAt)

        XCTAssertEqual(resetAtTrue.timeIntervalSince1970, 1, accuracy: 0.001)
        XCTAssertEqual(resetAtFalse.timeIntervalSince1970, 0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(resetAfterTrue, beforeParsing.addingTimeInterval(1))
        XCTAssertLessThanOrEqual(resetAfterTrue, afterParsing.addingTimeInterval(1))
        XCTAssertGreaterThanOrEqual(resetAfterFalse, beforeParsing)
        XCTAssertLessThanOrEqual(resetAfterFalse, afterParsing)
        XCTAssertEqual(resetsAtAlias.timeIntervalSince1970, 1, accuracy: 0.001)
        XCTAssertEqual(resetTimeAlias.timeIntervalSince1970, 0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(resetAfterSecondsAlias, beforeParsing.addingTimeInterval(1))
        XCTAssertLessThanOrEqual(resetAfterSecondsAlias, afterParsing.addingTimeInterval(1))
    }

    func testNegativeFractionalNumericResetValuesRemainDatesNearEpoch() throws {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5": ["remaining": 1, "reset_at": -0.6]
            ],
            "limits_progress": [[
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after": -0.6
            ]]
        ]

        let tracks = UsageChecker.parseChatGPTTracks(object)
        let modelReset = try XCTUnwrap(tracks.first(where: { $0.id == "model-gpt-5" })?.resetsAt)
        let featureReset = try XCTUnwrap(tracks.first(where: { $0.id == "feature-deep-research" })?.resetsAt)

        XCTAssertEqual(modelReset.timeIntervalSince1970, -0.6, accuracy: 0.000001)
        XCTAssertEqual(featureReset.timeIntervalSince1970, -0.6, accuracy: 0.000001)
    }

    func testAgenticCreditsAndCodeReviewArePreserved() {
        let object: [String: Any] = [
            "code_review_rate_limit": [
                "primary_window": [
                    "used_percent": 10,
                    "limit_window_seconds": 604_800,
                    "reset_after_seconds": 3_600
                ]
            ],
            "credits": ["unlimited": false, "balance": "45.25"],
            "spend_control": ["reached": false]
        ]

        let tracks = UsageChecker.parseAgenticTracks(object)

        XCTAssertEqual(tracks.first?.title, "Code review (7 day)")
        XCTAssertNotNil(tracks.first?.resetsAt)
        XCTAssertEqual(tracks.first(where: { $0.id == "codex-credits" })?.valueText, "$1.81 remaining")
        XCTAssertFalse(tracks.first(where: { $0.id == "codex-credits" })?.isBlocked ?? true)
        XCTAssertEqual(tracks.first(where: { $0.id == "workspace-spend-control" })?.valueText, "Available")
    }

    func testZeroPurchasedCreditsDoesNotMarkIncludedUsageUnavailable() throws {
        let tracks = UsageChecker.parseAgenticTracks([
            "credits": ["unlimited": false, "balance": 0]
        ])

        let credits = try XCTUnwrap(tracks.first)
        XCTAssertEqual(credits.valueText, "$0.00 remaining")
        XCTAssertFalse(credits.isBlocked)
    }

    func testCreditBalanceUsesReportedGrantAsRealDollarDenominator() throws {
        let track = try XCTUnwrap(UsageChecker.parseCreditBalanceTrack([
            "balance": "1875",
            "expiring_balance_details": [[
                "amount_granted": "2500",
                "amount_remaining": "1875",
                "expiry_date": "2027-08-08T02:00:54.336697Z"
            ]]
        ]))

        XCTAssertEqual(track.preferenceID, "codex-credits")
        XCTAssertEqual(track.usedPercent, 25)
        XCTAssertEqual(track.valueText, "$75.00 / $100.00 left")
        XCTAssertNotNil(track.resetsAt)
    }

    func testModelAndFeatureTrackIDsRemainStableAcrossPayloadOrdering() throws {
        let object: [String: Any] = [
            "model_limits": [[
                "model_slug": "gpt-5-4-t-mini",
                "remaining": 3
            ]],
            "limits_progress": [[
                "feature_name": "file_upload",
                "remaining": 2
            ]]
        ]
        let tracks = UsageChecker.parseChatGPTTracks(object)

        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTModel })?.preferenceID, "model-gpt-5-4-t-mini")
        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTFeature })?.preferenceID, "feature-file-uploads")
    }

    func testCodexRollingWindowsHaveIndependentPreferenceIDs() {
        let object: [String: Any] = [
            "rate_limit": [
                "primary_window": ["used_percent": 20, "limit_window_seconds": 18_000],
                "secondary_window": ["used_percent": 40, "limit_window_seconds": 604_800]
            ]
        ]
        let tracks = UsageChecker.parseAgenticTracks(object)

        XCTAssertEqual(tracks.map(\.preferenceID), ["codex-rolling-5h", "codex-weekly"])
    }

    func testAdditionalAgenticRollingWindowsAreNotDropped() {
        let object: [String: Any] = [
            "rate_limit": [
                "primary_window": ["used_percent": 10, "limit_window_seconds": 18_000],
                "tertiary_window": ["used_percent": 30, "limit_window_seconds": 2_592_000]
            ]
        ]

        let tracks = UsageChecker.parseAgenticTracks(object)

        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[1].preferenceID, "codex-window-2592000")
        XCTAssertEqual(tracks[1].title, "Codex / agentic (30 day)")
    }

    func testKeyedModelAndFeatureLimitsAreParsed() {
        let object: [String: Any] = [
            "model_limits": [
                "gpt-5-5-thinking": ["remaining_messages": 12, "message_limit": 20]
            ],
            "limits_progress": [
                "deep_research": ["remaining_count": 3, "total": 5]
            ]
        ]

        let tracks = UsageChecker.parseChatGPTTracks(object)

        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTModel })?.preferenceID, "model-gpt-5-5-thinking")
        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTModel })?.usedPercent, 40)
        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTFeature })?.preferenceID, "feature-deep-research")
        XCTAssertEqual(tracks.first(where: { $0.scope == .chatGPTFeature })?.usedPercent, 40)
    }

    func testGlobalChatGPTMessageUsageUsesServerValues() throws {
        let object: [String: Any] = [
            "message_usage": [
                "remaining_messages": 30,
                "message_limit": 120,
                "reset_at": 2_000_000_000
            ]
        ]

        let track = try XCTUnwrap(
            UsageChecker.parseChatGPTTracks(object)
                .first(where: { $0.id == "chatgpt-message-usage" })
        )

        XCTAssertEqual(track.title, "All ChatGPT messages")
        XCTAssertEqual(track.usedPercent, 75)
        XCTAssertEqual(track.remaining, 30)
        XCTAssertEqual(track.limit, 120)
        XCTAssertEqual(track.resetsAt, Date(timeIntervalSince1970: 2_000_000_000))
    }

    func testGlobalMessageBarIsNotInventedWithoutServerCounter() {
        let tracks = UsageChecker.parseChatGPTTracks([
            "conversation_id": "abc",
            "model": "gpt-5"
        ])

        XCTAssertFalse(tracks.contains(where: { $0.id == "chatgpt-message-usage" }))
    }

    func testGlobalMessageLimitAloneDoesNotPretendToBeUsage() {
        let tracks = UsageChecker.parseChatGPTTracks([
            "message_limit": 120
        ])

        XCTAssertFalse(tracks.contains(where: { $0.id == "chatgpt-message-usage" }))
    }

}
