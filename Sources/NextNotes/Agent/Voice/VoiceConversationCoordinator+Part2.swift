import Foundation
import NextNotesDictionary
import FoundationModels
import Observation
import NextNotesCore

extension VoiceConversationCoordinator {
    func respond(_ text: String, id: UUID, inputEpoch: UInt64, commitRevision: UInt64,
                         usageTurnID: UUID, playbackStatus: String) async -> AgentTurn {
        let agent = RealtimeAgent.shared
        let identity = voiceShadowTurns[inputEpoch]
        let turn = agent.beginVoiceFrontend(voiceTurn: identity)
        // A refused answer is a real response admission failure, even when
        // the frontend model succeeded. Its existing end event retains the hold.
        var answerAdmissionFailed = false
        var revisionAdmissionFailed = false
        defer {
            if let identity {
                let outcome: ResponseOutcome = responseID != id || Task.isCancelled ? .cancelled
                    : answerAdmissionFailed ? .failed(code: "answer_not_saved")
                    : revisionAdmissionFailed ? .failed(code: "revision_not_saved")
                    : lastFailure.map { .failed(code: $0.code.rawValue) } ?? .answered
                if voiceShadowResponse?.id == id { voiceShadowResponse = nil }
                VoiceSession.shared.send(.responseEnded(identity, outcome))
            }
        }
        // P0-20a: commit keeps the UUID reserved before speculative inference.
        // A fresh request and an adopted speculative request share the same ids.
        // Assembled before the user row is recorded, so the current turn reaches
        // the model exactly once: in the final message's `Latest user speech:`
        // marker, never as a transcript entry as well. With both, the answer
        // stage read the question as a past turn and the status package as the
        // current one (live 2026-09-22: "can you hear me" → "I didn't quite
        // catch that. Could you repeat your question?").
        let request = frontendRequest(text, playbackStatus: playbackStatus)
        let userMessageID = AgentSession.shared.recordUser(text, source: .voice, deferReview: true)
        AgentAuditLog.shared.record(kind: .request, title: text, detail: "local conversational frontend")
        let active = taskBridge.liveVoiceTasks(owner: self)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let failure = VoiceFrontendFailure.inputUncertain(
                shape: VoiceFrontendOutputShape.empty.rawValue, length: 0)
            return finishFailure(failure, id: id, inputEpoch: inputEpoch, turn: turn, tracker: nil)
        }
        let sessionID = AgentCaptureController.shared.sessionID
        let indexedCurrent = taskBridge.indexedSessionTasks(sessionID)
        let currentActive = active.filter { row in
            guard let sessionID, case .voice(let owned, _)? = row.origin else { return false }
            return owned == sessionID
        }
        if VoiceTurnPolicy.isExplicitWorkCancellation(text),
           let newest = taskBridge.cachedTasks.first(where: { row in currentActive.contains(where: { $0.id == row.id }) }),
           let newestID = UUID(uuidString: newest.id) {
            cancelResponsePreparation()
            let title = TaskStatusRenderer.title(newest.objective)
            // A requested/cancelled Task may still be inside an already entered operation.
            let localPendingReturn = taskBridge.liveVoiceWorker(newestID, owner: self)?.task != nil
            let saved = cancel(newestID, userRequested: true)
            // A generic ACP operation uses the SAME retained Manager slot. Its
            // cancellation observation is a request until that operation returns.
            let pendingReturn = localPendingReturn || taskBridge.voiceControlObservation(newestID) == .cancelled
            resolveClassified(epoch: inputEpoch, decision: .cancel(TaskID(newestID)), userMessageID: userMessageID, userWords: text)
            var reply = pendingReturn ? "Stopping \(title) now." : "I stopped \(title)."
            if !saved { reply += " I couldn't save its status." }
            let others = currentActive.filter { $0.id != newest.id }
            if let other = others.last {
                reply += " \(TaskStatusRenderer.title(other.objective)) is still going."
                if others.count > 1 { reply += " And \(others.count - 1) more." }
            }
            return agent.finishVoiceFrontend(RealtimeAgent.voiceSafeReply(reply), turn: turn, streamed: false)
        }
        // Only the actual current Gate proposal offers this routing gate. Unrelated
        // speech, a repeat hold and a second ambiguity still reach the existing model.
        if let approval = taskBridge.pendingApproval(sessionID: AgentCaptureController.shared.sessionID) {
            var reading = SpokenApproval.read(text)
            if reading == .unrelated, AgentEntityResolver.namingTarget(in: text) != nil { reading = .amend(text) }
            var answer: String?
            switch reading {
            case .approve, .deny:
                let approves = reading == .approve
                let made = FrontendDecision.respondPermission(requestID: approval.request.id,
                    decision: approves ? .approve : .deny, amendment: nil)
                let outcome = taskBridge.respondApproval(requestID: approval.request.id, approved: approves,
                    beforeResume: { self.resolveClassified(epoch: inputEpoch, decision: made, userMessageID: userMessageID, userWords: text) })
                if case .notReady(let reason) = outcome, reason.contains("couldn't save") {
                    answerAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch)
                } else if outcome != .approved && outcome != .denied {
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                }
                answer = SpokenApproval.reply(for: outcome, prompt: approval.prompt)
            case .amend(let words):
                if let row = taskBridge.record(approval.task), row.status == .waitingForPermission {
                    let saved = appendCanonicalRevision(row, text: words)
                    if saved { resolveClassified(epoch: inputEpoch, decision: .revise(approval.task, text: words), userMessageID: userMessageID, userWords: text) }
                    else { revisionAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                    answer = saved ? "Okay, I'll change that and check with you again." : "I couldn't save that correction. The task is waiting."
                }
            case .hold:
                let key = VoiceTurnPolicy.normalizedKey(text)
                if heldApproval?.requestID != approval.request.id || heldApproval?.key != key
                    || Date().timeIntervalSince(heldApproval?.at ?? .distantPast) > 5 {
                    heldApproval = (approval.request.id, key, Date())
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                    answer = SpokenApproval.holdReply()
                }
            case .ambiguous where !approval.clarified:
                taskBridge.markApprovalClarified(approval.request.id)
                resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                answer = SpokenApproval.clarifier(approval.prompt)
            default: break
            }
            if let answer { return agent.finishVoiceFrontend(answer, turn: turn, streamed: false) }
        }
        // Exact additive signatures only; no task and repeated words continue to inference.
        if VoiceTurnPolicy.isStatusQuestion(text), let sessionID, !indexedCurrent.isEmpty {
            let now = Date(); let key = VoiceTurnPolicy.normalizedKey(text)
            let repeated = lastStatusGate.map { last in
                let age = now.timeIntervalSince(last.answeredAt)
                return last.session == sessionID && last.key == key && age >= 0 && age < 5
            } ?? false
            if !repeated {
                cancelResponsePreparation()
                let reply = taskBridge.statusReply(sessionID: sessionID, now: now)
                if reply != nil { lastStatusGate = (sessionID, key, now) }
                resolveClassified(epoch: inputEpoch, decision: .status(indexedCurrent[0].id), userMessageID: userMessageID, userWords: text)
                AgentAuditLog.shared.record(kind: .reply, title: "Status from the task list", detail: "status_gate")
                return agent.finishVoiceFrontend(reply ?? "I couldn't save that status update. Please try again.", turn: turn, streamed: false)
            }
        }
        // A turn that only supplies a name is an answer, not a new subject. Left to the
        // model this became "I see. You're referring to the four days labeled 'next note'"
        // (2026-09-20T20:46:26Z) — the recogniser's words taken as the user's meaning.
        if let named = AgentEntityResolver.namingTarget(in: text) {
            if let job = active.last, job.status == .waitingForInput {
                let accepted = answerVoiceQuestion(UUID(uuidString: job.id)!, text: text)
                if accepted { resolveClassified(epoch: inputEpoch, decision: .revise(TaskID(job.id), text: text), userMessageID: userMessageID, userWords: text) }
                else { answerAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                return agent.finishVoiceFrontend(accepted ? "Got it. I'll continue that task." : "I couldn't save your answer. The task is still waiting.", turn: turn, streamed: false)
            }
            if let job = active.last {
                // The user's own words, not this code's reading of them: the worker's
                // prompt already frames follow-ups as corrections to apply, and a
                // paraphrase here would be one more guess between the two.
                let saved = appendCanonicalRevision(job, text: text)
                if saved { resolveClassified(epoch: inputEpoch, decision: .revise(TaskID(job.id), text: text), userMessageID: userMessageID, userWords: text) }
                else { revisionAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                return agent.finishVoiceFrontend(saved ? "Got it — “\(named)”." : "I couldn't save that correction. The task is waiting.", turn: turn, streamed: false)
            }

        }
        // P0-6 pending action: a bare acknowledgment resolves to the stored request.
        // Checked before the garble gate so "yes" with an offer is an answer, not noise —
        // and P1-07 makes that a promise rather than an accident: the noise gate below
        // still holds "okay" and "ok", and the order here is the only thing between a
        // person and the answer they just gave.
        if let pending = pendingAction, pending.isFresh(),
           VoiceTurnPolicy.isBareAcknowledgment(text) {
            if pending.origin == .workerQuestion,
               let waiting = taskBridge.liveVoiceTasks(owner: self).last(where: { $0.status == .waitingForInput
                    && $0.objective == pending.requestText
                    && PendingAction.lastSentence($0.result ?? "") == pending.question }) {
                let accepted = answerVoiceQuestion(UUID(uuidString: waiting.id)!, text: text)
                if accepted { resolveClassified(epoch: inputEpoch, decision: .revise(TaskID(waiting.id), text: text), userMessageID: userMessageID, userWords: text) }
                else { answerAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                return agent.finishVoiceFrontend(accepted ? "Got it. I'll continue that task." : "I couldn't save your answer. The task is still waiting.", turn: turn, streamed: false)
            }
            pendingAction = nil
            // A worker's question is answered *with* its question, so the planner is told
            // the confirmation and told not to ask again. An offer the frontend made is
            // resolved by re-running the request it offered, exactly as before.
            let objective = pending.origin == .frontendOffer
                ? pending.requestText
                : pending.confirmedPrompt(acknowledgment: text)
            AgentAuditLog.shared.record(kind: .request, title: pending.requestText,
                detail: "pending_ack → newWork (\(pending.origin.rawValue); heard: "
                    + "\(String(text.prefix(80))))")
            resolveClassified(epoch: inputEpoch, decision: .spawn(objective: objective, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
            let receipt = submit(objective, userWords: text)
            return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
        }
        // P0-6 tool-shape gate BEFORE the frontend model: a request naming a registry
        // capability routes straight to submit. Same rule as P0-2's core tool set — it
        // may only ever add newWork routes, never subtract answers.
        //
        // P1-07: one manifest value answers both gates, so the roster that decides a
        // command and the roster that decides a question are the same read.
        let voiceManifest = AgentCapabilityManifest.current(reader: .voiceFrontend)
        let allowedIDs = voiceManifest.allowedIDs
        if let route = toolShapeRoute(text, allowedIDs: allowedIDs) {
            AgentAuditLog.shared.record(kind: .request, title: text,
                detail: "tool_shape_route(\(route.route)) → newWork; planner keeps the decision")
            resolveClassified(epoch: inputEpoch, decision: .spawn(objective: route.text, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
            let receipt = submit(route.text, userWords: text)
            return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
        }
        // P1-07: a question is a request to look, so it routes to work on the same terms a
        // command does. "what's on my calendar" and "any new emails?" carry no verb beside
        // a noun, so they missed the gate above, reached the on-device model, and came back
        // "I don't have access to your calendar or tasks" with `get_agenda` in the roster.
        // Gated on a *ready* tool of that class, so this can only hand a turn to work the
        // turn could have done; a miss costs the model, which is where a question belongs.
        if let intent = AgentDirectIntent.questionRoute(
            in: text, readyIntents: Set(voiceManifest.allowed.map(\.intent))) {
            AgentAuditLog.shared.record(kind: .request, title: text,
                detail: "question_route(\(intent.rawValue)) → newWork; the planner reads the real data")
            resolveClassified(epoch: inputEpoch, decision: .spawn(objective: text, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
            let receipt = submit(text, userWords: text)
            return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
        }
        // P0-3, producer-level: the only input this path may hold back is an *exact*
        // known-noise fragment (or an orphan name with nothing to attach to), and only
        // once per session. Everything else — questions, small talk, anything the
        // recogniser mangled that a model might still read — goes to the model. The
        // first version of this gate guessed from shape and clarified "Can you hear me?"
        // five turns in a row; shape heuristics are banned from this path. A repeat of
        // clarified words escalates to the model instead of clarifying again.
        let noiseKey = VoiceTurnPolicy.knownNoiseFragment(in: text)
        let orphanNameKey = AgentEntityResolver.namingTarget(in: text) != nil
            ? "name:\(VoiceTurnPolicy.normalizedKey(text))" : nil
        if let key = noiseKey ?? orphanNameKey {
            // Route a spoken name/label through the index before giving up on it.
            if let match = AgentEntityResolver.resolve(
                spoken: text, wantsFolder: text.lowercased().contains("folder")).first,
               match.score >= AgentEntityResolver.confidentThreshold {
                AgentAuditLog.shared.record(kind: .request, title: text,
                    detail: "garble_resolve → open \(match.hit.name)")
                resolveClassified(epoch: inputEpoch, decision: .spawn(objective: "open \(match.hit.name)", userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
                let receipt = submit("open \(match.hit.name)", userWords: text)
                return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
            }
            if !clarifiedTexts.contains(key) {
                clarifiedTexts.insert(key)
                AgentAuditLog.shared.record(kind: .reply, title: "Asked for clarification",
                    detail: "garble_clarifier (\(noiseKey != nil ? "known noise" : "orphan name")): "
                        + String(text.prefix(120)))
                resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text, addressed: false)
                return agent.finishVoiceFrontend(Self.garbleClarifier, turn: turn, streamed: false)
            }
            // The same words a second time: fall through and let the model answer.
        }
        // Apple Intelligence off, still downloading, or unsupported: the on-device
        // lane cannot run at all. Every turn used to end in "The local voice model
        // failed while preparing that response." — a generic dead end for a state
        // the person can see and fix. Say the real reason instead; the failure
        // taxonomy below stays for errors that happen mid-generation.
        let unavailable = frontendUnavailableReasonForTesting
            ?? (streamForTesting == nil ? FoundationModelFormatter.unavailableReason : nil)
        if let reason = unavailable {
            AgentAuditLog.shared.record(kind: .reply, title: "On-device voice model unavailable",
                detail: "voice_frontend_unavailable: \(reason)")
            resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text, addressed: false)
            return agent.finishVoiceFrontend(Self.unavailableReply(reason), turn: turn, streamed: false)
        }
        let messages = request.messages
        // P2-01: the request is built, so the endpoint→request hop is over. The turn's ids
        // ride along here because this is the one place that already owns both; the
        // timeline joins its row to `usage.jsonl` with them and invents neither.
        VoiceLatencyTimeline.shared.mark(.frontendRequest)
        VoiceLatencyTimeline.shared.attachTurnIDs(
            turnID: usageTurnID, conversationID: AgentSession.shared.sessionID)
        let tracker = AgentToolSpeechTracker(agent: agent, turn: turn, allowSpeech: true,
            firstTokenTrace: LatencyTrace.start(.agentTranscriptToFirstToken),
            traceSource: "voice")
        tracker.beginResponse()
        // The voice frontend *is* Apple's system model, and the planner's own
        // `noteModel` covers the worker path. Saying so here is what lets the per-turn
        // usage row name the answering model without a second field of its own.
        if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-latency",
           let provider = await FrontendResponder.shared.voiceLatencyAnswerProvider() {
            tracker.noteModel(provider)
        } else {
            tracker.noteModel(FoundationModelLLMProvider())
        }
        var assembled = ""
        do {
            let stream = await ModelPassRecorder.$correlation.withValue(
                UsageCorrelation(turnID: usageTurnID,
                                 conversationID: AgentSession.shared.sessionID)
            ) {
                if let streamForTesting {
                    return await streamForTesting(Self.systemPrompt, messages)
                } else {
                    return await FrontendResponder.shared.stream(
                        system: Self.systemPrompt, messages: messages,
                        maxTokens: Self.responseTokenLimit, commitRevision: commitRevision)
                }
            }
            let progress = VoiceFrontendStreamProgress()
            let deadline = responseDeadlineForTesting ?? .seconds(25)
            let streamResult: VoiceFrontendStreamResult? = await withBoundedWait(deadline) {
                var snapshot = ""
                var routeReleased = false
                do {
                    for try await delta in stream {
                        try Task.checkCancellation()
                        snapshot += delta
                        await progress.update(snapshot)
                        let parsed = VoiceFrontendEnvelope.parse(snapshot)
                        if case .answer = parsed, !routeReleased {
                            await self.resolveAnswerRoute(id: id, epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                            routeReleased = true
                        }
                        // A complete control has no answer tail. Apply its existing
                        // mutation below before opening the effect barrier.
                        switch parsed {
                        case .capabilities, .newWork, .decision, .revise, .cancel, .status, .notAddressed:
                            return VoiceFrontendStreamResult(snapshot: snapshot, termination: .completed)
                        case .pending, .answer, .invalid: break
                        }
                        // P1-07: hold the audio while the answer may still be a denial. Speech
                        // starts on the first complete clause, so "I don't have access to
                        // your email" was already audible before the whole reply could be
                        // judged against the manifest. The hold costs a pause; it never
                        // costs a wrong word, because a reply that turns out honest is
                        // spoken whole at the end instead.
                        if case .answer(let answer) = parsed,
                           !AgentRefusalGuard.mayBeDenial(answer) {
                            await self.answerSpeechObserverForTesting?(answer)
                            await tracker.receive(answer)
                        }
                    }
                    return VoiceFrontendStreamResult(snapshot: snapshot, termination: .completed)
                } catch is CancellationError {
                    return VoiceFrontendStreamResult(snapshot: snapshot, termination: .cancelled)
                } catch {
                    return VoiceFrontendStreamResult(snapshot: snapshot,
                                                     termination: .modelError(Self.errorCode(for: error)))
                }
            }
            tracker.finishPendingFirstTokenTrace(note: "frontend-control")
            guard responseID == id, !Task.isCancelled else {
                tracker.cancel()
                return AgentTurn(reply: "", delegated: false)
            }
            guard let streamResult else {
                let snapshot = await progress.value()
                let outcome = VoiceFrontendResponseOutcome.resolve(
                    snapshot: snapshot, termination: .deadline)
                guard case .failure(let failure) = outcome else {
                    return AgentTurn(reply: "", delegated: false)
                }
                return finishFailure(failure, id: id, inputEpoch: inputEpoch, turn: turn, tracker: tracker)
            }
            switch VoiceFrontendResponseOutcome.resolve(
                snapshot: streamResult.snapshot, termination: streamResult.termination
            ) {
            case .answer(let answer):
                assembled = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                // P1-07: escalate the FIRST denial the manifest contradicts, not the second
                // identical one. The P0-6 backstop counted repeats because it could not tell
                // a false denial from a true one; `AgentRefusalGuard` reads the roster, so
                // one contradicted denial is already enough evidence and waiting for a
                // second meant the person heard the same refusal twice before anything ran
                // ("What is on your to-do list for today?" → four rewrites of it, 09-14).
                // Reads auto-run in the tool loop; anything stronger waits for approval.
                if AgentRefusalGuard.rebuttal(for: assembled, manifest: voiceManifest) != nil {
                    AgentAuditLog.shared.record(kind: .reply, title: "Denial escalation",
                        detail: "denial_escalation → newWork (first contradicted denial)")
                    tracker.cancel()
                    // The turn is classified — it routed to work — so it also supersedes the
                    // effect hold an earlier unclassified failure left behind (P0-07).
                    resolveClassified(epoch: inputEpoch, decision: .spawn(objective: text, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
                    let receipt = submit(text, userWords: text)
                    return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
                }
                // P0-6, kept through `PendingAction.detect`: a tool-shaped request the
                // frontend answered, or an offer it made, is pending so a bare "yes" /
                // "use them" resolves to the original text with no model call. A denial the
                // manifest does not contradict — it needs a setup step, or it cannot tell
                // which of two things was meant — is spoken whole by the line below, and
                // `detect` is the one rule that decides whether this turn is now an offer:
                // its own capability rule replaced the coordinator's private version.
                pendingAction = PendingAction.detect(
                    reply: assembled, request: text, allowedIDs: allowedIDs,
                    origin: .frontendOffer, sessionID: AgentSession.shared.sessionID)
                resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                tracker.finish(hasToolCalls: false)
                return agent.finishVoiceFrontend(assembled, turn: turn, streamed: tracker.didStreamSpeech)
            case .notAddressed:
                tracker.cancel()
                resolveClassified(epoch: inputEpoch, decision: .notAddressed)
                _ = AgentSession.shared.retractLastUser(text, id: userMessageID)
                AgentAuditLog.shared.record(kind: .reply, title: "Not addressed", detail: "not_addressed")
                notAddressed.note(.notAddressed, at: Date())
                lastRouteForTesting = "notAddressed"
                return agent.finishVoiceUnaddressed(turn: turn)
            case .capabilities:
                tracker.cancel()
                resolveClassified(epoch: inputEpoch, decision: .capabilities, userMessageID: userMessageID, userWords: text)
                return agent.finishVoiceFrontend(VoiceCapabilitySnapshot.current().spokenSummary,
                                                 turn: turn, streamed: false)
            case .spawn(let proposed, let acknowledgment):
                tracker.cancel()
                guard !AppRuntimeEnvironment.isSelfTestActive || workerForTesting != nil || workerProviderForTesting != nil else {
                    SelfTest.failed = true
                    resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("The voice test requested a tool, so it was stopped.", turn: turn, streamed: false)
                }
                guard case .spawn(let proposedObjective, let capturedWords, _)? = FrontendDecision.decision(
                    from: .init(intent: "spawn", objective: proposed), userWords: text, indexed: request.indexed) else {
                    return agent.finishVoiceFrontend("That task has already finished. What would you like me to do next?", turn: turn, streamed: false)
                }
                let candidate = proposedObjective.trimmingCharacters(in: .whitespacesAndNewlines)
                let faithful = ObjectiveFidelity.accepts(candidate, userWords: capturedWords)
                let objective = faithful ? candidate : capturedWords
                if !faithful {
                    AgentAuditLog.shared.record(kind: .reply, title: "Request preserved", detail: "objective_rejected")
                }
                resolveClassified(epoch: inputEpoch, decision: .spawn(objective: objective, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
                let receipt = submit(objective, userWords: text)
                return agent.finishVoiceFrontend(ReceiptAck.reply(for: receipt, modelAck: faithful ? acknowledgment : nil), turn: turn, streamed: false)
            case .newWork:
                tracker.cancel()
                guard !AppRuntimeEnvironment.isSelfTestActive || workerForTesting != nil || workerProviderForTesting != nil else {
                    SelfTest.failed = true
                    resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("The voice test requested a tool, so it was stopped.",
                                                     turn: turn, streamed: false)
                }
                resolveClassified(epoch: inputEpoch, decision: .spawn(objective: text, userWords: text, backend: nil), userMessageID: userMessageID, userWords: text)
                let receipt = submit(text, userWords: text)
                return agent.finishVoiceFrontend(receipt.spokenAcknowledgment, turn: turn, streamed: false)
            case .revise(let index, let proposed):
                tracker.cancel()
                guard case .revise(let selectedID, _)? = FrontendDecision.decision(
                    from: .init(intent: "revise", taskNumber: index, objective: proposed), userWords: text, indexed: request.indexed),
                      let selected = taskBridge.liveVoiceTasks(owner: self).first(where: { TaskID($0.id) == selectedID }) else {
                    resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("That task has already finished. What would you like me to do next?", turn: turn, streamed: false)
                }
                if selected.status == .waitingForInput {
                    let accepted = answerVoiceQuestion(UUID(uuidString: selected.id)!, text: text)
                    if accepted { resolveClassified(epoch: inputEpoch, decision: .revise(TaskID(selected.id), text: text), userMessageID: userMessageID, userWords: text) }
                    else { answerAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                    return agent.finishVoiceFrontend(accepted ? "Got it. I'll continue that task." : "I couldn't save your answer. The task is still waiting.", turn: turn, streamed: false)
                }
                let candidate = proposed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let faithful = ObjectiveFidelity.accepts(candidate, userWords: text)
                let correction = faithful ? candidate : text
                if proposed != nil && !faithful {
                    AgentAuditLog.shared.record(kind: .reply, title: "Request preserved", detail: "objective_rejected")
                }
                let saved = appendCanonicalRevision(selected, text: correction, userWords: proposed == nil ? nil : text)
                if saved { resolveClassified(epoch: inputEpoch, decision: .revise(TaskID(selected.id), text: text), userMessageID: userMessageID, userWords: text) }
                else { revisionAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                return agent.finishVoiceFrontend(saved ? "Got it. I'll use that correction." : "I couldn't save that correction. The task is waiting.", turn: turn, streamed: false)
            case .cancel(let index):
                tracker.cancel()
                let selected: TaskID?
                if let index {
                    if case .cancel(let captured)? = FrontendDecision.decision(
                        from: .init(intent: "cancel", taskNumber: index), userWords: text, indexed: request.indexed) {
                        selected = captured
                    } else { selected = nil }
                } else {
                    let current = taskBridge.liveVoiceTasks(owner: self).filter { row in
                        guard case .voice(let session, _)? = row.origin else { return false }
                        return session == AgentCaptureController.shared.sessionID
                    }
                    selected = taskBridge.cachedTasks.first(where: { row in current.contains(where: { $0.id == row.id }) }).map { TaskID($0.id) }
                }
                guard let selected, let taskID = UUID(uuidString: selected.raw),
                      taskBridge.canCancelOwnedVoiceWorker(taskID, owner: self) else {
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("That task has already finished. What would you like me to do next?", turn: turn, streamed: false)
                }
                let pendingReturn = taskBridge.liveVoiceWorker(taskID, owner: self)?.task != nil
                let saved = cancel(taskID, userRequested: true)
                let stopping = pendingReturn || taskBridge.voiceControlObservation(taskID) == .cancelled
                resolveClassified(epoch: inputEpoch, decision: .cancel(selected), userMessageID: userMessageID, userWords: text)
                var reply = stopping ? "I'm stopping that task." : "I stopped that task."
                if !saved { reply += " I couldn't save its status." }
                return agent.finishVoiceFrontend(reply, turn: turn, streamed: false)
            case .approval(let decision, let amendment):
                tracker.cancel()
                guard let offered = request.approval,
                      let current = taskBridge.pendingApproval(sessionID: AgentCaptureController.shared.sessionID),
                      current.request == offered.request, current.task == offered.task,
                      current.workRevision == offered.workRevision, current.callerGeneration == offered.callerGeneration,
                      current.originSession == offered.originSession, current.recipient == offered.recipient,
                      current.output == offered.output, current.outputGeneration == offered.outputGeneration,
                      current.prompt.executionArguments == offered.prompt.executionArguments else {
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("Please use the buttons on screen for that one.", turn: turn, streamed: false)
                }
                if let amendment {
                    // A change is a correction of the current proposal, never
                    // authorization to execute its old reviewed payload.
                    guard let row = taskBridge.record(current.task), row.status == .waitingForPermission else { break }
                    let candidate = amendment.trimmingCharacters(in: .whitespacesAndNewlines)
                    let faithful = ObjectiveFidelity.accepts(candidate, userWords: text)
                    let correction = faithful ? candidate : text
                    if !faithful {
                        AgentAuditLog.shared.record(kind: .reply, title: "Request preserved", detail: "objective_rejected")
                    }
                    let saved = appendCanonicalRevision(row, text: correction, userWords: text)
                    if saved { resolveClassified(epoch: inputEpoch, decision: .revise(current.task, text: text), userMessageID: userMessageID, userWords: text) }
                    else { revisionAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch) }
                    return agent.finishVoiceFrontend(saved ? "Okay, I'll change that and check with you again." : "I couldn't save that correction. The task is waiting.", turn: turn, streamed: false)
                }
                // The model cannot turn a negative or unrelated utterance into
                // approval. The real heard/review/recipient checks stay in Bridge.
                guard case .respondPermission(_, let projected, _)? = FrontendDecision.decision(
                    from: .init(intent: "approval", approval: decision, amendment: amendment), userWords: text, indexed: request.indexed) else {
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("Please use the buttons on screen for that one.", turn: turn, streamed: false)
                }
                let approves = projected == .approve
                guard !approves || SpokenApproval.modelApprovalAllowed(text) else {
                    resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text)
                    return agent.finishVoiceFrontend("Please use the buttons on screen for that one.", turn: turn, streamed: false)
                }
                let made = FrontendDecision.respondPermission(requestID: offered.request.id, decision: approves ? .approve : .deny, amendment: nil)
                let result = taskBridge.respondApproval(requestID: offered.request.id, approved: approves,
                    beforeResume: { self.resolveClassified(epoch: inputEpoch, decision: made, userMessageID: userMessageID, userWords: text) })
                if case .notReady(let reason) = result, reason.contains("couldn't save") {
                    answerAdmissionFailed = true; effectHoldEpoch = inputEpoch; resolveInput(epoch: inputEpoch)
                } else if result != .approved && result != .denied { resolveClassified(epoch: inputEpoch, decision: .answer, userMessageID: userMessageID, userWords: text) }
                return agent.finishVoiceFrontend(SpokenApproval.reply(for: result, prompt: current.prompt), turn: turn, streamed: false)
            case .status(let index):
                tracker.cancel()
                let selected: TaskID?
                if let index {
                    guard case .status(let captured)? = FrontendDecision.decision(
                        from: .init(intent: "status", taskNumber: index), userWords: text, indexed: request.indexed) else {
                        resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text)
                        return agent.finishVoiceFrontend("That task is no longer in this conversation.", turn: turn, streamed: false)
                    }
                    selected = captured
                } else { selected = nil }
                let reply = taskBridge.statusReply(selected, sessionID: AgentCaptureController.shared.sessionID)
                if let selected { resolveClassified(epoch: inputEpoch, decision: .status(selected), userMessageID: userMessageID, userWords: text) }
                else { resolveClassified(epoch: inputEpoch, userMessageID: userMessageID, userWords: text) }
                return agent.finishVoiceFrontend(reply ?? "I couldn't save that status update. Please try again.", turn: turn, streamed: false)
            case .failure(let failure):
                return finishFailure(failure, id: id, inputEpoch: inputEpoch, turn: turn, tracker: tracker)
            }
        }
        tracker.cancel()
        // An unresolved correction must not release an older proposed effect.
        // A subsequent valid turn or closing the voice session resolves this gate.
        let failure = VoiceFrontendFailure.incompleteCompletion(
            shape: VoiceFrontendOutputShape.classify("").rawValue, length: 0)
        return finishFailure(failure, id: id, inputEpoch: inputEpoch, turn: turn, tracker: nil)
    }
}
