import XCTest
@testable import CodexParityHarness
@testable import GPTTrackerFeature

final class CodexAccountPinTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var observed: Int64 { Int64(now.timeIntervalSince1970) - 30 }

    private func observationObject(
        accountId: String = "acct-A",
        email: String = "a@b.example",
        workspace: Any = "Team A",
        plan: String = "plus"
    ) -> [String: Any] {
        [
            "schemaVersion": 1,
            "status": "unconfirmedObservation",
            "confirmed": false,
            "notice": codexUnconfirmedObservationNotice,
            "accountId": accountId,
            "email": email,
            "workspaceName": workspace,
            "planType": plan,
            "observedAtUnix": observed,
        ]
    }

    private func observation(accountId: String = "acct-A", email: String = "a@b.example") throws
        -> CodexUnconfirmedAccountObservation
    {
        try XCTUnwrap(CodexAccountPinDecoder.decodeObservation(
            observationObject(accountId: accountId, email: email)))
    }

    @discardableResult
    private func pin(
        _ book: CodexAccountPinBook, _ observation: CodexUnconfirmedAccountObservation,
        confirmed: Bool = true
    ) -> Result<CodexConfirmedAccountPin, CodexPinError> {
        book.confirmAndPin(
            observation: observation, accountId: observation.accountId,
            shown: observation.identity, humanConfirmed: confirmed, now: now)
    }

    private func boundEnvelope(scope: String, remaining: Double = 70) -> [String: Any] {
        [
            "schemaVersion": 1, "status": "complete", "route": "codex-terminal",
            "accountScope": scope,
            "observations": [[
                "window": "session", "remainingPercent": remaining,
                "resetsAtUnix": 2_000_000_000, "observedAtUnix": Int64(now.timeIntervalSince1970) - 60,
            ] as [String: Any]],
        ]
    }

    // MARK: observation

    func testDecodesTheHelperObservationWithItsIdentity() throws {
        let value = try observation()
        XCTAssertEqual(value.accountId, "acct-A")
        XCTAssertEqual(value.identity, CodexShownIdentity(email: "a@b.example", workspaceName: "Team A", planType: "plus"))
        let noWorkspace = try XCTUnwrap(CodexAccountPinDecoder.decodeObservation(observationObject(workspace: NSNull())))
        XCTAssertNil(noWorkspace.identity.workspaceName)
    }

    func testObservationDecoderRejectsAnythingThatClaimsToBeBoundOrConfirmed() {
        var scoped = observationObject(); scoped["accountScope"] = "acct-A"
        var confirmed = observationObject(); confirmed["confirmed"] = true
        var wrongStatus = observationObject(); wrongStatus["status"] = "confirmedPin"
        var noNotice = observationObject(); noNotice["notice"] = "confirmed"
        var extra = observationObject(); extra["expectedAccountScope"] = "acct-A"
        var missingWorkspace = observationObject(); missingWorkspace["workspaceName"] = nil
        var blankId = observationObject(accountId: "  ")
        blankId["accountId"] = "  "
        var stringBool = observationObject(); stringBool["confirmed"] = "false"
        for object in [scoped, confirmed, wrongStatus, noNotice, extra, missingWorkspace, blankId, stringBool,
                       observationObject(email: ""), observationObject(accountId: "a\u{7}b")] {
            XCTAssertNil(CodexAccountPinDecoder.decodeObservation(object))
        }
    }

    func testUnconfirmedObservationIsNeverTreatedAsABoundScope() throws {
        let object = observationObject()
        let value = try observation()
        // Even when the caller passes the observation's own id as the scope,
        // the bound-observation logic refuses the payload.
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.decode(object))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(object, expectedAccountScope: value.accountId))
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundSnapshotSignals(object, expectedAccountScope: value.accountId))
        // And observing never creates a pin.
        let book = CodexAccountPinBook()
        XCTAssertEqual(book.status(for: value), .unpinned)
        XCTAssertNil(book.pin)
        XCTAssertNil(book.expectedAccountScope)
    }

    // MARK: confirm

    func testPinRequiresTheHumanFlagAndEveryShownField() throws {
        let book = CodexAccountPinBook()
        let value = try observation()
        func attempt(
            id: String? = nil, shown: CodexShownIdentity? = nil, confirmed: Bool = true, at: Date? = nil
        ) -> Result<CodexConfirmedAccountPin, CodexPinError> {
            book.confirmAndPin(
                observation: value, accountId: id ?? value.accountId, shown: shown ?? value.identity,
                humanConfirmed: confirmed, now: at ?? now)
        }
        XCTAssertEqual(attempt(confirmed: false), .failure(.notConfirmed))
        XCTAssertEqual(attempt(id: "acct-other"), .failure(.shownFieldsDoNotMatchObservation))
        var shown = value.identity
        shown.email = "someone@else.example"
        XCTAssertEqual(attempt(shown: shown), .failure(.shownFieldsDoNotMatchObservation))
        shown = value.identity; shown.workspaceName = nil
        XCTAssertEqual(attempt(shown: shown), .failure(.shownFieldsDoNotMatchObservation))
        shown = value.identity; shown.planType = "pro"
        XCTAssertEqual(attempt(shown: shown), .failure(.shownFieldsDoNotMatchObservation))
        XCTAssertEqual(attempt(at: now.addingTimeInterval(601)), .failure(.staleObservation))
        XCTAssertEqual(attempt(at: now.addingTimeInterval(-3600)), .failure(.staleObservation))
        XCTAssertNil(book.pin, "no failed attempt may leave a pin behind")
        XCTAssertNil(book.expectedAccountScope)

        let ok = try attempt().get()
        XCTAssertEqual(ok.expectedAccountScope, "acct-A")
        XCTAssertEqual(ok.identity, value.identity)
        XCTAssertEqual(book.expectedAccountScope, "acct-A")
    }

    // MARK: pin used by the existing scope matching

    func testConfirmedPinIsWhatBoundObservationsAndMergesUse() throws {
        let book = CodexAccountPinBook()
        XCTAssertNil(book.expectedAccountScope)
        try pin(book, observation()).get()
        let scope = try XCTUnwrap(book.expectedAccountScope)

        let readings = try XCTUnwrap(CodexAllowanceEnvelopeDecoder.boundObservations(
            boundEnvelope(scope: "acct-A"), expectedAccountScope: scope))
        let rust = readings.map {
            CodexRustReading(window: $0.window == "session" ? .session : .weekly,
                             remainingPercent: $0.remainingPercent, resetsAtUnix: $0.resetsAtUnix,
                             observedAtUnix: $0.observedAtUnix)
        }
        let web: [CodexAllowanceWindow: CodexWebWindow] = [
            .session: CodexWebWindow(usedPercent: 5, resetsAt: nil, isBlocked: false),
        ]
        let merged = try XCTUnwrap(CodexAllowanceFallback.merge(rust: rust, web: web, now: now).first)
        XCTAssertEqual(merged.usedPercent, 30)
        XCTAssertEqual(merged.usedPercentSource, .rust)

        // A bound snapshot for any other account is refused under this pin,
        // so the merge falls back to .web for every field.
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(
            boundEnvelope(scope: "acct-B"), expectedAccountScope: scope))
        let fallback = try XCTUnwrap(CodexAllowanceFallback.merge(rust: [], web: web, now: now).first)
        XCTAssertEqual(fallback.usedPercentSource, .web)
    }

    // MARK: account switch

    func testAccountSwitchNeverRepinsWithoutAFreshExplicitConfirmation() throws {
        let book = CodexAccountPinBook()
        let first = try observation(accountId: "acct-A", email: "a@b.example")
        try pin(book, first).get()
        XCTAssertEqual(book.status(for: first), .matches)

        let switched = try observation(accountId: "acct-B", email: "other@b.example")
        XCTAssertEqual(book.status(for: switched),
                       .accountSwitched(pinned: first.identity, observed: switched.identity))
        XCTAssertEqual(book.status(for: switched), book.status(for: switched), "observing is repeatable and pure")
        XCTAssertEqual(book.expectedAccountScope, "acct-A", "observing a switch must not move the pin")
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(
            boundEnvelope(scope: "acct-B"), expectedAccountScope: try XCTUnwrap(book.expectedAccountScope)))

        // A declined or mismatched confirmation leaves the old pin in place.
        XCTAssertEqual(pin(book, switched, confirmed: false), .failure(.notConfirmed))
        XCTAssertEqual(book.expectedAccountScope, "acct-A")
        XCTAssertEqual(
            book.confirmAndPin(observation: switched, accountId: "acct-A", shown: switched.identity,
                               humanConfirmed: true, now: now),
            .failure(.shownFieldsDoNotMatchObservation))
        XCTAssertEqual(book.expectedAccountScope, "acct-A")

        // Only a fresh explicit confirmation of the new account replaces it.
        try pin(book, switched).get()
        XCTAssertEqual(book.expectedAccountScope, "acct-B")
        XCTAssertEqual(book.status(for: switched), .matches)
        XCTAssertNil(CodexAllowanceEnvelopeDecoder.boundObservations(
            boundEnvelope(scope: "acct-A"), expectedAccountScope: "acct-B"))
        XCTAssertNotNil(CodexAllowanceEnvelopeDecoder.boundObservations(
            boundEnvelope(scope: "acct-B"), expectedAccountScope: "acct-B"))
    }
}
