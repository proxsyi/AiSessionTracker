import XCTest
@testable import GPTTrackerFeature

/// Fixture envelopes mirror the Rust `envelopes_pin_the_swift_decoder_contract`
/// render exactly. No provider contact, no persistence: decoding is
/// pure, and bound snapshots are the only shape eligible (by the
/// front-door) for use under the selected account.
final class CodexAllowanceEnvelopeTests: XCTestCase {
    private func boundEnvelope(
        scope: Any = "acct-fixture",
        observations: [[String: Any]] = [[
            "window": "session",
            "remainingPercent": 70.0,
            "resetsAtUnix": 4600,
            "observedAtUnix": 1000,
        ]]
    ) -> [String: Any] {
        [
            "schemaVersion": 1,
            "status": "complete",
            "route": "codex-terminal",
            "accountScope": scope,
            "observations": observations,
        ]
    }

    private func sessionOnlyEnvelope(
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var envelope: [String: Any] = [
            "schemaVersion": 1,
            "status": "sessionOnly",
            "route": "codex-terminal",
            "observations": [[
                "window": "session",
                "remainingPercent": 70.0,
                "resetsAtUnix": 4600,
                "observedAtUnix": 1000,
            ]] as [[String: Any]],
        ]
        envelope.merge(extra) { _, new in new }
        return envelope
    }

    func testBoundEnvelopeDecodesWithScopeAndReceiptTimingPreserved() {
        let decoded = CodexAllowanceEnvelopeDecoder.decode(boundEnvelope())
        XCTAssertEqual(decoded, .bound(accountScope: "acct-fixture", observations: [
            CodexAllowanceReading(window: "session", remainingPercent: 70.0, resetsAtUnix: 4600, observedAtUnix: 1000),
        ]))
        let frontDoor = CodexAllowanceEnvelopeDecoder.boundObservations(boundEnvelope(), expectedAccountScope: "acct-fixture")
        XCTAssertEqual(frontDoor?.count, 1)
        XCTAssertEqual(frontDoor?.first?.observedAtUnix, 1000)
    }

    func testBoundAuthoritativeAbsenceDecodesEmptyButUnavailableStaysNil() {
        // Identity present, zero windows: authoritative absence.
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.decode(boundEnvelope(observations: [])),
            .bound(accountScope: "acct-fixture", observations: [])
        )
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.boundObservations(boundEnvelope(observations: []), expectedAccountScope: "acct-fixture"),
            []
        )
        // "Complete" without the response-reported identity: ambiguous.
        var noScope = boundEnvelope()
        noScope.removeValue(forKey: "accountScope")
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(noScope))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(noScope, expectedAccountScope: "acct-fixture"))
        // Blank identity likewise.
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(boundEnvelope(scope: "  ")))
    }

    func testSessionOnlyIsSeparateAndNeverEligibleUnderSelectedAccount() {
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.decode(sessionOnlyEnvelope()),
            .sessionOnly(observations: [
                CodexAllowanceReading(window: "session", remainingPercent: 70.0, resetsAtUnix: 4600, observedAtUnix: 1000),
            ])
        )
        XCTAssertNil(
            CodexAllowanceEnvelopeDecoder.boundObservations(sessionOnlyEnvelope(), expectedAccountScope: "acct-fixture"),
            "session-only readings must never be stored/used under a guessed account"
        )
        // No scope choice makes unbound data persistable or rankable:
        // the storage/ranking front-door is closed for every key.
        for scope in ["acct-fixture", "acct-other", "anything", ""] {
            XCTAssertNil(
                CodexAllowanceEnvelopeDecoder.boundObservations(sessionOnlyEnvelope(), expectedAccountScope: scope),
                "session-only must stay ineligible for scope \(scope.debugDescription)"
            )
        }
        // Identity key smuggled into sessionOnly: ambiguous, reject.
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(sessionOnlyEnvelope(extra: ["accountScope": "acct-fixture"])))
    }

    func testScopeMismatchAndWrongRouteVersionStatusFailClosed() {
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(boundEnvelope(), expectedAccountScope: "acct-other"))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(boundEnvelope(), expectedAccountScope: "  "))
        var wrongRoute = boundEnvelope(); wrongRoute["route"] = "somewhere-else"
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(wrongRoute))
        var wrongVersion = boundEnvelope(); wrongVersion["schemaVersion"] = 2
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(wrongVersion))
        var boolVersion = boundEnvelope(); boolVersion["schemaVersion"] = true
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(boolVersion))
        var wrongStatus = boundEnvelope(); wrongStatus["status"] = "partial"
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(wrongStatus))
    }

    func testMalformedRowsFailClosed() {
        func withRow(_ row: [String: Any]) -> [String: Any] { boundEnvelope(observations: [row]) }
        let base: [String: Any] = [
            "window": "session", "remainingPercent": 70.0, "resetsAtUnix": 4600, "observedAtUnix": 1000,
        ]
        var outOfRange = base; outOfRange["remainingPercent"] = 140.0
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(withRow(outOfRange)))
        var stringPercent = base; stringPercent["remainingPercent"] = "70"
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(withRow(stringPercent)))
        var boolObserved = base; boolObserved["observedAtUnix"] = false
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(withRow(boolObserved)))
        var unknownWindow = base; unknownWindow["window"] = "monthly"
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(withRow(unknownWindow)))
        var fractionalObserved = base; fractionalObserved["observedAtUnix"] = 1000.5
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(withRow(fractionalObserved)))
        // Duplicate window rows are ambiguous.
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(boundEnvelope(observations: [base, base])))
        // Missing reset stays missing (truthful), not a guess.
        var noReset = base; noReset.removeValue(forKey: "resetsAtUnix")
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.decode(withRow(noReset)),
            .bound(accountScope: "acct-fixture", observations: [
                CodexAllowanceReading(window: "session", remainingPercent: 70.0, resetsAtUnix: nil, observedAtUnix: 1000),
            ])
        )
    }

    private func envelopeWithObserved(_ observed: Any, resets: Any? = nil) -> [String: Any] {
        var row: [String: Any] = [
            "window": "session", "remainingPercent": 70.0, "observedAtUnix": observed,
        ]
        if let resets { row["resetsAtUnix"] = resets }
        return boundEnvelope(observations: [row])
    }

    private func observedAtUnix(of envelope: [String: Any]) -> Int64?? {
        guard case .bound(_, let readings) = CodexAllowanceEnvelopeDecoder.decode(envelope),
              let first = readings.first
        else { return nil }
        return first.observedAtUnix
    }

    func testIntegerExtremaDecodeExactlyWithoutRoundingOrTrapping() {
        // Full Int64 range, exact.
        XCTAssertEqual(observedAtUnix(of: envelopeWithObserved(NSNumber(value: Int64.max))), Int64.max)
        XCTAssertEqual(observedAtUnix(of: envelopeWithObserved(NSNumber(value: Int64.min))), Int64.min)
        // Beyond 2^53 with integer storage: exact, never rounded
        // through Double (2^53+1 is not representable as Double).
        XCTAssertEqual(
            observedAtUnix(of: envelopeWithObserved(NSNumber(value: Int64(9007199254740993)))),
            9007199254740993
        )
        XCTAssertEqual(
            observedAtUnix(of: envelopeWithObserved(NSNumber(value: UInt64(9007199254740993)))),
            9007199254740993
        )
        // 2^63 and above: unsigned storage beyond Int64.max fails
        // closed instead of trapping on conversion.
        XCTAssertNil(observedAtUnix(of: envelopeWithObserved(NSNumber(value: UInt64(1) << 63))))
        XCTAssertNil(observedAtUnix(of: envelopeWithObserved(NSNumber(value: UInt64.max))))
        // Double(2^63) — what Double(Int64.max) actually is — must
        // reject, not trap; fractional doubles reject as well.
        XCTAssertNil(observedAtUnix(of: envelopeWithObserved(NSNumber(value: 9223372036854775808.0))))
        XCTAssertNil(observedAtUnix(of: envelopeWithObserved(NSNumber(value: 1000.5))))
        XCTAssertNil(observedAtUnix(of: envelopeWithObserved(true)))
        // Resets use the same exact path at the extrema.
        let resetsMax = envelopeWithObserved(NSNumber(value: Int64(1000)), resets: NSNumber(value: Int64.max))
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.decode(resetsMax),
            .bound(accountScope: "acct-fixture", observations: [
                CodexAllowanceReading(window: "session", remainingPercent: 70.0, resetsAtUnix: Int64.max, observedAtUnix: 1000),
            ])
        )
        let resetsTooBig = envelopeWithObserved(NSNumber(value: Int64(1000)), resets: NSNumber(value: UInt64(1) << 63))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(resetsTooBig))
    }

    func testDecodedJSONBridgePreservesExactIntegerBoundaries() throws {
        func jsonEnvelope(observedToken: String) -> [String: Any]? {
            let json = """
            {"schemaVersion":1,"status":"complete","route":"codex-terminal","accountScope":"acct-fixture","observations":[{"window":"session","remainingPercent":70.0,"resetsAtUnix":4600,"observedAtUnix":\(observedToken)}]}
            """
            return try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        }
        func decodedObserved(_ token: String) throws -> Int64? {
            let envelope = try XCTUnwrap(jsonEnvelope(observedToken: token))
            let readings = CodexAllowanceEnvelopeDecoder.boundObservations(envelope, expectedAccountScope: "acct-fixture")
            return readings?.first?.observedAtUnix
        }
        // Real JSON text through JSONSerialization: integer tokens
        // at/inside the Int64 range survive exactly, including
        // beyond-2^53 values a Double round-trip would corrupt.
        XCTAssertEqual(try decodedObserved("9223372036854775807"), Int64.max)
        XCTAssertEqual(try decodedObserved("-9223372036854775808"), Int64.min)
        XCTAssertEqual(try decodedObserved("9007199254740993"), 9007199254740993)
        XCTAssertEqual(try decodedObserved("1000"), 1000)
        // 2^63 as JSON text: out of Int64 range, must fail closed.
        XCTAssertNil(try decodedObserved("9223372036854775808"))
        // Fractional and boolean JSON tokens are not integers.
        XCTAssertNil(try decodedObserved("1000.5"))
        XCTAssertNil(try decodedObserved("true"))
    }

    // MARK: snapshot signals (mirror the Rust `envelope_carries_snapshot_signals_for_swift` render)

    private func fullSnapshotJSON() -> String {
        """
        {"limitReached":true,"rateLimitReachedType":"workspace_member_credits_depleted",\
        "planType":"team","credits":{"hasCredits":false,"unlimited":false,"balance":"0"},\
        "individualLimit":{"limit":"100","remainingPercent":0,"resetsAtUnix":4700,"used":"100"},\
        "ordinaryUsageAllowed":false,"observedAtUnix":1000}
        """
    }

    private func envelope(withSnapshotJSON json: String, base: [String: Any]? = nil) throws -> [String: Any] {
        var object = base ?? boundEnvelope()
        object["snapshot"] = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return object
    }

    func testSnapshotSignalsDecodeEveryFieldFromRealJSON() throws {
        let signals = try XCTUnwrap(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: fullSnapshotJSON()), expectedAccountScope: "acct-fixture"))
        XCTAssertEqual(signals, CodexAllowanceSnapshotSignals(
            limitReached: true,
            rateLimitReachedType: "workspace_member_credits_depleted",
            planType: "team",
            credits: CodexCreditsSignal(hasCredits: false, unlimited: false, balance: "0"),
            individualLimit: CodexSpendLimitSignal(limit: "100", remainingPercent: 0, resetsAtUnix: 4700, used: "100"),
            ordinaryUsageAllowed: false,
            observedAtUnix: 1000
        ))
    }

    func testSnapshotSignalsKeepUnknownAsNilAndFalseDistinct() throws {
        let allNull = """
        {"limitReached":null,"rateLimitReachedType":null,"planType":null,"credits":null,\
        "individualLimit":null,"ordinaryUsageAllowed":null,"observedAtUnix":1000}
        """
        let unknown = try XCTUnwrap(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: allNull), expectedAccountScope: "acct-fixture"))
        XCTAssertNil(unknown.limitReached)
        XCTAssertNil(unknown.planType)
        XCTAssertNil(unknown.credits)
        let notReached = """
        {"limitReached":false,"rateLimitReachedType":null,"planType":"plus",\
        "credits":{"hasCredits":true,"unlimited":true,"balance":null},"observedAtUnix":1000}
        """
        let known = try XCTUnwrap(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: notReached), expectedAccountScope: "acct-fixture"))
        XCTAssertEqual(known.limitReached, false)
        XCTAssertEqual(known.credits, CodexCreditsSignal(hasCredits: true, unlimited: true, balance: nil))
    }

    func testSnapshotSignalsAcceptEveryRustPlanAndReachedTypeName() throws {
        for plan in CodexAllowanceEnvelopeDecoder.allowedPlanTypes {
            let json = "{\"planType\":\"\(plan)\",\"observedAtUnix\":1000}"
            let signals = CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
                try envelope(withSnapshotJSON: json), expectedAccountScope: "acct-fixture")
            XCTAssertEqual(signals?.planType, plan)
        }
        XCTAssertEqual(CodexAllowanceEnvelopeDecoder.allowedPlanTypes.count, 20)
        XCTAssertEqual(CodexAllowanceEnvelopeDecoder.allowedReachedTypes.count, 6)
        for reached in CodexAllowanceEnvelopeDecoder.allowedReachedTypes {
            let json = "{\"limitReached\":true,\"rateLimitReachedType\":\"\(reached)\",\"observedAtUnix\":1000}"
            XCTAssertEqual(
                CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
                    try envelope(withSnapshotJSON: json), expectedAccountScope: "acct-fixture")?.rateLimitReachedType,
                reached)
        }
    }

    func testSnapshotSignalsRequireABoundMatchingEnvelope() throws {
        let snapshot = fullSnapshotJSON()
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: snapshot), expectedAccountScope: "acct-other"))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: snapshot), expectedAccountScope: "  "))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: snapshot, base: sessionOnlyEnvelope()), expectedAccountScope: "acct-fixture"),
            "session-only readings expose no signals")
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            boundEnvelope(), expectedAccountScope: "acct-fixture"), "missing snapshot object")
        var wrongVersion = try envelope(withSnapshotJSON: snapshot)
        wrongVersion["schemaVersion"] = 2
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            wrongVersion, expectedAccountScope: "acct-fixture"))
    }

    func testSnapshotSignalsFailClosedOnMalformedFields() throws {
        let malformed = [
            #"{"observedAtUnix":1000,"extra":1}"#,
            #"{"limitReached":"true","observedAtUnix":1000}"#,
            #"{"limitReached":1,"observedAtUnix":1000}"#,
            #"{"ordinaryUsageAllowed":"no","observedAtUnix":1000}"#,
            #"{"planType":"platinum","observedAtUnix":1000}"#,
            #"{"rateLimitReachedType":"nope","observedAtUnix":1000}"#,
            #"{"limitReached":false,"rateLimitReachedType":"rate_limit_reached","observedAtUnix":1000}"#,
            #"{"credits":{"hasCredits":true,"observedAtUnix":1},"observedAtUnix":1000}"#,
            #"{"credits":{"hasCredits":true,"unlimited":"no"},"observedAtUnix":1000}"#,
            #"{"credits":{"hasCredits":true,"unlimited":false,"balance":5},"observedAtUnix":1000}"#,
            #"{"individualLimit":{"limit":"1","remainingPercent":1,"used":"1"},"observedAtUnix":1000}"#,
            #"{"individualLimit":{"limit":"1","remainingPercent":2147483648,"resetsAtUnix":1,"used":"1"},"observedAtUnix":1000}"#,
            #"{"individualLimit":{"limit":1,"remainingPercent":1,"resetsAtUnix":1,"used":"1"},"observedAtUnix":1000}"#,
            #"{"planType":"plus"}"#,
            #"{"planType":"plus","observedAtUnix":1000.5}"#,
        ]
        for json in malformed {
            XCTAssertNil(
                CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
                    try envelope(withSnapshotJSON: json), expectedAccountScope: "acct-fixture"),
                json)
        }
        let longBalance = String(repeating: "9", count: 65)
        let json = "{\"credits\":{\"hasCredits\":true,\"unlimited\":false,\"balance\":\"\(longBalance)\"},\"observedAtUnix\":1000}"
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(
            try envelope(withSnapshotJSON: json), expectedAccountScope: "acct-fixture"))
    }

    func testSnapshotKeyDoesNotChangeWindowDecoding() throws {
        let object = try envelope(withSnapshotJSON: fullSnapshotJSON())
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.boundObservations(object, expectedAccountScope: "acct-fixture"),
            CodexAllowanceEnvelopeDecoder.boundObservations(boundEnvelope(), expectedAccountScope: "acct-fixture"))
        // A malformed snapshot never invalidates the window rows.
        let bad = try envelope(withSnapshotJSON: #"{"planType":"platinum","observedAtUnix":1}"#)
        XCTAssertEqual(
            CodexAllowanceEnvelopeDecoder.boundObservations(bad, expectedAccountScope: "acct-fixture")?.count, 1)
    }
}
