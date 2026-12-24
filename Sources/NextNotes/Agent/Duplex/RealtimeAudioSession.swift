import AVFoundation
import Foundation
import Synchronization

/// Agent duplex I/O façade: capture stays on `AudioCaptureHub`, TTS plays out,
/// and user speech interrupts playback without waiting for the utterance to end.
///
/// ## Echo / AEC
/// The agent's output mixer supplies a render reference to
/// `AcousticEchoProcessor`, which cleans the 16 kHz mic stream before ASR,
/// local end-of-utterance detection and VAD. The reference is unavailable for
/// some output paths, so transcript evidence still protects the turn. This
/// session does:
///
/// 1. **Reversible provisional listening** — a novel ASR hypothesis pauses the
///    current clause and preserves queued clauses; an echo or empty endpoint
///    resumes that same token. A committed novel turn then stops TTS and clears
///    the queue.
/// 2. **Optional output ducking** — while speaking, utterance volume is lowered
///    so speaker→mic bleed is less likely to false-trigger VAD.
/// 3. **Recent playback echo filtering** — reflected words are removed from
///    cumulative ASR, including a real interruption mixed with speaker bleed.
///
/// ## Streaming spoken replies
/// Prefer `beginSpokenReply` / `appendSpokenReply` / `finalizeSpokenReply` when
/// tokens arrive while generation is in flight. `speak(_:)` is the convenience
/// for a finished string: one append + finalize through the same buffer.
/// Producers with no token stream yet must still go through that path so the
/// seam is exercised; the normal model-led tool loop now calls `append` as
/// answer tokens arrive.
///
/// Dictation never opens this session and never speaks. The agent tool loop
/// does not await utterance completion — `speak` / first `append` that yields
/// a clause returns at once after enqueueing.
///
/// Turn boundaries, tools and harness stay on `RealtimeAgent` /
/// `AgentCaptureController`. A fuller `RealtimeRuntime` can absorb those later;
/// this type is the duplex audio start (roadmap §24).
@MainActor
final class RealtimeAudioSession {
    static let shared = RealtimeAudioSession()

    enum Phase: String, Sendable {
        case idle
        case listening
        case speaking
    }

    /// Lowered playback while the agent is speaking. Best-effort ducking only.
    static let duckedVolume: Float = 0.65
    static let fullVolume: Float = 1.0
    static let bargeDuckGain: Float = 0.3
    // Read-only current output identity for the existing nonisolated capture lane.
    nonisolated static let voiceActivityOutput = Mutex<(UUID, UInt64)?>(nil)
    nonisolated static var voiceActivityOutputGeneration: (UUID, UInt64)? {
        voiceActivityOutput.withLock { $0 }
    }
    var activeCaptureID: UUID?
    var listeningDuck: (UUID, UInt64)?

    var phase: Phase = .idle
    var isActive = false
    /// True between first spoken clause and the next `stop` / barge-in / natural
    /// end of the last clause.
    ///
    /// The timeline mirrors this because it is stamped from the capture lane and from
    /// FluidAudio's callback thread, and neither may read main-actor state (P2-01).
    var isSpeaking = false {
        didSet {
            publishVoiceActivityOutput()
            guard isSpeaking != oldValue else { return }
            VoiceLatencyTimeline.shared.setOutputActive(isSpeaking)
        }
    }
    /// When false, speak uses full volume (tests / Settings later).
    var duckingEnabled = true

    /// Last barge-in → TTS stopped interval, for metrics / self-test.
    var lastBargeInStopSeconds: TimeInterval?
    var lastListeningPauseAt: Date?
    var lastListeningDuckAt: Date?
    struct ListeningHold {
        let captureID: UUID
        let outputGeneration: UInt64
        let beganAt: Date
        var lastNearAt: Date
    }
    var listeningHold: ListeningHold?
    /// SelfTest-only synchronous observation; never controls playback or awaits.
    var voiceResumeObserverForTesting: (@MainActor (UUID, UInt64) -> Void)?
    var voiceShadowOutput: (id: OutputID, kind: OutputKind, generation: UInt64)?
    var voiceShadowOutputAnnounced = false
    var voiceShadowHeard = false
    /// Factual streamed-reply lifecycle, distinct from a gap between clauses.
    var voiceShadowStreamOpen = false
    var retainedOutputID: OutputID? { voiceShadowOutput?.id }
    var voiceShadowOutputSnapshot: VoiceSessionState.Output? {
        let actual = AgentSpeechSynthesizer.shared.voiceLifecycleSnapshot
        guard let output = voiceShadowOutput, actual.generation == output.generation,
              actual.hasClause || (voiceShadowStreamOpen && voiceShadowOutputAnnounced) else { return nil }
        return .init(id: output.id, kind: output.kind,
            status: actual.paused ? .paused : (actual.resumePending ? .awaitingResume
                : (voiceShadowHeard || actual.rendered ? .playing : .queued)),
            heard: voiceShadowHeard || actual.rendered,
            resumeToken: actual.resumeBinding?.token, resumePhase: actual.resumeBinding?.phase)
    }
    static let listeningQuietRelease: TimeInterval = 0.25
    static let listeningMaximumUnrecognizedHold: TimeInterval = 2.5

    /// Clause-by-clause flush while reply text is still growing.
    let speechBuffer = StreamingSpeechBuffer()
    struct EchoRecognitionState: Sendable {
        var words: [String] = []
        var echoMask: [Bool] = []

        mutating func reset() {
            words.removeAll()
            echoMask.removeAll()
        }
    }

    struct EchoRecognitionResult: Sendable {
        let text: String
        let words: [String]
        let echoMask: [Bool]
    }

    struct OutputReference {
        var text: String
        var at: Date
        var active: Bool
    }
    struct Word {
        var value: String
        var range: Range<String.Index>
    }
    var recentOutputs: [OutputReference] = []
    static let echoWindow: TimeInterval = 15
    /// Measured room decay tail (~250–400 ms; cut from legacy 1.5 s per Roadmap 02 V2.3)
    /// for faster barge-in recovery. Only the acoustic rules (2-word short edge and
    /// single-word residual) are scoped to this window; ≥3-word spans keep `echoWindow`.
    static let echoTailSeconds: TimeInterval = 0.35
    static let maxEchoReferences = 6
    static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)

    init() {}

    // MARK: - Session lifecycle

    /// Agent listen opened. Capture still starts on the hub via
    /// `AgentCaptureController` — this only tracks duplex phase.
    func begin(captureID: UUID? = nil) {
        activeCaptureID = captureID
        AgentSpeechSynthesizer.shared.setOutputGain(1)
        AcousticEchoProcessor.shared.reset()
        installPlaybackListener()
        isActive = true
        isSpeaking = false
        phase = .listening
        speechBuffer.cancel()
        recentOutputs.removeAll()
        AgentSpeechSynthesizer.shared.utteranceVolume = Self.fullVolume
        lastBargeInStopSeconds = nil
        lastListeningPauseAt = nil
        lastListeningDuckAt = nil
        listeningDuck = nil
        listeningHold = nil
        Log.agent.info("duplex · begin")
    }

    /// Session closed. Stops any in-flight utterance and clears pending clauses.
    func end() {
        activeCaptureID = nil
        listeningHold = nil
        stopOutput()
        AgentSpeechSynthesizer.shared.endPersistentPocketPlayback()
        AcousticEchoProcessor.shared.reset()
        VoicePlaybackDelivery.shared.endSession()
        isActive = false
        phase = .idle
        AgentSpeechSynthesizer.shared.utteranceVolume = Self.fullVolume
        Log.agent.info("duplex · end")
    }

    // The existing listener serves sessionless scheduled/preview output too.
    // Installing it opens no capture, graph or model and creates no second owner.
    func installPlaybackListener() {
        AgentSpeechSynthesizer.shared.onPlaybackEvent = { [weak self] event in
            self?.receivePlaybackEvent(event)
            VoicePlaybackDelivery.shared.receive(event)
        }
        AgentSpeechSynthesizer.shared.onVoiceLifecycleSettled = { [weak self] in self?.voiceShadowPlaybackSettled() }
    }

    // MARK: - Output

    /// Start a streamed spoken reply. Clears any prior utterance.
    /// Call `appendSpokenReply` as text grows, then `finalizeSpokenReply`.
    @discardableResult
    func beginSpokenReply(_ token: OutputToken, turn: TurnID? = nil, kind suppliedKind: OutputKind? = nil) -> Bool {
        if let output = voiceShadowOutput, token.output <= output.id { return false }
        if !isActive { installPlaybackListener() }
        listeningHold = nil
        listeningDuck = nil
        lastListeningDuckAt = nil
        Self.voiceActivityOutput.withLock { $0 = nil }
        speechBuffer.begin()
        let identity = turn ?? RealtimeAgent.shared.voiceFrontendShadowTurn
        AgentSpeechSynthesizer.shared.bindTurn(identity)
        let kind: OutputKind = suppliedKind ?? identity.map { turn == nil ? .fixed($0) : .answer($0) } ?? .delivery([])
        voiceShadowOutput = (token.output, kind, AgentSpeechSynthesizer.shared.outputGeneration)
        VoicePlaybackDelivery.shared.noteBegan(output: token.output, generation: AgentSpeechSynthesizer.shared.outputGeneration)
        voiceShadowOutputAnnounced = false
        voiceShadowHeard = false
        voiceShadowStreamOpen = true
        applySpeakingVolumeIfActive()
        return true
    }

    /// Feed partial reply text. Completed clauses enqueue immediately when
    /// policy allows; silent forms (URL / listing / …) enqueue nothing.
    func appendSpokenReply(_ token: OutputToken, _ chunk: String) {
        guard voiceShadowOutput?.id == token.output,
              voiceShadowOutput?.generation == AgentSpeechSynthesizer.shared.outputGeneration,
              voiceShadowStreamOpen else { return }
        speechBuffer.append(chunk)
        noteEnqueueIfNeeded()
    }

    /// Flush any trailing incomplete clause. Safe to call after a single
    /// full-string `appendSpokenReply`.
    func finalizeSpokenReply(_ token: OutputToken) {
        guard voiceShadowOutput?.id == token.output,
              voiceShadowOutput?.generation == AgentSpeechSynthesizer.shared.outputGeneration,
              voiceShadowStreamOpen else { return }
        speechBuffer.finalize()
        voiceShadowStreamOpen = false
        noteEnqueueIfNeeded()
        voiceShadowPlaybackSettled()
    }

    func cancelSpokenReply(_ token: OutputToken) {
        guard voiceShadowOutput?.id == token.output,
              voiceShadowOutput?.generation == AgentSpeechSynthesizer.shared.outputGeneration else { return }
        noteUserSpeech()
    }

    /// Speak a finished reply without blocking. Routes through the streaming
    /// buffer (begin → append → finalize) so one-shot and token-stream paths
    /// share the same queue. Empty spoken forms are a no-op and do not
    /// interrupt whatever is already playing.
    func speak(_ token: OutputToken, _ reply: String, kind: OutputKind? = nil) {
        guard !AgentSpeechPolicy.spokenClauses(reply).isEmpty else { return }
        guard beginSpokenReply(token, kind: kind) else { return }
        appendSpokenReply(token, reply)
        finalizeSpokenReply(token)
    }

    /// Keep recent replies across barge-in: SpeechAnalyzer can deliver a delayed
    /// cumulative revision after the speaker stops. This is transcript-level
    /// isolation; the mic stays live so a person can interrupt the reply.
    func isLikelyPlaybackEcho(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && userSpeechExcludingPlayback(text).isEmpty
    }

    /// Remove long contiguous spans present in our own recent replies. Preserve
    /// new speech before or after a reflected span; a whole-string containment
    /// test missed exactly that mixed case in the user's 08:31 transcript.
    func userSpeechExcludingPlayback(
        _ text: String,
        now: Date = Date()
    ) -> String {
        let heard = Self.words(in: text)
        let mask = playbackEchoMask(for: heard, provisional: false, now: now)
        return Self.removingEchoWords(from: text, words: heard, mask: mask)
    }

    /// Reconcile a cumulative recognizer snapshot without forgetting which
    /// leading token positions were already identified as playback. The
    /// caller owns one state per recognizer and resets it at turn/session or
    /// decoder-discontinuity boundaries.
    ///
    /// Two families of rule run here. **Acoustic** rules — the 2-word short
    /// edge and the single-word residual — only fire against a clause that is
    /// still rendering or ended within `echoTailSeconds`, because outside that
    /// window the microphone has nothing of it to hear. **Span** rules — the
    /// ≥ 3-word match and the inherited mask — run against the whole
    /// `echoWindow`, because a cumulative revision of the agent's own reply can
    /// land seconds later. A fresh utterance answering a question that has
    /// finished gets no rule at all: repeating the agent's words is how an
    /// answer is given.
    @discardableResult
    func userSpeechExcludingPlayback(
        _ text: String,
        recognition: inout EchoRecognitionState,
        provisional: Bool = false,
        now: Date = Date()
    ) -> EchoRecognitionResult {
        MainActorSection.run("echo.mask") {
            self.maskedSpeech(text, recognition: &recognition, provisional: provisional, now: now)
        }
    }

    /// The body of `userSpeechExcludingPlayback(_:recognition:provisional:now:)`, so the
    /// labelled wrapper above and the plain call in `isLikelyPlaybackEcho` share one
    /// implementation.
    func maskedSpeech(
        _ text: String,
        recognition: inout EchoRecognitionState,
        provisional: Bool,
        now: Date
    ) -> EchoRecognitionResult {
        let heard = Self.words(in: text)
        let currentWords = heard.map(\.value)
        var inherited = [Bool](repeating: false, count: heard.count)
        let common = min(recognition.words.count, currentWords.count)
        for index in 0..<common {
            guard recognition.words[index] == currentWords[index] else { break }
            if index < recognition.echoMask.count { inherited[index] = recognition.echoMask[index] }
        }
        // Apply retained positions before testing the remaining single word;
        // otherwise a stale known echo plus a fresh fuzzy echo hides both from
        // the one-word residual rule.
        let mask = playbackEchoMask(for: heard, provisional: provisional,
            now: now, inherited: inherited)
        let retainedMask = playbackEchoMask(for: heard, provisional: false,
            now: now, inherited: inherited)
        recognition.words = currentWords
        recognition.echoMask = retainedMask
        return EchoRecognitionResult(
            text: Self.removingEchoWords(from: text, words: heard, mask: mask),
            words: currentWords,
            echoMask: mask
        )
    }

    func playbackEchoMask(
        for heard: [Word], provisional: Bool, now: Date, inherited: [Bool]? = nil
    ) -> [Bool] {
        var mask = inherited ?? [Bool](repeating: false, count: heard.count)
        let references = recentOutputs.filter { $0.active
            || now.timeIntervalSince($0.at) < Self.echoWindow }
        // A question solicits its own words: "Calendar." after "…calendar or
        // email?" is the answer, not an echo. Once the agent's last clause has
        // finished asking something, a fresh utterance gets no lexical rule at
        // all. Inside the tail the normal rules still run, because that is
        // where a delayed recognition of the question itself lands. A revision
        // that inherited echo labels is not fresh, so the span rules keep
        // following it.
        let lastEnded = recentOutputs.filter { !$0.active }.max(by: { $0.at < $1.at })
        let questionExempt = !(inherited ?? []).contains(true)
            && !recentOutputs.contains(where: \.active)
            && (lastEnded.map {
                $0.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
                    && now.timeIntervalSince($0.at) > Self.echoTailSeconds
            } ?? false)
        if questionExempt { return mask }
        let tail = references.filter { isInEchoTail($0, now: now) }
        for reference in references {
            let spoken = Self.words(in: reference.text)
            guard !spoken.isEmpty else { continue }
            for i in heard.indices {
                for j in spoken.indices where heard[i].value == spoken[j].value {
                    var count = 0
                    while i + count < heard.count, j + count < spoken.count,
                          heard[i + count].value == spoken[j + count].value {
                        count += 1
                    }
                    let shortEdge = count == 2 && isInEchoTail(reference, now: now)
                        && (heard.count == 2 || i == 0 || i + count == heard.count)
                    if count >= 3 || shortEdge {
                        for index in i..<(i + count) { mask[index] = true }
                    }
                    guard provisional, count >= 2,
                          i + count == heard.count - 1, j + count < spoken.count else {
                        continue
                    }
                    let partial = heard[heard.count - 1].value
                    let next = spoken[j + count].value
                    guard partial.count >= 2, partial != next,
                          next.hasPrefix(partial) else { continue }
                    for index in i..<heard.count { mask[index] = true }
                }
            }
        }
        // Span removal is complete across all references before we inspect its
        // residue. Reference iteration order must not decide whether a tail
        // can be matched against an earlier, still-fresh clause.
        let residualIndices = heard.indices.filter { !mask[$0] }
        if residualIndices.count == 1, let index = residualIndices.first {
            for reference in tail {
                if Self.words(in: reference.text).contains(where: { spoken in
                    spoken.value == heard[index].value
                        || (heard[index].value.count >= 4
                            && Self.oneEditApart(heard[index].value, spoken.value))
                }) {
                    mask[index] = true
                    break
                }
            }
        }
        return mask
    }

    /// A clause the microphone can still be hearing: rendering now, or its
    /// audio tail still in the room. The single-word and short-edge rules are
    /// acoustic evidence and are scoped to this; a span of three or more words
    /// is not, and keeps the whole `echoWindow`.
    func isInEchoTail(_ reference: OutputReference, now: Date) -> Bool {
        reference.active || now.timeIntervalSince(reference.at) <= Self.echoTailSeconds
    }

    static func removingEchoWords(
        from text: String, words: [Word], mask: [Bool]
    ) -> String {
        guard !words.isEmpty else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var runs: [(start: String.Index, end: String.Index)] = []
        var index = 0
        while index < words.count {
            guard index < mask.count, mask[index] else {
                index += 1
                continue
            }
            let start = words[index].range.lowerBound
            var end = words[index].range.upperBound
            index += 1
            while index < words.count, index < mask.count, mask[index] {
                end = words[index].range.upperBound
                index += 1
            }
            runs.append((start, end))
        }
        guard !runs.isEmpty else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var pieces: [String] = []
        var cursor = text.startIndex
        func kept(_ part: Substring, afterEcho: Bool) -> String {
            let value = afterEcho
                ? part.drop(while: { $0.isWhitespace || $0.isPunctuation }) : part
            return String(value).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for run in runs {
            let piece = kept(text[cursor..<run.start], afterEcho: cursor != text.startIndex)
            if !piece.isEmpty { pieces.append(piece) }
            cursor = run.end
        }
        let tail = kept(text[cursor...], afterEcho: true)
        if !tail.isEmpty { pieces.append(tail) }
        return pieces.joined(separator: " ")
    }

    /// Learn echo text only after the backing reports that this clause began
    /// rendering. Queued text has no acoustic evidence and is never recorded.
    func receivePlaybackEvent(_ event: AgentSpeechSynthesizer.PlaybackEvent) {
        if let output = voiceShadowOutput,
           output.generation == AgentSpeechSynthesizer.shared.outputGeneration {
            switch event {
            case .enqueued:
                if !voiceShadowOutputAnnounced {
                    voiceShadowOutputAnnounced = true
                    if case .answer(let turn) = output.kind { VoiceSession.shared.send(.responseStarted(turn, output.id)) }
                    else { VoiceSession.shared.send(.outputQueued(output.id, output.kind)) }
                }
            case .began: VoiceSession.shared.send(.playback(output.id, .began))
            case .resumeRequested(let token, let phase):
                let actual = AgentSpeechSynthesizer.shared.voiceLifecycleSnapshot
                guard actual.resumeBinding == .init(token: token, phase: phase) else { break }
                VoiceSession.shared.send(.playback(output.id, .resumeRequested(token: token, phase: phase)))
            case .resumeAcknowledged(let receipt):
                let speech = AgentSpeechSynthesizer.shared
                let actual = speech.voiceLifecycleSnapshot
                guard !actual.paused, !actual.resumePending,
                      receipt.packet.buffer.token == speech.currentPlaybackToken,
                      actual.resumeBinding == .init(token: receipt.packet.buffer.token,
                                                   phase: receipt.packet.originPhase) else { break }
                voiceShadowHeard = true
                VoiceSession.shared.send(.playback(output.id,
                    .resumed(token: receipt.packet.buffer.token, phase: receipt.packet.originPhase)))
            case .startAcknowledged:
                voiceShadowHeard = true
                VoiceSession.shared.send(.playback(output.id, .firstAudio))
            case .completed: VoiceSession.shared.send(.playback(output.id, .clauseCompleted))
            case .interrupted: break // observe the complete stop, not its per-clause callbacks
            }
        }
        switch event {
        case .startAcknowledged(let text):
            recentOutputs.append(OutputReference(text: text, at: Date(), active: true))
            if recentOutputs.count > Self.maxEchoReferences {
                recentOutputs.removeFirst(recentOutputs.count - Self.maxEchoReferences)
            }
        case .completed(let text):
            finishPlaybackReference(text)
        case .interrupted(let text, wasRendered: true):
            finishPlaybackReference(text)
        case .began, .enqueued, .interrupted(_, wasRendered: false), .resumeRequested, .resumeAcknowledged:
            break
        }
    }

    func voiceShadowPlaybackSettled() {
        guard let output = voiceShadowOutput, voiceShadowOutputAnnounced else { return }
        let actual = AgentSpeechSynthesizer.shared.voiceLifecycleSnapshot
        if actual.generation != output.generation || (!actual.hasClause && !voiceShadowStreamOpen) {
            // Keep this SAME tuple as the last admitted capability. Clearing
            // the active snapshot does not authorize replaying its old token.
            voiceShadowOutputAnnounced = false
            VoiceSession.shared.send(.playback(output.id,
                actual.generation == output.generation ? .finished : .interrupted(byUser: RealtimeAgent.shared.voiceInputActive)))
        } else { VoiceSession.shared.producerDidSettle() }
    }

    func finishPlaybackReference(_ text: String) {
        guard let index = recentOutputs.lastIndex(where: {
            $0.active && $0.text == text
        }) else { return }
        recentOutputs[index].active = false
        recentOutputs[index].at = Date()
    }

    static func oneEditApart(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1, a != b else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                i += 1; j += 1
                continue
            }
            edits += 1
            guard edits <= 1 else { return false }
            if a.count >= b.count { i += 1 }
            if b.count >= a.count { j += 1 }
        }
        return edits + (a.count - i) + (b.count - j) <= 1
    }

    static func words(in text: String) -> [Word] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return wordPattern.matches(in: text, range: range).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return Word(value: String(text[range]).lowercased(), range: range)
        }
    }

    /// Last clause finished — keep phase honest when idle.
    func noteOutputFinished() {
        guard isSpeaking else { return }
        listeningHold = nil
        listeningDuck = nil
        AgentSpeechSynthesizer.shared.setOutputGain(1)
        isSpeaking = false
        if isActive { phase = .listening }
        AgentSpeechSynthesizer.shared.utteranceVolume = Self.fullVolume
    }

    // MARK: - Barge-in

    func publishVoiceActivityOutput() {
        let identity: (UUID, UInt64)? = if isActive, isSpeaking, let activeCaptureID {
            (activeCaptureID, AgentSpeechSynthesizer.shared.outputGeneration)
        } else { nil }
        Self.voiceActivityOutput.withLock { $0 = identity }
    }
    @discardableResult
    func duckForListening(captureID: UUID, outputGeneration: UInt64) -> Bool {
        let synth = AgentSpeechSynthesizer.shared
        guard isActive, activeCaptureID == captureID, isSpeaking, duckingEnabled,
              synth.isSpeaking, !synth.isPausedForListening,
              synth.outputGeneration == outputGeneration else { return false }
        if let held = listeningDuck {
            guard held.0 == captureID, held.1 == outputGeneration else { return false }
            return synth.outputGain == Self.bargeDuckGain
        }
        synth.setOutputGain(Self.bargeDuckGain)
        guard synth.outputGain == Self.bargeDuckGain else {
            synth.setOutputGain(1)
            return false
        }
        listeningDuck = (captureID, outputGeneration)
        if lastListeningDuckAt == nil { lastListeningDuckAt = Date() }
        VoiceLatencyTimeline.shared.mark(.bargeDuck)
        return true
    }
    func releaseDuck(captureID: UUID, outputGeneration: UInt64) {
        guard let held = listeningDuck, held.0 == captureID, held.1 == outputGeneration,
              AgentSpeechSynthesizer.shared.outputGeneration == outputGeneration else { return }
        listeningDuck = nil
        AgentSpeechSynthesizer.shared.setOutputGain(1)
    }

    /// A plausible near-mic candidate holds rendered speech in place. It does
    /// not cancel the response task, current clause, or queued clauses. Only
    /// recognized novel words take the hard-stop path below.
    @discardableResult
    func pauseForListening(captureID: UUID, now: Date = Date()) -> Bool {
        let synth = AgentSpeechSynthesizer.shared
        guard isActive, isSpeaking, synth.isSpeaking else { return false }
        if var hold = listeningHold {
            guard hold.captureID == captureID,
                  hold.outputGeneration == synth.outputGeneration else { return false }
            hold.lastNearAt = now
            listeningHold = hold
            return true
        }
        synth.pauseForListening()
        guard synth.isPausedForListening else { return false }
        listeningHold = ListeningHold(captureID: captureID,
            outputGeneration: synth.outputGeneration, beganAt: now, lastNearAt: now)
        lastListeningPauseAt = Date()
        VoiceLatencyTimeline.shared.mark(.bargePause)
        VoiceSession.shared.interrupt(.provisional(VoiceSession.shared.beginTurnIfNeeded()))
        return true
    }

    /// A short nonlexical backchannel, false candidate, or unrecognized quiet
    /// releases the same playback token. A new reply or session cannot inherit
    /// an old candidate's delayed resume.
    @discardableResult
    func resumeAfterListening(captureID: UUID) -> Bool {
        guard let hold = listeningHold, hold.captureID == captureID else { return false }
        listeningHold = nil
        let synth = AgentSpeechSynthesizer.shared
        guard synth.outputGeneration == hold.outputGeneration,
              synth.isPausedForListening else { return false }
        synth.resumeAfterListening()
        if AppRuntimeEnvironment.isSelfTestActive {
            voiceResumeObserverForTesting?(captureID, hold.outputGeneration)
        }
        VoiceSession.shared.producerDidSettle()
        return !synth.isPausedForListening
    }

    func reviewListeningPause(captureID: UUID, nearSpeech: Bool,
        recognizedSpeech: Bool, now: Date = Date()) {
        guard var hold = listeningHold, hold.captureID == captureID else { return }
        if recognizedSpeech { return }
        if nearSpeech { hold.lastNearAt = now; listeningHold = hold }
        if now.timeIntervalSince(hold.lastNearAt) >= Self.listeningQuietRelease
            || now.timeIntervalSince(hold.beganAt) >= Self.listeningMaximumUnrecognizedHold {
            _ = resumeAfterListening(captureID: captureID)
        }
    }

    /// User speech / `RealtimeAgent.interrupt`: stop TTS immediately and clear
    /// every pending clause. Capture uses this through `userSpeechStarted`;
    /// the work item and its result ledger survive the playback interruption.
    func noteUserSpeech() {
        listeningHold = nil
        let wasSpeaking = isSpeaking || AgentSpeechSynthesizer.shared.isSpeaking
        let started = ContinuousClock.now
        stopOutput()
        if wasSpeaking {
            VoiceLatencyTimeline.shared.mark(.bargeStop)
            let elapsed = started.duration(to: .now)
            lastBargeInStopSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            Log.agent.info(
                "duplex · barge-in stop \(self.lastBargeInStopSeconds ?? -1, format: .fixed(precision: 4))s"
            )
        }
        if isActive {
            phase = .listening
        }
    }

    func stopOutput() {
        listeningDuck = nil
        listeningHold = nil
        voiceShadowStreamOpen = false
        speechBuffer.cancel()
        AgentSpeechSynthesizer.shared.stop()
        isSpeaking = false
        AgentSpeechSynthesizer.shared.utteranceVolume = Self.fullVolume
    }

    func applySpeakingVolumeIfActive() {
        guard isActive else { return }
        publishVoiceActivityOutput()
        AgentSpeechSynthesizer.shared.utteranceVolume =
            duckingEnabled ? Self.duckedVolume : Self.fullVolume
    }

    func noteEnqueueIfNeeded() {
        guard speechBuffer.didEnqueue else { return }
        if isActive {
            isSpeaking = true
            phase = .speaking
            applySpeakingVolumeIfActive()
        } else {
            // Test / closed session: still allow one-shot speak for island Stop,
            // but do not claim duplex speaking state.
            isSpeaking = false
        }
    }
}

// MARK: - Self-test
