import AVFoundation
import Darwin
import Foundation
import Observation

/// One meeting being recorded, from the first buffer to the finished transcript.
///
/// It owns both captures, both transcribers and the optional audio file, and it is the only
/// thing that moves a `Meeting` through its states. Every transition is persisted as it
/// happens: if the app dies mid-transcription the meeting says `transcribing` on the next
/// launch, which is the truth, rather than looking finished and empty.
@MainActor
@Observable
final class MeetingSession {
    var meeting: Meeting
    /// Both tracks merged and ordered by when they were spoken.
    var segments: [TranscriptSegment] = []
    /// Latest provisional window text per track, for the live pane before finals land.
    var provisionalText: [AudioSource: String] = [:]
    /// `TranscriptEvent.provisionalID` still open per track — attached to the next final
    /// so `TranscriptBus` can close the provisional.
    var openProvisionalIDs: [AudioSource: UUID] = [:]
    var micLevel: Float = 0
    var systemLevel: Float = 0
    var elapsed: TimeInterval = 0
    /// When speech was last transcribed on either track.
    ///
    /// Seeded with the start time, so a meeting that never produces a word is still
    /// measured from somewhere. Phase 3's scheduler reads it to stop a call that ended
    /// without anyone telling Next Notes; a level threshold would have been cheaper still,
    /// but keyboard noise and an open fan register as level and never as a segment.
    var lastSpeechAt = Date()
    /// Set when the process tap couldn't start. The meeting continues on the mic alone —
    /// a recording of half the conversation beats no recording at all.
    var systemAudioProblem: String?
    /// Set when the recording's own file could not be had (M-10): under 1 GB free
    /// at start, or the writer's first write error. The meeting continues — the
    /// transcript is still written — but this says what the user is not getting.
    var audioProblem: String?

    let store: MeetingStore
    let captureHub: AudioCaptureHub
    typealias AudioWriterFactory = (URL, @escaping @Sendable (String) -> Void) throws -> MeetingAudioWriter
    let writerFactory: AudioWriterFactory?
    let finalTranscriptServiceForTesting: FinalTranscriptService?
    let diskCapacityForTesting: MeetingDiskCapacity?
    var healthWarnings: [MeetingHealthIssue] = []
    var liveTranscriptPaused = false
    var resourceHealthTask: Task<Void, Never>?
    var lastResourceCheck: Date?
    var lastWrittenFrames = 0
    var lastWriteProgressAt: Date?
    let systemCapture = SystemAudioCapture()

    var micTranscriber: ChunkedTranscriber?
    var systemTranscriber: ChunkedTranscriber?
    var writer: MeetingAudioWriter?

    var micDrain: Task<Void, Never>?
    var systemDrain: Task<Void, Never>?
    var micContinuation: AsyncStream<MeetingAudioPacket>.Continuation?
    var systemContinuation: AsyncStream<MeetingAudioPacket>.Continuation?
    let captureDrops = MeetingCaptureDrops()
    /// What each track has actually delivered, measured against the clock it
    /// claims (MR-01). The audit found a live system track whose timestamps ended
    /// near half the meeting's wall duration while the drop counters read zero,
    /// so what arrived is now counted against what the track said it was sending.
    /// The meeting's frame/clock facts per track (the system frame contract):
    /// the hub's delivery worker records the microphone's buffers and
    /// conversions, the session counts stream yields and the system track's
    /// arrivals, and the tap's conversion path keeps its own. One read of
    /// `frameShapeSnapshot()` serves every consumer.
    let systemFrameShape = MeetingFrameShapeAccumulator()
    /// The last snapshot a health tick or Stop produced. `frameShapeSnapshot()`
    /// keeps returning it once capture has ended, so a finished meeting's
    /// answer is the one the recording was judged on rather than a clock that
    /// kept running after the captures stopped.
    var lastFrameShapeSnapshot: MeetingFrameShapes?
    /// The writer's counters retained after `writer` is cleared — the trim and
    /// silence-fill facts outlive the actor that produced them.
    var lastWriterSnapshot: MeetingAudioWriter.ResourceSnapshot?
    /// The last coverage verdict this session showed, so a warning fires once
    /// per transition rather than once per tick.
    var lastCoverageVerdict: MeetingCaptureCoverage.Verdict = .unknown
    /// The plain-words coverage message, when the recording is known to be
    /// short. The banner carries a shorter version; this is the sentence a
    /// person can act on.
    var coverageMessage: String?
    var clock: Task<Void, Never>?

    /// The late-join retry for the system tap (M-09), armed when the first start
    /// fails. One slot per session: armed once, cancelled by `stop`, `endAbruptly`
    /// and `abort`, ended by success or by the attempt limit.
    var tapRetry: Task<Void, Never>?

    /// Whether this recording was meant to carry the other speakers.
    ///
    /// A meeting the person kept, or one whose speakers are being identified,
    /// or one whose transcript is re-read from the file, all asked for the
    /// system track. A meeting that asked for none of them is a microphone
    /// recording, and a missing system track is not its loss.
    var systemTrackRequired = false
    var startedAt = Date()
    var startedHostTime: UInt64 = 0
    var isStopping = false
    /// Stop can arrive while the microphone permission prompt suspends start().
    /// Nothing has been captured yet in that case; the answer to the prompt must
    /// never start a session the person already stopped.
    var startCancelled = false
    var hasBegunCapture = false

    /// Generated replay stamps packets on the same actual capture timeline.
    /// Reading the origin adds no work or alternative audio path in the product.
    var captureHostOriginForTesting: UInt64? {
        AppRuntimeEnvironment.isSelfTestActive && hasBegunCapture ? startedHostTime : nil
    }

    /// The capture facts the pure coverage evaluator reads (MR-02 / MR-04).
    var captureIntegrity: MeetingCaptureIntegrity? { meeting.captureIntegrity }

    /// The frame-shape verdict, in the spellings `MeetingCaptureCoverage` reads.
    ///
    /// A track that stopped delivering while the other kept going is the fact
    /// the audit was missing; a track that is merely quiet is not a stall, so
    /// silence never produces a verdict here. A track delivering about half the
    /// samples it claims is the audit's other symptom, and it is a loss rather
    /// than a stall — the frames were there and did not arrive.
    ///
    /// `nil` means there is nothing to say, and it never means "everything is
    /// fine" — that is a different question, answered by the coverage facts.
    func frameShapeDriftVerdict() -> String? {
        let shapes = frameShapeSnapshot()
        let mic = shapes.mic.verdict()
        let system = shapes.system.verdict()
        // The tap's own conversion path is consulted too: a tap that converts
        // at the wrong rate is the audit's symptom even when the delivered
        // stream looks healthy.
        let tap = shapes.systemTap.verdict()
        if tap == .halfCadenceSuspect { return "system-half-cadence" }
        if tap == .stalled, system != .stalled { return "system-stalled" }
        if system == .halfCadenceSuspect, mic != .halfCadenceSuspect { return "system-half-cadence" }
        if mic == .halfCadenceSuspect, system != .halfCadenceSuspect { return "mic-half-cadence" }
        // Both tracks at half speed is the audit's symptom exactly, and it is
        // not a per-track statement: the whole recording is running at half the
        // wall clock.
        if system == .halfCadenceSuspect, mic == .halfCadenceSuspect { return "half-cadence" }
        if system == .stalled, mic == .stalled { return "both-stalled" }
        if system == .stalled, mic != .stalled { return "system-stalled" }
        if mic == .stalled, system != .stalled { return "mic-stalled" }
        return nil
    }


    /// Test-only (`--selftest-meeting-tap-retry`): replaces the transcriber model call
    /// so the tap-retry self-test runs without Parakeet. Set by the test, cleared after.
    nonisolated(unsafe) static var transcribeOverrideForTesting: ChunkedTranscriber.Transcribe?
    /// Test-only: park the permission answer so Stop can race a suspended start.
    static var microphonePermissionOverrideForTesting: (@MainActor () async -> Bool)?

    /// Test-only (`--selftest-meeting-resume`, M-16c): the clock the transcript throttle
    /// reads, so a self-test can put twenty seconds of segments through it in a
    /// millisecond. Production leaves it nil and reads `Date()`.
    var transcriptClock: (() -> Date)?

    /// Test-only setter for the throttle's clock (see `transcriptClock`).
    func setTranscriptClockForTesting(_ clock: @escaping () -> Date) {
        transcriptClock = clock
    }

    /// What the throttle calls "now". Everything that times the transcript file goes
    /// through this one line, so a test's clock governs the write decision, the trailing
    /// write's delay and the flush alike.
    var transcriptNow: Date { transcriptClock?() ?? Date() }

    /// M-16c: the throttle's own state — when the file was last written, and whether a
    /// segment is waiting to be in it. Nothing is written before the first segment.
    var transcriptThrottle = TranscriptSaveThrottle()

    /// M-16c: the one trailing write a throttled segment arms, so a meeting that goes
    /// quiet still puts its newest segment on disk within the interval.
    var transcriptTrailingWrite: Task<Void, Never>?

    /// Test-only: the cadence the M-09 tap retry waits between attempts. Production
    /// keeps `Self.tapRetryInterval`; the self-test shortens it to fit in seconds.
    var tapRetryIntervalForTesting: Duration?

    /// Test-only setter for the retry cadence (see `tapRetryIntervalForTesting`).
    func setTapRetryIntervalForTesting(_ interval: Duration) {
        tapRetryIntervalForTesting = interval
    }

    /// Test-only (`--selftest-meeting-tap-retry`): drives the track wiring and the tap
    /// start that `start()` performs, with no microphone gate, no hub subscription and
    /// no audio writer — the capture is injected through
    /// `SystemAudioCapture.startCallOverrideForTesting`. Not a production path.
    func startTapForTesting() async throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: ChunkedTranscriber.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw MeetingError.noAudioFormat
        }
        ModelResidencyPolicy.installPressureObserver()
        startedAt = Date()
        startedHostTime = mach_absolute_time()
        lastSpeechAt = startedAt
        meeting.start = startedAt
        meeting.performanceSummary = MeetingPerformanceSummary(recordingStartedAt: startedAt)
        meeting.status = .recording
        persistMeeting()
        wireTracks(outputFormat: format)
        hasBegunCapture = true
        try await startSystemTap(outputFormat: format)
    }

    init(
        meeting: Meeting, store: MeetingStore = .shared,
        captureHub: AudioCaptureHub = .shared, writerFactory: AudioWriterFactory? = nil,
        diskCapacityForTesting: MeetingDiskCapacity? = nil,
        finalTranscriptServiceForTesting: FinalTranscriptService? = nil
    ) {
        self.meeting = meeting
        self.store = store
        self.captureHub = captureHub
        self.writerFactory = writerFactory
        self.diskCapacityForTesting = AppRuntimeEnvironment.isSelfTestActive ? diskCapacityForTesting : nil
        self.finalTranscriptServiceForTesting = AppRuntimeEnvironment.isSelfTestActive ? finalTranscriptServiceForTesting : nil
    }

    var isRecording: Bool { meeting.status == .recording }

    /// Whether this recording writes `audio.caf` at all (M-10 Target 4). Pure, so
    /// the self-test and `start()` decide the same way: something has to want the
    /// file — keep-audio, diarization, the final pass — and under
    /// `minimumFreeBytesForAudio` nothing is written, whatever wanted it.
    nonisolated static func shouldWriteAudio(
        keep: Bool,
        diarize: Bool,
        finalPass: Bool,
        freeBytes: Int64
    ) -> Bool {
        guard keep || diarize || finalPass else { return false }
        return freeBytes >= minimumFreeBytesForAudio
    }

    /// The start disk guard (M-10 Target 4): under this little free space the
    /// recording writes no audio file at all, and the pass records
    /// `live-only:no-audio` rather than filling the last gigabyte.
    nonisolated static let minimumFreeBytesForAudio: Int64 = 1_000_000_000

    /// In-memory only. `MeetingStore.rename` writes the file and then calls this so the
    /// live pane and the island do not keep showing the old name until the session ends.
    /// Carries a title, and the evidence that came with it, into the running
    /// session.
    ///
    /// The session holds its own copy of the meeting and saves that copy on the
    /// health tick, so anything applied to the stored row alone is undone
    /// within seconds. The evidence travels with the title for that reason.
    func applyTitle(
        _ title: String,
        source: MeetingTitleSource,
        attendees: [String]? = nil,
        calendarName: String? = nil,
        ifID id: UUID
    ) {
        guard meeting.id == id else { return }
        meeting.title = title
        meeting.titleSource = source
        if let attendees, !attendees.isEmpty { meeting.attendees = attendees }
        if let calendarName { meeting.calendarName = calendarName }
    }

    // MARK: - Lifecycle

    func start() async throws {
        let permissionGranted: Bool
        if let override = Self.microphonePermissionOverrideForTesting {
            permissionGranted = await override()
        } else {
            permissionGranted = await Permissions.requestMicrophone()
        }
        guard permissionGranted else {
            throw MeetingError.microphoneDenied
        }
        guard !startCancelled else { throw MeetingError.startCancelled }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: ChunkedTranscriber.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw MeetingError.noAudioFormat
        }

        ModelResidencyPolicy.installPressureObserver()
        startedAt = Date()
        startedHostTime = mach_absolute_time()
        lastSpeechAt = startedAt
        captureHub.beginMicFrameShape(captureStartedHostTime: startedHostTime)
        systemFrameShape.reset()
        systemFrameShape.recordCaptureStarted(startedHostTime)
        lastFrameShapeSnapshot = nil
        lastWriterSnapshot = nil
        meeting.start = startedAt
        meeting.status = .recording
        meeting.captureIntegrity = MeetingCaptureIntegrity()
        persistMeeting()

        // Recorded whenever *something* is going to read it back: diarization reads
        // the system channel, and the M-01 final pass re-transcribes both channels
        // after Stop, each whether or not the user asked to keep a recording.
        // `MeetingStore.releaseAudio` deletes a temporary file again at the end of
        // the pipeline — M-10 gives that release a 72-hour window. Under 1 GB free
        // nothing is written at all: without audio the final pass records
        // `live-only:no-audio` and the pipeline continues on the live transcript,
        // and the problem below says so while it is still true.
        let keep = Settings.shared.meetingsKeepAudio
        let capacityAtStart = diskCapacityForTesting ?? MeetingDiskCapacity.current(at: store.directory(for: meeting.id))
        let freeBytes = capacityAtStart.immediateBytes ?? 0
        if capacityAtStart.immediateBytes == nil { reportHealthIssue(.storageUnknown) }
        let wantsAudio = Self.shouldWriteAudio(
            keep: keep,
            diarize: Settings.shared.meetingsDiarize,
            finalPass: Settings.shared.meetingsFinalPass,
            freeBytes: freeBytes
        )
        systemTrackRequired = keep || Settings.shared.meetingsDiarize
            || Settings.shared.meetingsFinalPass
        if !wantsAudio,
           keep || Settings.shared.meetingsDiarize || Settings.shared.meetingsFinalPass {
            audioProblem = "A recording could not be saved. This meeting is using the live transcript."
            Log.meeting.info("meeting audio skipped: immediate storage headroom unavailable")
            if capacityAtStart.immediateBytes != nil { reportHealthIssue(.storageLow) }
        }
        if wantsAudio {
            let url = store.directory(for: meeting.id).appendingPathComponent(MeetingStore.audioFile)
            try? FileManager.default.createDirectory(
                at: store.directory(for: meeting.id),
                withIntermediateDirectories: true
            )
            do {
                // The writer is the only part that can fail *while* the meeting runs
                // (a disk filling up mid-recording). It stops at its first error and
                // reports once through the callback below; the meeting keeps going on
                // the transcript alone.
                let writeError: @Sendable (String) -> Void = { [weak self] _ in
                    let observedAt = Date()
                    Task { @MainActor in
                        guard let self else { return }
                        self.captureDrops.setLiveTranscriptionDeferred(false)
                        self.liveTranscriptPaused = false
                        var integrity = self.meeting.captureIntegrity ?? .init()
                        integrity.markAudioWriteFailure()
                        self.meeting.captureIntegrity = integrity
                        self.persistMeeting()
                        self.reportHealthIssue(.audioWriteFailure, observedAt: observedAt)
                    }
                }
                let audioWriter = try writerFactory?(url, writeError)
                    ?? MeetingAudioWriter(url: url, onWriteError: writeError)
                writer = audioWriter
                meeting.audioFileName = MeetingStore.audioFile
                meeting.audioIsTemporary = !keep
                // Persist the link before capture starts. A force-quit during recording
                // leaves audio.caf behind; launch repair must know it belongs here.
                persistMeeting()
            } catch {
                Log.meeting.error("keep-audio disabled for this meeting: \(error.localizedDescription, privacy: .public)")
                audioProblem = "This meeting's recording could not start saving. Check your Mac's storage."
                reportHealthIssue(.audioWriteFailure)
            }
        }

        wireTracks(outputFormat: format)

        do {
            // Mic via the shared hub so wake KWS stays subscribed. System audio
            // stays on `SystemAudioCapture` — two tracks, two owners.
            let micContinuation = self.micContinuation
            let startedAt = self.startedAt
            let startedHostTime = self.startedHostTime
            let captureDrops = self.captureDrops
            let micFrameShape = captureHub.micFrameShape
            try captureHub.subscribe(
                .meeting,
                outputFormat: format,
                onBuffer: { [weak self] chunk in
                    let packet = Self.audioPacket(
                        chunk, startedAt: startedAt, startedHostTime: startedHostTime)
                    captureDrops.observe(packet, from: .mic, beganAt: startedAt)
                    if let result = micContinuation?.yield(packet) {
                        switch result {
                        case .dropped(let dropped):
                            if captureDrops.addStreamFrames(dropped.samples.count) {
                                Task { @MainActor in self?.reportCaptureGap() }
                            }
                        case .terminated:
                            // The lane was closed while the meeting was still
                            // recording. It used to be invisible: only a drop
                            // was counted, so a track that simply stopped
                            // delivering read as a clean meeting.
                            micFrameShape.recordTerminatedYield()
                            Task { @MainActor in self?.reportCaptureGap() }
                        case .enqueued:
                            break
                        @unknown default:
                            break
                        }
                    } else {
                        micFrameShape.recordUnmatchedYield()
                    }
                },
                onLevel: { [weak self] level in
                    Task { @MainActor in self?.micLevel = level }
                },
                onOverflow: { [weak self] count in
                    if captureDrops.addHubBuffers(count) {
                        Task { @MainActor in self?.reportCaptureGap() }
                    }
                }
            )
            hasBegunCapture = true
        } catch {
            await abort(reason: error.localizedDescription)
            throw error
        }

        // The tap is the part that can be refused. Losing it costs the other half of the
        // conversation, not the recording.
        try await startSystemTap(outputFormat: format)
        guard !startCancelled else { throw MeetingError.startCancelled }

        clock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                self.elapsed = now.timeIntervalSince(self.startedAt)
                self.scheduleResourceHealthCheck(now: now)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }

        // Warming Parakeet after capture is running rather than before means the first
        // seconds of the meeting are already on disk while the model loads.
        if !AppRuntimeEnvironment.isSelfTestActive {
            Task.detached(priority: .utility) {
                try? await TranscriptionQueue.shared.warmUp()
            }
        }

        // Notes are wanted at Stop, not at recording start. Do not speculatively
        // load a language model beside live ASR for a meeting that may last hours.
        // An explicit Agent/voice request still uses its existing intent warm-up.

        Log.meeting.info("recording \"\(self.meeting.title, privacy: .public)\"")
    }

    /// Stops capture, drains everything still in flight, and files the transcript.
    func stop() async {
        startCancelled = true
        // A pending permission prompt has no captures, drains or persisted meeting.
        // The suspended start() observes this flag when the prompt returns.
        guard hasBegunCapture else { return }
        guard !isStopping, meeting.status == .recording else { return }
        isStopping = true
        let began = Date()

        // A live late-join retry dies with the recording (M-09); an attempt already in
        // flight hits the stop-race guard below it and tears itself down.
        tapRetry?.cancel()
        tapRetry = nil

        systemCapture.stop()
        resourceHealthTask?.cancel()
        resourceHealthTask = nil
        meeting.end = Date()
        var integrity = meeting.captureIntegrity ?? .init()
        integrity.normalEndAt = meeting.end
        meeting.captureIntegrity = integrity
        meeting.status = .transcribing
        persistMeeting()
        // Removing the hub seat immediately would discard converted mic buffers
        // already queued by the callback. Keep the stream open until that delivery
        // worker has handed over every accepted buffer (bounded to three seconds).
        let hubDrained = await captureHub.unsubscribeAndDrain(.meeting)
        if !hubDrained {
            _ = captureDrops.addHubBuffers(1)
            reportCaptureGap()
        }
        clock?.cancel()
        clock = nil
        micLevel = 0
        systemLevel = 0

        captureDrops.markClosing()
        micContinuation?.finish()
        systemContinuation?.finish()
        micContinuation = nil
        systemContinuation = nil
        await micDrain?.value
        await systemDrain?.value
        micDrain = nil
        systemDrain = nil

        await micTranscriber?.flush()
        await systemTranscriber?.flush()
        // M-07: whatever the live tier shed under the seconds bound is named once, here —
        // per meeting, both tracks summed. A healthy saved recording can recover it in
        // the final pass; otherwise the meeting is marked incomplete below.
        let skippedSeconds = (await micTranscriber?.droppedAudioSeconds ?? 0)
            + (await systemTranscriber?.droppedAudioSeconds ?? 0)
        if skippedSeconds > 0.01 {
            if meeting.audioFileName != nil {
                Log.meeting.info("""
                    live transcript skipped \(skippedSeconds, format: .fixed(precision: 1), privacy: .public)s; \
                    checking the saved recording for recovery
                    """)
            } else {
                Log.meeting.info("""
                    live transcript skipped \(skippedSeconds, format: .fixed(precision: 1), privacy: .public)s
                    """)
            }
        }
        micTranscriber = nil
        systemTranscriber = nil

        await writer?.finish()
        // The finished verdict, once the writer has flushed and said what it
        // saved. Decided on the final counters: a verdict taken before the
        // flush judges the meeting on samples that were still in memory.
        if let saved = writer?.resourceSnapshot() {
            lastWriterSnapshot = saved
            recordSavedAudioCoverage(saved, isFinal: true)
        }
        updateCoverageWarning(
            now: meeting.end ?? Date(),
            isRecording: false,
            expectsSystem: systemAudioProblem == nil,
            systemTrackRequired: systemTrackRequired)
        if let saved = writer?.resourceSnapshot() {
            lastWriterSnapshot = saved
            recordSavedAudioCoverage(saved)
        }
        if let saved = await writer?.resourceSnapshot(), saved.writtenFrames > 0 {
            var integrity = meeting.captureIntegrity ?? .init()
            integrity.recordCaptured(until: startedAt.addingTimeInterval(Double(saved.writtenFrames) / ChunkedTranscriber.sampleRate))
            meeting.captureIntegrity = integrity
            persistMeeting()
        }
        let writerFailed = await writer?.didFail ?? false
        writer = nil
        refreshFrameShapeSnapshot()
        let lostCapture = captureDrops.hasLoss
        let hasAudio = audioFileHasContent
        let savedAudioComplete = meeting.captureIntegrity?.hasKnownSavedAudioLoss(on: .mic) != true
            && meeting.captureIntegrity?.hasKnownSavedAudioLoss(on: .system) != true
        let recoverDroppedAudio = skippedSeconds > 0.01 && hasAudio && !writerFailed && savedAudioComplete
        if Self.hasUnrecoverableLoss(
            capturedDrop: lostCapture,
            skippedSeconds: skippedSeconds,
            hasAudio: hasAudio && savedAudioComplete,
            writerFailed: writerFailed,
            hasTranscript: !segments.isEmpty,
            audioProblem: audioProblem != nil
        ) {
            audioProblem = "Some speech could not be saved. This meeting's transcript is incomplete."
            meeting.status = .failed("Some speech could not be saved; the transcript is incomplete.")
            persistMeeting()
            reportHealthIssue(.captureGap)
        }

        // M-16c: an exit path always writes the file, whatever the throttle had pending.
        flushTranscript()
        // M-16a: the drain after Stop is a stage span, not a log line. Counts
        // only — no transcript text ever rides in a span note.
        LatencyTrace.record(
            .meetingDrain,
            seconds: Date().timeIntervalSince(began),
            note: "segments=\(segments.count)"
        )

        // Everything after the transcript is handed to `MeetingPipeline` rather than awaited
        // here. Identifying speakers and summarising a long meeting are each minutes of
        // model time, and a `stop()` that waited would keep this session — and therefore the
        // Record button — alive for all of them.
        // An incomplete transcript must remain visibly failed. The usual pipeline
        // would advance it to diarization/notes and make the loss look successful.
        if !meeting.status.isFailure, writerFailed {
            // The live ASR may have continued after the file stopped. A final pass
            // over that partial file can pass its 60% word threshold and erase the
            // unsaved tail, so notes use the complete live transcript instead.
            meeting.transcriptPass = "live-only:audio-incomplete"
            persistMeeting()
            meeting = MeetingPipeline.afterDiarizing(meeting, store: store)
        } else if !meeting.status.isFailure {
            meeting = MeetingPipeline.afterTranscribing(
                meeting, store: store, recoverDroppedAudio: recoverDroppedAudio,
                finalService: finalTranscriptServiceForTesting)
        }

        Log.meeting.info("""
            finished "\(self.meeting.title, privacy: .public)" — \
            \(self.segments.count, privacy: .public) segment(s)
            """)
        isStopping = false
    }

    /// Stops everything without waiting, for app termination. Whatever has already been
    /// transcribed is saved; anything still inside Parakeet is not.
    ///
    /// M-08: the meeting is left where the next launch resumes it, not written off here.
    /// Anything the pipeline can still read — a transcript, or an audio file with content
    /// that the final pass can re-transcribe — becomes `.transcribing`, and only a meeting
    /// with neither is failed. Marking it `.done` instead is what left a recording with no
    /// speaker names and no notes, and a temporary `audio.caf` nothing would ever release:
    /// `pkill` (which `make install` sends) skips `applicationWillTerminate`, but a normal
    /// Quit arrives here and used to lose the meeting all the same.
    func endAbruptly() {
        startCancelled = true
        // The resume harness injects already-transcribed segments without opening
        // capture; those still need the same final file flush as a live session.
        guard hasBegunCapture || !segments.isEmpty else { return }
        guard meeting.status == .recording else { return }

        tapRetry?.cancel()
        tapRetry = nil
        resourceHealthTask?.cancel()
        resourceHealthTask = nil
        captureHub.unsubscribe(.meeting)
        systemCapture.stop()
        clock?.cancel()
        clock = nil
        captureDrops.markClosing()
        micContinuation?.finish()
        systemContinuation?.finish()
        micDrain?.cancel()
        systemDrain?.cancel()

        // External producers publish these facts before their MainActor warning
        // callbacks. Quit must persist what is already known without waiting for
        // that callback or the next health poll.
        let saved = writer?.resourceSnapshot()
        if let saved {
            lastWriterSnapshot = saved
            recordSavedAudioCoverage(saved)
            if saved.writeFailed { reportHealthIssue(.audioWriteFailure) }
        }
        refreshFrameShapeSnapshot()
        if captureDrops.hasLoss { reportCaptureGap() }
        meeting.end = Date()
        var integrity = meeting.captureIntegrity ?? .init()
        if let saved, saved.writtenFrames > 0 {
            integrity.recordCaptured(until: startedAt.addingTimeInterval(
                Double(saved.writtenFrames) / ChunkedTranscriber.sampleRate))
        }
        integrity.markInterrupted(at: meeting.end!, lastCapturedAt: integrity.lastCapturedAt)
        meeting.captureIntegrity = integrity
        // The finished verdict. A recording that ended is judged on what was
        // saved, and "we cannot confirm it" is the honest answer when the
        // measurement never ran — which is a different answer from "all of it
        // was saved", and the one an old meeting deserves.
        updateCoverageWarning(
            now: meeting.end!,
            isRecording: false,
            expectsSystem: systemAudioProblem == nil,
            systemTrackRequired: systemTrackRequired)
        switch MeetingStore.resumeAction(
            for: .recording,
            hasTranscript: !segments.isEmpty,
            hasAudio: audioFileHasContent
        ) {
        case .fail(let message):
            meeting.status = .failed(message)
        case .finalPass, .pipelineAfterTranscript, .diarize, .notes, .extractAgain, .none:
            meeting.status = .transcribing
        }
        // M-16c: a throttle must never cost a crash-recoverable transcript, and this is
        // the path a SIGTERM takes. Whatever the last write had pending is flushed here.
        flushTranscript()
        persistMeeting()
    }

    /// Whether the writer has put anything on disk yet. The pass can only recover speech
    /// from a file with content, so a meeting whose writer never got a frame is the same
    /// as one with no recording at all.
    var audioFileHasContent: Bool {
        guard let name = meeting.audioFileName else { return false }
        let url = store.directory(for: meeting.id).appendingPathComponent(name)
        return ((try? AVAudioFile(forReading: url).length) ?? 0) > 0
    }


    // MARK: - System tap (M-09)

    /// The tap is retried while the meeting records: every `tapRetryInterval`, at most
    /// `maxTapRetries` times. A tap without the grant returns silence, not an error, so
    /// a retry cannot detect the missing grant and must not loop on one — this answers
    /// start *errors and timeouts* only. Stops on Stop, abort, quit, or after the final
    /// failure (logged once).
    static let tapRetryInterval: Duration = .seconds(30)
    static let maxTapRetries = 10





    // MARK: - Internals




















}

struct MeetingAudioPacket: Sendable {
    let samples: [Float]
    let startFrame: Int
}

/// The session answers the coverage reader: the capture facts and the
/// frame-shape drift verdict the class already produces are what
/// `MeetingCaptureCoverage.evidence(from:)` reads.
extension MeetingSession: CaptureCoverageSource {}

/// Capture callbacks cannot hop to the main actor to count loss. Keep one small,
/// synchronized count per session and ask the UI to surface the first gap.
final class MeetingCaptureDrops: @unchecked Sendable {
    let lock = NSLock()
    var streamFrames = 0
    var firstLossAt: Date?
    var hubBuffers = 0
    var lastMicAt: Date?
    var lastSystemAt: Date?
    var capturedUntil: Date?
    var deferLive = false
    /// True once the recording is being closed. A stream that ends then is the
    /// teardown, not a mid-meeting loss: the in-flight buffer it drops is the
    /// last one, and counting it would mark a healthy meeting as interrupted.
    var isClosing = false

    struct Snapshot: Sendable {
        var streamFrames: Int64
        var firstLossAt: Date?
        var hubBuffers: Int
        var lastMicAt: Date?
        var lastSystemAt: Date?
        var capturedUntil: Date?
    }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(streamFrames: Int64(streamFrames), firstLossAt: firstLossAt, hubBuffers: hubBuffers,
                        lastMicAt: lastMicAt, lastSystemAt: lastSystemAt, capturedUntil: capturedUntil)
    }

    /// Marks the capture lanes as closing for the stop.
    func markClosing() {
        lock.lock()
        isClosing = true
        lock.unlock()
    }

    /// Whether the capture lanes are closing.
    var closing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosing
    }

    func observe(_ packet: MeetingAudioPacket, from source: AudioSource, beganAt: Date) {
        guard !packet.samples.isEmpty else { return }
        let end = beganAt.addingTimeInterval(Double(packet.startFrame + packet.samples.count) / ChunkedTranscriber.sampleRate)
        lock.lock()
        if source == .mic { lastMicAt = Date() } else { lastSystemAt = Date() }
        capturedUntil = max(capturedUntil ?? end, end)
        lock.unlock()
    }

    func setLiveTranscriptionDeferred(_ value: Bool) {
        lock.lock()
        deferLive = value
        lock.unlock()
    }

    var isLiveTranscriptionDeferred: Bool {
        lock.lock()
        defer { lock.unlock() }
        return deferLive
    }

    func addStreamFrames(_ frames: Int) -> Bool {
        lock.lock()
        let wasClear = streamFrames == 0 && hubBuffers == 0
        if frames > 0 {
            if firstLossAt == nil { firstLossAt = Date() }
            let sum = streamFrames.addingReportingOverflow(frames)
            streamFrames = sum.overflow ? .max : sum.partialValue
        }
        lock.unlock()
        return wasClear && frames > 0
    }

    func addHubBuffers(_ count: Int) -> Bool {
        lock.lock()
        let wasClear = streamFrames == 0 && hubBuffers == 0
        if count > 0 {
            if firstLossAt == nil { firstLossAt = Date() }
            let sum = hubBuffers.addingReportingOverflow(count)
            hubBuffers = sum.overflow ? .max : sum.partialValue
        }
        lock.unlock()
        return wasClear && count > 0
    }

    var hasLoss: Bool {
        lock.lock()
        let result = streamFrames > 0 || hubBuffers > 0
        lock.unlock()
        return result
    }
}

/// M-16c: when `transcript.json` is written while a meeting records.
///
/// The file is the meeting's crash record — `MeetingStore.resumeAction` decides from it
/// whether there is anything to resume — so it cannot be written rarely. But rewriting
/// the whole thing on every 2–5 s segment is the wrong kind of careful: a two-hour
/// meeting is ≈2,700 writes of a file that ends at half a megabyte, so the disk absorbs
/// roughly a gigabyte of rewriting to protect a record nobody reads until something went
/// wrong. The compromise is one write per interval, a trailing write so the newest
/// segment is never more than one interval from disk, and an unconditional flush on
/// every exit path — so a crash costs at most `interval` seconds of speech.
///
/// Pure, so `MeetingSession` and `--selftest-meeting-resume` decide by the same rule
/// and the case that pins the count also pins the interval.
struct TranscriptSaveThrottle {
    /// The task's number, and a limit: a crash may cost at most this much unwritten
    /// speech, and the old comment's argument ("a two-hour meeting that loses
    /// everything at minute 118") holds at a 5 s interval.
    static let interval: TimeInterval = 5

    /// When the file was last written, on the same clock as `now`. Nil before the first.
    var lastWrite: TimeInterval?
    /// Segments have arrived that the file does not have yet.
    var pending = false

    /// A segment is waiting to be in the file.
    mutating func markPending() { pending = true }

    /// The file holds everything again.
    mutating func recordWrite(at now: TimeInterval) {
        lastWrite = now
        pending = false
    }

    /// The rule on its own, so the table in the self-test reads as the specification:
    /// never write an unchanged file, write the first segment at once, and after that
    /// only once the interval has passed.
    func shouldWrite(at now: TimeInterval) -> Bool {
        Self.shouldWrite(now: now, lastWrite: lastWrite, pending: pending)
    }

    static func shouldWrite(now: TimeInterval, lastWrite: TimeInterval?, pending: Bool) -> Bool {
        guard pending else { return false }
        guard let lastWrite else { return true }
        return now - lastWrite >= interval
    }

    /// How long a trailing write should wait, so it lands when the next segment would.
    static func secondsUntilDue(now: TimeInterval, lastWrite: TimeInterval?) -> TimeInterval {
        guard let lastWrite else { return 0 }
        return max(0, interval - (now - lastWrite))
    }
}

enum MeetingError: LocalizedError {
    case microphoneDenied
    case noAudioFormat
    case alreadyRecording
    case startCancelled

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            "Microphone access is off. Enable it in System Settings ▸ Privacy & Security ▸ Microphone."
        case .noAudioFormat:
            "No compatible audio format available for meeting capture."
        case .alreadyRecording:
            "A meeting is already being recorded."
        case .startCancelled:
            "Meeting recording startup was cancelled."
        }
    }
}
