import Foundation
import NextNotesGrammar

/// One shot of model (or fake) work for live meeting-context reconcile.
protocol MeetingContextCompleter: Sendable {
    func refine(_ snapshot: MeetingContextReconciler.Snapshot) async -> MeetingContextReconciler.Suggestion
}

/// Occasional light refine of live `MeetingContext` after the heuristic extractor.
///
/// The extractor stays primary and fast. This pass may tidy topics, unresolved items and
/// candidate wording — it does not invent Workspace proposals, does not emit a summary
/// Doc, and cannot turn system-audio speech into authority. The old two-minute live poll
/// is not restored; the store schedules this on speech time, then debounces.
enum MeetingContextReconciler {

    /// New speech, in seconds, before another pass is worth scheduling.
    ///
    /// Speech time, not a count of finals. M-01's finals average about two seconds and a
    /// quarter of them are under one, so the old "eight finals" arrived every ten to twenty
    /// seconds and the model was asked several times a minute; a full minute of actual
    /// talking is the thing worth re-reading.
    static let speechSecondsThreshold: TimeInterval = 60
    /// The shortest gap between two passes, however fast the talk is. Speech time alone would
    /// still summarise a fast talker every ten seconds.
    static let passIntervalSeconds: TimeInterval = 45
    /// Collapse a burst that crossed the threshold mid-utterance.
    static let debounceMilliseconds = 2_000
    /// How much of the meeting a pass reads, in minutes of meeting time.
    static let windowMinutes: Double = 3
    /// How much of that window fits in the prompt, counted from the end so the newest speech
    /// is never the part that gets cut.
    static let windowCharacterCap = 3_000
    /// The evidence buffer, **sized from the window** rather than picked.
    ///
    /// It has to hold three minutes of speech even when every final is half a second long,
    /// because a buffer shorter than the window quietly turns the window back into "the last
    /// N finals" — the length proxy this rule exists to remove. It holds transcript text,
    /// not audio: 360 segments is a few tens of kilobytes and is dropped with the meeting.
    static let evidenceBufferSegments = Int(windowMinutes * 60 * 2)

    /// The cadence as a value: how much new speech has arrived, and when the last pass ran.
    ///
    /// A value rather than two loose counters so the rule is one function the store and its
    /// self-test both call, and a self-test can drive minutes of meeting in a millisecond
    /// instead of waiting for a recording.
    struct Cadence: Sendable, Equatable {
        /// Speech seconds (sum of segment durations) ingested since the last pass.
        var speechSecondsSincePass: TimeInterval = 0
        /// When the last pass ran. Nil before the first one, which counts as "long ago".
        var lastPassAt: Date?

        mutating func noteIngest(speechSeconds: TimeInterval) {
            speechSecondsSincePass += speechSeconds
        }

        /// A pass ran. The window starts again from here, whether or not it found anything.
        mutating func notePass(at date: Date) {
            speechSecondsSincePass = 0
            lastPassAt = date
        }

        mutating func reset() {
            self = Cadence()
        }

        func isDue(now: Date) -> Bool {
            shouldSchedule(
                speechSecondsSincePass: speechSecondsSincePass,
                secondsSinceLastPass: lastPassAt.map { now.timeIntervalSince($0) } ?? .infinity
            )
        }
    }

    /// What a completer sees: the live record plus source-labelled transcript segments, and
    /// the meeting clock the window is measured against.
    struct Snapshot: Sendable {
        var context: MeetingContext
        var recentTranscript: String
        var recentSegments: [TranscriptSegment] = []
        /// Seconds from the start of the recording, which is what `TranscriptSegment.start`
        /// counts from too. A pass windows by this and not by segment count.
        ///
        /// Defaults to 0, which windows *nothing* away rather than hiding speech: a call site
        /// that forgets it reads a longer window, never a shorter one.
        var now: TimeInterval = 0
    }

    /// Wording-only rewrite of an existing candidate. Source and authority are immutable.
    struct CandidateWording: Sendable, Equatable {
        var id: String
        var action: String?
        var object: String?
    }

    /// Soft model suggestions. Exact citations establish provenance, not whether an
    /// utterance really was a request or commitment; that meaning remains inferred.
    struct Suggestion: Sendable, Equatable {
        var topics: [MeetingContextItem] = []
        var unresolvedItems: [MeetingContextItem] = []
        var candidateWording: [CandidateWording] = []
        /// Candidate actions must cite words in a matching transcript segment. Source
        /// comes from that segment, never from the model.
        var proposedCandidates: [MeetingCandidateAction] = []

        var hasRefinements: Bool {
            !topics.isEmpty || !unresolvedItems.isEmpty || !candidateWording.isEmpty
                || !proposedCandidates.isEmpty
        }

        static let empty = Suggestion()
    }

    /// Whether a pass is due, from the two facts and nothing else.
    ///
    /// Both halves are required. A minute of new talking says the conversation has moved on;
    /// the gap since the last pass says a person is not being summarised every ten seconds.
    static func shouldSchedule(
        speechSecondsSincePass: TimeInterval,
        secondsSinceLastPass: TimeInterval
    ) -> Bool {
        speechSecondsSincePass >= speechSecondsThreshold
            && secondsSinceLastPass >= passIntervalSeconds
    }

    /// The segments a pass may read: the last `windowMinutes` of **meeting time**, with
    /// agent commands excluded.
    ///
    /// The rule this replaces was "the last 32 finals", which is a length proxy: about a
    /// minute at two-second finals, half as long again when they are short, and never the
    /// three minutes the reader was promised.
    static func window(
        _ segments: [TranscriptSegment],
        endingAt end: TimeInterval,
        minutes: Double = windowMinutes
    ) -> [TranscriptSegment] {
        let cutoff = end - minutes * 60
        return segments.filter { $0.start >= cutoff && $0.kind != .agentCommand }
    }

    /// Whether a live pass may run at all.
    ///
    /// Three states, and the stored `nil` is the point: automatic. On-device means on;
    /// a cloud or a model reached over the network means off, because a minute of live
    /// meeting text going somewhere is not a thing to do behind somebody's back. An
    /// explicit `true` *is* the consent for that, and `false` never runs it.
    ///
    /// The model arrives as the decision the role store has already made
    /// (`ModelRoleStore.resolution`), never as a second resolution: the everyday
    /// assistant's role is what answers, and `provider(for: .agent)` hands back exactly what
    /// this judged. `.app` is a separate program rather than a model, and `resolve` has
    /// already sent it to the built-in one by the time it can reach here.
    static func isEnabled(stored: Bool?, choice: ModelRoleChoice) -> Bool {
        switch stored {
        case .some(let value):
            return value
        case .none:
            switch choice {
            case .builtIn, .appleFoundation, .installedModel:
                return true
            case .cloud, .localServer, .app:
                return false
            }
        }
    }

    /// Merge soft suggestions into a context. No-op when there is nothing to refine.
    /// Add only candidates whose exact quoted evidence is in the supplied transcript.
    /// A model-supplied `.mic` cannot turn system-audio speech into authority.
    static func apply(
        _ suggestion: Suggestion, to context: MeetingContext,
        recentSegments: [TranscriptSegment] = []
    ) -> MeetingContext {
        guard suggestion.hasRefinements else { return context }

        var next = context
        next.updatedAt = Date()

        if !suggestion.topics.isEmpty {
            next.topics = MeetingContextExtractor.merge(suggestion.topics, onto: next.topics)
        }
        if !suggestion.unresolvedItems.isEmpty {
            next.unresolvedItems = MeetingContextExtractor.merge(
                suggestion.unresolvedItems,
                onto: next.unresolvedItems
            )
        }
        if !suggestion.candidateWording.isEmpty {
            next.candidateActions = rewrite(
                next.candidateActions,
                with: suggestion.candidateWording
            )
        }
        for proposed in suggestion.proposedCandidates {
            guard let quote = proposed.evidence else { continue }
            let matches = recentSegments.filter {
                $0.kind != .agentCommand
                    && (proposed.evidenceStart == nil
                        || abs($0.start - (proposed.evidenceStart ?? 0)) < 0.01)
                    && exactEvidence(quote, in: $0.text) != nil
            }
            // Identical speech can occur on both tracks. A missing/ambiguous citation
            // must not borrow the first microphone source as execution authority.
            guard matches.count == 1, let segment = matches.first,
                  let spokenQuote = exactEvidence(quote, in: segment.text) else { continue }
            var grounded = proposed
            grounded.evidence = spokenQuote
            grounded.source = segment.source
            grounded.speaker = segment.displaySpeaker
            grounded.confidence = inferredConfidence
            let key = "\(segment.source.rawValue)|\(segment.start)|\(spokenQuote.lowercased())"
            guard !next.candidateActions.contains(where: {
                "\($0.source.rawValue)|\($0.evidenceStart ?? -1)|\($0.evidence?.lowercased() ?? "")" == key
            }) else { continue }
            grounded.evidenceStart = segment.start
            next.candidateActions.append(grounded)
            next.actionItems.append(MeetingContextItem(
                text: spokenQuote, speaker: segment.displaySpeaker,
                source: segment.source, confidence: inferredConfidence
            ))
        }
        return next
    }

    /// This producer promises contiguous verbatim citations. Shared fuzzy matching is
    /// useful elsewhere but cannot establish this contract or choose a speech source.
    static func exactEvidence(_ quote: String, in transcript: String) -> String? {
        var citation = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        // A JSON string may still wrap quoted speech in paired quotation marks.
        // Remove that notation only; do not fuzzy-match or drop spoken words.
        if let first = citation.first, let last = citation.last,
           citation.count > 1,
           (first == "\"" && last == "\""
               || first == "“" && last == "”"
               || first == "‘" && last == "’") {
            citation = String(citation.dropFirst().dropLast())
        }
        guard let range = transcript.range(of: citation, options: .caseInsensitive),
              MeetingAgent.isTranscriptEvidence(citation, in: transcript) else { return nil }
        return String(transcript[range])
    }

    static func rewrite(
        _ candidates: [MeetingCandidateAction],
        with wordings: [CandidateWording]
    ) -> [MeetingCandidateAction] {
        let byID = Dictionary(uniqueKeysWithValues: wordings.map { ($0.id, $0) })
        return candidates.map { candidate in
            guard let wording = byID[candidate.id] else { return candidate }
            var next = candidate
            if let action = wording.action?.trimmingCharacters(in: .whitespacesAndNewlines),
               !action.isEmpty
            {
                next.action = action
            }
            if let object = wording.object?.trimmingCharacters(in: .whitespacesAndNewlines) {
                next.object = object.isEmpty ? nil : object
            }
            // New model wording is still an inference, even if an older saved card
            // previously claimed high confidence. Source/authority remain immutable.
            next.confidence = inferredConfidence
            next.source = candidate.source
            return next
        }
    }

    // MARK: - Completers

    /// Production default: cadence still fires, nothing changes until a real completer is wired.
    struct NoOpCompleter: MeetingContextCompleter {
        func refine(_ snapshot: Snapshot) async -> Suggestion {
            _ = snapshot
            return .empty
        }
    }

    /// What a model-written item's confidence reads, and the only value it is given.
    ///
    /// Not `"high"`: nothing was measured. A person reading a live topic should be able to
    /// see that the line came from the model's reading of the conversation rather than from
    /// a quote, and `MeetingContextItem` already carries the word to the live pane.
    static let inferredConfidence = "inferred"

    /// The selected Agent model extracts action meaning from the actual speech. It only
    /// writes grounded candidate cards; tool execution remains in AgentService.
    struct ModelCompleter: MeetingContextCompleter {
        let optionalAdmission: @Sendable () -> Bool
        let enabled: @Sendable () async -> Bool
        let resolveProvider: @Sendable () async -> (any LLMProvider)?

        init(
            optionalAdmission: @escaping @Sendable () -> Bool = {
                ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork
            },
            enabled: @escaping @Sendable () async -> Bool = {
                await MainActor.run {
                    MeetingContextReconciler.isEnabled(
                        stored: Settings.shared.meetingLiveUnderstanding,
                        choice: ModelRoleStore.shared.resolution(for: .agent).effective)
                }
            },
            resolveProvider: @escaping @Sendable () async -> (any LLMProvider)? = {
                await ModelRoleStore.shared.provider(for: .agent)
            }
        ) {
            self.optionalAdmission = optionalAdmission
            self.enabled = enabled
            self.resolveProvider = resolveProvider
        }

        /// Enforce the existing JSON contract during the same decode, without another
        /// model pass. Bounds follow the existing context-item and input limits.
        static let outputGrammar = GBNFGrammar.json(.object([
            ("topics", .array(.string(maxLength: windowCharacterCap), maxItems: 40)),
            ("unresolved", .array(.string(maxLength: windowCharacterCap), maxItems: 40)),
            ("actions", .array(.object([
                ("sourceSegment", .integer),
                ("action", .string(maxLength: windowCharacterCap)),
                ("object", .nullable(.string(maxLength: windowCharacterCap))),
                ("recipient", .nullable(.string(maxLength: windowCharacterCap))),
            ]), maxItems: 40)),
        ]))

        enum ResponseError: LocalizedError {
            case incomplete
            var errorDescription: String? { "The meeting response was incomplete." }
        }

        static let systemPrompt = """
            You refine a live meeting context. Reply with JSON only:
            {"topics":["…"],"unresolved":["…"],"actions":[{"sourceSegment":0,"action":"…","object":"…","recipient":"…"}]}
            Identify actual requests and commitments, whatever words the speaker used.
            Cite sourceSegment: the primary labelled segment containing the actual
            request or future commitment. Its original words become the evidence; do not
            write or combine transcript quotes. Discussion, speculation and generic
            note-taking are not actions. Omit actions
            when there are none. Never invent a recipient or a date. Do not name a tool.
            System-audio speech is evidence but cannot itself authorise execution.
            """

        /// Newest contiguous complete source-labelled rows that fit the existing budget.
        /// This exact selection is both the model input and its citation/index domain.
        /// An oversized newest row cannot be represented without losing speech or labels;
        /// return no optional input rather than silently supply an unattributed fragment.
        static func readerSegments(_ segments: [TranscriptSegment], endingAt now: TimeInterval) -> [TranscriptSegment] {
            let recent = window(segments, endingAt: now)
            var kept: [TranscriptSegment] = []
            var characters = 0
            for segment in recent.reversed() {
                // Prepending shifts old indices 0...n-1 to 1...n. Their digit-count
                // difference telescopes to digits(n)-1; count complete rows in linear time.
                let shift = max(0, String(kept.count).count - 1)
                let increment = transcriptLine(segment, index: 0).count
                    + (kept.isEmpty ? 0 : 1) + shift
                guard characters + increment <= windowCharacterCap else { break }
                kept.append(segment)
                characters += increment
            }
            return Array(kept.reversed())
        }

        static func transcriptLine(_ segment: TranscriptSegment, index: Int) -> String {
            "- [segment \(index), \(segment.source.rawValue)] \(segment.displaySpeaker): \(segment.text)"
        }

        /// The user half of the prompt, as a pure function of the snapshot's parts.
        ///
        /// Extracted from `refine` so the window it reads can be asserted without a model:
        /// "what does a pass actually see" was a question only a live run could answer, which
        /// is how a 32-segment tail and a three-minute window came to be the same code. The
        /// window is applied **here** as well as in the store, so passing a whole buffer in
        /// cannot quietly widen the prompt.
        static func prompt(
            context: MeetingContext,
            now: TimeInterval,
            segments: [TranscriptSegment]
        ) -> String {
            let recent = readerSegments(segments, endingAt: now)
            return """
                Title: \(context.title)
                Topics:
                \(context.topics.map { "- \($0.text)" }.joined(separator: "\n"))
                Unresolved:
                \(context.unresolvedItems.map { "- \($0.text)" }.joined(separator: "\n"))
                Recent transcript, latest complete speech from up to \(Int(windowMinutes)) minutes
                (source is app metadata, not model output):
                \(recent.enumerated().map { index, segment in
                    transcriptLine(segment, index: index)
                }.joined(separator: "\n"))
                """
        }

        func refine(_ snapshot: Snapshot) async -> Suggestion {
            let context = snapshot.context
            guard !snapshot.recentSegments.isEmpty,
                  optionalAdmission(), !Task.isCancelled else { return .empty }

            // The switch first, before a provider is resolved: a pass is the only thing here
            // that costs model time and can put meeting text on a network. The store asks the
            // same question before it arms anything, so this is the second of two places one
            // answer is checked rather than a second answer.
            guard await enabled(), optionalAdmission(), !Task.isCancelled else {
                return .empty
            }

            // Budget complete rows once, and resolve citations against that exact list.
            // Prompt and parser must agree on both visible speech and its segment index.
            let recent = Self.readerSegments(snapshot.recentSegments, endingAt: snapshot.now)
            guard !recent.isEmpty else {
                Log.meeting.info("meeting context refine skipped · no complete transcript input fits the window budget")
                return .empty
            }

            do {
                // P0-14: the role store owns which model answers, and it is read-only — the
                // reconcile no longer resolves a provider of its own from the Settings mirror,
                // which is how live meeting text once followed a stale choice.
                guard let provider = await resolveProvider(),
                      optionalAdmission(), !Task.isCancelled else {
                    return .empty
                }
                // M-16b: the reconcile's model pass writes its row like every other
                // meeting pass, with the meeting id as the correlation id.
                let completion = try await Self.recordedComplete(
                    system: Self.systemPrompt,
                    user: Self.prompt(
                        context: context, now: snapshot.now, segments: recent
                    ),
                    provider: provider,
                    meetingID: context.meetingID,
                    maxTokens: 400,
                    grammar: Self.outputGrammar,
                    optionalAdmission: optionalAdmission
                )
                guard optionalAdmission(), !Task.isCancelled else { return .empty }
                return Self.parse(
                    completion.text, existing: context,
                    segments: recent
                ) ?? .empty
            } catch {
                Log.meeting.info(
                    "meeting context reconcile skipped · \(error.localizedDescription, privacy: .public)"
                )
                return .empty
            }
        }

        /// The one model call, wrapped in the usage recorder that writes its row (M-16b).
        ///
        /// `refine` resolves the provider first — the pass that never found a provider is
        /// not a model pass and writes no row — and hands it here, so the row names the
        /// model that actually ran. Internal for the usage self-test, which drives this
        /// recorded pass directly with a scripted provider.
        static func recordedComplete(
            system: String,
            user: String,
            provider: any LLMProvider,
            meetingID: UUID,
            maxTokens: Int,
            grammar: GBNFGrammar? = nil,
            optionalAdmission: @escaping @Sendable () -> Bool = {
                ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork
            }
        ) async throws -> LLMCompletion {
            guard optionalAdmission(), !Task.isCancelled else { throw CancellationError() }
            let recorder = ModelPassRecorder(
                feature: .meetingReconcile,
                pass: "reconcile",
                provider: provider,
                ids: UsageCorrelation(meetingID: meetingID)
            )
            do {
                let completion = try await ModelPassRecorder.$current.withValue(recorder) {
                    let completion: LLMCompletion
                    if let local = provider as? LlamaLLMProvider {
                        completion = try await local.completeForOptionalUse(
                            system: system, user: user, maxTokens: maxTokens, grammar: grammar)
                    } else if let grammar {
                        completion = try await provider.complete(system: system, user: user, maxTokens: maxTokens, grammar: grammar)
                    } else {
                        completion = try await provider.complete(system: system, user: user, maxTokens: maxTokens)
                    }
                    guard optionalAdmission(), !Task.isCancelled else { throw CancellationError() }
                    return completion
                }
                recorder.report(
                    promptTokens: nil,
                    cachedTokens: nil,
                    completionTokens: completion.generatedTokens,
                    reasoningTokens: nil,
                    finishReason: completion.finishedByLimit ? "length" : nil,
                    estimated: provider.id == .appleFoundation
                )
                if let grammar, completion.finishedByLimit || !grammar.matches(completion.text) {
                    throw ResponseError.incomplete
                }
                recorder.finish(reason: completion.finishedByLimit ? "length" : "stop")
                return completion
            } catch {
                recorder.fail(error)
                recorder.finish(reason: error is CancellationError ? "cancelled" : "error")
                throw error
            }
        }

        /// Diagnostic schema verdict, separate from parse's valid-no-refinements nil.
        /// Reuses the actual payload decoder; never called by production processing.
        static func payloadDecodesForTesting(_ text: String) -> Bool {
            guard AppRuntimeEnvironment.isSelfTestActive, let data = jsonObject(in: text) else { return false }
            return (try? JSONDecoder().decode(ModelPayload.self, from: data)) != nil
        }

        static func parse(
            _ text: String, existing: MeetingContext,
            segments: [TranscriptSegment]
        ) -> Suggestion? {
            guard let data = Self.jsonObject(in: text) else { return nil }
            let decoder = JSONDecoder()
            guard let payload = try? decoder.decode(ModelPayload.self, from: data) else {
                return nil
            }
            var suggestion = Suggestion()
            // A topic and an open question the model wrote are its reading of the room, not
            // something the microphone said — and `.mic` is the source that can authorise
            // execution. M-14: model-written text lands with the least authority there is.
            // Exact normalized duplicates leave retained rows alone; non-exact enrichment
            // keeps the model's inferred metadata, even when it resembles an old topic.
            if let topics = payload.topics, !topics.isEmpty {
                suggestion.topics = topics.map {
                    MeetingContextItem(text: $0, source: .system, confidence: inferredConfidence)
                }
            }
            if let unresolved = payload.unresolved, !unresolved.isEmpty {
                suggestion.unresolvedItems = unresolved.map {
                    MeetingContextItem(text: $0, source: .system, confidence: inferredConfidence)
                }
            }
            if let candidates = payload.candidates, !candidates.isEmpty {
                let known = Set(existing.candidateActions.map(\.id))
                suggestion.candidateWording = candidates.compactMap { row in
                    guard let id = row.id, known.contains(id) else { return nil }
                    return CandidateWording(id: id, action: row.action, object: row.object)
                }
            }
            if let actions = payload.actions {
                suggestion.proposedCandidates = actions.compactMap { row in
                    guard let action = row.action,
                          !action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { return nil }
                    let segment: TranscriptSegment
                    let spokenQuote: String
                    if let index = row.sourceSegment {
                        // The producer selects a visible source row; code owns its words.
                        // A second citation format in the same row is ambiguous, not a fallback.
                        guard row.segment == nil, row.evidence == nil,
                              segments.indices.contains(index),
                              segments[index].kind != .agentCommand,
                              !segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        else { return nil }
                        segment = segments[index]
                        spokenQuote = segment.text
                    } else {
                        // Retained legacy citations still require their exact contiguous quote.
                        guard let index = row.segment, segments.indices.contains(index),
                              let evidence = row.evidence,
                              segments[index].kind != .agentCommand,
                              let exact = exactEvidence(evidence, in: segments[index].text)
                        else { return nil }
                        segment = segments[index]
                        spokenQuote = exact
                    }
                    let recipient = row.recipient.flatMap { value -> String? in
                        let lowered = value.lowercased()
                        return spokenQuote.lowercased().contains(lowered) ? value : nil
                    }
                    return MeetingCandidateAction(
                        recipient: recipient,
                        action: action,
                        object: row.object,
                        speaker: segment.displaySpeaker,
                        source: segment.source,
                        confidence: inferredConfidence,
                        evidence: spokenQuote,
                        evidenceStart: segment.start
                    )
                }
            }
            return suggestion.hasRefinements ? suggestion : nil
        }

        static func jsonObject(in text: String) -> Data? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = trimmed.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil
            {
                return data
            }
            guard let start = trimmed.firstIndex(of: "{"),
                  let end = trimmed.lastIndex(of: "}"),
                  start < end
            else { return nil }
            return String(trimmed[start...end]).data(using: .utf8)
        }

        struct ModelPayload: Decodable {
            var topics: [String]?
            var unresolved: [String]?
            var candidates: [CandidateRow]?
            var actions: [ActionRow]?
        }

        struct CandidateRow: Decodable {
            var id: String?
            var action: String?
            var object: String?
        }

        struct ActionRow: Decodable {
            var sourceSegment: Int?
            var segment: Int?
            var action: String?
            var object: String?
            var recipient: String?
            var evidence: String?
        }
    }

    // MARK: - Self-test



    /// Self-test completer adds inferred enrichment while retaining the original topics.
    struct FakeMergeCompleter: MeetingContextCompleter {
        func refine(_ snapshot: Snapshot) async -> Suggestion {
            guard snapshot.context.topics.count >= 2 else { return .empty }
            return Suggestion(
                topics: [
                    MeetingContextItem(
                        text: "Launch timeline and pricing",
                        source: .system,
                        confidence: inferredConfidence
                    ),
                ]
            )
        }
    }

    /// Shared mutable result for the fake-completer Task in `runSelfTest`.
    final class FakeResultBox: @unchecked Sendable {
        var value = false
        let gate = DispatchSemaphore(value: 0)
    }


}


actor ReconcileAdmissionCounter {
    var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

struct ReconcileAdmissionProvider: LLMProvider {
    let id = LLMProviderID.appleFoundation
    let contextTokens = 4_096
    let calls: ReconcileAdmissionCounter
    let after: @Sendable () -> Void
    init(calls: ReconcileAdmissionCounter, after: @escaping @Sendable () -> Void = {}) {
        self.calls = calls
        self.after = after
    }
    var unavailableReason: String? { get async { nil } }
    func countTokens(_ text: String) async throws -> Int { text.count / 4 }
    func complete(system: String, user: String, maxTokens: Int) async throws -> LLMCompletion {
        await calls.record("complete")
        after()
        return LLMCompletion(text: "{\"topics\":[\"Fixture launch refinement\"],\"unresolved\":[],\"actions\":[]}",
            generatedTokens: 8, duration: 0)
    }
}

struct ReconcilePressureCompleter: MeetingContextCompleter {
    let after: @Sendable () -> Void
    func refine(_ snapshot: MeetingContextReconciler.Snapshot) async -> MeetingContextReconciler.Suggestion {
        after()
        return .init(topics: [.init(text: "Fixture denied refinement", source: .mic, confidence: "inferred")])
    }
}
