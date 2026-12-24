import Foundation
import Observation

extension AgentTaskManager {
    func typedWorkerSnapshot(id: UUID) -> TypedWorkerSnapshot? {
        guard case .typed(let snapshot)? = running[id.uuidString]?.handle else { return nil }
        return snapshot
    }
    func typedControlObservation(id: UUID) -> TaskControlObservation {
        if let live = typedWorkerSnapshot(id: id), live.task.isCancelled { return .cancelled }
        if case .returnedTyped? = running[id.uuidString]?.handle { return .returned }
        return .unobserved
    }
    var typedReplyInProgress: AgentSession.Message? {
        tasks.compactMap { row -> AgentSession.Message? in
            guard let id = UUID(uuidString: row.id), let live = typedWorkerSnapshot(id: id),
                  !live.task.isCancelled else { return nil }
            return live.worker.respondingMessage
        }.first
    }
    var hasActiveTypedWork: Bool {
        tasks.contains { row in
            guard let id = UUID(uuidString: row.id), let live = typedWorkerSnapshot(id: id) else { return false }
            return row.status == .running && !live.task.isCancelled
        }
    }
    func cancelNewestTypedObjective(sessionID: UUID) -> Bool {
        guard let row = tasks.first(where: { row in
            guard let id = UUID(uuidString: row.id), let live = typedWorkerSnapshot(id: id) else { return false }
            return live.sessionID == sessionID && !live.task.isCancelled
        }) else { return false }
        cancel(row.id); return true
    }
    func typedWorkers(bridge: TaskBridge, sessionID: UUID) -> [TypedWorkerSnapshot] {
        // Canonical rows are newest-first. Exposed task numbers retain actual
        // admission order without a second index or date-tie sorting authority.
        tasks.reversed().compactMap { row in
            guard let id = UUID(uuidString: row.id), let live = typedWorkerSnapshot(id: id),
                  live.bridge === bridge, live.sessionID == sessionID else { return nil }
            return live
        }
    }
    @discardableResult
    func reviseTypedObjective(id: UUID, correction: String, bridge: TaskBridge, sessionID: UUID) -> Bool {
        guard let live = typedWorkerSnapshot(id: id), live.bridge === bridge,
              live.sessionID == sessionID, !live.task.isCancelled,
              let row = task(id: id.uuidString), row.origin == .typed,
              [.running, .waitingForPermission, .waitingForInput].contains(row.status), row.revision <= live.work.revision,
              !correction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let question: TaskInputRequest?
        if row.status == .waitingForInput {
            guard case .input(let request)? = row.pendingInteraction, request.taskID == row.id else { return false }
            question = request
        } else { question = nil }
        // A failed primary save leaves newer local words held, as in voice work.
        live.work.append(correction)
        PermissionGate.shared.cancelPending(taskID: row.id)
        guard let expected = workerCondition(row, states: [.running, .waitingForPermission, .waitingForInput]) else { return false }
        // Only newly admitted local instructions enter the existing journal.
        // A refused earlier primary leaves those local follow-ups pending here.
        let instructions = live.work.followUps.dropFirst(row.revision)
        guard instructions.count == live.work.revision - row.revision else { return false }
        // A new admitted instruction refreshes activity in this SAME transaction.
        // The installed attempt start remains the exact worker binding identity.
        let revisionAt = max(progressDate(), max(row.durability?.heartbeatAt ?? .distantPast,
                                                row.durability?.lastProgressAt ?? .distantPast))
        let revisions = instructions.map {
            TaskJournalEventDraft(taskID: row.id, kind: .revisionRecorded, at: revisionAt,
                detail: $0, attempt: row.durability?.attempt ?? 0)
        }
        let saved = update(row.id, kinds: question == nil ? [] : [.inputProvided], events: revisions, worker: expected) {
            $0.revision = live.work.revision; $0.userWords = correction
            $0.durability?.heartbeatAt = revisionAt; $0.durability?.lastProgressAt = revisionAt
            if row.status != .running { $0.status = .running; $0.pendingInteraction = nil; $0.result = nil; $0.progress = "Working" }
        }.primaryCommitted
        if saved {
            if let question { live.work.resolveTypedQuestion(question.id) }
            VoiceSession.shared.send(.task(.revised(TaskID(id), revision: live.work.revision)))
        }
        return saved
    }
    func ownsTypedEffect(work: VoiceConversationWork, worker: RealtimeAgent, bridge: TaskBridge) -> Bool {
        guard let live = typedWorkerSnapshot(id: work.id), live.work === work,
              live.worker === worker, live.bridge === bridge, !live.task.isCancelled,
              let row = task(id: work.id.uuidString), row.origin == .typed, row.source == "text",
              row.status == .running, row.revision == work.revision else { return false }
        return true
    }
    func retainsTypedOperation(work: VoiceConversationWork, worker: RealtimeAgent, bridge: TaskBridge) -> Bool {
        guard let live = typedWorkerSnapshot(id: work.id), live.work === work,
              live.worker === worker, live.bridge === bridge else { return false }
        return true
    }

    /// Cached ownership of the SAME retained Manager operation; no SQL/effect grant.
    func ownsVoiceProgress(id: UUID, work: VoiceConversationWork, worker: RealtimeAgent,
        coordinator: VoiceConversationCoordinator, bridge: TaskBridge, operationOwner: Task<Void, Never>, generation: Int,
        revision: Int, session: UUID, origin: TaskOrigin) -> Bool {
        guard !Task.isCancelled, AgentCaptureController.shared.isSessionActive,
              AgentCaptureController.shared.sessionID == session,
              let live = voiceWorkerSnapshot(id: id), live.work === work, live.worker === worker,
              live.coordinator === coordinator, live.bridge === bridge,
              let operation = live.task, operation == operationOwner, !operation.isCancelled, worker.currentGeneration == generation,
              work.revision == revision, let row = task(id: id.uuidString),
              row.status == .running, row.source == "voice", row.revision == revision,
              row.origin == origin, case .voice(let owned, _)? = row.origin, owned == session else { return false }
        return true
    }

    /// The actual ordered public step feed is the producer; the SAME canonical row
    /// stores its display projection. No task state, heartbeat or effect claim follows.
    @discardableResult
    func noteVoiceProgress(taskID: String, revision: Int, origin: TaskOrigin,
                           step: Int, title: String) -> Bool {
        guard historyReadFailure == nil, step > 0, revision >= 0,
              let task = task(id: taskID), task.source == "voice", task.status == .running,
              task.revision == revision, task.origin == origin, case .voice = origin,
              AgentActivityProjector.isPublic(title),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let id = UUID(uuidString: taskID), let live = voiceWorkerSnapshot(id: id),
              let operation = live.task, !operation.isCancelled, live.work.revision == revision,
              let scope = AgentWorkPresentationScope.voiceProgress, scope.bridge === live.bridge,
              scope.origin == origin, scope.currentRevision(taskID: taskID) == revision else { return false }
        let steps = AgentActivityStore.shared.steps(taskID: taskID)
        guard steps.count == step, let last = steps.last, !last.isCompleted,
              last.title == title else { return false }
        let publicTitle = title.hasSuffix("…") ? String(title.dropLast()) : title
        let progress = "Step \(step): " + String(publicTitle.prefix(160))
        guard task.progress != progress else { return false }
        let expected = TaskWorkerWriteCondition(taskID: taskID, attempt: 0, leaseOwner: nil,
            status: .running, voiceOrigin: origin, voiceRevision: revision)
        return update(taskID, worker: expected) { $0.progress = progress }.primaryCommitted
    }

    @discardableResult
    func finishVoiceObjective(id: UUID, result: String) -> Bool {
        finishVoiceObjective(id: id, outcome: .voiceReply(result))
    }

    /// The same canonical row consumes the worker's producer-owned outcome.
    @discardableResult
    func finishVoiceObjective(id: UUID, outcome: AgentTaskOutcome) -> Bool {
        guard let current = task(id: id.uuidString), current.source == "voice", current.status == .running,
              [.completed, .failed, .waitingForInput].contains(outcome.status) else { return false }
        let canonicalVoice: Bool = if case .voice? = current.origin { true } else { false }
        let question = outcome.status == .waitingForInput ? outcome.result : nil
        guard outcome.status != .waitingForInput || !(question?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else { return false }
        let saved = update(id.uuidString) { task in
            task.status = outcome.status; task.progress = outcome.progress
            task.result = outcome.result; task.failure = outcome.failure
            if !outcome.artifactRecords.isEmpty { task.artifactRecords = outcome.artifactRecords }
            task.pendingInteraction = question.map { .input(TaskInputRequest(taskID: task.id, question: $0)) }
            if question != nil && canonicalVoice {
                // Same admitted question transaction, not another full-history save.
                task.delivery = .pending; task.deliveryAttempts = 0
            }
        }
        guard saved.primaryCommitted else {
            announce(outcome.status == .completed
                ? "The work finished, but I couldn't save its result."
                : "The work stopped, but I couldn't save its status.")
            return false
        }
        let reply = outcome.result ?? outcome.failure ?? ""
        if !AppRuntimeEnvironment.isSelfTestActive {
            if outcome.status == .waitingForInput {
                AgentActivityStore.shared.update(taskID: id.uuidString, kind: .waiting, title: "Waiting for your answer")
            } else { AgentActivityStore.shared.finish(taskID: id.uuidString, title: reply) }
        }
        let canonicalCompletion = outcome.status == .completed && canonicalVoice
        announce(reply, queueSpeech: !canonicalCompletion && !(canonicalVoice && outcome.status == .waitingForInput))
        if canonicalVoice && outcome.status == .waitingForInput {
            if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-delivery", store.allowsHarnessPersistence {
                questionDeliveryForTesting?(TaskID(id))
            }
            if projectsActivity { _ = OutputScheduler.shared.enqueueQuestion(TaskID(id)) }
        }
        // Existing completion observer belongs ONLY to admitted completed outcome.
        if outcome.status == .completed {
            if AppRuntimeEnvironment.isSelfTestActive, ["--selftest-voice-delivery", "--selftest-voice-work-lifecycle", "--selftest-voice-turn-routing"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? ""), store.allowsHarnessPersistence {
                completionDeliveryForTesting?(TaskID(id))
            }
            if projectsActivity { _ = OutputScheduler.shared.enqueueCompletion(TaskID(id)) }
        }
        return true
    }

    /// Admit this exact proposal on the SAME current worker row before speech or grants.
    @discardableResult
    func presentVoiceApproval(_ request: PermissionRequest, review: ToolCallReview, revision: Int) -> Bool {
        guard let raw = request.taskID, let id = UUID(uuidString: raw),
              managedVoiceApprovalOwner(requestTaskID: raw)?.revision == revision,
              let current = task(id: raw), current.status == .running,
              case .voice(_, let turn)? = current.origin, turn.raw > 0,
              current.pendingInteraction == nil,
              review.id == request.id, review.toolID == request.toolID else { return false }
        let expected = TaskWorkerWriteCondition(taskID: current.id, attempt: 0, leaseOwner: nil,
            status: current.status, voiceOrigin: current.origin, voiceRevision: current.revision)
        return update(id.uuidString, worker: expected) { row in
            row.tool = request.toolID
            row.status = .waitingForPermission
            row.pendingInteraction = .permission(request: request, origin: nil, review: review)
            row.progress = "Waiting for your approval"
            if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-delivery", store.allowsHarnessPersistence {
                SelfTest.diagnostic("VOICE_APPROVAL_ROW_METADATA toolMissing=\(row.tool == nil) toolMatches=\(row.tool == request.toolID) taskMatches=\(row.id == request.taskID) reviewMatches=\(review.toolID == request.toolID)")
            }
        }.primaryCommitted
    }

    /// Commit the exact saved request AND review snapshot before Gate can issue a token.
    @discardableResult
    func decideVoiceApproval(_ request: PermissionRequest, revision: Int, approved: Bool,
                             via: PermissionAnswerSurface = .card, recipientSession: UUID? = nil) -> Bool {
        guard let raw = request.taskID, let id = UUID(uuidString: raw),
              let current = task(id: raw), current.status == .waitingForPermission,
              current.revision == revision,
              let live = voiceWorkerSnapshot(id: id), live.task?.isCancelled == false,
              live.work.revision == revision, live.bridge != nil,
              case .permission(let pending, _, let review?) = current.pendingInteraction,
              pending == request, review.id == request.id, review.toolID == request.toolID,
              case .voice(_, let turn)? = current.origin, turn.raw > 0,
              PermissionGate.shared.pending == request else { return false }
        if via == .voice {
            guard let recipientSession, AgentCaptureController.shared.isSessionActive,
                  AgentCaptureController.shared.sessionID == recipientSession else { return false }
        }
        // A genuine card decision remains available while the listening session is
        // closed. Its SAME suspended worker and exact proposal still own the effect.
        let expected = TaskWorkerWriteCondition(taskID: current.id, attempt: 0, leaseOwner: nil,
            status: current.status, voiceOrigin: current.origin, voiceRevision: current.revision,
            voicePermission: current.pendingInteraction)
        return update(raw, kinds: [approved ? .permissionApproved : .permissionDenied], worker: expected) { row in
            row.status = .running; row.pendingInteraction = nil
            row.progress = "Working locally"
        }.primaryCommitted
    }

    /// Actual voice worker ownership in the existing running map. Receipt admission
    /// has already committed; exactly one task is created, retained and released here.
    func startVoiceWorker(work: VoiceConversationWork, worker: RealtimeAgent,
                          coordinator: VoiceConversationCoordinator, bridge: TaskBridge,
                          scriptedWorker: (@MainActor (VoiceConversationWork) async -> String)?) -> Bool {
        let id = work.id.uuidString
        guard let row = task(id: id), row.source == "voice", row.status == .running else { return false }
        if let existing = running[id] {
            guard case .voice(let held) = existing.handle,
                  held.work === work, held.worker === worker, held.coordinator === coordinator, held.bridge === bridge,
                  held.task == nil else { return false }
        }
        worker.voiceTaskBridge = bridge
        PowerAssertionGuard.shared.acquire(for: id, reason: "Next Notes voice agent task")
        let operation = Task { @MainActor [weak self, weak coordinator] in
            defer { PowerAssertionGuard.shared.release(for: id) }
            guard let self, let admitted = self.voiceWorkerSnapshot(id: work.id),
                  admitted.work === work, admitted.worker === worker, admitted.bridge === bridge,
                  let operationOwner = admitted.task else { return }
            let generation = worker.currentGeneration
            let scope: AgentWorkPresentationScope.VoiceProgress? = if let coordinator, let origin = row.origin,
                case .voice(let session, _) = origin {
                .init(taskID: id, bridge: bridge, origin: origin,
                    revision: { [weak self, weak coordinator] in
                        guard let self, let coordinator,
                              self.ownsVoiceProgress(id: work.id, work: work, worker: worker,
                                coordinator: coordinator, bridge: bridge, operationOwner: operationOwner, generation: generation,
                                revision: work.revision, session: session, origin: origin) else { return nil }
                        return work.revision
                    }, isCurrent: { [weak self, weak coordinator] revision in
                        guard let self, let coordinator else { return false }
                        return self.ownsVoiceProgress(id: work.id, work: work, worker: worker,
                            coordinator: coordinator, bridge: bridge, operationOwner: operationOwner, generation: generation,
                            revision: revision, session: session, origin: origin)
                    })
            } else { nil }
            var usageIDs = ModelPassRecorder.correlation ?? UsageCorrelation()
            usageIDs.taskID = UsageLog.sanitiseTaskID(id)
            let outcome = await ModelPassRecorder.$correlation.withValue(usageIDs) {
                await VoiceWorkerScope.$isWorker.withValue(true) {
                    await AgentWorkPresentationScope.$voiceProgress.withValue(scope) {
                        if let scriptedWorker { return AgentTaskOutcome.voiceReply(await scriptedWorker(work)) }
                        return await worker.runVoiceObjectiveOutcome()
                    }
                }
            }
            guard let current = self.voiceWorkerSnapshot(id: work.id),
                  current.work === work, current.worker === worker else { return }
            guard !Task.isCancelled else {
                if let retained = self.task(id: id), [.running, .waitingForInput, .waitingForPermission].contains(retained.status) {
                    self.running[id]?.handle = .returnedVoice
                } else { self.running[id] = nil }
                return
            }
            guard self.finishVoiceObjective(id: work.id, outcome: outcome) else {
                // Exact return is a local observation; the rejected stored result
                // remains uncertain. Release model/work/task references immediately.
                self.running[id]?.handle = .returnedVoice
                return
            }
            if outcome.status == .waitingForInput {
                var pending = current
                pending.task = nil
                self.running[id]?.handle = .voice(pending)
            } else {
                // Completed/failed owners have no resumable work to retain.
                self.running[id] = nil
            }
            coordinator?.voiceWorkerFinished(id: work.id, request: work.original, outcome: outcome)
        }
        running[id] = RunningWorker(handle: .voice(VoiceWorkerSnapshot(id: work.id,
            work: work, worker: worker, task: operation, coordinator: coordinator, bridge: bridge)))
        return true
    }

    /// Retention authority only, including cancellation pending actual return.
    /// This grants no effect, result, permission or health authority.
    func hasRetainedVoiceOperation(work: VoiceConversationWork, worker: RealtimeAgent, bridge: TaskBridge) -> Bool {
        guard let live = voiceWorkerSnapshot(id: work.id), live.work === work,
              live.worker === worker, live.bridge === bridge, live.task != nil else { return false }
        return true
    }

    func voiceWorkerSnapshot(id: UUID) -> VoiceWorkerSnapshot? {
        guard case .voice(let value)? = running[id.uuidString]?.handle else { return nil }
        return value
    }
    /// Payload-free lookup over the SAME live slot, not a second owner/index.
    func liveVoiceRevision(id: UUID) -> Int? {
        guard let live = voiceWorkerSnapshot(id: id), live.task?.isCancelled == false,
              let row = task(id: id.uuidString), row.source == "voice",
              [.running, .waitingForPermission].contains(row.status),
              case .voice(let session, _)? = row.origin,
              AgentCaptureController.shared.isSessionActive,
              AgentCaptureController.shared.sessionID == session,
              live.work.revision == row.revision else { return nil }
        return row.revision
    }
    /// The actual owner appends to the SAME retained work before primary admission.
    /// Refusal keeps newer local revision/current input held; no replacement worker.
    func reviseVoiceWorker(id: UUID, text: String, coordinator: VoiceConversationCoordinator, bridge: TaskBridge, userWords: String? = nil) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ownsVoiceWorker(id: id, coordinator: coordinator, bridge: bridge),
              let live = voiceWorkerSnapshot(id: id), live.task?.isCancelled == false,
              let row = task(id: id.uuidString), [.running, .waitingForPermission].contains(row.status),
              case .voice(let session, _)? = row.origin,
              AgentCaptureController.shared.isSessionActive,
               (AgentCaptureController.shared.sessionID == session
                || (row.status == .waitingForPermission
                    && bridge.pendingApproval(sessionID: AgentCaptureController.shared.sessionID)?.task == TaskID(id))) else { return false }
        let approvalRecipient = row.status == .waitingForPermission
            ? bridge.pendingApproval(sessionID: AgentCaptureController.shared.sessionID)?.recipient : nil
        let obsolete = PermissionGate.shared.pending.flatMap { $0.taskID == row.id ? $0.id : nil }
        let instruction = userWords.map { $0 == text ? text : text + "\n(The person's exact words: " + $0 + ")" } ?? text
        live.work.append(instruction)
        if obsolete != nil { bridge.noteApprovalRevision(TaskID(id)) }
        PermissionGate.shared.cancelPending(taskID: row.id)
        let saved = recordVoiceRevision(id: id, revision: live.work.revision, permissionRecipientSession: approvalRecipient, userWords: userWords)
        if saved { VoiceSession.shared.send(.task(.revised(TaskID(id), revision: live.work.revision))) }
        return saved
    }

    /// Positive approval authority comes from the same current Task/row only.
    func managedVoiceApprovalOwner(requestTaskID: String?) -> (id: TaskID, revision: Int)? {
        guard let requestTaskID, let id = UUID(uuidString: requestTaskID),
              let revision = liveVoiceRevision(id: id) else { return nil }
        return (TaskID(id), revision)
    }

    func ownsVoiceWorker(id: UUID, coordinator: VoiceConversationCoordinator, bridge: TaskBridge) -> Bool {
        guard let live = voiceWorkerSnapshot(id: id) else { return false }
        return live.coordinator === coordinator && live.bridge === bridge
    }
    func voiceWorkerForCoordinator(id: UUID, coordinator: VoiceConversationCoordinator) -> VoiceWorkerSnapshot? {
        guard let live = voiceWorkerSnapshot(id: id), live.coordinator === coordinator else { return nil }
        return live
    }
    func liveVoiceTasks(coordinator: VoiceConversationCoordinator) -> [AgentTask] {
        tasks.filter { row in
            if row.hasVoiceOrigin, row.backend == AgentBackendKind.acp.rawValue,
               voiceJobOwner === coordinator, let live = running[row.id], !live.handle.isCancelled {
                return [.queued, .running, .waitingForPermission, .waitingForCompatibilityCLI, .waitingForInput].contains(row.status)
            }
            guard let id = UUID(uuidString: row.id),
                  let live = voiceWorkerForCoordinator(id: id, coordinator: coordinator), live.task?.isCancelled != true else { return false }
            return [.running, .waitingForInput, .waitingForPermission].contains(row.status)
        }.sorted { $0.createdAt < $1.createdAt }
    }
    /// SAME generic ACP slot; an unrelated Bridge cannot borrow the live conversation.
    func ownsVoiceACPWorker(id: UUID, coordinator: VoiceConversationCoordinator, bridge: TaskBridge) -> Bool {
        guard voiceJobOwner === coordinator, coordinator.taskBridge === bridge,
              let row = task(id: id.uuidString), row.hasVoiceOrigin, row.backend == "acp",
              case .worker? = running[row.id]?.handle else { return false }
        return true
    }
    @discardableResult
    func stopVoiceACPWorker(id: UUID, coordinator: VoiceConversationCoordinator, bridge: TaskBridge) -> Bool {
        guard ownsVoiceACPWorker(id: id, coordinator: coordinator, bridge: bridge),
              let current = task(id: id.uuidString),
              [.queued, .running, .waitingForPermission, .waitingForInput, .waitingForCompatibilityCLI].contains(current.status) else { return false }
        cancel(id.uuidString)
        return task(id: id.uuidString)?.status == .cancelled && lastPersistenceResult?.primaryCommitted == true
    }
    func voiceControlObservation(id: UUID) -> TaskControlObservation? {
        guard let handle = running[id.uuidString]?.handle else { return nil }
        if case .worker = handle, task(id: id.uuidString)?.hasVoiceOrigin == true,
           task(id: id.uuidString)?.backend == "acp", handle.isCancelled { return .cancelled }
        if case .returnedVoice = handle { return .returned }
        if case .voice(let value) = handle, value.task?.isCancelled == true { return .cancelled }
        return nil
    }
    func cancelVoiceWorker(id: UUID) -> Bool {
        guard let current = running[id.uuidString] else { return false }
        switch current.handle {
        case .voice(let value):
            value.worker.cancelVoiceObjective()
            value.task?.cancel()
        case .returnedVoice: break
        default: return false
        }
        let question = task(id: id.uuidString)?.pendingInteraction
        PermissionGate.shared.cancelPending(taskID: id.uuidString)
        // Retain the SAME cancelled operation until its actual return, even if
        // this primary commit fails; no worker may resume from the retained row.
        let saved = cancelVoiceObjective(id: id)
        PowerAssertionGuard.shared.release(for: id.uuidString)
        if case .input(let request)? = question { VoicePlaybackDelivery.shared.withdrawQuestion(TaskID(id), requestID: request.id) }
        if voiceWorkerSnapshot(id: id)?.task == nil { running[id.uuidString] = nil }
        VoiceSession.shared.send(.task(.cancelled(TaskID(id))))
        return saved
    }

    /// A current live voice work revision uses the SAME canonical primary owner.
    @discardableResult
    func recordVoiceRevision(id: UUID, revision: Int, permissionRecipientSession: UUID? = nil, userWords: String? = nil) -> Bool {
        guard let current = task(id: id.uuidString), current.source == "voice",
              [.running, .waitingForPermission].contains(current.status),
              case .voice(let session, _)? = current.origin,
              AgentCaptureController.shared.isSessionActive,
              (AgentCaptureController.shared.sessionID == session
               || (current.status == .waitingForPermission
                   && permissionRecipientSession == AgentCaptureController.shared.sessionID)),
              let live = voiceWorkerSnapshot(id: id), live.task?.isCancelled == false,
              live.work.revision == revision,
              revision > current.revision else { return false }
        if current.status == .waitingForPermission {
            guard case .permission(let pending, _, let review?) = current.pendingInteraction,
                  pending.taskID == current.id, review.id == pending.id,
                  review.toolID == pending.toolID else { return false }
        }
        let expected = TaskWorkerWriteCondition(taskID: current.id, attempt: 0, leaseOwner: nil,
            status: current.status, voiceOrigin: current.origin, voiceRevision: current.revision,
            voicePermission: current.status == .waitingForPermission ? current.pendingInteraction : nil)
        let instructions = live.work.followUps.dropFirst(current.revision)
        guard instructions.count == revision - current.revision else { return false }
        let revisions = instructions.map {
            TaskJournalEventDraft(taskID: current.id, kind: .revisionRecorded, detail: $0, attempt: 0)
        }
        return update(id.uuidString, events: revisions, worker: expected) { row in
            row.revision = revision
            if let userWords { row.userWords = userWords }
            if current.status == .waitingForPermission {
                row.status = .running; row.pendingInteraction = nil; row.progress = "Working locally"
            }
        }.primaryCommitted
    }

    /// Existing unanswered question identity, not a generic instruction to restart.
    @discardableResult
    func resumeVoiceObjective(id: UUID, requestID: String, answer: String, sessionID: UUID? = nil, revision: Int? = nil) -> Bool {
        guard let sessionID, AgentCaptureController.shared.isSessionActive,
              AgentCaptureController.shared.sessionID == sessionID,
              let current = task(id: id.uuidString), current.source == "voice", current.status == .waitingForInput,
              case .voice(let ownerSession, _)? = current.origin, ownerSession == sessionID,
              case .input(let request) = current.pendingInteraction, request.taskID == current.id, request.id == requestID,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let live = voiceWorkerSnapshot(id: id) {
            guard live.task == nil, live.work.revision == current.revision else { return false }
        } else {
            guard voiceJobOwner == nil, running[id.uuidString] == nil else { return false }
        }
        guard revision == nil || (revision ?? 0) > current.revision else { return false }
        let expected = TaskWorkerWriteCondition(taskID: current.id, attempt: 0, leaseOwner: nil,
            status: current.status, voiceOrigin: current.origin, voiceRevision: current.revision,
            voiceInputRequestID: request.id)
        // The exact accepted answer advances one instruction before the Bridge
        // appends it to retained Work. Required facts share this primary commit.
        // Nil/jump compatibility revisions keep their existing metadata contract.
        let revisions: [TaskJournalEventDraft] = revision.map({ $0 > current.revision && $0 - current.revision == 1 }) == true
            ? [.init(taskID: current.id, kind: .revisionRecorded, detail: answer, attempt: 0)] : []
        let saved = update(id.uuidString, kinds: [.inputProvided], events: revisions, worker: expected) { task in
            task.status = .running; task.progress = "Working locally"
            task.pendingInteraction = nil; task.result = nil; task.failure = nil
            task.userWords = answer
            if let revision { task.revision = revision }
            // Reset only the positively owned question delivery in this exact resume.
            if case .voice? = current.origin { task.delivery = TaskDelivery.none; task.deliveryAttempts = 0 }
        }.primaryCommitted
        if saved && !AppRuntimeEnvironment.isSelfTestActive {
            AgentActivityStore.shared.update(taskID: id.uuidString, kind: .thinking, title: "Continuing your task")
        }
        return saved
    }

    /// The caller stops the exact live worker regardless of this durable result.
    /// Failed persistence retains the prior row; it never authorizes continued work.
    @discardableResult
    func cancelVoiceObjective(id: UUID) -> Bool {
        guard let current = task(id: id.uuidString), current.source == "voice",
              [.running, .waitingForInput, .waitingForPermission].contains(current.status) else { return false }
        let expected: TaskWorkerWriteCondition?
        if current.status == .waitingForPermission {
            guard case .voice? = current.origin,
                  case .permission(let request, _, let review?) = current.pendingInteraction,
                  request.taskID == current.id, review.id == request.id,
                  review.toolID == request.toolID else { return false }
            // Immediate live cancellation already happened. Refusal preserves the exact
            // saved proposal; it never supplies a later grant or resumes this owner.
            expected = TaskWorkerWriteCondition(taskID: current.id, attempt: 0, leaseOwner: nil,
                status: current.status, voiceOrigin: current.origin, voiceRevision: current.revision,
                voicePermission: current.pendingInteraction)
        } else { expected = nil } // Preserve existing running/input cancellation contracts.
        let saved = update(id.uuidString, worker: expected, transitionThrough: .cancelling) { task in
            task.status = .cancelled
            task.pendingInteraction = nil
            task.progress = "Cancelled"
        }
        guard saved.primaryCommitted else { return false }
        if !AppRuntimeEnvironment.isSelfTestActive { AgentActivityStore.shared.finish(taskID: id.uuidString, title: "Cancelled") }
        return true
    }

    func cancel(_ id: String) {
        // A public stop request cannot replace an already ended result.
        guard let row = task(id: id), !row.status.isTerminal else { return }
        // Immediate live control is independent of history/save admission.
        if let uuid = UUID(uuidString: id), voiceWorkerSnapshot(id: uuid) != nil {
            _ = cancelVoiceWorker(id: uuid)
            return
        }
        // Stop the SAME admitted scheduled operation immediately, even when its
        // durable cancellation is refused. Retain its slot until actual return;
        // a failed save still leaves the primary row's outcome unknown/running.
        let retainingCancelledOwner: Bool
        if case .typed(let live)? = running[id]?.handle {
            live.work.releaseTypedInput(); live.work.releaseTypedQuestion(); live.worker.cancelVoiceObjective(); live.task.cancel()
            retainingCancelledOwner = true
        } else if case .scheduled(let owner)? = running[id]?.handle {
            owner.cancel()
            retainingCancelledOwner = true
        } else if case .worker(let owner)? = running[id]?.handle,
                  let row = task(id: id), row.hasVoiceOrigin, row.backend == "acp" {
            // Existing generic ACP-by-voice operation: stop before even a refused
            // primary save and retain the SAME slot until its real callback return.
            owner.cancel()
            retainingCancelledOwner = true
        } else { retainingCancelledOwner = false }
        guard historyReadFailure == nil else { return }
        if PermissionGate.shared.hasRestoredRequest(taskID: id) {
            // This may be the visible card or a queued card. Its owner commits the
            // denied decision before the gate removes anything from either surface.
            PermissionGate.shared.cancelPending(taskID: id)
            guard let committed = task(id: id), committed.status == .cancelled,
                  committed.pendingInteraction == nil else { return }
            approvedCompatibilityTaskIDs.remove(id)
            approvedTaskIDs.remove(id)
            AgentActivityStore.shared.finish(taskID: id, title: "Cancelled")
            return
        }
        let current = task(id: id)
        let cancelCondition: TaskWorkerWriteCondition?
        if let current, hasWorkerAttemptRecord(current) {
            guard [.queued, .running, .recovering, .waitingForPermission, .waitingForInput].contains(current.status),
                  let durability = current.durability else { return }
            // A user can stop an old-owner saved task. This stored-row predicate
            // authorizes only the cancelled transition, never a live effect.
            if case .typed? = running[id]?.handle {
                // Stop request already reached the SAME Task. The durable stop
                // still requires its current revision and exact saved proposal.
                guard let expected = workerCondition(current, states: [current.status]) else { return }
                cancelCondition = expected
            } else {
                cancelCondition = TaskWorkerWriteCondition(taskID: id, attempt: durability.attempt,
                    leaseOwner: durability.leaseOwner, status: current.status)
            }
        } else { cancelCondition = nil }
        let admitted = update(id, worker: cancelCondition, transitionThrough: .cancelling) { task in
            task.status = .cancelled
            task.progress = "Cancelled"
            task.pendingInteraction = nil
        }
        guard admitted.primaryCommitted else { return }
        running[id]?.handle.cancel()
        PowerAssertionGuard.shared.release(for: id)
        if !retainingCancelledOwner { running[id] = nil }
        approvedCompatibilityTaskIDs.remove(id)
        approvedTaskIDs.remove(id)
        AgentActivityStore.shared.finish(taskID: id, title: "Cancelled")
    }

    /// Approves exactly one already parked ACP handshake failure. The backend will consume
    /// this token before entering ActionOrchestrator; it cannot authorize another run.
    func approveCompatibilityCLI(taskID: String) {
        guard historyReadFailure == nil else { return }
        guard let task = task(id: taskID),
              task.status == .waitingForCompatibilityCLI,
              ACPCompatibilityCLIBackend.request(for: task) != nil
        else { return }
        let admitted = update(taskID, kinds: [.permissionApproved]) { item in
            item.status = .queued
            item.progress = "Starting compatibility CLI once · weaker progress and permissions than ACP"
        }
        // A rejected save rolls back to the exact reviewable waiting row. Keep that
        // card available, and mint the one-shot token only after primary admission.
        guard admitted.primaryCommitted else { return }
        approvedCompatibilityTaskIDs.insert(taskID)
        running[taskID]?.handle.cancel()
        enqueueWorker(taskID)
    }

    func respondPermission(taskID: String, approved: Bool, duration: PermissionDuration = .once) {
        guard historyReadFailure == nil, let task = task(id: taskID),
              task.status == .waitingForPermission,
              case .permission(let request, _, _) = task.pendingInteraction else { return }
        // Restored approvals promise one exact retry. Do not silently turn a requested
        // standing grant into "once" or bypass the review/primary-commit gate.
        if approved, duration != .once { return }
        restorePendingInteractions()
        guard PermissionGate.shared.hasRestoredRequest(taskID: taskID) else { return }
        if approved {
            _ = PermissionGate.shared.respond(id: request.id, approved: true, duration: duration)
        } else {
            PermissionGate.shared.cancelPending(taskID: taskID)
        }
    }

    /// Called by the original task-bound producer before it leaves its permission
    /// request behind. A title alone cannot restore what the person was asked to approve.
    @discardableResult
    func parkPermission(_ request: PermissionRequest, origin: ActionOriginContext? = nil, review: ToolCallReview? = nil) -> Bool {
        guard historyReadFailure == nil, let id = request.taskID,
              let task = task(id: id), task.status == .running,
              request.toolID == task.tool, task.backend == AgentBackendKind.local.rawValue,
              isTypedOwner(task), origin?.isRemote != true,
              review == nil || (review?.id == request.id && review?.toolID == request.toolID) else { return false }
        return update(id) { item in
            item.pendingInteraction = .permission(request: request, origin: origin, review: review)
            item.status = .waitingForPermission
            item.progress = request.title
        }.primaryCommitted
    }

    /// Edits and confirmations are persisted by their existing review producer before
    /// it accepts a new visible value. A failed primary save leaves the old review intact.
    @discardableResult
    func persistPendingReview(taskID: String, requestID: String, review: ToolCallReview) -> Bool {
        guard historyReadFailure == nil, let task = task(id: taskID),
              task.status == .waitingForPermission, isTypedOwner(task),
              case .permission(let request, let origin, _) = task.pendingInteraction,
              request.id == requestID, review.id == requestID, request.taskID == taskID,
              review.toolID == request.toolID else { return false }
        if case .typed(let live)? = running[taskID]?.handle {
            guard !live.task.isCancelled, task.revision == live.work.revision else { return false }
            return updateWorker(task, states: [.waitingForPermission]) { item in
                item.pendingInteraction = .permission(request: request, origin: origin, review: review)
            }.primaryCommitted
        }
        return update(taskID) { item in
            item.pendingInteraction = .permission(request: request, origin: origin, review: review)
        }.primaryCommitted
    }

    /// Retains a question-only payload without guessing what an answer would change.
    /// The bound local-read producer below supplies the schema field for live continuation.
    @discardableResult
    func requestInput(taskID: String, question: String) -> Bool {
        guard historyReadFailure == nil, let task = task(id: taskID), task.status == .running,
              isTypedOwner(task), !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let request = TaskInputRequest(taskID: taskID, question: question)
        return parkInput(request).primaryCommitted
    }

    /// An incomplete bound local read asks its existing review question.
    /// Mutations, approved replays and independent owners keep their original refusal/review.
    @discardableResult
    func requestInput(taskID: String, parameter: String, toolID: String) -> Bool {
        guard let request = missingInputRequest(taskID: taskID, parameter: parameter, toolID: toolID) else { return false }
        return parkInput(request).primaryCommitted
    }

    func missingInputRequest(taskID: String, parameter: String, toolID: String) -> TaskInputRequest? {
        guard historyReadFailure == nil, let task = task(id: taskID), task.status == .running,
              supportsBoundInput(toolID: toolID, parameter: parameter, arguments: task.arguments),
              isTypedOwner(task), task.backend == AgentBackendKind.local.rawValue,
              task.pendingInteraction == nil, let name = task.tool,
              let tool = AgentToolRegistry.shared.tool(named: name), tool.id == toolID,
              tool.source == .native, tool.risk <= .read,
              tool.parameters.contains(where: { $0.name == parameter && $0.isRequired }),
              (task.arguments[parameter] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        guard let field = missingInputField(tool: tool, arguments: task.arguments, parameter: parameter),
              !field.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return TaskInputRequest(taskID: taskID, question: field.prompt, toolID: tool.id, argumentName: parameter)
    }

    /// Keep exact missing-file/text contracts and permit a typed directory choice.
    /// Never guess the search's default home root or replay a mutating question.
    func supportsBoundInput(toolID: String, parameter: String, arguments: [String: String]) -> Bool {
        if toolID == "filesystem.read", parameter == "path" { return true }
        if toolID == "filesystem.tree", parameter == "path" { return true }
        return toolID == "filesystem.search" && parameter == "query"
            && !(arguments["folder"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// One answer can continue only when that exact gap is the sole blocking issue.
    /// Other missing fields or placeholders need their existing complete review flow.
    func missingInputField(tool: AgentTool, arguments: [String: String], parameter: String) -> ToolCallField? {
        let review = ToolCallReviewBuilder.review(id: tool.id, tool: tool, arguments: arguments)
        guard review.blockers.count == 1, let field = review.blockers.first,
              field.name == parameter, field.isRequired, field.problem == .missing else { return nil }
        return field
    }

    func parkInput(_ request: TaskInputRequest) -> AgentTaskPersistenceResult {
        update(request.taskID) { item in
            item.pendingInteraction = .input(request)
            item.status = .waitingForInput
            item.progress = request.question
        }
    }

    /// Existing UI consumers can draw these exact requests and send the matching id
    /// back. Legacy title-only records deliberately supply no invented question.
    var pendingInputs: [TaskInputRequest] {
        guard historyReadFailure == nil else { return [] }
        return tasks.compactMap { task in
            guard task.status == .waitingForInput, isTypedOwner(task),
                  case .input(let request) = task.pendingInteraction,
                  request.taskID == task.id else { return nil }
            return request
        }
    }

    /// Called after application services are ready. The existing gate and review
    /// store remain the single card owner; no continuation from the old process survives.
    func restorePendingInteractions() {
        guard historyReadFailure == nil else { return }
        for task in tasks where task.status == .waitingForPermission {
            guard isTypedOwner(task), task.backend == AgentBackendKind.local.rawValue,
                  case .permission(let request, let origin, let review) = task.pendingInteraction,
                  request.taskID == task.id, request.toolID == task.tool,
                  origin?.isRemote != true else { continue }
            PermissionGate.shared.restore(request, review: review, onReviewChange: { [weak self] edited in
                self?.persistPendingReview(taskID: task.id, requestID: request.id, review: edited) ?? false
            }, onDecision: { [weak self] approved, arguments in
                self?.respondRestoredPermission(taskID: task.id, requestID: request.id,
                    approved: approved, arguments: arguments) ?? false
            })
        }
    }

    /// The card may dismiss itself only after this primary transition commits. A
    /// rejected save retains the original card and supplies no one-shot token.
    @discardableResult
    func respondRestoredPermission(taskID: String, requestID: String, approved: Bool,
                                   arguments: [String: String]) -> Bool {
        guard historyReadFailure == nil, let task = task(id: taskID),
              task.status == .waitingForPermission, isTypedOwner(task),
              task.backend == AgentBackendKind.local.rawValue,
              case .permission(let request, let origin, let review) = task.pendingInteraction,
              request.id == requestID, request.taskID == taskID,
              request.toolID == task.tool, origin?.isRemote != true else { return false }
        let exactArguments = review?.executionArguments(mergedOver: request.arguments) ?? request.arguments
        guard !approved || arguments == exactArguments else { return false }
        let admitted = update(taskID, kinds: [approved ? .permissionApproved : .permissionDenied]) { item in
            if approved {
                // Preserve all authorization pins that do not appear as editable fields.
                item.arguments = arguments.filter { !$0.key.hasPrefix("_") }
                for (key, value) in request.arguments where key.hasPrefix("_") {
                    item.arguments[key] = value
                }
                item.status = .queued
                item.progress = "Ready"
            } else {
                item.status = .cancelled
                item.failure = "Permission denied."
                item.pendingInteraction = nil
            }
        }
        guard admitted.primaryCommitted else { return false }
        if approved {
            approvedTaskIDs.insert(taskID)
            enqueueWorker(taskID)
        }
        return true
    }

    func isTypedOwner(_ task: AgentTask) -> Bool {
        ["user", "text", "selftest"].contains(task.source) && task.scheduleID == nil
    }

    /// Consumed by the local backend immediately before the exact approved retry fires.
    func hasCompatibilityApprovalForTesting(taskID: String) -> Bool {
        AppRuntimeEnvironment.isSelfTestActive && store.allowsHarnessPersistence && approvedCompatibilityTaskIDs.contains(taskID)
    }

    func consumePermissionApproval(taskID: String) -> Bool {
        approvedTaskIDs.remove(taskID) != nil
    }

    /// Read-only eligibility for the existing input card. It never supplies a binding
    /// for legacy questions or turns another owner's work into a local retry.
    func canRespondInput(taskID: String, requestID: String) -> Bool {
        inputField(taskID: taskID, requestID: requestID) != nil
    }

    func inputField(taskID: String, requestID: String) -> ToolCallField? {
        guard historyReadFailure == nil, let task = task(id: taskID),
              task.status == .waitingForInput,
              case .input(let request) = task.pendingInteraction,
              request.id == requestID, let tool = inputTool(task: task, request: request),
              let key = request.argumentName else { return nil }
        return missingInputField(tool: tool, arguments: task.arguments, parameter: key)
    }

    func inputAnswerProblem(taskID: String, requestID: String, text: String) -> String? {
        guard historyReadFailure == nil, let task = task(id: taskID),
              task.status == .waitingForInput, case .input(let request) = task.pendingInteraction,
              request.id == requestID, let tool = inputTool(task: task, request: request),
              let key = request.argumentName else { return "This saved question can’t safely continue. You can stop this task." }
        var arguments = task.arguments
        arguments[key] = text
        if let problem = ToolCallValidation.problem(tool: tool, arguments: arguments) { return problem }
        if missingInputField(tool: tool, arguments: task.arguments, parameter: key)?.kind == .folder {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: text, isDirectory: &directory), directory.boolValue else {
                return "Choose a folder that exists."
            }
        }
        return nil
    }

    func inputTool(task: AgentTask, request: TaskInputRequest) -> AgentTool? {
        guard let boundTool = request.toolID, let key = request.argumentName,
              supportsBoundInput(toolID: boundTool, parameter: key, arguments: task.arguments),
              isTypedOwner(task), task.backend == AgentBackendKind.local.rawValue,
              request.taskID == task.id, let name = task.tool,
              let tool = AgentToolRegistry.shared.tool(named: name), tool.id == boundTool,
              tool.source == .native, tool.risk <= .read,
              tool.parameters.contains(where: { $0.name == key && $0.isRequired }),
              (task.arguments[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              missingInputField(tool: tool, arguments: task.arguments, parameter: key) != nil
        else { return nil }
        if boundTool == "filesystem.tree", request.question != "Which folder?" { return nil }
        return tool
    }

}
