import Foundation

/// What one agent pass is allowed to do.
///
/// A value rather than a read of `Settings` inside the actor: the self-test runs the agent
/// with every side effect switched off, and a policy that could only come from the user's
/// defaults would have made that impossible to express.
struct AgentPolicy: Sendable {
    /// Run read tools without asking and feed their answers back for another round. False
    /// means nothing is executed at all — the pass is pure planning.
    var autoRunReadTools = false
    /// The most consequential class of tool the model is even told exists.
    var allowedRisk = AgentRisk.send
    /// How many times the model may look something up before it has to decide. Two is one
    /// lookup and one decision; more than that on a 4B model is a loop.
    var maxRounds = 2

    /// What the app does after a meeting, with the user's own switches applied.
    @MainActor
    static func fromSettings() -> AgentPolicy {
        AgentPolicy(
            autoRunReadTools: Settings.shared.agentAutoRunReadTools,
            allowedRisk: .send,
            maxRounds: 2
        )
    }

    /// Mid-meeting: never looks anything up. A read that takes four seconds while the
    /// conversation moves on is a proposal about the wrong minute.
    static let live = AgentPolicy(autoRunReadTools: false, allowedRisk: .send, maxRounds: 1)
    /// `--selftest-agent`: plans, executes nothing.
    static let dryRun = AgentPolicy(autoRunReadTools: false, allowedRisk: .send, maxRounds: 1)
}

/// The usage rows one planning pass leaves for its caller (P0-20b).
///
/// `MeetingAgent` writes a row for every round as the round ends — except the pass's
/// **final** one. That row carries `reconciledOut`, which is only known after
/// `AgentService` folds the model's proposals against the extractor's candidates, so the
/// final round's recorder is adopted here unfinished and the caller adds what it knows and
/// finishes it. A caller that returns early still leaves the row written through `defer`;
/// a pass that failed before any round adopted nothing and has already written its own row.
final class MeetingUsageLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var finalRecorder: ModelPassRecorder?
    private var counts: [String: Int] = [:]

    /// Takes the pass's final round. Only ever called once per pass, and only on success.
    func adopt(_ recorder: ModelPassRecorder) {
        lock.withLock { finalRecorder = recorder }
    }

    /// Counts the caller learned after the pass returned.
    func noteCounts(_ counts: [String: Int]) {
        lock.withLock { self.counts.merge(counts) { _, new in new } }
    }

    /// Writes the final row once. Idempotent, so a `defer` and an explicit call are safe
    /// together.
    func finish(reason: String = "stop") {
        let (recorder, counts) = lock.withLock { (finalRecorder, self.counts) }
        recorder?.noteCounts(counts)
        recorder?.finish(reason: reason)
    }
}

/// Reads a meeting and proposes what to do about it.
///
/// An actor because one generation holds a multi-gigabyte model and two passes racing each
/// other would load it twice — the same reason `NotesService` funnels every summary through
/// one place. It proposes and never performs: everything it returns is a question for a
/// person, and `WorkspaceToolRunner` is the only thing that runs a write.
///
/// The exception is a read tool under `autoRunReadTools`, which is executed here and fed
/// back into the next round. That is the one place the agent touches Workspace by itself,
/// and it is confined to tools that cannot change anything.
actor MeetingAgent {
    static let shared = MeetingAgent()
    private let accountTagForTesting: (@Sendable () async -> String?)?
    init(accountTagForTesting: (@Sendable () async -> String?)? = nil) {
        self.accountTagForTesting = accountTagForTesting
    }
    private func currentAccountTag() async -> String? {
        if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-meeting-agent-evidence",
           let accountTagForTesting { return await accountTagForTesting() }
        return await GoogleSource.accountTag()
    }

    /// Room for three tool calls with a body in one of them.
    private static let maxOutputTokens = 900
    /// Held back for the parts of the prompt nothing measures: the user message's own
    /// header — title, date, attendees, the "Notes:" and "Transcript:" labels — and the chat
    /// template the provider wraps around all of it. Everything else in the fixed cost is
    /// counted rather than guessed.
    private static let headroomTokens = 256
    /// Room kept for what a read tool answers, on the passes that may run one. A round that
    /// goes and looks something up appends to a prompt that was already sized, so the space
    /// is taken out of the transcript's budget before the first round rather than after it.
    private static let lookupTokens = 512
    /// Below this there is no meeting left to read, only its last few sentences, and a
    /// proposal made from that is a guess. Better to say the window is too small.
    static let minimumTranscriptTokens = 500
    /// The share of what is left that the notes may take. The transcript is where a
    /// follow-up is actually asked for; the notes are a summary of it, and on Apple's 4K
    /// window the two cannot both have everything.
    private static let notesShare = 3
    /// The known context's share — half the notes', because it is background for resolving a
    /// name rather than the request itself. A brief is capped at 2,400 characters, so on any
    /// window that is not Apple's this cut never fires.
    private static let briefShare = 6
    /// Notes are six short sections; anything past this is a transcript with headings on
    /// it, and tokenizing it in full to then throw most of it away costs seconds.
    private static let maxNotesCharacters = 8_000

    /// Measured fixed cost for this exact reader and immutable system prompt.
    /// This is fitting metadata, never model health or authority to run an action.
    struct FitReport: Sendable, Equatable {
        let window: Int
        let systemTokens: Int
        let outputTokens: Int
        let headroom: Int
        let lookups: Int
        let reserved: Int
        let budget: Int
        let toolCount: Int
        var fits: Bool { budget >= MeetingAgent.minimumTranscriptTokens }
    }

    /// The existing system-count operation, exposed for the diagnostic fit probe.
    func fitReport(
        tools: [AgentTool], system: String, window: Int, policy: AgentPolicy, provider: any LLMProvider
    ) async throws -> FitReport {
        let rendered = tools.isEmpty ? system : system + "\n\n" + AgentPrompts.toolBlock(tools: tools)
        let systemTokens = try await provider.countTokens(rendered)
        let lookups = policy.autoRunReadTools && policy.maxRounds > 1 ? Self.lookupTokens : 0
        let reserved = systemTokens + Self.maxOutputTokens + Self.headroomTokens + lookups
        return FitReport(window: window, systemTokens: systemTokens, outputTokens: Self.maxOutputTokens,
                         headroom: Self.headroomTokens, lookups: lookups, reserved: reserved,
                         budget: window - reserved, toolCount: tools.count)
    }

    /// Plans the follow-ups for a meeting that has finished.
    ///
    /// - Parameter brief: the rendered known-context block from
    ///   `MeetingNotesBrief.promptBlock`, when the notes pass assembled one. Background the
    ///   model may use to resolve a person or a project; the transcript quote rule below
    ///   still decides what may be proposed, and a write's argument values have to survive
    ///   `argumentsGroundedInTranscript` — the brief never supplies one.
    /// - Parameter toolsOverride: the advertised tool list. `nil` — every production
    ///   caller — derives it from the policy exactly as before. The usage self-test passes
    ///   `[]` so a `contextTooSmall` failure can be pinned without reaching the main-actor
    ///   tool gate (P0-20b).
    /// - Parameter usage: where the pass's final usage row is handed back (P0-20b). `nil`
    ///   writes it before this call returns, which is what the self-tests and
    ///   `--selftest-agent` want; `AgentService` passes its own ledger so it can add
    ///   `reconciledOut` to the row once the proposals have been reconciled.
    func proposals(
        for meeting: Meeting,
        segments: [TranscriptSegment],
        notes: String?,
        brief: String? = nil,
        context: MeetingContext? = nil,
        provider: any LLMProvider,
        policy: AgentPolicy,
        toolsOverride: [AgentTool]? = nil,
        usage: MeetingUsageLedger? = nil,
        report: (@Sendable (FitReport) -> Void)? = nil
    ) async throws -> [AgentProposal] {
        let transcript = segments.plainText(speakerNames: meeting.speakerNames)
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.emptyTranscript
        }
        let tools: [AgentTool]
        if let toolsOverride {
            tools = toolsOverride
        } else {
            tools = await advertisedTools(policy: policy, provider: provider, includeKnowledge: true)
        }
        let window = await AgentAnswerBudget.readerContextTokens(for: provider)
        let system = AgentPrompts.system(contextTokens: window)
        let anchors = MeetingTranscriptWindows.anchors(in: segments, context: context, meetingID: meeting.id)
        let ledger = usage ?? MeetingUsageLedger()
        // A failed fit writes its own row before throwing; `MeetingAgent` owns that row
        // because reserved and budget are only knowable inside the fitting.
        let fitted = try await fit(
            brief: brief,
            notes: notes.map { String($0.prefix(Self.maxNotesCharacters)) },
            transcript: transcript,
            segments: segments, anchors: anchors, speakerNames: meeting.speakerNames,
            system: system, window: window,
            provider: provider,
            tools: tools,
            policy: policy,
            feature: .meetingProposals,
            pass: "round",
            meetingID: meeting.id,
            report: report
        )
        let planned = try await plan(
            meeting: meeting,
            provider: provider,
            policy: policy,
            tools: tools,
            system: system,
            source: .review,
            transcript: fitted.transcript,
            reserved: fitted.reserved,
            budget: fitted.budget,
            ledger: ledger
        ) { results in
            AgentPrompts.review(
                meeting: meeting,
                notes: fitted.notes,
                transcript: fitted.transcript,
                brief: fitted.brief,
                results: results
            )
        }
        // A caller that passed a ledger finishes the row itself, after reconciling.
        if usage == nil { ledger.finish(reason: "stop") }
        return planned
    }

    /// Plans from the last minutes of a meeting that is still running.
    ///
    /// `usage` works as in `proposals(for:…)`: `AgentService` holds the ledger so the
    /// `meeting.live` row can carry what the reconciler dropped.
    func liveProposals(
        for meeting: Meeting,
        recent: [TranscriptSegment],
        provider: any LLMProvider,
        policy: AgentPolicy = .live,
        usage: MeetingUsageLedger? = nil
    ) async throws -> [AgentProposal] {
        let excerpt = recent.plainText(speakerNames: meeting.speakerNames)
        guard !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.emptyTranscript
        }
        // Fitted like the review pass, and for the same reason: the excerpt is normally two
        // minutes of speech, but a pass that had to wait for the previous one carries every
        // minute since, and the tool schemas take most of Apple's window before it starts.
        // No knowledge tools here: this pass never looks anything up (one round), and a read
        // proposed on its last round would be a card about the library, not about the call.
        let tools = await advertisedTools(policy: policy, provider: provider, includeKnowledge: false)
        let window = await AgentAnswerBudget.readerContextTokens(for: provider)
        let system = AgentPrompts.system(contextTokens: window)
        let ledger = usage ?? MeetingUsageLedger()
        let fitted = try await fit(
            brief: nil,
            notes: nil,
            transcript: excerpt,
            system: system, window: window,
            provider: provider,
            tools: tools,
            policy: policy,
            feature: .meetingLive,
            pass: "live",
            meetingID: meeting.id
        )
        let planned = try await plan(
            meeting: meeting,
            provider: provider,
            policy: policy,
            tools: tools,
            system: system,
            source: .live,
            transcript: fitted.transcript,
            reserved: fitted.reserved,
            budget: fitted.budget,
            ledger: ledger
        ) { _ in
            AgentPrompts.live(meeting: meeting, recent: fitted.transcript)
        }
        if usage == nil { ledger.finish(reason: "stop") }
        return planned
    }

    /// The tools a pass may name: the Workspace catalogue the policy allows, plus the
    /// knowledge index's read tools when they exist for the Agent and this reader may see
    /// the graph. The same list goes into the prompt and into validation, so a model can
    /// never be refused a tool it was shown, or shown one it may not call.
    private func advertisedTools(
        policy: AgentPolicy,
        provider: any LLMProvider,
        includeKnowledge: Bool
    ) async -> [AgentTool] {
        var tools = WorkspaceTools.tools(upTo: policy.allowedRisk).map(AgentTool.workspace)
        guard includeKnowledge else { return tools }
        let access = await MainActor.run {
            (
                available: KnowledgeToolGate.isAvailable,
                graphOn: KnowledgeIndexer.shared.settings.graphEnabled,
                consent: KnowledgeIndexer.shared.settings.graphCloudConsent
            )
        }
        tools += KnowledgeToolCatalogue.available(
            indexAvailable: access.available,
            graphOn: access.graphOn,
            mayReadGraph: KnowledgeGraphScope.mayRead(reader: provider.id, cloudConsent: access.consent)
        )
        return tools
    }

    // MARK: - The loop

    /// One planning pass: generate, run whatever read tools were asked for, generate again.
    ///
    /// The results of a read are appended to the *user* message of the next round rather
    /// than sent as a tool-role turn. Both providers here take one system and one user
    /// message — Apple's `LanguageModelSession` has no tool-result role this app can fill
    /// from outside — so a transcript of the conversation so far is the honest way to say
    /// what has already been looked up.
    private func plan(
        meeting: Meeting,
        provider: any LLMProvider,
        policy: AgentPolicy,
        tools: [AgentTool],
        system: String,
        source: AgentProposalSource,
        transcript: String,
        reserved: Int,
        budget: Int,
        ledger: MeetingUsageLedger,
        user: @Sendable ([String]) -> String
    ) async throws -> [AgentProposal] {
        // One lookup table, from the list the model was shown: a tool it was never advertised
        // is not a lookup, whatever its name claims.
        let catalogue = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var results: [String] = []
        let feature: UsageFeature
        let pass: String
        switch source {
        case .review:
            feature = .meetingProposals
            pass = "round"
        case .live:
            feature = .meetingLive
            pass = "live"
        }
        let limits = max(1, policy.maxRounds)

        for round in 0..<limits {
            try Task.checkCancellation()
            // P0-20b: one row per round. The last round's is left for the caller, because
            // `reconciledOut` is only known after it reconciles the proposals; a failed
            // round finishes its own row before the error is rethrown.
            let recorder = ModelPassRecorder(
                feature: feature,
                pass: pass,
                provider: provider,
                round: round + 1,
                ids: UsageCorrelation(meetingID: meeting.id),
                requestedRole: .agent
            )
            recorder.noteCounts(["reserved": reserved, "budget": budget])
            let completion: LLMCompletion
            do {
                completion = try await ModelPassRecorder.$current.withValue(recorder) {
                    try await provider.complete(
                        system: system,
                        user: user(results),
                        maxTokens: Self.maxOutputTokens,
                        tools: tools
                    )
                }
            } catch {
                recorder.fail(error)
                recorder.finish(reason: error is CancellationError ? "cancelled" : "error")
                throw error
            }
            // Frozen here: after the round, read tool calls may take seconds, and the row's
            // `totalMs` is the model pass alone.
            recorder.noteModelEnd()
            recorder.report(
                promptTokens: nil,
                cachedTokens: nil,
                completionTokens: completion.generatedTokens,
                reasoningTokens: nil,
                finishReason: nil,
                estimated: provider.id == .appleFoundation
            )
            let calls = AgentToolCallParser.calls(in: completion.text)
            recorder.proposed(calls.map(\.name))
            Log.agent.info("""
                agent round \(round + 1, privacy: .public): \
                \(calls.count, privacy: .public) call(s) in \
                \(completion.generatedTokens, privacy: .public) token(s)
                """)
            guard !calls.isEmpty else {
                recorder.noteCounts(["proposed": 0, "accepted": 0])
                ledger.adopt(recorder)
                return []
            }

            let isLastRound = round == limits - 1
            let lookups = calls.filter { catalogue[$0.name]?.risk == .read }
            let actions = calls.filter { catalogue[$0.name]?.risk != .read }

            // A round that only wants to look things up is answered by looking them up —
            // but only while there is a round left to use the answers in. On the last round
            // a read is a proposal like any other, and the user can approve it.
            if actions.isEmpty, !lookups.isEmpty, policy.autoRunReadTools, !isLastRound {
                recorder.finish(reason: "stop")
                // The reader binding is what lets `expand_node` decide for itself whether
                // this model may see the graph; without it an unknown reader counts as cloud.
                results.append(contentsOf: await KnowledgeGraphScope.$reader.withValue(provider.id) {
                    await run(lookups, for: meeting)
                })
                results = try await trimmed(results, provider: provider)
                continue
            }
            let planned = proposals(
                from: calls, tools: tools, meeting: meeting, policy: policy,
                source: source, transcript: transcript,
                // P1-19: read once per pass, not once per proposal. The CLI caches it anyway,
                // and a nil here is the honest answer when the profile read could not be made.
                accountTag: await currentAccountTag()
            )
            recorder.noteCounts(["proposed": calls.count, "accepted": planned.count])
            ledger.adopt(recorder)
            return planned
        }
        return []
    }

    /// What one lookup's answer may cost the next round. A knowledge search returns passages
    /// with ids; `trimmed` drops whole answers, but one oversized answer would otherwise ride
    /// into a prompt that was sized before it existed.
    private static let maxLookupCharacters = 1_200

    /// Runs read tools and collects what they said, failures included: "that search found
    /// nothing" is information the next round needs as much as a list of hits.
    private func run(_ calls: [AgentToolCall], for meeting: Meeting) async -> [String] {
        var results: [String] = []
        for call in calls {
            let proposal = AgentProposal(
                meetingID: meeting.id,
                tool: call.name,
                arguments: call.arguments,
                rationale: call.rationale
            )
            do {
                let result = try await AgentToolExecutor.run(proposal, policy: .fromSettings())
                results.append(AgentPrompts.toolResult(
                    name: call.name,
                    output: Self.capped(result.summary)
                ))
            } catch {
                results.append(AgentPrompts.toolResult(
                    name: call.name,
                    output: "failed — \(error.localizedDescription)"
                ))
            }
        }
        return results
    }

    private static func capped(_ text: String) -> String {
        guard text.count > maxLookupCharacters else { return text }
        return String(text.prefix(maxLookupCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Turns calls into proposals, dropping the ones nobody could approve.
    ///
    /// Three things are refused here rather than in the UI: a tool this build doesn't have,
    /// a class of tool the policy didn't allow — a model can name a tool it was never shown
    /// — and a call missing an argument the tool needs, which would fail the moment it was
    /// approved. Duplicates go too: a model asked for follow-ups often proposes the same
    /// email twice with different wording.
    /// The moment a proposal's card names, read off the tool's own first date parameter.
    ///
    /// P1-19. The catalogue declares which parameters are dates (`WorkspaceTool.Parameter.Kind.date`),
    /// so this asks the tool rather than hard-coding "start" — a second tool with a time in it
    /// gets the same treatment for free, and a tool with none gets nil, which is not a refusal.
    static func startsAt(in tool: AgentTool, arguments: [String: String]) -> Date? {
        guard let name = tool.parameters.first(where: { $0.kind == .date })?.name else { return nil }
        guard let value = arguments[name] else { return nil }
        return WorkspaceToolRunner.date(fromArgument: value)
    }

    private func proposals(
        from calls: [AgentToolCall],
        tools: [AgentTool],
        meeting: Meeting,
        policy: AgentPolicy,
        source: AgentProposalSource,
        transcript: String,
        accountTag: String?
    ) -> [AgentProposal] {
        var seen: Set<String> = []
        var proposals: [AgentProposal] = []

        for call in calls {
            guard let tool = tools.first(where: { $0.name == call.name }) else {
                Log.agent.error("model proposed an unknown tool \(call.name, privacy: .public)")
                continue
            }
            guard tool.risk <= policy.allowedRisk else {
                Log.agent.error("model proposed \(call.name, privacy: .public), which isn't allowed")
                continue
            }
            let missing = tool.parameters.filter { parameter in
                parameter.isRequired
                    && (call.arguments[parameter.name]?
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }
            guard missing.isEmpty else {
                Log.agent.error("""
                    \(call.name, privacy: .public) was proposed without \
                    \(missing.map(\.name).joined(separator: ", "), privacy: .public)
                    """)
                continue
            }
            var evidence = call.evidence
            if tool.risk > .read {
                guard let quote = call.evidence,
                      let matched = MeetingEvidenceMatcher.match(quote: quote, in: transcript) else {
                    Log.agent.info("Rejected ungrounded meeting proposal: \(call.name, privacy: .public)")
                    continue
                }
                evidence = matched
            }
            // The quote says the meeting asked for the action; this says the values in the
            // call came from the meeting too. The brief is in the prompt so the model can
            // tell what a sentence means, and without this a recipient or a document id
            // that lives only there reaches the card as though the transcript had it.
            let arguments = tool.risk > .read
                ? Self.argumentsGroundedInTranscript(call.arguments, tool: tool, transcript: transcript)
                : call.arguments

            let fingerprint = "\(tool.name)|\(arguments.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "|"))"
            guard seen.insert(fingerprint).inserted else { continue }

            proposals.append(AgentProposal(
                meetingID: meeting.id,
                tool: tool.name,
                arguments: arguments,
                rationale: call.rationale.isEmpty ? tool.description : call.rationale,
                source: source,
                evidence: evidence,
                // P1-19: the world this card was prepared against. The account tag is nil when
                // the profile read could not be made, and the card then skips the account check
                // rather than guessing — an invented tag would refuse every approval on a
                // machine whose read failed. `startsAt` comes from the tool's own first date
                // argument, through the runner's parser.
                accountTag: accountTag,
                startsAt: Self.startsAt(in: tool, arguments: arguments)
            ))
            if proposals.count == AgentPrompts.maxProposals { break }
        }
        return proposals
    }

    /// Normalizing whitespace and case accommodates ASR line wrapping while still
    /// requiring the model to point to words that actually appeared in the transcript.
    static func isTranscriptEvidence(_ quote: String, in transcript: String) -> Bool {
        MeetingEvidenceMatcher.match(quote: quote, in: transcript) != nil
    }

    /// The argument half of the transcript rule.
    ///
    /// `isTranscriptEvidence` above decides whether the meeting asked for the action. This
    /// decides whether the values in the call came from the meeting too. A value the
    /// transcript cannot support is dropped rather than proposed, so the card asks for it —
    /// a memory, a graph node, a past meeting or a file name never answers in the meeting's
    /// place — and the shapes come along because a grounded word that is not an address is
    /// still not a recipient.
    static func argumentsGroundedInTranscript(
        _ arguments: [String: String],
        tool: AgentTool,
        transcript: String
    ) -> [String: String] {
        FunctionCallGrounding.groundedArguments(
            arguments,
            tool: FunctionCallCatalogue.descriptor(for: tool),
            source: transcript
        )
    }

    // MARK: - Fitting

    /// The notes and the transcript, each cut to what is actually left of the window.
    ///
    /// The fixed cost is measured rather than reserved: the system message is the rules plus
    /// a JSON schema for every tool the policy allows, which is thousands of characters and
    /// grows every time the catalogue does. A constant here is a prompt that fits the meeting
    /// it was tested on and overflows the next one.
    ///
    /// Both halves are cut, not only the transcript. Apple's 4K window minus eleven schemas
    /// and a 900-token answer leaves about as much room as the notes alone used to take, and
    /// a pass that threw rather than trimmed would mean the second provider could never
    /// review a meeting at all. The transcript gets what the notes don't, because it is where
    /// a follow-up is actually asked for.
    ///
    /// The known context is the first thing cut and the last thing that matters: it is
    /// background for resolving a name, and a pass that has to choose between it and the
    /// words that asked for the follow-up keeps the words.
    ///
    /// No extra model pass: transcript-only windows preserve already-located asks before
    /// spending the remaining room on the tail. Without anchors the existing tail cut stays.
    private func fit(
        brief: String?,
        notes: String?,
        transcript: String,
        segments: [TranscriptSegment] = [], anchors: [TimeInterval] = [],
        speakerNames: [String: String] = [:],
        system: String, window: Int,
        provider: any LLMProvider,
        tools: [AgentTool],
        policy: AgentPolicy,
        feature: UsageFeature,
        pass: String,
        meetingID: UUID,
        report: (@Sendable (FitReport) -> Void)? = nil
    ) async throws -> (brief: String?, notes: String?, transcript: String, reserved: Int, budget: Int) {
        let measured = try await fitReport(tools: tools, system: system, window: window,
                                          policy: policy, provider: provider)
        report?(measured)
        let reserved = measured.reserved
        var budget = measured.budget
        guard budget >= Self.minimumTranscriptTokens else {
            // The pass never reached a model, and that still needs a row: this is the
            // failure that used to be visible only as an in-memory `problems[id]` (P0-20b).
            recordUnfitContext(
                feature: feature,
                pass: pass,
                provider: provider,
                meetingID: meetingID,
                reserved: reserved,
                budget: budget
            )
            throw AgentError.contextTooSmall
        }

        var fittedBrief: String?
        if let brief, !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cut = try await cut(
                brief,
                to: budget / Self.briefShare,
                provider: provider,
                keepingTail: false
            )
            fittedBrief = cut.text.isEmpty ? nil : cut.text
            budget -= cut.tokens
        }
        var fittedNotes: String?
        if let notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cut = try await cut(
                notes,
                to: budget / Self.notesShare,
                provider: provider,
                keepingTail: false
            )
            fittedNotes = cut.text
            budget -= cut.tokens
        }
        let transcriptTokens = try await provider.countTokens(transcript)
        let fittedTranscript: String
        if transcriptTokens <= budget {
            fittedTranscript = transcript
        } else {
            let charactersPerToken = Double(transcript.count) / Double(max(transcriptTokens, 1))
            let characters = max(0, Int(Double(max(budget, 0)) * charactersPerToken))
            fittedTranscript = anchors.isEmpty
                ? String(transcript.suffix(characters))
                : MeetingTranscriptWindows.build(segments: segments, anchors: anchors,
                    speakerNames: speakerNames, budgetCharacters: characters)
        }
        return (fittedBrief, fittedNotes, fittedTranscript, reserved, budget)
    }

    /// One `meeting.proposals` / `meeting.live` row for a pass whose window could not hold
    /// the meeting once the tool schemas were counted (P0-20b). Counts only; the error
    /// class is what makes the six silent meetings on this Mac answerable.
    private func recordUnfitContext(
        feature: UsageFeature,
        pass: String,
        provider: any LLMProvider,
        meetingID: UUID,
        reserved: Int,
        budget: Int
    ) {
        let recorder = ModelPassRecorder(
            feature: feature,
            pass: pass,
            provider: provider,
            ids: UsageCorrelation(meetingID: meetingID),
            requestedRole: .agent
        )
        recorder.noteCounts(["reserved": reserved, "budget": budget])
        recorder.fail(AgentError.contextTooSmall)
        recorder.finish(reason: "error")
    }

    /// One piece of text, cut to a token budget and measured on the way.
    ///
    /// The ratio is measured on the text itself rather than assumed — the same trick the
    /// notes generator uses to size a chunk, and accurate to a few percent on prose. Which
    /// end survives is the caller's decision: the last of a transcript is where a request
    /// is made, and the first of a set of notes is where the decisions are.
    private func cut(
        _ text: String,
        to budget: Int,
        provider: any LLMProvider,
        keepingTail: Bool
    ) async throws -> (text: String, tokens: Int) {
        let tokens = try await provider.countTokens(text)
        guard tokens > budget else { return (text, tokens) }
        guard budget > 0 else { return ("", 0) }
        let charactersPerToken = Double(text.count) / Double(max(tokens, 1))
        let characters = max(0, Int(Double(budget) * charactersPerToken))
        return (keepingTail ? String(text.suffix(characters)) : String(text.prefix(characters)), budget)
    }

    /// The read tools' answers, cut to the room `fit` held back for them.
    ///
    /// Whole answers are dropped rather than one long answer truncated: half a search result
    /// reads as a complete one that found nothing, which is the sentence the next round would
    /// act on.
    private func trimmed(_ results: [String], provider: any LLMProvider) async throws -> [String] {
        var results = results
        while results.count > 1,
              try await provider.countTokens(results.joined(separator: "\n")) > Self.lookupTokens {
            results.removeLast()
        }
        return results
    }
}
