import AVFoundation
import FluidAudio
import Foundation
import Observation
import NextNotesCore

extension AgentCaptureController {
    static func isInFlightRepeat(_ text: String, previous: String) -> Bool {
        let current = repeatWords(text)
        return !current.isEmpty &&
            (current == repeatWords(previous) || isPartialRepeat(text, previous: previous))
    }

    static func isGoodbye(_ text: String) -> Bool {
        VoiceTurnPolicy.isClosingTurn(text)
    }

#if DEBUG || NEXTNOTES_SELFTEST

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
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-latency",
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
}
