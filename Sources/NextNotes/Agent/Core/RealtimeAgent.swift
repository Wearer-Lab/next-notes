import Foundation
import Observation

enum AgentUtteranceSource: String, Sendable {
    case voice
    case text
    case meeting
    /// A turn that arrived over the paired iMessage self-channel (IM-11). A third
    /// case, never the voice branch: every voice gate in `handle` reads
    /// `source == .voice`, so a remote turn is answered by text and never spoken
    /// aloud on the Mac.
    case iMessage
}

struct AgentTurn: Sendable {
    var reply: String
    var delegated: Bool
}

/// Persistent conversational agent. Ordinary turns use the selected model to
/// answer or choose a tool; explicit coding-harness requests are delegated.
@MainActor
@Observable
final class RealtimeAgent {
    static let shared = RealtimeAgent()

    enum Limits {
        /// Workspace and file reads. A second path used to add 50 s of model time
        /// on top of this; that is gone.
        static let tool: Duration = .seconds(20)
        static let localModel: Duration = .seconds(90)
        static let captureFinish: Duration = .seconds(8)
        /// A local model cold load took 18.1 s in the September 14 recording, before
        /// its first token. Give an open voice session time to finish loading.
        static let modelWarm: Duration = .seconds(18)
        static let modelCold: Duration = .seconds(45)
    }

    static let bargeInReply = "Still listening."
    static let unknownReply = "I couldn't complete that request."
    var lastReply = ""
    var isThinking = false
    var progressTitle = "Thinking…"
    /// A real model snapshot for the current typed turn. It is presentation only: it
    /// never enters saved history or model context until `finish` commits the answer.
    var respondingMessage: AgentSession.Message?

    func presentAnswer(_ snapshot: String, turn: Int) {
        guard isCurrent(turn), isThinking, currentTurnSource == .text,
              !isVoiceWorker, !typedReplySuppressed,
              !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        respondingMessage = AgentSession.Message(
            id: currentTurnID, role: "assistant", text: snapshot,
            at: respondingMessage?.at ?? Date(), source: "text")
    }

    func clearPresentedAnswer(turn: Int) {
        guard isCurrent(turn) else { return }
        respondingMessage = nil
    }
    var harnessLine = ""
    /// Which model answered the most recent turn, so the pane can say it.
    ///
    /// Published at every resolution point — the initial resolution and the one in-turn
    /// fallback — from the provider that actually resolved, never from the role's stored
    /// choice, so a fallback names what answered rather than what was picked. Nil until a
    /// turn answers, cleared when a turn finds nothing that can run.
    struct AnsweringModel: Equatable, Sendable {
        let id: LLMProviderID
        let name: String
    }

    var answeringModel: AnsweringModel?

    /// One id per `handle` (P0-20a). Every model pass of one user turn writes its usage row
    /// with this id, which is what joins the first answer to the planner rounds that
    /// followed it.
    var currentTurnID = UUID()

    /// P1-17: whether a read the Agent plans runs without asking.
    ///
    /// It used to be hard-coded `true` in three places on the tool loop, which meant the
    /// setting said one thing and did another: "Look things up without asking" is what Settings
    /// calls it, and switching it off changed nothing for a typed or voice turn. The one place
    /// it *did* bite was the wrong one -- `KnowledgeToolGate` hid the knowledge tools rather
    /// than asking about the read, so somebody who wanted to approve reads lost meeting search
    /// outright instead of getting a card. **The default stays true**; the setting is what it
    /// says it is.
    ///
    /// The override is honoured only under the harness, because `Settings` writes
    /// `UserDefaults.standard` and a self-test must never move the owner's saved choice.
    var readApprovalOverrideForTesting: Bool?
    /// An explicitly supplied fixture manager exercises real task submission.
    /// Uninjected harness turns retain their existing no-dispatch behavior.
    @ObservationIgnored var taskManagerForTesting: AgentTaskManager?
    var readsRunWithoutAsking: Bool {
        if AppRuntimeEnvironment.isSelfTestActive, let override = readApprovalOverrideForTesting { return override }
        return Settings.shared.agentAutoRunReadTools
    }

    /// Records the model a turn will answer with. `nil` clears it: no model answered, so
    /// the pane must not keep naming the previous turn's model beside this turn's reply.
    func publishAnsweringModel(_ provider: (any LLMProvider)?) {
        answeringModel = provider.map { AnsweringModel(id: $0.id, name: $0.displayModelName) }
    }

    /// Same job as `DictationController.session`: a late tool must not write over a
    /// turn the user already stopped or barged in on.
    var generation = 0
    var currentGeneration: Int { generation }
    var currentTurnSource: AgentUtteranceSource = .text
    let isVoiceWorker: Bool
    var voiceWork: VoiceConversationWork?
    /// An offer or a confirmation question this conversation is waiting on (P1-02). Typed
    /// turns only; the voice coordinator has its own `PendingIntent` until P1-07. The
    /// session id is part of the action, so a cleared or rotated conversation drops it with
    /// no extra hook — `AgentSession.endSession` assigns a new `sessionID`.
    var typedPending: PendingAction?
    /// P1-24: the one place outside `handle` that may arm the typed slot, and it is a named
    /// method rather than a widened setter — a caller that has just run a read the person did
    /// not get is saying something specific about *this* conversation, and a general
    /// `setTypedPending` would be an invitation to arm it from anywhere.
    func armTypedPending(_ action: PendingAction?) { typedPending = action }
    var voiceInputActive = false
    /// Output has its own lifetime: yielding speech must not invalidate work.
    var speechGeneration = 0
    var spokenOutput: (owner: Int, id: OutputID)?
    func retainSpokenOutput(_ output: OutputID, owner: Int) {
        guard isCurrent(owner) else { return }
        spokenOutput = (owner, output)
    }
    var voiceFrontendShadowIdentity: (owner: Int, turn: TurnID)?
    var voiceFrontendShadowTurn: TurnID? {
        guard let identity = voiceFrontendShadowIdentity, isCurrent(identity.owner) else { return nil }
        return identity.turn
    }

    func userSpeechStarted() {
        guard !voiceInputActive else { return }
        voiceInputActive = true
        VoiceConversationCoordinator.shared.speechStarted()
        speechGeneration += 1
        let wasSpeaking = RealtimeAudioSession.shared.isSpeaking || AgentSpeechSynthesizer.shared.isSpeaking
        VoicePlaybackDelivery.shared.noteUserBargeIn()
        RealtimeAudioSession.shared.noteUserSpeech()
        if wasSpeaking, let seconds = RealtimeAudioSession.shared.lastBargeInStopSeconds {
            LatencyTrace.record(.agentBargeInToTTSStopped, seconds: seconds)
        }
        finishFirstTTSTrace(note: "yielded")
    }

    func userSpeechEnded() {
        let wasActive = voiceInputActive
        voiceInputActive = false
        if wasActive { VoiceConversationCoordinator.shared.speechEnded() }
    }

    func discardVoiceInput() {
        let interruptedResponse = voiceInputActive
        voiceInputActive = false
        VoiceConversationCoordinator.shared.discardInput()
        if interruptedResponse { waitForVoiceContinuation() }
    }

    /// The foreground conversation may not overtake unfinished user speech.
    /// Background planning/reads skip this wait; effects use the final risk gate.
    /// Session close/cancellation breaks the wait; the audio/VAD lane never awaits it.
    func waitForVoiceInput() async {
        if isVoiceWorker {
            await VoiceConversationCoordinator.shared.waitForInputResolution()
            return
        }
        while voiceInputActive && AgentCaptureController.shared.isSessionActive && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// P0-07: an effect may commit only once the latest input has been classified.
    /// Reads and planning continue through user speech; reads return `true` at once. A
    /// voice worker asks the coordinator's write-time gate; the shared (typed) agent
    /// keeps the round barrier it has always had.
    func mayCommitEffect(risk: AgentRisk) async -> Bool {
        if risk <= .read { return true }
        if isTypedWorker, let work = voiceWork, let bridge = typedTaskBridge {
            await work.waitForTypedInput()
            return !Task.isCancelled && bridge.ownsTypedEffect(work: work, worker: self)
        }
        if isVoiceWorker {
            return await VoiceConversationCoordinator.shared.mayCommitEffect(work: voiceWork, revision: voiceWork?.revision)
        }
        await waitForVoiceInput()
        return true
    }

    /// A value of the existing execution context captures this actual planned
    /// step's caller. Ordinary tool facts keep their original callback ownership.
    func typedPermissionContext(_ context: TaskJournalContext?, owner: Int,
        revisionIsCurrent: @escaping @MainActor @Sendable () -> Bool) -> TaskJournalContext? {
        guard isTypedWorker, let context, let work = voiceWork, let bridge = typedTaskBridge else { return context }
        let record: @MainActor @Sendable (TaskJournalEventDraft) -> Bool = { [weak self, weak work, weak bridge] event in
            if [.permissionRequested, .permissionApproved, .permissionDenied].contains(event.kind) {
                guard let self, let work, let bridge, self.isCurrent(owner), revisionIsCurrent(),
                      bridge.retainsTypedOperation(work: work, worker: self) else { return false }
            }
            return context.record(event)
        }
        var scoped = TaskJournalContext(taskID: context.taskID, attempt: context.attempt, record: record,
            isStillValid: context.isStillValid, capturePermission: context.capturePermission,
            consumePermissionApproval: context.consumePermissionApproval,
            restoredOrigin: context.restoredOrigin, restoredPermission: context.restoredPermission,
            restoredArguments: context.restoredArguments, receiptStore: context.receiptStore,
            leaseOwner: context.leaseOwner, observeACPSession: context.observeACPSession,
            observeToolInvocation: context.observeToolInvocation)
        if let capture = context.capturePermission {
            scoped.capturePermission = { [weak self, weak work, weak bridge] request, origin, review in
                guard let self, let work, let bridge, self.isCurrent(owner), revisionIsCurrent(),
                      bridge.retainsTypedOperation(work: work, worker: self) else { return false }
                return capture(request, origin, review)
            }
        }
        return scoped
    }

    /// The model answer owns a child task so barge-in cancels llama / provider work even
    /// while the VAD task remains free to endpoint the next utterance.
    /// Non-owning route to the SAME Manager slot. Manual workers retain bounded waits.
    weak var voiceTaskBridge: TaskBridge?
    var requiresVoiceChildJoin: Bool {
        if isTypedWorker, let work = voiceWork, let bridge = typedTaskBridge {
            return bridge.retainsTypedOperation(work: work, worker: self)
        }
        guard isVoiceWorker, let work = voiceWork, let bridge = voiceTaskBridge else { return false }
        return bridge.hasRetainedVoiceOperation(work: work, worker: self)
    }

    weak var typedTaskBridge: TaskBridge?
    var isTypedWorker = false
    var typedPresentation: (@MainActor () -> Void)?
    var typedInputAlreadyRecorded = false
    var typedReplySuppressed = false
    func stopTypedReplyOutput() {
        guard isTypedWorker else { return }
        typedReplySuppressed = true
        respondingMessage = nil
    }
    var typedTaskOutcome: AgentTaskOutcome?
    var typedTaskBridgeForTesting: TaskBridge?
    init(typedWorker: VoiceConversationWork) {
        isVoiceWorker = false; isTypedWorker = true; voiceWork = typedWorker
    }
    func finishTypedControl(_ reply: String, userWords: String) -> AgentTurn {
        // Same addressed typed history/memory/output producer, without cancelling
        // any Manager Task or borrowing the voice capture's current session.
        currentTurnSource = .text; generation += 1; respondingMessage = nil
        AgentSession.shared.recordUser(userWords, source: .text)
        if Settings.shared.agentMemoryEnabled { rememberExplicit(userWords) }
        return conclude(generation, reply, route: "typed-work-control", speak: false)
    }
    func runTypedWorkerTurn(_ work: VoiceConversationWork, recordInput: Bool) async -> AgentTurn {
        voiceWork = work; typedTaskOutcome = nil; typedInputAlreadyRecorded = !recordInput
        typedReplySuppressed = false
        return await handle(work.userWords ?? work.original, source: .text)
    }
    func runRecoveredTypedReadTurn(_ work: VoiceConversationWork, recordInput: Bool,
                                   completedReads: [ActionReceipt]) async -> AgentTurn {
        voiceWork = work; typedTaskOutcome = nil; typedInputAlreadyRecorded = !recordInput
        typedReplySuppressed = false; currentTurnID = UUID(); currentTurnSource = .text
        generation += 1
        let mine = generation
        if recordInput { AgentSession.shared.recordUser("Continue reading: " + work.original, source: .text) }
        beginWork(title: "Reading")
        let planned = await runPlannedTurn(work.prompt, voice: false, allowFallback: false,
            maxRisk: .read, completedReadReceipts: completedReads)
        typedTaskOutcome = planned.taskOutcome
        guard isCurrent(mine) else { return AgentTurn(reply: lastReply, delegated: false) }
        return conclude(mine, planned.reply, route: "recovered-read", contextKind: planned.usedTools ? "tools" : nil, speak: false)
    }
    func publishTypedResult(primaryCommitted: Bool, diagnostic: String?) {
        let show = typedPresentation; typedPresentation = nil
        if primaryCommitted { show?() }
        else { finish(diagnostic ?? "The work finished, but I couldn't save its result.", speak: false) }
    }
    func makeTypedWorker(_ work: VoiceConversationWork) -> RealtimeAgent {
        let worker = RealtimeAgent(typedWorker: work)
        worker.localModelProviderForTesting = localModelProviderForTesting
        worker.knowledgeContextForTesting = knowledgeContextForTesting
        worker.budgetForTesting = budgetForTesting; worker.coldForTesting = coldForTesting
        worker.maxCallsForTesting = maxCallsForTesting; worker.answerDepthForTesting = answerDepthForTesting
        worker.fileRetrievalForTesting = fileRetrievalForTesting
        worker.plannerTraceForTesting = plannerTraceForTesting
        worker.rememberExplicit = rememberExplicit
        worker.taskManagerForTesting = taskManagerForTesting
        worker.typedPending = typedPending; typedPending = nil
        return worker
    }
    var localModelTask: Task<AgentTurn, Never>?
    /// Open from the first reply token until the speech backing reports actual
    /// utterance start. The turn id keeps a late delegate callback from an
    /// interrupted utterance from closing a newer reply's span.
    var pendingFirstTTSTrace: LatencyTrace?
    var pendingFirstTTSTurn: Int?
    /// Injectable only for the production-routing self-test. Normal turns always resolve
    /// the configured local provider and never use this seam.
    var localModelProviderForTesting: (any LLMProvider)?
    /// Saves only statements in this turn's committed, addressed user input.
    var rememberExplicit: @MainActor (String) -> Void = {
        AgentSession.shared.rememberExplicitStatement($0)
    }
    /// The ask diagnostic supplies its actual isolated index; normal turns use the shared index.
    @ObservationIgnored var knowledgeContextForTesting: KnowledgeToolContext?
    var localModelLimitForTesting: Duration?
    /// P1-06: the self-test seam for the whole budget, which is three numbers and not one.
    /// Nil in production, where `ToolLoopBudget.forTurn` answers from the turn itself.
    var budgetForTesting: ToolLoopBudget?
    /// Forces the cold-load allowance on or off where a self-test needs it. Nil in
    /// production, where the answer is whether the app's own model is resident.
    var coldForTesting: Bool?
    /// Raises the tool-call cap so a self-test can make *rounds* run out before calls do.
    /// Nil in production, where the cap comes from the responsiveness setting.
    var maxCallsForTesting: Int?
    /// Only the production-route tool-loop self-test overrides the persona depth. A
    /// self-test must never write `agentResponsiveness` into the user's defaults.
    var answerDepthForTesting: AgentResponsiveness?
    /// The file index the direct "find / open <name>" shortcut reads. Nil in production.
    var fileRetrievalForTesting: (any FileRetrieving)?
    /// Receives one event per planner round and per rejected call. Nil in production.
    var plannerTraceForTesting: (@MainActor (PlannerTraceEvent) -> Void)?
    /// Synchronous test hook at the existing local grounding boundary. Nil normally and
    /// invoked only by the dedicated C04 result-context diagnostic; no refresh is skipped.
    var beforeMemoryGroundingForTesting: (@MainActor () -> Void)?
    /// Replaces the pending action a typed turn would otherwise have to earn. Nil in
    /// production; a self-test that drives `handle` reaches the same block without one.
    func setTypedPendingForTesting(_ action: PendingAction?) { typedPending = action }

    init() { isVoiceWorker = false }

    init(voiceWorker: VoiceConversationWork) {
        isVoiceWorker = true
        voiceWork = voiceWorker
    }

    func runVoiceObjective() async -> String {
        let outcome = await runVoiceObjectiveOutcome()
        return outcome.result ?? outcome.failure ?? ""
    }

    func runVoiceObjectiveOutcome() async -> AgentTaskOutcome {
        guard let voiceWork else { return .failed("The work item is unavailable.") }
        currentTurnID = UUID()
        if voiceWork.followUps.isEmpty, KnowledgeAskRouting.isLibraryQuestion(voiceWork.original),
           KnowledgeToolGate.isAvailable, let answer = await answerFromKnowledge(voiceWork.original) {
            return .voiceReply(answer)
        }
        let planned = await runPlannedTurn(voiceWork.prompt, voice: true)
        return planned.taskOutcome ?? .voiceReply(planned.reply)
    }

    /// `KnowledgeAsker` on the voice model, or nil to fall back to the tool planner.
    func answerFromKnowledge(
        _ question: String, provider suppliedProvider: (any LLMProvider)? = nil,
        context suppliedContext: KnowledgeToolContext? = nil,
        receive: (@MainActor (KnowledgeAnswer) -> Void)? = nil,
        emit: (KnowledgeAskEvent) -> Void = { _ in }
    ) async -> String? {
        guard let context = suppliedContext ?? KnowledgeIndexer.shared.toolContext else { return nil }
        let provider: any LLMProvider
        if let suppliedProvider { provider = suppliedProvider }
        else if let resolved = await LLMProviders.resolve(preferring: .appLLM) { provider = resolved }
        else { return nil }
        let owner = currentGeneration
        let readerWindow = await AgentAnswerBudget.readerContextTokens(for: provider)
        let asker = KnowledgeAsker(context: context,
            model: ProviderKnowledgeAnswerModel(provider: provider, contextTokens: readerWindow),
            contextTokens: readerWindow)
        do {
            let answer = try await KnowledgeGraphScope.$reader.withValue(provider.id) {
                try await ModelPassRecorder.$correlation.withValue(
                    UsageCorrelation(turnID: currentTurnID,
                                     conversationID: AgentSession.shared.sessionID)
                ) {
                    try await asker.run(question, emit: emit)
                }
            }
            guard isCurrent(owner) else { return "I stopped looking." }
            AgentAuditLog.shared.record(kind: .reply, title: "Answered from the knowledge index",
                                        detail: "\(answer.rounds) rounds · cites " + answer.citations.map(\.marker)
                                            .joined(separator: ", "))
            receive?(answer)
            return answer.spokenText
        } catch is CancellationError {
            return "I stopped looking."
        } catch {
            Log.agent.error("knowledge ask failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Typed-only fast path after the ordinary turn resolved its one answering provider.
    /// A person who asks to approve reads keeps the existing planner/Gate path.
    func typedKnowledgeAnswer(_ question: String, provider: any LLMProvider) async -> KnowledgeAnswer? {
        guard currentTurnSource == .text, readsRunWithoutAsking,
              KnowledgeAskRouting.isLibraryQuestion(question), KnowledgeToolGate.isAvailable,
              !AgentDirectIntent.hasInstructionBeyondLibraryLookup(question) else { return nil }
        let context = AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-ask"
            ? knowledgeContextForTesting : nil
        var answer: KnowledgeAnswer?
        let owner = currentGeneration
        _ = await answerFromKnowledge(question, provider: provider, context: context,
                                      receive: { answer = $0 }, emit: { event in
            guard self.isCurrent(owner) else { return }
            switch event {
            case .searching: self.progressTitle = "Looking in your library…"
            case .generating: self.progressTitle = "Answering…"
            case .answering(let snapshot):
                self.presentAnswer(AgentReplyRenderer.scrub(
                    KnowledgeAnswerParser.stripMarkers(snapshot), outcome: nil), turn: owner)
            case .retrieved, .files, .finished: break
            }
        })
        return answer
    }

    func cancelVoiceObjective() { voiceWork?.releaseTypedInput(); generation += 1 }

    func beginVoiceFrontend(voiceTurn: TurnID? = nil) -> Int {
        generation += 1
        voiceFrontendShadowIdentity = voiceTurn.map { (generation, $0) }
        currentTurnSource = .voice
        beginWork(title: "Listening and thinking…")
        return generation
    }

    func finishVoiceFrontend(_ text: String, turn: Int, streamed: Bool) -> AgentTurn {
        let result = conclude(turn, Self.voiceSafeReply(text), route: "on-device-frontend", speak: !streamed)
        if voiceFrontendShadowIdentity?.owner == turn { voiceFrontendShadowIdentity = nil }
        return result
    }

    /// A model-owned side-talk decision has no assistant row, reply or audio.
    func finishVoiceUnaddressed(turn: Int) -> AgentTurn {
        guard isCurrent(turn) else { return AgentTurn(reply: "", delegated: false) }
        isThinking = false; progressTitle = ""
        finishFirstTTSTrace(note: "not_addressed")
        if voiceFrontendShadowIdentity?.owner == turn { voiceFrontendShadowIdentity = nil }
        if AgentCaptureController.shared.isSessionActive {
            ActivationController.shared.markListening()
            IslandState.shared.showAgentListening(transcript: "", level: 0)
        }
        return AgentTurn(reply: "", delegated: false)
    }

    /// The single voice-boundary scrub (P0-7, rewritten by P1-10b).
    ///
    /// It used to be a renderer as well: any reply containing "quota", "rate limit",
    /// "not downloaded" or `429` was replaced wholesale with a usage-limit or a
    /// download-notice sentence, on every voice reply. That made "What's a sales quota?"
    /// and "that file is not downloaded yet" come back as an error, and on the streamed
    /// path the rewritten sentence was what `conclude` recorded — so the next turn learned
    /// a limit had been hit. Those sentences now live in `AgentReplyRenderer.render`, keyed
    /// on the *outcome*, and are reachable only when a provider or a hand-off actually
    /// failed.
    ///
    /// What is left is the scrub: registry ids, "step n/m" and raw tool markup, and
    /// nothing else. An answer's own words are never touched.
    static func voiceSafeReply(_ text: String) -> String {
        AgentReplyRenderer.scrub(text, outcome: nil)
    }

    /// A hesitation has no answer to record or speak. Background work has its
    /// own owners; clear only this conversational turn's busy presentation.
    func waitForVoiceContinuation() {
        guard currentTurnSource == .voice, !isVoiceWorker else { return }
        isThinking = false
        progressTitle = ""
    }

    func handle(_ utterance: String, source: AgentUtteranceSource,
                turnID: UUID? = nil, turn: TurnID? = nil) async -> AgentTurn {
        if source == .voice {
            if AppRuntimeEnvironment.isSelfTestActive, VoiceConversationCoordinator.shared.streamForTesting == nil,
               !VoiceRealModelSelfTests.isRunning {
                print("VOICE_LEGACY_PATH_REACHED: \(String(utterance.prefix(60)))")
                SelfTest.failed = true
                return AgentTurn(reply: "", delegated: false)
            }
            return await VoiceConversationCoordinator.shared.handle(utterance, turn: turn)
        }
        // One turn id per handled utterance (P0-20a): the answer pass and every planner
        // round it leads to share it.
        currentTurnID = turnID ?? UUID()
        // P1-23: a new request starts with the Mac. A pause from the previous turn must not
        // refuse this turn's first computer action — someone typing a new question is not asking
        // the agent to resume a plan they paused.
        HumanInputWatch.resetForNewTurn()
        finishFirstTTSTrace(note: "superseded")
        let text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            let reply = "I didn’t catch that."
            finish(reply)
            return AgentTurn(reply: reply, delegated: false)
        }

        if source == .text, self === RealtimeAgent.shared, !isTypedWorker,
           !AppRuntimeEnvironment.isSelfTestActive || typedTaskBridgeForTesting != nil {
            let choice = AgentHarnessRouter.shared.choose(for: text)
            if case .toolLoop = AgentTurnIntent.resolve(text, choice: choice,
                hasConversationContext: AgentSession.shared.hasPriorAssistantTurn) {
                let bridge = AppRuntimeEnvironment.isSelfTestActive ? typedTaskBridgeForTesting : TaskBridge.shared
                if let bridge { return await bridge.runTypedObjective(text, agent: self) }
                if AppRuntimeEnvironment.isSelfTestActive { return AgentTurn(reply: "The typed test has no isolated task owner.", delegated: false) }
            }
        }
        generation += 1
        let mine = generation
        currentTurnSource = source
        respondingMessage = nil
        Log.agent.info("realtime · heard \(text, privacy: .public)")
        // Utterance arrives already transcribed; clock transcript → first reply text.
        let replyTrace = LatencyTrace.start(.agentTranscriptToFirstToken)

        let choice = AgentHarnessRouter.shared.choose(for: text)
        switch await waitForACPConfirmation(choice, utterance: text, source: source) {
        case .continueHandle:
            break
        case .cancelled:
            guard isCurrent(mine) else {
                replyTrace.end(note: "superseded")
                return AgentTurn(reply: lastReply, delegated: false)
            }
            if !isTypedWorker || !typedInputAlreadyRecorded { AgentSession.shared.recordUser(text, source: source) }
            replyTrace.end(note: "acp-cancel")
            return conclude(mine, "Cancelled.", route: "acp-cancel")
        case .finished(let turn):
            // `runWithLocalToolsOnce` already wrote the session + island card.
            // Voice still needs lastReply, capture note and TTS — without a
            // second `recordAssistant` from `finish`.
            guard isCurrent(mine) else {
                replyTrace.end(note: "superseded")
                return AgentTurn(reply: lastReply, delegated: false)
            }
            replyTrace.end(note: "acp-once")
            lastReply = turn.reply
            isThinking = false
            progressTitle = ""
            Log.agent.info("realtime · acp-once")
            AgentAuditLog.shared.record(kind: .reply, title: turn.reply)
            AgentCaptureController.shared.noteAssistantReply(turn.reply)
            if source == .voice && AgentCaptureController.shared.isSessionActive {
                speakWithFirstAudioTrace(turn.reply, turn: mine)
                ActivationController.shared.markListening()
                IslandState.shared.showAgentListening(transcript: "", level: 0)
            }
            return turn
        }

        if source == .voice, AgentSession.shared.isRecentDuplicateVoiceTurn(text) {
            replyTrace.end(note: "duplicate-voice")
            Log.agent.info("realtime · suppressed duplicate voice turn")
            AgentAuditLog.shared.record(
                kind: .request, title: String(text.prefix(300)), detail: "duplicate voice suppressed"
            )
            return AgentTurn(reply: lastReply, delegated: false)
        }
        AgentAuditLog.shared.record(kind: .request, title: String(text.prefix(300)), detail: source.rawValue)
        if !isTypedWorker || !typedInputAlreadyRecorded { AgentSession.shared.recordUser(text, source: source) }
        if source == .text, (!isTypedWorker || !typedInputAlreadyRecorded), isCurrent(mine), !Task.isCancelled, Settings.shared.agentMemoryEnabled {
            rememberExplicit(text)
        }
        // P1-02: a "yes" carries the action. Resolved before `AgentTurnIntent`, because the
        // synthesized prompt is a request, not an acknowledgement. The session row keeps the
        // literal "yes" — what the person said is what the conversation shows.
        var effectiveText = text
        var pendingOriginal = text
        if source == .text, let pending = typedPending {
            typedPending = nil
            if pending.isFresh(), pending.sessionID == AgentSession.shared.sessionID {
                if PendingAction.isConfirmation(text) {
                    effectiveText = pending.confirmedPrompt(acknowledgment: text)
                    // The request a new offer is measured against is the original one, not
                    // the prompt this turn was built from.
                    pendingOriginal = pending.requestText
                    AgentAuditLog.shared.record(
                        kind: .request, title: pending.requestText,
                        detail: "pending_ack → plan (typed; heard: \(String(text.prefix(80))))")
                } else if PendingAction.isNegative(text) {
                    replyTrace.end(note: "pending-declined")
                    return conclude(mine, "Okay, I won't.", route: "pending-declined")
                }
            }
        }
        let intent = AgentTurnIntent.resolve(
            effectiveText, choice: choice,
            hasConversationContext: AgentSession.shared.hasPriorAssistantTurn
        )

        switch intent {
        case .capabilities:
            replyTrace.end(note: "capabilities")
            // P1-03: the answer is the manifest's, so "what can you do" and the tools the
            // planner is given can never disagree. No hard-coded feature list survives here.
            return conclude(mine, AgentCapabilityManifest.current().capabilitiesAnswer(voice: false),
                            route: "capabilities")
        case .reply(let answer):
            replyTrace.end(note: "context")
            return conclude(mine, answer, route: "context")
        case .localModel(let prompt):
            // P1-08: this is a plan, not an answer. The on-device route is the same planner
            // as any other turn, on the app's own model, with read tools only — so "ask the
            // local model what's on my calendar" can reach get_agenda, and a write, a click
            // or a send is not in the schema to be asked for.
            beginWork(title: intent.progressTitle)
            let work = source == .voice ? VoiceConversationWork(prompt) : nil
            voiceWork = work
            defer { if voiceWork === work { voiceWork = nil } }
            let task = Task { @MainActor [weak self] in
                guard let self else { return AgentTurn(reply: "", delegated: false) }
                repeat {
                    await self.waitForVoiceInput()
                    let revision = work?.revision ?? 0
                    let turn = await self.runOnDevicePlan(
                        work?.prompt ?? prompt, generation: mine, source: source,
                        replyTrace: replyTrace)
                    if !self.isCurrent(mine) || revision == (work?.revision ?? 0) { return turn }
                } while self.isCurrent(mine)
                return AgentTurn(reply: self.lastReply, delegated: false)
            }
            localModelTask = task
            let turn = await withBoundedWait(localModelLimitForTesting ?? Limits.localModel) {
                await task.value
            }
            if generation == mine { localModelTask = nil }
            if let turn { return turn }
            task.cancel()
            guard isCurrent(mine) else {
                return AgentTurn(reply: lastReply, delegated: false)
            }
            // Invalidate the suspended producer before changing the visible reply.
            // It may still unwind after a blocking model load returns.
            generation += 1
            RealtimeAudioSession.shared.noteUserSpeech()
            let reply = "The model took too long, so I stopped waiting."
            finish(reply)
            return AgentTurn(reply: reply, delegated: false)
        case .unknown:
            replyTrace.end(note: "unknown")
            return conclude(mine, Self.clarificationReply(for: text), route: "unknown")
        case .delegate:
            applyHarness(choice)
            replyTrace.end(note: "task")
            let submission = delegate(text, source: source, choice: choice)
            return conclude(
                mine,
                submission.reply,
                delegated: submission.delegated,
                route: "task"
            )
        case .toolLoop:
            // A typed turn makes exactly one model call: the planner, which answers
            // directly when no tool is needed. A voice turn still gets the header pass,
            // because production voice is answered by the coordinator, not here.
            beginWork(title: "Thinking…")
            let speech = AgentToolSpeechTracker(
                agent: self, turn: mine, allowSpeech: source == .voice,
                firstTokenTrace: replyTrace, traceSource: isVoiceWorker ? "worker" : "text"
            )
            let work = source == .voice ? VoiceConversationWork(text) : (isTypedWorker ? voiceWork : nil)
            voiceWork = work
            defer { if voiceWork === work { voiceWork = nil } }
            let result = await runModelTurn(work?.prompt ?? effectiveText, speech: speech, voice: source == .voice)
            if isTypedWorker { typedTaskOutcome = result.taskOutcome }
            let reply = result.reply
            speech.finishPendingFirstTokenTrace(note: isCurrent(mine) ? "no-token" : "superseded")
            guard isCurrent(mine) else {
                return AgentTurn(reply: lastReply, delegated: false)
            }
            if source == .text {
                typedPending = PendingAction.detect(
                    reply: result.reply, request: pendingOriginal,
                    allowedIDs: AgentCapabilityManifest.current().allowedIDs,
                    origin: result.usedTools ? .typedQuestion : .typedOffer,
                    sessionID: AgentSession.shared.sessionID)
            }
            let speakable = !AgentSpeechPolicy.spokenClauses(reply).isEmpty
            // A model may still return a listing despite the voice instruction.
            // The verified tool output gives us a truthful, immediate fallback.
            if source == .voice && !speakable { speech.cancel() }
            return conclude(
                mine, reply, route: result.usedTools ? "model-tools" : "model-answer",
                spokenReply: source == .voice && !speakable
                    ? speech.spokenFallback(for: reply) : nil,
                contextKind: result.usedTools ? "tools" : nil,
                speak: !speech.didStreamSpeech || !speakable,
                knowledgeAnswer: result.knowledgeAnswer, toolResultIDs: result.toolResultIDs
            )
        case .calendar, .mail, .files, .drive, .computer:
            beginWork(title: intent.progressTitle)
            let toolTrace = LatencyTrace.start(.agentToolCallToResult)
            // P1-06 step 11: the cloud branch here was dead. `intent` is
            // `.calendar`/`.mail`/`.files`/`.drive`/`.computer` inside this case and can
            // never be `.toolLoop`, so `Limits.cloudTool` was unreachable — and a dead
            // deadline is a second answer to "how long may this take", which is the thing
            // P1-06 exists to remove. The planner's own budget is `ToolLoopBudget`.
            let boxed = await withBoundedWait(Limits.tool) {
                await RealtimeAgent.shared.perform(intent)
            }
            toolTrace.end(note: boxed == nil ? "timeout" : intent.progressTitle)
            if !isCurrent(mine) {
                // Superseded — do not leave an open transcript→token span.
                replyTrace.end(note: "superseded")
                return AgentTurn(reply: lastReply, delegated: false)
            }
            if let reply = boxed {
                replyTrace.end(note: "tool")
                return conclude(mine, reply, route: "tool",
                                spokenReply: Self.spokenSummary(for: intent, result: reply),
                                contextKind: intent.contextKind)
            }
            Log.agent.error("realtime · tool timed out")
            replyTrace.end(note: "timeout")
            return conclude(
                mine,
                "That took too long, so I stopped waiting. Ask again, or ask “what can you do”.",
                route: "timeout"
            )
        }
    }

    /// Island Stop when there is no open session: cancel and leave a visible line.
    func cancel() {
        if !isTypedWorker, !isVoiceWorker,
           AgentTaskManager.sharedIfLoaded?.cancelNewestTypedObjective(sessionID: AgentSession.shared.sessionID) == true {
            RealtimeAudioSession.shared.noteUserSpeech(); return
        }
        if localModelProviderForTesting == nil && !isVoiceWorker {
            VoiceConversationCoordinator.shared.closeSession()
        }
        guard isThinking || ActivationController.shared.mode == .agentWorking else { return }
        RealtimeAudioSession.shared.noteUserSpeech()
        finishFirstTTSTrace(note: "cancelled")
        generation += 1
        respondingMessage = nil
        voiceWork = nil
        voiceInputActive = false
        speechGeneration += 1
        localModelTask?.cancel()
        localModelTask = nil
        if localModelProviderForTesting != nil || currentTurnSource != .voice {
            PermissionGate.shared.cancelPending()
        }
        Log.agent.info("realtime · stopped")
        // A capture session that already ended (Done, or the idle endpoint) must
        // not gain a spoken "Stopped." row. It becomes the conversation's last
        // assistant turn, and the next answer imitates it — the 2026-09-22
        // session that ended this way answered "can you hear me" with a request
        // to repeat. `endSession` has already put its own line on the island, so
        // leave the feed and the conversation alone.
        guard AgentCaptureController.shared.isSessionActive else {
            isThinking = false
            progressTitle = ""
            ActivationController.shared.finishAgent()
            return
        }
        finish("Stopped.")
    }

    /// Explicit interruption/supersession of work (Stop or another input owner).
    /// Ordinary microphone speech uses userSpeechStarted and preserves work.
    func interrupt() {
        RealtimeAudioSession.shared.noteUserSpeech()
        finishFirstTTSTrace(note: "barge-in")
        if let seconds = RealtimeAudioSession.shared.lastBargeInStopSeconds {
            LatencyTrace.record(.agentBargeInToTTSStopped, seconds: seconds)
        }
        guard isThinking else { return }
        generation += 1
        respondingMessage = nil
        voiceWork = nil
        voiceInputActive = false
        speechGeneration += 1
        localModelTask?.cancel()
        localModelTask = nil
        if localModelProviderForTesting != nil || currentTurnSource != .voice {
            PermissionGate.shared.cancelPending()
        }
        Log.agent.info("realtime · barge-in")
        isThinking = false
        progressTitle = ""
        ActivationController.shared.markListening()
        IslandState.shared.showAgentListening(
            transcript: AgentCaptureController.shared.transcript, level: AgentCaptureController.shared.level
        )
    }

    static func clarificationReply(for text: String) -> String {
        "I heard “\(String(text.prefix(90)))”. Could you rephrase what you want me to do?"
    }

    func applyHarness(_ choice: AgentHarnessChoice) {
        harnessLine = choice.usingLine
        progressTitle = choice.usingLine
        IslandState.shared.showAgentWork(title: choice.usingLine)
    }

    func delegate(
        _ text: String,
        source: AgentUtteranceSource,
        choice: AgentHarnessChoice
    ) -> AgentTurn {
        let intent = AgentHarnessRouter.intent(for: text)
        let backend = choice.backend
        let manager = AppRuntimeEnvironment.isSelfTestActive ? taskManagerForTesting : AgentTaskManager.shared
        if let manager {
            let task = manager.submit(
                objective: text,
                contextReferences: AgentContext.current.references,
                meetingID: MeetingContextStore.shared.current?.meetingID,
                backend: backend,
                acpCLI: choice.acpCLI,
                source: source.rawValue,
                origin: source == .text ? .typed : nil, userWords: text
            )
            guard task.status != .failed else {
                return AgentTurn(reply: task.failure ?? "I couldn’t start that background task.", delegated: false)
            }
            AgentAuditLog.shared.record(kind: .task, title: task.objective, taskID: task.id)
        }
        AgentHarnessRouter.shared.record(choice, snippet: text, intent: intent)
        var reply = "I’ll work on that in the background. \(choice.usingLine)."
        if !choice.note.isEmpty {
            reply = choice.note + " " + reply
        }
        return AgentTurn(reply: reply, delegated: true)
    }

    /// The Agent pane's existing submission boundary. The returned Task is the
    /// caller it already launched, not a second worker registry or owner.
    func submitTypedMessage(_ text: String, onInterrupted: () -> Void = {},
        onReturn: (@MainActor @Sendable (AgentTurn) -> Void)? = nil) -> Task<AgentTurn, Never> {
        ACPConfirmationGate.shared.cancel()
        RealtimeAudioSession.shared.noteUserSpeech()
        if AppRuntimeEnvironment.isSelfTestActive { typedTaskBridgeForTesting?.stopTypedReplyOutput() }
        else { AgentTaskManager.sharedIfLoaded?.stopTypedReplyOutput(sessionID: AgentSession.shared.sessionID) }
        return Task { @MainActor in
            let turn = await self.handleLive(text, source: .text)
            onReturn?(turn); return turn
        }
    }

    func beginWork(title: String) {
        isThinking = true
        progressTitle = title.isEmpty ? "Working…" : title
        // The existing tool activity producer reports admitted step progress to
        // the same Bridge. Planning alone creates no extra save or progress step.
        if isVoiceWorker && IslandOwnership.sessionOwnsIsland { return }
        guard IslandOwnership.mayWrite("RealtimeAgent.beginWork") else { return }
        ActivationController.shared.markWorking()
        IslandState.shared.showAgentWork(title: progressTitle)
    }

}

