import AppKit
import Foundation
import Observation

extension MeetingScheduler {
    @discardableResult
    /// Arms a meeting for an event.
    ///
    /// `titledAs` is the event the naming rule says the call provably was.
    /// When it is that event, the meeting takes the event's title; when it is
    /// not — the call started after the event ended, so the event is the
    /// nearest but not the truth — the meeting keeps the call's own title,
    /// because a title that is wrong is worse than one that is plain.
    func arm(
        _ event: MeetingEvent,
        now: Date,
        announce: Bool,
        body: String? = nil,
        titledAs titledEventID: String? = nil,
        fallbackTitle: String? = nil
    ) -> Meeting {
        // `end` carries the *scheduled* end at this point, which is what the auto-stop
        // rule reads. `MeetingSession` overwrites both ends when the recording really
        // starts and stops.
        // The source says where the TITLE came from, not whether a call was
        // proven to be this event: a calendar event's own title is a calendar
        // title, and a call's own name ("Zoom call") is a placeholder.
        let named = titledEventID == event.id
        let usesEventTitle = named || (fallbackTitle == nil && event.providerID != .detectedCall)
        let title = usesEventTitle ? event.title : (fallbackTitle ?? event.title)
        let meeting = Meeting(
            title: title,
            titleSource: usesEventTitle ? .calendar : .auto,
            start: event.start,
            // A detected call gets no end at all, where a calendar event's `end` is the
            // scheduled one. `CallDetector.event(for:)` has nothing to put there but the
            // start, and a meeting whose end precedes its start reads back as a negative
            // duration for the whole time it is recording.
            end: event.providerID == .detectedCall ? nil : event.end,
            calendarEventID: event.id,
            providerID: event.providerID.rawValue,
            attendees: event.attendees,
            conferenceURL: event.conferenceURL,
            calendarName: event.calendarName,
            status: .armed
        )
        store.save(meeting)

        if announce {
            Notifications.shared.postMeetingArmed(
                meeting: meeting, startsAt: event.start, body: body
            )
            // The same question, in the place the user is already looking. The banner
            // reaches them in another app; the island reaches them at the top of the screen
            // they are looking at, and either answer takes both down.
            IslandState.shared.announceArmed(event)
            if event.providerID == .detectedCall {
                Log.calls.info("""
                    armed "\(event.title, privacy: .public)" — asking before recording
                    """)
            } else {
                Log.meeting.info("""
                    armed "\(event.title, privacy: .public)" starting \
                    \(event.start.timeIntervalSince(now).rounded(), privacy: .public)s from now
                    """)
            }
        }
        return meeting
    }

    func handle(_ action: Notifications.Action) {
        switch action {
        case .recordNow(let id):
            guard var meeting = store.meeting(id: id), meeting.status == .armed else { return }
            // M-11: the person answered "yes" to a meeting whose call is still up, so that
            // call is what ends the recording. A detected call is left out — it already has
            // the call's own end-of-call rule, and stamping it here would give one meeting
            // two ways to be the same call.
            if let live = calls.current, meeting.coveringCallID == nil, !meeting.isDetectedCall {
                meeting = meeting.withCoveringCall(CallDetector.identity(of: live))
                store.save(meeting)
            }
            Task { await controller.start(meeting: meeting) }
        case .skip(let id):
            guard let meeting = store.meeting(id: id), meeting.status == .armed else { return }
            // Not for a detected call: its key names one call at one instant, so the row
            // would be written and never read again, and `callAppAnswers` — keyed by the
            // app — is where a lasting "no" about calls belongs.
            if let key = Self.overrideKey(of: meeting), !meeting.isDetectedCall {
                skipped.insert(key)
                // Written through to the persisted override as well, not just held for this
                // launch. The armed meeting is deleted a line below, so an in-memory refusal
                // leaves nothing on disk saying no: quitting before the start time — which
                // is exactly what someone who just declined to record a meeting might do —
                // brought the app back up, re-armed it, and recorded the meeting anyway.
                // `overrideKey` is per *occurrence*, so this refuses today's instance
                // without touching the rest of a recurring series.
                Settings.shared.setAutoRecordOverride(false, forEvent: key)
            }
            store.delete(meeting)
        case .open(let id):
            NavigationState.shared.show(meeting: id)
            AppDelegate.showMainWindow()
        case .approveProposal, .dismissProposal, .openSchedule, .readScheduleAloud, .snoozeSchedule,
             .reviewRoutineDraft, .approveRoutineDraft:
            // Not the scheduler's business. Phase 7's agent registers its own observer.
            break
        }
    }

    /// The override key a meeting came from, reassembled from what it stored.
    static func overrideKey(of meeting: Meeting) -> String? {
        guard let providerID = meeting.providerID, let eventID = meeting.calendarEventID else {
            return nil
        }
        return "\(providerID):\(eventID)"
    }

    /// Whether an event is the kind worth recording.
    ///
    /// Pure and static so `--selftest-calendar` can exercise the decision against invented
    /// events without a calendar, a clock, or a microphone.
    ///
    /// An explicit per-event answer wins over everything except the two hard exclusions:
    /// an all-day block is not a meeting, and an invitation the user declined is not
    /// theirs to record. Otherwise it takes a conference link or at least one other
    /// attendee — the two things that distinguish a meeting from a reminder.
    static func shouldAutoRecord(
        _ event: MeetingEvent,
        globallyEnabled: Bool,
        override: Bool?
    ) -> Bool {
        guard !event.isAllDay else { return false }
        guard event.isOrganizerOrSelfAccepted else { return false }
        if let override { return override }
        guard globallyEnabled else { return false }
        return event.conferenceURL != nil || !event.attendees.isEmpty
    }
}
