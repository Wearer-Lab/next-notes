import Foundation

/// One planner pass, as the live eval's report sees it (P1-01). A rejected call and a stop
/// are separate from a round so a report can say why a plan ended without reading prose.
enum PlannerTraceEvent: Sendable {
    case round(index: Int, systemCharacters: Int, userCharacters: Int, maxTokens: Int, raw: String, seconds: Double)
    case rejectedCall(name: String, reason: String)
    case stopped(reason: String)
}

/// Lock-protected one-shot hand-off for a trace event produced off the main actor, where
/// `plannerTraceForTesting` cannot be called. `withBoundedWait` runs its work in a detached
/// task, so the first pass reports through this and the main actor drains it after the await.
final class PlannerTraceBox: @unchecked Sendable {
    let lock = NSLock()
    var event: PlannerTraceEvent?

    func set(_ value: PlannerTraceEvent) {
        lock.lock()
        event = value
        lock.unlock()
    }

    func take() -> PlannerTraceEvent? {
        lock.lock()
        defer { lock.unlock() }
        let value = event
        event = nil
        return value
    }
}

extension Duration {
    var secondsValue: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

/// One step's execution, as `ToolStepRunner` returns it from the executor closure. The
/// classified outcome, plus the class the usage log records when the step failed — P1-04's
/// error class is not derivable from the outcome, because a recoverable failure and an
/// infrastructure failure can both be `other`.
///
/// Its round-level predecessor, `GeneralToolStepError`, is gone: P1-05 moved the round's
/// failures to `PlannerRoundError`, which carries the same three facts as three cases rather
/// than one case with two flags, so a backend cannot report a model-unavailable failure as a
/// plain one by forgetting a boolean.

/// One executed step, as the runner's executor closure returns it.
struct ToolExecution: Sendable {
    let outcome: ToolStepOutcome
    var errorClass: UsageErrorClass?
    var contextReferences: [ActionContextReference]

    init(outcome: ToolStepOutcome, errorClass: UsageErrorClass? = nil,
         contextReferences: [ActionContextReference] = []) {
        self.outcome = outcome
        self.errorClass = errorClass
        self.contextReferences = contextReferences
    }
}

enum QuickTurnResult: Sendable {
    case text(String)
    /// The model was stopped mid-answer. The associated text is what it wrote before the
    /// cut-off — empty when nothing visible was written — and the result switch decides
    /// what the person is told.
    case cutOff(String)
    case failed(String, modelUnavailable: Bool)
}

/// One allowlist for both the first-pass capability roster and the planner.
/// Showing a tool that the next pass cannot execute would be worse than omitting it.
enum RealtimeToolSelection {
    /// Whether a tool's output may carry words the user did not say. Memory and schedule
    /// output is the user's own — except `memory.recall`'s indexed passages, which are
    /// transcripts, conversation replies and routine output.
    static func readsUntrustedOutput(namespace: AgentToolNamespace, output: String) -> Bool {
        switch namespace {
        case .schedule: false
        case .memory: output.contains(KnowledgeRecall.sectionLabel)
        default: true
        }
    }

    /// The two tools whose result parks a capture in `ScreenshotStore` instead of
    /// returning it. After such a step `VisionHandoff` picks the capture up and hands
    /// it to the run's model — with consent, or not at all.
    static let screenshotToolIDs: Set<String> = ["computer.screenshot", "browser.screenshot"]
}

struct AgentModelTurnResult: Sendable {
    var taskOutcome: AgentTaskOutcome? = nil
    let reply: String
    let usedTools: Bool
    var toolResultIDs: [String]? = nil
    var knowledgeAnswer: KnowledgeAnswer? = nil
}

/// What one planned turn produced, beyond the reply. `usedTools` is what `--selftest-agent-
/// answers` and `handle`'s pending-action detection read; `calledToolIDs` is the plan's own
/// account of itself, in finish order, so a caller can say what ran without re-reading the
/// audit log (P1-02).
struct PlannedTurnResult: Sendable {
    var taskOutcome: AgentTaskOutcome? = nil
    let reply: String
    let usedTools: Bool
    let calledToolIDs: [String]
    var knowledgeAnswer: KnowledgeAnswer? = nil
}

/// Process-wide seams for the planner path's self-tests. Computed properties on
/// `RealtimeAgent` (below) read and write these, because Swift cannot add stored
/// properties to a type in an extension.
@MainActor
enum AgentPlannerTestSeams {
    static var fallbackResolver: (() async -> (any LLMProvider)?)?
    static var denyUnattendedApprovals = false
    static var lastRoute: String?
}

extension RealtimeAgent {
    /// Test-only replacement for the one re-resolution a turn performs after the model it
    /// chose cannot run. Nil in production, where `AgentModelRouting` is asked again.
    var plannerFallbackResolverForTesting: (() async -> (any LLMProvider)?)? {
        get { AgentPlannerTestSeams.fallbackResolver }
        set { AgentPlannerTestSeams.fallbackResolver = newValue }
    }

    /// Test-only: the typed-answer harness must never leave an approval card on screen.
    /// When true, a call that needs a person fails visibly instead of waiting on a card
    /// nobody will press.
    var denyUnattendedApprovalsForTesting: Bool {
        get { AgentPlannerTestSeams.denyUnattendedApprovals }
        set { AgentPlannerTestSeams.denyUnattendedApprovals = newValue }
    }

    /// The route of the last model turn: `model-tools` when the plan ran tools,
    /// `model-answer` when the first pass answered. `--selftest-agent-answers` fails the
    /// calendar turn when it was not routed through tools.
    static var lastRouteForTesting: String? {
        get { AgentPlannerTestSeams.lastRoute }
        set { AgentPlannerTestSeams.lastRoute = newValue }
    }
}

/// Streams a plain model answer to TTS while later tokens are still arriving.
/// Tool tags stay silent; a call that appears after prose cancels that prose.
@MainActor
final class AgentToolSpeechTracker {
    let agent: RealtimeAgent
    let turn: Int
    let allowSpeech: Bool
    var firstTokenTrace: LatencyTrace?
    /// Which path this turn's first token came from: `voice` | `text` | `worker`. P2-01 —
    /// before it, a voice turn and a typed turn wrote the same span name for two different
    /// latencies, and nobody could tell which was which from the row.
    let traceSource: String
    var modelNote: String?
    var outputHandle: OutputHandle?
    var sentCharacters = 0
    var outputGeneration = 0
    var workRevision = 0
    var didStreamSpeech = false
    var acceptingResponse = false
    var lastVerifiedResult: (toolID: String, output: String)?

    init(agent: RealtimeAgent, turn: Int, allowSpeech: Bool,
         firstTokenTrace: LatencyTrace? = nil, traceSource: String = "text") {
        self.agent = agent
        self.turn = turn
        self.allowSpeech = allowSpeech
        self.firstTokenTrace = firstTokenTrace
        self.traceSource = traceSource
    }

    func beginResponse() {
        cancel()
        acceptingResponse = true
        outputGeneration = agent.speechGeneration
        workRevision = agent.voiceWork?.revision ?? 0
    }

    var maySpeak: Bool {
        acceptingResponse && agent.isCurrent(turn) && !agent.voiceInputActive
            && outputGeneration == agent.speechGeneration
            && workRevision == (agent.voiceWork?.revision ?? 0)
    }

    func receive(_ snapshot: String) {
        guard acceptingResponse else { return }
        if !snapshot.isEmpty, agent.isCurrent(turn), let trace = firstTokenTrace {
            firstTokenTrace = nil
            trace.end(note: traceNote("model"), source: traceSource)
            VoiceLatencyTimeline.shared.mark(.frontendFirstToken)
        }
        let leading = snapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !leading.isEmpty else { return }
        if leading.hasPrefix("<") || leading.hasPrefix("{") { return }
        if snapshot.contains("<tool_call") || snapshot.contains("<use_tools") {
            cancel()
            return
        }
        // The already-filtered real snapshot reaches the pane on this existing actor
        // hop. No extra model pass, typing timer or history write is introduced.
        agent.presentAnswer(snapshot, turn: turn)
        guard allowSpeech, maySpeak, AgentCaptureController.shared.isSessionActive else { return }
        if !didStreamSpeech {
            agent.beginFirstTTSTrace(for: turn)
            let handle = VoicePlaybackDelivery.shared.beginAnswer(turn: agent.voiceFrontendShadowTurn)
            outputHandle = handle
            agent.retainSpokenOutput(handle.output, owner: turn)
            didStreamSpeech = true
        }
        let delta = String(snapshot.dropFirst(sentCharacters))
        sentCharacters = snapshot.count
        outputHandle?.append(delta)
    }

    func finish(hasToolCalls: Bool) {
        if hasToolCalls {
            cancel()
        } else if didStreamSpeech && maySpeak {
            outputHandle?.finish()
        } else if !maySpeak {
            didStreamSpeech = false
        }
    }

    func cancel() {
        agent.clearPresentedAnswer(turn: turn)
        if didStreamSpeech, agent.isCurrent(turn), outputGeneration == agent.speechGeneration {
            outputHandle?.cancel()
        }
        didStreamSpeech = false
        outputHandle = nil
        sentCharacters = 0
        acceptingResponse = false
    }

    func finishPendingFirstTokenTrace(note: String) {
        firstTokenTrace?.end(note: traceNote(note), source: traceSource)
        firstTokenTrace = nil
    }

    /// Which model this turn's first token came from, appended to the
    /// `agent.transcript_to_first_token` note (P0-20a).
    func noteModel(_ provider: any LLMProvider) {
        modelNote = "provider=\(provider.id.rawValue) model=\(provider.displayModelName)"
        guard allowSpeech else { return }
        // The per-turn usage row needs the same answer and must not keep a second copy of
        // it: this is the one place that knows, so it tells the timeline and the timeline
        // writes the field.
        VoiceLatencyTimeline.shared.noteAnswering(
            provider: ModelPassRecorder.usageProvider(for: provider.id),
            modelID: provider.displayModelName,
            locality: provider.id == .openRouter ? "cloud" : "local")
    }

    func traceNote(_ base: String) -> String {
        guard let modelNote else { return base }
        return base + " " + modelNote
    }

    func recordVerifiedResult(toolID: String, output: String) {
        lastVerifiedResult = (toolID, output)
    }

    /// What to say when the reply itself cannot be spoken.
    ///
    /// P1-10b, H2 V18, and it is a reorder rather than a new policy. This used to prefer
    /// the verified result's summary over the reply, so a turn whose reply was perfectly
    /// speakable — "You have two events: standup at 9 and review at 3." — was replaced
    /// with "I found 2 calendar events…" and the person heard the count instead of the
    /// sentence they were reading. The reply's own speakable clauses are the best answer
    /// available; the result summary is the fallback for a reply that has none; the fixed
    /// line is the last resort. `spokenClauses` already drops clauses it cannot speak, so
    /// the "never read an id, a path or a URL aloud" rule is kept by the same call.
    func spokenFallback(for reply: String) -> String {
        // `spokenForm` is the whole-reply gate and it is what decides whether *this reply*
        // can be spoken at all: a path, a URL, code or a listing is not, however many
        // clauses it has. P1-10b only changes the preference *inside* that answer.
        if !AgentSpeechPolicy.spokenForm(reply).isEmpty, !Self.readsLikeAPath(reply) {
            let clauses = AgentSpeechPolicy.spokenClauses(reply)
            return clauses.isEmpty ? reply : clauses.joined(separator: " ")
        }
        if let lastVerifiedResult,
           let summary = AgentSpeechPolicy.toolResultSummary(
               toolID: lastVerifiedResult.toolID, result: lastVerifiedResult.output
           ) {
            return summary
        }
        return "I have the result, but its details are easier to read in the conversation."
    }

    /// A path is never read aloud, however short the sentence around it is.
    ///
    /// `AgentSpeechPolicy` answers whether a *reply* is speakable, and a one-line reply
    /// about a file passes that on length alone. This function carries a narrower rule than
    /// the general policy — it is only ever the last line of a turn whose reply could not
    /// be spoken — and "never read an id, a path or a URL aloud" has always been one of
    /// them. The path is on the card; spoken, it is "slash Users slash x dot a dot txt".
    static func readsLikeAPath(_ reply: String) -> Bool {
        reply.split(whereSeparator: { $0.isWhitespace }).contains { token in
            let text = String(token)
            guard text.hasPrefix("/") || text.hasPrefix("~/") else {
                return text.range(of: #"/[^/]*\.[A-Za-z0-9]{1,5}$"#,
                                  options: .regularExpression) != nil
            }
            return text.filter { $0 == "/" }.count >= 2
        }
    }
}

/// Result of parking on the missing-CLI card. Voice `handle` and the
/// sidebar `handleLive` path share `waitForACPConfirmation`.
enum ACPHandleWait {
    case continueHandle
    case cancelled
    case finished(AgentTurn)
}

/// Where a "Run locally once" turn goes. P0-08: no route may submit a task
/// with no tool — the answer-only cases either run the tool loop or answer
/// through the on-device model.
enum LocalOnceRoute: Equatable {
    case perform(AgentTurnIntent)
    case answerLocally(String)
    /// The defect the fix removes. Nothing returns this case, and the
    /// red-first self-test keeps naming it: every intent must route away.
    case submitWithoutTool
}

/// Live tool path for `RealtimeAgent`. `handle` already calls `perform`;
/// `finish` / `interrupt` stay in the main file.
///
/// Computer inspect → click (and the other multi-step computer paths) go
/// through `AgentToolLoop.run` with `maxRounds` clamped to 4…8. Calendar,
/// mail and a lone click stay local unless the user named a harness.
extension RealtimeAgent {
    /// Confirmation-aware entry for the Agent sidebar. Same wait as voice
    /// `handle` — a missing ACP CLI parks on [Run once] / [Cancel].
    func handleLive(_ utterance: String, source: AgentUtteranceSource,
                    turnID: UUID? = nil) async -> AgentTurn {
        await handle(utterance, source: source, turnID: turnID)
    }

    /// Voice `handle` parks here when the CLI is missing. Nil-shaped
    /// `.continueHandle` means the turn may run; nothing else starts ACP.
    func waitForACPConfirmation(
        _ choice: AgentHarnessChoice,
        utterance: String,
        source: AgentUtteranceSource
    ) async -> ACPHandleWait {
        let planned = ACPConfirmation.voiceEntryAction(choice)
        guard planned == .awaitConfirmation else { return .continueHandle }
        // `--selftest-realtime` calls `handle` with a named harness and
        // expects a delegated reply. It cannot press the card. ACP confirm
        // tests `voiceEntryAction` + the gate directly instead.
        if AppRuntimeEnvironment.isSelfTestActive { return .continueHandle }

        let outcome = await ACPConfirmationGate.shared.request(choice, utterance: utterance)
        switch ACPConfirmation.entryAction(choice, outcome: outcome) {
        case .runLocalOnce:
            return .finished(await runWithLocalToolsOnce(utterance, source: source))
        case .cancelled, .awaitConfirmation, .runLocal, .startACP:
            return .cancelled
        }
    }

    /// P0-08: "Run locally once" runs the tool loop for a tool request,
    /// answers through the on-device model for an explicit on-device question,
    /// and hands nothing to the local backend without a tool.
    static func localOnceRoute(for intent: AgentTurnIntent, text: String) -> LocalOnceRoute {
        switch intent {
        case .calendar, .mail, .files, .drive, .computer, .toolLoop:
            return .perform(intent)
        case .localModel(let prompt):
            return .answerLocally(prompt)
        case .capabilities, .reply, .delegate, .unknown:
            return .perform(.toolLoop(prompt: text))
        }
    }

    func runWithLocalToolsOnce(_ text: String, source: AgentUtteranceSource) async -> AgentTurn {
        let local = AgentHarnessChoice(
            id: .local,
            source: .explicit,
            available: true,
            fallbackToLocal: false,
            note: ""
        )
        let intent = AgentTurnIntent.resolve(text, choice: local)
        AgentSession.shared.recordUser(text, source: source)
        switch Self.localOnceRoute(for: intent, text: text) {
        case .perform(let routed):
            let reply = await perform(routed)
            AgentSession.shared.recordAssistant(reply, contextKind: routed.contextKind)
            IslandState.shared.showAgentReply(reply)
            return AgentTurn(reply: reply, delegated: false)
        case .answerLocally(let prompt):
            // The on-device answer path records the session row and shows the
            // island reply itself, exactly as `handle`'s `.localModel` does.
            let turn = await answerLocallyOnce(prompt, source: source)
            return AgentTurn(reply: turn.reply, delegated: false)
        case .submitWithoutTool:
            // P0-08: no path produces this route — "Run locally once" must never
            // submit a task with no tool. If it ever were produced, answer on-device
            // rather than hand an empty objective to the task manager.
            let turn = await answerLocallyOnce(text, source: source)
            return AgentTurn(reply: turn.reply, delegated: false)
        }
    }

    func perform(_ intent: AgentTurnIntent) async -> String {
        switch intent {
        case .calendar(let date):
            return await runTool(
                "get_agenda",
                arguments: ["date": date],
                progress: intent.progressTitle
            )
        case .mail(let query):
            return await runTool(
                "search_email",
                arguments: ["query": query],
                progress: intent.progressTitle
            )
        case .files(let query):
            return await runTool(
                "filesystem.search",
                arguments: ["query": query],
                progress: intent.progressTitle
            )
        case .drive(let query):
            return await runTool(
                "find_drive_files",
                arguments: ["query": query],
                progress: intent.progressTitle
            )
        case .computer(let computer):
            return await runGeneralToolLoop(Self.computerUtterance(for: computer))
        case .toolLoop(let prompt):
            return await runGeneralToolLoop(prompt)
        case .capabilities, .reply, .localModel, .delegate, .unknown:
            return Self.unknownReply
        }
    }

    /// The `.computer` case, as words the `.toolLoop` planner can act on. There is no
    /// separate computer round any more: `resolve` never produces this intent, and a
    /// real screen request — inspect, find the control, click — is one model-led plan
    /// over the same computer tools, which the planner already carries.
    static func computerUtterance(for intent: ComputerIntent) -> String {
        switch intent {
        case .inspect: "Inspect the focused window."
        case .activeApp: "What app is frontmost?"
        case .open(let name): "Open \(name)"
        case .click(let query): "Click \(query)"
        case .type(let text): "Type \(text)"
        case .press(let key): "Press \(key)"
        }
    }

    func runTool(
        _ name: String,
        arguments: [String: String],
        progress: String
    ) async -> String {
        IslandState.shared.showAgentWork(title: progress)
        do {
            let result = try await AgentToolExecutor.run(
                name,
                arguments: arguments,
                policy: .fromSettings(),
                // P1-17: the person's setting, not a constant. `runTool` also gained
                // `promptIfNeeded` below, because a read that has to ask and cannot raise a card
                // is a read that is simply refused.
                autoApproveReads: readsRunWithoutAsking,
                promptIfNeeded: !denyUnattendedApprovalsForTesting
            )
            return result.summary
        } catch {
            // P1-10b step 7: the classification is P1-04's one table and the sentence is
            // P1-10's one renderer, so a direct turn's failure reads exactly like a planned
            // turn's. `error.localizedDescription` was a raw `NSError` sentence, ids and
            // all, and it was the whole reply on this path.
            Log.agent.info("direct tool failed: \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return AgentReplyRenderer.render(
                ToolErrorClassifier.classify(
                    error, tool: AgentToolRegistry.shared.tool(named: name)
                ).turnOutcome(),
                voice: false)
        }
    }

    /// Normal Agent turns use model-led tool planning. A model suggestion is never
    /// permission: every call still passes through AgentToolExecutor, which presents
    /// the exact write/click/send to the user and verifies the resulting state.
    func runGeneralToolLoop(
        _ prompt: String,
        speech: AgentToolSpeechTracker? = nil,
        voice: Bool = false
    ) async -> String {
        await runModelTurn(prompt, speech: speech, voice: voice).reply
    }

    func runModelTurn(
        _ prompt: String,
        speech: AgentToolSpeechTracker? = nil,
        voice: Bool = false
    ) async -> AgentModelTurnResult {
        let owner = currentGeneration
        let work = voice ? voiceWork : nil
        // "Controlling your Mac" can be pointed at Codex, which drives the screen through
        // its own helper app. Asked before a model is chosen, because a hand-off that
        // succeeds needs no model here at all.
        var handoffNote: String?
        if localModelProviderForTesting == nil {
            switch await CodexComputerUse.route(prompt) {
            case .done(let reply):
                Self.lastRouteForTesting = "computer-handoff"
                return AgentModelTurnResult(reply: reply, usedTools: true)
            case .fellBack(let note):
                handoffNote = note
            case nil:
                break
            }
        }
        // P1-02: a typed turn makes no header pass. The planner answers directly when no
        // tool is needed (its own rules allow that) and emits the call on its first round
        // when one is, so the second model round trip is gone. The voice branch below is
        // unchanged: production voice is answered by the coordinator, and P3-01 moves the
        // remaining self-test callers onto it.
        if !voice {
            beginWork(title: "Thinking…")
            let planned = await runPlannedTurn(prompt, speech: speech, voice: false)
            Self.lastRouteForTesting = planned.knowledgeAnswer != nil ? "knowledge-answer"
                : planned.usedTools ? "model-tools" : "model-answer"
            // P1-10b: the note goes through the renderer, so the 09-22 shape — Codex's own
            // `ERROR:` and a chatgpt.com url prepended to a typed answer — cannot reach a
            // person. P1-12 already made this note a plain sentence; the renderer keeps it
            // and replaces it only if it is ever a raw error again.
            let reply = handoffNote.map {
                AgentReplyRenderer.render(
                    .handedOffFellBack(note: $0, then: .answer(planned.reply)), voice: false)
            } ?? planned.reply
            return AgentModelTurnResult(taskOutcome: planned.taskOutcome, reply: reply, usedTools: planned.usedTools,
                                        toolResultIDs: planned.calledToolIDs, knowledgeAnswer: planned.knowledgeAnswer)
        }
        let provider: any LLMProvider
        if let testingProvider = localModelProviderForTesting {
            provider = testingProvider
        } else if let selected = await AgentModelRouting.provider(for: prompt, voice: voice) {
            provider = selected
        } else {
            Self.lastRouteForTesting = "no-model"
            publishAnsweringModel(nil)
            return AgentModelTurnResult(reply: Self.noModelReply, usedTools: false)
        }
        // P0-03: the pane names the model that actually answers this turn, not the role's
        // stored choice. Published right after the single resolution; the fallback below
        // republishes if it switches.
        publishAnsweringModel(provider)
        // The knowledge graph reaches a cloud planner only with its own consent.
        let result = await KnowledgeGraphScope.$reader.withValue(provider.id) {
            await runModelTurn(prompt, speech: speech, voice: voice, owner: owner, work: work, provider: provider)
        }
        Self.lastRouteForTesting = result.usedTools ? "model-tools" : "model-answer"
        guard let handoffNote else { return result }
        // The person picked Codex for this. They are told once, in one sentence, why the
        // answer came from here instead — never silently, and never in Codex's own words.
        return AgentModelTurnResult(
            reply: AgentReplyRenderer.render(
                .handedOffFellBack(note: handoffNote, then: .answer(result.reply)), voice: voice),
            usedTools: result.usedTools
        )
    }

}
