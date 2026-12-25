import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation
import NextNotesCore

extension AgentCaptureController {
    @discardableResult
    func tick(force: Bool) async -> Bool {
        guard !wakeConfirmationPending else { return false }
        defer {
            if isSessionActive {
                VoiceSession.shared.send(.timer(.quietWindow))
                VoiceSession.shared.send(.timer(.idleCheck))
            }
        }
        guard !tickInFlight else { return false }
        tickInFlight = true
        defer { tickInFlight = false }
        guard isSessionActive else { return false }
        let now = Date()

        // A first ASR fragment can arrive before minSpeech. Reconsider its
        // retained words when the VAD timer reaches that duration, even if the
        // recognizer emits no second fragment. The agent guards a turn from
        // stopping playback more than once.
        if !RealtimeAgent.shared.voiceInputActive, !transcript.isEmpty {
            considerSpeechInterruption(transcript)
        }

        let wordlessEndpoint = wordlessModelEOU && canSettleWordlessModelEOU
        let legacyEligible = wordlessEndpoint || modelEOUAt != nil ||
            (lastSpeechAt.map { now.timeIntervalSince($0) >=
                (turnDetectorReady ? 1.2 : Limits.endpointSilence) } ?? false)
        let candidateText = pendingTurn(provisional: false)
        let changedAt = localOwnsPartial ? modelTextChangedAt : lastTranscriptChangeAt
        let stable = modelEOUAt != nil || (changedAt.map {
            now.timeIntervalSince($0) >= (localOwnsPartial ? 0.08 : Limits.transcriptSettle)
        } ?? false)
        let semantic = smartTurn?.evaluate(now: VoiceLatencyTimeline.nowNanos(),
            usableText: !candidateText.isEmpty, transcriptStable: stable,
            localText: localOwnsPartial, legacyEligible: legacyEligible,
            appleAudioThrough: appleAudioThrough)
        // Wordless activity still settles through the existing discard path;
        // a missing transcript must not hold the acoustic/effect floor forever.
        let endpointEligible = (semantic.map { $0.decision != .wait } ?? legacyEligible)
            || (candidateText.isEmpty && legacyEligible)
        if heardSpeech,
           let lastSpeechAt,
           let began = speechBeganAt,
           (wordlessEndpoint || endpointEligible),
           now.timeIntervalSince(began) >= Limits.minSpeech,
           (wordlessEndpoint || modelEOUAt != nil || semantic?.decision == .complete ||
                (lastTranscriptChangeAt.map { now.timeIntervalSince($0) >= Limits.transcriptSettle } ?? true)),
           (inputLevel <= Limits.silenceLevel || force) {
            let text = wordlessEndpoint ? "" : pendingTurn(provisional: false)
            if text.isEmpty {
                echoProbeDiagnostic("discard wordlessEndpoint=\(wordlessEndpoint)")
                Log.agent.info("realtime · discarded speech activity without usable words")
                commitRawTurn()
                VoiceSession.shared.send(.inputDiscarded(shadowTurnIfNeeded(), .noWords))
                resumeListeningAfterDiscard()
                RealtimeAgent.shared.discardVoiceInput()
                await LocalVoiceFrontend.shared.clearStagedTurn()
                // P2-01: a discarded utterance has no endpoint and no request, so none of
                // its intervals are a measurement. Forget them rather than writing spans
                // between two moments that were never part of a turn.
                VoiceLatencyTimeline.shared.discardTurn("no-usable-words")
                resetTurn()
                return true
            }
            if text.count >= Limits.minCharacters {
                if VoiceTurnPolicy.isBackchannel(text,
                    whileAssistantSpeaking: overlappedAssistantSpeech) {
                    Log.agent.info("realtime · absorbed conversational acknowledgment")
                    commitRawTurn()
                    VoiceSession.shared.send(.inputDiscarded(shadowTurnIfNeeded(), .backchannel))
                    resumeListeningAfterDiscard()
                    RealtimeAgent.shared.discardVoiceInput()
                    await LocalVoiceFrontend.shared.clearStagedTurn()
                    VoiceLatencyTimeline.shared.discardTurn("backchannel")
                    resetTurn()
                    return true
                }
                if text != rawTranscript {
                    Log.agent.info("realtime · removed playback from mixed turn")
                }
                if RealtimeAgent.shared.isThinking,
                   Self.isInFlightRepeat(text, previous: lastEmittedRequest) {
                    // A repeated question or its unfinished prefix is not a new
                    // command. Keep listening briefly for a different ending;
                    // otherwise absorb the duplicate without cancelling the read.
                    if now.timeIntervalSince(lastSpeechAt) < 2.5,
                       Self.isPartialRepeat(text, previous: lastEmittedRequest) {
                        return false
                    }
                    Log.agent.info("realtime · ignored repeated in-flight request")
                    commitRawTurn()
                    VoiceSession.shared.send(.inputDiscarded(shadowTurnIfNeeded(), .inFlightRepeat))
                    resumeListeningAfterDiscard()
                    RealtimeAgent.shared.discardVoiceInput()
                    await LocalVoiceFrontend.shared.clearStagedTurn()
                    VoiceLatencyTimeline.shared.discardTurn("in-flight-repeat")
                    resetTurn()
                    return true
                }
                if RealtimeAudioSession.shared.isLikelyPlaybackEcho(text) {
                    Log.agent.info("realtime · discarded playback echo")
                    commitRawTurn()
                    VoiceSession.shared.send(.inputDiscarded(shadowTurnIfNeeded(), .playbackEcho))
                    resumeListeningAfterDiscard()
                    RealtimeAgent.shared.discardVoiceInput()
                    await LocalVoiceFrontend.shared.clearStagedTurn()
                    VoiceLatencyTimeline.shared.discardTurn("playback-echo")
                    resetTurn()
                    return true
                }
                if Self.isCommittedTranscriptRevision(text, committed: committedPrefix) {
                    Log.agent.info("realtime · discarded revised transcript")
                    commitRawTurn()
                    VoiceSession.shared.send(.inputDiscarded(shadowTurnIfNeeded(), .revisedTranscript))
                    resumeListeningAfterDiscard()
                    RealtimeAgent.shared.discardVoiceInput()
                    await LocalVoiceFrontend.shared.clearStagedTurn()
                    VoiceLatencyTimeline.shared.discardTurn("committed-revision")
                    resetTurn()
                    return true
                }
                if Self.isGoodbye(text) {
                    isSessionActive = false
                    VoiceConversationCoordinator.shared.closeSession()
                    VoiceSession.shared.send(.sessionClosed(.goodbye))
                    await LocalVoiceFrontend.shared.clearStagedTurn()
                    VoicePlaybackDelivery.shared.outputSessionClosed()
                    RealtimeAudioSession.shared.end()
                    await emitTurn(text, source: .goodbye, continueSession: false)
                    stopVAD()
                    await stopEngine()
                } else {
                    selectedSmartToken = semantic?.token
                    selectedSmartBoundary = semantic?.endSample
                    selectedDecoderStamp = semantic?.decoderStamp
                    if let semantic {
                        VoiceLatencyTimeline.shared.note("turn_policy", semantic.reason)
                    }
                    await emitTurn(text, source: semantic?.decision == .complete ? .smartTurn :
                        (modelEOUAt == nil ? .vad : .localEOU),
                        continueSession: true)
                }
                return true
            }
        }

        if VoiceConversationCoordinator.shared.notAddressedCloseDue(now: now) {
            await endSession(source: .notAddressed)
            return true
        }
        if VoicePlaybackDelivery.shared.flushOutput(userHasFloor: heardSpeech || !pendingTurn().isEmpty) {
            lastActivityAt = now
            return false
        }
        if !heardSpeech,
           !RealtimeAgent.shared.isThinking,
           !VoiceConversationCoordinator.shared.hasActiveWork,
           !RealtimeAudioSession.shared.isSpeaking,
           pendingTurn().isEmpty,
           let lastActivityAt,
           now.timeIntervalSince(lastActivityAt) >= Limits.idleSession {
            await endSession(source: .idle)
            return true
        }
        return false
    }

    /// Publish the reset and recover the complete successor tail before any
    /// committed-turn effect. Uses the existing PCM ring and ASR queue.
    func prepareSelectedDecoderReset() -> Bool {
        guard let selectedSmartToken, let boundary = selectedSmartBoundary else { return true }
        guard let smartTurn, let captureID = captureSessionID,
              let turnDetector, let turnAudioBacklog else { return false }
        let nextEpoch = turnEpoch &+ 1
        let eou = makeEOUCallback(captureID: captureID, epoch: nextEpoch)
        let partial = makePartialCallback(captureID: captureID, epoch: nextEpoch)
        var dropped = 0
        let admitted = smartTurn.claimCommit(selectedSmartToken, boundary: boundary) { successor in
            var replay: TurnAudioBacklog.Entry?
            if !successor.samples.isEmpty {
                guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                    sampleRate: 16_000, channels: 1, interleaved: false),
                    let buffer = AVAudioPCMBuffer(pcmFormat: format,
                        frameCapacity: AVAudioFrameCount(successor.samples.count)),
                    let channel = buffer.floatChannelData?[0] else { return false }
                buffer.frameLength = AVAudioFrameCount(successor.samples.count)
                successor.samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
                let now = DispatchTime.now().uptimeNanoseconds
                let age = now >= successor.capturedAtNanos ? Double(now - successor.capturedAtNanos) / 1e9 : 0
                let input = inputProducerProbeForTesting?.replayInput(sequence: successor.sequence,
                    frames: Int(boundary)..<Int(successor.endSample))
                replay = (AudioChunk(buffer: buffer), Date().addingTimeInterval(-age),
                    successor.sequence, successor.endSample, input, true)
            }
            return turnDetector.progress.commit(ifPublished: selectedDecoderStamp,
                sessionID: captureID, fromEpoch: turnEpoch, toEpoch: nextEpoch, through: boundary) {
                dropped = turnAudioBacklog.installReset(.init(through: boundary, epoch: nextEpoch,
                    eou: eou, partial: partial), successor: replay,
                    replayEnd: successor.endSample, sequence: successor.sequence)
            }
        }
        if admitted { decoderResetPrepared = true; eouDroppedChunks += dropped }
        return admitted
    }

    func emitTurn(
        _ text: String,
        source: EndpointSource,
        continueSession: Bool
    ) async {
        guard !wakeConfirmationPending else { return }
        if let inputProducerProbeForTesting {
            // Harness-only: text/endpoint eligibility was selected by the real
            // tick; permit the next file's input to arrive before this commit.
            let selectedCaptureID = captureSessionID
            await inputProducerProbeForTesting.holdFirstCommit(epoch: turnEpoch)
            guard isSessionActive, captureSessionID == selectedCaptureID,
                !Task.isCancelled else {
                inputProducerProbeForTesting.record("commit.aborted")
                return
            }
        }
        if let selectedSmartToken,
           smartTurn?.stillCurrent(selectedSmartToken, decoderStamp: selectedDecoderStamp) != true { return }
        if selectedSmartToken != nil {
            guard Self.normalized(pendingTurn(provisional: false)) == Self.normalized(text),
                  prepareSelectedDecoderReset() else { return }
        }
        inputProducerProbeForTesting?.record("commit.emitted", epoch: turnEpoch)
        let shadowTurn = shadowTurnIfNeeded()
        // P2-01: the turn's endpoint. The source is part of the measurement, because a VAD
        // fallback and a confirmed model EOU are two different latencies wearing one name.
        VoiceLatencyTimeline.shared.mark(.endpoint)
        VoiceLatencyTimeline.shared.note("endpoint_source", source.rawValue)
        lastEndpoint = source
        if fileFeedTask != nil {
            fileCommittedTurns += 1
            fileEndpointAt = Date()
            if let modelEOUAt {
                fileEOUCommitTrigger = lastEndpointTrigger
                SelfTest.diagnostic("VOICE_ENDPOINT_TRIGGER=\(lastEndpointTrigger.rawValue)")
                SelfTest.diagnostic("VOICE_MODEL_EOU_TO_ENDPOINT=\(Date().timeIntervalSince(modelEOUAt))s")
            }
        }
        // A committed non-filler turn is now user-owned. Hard-stop the held
        // output before ending the input phase; a provisional partial never
        // reaches this path and therefore cannot destroy a reply that later
        // turns out to be playback echo.
        if !(continueSession && VoiceTurnPolicy.isHesitation(text)) {
            VoiceSession.shared.interrupt(.committed(shadowTurn))
            VoiceSession.shared.send(.committed(shadowTurn, text: text))
            RealtimeAgent.shared.userSpeechStarted()
        }
        // The acoustic floor ended. Keep the coordinator's inputPending effect
        // barrier until the committed text reaches the frontend below.
        RealtimeAgent.shared.userSpeechEnded()
        lastEmittedRequest = text
        wakeRemainder = ""
        let modelSuppliedText = shouldUseModelText() || localOwnsPartial
        let committedModelText = shouldUseModelText() ? modelFinalText : modelPartialText
        commitRawTurn()
        if modelSuppliedText {
            // Apple can publish its cumulative late result after this EOU.
            // Use the model's committed words as a prefix so it cannot become
            // a duplicate command when SpeechAnalyzer catches up.
            let base = latestFullTranscript.isEmpty
                ? committedPrefix : latestFullTranscript
            committedPrefix = Self.mergedCommittedPrefix(base: base,
                appleTurn: rawTranscript, localTurn: committedModelText)
        }
        resetTurn()
        // Commit input independently of work. An active work item receives this
        // as a revision; playback interruption alone never cancels its producer.
        Log.agent.info("realtime · endpoint \(source.rawValue, privacy: .public)")
        // A standalone filler is committed so the coordinator can hold the
        // user's thought open, but it must not cancel a response or stop TTS.
        // Keep the testing sink on this path so the self-test proves delivery
        // without writing user history or invoking a model.
        if continueSession, VoiceTurnPolicy.isHesitation(text) {
            VoiceSession.shared.send(.inputActivity(shadowTurn))
            VoiceSession.shared.send(.hesitation(shadowTurn, text: text))
            if let testHandler = turnHandlerForTesting {
                await testHandler(text)
            } else {
                VoiceConversationCoordinator.shared.noteHesitation(text)
            }
            lastActivityAt = Date()
            return
        }
        if RealtimeAgent.shared.isThinking {
            RealtimeAgent.shared.interrupt()
        }
        activeTurnTask?.cancel()
        _ = ACPConfirmationGate.shared.cancel()
        turnGeneration &+= 1
        let generation = turnGeneration
        if continueSession {
            // `startVAD` awaits `tick`. Awaiting a tool here would prevent the
            // next utterance from reaching another endpoint until that tool
            // returned (up to twenty seconds). Own the reply separately.
            voiceShadowQueuedTurn = shadowTurn
            if AppRuntimeEnvironment.isSelfTestActive { voiceShadowQueuedObserverForTesting?() }
            activeTurnTask = Task { @MainActor [weak self] in
                self?.voiceShadowQueuedTurn = nil
                if let testHandler = self?.turnHandlerForTesting {
                    await testHandler(text)
                } else {
                    _ = await RealtimeAgent.shared.handle(text, source: .voice, turn: shadowTurn)
                }
                guard let self, self.turnGeneration == generation, self.isSessionActive else {
                    return
                }
                self.activeTurnTask = nil
                VoiceSession.shared.producerDidSettle()
                self.lastActivityAt = Date()
                VoiceSession.shared.listeningFeed(transcript: "", level: 0)
            }
            if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-island",
               let activeTurnTask, let observer = islandTurnObserverForTesting {
                // Capture the existing Task synchronously before its first actor hop.
                // An expired installed scope still exposes its handle for joined cleanup.
                observer(activeTurnTask, text, islandTurnScopeForTesting?() == true)
            }
            return
        }
        _ = await RealtimeAgent.shared.handle(text, source: .voice, turn: shadowTurn)
        lastActivityAt = Date()
    }

    /// Observe the SAME entered capture Task before internal slot clearing.
    /// No product Task, query, await, or ownership transfer is added.
    @discardableResult
    func observeIslandTurnForTesting(root: URL, bridge: TaskBridge,
        _ observer: (@MainActor (Task<Void, Never>, String, Bool) -> Void)?) -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-island",
              bridge.permitsHarness,
              VoiceConversationCoordinator.shared.taskBridgeOverrideForTesting === bridge,
              VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge),
              IslandState.sharedContextMatchesForTesting(root: root, bridge: bridge),
              !isSessionActive, activeTurnTask == nil else { return false }
        islandTurnObserverForTesting = observer
        if observer == nil { islandTurnScopeForTesting = nil }
        else { islandTurnScopeForTesting = { [weak self, weak bridge] in
            guard let self, let bridge, bridge.permitsHarness, self.isSessionActive,
                  VoiceSession.shared.state.sessionID == self.captureSessionID else { return false }
            return VoiceConversationCoordinator.shared.taskBridgeOverrideForTesting === bridge
                && VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge)
                && IslandState.sharedContextMatchesForTesting(root: root, bridge: bridge)
        } }
        return true
    }

    /// Wait for a lightweight test turn before asserting its reply.
    func waitForActiveTurnForTesting() async {
        await activeTurnTask?.value
    }

    func noteAssistantReply(_ text: String) {
        lastReply = text
    }

    /// Support for the controlled producer regression. This emits no pass marker.
    /// The flag's conductor must apply the recipe in the retained report and
    /// require actual native callbacks, frame coverage and expected commit counts.
    func beginInputProducerFixtureForTesting(wav: URL,
        holdPrepare: Bool, holdFirstCommit: Bool,
        committed: @escaping @MainActor (String) async -> Void) async throws
        -> VoiceInputProducerProbe {
        guard AppRuntimeEnvironment.isSelfTestActive else { throw TranscriptionError.notRunning }
        await endSession(source: .done)
        let probe = VoiceInputProducerProbe(holdPrepare: holdPrepare,
            holdFirstCommit: holdFirstCommit)
        inputProducerProbeForTesting = probe
        turnHandlerForTesting = committed
        do {
            try await beginFileSession(wav: wav, deferFeed: true,
                prepareResources: false)
            return probe
        } catch {
            probe.releaseAll()
            inputProducerProbeForTesting = nil
            turnHandlerForTesting = nil
            await endSession(source: .done)
            throw error
        }
    }

    func startInputProducerFixtureFeedForTesting() {
        guard AppRuntimeEnvironment.isSelfTestActive, inputProducerProbeForTesting != nil else { return }
        startDeferredFileFeed()
    }

    func feedInputProducerFixtureSecondForTesting(wav: URL) async throws {
        guard AppRuntimeEnvironment.isSelfTestActive, let probe = inputProducerProbeForTesting,
            let format = fileCaptureFormat, let deliver = fileDeliveryForTesting else {
            throw TranscriptionError.notRunning
        }
        fileFeedTask?.cancel()
        await fileFeedTask?.value
        probe.beginSecondInput()
        try await feedFile(wav, outputFormat: format,
            deliver: deliver, markSecondInput: true)
    }

    func endInputProducerFixtureForTesting(secondFeed: Task<Void, Error>? = nil) async -> [String] {
        guard AppRuntimeEnvironment.isSelfTestActive else { return ["input fixture cleanup requires self-test mode"] }
        // Existing stopEngine drops these handles after cancellation. Retain
        // them before releasing held operations so the next fixture cannot
        // mistake returned session cleanup for completed native cleanup.
        let tasks: [(String, Task<Void, Never>?)] = [
            ("first feed", fileFeedTask), ("native decoder", turnDetectorTask),
            ("VAD", vadTask), ("turn handler", activeTurnTask),
            ("Apple feed", feedTask), ("Apple results", consumeTask)
        ]
        // Release continuations before endSession waits for the real decoder.
        inputProducerProbeForTesting?.releaseAll()
        secondFeed?.cancel()
        await endSession(source: .done)
        var failures: [String] = []
        for (name, task) in tasks {
            guard let task else { continue }
            task.cancel()
            let joined: Void? = await withBoundedWait(RealtimeAgent.Limits.captureFinish) {
                await task.value
            }
            if joined == nil { failures.append("cleanup did not join \(name)") }
        }
        if let secondFeed {
            let joined: Bool? = await withBoundedWait(RealtimeAgent.Limits.captureFinish) {
                _ = await secondFeed.result
                return true
            }
            if joined == nil { failures.append("cleanup did not join second feed") }
        }
        inputProducerProbeForTesting = nil
        turnHandlerForTesting = nil
        return failures
    }

    /// Two paced requests share one decoder and one microphone-session epoch.
    /// The second starts as soon as the first endpoint is observed. This
    /// exercises the asynchronous decoder reset at a real turn boundary while
    /// routing committed text only to an in-memory recorder.
    static func runVoiceRapidTurnsSelfTest(first: URL, second: URL) async -> [String] {
        let capture = AgentCaptureController.shared
        await capture.endSession(source: .done)
        var turns: [(text: String, source: EndpointSource, at: Date)] = []
        let priorHandler = capture.turnHandlerForTesting
        capture.turnHandlerForTesting = { text in
            turns.append((text, capture.lastEndpoint, Date()))
        }
        var failures = await LocalVoiceTurnDetector.operationGateSelfTestFailures()
        do {
            try await capture.beginFileSession(wav: first, prepareResources: false)
            let firstDeadline = Date().addingTimeInterval(8)
            while turns.isEmpty && Date() < firstDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            // The first feed is still supplying its silence tail when EOU
            // commits. Remove that tail and start the next request at once.
            if capture.fileFeedCompletedAt != nil {
                failures.append("first file feed ended before EOU; rapid tail cancellation was not exercised")
            }
            capture.fileFeedTask?.cancel()
            await capture.fileFeedTask?.value
            if let error = capture.fileFeedFailure { failures.append("first file feed: \(error)") }
            guard let format = capture.fileCaptureFormat,
                let deliver = capture.fileDeliveryForTesting else {
                throw TranscriptionError.notRunning
            }
            if turns.count != 1 {
                failures.append("first request did not commit exactly once before the next onset: \(turns.count)")
            }
            try await capture.feedFile(second, outputFormat: format,
                deliver: deliver, markSecondInput: true)
            let secondDeadline = Date().addingTimeInterval(4)
            while turns.count < 2 && Date() < secondDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            failures.append("rapid turn capture failed: \(error.localizedDescription)")
        }
        SelfTest.diagnostic("VOICE_RAPID_TURNS=\(turns.map { "\($0.source.rawValue):\($0.text)" }) "
            + "eouResets=\(capture.fileEOUResets) drops=\(capture.eouDroppedChunks)")
        if let firstCommit = turns.first?.at,
           let secondSample = capture.fileSecondInputStartedAt {
            let gap = secondSample.timeIntervalSince(firstCommit)
            SelfTest.diagnostic("VOICE_RAPID_COMMIT_TO_SECOND_SAMPLE=\(gap)s")
            if gap < 0 || gap >= 0.1 {
                failures.append("second request began too late to test decoder reset: \(gap)s")
            }
        } else {
            failures.append("rapid probe did not measure commit-to-second-sample gap")
        }
        if turns.count != 2 { failures.append("expected two turns, got \(turns.count)") }
        if turns.first?.text.lowercased().contains("haiku") != true {
            failures.append("first request lost its haiku text")
        }
        if turns.dropFirst().first?.text.lowercased().contains("stop speaking") != true {
            failures.append("rapid second request lost its stop-speaking text")
        }
        if turns.contains(where: { $0.source != .localEOU }) {
            failures.append("a rapid turn did not close from the local EOU model")
        }
        capture.turnHandlerForTesting = priorHandler
        await capture.endSession(source: .done)
        return failures
    }

    /// File-paced, model-backed integration probe. The file enters the same
    /// capture delivery closure as the mic; the real frontend and TTS remain
    /// active. No output is mixed back into this file, so this is not a live
    /// acoustic double-talk or physical audibility test.
    /// The file enters the live delivery closure, decoder, tick and commit sink.
    /// Replies/effects are replaced by the existing test sink; no owner history.
    static func runTurnEndpointBenchmark(wav: URL) async -> VoiceTurnBenchmark.Observation {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-turn-benchmark" else {
            return .init(words: "", commits: [], source: "none", pacingMS: nil,
                         failure: "isolated turn benchmark required")
        }
        guard LocalVoiceTurnDetector.cachedModelDirectory() != nil else {
            return .init(words: "", commits: [], source: "none", pacingMS: nil,
                         failure: "cached Parakeet EOU unavailable; diagnostic cannot download owner assets")
        }
        let capture = AgentCaptureController.shared
        await capture.endSession(source: .done)
        let previous = capture.turnHandlerForTesting
        let previousProbe = capture.inputProducerProbeForTesting
        let probe = VoiceInputProducerProbe(holdPrepare: false, holdFirstCommit: false)
        capture.inputProducerProbeForTesting = probe
        var words = ""
        capture.turnHandlerForTesting = { text in
            words = text
        }
        var failure: String?
        do {
            try await capture.beginFileSession(wav: wav, deferFeed: true, prepareResources: false)
            await capture.smartTurn?.waitUntilLoaded()
            await capture.voiceActivityInput?.waitUntilLoaded()
            guard capture.voiceActivityInput?.snapshot().artifact?.contains("silero-vad-unified-v6.0.0.mlmodelc") == true else {
                throw NSError(domain: "TurnBenchmark", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "pinned32ms Silero unavailable; SDK fallback is not pair evidence"])
            }
            if capture.smartTurn?.isReady() != true {
                throw NSError(domain: "TurnBenchmark", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: capture.smartTurn?.modelFailure() ?? "Smart Turn unavailable"])
            }
            // Preparation is observed separately; the paced input is never used to
            // conceal a decoder that is still loading a missing multi-GB model.
            let preparationDeadline = Date().addingTimeInterval(30)
            while !capture.turnDetectorReady, Date() < preparationDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard capture.turnDetectorReady else {
                throw NSError(domain: "TurnBenchmark", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "cached Parakeet EOU unavailable"])
            }
            capture.startDeferredFileFeed()
            await capture.fileFeedTask?.value
            try await Task.sleep(for: .milliseconds(500))
            if let error = capture.fileFeedFailure { failure = error }
        } catch { failure = error.localizedDescription }
        let source = capture.lastEndpoint.rawValue
        let commits = probe.snapshot().filter { $0.kind == "commit.emitted" }.compactMap { event -> Double? in
            guard let origin = capture.fileInputOriginNanos, event.atNanos >= origin else { return nil }
            return Double(event.atNanos - origin) / 1_000_000
        }
        let pacing = capture.filePacingErrorsMS.sorted()
        let p95 = pacing.isEmpty ? nil : pacing[min(pacing.count - 1, Int(Double(pacing.count - 1) * 0.95))]
        await capture.endSession(source: .done)
        await capture.turnDetectorTask?.value
        await capture.waitForActiveTurnForTesting()
        capture.turnHandlerForTesting = previous
        capture.inputProducerProbeForTesting = previousProbe
        return .init(words: words, commits: commits, source: source, pacingMS: p95, failure: failure)
    }

    static func runVoicePipelineSelfTest(wav: URL,
        appleFastResults: Bool = true) async -> [String] {
        let capture = AgentCaptureController.shared
        await capture.endSession(source: .done)
        do {
            try await capture.beginFileSession(wav: wav,
                appleFastResults: appleFastResults)
        } catch {
            await capture.endSession(source: .done)
            return ["could not open file-fed voice session: \(error.localizedDescription)"]
        }
        let speech = AgentSpeechSynthesizer.shared
        let priorPlaybackEvent = speech.onPlaybackEvent
        var firstAudioAcknowledged = false
        var firstAudioAt: Date?
        speech.onPlaybackEvent = { event in
            priorPlaybackEvent?(event)
            if case .startAcknowledged = event {
                firstAudioAcknowledged = true
                if firstAudioAt == nil { firstAudioAt = Date() }
            }
        }
        var failures: [String] = []
        await capture.fileFeedTask?.value
        if let failure = capture.fileFeedFailure { failures.append("file feed: \(failure)") }
        let deadline = Date().addingTimeInterval(55)
        while Date() < deadline,
              (capture.fileCommittedTurns == 0 || capture.lastReply.isEmpty
                || !firstAudioAcknowledged) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if capture.fileCommittedTurns != 1 {
            failures.append("expected one committed spoken turn, got \(capture.fileCommittedTurns)")
        }
        if capture.lastEndpoint != .localEOU && capture.lastEndpoint != .smartTurn {
            failures.append("file speech did not end from local EOU model: \(capture.lastEndpoint.rawValue)")
        }
        // P0-10: a confirmed model EOU must evaluate the endpoint itself. A
        // commit from the 100 ms VAD loop means the person waited up to a tick
        // after Parakeet had already ended their turn.
        if capture.lastEndpoint == .localEOU,
           let trigger = capture.fileEOUCommitTrigger, trigger != .eou {
            failures.append("model EOU waited for the VAD tick")
        }
        if capture.lastReply.isEmpty { failures.append("local frontend produced no answer") }
        if !firstAudioAcknowledged { failures.append("TTS supplied no first-audio acknowledgement") }
        let recognized = capture.lastEmittedRequest
        SelfTest.diagnostic("VOICE_PIPELINE_TRANSCRIPT=\(recognized)")
        SelfTest.diagnostic("VOICE_PIPELINE_REPLY=\(capture.lastReply)")
        SelfTest.diagnostic("VOICE_PIPELINE_ASR_FEED=chunks \(capture.fileASRFeedChunks), frames \(capture.fileASRFeedFrames), peak \(capture.fileASRFeedPeak), results \(capture.fileASRChunkCount)")
        SelfTest.diagnostic("VOICE_PIPELINE_APPLE_MODE=fast \(appleFastResults), firstResult \(capture.fileFirstAppleASRAt.map { String($0.timeIntervalSince(capture.fileFirstVoiceAt ?? $0)) } ?? "none")")
        SelfTest.diagnostic("VOICE_PIPELINE_MODEL_PARTIALS=\(capture.fileModelPartialCount), last \(capture.fileLastModelPartialText)")
        SelfTest.diagnostic("VOICE_PIPELINE_EOU_QUEUE=firstProcess \(capture.fileFirstEOUProcessSeconds.map(String.init(describing:)) ?? "none"), resets \(capture.fileEOUResets), drops \(capture.eouDroppedChunks)")
        if CommandLine.arguments.contains("--voice-feed-10ms"),
           capture.fileEOUResets != 0 || capture.eouDroppedChunks != 0 {
            failures.append("10ms cold capture lost EOU input: resets \(capture.fileEOUResets), drops \(capture.eouDroppedChunks)")
        }
        if !recognized.lowercased().contains("haiku") {
            failures.append("real ASR did not recognize the fixture's haiku request")
        }
        if !recognized.lowercased().contains("tell me") {
            failures.append("streaming ASR lost the beginning of the fixture request")
        }
        let reply = capture.lastReply.lowercased()
        if !reply.contains("poem") || !(reply.contains("three") || reply.contains("3")) {
            failures.append("voice answer did not explain the fixture's three-line poem; nonempty fallback is not success")
        }
        if let lastVoice = capture.fileLastVoiceAt, let endpoint = capture.fileEndpointAt {
            SelfTest.diagnostic("VOICE_PIPELINE_VOICE_TO_ENDPOINT=\(endpoint.timeIntervalSince(lastVoice))")
        }
        if let endpoint = capture.fileEndpointAt, let firstAudioAt {
            SelfTest.diagnostic("VOICE_PIPELINE_ENDPOINT_TO_FIRST_AUDIO=\(firstAudioAt.timeIntervalSince(endpoint))")
        }
        if let inputStart = capture.fileInputStartedAt, let firstAudioAt {
            SelfTest.diagnostic("VOICE_PIPELINE_INPUT_TO_FIRST_AUDIO=\(firstAudioAt.timeIntervalSince(inputStart))")
        }
        await capture.endSession(source: .done)
        speech.onPlaybackEvent = priorPlaybackEvent
        return failures
    }

    /// Real TTS plays while the file-fed production recognizers listen. This
    /// proves a novel ASR fragment can interrupt an active output queue; the
    /// separately measured live microphone probe is needed for room acoustics.
    static func runVoiceBargeSelfTest(wav: URL,
        appleFastResults: Bool = true) async -> [String] {
        let capture = AgentCaptureController.shared
        let speech = AgentSpeechSynthesizer.shared
#if DEBUG || NEXTNOTES_SELFTEST
        if let far = SelfTest.value(after: "--voice-duck-replay") {
            return await voiceDuckReplay(far: URL(fileURLWithPath: far), near: wav)
        }
#endif
        let pocketProbe = AgentSpeechSynthesizer.pocketProbeRequested(
            requested: AppRuntimeEnvironment.requestedSelfTestFlag, arguments: CommandLine.arguments)
        if CommandLine.arguments.contains("--voice-test-pocket") && !pocketProbe {
            return ["Pocket modifier requires the barge diagnostic alone"]
        }
        let oldEngine = speech.engineOverrideForTesting
        defer { speech.engineOverrideForTesting = oldEngine }
        if pocketProbe {
            speech.engineOverrideForTesting = "pocket"
            await PocketAgentVoice.shared.prepare()
            guard PocketAgentVoice.shared.isReady else { return ["Pocket is unavailable"] }
        }
        await capture.endSession(source: .done)
        do { try await capture.beginFileSession(wav: wav, deferFeed: true,
            appleFastResults: appleFastResults) }
        catch { return ["could not open barge-in session: \(error.localizedDescription)"] }
        if CommandLine.arguments.contains("--voice-feed-10ms") {
            await capture.voiceActivityInput?.waitUntilLoaded()
            let state = capture.voiceActivityInput?.snapshot()
            SelfTest.diagnostic("VOICE_DUCK_MODEL=\(state?.artifact ?? "unavailable") source=FluidInference/silero-vad-coreml")
            if state?.ready != true {
                SelfTest.diagnostic("VOICE_BARGE_ABSENT: VAD artifact unavailable: \(state?.failure ?? "not prepared")")
                await capture.endSession(source: .done)
                return ["VAD artifact unavailable; live duck measurement cannot run"]
            }
        }
        let audio = RealtimeAudioSession.shared
        let priorPlaybackEvent = speech.onPlaybackEvent
        let priorTurnHandler = capture.turnHandlerForTesting
        let priorActivityObserver = capture.voiceActivityObserverForTesting
        defer { capture.voiceActivityObserverForTesting = priorActivityObserver }
        if pocketProbe && CommandLine.arguments.contains("--voice-feed-10ms") {
            capture.voiceActivityObserverForTesting = { probe in
                let sinceVoice = capture.fileFirstVoiceAt.map { Date().timeIntervalSince($0) }
                let age = (Double(VoiceLatencyTimeline.nowNanos()) - Double(probe.at)) / 1e9
                SelfTest.diagnostic("VOICE_DUCK_PROBE probability=\(probe.probability) echoOK=\(probe.echoOK) age_s=\(age) sinceVoice_s=\(sinceVoice.map(String.init(describing:)) ?? "none") gain=\(speech.outputGain)")
            }
        }
        // A successful interruption is the subject of this probe. Do not let
        // the fixture's imperative sentence launch a tool task afterward.
        capture.turnHandlerForTesting = { _ in }
        var firstOutputAt: Date?
        var interruptedAt: Date?
        var acknowledgedClauses = 0
        speech.onPlaybackEvent = { event in
            priorPlaybackEvent?(event)
            switch event {
            case .startAcknowledged:
                acknowledgedClauses += 1
                if firstOutputAt == nil { firstOutputAt = Date() }
            case .interrupted:
                if interruptedAt == nil { interruptedAt = Date() }
            default: break
            }
        }
        let longReply = "Let me explain this carefully. A haiku is a short poem with a vivid image. "
            + "It often notices a small change in nature or daily life. "
            + "The sound and the pause matter as much as the words. "
            + "I can give you several examples and explain each one in turn."
        audio.speak(OutputScheduler.tokenForTesting(), longReply)
        let outputDeadline = Date().addingTimeInterval(20)
        while firstOutputAt == nil && Date() < outputDeadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        var failures: [String] = []
        SelfTest.diagnostic("VOICE_BARGE_ROUTE requested=\(pocketProbe ? "pocket" : "selected") pocketProbeBacking=\(speech.isPocketProbePlayback) scope=file-fed-asr")
        if pocketProbe && !speech.isPocketProbePlayback {
            failures.append("explicit Pocket barge diagnostic used another backing")
        } else if firstOutputAt == nil || !audio.isSpeaking {
            failures.append("real TTS was not playing before voice input began")
        } else {
            capture.startDeferredFileFeed()
            await capture.fileFeedTask?.value
            if let failure = capture.fileFeedFailure { failures.append("file feed: \(failure)") }
            let stopDeadline = Date().addingTimeInterval(8)
            while interruptedAt == nil && Date() < stopDeadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let pausedAt = audio.lastListeningPauseAt
            if interruptedAt == nil || audio.lastBargeInStopSeconds == nil {
                failures.append("novel ASR did not interrupt real TTS")
            }
            if capture.fileFirstNovelASRAt == nil {
                failures.append("no novel ASR fragment reached barge-in policy")
            }
            if let pausedAt {
                if let stopped = interruptedAt, pausedAt > stopped {
                    failures.append("reversible pause was observed after the hard stop")
                }
            } else {
                failures.append("novel ASR hard-stopped TTS without a reversible pause")
            }
            SelfTest.diagnostic("VOICE_BARGE_DIAGNOSTIC=inputStarted:\(capture.fileInputStartedAt != nil) "
                + "appleFast:\(appleFastResults) "
                + "firstVoice:\(capture.fileFirstVoiceAt != nil) "
                + "maxCleanedLevel:\(capture.fileMaxCleanedLevel) "
                + "asrFeedChunks:\(capture.fileASRFeedChunks) "
                + "asrFeedFrames:\(capture.fileASRFeedFrames) "
                + "asrFeedPeak:\(capture.fileASRFeedPeak) "
                + "asrChunks:\(capture.fileASRChunkCount) "
                + "modelPartials:\(capture.fileModelPartialCount) "
                + "eouFirstProcess:\(capture.fileFirstEOUProcessSeconds.map(String.init(describing:)) ?? "none") "
                + "eouResets:\(capture.fileEOUResets) eouDrops:\(capture.eouDroppedChunks) "
                + "lastModelPartial:\(capture.fileLastModelPartialText) "
                + "raw:\(capture.fileLastASRText) "
                + "filtered:\(capture.fileLastFilteredASRText) "
                + "emitted:\(capture.lastEmittedRequest)")
            if let voice = capture.fileFirstVoiceAt, let stopped = interruptedAt {
                SelfTest.diagnostic("VOICE_BARGE_VOICE_TO_STOP=\(stopped.timeIntervalSince(voice))")
            }
            if let novel = capture.fileFirstNovelASRAt, let stopped = interruptedAt {
                SelfTest.diagnostic("VOICE_BARGE_ASR_TO_STOP=\(stopped.timeIntervalSince(novel))")
            }
            if let voice = capture.fileFirstVoiceAt, let pausedAt {
                SelfTest.diagnostic("VOICE_BARGE_VOICE_TO_PAUSE=\(pausedAt.timeIntervalSince(voice))")
            }
            if let novel = capture.fileFirstNovelASRAt, let pausedAt {
                SelfTest.diagnostic("VOICE_BARGE_ASR_TO_PAUSE=\(pausedAt.timeIntervalSince(novel))")
            }
            if CommandLine.arguments.contains("--voice-feed-10ms") {
                let nativeProbes = capture.voiceActivityInput?.snapshot().nativeProbes ?? 0
                SelfTest.diagnostic("VOICE_DUCK_NATIVE_PROBES=\(nativeProbes)")
                if nativeProbes == 0 { failures.append("no native Silero callback consumed cleaned capture") }
                if let duckAt = audio.lastListeningDuckAt,
                   let voice = capture.fileFirstVoiceAt {
                    let seconds = duckAt.timeIntervalSince(voice)
                    SelfTest.diagnostic("VOICE_BARGE_VOICE_TO_DUCK=\(seconds)")
                    if seconds < 0 || seconds > 0.200 {
                        failures.append("voice to duck \(seconds)s exceeds 0.200s")
                    }
                    if pausedAt == nil || duckAt >= pausedAt! {
                        failures.append("no duck before reversible pause")
                    }
                } else { failures.append("no duck before reversible pause") }
            }
            if pocketProbe && !speech.isPocketProbePlayback { failures.append("Pocket failed over during barge diagnostic") }
            let countAtStop = acknowledgedClauses
            try? await Task.sleep(for: .seconds(1))
            if acknowledgedClauses != countAtStop {
                failures.append("an old queued TTS clause restarted after barge-in")
            }
        }
        await capture.endSession(source: .done)
        speech.onPlaybackEvent = priorPlaybackEvent
        capture.turnHandlerForTesting = priorTurnHandler
        return failures
    }

}
