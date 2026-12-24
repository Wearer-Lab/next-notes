import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation

extension AgentCaptureController {
    func resetTurn(resetDecoder: Bool = true) {
        let alreadyPrepared = decoderResetPrepared
        decoderResetPrepared = false
        if alreadyPrepared { localDecoderCaughtUp = false }
        inputProducerProbeForTesting?.record("capture.reset", epoch: turnEpoch)
        voiceShadowTurn = nil
        appleEchoRecognition = .init()
        localEchoRecognition = .init()
        wordlessModelEOU = false
        turnEpoch &+= 1
        let committedBoundary = selectedSmartBoundary ?? turnAudioBacklog?.capturedEnd()
        smartTurn?.reset(epoch: turnEpoch, through: committedBoundary)
        selectedSmartToken = nil
        selectedSmartBoundary = nil
        selectedDecoderStamp = nil
        if resetDecoder, !alreadyPrepared, let turnDetector {
            if let captureID = captureSessionID {
                let nextEpoch = turnEpoch
                turnDetector.progress.invalidate(sessionID: captureID, epoch: nextEpoch,
                    through: committedBoundary ?? 0)
                let callback = makeEOUCallback(captureID: captureID, epoch: turnEpoch)
                let partial = makePartialCallback(captureID: captureID, epoch: turnEpoch)
                if let turnAudioBacklog, let committedBoundary {
                    // The existing audio drain applies the reset before its next
                    // native process. A separate reset Task could erase new speech
                    // already admitted to the decoder after an early semantic end.
                    turnAudioBacklog.requestReset(.init(through: committedBoundary, epoch: nextEpoch,
                        eou: callback, partial: partial))
                } else {
                    Task { await turnDetector.resetForNextTurn(
                        onEndOfUtterance: callback, onPartial: partial, sessionID: captureID, epoch: nextEpoch) }
                }
            }
        }
        transcript = ""
        rawTranscript = ""
        wakeRemainder = ""
        latestFullTranscript = ""
        lastTranscriptChangeAt = nil
        heardSpeech = false
        overlappedAssistantSpeech = false
        speechBeganAt = nil
        lastSpeechAt = nil
        lastActivityAt = Date()
        level = 0
        inputLevel = 0
        modelEOUAt = nil
        modelPartialText = ""
        modelTextChangedAt = nil
        modelFinalText = ""
        localOwnsPartial = false
        frontendStagedForTurn = false
        lastPreparedPartial = ""
        acousticFloorHeldForTurn = false
    }

    func pendingTurn(provisional: Bool = true) -> String {
        let live: String
        if shouldUseModelText() {
            live = filterLocalRecognition(modelFinalText, provisional: false)
        } else if localOwnsPartial {
            live = filterLocalRecognition(modelPartialText, provisional: provisional)
        } else {
            live = filterAppleRecognition(rawTranscript, provisional: provisional)
        }
        let prior = Self.normalized(wakeRemainder)
        let current = Self.normalized(live)
        let repeatsPrefix = !prior.isEmpty && (current == prior
            || current.hasPrefix(prior + " ") || prior.hasPrefix(current + " "))
        let tail = repeatsPrefix ? Self.pending(full: live, committed: wakeRemainder) : live
        return [wakeRemainder, tail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    // Each recognizer owns its cumulative revisions. Echo labels may follow
    // unchanged leading words in that stream, but never cross recognizers or
    // turn/decoder resets. Final endpoints do not inherit temporary word-prefix
    // suppression used while a decoder is still completing its last word.
    func filterAppleRecognition(_ text: String, provisional: Bool = true) -> String {
        RealtimeAudioSession.shared.userSpeechExcludingPlayback(text,
            recognition: &appleEchoRecognition, provisional: provisional).text
    }

    func filterLocalRecognition(_ text: String, provisional: Bool = true) -> String {
        RealtimeAudioSession.shared.userSpeechExcludingPlayback(text,
            recognition: &localEchoRecognition, provisional: provisional).text
    }

    /// A wordless local endpoint may release only an existing provisional
    /// hold. During decoder startup Apple owns the turn; neither its usable
    /// text nor a local final may be erased by an empty local callback.
    var canSettleWordlessModelEOU: Bool {
        guard turnDetectorReady, localDecoderCaughtUp, acousticFloorHeldForTurn,
              !RealtimeAgent.shared.voiceInputActive, modelFinalText.isEmpty else { return false }
        return filterAppleRecognition(rawTranscript, provisional: false).isEmpty
            && filterLocalRecognition(modelPartialText, provisional: false).isEmpty
    }

    /// Explicit acoustic probe diagnostics only; never persist live user
    /// transcripts through this channel during ordinary conversation.
    func echoProbeDiagnostic(_ detail: @autoclosure () -> String) {
        guard AppRuntimeEnvironment.isSelfTestActive,
              CommandLine.arguments.contains("--selftest-voice-echo-live") else { return }
        SelfTest.diagnostic("VOICE_ECHO_EVENT=\(Date().timeIntervalSince1970) epoch=\(turnEpoch) \(detail())")
    }

    /// The decoder that confirms the endpoint owns its wording. Apple remains
    /// the fallback when no local endpoint exists, regardless of text length.
    func shouldUseModelText() -> Bool {
        modelEOUAt != nil && !modelFinalText.isEmpty
    }

    func commitRawTurn() {
        guard !latestFullTranscript.isEmpty else { return }
        committedPrefix = latestFullTranscript
    }

    /// This cursor belongs to Apple's cumulative stream. Extend its current
    /// fragment only when the local words actually extend that same fragment;
    /// concatenating two alternative transcriptions invents a duplicate turn.
    static func mergedCommittedPrefix(base: String, appleTurn: String, localTurn: String) -> String {
        let apple = normalized(appleTurn)
        let local = normalized(localTurn)
        let prefix = normalized(base)
        guard !local.isEmpty else { return base }
        if prefix == local || prefix.hasSuffix(" " + local) { return base }
        if apple.isEmpty { return [base, localTurn].filter { !$0.isEmpty }.joined(separator: " ") }
        if local.hasPrefix(apple + " "), prefix == apple || prefix.hasSuffix(" " + apple) {
            let preceding = prefix.dropLast(apple.count).trimmingCharacters(in: .whitespaces)
            return [preceding, local].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return base
    }

    static func pending(full: String, committed: String) -> String {
        let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
        if committed.isEmpty { return trimmed }
        if trimmed.hasPrefix(committed) {
            return String(trimmed.dropFirst(committed.count))
                .replacingOccurrences(of: #"^[\s\p{P}]+"#, with: "", options: .regularExpression)
        }
        let normalizedFull = normalized(trimmed)
        let normalizedCommitted = normalized(committed)
        if normalizedFull == normalizedCommitted { return "" }
        if normalizedCommitted.hasPrefix(normalizedFull + " ") { return "" }
        if normalizedFull.hasPrefix(normalizedCommitted + " ") {
            // Use normalized words only to locate the boundary. Preserve the
            // original casing and punctuation of the newly spoken request.
            let wordCount = normalizedCommitted.split(separator: " ").count
            let original = trimmed as NSString
            let range = NSRange(location: 0, length: original.length)
            let words = try? NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)
                .matches(in: trimmed, range: range)
            if let words, words.count >= wordCount, wordCount > 0 {
                let last = words[wordCount - 1].range
                return original.substring(from: last.location + last.length)
                    .replacingOccurrences(of: #"^[\s\p{P}]+"#, with: "", options: .regularExpression)
            }
        }
        if let revisedTail = pendingAfterRevisedPrefix(full: trimmed, committed: committed) {
            return revisedTail
        }
        return trimmed
    }

    /// A volatile SpeechAnalyzer phrase can change words already emitted at a
    /// VAD endpoint. Match the tail of the prior full snapshot as a *sequence*
    /// so an insertion such as "up the two" → "up the to two" does not replay
    /// the entire conversation. This is bounded to the tail for live ASR cost.
    static func pendingAfterRevisedPrefix(full: String, committed: String) -> String? {
        let pattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)
        func words(_ text: String) -> [(value: String, range: NSRange)] {
            let source = text as NSString
            return pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
                .map { (source.substring(with: $0.range).lowercased(), $0.range) }
        }
        let earlier = Array(words(committed).suffix(24))
        let current = Array(words(full).suffix(48))
        let m = earlier.count
        let n = current.count
        guard m >= 4, n >= m - 3 else { return nil }

        let width = n + 1
        var score = Array(repeating: 0, count: (m + 1) * width)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                let index = i * width + j
                score[index] = earlier[i].value == current[j].value
                    ? 1 + score[(i + 1) * width + j + 1]
                    : max(score[(i + 1) * width + j], score[i * width + j + 1])
            }
        }
        guard score[0] >= max(3, m - 3) else { return nil }
        var i = 0
        var j = 0
        var lastOld = -1
        var lastNew = -1
        while i < m, j < n {
            if earlier[i].value == current[j].value,
               score[i * width + j] == 1 + score[(i + 1) * width + j + 1] {
                lastOld = i
                lastNew = j
                i += 1
                j += 1
            } else if score[(i + 1) * width + j] > score[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        guard lastOld >= m - 4, lastNew >= 0 else { return nil }
        let end = current[lastNew].range.location + current[lastNew].range.length
        return (full as NSString).substring(from: end)
            .replacingOccurrences(of: #"^[\s\p{P}]+"#, with: "", options: .regularExpression)
    }

    /// Apple SpeechAnalyzer publishes cumulative volatile text. A punctuation
    /// or casing revision of the just-committed turn must not become a second
    /// tool request after `pending` can no longer strip an exact prefix.
    static func isCommittedTranscriptRevision(_ text: String, committed: String) -> Bool {
        let heard = normalized(text)
        let earlier = normalized(committed)
        guard heard.count >= Limits.minCharacters, !earlier.isEmpty else { return false }
        return earlier == heard || earlier.hasSuffix(" " + heard)
    }

    static func normalized(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func repeatWords(_ text: String) -> String {
        normalized(text.lowercased()
            .replacingOccurrences(of: "what's", with: "what is")
            .replacingOccurrences(of: "what’s", with: "what is"))
    }

    static func isPartialRepeat(_ text: String, previous: String) -> Bool {
        let current = repeatWords(text)
        let earlier = repeatWords(previous)
        guard !earlier.isEmpty, current.split(separator: " ").count <= 3 else { return false }
        return earlier.hasPrefix(current + " ")
    }

}
