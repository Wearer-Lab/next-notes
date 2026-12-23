import Foundation
import Observation

/// The one place a meeting recording is started or stopped.
///
/// It exists so that the menu bar, the Meetings section and — from Phase 3 — the scheduler
/// all reach the same session rather than each making one. Only one meeting can be
/// recorded at a time: two would fight over the microphone and the process tap, and the
/// second would silently record nothing.
@MainActor
@Observable
final class MeetingController {
    static let shared = MeetingController()

    private(set) var session: MeetingSession?
    /// The last failure, for the banner in the Meetings section.
    private(set) var problem: String?
    private var stopInProgress = false

    private let store: MeetingStore

    init(store: MeetingStore = .shared) {
        self.store = store
    }

    var isRecording: Bool { session?.isRecording ?? false }

    /// True between Stop and the last transcribed window. The session still exists, so a
    /// new meeting can't start yet — the UI disables the record command instead of letting
    /// it fail into the problem banner.
    var isFinishing: Bool { session != nil && !isRecording }

    /// Elapsed time of the running meeting, for the menu bar and the sidebar.
    var elapsed: TimeInterval { session?.elapsed ?? 0 }

    /// Records something that isn't on any calendar.
    @discardableResult
    func startAdHoc(title: String? = nil) async -> Bool {
        // M1-a: no title passed means a placeholder (`.auto`); a passed title is the
        // person's own (`.user`).
        let meeting = Meeting(
            title: title ?? Self.defaultTitle(at: Date()),
            titleSource: title == nil ? .auto : .user,
            start: Date(),
            status: .recording
        )
        return await start(meeting: meeting)
    }

    /// Records a meeting the scheduler already created. Phase 3 calls this.
    @discardableResult
    func start(meeting: Meeting) async -> Bool {
        guard session == nil else {
            problem = MeetingError.alreadyRecording.localizedDescription
            return false
        }

        let session = MeetingSession(meeting: meeting, store: store)
        self.session = session
        problem = nil
        // An embedder a search loaded is not left beside the meeting for its idle timer.
        Task { await EmbeddingRuntime.shared.stopNow() }

        do {
            try await session.start()
            guard self.session === session else { return false }
            WakeWordAudioMonitor.shared.sync()
            NavigationState.shared.show(meeting: meeting.id)
            return true
        } catch {
            // Stop may have cancelled a permission prompt, and another meeting may
            // already own the slot by the time that old prompt returns.
            guard self.session === session else { return false }
            if case MeetingError.startCancelled = error {
                // stop() still owns cleanup when capture had already begun.
                return false
            }
            problem = error.localizedDescription
            self.session = nil
            WakeWordAudioMonitor.shared.sync()
            Log.meeting.error("couldn't start meeting: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func stop() async {
        guard !stopInProgress, let session else { return }
        stopInProgress = true
        defer { stopInProgress = false }
        await session.stop()
        guard self.session === session else { return }
        let id = session.meeting.id
        self.session = nil
        WakeWordAudioMonitor.shared.sync()
        NavigationState.shared.show(meeting: id)
    }

    /// Closes out a running meeting when the app is quitting.
    ///
    /// `applicationWillTerminate` can't await, so this saves what has already been
    /// transcribed and stops the captures synchronously; windows still inside Parakeet are
    /// lost. The alternative — doing nothing — leaves a `meeting.json` that claims to be
    /// recording, and the next launch has to guess.
    func endForTermination() {
        session?.endAbruptly()
        session = nil
        WakeWordAudioMonitor.shared.sync()
    }

    func dismissProblem() {
        problem = nil
    }

    /// Keeps the in-memory session in step with a rename that went through the store.
    ///
    /// The live pane and the island read `session.meeting.title`, not the copy on disk, so
    /// a save alone would leave the recording looking un-renamed until it stopped.
    ///
    /// M1-a: the store copy already flipped to `.user`; `MeetingStore.save` keeps a stored
    /// `.user` when a live session later saves the same title with an older source, so the
    /// rename survives Stop without touching the session.
    /// Carries a title into the running session, with the source it came from.
    ///
    /// The source matters: the session saves the meeting again on its own
    /// schedule, and a copy of the meeting without a source is a copy whose
    /// title the store has to guess the origin of. A matched calendar title is
    /// `.auto` — a name the app found, not one the person chose — and it must
    /// not become `.user` on the way through, or the app starts learning it as
    /// a name.
    func syncTitle(
        of id: UUID,
        to title: String,
        source: MeetingTitleSource,
        attendees: [String]? = nil,
        calendarName: String? = nil
    ) {
        session?.applyTitle(
            title, source: source, attendees: attendees,
            calendarName: calendarName, ifID: id)
    }

    /// "Meeting · 14:30" — enough to tell two ad-hoc recordings apart in a list.
    private static func defaultTitle(at date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        return "Meeting · \(time)"
    }
}
