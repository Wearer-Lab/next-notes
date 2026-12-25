import Foundation
import llama
import NextNotesComputeCore
import NextNotesGrammar

extension NotesModelRuntime {
    /// The prewarm contract, driven through the entry point with no GGUF: each gate
    /// suppresses the warm-up, and two signals while one is in flight share it. The probe
    /// stands in for the file and the routing question, so this is the same test on a Mac
    /// with a model downloaded and one without. Runs under `--selftest-voice-scheduling`.
    static func prewarmSelfTest() async -> Bool {
        let runtime = NotesModelRuntime(spec: NotesModels.spec, gpuLayers: 0)
        var failures: [String] = []

        // 1. A role on another model — OpenRouter, Apple's, a local server — never warms
        //    this runtime, whatever the file situation is.
        let blocked = PrewarmProbeCounter()
        await runtime.setPrewarmProbeForTesting(PrewarmProbeForTesting(
            isModelAvailable: { true },
            isLocalRoute: { _ in false },
            onPrewarm: { await blocked.increment() }
        ))
        await runtime.prewarm().value
        if await blocked.count != 0 {
            failures.append("a non-local assistant role warmed the local model")
        }

        // 2. A model that is not on this Mac is not a load to start.
        let missing = PrewarmProbeCounter()
        await runtime.setPrewarmProbeForTesting(PrewarmProbeForTesting(
            isModelAvailable: { false },
            isLocalRoute: { _ in true },
            onPrewarm: { await missing.increment() }
        ))
        await runtime.prewarm().value
        if await missing.count != 0 {
            failures.append("a missing model file started a prewarm")
        }

        // 3. A second signal while the first warm-up is still running shares it. The
        //    parked probe holds the first one open; the second must not start its own.
        let gate = NotesShutdownProbeGate()
        let coalesced = PrewarmProbeCounter()
        await runtime.setPrewarmProbeForTesting(PrewarmProbeForTesting(
            isModelAvailable: { true },
            isLocalRoute: { _ in true },
            onPrewarm: {
                await coalesced.increment()
                await gate.park()
            }
        ))
        let first = runtime.prewarm()
        for _ in 0..<100 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.started else {
            await runtime.setPrewarmProbeForTesting(nil)
            return false
        }
        let second = runtime.prewarm()
        _ = await second.value
        await gate.release()
        _ = await first.value
        let starts = await coalesced.count
        if starts != 1 {
            failures.append("concurrent prewarms started \(starts) warm-ups")
        }

        await runtime.setPrewarmProbeForTesting(nil)
        let wiring = await prewarmWiringSelfTest()
        if !wiring {
            failures.append("opening a voice session did not ask the entry point for a warm-up")
        }
        return failures.isEmpty
    }

    /// The activation path's half of the contract: opening a voice session asks the entry
    /// point for a warm-up. The typed half is the same one-line call from the Agent pane and
    /// has no seam a headless test can drive; this at least pins that the seam a person
    /// reaches first — the shortcut or the wake word — is wired, not just the runtime.
    @MainActor
    static func prewarmWiringSelfTest() async -> Bool {
        let probe = PrewarmProbeCounter()
        await NotesModelRuntime.shared.setPrewarmProbeForTesting(PrewarmProbeForTesting(
            isModelAvailable: { true },
            isLocalRoute: { _ in true },
            onPrewarm: { await probe.increment() }
        ))
        ActivationController.shared.beginAgent(source: "selftest-prewarm")
        var asked = false
        for _ in 0..<100 {
            if await probe.count > 0 { asked = true; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await NotesModelRuntime.shared.setPrewarmProbeForTesting(nil)
        // `beginAgent` opens the capture session on its own task; close the one it opened
        // before returning so this test leaves no session behind.
        for _ in 0..<100 {
            if AgentCaptureController.shared.isSessionActive { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        await AgentCaptureController.shared.endSession(source: .done)
        return asked
    }

    func releaseNativeContext() {
        guard !nativeWaiters.isEmpty else {
            nativeOwner = false
            finishDeferredShutdownIfIdle()
            scheduleCleanupPrefixRestoreIfNeeded()
            return
        }
        let next = nativeWaiters.indices.min {
            nativeWaiters[$0].workClass.priority < nativeWaiters[$1].workClass.priority
        }!
        nativeWaiters.remove(at: next).continuation.resume(returning: true)
    }

    func finishDeferredShutdownIfIdle() {
        guard deferredShutdown, activeOperations == 0, !nativeOwner,
              nativeWaiters.isEmpty, conversationLeases.isEmpty else { return }
        let reason = deferredUnloadReason ?? .switched
        if reason == .pressure { _ = releaseUnderPressure() }
        else {
            if model != nil { noteUnload(reason: reason) }
            shutdownNow()
        }
        applyPendingSpec()
    }

    /// Frees the weights and the context if nothing has used them for `interval`.
    ///
    /// MiniCPM5-2B is exempt while it is the routed cleanup engine: evicting it
    /// after every quiet stretch replays the cold load on the next dictation,
    /// which is the wait this exemption exists to remove. Use-driven swaps
    /// still apply, and memory pressure still evicts unconditionally
    /// (`noteAndShutdown`) — this skips only the idle timer, never a real need.
    func unloadIfIdle(after interval: TimeInterval = NotesModelRuntime.idleUnload) async {
        guard conversationLeases.isEmpty, activeOperations == 0, model != nil,
              Date().timeIntervalSince(lastUse) >= interval else { return }
        if spec.fileURL == MiniCPMModels.fileURL {
            let stays = await MainActor.run {
                MiniCPMModels.staysResident(
                    choice: Settings.shared.cleanupEngine,
                    cleanupEnabled: Settings.shared.cleanupEnabled,
                    downloaded: MiniCPMModels.isDownloaded
                )
            }
            guard !stays else { return }
        }
        // P1-28: the reason goes to `metrics.jsonl` as well as the system log. §12 keeps the
        // 10-minute idle unload, and the cost of that limit is only arguable if the unloads it
        // causes are legible.
        noteUnload(reason: .idle, residentFor: Date().timeIntervalSince(lastUse))
        shutdown()
        Log.llm.info("\(self.spec.displayName, privacy: .public) unloaded after idling")
    }

    /// P1-28: one row per unload, with why.
    ///
    /// A **span** rather than a new log file (AGENTS.md: one usage log, and `metrics.jsonl` is
    /// the latency file) and a zero duration on purpose — an unload is an instant, and inventing
    /// a duration would make the file's own p50 answer a question nobody asked. The reason
    /// rides in `note`, which is what the field is for.
    func noteUnload(reason: UnloadReason, residentFor: TimeInterval? = nil) {
        let held = residentFor.map { " after \(Int($0))s" } ?? ""
        let note = "model=\(spec.displayName) reason=\(reason.rawValue) resident\(held)"
        MetricsStore.shared.recordAsync(
            LatencySpan(
                name: .modelUnload,
                startedAt: Date(), endedAt: Date(), durationSeconds: 0,
                note: note))
    }

    /// Notes the reason and releases, in one actor hop.
    ///
    /// For the callers outside this actor — memory pressure, and anything else that reaches in
    /// from `Core/`. Two calls would leave a window where a second unload could be noted between
    /// the reason and the release, and the log would carry a reason for something that had not
    /// happened yet.
    func noteAndShutdown(reason: UnloadReason) -> Bool {
        if reason == .pressure { return releaseUnderPressure() == .released }
        guard model != nil else { return false }
        noteUnload(reason: reason)
        return shutdown()
    }

    /// The observed native teardown outcome, rather than a planned unload. No memory
    /// savings are inferred from file size or the process-lifetime RSS high-water mark.
    func releaseUnderPressure() -> PressureReleaseOutcome {
        if Self.swapMustWait(
            activeOperations: activeOperations, loadInFlight: loadTask != nil,
            nativeOwner: nativeOwner, nativeWaiters: nativeWaiters.count,
            conversationLeases: conversationLeases.count
        ) {
            deferredShutdown = true
            deferredUnloadReason = .pressure
            Log.llm.info("residency: notes release deferred operations=\(self.activeOperations) leases=\(self.conversationLeases.count) waiters=\(self.nativeWaiters.count)")
            return .deferred
        }
        let hadAllocations = model != nil || context != nil
        let before = ProcessSnapshot.current().residentMemoryBytes
        let began = Date()
        shutdownNow()
        let after = ProcessSnapshot.current().residentMemoryBytes
        let outcome: PressureReleaseOutcome = hadAllocations ? .released : .absent
        if hadAllocations {
            // Two RSS samples are observations, not attributable freed native bytes.
            let rssBefore = before.map(String.init) ?? "unknown"
            let rssAfter = after.map(String.init) ?? "unknown"
            MetricsStore.shared.recordAsync(LatencySpan(
                name: .modelUnload, startedAt: began, endedAt: Date(),
                durationSeconds: Date().timeIntervalSince(began),
                note: "reason=pressure outcome=\(outcome.rawValue) rssBefore=\(rssBefore) rssAfter=\(rssAfter)"))
        }
        return outcome
    }

    /// Releases model and context. The process-wide backend belongs to `LlamaBackend`.
    @discardableResult
    func shutdown() -> Bool {
        guard activeOperations == 0 else {
            deferredShutdown = true
            return false
        }
        let wasLoaded = model != nil
        shutdownNow()
        return wasLoaded
    }

    func shutdownNow() {
        deferredShutdown = false
        deferredUnloadReason = nil
        idleTask?.cancel()
        idleTask = nil
        if let runtimeGeneration {
            // The pointer teardown is synchronous, but the registry is an actor.
            // The generation check makes this safe if a replacement load starts
            // before this update runs.
            Task {
                _ = await ModelRuntimeManager.shared.markUnloaded(
                    .notes,
                    generation: runtimeGeneration
                )
            }
            self.runtimeGeneration = nil
        }
        if let context {
            llama_free(context)
            self.context = nil
            contextSize = 0
        }
        if let model {
            llama_model_free(model)
            self.model = nil
            vocabulary = nil
            trainedContext = 0
            family = .chatmlThinking
            explicitBOS = false
        }
        // P0-18: whatever the context held is gone; the ledger must not outlive it.
        kvTokens = []
        publishResidency()
    }

    /// The Models tab can hand this runtime a different GGUF at any moment.
    ///
    /// Two things have to hold and neither needs a model file: while the runtime is idle the
    /// swap happens immediately, and while a generation holds the lane it does not — the
    /// choice is recorded and applied the instant the work lets go. A swap that landed
    /// mid-generation would free the weights the sampler is reading from, which is a crash
    /// rather than a wrong answer.
    static func modelSwapSelfTest() async -> Bool {
        let runtime = NotesModelRuntime(spec: NotesModels.spec, gpuLayers: 0)
        // The same folder every installed model lives in. No file is created: the swap is a
        // bookkeeping change, and the load that would open it never runs here.
        let probeName = "nextnotes-swap-probe-\(UUID().uuidString).gguf"
        let chosen = InstalledLocalModel(
            id: "probe/model",
            displayName: "Probe",
            fileURL: ModelSpec.directory.appendingPathComponent(probeName),
            parameterBillions: 4,
            quantization: "Q4_K_M",
            bytes: 1,
            isBuiltIn: false
        )

        // Idle: immediate.
        await runtime.useInstalledModel(chosen)
        guard await runtime.spec.fileName == probeName else { return false }
        await runtime.useInstalledModel(nil)
        guard await runtime.isUsingBuiltInModel else { return false }

        // Busy: deferred until the lane is free.
        let gate = NotesShutdownProbeGate()
        let work = Task {
            try? await runtime.withLane(.background) { _ in await gate.park() }
        }
        for _ in 0..<50 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard await gate.started else {
            work.cancel()
            await gate.release()
            return false
        }
        await runtime.useInstalledModel(chosen)
        let heldOff = await runtime.isUsingBuiltInModel
        await gate.release()
        _ = await work.result
        let swappedAfterwards = await runtime.spec.fileName == probeName
        return heldOff && swappedAfterwards
    }

    /// Exercise the actor re-entrancy seam without loading a GGUF. The same
    /// background lane and public shutdown path are used by real generation
    /// and the memory-pressure guardian.
    static func shutdownDeferralSelfTest() async -> Bool {
        let runtime = NotesModelRuntime(spec: NotesModels.spec, gpuLayers: 0)
        let gate = NotesShutdownProbeGate()
        let work = Task {
            try? await runtime.withBackgroundLane { _ in await gate.park() }
        }
        for _ in 0..<50 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let started = await gate.started
        var refused = false
        if started { refused = !(await runtime.shutdown()) }
        let deferred = await runtime.deferredShutdown
        await gate.release()
        _ = await work.result
        let stillDeferred = await runtime.deferredShutdown
        return started && refused && deferred && !stillDeferred
    }

    /// Pressure reaches the actual native reservation and lease producers without
    /// loading a real model or touching the shared owner's selected file.
    static func pressureOwnershipSelfTest() async -> Bool {
        let runtime = NotesModelRuntime(spec: NotesModels.spec, gpuLayers: 0)
        let gate = NotesShutdownProbeGate()
        let lease = UUID()
        await runtime.beginConversationSession(lease)
        let work = Task {
            try? await runtime.withBackgroundLane { _ in await gate.park() }
        }
        for _ in 0..<100 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.started else {
            work.cancel()
            await gate.release()
            await runtime.endConversationSession(lease)
            return false
        }
        let outcome = await runtime.releaseUnderPressure()
        await gate.release()
        _ = await work.result
        let retainedLease = await runtime.conversationLeases.contains(lease)
        let held = await runtime.deferredShutdown
        let pressureReason = await runtime.deferredUnloadReason == .pressure
        await runtime.endConversationSession(lease)
        let cleared = await runtime.deferredShutdown == false
        let absent = await runtime.releaseUnderPressure() == .absent
        return outcome == .deferred && retainedLease && held && pressureReason && cleared && absent
    }

    /// The prompt renderer the runtime's call sites use (P0-04). The family table lives in
    /// `ChatTemplate`, one renderer per family, including the already-closed empty think
    /// block a hybrid reasoning model needs to start answering immediately.
    static func render(
        forFamily family: ChatTemplateFamily,
        system: String,
        messages: [LLMChatMessage]
    ) -> String {
        ChatTemplate.render(family, system: system, messages: messages)
    }

    /// The planner decode path's piece renderer (P0-04). Control tokens — MiniCPM5's
    /// `<function …>`, Qwen's `<tool_call>`, every family's turn markers — survive into the
    /// text the parser sees because the planner asks for special rendering.
    static func plannerPiece(_ token: llama_token, vocabulary: OpaquePointer) -> String {
        LlamaHelpers.piece(token, vocabulary: vocabulary, renderSpecial: true)
    }

    /// The vocabulary's own default chat template, if it carries one.
    static func chatTemplate(for model: OpaquePointer) -> String? {
        guard let pointer = llama_model_chat_template(model, nil) else { return nil }
        let template = String(cString: pointer)
        return template.isEmpty ? nil : template
    }

    /// Tokenizes a rendered prompt, prepending BOS as a token when the file's template asks
    /// for it and its vocabulary does not add it itself (MiniCPM5). `LlamaHelpers.tokenize`
    /// keeps `add_special` on; this rule is separate and explicit, and BOS is never written
    /// as the text `<s>`.
    func tokenizePrompt(
        _ prompt: String, vocabulary: OpaquePointer
    ) throws -> [llama_token] {
        var tokens = try LlamaHelpers.tokenize(prompt, vocabulary: vocabulary)
        guard explicitBOS else { return tokens }
        let bos = llama_vocab_bos(vocabulary)
        if bos >= 0, tokens.first != bos {
            tokens.insert(bos, at: 0)
        }
        return tokens
    }

    static func samplerParametersForProcess(arguments: [String], requested: String?) -> SamplingParameters {
        let baseline = SamplingParameters(arm: nil, temperature: temperature, topP: topP, minP: minP,
                                          repeatPenalty: repeatPenalty, penaltyWindow: penaltyWindow, seed: seed)
        guard requested == "--selftest-toolloop-live",
              arguments.filter({ $0 == "--sampler-arm" }).count == 1,
              let index = arguments.firstIndex(of: "--sampler-arm"), index + 1 < arguments.count,
              ["baseline", "minicpm-vendor"].contains(arguments[index + 1]) else { return baseline }
        let arm = arguments[index + 1]
        return SamplingParameters(arm: arm, temperature: arm == "baseline" ? temperature : 1,
                                  topP: arm == "baseline" ? topP : 0.95,
                                  minP: arm == "baseline" ? minP : 0,
                                  repeatPenalty: repeatPenalty, penaltyWindow: penaltyWindow, seed: seed)
    }

    /// Slightly stochastic on purpose. Pure greedy decoding on a 4B model loops on list
    /// items — "Action items" repeating one bullet until the token budget runs out — and the
    /// repetition penalty alone doesn't break the loop. The seed is fixed so that pressing
    /// Regenerate twice on an unchanged transcript is a diagnosis, not a dice roll.
    ///
    /// A grammar goes first in the chain: it masks every token that would leave the grammar,
    /// and the samplers after it choose among what is left. The chain accepts each sampled
    /// token into the grammar's state, so no separate bookkeeping is needed here.
    func makeSampler(
        vocabulary: OpaquePointer, grammar: GBNFGrammar?
    ) throws -> UnsafeMutablePointer<llama_sampler>? {
        let sampling = Self.samplerParametersForProcess(
            arguments: CommandLine.arguments, requested: AppRuntimeEnvironment.requestedSelfTestFlag)
        guard sampling.arm != "minicpm-vendor" || family == .minicpm5 else {
            throw LlamaError.samplerFailed
        }
        var parameters = llama_sampler_chain_default_params()
        parameters.no_perf = true
        guard let chain = llama_sampler_chain_init(parameters) else { return nil }
        if let grammar {
            guard let constrained = llama_sampler_init_grammar(vocabulary, grammar.text, grammar.root) else {
                llama_sampler_free(chain)
                throw LlamaError.grammarInvalid
            }
            llama_sampler_chain_add(chain, constrained)
        }
        llama_sampler_chain_add(
            chain,
            llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocabulary),
                sampling.penaltyWindow,
                sampling.repeatPenalty,
                0,
                0
            )
        )
        llama_sampler_chain_add(chain, llama_sampler_init_min_p(sampling.minP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(sampling.topP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(sampling.temperature))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(sampling.seed))
        return chain
    }

    /// Loads once, however many callers ask at once.
    ///
    /// The load suspends twice — on the backend, and then for as long as a dictation cleanup
    /// takes to release its context — and an actor is re-entrant across both. Without one
    /// shared task, a Regenerate that arrives while an automatic summary is waiting on that
    /// gate loads a second full copy of the weights and leaks the first, which is exactly
    /// the swapping the gate exists to prevent.
    ///
    /// When `schedulerJobID` is set (outer `withBackgroundLane`), the load checkpoints
    /// before the heavy mmap so a queued `realtimeASR` job can take the lane first.
    /// P1-28: a launch-time diagnostic must never load a model.
    ///
    /// The trace behind this found four "reloads" on 2026-09-27 that were **four processes**,
    /// not four reloads: `--usage-report`, `--notes-context-live` and the other launch-time
    /// diagnostics run as the real app, at least one of them loaded the model, and one crashed
    /// inside a llama load during `NSApp.terminate`. A second copy of the weights in another
    /// process then pushed this one's weights out of memory — 6.0 s to prefill 172 tokens, for
    /// a process whose only job was to print a report.
    ///
    /// So the refusal is here, in the one function that loads, rather than in each diagnostic:
    /// a list of flags that each has to remember is a list that forgets one. The check is
    /// **prefix-based** and names the shape (`--usage-report`, `--selftest-…`, `--probe-…`,
    /// `--notes-context-live`) rather than enumerating today's flags, so a new diagnostic is
    /// covered the day it is written.
    ///
    /// `loadAttemptCount` is left at 0, so a self-test can prove the load never started rather
    /// than only that a flag was seen.
    nonisolated static func refusesToLoadForLaunchDiagnostic() -> Bool {
        // `--selftest-` is deliberately **absent**, and the first version of this list included
        // it — which broke `--selftest-llm-prefix-cache`, whose live half drives a **private**
        // runtime and legitimately needs a load. A self-test already reaches a model through
        // private instances and temp stores; what it must never do is touch the *shared*
        // runtime, and that is enforced where the harness is installed rather than by a flag
        // prefix. The list below is the diagnostics that run **as the app, in place of it**.
        let diagnostic = ["--usage-report", "--notes-context-live", "--probe-", "--avatar-sheet",
                          "--settings-sheet", "--meeting-quality-report"]
        return CommandLine.arguments.contains { argument in
            diagnostic.contains { argument.hasPrefix($0) }
        }
    }

    func loadIfNeeded(schedulerJobID: UUID? = nil, optional: Bool = false) async throws {
        try checkTerminationAdmission()
        if optional { try checkOptionalAdmission() }
        if optional, let optionalLoadProbeForTesting {
            await optionalLoadProbeForTesting()
            try checkOptionalAdmission()
            return
        }
        if model != nil, vocabulary != nil { return }
        if Self.refusesToLoadForLaunchDiagnostic() {
            Log.agent.info("model load refused: a launch-time diagnostic is running")
            throw AgentError.backendUnavailable(
                "A launch-time diagnostic is running, so no model was loaded.")
        }
        if let loadTask { return try await loadTask.value }
        // Nothing is loaded and nothing is loading, which is the only safe moment to adopt a
        // model the user chose while the previous one was busy.
        applyPendingSpec()

        let jobID = schedulerJobID
        let task = Task<Void, Error> {
            defer {
                self.loadTask = nil
                self.publishResidency()
            }
            let loadTrace = LatencyTrace.start(.modelLoad)
            let generation = await ModelRuntimeManager.shared.beginLoading(.notes)
            self.setRuntimeGeneration(generation)
            do {
                try await self.load(schedulerJobID: jobID, optional: optional)
                loadTrace.end(note: "app_llm")
                _ = await ModelRuntimeManager.shared.markReady(
                    .notes,
                    generation: generation
                )
            } catch {
                if optional, error is CancellationError {
                    self.deferredShutdown = true
                    self.deferredUnloadReason = self.pressureSnapshot().allowsOptionalWork
                        ? .shutdown : .pressure
                }
                loadTrace.end(note: "app_llm failed")
                // A missing download and a file this build cannot open are expected
                // configuration states, not a wedged GPU/runtime. Leave the owner
                // retryable, so a later turn can resolve to another provider.
                let retryable: Bool
                if error is CancellationError { retryable = true }
                else if let llamaError = error as? LlamaError {
                    switch llamaError {
                    case .modelMissing, .modelUnopenable: retryable = true
                    default: retryable = false
                    }
                } else {
                    retryable = false
                }
                if retryable {
                    _ = await ModelRuntimeManager.shared.markUnloaded(
                        .notes,
                        generation: generation
                    )
                } else {
                    _ = await ModelRuntimeManager.shared.markWedged(
                        .notes,
                        generation: generation,
                        error: error.localizedDescription
                    )
                }
                throw error
            }
        }
        loadTask = task
        publishResidency()
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            // This task belongs to speculative work. Required consumers are never
            // cancelled by a pressure/admission decision.
            if optional { task.cancel() }
        }
    }

    func setRuntimeGeneration(_ generation: UInt64) {
        runtimeGeneration = generation
    }

    func load(schedulerJobID: UUID? = nil, optional: Bool = false) async throws {
        try checkTerminationAdmission()
        if optional { try checkOptionalAdmission() }
        loadAttemptCount += 1
        // The first load of the process adopts whatever the user picked last time, unless
        // something read `activeSpec` earlier and adopted it already.
        await adoptSavedSelectionIfNeeded()
        try checkTerminationAdmission()
        if optional { try checkOptionalAdmission() }
        // Nothing is loaded at this point — this is the load — so a choice that was recorded
        // while a generation held the lane can be taken up now, before the file is opened.
        if model == nil { applyPendingSpec() }

        // A chosen model whose file has gone — deleted in Finder, or on a volume that is no
        // longer mounted — is a configuration problem, not a failure. The runtime goes back
        // to the built-in spec and reports `.modelMissing`; the call path names what will
        // answer, because the runtime never touches the library and never opens a
        // replacement file on its own.
        let fixtureSize = modelFileForTerminationTesting.flatMap {
            try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        let isDownloaded = modelFileForTerminationTesting == nil
            ? spec.isDownloaded : Int64(fixtureSize ?? 0) == spec.expectedBytes
        if !isDownloaded {
            // The built-in model simply hasn't been downloaded yet — the caller handles that.
            guard !isUsingBuiltInModel else { throw LlamaError.modelMissing }
            spec = NotesModels.spec
            pendingSpec = nil
            throw LlamaError.modelMissing
        }

        ModelResidencyPolicy.installPressureObserver()

        await LlamaBackend.shared.initialize()
        try checkTerminationAdmission()
        // Both models are gigabytes and both are resident at once if this waits for nothing.
        // The dictation path is the one with a person waiting on it, so notes generation
        // yields: it loads only once the cleanup pass in flight has released its context.
        //
        // One-directional only. Do not call beginCleanup() here — on-device cleanup is this
        // same runtime, and closing the cycle deadlocks (AGENTS.md).
        await LlamaBackend.shared.awaitCleanupIdle()
        try checkTerminationAdmission()

        if let schedulerJobID {
            await ComputeScheduler.shared.checkpoint(schedulerJobID)
        }

        // Peak is never the sum: the embedder and the notes model are never loaded
        // together. `loadTask` is already set, so the embedder refuses to load again
        // until this model is gone.
        await EmbeddingRuntime.shared.stopNow()
        try checkTerminationAdmission()
        if optional { try checkOptionalAdmission() }

        var modelParameters = llama_model_default_params()
        modelParameters.n_gpu_layers = gpuLayers
        // mmap rather than a read into anonymous memory: the weights stay file-backed, so
        // the kernel can evict them under pressure instead of the app being killed.
        modelParameters.load_mode = LLAMA_LOAD_MODE_MMAP
        // Repacking quantized weights doubles peak memory during load, which is exactly the
        // moment this process is least able to afford it.
        modelParameters.use_extra_bufts = false

        // A GGUF built for an architecture this llama.cpp does not implement returns null
        // here rather than crashing — but only because the load is guarded. The user chose
        // this file from a list of thousands, so "unsupported" is an ordinary outcome, and
        // the app has to keep working through it rather than refusing to write notes.
        //
        // The failure is remembered so no resolution path selects this file again on this
        // build, and the runtime returns to the built-in spec **without opening it**: a
        // silent replacement file is how the notice ended up claiming Gemma on a Mac where
        // Gemma had never been downloaded.
        guard let (loadedModel, loadedVocabulary) = Self.openNative(spec, parameters: modelParameters, fileURL: modelFileForTerminationTesting) else {
            let failed = spec
            if !isUsingBuiltInModel {
                await openFailureSink?(failed, "open failed")
                spec = NotesModels.spec
                pendingSpec = nil
                throw LlamaError.modelUnopenable(failed.displayName)
            }
            throw LlamaError.modelLoadFailed
        }

        model = loadedModel
        vocabulary = loadedVocabulary
        trainedContext = Int(llama_model_n_ctx_train(loadedModel))
        publishResidency()
        // P0-04: the file itself names its turn markers. `llama_model_chat_template` is the
        // default template the vocabulary carries; the GGUF key is the same string and is
        // only read when the model reports none, for architecture and pre-tokenizer too.
        let metadata = GGUFMetadata.read(modelFileForTerminationTesting ?? spec.fileURL)
        let template = Self.chatTemplate(for: loadedModel) ?? metadata?.chatTemplate
        family = ChatTemplate.detect(
            template: template,
            architecture: metadata?.architecture,
            preTokenizer: metadata?.preTokenizer)
        explicitBOS = ChatTemplate.needsExplicitBOS(
            template: template,
            vocabularyAddsBOS: llama_vocab_get_add_bos(loadedVocabulary))
        Log.llm.info(
            """
            \(self.spec.displayName, privacy: .public) template family=\
            \(self.family.rawValue, privacy: .public) explicitBOS=\(self.explicitBOS)
            """)
        // The timer starts at the load, not at the first generation: weights loaded by the
        // Models tab, or by a generation that then failed, are as resident as weights that
        // wrote notes, and would otherwise stay loaded until the app quits.
        lastUse = Date()
        scheduleIdleUnload()
        let metal = await LlamaBackend.shared.isMetalAvailable && gpuLayers > 0
        if optional { try checkOptionalAdmission() }
        Log.llm.info("""
            \(self.spec.displayName, privacy: .public) loaded on \
            \(metal ? "GPU" : "CPU", privacy: .public)
            """)
    }

    /// Returns a context large enough for this prompt, building a new one when the current
    /// one is the wrong size.
    func ensureContext(promptTokens: Int, maxTokens: Int) throws -> OpaquePointer {
        guard let model else { throw LlamaError.notLoaded }

        let wanted = promptTokens + maxTokens + Self.contextHeadroom
        let rounded = ((wanted + Self.contextGranularity - 1) / Self.contextGranularity)
            * Self.contextGranularity
        let size = min(max(rounded, Self.minContextTokens), contextTokens)

        // P0-18: only grow. Rebuilding an adequate context throws away every KV entry it
        // holds, and with prefix reuse that is the whole cost this runtime exists to avoid —
        // a smaller prompt than last time must keep the bigger context it already has.
        if let context, contextSize >= size { return context }
        if let context {
            llama_free(context)
            self.context = nil
            contextSize = 0
            // A freed context takes its KV entries with it; the ledger has to follow.
            kvTokens = []
        }

        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(size)
        parameters.n_batch = UInt32(Self.batchTokens)
        parameters.n_ubatch = UInt32(Self.batchTokens)
        // Enable Flash Attention (auto selects Metal FA when supported by the loaded GGUF)
        // and Q8_0 KV cache quantization when GPU offload is active to halve KV memory on 16 GB Macs.
        parameters.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        if gpuLayers > 0 {
            parameters.type_k = GGML_TYPE_Q8_0
            parameters.type_v = GGML_TYPE_Q8_0
        }
        // Two cores are left for the audio threads and the UI. Summarization runs while a
        // meeting may still be transcribing, and a runtime that takes every core makes the
        // live transcript stutter.
        let threads = max(1, min(8, ProcessInfo.processInfo.processorCount - 2))
        parameters.n_threads = Int32(threads)
        parameters.n_threads_batch = Int32(threads)

        guard let created = llama_init_from_model(model, parameters) else {
            throw LlamaError.contextLoadFailed
        }
        context = created
        contextSize = size
        kvTokens = []
        return created
    }

    func scheduleIdleUnload() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleUnload))
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }
}
