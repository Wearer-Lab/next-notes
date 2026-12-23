import AVFoundation
import Foundation
import Synchronization

extension RealtimeAudioSession {
    /// Duplex invariants. Never calls `RunLog.record`. Not wired into
    /// `NextNotesApp` — invoke directly or park `--selftest-duplex` later:
    /// ```
    /// if arguments.contains("--selftest-duplex") {
    ///     Task { @MainActor in
    ///         await RealtimeAudioSession.runSelfTest()
    ///         NSApp.terminate(nil)
    ///     }
    ///     return true
    /// }
    /// ```
    @discardableResult
    static func runSelfTest() async -> Bool {
        var failures: [String] = []

        failures += bargeInFailures()
        failures += echoFilterFailures()
        failures += firstAudioCallbackFailures()
        failures += await singleInputEngineFailures()
        failures += speakingStateFailures()
        failures += dictationStaysSilentFailures()
        failures += await captureEchoEndpointFailures()

        for failure in failures {
            print("DUPLEX_WRONG: \(failure)")
        }
        print(failures.isEmpty ? "DUPLEX_OK" : "DUPLEX_FAILED")
        return failures.isEmpty
    }

    /// Interrupt must stop the synthesizer backing without awaiting utterance end,
    /// and clear any remaining clause queue mid-reply.
    static func bargeInFailures() -> [String] {
        var failures: [String] = []
        let session = RealtimeAudioSession.shared
        let recorder = RecordingSpeechBacking()
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(recorder)
        defer {
            synth.restoreSystemBacking()
            session.end()
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "I found three files.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if !session.isLikelyPlaybackEcho("found three files") {
            failures.append("speaker playback was not recognized as an echo")
        }
        if session.isLikelyPlaybackEcho("open the calendar") {
            failures.append("new user speech was mistaken for playback echo")
        }
        if !session.isSpeaking || session.phase != .speaking {
            failures.append("speak did not enter speaking phase")
        }
        if recorder.spoken.isEmpty {
            failures.append("speak did not enqueue TTS")
        }

        let before = ContinuousClock.now
        session.noteUserSpeech()
        if !session.isLikelyPlaybackEcho("found three files") {
            failures.append("barge-in forgot the recent playback echo")
        }
        let elapsed = before.duration(to: .now)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18

        if !synth.didStop || recorder.stopCount == 0 {
            failures.append("interrupt did not stop synthesizer")
        }
        if session.isSpeaking {
            failures.append("speaking flag still set after barge-in")
        }
        if session.phase != .listening {
            failures.append("phase was \(session.phase.rawValue) after barge-in, expected listening")
        }
        if seconds > 0.1 {
            failures.append(
                String(format: "barge-in stop took %.3fs (budget 0.100s)", seconds)
            )
        }

        // Agent interrupt hook must still stop TTS (Wave 1 path).
        recorder.reset()
        session.speak(OutputScheduler.tokenForTesting(), "Still listening.")
        RealtimeAgent.shared.interrupt()
        if !synth.didStop || recorder.stopCount == 0 {
            failures.append("RealtimeAgent.interrupt did not stop synthesizer")
        }

        // Clause queue: multi-sentence reply leaves pending clauses; barge-in clears them.
        recorder.reset()
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "I found three files. The latest is enclosure version seventeen.")
        if recorder.spoken != ["I found three files."] {
            failures.append(
                "clause stream should speak first clause only, got \(recorder.spoken)"
            )
        }
        if synth.pendingClauseCount < 1 {
            failures.append(
                "clause stream should leave pending clauses, got \(synth.pendingClauseCount)"
            )
        }
        session.noteUserSpeech()
        if session.userSpeechExcludingPlayback("I found three files") != "I found three files" {
            failures.append("unrendered queued clause was learned as playback")
        }
        if synth.pendingClauseCount != 0 {
            failures.append(
                "barge-in left \(synth.pendingClauseCount) pending clauses"
            )
        }
        if recorder.spoken.count != 1 {
            failures.append(
                "barge-in must not speak remaining clauses, got \(recorder.spoken)"
            )
        }

        return failures
    }

    static func echoFilterFailures() -> [String] {
        var failures: [String] = []
        let session = RealtimeAudioSession.shared
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(RecordingSpeechBacking())
        defer {
            session.end()
            synth.restoreSystemBacking()
        }
        session.begin()
        var queuedRecognition = EchoRecognitionState()
        session.speak(OutputScheduler.tokenForTesting(), "The opening sentence. Pending orchard description.")
        let delayedToken = synth.currentPlaybackToken
        if session.userSpeechExcludingPlayback(
            "The opening sentence. Pending orchard description.",
            recognition: &queuedRecognition
        ).text != "The opening sentence. Pending orchard description." {
            failures.append("delayed nonplaying clause was learned as playback")
        }
        synth.notifyTestingFirstAudio(token: delayedToken)
        synth.notifyTestingAudioFinished(token: delayedToken)
        let queuedToken = synth.currentPlaybackToken
        if session.userSpeechExcludingPlayback(
            "The opening sentence. Pending orchard description.",
            recognition: &queuedRecognition
        ).text != "Pending orchard description." {
            failures.append("queued later clause was learned before rendering")
        }
        synth.notifyTestingFirstAudio(token: queuedToken)
        if session.userSpeechExcludingPlayback(
            "The opening sentence. Pending orchard description.",
            recognition: &queuedRecognition
        ).text != "" {
            failures.append("queued clause was not learned after rendering")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Do you have anything in mind?")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        var prefixRecognition = EchoRecognitionState()
        if session.userSpeechExcludingPlayback(
            "Do you have any", recognition: &prefixRecognition, provisional: true
        ).text != "" {
            failures.append("provisional partial playback was not withheld")
        }
        if session.userSpeechExcludingPlayback(
            "Do you have any", recognition: &prefixRecognition, provisional: false
        ).text != "any" {
            failures.append("final partial token retained a temporary prefix label")
        }
        if session.userSpeechExcludingPlayback(
            "Do you have anything please stop", recognition: &prefixRecognition,
            provisional: false
        ).text != "please stop" {
            failures.append("final playback echo did not preserve new suffix")
        }
        session.noteUserSpeech()

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Do you have anything in mind?")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        var mineRecognition = EchoRecognitionState()
        if session.userSpeechExcludingPlayback(
            "Do you have anything in Mine?", recognition: &mineRecognition
        ).text != "" {
            failures.append("fresh one-edit playback tail was not filtered")
        }
        session.noteUserSpeech()
        if session.userSpeechExcludingPlayback(
            "Do you have anything in Mine? please stop",
            recognition: &mineRecognition,
            now: Date().addingTimeInterval(Self.echoWindow + 1)
        ).text != "please stop" {
            failures.append("expired Mine echo resurrected while new suffix was present")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Green lantern closes.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        var revisionRecognition = EchoRecognitionState()
        _ = session.userSpeechExcludingPlayback(
            "Green lantern closes.", recognition: &revisionRecognition
        )
        if session.userSpeechExcludingPlayback(
            "Blue window opens.", recognition: &revisionRecognition
        ).text != "Blue window opens." {
            failures.append("revised cumulative prefix inherited stale echo labels")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "What do you have in mind?")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        var appleRevision = EchoRecognitionState()
        _ = session.userSpeechExcludingPlayback("Mine?", recognition: &appleRevision)
        session.noteUserSpeech()
        let afterFuzzyTail = Date().addingTimeInterval(4)
        session.speak(OutputScheduler.tokenForTesting(), "I can help with questions.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback("Mine? I can help with question",
            recognition: &appleRevision, provisional: true, now: afterFuzzyTail).text != "" {
            failures.append("a retained old echo prevented filtering a fresh one-word residue")
        }
        if session.userSpeechExcludingPlayback("Mine? I can help with question please stop",
            recognition: &appleRevision, now: afterFuzzyTail).text != "please stop" {
            failures.append("a cumulative echo prefix swallowed newly appended user words")
        }
        var independentDecoder = EchoRecognitionState()
        if session.userSpeechExcludingPlayback("Mine?", recognition: &independentDecoder,
            now: afterFuzzyTail).text != "Mine?" {
            failures.append("echo classification leaked between recognizers")
        }
        appleRevision.reset()
        if session.userSpeechExcludingPlayback("Mine?", recognition: &appleRevision,
            now: afterFuzzyTail).text != "Mine?" {
            failures.append("recognizer reset retained expired echo labels")
        }
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "An echoed sentence.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback(
            "Écoute 👋. An echoed sentence. Stop! An echoed sentence. Merci."
        ) != "Écoute 👋. Stop! Merci." {
            failures.append("multiple echo spans damaged Unicode text or user punctuation")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "I can help you manage your calendar, draft emails, and search your files.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback("I can help you manage your") != "" {
            failures.append("partial playback became user speech")
        }
        if session.userSpeechExcludingPlayback("I can") != "" {
            failures.append("two-word playback fragment became user speech")
        }
        if session.userSpeechExcludingPlayback("Can you hear me? I can help you manage your")
            != "Can you hear me?" {
            failures.append("mixed user speech and playback were not separated")
        }
        session.noteUserSpeech()
        session.speak(OutputScheduler.tokenForTesting(), "Yes, I can hear you clearly. How would you like me to help you manage your calendar?")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        synth.notifyTestingAudioFinished(token: synth.currentPlaybackToken)
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback(
            "calendar. Yes, I can hear you clearly. How would you like me to help you manage"
        ) != "" {
            failures.append("echo tail from consecutive replies became a new request")
        }
        if session.userSpeechExcludingPlayback("Stop. Yes, I can hear you clearly") != "Stop." {
            failures.append("short novel barge-in was removed with playback")
        }
        if session.userSpeechExcludingPlayback("How would...?") != "" {
            failures.append("09:06 two-word reply tail became a user turn")
        }
        if session.userSpeechExcludingPlayback("Open the calendar") != "Open the calendar" {
            failures.append("unrelated user request was removed as playback")
        }
        session.noteUserSpeech()
        if session.userSpeechExcludingPlayback("Yes, I can hear you clearly") != "" {
            failures.append("late playback tail survived after output stopped")
        }
        if session.userSpeechExcludingPlayback(
            "Yes, I can hear you clearly",
            now: Date().addingTimeInterval(Self.echoWindow + 1)
        ) != "Yes, I can hear you clearly" {
            failures.append("expired playback reference suppressed a new turn")
        }

        // A spoken answer repeats the agent's own words by definition. Inside
        // the echo tail it is still the agent's; once the tail has passed, the
        // words belong to the person, and a question invites exactly them.
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Would you like the calendar or email?")
        let questionToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: questionToken)
        synth.notifyTestingAudioFinished(token: questionToken)
        if session.userSpeechExcludingPlayback(
            "calendar.", now: Date().addingTimeInterval(0.2)
        ) != "" {
            failures.append("one-word answer inside the echo tail was not removed")
        }
        if session.userSpeechExcludingPlayback(
            "Calendar.", now: Date().addingTimeInterval(3)
        ) != "Calendar." {
            failures.append("one-word answer to a question was removed as playback")
        }
        if session.userSpeechExcludingPlayback(
            "the calendar", now: Date().addingTimeInterval(3)
        ) != "the calendar" {
            failures.append("two-word answer to a question was removed as playback")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Yes, I can set that up for you.")
        let offerToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: offerToken)
        synth.notifyTestingAudioFinished(token: offerToken)
        if session.userSpeechExcludingPlayback(
            "Yes.", now: Date().addingTimeInterval(3)
        ) != "Yes." {
            failures.append("one-word answer to a finished clause was removed as playback")
        }

        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Shall I set a reminder for nine?")
        let restateToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: restateToken)
        synth.notifyTestingAudioFinished(token: restateToken)
        if session.userSpeechExcludingPlayback(
            "Set a reminder for nine", now: Date().addingTimeInterval(0.2)
        ) != "" {
            failures.append("restatement inside the echo tail was not removed")
        }
        if session.userSpeechExcludingPlayback(
            "Set a reminder for nine", now: Date().addingTimeInterval(3)
        ) != "Set a reminder for nine" {
            failures.append("restatement answering a question was removed as playback")
        }

        // A clause that is still rendering keeps the original intent: its own
        // words can land at any point while the audio is playing.
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Would you like the calendar or email?")
        let liveToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: liveToken)
        if session.userSpeechExcludingPlayback(
            "calendar.", now: Date().addingTimeInterval(10)
        ) != "" {
            failures.append("answer during a live clause was not removed")
        }

        // A cumulative revision inherits its echo labels, so the question
        // exemption must not open a hole in the middle of one.
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), "Shall I set a reminder for nine?")
        let inheritedToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: inheritedToken)
        synth.notifyTestingAudioFinished(token: inheritedToken)
        var questionRevision = EchoRecognitionState()
        _ = session.userSpeechExcludingPlayback("Shall I set a", recognition: &questionRevision,
            now: Date().addingTimeInterval(0.2))
        if session.userSpeechExcludingPlayback("Shall I set a reminder for nine yes",
            recognition: &questionRevision,
            now: Date().addingTimeInterval(3)).text != "yes" {
            failures.append("cumulative revision lost its inherited echo labels")
        }
        session.speak(OutputScheduler.tokenForTesting(), "I stopped the tool plan because it took too long.")
        let revisedTailToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: revisedTailToken)
        session.noteUserSpeech()
        // One word out of a cut-off clause is the same class as "Yes." after
        // "Yes, I can set that up." — a restatement, and the person's turn once
        // the echo tail has passed. Inside the tail it is still the agent's.
        if session.userSpeechExcludingPlayback(
            "long.", now: Date().addingTimeInterval(0.2)
        ) != "" {
            failures.append("09:07 reply tail inside the echo tail was not removed")
        }
        if session.userSpeechExcludingPlayback(
            "long.", now: Date().addingTimeInterval(10)
        ) != "long." {
            failures.append("09:07 one-word restatement was removed as playback")
        }
        session.speak(OutputScheduler.tokenForTesting(), "I don't have ears to hear audio.")
        let activeLongToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: activeLongToken)
        if session.userSpeechExcludingPlayback(
            "Audi.", now: Date().addingTimeInterval(4)
        ) != "" {
            failures.append("active long clause let one-edit playback tail through")
        }
        synth.notifyTestingAudioFinished(token: activeLongToken)
        if session.userSpeechExcludingPlayback(
            "Audi.", now: Date().addingTimeInterval(4)
        ) != "Audi." {
            failures.append("completed one-edit reference did not expire independently")
        }
        session.speak(OutputScheduler.tokenForTesting(), "An older completed clause should expire on its own.")
        let oldToken = synth.currentPlaybackToken
        synth.notifyTestingFirstAudio(token: oldToken)
        synth.notifyTestingAudioFinished(token: oldToken)
        let completedAt = Date()
        session.speak(OutputScheduler.tokenForTesting(), "A fresh active clause remains current.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback(
            "older completed clause", now: completedAt.addingTimeInterval(16)
        ) != "older completed clause" {
            failures.append("completed reference did not expire independently")
        }
        session.noteUserSpeech()
        session.speak(OutputScheduler.tokenForTesting(), "I don't have ears to hear audio.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        if session.userSpeechExcludingPlayback("Audi.") != "" {
            failures.append("09:48 one-word audio echo became a user turn")
        }
        if session.userSpeechExcludingPlayback("Stop.") != "Stop." {
            failures.append("a distinct one-word interruption was suppressed")
        }
        return failures
    }

    static func captureEchoEndpointFailures() async -> [String] {
        var failures: [String] = []
        let capture = AgentCaptureController.shared
        let session = RealtimeAudioSession.shared
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(RecordingSpeechBacking())
        defer {
            capture.turnHandlerForTesting = nil
            session.end()
            synth.restoreSystemBacking()
        }
        var forwarded: [String] = []
        capture.turnHandlerForTesting = { forwarded.append($0) }
        await capture.beginSession(captureAudio: false)
        session.speak(OutputScheduler.tokenForTesting(), "I can help you manage your calendar and files.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        capture.simulateSpeech("I can help you manage your")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        if !forwarded.isEmpty { failures.append("reflected reply reached the Agent") }

        session.speak(OutputScheduler.tokenForTesting(), "I can help you manage your calendar and files.")
        synth.notifyTestingFirstAudio(token: synth.currentPlaybackToken)
        capture.simulateSpeech("Can you hear me? I can help you manage your")
        capture.simulateSilence()
        _ = await capture.considerEndpoint()
        await capture.waitForActiveTurnForTesting()
        if forwarded != ["Can you hear me?"] {
            failures.append("mixed turn was not forwarded as user speech only: \(forwarded)")
        }
        await capture.endSession(source: .done)
        return failures
    }

    /// First-audio timing must stay open after enqueue, and an interrupted
    /// utterance's late delegate event must not close the next reply's span.
    /// The recorder supplies deterministic backing while explicit tokens model
    /// the AVSpeech delegate identity that production carries.
    static func firstAudioCallbackFailures() -> [String] {
        var failures: [String] = []
        let recorder = RecordingSpeechBacking()
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(recorder)
        synth.onFirstAudio = nil
        synth.onFirstAudioCancelled = nil
        defer { synth.restoreSystemBacking() }

        var callbackCount = 0
        synth.onFirstAudio = { callbackCount += 1 }
        synth.speak("First reply.")
        let oldToken = synth.currentPlaybackToken
        if callbackCount != 0 {
            failures.append("first-audio callback ran during enqueue")
        }

        synth.stop()
        var cancelledCount = 0
        synth.speak("Replacement reply.")
        let newToken = synth.currentPlaybackToken
        synth.onFirstAudio = { callbackCount += 1 }
        synth.onFirstAudioCancelled = { cancelledCount += 1 }
        synth.notifyTestingFirstAudio(token: oldToken)
        if callbackCount != 0 {
            failures.append("stale first-audio callback closed the replacement reply")
        }
        synth.notifyTestingFirstAudio(token: newToken)
        synth.notifyTestingFirstAudio(token: newToken)
        if callbackCount != 1 {
            failures.append("current first-audio callback fired \(callbackCount) times, expected once")
        }

        // A pending callback is closed exactly once when barge-in cancels it.
        synth.speak("Cancelled reply.")
        synth.onFirstAudio = { callbackCount += 1 }
        synth.onFirstAudioCancelled = { cancelledCount += 1 }
        synth.stop()
        if cancelledCount != 1 {
            failures.append("first-audio cancellation callback fired \(cancelledCount) times, expected once")
        }
        return failures
    }

    /// Agent + another hub consumer must share one input engine start.
    static func singleInputEngineFailures() async -> [String] {
        var failures: [String] = []
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )
        guard let format else {
            return ["no 16 kHz format for hub probe"]
        }

        let hub = AudioCaptureHub(probe: true)
        let sink: @Sendable (AudioChunk) -> Void = { _ in }
        let level: @Sendable (Float) -> Void = { _ in }

        do {
            try hub.subscribe(.wake, outputFormat: format, onBuffer: sink, onLevel: level)
            try hub.subscribe(.agent, outputFormat: format, onBuffer: sink, onLevel: level)
        } catch {
            failures.append("hub subscribe failed: \(error.localizedDescription)")
            return failures
        }

        if hub.inputEngineStarts != 1 {
            failures.append(
                "agent capture would start a second input engine (starts=\(hub.inputEngineStarts))"
            )
        }
        if !hub.isSubscribed(.agent) {
            failures.append("agent consumer missing on shared hub")
        }
        if !hub.isSubscribed(.wake) {
            failures.append("wake consumer dropped when agent subscribed")
        }

        hub.unsubscribe(.agent)
        hub.unsubscribe(.wake)
        return failures
    }

    static func speakingStateFailures() -> [String] {
        var failures: [String] = []
        let session = RealtimeAudioSession.shared
        let recorder = RecordingSpeechBacking()
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(recorder)
        defer {
            synth.restoreSystemBacking()
            session.end()
        }

        if session.isActive {
            session.end()
        }
        if session.phase != .idle {
            failures.append("inactive session phase is \(session.phase.rawValue), expected idle")
        }

        session.begin()
        if session.phase != .listening {
            failures.append("begin did not enter listening")
        }
        if session.duckingEnabled,
           abs(synth.utteranceVolume - Self.fullVolume) > 0.01 {
            failures.append("listening should restore full utterance volume")
        }

        session.speak(OutputScheduler.tokenForTesting(), "I found three files.")
        if session.duckingEnabled,
           abs(synth.utteranceVolume - Self.duckedVolume) > 0.01 {
            failures.append(
                "speaking should duck utterance volume to \(Self.duckedVolume), got \(synth.utteranceVolume)"
            )
        }

        session.end()
        if session.isActive || session.isSpeaking || session.phase != .idle {
            failures.append("end did not clear duplex state")
        }
        return failures
    }

    /// Dictation must never open the duplex session or speak through it.
    static func dictationStaysSilentFailures() -> [String] {
        var failures: [String] = []
        let session = RealtimeAudioSession.shared
        if session.isActive {
            failures.append("duplex session left active after prior test")
        }
        // Policy: long listings stay silent — synthesizer must not enqueue them.
        let recorder = RecordingSpeechBacking()
        let synth = AgentSpeechSynthesizer.shared
        synth.useTestingBacking(recorder)
        defer { synth.restoreSystemBacking() }

        let listing = """
            - /Users/me/a.step
            - /Users/me/b.step
            - /Users/me/c.step
            - /Users/me/d.txt
            """
        session.begin()
        session.speak(OutputScheduler.tokenForTesting(), listing)
        if session.isSpeaking || !recorder.spoken.isEmpty {
            failures.append("long listing must stay silent on duplex speak")
        }
        session.end()
        return failures
    }
}
