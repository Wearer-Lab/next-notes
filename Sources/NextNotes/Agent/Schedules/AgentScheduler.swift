import AppKit
import CoreGraphics
import Foundation
import Observation

/// What the scheduler reads from Settings, snapshotted per pass so a self-test can fix it.
struct ScheduleSettingsSnapshot: Sendable {
    enum Speech: String, Sendable {
        case whenPresent
        case never
    }

    var enabled: Bool
    var quietStart: ScheduleLocalTime?
    var quietEnd: ScheduleLocalTime?
    var speech: Speech

    /// `Settings.agentSchedulesEnabled`, read from defaults for callers off the main actor.
    nonisolated static var defaultsEnabled: Bool {
        UserDefaults.standard.object(forKey: "agentSchedulesEnabled") as? Bool ?? true
    }

    @MainActor
    static func fromSettings() -> ScheduleSettingsSnapshot {
        let settings = Settings.shared
        return ScheduleSettingsSnapshot(
            enabled: settings.agentSchedulesEnabled,
            quietStart: ScheduleLocalTime.parse(settings.agentQuietHoursStart),
            quietEnd: ScheduleLocalTime.parse(settings.agentQuietHoursEnd),
            speech: Speech(rawValue: settings.agentRoutineSpeech) ?? .whenPresent
        )
    }

    /// Whether `date` falls inside quiet hours, read in `zone`. A window that crosses
    /// midnight (21:00–08:00) is the normal case. Equal ends mean no quiet hours.
    func isQuiet(_ date: Date, zone: TimeZone = .current) -> Bool {
        guard let start = quietStart, let end = quietEnd, start != end else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let now = ScheduleLocalTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
        return start < end ? (start <= now && now < end) : (now >= start || now < end)
    }

    /// The first moment after `date` that quiet hours end.
    func quietEnd(after date: Date, zone: TimeZone = .current) -> Date {
        guard let end = quietEnd else { return date }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.nextDate(
            after: date,
            matching: DateComponents(hour: end.hour, minute: end.minute, second: 0),
            matchingPolicy: .nextTime
        ) ?? date.addingTimeInterval(3_600)
    }
}

/// The presence rule's inputs. Speaking first needs all of: the user touched the keyboard
/// or mouse in the last two minutes, no meeting is recording, no dictation is open, no call
/// is active, and the Agent is not already talking or listening.
@MainActor
protocol ScheduleEnvironment: AnyObject {
    var isUserPresent: Bool { get }
    var isRecording: Bool { get }
    /// Dictation holds the microphone: a spoken reminder would be typed into the document.
    var isDictating: Bool { get }
    var isCallActive: Bool { get }
    var isAgentBusy: Bool { get }
}

/// One reminder on its way to the user.
struct ScheduleDelivery: Sendable, Equatable {
    let scheduleID: UUID
    let title: String
    let body: String
    let missed: Bool
    let speak: Bool
    /// What is said, when `speak`.
    let spoken: String
    /// A routine's result is titled with the routine; a reminder says "Reminder".
    var kind: AgentSchedule.Kind = .reminder
}

@MainActor
protocol ScheduleDelivering: AnyObject {
    func deliver(_ delivery: ScheduleDelivery) async throws
    /// One notification about a schedule that keeps failing, or turned itself off.
    func notifyProblem(scheduleID: UUID, title: String, body: String)
    /// A routine prepared writes it did not run: one `agentRoutineApproval` notification
    /// each, with Review and Approve.
    func notifyDrafts(_ drafts: [RoutineDraft], scheduleTitle: String)
    func openSchedules()
    func speak(_ text: String)
}

enum ScheduleError: LocalizedError, Equatable {
    case notFound(String)
    case ambiguous(String)
    case invalid(String)
    case notAvailable(String)
    case couldNotSave

    var errorDescription: String? {
        switch self {
        case .notFound(let what): "No reminder matches \(what). Call schedule.list for the ids."
        case .ambiguous(let what): "More than one reminder matches \(what). Use the id from schedule.list."
        case .invalid(let reason): reason
        case .notAvailable(let reason): reason
        case .couldNotSave: "The reminder could not be saved; nothing was changed."
        }
    }
}

/// The fields a `schedule.update` may change: only what the user confirms. Nothing the
/// scheduler owns is expressible here.
struct ScheduleEdit: Sendable {
    var title: String?
    var prompt: String?
    var when: ScheduleWhen?
    /// `.some(nil)` clears the end date.
    var endsAt: Date??
    var delivery: AgentSchedule.Delivery?
    /// A routine's or trigger's model: auto, local or cloud. From the Routines view's editor.
    var model: AgentSchedule.ModelChoice?
    /// A trigger's event, lead time or filter.
    var trigger: ScheduleTrigger?
}

/// Runs reminders on time, shaped exactly like `MeetingScheduler`.
///
/// A thirty-second loop plus a pass on wake, and `runOnce(now:)` is the whole decision — it
/// rebuilds from `agent-schedules.json` every time, and is what `--selftest-schedule` drives
/// with a fake clock. The rules, in the order a pass applies them:
///
/// - **Claim, then dispatch.** `nextRunAt` advances and is saved before the delivery starts,
///   so a crash mid-delivery cannot fire the same slot twice. A delivery found `started` on
///   launch is recorded as interrupted once and never replayed.
/// - **Grace.** A slot found late within `min(max(interval / 2, 2 min), 2 h)` is delivered,
///   late. Beyond it a recurring schedule's backlog collapses into **one** catch-up, and a
///   one-shot is delivered as *Missed: …* — never silently dropped.
/// - **Every skipped slot is logged with a reason** in `agent-schedule-runs.jsonl`.
/// - **`endsAt` is enforced here**, not by a job meant to clean up other jobs.
/// - **Quiet hours defer delivery**, and a deferred delivery goes out when they end. A
///   reminder or routine whose own time is inside quiet hours was set for then on purpose and is not held.
/// - **Failures escalate.** Retry after 1, 5, 15, then 60 minutes; one notification at 3
///   consecutive failures; at 10 the schedule turns itself off and says so.
///
/// Routines (R2) run here too, one at a time — there is one Metal GPU — through
/// `ScheduledRunner`: quiet hours hold a late result whose slot was outside them, not the run;
/// a routine deliberately set inside quiet hours delivers then. A skipped slot
/// ("local model busy") is retried a minute later while still within grace; a failed run
/// escalates exactly like a failed reminder.
///
/// Triggers (R3) have no slot. `AgentTriggerEvents` publishes notes-ready, meeting-starting
/// and call-started occurrences; `handleTriggerEvents` claims each one per trigger — the key is
/// saved before the run starts, so an event published again, or a relaunch, never runs it
/// twice — and runs it through the same routine path: the same authority, budget, silence,
/// quiet hours, drafts and failure escalation. A skipped or failed trigger run is retried only
/// while its event is still worth acting on (`triggerDeadline`).
@MainActor
@Observable
final class AgentScheduler {
    static let shared = AgentScheduler(
        store: .shared,
        system: ScheduleNotifications.shared,
        deliverer: LiveScheduleDelivery(),
        environment: LiveScheduleEnvironment(),
        settings: { .fromSettings() },
        runner: ScheduledRunner(
            store: .shared,
            environment: LiveScheduledRunEnvironment(),
            tools: LiveScheduledToolRunner(),
            recorder: LiveScheduledRunRecorder(),
            // PL-11: a catch-up's text is the result; the same words are rendered with one
            // voice into the Library after it is handed back, and the file is linked to the
            // run's task when it lands. Every other routine's answer passes through unchanged.
            answerTransform: CatchUpTemplate.resultTransform(
                renderer: .live(), attach: { AgentTaskManager.shared.foldArtifacts(taskID: $0) }))
    )

    static let tickInterval: TimeInterval = 30
    /// A registration with macOS is withdrawn this close to its slot, and the running app
    /// delivers the reminder itself. Longer than a tick, so a pass always lands in between.
    static let systemHandoverLead: TimeInterval = 45
    static let retryBackoff: [TimeInterval] = [60, 5 * 60, 15 * 60, 60 * 60]
    static let failureNotifyThreshold = 3
    static let failureDisableThreshold = 10
    static let snoozeInterval: TimeInterval = 10 * 60
    /// A routine skipped for a busy model tries again this much later, while within grace.
    static let skipRetryInterval: TimeInterval = 60
    static let skipRetryReason = "skipped"
    /// A meeting-starting trigger found this long after the start still runs; later, it is
    /// recorded as skipped once.
    nonisolated static let meetingStartingGrace: TimeInterval = 5 * 60
    /// How long a trigger's skipped or failed run is retried for its event.
    nonisolated static let notesReadyRetryWindow: TimeInterval = 2 * 60 * 60
    nonisolated static let callStartedRetryWindow: TimeInterval = 10 * 60
    /// A catch-up for a return is for the minutes after the person sat down.
    nonisolated static let returnedRetryWindow: TimeInterval = 30 * 60

    let store: ScheduleStore
    let system: ReminderSystemRegistering
    let deliverer: ScheduleDelivering
    let environment: ScheduleEnvironment
    let settingsProvider: @MainActor () -> ScheduleSettingsSnapshot
    let zoneProvider: () -> TimeZone
    let runner: (any ScheduledRunning)?
    let events: AgentTriggerEvents
    private weak var heartbeatTaskManager: AgentTaskManager?
    var eventSubscription: UUID?

    var tick: Task<Void, Never>?
    /// Passes run one at a time: the loop, a wake, and a macOS reminder firing in the
    /// foreground can all ask for one at once.
    var passChain: Task<Void, Never>?
    var pendingPasses = 0
    /// Metadata-only diagnostic of the SAME retained pass owner. No new registry.
    var pendingPassesForTesting: Int? {
        guard AppRuntimeEnvironment.isSelfTestActive,
              store.directory.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/") else { return nil }
        return pendingPasses
    }
    var wakeObserver: NSObjectProtocol?
    /// The presence signal's memory (PL-11): when the person was last at the Mac, so a return
    /// after a weekend or a long time away can be published once. In memory only.
    var absence = AbsenceDetector()
    /// When the previous pass ran. Nil before the first pass after launch — which is how a
    /// backlog is attributed to "Next Notes wasn't running" rather than to sleep.
    var lastPassAt: Date?
    /// When a pass first found reminders switched off, if they still are.
    var turnedOffAt: Date?
    var lastDeliveredText: [UUID: String] = [:]

    init(
        store: ScheduleStore,
        system: ReminderSystemRegistering,
        deliverer: ScheduleDelivering,
        environment: ScheduleEnvironment,
        settings: @escaping @MainActor () -> ScheduleSettingsSnapshot,
        timeZone: @escaping () -> TimeZone = { .current },
        runner: (any ScheduledRunning)? = nil,
        events: AgentTriggerEvents = .shared,
        heartbeatTaskManager: AgentTaskManager? = nil
    ) {
        self.runner = runner
        self.events = events
        self.heartbeatTaskManager = heartbeatTaskManager
        self.store = store
        self.system = system
        self.deliverer = deliverer
        self.environment = environment
        settingsProvider = settings
        zoneProvider = timeZone
    }

    // MARK: - Lifecycle

    /// Called after `AgentService.start`. Reconciles with macOS first, then loops.
    func start() {
        guard tick == nil else { return }
        Notifications.shared.observe { [weak self] action in
            self?.handle(action)
        }
        listenForTriggerEvents()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in AgentScheduler.shared.requestPass() }
        }
        tick = Task { @MainActor [weak self] in
            await self?.enqueue { await self?.reconcile(now: Date()) }
            while !Task.isCancelled {
                guard let self else { return }
                await self.runTick(now: Date())
                let sleep = self.secondsUntilNextPass(now: Date())
                try? await Task.sleep(for: .seconds(sleep))
            }
        }
        Log.app.info("agent scheduler running")
    }

    func stop() {
        tick?.cancel()
        tick = nil
        passChain?.cancel()
        if let eventSubscription { events.unsubscribe(eventSubscription) }
        eventSubscription = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
    }

    /// A pass now, queued behind any pass already running.
    func requestPass() {
        Task { @MainActor in await serialPass(now: Date()) }
    }

    /// macOS presented a registered reminder while the app was running. The banner was
    /// suppressed; this delivers it through the scheduler instead.
    func systemReminderFired(identifier: String) async {
        if let id = ScheduleNotifications.scheduleID(fromSystemIdentifier: identifier),
           var schedule = store.schedule(id: id) {
            schedule.systemRegisteredSlot = nil
            store.save(schedule)
        }
        await serialPass(now: Date())
    }

    /// The EXISTING scheduler loop iteration. Reminder-off still runs this loop;
    /// no new timer or widened lifecycle is introduced. Observation follows delivery.
    func runTick(now: Date) async {
        // The shared loop must keep observing existing workers while a routine
        // awaits its model/tools. A tick never queues behind an already-owned pass.
        // Explicit Run now and edits keep the existing serialized await below.
        if pendingPasses == 0 {
            _ = makeSerializedWork { [weak self] () async throws -> Bool in
                await self?.runOnce(now: now)
                return true
            }
        }
        guard !Task.isCancelled,
              let manager = heartbeatTaskManager
                ?? (!AppRuntimeEnvironment.isSelfTestActive ? AgentTaskManager.sharedIfLoaded : nil) else { return }
        await manager.monitorTaskHeartbeats(now: now)
    }

    func serialPass(now: Date) async {
        await enqueue { [weak self] in await self?.runOnce(now: now) }
    }

    /// Runs `body` after every pass or edit already queued. Passes await macOS between reading
    /// a schedule and saving it, so a tool or Settings edit made in that window would be
    /// overwritten — or a deleted reminder re-inserted — if it did not wait its turn.
    func makeSerializedWork<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) -> Task<T, Error> {
        let preceding = passChain
        pendingPasses += 1
        let work = Task { @MainActor () async throws -> T in
            defer {
                pendingPasses -= 1
                if pendingPasses == 0 { passChain = nil }
            }
            return try await withTaskCancellationHandler {
                await preceding?.value
                try Task.checkCancellation()
                return try await body()
            } onCancel: { preceding?.cancel() }
        }
        // SAME existing retained slot owns and joins the SAME actual operation.
        // Cancelling its wrapper must propagate to its owned body, not merely its await.
        passChain = Task { @MainActor in
            await withTaskCancellationHandler {
                _ = try? await work.value
            } onCancel: { work.cancel() }
        }
        return work
    }

    func serialized<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        try await makeSerializedWork(body).value
    }

    func enqueue(_ body: @escaping @MainActor () async -> Void) async {
        _ = try? await serialized { () async throws -> Bool in
            await body()
            return true
        }
    }

    /// Up to a tick, but no later than the next due slot, pending delivery, or the moment a
    /// macOS registration must be handed over — so the hand-off never rides on a late tick.
    func secondsUntilNextPass(now: Date) -> Double {
        let upcoming = store.schedules.flatMap {
            [$0.nextRunAt, $0.systemRegisteredSlot.map { $0.addingTimeInterval(-Self.systemHandoverLead + 1) }]
                + $0.pendingDeliveries.map { Optional($0.notBefore) }
        }.compactMap { $0 }
        guard let soonest = upcoming.filter({ $0 > now }).min() else { return Self.tickInterval }
        return max(1, min(Self.tickInterval, soonest.timeIntervalSince(now) + 0.5))
    }

    // MARK: - Launch reconciliation

    /// Once at launch, before the first pass: interrupted deliveries, and what macOS did
    /// while the app was closed.
    func reconcile(now: Date) async {
        store.reload()
        let pending = await system.pendingScheduleIDs()
        let authorized = await system.isAuthorized()
        for original in store.schedules {
            var schedule = original
            if schedule.lastRun?.outcome == .started {
                let detail = schedule.kind == .reminder
                    ? "Next Notes quit while this reminder was being delivered; it was not repeated."
                    : "Next Notes quit while this \(schedule.kind.rawValue) was running; it was not repeated."
                record(&schedule, slot: nil, at: now, outcome: .interrupted, detail: detail)
            }
            guard schedule.kind == .reminder else {
                if schedule != original { store.save(schedule) }
                continue
            }
            if let slot = schedule.nextRunAt, slot <= now,
               schedule.systemRegisteredSlot == slot, authorized, !pending.contains(schedule.id) {
                // Registered, past, and no longer pending: macOS showed it.
                record(&schedule, slot: slot, at: now, outcome: .deliveredBySystem,
                       detail: "macOS delivered this while Next Notes was closed.")
                schedule.systemRegisteredSlot = nil
                let next = schedule.when.flatMap(RecurrenceRule.init).flatMap { $0.next(after: slot) }
                schedule.nextRunAt = bounded(next, by: schedule.endsAt)
                if schedule.nextRunAt == nil, schedule.isOneShot { schedule.enabled = false }
            } else if schedule.systemRegisteredSlot != nil, !pending.contains(schedule.id) {
                // Registered but gone and not delivered by macOS (no authorization, or
                // withdrawn): forget the registration so the next pass decides.
                schedule.systemRegisteredSlot = nil
            }
            if schedule != original { store.save(schedule) }
        }
        // Registrations for schedules that no longer exist.
        let known = Set(store.schedules.map(\.id))
        for id in pending where !known.contains(id) {
            system.withdraw(scheduleID: id)
        }
    }

    // MARK: - The pass

    /// One pass. Separated from the loop so the self-test can run it directly.
    func runOnce(now: Date) async {
        let settings = settingsProvider()
        observePresence(now: now, settings: settings)
        store.reload()
        guard settings.enabled else {
            if turnedOffAt == nil { turnedOffAt = now }
            // Off means off even with the app closed: nothing stays registered with macOS.
            for original in store.schedules where original.systemRegisteredSlot != nil {
                var schedule = original
                system.withdraw(scheduleID: schedule.id)
                schedule.systemRegisteredSlot = nil
                store.save(schedule)
            }
            lastPassAt = now
            return
        }

        for id in store.schedules.map(\.id) {
            guard !Task.isCancelled else { return }
            guard let schedule = store.schedule(id: id) else { continue }
            await process(schedule, now: now, settings: settings)
            guard !Task.isCancelled else { return }
        }
        lastPassAt = now
        turnedOffAt = nil
    }

    /// Samples the presence signal this scheduler already reads for the speech rule. A return
    /// after time away is published as one trigger event; nothing is published into a call, a
    /// recording, a dictation, an agent turn or quiet hours (the detector holds it briefly).
    func observePresence(now: Date, settings: ScheduleSettingsSnapshot) {
        let blocked = environment.isRecording || environment.isDictating || environment.isCallActive
            || environment.isAgentBusy || settings.isQuiet(now, zone: zoneProvider())
        if let occurrence = absence.observe(now: now, present: environment.isUserPresent, blocked: blocked) {
            events.returned(occurrence)
        }
    }

    func process(_ original: AgentSchedule, now: Date, settings: ScheduleSettingsSnapshot) async {
        guard original.kind != .trigger else {
            await processTrigger(original, now: now, settings: settings)
            return
        }
        var schedule = original
        // A snooze the user pressed still goes out on a paused reminder; nothing else does.
        let snoozed = schedule.pendingDelivery?.reason == Self.snoozeReason
        guard schedule.enabled || snoozed, let when = schedule.when, let rule = RecurrenceRule(when) else {
            if schedule.systemRegisteredSlot != nil {
                system.withdraw(scheduleID: schedule.id)
                schedule.systemRegisteredSlot = nil
                store.save(schedule)
            }
            return
        }

        // 1. A delivery held back earlier.
        if let pending = schedule.pendingDelivery, pending.notBefore <= now {
            // Quiet hours hold what would be shown — a reminder, or a routine's finished
            // result — never a routine's retry, which only runs.
            let holdsDelivery = schedule.kind == .reminder || pending.text != nil
            if schedule.kind == .routine, schedule.isCatchUp, pending.reason != Self.snoozeReason,
               recentCatchUp(excluding: schedule.id, now: now) != nil {
                schedule.pendingDelivery = nil
                record(&schedule, slot: pending.slot, at: now, outcome: .skipped,
                       detail: "Skipped — you were caught up a little while ago.", skippedSlots: 1)
            } else if settings.isQuiet(now, zone: zoneProvider()), pending.reason != Self.snoozeReason, holdsDelivery {
                schedule.pendingDelivery?.notBefore = settings.quietEnd(after: now, zone: zoneProvider())
                store.save(schedule)
            } else {
                schedule.pendingDelivery = nil
                schedule.lastRun = ScheduleRunSummary(at: now, outcome: .started, detail: "Delivering")
                guard store.save(schedule) else { return }
                await dispatch(&schedule, slot: pending.slot, missed: pending.missed, now: now, settings: settings,
                               heldText: pending.text, ignoreQuiet: pending.reason == Self.snoozeReason)
                guard !Task.isCancelled else { return }
            }
        }

        // 2. A due slot.
        if schedule.enabled, let due = schedule.nextRunAt, due <= now {
            await claimAndDeliver(&schedule, due: due, rule: rule, now: now, settings: settings)
            guard !Task.isCancelled else { return }
        }

        // 3. The end date: passed, or no slot left before it.
        if let ends = schedule.endsAt, schedule.enabled, schedule.pendingDelivery == nil,
           ends <= now || (schedule.nextRunAt == nil && !schedule.isOneShot) {
            let endText = Self.stamp(ends, zone: rule.calendar.timeZone)
            schedule.enabled = false
            schedule.nextRunAt = nil
            record(&schedule, slot: nil, at: now, outcome: .ended,
                   detail: ends <= now
                       ? "Its end date (\(endText)) passed, so it turned itself off."
                       : "No time is left before its end date (\(endText)), so it turned itself off.")
        }
        // A finished one-shot has nothing left to do.
        if schedule.isOneShot, schedule.nextRunAt == nil, schedule.pendingDelivery == nil, schedule.enabled {
            schedule.enabled = false
        }

        await syncSystemRegistration(&schedule, now: now, settings: settings)
        if schedule != original { store.save(schedule) }
    }

    func claimAndDeliver(
        _ schedule: inout AgentSchedule,
        due: Date,
        rule: RecurrenceRule,
        now: Date,
        settings: ScheduleSettingsSnapshot
    ) async {
        let horizon = min(now, schedule.endsAt ?? now)
        let slots = [due] + rule.occurrences(after: due, through: horizon)
        let deliveredSlot = slots[slots.count - 1]
        // A routine's catch-up is one run of its work, not a *Missed* notice.
        let missed = schedule.kind == .reminder && now.timeIntervalSince(deliveredSlot) > rule.grace

        // The hand-off pass was missed (the Mac slept, or App Nap held the timer) and macOS
        // already showed its registered banner: record that, advance, and do not show a copy.
        if schedule.systemRegisteredSlot == due,
           !(await system.pendingScheduleIDs()).contains(schedule.id),
           await system.isAuthorized() {
            record(&schedule, slot: due, at: now, outcome: .deliveredBySystem,
                   detail: "macOS delivered this before Next Notes took it over.")
            schedule.systemRegisteredSlot = nil
            schedule.nextRunAt = bounded(rule.next(after: max(now, due)), by: schedule.endsAt)
            store.save(schedule)
            return
        }

        // Claim: advance and save before anything is delivered.
        schedule.nextRunAt = bounded(rule.next(after: now), by: schedule.endsAt)
        if schedule.kind == .routine, schedule.isCatchUp, recentCatchUp(excluding: schedule.id, now: now) != nil {
            record(&schedule, slot: deliveredSlot, at: now, outcome: .skipped,
                   detail: "Skipped — you were caught up a little while ago.", skippedSlots: slots.count)
            store.save(schedule)
            return
        }
        schedule.lastRun = ScheduleRunSummary(at: now, outcome: .started, detail: "Delivering")
        if schedule.systemRegisteredSlot != nil {
            // The app delivers this one itself; macOS must not show it as well.
            system.withdraw(scheduleID: schedule.id)
            schedule.systemRegisteredSlot = nil
        }
        guard store.save(schedule) else {
            Log.app.error("couldn't claim a reminder slot; not delivering it this pass")
            return
        }

        let reason = skipReason(now: now)
        if slots.count > 1 {
            record(&schedule, slot: slots[0], at: now, outcome: .skipped,
                   detail: "\(slots.count - 1) earlier slot\(slots.count == 2 ? "" : "s") collapsed into one catch-up — \(reason).",
                   skippedSlots: slots.count - 1, summarize: false)
        }

        // Quiet hours hold the delivery, unless the reminder was set for this very time. A
        // routine runs regardless; `runRoutine` holds its result instead.
        let zone = zoneProvider()
        if schedule.kind == .reminder, settings.isQuiet(now, zone: zone), !settings.isQuiet(deliveredSlot, zone: zone) {
            let resume = settings.quietEnd(after: now, zone: zone)
            // A retry or snooze already held keeps its place; one held delivery at a time.
            if schedule.pendingDelivery == nil {
                schedule.pendingDelivery = SchedulePendingDelivery(
                    slot: deliveredSlot, notBefore: resume, missed: missed, reason: "quiet hours")
            }
            record(&schedule, slot: deliveredSlot, at: now, outcome: .deferred,
                   detail: "Quiet hours — held until \(Self.stamp(resume, zone: zone)).")
            store.save(schedule)
            return
        }
        if missed {
            let shortID = schedule.shortID
            Log.app.info("reminder \(shortID, privacy: .public) found beyond grace — \(reason, privacy: .public)")
        }
        await dispatch(&schedule, slot: deliveredSlot, missed: missed, now: now, settings: settings,
                       missedReason: missed ? reason : nil)
    }

    func dispatch(
        _ schedule: inout AgentSchedule,
        slot: Date?,
        missed: Bool,
        now: Date,
        settings: ScheduleSettingsSnapshot,
        missedReason: String? = nil,
        outcome: ScheduleRunRecord.Outcome? = nil,
        heldText: String? = nil,
        ignoreQuiet: Bool = false,
        occurrence: ScheduleTriggerOccurrence? = nil
    ) async {
        if schedule.kind != .reminder {
            if let heldText {
                await deliverRoutineResult(&schedule, text: heldText, slot: slot, now: now, settings: settings,
                                           outcome: outcome ?? .completed, ignoreQuiet: ignoreQuiet)
                store.save(schedule)
            } else {
                await runRoutine(&schedule, slot: slot, now: now, settings: settings, forced: outcome,
                                 occurrence: occurrence)
            }
            return
        }
        let delivery = makeDelivery(for: schedule, slot: slot, missed: missed, now: now, settings: settings)
        do {
            try await deliverer.deliver(delivery)
            lastDeliveredText[schedule.id] = delivery.spoken
            schedule.consecutiveFailures = 0
            let result = outcome ?? (missed ? .missed : .delivered)
            var detail = delivery.body
            if let missedReason { detail += " — \(missedReason)" }
            if delivery.speak { detail += " (spoken)" }
            record(&schedule, slot: slot, at: now, outcome: result, detail: detail)
        } catch {
            fail(&schedule, slot: slot, missed: missed, now: now, error: error.localizedDescription)
        }
        store.save(schedule)
    }

    // MARK: - Routines

    /// Runs a routine through `ScheduledRunner`, delivers or holds what it found, notifies its
    /// drafts, and saves. `forced` is `.ranNow` for *Run now* and the test on creation: those
    /// are delivered at once and never escalate or retry.
    @discardableResult
    func runRoutine(
        _ schedule: inout AgentSchedule,
        slot: Date?,
        now: Date,
        settings: ScheduleSettingsSnapshot,
        forced: ScheduleRunRecord.Outcome? = nil,
        occurrence: ScheduleTriggerOccurrence? = nil
    ) async -> ScheduledRunOutcome {
        guard let runner else {
            let result = ScheduledRunOutcome(status: .failed, text: "Routines can't run in this build.")
            if forced == nil {
                fail(&schedule, slot: slot, missed: false, now: now, error: result.text)
            } else {
                record(&schedule, slot: slot, at: now, outcome: .failed, detail: result.text)
            }
            store.save(schedule)
            return result
        }
        // A trigger's run is told what happened; the stored prompt is never changed.
        var runnable = schedule
        if schedule.kind == .trigger, let trigger = schedule.trigger {
            let event = occurrence ?? .test(for: trigger, at: now)
            runnable.prompt = schedule.prompt + "\n\n" + event.context(zone: zoneProvider())
        }
        let result = await runner.run(runnable, now: now)
        // A stop preserves the already-claimed started record for reconciliation;
        // it cannot publish a cancelled result, queue retry or deliver drafts.
        guard !Task.isCancelled else {
            return ScheduledRunOutcome(status: .failed, text: "This run was stopped before its result was delivered.")
        }
        if !result.drafts.isEmpty {
            deliverer.notifyDrafts(result.drafts, scheduleTitle: schedule.title)
        }
        let draftNote = result.drafts.isEmpty ? ""
            : " \(result.drafts.count) draft\(result.drafts.count == 1 ? "" : "s") awaiting approval."
        let refusalNote = result.refusals.isEmpty ? "" : " Refused: " + result.refusals.joined(separator: " ")
        switch result.status {
        case .stopped:
            record(&schedule, slot: slot, at: now, outcome: .interrupted,
                   detail: result.text)
        case .skipped:
            let zone = schedule.when.flatMap { TimeZone(identifier: $0.timeZone) } ?? zoneProvider()
            let retryAt = now.addingTimeInterval(Self.skipRetryInterval)
            if forced == nil, schedule.enabled, let occurrence, retryAt <= Self.triggerDeadline(for: occurrence) {
                // Queued beside anything another event left held: each event keeps its retry.
                schedule.pendingDeliveries.append(SchedulePendingDelivery(
                    slot: nil, notBefore: retryAt, missed: false, reason: Self.skipRetryReason, occurrence: occurrence))
                record(&schedule, slot: nil, at: now, outcome: .skipped,
                       detail: "Skipped — \(result.text). Trying again at \(Self.stamp(retryAt, zone: zone)).",
                       skippedSlots: 1)
            } else if forced == nil, schedule.enabled, let slot, let rule = schedule.when.flatMap(RecurrenceRule.init),
               retryAt <= slot.addingTimeInterval(rule.grace) {
                schedule.pendingDelivery = SchedulePendingDelivery(
                    slot: slot, notBefore: retryAt, missed: false, reason: Self.skipRetryReason)
                record(&schedule, slot: slot, at: now, outcome: .skipped,
                       detail: "Skipped — \(result.text). Trying again at \(Self.stamp(retryAt, zone: zone)).",
                       skippedSlots: 1)
            } else {
                record(&schedule, slot: slot, at: now, outcome: .skipped,
                       detail: "Skipped — \(result.text).", skippedSlots: slot == nil ? 0 : 1)
            }
        case .failed:
            if forced == nil {
                fail(&schedule, slot: slot, missed: false, now: now, error: result.text + refusalNote,
                     occurrence: schedule.kind == .trigger ? occurrence : nil)
            } else {
                record(&schedule, slot: slot, at: now, outcome: .failed, detail: result.text + refusalNote)
            }
        case .nothingToReport:
            schedule.consecutiveFailures = forced == nil ? 0 : schedule.consecutiveFailures
            record(&schedule, slot: slot, at: now, outcome: forced ?? .nothingToReport,
                   detail: "Ran, nothing to report." + draftNote + refusalNote)
        case .reported:
            if forced == nil { schedule.consecutiveFailures = 0 }
            await deliverRoutineResult(&schedule, text: result.text, slot: slot, now: now, settings: settings,
                                       outcome: forced ?? .completed, ignoreQuiet: forced != nil,
                                       note: draftNote + refusalNote)
        }
        store.save(schedule)
        return result
    }

    /// Shows a routine's result — or holds it until quiet hours end: the summary is ready in
    /// the morning.
    func deliverRoutineResult(
        _ schedule: inout AgentSchedule,
        text: String,
        slot: Date?,
        now: Date,
        settings: ScheduleSettingsSnapshot,
        outcome: ScheduleRunRecord.Outcome,
        ignoreQuiet: Bool,
        note: String = ""
    ) async {
        let zone = zoneProvider()
        if !ignoreQuiet, settings.isQuiet(now, zone: zone),
           !(schedule.kind == .routine && slot.map { settings.isQuiet($0, zone: zone) } == true) {
            let resume = settings.quietEnd(after: now, zone: zone)
            let held = SchedulePendingDelivery(slot: slot, notBefore: resume, missed: false, reason: "quiet hours", text: text)
            if schedule.kind == .trigger {
                // Two evening meetings are two results: both wait for the morning.
                schedule.pendingDeliveries.append(held)
            } else if schedule.pendingDelivery == nil {
                schedule.pendingDelivery = held
            }
            record(&schedule, slot: slot, at: now, outcome: .deferred,
                   detail: "Ran; quiet hours — the result is held until \(Self.stamp(resume, zone: zone))." + note)
            return
        }
        let delivery = makeDelivery(for: schedule, slot: slot, missed: false, now: now, settings: settings, text: text)
        do {
            try await deliverer.deliver(delivery)
            lastDeliveredText[schedule.id] = delivery.spoken
            record(&schedule, slot: slot, at: now, outcome: outcome,
                   detail: text + (delivery.speak ? " (spoken)" : "") + note)
        } catch {
            // The run succeeded; the retry shows the same result rather than running again.
            fail(&schedule, slot: slot, missed: false, now: now, error: error.localizedDescription, text: text)
        }
    }




    // MARK: - Triggers



    /// What a trigger does with one occurrence right now.
    enum TriggerDecision: Equatable {
        /// Not its event, its filter does not match, or it happened before the trigger existed.
        case ignore
        /// A meeting further off than this trigger's lead time: asked again next tick.
        case notYet
        case run
        /// Found too late to be worth running: claimed and recorded as skipped, once.
        case tooLate(String)
    }

    /// How long after one catch-up reached the person another is not worth making,
    /// whether a return or a scheduled slot came first.
    nonisolated static let catchUpCooldown: TimeInterval = 8 * 3_600






    // MARK: - macOS registration


    // MARK: - What the tools and the notification buttons call

    /// Saves a new reminder with its first slot computed. Throws when the rule has no future
    /// occurrence or the kind is not available yet.
    /// Whether reminders are switched on in Settings.
    var isEnabled: Bool { settingsProvider().enabled }














    static let snoozeReason = "snoozed"


    // MARK: - Helpers



}

// MARK: - Production seams

@MainActor
final class LiveScheduleEnvironment: ScheduleEnvironment {
    /// Keyboard or mouse in the last two minutes. Reading the idle time needs no permission.
    var isUserPresent: Bool {
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < 120
    }

    var isRecording: Bool { MeetingController.shared.session != nil }
    var isDictating: Bool { AppDelegate.current?.controller.state.isActive ?? false }
    var isCallActive: Bool { CallDetector.shared.current != nil }
    var isAgentBusy: Bool {
        AgentSpeechSynthesizer.shared.isSpeaking || ActivationController.shared.mode != .idle
    }
}

@MainActor
final class LiveScheduleDelivery: ScheduleDelivering {
    /// Throws when macOS refuses the notification, so a delivery that never showed counts as
    /// a failure and escalates.
    func deliver(_ delivery: ScheduleDelivery) async throws {
        try await Notifications.shared.postAgentReminder(
            scheduleID: delivery.scheduleID, title: delivery.title, body: delivery.body)
        IslandState.shared.showAgentReply(delivery.kind != .reminder || delivery.missed
            ? "\(delivery.title): \(delivery.body)" : "Reminder: \(delivery.body)")
        if delivery.speak {
            // Same scheduled read-aloud: no voice session, no microphone.
            OutputScheduler.shared.speakSessionless(delivery.spoken)
        }
    }

    func notifyProblem(scheduleID: UUID, title: String, body: String) {
        Notifications.shared.postAgentReminderProblem(scheduleID: scheduleID, title: title, body: body)
    }

    func openSchedules() {
        NavigationState.shared.showRoutines()
        AppDelegate.showMainWindow()
    }

    func speak(_ text: String) {
        OutputScheduler.shared.speakSessionless(text)
    }

    func notifyDrafts(_ drafts: [RoutineDraft], scheduleTitle: String) {
        for draft in drafts {
            Notifications.shared.postRoutineDraft(draft, scheduleTitle: scheduleTitle)
        }
    }
}
