import NextNotesDictionary
import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog

extension DictationController {
    func retryLastFailedHold() {
        guard canRetryLastHold, let kept = lastFailedHold else { return }
        session = mintSession()
        let session = self.session
        recordingIntent = .dictation
        isComparing = false
        showCommandMode(nil)
        origin = TextInjector.captureOrigin()
        let target = OutputProfileStore.shared.captureTarget()
        let contextOrigin = origin?.app.bundleIdentifier == AppIdentity.bundleIdentifier ? nil : origin
        ScreenContextStore.shared.beginCapture(
            for: target,
            processID: contextOrigin?.app.processIdentifier,
            originBundleID: contextOrigin?.app.bundleIdentifier
        )
        // The replay is a hold whose "capture" is the audio the last one kept, so the
        // tail reads frames, voiced windows and chunks exactly as it would for a live one.
        let audio = DictationAudioCounter()
        audio.seed(
            chunks: kept.chunks,
            frames: kept.capturedFrames,
            voicedWindows: kept.voicedFrames,
            format: kept.format
        )
        audioCounter = audio
        // A retry is a hold of its own for the history too, measured over the audio it
        // is actually playing rather than over the click that started it.
        let keptSeconds = Double(kept.capturedFrames) / (kept.format?.sampleRate ?? 16_000)
        holdStarted = Date().addingTimeInterval(-keptSeconds)
        releasedAt = Date()
        // A replay is its own hold for the outcome row too (D-01b): its own id, and a
        // held time measured over the audio it actually plays rather than the click.
        holdID = UUID()
        latestDelivery = nil
        holdPresentationObserver?.receive(holdID)
        outcomeReported = false
        holdKeyUpAt = releasedAt
        holdMsAtKeyUp = Int((keptSeconds * 1_000).rounded())
        lastHoldWords = 0
        lastHoldCleanupRecord = nil
        lastHoldCleanupTimedOut = false
        firstFinishingPreviewAt = nil
        engineName = Settings.shared.engine.displayName
        transcript = ""
        level = 0
        isCapturingAudio = false
        keyDownToCaptureSeconds = nil
        releasedDuringStartup = nil
        dropIncrementalCleanup()
        firstPartialTrace = nil
        keyDownToCaptureTrace = nil
        finishingStage = .transcribing
        state = .finishing

        Task { @MainActor in
            do {
                let engine = makeEngine()
                self.engine = engine
                guard let format = await engine.preferredInputFormat() else {
                    await engine.finish()
                    if self.session == session { self.engine = nil }
                    throw TranscriptionError.noAudioFormat
                }
                // The kept audio is in the format the *old* engine captured it in, and
                // the format is decided by the setting, which the user may have changed
                // since. SpeechAnalyzer does not reject a wrong one — it aborts the
                // process — so a mismatch is refused here, with the audio left kept.
                if let keptFormat = kept.format, !Self.sameInputFormat(format, keptFormat) {
                    if self.session == session { self.engine = nil }
                    Task { await engine.finish() }
                    fail("That recording doesn\u{2019}t fit the speech model you are using now. Hold the key and say it again.",
                         result: .failed(.startup))
                    return
                }

                // Unbounded and pre-filled: the kept audio is the whole point, and it is
                // finished on entry so the drain returns as soon as it has been fed.
                let (audioStream, audioContinuation) = AsyncStream<AudioChunk>.makeStream(
                    bufferingPolicy: .unbounded
                )
                for chunk in kept.chunks { audioContinuation.yield(chunk) }
                audioContinuation.finish()
                self.audioContinuation = audioContinuation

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
                    fail("The speech model didn\u{2019}t finish loading in time. If it is still downloading, let Settings \u{25B8} Models finish first.",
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

                let counter = self.audioCounter
                let feedTask = Task.detached(priority: .userInitiated) {
                    for await chunk in audioStream {
                        counter?.release(Int(chunk.buffer.frameLength))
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

                await runTail(session: session, audio: audio)
            } catch {
                guard self.session == session else { return }
                self.fail(DictationErrorText.plain(error), result: .failed(.engine))
            }
        }
    }

    /// Whether two engine input formats are interchangeable for a replay. Compared on
    /// the three facts that decide whether a buffer can be fed at all; `AVAudioFormat`
    /// equality is not it, since the same format can be built with a different layout.
    static func sameInputFormat(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.commonFormat == b.commonFormat
            && abs(a.sampleRate - b.sampleRate) < 0.5
            && a.channelCount == b.channelCount
    }

    func stageCleanupSessions() {
        // Wake the Apple cleanup model while the key is still down: a session staged here
        // and reused by `FoundationModelFormatter.clean` measured 0.94s versus 4.69s cold
        // (see `CleanupSessionWarmer`). Skipped for Command Mode, which never reaches this
        // formatter at all, and for a hold whose settings would not land on Apple's model
        // regardless — cleanup off, or S1-mini with grammar repair off. Built with `.empty`
        // screen context because the real context is narrowed against the transcript, which
        // does not exist yet; `CleanupSessionWarmer.take(instructions:)` simply will not
        // hand out a session staged for the wrong prompt, so a guess that misses costs
        // nothing beyond the wasted prewarm. Fired on its own task — never awaited here —
        // so staging can never delay the capture this function starts below.
        //
        // Also staged when MiniCPM is the engine: Apple is its guard and fallback, and the
        // fallback is exactly the call that answers when MiniCPM is not resident or the
        // lane is busy — a cold Apple call there measured 6–9 s.
        let stagedEngine = CleanupRouter.preferredEngine(
            choice: Settings.shared.cleanupEngine,
            fixesGrammar: Settings.shared.cleanupFixesGrammar
        )
        if Settings.shared.cleanupEnabled,
           stagedEngine == .apple
               || (stagedEngine == .miniCPM && FoundationModelFormatter.isAvailable) {
            let instructions = CleanupInstructions.system(
                for: Settings.shared.cleanupPreferences,
                fixesGrammar: Settings.shared.cleanupFixesGrammar,
                target: referenceProfile ?? OutputProfileStore.shared.capturedProfile
            )
            // The layout pass is a second call to the same model with different
            // instructions, and it is the one that was timing out cold. Staged on the same
            // hold, and only when formatting is actually switched on.
            let layout = Settings.shared.cleanupPreferences.formatsLists
                ? StructurePlanPrompt.system
                : nil
            Task {
                await CleanupSessionWarmer.shared.stage(instructions: instructions)
                if let layout { await CleanupSessionWarmer.shared.stage(instructions: layout) }
            }
        }
        // MiniCPM's weights are a mapped file, so memory pressure drops them while the model
        // still reads as loaded, and the release-time residency gate then answers with Apple.
        // Reading them back now overlaps the 1.5 GB page-in (~1.5 s from the SSD) with the
        // person still speaking. Off the main thread, coalesced, and refused under pressure
        // by `pageInInBackground` itself; a file already in memory costs one 0.5 ms sample.
        if Settings.shared.cleanupEnabled, stagedEngine == .miniCPM {
            DispatchQueue.global(qos: .utility).async {
                let file = MiniCPMModels.fileURL
                if (WeightPageResidency.fraction(of: file) ?? 1) < 0.9 {
                    WeightPageResidency.pageInInBackground(file)
                }
            }
        }
    }

    /// One producer for both the live stream and the file replay acceptance fixture.
    func acceptTranscriptChunk(_ chunk: TranscriptionChunk, session: Int) async {
        guard self.session == session else { return }
        if !chunk.text.isEmpty, let trace = firstPartialTrace {
            trace.end()
            firstPartialTrace = nil
        }
        transcript = chunk.text
        if !chunk.isFinal, let producer = incrementalCleanup {
            await LatencyCorrelation.$current.withValue(LatencyCorrelation(workID: holdID)) {
                await producer.notePartial(chunk.text, committed: chunk.committedText)
            }
        }
    }

    func beginDictation(intent: RecordingIntent) {
        if case .dictation = intent, canQueueHold {
            queueDictationHold()
            return
        }
        guard canStartHold else { reportRefusedPress(); return }
        // A Command Mode message outlives its hold by design — "Select some text first"
        // stays up for four seconds so it can be read. It must not outlive it *into the
        // next recording*: left standing, an ordinary push-to-talk dictation started inside
        // those four seconds was narrated by the Command Mode card, vanished from the notch
        // entirely, and on key-up promised to replace a selection this hold never captured.
        // Raised after the idle guard so a Command Mode hold already in flight keeps its own.
        if case .dictation = intent { showCommandMode(nil) }
        session = mintSession()
        let session = self.session
        recordingIntent = intent
        // Three captures of the same instant, for three different jobs. `origin` holds the
        // running application, because returning to it needs something to activate;
        // `captureTarget()` files the bundle identifier, because choosing the formatting
        // rules needs something to look up — and it falls back to the last foreign app,
        // which matters on the path where the frontmost read comes back empty.
        //
        // The harvest reads the file, folder and tab names visible in that same app, and
        // belongs here for the reason the other two do — the user may switch away
        // mid-utterance — plus one of its own: it is a tree walk with a 250 ms budget, and the
        // only moment that time is free is while the key is still held. `beginCapture` returns
        // immediately and the walk runs off the main actor, so nothing here blocks.
        //
        // It is not, however, unwaited-for further down. `AppleSpeechEngine.start()` waits up to
        // 60 ms for it before opening the microphone, because contextual strings have to be set
        // before the first buffer arrives — often zero, since loading the transcriber has
        // already outlasted the walk, but never guaranteed. That cost is argued where it is
        // paid, on `AppleSpeechEngine.context()`; the honest summary here is that the deadline
        // is small and deliberately shorter than the walk's own.
        origin = TextInjector.captureOrigin()
        let target = OutputProfileStore.shared.captureTarget()
        let contextOrigin = origin?.app.bundleIdentifier == AppIdentity.bundleIdentifier ? nil : origin
        ScreenContextStore.shared.beginCapture(
            for: target,
            // The process id, not the `NSRunningApplication` it came from. The walk happens on
            // a detached task and `AXUIElement` is not `Sendable`; an `Int32` is, and the
            // harvester builds its own element from it on the far side.
            //
            // Deliberately the foreign origin's pid rather than one derived from `target`.
            // When Next Notes is frontmost the insertion origin is still captured, but
            // there is no external screen context to harvest, even if `captureTarget()`
            // resolves a profile from the last foreign app.
            //
            // `originBundleID` is what makes the pid and the bundle identifier name the same
            // running process rather than merely being asserted to. They come from two reads of
            // the frontmost app with different rules: `captureOrigin()` accepts an app with no
            // bundle identifier at all — an unsigned Electron build, something run from a
            // terminal — while `frontmostApp()` requires one and otherwise falls back to the
            // last foreign app. So Cursor could be the target while the pid belonged to
            // something else entirely, and the harvest would then walk an app no adapter and no
            // deny list was ever consulted for and label the result "Cursor".
            processID: contextOrigin?.app.processIdentifier,
            originBundleID: contextOrigin?.app.bundleIdentifier
        )
        if intent.kind == .dictation { stageCleanupSessions() }
        state = .starting
        // An embedder a search loaded is not left beside the dictation for its idle timer.
        Task { await EmbeddingRuntime.shared.stopNow() }
        transcript = ""
        audioCounter = DictationAudioCounter()
        holdStarted = Date()
        // One fresh hold identity for the outcome row (D-01b): minted at key-down,
        // reported exactly once, joined to the tail's run id below.
        holdID = UUID()
        latestDelivery = nil
        if case .dictation = intent { holdPresentationObserver?.receive(holdID) }
        outcomeReported = false
        holdKeyUpAt = nil
        holdMsAtKeyUp = nil
        lastHoldWords = 0
        lastHoldCleanupRecord = nil
        lastHoldCleanupTimedOut = false
        keyDownToCaptureSeconds = nil
        firstFinishingPreviewAt = nil
        releasedDuringStartup = nil
        dropIncrementalCleanup()
        keyDownToCaptureTrace = LatencyTrace.start(.dictationKeyDownToCapture)
        if case .dictation = intent {
            isComparing = Settings.shared.compareMode
        } else {
            isComparing = false
        }
        recorded.removeAll(keepingCapacity: true)
        switch intent {
        case .dictation:
            engineName = isComparing ? "Comparing…" : Settings.shared.engine.displayName
        case .command:
            engineName = "\(Settings.shared.engine.displayName) · Command"
        }

        Task { @MainActor in
            do {
                guard await requestMicrophone() else {
                    guard self.session == session else { return }
                    fail("Microphone access is off. Enable it in System Settings ▸ Privacy & Security ▸ Microphone.",
                         result: .failed(.micPermission))
                    return
                }
                guard self.session == session else { return }

                let engine = makeEngine()
                self.engine = engine

                // The input format is known before the engine has started (D-02), so
                // capture can open at key-down instead of after the model load.
                //
                // Compare mode captures in *Apple's* format, not a format of our choosing.
                //
                // SpeechAnalyzer enforces `Audio sample data must be 16-bit signed integers`
                // as a hard precondition — feeding it float32 doesn't fail gracefully, it
                // kills the process. Parakeet is the flexible one (its `feed` converts
                // int16/int32/float32), so the strict engine picks the format and the
                // tolerant engine adapts. Both still replay the identical buffers.
                let formatOwner: any TranscriptionEngine = isComparing ? AppleSpeechEngine() : engine
                let format = await formatOwner.preferredInputFormat()
                guard let format else {
                    await engine.finish()
                    if self.session == session { self.engine = nil }
                    throw TranscriptionError.noAudioFormat
                }

                // Last chance to notice a newer hold before the microphone opens:
                // after this line the slots and the hub belong to this session, and
                // every exit below has to unwind them. A release that already landed
                // (`releasedDuringStartup`, e.g. a tap faster than the permission
                // check) is still this session's hold: continue below — subscribe,
                // start, and run the tail on whatever was captured, which for a pure
                // tap is room silence and goes quietly idle. Only a newer session
                // bails out here.
                guard self.session == session,
                      self.state == .starting || releasedDuringStartup == session else {
                    await engine.finish()
                    if self.session == session { self.engine = nil }
                    return
                }

                // Audio must reach the engine in capture order. A stream plus a single
                // draining task guarantees that; spawning a Task per buffer would not.
                //
                // Unbounded, because the pre-roll accumulates while `engine.start()`
                // loads the model and nothing drains it meanwhile. The bound is the
                // 30 s cap below, not the stream policy: at 16 kHz mono Float32 that
                // is ~1.9 MB a hold, and beyond it newer buffers are dropped and
                // counted while the hold still transcribes what it kept.
                let (audioStream, audioContinuation) = AsyncStream<AudioChunk>.makeStream(
                    bufferingPolicy: .unbounded
                )
                let preRollFrameCap = 30 * Int(format.sampleRate)
                // The whole hold, not the pre-roll: "Try again" has to be able to replay
                // an utterance longer than the window the engine is fed through. 180 s of
                // Float32 at 16 kHz is ~11.5 MB, and past it the appends stop and the hold
                // is marked truncated rather than growing without bound.
                let recordingFrameCap = 180 * Int(format.sampleRate)
                let detectSpeech = speechDetector

                // Capture starts at key-down, into an in-memory pre-roll owned by
                // this session, and is replayed into the engine once it has started
                // (D-02). A superseded start-up never touches the hub — only the
                // session that owns the slots unsubscribes. Measured reason: on
                // 2026-09-23 a cold start after a 52 s model load put 4.40 s between
                // key-down and capture, and the hold was lost.
                //
                // The engine is NOT fed here: Apple needs its contextual strings set
                // before the first buffer arrives, and Parakeet's partial state is
                // reset in `start()`. The feed task below starts after `start()`
                // returns and drains the pre-roll first, because it was yielded first.
                // Hub subscribe so wake KWS can stay on the same input engine.
                do {
                    let audioCounter = self.audioCounter
                    audioCounter?.noteFormat(format)
                    try AudioCaptureHub.shared.subscribe(
                        .dictation,
                        outputFormat: format,
                        onBuffer: { chunk in
                            let frames = Int(chunk.buffer.frameLength)
                            audioCounter?.add(frames)
                            // D-03: what the hold sounded like, kept for "Try again", and
                            // how much of it was speech — the fact that decides whether an
                            // empty transcript is worth saying anything about. Counted here
                            // rather than at the tail so a hold whose engine never started
                            // still knows it had speech in it.
                            audioCounter?.addVoiced(detectSpeech(chunk.buffer))
                            audioCounter?.keep(chunk, capFrames: recordingFrameCap)
                            if audioCounter?.reserve(frames, cap: preRollFrameCap) == true {
                                audioContinuation.yield(chunk)
                            }
                        },
                        onLevel: { [weak self = self] level in
                            Task { @MainActor in
                                guard let self, self.session == session, self.isCapturingAudio else { return }
                                self.updateLevel(level)
                            }
                        },
                        // Counted per hold for D-01b's `droppedHubBuffers` (P0-20c's
                        // rows landed without it); the log line the default callback
                        // wrote moves into those rows rather than firing per overflow.
                        onOverflow: { n in audioCounter?.addHubDrops(n) }
                    )
                } catch {
                    audioContinuation.finish()
                    self.engine = nil
                    await engine.finish()
                    fail(error.localizedDescription, result: .failed(.subscribe))
                    return
                }

                self.audioContinuation = audioContinuation
                self.isCapturingAudio = true
                if releasedDuringStartup == session {
                    // Release can beat the microphone permission/format awaits. That
                    // late subscription still belongs to the released hold, and must
                    // not keep recording throughout the model's startup.
                    let drain = Self.stopDictationCapture()
                    self.captureDrainTask = drain
                    self.activeCaptureDrainTask = drain
                    self.isCapturingAudio = false
                }
                if let holdStarted {
                    self.keyDownToCaptureSeconds = Date().timeIntervalSince(holdStarted)
                }
                self.keyDownToCaptureTrace?.end()
                self.keyDownToCaptureTrace = nil

                // Bounded, because this is where the model load lives. Without a deadline a
                // first-run download sits behind a HUD that says "Listening…" for as long as
                // the transfer takes. The pre-roll above means the utterance is kept while
                // it loads instead of being lost at the end of it.
                let outcome = await withBoundedWait(limits.startup) { () -> StartOutcome in
                    do { return .started(try await engine.start()) }
                    // D-04: a raw engine string never reaches the island; the raw
                    // text goes to the log inside `plain`. (D-01b will add the
                    // `result: .failed(.startup)` outcome mapping; `fail` keeps
                    // its signature until then.)
                    catch { return .failed(DictationErrorText.plain(error)) }
                }

                // Superseded while the model was loading: this start-up owns nothing
                // but its own engine and its own continuation. It finishes both and
                // never calls `unsubscribe` — that would cut the next hold's mic.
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
                    // Parakeet releases inside finish on a successful start that
                    // later unwinds; a failed start never acquired.
                    fail(reason, result: .failed(.startup))
                    return
                case nil:
                    self.engine = nil
                    Task { await engine.finish() }
                    fail("The speech model didn't finish loading in time. If it is still downloading, let Settings ▸ Models finish first.",
                         result: .failed(.startupTimeout))
                    return
                }

                // Apple does local ASR but does not touch the scheduler itself
                // (ParakeetEngine owns that path). Acquired after `start()` returns
                // so a superseded start-up never holds a lane: it releases its own
                // id below without touching a later hold.
                var appleLane: UUID?
                if engine is AppleSpeechEngine {
                    appleLane = await ComputeScheduler.shared.acquire(.realtimeASR)
                }

                // A cancel may have landed while the lane was acquired.
                guard self.session == session else {
                    if let appleLane {
                        await ComputeScheduler.shared.release(appleLane)
                    }
                    audioContinuation.finish()
                    await engine.finish()
                    return
                }

                // Audio must reach the engine in capture order: one draining task, never
                // a task per buffer. The recording itself is kept at capture time rather
                // than in here (D-03) — a hold whose engine never started has no drain to
                // collect from, and its pre-roll is exactly the audio "Try again" needs.
                let audioCounter = self.audioCounter
                let feedTask = Task.detached(priority: .userInitiated) {
                    for await chunk in audioStream {
                        audioCounter?.release(Int(chunk.buffer.frameLength))
                        await engine.feed(chunk)
                    }
                }

                // Commit the Apple lane to the controller slots so end/fail/cancel
                // can release it. Parakeet still releases inside its own finish().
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

                // Released while starting: the stream is already finished, so the
                // drain below returns as soon as the kept pre-roll is fed. No await
                // sits between this check and the `.listening` assignment, so a
                // release cannot land between them on this actor.
                if releasedDuringStartup == session {
                    await runTail(session: session, audio: self.audioCounter)
                    return
                }

                // D-12: the hold now has a transcript that grows, so the sentences that
                // stop changing can be tidied while the key is down. Assigned immediately
                // before `.listening` and with no await in between, so a release cannot land
                // in the gap — the same rule the line below states.
                self.incrementalCleanup = makeIncrementalCleanup()
                self.state = .listening
                self.firstPartialTrace = LatencyTrace.start(.dictationSpeechToFirstPartial)
                if Settings.shared.soundEnabled { NSSound(named: "Tink")?.play() }
            } catch {
                guard self.session == session else { return }
                self.fail(DictationErrorText.plain(error), result: .failed(.engine))
            }
        }
    }

    /// Queues a second hold while the previous hold is `.finishing` (D-13 / F-02).
    ///
    /// Opens the microphone into D-02's pre-roll right away (after the prior hold's capture
    /// drain settles) with its own `origin`, `target`, `holdID`, and `session`. Once the
    /// prior hold completes, `promoteQueuedHold(_:)` starts this hold's engine, replays its
    /// pre-roll, and serializes its injection behind the prior hold through `injectionQueue`.
    func queueDictationHold() {
        let qSession = mintSession()
        let qOrigin = TextInjector.captureOrigin()
        let qTarget: OutputTarget?
        if let bundleID = qOrigin?.app.bundleIdentifier, bundleID != AppIdentity.bundleIdentifier {
            qTarget = OutputTarget(
                bundleID: bundleID,
                displayName: qOrigin?.app.localizedName ?? bundleID
            )
        } else {
            qTarget = OutputProfileStore.shared.lastForeignApp
        }
        let qHoldID = UUID()
        let qStarted = Date()
        let qAudio = DictationAudioCounter()
        let qTrace = LatencyTrace.start(.dictationKeyDownToCapture)

        holdPresentationObserver?.receive(qHoldID)
        stageCleanupSessions()

        var queued = QueuedHold(
            session: qSession,
            holdID: qHoldID,
            origin: qOrigin,
            target: qTarget,
            holdStarted: qStarted,
            audioCounter: qAudio,
            keyDownToCaptureTrace: qTrace
        )
        let priorDrain = activeCaptureDrainTask

        queued.setupTask = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            guard await self.requestMicrophone() else {
                self.failQueuedHold(
                    session: qSession,
                    message: "Microphone access is off. Enable it in System Settings ▸ Privacy & Security ▸ Microphone.",
                    result: .failed(.micPermission)
                )
                return false
            }
            guard self.queuedHold?.session == qSession || self.session == qSession else { return false }

            if let priorDrain { _ = await priorDrain.value }
            guard self.queuedHold?.session == qSession || self.session == qSession else { return false }

            let engine = self.makeEngine()
            guard let format = await engine.preferredInputFormat() else {
                await engine.finish()
                self.failQueuedHold(
                    session: qSession,
                    message: DictationErrorText.plain(TranscriptionError.noAudioFormat),
                    result: .failed(.engine)
                )
                return false
            }
            guard self.queuedHold?.session == qSession || self.session == qSession else {
                await engine.finish()
                return false
            }

            let (audioStream, audioContinuation) = AsyncStream<AudioChunk>.makeStream(
                bufferingPolicy: .unbounded
            )
            let preRollFrameCap = 30 * Int(format.sampleRate)
            let recordingFrameCap = 180 * Int(format.sampleRate)
            let detectSpeech = self.speechDetector

            do {
                qAudio.noteFormat(format)
                try AudioCaptureHub.shared.subscribe(
                    .dictation,
                    outputFormat: format,
                    onBuffer: { chunk in
                        let frames = Int(chunk.buffer.frameLength)
                        qAudio.add(frames)
                        qAudio.addVoiced(detectSpeech(chunk.buffer))
                        qAudio.keep(chunk, capFrames: recordingFrameCap)
                        if qAudio.reserve(frames, cap: preRollFrameCap) {
                            audioContinuation.yield(chunk)
                        }
                    },
                    onLevel: { [weak self] level in
                        Task { @MainActor in
                            guard let self,
                                  (self.queuedHold?.session == qSession || self.session == qSession),
                                  self.isCapturingAudio else { return }
                            self.updateLevel(level)
                        }
                    },
                    onOverflow: { n in qAudio.addHubDrops(n) }
                )
            } catch {
                audioContinuation.finish()
                await engine.finish()
                self.failQueuedHold(
                    session: qSession,
                    message: error.localizedDescription,
                    result: .failed(.subscribe)
                )
                return false
            }

            let captureSecs = Date().timeIntervalSince(qStarted)
            if var currentQueued = self.queuedHold, currentQueued.session == qSession {
                currentQueued.engine = engine
                currentQueued.audioStream = audioStream
                currentQueued.audioContinuation = audioContinuation
                currentQueued.keyDownToCaptureSeconds = captureSecs
                currentQueued.keyDownToCaptureTrace?.end()
                currentQueued.keyDownToCaptureTrace = nil
                if currentQueued.isReleased {
                    let drain = Self.stopDictationCapture()
                    currentQueued.captureDrainTask = drain
                    self.activeCaptureDrainTask = drain
                    currentQueued.isCapturingAudio = false
                    self.isCapturingAudio = false
                } else {
                    currentQueued.isCapturingAudio = true
                    self.isCapturingAudio = true
                }
                self.queuedHold = currentQueued
                return true
            } else if self.session == qSession {
                self.engine = engine
                self.pendingPromotedStream = audioStream
                self.audioContinuation = audioContinuation
                self.keyDownToCaptureSeconds = captureSecs
                self.keyDownToCaptureTrace?.end()
                self.keyDownToCaptureTrace = nil
                if self.releasedDuringStartup == qSession {
                    let drain = Self.stopDictationCapture()
                    self.captureDrainTask = drain
                    self.activeCaptureDrainTask = drain
                    self.isCapturingAudio = false
                } else {
                    self.isCapturingAudio = true
                }
                return true
            } else {
                audioContinuation.finish()
                await engine.finish()
                return false
            }
        }

        queuedHold = queued
    }

    /// Promotes the queued hold into the active slots once the prior hold completes (D-13 / F-02).
}
