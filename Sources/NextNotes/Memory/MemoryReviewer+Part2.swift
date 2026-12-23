import Foundation

/// Holds pending reviews and runs them when the router allows, one at a time.
///
/// A sixty-second loop, like `AgentScheduler`: it also ends a session that has gone silent,
/// so a session is reviewed even if nobody speaks again. `runOnce()` is the whole decision
/// and is what `--selftest-memory-review` drives with fakes.
@MainActor
final class MemoryReviewScheduler {
    static let shared = MemoryReviewScheduler(
        state: .shared,
        session: .shared,
        environment: LiveMemoryReviewEnvironment(),
        models: LiveMemoryReviewModels(),
        writer: ExecutorMemoryReviewWriter(),
        notifier: IslandMemoryReviewNotifier(),
        choice: { MemoryReviewModelChoice.fromDefaults },
        knowledge: { KnowledgeIndexer.shared.store }
    )

    static let tickInterval: TimeInterval = 60
    static let maxAttempts = 3
    /// Kept from `AgentScheduler`: 1 min → 5 → 15 → 60. A failing review backs off on
    /// the same curve so a down cloud is not hammered once a minute.
    static let retryBackoff: [TimeInterval] = [60, 5 * 60, 15 * 60, 60 * 60]
    static let failureNotifyThreshold = 3
    static let failureDisableThreshold = 10

    let state: MemoryReviewStateStore
    let session: AgentSession
    let environment: MemoryReviewEnvironment
    let models: MemoryReviewModelProviding
    let writer: MemoryReviewWriter
    let notifier: MemoryReviewNotifying
    let choice: () -> MemoryReviewModelChoice
    let now: () -> Date
    /// A session that just ended is reviewed right away when the router allows. The
    /// self-test turns this off and drives `runOnce()` itself.
    let runsOnEnqueue: Bool
    /// How often a running review looks for a recording that started under it.
    let recordingPollInterval: Duration
    /// The knowledge index, which already holds the user's dictations and the speaker-tagged
    /// lines of every meeting. Nil when the index is off, and then only conversations are
    /// reviewed — the behaviour this whole feature used to have everywhere.
    let knowledge: () -> KnowledgeStore?

    var pending: [MemoryReviewJob] = []
    var lastOutcome: MemoryReviewOutcome?
    /// The last pass could not run (recording, no route). The backfill reads it so it stops
    /// cleanly instead of burning through its queue returning nothing.
    var lastPassWaited = false
    /// Why the last pass could not run, when it could not. The Memories sheet shows it while
    /// the list is empty; nil once a pass finishes.
    var lastWaitReason: String?
    /// Pre-create skips: `enqueue()` / `harvestNewSources()` consulted the route and found
    /// `.wait`, so no job was queued. Counted with reason (M2-a); the ledger stays quiet
    /// because nothing was read.
    var preCreateSkips: [(reason: String, at: Date)] = []
    /// Consecutive model failures. One notice at 3, disabled at 10 — the same curve as
    /// `AgentScheduler`, so a review that keeps failing does not fail quietly for ever.
    var consecutiveFailures = 0
    var reviewDisabled = false
    var problemNotices: [String] = []
    var retryNotBefore: Date?
    var isRunning = false
    var tick: Task<Void, Never>?
    var defaultsObserver: NSObjectProtocol?

    var knowledgeStore: KnowledgeStore? { knowledge() }
    var memory: NextMemory { writer.store }

    init(
        state: MemoryReviewStateStore, session: AgentSession, environment: MemoryReviewEnvironment,
        models: MemoryReviewModelProviding, writer: MemoryReviewWriter, notifier: MemoryReviewNotifying,
        choice: @escaping () -> MemoryReviewModelChoice, now: @escaping () -> Date = Date.init,
        runsOnEnqueue: Bool = true, recordingPollInterval: Duration = .seconds(1),
        knowledge: @escaping () -> KnowledgeStore? = { nil }
    ) {
        self.runsOnEnqueue = runsOnEnqueue
        self.recordingPollInterval = recordingPollInterval
        self.state = state
        self.session = session
        self.environment = environment
        self.models = models
        self.writer = writer
        self.notifier = notifier
        self.choice = choice
        self.now = now
        self.knowledge = knowledge
    }

    /// Connects to the session, catches up on sessions that ended while the app was closed,
    /// then loops.
    func start() {
        guard tick == nil else { return }
        connect()
        catchUp()
        // The memory toggle is noticed when it flips, not at the next tick: words said while
        // it was off must stay behind the watermark even if it is switched straight back on.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncMemorySetting() }
        }
        tick = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.syncMemorySetting()
                self.session.endSessionIfIdle()
                self.harvestNewSources()
                let pass = await self.runOnce()
                if case .waiting(let reason) = pass {
                    Log.agent.info("memory review waits: \(reason, privacy: .public)")
                }
                // The one-time pass over what was already here. It only does work while
                // something is left, and stops itself the moment a recording starts.
                // The repair first: a history consumed by a pass that could not save
                // anything is re-opened once, and then this same condition drives it.
                MemoryBackfill.shared.repairUnproductivePassIfNeeded()
                if case .nothingPending = pass, !MemoryBackfill.shared.state.hasRun {
                    _ = await MemoryBackfill.shared.run()
                }
                try? await Task.sleep(for: .seconds(Self.tickInterval))
            }
        }
        Log.agent.info("memory review scheduler running")
    }

    /// The launch catch-up alone, for the self-test. On the very first run there is no
    /// watermark: history from before the review existed is not reviewed all at once.
    func catchUp() {
        syncMemorySetting()
        if state.reviewedThrough == nil { state.markReviewed(through: now()) }
        for request in session.endedSessions() { enqueue(request) }
    }

    /// The session hooks alone, for the self-test.
    func connect() {
        session.onReviewRequest = { [weak self] request in self?.enqueue(request) }
        session.routineOfferProvider = { [weak self] sessionID in
            guard let self else { return nil }
            return self.state.takeOffer(for: sessionID, now: self.now())
        }
    }

    func stop() {
        tick?.cancel()
        tick = nil
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
    }

    /// *Remember what I tell the Agent* is a promise about the words said while it is off:
    /// they are never reviewed, now or after it comes back on. While it is off the watermark
    /// follows the clock and nothing is queued; the moment it is back on (in this process or
    /// at the next launch, from the persisted flag) the watermark moves to now once more.
    func syncMemorySetting() {
        if !environment.isMemoryEnabled {
            pending.removeAll()
            state.markReviewed(through: now(), memoryOff: true)
        } else if state.memoryOff {
            state.markReviewed(through: now(), memoryOff: false)
        }
    }

    /// Queues any dictation or meeting the review has not read yet.
    ///
    /// This is the second trigger the feature was missing. A dictation is saved and a
    /// meeting's notes land without any conversation ending, so nothing used to wake the
    /// review; it polls on the same sixty-second tick instead of reaching into the dictation
    /// and meeting controllers, which other parts of the app own.
    func harvestNewSources() {
        guard environment.isMemoryEnabled, let store = knowledge() else { return }
        guard !reviewDisabled else { return }
        // M2-a pre-create: consult the route before queueing work that cannot run.
        // A recording or a down cloud records one counted skip with reason, not a job. A down
        // cloud only blocks when nothing on this Mac can take over — Apple Intelligence is
        // resident and free, so it carries the review and the work is queued as usual.
        if environment.isRecording {
            recordPreCreateSkip(reason: "a meeting or dictation is recording")
            return
        }
        if MemoryCloudGate.isDownCached(now: now()), choice() == .auto,
           !environment.isAppleFoundationAvailableNow {
            recordPreCreateSkip(reason: MemoryCloudGate.cachedReason())
            return
        }
        // Only what arrived since the review last looked: history from before it existed is
        // the backfill's job, and running both would review everything twice.
        let since = state.backfill.hasRun ? nil : state.reviewedThrough
        let fresh = MemoryHarvest.documents(store: store, reviewed: state.harvested, since: since, limit: 8)
        for job in fresh where !pending.contains(where: { $0.sourceKey == job.sourceKey }) {
            pending.append(job)
        }
    }

    /// One backfill source, straight through the same pass.
    ///
    /// `nil` when the source was not read — the route waited, or the model failed — so the
    /// backfill leaves its progress where it is and offers the same source again on a later
    /// pass. Only a `.reviewed` pass consumes it, and it is `MemoryReviewStateStore.harvested`
    /// that remembers that, so the source is never read twice.
    func runBackfill(_ job: MemoryReviewJob) async -> [UUID]? {
        var backfilled = job
        backfilled.attempts = 0
        // One source, one queued job: a previous wait or failure may have left the same
        // source in the queue, and a second copy would be reviewed a second time.
        pending.removeAll { $0.sourceKey == backfilled.sourceKey }
        pending.insert(backfilled, at: 0)
        let pass = await runOnce()
        if case .reviewed = pass {
            return lastOutcome?.saved.map(\.id) ?? []
        }
        // Waiting or failed: leave the queue as `runOnce` left it and let the caller stop.
        return nil
    }

    /// A newer capture of the same session replaces the older one: rows only grow, and both
    /// are cut at the same watermark.
    func enqueue(_ request: AgentSession.ReviewRequest) {
        // P1-30: a deleted conversation is **purged, not reviewed**.
        //
        // The session still tells us a clear happened — that is the only signal that can
        // reach this queue — and this is the one place that acts on it, so the rule does not
        // need a second hook and cannot be missed on a path that forgets one. Two things
        // happen and nothing else: any job already waiting for this conversation goes, and
        // the watermark moves past what was deleted so no backfill reads it back later.
        //
        // Before this, pressing "Forget all conversations" erased the transcript and then
        // handed its texts — other people's side talk included — to the review, which wrote
        // them into `agent-memory-review.json`. The one action a person takes precisely to
        // get rid of something must not be the one action that preserves a copy of it.
        if request.reason == .cleared {
            pending.removeAll { $0.sessionID == request.sessionID }
            if let last = request.messages.last?.at {
                state.markReviewed(through: max(last, now()))
            }
            return
        }
        syncMemorySetting()
        guard environment.isMemoryEnabled else {
            // Memory off: the session is passed over for good, not held for later.
            if let last = request.messages.last?.at { state.markReviewed(through: max(last, now()), memoryOff: true) }
            return
        }
        guard !reviewDisabled else { return }
        // M2-a pre-create: no job when the route already says wait. Counted, reasoned. A down
        // cloud with Apple Intelligence on this Mac is not a wait — the queue is fed as usual.
        if environment.isRecording {
            recordPreCreateSkip(reason: "a meeting or dictation is recording")
            return
        }
        if MemoryCloudGate.isDownCached(now: now()), choice() == .auto,
           !environment.isAppleFoundationAvailableNow {
            recordPreCreateSkip(reason: MemoryCloudGate.cachedReason())
            return
        }
        guard let job = MemoryReviewJob(request, reviewedThrough: state.reviewedThrough) else { return }
        if let index = pending.firstIndex(where: { $0.sessionID == job.sessionID }) {
            pending[index] = job
        } else {
            pending.append(job)
        }
        // A session end is reviewed straight away. A 10-turn review waits for the tick: the
        // Agent has just answered, so the local model has not been idle its minute, and running now
        // would send nearly every one to OpenRouter under Automatic.
        if runsOnEnqueue, request.reason == .idle || request.reason == .cleared {
            Task { @MainActor [weak self] in _ = await self?.runOnce() }
        }
    }

    @discardableResult
    func runOnce() async -> MemoryReviewPass {
        guard !isRunning else { return .alreadyRunning }
        lastPassWaited = false
        syncMemorySetting()
        guard environment.isMemoryEnabled else { return .disabled }
        if reviewDisabled { return .disabled }
        if let retryAt = retryNotBefore, now() < retryAt {
            return waiting("the review is backing off after failures — retrying shortly")
        }
        guard let job = pending.first else {
            // The queue is empty, and while the cloud is down that is exactly what the
            // pre-create checks make it: `enqueue()` and `harvestNewSources()` counted their
            // skips and queued nothing. The one notice a down period gets has to be posted
            // here or the person never hears that the review is waiting on anything.
            // `lastWaitReason` is deliberately not cleared: the backfill's last attempt is
            // still the truest thing the Memories list can say until a pass succeeds.
            await noteCloudGateIfItBlocksWork()
            return .nothingPending
        }
        isRunning = true
        defer { isRunning = false }

        guard !environment.isRecording else { return waiting("a meeting or dictation is recording") }
        let local = await environment.localModelState()
        let cloud = await environment.isCloudConfigured()
        let apple = await environment.isAppleFoundationAvailable()
        let cloudDown = await MemoryCloudGate.shared.isDown(now: now())
        let route = MemoryReviewRouter.route(choice: choice(), isRecording: environment.isRecording,
                                             local: local, cloudConfigured: cloud, appleAvailable: apple,
                                             cloudDown: cloudDown)
        if case .wait(let reason) = route {
            // M2-a: a cloud wait while down is a counted skip, and one notice per period.
            if cloudDown {
                await MemoryCloudGate.shared.recordSkip(reason: reason, now: now())
                await postCloudNoticeIfDue(reason: reason)
            }
            return waiting(reason)
        }
        guard let model = await models.model(for: route) else { return waiting("the review model is unavailable") }
        // Checked again right before the model: a recording may have started during the awaits.
        guard !environment.isRecording else { return waiting("a meeting or dictation is recording") }

        // The review runs as its own task and is cancelled the moment a recording starts, so
        // it never holds the local model's context or the GPU under a live meeting or dictation.
        let writer = self.writer
        let work = Task { @MainActor in try await MemoryReviewer.review(job, model: model, writer: writer) }
        let watcher = Task { @MainActor [environment, recordingPollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: recordingPollInterval)
                if Task.isCancelled { return false }
                if environment.isRecording {
                    work.cancel()
                    return true
                }
            }
            return false
        }
        let result = await work.result
        watcher.cancel()
        let stoppedForRecording = await watcher.value

        switch result {
        case .success(let outcome):
            lastOutcome = outcome
            lastWaitReason = nil
            consecutiveFailures = 0
            retryNotBefore = nil
            pending.removeAll { $0.id == job.id }
            if job.request != nil {
                state.recordReview(job, now: now())
                // A newer capture of this session that arrived meanwhile keeps only what this
                // review did not read, so no row is reviewed or logged twice.
                pending = pending.compactMap { other in
                    other.sessionID == job.sessionID ? other.refiltered(reviewedThrough: state.reviewedThrough) : other
                }
            }
            // Every pass leaves a row, including one that saved nothing: an empty Memories
            // list must never again be indistinguishable from a review that never ran.
            state.record(run: .make(job: job, model: route.displayName, outcome: outcome, now: now()),
                         sourceKey: job.sourceKey)
            if !outcome.saved.isEmpty { notifier.reviewSaved(outcome.saved) }
            Log.agent.info("""
                memory review (\(model.label, privacy: .public), \(job.trigger.rawValue, privacy: .public)): \
                proposed \(outcome.proposed) saved \(outcome.saved.count) skipped \(outcome.skipped.count) \
                refused \(outcome.refused.count)
                """)
            return .reviewed(saved: outcome.saved.count)
        case .failure(let error):
            if stoppedForRecording || error is CancellationError {
                // Not a failed attempt: the job waits for the recording to end.
                return waiting("a recording started during the review")
            }
            consecutiveFailures += 1
            let backoff = Self.retryBackoff[min(consecutiveFailures - 1, Self.retryBackoff.count - 1)]
            retryNotBefore = now().addingTimeInterval(backoff)
            if consecutiveFailures == Self.failureNotifyThreshold {
                let note = "The review failed \(consecutiveFailures) times in a row: \(error.localizedDescription)"
                problemNotices.append(note)
                if problemNotices.count > 20 { problemNotices.removeFirst() }
                Log.agent.info("memory review keeps failing: \(error.localizedDescription, privacy: .public)")
            }
            if consecutiveFailures >= Self.failureDisableThreshold {
                reviewDisabled = true
                let note = "The review turned itself off after \(consecutiveFailures) failures. Last error: \(error.localizedDescription)"
                problemNotices.append(note)
                if problemNotices.count > 20 { problemNotices.removeFirst() }
                Log.agent.info("memory review disabled after failures")
            }
            if let index = pending.firstIndex(where: { $0.id == job.id }) {
                pending[index].attempts += 1
                if pending[index].attempts >= Self.maxAttempts {
                    pending.remove(at: index)
                    // Out of attempts: the row says so, but the source is *not* ticked off.
                    // A failure is not a review — a rate-limited cloud used to consume the
                    // source here, which is how 46 of them were never read at all.
                    state.record(run: .failed(job: job, model: route.displayName,
                                              error: error.localizedDescription, now: now()),
                                 sourceKey: nil)
                }
            }
            return .failed(error.localizedDescription)
        }
    }

    /// M2-a counted skip: the route said wait before a job existed, so nothing was queued.
    func recordPreCreateSkip(reason: String) {
        preCreateSkips.append((reason: reason, at: now()))
        if preCreateSkips.count > 200 { preCreateSkips.removeFirst(preCreateSkips.count - 200) }
    }

    /// The one plain sentence the Memories sheet shows when it has no entries at all: what
    /// the review is doing, or why it is not doing anything. The view renders it verbatim —
    /// it is the reviewer's sentence, not the view's.
    ///
    /// This is the third leg of the same fix as the ledger: an empty list must never again be
    /// indistinguishable from a review that never ran.
    func emptyListLine(now: Date = Date()) -> String {
        if !environment.isMemoryEnabled || state.memoryOff {
            return "Not looking: remembering is turned off."
        }
        if reviewDisabled {
            let last = problemNotices.last.map { " \($0)" } ?? ""
            return "The review stopped itself after repeated failures.\(last)"
        }
        if let reason = lastWaitReason, lastPassWaited,
           !pending.isEmpty || state.backfill.isRunning {
            return MemoryReviewRouter.waitingLine(reason)
        }
        if state.backfill.isRunning {
            return state.backfill.progressLine()
        }
        if let job = pending.first {
            let work = job.label.isEmpty ? job.trigger.subject : "\(job.trigger.subject) \(job.label)"
            return "Reviewing your \(work)…"
        }
        if let last = state.lastRun {
            if let failure = last.failure { return "The last review couldn't finish — \(failure)" }
            if last.saved.isEmpty {
                return "Nothing worth saving yet in what it has read. \(state.lastLookedLine(now: now))"
            }
            return state.lastLookedLine(now: now)
        }
        return "Nothing to review yet — it looks after your next conversation or dictation."
    }

    /// A pass that could not run. Remembers the reason as well as the fact, so the Memories
    /// sheet can say what the review is waiting on rather than only that it waited.
    func waiting(_ reason: String) -> MemoryReviewPass {
        lastPassWaited = true
        lastWaitReason = reason
        return .waiting(reason)
    }

    /// With nothing queued, records a cloud skip and posts the down period's one notice —
    /// but only when the cloud is what is blocking. A local model that is idle carries the
    /// review even while OpenRouter is rate-limited, and a down cloud that stops nothing is
    /// not a problem to report.
    func noteCloudGateIfItBlocksWork() async {
        guard !environment.isRecording, await MemoryCloudGate.shared.isDown(now: now()) else { return }
        let local = await environment.localModelState()
        let cloud = await environment.isCloudConfigured()
        let apple = await environment.isAppleFoundationAvailable()
        let route = MemoryReviewRouter.route(choice: choice(), isRecording: false, local: local,
                                             cloudConfigured: cloud, appleAvailable: apple, cloudDown: true)
        guard case .wait(let reason) = route else { return }
        await MemoryCloudGate.shared.recordSkip(reason: reason, now: now())
        await postCloudNoticeIfDue(reason: reason)
    }

    /// One notice per down period, not one per failure (M2-a fixture asserts this).
    func postCloudNoticeIfDue(reason: String) async {
        guard await MemoryCloudGate.shared.shouldNotify(now: now()) else { return }
        problemNotices.append(reason)
        if problemNotices.count > 20 { problemNotices.removeFirst() }
    }

    /// For the self-test: clear backoff/disable state without touching the queue.
    func resetFailureStateForTesting() {
        consecutiveFailures = 0
        reviewDisabled = false
        retryNotBefore = nil
        problemNotices = []
        preCreateSkips = []
    }
}

// MARK: - Production seams

@MainActor
final class LiveMemoryReviewEnvironment: MemoryReviewEnvironment {
    var isRecording: Bool {
        MeetingController.shared.session != nil || (AppDelegate.current?.controller.state.isActive ?? false)
    }

    var isMemoryEnabled: Bool { MemorySnapshotCache.defaultsEnabled }

    func localModelState() async -> MemoryReviewLocalState {
        // Any installed model, not only the built-in one: a Mac whose only model came from
        // the library can still review memories.
        guard InstalledModelLibrary.shared.hasUsableModel else { return .unavailable }
        let runtime = NotesModelRuntime.shared
        guard await runtime.isLoaded else { return .notLoaded }
        guard let idle = await runtime.idleSeconds else { return .busy }
        return .idle(seconds: idle)
    }

    func isCloudConfigured() async -> Bool {
        let provider = LLMProviders.make(.openRouter, modelID: Settings.shared.openRouterAgentModelID,
                                         contextTokens: Settings.shared.openRouterAgentContextTokens)
        return await provider.unavailableReason == nil
    }

    func isAppleFoundationAvailable() async -> Bool {
        await LLMProviders.make(.appleFoundation).unavailableReason == nil
    }

    /// The same question without the await, straight from Foundation Models' own availability.
    /// `FoundationModelFormatter.isAvailable` is already the app's synchronous answer, so the
    /// sync pre-create paths read the same fact the router does rather than a second one.
    var isAppleFoundationAvailableNow: Bool { FoundationModelFormatter.isAvailable }
}

@MainActor
final class LiveMemoryReviewModels: MemoryReviewModelProviding {
    let localProviderForTesting: (any LLMProvider)?

    init(localProviderForTesting: (any LLMProvider)? = nil) {
        self.localProviderForTesting = localProviderForTesting
    }

    func model(for route: MemoryReviewRoute) async -> (any MemoryReviewModel)? {
        switch route {
        case .local:
            // Through `make`, not a bare `LlamaLLMProvider()`: the provider has to carry the
            // name of the file the runtime will load, not the one that shipped.
            let provider: any LLMProvider
            if let localProviderForTesting {
                guard AppStorageEnvironment.activeScope == "--selftest-memory-review", AppStorageEnvironment.isIsolated else { return nil }
                provider = localProviderForTesting
            } else {
                provider = LLMProviders.make(.appLLM)
            }
            let capacity = await AgentAnswerBudget.readerContextTokens(for: provider)
            return ProviderMemoryReviewModel(provider: provider, resolvedContextTokens: capacity)
        case .cloud:
            return ProviderMemoryReviewModel(provider: LLMProviders.make(
                .openRouter, modelID: Settings.shared.openRouterAgentModelID,
                contextTokens: Settings.shared.openRouterAgentContextTokens))
        case .appleFoundation:
            // Guided generation, not the `<tool_call>` XML protocol: the on-device
            // model measured 0 saves on all 17 fixture cases through the parser.
            // See MemoryReviewAppleModel.
            return AppleMemoryReviewModel()
        case .wait:
            return nil
        }
    }
}

@MainActor
final class IslandMemoryReviewNotifier: MemoryReviewNotifying {
    func reviewSaved(_ entries: [MemoryEntry]) {
        IslandState.shared.showAgentReply(MemoryReviewNotice.text(for: entries))
    }
}

enum MemoryReviewNotice {
    /// "Learned — you prefer short answers. See Settings → Agent → Memories."
    static func text(for entries: [MemoryEntry]) -> String {
        guard let first = entries.first else { return "" }
        let fact = AgentSpeechPolicy.memoryConfirmation(.saved, text: first.text)
            .replacingOccurrences(of: "Noted — ", with: "Learned — ")
        let more = entries.count > 1 ? " and \(entries.count - 1) more" : ""
        return fact.dropLast() + more + ". See Settings → Agent → Memories."
    }
}
