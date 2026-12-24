import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation

extension AgentCaptureController {
    func beginSession(captureAudio: Bool = true, origin: VoiceSessionOrigin = .other,
        wakeConfirmationPending: Bool = false,
        onOpened: (@MainActor (UUID) -> Void)? = nil) async {
        guard !eouTerminationRequested else { return }
        if isSessionActive {
            if origin == .wake { VoiceConversationCoordinator.shared.noteSessionOpened(origin: origin, at: Date()) }
            return
        }
        let captureID = UUID()
        captureSessionID = captureID
        voiceShadowQueuedTurn = nil
        // P2-01: a voice session is the only window in which a main-actor stall delays
        // anything a person is waiting on, so the probe lives exactly here.
        MainActorStallProbe.shared.start()
        VoiceLatencyTimeline.shared.beginSession(captureID)
        turnGeneration &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        self.captureAudio = captureAudio
        fileFeedFailure = nil
        fileFeedCompletedAt = nil
        fileCaptureFormat = nil
        fileDeliveryForTesting = nil
        fileCommittedTurns = 0
        fileInputStartedAt = nil
        fileInputOriginNanos = nil
        appleAudioThrough = nil
        fileFirstVoiceAt = nil
        fileSecondInputStartedAt = nil
        fileLastVoiceAt = nil
        fileEndpointAt = nil
        filePacingErrorsMS.removeAll(keepingCapacity: true)
        fileFirstNovelASRAt = nil
        fileMaxCleanedLevel = 0
        fileASRChunkCount = 0
        fileFirstAppleASRAt = nil
        fileLastASRText = ""
        fileLastFilteredASRText = ""
        fileASRFeedChunks = 0
        fileASRFeedPeak = 0
        fileASRFeedFrames = 0
        fileModelPartialCount = 0
        fileLastModelPartialText = ""
        fileFirstEOUProcessSeconds = nil
        fileEOUResets = 0
        fileEOUCommitTrigger = nil
        isSessionActive = true
        VoiceConversationCoordinator.shared.noteSessionOpened(origin: origin, at: Date())
        // A voice conversation does not share the CPU with an embedding backfill.
        Task { await EmbeddingRuntime.shared.stopNow() }
        RealtimeAudioSession.shared.begin(captureID: captureID)
        VoicePlaybackDelivery.shared.outputSessionOpened()
        RealtimeAgent.shared.userSpeechEnded()
        lastEndpoint = .none
        lastReply = ""
        lastEmittedRequest = ""
        committedPrefix = ""
        latestFullTranscript = ""
        localDecoderCaughtUp = false
        localOwnsPartial = false
        deferFrontendForEOU = false
        resetTurn(resetDecoder: false)
        VoiceSession.shared.send(.sessionOpened(sessionID: captureID))
        turnDetectorReady = false
        modelEOUAt = nil
        eouDroppedChunks = 0
        self.wakeConfirmationPending = wakeConfirmationPending
        onOpened?(captureID)

        if captureAudio {
            prepareVoiceFrontend()
            guard await Permissions.requestMicrophone() else {
                guard captureSessionID == captureID else { return }
                IslandState.shared.showAgentReply("Microphone access is off.")
                await endSession(source: .done)
                return
            }
            guard captureSessionID == captureID else { return }
            do {
                try await startEngine(for: captureID)
                // Configure microphone hardware before the experimental output
                // graph; a sink buffer-size change can stop an existing engine.
                try AgentSpeechSynthesizer.shared.preparePersistentPocketPlayback()
            } catch {
                guard captureSessionID == captureID else { return }
                IslandState.shared.showAgentReply(error.localizedDescription)
                await endSession(source: .done)
                return
            }
            guard captureSessionID == captureID else { return }
            startVAD()
            prepareConversationModel()
        }
    }

    func resolveWakeConfirmation(sessionID: UUID, result: WakePhraseConfirmation.Result?,
        spottedAt: Date, audioSeconds: TimeInterval) async {
        guard isSessionActive, captureSessionID == sessionID, wakeConfirmationPending else { return }
        if let result, !result.accepted {
            WakeWordTelemetry.shared.recordFalseAccept(
                keyword: WakeWordAudioMonitor.shared.lastDetection?.keyword ?? "",
                reason: "audio-confirmation")
            await endSession(source: .notAddressed)
            return
        }
        wakeConfirmationPending = false
        // These are actual recognized words from the capture prefix, not simulated
        // speech/levels. Keep live post-hit input and its endpoint ownership intact.
        if let result, !result.remainder.isEmpty {
            wakeRemainder = result.remainder
            heardSpeech = true
            if speechBeganAt == nil { speechBeganAt = spottedAt.addingTimeInterval(-audioSeconds) }
            if lastSpeechAt.map({ $0 < spottedAt }) ?? true { lastSpeechAt = spottedAt }
            lastTranscriptChangeAt = Date()
        }
        // nil explicitly means confirmation unavailable; preserve wake availability.
        // The ordinary VAD/EOU decides when retained speech ends, without a new timer.
    }

    /// What a file-fed session has reached, for `--selftest-voice-latency` (P2-01), which
    /// drives this same pipeline from outside the file. Read-only: the latency self-test
    /// watches the turn, it does not steer it.
    var fileSessionProgress: (
        committedTurns: Int, feedFailure: String?, feed: Task<Void, Never>?,
        heardWords: Bool
    ) {
        (fileCommittedTurns, fileFeedFailure, fileFeedTask, !lastEmittedRequest.isEmpty)
    }

    /// Self-test source: no microphone grant or hub subscription. The decoder
    /// and all subsequent turn handling are the production instances.
    func beginFileSession(wav: URL, deferFeed: Bool = false,
        appleFastResults: Bool = true, prepareResources: Bool = true) async throws {        await beginSession(captureAudio: false)
        // The file feeder owns the voice marks, so `voice.speech_end_to_endpoint` means the
        // same thing here as it does for a live microphone: the source level, not the
        // cleaned one, and stamped where the feeder already keeps its own dates.
        VoiceLatencyTimeline.shared.fileFedOwnsVoiceMarks = true
        guard let captureID = captureSessionID else { throw TranscriptionError.notRunning }
        let eouFirst = AppRuntimeEnvironment.isSelfTestActive && prepareResources
            && CommandLine.arguments.contains("--voice-eou-first")
        deferFrontendForEOU = eouFirst
        if prepareResources && !eouFirst { prepareVoiceFrontend() }
        try await startEngine(for: captureID, fileURL: wav,
            deferFileFeed: deferFeed, appleFastResults: appleFastResults,
            prepareFrontendAfterEOU: eouFirst)
        if prepareResources { try AgentSpeechSynthesizer.shared.preparePersistentPocketPlayback() }
        guard captureSessionID == captureID else { throw TranscriptionError.notRunning }
        startVAD()
        if prepareResources { prepareConversationModel() }
    }

    func prepareVoiceFrontend() {
        Task.detached(priority: .userInitiated) {
            do {
                try await LocalVoiceFrontend.shared.prepare()
            } catch {
                Log.agent.error("local voice frontend prewarm: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Retain the background worker if it becomes loaded during microphone or paced
    /// file input. Synthetic captureAudio:false policy tests never call this.
    func prepareConversationModel() {
        let conversationID = UUID()
        modelConversationID = conversationID
        Task { @MainActor [weak self] in
            await NotesModelRuntime.shared.beginConversationSession(conversationID)
            if self?.modelConversationID != conversationID {
                await NotesModelRuntime.shared.endConversationSession(conversationID)
            }
        }
    }

    /// Island Done / second shortcut: leave the conversation. Not how a turn ends.
    func endSession(source: EndpointSource = .done) async {
        guard isSessionActive else { return }
        let unconfirmedWake = wakeConfirmationPending
        let activity = voiceActivityInput
        let activityDrain = activity?.suspend() ?? voiceActivityDrain
        voiceActivityDrain = activityDrain
        resetVoiceActivity()
        isSessionActive = false
        voiceShadowQueuedTurn = nil
        captureSessionID = nil
        wakeConfirmationPending = false
        wakeRemainder = ""
        VoiceConversationCoordinator.shared.closeSession()
        // No staged frontend/speculation exists while this wake is pending.
        // Skip its unnecessary hop so old capture handles are owned before await.
        if !unconfirmedWake { await LocalVoiceFrontend.shared.clearStagedTurn() }
        let conversationID = modelConversationID
        modelConversationID = nil
        if let conversationID {
            Task { await NotesModelRuntime.shared.endConversationSession(conversationID) }
        }
        RealtimeAgent.shared.userSpeechEnded()
        turnGeneration &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        _ = ACPConfirmationGate.shared.cancel()
        if source == .disowned {
            // The person withdrew the words this turn was built from: drop the
            // in-flight input and cancel any response it is generating, whether
            // or not a reply had started. Background work keeps its owners.
            RealtimeAgent.shared.discardVoiceInput()
            RealtimeAgent.shared.cancel()
        } else if RealtimeAgent.shared.isThinking {
            RealtimeAgent.shared.cancel()
        }
        lastEndpoint = source
        VoicePlaybackDelivery.shared.outputSessionClosed()
        RealtimeAudioSession.shared.end()
        let shadowReason: VoiceSessionCloseReason = source == .idle ? .idle : ([.disowned, .notAddressed].contains(source) ? .notAddressed : .done)
        VoiceSession.shared.send(.sessionClosed(shadowReason))
        stopVAD()
        VoiceLatencyTimeline.shared.endSession()
        MainActorStallProbe.shared.stop()
        await stopEngine(closeVoiceActivity: false)
        await activityDrain?.value
        // Done closes the session. The VAD endpoint is the only path that
        // submits speech; a cumulative ASR tail after Done is often playback
        // or a revision of a request already in flight.
        // A new session may have opened while the detached engine drained.
        // Its card and capture state belong to that newer session.
        guard captureSessionID == nil else { return }
        if source == .notAddressed {
            IslandState.shared.showAgentReply("Going quiet.")
            ActivationController.shared.finishAgent()
        } else if source == .disowned {
            IslandState.shared.showAgentReply("Okay, I'll ignore that.")
            ActivationController.shared.finishAgent()
        } else if lastReply.isEmpty {
            IslandState.shared.showAgentReply(source == .idle ? "Going quiet." : "Stopped.")
            ActivationController.shared.finishAgent()
        } else {
            IslandState.shared.showAgentReply(lastReply)
            ActivationController.shared.finishAgent()
        }
        transcript = ""
        heardSpeech = false
        lastEmittedRequest = ""
    }

    /// Old name: callers that meant “user pressed Done” now end the session.
    func finish() async {
        await endSession(source: .done)
    }

    /// "That wasn't for you": the person disowns the speech the session heard.
    /// Telemetry is counted once per session, then the session ends as `.disowned`
    /// and its in-flight turn is dropped.
    func disown() async {
        guard isSessionActive else { return }
        WakeWordTelemetry.shared.recordFalseAccept(
            keyword: WakeWordAudioMonitor.shared.lastDetection?.keyword ?? "unknown",
            reason: "that-wasnt-for-you"
        )
        await endSession(source: .disowned)
    }

    /// Self-test / wake remainder: speech then silence, no Done.
    func simulateSpeech(_ text: String, level: Float = 0.3) {
        RealtimeAudioSession.shared.noteUserSpeech()
        self.level = level
        inputLevel = level
        heardSpeech = true
        if speechBeganAt == nil { speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05) }
        lastSpeechAt = Date()
        lastActivityAt = Date()
        transcript = text
        rawTranscript = text
        latestFullTranscript = committedPrefix.isEmpty ? text : committedPrefix + " " + text
        VoiceSession.shared.listeningFeed(transcript: text, level: level, force: RealtimeAgent.shared.voiceInputActive)
    }

    /// Self-test seam for SpeechAnalyzer's cumulative snapshots. The normal
    /// `simulateSpeech` helper supplies one fresh turn at a time.
    func simulateCumulativeSpeech(_ full: String, level: Float = 0.3) {
        self.level = level
        inputLevel = level
        heardSpeech = true
        if speechBeganAt == nil { speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05) }
        lastSpeechAt = Date()
        lastActivityAt = Date()
        latestFullTranscript = full
        lastTranscriptChangeAt = Date()
        rawTranscript = Self.pending(full: full, committed: committedPrefix)
        if !localOwnsPartial {
            transcript = filterAppleRecognition(rawTranscript)
            considerSpeechInterruption(transcript, source: .apple)
        }
    }

    func simulateSilence() {
        level = 0
        inputLevel = 0
        lastSpeechAt = Date().addingTimeInterval(-Limits.endpointSilence - 0.05)
        lastTranscriptChangeAt = Date().addingTimeInterval(-Limits.transcriptSettle - 0.05)
    }

    func simulateLateTranscriptRevisionForTesting() {
        lastTranscriptChangeAt = Date()
    }

    func simulateSettledTranscriptForTesting() {
        lastTranscriptChangeAt = Date().addingTimeInterval(-Limits.transcriptSettle - 0.05)
    }

    @discardableResult
    func considerEndpoint() async -> Bool {
        await tick(force: true)
    }

    /// One SpeechAnalyzer snapshot, as the main-actor consumer loop handles it. Split out of
    /// the loop so the loop body can be one labelled main-actor section (P2-01) without a
    /// closure capture per chunk.
    func consumeAppleChunk(_ chunk: TranscriptionChunk, captureID: UUID) {
        // A new cumulative result can replace a later volatile region with an
        // older final region. Do not carry max(old coverage) onto shorter text.
        appleAudioThrough = chunk.recognizedAudioThroughSeconds.flatMap {
            $0.isFinite && $0 >= 0 && $0 < Double(Int64.max / 16_000) ? Int64($0 * 16_000) : nil
        }
        let full = chunk.text
        if fileFeedTask != nil {
            fileASRChunkCount += 1
            fileLastASRText = full
            if fileFirstAppleASRAt == nil, !full.isEmpty {
                fileFirstAppleASRAt = Date()
                let fromVoice = fileFirstVoiceAt.map {
                    String(format: "%.3f", Date().timeIntervalSince($0))
                } ?? "none"
                SelfTest.diagnostic("VOICE_APPLE_FIRST_RESULT=voice+\(fromVoice)s text=\(full)")
            }
        }
        if full != latestFullTranscript {
            lastTranscriptChangeAt = Date()
        }
        latestFullTranscript = full
        let turn = Self.pending(full: full, committed: committedPrefix)
        rawTranscript = turn
        let userTurn = filterAppleRecognition(turn, provisional: !chunk.isFinal)
        echoProbeDiagnostic("apple raw=\(turn) filtered=\(userTurn)")
        if fileFeedTask != nil { fileLastFilteredASRText = userTurn }
        // Apple remains the raw/cumulative fallback. Once the
        // local decoder owns this turn, late Apple revisions are
        // diagnostics only and cannot replace its shorter or
        // corrected visible/preparation candidate.
        if !localOwnsPartial {
            transcript = userTurn
            considerSpeechInterruption(userTurn, source: .apple)
        }
        if !userTurn.isEmpty {
            VoiceLatencyTimeline.shared.mark(.asrFirstPartial)
        }
        if RealtimeAgent.shared.voiceInputActive
            || (!RealtimeAgent.shared.isThinking && !RealtimeAudioSession.shared.isSpeaking) {
            VoiceSession.shared.listeningFeed(transcript: transcript, level: level, force: RealtimeAgent.shared.voiceInputActive)
        }
        if chunk.isFinal, userTurn.count >= Limits.minCharacters {
            heardSpeech = true
            lastSpeechAt = Date().addingTimeInterval(-Limits.endpointSilence)
        }
    }

    /// The same capture-owned VAD entry used by live/file input and its lifecycle fixture.
    func startVoiceActivity(for captureID: UUID) {
        if let activity = voiceActivityInput, activity.snapshot().failure == nil {
            activity.activate(captureID: captureID, retiring: voiceActivityDrain)
        } else {
            if let old = voiceActivityInput { voiceActivityDrain = old.close() }
            voiceActivityInput = makeVoiceActivity(captureID: captureID)
        }
        resetVoiceActivity()
    }

    func makeVoiceActivity(captureID: UUID?, cachedOnly: Bool = false,
        cachedModel: URL? = nil) -> CaptureVoiceActivityInput {
        CaptureVoiceActivityInput(captureID: captureID, retiring: voiceActivityDrain,
            cachedOnly: cachedOnly, cachedModel: cachedModel) { [weak self] probe in
            guard let self else { return }
            await MainActor.run { self.noteVoiceActivity(probe) }
        }
    }

    @discardableResult
    func prepareResidentVoiceActivity() -> Bool {
        let fastPresent = VoiceTurnAssets.enabled
            && FileManager.default.fileExists(atPath: VoiceTurnAssets.directory(.silero).path)
        let cached = CaptureVoiceActivityInput.cachedModelURL(offline: AppRuntimeEnvironment.isSelfTestActive)
        guard !eouTerminationRequested, !isSessionActive,
              !AppRuntimeEnvironment.isSelfTestActive || (AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-turns"
                && CommandLine.arguments.contains("--voice-duck-resident")),
              ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork,
              ProcessInfo.processInfo.thermalState == .nominal,
              fastPresent || cached != nil
        else { return false }
        if let existing = voiceActivityInput {
            guard existing.snapshot().failure != nil else { return false }
            voiceActivityDrain = existing.close()
            voiceActivityInput = nil
        }
        // The admitted URL is immutable for this load; disappearance cannot download.
        voiceActivityInput = makeVoiceActivity(captureID: nil, cachedOnly: true,
            cachedModel: fastPresent ? nil : cached)
        return true
    }

    func startEngine(for captureID: UUID, fileURL: URL? = nil,
        deferFileFeed: Bool = false, appleFastResults: Bool = true,
        prepareFrontendAfterEOU: Bool = false) async throws {
        let engine = AppleSpeechEngine(fastResults: appleFastResults)
        guard let format = await engine.preferredInputFormat() else {
            throw TranscriptionError.noAudioFormat
        }
        guard let captureFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000, channels: 1, interleaved: false) else {
            throw TranscriptionError.noAudioFormat
        }
        Log.agent.info("voice capture format float32/16000 → Apple ASR \(format.commonFormat.rawValue)/\(format.sampleRate, format: .fixed(precision: 0))")
        if fileURL != nil {
            SelfTest.diagnostic("VOICE_INPUT_FORMAT=canonical Float32/16000/mono; Apple \(format.commonFormat.rawValue)/\(format.sampleRate)/\(format.channelCount)")
        }
        guard captureSessionID == captureID else { return }
        let stream = try await engine.start()
        guard captureSessionID == captureID else {
            await engine.finish()
            return
        }
        self.engine = engine
        startVoiceActivity(for: captureID)
        guard let activity = voiceActivityInput else { throw TranscriptionError.notRunning }
        // Preparation/inference stays off the audio/ASR lanes. Diagnostics are
        // cache-only unless an explicit isolated model root is supplied.
        let semantic = VoiceTurnAssets.enabled ? SmartTurnEndpoint(captureID: captureID, epoch: turnEpoch,
            cachedOnly: AppRuntimeEnvironment.isSelfTestActive, retiring: smartTurnDrain) : nil
        smartTurn = semantic
        consumeTask = Task { @MainActor [weak self] in
            do {
                for try await chunk in stream {
                    MainActorSection.run("asr.apple") {
                        guard let self, self.captureSessionID == captureID else { return }
                        self.consumeAppleChunk(chunk, captureID: captureID)
                    }
                }
            } catch {
                Log.agent.error("agent capture: \(error.localizedDescription, privacy: .public)")
            }
        }
        // The tap calls back in order, but independent Tasks can enter the
        // SpeechAnalyzer in a different order. One drain owns the feed lane.
        let (audioStream, continuation) = AsyncStream<AudioChunk>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        let turnAudioBacklog = TurnAudioBacklog()
        let turnAudioSequence = TurnAudioSequence()
        let producerProbeForTesting = AppRuntimeEnvironment.isSelfTestActive ? inputProducerProbeForTesting : nil
        let retiringDecoderTask = turnDetectorTask
        let detector = turnDetector ?? LocalVoiceTurnDetector(producerProbeForTesting: producerProbeForTesting)
        turnDetector = detector
        semantic?.attachDecoder(detector.progress)
        let decoderAdmission = detector.progress.invalidate(sessionID: captureID, epoch: turnEpoch)
        self.turnAudioBacklog = turnAudioBacklog
        let eouCallback = makeEOUCallback(captureID: captureID, epoch: turnEpoch)
        let partialCallback = makePartialCallback(captureID: captureID, epoch: turnEpoch)
        let initialEpoch = turnEpoch
        turnDetectorTask = Task.detached(priority: .userInitiated) {
            var nativeFailure = false
            do {
                // Mic/Apple ASR and their feed already opened. Rebind only after
                // the retiring native session (or pressure release) settles.
                let prepareStarted = Date()
                await retiringDecoderTask?.value
                try Task.checkCancellation()
                try await detector.prepare(onEndOfUtterance: eouCallback,
                    onPartial: partialCallback, sessionID: captureID, epoch: initialEpoch, admission: decoderAdmission,
                    producerProbeForTesting: producerProbeForTesting)
                try Task.checkCancellation()
                await MainActor.run {
                    guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                    AgentCaptureController.shared.turnDetectorReady = true
                    if prepareFrontendAfterEOU {
                        AgentCaptureController.shared.deferFrontendForEOU = false
                        AgentCaptureController.shared.prepareVoiceFrontend()
                        AgentCaptureController.shared.prepareResponseForRecognizedSpeech(
                            AgentCaptureController.shared.transcript)
                    }
                    // P2-01: the EOU model is resident. Written for every session, not only
                    // the file-fed ones that print it, and read with `--usage-report
                    // --usage-feature voice`.
                    let prepared = Date().timeIntervalSince(prepareStarted)
                    LatencyTrace.record(.voiceEOUPrepare, seconds: prepared,
                        note: "session", source: "voice")
                    if fileURL != nil {
                        SelfTest.diagnostic("VOICE_EOU_PREPARE=\(prepared)s")
                    }
                }
                var hadDiscontinuity = false
                var lastSequence: Int?
                var committedThrough: Int64 = 0
                var measuredFirstProcess = false
                let startupBufferedChunks = turnAudioBacklog.count()
                let startupBufferedFrames = turnAudioBacklog.queuedFrames()
                var catchingUpFromStartup = startupBufferedChunks > 0
                var warnedStartupLag = false
                if fileURL != nil {
                    await MainActor.run {
                        SelfTest.diagnostic("VOICE_EOU_STARTUP_BUFFERED=\(startupBufferedChunks) chunks / \(startupBufferedFrames) frames")
                    }
                }
                if !catchingUpFromStartup {
                    await MainActor.run {
                        let capture = AgentCaptureController.shared
                        guard capture.captureSessionID == captureID else { return }
                        capture.markLocalDecoderCaughtUp(captureID: captureID,
                            reason: "no startup backlog")
                    }
                }
                for await _ in turnAudioBacklog.events {
                  if let reset = turnAudioBacklog.takeReset() {
                    committedThrough = max(committedThrough, reset.through)
                    if let sequence = reset.replaySequence { lastSequence = reset.replaysTail ? sequence - 1 : sequence }
                    _ = await detector.resetForNextTurn(onEndOfUtterance: reset.eou,
                        onPartial: reset.partial, sessionID: captureID, epoch: reset.epoch)
                  }
                  while let entry = turnAudioBacklog.take() {
                    let (chunk, capturedAt, sequence, sampleEnd, producerInput, isReplay) = entry
                    if Task.isCancelled { break }
                    if let reset = turnAudioBacklog.takeReset() {
                        committedThrough = max(committedThrough, reset.through)
                        if let sequence = reset.replaySequence { lastSequence = reset.replaysTail ? sequence - 1 : sequence }
                        _ = await detector.resetForNextTurn(onEndOfUtterance: reset.eou,
                            onPartial: reset.partial, sessionID: captureID, epoch: reset.epoch)
                    }
                    if turnAudioBacklog.coveredByReplay(entry) { continue }
                    if committedThrough > 0, sampleEnd <= committedThrough { lastSequence = sequence; continue }
                    if let lastSequence, sequence != lastSequence + 1 {
                        semantic?.discontinuity()
                        hadDiscontinuity = true
                        catchingUpFromStartup = true
                        await MainActor.run {
                            let capture = AgentCaptureController.shared
                            guard capture.captureSessionID == captureID else { return }
                            capture.fileEOUResets += 1
                            capture.turnDetectorReady = false
                            capture.releaseLocalDecoderOwnership(reason: "audio sequence discontinuity")
                        }
                        await detector.resetForDiscontinuity()
                        Log.agent.warning("local EOU skipped \(sequence - lastSequence - 1) audio chunks; resetting decoder")
                    }
                    lastSequence = sequence
                    let lag = Date().timeIntervalSince(capturedAt)
                    if isReplay {
                        catchingUpFromStartup = true
                        await MainActor.run {
                            guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                            AgentCaptureController.shared.releaseLocalDecoderOwnership(reason: "turn replay catch-up")
                        }
                    }
                    if catchingUpFromStartup && lag <= 0.4 && !isReplay {
                        catchingUpFromStartup = false
                        await MainActor.run {
                            let capture = AgentCaptureController.shared
                            guard capture.captureSessionID == captureID else { return }
                            capture.markLocalDecoderCaughtUp(captureID: captureID,
                                reason: "startup lag \(String(format: "%.3f", lag))s")
                        }
                    }
                    if catchingUpFromStartup && lag > 4 && !warnedStartupLag {
                        warnedStartupLag = true
                        Log.agent.warning("local EOU startup catch-up lag \(lag, format: .fixed(precision: 2))s")
                    }
                    if lag > 0.5 && !catchingUpFromStartup {
                        semantic?.discontinuity()
                        if !hadDiscontinuity {
                            hadDiscontinuity = true
                            catchingUpFromStartup = true
                            await MainActor.run {
                                let capture = AgentCaptureController.shared
                                guard capture.captureSessionID == captureID else { return }
                                capture.fileEOUResets += 1
                                capture.turnDetectorReady = false
                                capture.releaseLocalDecoderOwnership(reason: "audio lag discontinuity")
                            }
                            await detector.resetForDiscontinuity()
                            Log.agent.warning("local EOU audio lag \(lag, format: .fixed(precision: 2))s; resetting decoder")
                        }
                        await MainActor.run {
                            guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                            AgentCaptureController.shared.turnDetectorReady = false
                            AgentCaptureController.shared.releaseLocalDecoderOwnership(reason: "audio lag")
                        }
                        continue
                    }
                    if hadDiscontinuity {
                        await detector.resetForDiscontinuity()
                        hadDiscontinuity = false
                        await MainActor.run {
                            guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                            AgentCaptureController.shared.turnDetectorReady = true
                        }
                    }
                    let started = Date()
                    let progress: LocalVoiceTurnDetector.Progress
                    if let producerProbeForTesting {
                        progress = try await detector.process(chunk,
                            producerInputForTesting: producerInput ?? producerProbeForTesting.input(sequence: sequence),
                            capturedEnd: sampleEnd)
                    } else {
                        progress = try await detector.process(chunk, capturedEnd: sampleEnd)
                    }
                    let current = detector.progress.snapshot()
                    if progress.scope != current.scope, current.scope.sessionID == captureID,
                       sampleEnd > current.resetBoundary {
                        let dropped = turnAudioBacklog.returnToFront((chunk, capturedAt, sequence, sampleEnd, producerInput, isReplay))
                        if dropped > 0 {
                            await MainActor.run {
                                let capture = AgentCaptureController.shared
                                guard capture.captureSessionID == captureID else { return }
                                capture.eouDroppedChunks += dropped
                            }
                        }
                        lastSequence = sequence - 1
                        continue
                    }
                    if isReplay, progress.scope == current.scope,
                       VoiceDecoderProgress.replayCaughtUp(processedEnd: progress.processedEnd,
                           capturedEnd: turnAudioBacklog.capturedEnd()) {
                        catchingUpFromStartup = false
                        await MainActor.run {
                            guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                            AgentCaptureController.shared.markLocalDecoderCaughtUp(captureID: captureID,
                                reason: "successor replay decoded")
                        }
                    }
                    if !measuredFirstProcess {
                        measuredFirstProcess = true
                        let duration = Date().timeIntervalSince(started)
                        await MainActor.run {
                            let capture = AgentCaptureController.shared
                            guard capture.captureSessionID == captureID else { return }
                            capture.fileFirstEOUProcessSeconds = duration
                            if fileURL != nil {
                                SelfTest.diagnostic("VOICE_EOU_FIRST_PROCESS=\(duration)s lag=\(lag)s")
                            }
                        }
                    }
                  }
                }
            } catch {
                nativeFailure = !(error is CancellationError)
                if nativeFailure {
                    Log.agent.error("local voice EOU unavailable: \(error.localizedDescription, privacy: .public)")
                }
            }
            await MainActor.run {
                guard AgentCaptureController.shared.captureSessionID == captureID else { return }
                AgentCaptureController.shared.turnDetectorReady = false
                AgentCaptureController.shared.releaseLocalDecoderOwnership(reason: "local decoder failure")
                if prepareFrontendAfterEOU {
                    AgentCaptureController.shared.deferFrontendForEOU = false
                    AgentCaptureController.shared.prepareVoiceFrontend()
                }
            }
            let failed = nativeFailure
            let keepPrepared = await MainActor.run {
                let capture = AgentCaptureController.shared
                return !failed && !capture.eouTerminationRequested
                    && capture.turnDetector === detector
                    && (capture.isSessionActive || ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork)
            }
            await detector.close(keepingPrepared: keepPrepared)
        }
        let feedTask = Task.detached(priority: .userInitiated) {
            let converter = captureFormat == format
                ? nil : AVAudioConverter(from: captureFormat, to: format)
            if captureFormat != format && converter == nil {
                Log.agent.error("Apple ASR input converter unavailable")
                return
            }
            for await chunk in audioStream {
                if let converter {
                    guard let converted = AudioConversion.convert(chunk.buffer,
                        to: format, using: converter) else { continue }
                    if AppRuntimeEnvironment.isSelfTestActive {
                        let peak = Self.pcmPeak(converted)
                        let frames = Int(converted.frameLength)
                        Task { @MainActor in
                            let capture = AgentCaptureController.shared
                            guard capture.captureSessionID == captureID else { return }
                            capture.fileASRFeedChunks += 1
                            capture.fileASRFeedFrames += frames
                            capture.fileASRFeedPeak = max(capture.fileASRFeedPeak, peak)
                        }
                    }
                    await engine.feed(AudioChunk(buffer: converted))
                } else {
                    if AppRuntimeEnvironment.isSelfTestActive {
                        let peak = Self.pcmPeak(chunk.buffer)
                        let frames = Int(chunk.buffer.frameLength)
                        Task { @MainActor in
                            let capture = AgentCaptureController.shared
                            guard capture.captureSessionID == captureID else { return }
                            capture.fileASRFeedChunks += 1
                            capture.fileASRFeedFrames += frames
                            capture.fileASRFeedPeak = max(capture.fileASRFeedPeak, peak)
                        }
                    }
                    await engine.feed(chunk)
                }
            }
        }
        let deliver: @Sendable (AudioChunk) -> Void = { chunk in
            let cleaned = AcousticEchoProcessor.shared.process(chunk)
            let acoustic = AcousticEchoProcessor.shared.evidenceSnapshot()
            let output = RealtimeAudioSession.voiceActivityOutputGeneration
            let (sequence, sampleEnd) = turnAudioSequence.next(frames: Int(cleaned.buffer.frameLength))
            let capturedAtNanos = chunk.captureHostTime.map { VoiceLatencyTimeline.nanos(hostTime: $0)
                + UInt64(cleaned.buffer.frameLength) * 62_500 } ?? VoiceLatencyTimeline.nowNanos()
            let cleanedLevel = Self.cleanedMicLevel(cleaned.buffer)
            let nearSpeech = cleanedLevel >= Limits.speechLevel
                && (!acoustic.recentReference || acoustic.independentNearCandidate || acoustic.nearCandidate)
            if let semantic, let channel = cleaned.buffer.floatChannelData?[0] {
                _ = semantic.append(UnsafeBufferPointer(start: channel,
                    count: Int(cleaned.buffer.frameLength)), nearSpeech: nearSpeech, sequence: sequence, at: capturedAtNanos)
            }
            // The capture timestamp is the first frame. Freshness follows the final
            // frame of the supplied 16k buffer, never the later native callback time.
            activity.ingest(cleaned.buffer, evidence: acoustic,
                outputGeneration: output?.0 == captureID ? output?.1 : nil,
                at: capturedAtNanos, sampleEnd: sampleEnd)
            continuation.yield(cleaned)
            if let producerProbeForTesting {
                let format = cleaned.buffer.format
                if format.commonFormat != .pcmFormatFloat32 || format.sampleRate != 16_000
                    || format.channelCount != 1 || format.isInterleaved {
                    producerProbeForTesting.record("capture.format.invalid")
                }
            }
            producerProbeForTesting?.captured(sequence: sequence,
                frames: Int(cleaned.buffer.frameLength))
            let dropped = turnAudioBacklog.enqueue((cleaned, Date(), sequence, sampleEnd, nil, false))
            if dropped > 0 {
                Task { @MainActor in
                    let capture = AgentCaptureController.shared
                    guard capture.captureSessionID == captureID else { return }
                    capture.eouDroppedChunks += dropped
                    if capture.eouDroppedChunks == 1 || capture.eouDroppedChunks.isMultiple(of: 32) {
                        Log.agent.warning("local EOU dropped \(capture.eouDroppedChunks) queued audio chunks")
                    }
                }
            }
            // P2-01: the onset is the turn's own clock start and `lastVoice` is its speech
            // end. The capture buffer's host time is used when it has one, so the boundary
            // is the instant the audio was captured rather than the instant this closure ran.
            if !VoiceLatencyTimeline.shared.fileFedOwnsVoiceMarks,
               cleanedLevel >= Limits.speechLevel {
                let at = chunk.captureHostTime.map(VoiceLatencyTimeline.nanos(hostTime:))
                    ?? VoiceLatencyTimeline.nowNanos()
                VoiceLatencyTimeline.shared.mark(.voiceOnset, at: at)
                VoiceLatencyTimeline.shared.mark(.lastVoice, at: at, overwrite: true)
            }
            Task { @MainActor in
                let capture = AgentCaptureController.shared
                guard capture.captureSessionID == captureID else { return }
                capture.fileMaxCleanedLevel = max(capture.fileMaxCleanedLevel, cleanedLevel)
                capture.noteAcousticLevel(cleanedLevel,
                    nearCandidate: acoustic.aecProcessed && acoustic.recentReference
                        && acoustic.nearCandidate)
            }
        }
        if let fileURL {
            audioContinuation = continuation
            self.feedTask = feedTask
            fileCaptureFormat = captureFormat
            fileDeliveryForTesting = deliver
            deferredFileFeed = (fileURL, captureFormat, deliver)
            if !deferFileFeed {
                startDeferredFileFeed()
            }
            return
        }
        do {
            guard captureSessionID == captureID else {
                continuation.finish()
                feedTask.cancel()
                self.engine = nil
                consumeTask?.cancel()
                consumeTask = nil
                await engine.finish()
                return
            }
            try AudioCaptureHub.shared.subscribe(.agent, outputFormat: captureFormat, onBuffer: deliver)
            audioContinuation = continuation
            self.feedTask = feedTask
        } catch {
            continuation.finish()
            feedTask.cancel()
            self.engine = nil
            await engine.finish()
            throw error
        }
    }

    func startDeferredFileFeed() {
        guard let (fileURL, format, deliver) = deferredFileFeed else { return }
        deferredFileFeed = nil
        fileFeedTask = Task { @MainActor [weak self] in
            do { try await self?.feedFile(fileURL, outputFormat: format, deliver: deliver) }
            catch is CancellationError { }
            catch { self?.fileFeedFailure = error.localizedDescription }
            self?.fileFeedCompletedAt = Date()
        }
    }

    /// A self-test file enters the identical echo processor, ASR, EOU and VAD
    /// delivery closure as live microphone audio, paced at its recorded rate.
}
