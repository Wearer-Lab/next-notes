import NextNotesDictionary
import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog
import NextNotesContextCore

extension DictationController {
    func promoteQueuedHold(_ queued: QueuedHold) {
        session = queued.session
        let session = self.session
        recordingIntent = .dictation
        isComparing = false
        showCommandMode(nil)
        origin = queued.origin
        if let target = queued.target {
            OutputProfileStore.shared.capture(target)
        } else {
            OutputProfileStore.shared.clearCapturedTarget()
        }
        let contextOrigin = origin?.app.bundleIdentifier == AppIdentity.bundleIdentifier ? nil : origin
        ScreenContextStore.shared.beginCapture(
            for: queued.target,
            processID: contextOrigin?.app.processIdentifier,
            originBundleID: contextOrigin?.app.bundleIdentifier
        )

        audioCounter = queued.audioCounter
        holdStarted = queued.holdStarted
        releasedAt = queued.releasedAt
        holdID = queued.holdID
        latestDelivery = nil
        outcomeReported = queued.outcomeReported
        holdKeyUpAt = queued.holdKeyUpAt
        holdMsAtKeyUp = queued.holdMsAtKeyUp
        lastHoldWords = 0
        lastHoldCleanupRecord = nil
        lastHoldCleanupTimedOut = false
        firstFinishingPreviewAt = nil
        keyDownToCaptureSeconds = queued.keyDownToCaptureSeconds
        keyDownToCaptureTrace = queued.keyDownToCaptureTrace
        isCapturingAudio = queued.isCapturingAudio
        captureDrainTask = queued.captureDrainTask
        audioContinuation = queued.audioContinuation
        engine = queued.engine
        pendingPromotedStream = queued.audioStream
        engineName = Settings.shared.engine.displayName
        transcript = ""
        firstPartialTrace = nil
        dropIncrementalCleanup()
        if queued.isReleased {
            releasedDuringStartup = session
            finishingStage = .transcribing
            state = .finishing
        } else {
            releasedDuringStartup = nil
            state = .starting
        }

        let setupTask = queued.setupTask
        Task { @MainActor in
            if let setupTask {
                let ready = await setupTask.value
                guard ready, self.session == session else { return }
            }
            guard self.session == session,
                  let engine = self.engine,
                  let audioStream = self.pendingPromotedStream,
                  let audioContinuation = self.audioContinuation else {
                return
            }
            self.pendingPromotedStream = nil

            let outcome = await withBoundedWait(limits.startup) { () -> StartOutcome in
                do { return .started(try await engine.start()) }
                catch { return .failed(DictationErrorText.plain(error)) }
            }
            guard self.session == session else {
                audioContinuation.finish()
                await engine.finish()
                return
            }

            let chunkStream: AsyncThrowingStream<TranscriptionChunk, Error>
            switch outcome {
            case .started(let stream):
                chunkStream = stream
            case .failed(let reason):
                self.engine = nil
                fail(reason, result: .failed(.startup))
                return
            case nil:
                self.engine = nil
                Task { await engine.finish() }
                fail("The speech model didn't finish loading in time. If it is still downloading, let Settings ▸ Models finish first.",
                     result: .failed(.startupTimeout))
                return
            }

            var appleLane: UUID?
            if engine is AppleSpeechEngine {
                appleLane = await ComputeScheduler.shared.acquire(.realtimeASR)
            }
            guard self.session == session else {
                if let appleLane {
                    await ComputeScheduler.shared.release(appleLane)
                }
                audioContinuation.finish()
                await engine.finish()
                return
            }

            let audioCounter = self.audioCounter
            let feedTask = Task.detached(priority: .userInitiated) {
                for await chunk in audioStream {
                    audioCounter?.release(Int(chunk.buffer.frameLength))
                    await engine.feed(chunk)
                }
            }
            if let appleLane {
                self.asrLaneID = appleLane
                self.asrLaneSession = session
            }
            self.feedTask = feedTask

            self.consumeTask = Task { @MainActor in
                do {
                    for try await chunk in chunkStream {
                        guard self.session == session else { return }
                        await self.acceptTranscriptChunk(chunk, session: session)
                    }
                } catch {
                    guard self.session == session else { return }
                    self.fail(DictationErrorText.plain(error), result: .failed(.engine))
                }
            }

            if releasedDuringStartup == session {
                await runTail(session: session, audio: self.audioCounter)
                return
            }

            self.incrementalCleanup = makeIncrementalCleanup()
            self.state = .listening
            self.firstPartialTrace = LatencyTrace.start(.dictationSpeechToFirstPartial)
            if Settings.shared.soundEnabled { NSSound(named: "Tink")?.play() }
        }
    }

    /// Handles a setup failure for a queued hold either before or after promotion.
    func failQueuedHold(session qSession: Int, message: String, result: DictationHoldResult) {
        if self.session == qSession {
            fail(message, result: result)
            return
        }
        guard var queued = queuedHold, queued.session == qSession else { return }
        queuedHold = nil
        log.appError(message)
        queued.keyDownToCaptureTrace?.end(note: "failed")
        queued.keyDownToCaptureTrace = nil
        reportQueuedOutcome(&queued, result: result)
    }

    /// Files the single outcome row for a queued hold that ended before promotion.
    func reportQueuedOutcome(_ queued: inout QueuedHold, result: DictationHoldResult) {
        guard !queued.outcomeReported else { return }
        queued.outcomeReported = true
        let now = Date()
        var counts: [String: Int] = [:]
        if let releasedAt = queued.releasedAt {
            counts["holdMs"] = Self.millisecondsBetween(queued.holdStarted, releasedAt)
        } else {
            counts["holdMs"] = Self.millisecondsBetween(queued.holdStarted, now)
        }
        if let capture = queued.keyDownToCaptureSeconds {
            counts["keyDownToCaptureMs"] = Int((capture * 1_000).rounded())
        }
        counts["words"] = 0
        counts["capturedFrames"] = queued.audioCounter.frames
        counts["droppedHubBuffers"] = queued.audioCounter.hubDropCount
        counts["droppedStreamBuffers"] = queued.audioCounter.streamDropCount
        counts["cleanupTimedOut"] = 0
        let keyUpToOutcome: Duration?
        switch result {
        case .lostAtStartup, .cancelled:
            keyUpToOutcome = nil
        default:
            keyUpToOutcome = (queued.releasedAt ?? queued.holdKeyUpAt).map {
                .seconds(now.timeIntervalSince($0))
            }
        }
        outcomeSink(DictationHoldOutcome(
            holdID: queued.holdID,
            result: result,
            keyUpToOutcome: keyUpToOutcome,
            counts: counts,
            engine: Settings.shared.resolvedSpeechEngine
        ))
    }

    /// What `engine.start()` came back with, or didn't.
    enum StartOutcome: Sendable {
        case started(AsyncThrowingStream<TranscriptionChunk, Error>)
        case failed(String)
    }

    func endDictation(expected: RecordingKind? = nil) {
        // A release while the previous hold is `.finishing` and a second hold is queued
        // belongs to the queued hold (D-13 / F-02): close its pre-roll capture now so it
        // runs its tail as soon as it is promoted.
        if state == .finishing, var queued = queuedHold, !queued.isReleased {
            guard expected == nil || expected == .dictation else { return }
            queued.isReleased = true
            let keyUp = Date()
            queued.releasedAt = keyUp
            queued.holdKeyUpAt = keyUp
            queued.holdMsAtKeyUp = Self.millisecondsBetween(queued.holdStarted, keyUp)
            if queued.isCapturingAudio {
                let drain = Self.stopDictationCapture()
                queued.captureDrainTask = drain
                activeCaptureDrainTask = drain
                queued.isCapturingAudio = false
                isCapturingAudio = false
                level = 0
            }
            queuedHold = queued
            return
        }

        // `.finishing` is "active", so without this a second release during processing would
        // run the whole tail again — re-reading `transcript` before the first pass cleared
        // it and pasting the same utterance twice. The window is wide: Parakeet transcribes
        // inside `finish()`, and smart cleanup adds several seconds on top.
        guard state.isActive, state != .finishing else { return }
        guard expected == nil || recordingIntent.kind == expected else { return }

        // A release that lands while `.starting` (D-02): the pre-roll holds the
        // utterance, so the hold is transcribed instead of failed. The hub closes,
        // the finished stream ends after the kept buffers, and the start Task runs
        // the normal tail as soon as the engine is up.
        if case .starting = state {
            releasedDuringStartup = session
            let drain = Self.stopDictationCapture()
            captureDrainTask = drain
            activeCaptureDrainTask = drain
            isCapturingAudio = false
            level = 0
            if recordingIntent.kind == .command { showCommandMode(.rewriting) }
            let keyUp = Date()
            releasedAt = keyUp
            holdKeyUpAt = keyUp
            if let holdStarted {
                holdMsAtKeyUp = Self.millisecondsBetween(holdStarted, keyUp)
            }
            // Key-up before any partial: close the open speech→partial span rather than drop it.
            firstPartialTrace?.end(note: "key-up")
            firstPartialTrace = nil
            finishingStage = .transcribing
            state = .finishing
            return
        }

        finishingStage = .transcribing
        state = .finishing
        // The Command Mode card stops inviting an instruction the moment the key comes up;
        // everything after this point is the model working on what was already said.
        //
        // Gated on what *this* hold is, not on whether a card happens to be on screen. A
        // leftover message from an earlier hold used to make this branch announce that an
        // ordinary dictation was about to replace the user's selection, which was a lie.
        if recordingIntent.kind == .command { showCommandMode(.rewriting) }
        // Not cleared here: the tail still has to read the hold's audio to decide what an
        // empty transcript means, and `fail` has to keep it for "Try again". `finishIdle`,
        // `fail` and `cancelDictation` are what clear it, and each of them runs at the end
        // of a hold rather than at the start of its tail.
        let audio = audioCounter
        let drain = Self.stopDictationCapture()
        captureDrainTask = drain
        activeCaptureDrainTask = drain
        isCapturingAudio = false
        level = 0
        let keyUp = Date()
        releasedAt = keyUp
        holdKeyUpAt = keyUp
        if let holdStarted {
            holdMsAtKeyUp = Self.millisecondsBetween(holdStarted, keyUp)
        }
        // Key-up before any partial: close the open speech→partial span rather than drop it.
        firstPartialTrace?.end(note: "key-up")
        firstPartialTrace = nil
        let session = self.session

        Task { @MainActor in
            await runTail(session: session, audio: audio)
        }
    }

    /// The tail every finished hold runs: drain, transcribe, clean up, inject.
    ///
    /// Factored out of `endDictation` (D-02) so a release during `.starting` can run
    /// the same tail once the engine has started: the start Task calls this directly
    /// with the pre-roll it kept, while a release from `.listening` goes through the
    /// `Task` above. Either way the stream is already finished on entry, so the
    /// drain returns as soon as the kept audio is fed.
    ///
    /// `audio` is this hold's own counter, passed in rather than read back off the
    /// controller (D-03): the tail is what decides whether an empty transcript had
    /// speech in it, and a tail that outlived its hold must not ask a newer one.
    func runTail(session: Int, audio: DictationAudioCounter?) async {
        guard self.session == session else { return }
        // Drain every captured buffer into the engine before asking it to finalize,
        // or the tail of the utterance gets dropped.
        let audioContinuation = self.audioContinuation
        let feedTask = self.feedTask
        let engine = self.engine
        let consumeTask = self.consumeTask
        // A very early release can precede subscribe. Stop that late subscription here
        // too, then finish the stream only after its accepted packets have been yielded.
        let captureDrain = captureDrainTask ?? Self.stopDictationCapture()
        self.captureDrainTask = nil
        if activeCaptureDrainTask == nil { activeCaptureDrainTask = captureDrain }
        if queuedHold == nil { isCapturingAudio = false }
        // Which speech engine actually ran this hold, for the usage row. Read from the
        // engine rather than from the setting: a test injects its own, and the row should
        // name what ran rather than what the picker says today.
        let engineChoice = currentEngineChoice
        self.audioContinuation = nil
        self.feedTask = nil
        self.engine = nil
        self.consumeTask = nil

        let began = Date()
        // One id for the whole run: minted at key-down (`holdID`, D-01b) so `runs.jsonl`,
        // the P0-20c rows and the hold row share one correlation id.
        let runID = holdID
        let captureDrained = await captureDrain.value
        guard self.session == session else {
            audioContinuation?.finish()
            feedTask?.cancel()
            Task { await engine?.finish() }
            return
        }
        if !captureDrained {
            log.speechError("dictation capture did not drain its accepted audio before the deadline")
        }
        audioContinuation?.finish()
        _ = await withBoundedWait(limits.drain) { () -> Bool in
            await feedTask?.value
            return true
        }
        // The recording was kept at capture time (D-03), so the drain's answer is only
        // needed to know the audio reached the engine — and `recorded` is read back off
        // the hold's own counter so compare mode and "Try again" see the same buffers.
        recorded = audio?.kept ?? []
        let drained = Date().timeIntervalSince(began)
        // Same numbers the info log already prints — record them rather than a second clock.
        LatencyTrace.record(.dictationDrain, seconds: drained)

        // Prefer text already stabilized while the key was held. Streaming engines
        // (Apple always; Parakeet every ~2 s) keep `transcript` current — finish still
        // runs to close the session, but a timed-out finish must not wipe ready text.
        let stabilized = self.transcript

        // `finish()` and the transcript stream are one leg: with a batch-on-release
        // engine the transcription happens inside `finish()` and the stream yields once
        // at the end of it, so bounding them separately would only mean two ways to hang.
        // With near-streaming Parakeet, finish often reuses the last partial.
        let transcribed = await withBoundedWait(limits.transcribe) { () -> Bool in
            await engine?.finish()
            await consumeTask?.value
            return true
        } ?? false
        // Apple lane lives on the controller; Parakeet already released inside finish().
        await releaseASRLane(for: session)
        let transcribedAt = Date().timeIntervalSince(began)
        LatencyTrace.record(
            .dictationTranscribe,
            seconds: transcribedAt - drained,
            note: transcribed ? nil : "timeout"
        )
        if let releasedAt {
            LatencyTrace.record(
                .dictationKeyUpToASRFinal,
                seconds: Date().timeIntervalSince(releasedAt),
                note: transcribed ? nil : "timeout"
            )
        }
        if !transcribed {
            log.speechError("transcription did not finish within \(String(describing: self.limits.transcribe))")
        }

        guard self.session == session else { return }

        if isComparing {
            await runComparison()
            return
        }

        let raw = self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? stabilized
            : self.transcript
        // The row carries a count, never the text (D-01b). Stashed before the empty
        // guard so every exit below files it.
        lastHoldWords = Self.wordCount(raw)
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let capturedFrames = audio?.frames ?? 0
            if capturedFrames == 0 {
                fail("No microphone audio reached dictation. Check the selected input device, then try again.",
                     result: .failed(.noAudio))
                return
            }
            // A timed-out transcription leaves nothing to inject. The audio is kept —
            // "that recording was lost" was the truth only while nothing kept it.
            guard transcribed else {
                fail("Transcription didn\u{2019}t finish in time. That recording is kept, so you can try again.",
                     result: .failed(.transcribeTimeout))
                return
            }
            // Silence is the one thing the user must not be nagged about: an empty
            // transcript over an empty hold is nothing going wrong. Speech with no
            // words out is, and it is the case D-03 exists for — the hold used to go
            // quietly idle here and the words were gone (I1-05).
            //
            // 15 voiced 20 ms windows is 0.3 s above the meeting silence gate, reused
            // here rather than tuned: it is the number this codebase already treats as
            // "there was someone speaking" (kept limit I2 #33, never changed).
            if audio?.voicedFrames ?? 0 >= 15 {
                fail("I heard you but couldn\u{2019}t make out the words. Try again, or hold a little longer.",
                     result: .emptySpeech)
                return
            }
            // D-01b: a tap is a hold released almost immediately, or with too little
            // audio to have been a real utterance — D-04 pads such audio, so a tap can
            // reach this path transcribed-but-empty and still belongs to its own class.
            let holdMs = holdStarted.flatMap { started in
                releasedAt.map { $0.timeIntervalSince(started) }
            } ?? 0
            finishIdle(result: holdMs < 0.3 || capturedFrames < 4_800 ? .tap : .empty)
            return
        }

        if case .command(let selection) = recordingIntent {
            await applyCommand(raw, to: selection)
            return
        }

        // On a cleanup timeout the raw transcript is used rather than dropped: badly
        // punctuated text in the right field beats nothing at all.
        var cleaned = raw
        // Timed separately from the cleanup it feeds, because it used to be billed to it.
        // Scoring the screen names is arithmetic in this process and cleanup is a language
        // model; a tail that reads "cleanup 3.4s" when three of those seconds went on
        // narrowing sends whoever reads it to the wrong machine entirely.
        var narrowedAt = transcribedAt
        var cleanupTimedOut = false
        // Outside the cleanup block because the file tagging below reads it too.
        var screen = ScreenContext.empty
        // Filled in by the pass itself and filed on the run below, so the Dictation
        // history can say what happened to these words rather than only what came out.
        var cleanupRecord: CleanupRecord?
        // Tags require the same captured names even when semantic polishing is off.
        if Settings.shared.cleanupEnabled || tagsFileReferences {
            screen = await screenNames(mentionedIn: raw)
            narrowedAt = Date().timeIntervalSince(began)
            guard self.session == session else { return }
        }
        if Settings.shared.cleanupEnabled {
            finishingStage = .tidying
            let trace = CleanupTrace()
            // D-12: what this hold tidied while the key was down. Taken here, after the
            // session guard above, so a superseded hold's work can never reach a tail that
            // is typing somebody else's words — the same rule the four slots above follow.
            var head: CleanupHead?
            if let session = self.incrementalCleanup { head = await session.head() }
            self.incrementalCleanup = nil
            var formatter: any TextFormatter
            let progressActive = LockedBox(true)
            if let cleanupPieces {
                formatter = cleanupPieces().pass(head)
            } else {
                formatter = activeFormatter(context: screen, trace: trace, head: head)
            }
            if let router = formatter as? CleanupRouter {
                formatter = router.reportingProgress { [weak self] text in
                    Task { @MainActor [weak self] in
                        guard progressActive.value else { return }
                        self?.showFinishingPreview(text, session: session)
                    }
                }
            }
            let finalFormatter = formatter
            let formatted = await LatencyCorrelation.$current.withValue(LatencyCorrelation(workID: runID)) {
                await withBoundedWait(limits.cleanup) { await finalFormatter.format(raw) }
            }
            if let formatted {
                cleaned = formatted
            } else {
                cleanupTimedOut = true
                trace.noteModelFailed(
                    reason: "tidying up took too long, so your words were used as spoken",
                    seconds: Date().timeIntervalSince(began) - narrowedAt
                )
                trace.noteOutput(raw, seconds: Date().timeIntervalSince(began) - narrowedAt)
                log.speechError("cleanup did not finish within \(String(describing: self.limits.cleanup)) — using the raw transcript")
            }
            // A queued progress callback cannot replace the completed or tagged text.
            progressActive.value = false
            showFinishingPreview(cleaned, session: session)
            cleanupRecord = trace.snapshot
        }
        // Stashed for the hold row (D-01b): whether the cleanup pass hit its deadline,
        // and whether a staged session was there when the model was asked (D-01a's
        // field, absent from the row when no model ran).
        lastHoldCleanupTimedOut = cleanupTimedOut
        lastHoldCleanupRecord = cleanupRecord

        // The split, every time, at info level. `runs.jsonl` records one number for the
        // whole tail, and a run that took three minutes when it should have taken two
        // seconds is not diagnosable from one number: draining, transcribing, narrowing the
        // screen names and cleaning up are four different machines and any of them can be
        // the slow one.
        let cleanedAt = Date().timeIntervalSince(began)
        LatencyTrace.record(.dictationNames, seconds: narrowedAt - transcribedAt)
        LatencyTrace.record(
            .dictationCleanup,
            seconds: cleanedAt - narrowedAt,
            note: cleanupTimedOut ? "timeout" : nil
        )
        LatencyTrace.record(
            .dictationASRFinalToCleanup,
            seconds: cleanedAt - transcribedAt,
            note: cleanupTimedOut ? "timeout" : nil
        )
        Log.speech.info("""
            dictation tail · drain \(drained, format: .fixed(precision: 2))s · \
            transcribe \(transcribedAt - drained, format: .fixed(precision: 2))s · \
            names \(narrowedAt - transcribedAt, format: .fixed(precision: 2))s · \
            cleanup \(cleanedAt - narrowedAt, format: .fixed(precision: 2))s
            """)

        guard self.session == session else { return }

        // The dictionary runs last, and runs regardless of the cleanup setting. Biasing
        // only raises the odds of the right word; this is the pass that guarantees it,
        // so it must not be something the user can accidentally switch off.
        let (corrected, corrections) = DictionaryStore.shared.corrector.apply(to: cleaned)
        if !corrections.isEmpty {
            Log.speech.info("dictionary · \(corrections.count, privacy: .public) correction(s) applied")
        }

        // Last text pass before injection: after the dictionary, so a correction can fix a
        // misheard word inside a file name first, and with nothing after it that could
        // rewrite the reference it writes.
        let output = await tagFileReferences(in: corrected, screen: screen)
        guard self.session == session else { return }
        showFinishingPreview(output, session: session)

        // Recorded before injection, deliberately. If the text cannot be placed, the
        // Dictation list is the other way back to it, and an utterance that is hard to
        // deliver is exactly the one worth having filed.
        //
        // The key-held time is read here because `recordRun` clears both dates at the end.
        let heldSeconds = holdStarted.flatMap { started in
            releasedAt.map { $0.timeIntervalSince(started) }
        }
        let keyUp = releasedAt
        recordRun(text: output, corrections: corrections, cleanup: cleanupRecord, runID: runID)

        let injectBegan = Date()
        await injectionQueue.acquire()
        let outcome: TextInjector.Outcome
        if let insert {
            outcome = await insert(output, origin)
        } else {
            outcome = await TextInjector.insert(
                output,
                returningTo: origin,
                whileCurrent: { [weak self] in self?.session == session }
            )
        }
        await injectionQueue.release()
        // The insertion path can await activation and pasteboard delivery. A cancel may
        // end this hold and a new press may take the controller's single microphone slot
        // while that await is suspended. The old tail must leave the new hold untouched.
        guard self.session == session else { return }
        let injectSeconds = Date().timeIntervalSince(injectBegan)
        // Publish the actual outcome while this tail still owns the session, before
        // the existing asynchronous metrics read. No destination is guessed later.
        if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch outcome {
            case .inserted:
                latestDelivery = Delivery(id: holdID, text: output, kind: .inserted)
            case .copiedByChoice:
                latestDelivery = Delivery(id: holdID, text: output, kind: .copied)
            case .superseded, .couldNotReturn:
                break
            }
        }
        LatencyTrace.record(.dictationCleanupToInjection, seconds: injectSeconds)
        if let keyUp {
            LatencyTrace.record(
                .dictationKeyUpToInjection,
                seconds: Date().timeIntervalSince(keyUp)
            )
        }

        // P0-20c: the durable rows, written after injection so the asr row carries the
        // injection stage. `usage.record` only enqueues, so nothing here waits on disk,
        // and the numbers are the tail's own — the same ones the info line above prints.
        if let heldSeconds {
            // F-01: what the start waited for the shared ASR lane, read off the engine that
            // ran this hold rather than measured here — the wait happened inside its acquire
            // and is gone by the time this row is assembled. A hold whose engine is gone
            // (superseded, or compare mode) has no wait to report and files 0.
            let laneWait = await engine?.startLaneWait ?? 0
            for row in UsageRecord.dictationRows(
                runID: runID,
                engine: engineChoice,
                audioSeconds: heldSeconds,
                drained: drained,
                transcribedAt: transcribedAt,
                narrowedAt: narrowedAt,
                cleanedAt: cleanedAt,
                injectSeconds: injectSeconds,
                transcribed: transcribed,
                cleanup: cleanupRecord,
                cleanupTimedOut: cleanupTimedOut,
                laneWait: laneWait
            ) {
                usage.record(row)
            }
        }

        // The metrics read is an actor hop. A canceled tail keeps its own usage,
        // but cannot finish or fail the next hold.
        guard self.session == session else { return }
        switch outcome {
        case .superseded:
            return
        case .inserted:
            // The words landed, so an earlier failed hold is no longer the one worth
            // keeping (D-03).
            lastFailedHold = nil
            if Settings.shared.soundEnabled { NSSound(named: "Pop")?.play() }
            finishIdle(result: .inserted)

        case .copiedByChoice:
            // The setting asked for this, so it is a success and gets the success
            // sound. Saying "that went to your clipboard" every time would be nagging
            // someone about a choice they already made.
            lastFailedHold = nil
            if Settings.shared.soundEnabled { NSSound(named: "Pop")?.play() }
            finishIdle(result: .copied)

        case .couldNotReturn(let appName):
            // Not silent. The old behaviour here was to paste into whatever the user
            // had switched to — or nowhere — and say nothing, which is indistinguishable
            // from the app losing the recording.
            //
            // `keepsAudio: false`: the words are on the clipboard, so nothing is lost and
            // a "Try again" here would type the same sentence in twice.
            fail("Couldn't switch back to \(appName). That dictation is on your clipboard.",
                 keepsAudio: false, result: .failed(.couldNotReturn))
        }
    }

    /// The one way back to rest after a successful run. `result` files the hold's one
    /// usage row (D-01b) first — the counter and the stashed tail numbers are read
    /// here, before anything below clears them.
    func finishIdle(result: DictationHoldResult) {
        captureDrainTask = nil
        reportOutcome(result)
        // D-13 / F-02: if a second hold was queued during `.finishing`, promote it
        // without unsubscribing `.dictation` so its pre-roll microphone stays intact.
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
        level = 0
        state = .idle
        transcript = ""
        firstPartialTrace = nil
        keyDownToCaptureTrace = nil
        recordingIntent = .dictation
        showCommandMode(nil)
        origin = nil
        OutputProfileStore.shared.clearCapturedTarget()
        ScreenContextStore.shared.clearCaptured()
    }

    // MARK: - Outcome rows (D-01b)

    /// Files the hold's exactly-one usage row, whatever happened.
    ///
    /// The counts are read here rather than carried through the hold, because the only
    /// reliable moment to read the counter and the tail's stashes is the moment the
    /// hold ends. `outcomeReported` makes the call idempotent: a cancel that lands
    /// mid-tail files the row first, and the tail's own finish then finds the guard
    /// closed — no path reports twice, and case g of `--selftest-dictation` pins that.
    ///
    /// Deliberately silent when no hold is in flight: a cancel or a deactivate with
    /// nothing running finds `outcomeReported` still true from the last hold.
    func reportOutcome(_ result: DictationHoldResult) {
        guard !outcomeReported else { return }
        outcomeReported = true
        let now = Date()
        var counts: [String: Int] = [:]
        if let holdMs = holdMillis(at: now) { counts["holdMs"] = holdMs }
        if let capture = keyDownToCaptureSeconds {
            counts["keyDownToCaptureMs"] = Int((capture * 1_000).rounded())
        }
        counts["words"] = lastHoldWords
        counts["capturedFrames"] = audioCounter?.frames ?? 0
        counts["droppedHubBuffers"] = audioCounter?.hubDropCount ?? 0
        counts["droppedStreamBuffers"] = audioCounter?.streamDropCount ?? 0
        counts["cleanupTimedOut"] = lastHoldCleanupTimedOut ? 1 : 0
        if let prewarmed = lastHoldCleanupRecord?.sessionPrewarmed {
            counts["sessionPrewarmed"] = prewarmed ? 1 : 0
        }
        let keyUpToOutcome: Duration?
        switch result {
        case .lostAtStartup, .cancelled:
            keyUpToOutcome = nil
        default:
            keyUpToOutcome = (releasedAt ?? holdKeyUpAt).map {
                .seconds(now.timeIntervalSince($0))
            }
        }
        outcomeSink(DictationHoldOutcome(
            holdID: holdID,
            result: result,
            keyUpToOutcome: keyUpToOutcome,
            counts: counts,
            engine: currentEngineChoice
        ))
    }

    /// Key-down → hold end, in milliseconds, for the row's `holdMs`. The live pair of
    /// dates wins while it is alive (a failure before key-up measures the hold so
    /// far); the key-up snapshot is what survives `recordRun` clearing both dates
    /// before `finishIdle` reports an inserted or copied hold.
    func holdMillis(at now: Date) -> Int? {
        if let holdStarted, let releasedAt {
            return Self.millisecondsBetween(holdStarted, releasedAt)
        }
        if let holdStarted {
            return Self.millisecondsBetween(holdStarted, now)
        }
        return holdMsAtKeyUp
    }

    /// One `dictation.press_refused` row per refused press (D-01b). The state names
    /// itself in the row's `errorClass`; `.finishing` carries how long ago the key
    /// came up. A press in a startable state (`.idle`, and `.error` since D-05) is
    /// never refused, so it never reaches here.
    func reportRefusedPress() {
        let stateName: String
        switch state {
        case .starting: stateName = "starting"
        case .listening: stateName = "listening"
        case .finishing: stateName = "finishing"
        case .idle, .error: return
        }
        var counts: [String: Int] = [:]
        if stateName == "finishing", let keyUp = releasedAt ?? holdKeyUpAt {
            counts["sinceKeyUpMs"] = Self.millisecondsBetween(keyUp, Date())
        }
        usage.record(DictationHoldOutcome.pressRefusedRecord(
            state: stateName,
            counts: counts,
            engine: currentEngineChoice,
            holdID: holdID
        ))
    }

    /// The engine this hold ran — or was armed to run — for the usage rows. The tail
    /// reads the engine object (P0-20c); an outcome reported before any engine existed
    /// names the setting, which is what would have run.
    var currentEngineChoice: SpeechEngineChoice {
        if engine is AppleSpeechEngine { return .apple }
        if let engine = engine as? ParakeetEngine { return engine.modelChoice }
        return engine == nil ? Settings.shared.resolvedSpeechEngine : .parakeet
    }

    static func millisecondsBetween(_ from: Date, _ to: Date) -> Int {
        max(0, Int((to.timeIntervalSince(from) * 1_000).rounded()))
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    func applyCommand(_ rawCommand: String, to selection: TextInjector.Selection) async {
        // Corrections still matter in a spoken instruction (for example a product name),
        // but punctuation cleanup does not: the model needs an imperative, not prose.
        let (command, _) = DictionaryStore.shared.corrector.apply(to: rawCommand)
        lastHoldWords = Self.wordCount(command)
        transcript = "Editing selection…"
        showCommandMode(.rewriting)

        // Bounded like the dictation tail, and for the same reason: the model behind this
        // is Apple's, it already has its own timeout, and if that timeout ever fails to
        // fire the HUD would sit on "Editing selection…" indefinitely.
        let processor = commandProcessor
        // `Selection` holds an `AXUIElement` and is deliberately not `Sendable`; only its
        // text crosses into the bounded closure.
        let source = selection.text
        let outcome = await withBoundedWait(limits.command) { () -> CommandOutcome in
            do { return .replaced(try await processor.apply(command: command, to: source)) }
            catch { return .failed(error.localizedDescription) }
        }

        switch outcome {
        case .replaced(let replacement)?:
            guard TextInjector.replace(selection, with: replacement) else {
                fail("The selection changed while Command Mode was processing; nothing was replaced.",
                     result: .failed(.couldNotReturn))
                return
            }
            recordRun(text: replacement)
            if Settings.shared.soundEnabled { NSSound(named: "Pop")?.play() }
            finishIdle(result: .command)
        case .failed(let reason)?:
            fail(reason, result: .failed(.engine))
        case nil:
            fail("Command Mode didn't finish in time; the selection was left alone.",
                 result: .failed(.engine))
        }
    }

    /// What the Command Mode model came back with, or didn't.
    enum CommandOutcome: Sendable {
        case replaced(String)
        case failed(String)
    }

    /// Internal (not private) so `--selftest-dictation` can prove a superseded
    /// start-up never cuts the next hold's microphone (D-02 case d). Production
    /// callers are `deactivate()` and the Command Mode cancel path below.
}
