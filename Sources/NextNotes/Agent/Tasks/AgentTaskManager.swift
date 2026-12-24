import Foundation
import Observation

/// Owns background work so the realtime conversation can keep going.
@MainActor
@Observable
final class AgentTaskManager {
    static weak var loaded: AgentTaskManager?
    static var sharedIfLoaded: AgentTaskManager? { loaded }
    static let shared: AgentTaskManager = {
        let manager = AgentTaskManager()
        loaded = manager
        return manager
    }()


    @ObservationIgnored weak var voiceJobOwner: VoiceConversationCoordinator?
    func bindVoiceJobOwner(_ owner: VoiceConversationCoordinator) -> Bool {
        guard voiceJobOwner == nil || voiceJobOwner === owner else { return false }
        voiceJobOwner = owner
        return true
    }
    func hasLiveVoiceCancellationOwner(id: UUID) -> Bool { running[id.uuidString] != nil }

    var tasks: [AgentTask] = []
    /// A storage failure is visible to diagnostics/UI without claiming both files committed.
    var lastPersistenceResult: AgentTaskPersistenceResult?
    /// Failed history initialization blocks all record writes and new execution.
    var historyReadFailure: String?
    struct VoiceWorkerSnapshot {
        let id: UUID
        let work: VoiceConversationWork
        let worker: RealtimeAgent
        var task: Task<Void, Never>?
        weak var coordinator: VoiceConversationCoordinator?
        weak var bridge: TaskBridge?
    }
    struct TypedWorkerSnapshot {
        let id: UUID
        let sessionID: UUID
        let work: VoiceConversationWork
        let worker: RealtimeAgent
        let task: Task<AgentTurn, Never>
        weak var bridge: TaskBridge?
    }
    enum WorkerHandle {
        case voice(VoiceWorkerSnapshot)
        case typed(TypedWorkerSnapshot)
        case returnedVoice
        case returnedTyped(UUID)
        case worker(Task<Void, Never>)
        case scheduled(Task<ScheduledRunOutcome, Never>)
        var isCancelled: Bool {
            switch self {
            case .voice(let value): value.task?.isCancelled == true
            case .typed(let value): value.task.isCancelled
            case .returnedVoice, .returnedTyped: false
            case .worker(let task): task.isCancelled
            case .scheduled(let task): task.isCancelled
            }
        }
        @MainActor func cancel() {
            switch self {
            case .voice(let value): value.worker.cancelVoiceObjective(); value.task?.cancel()
            case .typed(let value): value.worker.cancelVoiceObjective(); value.task.cancel()
            case .returnedVoice, .returnedTyped: break
            case .worker(let task): task.cancel()
            case .scheduled(let task): task.cancel()
            }
        }
    }
    /// Observation of the SAME sole live map; does not install or retain an owner.
    func voiceOwnedOperationForTesting(id: UUID) -> Task<Void, Never>? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-work-lifecycle" else { return nil }
        return voiceWorkerSnapshot(id: id)?.task
    }
    func voiceWorkHeldForTesting(id: UUID) -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-work-lifecycle" else { return false }
        return voiceWorkerSnapshot(id: id) != nil
    }

    struct RunningWorker {
        var handle: WorkerHandle
        var binding: TaskWorkerBinding? = nil
        var primaryObservation: TaskWorkerPrimaryObservation? = nil
        var toolBackingObservation: TaskWorkerToolBackingObservation? = nil
        weak var acpSession: ACPSession? = nil
    }
    @ObservationIgnored var running: [String: RunningWorker] = [:]
    /// A one-shot approval is intentionally not persisted as a standing grant. Keep the
    /// approval long enough for the exact queued retry to hand it to ActionOrchestrator.
    @ObservationIgnored var approvedTaskIDs: Set<String> = []
    /// A separate, in-memory one-shot token for the weaker ACP compatibility path.
    /// It is never persisted or represented as a permission grant.
    @ObservationIgnored var approvedCompatibilityTaskIDs: Set<String> = []
    @ObservationIgnored var backendStartsForTesting = 0
    @ObservationIgnored var backendEntryForTesting: (@MainActor () throws -> Void)?
    @ObservationIgnored var backendExitForTesting: (@MainActor () -> Void)?
    /// Nil normally; synchronous metadata acknowledgement on the same scope producer.
    @ObservationIgnored var toolInvocationForTesting: (@MainActor (TaskWorkerToolBackingObservation) -> Void)?
    @ObservationIgnored var announcementForTesting: (@MainActor (String) -> Void)?
    @ObservationIgnored var progressDateForTesting: (@MainActor () -> Date)?
    var preparedRepairAvailable = false
    @ObservationIgnored let store: AgentTaskStore
    // Optional: constructing the manager must not load the shared receipt history.
    @ObservationIgnored let receiptStore: ActionReceiptStore?
    var projectsActivity: Bool { !AppRuntimeEnvironment.isSelfTestActive || !store.allowsHarnessPersistence }

    init(store: AgentTaskStore = .shared, receiptStore: ActionReceiptStore? = nil) {
        self.store = store
        self.receiptStore = receiptStore
        do { tasks = try store.load() }
        catch {
            historyReadFailure = AgentTaskPersistenceResult.loadFailed.diagnostic
            lastPersistenceResult = .loadFailed
            preparedRepairAvailable = store.canRepairPreparedHistory
            if let diagnostic = historyReadFailure {
                if AppRuntimeEnvironment.isSelfTestActive { SelfTest.diagnostic("TASK_HISTORY_DIAGNOSTIC: \(diagnostic)") }
                else { Log.app.error("\(diagnostic, privacy: .public)") }
            }
            return
        }
        holdInterruptedTasks()
    }

    /// Display-only retained source metadata. Empty is unknown/unavailable, never no effect.
    /// Uses only an injected store or the SAME already-loaded singleton; no receipt decode.
    func basedOnReferences(taskID: String) -> [ActionContextReference] {
        guard historyReadFailure == nil, !AppRuntimeEnvironment.isSelfTestActive || receiptStore != nil,
              let task = task(id: taskID), let durability = task.durability,
              durability.attempt > 0, let owner = durability.leaseOwner, !owner.isEmpty,
              let receipts = receiptStore ?? ActionReceiptStore.sharedIfLoaded,
              let source = receipts.sourceObservation,
              [.missing, .readable, .partial].contains(source.loadQuality) else { return [] }
        // LAST load/admission quality, not CURRENT source or full effect coverage. No drawing I/O.
        // Follow the primary row's retained order and the SAME cached saved receipt objects.
        var references: [ActionContextReference] = []
        for id in durability.receiptIDs {
            guard let actionID = UUID(uuidString: id), actionID.uuidString == id,
                  let receipt = receipts.receipt(for: actionID),
                  receipt.taskID == taskID, receipt.taskAttempt == durability.attempt,
                  receipt.taskLeaseOwner == owner, receipt.preparedAction?.id == actionID,
                  receipt.intentID == receipt.intent.id,
                  receipt.preparedAction?.intentID == receipt.intentID,
                  receipt.preparedAction?.routing.taskID == taskID,
                  receipt.preparedAction?.evidence == receipt.intent.evidence else { continue }
            references.append(contentsOf: receipt.intent.evidence.filter {
                $0.kind == "mail" && $0.source == "mail" && !$0.value.isEmpty && $0.id == "mail:" + $0.value
            })
        }
        return references
    }

    /// Current admitted in-process handle metadata. It supplies no health,
    /// backend-session, effect, process-death or retry authority.
    func workerBinding(taskID: String) -> TaskWorkerBinding? {
        guard let worker = running[taskID], !worker.handle.isCancelled,
              let binding = worker.binding, let current = task(id: taskID),
              ownsWorkerAttempt(current), current.status == .running,
              current.durability?.attempt == binding.attempt,
              current.durability?.leaseOwner == binding.leaseOwner,
              current.durability?.attemptStartedAt == binding.startedAt else { return nil }
        return binding
    }

    /// Last primary check attached to this exact live handle; performs no read.
    /// Unknown/mismatch metadata grants no health, effect or retry authority.
    func workerPrimaryObservation(taskID: String) -> TaskWorkerPrimaryObservation? {
        guard let binding = workerBinding(taskID: taskID),
              let observed = running[taskID]?.primaryObservation,
              observed.expected.taskID == binding.taskID,
              observed.expected.attempt == binding.attempt,
              observed.expected.leaseOwner == binding.leaseOwner,
              observed.expected.status == .running else { return nil }
        return observed
    }

    /// LAST same-handle tool boundary metadata, not complete active-call coverage.
    /// Nil or returned never proves no effect, no active backing, or safe retry.
    /// No SQL/receipt read, save or validity check is performed by this getter.
    func workerToolBackingObservation(taskID: String) -> TaskWorkerToolBackingObservation? {
        guard let binding = workerBinding(taskID: taskID),
              let observed = running[taskID]?.toolBackingObservation,
              observed.binding == binding else { return nil }
        return observed
    }

    /// Sample the exact current owned Session, then reject a released/replaced
    /// binding across its actor hop. No SQL, receipt or LAST-cache health inference.
    func workerACPRuntimeObservation(taskID: String) async -> JSONRPCStdioObservation? {
        guard let binding = workerBinding(taskID: taskID),
              let session = running[taskID]?.acpSession else { return nil }
        let observed = await session.currentRuntimeObservation()
        guard workerBinding(taskID: taskID) == binding,
              running[taskID]?.acpSession === session else { return nil }
        return observed
    }

    /// Current Gate wait for this live task. Missing/released is unavailable;
    /// false covers only Gate approvals, not every kind of person interaction.
    func workerPermissionWait(taskID: String) -> Bool? {
        guard workerBinding(taskID: taskID) != nil else { return nil }
        return PermissionGate.shared.hasWaitingRequest(taskID: taskID)
    }

    /// Explicit off-path diagnostic: an actor sample followed by current primary/source
    /// metadata, not an atomic lease. No execution path waits on this observation.
    /// Unknown health/effect coverage never becomes a stale verdict or retry authority.
    func workerHeartbeatObservation(taskID: String, now: Date = Date()) async -> TaskWorkerHeartbeatObservation? {
        guard !AppRuntimeEnvironment.isSelfTestActive || store.allowsHarnessPersistence,
              let binding = workerBinding(taskID: taskID) else { return nil }
        let session = running[taskID]?.acpSession
        let runtime: JSONRPCStdioObservation?
        if let session { runtime = await session.currentRuntimeObservation() }
        else { runtime = nil }
        guard workerBinding(taskID: taskID) == binding,
              running[taskID]?.acpSession === session else { return nil }
        // Reuse the existing fail-fast authority/file binding probe; LAST metadata
        // and this manager's in-memory running row are not current SQL authority.
        let expected = TaskWorkerWriteCondition(taskID: taskID, attempt: binding.attempt,
            leaseOwner: binding.leaseOwner, status: .running)
        let primary = store.workerPrimaryObservation(expected)
        let waiting = PermissionGate.shared.hasWaitingRequest(taskID: taskID)
        let receipts: ActionReceiptCurrentSourceObservation?
        if let receiptStore {
            receipts = receiptStore.currentSourceObservation(taskID: taskID, attempt: binding.attempt,
                leaseOwner: binding.leaseOwner, receiptIDs: primary.durability?.receiptIDs ?? [])
        } else if !AppRuntimeEnvironment.isSelfTestActive {
            receipts = ActionReceiptStore.shared.currentSourceObservation(taskID: taskID, attempt: binding.attempt,
                leaseOwner: binding.leaseOwner, receiptIDs: primary.durability?.receiptIDs ?? [])
        } else { receipts = nil }
        let age: TaskHeartbeatAge?
        if primary.outcome == .accepted, let state = primary.state {
            age = TaskHeartbeat.classify(status: state, runtimeClass: primary.durability?.runtimeClass,
                heartbeatAt: primary.durability?.heartbeatAt, permissionWait: waiting, now: now)
        } else { age = nil }
        var evidence = TaskHeartbeatEvidence()
        if let runtime { evidence.processAlive = runtime.isRunning ? .yes : .no }
        // Only the exact named local backing-await scope supplies a positive tool fact.
        // End/nil is unknown: this slot is not a complete remote/descendant active set.
        if primary.outcome == .accepted,
           let invocation = workerToolBackingObservation(taskID: taskID),
           invocation.binding == binding, invocation.invocationInFlight {
            evidence.toolInFlight = .yes
        }
        // Open transport and pending outgoing requests do not prove session health,
        // and LAST entry/return does not cover every active tool or external effect.
        if receipts?.state == .matchingSource, receipts?.receipts.isEmpty == false {
            evidence.receiptCreated = .yes
        }
        let snapshot = TaskWorkerHeartbeatObservation(binding: binding, observedAt: Date(),
            primary: primary, runtime: runtime, permissionWait: waiting,
            lastToolBoundary: workerToolBackingObservation(taskID: taskID), receiptSource: receipts,
            age: age, evidence: evidence)
        Log.app.debug("Task heartbeat observation: primary \(primary.outcome.rawValue, privacy: .public), age \(age?.diagnosticName ?? "unknown", privacy: .public), process \(evidence.processAlive.rawValue, privacy: .public), receipt \(evidence.receiptCreated.rawValue, privacy: .public)")
        return snapshot
    }

    /// Log-only off-path consumer of the current exact worker observations. No task
    /// state, heartbeat, receipt or retry is changed. Nil normally; metadata only.
    @ObservationIgnored var heartbeatMonitorForTesting:
        (@MainActor (TaskWorkerHeartbeatObservation, String) -> Void)?

    /// Nil normally; admitted owner-beat metadata only, no payload or execution authority.
    @ObservationIgnored var periodicHeartbeatForTesting:
        (@MainActor (TaskWorkerBinding, Bool?) -> Void)?

    func monitorTaskHeartbeats(now: Date) async {
        guard historyReadFailure == nil,
              !AppRuntimeEnvironment.isSelfTestActive || store.allowsHarnessPersistence else { return }
        // Capture the SAME running map, not another registry or persisted owner PID.
        let bindings = running.keys.sorted().compactMap { workerBinding(taskID: $0) }
        for binding in bindings {
            guard !Task.isCancelled else { return }
            let session = running[binding.taskID]?.acpSession
            guard workerBinding(taskID: binding.taskID) == binding,
                  let observed = await workerHeartbeatObservation(taskID: binding.taskID, now: now),
                  observed.binding == binding,
                  workerBinding(taskID: binding.taskID) == binding,
                  running[binding.taskID]?.acpSession === session else { continue }
            let label = "primary=" + observed.primary.outcome.rawValue
                + " age=" + (observed.age?.diagnosticName ?? "unknown")
                + " process=" + observed.evidence.processAlive.rawValue
                + " session=" + observed.evidence.backendSessionAlive.rawValue
                + " tool=" + observed.evidence.toolInFlight.rawValue
                + " receipt=" + observed.evidence.receiptCreated.rawValue
            Log.app.debug("Task monitor: \(label, privacy: .public)")
            if AppRuntimeEnvironment.isSelfTestActive { heartbeatMonitorForTesting?(observed, label) }
            let admitted = recordPeriodicHeartbeat(observed, session: session, now: now)
            if AppRuntimeEnvironment.isSelfTestActive { periodicHeartbeatForTesting?(binding, admitted) }
        }
    }

    /// SAME existing scheduler pass. Nil means no eligible owner beat; no stale,
    /// health, progress, effect, retry or process-death verdict is supplied.
    func recordPeriodicHeartbeat(_ observed: TaskWorkerHeartbeatObservation,
                                         session: ACPSession?, now: Date) -> Bool? {
        guard !Task.isCancelled, historyReadFailure == nil,
              !AppRuntimeEnvironment.isSelfTestActive || store.allowsHarnessPersistence,
              workerBinding(taskID: observed.binding.taskID) == observed.binding,
              let session, running[observed.binding.taskID]?.acpSession === session,
              observed.primary.outcome == .accepted, observed.primary.state == .running,
              observed.primary.durability?.runtimeClass == .acpWorker,
              !observed.permissionWait,
              !PermissionGate.shared.hasWaitingRequest(taskID: observed.binding.taskID),
              let runtime = observed.runtime, runtime.processID > 0, runtime.isRunning,
              !runtime.transportClosed, !runtime.outputEOF, runtime.pendingRequestCount > 0,
              let previous = observed.primary.durability?.heartbeatAt,
              let window = TaskHeartbeat.ageWindowSeconds(for: .acpWorker),
              now.timeIntervalSinceReferenceDate.isFinite,
              previous.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSince(previous).isFinite,
              now.timeIntervalSince(previous) >= window / 4,
              let captured = task(id: observed.binding.taskID), ownsTypedACPAttempt(captured),
              let expected = workerCondition(captured, states: [.running]) else { return nil }
        // Preserve the actual progress stamp in the SAME conditioned durability-row
        // transaction. Its exact authority/row check remains primary admission.
        let event = TaskJournalEventDraft(taskID: captured.id, kind: .heartbeat,
            at: now, detail: "acp.periodic", attempt: observed.binding.attempt)
        return update(captured.id, events: [event], worker: expected, activityOnly: true) { item in
            item.durability?.heartbeatAt = now
        }.primaryCommitted
    }

    /// Record the LAST actual admitted entry/return under its captured handle.
    /// Completion is observed before its existing save, so rollback cannot invent an
    /// active backing after it returned. This grants no health/effect/retry authority.
    func observeToolBacking(_ event: TaskJournalEventDraft, captured: AgentTask) {
        guard let worker = running[captured.id], !worker.handle.isCancelled,
              let binding = worker.binding,
              binding.attempt == captured.durability?.attempt,
              binding.leaseOwner == captured.durability?.leaseOwner,
              binding.startedAt == captured.durability?.attemptStartedAt,
              event.taskID == binding.taskID, event.attempt == binding.attempt,
              let receiptID = event.receiptID else { return }
        let toolID: String
        let state: TaskWorkerToolBackingState
        switch event.kind {
        case .toolStarted:
            guard let detail = event.detail else { return }
            toolID = detail
            state = .entryAdmitted
        case .toolCompleted:
            guard let prior = running[captured.id]?.toolBackingObservation,
                  prior.binding == binding, prior.receiptID == receiptID,
                  prior.state == .entryAdmitted else { return }
            toolID = prior.toolID
            if event.detail == toolID + ":returned" { state = .backingReturned }
            else if event.detail == toolID + ":threw" { state = .backingThrew }
            else { return }
        default: return
        }
        guard let currentWorker = running[captured.id], !currentWorker.handle.isCancelled,
              currentWorker.binding == binding else { return }
        running[captured.id]?.toolBackingObservation = TaskWorkerToolBackingObservation(
            binding: binding, receiptID: receiptID, toolID: toolID, state: state)
        if let observed = running[captured.id]?.toolBackingObservation {
            Log.app.debug("Task backing observation: attempt \(observed.binding.attempt), state \(observed.state.rawValue, privacy: .public)")
        }
    }

    /// Repair reuses the same startup hold transition; no backend or dispatch occurs.
    var canRepairTaskHistory: Bool {
        historyReadFailure != nil && running.isEmpty && preparedRepairAvailable
    }

    @discardableResult
    func repairTaskHistory() -> Bool {
        guard canRepairTaskHistory else { return false }
        do {
            try store.repairPreparedHistory()
            tasks = try store.load()
            approvedTaskIDs.removeAll()
            approvedCompatibilityTaskIDs.removeAll()
            historyReadFailure = nil
            preparedRepairAvailable = false
            lastPersistenceResult = nil
            holdInterruptedTasks()
            return historyReadFailure == nil
        } catch {
            historyReadFailure = AgentTaskPersistenceResult.loadFailed.diagnostic
            lastPersistenceResult = .loadFailed
            preparedRepairAvailable = store.canRepairPreparedHistory
            return false
        }
    }

    func holdInterruptedTasks() {
        let loadedTasks = tasks
        let now = Date()
        var events: [TaskJournalEventDraft] = []
        for index in tasks.indices {
            let before = tasks[index]
            guard before.status == .running || before.status == .queued else { continue }
            // The actual typed producer uses text; default and older records use user.
            // Voice/routine/remote/unknown owners keep their interrupted-history baseline.
            let typed = ["user", "text", "selftest"].contains(before.source)
                && before.scheduleID == nil && ["local", "acp"].contains(before.backend)
            if typed {
                let plan = TaskRecoveryPlanner.plan(TaskRecoveryInput(task: before, now: now))
                switch plan.action {
                case .holdForReview:
                    tasks[index].status = .recovering
                    tasks[index].progress = plan.reason
                case .reportFailed:
                    tasks[index].status = .failed
                    tasks[index].failure = plan.reason
                case .noAction, .restoreCard: continue
                }
            } else {
                tasks[index].status = .failed
                tasks[index].failure = "Next Notes quit while this task was running."
            }
            events += transitionEvents(from: before, to: tasks[index], kinds: [])
        }
        if !events.isEmpty {
            let committed = persist(events: events)
            if !committed.primaryCommitted {
                // A planned launch decision is not committed state. Refuse dispatch
                // until a fresh load can commit it, preserving the saved snapshots.
                for before in loadedTasks {
                    if let index = tasks.firstIndex(where: { $0.id == before.id }) { tasks[index] = before }
                }
                historyReadFailure = committed.diagnostic
            }
        }
    }

    func task(id: String) -> AgentTask? {
        tasks.first { $0.id == id }
    }

    @discardableResult
    func submit(
        objective: String,
        id: String = UUID().uuidString,
        tool: String? = nil,
        arguments: [String: String] = [:],
        contextReferences: [String] = [],
        meetingID: UUID? = nil,
        backend: AgentBackendKind = .local,
        acpCLI: String = "",
        source: String = "user",
        origin: TaskOrigin? = nil, userWords: String? = nil
    ) -> AgentTask {
        var task = AgentTask(
            id: id, objective: objective,
            source: source,
            contextReferences: contextReferences,
            tool: tool,
            arguments: arguments,
            meetingID: meetingID,
            backend: backend.rawValue,
            acpCLI: acpCLI, origin: origin, userWords: userWords
        )
        guard historyReadFailure == nil else {
            task.status = .failed
            task.failure = historyReadFailure
            return task // Not inserted, persisted, presented as working or dispatched.
        }
        tasks.insert(task, at: 0)
        let admission = persist(events: creationEvents(task))
        guard admission.primaryCommitted else {
            tasks.removeAll { $0.id == task.id }
            task.status = .failed
            task.failure = admission.diagnostic
            return task
        }
        if projectsActivity {
            AgentActivityStore.shared.begin(task: task, title: objective)
            IslandState.shared.showBackgroundAgentWork(title: objective)
        }
        enqueueWorker(task.id)
        return task
    }

    @discardableResult
    func submitVoiceACPObjective(id: UUID, objective: String, userWords: String,
                                 origin: TaskOrigin, cli: String) -> Bool {
        guard case .voice(let session, let turn) = origin, turn.raw > 0,
              AgentCaptureController.shared.isSessionActive,
              AgentCaptureController.shared.sessionID == session,
              voiceJobOwner != nil, task(id: id.uuidString) == nil,
              !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !cli.isEmpty else { return false }
        let arguments = permitsTaskBridgeHarness ? voiceACPArgumentsForTesting?(id) ?? [:] : [:]
        let admitted = submit(objective: objective, id: id.uuidString, arguments: arguments, backend: .acp,
            acpCLI: cli, source: "voice", origin: origin, userWords: userWords)
        guard admitted.status != .failed, task(id: id.uuidString) != nil else { return false }
        VoiceSession.shared.send(.task(.accepted(TaskID(id), title: TaskStatusRenderer.title(objective), origin: origin)))
        return true
    }

    /// A routine run (Part 3): a fresh task with source `"scheduled"` and its schedule id.
    /// `ScheduledRunner` executes it; this only keeps the record, so it shows with the other
    /// tasks. It is never announced into the conversation — a routine delivers through its
    /// own notification — and never handed to a backend.
    @discardableResult
    func beginScheduledRun(_ task: AgentTask) -> Bool {
        guard historyReadFailure == nil else { return false }
        tasks.insert(task, at: 0)
        guard persist(events: creationEvents(task)).primaryCommitted else {
            tasks.removeFirst() // SAME synchronous insertion; retain the prior exact order.
            return false
        }
        guard !AppRuntimeEnvironment.isSelfTestActive else { return true }
        AgentActivityStore.shared.begin(task: task, title: task.objective)
        IslandState.shared.showBackgroundAgentWork(title: task.objective)
        return true
    }

    @discardableResult
    func beginScheduledRun(_ proposed: AgentTask, executionOwner: Task<ScheduledRunOutcome, Never>) -> Bool {
        guard historyReadFailure == nil, !executionOwner.isCancelled,
              proposed.source == AgentTask.scheduledSource, proposed.scheduleID != nil,
              proposed.status == .running, ["local", "apple", "openrouter"].contains(proposed.backend),
              proposed.durability == nil, task(id: proposed.id) == nil else { return false }
        var task = proposed
        let began = progressDate()
        var durability = TaskDurability()
        durability.attempt = 1
        durability.leaseOwner = String(ProcessInfo.processInfo.processIdentifier)
        durability.attemptStartedAt = began
        durability.heartbeatAt = began
        durability.lastProgressAt = began
        durability.runtimeClass = .scheduledResearch
        task.durability = durability
        if task.startedAt == nil { task.startedAt = began }
        let started = TaskJournalEventDraft(taskID: task.id, kind: .workerStarted,
            at: began, attempt: durability.attempt)
        tasks.insert(task, at: 0)
        guard persist(events: creationEvents(task) + [started]).primaryCommitted else {
            tasks.removeFirst()
            return false
        }
        running[task.id] = RunningWorker(handle: .scheduled(executionOwner),
            binding: TaskWorkerBinding(taskID: task.id, attempt: durability.attempt,
                leaseOwner: durability.leaseOwner!, startedAt: began))
        if projectsActivity {
            AgentActivityStore.shared.begin(task: task, title: task.objective)
            IslandState.shared.showBackgroundAgentWork(title: task.objective)
        }
        return true
    }

    /// Test-only retained SAME slot, including terminal rows; no filtered liveness claim.
    func retainsScheduledRunOwnerForTesting(taskID: String) -> Bool? {
        guard AppRuntimeEnvironment.isSelfTestActive, ["--selftest-task-worker-attempt", "--selftest-island"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? ""),
              store.allowsHarnessPersistence else { return nil }
        guard let worker = running[taskID] else { return false }
        if case .scheduled = worker.handle { return true }
        return false
    }

    func scheduledJournalContext(taskID: String) -> TaskJournalContext? {
        guard let task = task(id: taskID), ownsScheduledAttempt(task),
              workerBinding(taskID: taskID) != nil else { return nil }
        return journalContext(taskID: taskID)
    }

    func finishScheduledRunAdmitted(id: String, status: AgentTaskStatus, result: String?, failure: String?) -> Bool {
        guard let captured = task(id: id), ownsScheduledAttempt(captured),
              workerBinding(taskID: id) != nil else { return false }
        // A completion callback may carry only an actual terminal outcome.
        // Invalid external state is refused before any cache/primary/activity change.
        guard status.isTerminal else {
            lastPersistenceResult = .invalidCompletion
            return false
        }
        let saved = updateWorker(captured, transitionThrough: status == .cancelled ? .cancelling : nil) { item in
            item.status = status
            item.progress = status == .completed ? "Finished" : "Failed"
            item.result = result
            item.failure = failure
        }
        guard saved.primaryCommitted else { return false }
        if projectsActivity { AgentActivityStore.shared.finish(taskID: id, title: result ?? failure ?? "Finished") }
        return true
    }

    func releaseScheduledRun(_ context: TaskJournalContext?) {
        guard let context, let binding = running[context.taskID]?.binding,
              context.attempt == binding.attempt, context.leaseOwner == binding.leaseOwner,
              let captured = task(id: context.taskID), ownsScheduledAttempt(captured),
              captured.durability?.attemptStartedAt == binding.startedAt else { return }
        running[context.taskID] = nil
    }

    @discardableResult
    func finishScheduledRun(id: String, status: AgentTaskStatus, result: String?, failure: String?) -> Bool {
        // An already returned routine may report again; conflicting late state is
        // expected boundary input, not a new run or a replacement terminal result.
        guard let current = task(id: id) else { return false }
        guard !current.status.isTerminal || current.status == status else {
            lastPersistenceResult = .endedTask
            return false
        }
        guard status.isTerminal else {
            lastPersistenceResult = .invalidCompletion
            return false
        }
        var proposed = current
        proposed.status = status
        guard allowsStateChange(from: current, to: proposed, kinds: [],
                                through: status == .cancelled ? .cancelling : nil) else {
            lastPersistenceResult = .invalidTransition
            return false
        }
        let admitted = update(id, transitionThrough: status == .cancelled ? .cancelling : nil) { task in
            task.status = status
            task.progress = status == .completed ? "Finished" : "Failed"
            task.result = result
            task.failure = failure
        }
        guard admitted.primaryCommitted else { return false }
        if !AppRuntimeEnvironment.isSelfTestActive { AgentActivityStore.shared.finish(taskID: id, title: result ?? failure ?? "Finished") }
        return true
    }

    /// One existing primary snapshot transaction for the batch. Rejected writes
    /// preserve all cached rows; no audio or recovery authority comes from metadata.
    @discardableResult
    func setTaskDelivery(_ ids: [TaskID], state: TaskDelivery, attempts: Int? = nil) -> Bool {
        guard historyReadFailure == nil, !ids.isEmpty, Set(ids).count == ids.count,
              attempts.map({ $0 >= 0 }) ?? true else { return false }
        var selected: [Int] = []
        for id in ids {
            guard let index = tasks.firstIndex(where: { $0.id == id.raw }) else { return false }
            let row = tasks[index]
            guard [.completed, .failed, .cancelled, .waitingForInput, .waitingForPermission].contains(row.status),
                  TaskDeliveryAdmission.permits(from: row.delivery, to: state),
                  attempts.map({ $0 >= row.deliveryAttempts }) ?? true else { return false }
            selected.append(index)
        }
        if selected.allSatisfy({ tasks[$0].delivery == state && (attempts == nil || tasks[$0].deliveryAttempts == attempts) }) { return true }
        let before = tasks
        for index in selected {
            tasks[index].delivery = state
            if let attempts { tasks[index].deliveryAttempts = attempts }
        }
        let saved = persist()
        if !saved.primaryCommitted { tasks = before }
        return saved.primaryCommitted
    }

    /// Exact isolated output fixture only; default nil never changes ordinary routing.
    @ObservationIgnored var completionDeliveryForTesting: (@MainActor (TaskID) -> Void)?
    @ObservationIgnored var questionDeliveryForTesting: (@MainActor (TaskID) -> Void)?
    /// Instance-only legacy consumer under the same isolated delivery diagnostic.
    @ObservationIgnored var announcementOutputForTesting: OutputScheduler?
    /// Exact isolated ACP voice fixture only; no normal routing payload injection.
    @ObservationIgnored var voiceACPArgumentsForTesting: ((UUID) -> [String: String])?
    func capturedACPVoiceTaskForTesting(id: String) -> Task<Void, Never>? {
        guard permitsTaskBridgeHarness, let row = task(id: id), row.source == "voice",
              case .worker(let task)? = running[id]?.handle else { return nil }
        return task
    }
    /// Captures the SAME existing unbound operation for the confined late-return diagnostic.
    /// No admission, persistence or worker lifetime follows from this getter.
    func capturedACPTaskForTesting(id: String) -> Task<Void, Never>? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-task-worker-attempt",
              store.allowsHarnessPersistence, let row = task(id: id), isTypedOwner(row),
              row.backend == AgentBackendKind.acp.rawValue, row.scheduleID == nil,
              row.compatibilityCLI == nil, row.compatibilityCommand == nil,
              case .worker(let operation)? = running[id]?.handle else { return nil }
        return operation
    }
    /// SAME local Task, scoped fixture cleanup only; no liveness or effect authority.
    func capturedReceiptMutationWorkerForTesting(id: String) -> Task<Void, Never>? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-task-worker-attempt",
              store.allowsHarnessPersistence, let row = task(id: id),
              row.backend == AgentBackendKind.local.rawValue, row.source == "selftest", row.scheduleID == nil,
              ["filesystem.write", "filesystem.read", "create_event"].contains(row.tool ?? ""),
              case .worker(let operation)? = running[id]?.handle else { return nil }
        return operation
    }

    func capturedUnboundWorkerForTesting(id: String) -> Task<Void, Never>? {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-task-worker-attempt",
              store.allowsHarnessPersistence, let row = task(id: id), !ownsWorkerAttempt(row),
              case .worker(let operation)? = running[id]?.handle else { return nil }
        return operation
    }

    var permitsTaskBridgeHarness: Bool {
        AppRuntimeEnvironment.isSelfTestActive && ["--selftest-voice-work-lifecycle", "--selftest-voice-turn-routing", "--selftest-voice-delivery", "--selftest-voice-duplex-work", "--selftest-island", "--selftest-task-recovery"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? "") && store.allowsHarnessPersistence
    }

    @discardableResult
    func beginVoiceObjective(id: UUID, objective: String, origin: TaskOrigin? = nil,
                             userWords: String? = nil) -> Bool {
        guard historyReadFailure == nil, task(id: id.uuidString) == nil else { return false }
        var task = AgentTask(id: id.uuidString, objective: objective, source: "voice",
                             status: .running, progress: "Working locally", origin: origin,
                             userWords: userWords)
        let admittedEvents = creationEvents(task)
        task.startedAt = admittedEvents.first { $0.kind == .workerStarted }?.at
        tasks.insert(task, at: 0)
        guard persist(events: admittedEvents).primaryCommitted else {
            tasks.removeAll { $0.id == task.id }
            return false
        }
        if !AppRuntimeEnvironment.isSelfTestActive {
            AgentActivityStore.shared.begin(task: task, title: objective)
            IslandState.shared.showBackgroundAgentWork(title: objective)
        }
        return true
    }

    /// Free-text typed planning enters the existing live map directly. LocalBackend
    /// remains the concrete-tool executor; it never receives a tool-less dispatch.
    func startTypedObjective(work: VoiceConversationWork, worker: RealtimeAgent,
                             bridge: TaskBridge, sessionID: UUID) -> Task<AgentTurn, Never>? {
        guard historyReadFailure == nil, task(id: work.id.uuidString) == nil,
              !work.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let began = progressDate()
        var durability = TaskDurability()
        durability.attempt = 1
        durability.leaseOwner = String(ProcessInfo.processInfo.processIdentifier)
        durability.attemptStartedAt = began
        durability.heartbeatAt = began; durability.lastProgressAt = began
        durability.runtimeClass = .cloudModel
        var row = AgentTask(id: work.id.uuidString, objective: work.original, source: "text",
            status: .running, progress: "Working", origin: .typed, userWords: work.userWords)
        row.startedAt = began; row.durability = durability
        tasks.insert(row, at: 0)
        guard persist(events: creationEvents(row)).primaryCommitted else {
            tasks.removeAll { $0.id == row.id }; return nil
        }
        return installTypedObjective(row: row, work: work, worker: worker, bridge: bridge,
            sessionID: sessionID, durability: durability)
    }
    func installTypedObjective(row: AgentTask, work: VoiceConversationWork, worker: RealtimeAgent,
        bridge: TaskBridge, sessionID: UUID, durability: TaskDurability,
        completedReads: [ActionReceipt]? = nil) -> Task<AgentTurn, Never> {
        let captured = row
        worker.typedTaskBridge = bridge
        let operation = Task { @MainActor [weak self] in
            guard let self, let live = self.typedWorkerSnapshot(id: work.id),
                  live.work === work, live.worker === worker, live.bridge === bridge else {
                return AgentTurn(reply: "I couldn't start that task.", delegated: false)
            }
            var finalTurn = AgentTurn(reply: "I stopped that task.", delegated: false)
            var recordInput = true
            while !Task.isCancelled {
                var usageIDs = ModelPassRecorder.correlation ?? UsageCorrelation()
                usageIDs.taskID = UsageLog.sanitiseTaskID(captured.id)
                let turn = await ModelPassRecorder.$correlation.withValue(usageIDs) {
                    await TaskEventJournal.$current.withValue(self.journalContext(taskID: captured.id)) {
                        if let completedReads {
                            return await worker.runRecoveredTypedReadTurn(work, recordInput: recordInput, completedReads: completedReads)
                        }
                        return await worker.runTypedWorkerTurn(work, recordInput: recordInput)
                    }
                }
                finalTurn = turn
                guard let returned = self.typedWorkerSnapshot(id: work.id), returned.work === work,
                      returned.worker === worker, returned.task == live.task else { return turn }
                guard !Task.isCancelled else { break }
                let outcome = worker.typedTaskOutcome ?? .voiceReply(turn.reply)
                let saved = self.updateWorker(captured, states: [.running, .waitingForPermission]) { next in
                    next.status = outcome.status; next.progress = outcome.progress
                    next.result = outcome.result; next.failure = outcome.failure
                    if outcome.status == .waitingForInput, let question = outcome.result {
                        next.pendingInteraction = .input(TaskInputRequest(taskID: next.id, question: question))
                    } else { next.pendingInteraction = nil }
                }
                if saved.primaryCommitted, outcome.status == .waitingForInput,
                   case .input(let question)? = self.task(id: captured.id)?.pendingInteraction {
                    work.beginTypedQuestion(question.id)
                    worker.publishTypedResult(primaryCommitted: true, diagnostic: nil)
                    await work.waitForTypedQuestion()
                    guard !Task.isCancelled, let current = self.task(id: captured.id), current.status == .running,
                          current.revision == work.revision else { break }
                    recordInput = false
                    continue
                }
                worker.publishTypedResult(primaryCommitted: saved.primaryCommitted, diagnostic: saved.diagnostic)
                if !saved.primaryCommitted {
                    finalTurn = AgentTurn(reply: worker.lastReply, delegated: turn.delegated)
                }
                break
            }
            // Release only after this SAME operation returned, including its held
            // question/model children. Saved cancellation alone is not cessation.
            if let current = self.typedWorkerSnapshot(id: work.id), current.work === work,
               current.worker === worker, current.task == live.task {
                self.running[captured.id] = RunningWorker(handle: .returnedTyped(sessionID))
            }
            return finalTurn
        }
        running[row.id] = RunningWorker(handle: .typed(TypedWorkerSnapshot(id: work.id,
            sessionID: sessionID, work: work, worker: worker, task: operation, bridge: bridge)),
            binding: TaskWorkerBinding(taskID: row.id, attempt: durability.attempt,
                leaseOwner: durability.leaseOwner!, startedAt: durability.attemptStartedAt!))
        return operation
    }
    /// Cached candidate display only. The explicit action revalidates every authority.
    func canRequestRecoveredRead(_ row: AgentTask) -> Bool {
        row.status == .recovering && row.source == "text" && row.origin == .typed
            && row.backend == "local" && row.scheduleID == nil && row.pendingInteraction == nil
            && (row.durability?.attempt ?? 0) > 0 && !(row.durability?.receiptIDs.isEmpty ?? true)
    }
    func continueRecoveredRead(id: UUID, displayedRevision: Int, agent: RealtimeAgent,
                               bridge: TaskBridge, sessionID: UUID) -> Task<AgentTurn, Never>? {
        guard historyReadFailure == nil, !AppRuntimeEnvironment.isSelfTestActive || bridge.permitsHarness,
              running[id.uuidString] == nil, let shown = task(id: id.uuidString),
              canRequestRecoveredRead(shown), shown.revision == displayedRevision,
              let history = try? store.recoveredReadHistory(),
              let row = history.tasks.first(where: { $0.id == id.uuidString }),
              row.revision == displayedRevision, row.status == .recovering,
              let d = row.durability, let owner = d.leaseOwner,
              let pid = Int32(owner), pid > 1, String(pid) == owner,
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        // ESRCH is process absence only. Alive, PID reuse and EPERM all stay held.
        guard Darwin.kill(pid, 0) == -1, errno == ESRCH else { return nil }
        let receiptOwner: ActionReceiptStore
        if let receiptStore { receiptOwner = receiptStore }
        else { guard !AppRuntimeEnvironment.isSelfTestActive else { return nil }; receiptOwner = .shared }
        // This SAME file fingerprint covers retained receipts from every read attempt.
        // Its bound observation still names only the latest attempt, including an empty group.
        let latestIDs = d.receiptIDs.filter { value in
            guard let id = UUID(uuidString: value), let saved = receiptOwner.receipt(for: id) else { return false }
            return saved.taskID == row.id && saved.taskAttempt == d.attempt
        }
        guard let observation = receiptOwner.currentSourceObservation(taskID: row.id, attempt: d.attempt,
                leaseOwner: owner, receiptIDs: latestIDs), observation.state == .matchingSource,
              observation.sourceObservation?.loadQuality == .readable,
              observation.receipts.count == latestIDs.count,
              let instructions = TaskRecoveryPlanner.explicitReadInstructions(task: row,
                journal: history.events[row.id] ?? [], receipts: receiptOwner.receipts) else { return nil }
        let work = VoiceConversationWork(row.objective, id: id)
        for words in instructions { work.append(words) }
        guard work.revision == row.revision else { return nil }
        let completed = d.receiptIDs.compactMap { UUID(uuidString: $0).flatMap(receiptOwner.receipt(for:)) }
        let worker = agent.makeTypedWorker(work)
        let began = progressDate()
        let expected = TaskWorkerWriteCondition(taskID: row.id, attempt: d.attempt, leaseOwner: owner,
            status: .recovering, typedRevision: displayedRevision)
        let saved = update(row.id, kinds: [.workerRecovered], worker: expected) { next in
            next = row; next.status = .running; next.progress = "Reading"; next.failure = nil
            next.durability?.attempt = d.attempt + 1
            next.durability?.leaseOwner = String(ProcessInfo.processInfo.processIdentifier)
            next.durability?.attemptStartedAt = began
            next.durability?.heartbeatAt = began; next.durability?.lastProgressAt = began
            next.durability?.runtimeClass = .cloudModel
        }
        guard saved.primaryCommitted, let admitted = task(id: row.id), let durability = admitted.durability else { return nil }
        return installTypedObjective(row: admitted, work: work, worker: worker, bridge: bridge,
            sessionID: sessionID, durability: durability, completedReads: completed)
    }
    func stopTypedReplyOutput(sessionID: UUID) {
        for row in tasks {
            guard let id = UUID(uuidString: row.id), let live = typedWorkerSnapshot(id: id),
                  live.sessionID == sessionID else { continue }
            live.worker.stopTypedReplyOutput()
        }
    }
}

struct AgentTaskOutcome: Sendable {
    var status: AgentTaskStatus
    var progress: String
    var result: String?
    var artifactRecords: [AgentArtifact]
    var artifacts: [String] {
        get { artifactRecords.map(\.value) }
        set { artifactRecords = AgentArtifact.replacingValues(newValue, in: artifactRecords) }
    }
    var failure: String?

    init(status: AgentTaskStatus, progress: String, result: String?, artifacts: [String], failure: String?) {
        self.status = status; self.progress = progress; self.result = result
        self.artifactRecords = artifacts.map { AgentArtifact($0) }; self.failure = failure
    }
    static func completed(_ result: String, artifactRecords: [AgentArtifact]) -> AgentTaskOutcome {
        var outcome = completed(result, artifacts: artifactRecords.map(\.value))
        outcome.artifactRecords = artifactRecords
        return outcome
    }

    static func completed(_ result: String, artifacts: [String] = []) -> AgentTaskOutcome {
        AgentTaskOutcome(status: .completed, progress: "Done", result: result, artifacts: artifacts, failure: nil)
    }

    static func voiceReply(_ reply: String) -> AgentTaskOutcome {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let failedPrefixes = ["The tool planner failed", "I stopped the tool plan",
            "The tool planner requested an unavailable tool", "I can’t plan tool use",
            "The local tool catalogue is unavailable."]
        if failedPrefixes.contains(where: { text.hasPrefix($0) })
            || (text.hasPrefix("The tool ") && text.contains(" did not run: ")) {
            return .failed(reply)
        }
        if AgentEntityResolver.askedForAName(text) || (text.count <= 200 && text.hasSuffix("?")) {
            return AgentTaskOutcome(status: .waitingForInput, progress: "Waiting for your answer",
                result: reply, artifacts: [], failure: nil)
        }
        return .completed(reply)
    }

    static func failed(_ reason: String) -> AgentTaskOutcome {
        AgentTaskOutcome(status: .failed, progress: "Failed", result: nil, artifacts: [], failure: reason)
    }
}
