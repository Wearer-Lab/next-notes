import Foundation
import Observation

extension AgentTaskManager {
    @discardableResult
    func respondInput(taskID: String, text: String, requestID: String? = nil) -> Bool {
        guard historyReadFailure == nil,
              var task = task(id: taskID), task.status == .waitingForInput,
              case .input(let request) = task.pendingInteraction,
              requestID == request.id, let tool = inputTool(task: task, request: request),
              let key = request.argumentName else { return false }
        task.arguments[key] = text
        guard inputAnswerProblem(taskID: taskID, requestID: request.id, text: text) == nil else { return false }
        task.status = .queued
        task.pendingInteraction = nil
        let admitted = updateRecord(task, kinds: [.inputProvided])
        guard admitted.primaryCommitted else { return false }
        enqueueWorker(taskID)
        return true
    }

    func ownsLocalAttempt(_ task: AgentTask) -> Bool {
        isTypedOwner(task) && task.backend == AgentBackendKind.local.rawValue
    }

    /// Normal protocol attempts share the same existing slot; compatibility remains unbound.
    func ownsTypedACPAttempt(_ task: AgentTask) -> Bool {
        (isTypedOwner(task) || task.hasVoiceOrigin) && task.backend == AgentBackendKind.acp.rawValue
            && task.compatibilityCLI == nil && task.compatibilityCommand == nil
    }

    func ownsScheduledAttempt(_ task: AgentTask) -> Bool {
        task.source == AgentTask.scheduledSource && task.scheduleID != nil
            && ["local", "apple", "openrouter"].contains(task.backend)
            && task.durability?.runtimeClass == .scheduledResearch
    }

    func ownsWorkerAttempt(_ task: AgentTask) -> Bool {
        ownsLocalAttempt(task) || ownsTypedACPAttempt(task) || ownsScheduledAttempt(task)
    }

    func hasWorkerAttemptRecord(_ task: AgentTask) -> Bool {
        guard ownsWorkerAttempt(task), let durability = task.durability else { return false }
        return durability.hasTypedLocalAttemptRecord
    }

    func hasLocalAttemptRecord(_ task: AgentTask) -> Bool {
        guard ownsLocalAttempt(task), let durability = task.durability else { return false }
        return durability.hasTypedLocalAttemptRecord
    }

    func workerCondition(_ captured: AgentTask, states: [AgentTaskStatus]) -> TaskWorkerWriteCondition? {
        if captured.hasVoiceOrigin, captured.backend == AgentBackendKind.acp.rawValue {
            // Once admitted, background work survives capture/session closure.
            // Its exact captured row and SAME live Task still fence every callback.
            guard self.task(id: captured.id)?.origin == captured.origin,
                  let current = running[captured.id], !current.handle.isCancelled else { return nil }
        }
        guard hasWorkerAttemptRecord(captured), let durability = captured.durability,
              durability.attemptStartedAt != nil,
              durability.leaseOwner == String(ProcessInfo.processInfo.processIdentifier),
              let current = task(id: captured.id), states.contains(current.status),
              current.durability?.attempt == durability.attempt,
              current.durability?.leaseOwner == durability.leaseOwner else { return nil }
        let typedRevision: Int?
        if case .typed(let live)? = running[captured.id]?.handle {
            guard current.source == "text", current.origin == .typed,
                  live.work.id.uuidString == current.id else { return nil }
            typedRevision = current.revision
        } else { typedRevision = nil }
        return TaskWorkerWriteCondition(taskID: captured.id, attempt: durability.attempt,
            leaseOwner: durability.leaseOwner, status: current.status, typedRevision: typedRevision,
            typedPending: typedRevision == nil ? nil : current.pendingInteraction)
    }

    @discardableResult
    func updateWorker(_ captured: AgentTask, states: [AgentTaskStatus] = [.running],
                              transitionThrough: TaskState? = nil, mutate: (inout AgentTask) -> Void) -> AgentTaskPersistenceResult {
        if !ownsWorkerAttempt(captured) {
            // Expected late callbacks from an entered unbound backend can return
            // after a committed stop. Refuse here before the internal producer
            // assertion; a returned error must not replace the saved terminal row.
            guard let current = task(id: captured.id) else { return .loadFailed }
            guard !current.status.isTerminal else {
                lastPersistenceResult = .endedTask
                return .endedTask
            }
            guard states.contains(current.status) else {
                // A genuine late unbound return cannot finish a parked successor.
                // Reject expected external callback state before the core assertion.
                lastPersistenceResult = .invalidTransition
                return .invalidTransition
            }
            return update(captured.id, transitionThrough: transitionThrough, mutate: mutate)
        }
        guard let expected = workerCondition(captured, states: states) else { return .loadFailed }
        return update(captured.id, worker: expected, transitionThrough: transitionThrough, mutate: mutate)
    }

    func enqueueWorker(_ id: String) {
        // The same execution slot starts unbound; only primary admission binds it.
        running[id] = RunningWorker(handle: .worker(Task { @MainActor [weak self] in
            await self?.execute(id)
        }))
    }

    func releaseWorker(_ captured: AgentTask) {
        if !ownsWorkerAttempt(captured) { running[captured.id] = nil; return }
        // A queued explicit continuation may already own the next handle before its
        // asynchronous execute allocates the next attempt. Do not remove that handle.
        guard let current = task(id: captured.id), current.status != .queued,
              current.durability?.attempt == captured.durability?.attempt,
              current.durability?.leaseOwner == captured.durability?.leaseOwner,
              let binding = running[captured.id]?.binding,
              binding.attempt == captured.durability?.attempt,
              binding.leaseOwner == captured.durability?.leaseOwner,
              binding.startedAt == captured.durability?.attemptStartedAt else { return }
        running[captured.id] = nil
    }

    func execute(_ id: String) async {
        guard historyReadFailure == nil else { return }
        guard var task = task(id: id) else { return }
        guard !Task.isCancelled, task.status == .queued else {
            // A voice ACP operation can be cancelled synchronously before this
            // SAME Task first enters. There is no backend/peer to drain here.
            if Task.isCancelled, task.hasVoiceOrigin, task.backend == AgentBackendKind.acp.rawValue,
               case .worker(let queuedOperation)? = running[id]?.handle, queuedOperation.isCancelled,
               let voiceID = UUID(uuidString: id) {
                running[id] = nil
                if task.status == .cancelled {
                    VoiceSession.shared.send(.task(.cancelled(TaskID(voiceID))))
                } else {
                    voiceJobOwner?.voiceWorkerFinished(id: voiceID, request: task.objective,
                        outcome: .failed("I couldn't confirm the task's saved result."))
                }
            }
            return
        }
        let startCondition: TaskWorkerWriteCondition?
        if ownsWorkerAttempt(task) {
            var durability = task.durability ?? TaskDurability()
            guard durability.attempt < Int.max else { rejectStart(id, result: .sqlFailed); return }
            startCondition = TaskWorkerWriteCondition(taskID: id, attempt: durability.attempt,
                leaseOwner: durability.leaseOwner, status: .queued)
            durability.attempt += 1
            durability.leaseOwner = String(ProcessInfo.processInfo.processIdentifier)
            let began = progressDate()
            durability.attemptStartedAt = began
            durability.heartbeatAt = began
            durability.lastProgressAt = began
            let descriptor = task.tool.flatMap { AgentToolRegistry.shared.tool(named: $0) }
            durability.runtimeClass = ownsTypedACPAttempt(task) ? .acpWorker
                : (descriptor?.source == .native && descriptor?.namespace == .browser
                   ? .browserOrMCP : .localDeterministic)
            durability.resumePolicy = .neverAuto
            task.durability = durability
            if task.startedAt == nil { task.startedAt = began }
        } else { startCondition = nil }
        task.status = .running
        task.finishedAt = nil
        task.progress = "Starting…"
        let started = updateRecord(task, worker: startCondition)
        guard started.primaryCommitted else { rejectStart(id, result: started); return }
        if ownsWorkerAttempt(task), let metadata = task.durability,
           metadata.attempt > 0, let owner = metadata.leaseOwner,
           let began = metadata.attemptStartedAt {
            running[id]?.binding = TaskWorkerBinding(taskID: id, attempt: metadata.attempt,
                leaseOwner: owner, startedAt: began)
            if let observed = workerBinding(taskID: id) {
                Log.app.debug("Task worker admitted: attempt \(observed.attempt), owner \(observed.leaseOwner, privacy: .public)")
            }
        }
        var voiceTerminalObserved = false
        var voiceReturnFailure: String?
        defer {
            releaseWorker(task)
            // This is actual SAME operation return, not merely a cancelled token
            // or a refused SQL write. Stored uncertainty remains on the primary row.
            if task.hasVoiceOrigin, task.backend == AgentBackendKind.acp.rawValue,
               running[id] == nil, !voiceTerminalObserved, let voiceID = UUID(uuidString: id) {
                if self.task(id: id)?.status == .cancelled {
                    VoiceSession.shared.send(.task(.cancelled(TaskID(voiceID))))
                } else if Task.isCancelled || voiceReturnFailure != nil
                    || [.running, .failed].contains(self.task(id: id)?.status ?? .queued) {
                    let reason = voiceReturnFailure ?? self.task(id: id)?.failure
                        ?? "I couldn't confirm the task's saved result."
                    voiceJobOwner?.voiceWorkerFinished(id: voiceID, request: task.objective, outcome: .failed(reason))
                }
            }
            if AppRuntimeEnvironment.isSelfTestActive && store.allowsHarnessPersistence { backendExitForTesting?() }
        }

        do {
            let outcome: AgentTaskOutcome
            var usageIDs = ModelPassRecorder.correlation ?? UsageCorrelation()
            usageIDs.taskID = UsageLog.sanitiseTaskID(id)
            outcome = try await ModelPassRecorder.$correlation.withValue(usageIDs) {
                try await TaskEventJournal.$current.withValue(journalContext(taskID: id)) {
                    if AppRuntimeEnvironment.isSelfTestActive && store.allowsHarnessPersistence {
                        backendStartsForTesting += 1
                        try backendEntryForTesting?()
                    }
                    if task.backend == AgentBackendKind.acp.rawValue,
                       approvedCompatibilityTaskIDs.remove(id) != nil {
                        return try await ACPCompatibilityCLIBackend.submit(task, explicitApproval: true)
                    } else {
                        let backend = AgentBackendRegistry.shared.backend(named: task.backend)
                        return try await backend.submit(task)
                    }
                }
            }
            try Task.checkCancellation()
            // P1-5: nested tool calls park their reference and link on the ledger; fold
            // them in beside whatever the backend itself returned, and keep them on the
            // task so the terminal card can link them after a relaunch.
            if ownsWorkerAttempt(task), workerCondition(task, states: [.running]) == nil { return }
            let captured = AgentArtifactLedger.takeRecords(taskID: id)
            let finished = updateWorker(task) { item in
                item.status = outcome.status
                item.progress = outcome.progress
                item.result = outcome.result
                item.artifactRecords = AgentArtifact.merging(captured, into: outcome.artifactRecords)
                item.failure = outcome.failure
                item.pendingInteraction = nil
            }
            guard finished.primaryCommitted else {
                voiceReturnFailure = finished.diagnostic
                if let diagnostic = finished.diagnostic { announce(diagnostic) }
                return
            }
            if projectsActivity { AgentActivityStore.shared.finish(
                taskID: id,
                title: outcome.status == .completed ? (outcome.result ?? "Done") : (outcome.failure ?? "Failed")
            ) }
            let canonicalVoiceACP = task.hasVoiceOrigin && task.backend == AgentBackendKind.acp.rawValue
            let canonicalVoiceCompletion = canonicalVoiceACP && outcome.status == .completed
            if let result = outcome.result {
                announce(result, queueSpeech: !canonicalVoiceCompletion)
            } else if let failure = outcome.failure {
                announce(failure)
            }
            if canonicalVoiceACP, let voiceID = UUID(uuidString: id) {
                voiceJobOwner?.voiceWorkerFinished(id: voiceID, request: task.objective, outcome: outcome)
                voiceTerminalObserved = [.completed, .failed].contains(outcome.status)
                if canonicalVoiceCompletion {
                    if AppRuntimeEnvironment.isSelfTestActive, ["--selftest-voice-delivery", "--selftest-voice-work-lifecycle"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? ""), store.allowsHarnessPersistence {
                        completionDeliveryForTesting?(TaskID(voiceID))
                    }
                    if projectsActivity { _ = OutputScheduler.shared.enqueueCompletion(TaskID(voiceID)) }
                }
            }
            announceArtifacts(taskID: id)
        } catch is CancellationError {
            let cancelled = updateWorker(task, transitionThrough: .cancelling) { $0.status = .cancelled }
            if cancelled.primaryCommitted { announce("Cancelled.") }
        } catch let error as AgentError {
            if ownsWorkerAttempt(task), workerCondition(task, states: [.running, .waitingForPermission]) == nil { return }
            if case .missingArgument(let parameter, let toolID) = error,
               let request = missingInputRequest(taskID: id, parameter: parameter, toolID: toolID) {
                let admitted = updateWorker(task) { item in
                    item.pendingInteraction = .input(request)
                    item.status = .waitingForInput
                    item.progress = request.question
                }
                if admitted.primaryCommitted {
                    if projectsActivity { AgentActivityStore.shared.update(
                        taskID: id, kind: .waiting, title: "Waiting for your answer", detail: request.question
                    ) }
                } else {
                    let failure = admitted.diagnostic ?? "Your question couldn’t be saved. Nothing was run."
                    let failed = updateWorker(task) { item in item.status = .failed; item.failure = failure }
                    guard failed.primaryCommitted else { announce(failure); return }
                    if projectsActivity { AgentActivityStore.shared.finish(taskID: id, title: failure) }
                    announce(failure)
                }
                return
            }
            if case .acpHandshakeUnavailable(let request) = error {
                let parked = updateWorker(task) { item in
                    item.status = .waitingForCompatibilityCLI
                    item.progress = "ACP unavailable · compatibility CLI is optional"
                    item.failure = nil
                    item.compatibilityCommand = request.command
                    item.compatibilityCLI = request.cli
                    item.compatibilityDirectory = request.directory
                }
                guard parked.primaryCommitted else {
                    if let diagnostic = parked.diagnostic { announce(diagnostic) }
                    return
                }
                approvedCompatibilityTaskIDs.remove(id)
                if projectsActivity { AgentActivityStore.shared.update(
                    taskID: id,
                    kind: .waiting,
                    title: "ACP unavailable",
                    detail: "Compatibility mode requires a one-shot approval and has weaker progress and permissions."
                ) }
                return
            }
            if case .needsPermission(let title) = error {
                if ownsLocalAttempt(task), workerCondition(task, states: [.waitingForPermission]) != nil {
                    restorePendingInteractions()
                    return // The exact capture producer already committed this parked row.
                }
                let parked = updateWorker(task) { item in
                    item.status = .waitingForPermission
                    item.progress = title
                }
                guard parked.primaryCommitted else {
                    if let diagnostic = parked.diagnostic { announce(diagnostic) }
                    return
                }
                restorePendingInteractions()
                return
            }
            let failed = updateWorker(task, states: [.running, .waitingForPermission]) { item in
                item.status = .failed
                item.failure = error.localizedDescription
            }
            guard failed.primaryCommitted else {
                if let diagnostic = failed.diagnostic { announce(diagnostic) }
                return
            }
            voiceReturnFailure = error.localizedDescription
            if projectsActivity { AgentActivityStore.shared.finish(taskID: id, title: error.localizedDescription) }
            announce(error.localizedDescription)
        } catch {
            if ownsWorkerAttempt(task), workerCondition(task, states: [.running]) == nil { return }
            let failed = updateWorker(task) { item in
                item.status = .failed
                item.failure = error.localizedDescription
            }
            guard failed.primaryCommitted else {
                if let diagnostic = failed.diagnostic { announce(diagnostic) }
                return
            }
            voiceReturnFailure = error.localizedDescription
            announce(error.localizedDescription)
        }
    }

    /// Consume the existing legal table at the one mutation producer. The stored
    /// queued successor is an admitted input/approval continuation, not a restart.
    func allowsStateChange(from before: AgentTask, to next: AgentTask,
                                   kinds: [TaskEventKind], through: TaskState?) -> Bool {
        if before.status == next.status { return true }
        if before.status == .recovering {
            if next.status == .running, kinds == [.workerRecovered],
               before.source == "text", before.origin == .typed, before.backend == "local",
               next.source == before.source, next.origin == before.origin, next.backend == before.backend,
               before.pendingInteraction == nil, next.pendingInteraction == nil,
               before.revision == next.revision, let d = before.durability,
               d.attempt > 0, d.attempt < Int.max, next.durability?.attempt == d.attempt + 1,
               next.durability?.leaseOwner == String(ProcessInfo.processInfo.processIdentifier),
               next.durability?.attemptStartedAt != d.attemptStartedAt { return true }
            // Every other launch-held transition retains its prior contract.
            return through == .cancelling && next.status == .cancelled
        }
        guard let old = before.status.contractState, let new = next.status.contractState else { return false }
        if TaskState.legal[old]?.contains(new) == true { return true }
        if through == .cancelling || kinds.contains(.permissionDenied) {
            return new == .cancelled && TaskState.legal[old]?.contains(.cancelling) == true
                && TaskState.legal[.cancelling]?.contains(new) == true
        }
        guard next.status == .queued, TaskState.legal[old]?.contains(.running) == true else { return false }
        if before.status == .waitingForInput, kinds.contains(.inputProvided),
           case .input(let request) = before.pendingInteraction {
            return request.taskID == before.id && next.pendingInteraction == nil
        }
        if before.status == .waitingForPermission, kinds.contains(.permissionApproved),
           case .permission(let request, _, _) = before.pendingInteraction {
            return request.taskID == before.id && next.pendingInteraction == before.pendingInteraction
        }
        return before.status == .waitingForCompatibilityCLI && kinds.contains(.permissionApproved)
            && ACPCompatibilityCLIBackend.request(for: before) != nil
    }

    /// Intentional legal-table probes only over a real admitted isolated voice row.
    /// This does not create work, manufacture a state owner or suppress public errors.
    func transitionForTesting(id: UUID, status: AgentTaskStatus) -> Bool? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-work-lifecycle",
              store.allowsHarnessPersistence, task(id: id.uuidString)?.hasVoiceOrigin == true else { return nil }
        return update(id.uuidString, assertInvalidTransition: false) { $0.status = status }.primaryCommitted
    }

    @discardableResult
    func update(_ id: String, kinds: [TaskEventKind] = [], events: [TaskJournalEventDraft] = [],
                        worker: TaskWorkerWriteCondition? = nil, activityOnly: Bool = false,
                        assertInvalidTransition: Bool = true, transitionThrough: TaskState? = nil, mutate: (inout AgentTask) -> Void) -> AgentTaskPersistenceResult {
        guard historyReadFailure == nil else { return .loadFailed }
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return .loadFailed }
        let before = tasks[index]
        let expected = worker ?? (hasWorkerAttemptRecord(before)
            ? TaskWorkerWriteCondition(taskID: before.id, attempt: before.durability!.attempt,
                leaseOwner: before.durability!.leaseOwner, status: before.status) : nil)
        var proposed = before
        mutate(&proposed)
        guard !before.status.isTerminal || proposed.status == before.status else {
            // Public stale callbacks are checked at their boundary. Reaching this
            // internal fence is a producer programming error; never write it.
            Log.app.error("Refused ended task transition: \(before.status.rawValue, privacy: .public) to \(proposed.status.rawValue, privacy: .public)")
            lastPersistenceResult = .endedTask
            #if DEBUG
            assertionFailure("An ended task cannot change state")
            #endif
            return .endedTask
        }
        guard allowsStateChange(from: before, to: proposed, kinds: kinds, through: transitionThrough) else {
            Log.app.error("Refused task transition: \(before.status.rawValue, privacy: .public) to \(proposed.status.rawValue, privacy: .public)")
            lastPersistenceResult = .invalidTransition
            #if DEBUG
            if assertInvalidTransition { assertionFailure("Task transition is not legal") }
            #endif
            return .invalidTransition
        }
        tasks[index] = proposed
        // Reuse the genuine transition event; display metadata must not consume a
        // second worker/activity clock observation or manufacture another event.
        let transitions = transitionEvents(from: before, to: tasks[index], kinds: kinds)
        if before.status != .running, tasks[index].status == .running, tasks[index].startedAt == nil {
            tasks[index].startedAt = transitions.first { $0.kind == .workerStarted }?.at
        }
        let terminal: Set<AgentTaskStatus> = [.completed, .failed, .cancelled]
        if !terminal.contains(before.status), terminal.contains(tasks[index].status) {
            tasks[index].finishedAt = transitions.first {
                [.jobCompleted, .jobFailed, .jobCancelled].contains($0.kind)
            }?.at
        }
        let result = persist(events: transitions + events,
                             worker: expected, activityBefore: activityOnly ? before : nil)
        if !result.primaryCommitted { tasks[index] = before }
        return result
    }

    @discardableResult
    func updateRecord(_ task: AgentTask, kinds: [TaskEventKind] = [],
                              worker: TaskWorkerWriteCondition? = nil) -> AgentTaskPersistenceResult {
        update(task.id, kinds: kinds, worker: worker) { $0 = task }
    }

    func rejectStart(_ id: String, result: AgentTaskPersistenceResult) {
        // One-shot approvals cannot survive a rejected admission/start as a later grant.
        approvedTaskIDs.remove(id)
        approvedCompatibilityTaskIDs.remove(id)
        running[id] = nil
        if let index = tasks.firstIndex(where: { $0.id == id }) {
            tasks[index].status = .failed
            tasks[index].failure = result.diagnostic
        }
        if projectsActivity { AgentActivityStore.shared.finish(taskID: id, title: result.diagnostic ?? "Could not start") }
        if let row = task(id: id), row.hasVoiceOrigin, row.backend == AgentBackendKind.acp.rawValue,
           let voiceID = UUID(uuidString: id) {
            voiceJobOwner?.voiceWorkerFinished(id: voiceID, request: row.objective,
                outcome: .failed(result.diagnostic ?? "I couldn't start that task."))
        }
        if let diagnostic = result.diagnostic { announce(diagnostic) }
    }

    func creationEvents(_ task: AgentTask) -> [TaskJournalEventDraft] {
        let attempt = task.durability?.attempt ?? 0
        var events = [TaskJournalEventDraft(taskID: task.id, kind: .jobCreated, attempt: attempt)]
        // A scheduled/voice producer can hand us work already started; no invented
        // terminal event for an imported completed history row.
        if task.status == .running { events.append(TaskJournalEventDraft(taskID: task.id, kind: .workerStarted, attempt: attempt)) }
        return events
    }

    func transitionEvents(from before: AgentTask, to task: AgentTask,
                                  kinds: [TaskEventKind]) -> [TaskJournalEventDraft] {
        var result = kinds
        if task.status != before.status {
            switch task.status {
            case .running: result.append(.workerStarted)
            case .recovering: result.append(.recoveryHeld)
            case .waitingForPermission, .waitingForCompatibilityCLI: result.append(.permissionRequested)
            case .waitingForInput: result.append(.inputRequested)
            case .completed: result.append(.jobCompleted)
            case .failed: result.append(.jobFailed)
            case .cancelled: result.append(.jobCancelled)
            case .queued: break // Approval/input producers supply their factual reason.
            }
        }
        let attempt = task.durability?.attempt ?? 0
        var events = result.map { kind in
            var event = TaskJournalEventDraft(taskID: task.id, kind: kind, attempt: attempt)
            if kind == .workerStarted, hasWorkerAttemptRecord(task), let began = task.durability?.attemptStartedAt {
                event.at = began
            }
            return event
        }
        let added = task.artifacts.filter { !before.artifacts.contains($0) }
        if !added.isEmpty {
            events.append(TaskJournalEventDraft(taskID: task.id, kind: .artifactCaptured,
                detail: "count:\(added.count)", attempt: attempt))
        }
        return events
    }

    func journalContext(taskID: String) -> TaskJournalContext? {
        guard let task = task(id: taskID) else { return nil }
        let typedOperation = UUID(uuidString: taskID).flatMap { typedWorkerSnapshot(id: $0)?.task }
        let origin: ActionOriginContext?
        let restoredPermission: PermissionRequest?
        let restoredArguments: [String: String]?
        if case .permission(let request, let savedOrigin, let review) = task.pendingInteraction {
            origin = savedOrigin
            restoredPermission = request
            restoredArguments = review?.executionArguments(mergedOver: request.arguments) ?? request.arguments
        } else {
            origin = nil
            restoredPermission = nil
            restoredArguments = nil
        }
        let capture: (@MainActor @Sendable (PermissionRequest, ActionOriginContext?, ToolCallReview?) -> Bool)?
        if case .typed(let live)? = running[taskID]?.handle {
            capture = { [weak self, weak work = live.work, weak worker = live.worker] request, origin, review in
                guard let self, let work, let worker, request.taskID == taskID,
                      let current = self.task(id: taskID), current.status == .running,
                      let slot = self.typedWorkerSnapshot(id: work.id), slot.work === work,
                      slot.worker === worker, !slot.task.isCancelled,
                      current.revision == work.revision, origin?.isRemote != true,
                      let review, review.id == request.id, review.toolID == request.toolID else { return false }
                guard let typedOperation, slot.task == typedOperation else { return false }
                let saved = self.updateWorker(current) { item in
                    item.tool = request.toolID
                    item.pendingInteraction = .permission(request: request, origin: origin, review: review)
                    item.status = .waitingForPermission; item.progress = request.title
                }.primaryCommitted
                if saved {
                    ToolCallReviewStore.shared.setPersistenceHandler(id: request.id) { [weak self] edited in
                        self?.persistPendingReview(taskID: taskID, requestID: request.id, review: edited) ?? false
                    }
                }
                return saved
            }
        } else if isTypedOwner(task), task.backend == AgentBackendKind.local.rawValue, task.tool != nil {
            capture = { [weak self] request, origin, review in
                guard request.taskID == taskID, let self, let current = self.task(id: taskID) else { return false }
                if self.hasLocalAttemptRecord(task), self.workerCondition(task, states: [.running]) == nil { return false }
                // A nested or independently owned request keeps its existing caller;
                // this hook supplies no storage/recovery proof for that operation.
                guard request.toolID == current.tool, origin?.isRemote != true else { return true }
                if !self.hasLocalAttemptRecord(task) { return self.parkPermission(request, origin: origin, review: review) }
                guard request.toolID == current.tool, request.taskID == taskID,
                      review == nil || (review?.id == request.id && review?.toolID == request.toolID) else { return false }
                return self.updateWorker(task) { item in
                    item.pendingInteraction = .permission(request: request, origin: origin, review: review)
                    item.status = .waitingForPermission
                    item.progress = request.title
                }.primaryCommitted
            }
        } else { capture = nil }
        let validity: (@MainActor @Sendable () -> Bool)?
        if hasWorkerAttemptRecord(task) {
            validity = { [weak self] in
                guard let self, let worker = self.running[taskID], !worker.handle.isCancelled,
                      let binding = worker.binding, binding.taskID == taskID,
                      binding.attempt == task.durability?.attempt,
                      binding.leaseOwner == task.durability?.leaseOwner,
                      binding.startedAt == task.durability?.attemptStartedAt,
                      let expected = self.workerCondition(task, states: [.running]) else { return false }
                if let typedOperation {
                    guard let id = UUID(uuidString: taskID), self.typedWorkerSnapshot(id: id)?.task == typedOperation else { return false }
                }
                if AppRuntimeEnvironment.isSelfTestActive && !self.store.allowsHarnessPersistence { return true }
                let observed = self.store.workerPrimaryObservation(expected)
                // Primary acceptance is authority only while this exact live handle remains bound.
                guard let currentWorker = self.running[taskID], !currentWorker.handle.isCancelled,
                      currentWorker.binding == binding else { return false }
                self.running[taskID]?.primaryObservation = observed
                if let cached = self.running[taskID]?.primaryObservation {
                    Log.app.debug("Task primary check: attempt \(binding.attempt), outcome \(cached.outcome.rawValue, privacy: .public)")
                }
                return observed.outcome == .accepted
            }
        } else { validity = nil }
        let observeACPSession: (@MainActor @Sendable (ACPSession) -> Void)?
        if ownsTypedACPAttempt(task) {
            observeACPSession = { [weak self] session in
                guard let self, let binding = self.workerBinding(taskID: taskID),
                      binding.attempt == task.durability?.attempt,
                      binding.leaseOwner == task.durability?.leaseOwner,
                      binding.startedAt == task.durability?.attemptStartedAt,
                      self.running[taskID]?.acpSession == nil else { return }
                self.running[taskID]?.acpSession = session
            }
        } else { observeACPSession = nil }
        let observeToolInvocation: (@MainActor @Sendable (UUID, String, Bool) -> Void)?
        if hasLocalAttemptRecord(task) {
            observeToolInvocation = { [weak self] receiptID, toolID, entered in
                guard let self, let binding = self.workerBinding(taskID: taskID),
                      binding.attempt == task.durability?.attempt,
                      binding.leaseOwner == task.durability?.leaseOwner,
                      binding.startedAt == task.durability?.attemptStartedAt,
                      let prior = self.running[taskID]?.toolBackingObservation,
                      prior.binding == binding, prior.receiptID == receiptID,
                      prior.toolID == toolID, prior.state == .entryAdmitted else { return }
                self.running[taskID]?.toolBackingObservation?.invocationInFlight = entered
                if AppRuntimeEnvironment.isSelfTestActive, self.store.allowsHarnessPersistence,
                   let observed = self.running[taskID]?.toolBackingObservation {
                    self.toolInvocationForTesting?(observed)
                }
            }
        } else { observeToolInvocation = nil }
        return TaskJournalContext(taskID: taskID, attempt: task.durability?.attempt ?? 0, record: { [weak self] event in
            guard event.taskID == taskID, let self, self.task(id: taskID) != nil else { return false }
            if let typedOperation {
                guard let id = UUID(uuidString: taskID), self.typedWorkerSnapshot(id: id)?.task == typedOperation else { return false }
            }
            if self.hasWorkerAttemptRecord(task) {
                if self.ownsScheduledAttempt(task) {
                    guard let worker = self.running[taskID], !worker.handle.isCancelled,
                          let binding = worker.binding, binding.attempt == task.durability?.attempt,
                          binding.leaseOwner == task.durability?.leaseOwner,
                          binding.startedAt == task.durability?.attemptStartedAt else { return false }
                }
                let states: [AgentTaskStatus]
                switch event.kind {
                case .heartbeat:
                    guard self.ownsTypedACPAttempt(task), event.detail == "acp.activity",
                          let worker = self.running[taskID], !worker.handle.isCancelled,
                          let binding = worker.binding, binding.taskID == taskID,
                          binding.attempt == task.durability?.attempt,
                          binding.leaseOwner == task.durability?.leaseOwner,
                          binding.startedAt == task.durability?.attemptStartedAt else { return false }
                    states = [.running]
                case .permissionRequested, .permissionApproved, .permissionDenied:
                    // A primary row alone cannot authorize a released or cancelled
                    // callback. Check its exact existing live handle before the same
                    // worker-conditioned permission transaction, including waiting.
                    guard let worker = self.running[taskID], !worker.handle.isCancelled,
                          let binding = worker.binding, binding.taskID == taskID,
                          binding.attempt == task.durability?.attempt,
                          binding.leaseOwner == task.durability?.leaseOwner,
                          binding.startedAt == task.durability?.attemptStartedAt else { return false }
                    states = [.running, .waitingForPermission]
                default: states = [.running]
                }
                guard event.attempt == task.durability?.attempt,
                      let expected = self.workerCondition(task, states: states) else { return false }
                if case .typed(let live)? = self.running[taskID]?.handle,
                   event.kind == .permissionApproved || event.kind == .permissionDenied {
                    guard let current = self.task(id: taskID), current.status == .waitingForPermission,
                          current.revision == live.work.revision,
                          case .permission(let request, _, _) = current.pendingInteraction,
                          request.taskID == taskID else { return false }
                    return self.update(taskID, events: [event], worker: expected) { item in
                        item.status = .running; item.pendingInteraction = nil; item.progress = "Working"
                    }.primaryCommitted
                }
                if event.kind == .heartbeat {
                    let prior = self.task(id: taskID)?.durability
                    let now = max(self.progressDate(), max(prior?.heartbeatAt ?? .distantPast,
                                                          prior?.lastProgressAt ?? .distantPast))
                    var stamped = event
                    stamped.at = now
                    return self.update(taskID, events: [stamped], worker: expected, activityOnly: true) { item in
                        item.durability?.heartbeatAt = now
                        item.durability?.lastProgressAt = now
                    }.primaryCommitted
                }
                if event.kind == .toolStarted || event.kind == .toolCompleted {
                    let prior = self.task(id: taskID)?.durability
                    if event.kind == .toolStarted {
                        guard let id = event.receiptID,
                              let receipt = (self.receiptStore ?? .shared).receipt(for: id),
                              receipt.taskID == taskID, receipt.taskAttempt == expected.attempt,
                              receipt.taskLeaseOwner == expected.leaseOwner,
                              receipt.status == .fired, receipt.events.last?.stage == .fired,
                              receipt.toolID == event.detail,
                              receipt.preparedAction?.id == id,
                              receipt.preparedAction?.routing.taskID == taskID,
                              receipt.preparedAction?.intentID == receipt.intentID,
                              receipt.preparedAction?.executionPlan.toolID == receipt.toolID,
                              prior?.receiptIDs.contains(id.uuidString) == false else { return false }
                    }
                    let now = max(self.progressDate(), max(prior?.heartbeatAt ?? .distantPast,
                                                          prior?.lastProgressAt ?? .distantPast))
                    var stamped = event
                    stamped.at = now
                    // Return/throw is a live boundary fact even when its save rejects.
                    if event.kind == .toolCompleted { self.observeToolBacking(event, captured: task) }
                    let admitted = self.update(taskID, events: [stamped], worker: expected) { item in
                        item.durability?.heartbeatAt = now
                        item.durability?.lastProgressAt = now
                        if event.kind == .toolStarted, let id = event.receiptID {
                            item.durability?.receiptIDs.append(id.uuidString)
                        }
                    }.primaryCommitted
                    if admitted, event.kind == .toolStarted { self.observeToolBacking(event, captured: task) }
                    return admitted
                }
                return self.persist(events: [event], worker: expected).primaryCommitted
            }
            return self.persist(events: [event]).primaryCommitted
        }, isStillValid: validity, capturePermission: capture, consumePermissionApproval: { [weak self] in
            guard let self else { return false }
            if self.hasWorkerAttemptRecord(task),
               self.workerCondition(task, states: [.running]) == nil { return false }
            return self.consumePermissionApproval(taskID: taskID)
        }, restoredOrigin: origin, restoredPermission: restoredPermission, restoredArguments: restoredArguments,
           receiptStore: receiptStore, leaseOwner: hasWorkerAttemptRecord(task) ? task.durability?.leaseOwner : nil,
           observeACPSession: observeACPSession, observeToolInvocation: observeToolInvocation)
    }

    func progressDate() -> Date {
        if AppRuntimeEnvironment.isSelfTestActive, let clock = progressDateForTesting, store.allowsHarnessPersistence {
            return clock()
        }
        return Date()
    }

    @discardableResult
    func persist(events: [TaskJournalEventDraft] = [], worker: TaskWorkerWriteCondition? = nil,
                         activityBefore: AgentTask? = nil) -> AgentTaskPersistenceResult {
        guard historyReadFailure == nil else { return .loadFailed }
        // Existing uninjected harness simulations never write the owner store. This
        // accepted simulation result is not evidence of a durable production commit.
        guard !AppRuntimeEnvironment.isSelfTestActive || store.allowsHarnessPersistence else { return .saved }
        let result: AgentTaskPersistenceResult
        if let before = activityBefore, let worker, events.count == 1 {
            result = store.saveActivity(tasks, before: before, event: events[0], worker: worker)
        } else {
            result = store.save(tasks, events: events, worker: worker)
        }
        lastPersistenceResult = result
        if let diagnostic = result.diagnostic {
            if AppRuntimeEnvironment.isSelfTestActive { SelfTest.diagnostic("TASK_PERSISTENCE_DIAGNOSTIC: \(diagnostic)") }
            else { Log.app.error("\(diagnostic, privacy: .public)") }
        }
        return result
    }

    /// Folds whatever the ledger holds for this run onto the task's artifact list.
    /// Called from `execute` and from `--selftest-tasks`'s browser-run fixture; the
    /// Only an accepted primary update consumes its copied links.
    func foldArtifacts(taskID: String) {
        guard historyReadFailure == nil else { return }
        let captured = AgentArtifactLedger.peekRecords(taskID: taskID)
        guard !captured.isEmpty else { return }
        let result = update(taskID) { item in
            item.artifactRecords = AgentArtifact.merging(captured, into: item.artifactRecords)
        }
        guard result.primaryCommitted else { return }
        AgentArtifactLedger.consumeRecords(taskID: taskID, records: captured)
    }

    /// Background work used to finish only in the task list. A failure the conversation
    /// never hears is the same shape as a turn that never replied.
    func announce(_ text: String, queueSpeech: Bool = true) {
        if AppRuntimeEnvironment.isSelfTestActive && store.allowsHarnessPersistence { announcementForTesting?(text) }
        if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-delivery",
           store.allowsHarnessPersistence, queueSpeech,
           let output = announcementOutputForTesting, output.permitsHarness {
            output.enqueue(text)
        }
        guard projectsActivity else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Tagged: a background result is content the user did not write, so the memory review
        // and a compaction summary never read it as the Agent's own words.
        AgentSession.shared.recordAssistant(trimmed, contextKind: AgentSession.backgroundTaskContextKind)
        AgentAuditLog.shared.record(kind: .reply, title: trimmed)
        IslandState.shared.showBackgroundAgentReply(trimmed)
        if queueSpeech { OutputScheduler.shared.enqueue(trimmed) }
    }

    /// The artifact half of a finished run, persisted in the conversation (P1-5).
    /// Never spoken: a URL read out loud is noise, and the links are for the result card.
    func announceArtifacts(taskID: String) {
        if AppRuntimeEnvironment.isSelfTestActive && store.allowsHarnessPersistence,
           let task = task(id: taskID), !task.artifacts.isEmpty {
            announcementForTesting?("fixture artifact announcement: \(task.artifacts.count)")
        }
        guard projectsActivity else { return }
        guard let task = task(id: taskID), !task.artifacts.isEmpty else { return }
        let lines = AgentActivityProjector.artifactHeading(for: task) + ":\n"
            + task.artifactRecords.map { "\u{2022} \(AgentActivityProjector.artifactLabel($0))" }.joined(separator: "\n")
        AgentSession.shared.recordAssistant(lines, contextKind: AgentSession.backgroundTaskContextKind)
        AgentAuditLog.shared.record(kind: .reply, title: "Saved \(task.artifacts.count) result\(task.artifacts.count == 1 ? "" : "s")")
        IslandState.shared.showBackgroundAgentReply(
            task.artifacts.count == 1 ? "Saved 1 result." : "Saved \(task.artifacts.count) results."
        )
    }
}
