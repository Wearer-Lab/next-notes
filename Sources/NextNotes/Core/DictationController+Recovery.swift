import NextNotesDictionary
import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog

extension DictationController {
    func cancelDictation() {
        captureDrainTask = nil
        activeCaptureDrainTask = nil
        pendingPromotedStream = nil
        // The hold's one outcome row, filed before the slots are cleared (D-01b). A
        // cancel with no hold in flight finds `outcomeReported` still true and files
        // nothing; a cancel mid-tail wins over the tail's own finish, whose report the
        // same guard then refuses.
        reportOutcome(.cancelled)
        if var queued = queuedHold {
            queuedHold = nil
            queued.keyDownToCaptureTrace?.end(note: "cancelled")
            queued.keyDownToCaptureTrace = nil
            reportQueuedOutcome(&queued, result: .cancelled)
            queued.audioContinuation?.finish()
            if let qEngine = queued.engine {
                Task { await qEngine.finish() }
            }
        }
        let releasing = session
        session = mintSession()
        AudioCaptureHub.shared.unsubscribe(.dictation)
        isCapturingAudio = false
        releasedDuringStartup = nil
        audioCounter = nil
        audioContinuation?.finish()
        audioContinuation = nil
        feedTask?.cancel()
        feedTask = nil
        consumeTask?.cancel()
        consumeTask = nil
        // D-12: nothing this hold was tidying behind the key is wanted any more.
        dropIncrementalCleanup()

        let engine = self.engine
        self.engine = nil
        Task { @MainActor in
            await engine?.finish()
            await self.releaseASRLane(for: releasing)
        }

        state = .idle
        transcript = ""
        level = 0
        firstPartialTrace = nil
        keyDownToCaptureTrace?.end(note: "cancelled")
        keyDownToCaptureTrace = nil
        recordingIntent = .dictation
        showCommandMode(nil)
    }

    // MARK: - Helpers

    /// Replays the recording through every engine and files the results as one group.
    ///
    /// Nothing is injected in this mode — the point is to read the outputs side by side,
    /// and typing one of them into whatever had focus would be a surprise.
    func runComparison() async {
        let chunks = recorded
        recorded.removeAll(keepingCapacity: false)

        guard !chunks.isEmpty, let holdStarted, let releasedAt else {
            reportOutcome(.compare)
            state = .idle
            transcript = ""
            return
        }

        transcript = "Running both engines…"

        let group = UUID().uuidString
        let held = releasedAt.timeIntervalSince(holdStarted)

        // Filed one at a time as each engine finishes, so the window fills in progressively
        // rather than snapping both rows into place at the end.
        let results = await EngineComparison.run(chunks: chunks) { result in
            record(
                DictationRun(
                    date: releasedAt,
                    engine: result.engine,
                    audioSeconds: held,
                    processSeconds: result.seconds,
                    text: result.text,
                    group: group
                )
            )
        }

        for result in results {
            Log.speech.info("""
                compare · \(result.engine, privacy: .public): \
                \(result.seconds, format: .fixed(precision: 2))s — \
                \(result.text, privacy: .public)
                """)
        }

        // Wispr Flow, if its hotkey was held for this same utterance. It transcribes in the
        // cloud, so its row lands after both local engines have already finished — the wait
        // happens here rather than blocking the rows above from appearing.
        if WisprReader.isInstalled {
            transcript = "Waiting for Wispr Flow…"
            if let wispr = await WisprReader.result(after: holdStarted, timeout: 8) {
                record(
                    DictationRun(
                        date: releasedAt,
                        engine: wispr.engine,
                        audioSeconds: held,
                        processSeconds: wispr.seconds,
                        text: wispr.text,
                        group: group
                    )
                )
                Log.speech.info("""
                    compare · \(wispr.engine, privacy: .public): \
                    \(wispr.seconds, format: .fixed(precision: 2))s — \
                    \(wispr.text, privacy: .public)
                    """)
            } else {
                Log.speech.info("compare · Wispr Flow: no result (hotkey not held, or timed out)")
            }
        }

        reportOutcome(.compare)
        self.holdStarted = nil
        self.releasedAt = nil
        isComparing = false
        state = .idle
        transcript = ""

        if Settings.shared.soundEnabled { NSSound(named: "Glass")?.play() }
    }

    /// Files the finished utterance for the dashboard.
    ///
    /// `processSeconds` is measured from key release, not from capture start — that's the
    /// wait the user actually experiences, and it's the only number on which a streaming
    /// engine and a batch engine can be compared honestly.
    ///
    /// `runID` is the id the tail's usage rows join on (P0-20c). Command Mode passes none:
    /// it is not a dictation pass, so it files a run with a fresh id and no usage row.
    func recordRun(
        text: String,
        corrections: [AppliedCorrection] = [],
        cleanup: CleanupRecord? = nil,
        runID: UUID? = nil
    ) {
        guard let holdStarted, let releasedAt else { return }
        record(
            DictationRun(
                id: runID ?? UUID(),
                date: releasedAt,
                engine: engineName,
                audioSeconds: releasedAt.timeIntervalSince(holdStarted),
                processSeconds: Date().timeIntervalSince(releasedAt),
                text: text,
                corrections: corrections.isEmpty ? nil : corrections,
                cleanup: cleanup
            )
        )
        self.holdStarted = nil
        self.releasedAt = nil
    }

    /// Light smoothing so the waveform glides instead of strobing at buffer rate.
    func updateLevel(_ new: Float) {
        level += (new - level) * 0.35
    }

    /// The one way back to rest after anything went wrong.
    ///
    /// Every exit from here leaves the microphone closed, the slots empty and the state
    /// machine on its way to `.idle` — a dictation that says what went wrong and stops is
    /// the whole point of bounding the waits above.
    ///
    /// `keepsAudio` decides whether the hold's recording is moved into the one "Try
    /// again" slot before the slots are cleared (D-03). True for every path where the
    /// words are nowhere else; false when they have already been delivered somewhere.
    ///
    /// `result` names the outcome class explicitly at every call site (D-01b) — never
    /// parsed out of the message, which is written for the user and reworded freely.
    /// The hold's one row is filed here, while the counter and the tail stashes are
    /// still reachable.
    func fail(
        _ message: String,
        keepsAudio: Bool = true,
        result: DictationHoldResult
    ) {
        captureDrainTask = nil
        // Plain `message`, not an interpolated `OSLogMessage`: the seam takes a `String`,
        // and the production closure is the one that applies the redaction.
        log.appError(message)
        // A Command Mode hold keeps its own card rather than handing the message to the
        // dictation error state. Gated on what this hold is rather than on whether a card is
        // up, so a leftover message from an earlier hold cannot claim an ordinary dictation's
        // failure — that one goes to `.error`, which the island now draws with its words on.
        if recordingIntent.kind == .command { showCommandMode(.problem(message)) }
        // Before anything below disowns the slots: this is the only moment the recording
        // is still reachable, and it is what "Try again" plays.
        if keepsAudio { keepForRetry(audioCounter) }
        // The hold's one outcome row, while the counter and the stashes are alive.
        reportOutcome(result)
        // Anything still in flight for this hold is disowned rather than awaited: `fail` is
        // reached *because* something did not come back.
        let releasing = session
        session = mintSession()
        audioContinuation?.finish()
        audioContinuation = nil
        feedTask?.cancel()
        feedTask = nil
        // D-12: a hold whose transcript will never be typed must not leave the model
        // working on its sentences behind the error card.
        dropIncrementalCleanup()
        let engine = self.engine
        self.engine = nil
        if let engine {
            Task { @MainActor in
                await engine.finish()
                await self.releaseASRLane(for: releasing)
            }
        } else {
            Task { @MainActor in
                await self.releaseASRLane(for: releasing)
            }
        }
        consumeTask?.cancel()
        consumeTask = nil
        firstPartialTrace = nil
        keyDownToCaptureTrace?.end(note: "failed")
        keyDownToCaptureTrace = nil
        // D-13 / F-02: if a second hold was queued during `.finishing`, promote it
        // rather than cutting its microphone or trapping it behind the prior hold's error.
        if let queued = queuedHold {
            queuedHold = nil
            promoteQueuedHold(queued)
            return
        }
        activeCaptureDrainTask = nil
        pendingPromotedStream = nil
        AudioCaptureHub.shared.unsubscribe(.dictation)
        isCapturingAudio = false
        releasedDuringStartup = nil
        audioCounter = nil
        state = .error(message)
        transcript = ""
        level = 0
        isComparing = false
        recordingIntent = .dictation
        origin = nil
        OutputProfileStore.shared.clearCapturedTarget()
        ScreenContextStore.shared.clearCaptured()
        holdStarted = nil
        releasedAt = nil

        // A hold started from this card, or a newer failure, keeps its own 3 s:
        // a stale timer must clear neither.
        errorToken &+= 1
        let token = errorToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.errorToken == token else { return }
            if case .error = state { state = .idle }
        }
    }

    /// Releases the controller-owned Apple ASR lane when it still belongs to
    /// `session`. No-op for Parakeet (engine-owned) or a superseded id.
    func releaseASRLane(for session: Int) async {
        guard asrLaneSession == session, let id = asrLaneID else { return }
        asrLaneID = nil
        asrLaneSession = 0
        await ComputeScheduler.shared.release(id)
    }
}
