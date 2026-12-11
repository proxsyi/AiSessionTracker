import Foundation

/// Two-step account pin for the side-by-side Codex harness: observe, then
/// confirm and pin. Nothing here is wired into the shipped app and there is
/// no UI for it; a human-reviewed settings step is a separate future
/// increment.
///
/// Trust model:
/// - An observation is the raw `accountId` from an unscoped rate-limits read
///   paired with the human-readable identity from `account/read`. It is
///   **unconfirmed**: it is never an expected account scope, and its decoder
///   refuses any payload that claims to be bound or confirmed.
/// - A pin exists only after `CodexAccountPinBook.confirmAndPin`, which needs
///   the observation, the same identity fields the person was shown, the same
///   account id, and an explicit `humanConfirmed: true`. A bare id cannot pin.
/// - Observing a different account never changes the pin. The book reports
///   `.accountSwitched` and keeps the old scope until a fresh, explicit
///   confirmation replaces it.

/// The human-readable fields a person is shown before confirming.
public struct CodexShownIdentity: Equatable, Sendable {
    public var email: String
    public var workspaceName: String?
    public var planType: String

    public init(email: String, workspaceName: String?, planType: String) {
        self.email = email
        self.workspaceName = workspaceName
        self.planType = planType
    }
}

/// The notice the helper prints with every unconfirmed observation.
public let codexUnconfirmedObservationNotice =
    "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."

/// Raw account id plus the identity shown for it. Observation only. Only
/// `CodexAccountPinDecoder.decodeObservation` produces one outside tests.
public struct CodexUnconfirmedAccountObservation: Equatable, Sendable {
    public let accountId: String
    public let identity: CodexShownIdentity
    public let observedAtUnix: Int64
}

/// A human-confirmed trusted scope. It can only be created through
/// `CodexAccountPinBook.confirmAndPin`.
public struct CodexConfirmedAccountPin: Equatable, Sendable {
    public let expectedAccountScope: String
    public let identity: CodexShownIdentity
    public let confirmedAtUnix: Int64

    fileprivate init(expectedAccountScope: String, identity: CodexShownIdentity, confirmedAtUnix: Int64) {
        self.expectedAccountScope = expectedAccountScope
        self.identity = identity
        self.confirmedAtUnix = confirmedAtUnix
    }
}

public enum CodexPinError: Error, Equatable, Sendable {
    /// `humanConfirmed` was not true.
    case notConfirmed
    /// The id or identity passed to confirm differs from the observation, so
    /// it is not what the person was shown.
    case shownFieldsDoNotMatchObservation
    case invalidField(String)
    /// The observation is older than the allowed age or stamped in the future.
    case staleObservation
}

public enum CodexPinStatus: Equatable, Sendable {
    case unpinned
    case matches
    /// A different account than the pinned one. Nothing was re-pinned.
    case accountSwitched(pinned: CodexShownIdentity, observed: CodexShownIdentity)
}

/// Holds at most one pin. In memory only: where a pin is persisted is a
/// separate decision that belongs with the human-reviewed settings step.
public final class CodexAccountPinBook {
    public static let defaultMaxObservationAge: TimeInterval = 10 * 60

    public private(set) var pin: CodexConfirmedAccountPin?

    public init() {}

    /// The only scope a bound read may be checked against, or `nil` while
    /// nothing is pinned. An observation never feeds this.
    public var expectedAccountScope: String? { pin?.expectedAccountScope }

    /// Pure comparison. Never creates or changes a pin.
    public func status(for observation: CodexUnconfirmedAccountObservation) -> CodexPinStatus {
        guard let pin else { return .unpinned }
        return pin.expectedAccountScope == observation.accountId
            ? .matches
            : .accountSwitched(pinned: pin.identity, observed: observation.identity)
    }

    /// Pin the observed account after a human confirmed what they were shown.
    /// `accountId` and `shown` must equal the observation's own values, so the
    /// call cannot carry data that was not displayed. A successful call also
    /// replaces any earlier pin, and this is the only path that does.
    @discardableResult
    public func confirmAndPin(
        observation: CodexUnconfirmedAccountObservation,
        accountId: String,
        shown: CodexShownIdentity,
        humanConfirmed: Bool,
        now: Date,
        maxObservationAge: TimeInterval = CodexAccountPinBook.defaultMaxObservationAge
    ) -> Result<CodexConfirmedAccountPin, CodexPinError> {
        guard humanConfirmed else { return .failure(.notConfirmed) }
        guard accountId == observation.accountId, shown == observation.identity else {
            return .failure(.shownFieldsDoNotMatchObservation)
        }
        let age = now.timeIntervalSince1970 - TimeInterval(observation.observedAtUnix)
        guard maxObservationAge > 0, maxObservationAge.isFinite, age >= 0, age <= maxObservationAge else {
            return .failure(.staleObservation)
        }
        guard let scope = CodexAccountPinDecoder.cleaned(accountId, max: CodexAccountPinDecoder.maxAccountIdCharacters),
              let email = CodexAccountPinDecoder.cleaned(shown.email, max: CodexAccountPinDecoder.maxEmailCharacters),
              let plan = CodexAccountPinDecoder.cleaned(shown.planType, max: CodexAccountPinDecoder.maxPlanCharacters)
        else { return .failure(.invalidField("identity")) }
        var workspace: String?
        if let name = shown.workspaceName {
            guard let cleaned = CodexAccountPinDecoder.cleaned(name, max: CodexAccountPinDecoder.maxWorkspaceCharacters)
            else { return .failure(.invalidField("workspaceName")) }
            workspace = cleaned
        }
        let confirmed = CodexConfirmedAccountPin(
            expectedAccountScope: scope,
            identity: CodexShownIdentity(email: email, workspaceName: workspace, planType: plan),
            confirmedAtUnix: Int64(now.timeIntervalSince1970)
        )
        pin = confirmed
        return .success(confirmed)
    }
}

/// Strict decoder for the helper's `--observe-account` output. Anything that
/// is not exactly an unconfirmed observation decodes as `nil`.
public enum CodexAccountPinDecoder {
    public static let schemaVersion: Int64 = 1
    public static let maxAccountIdCharacters = 1024
    public static let maxEmailCharacters = 320
    public static let maxWorkspaceCharacters = 256
    public static let maxPlanCharacters = 64

    private static let allowedKeys: Set<String> = [
        "schemaVersion", "status", "confirmed", "notice", "accountId",
        "email", "workspaceName", "planType", "observedAtUnix",
    ]

    public static func decodeObservation(_ object: [String: Any]) -> CodexUnconfirmedAccountObservation? {
        guard Set(object.keys).isSubset(of: allowedKeys),
              integer(object["schemaVersion"]) == schemaVersion,
              object["status"] as? String == "unconfirmedObservation",
              let confirmed = object["confirmed"] as? NSNumber,
              CFGetTypeID(confirmed) == CFBooleanGetTypeID(), !confirmed.boolValue,
              object["notice"] as? String == codexUnconfirmedObservationNotice,
              let accountId = (object["accountId"] as? String).flatMap({ cleaned($0, max: maxAccountIdCharacters) }),
              let email = (object["email"] as? String).flatMap({ cleaned($0, max: maxEmailCharacters) }),
              let plan = (object["planType"] as? String).flatMap({ cleaned($0, max: maxPlanCharacters) }),
              let observed = integer(object["observedAtUnix"])
        else { return nil }
        var workspace: String?
        if let raw = object["workspaceName"], !(raw is NSNull) {
            guard let name = (raw as? String).flatMap({ cleaned($0, max: maxWorkspaceCharacters) }) else { return nil }
            workspace = name
        } else if object["workspaceName"] == nil {
            return nil
        }
        return CodexUnconfirmedAccountObservation(
            accountId: accountId,
            identity: CodexShownIdentity(email: email, workspaceName: workspace, planType: plan),
            observedAtUnix: observed
        )
    }

    /// Trimmed, non-empty, bounded and free of control characters.
    static func cleaned(_ value: String, max: Int) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= max,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return trimmed
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded() == double, abs(double) < 9e15 else { return nil }
        return number.int64Value
    }
}
