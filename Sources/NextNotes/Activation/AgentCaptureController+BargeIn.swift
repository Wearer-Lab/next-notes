import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation

extension AgentCaptureController {
    static func isInFlightRepeat(_ text: String, previous: String) -> Bool {
        let current = repeatWords(text)
        return !current.isEmpty &&
            (current == repeatWords(previous) || isPartialRepeat(text, previous: previous))
    }

#if DEBUG || NEXTNOTES_SELFTEST
    static func transcriptBoundarySelfTestFailures() -> [String] {
        var failures: [String] = []
        for (base, apple, local, expected) in [
            ("Open Safari now", "Open Safari now", "Open Safari", "Open Safari now"),
            ("Hello. Open", "Open", "Open Safari", "hello open safari"),
            ("Hello.", "", "Open Safari", "Hello. Open Safari"),
            ("Hello. Tell me a poem", "Tell me a poem", "Explain a haiku", "Hello. Tell me a poem")
        ] {
            if mergedCommittedPrefix(base: base, appleTurn: apple, localTurn: local) != expected {
                failures.append("local endpoint manufactured a duplicate Apple cursor: \(base) / \(local)")
            }
        }
        if pending(full: "Check email.", committed: "check email") != "" {
            failures.append("a revised cumulative transcript became a new turn")
        }
        if pending(full: "Check email. What about the calendar?", committed: "Check email")
            != "What about the calendar?" {
            failures.append("a new turn was lost after a punctuation revision")
        }
        if pending(full: "Check email. Open Safari now.", committed: "check email")
            != "Open Safari now." {
            failures.append("a revised prefix changed the new request's casing")
        }
        let prior = "Can you hear me? Yes, I can hear you clearly. How would...? "
            + "Why did you stop talking? I up the two"
        let revised = "Can you hear me? Yes, I can hear you clearly. How would...? "
            + "Why did you stop talking? I... I... up the to two long."
        if pending(full: revised, committed: prior) != "long." {
            failures.append("a revised ASR tail replayed the whole 09:07 conversation")
        }
        if pending(full: "Check email", committed: "Check email. Open Safari now.") != "" {
            failures.append("a revoked cumulative tail became a new request")
        }
        if pending(full: revised + " Open my calendar.", committed: prior)
            != "long. Open my calendar." {
            failures.append("a new request after a revised ASR tail was lost")
        }
        if !isCommittedTranscriptRevision("check email", committed: "Check email.") {
            failures.append("the old request could be re-emitted")
        }
        if isCommittedTranscriptRevision("what about the calendar", committed: "Check email") {
            failures.append("a novel request was mistaken for an old revision")
        }
        if !isInFlightRepeat("What is", previous: "What's the content of my calendar for today?") {
            failures.append("a partial repeat interrupted its original calendar read")
        }
        if isInFlightRepeat("Open Safari", previous: "What's on my calendar?") {
            failures.append("a different request was suppressed as a repeat")
        }
        return failures
    }

    static func turnPolicySelfTestFailures() -> [String] {
        var failures = VoiceTurnPolicy.selfTestFailures()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
            let samples = buffer.floatChannelData?[0] else {
            failures.append("could not construct quiet-speech PCM")
            return failures
        }
        buffer.frameLength = 160
        for i in 0..<160 { samples[i] = 0.01 }
        if cleanedMicLevel(buffer) < Limits.speechLevel {
            failures.append("quiet speech did not reach mic speech threshold")
        }
        for i in 0..<160 { samples[i] = 0 }
        if cleanedMicLevel(buffer) > Limits.silenceLevel {
            failures.append("silent PCM held the mic floor")
        }
        return failures
    }

    /// Authored far-only and double-talk, actual Silero and actual AEC -> gain.
    /// Captured timestamps use sample time; this is not a physical room or wall-clock gate.
    static func voiceDuckReplay(far: URL, near: URL) async -> [String] {
        func samples(_ url: URL) throws -> [Float] {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32,
                                      interleaved: false)
            guard file.processingFormat.sampleRate == 16_000,
                  file.processingFormat.channelCount == 1,
                  file.length > 0, file.length < 16_000 * 120,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                      frameCapacity: AVAudioFrameCount(file.length)) else { throw CocoaError(.coderInvalidValue) }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { throw CocoaError(.coderInvalidValue) }
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        let farSamples: [Float], nearSamples: [Float]
        do { farSamples = try samples(far); nearSamples = try samples(near) }
        catch {
            SelfTest.diagnostic("VOICE_BARGE_ABSENT: authored16k VAD replay fixtures unavailable: \(error.localizedDescription)")
            return ["authored VAD replay fixtures unavailable; measurement cannot run"]
        }
        guard let onset = nearSamples.firstIndex(where: { abs($0) >= 0.06 }),
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                  sampleRate: 16_000, channels: 1, interleaved: false),
              let render = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
              let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
              let rendered = render.floatChannelData?[0], let captured = mic.floatChannelData?[0] else {
            return ["authored VAD replay has no measurable speech/PCM"]
        }
        let capture = AgentCaptureController.shared
        let audio = RealtimeAudioSession.shared
        let speech = AgentSpeechSynthesizer.shared
        await capture.endSession(source: .done)
        let backing = RecordingSpeechBacking()
        speech.useTestingBacking(backing)
        let priorObserver = capture.voiceActivityObserverForTesting
        defer { capture.voiceActivityObserverForTesting = priorObserver; speech.restoreSystemBacking() }
        await capture.beginSession(captureAudio: false)
        guard let id = capture.captureSessionID else { return ["VAD replay capture unavailable"] }
        let input = CaptureVoiceActivityInput(captureID: id, retiring: capture.voiceActivityDrain) { probe in
            await MainActor.run { capture.noteVoiceActivity(probe, now: probe.at) }
        }
        capture.voiceActivityInput = input
        await input.waitUntilLoaded()
        let state = input.snapshot()
        SelfTest.diagnostic("VOICE_DUCK_MODEL=\(state.artifact ?? "unavailable") source=FluidInference/silero-vad-coreml scope=authored-sample-replay")
        guard state.ready else {
            SelfTest.diagnostic("VOICE_BARGE_ABSENT: VAD replay model unavailable: \(state.failure ?? "not prepared")")
            await capture.endSession(source: .done)
            return ["VAD replay artifact unavailable; measurement cannot run"]
        }
        var failures: [String] = []
        for doubleTalk in [false, true] {
            await input.waitForProbe()
            input.resetSamplesForTesting()
            capture.resetVoiceActivity()
            audio.speak(OutputScheduler.tokenForTesting(), "This same reply keeps playing during the replay.")
            speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
            AcousticEchoProcessor.shared.reset()
            let generation = speech.outputGeneration
            let before = input.snapshot().nativeProbes
            let anchor = VoiceLatencyTimeline.nowNanos()
            var duckAt: UInt64?
            var lastGain: Float = 1
            capture.voiceActivityObserverForTesting = { probe in
                if backing.outputGain < lastGain && duckAt == nil { duckAt = probe.at }
                lastGain = backing.outputGain
            }
            let frames = max(farSamples.count + 480, 16_000 + nearSamples.count + 8_000)
            for start in stride(from: 0, to: frames, by: 160) {
                render.frameLength = 160; mic.frameLength = 160
                for i in 0..<160 {
                    let at = start + i
                    rendered[i] = at < farSamples.count ? farSamples[at] : 0
                    let echoIndex = at - 480
                    let echo: Float = echoIndex >= 0 && echoIndex < farSamples.count ? farSamples[echoIndex] * 0.35 : 0
                    let nearIndex = at - 16_000
                    let own: Float = doubleTalk && nearIndex >= 0 && nearIndex < nearSamples.count ? nearSamples[nearIndex] : 0
                    captured[i] = echo + own
                }
                AcousticEchoProcessor.shared.feedRendered(render)
                let cleaned = AcousticEchoProcessor.shared.process(AudioChunk(buffer: mic))
                input.ingest(cleaned.buffer, evidence: AcousticEchoProcessor.shared.evidenceSnapshot(),
                    outputGeneration: generation, at: anchor + UInt64(start + 160) * 62_500)
                await input.waitForProbe()
            }
            let probes = input.snapshot().nativeProbes - before
            let delay = duckAt.map { (Double($0) - Double(anchor)) / 1e9 - Double(16_000 + onset) / 16_000 }
            SelfTest.diagnostic("VOICE_DUCK_REPLAY mode=\(doubleTalk ? "double-talk" : "echo-only") nativeProbes=\(probes) duck=\(duckAt != nil) onsetToDuckSample=\(delay.map(String.init(describing:)) ?? "none")")
            if probes == 0 { failures.append("native VAD replay produced no callback") }
            if !doubleTalk && duckAt != nil { failures.append("pure authored echo ducked playback") }
            if doubleTalk && (delay == nil || delay! < 0 || delay! > 0.200) {
                failures.append("actual cleaned double-talk VAD did not duck within0.200s of authored onset")
            }
            if backing.paused || speech.currentPlaybackToken == 0 { failures.append("VAD replay paused/stopped output") }
        }
        let completed = input.snapshot().nativeProbes
        await capture.endSession(source: .done)
        input.ingest(mic, evidence: AcousticEchoProcessor.shared.evidenceSnapshot(),
            outputGeneration: speech.outputGeneration, at: VoiceLatencyTimeline.nowNanos())
        await input.waitForProbe()
        if input.snapshot().ready || input.snapshot().nativeProbes != completed || backing.outputGain != 1 {
            failures.append("closed native VAD input remained admitted or left output ducked")
        }
        return failures
    }

    /// Scripted probabilities test actual Capture -> AudioSession -> backing ownership.
    /// Native Silero/AEC qualification remains the unchanged authored barge/replay path.
    static func voiceDuckHostCases() async -> [String] {
        let windowFailures = await CaptureVoiceActivityInput.windowGenerationSelfTestFailures()
        let capture = AgentCaptureController.shared
        let audio = RealtimeAudioSession.shared
        let speech = AgentSpeechSynthesizer.shared
        await capture.endSession(source: .done)
        let backing = RecordingSpeechBacking()
        speech.useTestingBacking(backing)
        let priorHandler = capture.turnHandlerForTesting
        capture.turnHandlerForTesting = { _ in }
        defer {
            capture.turnHandlerForTesting = priorHandler
            speech.restoreSystemBacking()
        }
        await capture.beginSession(captureAudio: false)
        guard let id = capture.captureSessionID else { return ["duck host capture unavailable"] }
        audio.speak(OutputScheduler.tokenForTesting(), "The same reply must keep playing.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        let generation = speech.outputGeneration
        let token = speech.currentPlaybackToken
        let stopCount = backing.stopCount
        let events = VoiceSession.shared.eventCount
        let pending = VoiceConversationCoordinator.shared.inputPending
        let start: UInt64 = 1_000_000_000
        func probe(_ probability: Float, _ echoOK: Bool, _ at: UInt64,
                   captureID: UUID? = nil, output: UInt64? = nil) {
            capture.noteVoiceActivity(.init(captureID: captureID ?? id,
                outputGeneration: output ?? generation, probability: probability,
                echoOK: echoOK, at: at), now: at)
        }
        var failures = windowFailures
        probe(0.9, false, start)
        probe(0.9, false, start + 50_000_000)
        probe(0.9, true, start + 100_000_000, captureID: UUID())
        probe(0.9, true, start + 150_000_000, output: generation &+ 1)
        if backing.outputGain != 1 { failures.append("echo or stale capture/output ducked playback") }
        probe(0.9, true, start + 200_000_000)
        if backing.outputGain != 1 { failures.append("one probability probe ducked playback") }
        probe(0.9, true, start + 250_000_000)
        let duckAt = audio.lastListeningDuckAt
        if backing.outputGain != RealtimeAudioSession.bargeDuckGain || duckAt == nil {
            failures.append("two valid probes did not duck actual current backing")
        }
        if speech.currentPlaybackToken != token || backing.paused || backing.stopCount != stopCount
            || VoiceSession.shared.eventCount != events
            || VoiceConversationCoordinator.shared.inputPending != pending {
            failures.append("VAD-only duck paused/stopped playback or raised a conversational barrier")
        }
        probe(0.9, true, start + 300_000_000)
        if audio.lastListeningDuckAt != duckAt { failures.append("duplicate VAD restamped first duck") }
        audio.releaseDuck(captureID: UUID(), outputGeneration: generation)
        audio.releaseDuck(captureID: id, outputGeneration: generation &+ 1)
        if backing.outputGain != RealtimeAudioSession.bargeDuckGain {
            failures.append("stale release changed the current duck")
        }
        probe(0.1, true, start + 350_000_000)
        probe(0.1, true, start + 450_000_000)
        probe(0.1, true, start + 550_000_000)
        if backing.outputGain != RealtimeAudioSession.bargeDuckGain {
            failures.append("duck released before300ms of observed silence")
        }
        probe(0.1, true, start + 650_000_000)
        if backing.outputGain != 1 { failures.append("observed300ms quiet did not release duck") }
        probe(0.9, true, start + 700_000_000)
        probe(0.9, true, start + 750_000_000)
        if backing.outputGain != RealtimeAudioSession.bargeDuckGain { failures.append("fresh speech could not duck again") }
        capture.transcript = "I need another answer"
        probe(0.1, true, start + 800_000_000)
        probe(0.1, true, start + 900_000_000)
        probe(0.1, true, start + 1_000_000_000)
        probe(0.1, true, start + 1_100_000_000)
        if backing.outputGain != RealtimeAudioSession.bargeDuckGain {
            failures.append("quiet VAD released an unresolved novel lexical turn")
        }
        capture.transcript = ""
        // Existing lexical provisional pause/resume retains the same token and gain.
        _ = audio.pauseForListening(captureID: id)
        _ = audio.resumeAfterListening(captureID: id)
        if speech.currentPlaybackToken != token || backing.paused
            || backing.outputGain != RealtimeAudioSession.bargeDuckGain {
            failures.append("lexical pause/resume changed the ducked reply")
        }
        audio.noteUserSpeech()
        if backing.outputGain != 1 || audio.isSpeaking || backing.stopCount != stopCount + 1 {
            failures.append("committed stop did not restore gain and stop exactly once")
        }
        audio.speak(OutputScheduler.tokenForTesting(), "A successor reply starts at normal gain.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        let successor = speech.currentPlaybackToken
        probe(0.9, true, start + 800_000_000)
        probe(0.9, true, start + 850_000_000)
        if backing.outputGain != 1 || speech.currentPlaybackToken != successor {
            failures.append("old native output generation ducked a successor")
        }
        let nextGeneration = speech.outputGeneration
        probe(0.9, true, start + 900_000_000, output: nextGeneration)
        probe(0.9, true, start + 950_000_000, output: nextGeneration)
        audio.noteOutputFinished()
        if backing.outputGain != 1 { failures.append("natural completion did not restore gain") }
        await capture.endSession(source: .done)
        return failures
    }

    /// Actual cached-model owner across two distinct sessions, plus held join/pressure/quit.
    /// This checks residency and native probe consumption, never a wall-clock duck threshold.
    @MainActor
    static func voiceDuckResidentCases() async -> [String] {
        guard SelfTest.requested == "--selftest-voice-turns",
              CommandLine.arguments.contains("--voice-duck-resident") else {
            return ["resident VAD fixture requires its exact self-test modifier"]
        }
        let capture = AgentCaptureController()
        let audio = RealtimeAudioSession.shared
        let speech = AgentSpeechSynthesizer.shared
        let backing = RecordingSpeechBacking()
        speech.useTestingBacking(backing)
        var failures: [String] = []
        capture.turnHandlerForTesting = { _ in }
        func check(_ text: String, _ good: Bool) { if !good { failures.append(text) } }
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SileroResident-" + UUID().uuidString, isDirectory: true)
            .appendingPathComponent("missing.mlmodelc")
        let missing = CaptureVoiceActivityInput(captureID: UUID(), retiring: nil,
            cachedModel: missingURL) { _ in }
        await missing.waitUntilLoaded()
        check("missing admitted cache silently selected another model", !missing.snapshot().prepared
            && missing.snapshot().failure != nil && missing.snapshot().nativeProbes == 0)
        await missing.close().value
        check("cached Silero prewarm was not admitted through Capture", capture.prepareResidentVoiceActivity())
        await capture.voiceActivityInput?.waitUntilLoaded()
        let warmed = capture.voiceActivityInput
        check("idle prewarm did not retain prepared inert VAD", warmed?.snapshot().prepared == true
            && warmed?.snapshot().ready == false && warmed?.snapshot().nativeProbes == 0)
        await capture.beginSession(captureAudio: false)
        guard let firstID = capture.captureSessionID else {
            speech.restoreSystemBacking(); return failures + ["first fixture capture unavailable"]
        }
        capture.startVoiceActivity(for: firstID)
        guard let first = capture.voiceActivityInput else {
            await capture.endSession(); speech.restoreSystemBacking()
            return failures + ["first fixture VAD owner unavailable"]
        }
        await first.waitUntilLoaded()
        guard first.snapshot().ready else {
            await capture.endSession(); speech.restoreSystemBacking()
            return failures + ["VAD artifact unavailable: \(first.snapshot().failure ?? "unknown")"]
        }
        var firstManager = first.nativeManagerForResidentTesting()
        check("first session discarded prewarmed VAD owner/manager", warmed === first
            && firstManager != nil && warmed?.nativeManagerForResidentTesting() === firstManager)
        // One actual stateless native process consumes real ingest and reaches Capture.
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
            let channel = buffer.floatChannelData?[0] else {
            await capture.endSession(); speech.restoreSystemBacking()
            return failures + ["VAD fixture PCM unavailable"]
        }
        buffer.frameLength = 4096
        for index in 0..<4096 { channel[index] = 0 }
        var seen: [UUID] = []
        capture.voiceActivityObserverForTesting = { seen.append($0.captureID) }
        func probe(_ input: CaptureVoiceActivityInput) async {
            audio.speak(OutputScheduler.tokenForTesting(), "The same reply keeps playing.")
            speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
            let evidence = AcousticEchoProcessor.Evidence(aecProcessed: true,
                recentReference: true, nearCandidate: false, independentNearCandidate: false,
                echoCoherence: 1, bestCoherence: 1, bestLagSamples: 0,
                referenceUnderflow: false, queuedReferenceSamples: 4096,
                rawRMS: 0, cleanedRMS: 0, referenceRMS: 0)
            input.ingest(buffer, evidence: evidence, outputGeneration: speech.outputGeneration,
                at: VoiceLatencyTimeline.nowNanos())
            await input.waitForProbe()
            check("native current-session VAD probe was not consumed", input.snapshot().nativeProbes == 1)
            check("silent echo-control native probe changed output gain", backing.outputGain == 1)
        }
        await probe(first)
        await capture.releaseIdleEOUUnderPressure()
        check("idle-pressure entry released an active VAD owner", capture.voiceActivityInput === first
            && first.snapshot().ready)
        await capture.endSession()
        check("ordinary close discarded prepared Silero weights", capture.voiceActivityInput === first
            && first.snapshot().prepared && !first.snapshot().ready)
        await capture.beginSession(captureAudio: false)
        guard let secondID = capture.captureSessionID else {
            speech.restoreSystemBacking(); return failures + ["second fixture capture unavailable"]
        }
        capture.startVoiceActivity(for: secondID)
        guard let second = capture.voiceActivityInput else {
            await capture.endSession(); speech.restoreSystemBacking()
            return failures + ["second fixture VAD owner unavailable"]
        }
        await second.waitUntilLoaded()
        check("second session reloaded a new Silero owner/manager", second === first && secondID != firstID
            && firstManager != nil && second.nativeManagerForResidentTesting() === firstManager)
        firstManager = nil
        await probe(second)
        check("native probe callbacks lost distinct capture ownership", seen == [firstID, secondID])
        let hold = VoiceInputProducerProbe(holdPrepare: true, holdFirstCommit: false)
        second.holdProbeForResidentTesting(hold)
        for _ in 0..<200 {
            if hold.snapshot().contains(where: { $0.kind == "prepare.held" }) { break }
            await Task.yield()
        }
        check("held VAD owner fixture never entered its existing task", hold.snapshot().contains { $0.kind == "prepare.held" })
        var ended = false
        let ending = Task { @MainActor in await capture.endSession(); ended = true }
        for _ in 0..<20 { await Task.yield() }
        check("normal VAD close returned before retained probe joined", !ended)
        hold.releaseAll()
        await ending.value
        await capture.releaseIdleEOUUnderPressure()
        check("idle pressure left Silero model/owner resident", capture.voiceActivityInput == nil && !second.snapshot().prepared)
        let before = seen.count
        second.ingest(buffer, evidence: AcousticEchoProcessor.Evidence(aecProcessed: true,
            recentReference: false, nearCandidate: true, independentNearCandidate: true,
            echoCoherence: 0, bestCoherence: 0, bestLagSamples: 0,
            referenceUnderflow: false, queuedReferenceSamples: 0,
            rawRMS: 1, cleanedRMS: 1, referenceRMS: 0),
            outputGeneration: speech.outputGeneration, at: VoiceLatencyTimeline.nowNanos())
        await second.waitForProbe()
        check("released VAD owner admitted new native work", seen.count == before && !second.snapshot().ready)
        _ = capture.prepareResidentVoiceActivity()
        await capture.voiceActivityInput?.waitUntilLoaded()
        let terminating = capture.voiceActivityInput
        await capture.beginEOUTermination()?.value
        check("quit failed to close/join idle prepared Silero", capture.voiceActivityInput == nil
            && terminating?.snapshot().prepared != true)
        check("terminated Capture admitted a Silero prewarm", !capture.prepareResidentVoiceActivity())
        capture.voiceActivityObserverForTesting = nil
        speech.restoreSystemBacking()
        SelfTest.diagnostic("VOICE_DUCK_RESIDENT: native probe captures=\(seen.count); scope=residency-not-latency")
        return failures
    }

    @MainActor
    static func disownSelfTestFailures() async -> [String] {
        if CommandLine.arguments.contains("--voice-duck-resident") { return await voiceDuckResidentCases() }
        if CommandLine.arguments.contains("--voice-duck-host") { return await voiceDuckHostCases() }
        var failures = await voiceDuckHostCases()

        let capture = AgentCaptureController.shared
        let island = IslandState.shared
        await capture.endSession(source: .done)
        await capture.beginSession(captureAudio: false)
        var turns: [String] = []
        let priorTurnHandler = capture.turnHandlerForTesting
        capture.turnHandlerForTesting = { turns.append($0) }

        let telemetryBefore = WakeWordTelemetry.shared.falseAccepts
        capture.simulateCumulativeSpeech("DJ Burger King is on the menu tonight")
        await capture.disown()
        let telemetryAfterFirst = WakeWordTelemetry.shared.falseAccepts
        if telemetryAfterFirst != telemetryBefore + 1 {
            failures.append("disown recorded \(telemetryAfterFirst - telemetryBefore) false accepts, expected one")
        }
        capture.simulateCumulativeSpeech("Yeah. Yeah.")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()

        if !turns.isEmpty {
            failures.append("a disowned session committed another turn: \(turns)")
        }
        if capture.isSessionActive {
            failures.append("a disowned session stayed active")
        }
        if capture.lastEndpoint != .disowned {
            failures.append("a disowned session ended from \(capture.lastEndpoint.rawValue), not disowned")
        }
        if island.kind != .agentReply("Okay, I'll ignore that.") {
            failures.append("a disowned session did not say it would ignore the speech: \(island.kind)")
        }
        await capture.disown()
        if WakeWordTelemetry.shared.falseAccepts != telemetryAfterFirst {
            failures.append("a repeat disown counted a second false accept")
        }

        capture.turnHandlerForTesting = priorTurnHandler
        await capture.endSession(source: .done)
        return failures
    }

    /// Exercises the production transcript/endpoint path with synthetic ASR
    /// while a recording TTS backing is active. No microphone or model needed.
    @MainActor
    static func overlappingBackchannelSelfTestFailures() async -> [String] {
        var failures: [String] = []
        let capture = AgentCaptureController.shared
        let audio = RealtimeAudioSession.shared
        let speech = AgentSpeechSynthesizer.shared
        let recorder = RecordingSpeechBacking()
        await capture.endSession(source: .done)
        speech.useTestingBacking(recorder)
        await capture.beginSession(captureAudio: false)
        var turns: [String] = []
        let priorTurnHandler = capture.turnHandlerForTesting
        capture.turnHandlerForTesting = { turns.append($0) }
        let priorPlaybackEvent = speech.onPlaybackEvent
        defer {
            speech.restoreSystemBacking()
            speech.onPlaybackEvent = priorPlaybackEvent
            capture.turnHandlerForTesting = priorTurnHandler
        }
        var interruptedPlaybackCount = 0
        speech.onPlaybackEvent = { event in
            priorPlaybackEvent?(event)
            if case .interrupted = event { interruptedPlaybackCount += 1 }
        }

        // A novel provisional partial yields the floor immediately, but must
        // retain the current token and queued clause until the recognizer
        // revises it into the exact playback echo. The endpoint then resumes
        // the same reply without producing an interruption receipt or turn.
        audio.speak(OutputScheduler.tokenForTesting(), "I can help with questions. I can also walk you through it.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        let provisionalToken = speech.currentPlaybackToken
        let queuedBeforeProvisional = speech.pendingClauseCount
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.simulateCumulativeSpeech("Please stop speaking")
        if !speech.isPausedForListening || !audio.isSpeaking
            || speech.currentPlaybackToken != provisionalToken
            || speech.pendingClauseCount != queuedBeforeProvisional
            || recorder.stopCount != 0 {
            failures.append("a provisional novel partial did not reversibly hold the same reply")
        }
        capture.simulateCumulativeSpeech("I can help with questions.")
        capture.turnDetectorReady = true
        capture.localDecoderCaughtUp = false
        capture.noteModelEOU("")
        if capture.wordlessModelEOU {
            failures.append("an empty endpoint from a backlogged decoder settled live Apple input")
        }
        capture.localDecoderCaughtUp = true
        capture.simulateCumulativeSpeech("Please stop speaking")
        capture.noteModelEOU("")
        if capture.wordlessModelEOU || capture.pendingTurn() != "Please stop speaking" {
            failures.append("a wordless local endpoint erased usable Apple words")
        }
        capture.simulateCumulativeSpeech("I can help with questions.")
        capture.noteModelEOU("")
        // No backdated 2.5-second silence: a confirmed wordless endpoint must
        // promptly settle this existing hold once input is quiet.
        capture.inputLevel = 0
        if !(await capture.tick(force: false)) {
            failures.append("a confirmed wordless endpoint waited for the fallback silence deadline")
        }
        await capture.waitForActiveTurnForTesting()
        if !turns.isEmpty || speech.isPausedForListening || !audio.isSpeaking
            || speech.currentPlaybackToken != provisionalToken
            || speech.pendingClauseCount != queuedBeforeProvisional
            || interruptedPlaybackCount != 0 || recorder.stopCount != 0 {
            failures.append("an echo revision did not resume the held reply without interruption")
        }
        capture.noteModelEOU("")
        if capture.wordlessModelEOU || capture.heardSpeech || capture.modelEOUAt != nil {
            failures.append("an idle wordless endpoint manufactured speech activity")
        }
        // A streaming decoder may stop midway through the last echoed word.
        // Its matching multiword context must not be discarded and leave that
        // temporary suffix looking like a new interruption (build66: quest).
        capture.noteModelPartial("I can help with quest")
        if !capture.transcript.isEmpty || speech.isPausedForListening
            || speech.currentPlaybackToken != provisionalToken {
            failures.append("an unfinished playback word caused a provisional interruption")
        }
        capture.noteModelEOU("I can help with questions")
        capture.inputLevel = 0
        _ = await capture.tick(force: false)
        if !turns.isEmpty || speech.isPausedForListening || recorder.stopCount != 0 {
            failures.append("completion of an echoed partial word created a turn or stopped output")
        }
        // Tear down the synthetic reply between cases. This deliberate test
        // teardown interruption is outside the echo-only assertion; the next
        // case records its own baseline.
        speech.stop()
        audio.noteOutputFinished()
        let interruptionsBeforeGenuineTurn = interruptedPlaybackCount
        let stopsBeforeGenuineTurn = recorder.stopCount

        // Reproduce the 18:48 feedback loop through the live acoustic advisory
        // entry point and both transcript producers, without a real microphone.
        audio.speak(OutputScheduler.tokenForTesting(), "I can help with questions or tasks—do you have anything in mind?")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        capture.noteAcousticLevel(0.8, nearCandidate: true)
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.simulateCumulativeSpeech("I can help with questions.")
        if !capture.transcript.isEmpty || !audio.isSpeaking {
            failures.append("an acoustic candidate admitted playback or stopped the reply")
        }
        capture.noteAcousticLevel(0, nearCandidate: false)
        capture.turnDetectorReady = true
        capture.localDecoderCaughtUp = true
        capture.noteModelPartial("I can help with questions")
        capture.noteModelEOU("I can help with questions")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if !turns.isEmpty || !audio.isSpeaking {
            failures.append("a stale acoustic candidate turned a local echo endpoint into user input")
        }
        capture.noteAcousticLevel(0.8, nearCandidate: true)
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.simulateCumulativeSpeech("I can help with questions. Stop. I can help with questions.")
        capture.noteModelEOU("Stop. I can help with questions.")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if turns != ["Stop."] || audio.isSpeaking {
            failures.append("echo protection lost the genuine interruption: \(turns)")
        }
        if recorder.stopCount != stopsBeforeGenuineTurn + 1
            || interruptedPlaybackCount <= interruptionsBeforeGenuineTurn {
            failures.append("a committed novel turn did not hard-stop playback exactly once")
        }
        await capture.endSession(source: .done)
        await capture.beginSession(captureAudio: false)
        turns.removeAll()

        // A standalone filler keeps the current reply alive and reaches the
        // endpoint sink without creating a model/work turn. A real phrase
        // beginning with the same filler must still barge in once it settles.
        let workBeforeHesitation = RealtimeAgent.shared.voiceWork?.id
        audio.speak(OutputScheduler.tokenForTesting(), "I am describing the result in detail.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        capture.simulateCumulativeSpeech("Uh")
        if !audio.isSpeaking {
            failures.append("a standalone hesitation stopped playback on partial ASR")
        }
        if RealtimeAgent.shared.voiceInputActive {
            failures.append("a standalone hesitation became active voice input")
        }
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if turns != ["Uh"] {
            failures.append("standalone hesitation was not delivered once: \(turns)")
        }
        if !audio.isSpeaking {
            failures.append("hesitation endpoint stopped playback")
        }
        if RealtimeAgent.shared.voiceWork?.id != workBeforeHesitation {
            failures.append("standalone hesitation created or replaced voice work")
        }

        let stopCountBeforeCorrection = recorder.stopCount
        // The recognizer is cumulative: the first Uh was already committed.
        // This second phrase begins with its own filler, which must survive.
        capture.simulateCumulativeSpeech("Uh uh stop")
        if !audio.isSpeaking || !speech.isPausedForListening {
            failures.append("meaningful provisional continuation did not pause playback")
        }
        if RealtimeAgent.shared.voiceInputActive || !VoiceConversationCoordinator.shared.inputPending {
            failures.append("provisional continuation did not hold input without committing it")
        }
        if recorder.stopCount != stopCountBeforeCorrection {
            failures.append("provisional continuation destroyed the paused reply")
        }
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if turns != ["Uh", "uh stop"] || recorder.stopCount != stopCountBeforeCorrection + 1
            || audio.isSpeaking || speech.isPausedForListening {
            failures.append("meaningful continuation did not commit once and stop the held reply: \(turns)")
        }
        turns.removeAll()

        audio.speak(OutputScheduler.tokenForTesting(), "I am describing the result in detail.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        capture.simulateCumulativeSpeech("mm hmm")
        if !audio.isSpeaking { failures.append("a brief acknowledgment stopped playback") }
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        if !turns.isEmpty { failures.append("an acknowledgment became a work turn") }
        if !audio.isSpeaking { failures.append("acknowledgment endpoint stopped playback") }

        // A volatile ASR prefix must not prevent its longer correction from
        // yielding the floor; this is the same method used by the live stream.
        capture.simulateCumulativeSpeech("mm hmm")
        if !audio.isSpeaking { failures.append("partial acknowledgment stopped playback") }
        capture.simulateCumulativeSpeech("mm hmm actually open Safari")
        if !audio.isSpeaking || !speech.isPausedForListening {
            failures.append("extended provisional correction did not pause playback")
        }
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if turns != ["actually open Safari"] || audio.isSpeaking || speech.isPausedForListening {
            failures.append("extended correction did not commit once and stop playback: \(turns)")
        }

        // Mic energy without words must relinquish the input barrier after
        // silence. Otherwise a tool result can wait forever for a turn that
        // SpeechAnalyzer and the local EOU model never produced.
        RealtimeAgent.shared.userSpeechStarted()
        capture.heardSpeech = true
        capture.speechBeganAt = Date().addingTimeInterval(-3)
        capture.lastSpeechAt = Date().addingTimeInterval(-3)
        capture.inputLevel = 0
        capture.rawTranscript = ""
        capture.modelFinalText = ""
        capture.modelEOUAt = nil
        _ = await capture.considerEndpoint()
        if capture.heardSpeech || RealtimeAgent.shared.voiceInputActive
            || VoiceConversationCoordinator.shared.inputPending {
            failures.append("wordless mic activity kept the voice input floor or effect barrier")
        }

        audio.speak(OutputScheduler.tokenForTesting(), "I am describing the result in detail.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        // simulateCumulativeSpeech backdates a fresh onset for endpoint tests;
        // this case needs a real just-started onset before its first fragment.
        capture.speechBeganAt = Date()
        capture.simulateCumulativeSpeech("Stop now")
        if !audio.isSpeaking {
            failures.append("an early ASR fragment skipped the minimum speech gate")
        }
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        _ = await capture.tick(force: false)
        if !audio.isSpeaking || !speech.isPausedForListening
            || RealtimeAgent.shared.voiceInputActive || !VoiceConversationCoordinator.shared.inputPending {
            failures.append("the VAD tick did not provisionally pause for an early ASR fragment")
        }
        RealtimeAgent.shared.discardVoiceInput()
        capture.resetTurn()
        capture.committedPrefix = ""
        capture.latestFullTranscript = "Hello"
        capture.rawTranscript = "Hello"
        capture.transcript = "Hello"
        capture.modelFinalText = "Hello there please tell me"
        capture.modelEOUAt = Date()
        capture.heardSpeech = true
        capture.speechBeganAt = Date().addingTimeInterval(-1)
        capture.lastSpeechAt = Date()
        capture.lastTranscriptChangeAt = Date()
        capture.inputLevel = 0
        let beforeEOU = turns.count
        let endedAtEOU = await capture.tick(force: true)
        await capture.waitForActiveTurnForTesting()
        if !endedAtEOU || turns.count != beforeEOU + 1
            || turns.last != "Hello there please tell me" {
            failures.append("confirmed local EOU waited for volatile Apple text or lost its full request")
        }
        audio.speak(OutputScheduler.tokenForTesting(), "I am describing the result in detail.")
        speech.notifyTestingFirstAudio(token: speech.currentPlaybackToken)
        capture.rawTranscript = "Wait"
        capture.transcript = "Wait"
        capture.speechBeganAt = Date().addingTimeInterval(-1)
        capture.turnDetectorReady = true
        capture.localDecoderCaughtUp = true
        capture.noteModelPartial("Wait stop speaking")
        if !audio.isSpeaking || !speech.isPausedForListening
            || capture.transcript != "Wait stop speaking" {
            failures.append("a stale Apple fragment blocked a newer local provisional interruption")
        }
        // The remaining preparation assertions exercise the production path,
        // then restore the caller's sink before this self-test returns.
        capture.turnHandlerForTesting = nil
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.prepareResponseForRecognizedSpeech("Uh")
        if !capture.lastPreparedPartial.isEmpty {
            failures.append("a standalone hesitation started response preparation")
        }
        capture.speechBeganAt = Date()
        let beforeEarlyPartialEvents = VoiceSession.shared.eventCount
        capture.prepareResponseForRecognizedSpeech("Open Safari now")
        if VoiceSession.shared.eventCount != beforeEarlyPartialEvents {
            failures.append("an early speculative partial published a stable speech floor")
        }
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.prepareResponseForRecognizedSpeech("Open Safari now")
        if capture.lastPreparedPartial != "Open Safari now" {
            failures.append("sustained novel speech did not prepare the conversational response")
        }
        capture.considerSpeechInterruption("Uh")
        if !capture.lastPreparedPartial.isEmpty {
            failures.append("a partial revised into hesitation kept stale response preparation")
        }
        capture.resetTurn()
        if !capture.lastPreparedPartial.isEmpty {
            failures.append("a new turn inherited the previous partial")
        }
        // Model progress chooses one text producer. A second recognizer may
        // revise its fallback snapshot without invalidating that preparation.
        let coordinator = VoiceConversationCoordinator.shared
        let priorStream = coordinator.streamForTesting
        coordinator.streamForTesting = { _, _ in AsyncThrowingStream { $0.finish() } }
        capture.committedPrefix = ""
        capture.localDecoderCaughtUp = false
        capture.turnDetectorReady = true
        capture.simulateCumulativeSpeech("Please tell me about a haiku")
        capture.noteModelPartial("Please tell me about a haiku poem in detail")
        if capture.localOwnsPartial || capture.lastPreparedPartial != "Please tell me about a haiku" {
            failures.append("local startup backlog replaced live Apple preparation")
        }
        if let id = capture.captureSessionID {
            capture.markLocalDecoderCaughtUp(captureID: id, reason: "self-test live watermark")
        }
        capture.noteModelPartial("Please explain a haiku briefly")
        capture.simulateCumulativeSpeech("Please tell me about a haiku and its many traditions")
        if !capture.localOwnsPartial || capture.transcript != "Please explain a haiku briefly"
            || capture.lastPreparedPartial != "Please explain a haiku briefly" {
            failures.append("late Apple revision replaced the local owner or cancelled its preparation")
        }
        capture.noteModelPartial("Explain a haiku")
        if capture.transcript != "Explain a haiku" || capture.pendingTurn() != "Explain a haiku"
            || capture.lastPreparedPartial != "Explain a haiku" {
            failures.append("shorter local correction lost source ownership")
        }
        capture.noteModelPartial("")
        if !capture.transcript.isEmpty || !capture.lastPreparedPartial.isEmpty
            || !capture.pendingTurn().isEmpty {
            failures.append("empty local correction retained stale text or preparation")
        }
        capture.noteModelEOU("Explain haiku")
        if capture.pendingTurn() != "Explain haiku" || !capture.shouldUseModelText() {
            failures.append("authoritative local endpoint lost to a longer Apple snapshot")
        }
        capture.releaseLocalDecoderOwnership(reason: "self-test decoder failure")
        if capture.localOwnsPartial || capture.localDecoderCaughtUp || capture.shouldUseModelText()
            || capture.pendingTurn() != capture.rawTranscript
            || capture.lastPreparedPartial != capture.rawTranscript {
            failures.append("decoder failure did not restore Apple fallback and preparation")
        }
        capture.localDecoderCaughtUp = true
        capture.noteModelPartial("Explain the next poem")
        capture.resetTurn()
        if capture.localOwnsPartial || !capture.localDecoderCaughtUp {
            failures.append("turn reset did not clear ownership while preserving decoder liveness")
        }
        coordinator.streamForTesting = priorStream
        await capture.endSession(source: .done)
        return failures
    }

    /// Same local partial consumer and coordinator/frontend as capture. The
    /// authored onset controls eligibility; it does not measure native ASR latency.
    static func earlyLexicalPreparationSelfTestFailures(
        source: VoicePreparationSelfTest.Source
    ) async -> [String] {
        guard SelfTest.requested == "--selftest-voice-latency",
              CommandLine.arguments.contains("--voice-latency-partials") else {
            return ["early lexical preparation fixture was not explicitly requested"]
        }
        let capture = AgentCaptureController.shared
        let coordinator = VoiceConversationCoordinator.shared
        let frontend = FrontendResponder.shared
        let speech = AgentSpeechSynthesizer.shared
        let shadow = VoiceSession.shared
        var failures: [String] = []
        capture.localDecoderCaughtUp = true
        capture.turnDetectorReady = true
        let messagesBefore = AgentSession.shared.messages.count
        let workBefore = RealtimeAgent.shared.voiceWork?.id
        let playbackBefore = speech.currentPlaybackToken
        let queueBefore = speech.pendingClauseCount
        let pauseBefore = speech.isPausedForListening
        let eventsBefore = shadow.eventCount
        let sourceBefore = source.count
        capture.speechBeganAt = Date().addingTimeInterval(-0.160)
        capture.noteModelPartial("How does rain form")
        if shadow.eventCount != eventsBefore || capture.voiceShadowHasFloor
            || capture.activeTurnTask != nil || coordinator.inputPending
            || speech.currentPlaybackToken != playbackBefore
            || speech.pendingClauseCount != queueBefore
            || speech.isPausedForListening != pauseBefore {
            failures.append("160 ms speculative input published a floor, changed playback, or submitted a turn")
        }
        if !(await source.waitForCount(sourceBefore + 1, within: .milliseconds(150))) {
            failures.append("160 ms capture partial did not reach the actual speculative generator")
        }
        let firstCount = source.count
        capture.speechBeganAt = Date().addingTimeInterval(-0.199)
        capture.noteModelPartial("How does rain form in clouds")
        if shadow.eventCount != eventsBefore || capture.voiceShadowHasFloor {
            failures.append("199 ms local revision published an early stable floor")
        }
        if !(await source.waitForCount(firstCount + 1, within: .milliseconds(150))) {
            failures.append("199 ms capture revision did not replace the actual speculative generator")
        }
        if firstCount > sourceBefore,
           !(await source.waitForCancellation(firstCount - 1)) {
            failures.append("actual revised capture input did not cancel the old speculative generator")
        }
        let revisedCount = source.count
        capture.speechBeganAt = Date().addingTimeInterval(-Limits.minSpeech - 0.05)
        capture.considerSpeechInterruption(capture.transcript, source: .local)
        let lateEvents = shadow.eventCount
        if lateEvents != eventsBefore + 1 {
            failures.append("unchanged early words did not publish their stable floor after minSpeech")
        }
        capture.considerSpeechInterruption(capture.transcript, source: .local)
        if shadow.eventCount != lateEvents || source.count != revisedCount {
            failures.append("repeated eligible words duplicated stable publication or inference")
        }
        capture.speechBeganAt = Date().addingTimeInterval(-0.199)
        capture.noteModelPartial("Uh")
        if revisedCount > sourceBefore,
           !(await source.waitForCancellation(revisedCount - 1)) {
            failures.append("capture hesitation revision did not cancel the actual speculative generator")
        }
        coordinator.discardInput()
        capture.resetTurn()
        // An already-pending barrier must not turn early speculative words into
        // a captured acoustic floor. Preserve its existing reducer state exactly.
        coordinator.inputActivityStarted()
        let pendingEvents = shadow.eventCount
        let pendingFloor = shadow.state.floor
        let pendingHeld = shadow.state.effectsHeld
        let final = "How does rain form in the sky"
        let finalBefore = source.count
        capture.speechBeganAt = Date().addingTimeInterval(-0.199)
        capture.noteModelPartial(final)
        if capture.voiceShadowHasFloor || shadow.eventCount != pendingEvents
            || shadow.state.floor != pendingFloor || shadow.state.effectsHeld != pendingHeld {
            failures.append("199 ms preparation acquired or republished an already-pending shadow floor")
        }
        if await source.waitForCount(finalBefore + 1, within: .milliseconds(150)),
           let request = source.last {
            source.finishLast()
            do {
                let stream = await ModelPassRecorder.$correlation.withValue(request.correlation) {
                    await frontend.stream(system: VoiceConversationCoordinator.systemPrompt,
                        messages: request.messages, maxTokens: 256)
                }
                var answer = ""
                for try await delta in stream { answer += delta }
                if answer != "<answer/> Prepared \(final)." || source.count != finalBefore + 1 {
                    failures.append("exact committed stream did not consume the early capture preparation once")
                }
            } catch { failures.append("early capture preparation adoption failed: \(error.localizedDescription)") }
        } else { failures.append("pending-input early capture partial did not reach the actual frontend") }
        if AgentSession.shared.messages.count != messagesBefore
            || RealtimeAgent.shared.voiceWork?.id != workBefore
            || capture.activeTurnTask != nil
            || speech.currentPlaybackToken != playbackBefore
            || speech.pendingClauseCount != queueBefore
            || speech.isPausedForListening != pauseBefore {
            failures.append("speculative capture/cancellation/adoption changed speech, work, or committed history")
        }
        coordinator.discardInput()
        capture.resetTurn()
        return failures
    }

    /// Reversible listening is exercised with explicit candidates until
    /// physical AEC proves that live speaker echo cannot trigger this path.
    static func reversibleListeningSelfTestFailures() async -> [String] {
        var failures: [String] = []
        let capture = AgentCaptureController.shared
        let audio = RealtimeAudioSession.shared
        let synth = AgentSpeechSynthesizer.shared
        let recorder = RecordingSpeechBacking()
        await capture.endSession(source: .done)
        synth.useTestingBacking(recorder)
        defer { synth.restoreSystemBacking() }
        await capture.beginSession(captureAudio: false)
        guard let oldID = capture.captureSessionID else {
            return ["listening pause test did not open capture"]
        }
        audio.speak(OutputScheduler.tokenForTesting(), "I am describing the result in detail.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        let candidateAt = Date()
        capture.considerListeningCandidate(true, now: candidateAt)
        if !synth.isPausedForListening || synth.didStop || !audio.isSpeaking {
            failures.append("near candidate did not reversibly pause active playback")
        }
        if let pausedAt = audio.lastListeningPauseAt {
            SelfTest.diagnostic("VOICE_LISTEN_CANDIDATE_TO_PAUSE=\(pausedAt.timeIntervalSince(candidateAt))s")
        } else {
            failures.append("near candidate produced no first-pause timing receipt")
        }
        capture.considerListeningCandidate(false, now: candidateAt.addingTimeInterval(0.3))
        if synth.isPausedForListening || synth.didStop || !audio.isSpeaking {
            failures.append("unrecognized quiet did not resume the original playback token")
        }

        capture.considerListeningCandidate(true)
        capture.simulateCumulativeSpeech("mm hmm")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        if synth.isPausedForListening || synth.didStop || !audio.isSpeaking {
            failures.append("backchannel did not resume the original reply")
        }

        capture.considerListeningCandidate(true)
        capture.simulateCumulativeSpeech("Wait stop speaking")
        if synth.didStop || !synth.isPausedForListening || !audio.isSpeaking {
            failures.append("provisional words destroyed a paused reply")
        }
        let priorHandler = capture.turnHandlerForTesting
        capture.turnHandlerForTesting = { _ in }
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        capture.turnHandlerForTesting = priorHandler
        if !synth.didStop || synth.isPausedForListening || audio.isSpeaking {
            failures.append("committed novel words did not hard-stop a paused reply")
        }
        if audio.resumeAfterListening(captureID: oldID) {
            failures.append("hard-stopped audio could be resumed by a stale hold")
        }
        await capture.endSession(source: .done)
        await capture.beginSession(captureAudio: false)
        audio.speak(OutputScheduler.tokenForTesting(), "A new reply belongs to a new session.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        capture.considerListeningCandidate(true)
        if audio.resumeAfterListening(captureID: oldID) || !synth.isPausedForListening {
            failures.append("an old capture ID resumed a newer reply")
        }
        if let newID = capture.captureSessionID {
            _ = audio.resumeAfterListening(captureID: newID)
        }
        await capture.endSession(source: .done)
        return failures
    }

    /// The wrapper stays so the goodbye branch is one line, and the rule is P1-15's.
    ///
    /// It was a `contains` over a phrase list, so any fragment anywhere in a turn closed the
    /// session before the request was handed on — and the branch closes the coordinator, ends
    /// the audio session and clears the announcement queue **first**, so the answer was
    /// probably never spoken. Now it is whole-turn signatures, in `VoiceTurnPolicy`, graded
    /// there against a positive corpus of ordinary speech.
#endif
    static func isGoodbye(_ text: String) -> Bool {
        VoiceTurnPolicy.isClosingTurn(text)
    }
}
