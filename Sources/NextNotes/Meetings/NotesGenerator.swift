import Foundation
import FoundationModels
import NextNotesGrammar

/// Turns a meeting transcript into the markdown that lands in `notes.md`.
///
/// Two paths, chosen by arithmetic rather than by preference: if the whole transcript fits
/// the provider's context it is read in one piece, because a model that has seen the whole
/// conversation is the only one that can tell a decision from a suggestion. When it doesn't
/// fit — always, on Apple's 4K window, for anything past a quarter of an hour — the
/// transcript is mapped to facts chunk by chunk and reduced to notes from those. The reduce
/// step reuses the single-pass prompt, so both paths produce the same shape.
struct NotesGenerator: Sendable {
    /// Reported so the `.summarizing` state can say what it is doing. A meeting that has
    /// been "Writing notes" for four minutes with no further detail looks hung.
    struct Step: Sendable {
        let message: String
        /// 0…1, or nil while the work has no measurable length.
        let fraction: Double?
    }

    typealias ProgressHandler = @Sendable (Step) -> Void

    struct EvidenceTrace: Codable, Sendable {
        let pass: String
        let part: Int
        let raw: String
        let admitted: Int
        let incomplete: Bool
        let finishedByLimit: Bool
    }

    struct Result: Sendable {
        let markdown: String
        let providerID: LLMProviderID
        let generatedTokens: Int
        let duration: TimeInterval
        let usedMapReduce: Bool
        /// Transcript chunks the map step read. 1 on the single-pass path.
        let chunks: Int
        /// Collapse groups the model condensed (M-05). 0 on the single-pass path.
        let collapsedGroups: Int
        /// Facts left out after the collapse pass, always with a visible line.
        let droppedFacts: Int
        /// A map/collapse response stopped at its limit. Retained facts are useful,
        /// but a completed reduce cannot establish that the whole meeting was covered.
        var incompleteFacts = false
        /// What the notes input could not cover, frozen before the model was asked. The
        /// caller stamps it into the meeting's existing notes metrics row; nil on a
        /// caller that never froze one.
        var coverage: NotesCoverageDisclosure.Frozen? = nil

        var tokensPerSecond: Double {
            duration > 0 ? Double(generatedTokens) / duration : 0
        }
    }

    let provider: any LLMProvider
    /// The role that chose this provider (P0-20b). `meetingNotes` is the only role that
    /// generates notes, so it is the default; a caller that resolved the provider another
    /// way can say so.
    let requestedRole: ModelRole?
    /// Why the pass ran on a model other than the role's, when it did.
    let fallbackReason: UsageFallback?
    /// Private copied-fixture observation only; never global logging or owner state.
    let evidenceTrace: (@Sendable (EvidenceTrace) -> Void)?
    /// Experimental source selection is confined to explicitly requested self-tests.
    let sourceIndices: Bool

    /// Held back from the prompt for the notes themselves, on top of the counted
    /// prompt overhead (M-12): the single-pass decision's reserve, and the floor the
    /// answer keeps.
    static let reservedTokens = 1_536
    /// Slack over the counted system prompt and header (M-12): the chat template and
    /// the scaffolding between the counted strings. An estimate.
    static let templateSlackTokens = 64
    /// Matches the runtime's own headroom, so a prompt this generator accepts is never one
    /// the runtime then refuses.
    static let runtimeHeadroomTokens = 256
    /// The notes cap, scaled with the meeting's length (M-13).
    ///
    /// One flat number is wrong in both directions: 1,500 tokens is a lot of notes for a
    /// ten-minute call and too few for an hour, and the meetings that run out of room are
    /// exactly the long ones. Ten minutes keeps 1,000, an hour gets 2,000, and 3,000 is the
    /// ceiling — past that a longer answer is a transcript with bullet points in front of
    /// it. `outputBudget` still clamps by what the window has left.
    static func maxNotesTokens(minutes: Int) -> Int {
        min(notesTokenCeiling, notesTokenBase + notesTokenPerMinute * max(0, minutes))
    }

    static let notesTokenBase = 800
    static let notesTokenPerMinute = 20
    static let notesTokenCeiling = 3_000

    /// How long the meeting was, for the cap that scales with it (M-13): the recording's
    /// own length when it stopped, else the transcript's span. An interrupted meeting has
    /// no `end`, and its notes still deserve a cap that matches how much was said.
    static func notesMinutes(meeting: Meeting, segments: [TranscriptSegment]) -> Int {
        let recorded = meeting.duration ?? 0
        let spoken = segments.last.map { $0.end - (segments.first?.start ?? 0) } ?? 0
        return max(1, Int((max(recorded, spoken) / 60).rounded()))
    }

    /// A map chunk never exceeds this, however large the window (M-12): the map step
    /// reads slices so the reduce has facts, not a second transcript.
    static let maxChunkTokens = 6_000
    /// The floor under the derived chunk size, so a small window still reads.
    static let minChunkTokens = 1_000
    /// A chunk's facts are far shorter than the chunk.
    static let maxFactTokens = 600
    /// The retry's chunks (M-12): 70 % of the derived size.
    static let retryChunkFactor = 0.7
    /// How many times the collapse pass may re-condense the facts before the last
    /// resort: a visible line saying what was left out. A model that ignores the
    /// collapse instruction hits this cap and the line, which is honest.
    static let collapseMaxRounds = 3

    init(
        provider: any LLMProvider,
        requestedRole: ModelRole? = .meetingNotes,
        fallbackReason: UsageFallback? = nil,
        evidenceTrace: (@Sendable (EvidenceTrace) -> Void)? = nil,
        sourceIndices: Bool = false
    ) {
        self.provider = provider
        self.requestedRole = requestedRole
        self.fallbackReason = fallbackReason
        self.evidenceTrace = AppRuntimeEnvironment.isSelfTestActive ? evidenceTrace : nil
        self.sourceIndices = AppRuntimeEnvironment.isSelfTestActive && sourceIndices
    }

    /// `coverage` is what the notes input could not cover, frozen from the same
    /// transcript snapshot. It is disclosed above the document and never changes how the
    /// model is asked for the notes themselves — a limitation is reported, not repaired.
    func notes(
        for meeting: Meeting,
        segments: [TranscriptSegment],
        brief: MeetingNotesBrief = .empty,
        coverage: NotesCoverageDisclosure.Frozen? = nil,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> Result {
        let transcript = segments.plainText(speakerNames: meeting.speakerNames)
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NotesError.emptyTranscript
        }

        let began = Date()
        progress(Step(message: "Reading the transcript\u{2026}", fraction: nil))
        let transcriptTokens = try await provider.countTokens(transcript)
        // The brief shares the window with the transcript, so it is counted before the
        // single-pass decision rather than after it: an uncounted block is a prompt the
        // runtime rejects on exactly the meetings that have the most context to add.
        let block = brief.promptBlock
        let briefTokens = block.isEmpty ? 0 : try await provider.countTokens(block)
        // The window cost counted, not assumed (M-12): the system prompt, the meeting
        // header and the scaffolding of an empty message, with slack. Used by the
        // single-pass decision and by `outputBudget`, once per call.
        let overhead = try await countedOverhead(
            system: NotesPrompts.notesSystem,
            user: NotesPrompts.notesUser(meeting: meeting, transcript: ""))
        let budget = provider.contextTokens - Self.reservedTokens
        guard budget > 0 else { throw NotesError.contextTooSmall }

        if transcriptTokens + briefTokens + overhead <= budget {
            progress(Step(message: "Writing notes\u{2026}", fraction: nil))
            let answer: Answer
            do {
                answer = try await answerWithRetry(
                    feature: .meetingNotesSingle,
                    pass: "single",
                    meetingID: meeting.id,
                    system: NotesPrompts.notesSystem,
                    user: NotesPrompts.notesUser(meeting: meeting, transcript: transcript, brief: brief),
                    promptTokens: transcriptTokens + briefTokens,
                    overhead: overhead,
                    cap: Self.maxNotesTokens(
                        minutes: Self.notesMinutes(meeting: meeting, segments: segments))
                )
            } catch let overflow where Self.isContextOverflow(overflow) {
                // The estimate said one pass and the model refused the prompt (M-12):
                // one retry through map-reduce, with the chunks shrunk to 70 %. A second
                // refusal there ends as a plain sentence, not a raw error.
                progress(Step(
                    message: "The transcript is longer than it looked; reading it in parts\u{2026}",
                    fraction: nil))
                return try await mapReduce(
                    meeting: meeting,
                    segments: segments,
                    transcript: transcript,
                    transcriptTokens: transcriptTokens,
                    brief: brief,
                    briefTokens: briefTokens,
                    budget: budget,
                    overheadTokens: overhead,
                    began: began,
                    coverage: coverage,
                    progress: progress,
                    chunkFactor: Self.retryChunkFactor,
                    allowRetry: false
                )
            }
            // M-13: a cut-off answer says so on the page. `tidy` wrote `_None._` under
            // every section the model never reached, which reads as "nothing was decided"
            // — the one claim a cut-off document cannot support.
            var markdown = NotesFormatter.tidy(answer.completion.text, cutShort: answer.cutShort)
            // No Known context block means there is nothing true to connect, and a model
            // asked for the section writes one anyway. The prompt says the empty marker;
            // this is what makes that true. It runs after `tidy` on purpose: with no brief
            // there is nothing to connect, truncation or not.
            if brief.isEmpty {
                markdown = NotesFormatter.emptySection(NotesPrompts.relatedHeading, in: markdown)
            }
            guard !NotesFormatter.isBlank(markdown) else { throw NotesError.emptyNotes }
            return Result(
                markdown: Self.notices(incompleteFacts: false, disclosure: coverage) + markdown,
                providerID: provider.id,
                generatedTokens: answer.tokens,
                duration: Date().timeIntervalSince(began),
                usedMapReduce: false,
                chunks: 1,
                collapsedGroups: 0,
                droppedFacts: 0,
                coverage: coverage
            )
        }

        return try await mapReduce(
            meeting: meeting,
            segments: segments,
            transcript: transcript,
            transcriptTokens: transcriptTokens,
            brief: brief,
            briefTokens: briefTokens,
            budget: budget,
            overheadTokens: overhead,
            began: began,
            coverage: coverage,
            progress: progress,
            chunkFactor: 1.0,
            allowRetry: true
        )
    }

    // MARK: - Map / reduce

    /// One map-reduce run, with the M-12 overflow retry wrapped around it.
    ///
    /// A context-size refusal anywhere inside — a chunk the map step refuses, a fact
    /// list the collapse could not shrink enough, a reduce prompt over the line —
    /// retries the whole run once with chunks at 70 %. A refusal on that retry, or a
    /// second one when the caller has already retried, is the plain sentence.
    func mapReduce(
        meeting: Meeting,
        segments: [TranscriptSegment],
        transcript: String,
        transcriptTokens: Int,
        brief: MeetingNotesBrief,
        briefTokens: Int,
        budget: Int,
        overheadTokens: Int,
        began: Date,
        coverage: NotesCoverageDisclosure.Frozen?,
        progress: @escaping ProgressHandler,
        chunkFactor: Double,
        allowRetry: Bool
    ) async throws -> Result {
        do {
            return try await mapReduceCore(
                meeting: meeting,
                segments: segments,
                transcript: transcript,
                transcriptTokens: transcriptTokens,
                brief: brief,
                briefTokens: briefTokens,
                budget: budget,
                overheadTokens: overheadTokens,
                began: began,
                coverage: coverage,
                progress: progress,
                chunkFactor: chunkFactor
            )
        } catch let overflow where allowRetry && Self.isContextOverflow(overflow) {
            do {
                return try await mapReduceCore(
                    meeting: meeting,
                    segments: segments,
                    transcript: transcript,
                    transcriptTokens: transcriptTokens,
                    brief: brief,
                    briefTokens: briefTokens,
                    budget: budget,
                    overheadTokens: overheadTokens,
                    began: began,
                    coverage: coverage,
                    progress: progress,
                    chunkFactor: Self.retryChunkFactor
                )
            } catch let second where Self.isContextOverflow(second) {
                throw NotesError.contextTooSmall
            }
        } catch let overflow where Self.isContextOverflow(overflow) {
            throw NotesError.contextTooSmall
        }
    }

    func mapReduceCore(
        meeting: Meeting,
        segments: [TranscriptSegment],
        transcript: String,
        transcriptTokens: Int,
        brief: MeetingNotesBrief,
        briefTokens: Int,
        budget: Int,
        overheadTokens: Int,
        began: Date,
        coverage: NotesCoverageDisclosure.Frozen?,
        progress: @escaping ProgressHandler,
        chunkFactor: Double
    ) async throws -> Result {
        // The chunk size derived from the reader's window (M-12), scaled by the
        // caller's factor on a retry.
        let mapSystem = sourceIndices ? NotesPrompts.mapSelectionSystem : NotesPrompts.mapSystem
        // An uncertain clock reaches the map prompt only: the map step is the pass that
        // reads speech in order, so it is the one that can be told the order may be wrong.
        let uncertainChronology = coverage?.disclosure.uncertainChronology ?? false
        let chunkSize = Self.chunkSize(
            contextTokens: provider.contextTokens,
            mapOverheadTokens: try await countedOverhead(
                system: mapSystem,
                user: NotesPrompts.mapUser(meeting: meeting, part: 1, of: 1, transcript: "",
                    uncertainChronology: uncertainChronology)))
        let mapTarget = max(1, min(
            Int((Double(chunkSize) * chunkFactor).rounded(.down)), budget))
        let chunks: [NotesEvidence.Batch]
        if sourceIndices {
            let sources = NotesEvidence.sources(segments, speakerNames: meeting.speakerNames)
            let evidenceTranscript = sources.map(\.line).joined(separator: "\n")
            let evidenceTokens = try await provider.countTokens(evidenceTranscript)
            chunks = NotesEvidence.chunks(sources, targetTokens: mapTarget,
                transcriptCharacters: evidenceTranscript.count, transcriptTokens: evidenceTokens)
                .map { NotesEvidence.Batch(sources: $0) }
        } else {
            // Preserve the production transcript representation, measured ratio and
            // original chunk boundaries; experimental IDs add no tokenizer call here.
            chunks = Self.chunk(segments, speakerNames: meeting.speakerNames,
                targetTokens: mapTarget, transcriptCharacters: transcript.count,
                transcriptTokens: transcriptTokens).map { NotesEvidence.Batch(text: $0) }
        }
        guard !chunks.isEmpty else { throw NotesError.emptyTranscript }

        var facts: [NotesEvidence.Batch] = []
        var generated = 0
        var incompleteFacts = false
        // Every chunk's facts share one reduce window with the brief, so the budget is
        // split before asking: a fixed 600-token allowance per chunk is what used to
        // overflow the reduce on any meeting past half an hour.
        let factBudget = max(150, min(Self.maxFactTokens, (budget - briefTokens) / max(1, chunks.count)))
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            // The map step's own progress is the only honest number in the whole operation:
            // the reduce that follows is one generation of unknown length.
            progress(Step(
                message: "Reading part \(index + 1) of \(chunks.count)\u{2026}",
                fraction: Double(index) / Double(chunks.count + 1)
            ))
            // No brief here on purpose: the map step's job is "write only what was said",
            // and context facts in this prompt come back as claims someone made.
            let completion = try await recordedComplete(
                feature: .meetingNotesMap,
                pass: "map",
                meetingID: meeting.id,
                system: mapSystem,
                user: NotesPrompts.mapUser(
                    meeting: meeting,
                    part: index + 1,
                    of: chunks.count,
                    transcript: chunk.text,
                    wordLimit: factBudget * 3 / 4,
                    sourceIndices: sourceIndices,
                    uncertainChronology: uncertainChronology
                ),
                maxTokens: factBudget,
                grammar: sourceIndices ? NotesEvidence.selectionGrammar(sources: chunk.sources) : nil
            )
            generated += completion.generatedTokens
            incompleteFacts = incompleteFacts || completion.finishedByLimit
            if !sourceIndices {
                let cleaned = NotesFormatter.stripThinking(completion.text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { facts.append(NotesEvidence.Batch(text: cleaned)) }
                continue
            }
            let extraction = NotesEvidence.admitIndices(completion.text, sources: chunk.sources)
            incompleteFacts = incompleteFacts || extraction.incomplete
            if AppRuntimeEnvironment.isSelfTestActive {
                evidenceTrace?(EvidenceTrace(pass: "map", part: index + 1,
                    raw: completion.text, admitted: extraction.entries.count,
                    incomplete: extraction.incomplete, finishedByLimit: completion.finishedByLimit))
            }
            // A refusal never promotes model prose into facts and never silently erases
            // the source. Retain this bounded part's original utterances for the same
            // existing collapse/reduce path, with the coverage limitation disclosed.
            let retained = extraction.entries.isEmpty
                ? chunk.sources.map { NotesEvidence.Entry(source: $0.id, quote: $0.text) }
                : extraction.entries
            let ids = Set(retained.map(\.source))
            facts.append(NotesEvidence.Batch(sources: chunk.sources.filter { ids.contains($0.id) }))
        }

        try Task.checkCancellation()
        progress(Step(
            message: "Writing notes\u{2026}",
            fraction: Double(chunks.count) / Double(chunks.count + 1)
        ))

        // Facts can outgrow the reduce window. The existing collapse flow shortens
        // adjacent groups; the diagnostic source-ID mode selects original utterances
        // without rewriting them. Its selection loss is disclosed. The same last-resort
        // dropped-part notice remains visible for both modes.
        var joined = facts.map(\.text).joined(separator: "\n")
        var collapsedGroups = 0
        var round = 0
        while try await provider.countTokens(joined) + briefTokens > budget,
              round < Self.collapseMaxRounds {
            round += 1
            // Group adjacent fact lists so each group's prompt fits:
            // at most half the budget, at most one chunk.
            let groups = try await Self.group(
                facts,
                targetTokens: min(mapTarget, budget / 2)
            ) { try await provider.countTokens($0.text) }
            var next: [NotesEvidence.Batch] = []
            for (index, group) in groups.enumerated() {
                try Task.checkCancellation()
                progress(Step(
                    message: "Condensing part \(index + 1) of \(groups.count)\u{2026}",
                    fraction: Double(chunks.count) / Double(chunks.count + 1)
                ))
                // A group that survived a whole round alone has nothing left to merge
                // with; asking again only spends a model call to get the same list back.
                if group.count == 1, round > 1 { next.append(group[0]); continue }
                let text = group.map(\.text).joined(separator: "\n")
                let scope = group.flatMap(\.sources)
                let groupTokens = try await provider.countTokens(text)
                // M-16b: the collapse pass is a model pass like the map and reduce steps
                // around it, so it writes its own `meeting.notes.collapse` row — one per
                // group per round, which is what `Result.collapsedGroups` counts.
                let completion = try await recordedComplete(
                    feature: .meetingNotesCollapse,
                    pass: "collapse",
                    meetingID: meeting.id,
                    system: sourceIndices ? NotesPrompts.collapseSelectionSystem : NotesPrompts.collapseSystem,
                    user: NotesPrompts.collapseUser(meeting: meeting, facts: text),
                    maxTokens: max(150, groupTokens / 2),
                    grammar: sourceIndices ? NotesEvidence.selectionGrammar(sources: scope) : nil
                )
                generated += completion.generatedTokens
                incompleteFacts = incompleteFacts || completion.finishedByLimit
                if !sourceIndices {
                    let cleaned = NotesFormatter.stripThinking(completion.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    // The legacy producer retains its input when the model answers empty.
                    next.append(NotesEvidence.Batch(text: cleaned.isEmpty ? text : cleaned))
                    collapsedGroups += 1
                    continue
                }
                let selection = NotesEvidence.admitIndices(completion.text, sources: scope)
                incompleteFacts = incompleteFacts || selection.incomplete
                if AppRuntimeEnvironment.isSelfTestActive {
                    evidenceTrace?(EvidenceTrace(pass: "collapse", part: index + 1,
                        raw: completion.text, admitted: selection.entries.count,
                        incomplete: selection.incomplete, finishedByLimit: completion.finishedByLimit))
                }
                let ids = Set(selection.entries.map(\.source))
                let retained = NotesEvidence.Batch(sources: scope.filter { ids.contains($0.id) })
                // The collapse producer selects real source objects in its own group.
                // Empty/invalid selection preserves the input; omissions are visible.
                if retained.sources.isEmpty { next.append(NotesEvidence.Batch(sources: scope)) }
                else {
                    next.append(retained)
                    incompleteFacts = incompleteFacts || retained.text != text
                }
                collapsedGroups += 1
            }
            facts = next
            joined = facts.map(\.text).joined(separator: "\n")
        }
        var dropped = 0
        let totalParts = facts.count
        while try await provider.countTokens(joined) + briefTokens > budget, facts.count > 1 {
            facts.removeFirst()
            dropped += 1
            joined = facts.map(\.text).joined(separator: "\n")
        }

        let factTokens = try await provider.countTokens(joined)
        // M-13: the reduce is the answer, so it gets the same single retry and the same
        // "cut short" filler as the single pass.
        let answer = try await answerWithRetry(
            feature: .meetingNotesReduce,
            pass: "reduce",
            meetingID: meeting.id,
            system: NotesPrompts.reduceSystem,
            user: NotesPrompts.reduceUser(meeting: meeting, facts: joined, brief: brief,
                sourceIndices: sourceIndices),
            promptTokens: factTokens + briefTokens,
            overhead: overheadTokens,
            cap: Self.maxNotesTokens(
                minutes: Self.notesMinutes(meeting: meeting, segments: segments)),
            counts: ["chunks": chunks.count, "facts": facts.count]
        )
        generated += answer.tokens

        let markdown = NotesFormatter.tidy(answer.completion.text, cutShort: answer.cutShort)
        guard !NotesFormatter.isBlank(markdown) else { throw NotesError.emptyNotes }
        let body = brief.isEmpty
            ? NotesFormatter.emptySection(NotesPrompts.relatedHeading, in: markdown)
            : markdown
        // Carry the extraction producer's limit through the actual notes result, above
        // the coverage disclosure. No new generation/retry: both report a limitation of
        // the input, and neither recovers what it describes.
        return Result(
            markdown: Self.notices(incompleteFacts: incompleteFacts, disclosure: coverage)
                + (dropped > 0
                    ? body + "\n\n" + NotesPrompts.truncatedLine(dropped: dropped, of: totalParts) + "\n"
                    : body),
            providerID: provider.id,
            generatedTokens: generated,
            duration: Date().timeIntervalSince(began),
            usedMapReduce: true,
            chunks: chunks.count,
            collapsedGroups: collapsedGroups,
            droppedFacts: dropped,
            incompleteFacts: incompleteFacts,
            coverage: coverage
        )
    }

    /// The lines that belong above the document, in the order the reader needs them:
    /// the extraction limitation first — the existing marker has to stay the document's
    /// first line — then the input's own coverage disclosure. Empty when there is
    /// nothing to say, which is what keeps an intact meeting's notes unchanged.
    static func notices(
        incompleteFacts: Bool,
        disclosure: NotesCoverageDisclosure.Frozen?
    ) -> String {
        var parts: [String] = []
        if incompleteFacts { parts.append(incompleteFactsNotice) }
        if let prefix = disclosure?.disclosure.markdownPrefix, !prefix.isEmpty {
            parts.append(prefix)
        }
        guard !parts.isEmpty else { return "" }
        return parts.joined(separator: "\n\n") + "\n\n"
    }

    static let incompleteFactsNotice =
        "_Some parts were only partly summarized. Decisions and actions may be missing._"

    /// One notes answer, retried once at double the allowance when the model ran out of
    /// room (M-13).
    ///
    /// `finishedByLimit` is the only signal there is: a document that stopped mid-section
    /// is indistinguishable from a finished one without it, and `tidy` then pads the rest
    /// with `_None._` — "no decisions", "no open questions" — which is the one claim a
    /// cut-off answer cannot support. One retry, and only when the window has room for
    /// it: a second refusal is minutes nobody asked to spend.
    struct Answer {
        let completion: LLMCompletion
        /// Both calls' tokens when the retry ran — the reported figure is a sum over the
        /// usage rows, never the last row alone.
        let tokens: Int
        /// What the retry could not fix: the page says the notes were cut short.
        let cutShort: Bool
    }

    func answerWithRetry(
        feature: UsageFeature,
        pass: String,
        meetingID: UUID,
        system: String,
        user: String,
        promptTokens: Int,
        overhead: Int,
        cap: Int,
        counts: [String: Int] = [:]
    ) async throws -> Answer {
        let first = outputBudget(promptTokens: promptTokens, overhead: overhead, cap: cap)
        var completion = try await recordedComplete(
            feature: feature, pass: pass, meetingID: meetingID,
            system: system, user: user, maxTokens: first, counts: counts)
        var tokens = completion.generatedTokens
        guard completion.finishedByLimit else {
            return Answer(completion: completion, tokens: tokens, cutShort: false)
        }
        // Twice the allowance, or as much of it as the window has left — whichever is
        // smaller, and no retry at all when the window is already spent.
        let retry = outputBudget(promptTokens: promptTokens, overhead: overhead, cap: cap * 2)
        guard retry > first else {
            logCutShort(pass: pass, budget: first, retried: false)
            return Answer(completion: completion, tokens: tokens, cutShort: true)
        }
        completion = try await recordedComplete(
            feature: feature, pass: pass, meetingID: meetingID,
            system: system, user: user, maxTokens: retry, counts: counts)
        tokens += completion.generatedTokens
        if completion.finishedByLimit {
            logCutShort(pass: pass, budget: retry, retried: true)
        }
        return Answer(
            completion: completion,
            tokens: tokens,
            cutShort: completion.finishedByLimit
        )
    }

    /// The line that says a meeting's notes were not written whole (M-13). The page says
    /// it as well; this is the one a log read answers without opening the meeting.
    func logCutShort(pass: String, budget: Int, retried: Bool) {
        Log.llm.info("""
            notes cut short · \(provider.displayModelName, privacy: .public) · \
            \(pass, privacy: .public) · budget \(budget, privacy: .public) \
            · retried \(retried, privacy: .public)
            """)
    }

    /// One model call, wrapped in the usage recorder that writes its row (P0-20b).
    ///
    /// The recorder is installed as the task-local before the provider runs, so a provider
    /// with exact counts of its own reports into the same row. The call site still reports
    /// the completion's token count afterwards, because a provider — a scripted self-test
    /// one, or any backend that measures nothing — may report none at all; the last report
    /// wins for the fields it carries.
    func recordedComplete(
        feature: UsageFeature,
        pass: String,
        meetingID: UUID,
        system: String,
        user: String,
        maxTokens: Int,
        counts: [String: Int] = [:],
        grammar: GBNFGrammar? = nil
    ) async throws -> LLMCompletion {
        let recorder = ModelPassRecorder(
            feature: feature,
            pass: pass,
            provider: provider,
            ids: UsageCorrelation(meetingID: meetingID),
            requestedRole: requestedRole
        )
        if let fallbackReason { recorder.fellBack(fallbackReason) }
        if !counts.isEmpty { recorder.noteCounts(counts) }
        do {
            let completion = try await ModelPassRecorder.$current.withValue(recorder) {
                if let grammar {
                    return try await provider.complete(system: system, user: user,
                        maxTokens: maxTokens, grammar: grammar)
                }
                return try await provider.complete(system: system, user: user, maxTokens: maxTokens)
            }
            recorder.report(
                promptTokens: nil,
                cachedTokens: nil,
                completionTokens: completion.generatedTokens,
                reasoningTokens: nil,
                // M-13: a pass that ran out of allowance is not a pass that stopped. The
                // row says which, so `--usage-report` can answer "was this meeting's notes
                // model cut off?" without the notes being open.
                finishReason: completion.finishedByLimit ? "length" : nil,
                estimated: provider.id == .appleFoundation
            )
            recorder.finish(reason: "stop")
            return completion
        } catch {
            recorder.fail(error)
            recorder.finish(reason: error is CancellationError ? "cancelled" : "error")
            throw error
        }
    }

    /// The counted prompt overhead (M-12): the system prompt, the meeting header and
    /// the scaffolding of an empty message, plus slack for what the counted strings
    /// approximate. One count per decision, not per segment.
    func countedOverhead(system: String, user: String) async throws -> Int {
        try await provider.countTokens(system)
            + provider.countTokens(user)
            + Self.templateSlackTokens
    }

    /// One chunk's slice of the transcript (M-12), derived from the reader's window
    /// rather than a per-provider switch: the map prompt's counted overhead, the
    /// facts' budget (M-05) and the runtime's headroom come off the top, and the rest
    /// is transcript. Capped so a huge window still reads slices, floored so a small
    /// one still reads something.
    static func chunkSize(contextTokens: Int, mapOverheadTokens: Int) -> Int {
        let derived = contextTokens - mapOverheadTokens - maxFactTokens - runtimeHeadroomTokens
        return min(maxChunkTokens, max(minChunkTokens, derived))
    }

    /// True when a provider refused the prompt for its size (M-12): llama's own guard,
    /// and Apple's two spellings of the same refusal — the session-level error from
    /// macOS 26 and the model-error one from macOS 27.
    static func isContextOverflow(_ error: Error) -> Bool {
        if let llama = error as? LlamaError, case .inputTooLong = llama { return true }
        if let generation = error as? LanguageModelSession.GenerationError,
           case .exceededContextWindowSize = generation { return true }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *),
           let language = error as? LanguageModelError,
           case .contextSizeExceeded = language { return true }
        #endif
        return false
    }

    /// How many tokens the answer may use, given what the prompt already spent and how
    /// long the meeting was (M-13).
    ///
    /// Every provider shares one window between prompt and response, so a transcript that
    /// fills the whole transcript budget has to leave the notes somewhere to go. Without
    /// this, the longest meetings — the ones that most need summarising — are exactly the
    /// ones the runtime rejects. The overhead is counted, not assumed (M-12).
    func outputBudget(promptTokens: Int, overhead: Int, cap: Int) -> Int {
        let remaining = provider.contextTokens
            - promptTokens
            - overhead
            - Self.runtimeHeadroomTokens
        return max(Self.minNotesTokens, min(cap, remaining))
    }

    /// Below this there is no room to write anything worth keeping, and the caller is
    /// better served by the runtime refusing the prompt outright.
    static let minNotesTokens = 256

    /// Groups adjacent fact lists so each group's collapse prompt fits `targetTokens`.
    ///
    /// Greedy and order-preserving: a fact joins the current group while it fits, else
    /// it starts the next one. A single fact larger than the target stands alone rather
    /// than joining nothing.
    static func group<Fact: Sendable>(
        _ facts: [Fact],
        targetTokens: Int,
        count: (Fact) async throws -> Int
    ) async throws -> [[Fact]] {
        var groups: [[Fact]] = []
        var current: [Fact] = []
        var currentTokens = 0
        for fact in facts {
            let tokens = try await count(fact)
            if !current.isEmpty, currentTokens + tokens > targetTokens {
                groups.append(current)
                current = []
                currentTokens = 0
            }
            current.append(fact)
            currentTokens += tokens
        }
        if !current.isEmpty { groups.append(current) }
        return groups
    }

    /// Splits the transcript at segment boundaries into pieces of roughly `targetTokens`.
    ///
    /// Sized by characters against one measured tokens-per-character ratio rather than by
    /// tokenizing each segment: a two-hour meeting is thousands of segments, and thousands
    /// of round trips into the tokenizer to place a chunk boundary is minutes of work to
    /// answer a question that only needs to be roughly right. Chunks are deliberately under
    /// budget, so an estimate that is a few percent low costs a little context, not a
    /// rejected prompt.
    static func chunk(
        _ segments: [TranscriptSegment],
        speakerNames: [String: String],
        targetTokens: Int,
        transcriptCharacters: Int,
        transcriptTokens: Int
    ) -> [String] {
        guard targetTokens > 0, !segments.isEmpty else { return [] }
        let charactersPerToken = max(1.0, Double(transcriptCharacters) / Double(max(1, transcriptTokens)))
        let targetCharacters = Int(Double(targetTokens) * charactersPerToken)

        var chunks: [String] = []
        var current: [TranscriptSegment] = []
        var characters = 0

        for segment in segments {
            let line = [segment].plainText(speakerNames: speakerNames)
            if !current.isEmpty, characters + line.count > targetCharacters {
                chunks.append(current.plainText(speakerNames: speakerNames))
                current = []
                characters = 0
            }
            current.append(segment)
            characters += line.count + 1
        }
        if !current.isEmpty {
            chunks.append(current.plainText(speakerNames: speakerNames))
        }
        return chunks
    }
}
