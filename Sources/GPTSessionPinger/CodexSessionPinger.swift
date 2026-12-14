import AppKit
import Foundation
import TrackerDesignSystem
import UserNotifications

private actor CodexWakeScheduleCoordinator {
    private var latestGeneration = 0

    func synchronize(
        generation: Int,
        enabled: Bool,
        slots: [CodexSessionPinger.ScheduleSlot]
    ) throws -> CodexWakeScheduleSummary? {
        guard generation >= latestGeneration else { return nil }
        latestGeneration = generation
        return try CodexWakeSupport.syncSchedule(enabled: enabled, slots: slots)
    }
}

/// A combined-app-only scheduler for a light Codex prompt. Its state is kept
/// separate from the normal ChatGPT pinger so each service always reuses its
/// own dedicated conversation.
@MainActor
final class CodexSessionPinger: ObservableObject {
    enum CountdownFocus: String, CaseIterable, Identifiable {
        case nextPossible
        case scheduled

        var id: String { rawValue }
        var label: String { self == .nextPossible ? "Next possible" : "Scheduled" }
    }

    struct ScheduleSlot: Codable, Hashable, Identifiable {
        var hour: Int
        var minute: Int

        var id: String { "\(hour)-\(minute)" }
        var dateComponents: DateComponents { DateComponents(hour: hour, minute: minute) }
    }

    struct Preferences: Equatable {
        var enabled: Bool = true
        var model: String = ChatGPTModelCatalog.lowestUsageWorkModelSlug
        var reasoningEffort: String = "min"
        var message: String = "Say 1"
        var slots: [ScheduleSlot] = [5, 10, 15, 20].map { ScheduleSlot(hour: $0, minute: 0) }
        var notifyOnFailure: Bool = true
        var notifyOnSuccess: Bool = true
        var notifySessionAvailable: Bool = true
        var notifySessionStarted: Bool = true
        var showNextPossibleCountdown: Bool = true
        var showScheduledCountdown: Bool = true
        var countdownFocus: CountdownFocus = .nextPossible
        var autoStartAvailableSessions: Bool = false
        var enableScheduledWake: Bool = false
    }

    var preferences: Preferences {
        Preferences(
            enabled: enabled,
            model: model,
            reasoningEffort: reasoningEffort,
            message: message,
            slots: slots,
            notifyOnFailure: notifyOnFailure,
            notifyOnSuccess: notifyOnSuccess,
            notifySessionAvailable: notifySessionAvailable,
            notifySessionStarted: notifySessionStarted,
            showNextPossibleCountdown: showNextPossibleCountdown,
            showScheduledCountdown: showScheduledCountdown,
            countdownFocus: countdownFocus,
            autoStartAvailableSessions: autoStartAvailableSessions,
            enableScheduledWake: enableScheduledWake
        )
    }

    func applyPreferences(_ values: Preferences) {
        guard Self.validationMessage(for: values.slots) == nil else { return }
        enabled = values.enabled
        model = values.model
        reasoningEffort = values.reasoningEffort
        let trimmedMessage = values.message.trimmingCharacters(in: .whitespacesAndNewlines)
        message = trimmedMessage.isEmpty ? "Say 1" : trimmedMessage
        slots = values.slots
        notifyOnFailure = values.notifyOnFailure
        notifyOnSuccess = values.notifyOnSuccess
        notifySessionAvailable = values.notifySessionAvailable
        notifySessionStarted = values.notifySessionStarted
        showNextPossibleCountdown = values.showNextPossibleCountdown
        showScheduledCountdown = values.showScheduledCountdown
        countdownFocus = values.countdownFocus
        autoStartAvailableSessions = values.autoStartAvailableSessions
        enableScheduledWake = values.enableScheduledWake
        reschedule()
    }

    struct PingRecord: Codable, Identifiable, Equatable {
        let id: UUID
        let date: Date
        let success: Bool
        let summary: String
        let model: String?
        let conversationID: String?
        /// Neutral quiet-skip marker (confirmed quota exhaustion on
        /// a scheduled slot): neither a successful nor a failed
        /// Optional so pre-existing history JSON without the
        /// key still decodes; counters exclude skipped records.
        let skipped: Bool?

        var isSkipped: Bool { skipped ?? false }
    }

    /// Pre-send decision for one scheduled attempt, supplied by the
    /// injected planner (production: nil provider = existing gates).
    enum ScheduledDecision: Equatable {
        /// Send exactly this model/effort (effort nil = no-knob model).
        case send(model: String, effort: String?)
        /// Fresh quota exhausted: quiet skip, no failure alert.
        case skipQuotaExhausted
        /// No safe target: flows through the existing failure record
        /// and alert preference, never a silent substitution.
        case cannotSend(String)
    }

    /// Result of one (fixture) ping delivery, mirroring the fields
    /// the production send path consumes from `ChatGPTClient`.
    struct FixtureSendOutcome {
        var confirmedModel: String?
        var confirmedEffort: String?
        var conversationID: String
        var parentMessageID: String
    }

    typealias PlanPingSender = @MainActor (_ message: String) async throws -> SIWCResponsesOutcome

    typealias ScheduledDecisionProvider = (_ usage: GPTUsage?, _ preferences: Preferences) async -> ScheduledDecision
    typealias FixturePingSender = (_ model: String, _ effort: String, _ message: String, _ conversationID: String, _ parentMessageID: String) async throws -> FixtureSendOutcome
    /// Test-only substitute for the legacy web-session sender. Production
    /// leaves this nil and continues through ChatGPTWebSession/ChatGPTClient.
    typealias LegacyPingSender = @MainActor (_ model: String, _ effort: String, _ message: String, _ conversationID: String, _ parentMessageID: String) async throws -> ChatGPTPingOutcome
    typealias PingNotificationHandler = (_ identifier: String, _ title: String, _ body: String) -> Void

    private enum Keys {
        static let enabled = "codexSessionPingerEnabled"
        static let enabledPreferenceConfirmed = "codexSessionPingerEnabledPreferenceConfirmed"
        static let model = "codexSessionPingerModel"
        static let reasoningEffort = "codexSessionPingerReasoningEffort"
        static let message = "codexSessionPingerMessage"
        static let conversationID = "codexSessionPingerConversationID"

        static let parentMessageID = "codexSessionPingerParentMessageID"
        static let firstPingPending = "codexSessionPingerFirstPingPending"
        static let slots = "codexSessionPingerScheduleSlots"
        static let lastResult = "codexSessionPingerLastResult"
        static let lastSuccess = "codexSessionPingerLastSuccess"
        static let notifyOnFailure = "codexSessionPingerNotifyOnFailure"
        static let notifyOnSuccess = "codexSessionPingerNotifyOnSuccess"
        static let notifySessionAvailable = "codexSessionPingerNotifySessionAvailable"
        static let notifySessionStarted = "codexSessionPingerNotifySessionStarted"
        static let showNextPossibleCountdown = "codexSessionPingerShowNextPossibleCountdown"
        static let showScheduledCountdown = "codexSessionPingerShowScheduledCountdown"
        static let countdownFocus = "codexSessionPingerCountdownFocus"
        static let autoStartAvailableSessions = "codexSessionPingerAutoStartAvailableSessions"
        static let history = "codexSessionPingerHistory"
        static let autoStartRetryAfter = "codexSessionPingerAutoStartRetryAfter"
        static let confirmedModelRecordingVersion = "codexSessionPingerConfirmedModelRecordingVersion"
        static let enableScheduledWake = "codexSessionPingerEnableScheduledWake"
        static let workComposerMigrationVersion = "codexSessionPingerWorkComposerMigrationVersion"
    }

    nonisolated private static let appServerCandidateBundleIdentifier =
        "com.proxsyi.sessiontracker.appserver-candidate"

    nonisolated static func defaultsSuiteName(for bundleIdentifier: String?) -> String? {
        if bundleIdentifier == "com.proxsyi.sessiontracker" { return nil }
        if bundleIdentifier == appServerCandidateBundleIdentifier {
            return "\(appServerCandidateBundleIdentifier).codex"
        }
        return "com.proxsyi.sessiontracker"
    }

    private static let defaultDefaults: UserDefaults = {
        guard let suiteName = defaultsSuiteName(for: Bundle.main.bundleIdentifier) else {
            return .standard
        }
        return UserDefaults(suiteName: suiteName) ?? .standard
    }()
    private static let minimumSpacing: TimeInterval = 5 * 60 * 60
    private static let autoStartFailureCooldown: TimeInterval = 30 * 60

    @Published var enabled: Bool { didSet { defaults.set(true, forKey: Keys.enabledPreferenceConfirmed); save(); reschedule() } }
    @Published var model: String { didSet { save() } }
    @Published var reasoningEffort: String { didSet { save() } }
    @Published var message: String { didSet { save() } }
    @Published private(set) var conversationID: String { didSet { save() } }

    @Published var parentMessageID: String { didSet { save() } }
    @Published var slots: [ScheduleSlot] { didSet { save(); reschedule() } }
    @Published var notifyOnFailure: Bool { didSet { save() } }
    @Published var notifyOnSuccess: Bool { didSet { save() } }
    @Published var notifySessionAvailable: Bool { didSet { save() } }
    @Published var notifySessionStarted: Bool { didSet { save() } }
    @Published var showNextPossibleCountdown: Bool { didSet { save() } }
    @Published var showScheduledCountdown: Bool { didSet { save() } }
    @Published var countdownFocus: CountdownFocus { didSet { save() } }
    @Published var autoStartAvailableSessions: Bool { didSet { save(); startAvailableSessionIfNeeded() } }
    @Published var enableScheduledWake: Bool { didSet { save(); synchronizeWakeSchedule() } }
    @Published private(set) var isPinging = false
    @Published private(set) var status: String?
    @Published private(set) var nextFireDate: Date?
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var records: [PingRecord]
    @Published private(set) var activeModel: String?
    @Published private(set) var confirmedEffort: String?
    @Published private(set) var wakeHelperInstalled = false
    @Published private(set) var isInstallingWakeSupport = false
    @Published private(set) var wakeSupportStatus = "One-time administrator installation required."
    @Published private(set) var wakeTestResult: CodexWakeTestResult?

    private let settings: SettingsStore
    private let hostAllowsPinging: Bool
    private let systemActionsAllowed: Bool
    /// Scheduled pings stay unavailable until the approved app-server sender
    /// is wired in by the production composition root. No legacy/direct sender
    /// may be used as a substitute while this is false.
    private let scheduledTransportAvailable: Bool
    private let refreshUsage: (() async -> GPTUsage?)?
    /// Offline fixture seams (nil in production — route stays off):
    /// planner decision for scheduled attempts, fixture sender, and
    /// notification sink. The dedicated chat identity, schedule,
    /// records, and alert preferences are shared with production.
    private let scheduledDecisionProvider: ScheduledDecisionProvider?
    private let fixturePingSender: FixturePingSender?
    private let legacyPingSender: LegacyPingSender?
    private let planPingSender: PlanPingSender?
    private let notificationHandler: PingNotificationHandler?
    private let scheduler = TrackerDailyScheduler()
    private var rollingFiveHourPercent: Int?
    private var rollingFiveHourReset: Date?
    private var weeklyPercent: Int?
    private var usageLimitReached = false
    private var sessionAvailability = TrackerSessionAvailabilityState()
    private var autoStartPending = false
    private var wakeSyncGeneration = 0
    private let wakeScheduleCoordinator = CodexWakeScheduleCoordinator()
    private var automaticWakeTask: Task<Void, Never>?
    private var pendingAutomaticWakePing: Date?
    private var pendingAutomaticWakeIsTest = false

    private let defaults: UserDefaults

    static func systemWakeActionsAllowed(hostAllowsPinging: Bool, systemActionsAllowed: Bool = true) -> Bool {
        hostAllowsPinging && systemActionsAllowed
    }

    init(settings: SettingsStore, hostAllowsPinging: Bool = false, defaultsOverride: UserDefaults? = nil,
         refreshUsage: (() async -> GPTUsage?)? = nil,
         scheduledDecisionProvider: ScheduledDecisionProvider? = nil,
         fixturePingSender: FixturePingSender? = nil,
         legacyPingSender: LegacyPingSender? = nil,
         planPingSender: PlanPingSender? = nil,
         notificationHandler: PingNotificationHandler? = nil,
         scheduledTransportAvailable: Bool = false,
         systemActionsAllowed: Bool = true) {
        self.defaults = defaultsOverride ?? Self.defaultDefaults
        self.settings = settings
        self.hostAllowsPinging = hostAllowsPinging
        self.systemActionsAllowed = systemActionsAllowed
        self.scheduledTransportAvailable = scheduledTransportAvailable
        self.refreshUsage = refreshUsage
        self.scheduledDecisionProvider = scheduledDecisionProvider
        self.fixturePingSender = fixturePingSender
        self.legacyPingSender = legacyPingSender
        self.planPingSender = planPingSender
        self.notificationHandler = notificationHandler
        let defaults = self.defaults
        let workComposerMigrationVersion = defaults.integer(forKey: Keys.workComposerMigrationVersion)
        let requiresWorkComposerMigration = workComposerMigrationVersion < 1
        let requiresLowestWorkSelectionMigration = workComposerMigrationVersion < 2
        let hasExplicitSchedulePreference = defaults.bool(forKey: Keys.enabledPreferenceConfirmed)
        enabled = hasExplicitSchedulePreference ? (defaults.object(forKey: Keys.enabled) as? Bool ?? false) : false
        let storedModel = defaults.string(forKey: Keys.model)
        let selectedModel = requiresLowestWorkSelectionMigration || storedModel == nil || storedModel?.hasSuffix("-wm") != true
            ? ChatGPTModelCatalog.lowestUsageWorkModelSlug
            : storedModel!
        model = selectedModel
        let storedEffort = defaults.string(forKey: Keys.reasoningEffort)
        reasoningEffort = requiresLowestWorkSelectionMigration || (storedEffort ?? "").isEmpty
            ? "min"
            : storedEffort!
        message = defaults.string(forKey: Keys.message) ?? "Say 1"
        conversationID = requiresWorkComposerMigration ? "" : (defaults.string(forKey: Keys.conversationID) ?? "")

        parentMessageID = requiresWorkComposerMigration ? "" : (defaults.string(forKey: Keys.parentMessageID) ?? "")
        if let data = defaults.data(forKey: Keys.slots),
           let decoded = try? JSONDecoder().decode([ScheduleSlot].self, from: data),
           Self.validationMessage(for: decoded) == nil {
            slots = decoded
        } else {
            slots = [5, 10, 15, 20].map { ScheduleSlot(hour: $0, minute: 0) }
        }
        status = defaults.string(forKey: Keys.lastResult)
        lastSuccess = defaults.object(forKey: Keys.lastSuccess) as? Date
        notifyOnFailure = defaults.object(forKey: Keys.notifyOnFailure) as? Bool ?? true
        notifyOnSuccess = defaults.object(forKey: Keys.notifyOnSuccess) as? Bool ?? true
        notifySessionAvailable = defaults.object(forKey: Keys.notifySessionAvailable) as? Bool ?? true
        notifySessionStarted = defaults.object(forKey: Keys.notifySessionStarted) as? Bool ?? true
        showNextPossibleCountdown = defaults.object(forKey: Keys.showNextPossibleCountdown) as? Bool ?? true
        showScheduledCountdown = defaults.object(forKey: Keys.showScheduledCountdown) as? Bool ?? true
        countdownFocus = CountdownFocus(rawValue: defaults.string(forKey: Keys.countdownFocus) ?? "") ?? .nextPossible
        autoStartAvailableSessions = defaults.bool(forKey: Keys.autoStartAvailableSessions)
        enableScheduledWake = defaults.bool(forKey: Keys.enableScheduledWake)
        if let data = defaults.data(forKey: Keys.history),
           let decoded = try? JSONDecoder().decode([PingRecord].self, from: data) {
            // No suffix(50) truncation: history may legitimately
            // hold 50 genuine attempts plus the newest neutral
            // skip; trimRecords applies the same bound on reload.
            let recent = decoded
            if defaults.integer(forKey: Keys.confirmedModelRecordingVersion) < 1 {
                records = recent.map {
                    PingRecord(id: $0.id, date: $0.date, success: $0.success, summary: $0.summary, model: nil, conversationID: $0.conversationID, skipped: $0.skipped)
                }
                trimRecords()
                defaults.set(1, forKey: Keys.confirmedModelRecordingVersion)
                if let migrated = try? JSONEncoder().encode(records) {
                    defaults.set(migrated, forKey: Keys.history)
                }
            } else {
                records = recent
                trimRecords()
            }
        } else {
            records = []
            defaults.set(1, forKey: Keys.confirmedModelRecordingVersion)
        }
        activeModel = records.last(where: { $0.success })?.model
        if requiresLowestWorkSelectionMigration {
            defaults.set(2, forKey: Keys.workComposerMigrationVersion)
            defaults.set(selectedModel, forKey: Keys.model)
            defaults.set(reasoningEffort, forKey: Keys.reasoningEffort)
        }
        if requiresWorkComposerMigration {
            defaults.removeObject(forKey: Keys.conversationID)
            defaults.removeObject(forKey: Keys.parentMessageID)
        }
        if Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) {
            if scheduledTransportAvailable {
                let installed = CodexWakeSupport.isInstalled
                wakeHelperInstalled = installed
                wakeSupportStatus = installed
                    ? "Wake support is installed."
                    : "One-time administrator installation required."
                wakeTestResult = CodexWakeSupport.lastTestResult
            } else {
                wakeSupportStatus = "Scheduled Codex wake is paused until the approved app-server transport is available."
                status = "Scheduled Codex pings are paused until the approved app-server transport is available."
            }
        } else {
            wakeSupportStatus = "Codex wake actions are disabled in this fixture-only preview."
        }
        if Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) {
            scheduler.onNextFireDateChange = { [weak self] in self?.nextFireDate = $0 }
            scheduler.onFire = { [weak self] in
                Task { @MainActor in
                    guard let self, self.enabled else { return }
                    await self.runScheduledPing()
                }
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(handleWake),
                name: NSWorkspace.didWakeNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleTimeZoneChange),
                name: NSNotification.Name.NSSystemTimeZoneDidChange,
                object: nil
            )
            reschedule()
        }
    }

    deinit {
        automaticWakeTask?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    var scheduleValidationMessage: String? { Self.validationMessage(for: slots) }

    static func validationMessage(for slots: [ScheduleSlot]) -> String? {
        TrackerScheduleRules.validationMessage(slots.map { .init(hour: $0.hour, minute: $0.minute) })
    }

    func pingNow() {
        guard hostAllowsPinging else { return }
        Task { _ = await sendPing(manual: true) }
    }

    /// Test seam: drive one scheduled attempt through the same
    /// `sendPing(manual: false)` the scheduler fires. Production
    /// scheduling (`runScheduledPing`) is unchanged.
    func sendScheduledPingForTesting() async -> Bool {
        await sendPing(manual: false)
    }

    func testConnection(preferences: Preferences? = nil) async -> String {
        guard hostAllowsPinging else { return "Codex session pinging is available only in Session Tracker." }
        guard !isPinging else { return "A Codex ping is already running." }
        _ = await sendPing(manual: true, preferences: preferences)
        return status ?? "Codex connection test finished."
    }

    func startFreshChat() {
        guard !isPinging else { return }
        defaults.removeObject(forKey: Keys.firstPingPending)
        conversationID = ""
        parentMessageID = ""
        save()
        status = planPingSender == nil
            ? "The next Codex ping will use a new dedicated chat."
            : "Plan pings are stateless Responses requests; there is no chat to reset."
    }

    var needsChatRecovery: Bool {
        guard planPingSender == nil else { return false }
        return conversationID.isEmpty && defaults.bool(forKey: Keys.firstPingPending)
    }

    func nextPossibleSessionDate(now: Date = Date(), resetDate: Date? = nil) -> Date {
        Self.nextPossibleSessionDate(
            now: now,
            rollingReset: resetDate ?? rollingFiveHourReset,
            lastSuccess: lastSuccess,
            percent: rollingFiveHourPercent
        )
    }

    static func nextPossibleSessionDate(now: Date, rollingReset: Date?, lastSuccess: Date?, percent: Int? = nil) -> Date {
        TrackerSessionTiming.nextPossibleDate(now: now, reset: rollingReset, percent: percent, lastSuccess: lastSuccess)
    }

    var successCount: Int { records.filter(\.success).count }
    /// Ping attempts only: neutral skipped records never enter the
    /// counters, so an exhausted slot leaves them unchanged.
    var totalCount: Int { records.filter { !$0.isSkipped }.count }
    var successRateText: String {
        guard totalCount > 0 else { return "No pings yet" }
        return "\(successCount)/\(totalCount) (\(Int((Double(successCount) / Double(totalCount)) * 100))%)"
    }
    var lastResultText: String { records.last?.summary ?? "—" }
    var conversationURL: URL? {
        guard planPingSender == nil, !conversationID.isEmpty else { return nil }
        return URL(string: "https://chatgpt.com/c/\(conversationID)")
    }

    func updateUsage(_ usage: GPTUsage?) {
        guard hostAllowsPinging else { return }
        guard let usage else {
            rollingFiveHourPercent = nil
            rollingFiveHourReset = nil
            weeklyPercent = nil
            usageLimitReached = false
            sessionAvailability = TrackerSessionAvailabilityState()
            return
        }
        rollingFiveHourPercent = usage.rollingFiveHourPercent
        rollingFiveHourReset = usage.rollingFiveHourResetsAt
        weeklyPercent = usage.weeklyPercent
        usageLimitReached = usage.blocksCodexPing

        if sessionAvailability.observe(percent: rollingFiveHourPercent, reset: rollingFiveHourReset), notifySessionAvailable {
            notify(
                identifier: "codex-session-available",
                title: "A new Codex session is available",
                body: "Your previous rolling 5-hour Codex window reset."
            )
        }
        startAvailableSessionIfNeeded()
    }

    func reschedule() {
        scheduler.stop()
        guard scheduledTransportAvailable else {
            nextFireDate = nil
            if Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) {
                synchronizeWakeSchedule()
            }
            return
        }
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else {
            nextFireDate = nil
            return
        }
        guard enabled, scheduleValidationMessage == nil else {
            nextFireDate = nil
            synchronizeWakeSchedule()
            return
        }
        scheduler.schedule(slots: slots.map { .init(hour: $0.hour, minute: $0.minute) })
        synchronizeWakeSchedule()
    }

    private func nextDate(after date: Date) -> Date? {
        TrackerSessionTiming.nextScheduledDate(after: date, slots: slots.map { .init(hour: $0.hour, minute: $0.minute) })
    }

    @discardableResult
    private func sendPing(manual: Bool, preferences: Preferences? = nil) async -> Bool {
        guard hostAllowsPinging else { return false }
        guard manual || scheduledTransportAvailable else {
            status = "Scheduled Codex pings are paused until the approved app-server transport is available."
            return false
        }
        guard !isPinging else { return false }
        guard manual || TrackerSessionTiming.allowsAutomaticPing(now: Date(), lastSuccess: lastSuccess) else { return false }
        isPinging = true
        defer { isPinging = false }
        if let planPingSender {
            return await sendPlanPing(
                planPingSender,
                message: manual ? (preferences?.message ?? message) : message,
                manual: manual
            )
        }
        var latestUsage: GPTUsage?
        if let refreshUsage {
            guard let usage = await refreshUsage(), Date().timeIntervalSince(usage.fetchedAt) < 60 else {
                status = "Codex usage limits could not be refreshed. Ping skipped to avoid sending while a limit may be exhausted."
                reschedule()
                return false
            }
            latestUsage = usage
            updateUsage(usage)
        }
        let requested = preferences ?? self.preferences
        if usageLimitReached && (manual || scheduledDecisionProvider == nil) {
            status = "Codex's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets."
            // Scheduled slots (including the production no-provider
            // path) record the same neutral skip as the fixture
            // decision branch; manual attempts keep the existing
            // feedback only and record nothing.
            if !manual {
                recordSkippedScheduledSlot()
            }
            reschedule()
            return false
        }
        var effectiveModel = requested.model
        var effectiveEffort = requested.reasoningEffort
        // Partial fixture wiring must never fall through to a live send.
        let hasInjectedSender = fixturePingSender != nil || legacyPingSender != nil
        let hasCompleteFixtureRoute = scheduledDecisionProvider != nil && fixturePingSender != nil && legacyPingSender == nil
        let hasIsolatedLegacyRoute = scheduledDecisionProvider == nil && fixturePingSender == nil && legacyPingSender != nil
        if (scheduledDecisionProvider != nil || hasInjectedSender) &&
            (manual || (!hasCompleteFixtureRoute && !hasIsolatedLegacyRoute)) {
            recordFailure("Codex scheduled ping fixture is not configured for this attempt.", manual: manual)
            reschedule()
            return false
        }
        if !manual, let scheduledDecisionProvider {
            // Scheduled attempts only; manual pings keep the existing
            // production path. Quiet skip records nothing and alerts
            // nobody; cannot-send flows through recordFailure below.
            switch await scheduledDecisionProvider(latestUsage, requested) {
            case .skipQuotaExhausted:
                status = "Codex's 5-hour or weekly limit is exhausted. Ping skipped until a limit resets."
                recordSkippedScheduledSlot()
                reschedule()
                return false
            case .cannotSend(let reason):
                recordFailure(reason, manual: manual)
                reschedule()
                return false
            case .send(let model, let effort):
                effectiveModel = model
                effectiveEffort = effort ?? "none"
            }
        }
        guard !needsChatRecovery else {
            recordFailure("The first ping's chat was not confirmed. Automatic creation is paused to avoid a duplicate. Check Work before choosing Start fresh chat.", manual: manual)
            reschedule()
            return false
        }
        guard settings.isConfigured || fixturePingSender != nil || legacyPingSender != nil else {
            recordFailure("Sign in to ChatGPT before sending a Codex ping.", manual: manual)
            reschedule()
            return false
        }
        let wakeActivity = systemActionsAllowed ? TrackerWakeActivity.shared.begin() : nil
        defer { if let wakeActivity { TrackerWakeActivity.shared.end(wakeActivity) } }
        status = nil
        let maxAttempts = 3
        var finalError: Error?
        for attempt in 1...maxAttempts {
            do {
                let confirmedModel: String?
                let confirmedReasoningEffort: String?
                let confirmedConversationID: String
                let confirmedParentMessageID: String
                if let fixturePingSender {
                    // Offline fixture delivery: exactly one attempt
                    // (retry loop bypassed below), same dedicated
                    // chat identity, no web session, no provider call.
                    let outcome = try await fixturePingSender(
                        effectiveModel, effectiveEffort, requested.message, conversationID, parentMessageID)
                    confirmedModel = outcome.confirmedModel
                    confirmedReasoningEffort = outcome.confirmedEffort
                    confirmedConversationID = outcome.conversationID
                    confirmedParentMessageID = outcome.parentMessageID
                    defaults.removeObject(forKey: Keys.firstPingPending)
                } else if let legacyPingSender {
                    // Offline routing test substitute. The production
                    // legacy sender remains the following nil-only path.
                    let outcome = try await legacyPingSender(
                        effectiveModel, effectiveEffort, requested.message, conversationID, parentMessageID)
                    confirmedModel = outcome.confirmedModel
                    confirmedReasoningEffort = outcome.confirmedReasoningEffort
                    confirmedConversationID = outcome.conversationID
                    confirmedParentMessageID = outcome.parentMessageID
                } else {
                    let auth = try await ChatGPTWebSession.resolve(
                        savedCredential: settings.sessionKey,
                        accountID: settings.organizationID,
                        cookieHeader: settings.effectiveCookieHeader
                    )
                    if conversationID.isEmpty {
                        // Persist before sending: a crash or uncertain first delivery
                        // must not silently create another chat on the next launch.
                        defaults.set(true, forKey: Keys.firstPingPending)
                    }
                    let outcome = try await ChatGPTClient.sendPing(
                        auth: auth,
                        cookieHeader: settings.effectiveCookieHeader,
                        model: effectiveModel,
                        modelTitle: settings.pingModelTitle(for: effectiveModel),
                        mode: .work,
                        reasoningEffort: effectiveEffort,
                        message: requested.message,
                        conversationID: conversationID,
                        parentMessageID: parentMessageID,
                        onConversationIdentified: { [weak self] id in
                            guard let self else { return }
                            self.conversationID = id
                            self.defaults.removeObject(forKey: Keys.firstPingPending)
                        }
                    )
                    confirmedModel = outcome.confirmedModel
                    confirmedReasoningEffort = outcome.confirmedReasoningEffort
                    confirmedConversationID = outcome.conversationID
                    confirmedParentMessageID = outcome.parentMessageID
                }
                conversationID = try ChatGPTConversationIdentity.validate(expected: conversationID, observed: confirmedConversationID)
                parentMessageID = confirmedParentMessageID
                lastSuccess = Date()
                defaults.removeObject(forKey: Keys.autoStartRetryAfter)
                activeModel = confirmedModel
                confirmedEffort = confirmedReasoningEffort
                let confirmation = Self.modelConfirmationText(
                    requestedModel: effectiveModel,
                    requestedEffort: effectiveEffort,
                    confirmedModel: confirmedModel,
                    confirmedEffort: confirmedReasoningEffort
                )
                status = (manual ? "Codex ping sent in its dedicated chat. " : "Scheduled Codex ping sent in its dedicated chat. ") + confirmation
                addRecord(success: true, summary: "Got reply", model: confirmedModel)
                defaults.set(lastSuccess, forKey: Keys.lastSuccess)
                save()
                if let alert = TrackerPingAlertPolicy.success(manual: manual, pingSent: notifySessionStarted, scheduledPingSent: notifyOnSuccess) {
                    notify(
                        identifier: "ping-sent",
                        title: alert == .scheduledPingSent ? "Scheduled Codex ping sent" : "Codex ping sent",
                        body: "Your dedicated Codex Work chat replied."
                    )
                }
                reschedule()
                return true
            } catch {
                finalError = error
                guard !needsChatRecovery else { break }
                // Fixture delivery is exactly one attempt, never retried.
                guard fixturePingSender == nil, attempt < maxAttempts, isRetryable(error) else { break }
                try? await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 1_000_000_000))
            }
        }

        let message = (finalError as? ChatGPTPingError)?.localizedDescription
            ?? finalError?.localizedDescription
            ?? "The Codex ping failed."
        recordFailure(message, manual: manual)
        reschedule()
        return false
    }

    private func sendPlanPing(
        _ sender: PlanPingSender,
        message: String,
        manual: Bool
    ) async -> Bool {
        status = nil
        do {
            switch try await sender(message) {
            case .quotaExhausted:
                status = "Skipped — limit reached"
                if !manual { recordSkippedScheduledSlot(useCurrentConversationID: false) }
                reschedule()
                return false
            case .completed(let model):
                guard !model.isEmpty, model.utf8.count <= 256 else {
                    throw CodexRustBridgeError.invalidOutput
                }
                lastSuccess = Date()
                defaults.removeObject(forKey: Keys.autoStartRetryAfter)
                activeModel = model
                confirmedEffort = nil
                let confirmation = Self.modelConfirmationText(
                    requestedModel: model,
                    requestedEffort: "none",
                    confirmedModel: model,
                    confirmedEffort: nil
                )
                status = (manual ? "Codex plan ping sent. " : "Scheduled Codex plan ping sent. ") + confirmation
                addRecord(success: true, summary: "Got reply", model: model, useCurrentConversationID: false)
                defaults.set(lastSuccess, forKey: Keys.lastSuccess)
                save()
                if let alert = TrackerPingAlertPolicy.success(
                    manual: manual,
                    pingSent: notifySessionStarted,
                    scheduledPingSent: notifyOnSuccess
                ) {
                    notify(
                        identifier: "ping-sent",
                        title: alert == .scheduledPingSent ? "Scheduled Codex ping sent" : "Codex ping sent",
                        body: "Your ChatGPT plan responded to a Codex ping."
                    )
                }
                reschedule()
                return true
            }
        } catch {
            recordFailure(error.localizedDescription, manual: manual, useCurrentConversationID: false)
            reschedule()
            return false
        }
    }

    /// Record one confirmed-exhausted scheduled slot as a neutral
    /// Activity entry. Shared by the production no-provider
    /// preflight branch and the fixture decision branch. No stable
    /// slot ID reaches this handler (the scheduler has already
    /// advanced `nextFireDate` when it fires), so repeated
    /// delivery of one slot records separate entries; scheduling/
    /// wake timing is unchanged and prevents duplicate fires.
    /// Counters exclude skipped records.
    private func recordSkippedScheduledSlot(useCurrentConversationID: Bool = true) {
        addRecord(
            success: false,
            summary: "Skipped — limit reached",
            model: nil,
            skipped: true,
            useCurrentConversationID: useCurrentConversationID
        )
    }

    private func recordFailure(
        _ message: String,
        manual: Bool,
        useCurrentConversationID: Bool = true
    ) {
        status = message
        addRecord(success: false, summary: message, model: nil, useCurrentConversationID: useCurrentConversationID)
        save()
        if notifyOnFailure {
            notify(
                identifier: "codex-session-ping-failure",
                title: manual ? "Codex ping failed" : "Scheduled Codex ping failed",
                body: message
            )
        }
    }

    private func startAvailableSessionIfNeeded(now: Date = Date()) {
        guard autoStartAvailableSessions,
              !isPinging,
              !autoStartPending,
              let percent = rollingFiveHourPercent,
              percent < 100 else { return }
        if let retryAfter = defaults.object(forKey: Keys.autoStartRetryAfter) as? Date,
           now < retryAfter { return }
        if enabled, let next = nextDate(after: now), next.timeIntervalSince(now) <= Self.minimumSpacing { return }
        if let lastSuccess, now.timeIntervalSince(lastSuccess) < Self.minimumSpacing { return }
        autoStartPending = true
        defaults.set(
            now.addingTimeInterval(Self.autoStartFailureCooldown),
            forKey: Keys.autoStartRetryAfter
        )
        Task { [weak self] in
            guard let self else { return }
            let succeeded = await self.sendPing(manual: false)
            if succeeded {
                self.defaults.removeObject(forKey: Keys.autoStartRetryAfter)
            } else {
                self.defaults.set(
                    Date().addingTimeInterval(Self.autoStartFailureCooldown),
                    forKey: Keys.autoStartRetryAfter
                )
            }
            self.autoStartPending = false
        }
    }

    func installWakeSupport() {
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else { return }
        guard !isInstallingWakeSupport else { return }
        isInstallingWakeSupport = true
        wakeSupportStatus = "Waiting for administrator approval…"
        Task { [weak self] in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try CodexWakeSupport.installBundledHelper()
                }.value
                guard let self else { return }
                self.wakeHelperInstalled = CodexWakeSupport.isInstalled
                self.isInstallingWakeSupport = false
                self.wakeSupportStatus = "Wake support installed. Scheduling Codex wake events…"
                self.synchronizeWakeSchedule()
            } catch {
                guard let self else { return }
                self.wakeHelperInstalled = CodexWakeSupport.isInstalled
                self.isInstallingWakeSupport = false
                self.wakeSupportStatus = error.localizedDescription
            }
        }
    }

    func refreshWakeSupportState() {
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else {
            wakeHelperInstalled = false
            wakeTestResult = nil
            wakeSupportStatus = "Codex wake actions are disabled in this fixture-only preview."
            return
        }
        wakeHelperInstalled = CodexWakeSupport.isInstalled
        wakeTestResult = CodexWakeSupport.lastTestResult
        if wakeHelperInstalled {
            synchronizeWakeSchedule()
        } else if enableScheduledWake {
            wakeSupportStatus = "Setup required in System."
        }
    }

    func testWakeSupport() {
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else { return }
        guard wakeHelperInstalled else {
            wakeSupportStatus = "Install wake support before scheduling a test."
            return
        }
        wakeSupportStatus = "Scheduling a two-minute Codex wake test…"
        Task { [weak self] in
            do {
                let date = try await Task.detached(priority: .userInitiated) {
                    try CodexWakeSupport.scheduleTestWake()
                }.value
                self?.wakeSupportStatus = "Codex wake/ping/sleep test set for \(date.formatted(date: .omitted, time: .shortened)). Close the lid while plugged in."
                self?.wakeTestResult = CodexWakeSupport.lastTestResult
            } catch {
                self?.wakeSupportStatus = error.localizedDescription
            }
        }
    }

    @objc private func handleWake() {
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else { return }
        if CodexWakeSupport.consumeSuccessfulTestWake() {
            queueAutomaticWakePing(at: Date().addingTimeInterval(15), isTest: true)
        } else if enableScheduledWake, enabled,
                  let scheduled = CodexWakeSupport.matchingScheduledPingAfterWake() {
            queueAutomaticWakePing(at: scheduled, isTest: false)
        }
        synchronizeWakeSchedule()
    }

    @objc private func handleTimeZoneChange() {
        reschedule()
    }

    private func runScheduledPing() async {
        guard enabled else { return }
        guard pendingAutomaticWakePing == nil else { return }
        if enableScheduledWake, let date = CodexWakeSupport.matchingScheduledPingAfterWake() {
            queueAutomaticWakePing(at: date, isTest: false)
            return
        }
        _ = await sendPing(manual: false)
    }

    private func queueAutomaticWakePing(at date: Date, isTest: Bool) {
        automaticWakeTask?.cancel()
        pendingAutomaticWakePing = date
        pendingAutomaticWakeIsTest = isTest
        do {
            try CodexWakeSupport.beginWakeHold()
            wakeSupportStatus = isTest
                ? "Mac woke successfully. Testing the Codex ping…"
                : "Mac woke for a scheduled Codex ping."
        } catch {
            wakeSupportStatus = error.localizedDescription
        }
        automaticWakeTask = Task { [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self, isTest || (self.enabled && self.enableScheduledWake) else { return }
            guard self.pendingAutomaticWakePing == date else { return }
            self.pendingAutomaticWakePing = nil
            defer { self.pendingAutomaticWakeIsTest = false }
            let succeeded = await self.sendPing(manual: isTest)
            guard !Task.isCancelled else { return }
            await self.returnToSleepAfterWake(testResult: isTest ? succeeded : nil)
        }
    }

    private func returnToSleepAfterWake(testResult: Bool?) async {
        wakeSupportStatus = "Codex ping finished. Waiting 30 seconds before returning to sleep."
        let observationStarted = Date()
        try? await Task.sleep(nanoseconds: UInt64(CodexWakeSupport.resleepDelay * 1_000_000_000))
        guard !Task.isCancelled, enableScheduledWake || testResult != nil else { return }
        guard await TrackerWakeActivity.shared.waitUntilIdle() else { return }
        guard !CodexWakeSupport.userWasActive(since: observationStarted) else {
            wakeSupportStatus = "Stayed awake because the Mac is being used."
            if testResult != nil {
                CodexWakeSupport.saveTestResult(
                    outcome: .failed,
                    message: "The Codex wake test was incomplete because the Mac was active before return to sleep."
                )
                wakeTestResult = CodexWakeSupport.lastTestResult
            }
            return
        }
        do {
            if let testResult {
                CodexWakeSupport.saveTestResult(
                    outcome: testResult ? .passed : .failed,
                    message: testResult
                        ? "Codex closed-lid test passed: wake, ping, and return-to-sleep request succeeded."
                        : "Codex closed-lid test failed: the Mac woke, but the ping failed."
                )
                wakeTestResult = CodexWakeSupport.lastTestResult
            }
            wakeSupportStatus = "Returning the Mac to sleep…"
            try await Task.detached(priority: .utility) {
                try CodexWakeSupport.requestSystemSleep()
            }.value
        } catch {
            wakeSupportStatus = error.localizedDescription
            if testResult != nil {
                CodexWakeSupport.saveTestResult(outcome: .failed,
                    message: "Closed-lid test failed while returning to sleep: \(error.localizedDescription)")
                wakeTestResult = CodexWakeSupport.lastTestResult
            }
        }
    }

    private func synchronizeWakeSchedule() {
        guard Self.systemWakeActionsAllowed(hostAllowsPinging: hostAllowsPinging, systemActionsAllowed: systemActionsAllowed) else { return }
        wakeSyncGeneration += 1
        let generation = wakeSyncGeneration
        let wakeEnabled = scheduledTransportAvailable && enabled && enableScheduledWake
        if !wakeEnabled && !pendingAutomaticWakeIsTest {
            automaticWakeTask?.cancel()
            automaticWakeTask = nil
            pendingAutomaticWakePing = nil
        }
        let wakeSlots = slots
        wakeHelperInstalled = CodexWakeSupport.isInstalled
        if wakeEnabled && !wakeHelperInstalled {
            wakeSupportStatus = "Enabled, but the one-time administrator installation is still required."
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let summary = try await self.wakeScheduleCoordinator.synchronize(
                    generation: generation,
                    enabled: wakeEnabled,
                    slots: wakeSlots
                ) else { return }
                guard generation == self.wakeSyncGeneration else { return }
                if wakeEnabled {
                    self.wakeSupportStatus = summary.nextWake.map {
                        "\(summary.eventCount) Codex wakes scheduled. Next: \($0.formatted(date: .abbreviated, time: .shortened))."
                    } ?? "Codex wake support is on; no future schedule is available yet."
                } else {
                    self.wakeSupportStatus = self.scheduledTransportAvailable
                        ? "Scheduled Codex wake is off."
                        : "Scheduled Codex wake is paused until the approved app-server transport is available."
                }
            } catch {
                guard generation == self.wakeSyncGeneration else { return }
                self.wakeSupportStatus = error.localizedDescription
            }
        }
    }

    private func addRecord(
        success: Bool,
        summary: String,
        model: String?,
        skipped: Bool = false,
        useCurrentConversationID: Bool = true
    ) {
        let relatedConversationID = useCurrentConversationID && !conversationID.isEmpty ? conversationID : nil
        records.append(PingRecord(
            id: UUID(),
            date: Date(),
            success: success,
            summary: summary,
            model: model,
            conversationID: relatedConversationID,
            skipped: skipped ? true : nil
        ))
        trimRecords()
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Keys.history) }
    }

    /// Bounded history: at most 50 genuine ping attempts plus the
    /// single newest neutral skip. A skip therefore stays visible
    /// as the last result even when genuine history is full, and
    /// skips never evict or displace attempts; counters exclude
    /// skips entirely.
    private func trimRecords() {
        while records.filter({ !$0.isSkipped }).count > 50 {
            if let oldest = records.firstIndex(where: { !$0.isSkipped }) {
                records.remove(at: oldest)
            }
        }
        while records.filter({ $0.isSkipped }).count > 1 {
            if let oldestSkip = records.firstIndex(where: { $0.isSkipped }) {
                records.remove(at: oldestSkip)
            }
        }
    }

    nonisolated static func modelConfirmationText(
        requestedModel: String,
        requestedEffort: String,
        confirmedModel: String?,
        confirmedEffort: String?
    ) -> String {
        guard let confirmedModel else {
            return "Requested \(TrackerModelLabels.openAI(requestedModel)) · \(TrackerModelLabels.effort(requestedEffort)); ChatGPT did not expose confirmation."
        }
        if confirmedModel != requestedModel {
            return "Requested \(TrackerModelLabels.openAI(requestedModel)); received \(TrackerModelLabels.openAI(confirmedModel))."
        }
        if requestedEffort != "none", requestedEffort != "default",
           let confirmedEffort, confirmedEffort != requestedEffort {
            return "\(TrackerModelLabels.openAI(confirmedModel)) · \(TrackerModelLabels.effort(confirmedEffort)) (requested \(TrackerModelLabels.effort(requestedEffort)))."
        }
        let effort = confirmedEffort.map { " · \(TrackerModelLabels.effort($0))" } ?? ""
        return "\(TrackerModelLabels.openAI(confirmedModel))\(effort)"
    }

    private func isRetryable(_ error: Error) -> Bool {
        if error is URLError { return true }
        guard let pingError = error as? ChatGPTPingError else { return false }
        if case .serverError(let code, _) = pingError { return code == 0 || code >= 500 }
        return false
    }

    private func notify(identifier: String, title: String, body: String) {
        if let notificationHandler {
            notificationHandler(identifier, title, body)
            return
        }
        TrackerNotifications.shared.send(provider: .codex, event: identifier, title: title, body: body)
    }

    private func save() {
        let defaults = self.defaults
        defaults.set(enabled, forKey: Keys.enabled)
        defaults.set(model, forKey: Keys.model)
        defaults.set(reasoningEffort, forKey: Keys.reasoningEffort)
        defaults.set(message, forKey: Keys.message)
        defaults.set(conversationID, forKey: Keys.conversationID)

        defaults.set(parentMessageID, forKey: Keys.parentMessageID)
        defaults.set(notifyOnFailure, forKey: Keys.notifyOnFailure)
        defaults.set(notifyOnSuccess, forKey: Keys.notifyOnSuccess)
        defaults.set(notifySessionAvailable, forKey: Keys.notifySessionAvailable)
        defaults.set(notifySessionStarted, forKey: Keys.notifySessionStarted)
        defaults.set(showNextPossibleCountdown, forKey: Keys.showNextPossibleCountdown)
        defaults.set(showScheduledCountdown, forKey: Keys.showScheduledCountdown)
        defaults.set(countdownFocus.rawValue, forKey: Keys.countdownFocus)
        defaults.set(autoStartAvailableSessions, forKey: Keys.autoStartAvailableSessions)
        defaults.set(enableScheduledWake, forKey: Keys.enableScheduledWake)
        defaults.set(status, forKey: Keys.lastResult)
        if let data = try? JSONEncoder().encode(slots) { defaults.set(data, forKey: Keys.slots) }
    }
}
