import AppKit
import CoreGraphics
import Foundation
import Observation

extension AgentScheduler {
    /// `text` is a finished result whose delivery failed; `occurrence`, a trigger run's event.
    func fail(_ schedule: inout AgentSchedule, slot: Date?, missed: Bool, now: Date, error: String,
                      text: String? = nil, occurrence: ScheduleTriggerOccurrence? = nil) {
        let noun = schedule.kind == .reminder ? "Reminder" : schedule.kind == .trigger ? "Trigger" : "Routine"
        schedule.consecutiveFailures += 1
        let failures = schedule.consecutiveFailures
        record(&schedule, slot: slot, at: now, outcome: .failed, detail: error)
        if failures >= Self.failureDisableThreshold {
            schedule.enabled = false
            schedule.nextRunAt = nil
            schedule.pendingDeliveries = []
            if schedule.systemRegisteredSlot != nil {
                system.withdraw(scheduleID: schedule.id)
                schedule.systemRegisteredSlot = nil
            }
            deliverer.notifyProblem(
                scheduleID: schedule.id,
                title: "\(noun) turned off",
                body: "“\(schedule.title)” failed \(failures) times in a row and turned itself off. Last error: \(error)"
            )
            return
        }
        if failures == Self.failureNotifyThreshold {
            deliverer.notifyProblem(
                scheduleID: schedule.id,
                title: "A \(noun.lowercased()) keeps failing",
                body: "“\(schedule.title)” failed \(failures) times in a row: \(error)"
            )
        }
        let backoff = Self.retryBackoff[min(failures - 1, Self.retryBackoff.count - 1)]
        let retry = SchedulePendingDelivery(
            slot: slot, notBefore: now.addingTimeInterval(backoff), missed: missed, reason: "retry",
            text: text, occurrence: text == nil ? occurrence : nil)
        guard schedule.kind == .trigger else {
            schedule.pendingDelivery = retry
            return
        }
        // A trigger re-runs for its event only while the event is still worth acting on, and
        // its retry queues beside whatever another event left held.
        if text == nil {
            guard let occurrence, retry.notBefore <= Self.triggerDeadline(for: occurrence) else {
                let what = occurrence.map { " for “\($0.title)”" } ?? ""
                record(&schedule, slot: slot, at: now, outcome: .skipped,
                       detail: "Not retried\(what) — the next try would be too late to be useful.",
                       skippedSlots: 1, summarize: false)
                return
            }
        }
        schedule.pendingDeliveries.append(retry)
    }

    func makeDelivery(
        for schedule: AgentSchedule,
        slot: Date?,
        missed: Bool,
        now: Date,
        settings: ScheduleSettingsSnapshot,
        text routineText: String? = nil
    ) -> ScheduleDelivery {
        let text = (routineText ?? schedule.prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = schedule.when.flatMap { TimeZone(identifier: $0.timeZone) } ?? zoneProvider()
        let body: String
        let spoken: String
        let title = schedule.kind != .reminder ? schedule.displayTitle(now: now, zone: zone) : "Reminder"
        if schedule.kind != .reminder {
            body = text
            // A catch-up is already written to be said; a title in front would be read aloud.
            spoken = schedule.isCatchUp ? text : "\(title): \(text)"
        } else if missed, let slot {
            body = "Missed: \(text) (due \(Self.stamp(slot, zone: zone)))"
            spoken = "You missed a reminder: \(text)"
        } else {
            body = text
            spoken = "Reminder: \(text)"
        }
        let speak = schedule.delivery == .notifyAndSpeak
            && settings.speech == .whenPresent
            && environment.isUserPresent
            && !environment.isRecording
            && !environment.isDictating
            && !environment.isCallActive
            && !environment.isAgentBusy
            && !settings.isQuiet(now, zone: zoneProvider())
        return ScheduleDelivery(
            scheduleID: schedule.id,
            title: schedule.kind != .reminder ? title : missed ? "Missed reminder" : "Reminder",
            body: body, missed: missed, speak: speak, spoken: spoken, kind: schedule.kind)
    }

    /// Why slots went by undelivered: the only three things that stop a pass from running.
    func skipReason(now: Date) -> String {
        if turnedOffAt != nil { return "reminders were turned off in Settings" }
        guard let lastPassAt else { return "Next Notes wasn't running" }
        if now.timeIntervalSince(lastPassAt) > Self.tickInterval * 4 { return "the Mac was asleep" }
        return "the scheduler was late"
    }

    /// Subscribes to `AgentTriggerEvents`. Called by `start`; the self-test calls it alone.
    func listenForTriggerEvents() {
        guard eventSubscription == nil else { return }
        eventSubscription = events.subscribe { [weak self] occurrences in
            guard let self else { return }
            // No clock here: the batch may wait behind a run of several minutes.
            Task { @MainActor in await self.handleTriggerEvents(occurrences) }
        }
    }

    /// One published batch of events. Queued behind any pass or edit, like everything that
    /// reads a schedule and saves it. `now` is nil live — the clock is read when the queued work
    /// actually decides and runs — and a fixed fake clock in the self-test.
    func handleTriggerEvents(_ occurrences: [ScheduleTriggerOccurrence], now: Date? = nil) async {
        // Upcoming meetings are published every tick: unless some enabled trigger would act
        // on the event now — it has not handled it, and a meeting is inside its lead time —
        // no queue and no disk read. Every writer of schedules saves through this store, so
        // its copy is current; the queued dispatch decides again with a fresh read.
        let checkedAt = now ?? Date()
        let wanted = occurrences.filter { occurrence in
            store.schedules.contains { schedule in
                guard schedule.kind == .trigger, schedule.enabled, let trigger = schedule.trigger,
                      trigger.event == occurrence.event, !schedule.hasHandled(occurrence.key) else { return false }
                switch Self.triggerDecision(
                    trigger, occurrence: occurrence, createdAt: schedule.createdAt, now: checkedAt,
                    recentCatchUpAt: occurrence.event == .returned ? recentCatchUp(excluding: schedule.id, now: checkedAt) : nil) {
                case .ignore, .notYet: return false
                case .run, .tooLate: return true
                }
            }
        }
        guard !wanted.isEmpty else { return }
        await enqueue { [weak self] in await self?.dispatchTriggers(wanted, fixedNow: now) }
    }

    /// When another catch-up last reached the person, or is on its way, within the cooldown.
    /// Scheduled slots, retries and return events share this check. Delivered, run on request
    /// and held for quiet hours count; so
    /// does one that is running right now (`.started`), one that is due and not yet claimed (the
    /// Mac woke up and this pass has not got to it), and one waiting to deliver or retry. A run
    /// that had nothing to say does not.
    func recentCatchUp(excluding id: UUID, now: Date) -> Date? {
        let told: Set<ScheduleRunRecord.Outcome> = [.completed, .ranNow, .delivered, .deferred, .started]
        return store.schedules.compactMap { other -> Date? in
            guard other.id != id, other.isCatchUp else { return nil }
            if other.enabled, !other.pendingDeliveries.isEmpty { return now }
            if other.enabled, other.kind == .routine, let due = other.nextRunAt, due <= now { return now }
            guard let run = other.lastRun, told.contains(run.outcome),
                  run.at <= now, now.timeIntervalSince(run.at) < Self.catchUpCooldown else { return nil }
            return run.at
        }.max()
    }

    nonisolated static func triggerDecision(
        _ trigger: ScheduleTrigger, occurrence: ScheduleTriggerOccurrence, createdAt: Date, now: Date,
        recentCatchUpAt: Date? = nil
    ) -> TriggerDecision {
        guard trigger.matches(occurrence) else { return .ignore }
        switch occurrence.event {
        case .meetingStarting:
            guard let start = occurrence.start else { return .ignore }
            // A meeting already under way when the trigger was made is not one it was for.
            guard start >= createdAt else { return .ignore }
            if now < start.addingTimeInterval(-TimeInterval(trigger.leadMinutes * 60)) { return .notYet }
            let ended = occurrence.end.map { now >= $0 } ?? false
            if ended || now >= start.addingTimeInterval(meetingStartingGrace) {
                return .tooLate("the meeting had already started when Next Notes saw it")
            }
            return .run
        case .meetingNotesReady, .callStarted:
            return occurrence.observedAt.addingTimeInterval(1) < createdAt ? .ignore : .run
        case .returned:
            if occurrence.observedAt.addingTimeInterval(1) < createdAt { return .ignore }
            if recentCatchUpAt != nil { return .tooLate("you were caught up a little while ago") }
            return .run
        }
    }

    /// Until when a trigger's skipped or failed run is still worth trying again.
    nonisolated static func triggerDeadline(for occurrence: ScheduleTriggerOccurrence) -> Date {
        switch occurrence.event {
        case .meetingNotesReady:
            return occurrence.observedAt.addingTimeInterval(notesReadyRetryWindow)
        case .meetingStarting:
            return (occurrence.start ?? occurrence.observedAt).addingTimeInterval(meetingStartingGrace)
        case .callStarted:
            return occurrence.observedAt.addingTimeInterval(callStartedRetryWindow)
        case .returned:
            return occurrence.observedAt.addingTimeInterval(returnedRetryWindow)
        }
    }

    func dispatchTriggers(_ occurrences: [ScheduleTriggerOccurrence], fixedNow: Date?) async {
        let settings = settingsProvider()
        // Switched off means no event is claimed either: nothing runs later for it.
        guard settings.enabled else { return }
        store.reload()
        let triggers = store.schedules.filter { $0.kind == .trigger }.map(\.id)
        guard !triggers.isEmpty else { return }
        for occurrence in occurrences {
            for id in triggers {
                // Re-read each time: the run before this one saved.
                guard var schedule = store.schedule(id: id), schedule.enabled,
                      let trigger = schedule.trigger, !schedule.hasHandled(occurrence.key) else { continue }
                // Read here, not when the batch was published: the run before this one may
                // have taken minutes, and a meeting's grace is five.
                let now = fixedNow ?? Date()
                // Past its end date: the next pass turns it off and says so.
                if let ends = schedule.endsAt, ends <= now { continue }
                switch Self.triggerDecision(
                    trigger, occurrence: occurrence, createdAt: schedule.createdAt, now: now,
                    recentCatchUpAt: occurrence.event == .returned ? recentCatchUp(excluding: schedule.id, now: now) : nil) {
                case .ignore, .notYet:
                    continue
                case .tooLate(let reason):
                    schedule.markHandled(occurrence.key)
                    record(&schedule, slot: nil, at: now, outcome: .skipped,
                           detail: occurrence.title.isEmpty ? "Skipped — \(reason)."
                               : "Skipped “\(occurrence.title)” — \(reason).", skippedSlots: 1)
                    store.save(schedule)
                case .run:
                    // Claim, then dispatch: the key is on disk before the run starts.
                    schedule.markHandled(occurrence.key)
                    schedule.lastRun = ScheduleRunSummary(at: now, outcome: .started, detail: "Running")
                    guard store.save(schedule) else {
                        Log.app.error("couldn't claim a trigger event; not running it")
                        continue
                    }
                    await runRoutine(&schedule, slot: nil, now: now, settings: settings, occurrence: occurrence)
                }
            }
        }
    }

    /// A trigger's pass: what `process` does for a time slot, minus the slot — a held result,
    /// a retry for its event while the event is still worth acting on, and the end date.
    func processTrigger(_ original: AgentSchedule, now: Date, settings: ScheduleSettingsSnapshot) async {
        var schedule = original
        let held = schedule.pendingDeliveries
        // A snooze the user pressed still goes out on a paused trigger; nothing else does.
        guard schedule.enabled || held.contains(where: { $0.reason == Self.snoozeReason }) else { return }

        // Every held item is its own event's: each is re-held, given up, or taken to run.
        let zone = zoneProvider()
        var kept: [SchedulePendingDelivery] = []
        var due: [SchedulePendingDelivery] = []
        for pending in held {
            let snooze = pending.reason == Self.snoozeReason
            if pending.notBefore > now || (!schedule.enabled && !snooze) {
                kept.append(pending)
            } else if pending.text != nil, settings.isQuiet(now, zone: zone), !snooze {
                var later = pending
                later.notBefore = settings.quietEnd(after: now, zone: zone)
                kept.append(later)
            } else if pending.text == nil, let occurrence = pending.occurrence, Self.triggerDeadline(for: occurrence) < now {
                record(&schedule, slot: nil, at: now, outcome: .skipped,
                       detail: "Not retried for “\(occurrence.title)” — it was too late to be useful.", skippedSlots: 1)
            } else if pending.text == nil, let occurrence = pending.occurrence, occurrence.event == .returned,
                      recentCatchUp(excluding: schedule.id, now: now) != nil {
                // A retry is a new decision: another catch-up reached the person meanwhile.
                record(&schedule, slot: nil, at: now, outcome: .skipped,
                       detail: "Skipped — you were caught up a little while ago.", skippedSlots: 1)
            } else if pending.text != nil || pending.occurrence != nil {
                due.append(pending)
            }
            // Otherwise nothing to show or run again (a snooze before any result): dropped.
        }
        if !due.isEmpty || kept != held {
            // Claim, then dispatch: what is not due yet is on disk before anything runs.
            schedule.pendingDeliveries = kept
            if !due.isEmpty { schedule.lastRun = ScheduleRunSummary(at: now, outcome: .started, detail: "Running") }
            guard store.save(schedule) else { return }
        }
        for pending in due {
            // A retry that failed for the last time turns the trigger off and clears what it
            // held; the rest of this batch must not run on a disabled trigger.
            guard schedule.enabled || pending.reason == Self.snoozeReason else { break }
            await dispatch(&schedule, slot: nil, missed: false, now: now, settings: settings,
                           heldText: pending.text, ignoreQuiet: pending.reason == Self.snoozeReason,
                           occurrence: pending.occurrence)
        }

        if let ends = schedule.endsAt, schedule.enabled, schedule.pendingDelivery == nil, ends <= now {
            schedule.enabled = false
            record(&schedule, slot: nil, at: now, outcome: .ended,
                   detail: "Its end date (\(Self.stamp(ends, zone: zoneProvider()))) passed, so it turned itself off.")
        }
        if schedule != original { store.save(schedule) }
    }

    /// Keeps exactly the next slot registered with macOS, except in the last
    /// `systemHandoverLead` before it, when the running app takes it over.
    /// Nothing is registered while reminders are switched off in Settings.
    func syncSystemRegistration(
        _ schedule: inout AgentSchedule, now: Date, settings: ScheduleSettingsSnapshot? = nil
    ) async {
        guard schedule.kind == .reminder else { return }
        let enabled = (settings ?? settingsProvider()).enabled
        let target: Date? = {
            guard enabled, schedule.enabled, let next = schedule.nextRunAt else { return nil }
            return next.timeIntervalSince(now) > Self.systemHandoverLead ? next : nil
        }()
        guard target != schedule.systemRegisteredSlot else { return }
        if let target {
            let accepted = await system.register(schedule, slot: target)
            schedule.systemRegisteredSlot = accepted ? target : nil
        } else {
            system.withdraw(scheduleID: schedule.id)
            schedule.systemRegisteredSlot = nil
        }
    }

    @discardableResult
    func add(_ draft: AgentSchedule, now: Date) async throws -> AgentSchedule {
        try await serialized { [self] in try await addNow(draft, now: now) }
    }

    func addNow(_ draft: AgentSchedule, now: Date) async throws -> AgentSchedule {
        if draft.kind == .trigger {
            guard let trigger = draft.trigger else {
                throw ScheduleError.invalid("A trigger needs an event: notes ready, a meeting starting, or a call starting.")
            }
            guard (0...ScheduleTrigger.maxLeadMinutes).contains(trigger.leadMinutes) else {
                throw ScheduleError.invalid("A lead time must be 0 to \(ScheduleTrigger.maxLeadMinutes) minutes.")
            }
            if let ends = draft.endsAt, ends <= now {
                throw ScheduleError.invalid("That trigger's end date has already passed.")
            }
            var schedule = draft
            schedule.when = nil
            schedule.allowedTools.removeAll { $0.hasPrefix("schedule.") }
            schedule.nextRunAt = nil
            schedule.lastRun = nil
            schedule.consecutiveFailures = 0
            schedule.systemRegisteredSlot = nil
            schedule.pendingDeliveries = []
            schedule.handledEventKeys = nil
            guard store.save(schedule) else { throw ScheduleError.couldNotSave }
            return schedule
        }
        guard let when = draft.when, let rule = RecurrenceRule(when) else {
            throw ScheduleError.invalid("A schedule needs a time and a known time zone.")
        }
        var schedule = draft
        // Runs cannot create schedules, whatever the caller built.
        schedule.allowedTools.removeAll { $0.hasPrefix("schedule.") }
        if schedule.kind == .reminder { schedule.allowedTools = [] }
        schedule.nextRunAt = bounded(rule.next(after: now), by: schedule.endsAt)
        schedule.lastRun = nil
        schedule.consecutiveFailures = 0
        schedule.systemRegisteredSlot = nil
        schedule.pendingDelivery = nil
        guard schedule.nextRunAt != nil else {
            throw ScheduleError.invalid(schedule.isOneShot
                ? "That time has already passed."
                : "That reminder would never fire before its end date.")
        }
        await syncSystemRegistration(&schedule, now: now)
        guard store.save(schedule) else { throw ScheduleError.couldNotSave }
        return schedule
    }

    @discardableResult
    func update(id: UUID, edit: ScheduleEdit, now: Date) async throws -> AgentSchedule {
        try await serialized { [self] in try await updateNow(id: id, edit: edit, now: now) }
    }

    func updateNow(id: UUID, edit: ScheduleEdit, now: Date) async throws -> AgentSchedule {
        store.reload()
        guard var schedule = store.schedule(id: id) else { throw ScheduleError.notFound(id.uuidString) }
        if let title = edit.title { schedule.title = title }
        if let prompt = edit.prompt { schedule.prompt = prompt }
        if let delivery = edit.delivery { schedule.delivery = delivery }
        if let model = edit.model, schedule.kind != .reminder { schedule.model = model }
        if schedule.kind == .trigger {
            if let trigger = edit.trigger {
                guard (0...ScheduleTrigger.maxLeadMinutes).contains(trigger.leadMinutes) else {
                    throw ScheduleError.invalid("A lead time must be 0 to \(ScheduleTrigger.maxLeadMinutes) minutes.")
                }
                schedule.trigger = trigger
            }
            if let endsAt = edit.endsAt {
                if let ends = endsAt, ends <= now { throw ScheduleError.invalid("That end date has already passed.") }
                schedule.endsAt = endsAt
                schedule.enabled = true
            }
            schedule.plainEnglish = schedule.templateID == CatchUpTemplate.identity
                ? CatchUpTemplate.plainEnglish(for: schedule)
                : ScheduleToolExecutor.triggerSentence(for: schedule)
            guard store.save(schedule) else { throw ScheduleError.couldNotSave }
            return schedule
        }
        let timingChanged = edit.when != nil || edit.endsAt != nil
        if let when = edit.when { schedule.when = when }
        if let endsAt = edit.endsAt { schedule.endsAt = endsAt }
        if let when = schedule.when, let rule = RecurrenceRule(when) {
            schedule.plainEnglish = schedule.templateID == CatchUpTemplate.identity
                ? CatchUpTemplate.plainEnglish(for: schedule)
                : ScheduleToolExecutor.sentence(for: schedule, rule: rule, currentZone: zoneProvider())
            if timingChanged {
                let next = bounded(rule.next(after: now), by: schedule.endsAt)
                guard next != nil else {
                    throw ScheduleError.invalid(schedule.isOneShot
                        ? "That time has already passed."
                        : "That reminder would never fire before its end date.")
                }
                schedule.nextRunAt = next
                schedule.pendingDelivery = nil
                schedule.enabled = true
            }
        }
        if timingChanged || edit.prompt != nil, schedule.systemRegisteredSlot != nil {
            // The registered request carries the old slot or text.
            system.withdraw(scheduleID: schedule.id)
            schedule.systemRegisteredSlot = nil
        }
        await syncSystemRegistration(&schedule, now: now)
        guard store.save(schedule) else { throw ScheduleError.couldNotSave }
        return schedule
    }

    @discardableResult
    func pause(id: UUID, now: Date) async throws -> AgentSchedule {
        try await serialized { [self] in
            store.reload()
            guard var schedule = store.schedule(id: id) else { throw ScheduleError.notFound(id.uuidString) }
            schedule.enabled = false
            schedule.pendingDeliveries = []
            await syncSystemRegistration(&schedule, now: now)
            guard store.save(schedule) else { throw ScheduleError.couldNotSave }
            return schedule
        }
    }

    /// Picks up from now: slots that went by while paused are not caught up.
    @discardableResult
    func resume(id: UUID, now: Date) async throws -> AgentSchedule {
        try await serialized { [self] in try await resumeNow(id: id, now: now) }
    }

    func resumeNow(id: UUID, now: Date) async throws -> AgentSchedule {
        store.reload()
        guard var schedule = store.schedule(id: id) else { throw ScheduleError.notFound(id.uuidString) }
        if schedule.kind == .trigger {
            // Picks up from now: events that went by while paused are not run.
            if let ends = schedule.endsAt, ends <= now {
                throw ScheduleError.invalid("That trigger's end date has passed.")
            }
            schedule.enabled = true
            schedule.consecutiveFailures = 0
            guard store.save(schedule) else { throw ScheduleError.couldNotSave }
            return schedule
        }
        guard let when = schedule.when, let rule = RecurrenceRule(when) else {
            throw ScheduleError.invalid("This schedule has no time to resume at.")
        }
        guard let next = bounded(rule.next(after: now), by: schedule.endsAt) else {
            throw ScheduleError.invalid(schedule.isOneShot
                ? "That reminder's time has already passed; set a new one."
                : "That reminder's end date has passed.")
        }
        schedule.enabled = true
        schedule.nextRunAt = next
        schedule.consecutiveFailures = 0
        await syncSystemRegistration(&schedule, now: now)
        guard store.save(schedule) else { throw ScheduleError.couldNotSave }
        return schedule
    }

    func remove(id: UUID) async throws {
        _ = try await serialized { [self] () async throws -> Bool in
            store.reload()
            guard store.schedule(id: id) != nil else { throw ScheduleError.notFound(id.uuidString) }
            system.withdraw(scheduleID: id)
            guard store.remove(id: id) else { throw ScheduleError.couldNotSave }
            store.removeDrafts(for: id)
            return true
        }
    }

    /// Delivers now without moving the schedule's next slot.
    func runNow(id: UUID, now: Date) async throws -> ScheduleRunRecord? {
        try await serialized { [self] in
            store.reload()
            guard var schedule = store.schedule(id: id) else { throw ScheduleError.notFound(id.uuidString) }
            let settings = settingsProvider()
            await dispatch(&schedule, slot: nil, missed: false, now: now, settings: settings, outcome: .ranNow)
            return store.runs(for: id, limit: 1).last
        }
    }

    /// A routine's test run on creation: once, immediately and visibly, never escalating.
    /// The caller removes the routine when this fails.
    func testRun(id: UUID, now: Date) async throws -> ScheduledRunOutcome {
        try await serialized { [self] in
            store.reload()
            guard var schedule = store.schedule(id: id) else { throw ScheduleError.notFound(id.uuidString) }
            guard schedule.kind != .reminder else {
                return ScheduledRunOutcome(status: .nothingToReport, text: "")
            }
            return await runRoutine(&schedule, slot: nil, now: now, settings: settingsProvider(), forced: .ranNow)
        }
    }

    /// Approving a draft is the user's authority; the action executes now.
    @discardableResult
    func approveDraft(id: UUID, now: Date = Date(),
                      execute: RoutineDraftApproval.Executor = RoutineDraftApproval.liveExecutor) async throws -> RoutineDraft {
        try await RoutineDraftApproval.approve(id: id, store: store, now: now, execute: execute)
    }

    func dismissDraft(id: UUID, now: Date = Date()) {
        RoutineDraftApproval.dismiss(id: id, store: store, now: now)
    }

    /// Holds the reminder for ten minutes, then delivers it again, quiet hours or not — and
    /// even if the reminder is paused or finished: the user pressed Snooze on this one.
    func snooze(id: UUID, now: Date) async {
        await enqueue { [self] in
            store.reload()
            guard var schedule = store.schedule(id: id) else { return }
            // A routine's snooze shows its last result again; it does not re-run the work.
            let held: String? = schedule.kind != .reminder
                ? (lastDeliveredText[id].map { $0.replacingOccurrences(of: "\(schedule.title): ", with: "") }
                    ?? schedule.lastRun?.detail)
                : nil
            let snoozed = SchedulePendingDelivery(
                slot: nil, notBefore: now.addingTimeInterval(Self.snoozeInterval), missed: false,
                reason: Self.snoozeReason, text: held)
            if schedule.kind == .trigger {
                // Beside an event's retry or held result, never in place of it.
                schedule.pendingDeliveries.removeAll { $0.reason == Self.snoozeReason }
                schedule.pendingDeliveries.append(snoozed)
            } else {
                schedule.pendingDelivery = snoozed
            }
            record(&schedule, slot: nil, at: now, outcome: .deferred, detail: "Snoozed for 10 minutes.")
            store.save(schedule)
        }
    }

    func handle(_ action: Notifications.Action) {
        switch action {
        case .snoozeSchedule(let id):
            Task { @MainActor in await snooze(id: id, now: Date()) }
        case .readScheduleAloud(let id):
            // Pressing the button is presence enough.
            let text = lastDeliveredText[id]
                ?? store.schedule(id: id).map { $0.kind == .reminder ? "Reminder: \($0.prompt)" : "\($0.title): \($0.lastRun?.detail ?? "")" }
            if let text { deliverer.speak(text) }
        case .openSchedule, .reviewRoutineDraft:
            deliverer.openSchedules()
        case .approveRoutineDraft(let id):
            Task { @MainActor in
                do {
                    let draft = try await approveDraft(id: id)
                    IslandState.shared.showAgentReply("Approved: \(draft.title)")
                } catch {
                    // P1-10b: the same renderer as the runner, so a card in the island and a
                    // row in the list read the same way. "That draft did not run:" was also
                    // the wrong tense for an approval that never started.
                    IslandState.shared.showAgentReply(AgentReplyRenderer.render(
                        .infrastructure(error.localizedDescription), voice: false))
                }
            }
        case .recordNow, .skip, .open, .approveProposal, .dismissProposal:
            break
        }
    }

    func bounded(_ date: Date?, by endsAt: Date?) -> Date? {
        guard let date else { return nil }
        if let endsAt, date > endsAt { return nil }
        return date
    }

    func record(
        _ schedule: inout AgentSchedule,
        slot: Date?,
        at: Date,
        outcome: ScheduleRunRecord.Outcome,
        detail: String,
        skippedSlots: Int = 0,
        summarize: Bool = true
    ) {
        store.appendRun(ScheduleRunRecord(
            scheduleID: schedule.id, slot: slot, at: at, outcome: outcome,
            detail: detail, skippedSlots: skippedSlots))
        if summarize {
            schedule.lastRun = ScheduleRunSummary(at: at, outcome: outcome, detail: detail)
        }
    }

    nonisolated static func stamp(_ date: Date, zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter.string(from: date)
    }
}
