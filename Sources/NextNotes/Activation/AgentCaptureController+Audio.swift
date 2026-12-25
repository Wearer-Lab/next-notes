import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation
import NextNotesCore

extension AgentCaptureController {
    func feedFile(
        _ url: URL,
        outputFormat: AVAudioFormat,
        deliver: @escaping @Sendable (AudioChunk) -> Void,
        markSecondInput: Bool = false
    ) async throws {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        let formatsMatch = sourceFormat == outputFormat
        let converter = formatsMatch
            ? nil : AVAudioConverter(from: sourceFormat, to: outputFormat)
        if !formatsMatch && converter == nil { throw TranscriptionError.noAudioFormat }
        let feedSeconds = CommandLine.arguments.contains("--voice-feed-10ms") ? 0.01 : 0.08
        if fileInputStartedAt == nil {
            SelfTest.diagnostic("VOICE_FILE_FEED_CADENCE=\(Int(feedSeconds * 1_000))ms")
        }
        let frames = AVAudioFrameCount(max(1, Int(sourceFormat.sampleRate * feedSeconds)))
        guard let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frames) else {
            throw TranscriptionError.noAudioFormat
        }
        let pacingClock = ContinuousClock()
        var nextFeed = pacingClock.now
        var maximumPacingLag: Duration = .zero
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: source)
            guard source.frameLength > 0 else { break }
            let delivered = if let converter {
                AudioConversion.convert(source, to: outputFormat, using: converter)
            } else {
                AudioConversion.copy(source)
            }
            guard let delivered else { throw TranscriptionError.noAudioFormat }
            let now = Date()
            if markSecondInput, fileSecondInputStartedAt == nil {
                fileSecondInputStartedAt = now
            }
            if fileInputStartedAt == nil {
                fileInputStartedAt = now
                fileInputOriginNanos = VoiceLatencyTimeline.nowNanos()
            }
            if AudioConversion.level(of: source) >= Limits.speechLevel {
                if fileFirstVoiceAt == nil {
                    fileFirstVoiceAt = now
                    // P2-01: same instants as the dates above, so a file-fed run's
                    // `voice.speech_end_to_endpoint` is the same measurement a live
                    // microphone makes rather than a second number beside it.
                    VoiceLatencyTimeline.shared.mark(.voiceOnset)
                }
                fileLastVoiceAt = now
                VoiceLatencyTimeline.shared.mark(.lastVoice, overwrite: true)
            }
            deliver(AudioChunk(buffer: delivered))
            let pacingLag = nextFeed.duration(to: pacingClock.now)
            maximumPacingLag = max(maximumPacingLag, pacingLag)
            if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-turn-benchmark" {
                filePacingErrorsMS.append(max(0, Double(pacingLag.components.seconds) * 1_000
                    + Double(pacingLag.components.attoseconds) / 1e15))
            }
            nextFeed += .seconds(Double(source.frameLength) / sourceFormat.sampleRate)
            try await pacingClock.sleep(until: nextFeed)
        }
        guard let silence = AVAudioPCMBuffer(pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(max(1, Int(outputFormat.sampleRate * feedSeconds)))) else {
            throw TranscriptionError.noAudioFormat
        }
        silence.frameLength = silence.frameCapacity
        for _ in 0..<Int(1.52 / feedSeconds) {
            try Task.checkCancellation()
            let channels = UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList)
            for channel in channels {
                if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) }
            }
            guard let owned = AudioConversion.copy(silence) else {
                throw TranscriptionError.noAudioFormat
            }
            deliver(AudioChunk(buffer: owned))
            let pacingLag = nextFeed.duration(to: pacingClock.now)
            maximumPacingLag = max(maximumPacingLag, pacingLag)
            if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-turn-benchmark" {
                filePacingErrorsMS.append(max(0, Double(pacingLag.components.seconds) * 1_000
                    + Double(pacingLag.components.attoseconds) / 1e15))
            }
            nextFeed += .seconds(Double(silence.frameLength) / outputFormat.sampleRate)
            try await pacingClock.sleep(until: nextFeed)
        }
        SelfTest.diagnostic("VOICE_FILE_MAX_PACING_LAG=\(maximumPacingLag)")
    }

    func stopEngine(closeVoiceActivity: Bool = true) async {
        let semanticDrain = smartTurn?.close() ?? smartTurnDrain
        smartTurn = nil
        smartTurnDrain = semanticDrain
        selectedSmartToken = nil
        selectedSmartBoundary = nil
        selectedDecoderStamp = nil
        decoderResetPrepared = false
        let activity = closeVoiceActivity ? voiceActivityInput : nil
        let activityDrain = closeVoiceActivity ? (activity?.close() ?? voiceActivityDrain) : nil
        if closeVoiceActivity {
            voiceActivityInput = nil
            voiceActivityDrain = activityDrain
            resetVoiceActivity()
        }
        AudioCaptureHub.shared.unsubscribe(.agent)
        fileFeedTask?.cancel()
        fileFeedTask = nil
        deferredFileFeed = nil
        audioContinuation?.finish()
        audioContinuation = nil
        turnAudioBacklog?.finish()
        turnAudioBacklog = nil
        // Keep the same task/owner until its native drain settles. A new session
        // joins that handle inside its detached preparation, never at key-down.
        turnDetectorTask?.cancel()
        fileCaptureFormat = nil
        fileDeliveryForTesting = nil
        turnDetectorReady = false
        localDecoderCaughtUp = false
        localOwnsPartial = false
        modelEOUAt = nil
        let draining = feedTask
        feedTask = nil
        let finishing = engine
        engine = nil
        consumeTask?.cancel()
        consumeTask = nil
        let drained: Void? = await withBoundedWait(RealtimeAgent.Limits.captureFinish) {
            if let draining { await draining.value }
        }
        if drained == nil { draining?.cancel() }
        await activityDrain?.value
        await semanticDrain?.value
        if let finishing {
            _ = await withBoundedWait(RealtimeAgent.Limits.captureFinish) {
                await finishing.finish()
            }
        }
    }

    /// Wake/activation intent, never a microphone wait. The existing decoder handle
    /// owns the optional load and is joined by capture reopen, pressure release and quit.
    @discardableResult
    func prepareResidentEOU() -> Bool {
        _ = prepareResidentVoiceActivity()
        guard !eouTerminationRequested, !isSessionActive, !eouPreparationPending,
              !AppRuntimeEnvironment.isSelfTestActive || (AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-eou"
                && CommandLine.arguments.contains("--voice-eou-reuse")),
              ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork,
              ProcessInfo.processInfo.thermalState == .nominal,
              let directory = LocalVoiceTurnDetector.cachedModelDirectory() else { return false }
        let detector = turnDetector ?? LocalVoiceTurnDetector(
            producerProbeForTesting: inputProducerProbeForTesting)
        turnDetector = detector
        let retiring = turnDetectorTask
        let probe = AppRuntimeEnvironment.isSelfTestActive ? inputProducerProbeForTesting : nil
        eouPreparationPending = true
        turnDetectorTask = Task.detached(priority: .utility) {
            await retiring?.value
            let quiet = await ComputeScheduler.shared.occupancy().busy.isEmpty
            let admitted = await MainActor.run {
                !Task.isCancelled && !self.eouTerminationRequested && !self.isSessionActive
                    && self.turnDetector === detector
                    && ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork
                    && ProcessInfo.processInfo.thermalState == .nominal
            }
            if quiet && admitted {
                do { try await detector.prepareCachedModels(from: directory, producerProbeForTesting: probe) }
                catch { await detector.close() }
                let release = await MainActor.run {
                    !self.isSessionActive && !ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork
                }
                if release { await detector.close() }
            }
            await MainActor.run { self.eouPreparationPending = false }
        }
        return true
    }

    // EOU_REUSE_COMMON_BEGIN
    func releaseIdleEOUUnderPressure() async {
        guard !isSessionActive else { return }
        let activity = voiceActivityInput
        voiceActivityInput = nil
        let activityDrain = activity?.close() ?? voiceActivityDrain
        voiceActivityDrain = activityDrain
        await activityDrain?.value
        // A session may reopen during that join; do not release its EOU weights.
        guard !isSessionActive, let detector = turnDetector else { return }
        let retiring = turnDetectorTask
        // Chain cleanup through the existing handle so reopen and quit can join it.
        let release = Task.detached(priority: .utility) {
            await retiring?.value
            let stillIdle = await MainActor.run {
                let capture = AgentCaptureController.shared
                return !capture.isSessionActive && capture.turnDetector === detector
            }
            if stillIdle { await detector.close() }
        }
        turnDetectorTask = release
        await release.value
    }

    func beginEOUTermination() -> Task<Void, Never>? {
        guard !eouTerminationRequested else { return nil }
        eouTerminationRequested = true
        // Refuse callbacks/new admission synchronously before any shutdown await.
        captureSessionID = nil
        let semanticDrain = smartTurn?.close() ?? smartTurnDrain
        smartTurn = nil
        smartTurnDrain = semanticDrain
        let activity = voiceActivityInput
        voiceActivityInput = nil
        let activityDrain = activity?.close() ?? voiceActivityDrain
        voiceActivityDrain = activityDrain
        let decoder = turnDetectorTask
        let detector = turnDetector
        turnDetectorTask = nil
        turnDetector = nil
        fileFeedTask?.cancel()
        turnAudioBacklog?.finish()
        decoder?.cancel()
        return Task { @MainActor in
            await self.endSession(source: .done)
            await decoder?.value
            await activityDrain?.value
            await semanticDrain?.value
            await detector?.close()
        }
    }

    /// Native EOU lifecycle only. The authored file and actual capture/decoder are unchanged;
    /// the existing turn handler records commits without starting LLM/TTS work.
    static func runEOUReuseSelfTest(wav: URL) async -> [String] {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-eou",
              CommandLine.arguments.contains("--voice-eou-reuse") else {
            return ["EOU reuse requires its exact diagnostic flag"]
        }
        let capture = AgentCaptureController.shared
        await capture.endSession(source: .done)
        let priorHandler = capture.turnHandlerForTesting
        let priorProbe = capture.inputProducerProbeForTesting
        let probe = VoiceInputProducerProbe(holdPrepare: false, holdFirstCommit: false)
        capture.inputProducerProbeForTesting = probe
        var records: [(UUID, String, EndpointSource)] = []
        capture.turnHandlerForTesting = { text in
            if let id = capture.captureSessionID {
                records.append((id, text, capture.lastEndpoint))
            }
        }
        var failures: [String] = []
        @MainActor func count(_ name: String, in probe: VoiceInputProducerProbe) -> Int {
            probe.snapshot().filter { $0.kind == name }.count
        }
        @MainActor func waitFor(_ predicate: @MainActor () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(8)
            while !predicate(), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return predicate()
        }
        do {
            // Same actual owner, native load/prime and handle before any PCM/capture.
            await capture.releaseIdleEOUUnderPressure()
            if LocalVoiceTurnDetector.cachedModelDirectory() == nil {
                throw AgentError.backendUnavailable("EOU resident fixture needs its installed model files.")
            }
            let missing = FileManager.default.temporaryDirectory
                .appendingPathComponent("EOUResidentMissing-\(UUID().uuidString)")
            if LocalVoiceTurnDetector.cachedModelDirectory(root: missing) != nil {
                failures.append("missing EOU cache admitted optional preparation")
            }
            if !capture.prepareResidentEOU() {
                failures.append("EOU arm did not admit callback-free resident preparation")
            }
            await capture.turnDetectorTask?.value
            let resident = capture.turnDetector
            let prepared = await resident?.modelsPreparedForTesting() ?? false
            if !prepared || count("prepare.loaded", in: probe) != 1 {
                failures.append("EOU arm did not load and prime its actual decoder before first capture")
            }
            if capture.isSessionActive || capture.captureSessionID != nil || !records.isEmpty
                || probe.snapshot().contains(where: { $0.kind == "captured" || $0.kind == "native.eou" }) {
                failures.append("resident preparation opened capture or admitted a user turn")
            }
            var sessionIDs: [UUID] = []
            for index in 0..<2 {
                try await capture.beginFileSession(wav: wav, prepareResources: false)
                guard let id = capture.captureSessionID else { throw TranscriptionError.notRunning }
                sessionIDs.append(id)
                if capture.prepareResidentEOU() {
                    failures.append("optional resident preparation was admitted during active capture")
                }
                if let resident, capture.turnDetector !== resident {
                    failures.append("first capture replaced its prepared EOU owner")
                }
                await capture.fileFeedTask?.value
                if !(await waitFor({ records.count > index })) {
                    failures.append("session \(index): native EOU did not commit its authored file")
                }
                await capture.waitForActiveTurnForTesting()
                if index == 1, let detector = capture.turnDetector {
                    let staleResetRan = await detector.resetForNextTurn(
                        onEndOfUtterance: { _, _ in }, onPartial: { _, _ in },
                        sessionID: sessionIDs.first)
                    if staleResetRan {
                        failures.append("retired session reset rebound the next native decoder callbacks")
                    }
                }
                // Capture before normal stop so original cleanup cannot hide an unjoined task.
                let decoder = capture.turnDetectorTask
                await capture.endSession(source: .done)
                await decoder?.value
            }
            if count("prepare.load", in: probe) != 1 || count("prepare.loaded", in: probe) != 1 {
                failures.append("two actual sessions reloaded EOU: load=\(count("prepare.load", in: probe)) completed=\(count("prepare.loaded", in: probe))")
            }
            if count("native.eou", in: probe) < 2 || records.count != 2
                || records.contains(where: { $0.1.isEmpty || $0.2 != .localEOU })
                || Set(records.map { $0.0 }) != Set(sessionIDs) || Set(sessionIDs).count != 2 {
                failures.append("native endpoints did not retain two distinct session identities")
            }
            if let detector = capture.turnDetector {
                if !(await detector.modelsPreparedForTesting()) {
                    failures.append("normal session close did not retain prepared EOU weights")
                }
            } else { failures.append("normal session close discarded the EOU owner") }
            let closedBefore = count("models.closed", in: probe)
            let idlePressure = ModelResidencyGuardian(releaseForTesting: {
                await capture.releaseIdleEOUUnderPressure()
            })
            idlePressure.receive(.warning)
            if !(await waitFor({ count("models.closed", in: probe) > closedBefore })) {
                failures.append("idle pressure did not release actual EOU models")
            }
            if let detector = capture.turnDetector, await detector.modelsPreparedForTesting() {
                failures.append("idle pressure left prepared EOU weights resident")
            }
            // Cold reload after pressure, held inside the SAME real preparation operation.
            let held = VoiceInputProducerProbe(holdPrepare: true, holdFirstCommit: false)
            capture.inputProducerProbeForTesting = held
            var warmPressureJoined = false
            let warmPressure: Task<Void, Never>?
            if capture.prepareResidentEOU() {
                if !(await waitFor({ count("prepare.held", in: held) == 1 })) {
                    failures.append("idle resident preparation never reached its owned native load/prime")
                }
                if capture.prepareResidentEOU() {
                    failures.append("held resident preparation admitted a second warm task")
                }
                warmPressure = Task { @MainActor in
                    await capture.releaseIdleEOUUnderPressure()
                    warmPressureJoined = true
                }
                for _ in 0..<20 { await Task.yield() }
                if warmPressureJoined {
                    failures.append("idle pressure returned before its held native preparation joined")
                }
                if capture.prepareResidentEOU() {
                    failures.append("pressure handle replacement lost pending warm admission")
                }
            } else {
                warmPressure = nil
                failures.append("pressure restart did not admit optional EOU preparation before capture")
            }
            try await capture.beginFileSession(wav: wav, deferFeed: true, prepareResources: false)
            let decoder = capture.turnDetectorTask
            if !(await waitFor({ count("prepare.held", in: held) == 1 })) {
                failures.append("pressure restart never reached the actual held load/prime")
            }
            let busyPressure = ModelResidencyGuardian(releaseForTesting: {
                await capture.releaseIdleEOUUnderPressure()
            })
            busyPressure.receive(.warning)
            for _ in 0..<20 { await Task.yield() }
            if count("models.closed", in: held) != 0 {
                failures.append("pressure released an active held decoder")
            }
            let quit = capture.beginEOUTermination()
            var joined = false
            let observeQuit = Task { @MainActor in
                if let quit { await quit.value }
                joined = true
            }
            for _ in 0..<20 { await Task.yield() }
            if quit == nil || joined { failures.append("quit did not join its held native preparation") }
            held.releaseAll()
            await observeQuit.value
            await warmPressure?.value
            if capture.eouPreparationPending {
                failures.append("joined quit retained stale resident preparation admission")
            }
            if let decoder { decoder.cancel(); await decoder.value }
            if quit == nil { await capture.endSession(source: .done) }
            await capture.beginSession(captureAudio: false)
            if capture.isSessionActive || capture.captureSessionID != nil {
                failures.append("quit reopened native capture admission")
            }
            if count("prepare.load", in: held) != 1 || count("prepare.loaded", in: held) != 1
                || count("models.closed", in: held) == 0 {
                failures.append("pressure reload/quit did not bind the same actual models")
            }
            capture.inputProducerProbeForTesting?.releaseAll()
        } catch {
            failures.append("EOU reuse native flow: \(error.localizedDescription)")
            capture.inputProducerProbeForTesting?.releaseAll()
        }
        let decoder = capture.turnDetectorTask
        await capture.endSession(source: .done)
        decoder?.cancel()
        await decoder?.value
        await capture.releaseIdleEOUUnderPressure()
        capture.turnHandlerForTesting = priorHandler
        capture.inputProducerProbeForTesting = priorProbe
        SelfTest.diagnostic("VOICE_EOU_REUSE_NATIVE sessions=\(records.count) load=\(count("prepare.load", in: probe)) completed=\(count("prepare.loaded", in: probe)) eou=\(count("native.eou", in: probe))")
        return failures
    }
    // EOU_REUSE_COMMON_END

    func resetVoiceActivity() {
        voiceActivityConsecutive = 0
        voiceActivityGeneration = nil
        voiceActivityLastProbe = nil
        voiceActivityQuietSince = nil
    }
    func noteVoiceActivity(_ probe: CaptureVoiceActivityInput.Probe,
                                  now: UInt64 = VoiceLatencyTimeline.nowNanos()) {
        defer { if AppRuntimeEnvironment.isSelfTestActive { voiceActivityObserverForTesting?(probe) } }
        // A model that fell behind cannot interpret an old buffer as current speech.
        let windowNanos: UInt64 = 256_000_000
        let audio = RealtimeAudioSession.shared
        let speech = AgentSpeechSynthesizer.shared
        guard isSessionActive, captureSessionID == probe.captureID,
              now >= probe.at, now - probe.at <= windowNanos else { return }
        if probe.probability >= 0.6 && probe.echoOK,
           let smartTurn, smartTurn.voiced(at: probe.at, now: now, sampleEnd: probe.sampleEnd) {
            heardSpeech = true
            if speechBeganAt == nil { speechBeganAt = Date() }
            let voicedAt = Date(timeIntervalSinceNow: -Double(now - probe.at) / 1_000_000_000)
            if lastSpeechAt.map({ voicedAt > $0 }) ?? true { lastSpeechAt = voicedAt }
            // A queued EOU cannot survive resumed near speech.
            modelEOUAt = nil
            wordlessModelEOU = false
        }
        guard let outputGeneration = probe.outputGeneration,
              speech.outputGeneration == outputGeneration else { return }
        if voiceActivityGeneration != probe.outputGeneration
            || voiceActivityLastProbe.map({ probe.at < $0 || probe.at - $0 > windowNanos }) == true {
            resetVoiceActivity()
            voiceActivityGeneration = probe.outputGeneration
        }
        voiceActivityLastProbe = probe.at
        if probe.probability >= 0.6 && probe.echoOK {
            voiceActivityQuietSince = nil
            voiceActivityConsecutive = min(2, voiceActivityConsecutive + 1)
            if voiceActivityConsecutive == 2 {
                _ = audio.duckForListening(captureID: probe.captureID,
                    outputGeneration: outputGeneration)
            }
        } else {
            voiceActivityConsecutive = 0
            if probe.probability < 0.35 {
                if voiceActivityQuietSince == nil { voiceActivityQuietSince = probe.at }
                let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                let novel = !text.isEmpty && !VoiceTurnPolicy.isHesitation(text)
                    && !VoiceTurnPolicy.isBackchannel(text, whileAssistantSpeaking: true)
                if !novel, let quiet = voiceActivityQuietSince,
                   probe.at >= quiet, probe.at - quiet >= 300_000_000 {
                    audio.releaseDuck(captureID: probe.captureID,
                        outputGeneration: outputGeneration)
                }
            } else { voiceActivityQuietSince = nil }
        }
    }

    func startVAD() {
        vadTask?.cancel()
        vadTask = Task { @MainActor [weak self] in
            while let self, self.isSessionActive, !Task.isCancelled {
                // A confirmed model EOU owns the trigger until its turn
                // commits; the loop must not relabel that commit `.loop`.
                if self.modelEOUAt == nil {
                    self.lastEndpointTrigger = .loop
                }
                _ = await self.tick(force: false)
                try? await Task.sleep(for: Limits.tick)
            }
        }
    }

    func stopVAD() {
        vadTask?.cancel()
        vadTask = nil
    }

    /// A residual-energy/coherence candidate is useful for scheduling, but does
    /// not identify a speaker. Never latch it into transcript echo policy: one
    /// false candidate used to admit all subsequent playback words for a turn.
    func noteAcousticLevel(_ level: Float, nearCandidate: Bool) {
        noteLevel(level, nearCandidate: nearCandidate)
    }

    func noteLevel(_ level: Float, nearCandidate: Bool = false) {
        let shadowFloorBefore = voiceShadowHasFloor
        defer { if voiceShadowHasFloor != shadowFloorBefore { VoiceSession.shared.producerDidSettle() } }
        inputLevel = level
        guard isSessionActive else { return }
        if level >= Limits.speechLevel {
            // A loud sample is not a user speech-start event, including while
            // the model is thinking. Keep capture live and wait for a novel
            // transcript fragment above before interrupting output or work.
            heardSpeech = true
            if speechBeganAt == nil { speechBeganAt = Date() }
            if let began = speechBeganAt,
               Date().timeIntervalSince(began) >= 0.12,
               (!RealtimeAudioSession.shared.isSpeaking || nearCandidate) {
                if !acousticFloorHeldForTurn {
                    acousticFloorHeldForTurn = true
                    _ = shadowTurnIfNeeded()
                    // Pause new worker effects as soon as sustained near speech
                    // is plausible. Only novel words may stop spoken output.
                    VoiceConversationCoordinator.shared.inputActivityStarted()
                }
                stageFrontendIfNeeded()
            }
            lastSpeechAt = Date()
            lastActivityAt = Date()
            if !RealtimeAudioSession.shared.isSpeaking || nearCandidate {
                modelEOUAt = nil
                wordlessModelEOU = false
            }
        }
        // Mic levels continue arriving while the answer model or a tool runs.
        // They must not replace the work/reply card on every audio buffer.
        if RealtimeAgent.shared.voiceInputActive
            || (!RealtimeAgent.shared.isThinking && !RealtimeAudioSession.shared.isSpeaking) {
            self.level = level
            MainActorSection.run("island.listening") {
                VoiceSession.shared.listeningFeed(transcript: transcript, level: level, force: RealtimeAgent.shared.voiceInputActive)
            }
        }
    }

    /// Kept off the live mic path until the physical false-near gate passes.
    /// A candidate pauses only the current playback token; lexical policy
    /// still decides whether to hard-stop it.
    func considerListeningCandidate(_ nearCandidate: Bool, now: Date = Date()) {
        guard isSessionActive, let captureID = captureSessionID else { return }
        let audio = RealtimeAudioSession.shared
        if nearCandidate {
            _ = audio.pauseForListening(captureID: captureID, now: now)
        }
        // Once playback is paused its render reference disappears. Continued
        // cleaned mic energy is then the person's speech, not a reason to
        // resume after the 250 ms near-quiet release window.
        let heldSpeech = AgentSpeechSynthesizer.shared.isPausedForListening
            && inputLevel >= Limits.speechLevel
        audio.reviewListeningPause(captureID: captureID,
            nearSpeech: nearCandidate || heldSpeech,
            recognizedSpeech: !transcript.isEmpty, now: now)
    }

    func resumeListeningAfterDiscard() {
        guard let captureID = captureSessionID else { return }
        _ = RealtimeAudioSession.shared.resumeAfterListening(captureID: captureID)
    }

    func stageFrontendIfNeeded() {
        guard isSessionActive, !wakeConfirmationPending, turnHandlerForTesting == nil,
              !frontendStagedForTurn, !deferFrontendForEOU else { return }
        frontendStagedForTurn = true
        let request = VoiceConversationCoordinator.shared.stagingRequest()
        let captureID = captureSessionID
        let epoch = turnEpoch
        Task {
            guard isSessionActive, captureSessionID == captureID, turnEpoch == epoch else { return }
            do {
                try await LocalVoiceFrontend.shared.stageNextTurn(
                    system: request.system, messages: request.messages)
            } catch {
                Log.agent.error("local voice turn stage: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated static func cleanedMicLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        AudioConversion.level(of: buffer)
    }

    nonisolated static func pcmPeak(_ buffer: AVAudioPCMBuffer) -> Float {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        let stride = buffer.stride
        var peak: Float = 0
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<count { peak = max(peak, abs(samples[index * stride])) }
        } else if let samples = buffer.int16ChannelData?[0] {
            for index in 0..<count {
                peak = max(peak, abs(Float(samples[index * stride]) / 32768))
            }
        }
        return peak
    }

    func markLocalDecoderCaughtUp(captureID: UUID, reason: String) {
        guard captureSessionID == captureID else { return }
        localDecoderCaughtUp = true
    }

    func releaseLocalDecoderOwnership(reason: String) {
        localEchoRecognition = .init()
        wordlessModelEOU = false
        let owned = localOwnsPartial
        localDecoderCaughtUp = false
        localOwnsPartial = false
        modelPartialText = ""
        modelFinalText = ""
        modelEOUAt = nil
        if owned {
            transcript = filterAppleRecognition(rawTranscript)
            prepareResponseForRecognizedSpeech(transcript)
            Log.agent.info("voice partial owner: Apple fallback · \(reason, privacy: .public)")
        }
    }

    func noteModelEOU(_ modelText: String) {
        guard isSessionActive, turnDetectorReady else { return }
        // An endpoint inside an old replay tail has the same freshness limit
        // as a partial. Apple retains live ownership until native catch-up.
        guard smartTurn == nil || localDecoderCaughtUp else { return }
        echoProbeDiagnostic("local endpoint=\(modelText) wordlessEligible=\(canSettleWordlessModelEOU)")
        guard !modelText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            // Preserve the event without manufacturing a transcript or a turn.
            // Recheck at tick: a subsequent Apple/local revision may have words.
            wordlessModelEOU = canSettleWordlessModelEOU
            return
        }
        wordlessModelEOU = false
        heardSpeech = true
        if speechBeganAt == nil {
            speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech)
        }
        if lastSpeechAt == nil { lastSpeechAt = Date() }
        modelFinalText = modelText.trimmingCharacters(in: .whitespacesAndNewlines)
        modelTextChangedAt = Date()
        modelEOUAt = Date()
        VoiceLatencyTimeline.shared.mark(.eouConfirmed)
        // A confirmed local endpoint owns its own wording, including a shorter
        // correction. Text length is not a measure of decoder progress.
        localOwnsPartial = true
        transcript = filterLocalRecognition(modelFinalText, provisional: false)
        prepareResponseForRecognizedSpeech(transcript)
        if fileFeedTask != nil {
            let fromVoiceEnd = fileLastVoiceAt.map {
                String(format: "%.3f", Date().timeIntervalSince($0))
            } ?? "none"
            let appleAge = lastTranscriptChangeAt.map {
                String(format: "%.3f", Date().timeIntervalSince($0))
            } ?? "none"
            SelfTest.diagnostic("VOICE_MODEL_EOU=sinceVoiceEnd \(fromVoiceEnd)s appleRevisionAge \(appleAge)s text=\(modelFinalText)")
        }
        // P0-10: a confirmed model endpoint evaluates the turn immediately
        // instead of waiting for the next VAD tick. `force: false` keeps every
        // gate, including the silence check that protects against echo.
        lastEndpointTrigger = .eou
        Task { @MainActor [weak self] in
            _ = await self?.tick(force: false)
        }
    }

    func noteModelPartial(_ modelText: String) {
        guard isSessionActive, turnDetectorReady else { return }
        let candidate = modelText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate != modelPartialText else { return }
        echoProbeDiagnostic("local partial=\(candidate) caughtUp=\(localDecoderCaughtUp)")
        wordlessModelEOU = false
        modelPartialText = candidate
        modelTextChangedAt = Date()
        VoiceLatencyTimeline.shared.mark(.asrFirstPartial)
        if fileFeedTask != nil {
            fileModelPartialCount += 1
            fileLastModelPartialText = candidate
        }
        if localDecoderCaughtUp, !candidate.isEmpty, !localOwnsPartial {
            localOwnsPartial = true
            Log.agent.info("voice partial owner: local decoder caught up")
        }
        if fileFeedTask != nil {
            let fromVoice = fileFirstVoiceAt.map { String(format: "%.3f", Date().timeIntervalSince($0)) } ?? "none"
            SelfTest.diagnostic("VOICE_MODEL_PARTIAL=voice+\(fromVoice)s text=\(candidate) apple=\(!rawTranscript.isEmpty)")
        }
        // A backlog partial cannot prove a new interruption. Apple owns live
        // input until the local audio watermark catches up, regardless of how
        // many words either recognizer has emitted.
        guard localOwnsPartial else { return }
        let userTurn = filterLocalRecognition(candidate)
        if fileFeedTask != nil {
            SelfTest.diagnostic("VOICE_MODEL_PARTIAL_FILTERED=\(userTurn)")
        }
        guard !userTurn.isEmpty else {
            if localOwnsPartial {
                transcript = ""
                prepareResponseForRecognizedSpeech("")
            }
            return
        }
        if localOwnsPartial { transcript = userTurn }
        heardSpeech = true
        if speechBeganAt == nil {
            speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech)
        }
        if lastSpeechAt == nil { lastSpeechAt = Date() }
        lastActivityAt = Date()
        considerSpeechInterruption(userTurn, source: .local)
    }

    func makeEOUCallback(captureID: UUID, epoch: Int) -> LocalVoiceTurnDetector.Callback {
        let producerProbeForTesting = inputProducerProbeForTesting
        let progress = turnDetector?.progress
        return { modelText, stamp in
            producerProbeForTesting?.record("callback.eou", epoch: epoch)
            // P2-01: stamped on FluidAudio's own thread, before the hop to the main actor,
            // because that hop is `voice.eou_hop` — the part nobody could see before.
            VoiceLatencyTimeline.shared.mark(.eouRaw)
            VoiceLatencyTimeline.shared.mark(.eouCallback)
            Task { @MainActor in
                defer { producerProbeForTesting?.record("callback.eou.handled", epoch: epoch) }
                let capture = AgentCaptureController.shared
                guard capture.captureSessionID == captureID,
                      capture.turnEpoch == epoch, capture.turnDetectorReady,
                      progress?.apply(stamp) == true else { return }
                MainActorSection.run("asr.local") { capture.noteModelEOU(modelText) }
            }
        }
    }

    func makePartialCallback(captureID: UUID, epoch: Int) -> LocalVoiceTurnDetector.Callback {
        let progress = turnDetector?.progress
        return { modelText, stamp in
            Task { @MainActor in
                let capture = AgentCaptureController.shared
                guard capture.captureSessionID == captureID,
                      capture.turnEpoch == epoch, capture.turnDetectorReady,
                      progress?.apply(stamp) == true else { return }
                MainActorSection.run("asr.local") { capture.noteModelPartial(modelText) }
            }
        }
    }

    enum PartialSource { case apple, local, selected }

    func considerSpeechInterruption(_ userTurn: String, source: PartialSource = .selected) {
        let shadowFloorBefore = voiceShadowHasFloor
        defer { if voiceShadowHasFloor != shadowFloorBefore { VoiceSession.shared.producerDidSettle() } }
        // A standalone hesitation is conversational timing, not a barge-in.
        // Keep it available for endpoint delivery, but do not let its two
        // letters stop playback or mark the turn as overlapping speech.
        let isHesitation = VoiceTurnPolicy.isHesitation(userTurn)
        // A revised partial that collapses into a filler must also cancel an
        // older speculative request, without starting a new generation.
        let ownsPreparation = source == .selected
            || (source == .apple && !localOwnsPartial)
            || (source == .local && localOwnsPartial)
        if ownsPreparation {
            prepareResponseForRecognizedSpeech(isHesitation ? "" : userTurn)
        }
        if RealtimeAudioSession.shared.isSpeaking && !userTurn.isEmpty && !isHesitation {
            overlappedAssistantSpeech = true
        }
        // Energy alone is not a user speech-start event: TTS crosses the VAD
        // threshold. A short backchannel holds no new objective; an extended
        // correction must still yield the speaker on its next ASR revision.
        if (RealtimeAudioSession.shared.isSpeaking || RealtimeAgent.shared.isThinking
            || VoiceConversationCoordinator.shared.hasActiveWork),
           userTurn.count >= Limits.minCharacters,
           !Self.isInFlightRepeat(userTurn, previous: lastEmittedRequest),
           !Self.isCommittedTranscriptRevision(userTurn, committed: committedPrefix),
           !isHesitation,
           !VoiceTurnPolicy.isBackchannel(userTurn,
               whileAssistantSpeaking: overlappedAssistantSpeech),
           let began = speechBeganAt,
           Date().timeIntervalSince(began) >= Limits.minSpeech {
            stageFrontendIfNeeded()
            if fileFeedTask != nil && fileFirstNovelASRAt == nil {
                fileFirstNovelASRAt = Date()
            }
            // This is still a provisional recognizer hypothesis. Hold the
            // current output token and its queued clauses in place so an echo
            // or revised empty tail can resume it. The input barrier is held
            // once per turn; repeatedly revising the same partial must not
            // churn its epoch or release a generated effect.
            if !acousticFloorHeldForTurn {
                echoProbeDiagnostic("provisional hold text=\(userTurn) source=\(source)")
                acousticFloorHeldForTurn = true
                _ = shadowTurnIfNeeded()
                VoiceConversationCoordinator.shared.inputActivityStarted()
            }
            if let captureID = captureSessionID {
                _ = RealtimeAudioSession.shared.pauseForListening(
                    captureID: captureID)
            }
        }
    }

    /// Useful lexical input may start cancelable speculative inference before
    /// the acoustic floor. Stable floor publication keeps its duration gate;
    /// an empty revision cancels preparation. Do not clear the final
    /// partial in resetTurn: handle() compares the exact committed request.
    func prepareResponseForRecognizedSpeech(_ userTurn: String) {
        guard isSessionActive, !wakeConfirmationPending, captureSessionID != nil,
              turnHandlerForTesting == nil, !deferFrontendForEOU else { return }
        let trimmed = userTurn.trimmingCharacters(in: .whitespacesAndNewlines)
        let beganLongEnough = speechBeganAt.map {
            Date().timeIntervalSince($0) >= Limits.minSpeech
        } ?? false
        let candidate = trimmed.count >= Limits.minCharacters
            && !Self.isInFlightRepeat(trimmed, previous: lastEmittedRequest)
            && !Self.isCommittedTranscriptRevision(trimmed, committed: committedPrefix)
            && !VoiceTurnPolicy.isHesitation(trimmed)
            && !VoiceTurnPolicy.isBackchannel(trimmed,
                whileAssistantSpeaking: overlappedAssistantSpeech)
            ? trimmed : ""
        let changed = candidate != lastPreparedPartial
        if changed { lastPreparedPartial = candidate }
        if !candidate.isEmpty, beganLongEnough {
            let shadow = VoiceSession.shared
            let turn = shadowTurnIfNeeded()
            if changed || shadow.state.floor != .userProvisional(turn) {
                shadow.noteFloorProducer()
                shadow.send(.partial(turn, text: candidate, stable: true))
            }
        }
        guard changed else { return }
        VoiceConversationCoordinator.shared.prepareResponseIfUseful(candidate)
    }

}
