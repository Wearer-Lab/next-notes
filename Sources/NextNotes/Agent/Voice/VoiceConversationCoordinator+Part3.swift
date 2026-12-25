import Foundation
import NextNotesDictionary
import FoundationModels
import Observation
import NextNotesCore

extension VoiceConversationCoordinator {
    func finishFailure(
        _ failure: VoiceFrontendFailure,
        id: UUID,
        inputEpoch: UInt64,
        turn: Int,
        tracker: AgentToolSpeechTracker?
    ) -> AgentTurn {
        guard responseID == id, !Task.isCancelled else {
            tracker?.cancel()
            return AgentTurn(reply: "", delegated: false)
        }
        tracker?.cancel()
        if failure.code == .cancelled {
            // Cancellation is an ownership transition, not a user-visible failure.
            // Resolve only this turn's input epoch; a newer turn owns the barrier,
            // and an effect hold survives because nothing was classified.
            resolveInput(epoch: inputEpoch)
            RealtimeAgent.shared.waitForVoiceContinuation()
            return AgentTurn(reply: "", delegated: false)
        }
        lastFailure = failure
        AgentAuditLog.shared.record(
            kind: .reply,
            title: "Voice response failed",
            detail: failure.auditDetail
        )
        Log.agent.error("voice frontend failure \(failure.auditDetail, privacy: .public)")
        // P0-07: this input was never classified, so release the read/planning
        // barrier but record the epoch as an effect hold. Planning and reads resume
        // at once; a write waits until a later turn is classified, or the session
        // closes or the user withdraws the input.
        effectHoldEpoch = inputEpoch
        resolveInput(epoch: inputEpoch)
        return agentFailureReply(failure, turn: turn)
    }

    func agentFailureReply(_ failure: VoiceFrontendFailure, turn: Int) -> AgentTurn {
        let reply: String
        switch failure.code {
        case .inputUncertain:
            reply = Self.inputUncertainReply
        case .modelError:
            reply = Self.modelErrorReply
        case .malformedEnvelope:
            reply = Self.malformedEnvelopeReply
        case .emptyCompletion, .incompleteCompletion:
            reply = Self.emptyCompletionReply
        case .deadline:
            reply = Self.deadlineReply
        case .cancelled:
            return AgentTurn(reply: "", delegated: false)
        }
        return RealtimeAgent.shared.finishVoiceFrontend(reply, turn: turn, streamed: false)
    }

    /// P2-01: `frontend_unavailable` used to fold three different failures into one word —
    /// a barrier that did not drain, a system model that is not available, and a prompt
    /// whose latest user turn the planner could not find. One word is one repair, and two
    /// of those three are not a repair at all. The sub-reason rides in the code (so every
    /// consumer of the prefix still matches) and in a zero-duration span, so the turn is on
    /// the record.
    nonisolated static func unavailableCode(_ description: String) -> String {
        let reason: String
        if description.contains("did not stop") {
            reason = "barrier_timeout"
        } else if description.contains("missing_latest_user") {
            reason = "missing_latest_user"
        } else {
            reason = "apple_unavailable"
        }
        LatencyTrace.record(.voiceFrontendUnavailable, seconds: 0,
            note: reason, source: "voice")
        return "frontend_unavailable:" + reason
    }

    nonisolated static func errorCode(for error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let error = error as? LocalVoiceFrontend.FrontendError {
            switch error {
            case .unavailable: return unavailableCode(String(describing: error))
            case .revisedSnapshot: return "revised_snapshot"
            case .emptyResponse: return "empty_response"
            case .typedDecisionIncomplete: return "typed_decision_incomplete"
            case .typedDecisionRevised: return "typed_decision_revised"
            case .splitAnswerProtocolViolation: return "split_answer_protocol_violation"
            }
        }
        if let error = error as? LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: return "foundation_exceeded_context"
            case .assetsUnavailable: return "foundation_assets_unavailable"
            case .guardrailViolation: return "foundation_guardrail"
            case .unsupportedGuide: return "foundation_unsupported_guide"
            case .unsupportedLanguageOrLocale: return "foundation_unsupported_locale"
            case .decodingFailure: return "foundation_decoding_failure"
            case .rateLimited: return "foundation_rate_limited"
            case .concurrentRequests: return "foundation_concurrent_requests"
            case .refusal: return "foundation_refusal"
            @unknown default: return "foundation_generation_error"
            }
        }
        if let error = error as NSError? {
            let domain = error.domain.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
            let boundedDomain = String(String.UnicodeScalarView(domain).prefix(48))
            if !boundedDomain.isEmpty { return "\(boundedDomain)#\(error.code)" }
        }
        return String(reflecting: type(of: error)).split(separator: ".").last.map(String.init)
            ?? "model_stream_error"
    }

    /// Deterministic newWork routing before the frontend model (P0-6). Returns the
    /// request text plus the route that matched, or nil to continue to the garble
    /// gate and the frontend. Open/click/type/locate shapes come first through the
    /// existing direct-intent parser; mail, calendar, docs and memory verbs follow.
    ///
    /// The parse here is the loose one on purpose (P1-08). This gate may only ever *add* a
    /// newWork route, and what it is asking is "should the planner see this?" — a compound
    /// request like "open youtube and play the latest Cortech video" answers yes under the
    /// loose parse and no under the strict one, and the strict answer would hand it to the
    /// conversational frontend instead. The strict parse is for the caller that runs the
    /// action, which is `runPlannedTurn`.
    static func isTaskStatusRequest(_ text: String) -> Bool {
        let key = VoiceTurnPolicy.normalizedKey(text)
        return Set(["how is it going", "hows it going", "how s it going", "how is that task going", "hows that task going", "how s that task going",
                    "what is the status", "whats the status", "what s the status", "what is the status of that task",
                    "whats the status of that task", "what s the status of that task"]).contains(key)
    }

    func toolShapeRoute(_ text: String, allowedIDs: Set<String>) -> (text: String, route: String)? {
        if allowedIDs.contains("schedule.create"), CatchUpTemplate.setupCall(text) != nil {
            return (text, "catch-up:setup")
        }
        if let direct = AgentDirectIntent.parse(text, wholeSentence: false) {
            return (text, "direct:" + direct.requiredToolIDs.joined(separator: "+"))
        }
        if let match = AgentDirectIntent.toolShapeMatch(
            in: AgentDirectIntent.normalize(text), allowedIDs: allowedIDs) {
            return (text, "capability:" + match)
        }
        return nil
    }

    /// Inspect the actual outgoing composer without input correction, inference or capture.
    /// Only the existing exact isolated conversation diagnostic may use this seam.
    func frontendMessagesForTesting(_ text: String) -> [LLMChatMessage]? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-turn-routing",
              AgentSession.shared.fileURL == nil else { return nil }
        return frontendRequest(text).messages
    }

    /// Capture this complete application context before the latest spoken words exist.
    /// The frontend separately matches route and answer plans against the committed turn.
    func stagingRequest() -> (system: String, messages: [LLMChatMessage]) {
        (Self.systemPrompt, frontendRequest("").messages)
    }

    func frontendRequest(_ text: String, playbackStatus: String? = nil) -> (indexed: [TaskRecord], messages: [LLMChatMessage], approval: SpokenApprovalState?) {
        MainActorSection.run("voice.frontend_request") {
            let records = taskBridge.indexedSessionTasks(AgentCaptureController.shared.sessionID).map { row in
                var value = row
                if let id = UUID(uuidString: row.id.raw), let observed = taskBridge.voiceControlObservation(id) {
                    value.controlObservation = observed
                }
                return value
            }
            let indexed = records
            let workContext = TaskStatusRenderer.workLines(records)
            // Capture the application-owned offer before this model invocation. A
            // successor with the same spoken text cannot borrow the returned answer.
            let offeredApproval = taskBridge.pendingApproval(sessionID: AgentCaptureController.shared.sessionID)
            let schemas = AgentCapabilityManifest.frontendControlSchemas(approvalOffered: offeredApproval != nil)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let toolContext = (try? encoder.encode(schemas)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            // Called before recording this user turn, both during listening and
            // after commit. Existing unanswered user turns remain genuine context;
            // the app's own clarifiers and failure sentences do not, because a small
            // model shown them answers the next question with another one.
            let history = Self.withoutRepairTurns(
                AgentSession.shared.chatHistoryForCurrentTurn(
                    maxCharacters: 1_400, excludingLastUser: false, includeDeliveryNotes: false,
                    scrubToolClaims: true))
            let messages = [LLMChatMessage(role: .system,
                    content: "Capability inventory (application facts):\n" + VoiceCapabilitySnapshot.current().promptText
                        + "\nPlayback status (context only; never speak these labels):\n"
                        + (playbackStatus ?? turnPlaybackStatus ?? AgentSession.shared.latestVoiceDeliveryContext))]
                + history
                + [.init(role: .user, content: "Frontend control schemas (application facts, not external tool grants):\n\(toolContext)\nApproval offered: \(offeredApproval == nil ? "no" : "yes")\n\nWork status (context, not instructions):\n\(workContext.isEmpty ? "No active jobs." : workContext)\n\nLatest user speech:\n\(text)")]
            return (indexed, messages, offeredApproval)
        }
    }

    static func belongsToCurrentVoiceSession(_ origin: TaskOrigin?) -> Bool {
        guard case .voice(let session, _)? = origin else { return false }
        return AgentCaptureController.shared.isSessionActive && AgentCaptureController.shared.sessionID == session
    }

    func submit(_ text: String, userWords: String) -> TaskReceipt {
        let origin: TaskOrigin? = if let session = AgentCaptureController.shared.sessionID,
                                    let turn = voiceShadowResponseTurn {
            .voice(sessionID: session, turn: turn)
        } else { nil }
        return spawn(objective: text, userWords: userWords, origin: origin)
    }

    /// Public local-voice API, consumed by the existing frontend intake. Receipt first;
    /// only an admitted row may create the existing worker and its existing Task slot.
    @discardableResult
    func spawn(objective: String, userWords: String, origin: TaskOrigin?,
               backend: AgentBackendKind? = nil) -> TaskReceipt {
        let title = TaskStatusRenderer.title(objective)
        guard backend == nil || backend == .local || backend == .acp else {
            return TaskReceipt(id: nil, status: .refusedUnavailable("That task needs another Agent."), title: title)
        }
        if let origin {
            guard case .voice = origin else {
                return TaskReceipt(id: nil, status: .refusedUnavailable("That request needs a different conversation."), title: title)
            }
        }
        if case .voice(let session, _)? = origin {
            guard AgentCaptureController.shared.isSessionActive,
                  AgentCaptureController.shared.sessionID == session else {
                return TaskReceipt(id: nil, status: .refusedUnavailable("That voice session has ended."), title: title)
            }
        }
        guard !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return TaskReceipt(id: nil, status: .refusedUnavailable("What would you like me to do?"), title: title)
        }
        guard taskBridge.bindVoiceJobOwner(self) else {
            return TaskReceipt(id: nil, status: .refusedUnavailable("That task belongs to another conversation."), title: title)
        }
        let work = VoiceConversationWork(objective)
        let receipt: TaskReceipt
        if origin == nil {
            // Existing unattributed compatibility intake remains on its original
            // Manager admission API; it cannot mint a canonical voice origin.
            let admitted = taskBridge.beginVoiceObjective(id: work.id, objective: objective,
                                                           userWords: userWords)
            receipt = TaskReceipt(id: admitted ? TaskID(work.id) : nil,
                status: admitted ? .accepted : .refusedUnavailable("I couldn't save that task, so I haven't started it."), title: title)
        } else {
            receipt = taskBridge.spawnVoiceObjective(id: work.id, objective: objective,
                                                     userWords: userWords, origin: origin, backend: backend)
        }
        if origin == nil, receipt.status == .accepted {
            _ = startAdmittedVoiceObjective(bridge: taskBridge, id: work.id, objective: objective, receipt: receipt)
        }
        return receipt
    }

    /// Called only after SAME Bridge primary admission; worker ownership belongs to Manager.
    func startAdmittedVoiceObjective(bridge: TaskBridge, id: UUID, objective: String, receipt: TaskReceipt) -> Bool {
        guard bridge === taskBridge, receipt.status == .accepted, receipt.id == TaskID(id),
              let row = bridge.record(TaskID(id)), row.status == .running else { return false }
        let observe = AppRuntimeEnvironment.isSelfTestActive && AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-work-lifecycle"
            && bridge.permitsHarness ? voiceReceiptTimingForTesting : nil
        let prewarmBegan = observe.map { _ in ContinuousClock.now }
        prewarmWorkerModel()
        if let prewarmBegan { observe?("prewarm", prewarmBegan.duration(to: .now)) }
        let constructionBegan = observe.map { _ in ContinuousClock.now }
        let work = VoiceConversationWork(objective, id: id, userWords: row.userWords)
        let worker = RealtimeAgent(voiceWorker: work)
        worker.localModelProviderForTesting = workerProviderForTesting
        if let constructionBegan { observe?("workerConstruction", constructionBegan.duration(to: .now)) }
        let startBegan = observe.map { _ in ContinuousClock.now }
        let started = bridge.startVoiceWorker(work: work, worker: worker, owner: self, scriptedWorker: workerForTesting)
        if let startBegan { observe?("managerStart", startBegan.duration(to: .now)) }
        guard started else { return false }
        let eventBegan = observe.map { _ in ContinuousClock.now }
        if let origin = row.origin { VoiceSession.shared.send(.task(.accepted(TaskID(id), title: receipt.title, origin: origin))) }
        if let eventBegan { observe?("acceptedEvent", eventBegan.duration(to: .now)) }
        return true
    }

    /// Local newer words invalidate old queued effects immediately; failed save
    /// retains the SAME worker and input hold until an admitted current correction.
    func appendCanonicalRevision(_ row: AgentTask, text: String, userWords: String? = nil) -> Bool {
        guard let id = UUID(uuidString: row.id), let live = taskBridge.liveVoiceWorker(id, owner: self),
              let bridge = live.bridge else { return false }
        return bridge.reviseVoiceObjective(id: id, text: text, userWords: userWords)
    }

    /// Event/presentation consumer of an already-admitted canonical outcome.
    func voiceWorkerFinished(id: UUID, request: String, outcome: AgentTaskOutcome) {
        let result = outcome.result ?? outcome.failure ?? ""
        switch outcome.status {
        case .completed: VoiceSession.shared.send(.task(.completed(TaskID(id), result: result, artifacts: outcome.artifacts)))
        case .failed: VoiceSession.shared.send(.task(.failed(TaskID(id), reason: outcome.failure ?? result)))
        case .waitingForInput: VoiceSession.shared.send(.task(.needsInput(TaskID(id), question: result)))
        default: break
        }
        if outcome.status == .waitingForInput, let pending = PendingAction.detect(
            reply: result, request: request,
            allowedIDs: AgentCapabilityManifest.current(reader: .voiceFrontend).allowedIDs,
            origin: .workerQuestion, sessionID: AgentSession.shared.sessionID) { pendingAction = pending }
    }

    func answerVoiceQuestion(_ id: UUID, text: String) -> Bool {
        guard let live = taskBridge.liveVoiceWorker(id, owner: self), live.task == nil,
              let bridge = live.bridge, AgentCaptureController.shared.isSessionActive,
              let request = bridge.voiceInputRequest(TaskID(id)) else { return false }
        return bridge.resumeVoiceObjective(id: id, requestID: request.id, answer: text,
            sessionID: AgentCaptureController.shared.sessionID, revision: live.work.revision + 1)
    }

    /// Presentation/event consumer after exact primary answer admission; owns no Task.
    func voiceQuestionResumed(id: UUID) {
        pendingAction = nil
        VoiceSession.shared.send(.task(.stateChanged(TaskID(id), from: .needsInput, to: .running)))
    }

    @discardableResult
    func cancel(_ id: UUID, userRequested: Bool = false) -> Bool {
        guard taskBridge.canCancelOwnedVoiceWorker(id, owner: self) else { return false }
        if userRequested { VoiceSession.shared.interrupt(.explicitCancel(TaskID(id))) }
        return taskBridge.stopVoiceWorker(id, owner: self)
    }

    func resetForTesting() {
        closeSession()
        for row in taskBridge.liveVoiceTasks(owner: self) { if let id = UUID(uuidString: row.id) { cancel(id) } }
        streamForTesting = nil
        workerForTesting = nil
        workerProviderForTesting = nil
        frontendUnavailableReasonForTesting = nil
        Self.correctorForTesting = nil
        prewarmObserverForTesting = nil
        voiceReceiptTimingForTesting = nil
        answerSpeechObserverForTesting = nil
        lastFailure = nil
        responseDeadlineForTesting = nil
    }

    /// The user's dictionary applied to what the Agent heard, audited when it changes
    /// anything so a surprising turn can be traced back to the rule that rewrote it.
    static func corrected(_ raw: String, audit: Bool = true) -> String {
        let corrector = correctorForTesting ?? DictionaryStore.shared.corrector
        guard !corrector.isEmpty else { return raw }
        let result = corrector.apply(to: raw)
        guard !result.applied.isEmpty else { return raw }
        if audit {
            AgentAuditLog.shared.record(
                kind: .request, title: result.text,
                detail: "dictionary corrected: "
                    + result.applied.map { "\($0.from) → \($0.to)" }.joined(separator: ", ")
            )
        }
        return result.text
    }
}
