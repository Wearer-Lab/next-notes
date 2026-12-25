import Foundation
import llama
import NextNotesComputeCore

/// What trying one installed file for real found.
///
/// The difference between `.opensButCannotAnswer` and `.answered` is the whole point of
/// P0-02: a GGUF can open — llama.cpp reads its metadata and vocabulary happily — and
/// then fail to build a context, which is exactly what an MTP draft head does. Opening
/// is not answering, and only `.answered` with a generated token may switch the active
/// model or delete anything.
enum ModelTrialResult: Codable, Sendable, Equatable, Hashable {
    case answered(tokens: Int, seconds: Double)
    case opensButCannotAnswer(String)
    case cannotOpen(String)

    /// The token count when the file actually answered, and nil otherwise.
    ///
    /// The one question the post-download policy, the Models tab and the metal self-test
    /// ask of a trial: a file that opens but produced no token has not answered, and only
    /// an answer may switch the active model or delete anything.
    var answeredTokens: Int? {
        guard case .answered(let tokens, _) = self else { return nil }
        return tokens
    }
}

/// A general llama.cpp text-generation runtime, sized for whole meeting transcripts.
///
/// Generalised from `S1MiniRuntime`, which stays as it is: that one is a hot-path
/// normalizer with a fixed 2K context that must never leave the CPU, and this one is a
/// background summarizer that wants the GPU and a context sized to the transcript in hand.
/// The three things they genuinely share — tokenizing, detokenizing, filling a batch — live
/// in `LlamaHelpers`.
///
/// Two properties matter on a 16 GB machine:
/// - **The context is sized per prompt.** A 32K context on this architecture reserves
///   several gigabytes of KV cache whether or not the transcript needs it, so the context is
///   built to fit the prompt and rebuilt when the next one doesn't fit.
/// - **The model unloads when idle.** Gigabytes of resident weights for a meeting that ended
///   half an hour ago are gigabytes the rest of the Mac could be using.
///
/// Compute residency (S4):
/// - Meeting load/generation use `background`; interactive conversation uses
///   `realtimeAgent`. The one native context is reserved for a whole generation,
///   so a queued voice turn runs next but cannot corrupt an in-flight notes pass.
/// - Before loading, this runtime still waits on `LlamaBackend.awaitCleanupIdle()`.
///   It must **never** call `beginCleanup()` — that closes the gate and deadlocks
///   on-device cleanup (`AppLLMCleanupFormatter`).
/// - Under memory pressure, `ModelResidencyPolicy` may call `shutdown()` before it
///   unloads diarization. Wake/KWS and Parakeet stay warm.
actor NotesModelRuntime {
    /// The shared notes and voice model. Other instances exist only in `--selftest-llm-metal`, which loads a
    /// second, smaller GGUF on the GPU to prove Metal and CPU runtimes coexist.
    ///
    /// A file that fails a real full-weight open is recorded here, through the store the
    /// library and the role store read, so the same file is never selected again on this
    /// build. The record is read-only for a self-test: under the harness the store is a
    /// per-run suite.
    static let shared = NotesModelRuntime(
        spec: NotesModels.spec,
        gpuLayers: NotesModelRuntime.allGPULayers,
        openFailureSink: { spec, reason in
            await MainActor.run {
                ModelOpenFailureStore.shared.record(
                    path: spec.fileURL.path, bytes: spec.expectedBytes, reason: reason)
            }
        }
    )

    /// Offload everything. The built-in model file is a few GB against 16 GB of unified
    /// memory, so there is no layer-splitting decision to make — either Metal is on or it isn't.
    static let allGPULayers: Int32 = 99

    /// The built-in model trains to a much longer window, but a runtime context that size
    /// would reserve more memory than this machine has. 32K is roughly four hours of
    /// speech, which is longer than any meeting the app will be asked to summarise in one pass.
    static let maxContextTokens = 32_768
    /// Below this, sizing the context to the prompt costs more rebuilds than it saves memory.
    static let minContextTokens = 2_048
    /// Room for the chat template's own tokens and for a sampler that runs slightly past
    /// the budget before it hits a stop token.
    static let contextHeadroom = 256
    static let contextGranularity = 512
    static let batchTokens: Int32 = 512

    /// How long the weights stay resident with nothing to do.
    static let idleUnload: TimeInterval = 10 * 60

    /// The model file currently loaded, or the one the next load will use.
    ///
    /// A `var` since the Models tab can hand the app a different GGUF. It only ever changes
    /// while nothing is loaded: a swap while a generation is in flight would free the
    /// weights its sampler is reading from.
    var spec: ModelSpec
    /// A model the user chose that has not been switched to yet, because work was running.
    var pendingSpec: ModelSpec?
    let gpuLayers: Int32

    var model: OpaquePointer?
    var context: OpaquePointer?
    var vocabulary: OpaquePointer?
    var contextSize = 0
    var trainedContext = 0
    /// The turn markers the loaded file's own template names (P0-04). Every prompt this
    /// runtime renders, every stop marker its decode loops look for, comes from here.
    var family: ChatTemplateFamily = .chatmlThinking
    /// True when the template asks for BOS and the vocabulary does not add it itself
    /// (MiniCPM5). The token is prepended to the token list, never written as text.
    var explicitBOS = false
    /// The tokens whose KV entries currently sit at positions `0..<kvTokens.count` in the
    /// live context (P0-18). `preparePrefix` keeps it in step with the memory: it is set to
    /// the prompt after a successful prefill, extended token by token as generation decodes,
    /// and emptied whenever the contents stop being known — a context rebuild, a model swap,
    /// a shutdown, a decode error or a cancellation.
    var kvTokens: [llama_token] = []
    /// What the last prefill did (P0-18): the prompt it was given, how much of it the KV
    /// cache already held, how much it decoded, and how long that took.
    var lastPrefillStats: PrefillStats?

    var lastUse = Date()
    var idleTask: Task<Void, Never>?
    var conversationLeases: Set<UUID> = []
    /// The load in flight, so two callers share one.
    var loadTask: Task<Void, Error>?
    /// How many times `load(schedulerJobID:)` has begun since this runtime was created.
    /// The P0-14 self-test proves a prewarm after a failed file attempts no further load.
    var loadAttemptCount = 0
    /// Where a full-weight open failure is recorded. The shared runtime's is the production
    /// store; a self-test injects its own so the record lands in an isolated suite.
    var openFailureSink: (@Sendable (ModelSpec, String) async -> Void)?

    func setOpenFailureSinkForTesting(_ sink: (@Sendable (ModelSpec, String) async -> Void)?) {
        openFailureSink = sink
    }

    /// Token for the current load in `ModelRuntimeManager`.
    var runtimeGeneration: UInt64?
    /// Actor methods re-enter while a generation awaits a scheduler checkpoint.
    /// A pressure callback must not free the native context during that gap.
    var activeOperations = 0
    var deferredShutdown = false
    var deferredUnloadReason: UnloadReason?
    let pressureSnapshot: @Sendable () -> ModelResidencyPolicy.PressureSnapshot
    /// Isolated fixture replaces only the heavy optional load after real lane/admission.
    var optionalLoadProbeForTesting: (@Sendable () async -> Void)?

    func setOptionalLoadProbeForTesting(_ probe: (@Sendable () async -> Void)?) {
        optionalLoadProbeForTesting = probe
    }
    // Exact isolated native quit fixture only. Nil on every production load.
    var modelFileForTerminationTesting: URL?
    var decodeObserverForTerminationTesting: (@Sendable (Bool, Int32?) -> Void)?

    func configureTerminationNativeFixture(
        modelFile: URL, observer: @escaping @Sendable (Bool, Int32?) -> Void
    ) throws {
        let file = modelFile.standardizedFileURL.resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory
            .standardizedFileURL.resolvingSymlinksInPath()
        let directory = file.deletingLastPathComponent()
        let prefix = "NextNotesNativeTerminationTest-"
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination",
              modelFile.standardizedFileURL.path == file.path,
              directory.deletingLastPathComponent().path == temporary.path,
              directory.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(directory.lastPathComponent.dropFirst(prefix.count))) != nil,
              model == nil, loadTask == nil, !nativeOwner else {
            throw CocoaError(.fileReadNoPermission)
        }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard
              values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? 0) == spec.expectedBytes else {
            throw CocoaError(.fileReadNoPermission)
        }
        modelFileForTerminationTesting = file
        decodeObserverForTerminationTesting = observer
    }

    func decodeNative(_ context: OpaquePointer, _ batch: llama_batch) -> Int32 {
        decodeObserverForTerminationTesting?(true, nil)
        let result = llama_decode(context, batch)
        decodeObserverForTerminationTesting?(false, result)
        return result
    }

    var terminationRequested = false
    var terminationLoadTask: Task<Void, Error>?

    /// Permanently close this native owner. Fail existing queued reservations instead
    /// of handing a context to work that has not entered when quit was accepted.
    func beginTermination() {
        guard !terminationRequested else { return }
        terminationRequested = true
        terminationLoadTask = loadTask
        terminationLoadTask?.cancel()
        let queued = nativeWaiters
        nativeWaiters.removeAll()
        for waiter in queued { waiter.continuation.resume(returning: false) }
    }

    /// Join separately owned loading, then obtain the SAME reservation after its
    /// previous native owner releases it. Never free the process-wide backend here.
    func finishTermination() async -> Bool {
        beginTermination()
        if let loading = terminationLoadTask { _ = await loading.result }
        guard await reserveNativeContext(for: .background, duringTermination: true) else { return false }
        defer { releaseNativeContext() }
        guard activeOperations == 0, loadTask == nil else { return false }
        shutdownNow()
        terminationLoadTask = nil
        return true
    }

    func checkTerminationAdmission() throws {
        if terminationRequested { throw CancellationError() }
        try Task.checkCancellation()
    }

    var nativeOwner = false
    var nativeWaiters: [(id: UUID, workClass: WorkClass, continuation: CheckedContinuation<Bool, Never>)] = []
    /// Test-only signal after a real native prefill chunk has decoded.
    var prefillChunkObserverForTesting: (@Sendable () -> Void)?

    // MARK: Dictation cleanup: phase probe and its system prefix

    /// The live phase counters of the dictation cleanup pass that owns the native context,
    /// nil otherwise. Only `completeForDictationCleanup` sets it, while it holds
    /// `nativeOwner`, so no other pass can be inside the shared bodies that write it.
    var cleanupProbe: CleanupPassProbe?
    /// A cleanup pass holds the context (through its own release).
    var cleanupPassActive = false
    /// The system prompt of the last cleanup pass that answered, and the file it ran on.
    /// One runtime and one KV sequence serve cleanup, meeting notes, reconcile, the agent
    /// worker and memory review on this Mac; every one of those overwrites the ~1,300-token
    /// cleanup prefix, and the next dictation re-decoded all of it on its own clock
    /// (`usage.jsonl`: `cachedTokens` 0 after notes at 15:33 and 18:49 on 2026-10-07).
    /// System text only — never the dictated words.
    var lastCleanupSystem: String?
    var lastCleanupFile: URL?
    /// The background re-prefill of that prefix, scheduled after a foreign pass.
    var cleanupPrefixRestore: Task<Void, Never>?
    /// The restore holds the native context right now (a dictation may cancel it).
    var restoringCleanupPrefix = false
    /// How long the runtime must be idle before a restore runs, so a multi-round agent
    /// turn or a notes map step keeps its own prefix between rounds.
    var cleanupPrefixRestoreQuiet: Duration = .seconds(5)
    /// Off under the self-test harness unless a fixture turns it on, so no other fixture's
    /// reuse counts move.
    var cleanupPrefixRestoreEnabledForTesting = false

    func setCleanupPrefixRestoreForTesting(enabled: Bool, quiet: Duration) {
        cleanupPrefixRestoreEnabledForTesting = enabled
        cleanupPrefixRestoreQuiet = quiet
    }

    /// Waits for a scheduled restore, if any, to finish. Test-only.
    func awaitCleanupPrefixRestoreForTesting() async {
        await cleanupPrefixRestore?.value
    }

    func setPrefillChunkObserverForTesting(_ observer: (@Sendable () -> Void)?) {
        prefillChunkObserverForTesting = observer
    }

    /// The statistics of the last prefill (`--selftest-llm-prefix-cache`).
    func prefillStatsForTesting() -> PrefillStats? { lastPrefillStats }

    /// Clears the live KV memory and forgets what is in it. Test-only entry point for the
    /// equality probe; production resets happen at the same moments through `preparePrefix`
    /// and the runtime's teardown paths.
    func resetPrefixCacheForTesting() {
        resetPrefixCache()
    }

    /// Forgets what the KV cache holds without discarding the context. The one producer of
    /// state the next `preparePrefix` can act on; every path that invalidates the cache
    /// without freeing it goes through here.
    func resetPrefixCache() {
        if let context {
            llama_memory_clear(llama_get_memory(context), true)
        }
        kvTokens = []
    }

    /// The warm-up in flight, so two signals share one and a caller can cancel it.
    var prewarmInFlight = false
    /// Test-only replacement for the questions a prewarm asks. Nil in production.
    var prewarmProbeForTesting: PrewarmProbeForTesting?

    /// What a prewarm asks, answerable without a model file so a self-test can drive the
    /// contract on a Mac whose model is downloaded and one whose is not, the same way.
    struct PrewarmProbeForTesting: Sendable {
        var isModelAvailable: @Sendable () -> Bool
        var isLocalRoute: @Sendable (Bool) async -> Bool
        var onPrewarm: @Sendable () async -> Void
    }

    func setPrewarmProbeForTesting(_ probe: PrewarmProbeForTesting?) {
        prewarmProbeForTesting = probe
    }

    init(
        spec: ModelSpec,
        gpuLayers: Int32,
        openFailureSink: (@Sendable (ModelSpec, String) async -> Void)? = nil,
        pressureSnapshot: @escaping @Sendable () -> ModelResidencyPolicy.PressureSnapshot = {
            ModelResidencyPolicy.pressureSnapshot
        }
    ) {
        self.spec = spec
        self.gpuLayers = gpuLayers
        self.openFailureSink = openFailureSink
        self.pressureSnapshot = pressureSnapshot
    }

    var isLoaded: Bool { model != nil }

    // MARK: - Choosing a model

    /// A model the user installed from the library, as a `ModelSpec` this runtime can load.
    ///
    /// `expectedSHA256` is nil rather than the Hub's hash: the download already verified it
    /// byte for byte before the file was allowed into Application Support, and re-hashing
    /// four gigabytes on every load would add a minute to a cold start.
    ///
    /// **`ModelSpec.fileURL` is `ModelSpec.directory` plus the file name**, not the `url`
    /// field — so this is only correct for a model that lives in Application Support's
    /// Models folder. Every installed model does: `ModelLibraryStore` downloads into that
    /// folder and `InstalledModelLibrary` records the same path.
    nonisolated static func spec(for model: InstalledLocalModel) -> ModelSpec {
        ModelSpec(
            displayName: model.displayName,
            fileName: model.fileURL.lastPathComponent,
            url: model.fileURL,
            expectedBytes: model.bytes,
            expectedSHA256: nil
        )
    }

    /// Point the runtime at the model the user picked in the Models tab.
    ///
    /// One model is resident at a time, so this is a swap rather than an addition. It never
    /// frees anything that is in use: while a generation, a queued request or a voice
    /// conversation holds the runtime, the choice is recorded and the swap happens at the
    /// moment the last of them lets go — which is also when `deferredShutdown` runs, and for
    /// the same reason.
    func useInstalledModel(_ model: InstalledLocalModel?) {
        let next = model.map(Self.spec(for:)) ?? NotesModels.spec
        guard next.fileURL != spec.fileURL else {
            pendingSpec = nil
            return
        }
        pendingSpec = next
        if Self.swapMustWait(
            activeOperations: activeOperations,
            loadInFlight: loadTask != nil,
            nativeOwner: nativeOwner,
            nativeWaiters: nativeWaiters.count,
            conversationLeases: conversationLeases.count
        ) {
            // Same gate as a pressure shutdown: the weights go when nothing is reading them.
            deferredShutdown = true
        } else {
            // Idle — including "loaded but idle", which is the ordinary case a second after
            // the last answer. Freeing the weights here is what makes the *next* answer come
            // from the model the person just picked; waiting for a generation that has not
            // started yet would let that generation run on the old one.
            applyPendingSpec()
        }
    }

    /// The awaited form of `useInstalledModel`, for a caller that needs the swap decided
    /// before it asks which model will answer.
    ///
    /// `useInstalledModel` is synchronous inside the actor, so awaiting *this* is what
    /// removes the race the old fire-and-forget `Task` created: by the time it returns,
    /// `(pendingSpec ?? spec).fileURL` is the chosen model's — applied when nothing was
    /// running, recorded as pending behind the work in flight otherwise.
    func select(_ model: InstalledLocalModel?) async {
        // An awaited explicit selection is newer than the saved one: the first load must
        // not adopt the saved choice over it (the launch MiniCPM warm-up selected its pin
        // and then loaded whatever the library row named).
        didAdoptSavedSelection = true
        useInstalledModel(model)
    }

    /// Whether a model chosen right now has to wait for work already in flight.
    ///
    /// Resident weights alone are **not** a reason to wait — nothing is reading them, and
    /// `applyPendingSpec` frees them before it swaps. Only work that is running, queued,
    /// loading, or held open by a voice session is, because each of those either owns the
    /// native context or is about to.
    static func swapMustWait(
        activeOperations: Int,
        loadInFlight: Bool,
        nativeOwner: Bool,
        nativeWaiters: Int,
        conversationLeases: Int
    ) -> Bool {
        activeOperations > 0 || loadInFlight || nativeOwner || nativeWaiters > 0 || conversationLeases > 0
    }

    /// True while this runtime is on the model that ships with the app.
    var isUsingBuiltInModel: Bool { spec.fileURL == NotesModels.spec.fileURL }

    var didAdoptSavedSelection = false

    /// The model file the next answer will come from, with the saved choice adopted first.
    ///
    /// Availability is asked before anything is generated, and the answer has to be about the
    /// model the app is actually going to use. Reading `spec` alone reported on the built-in
    /// model until the first load — so a person whose only model came from Hugging Face was
    /// told the built-in one was missing, generation never started, the load that adopts the
    /// saved choice never ran, and the same thing happened on every launch.
    func activeSpec() async -> ModelSpec {
        await adoptSavedSelectionIfNeeded()
        return pendingSpec ?? spec
    }

    /// Reads the saved choice once per process.
    func adoptSavedSelectionIfNeeded() async {
        guard !didAdoptSavedSelection else { return }
        didAdoptSavedSelection = true
        // Self-tests must not have their model swapped out from under them by whatever the
        // person who owns this Mac happened to choose in the UI — except the two flags that
        // exist to answer a question about the real model this Mac has selected (P0-14b,
        // the Metal probe), which read it and write nothing.
        guard !AppRuntimeEnvironment.isSelfTestActive || SelfTest.allowsSavedModelSelection else { return }
        let chosen = await MainActor.run { InstalledModelLibrary.shared.activeModel }
        // Records the choice, and applies it straight away unless work is in flight — in
        // which case `load` below applies it, since nothing is loaded by then either.
        useInstalledModel(chosen)
    }

    /// Opens a GGUF, or returns nil. Never traps, never leaks a half-opened model.
    static func openNative(
        _ candidate: ModelSpec, parameters: llama_model_params, fileURL: URL? = nil
    ) -> (OpaquePointer, OpaquePointer)? {
        let file = fileURL ?? candidate.fileURL
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        // P0-13's unopenable-model probe counts every full-weight open.
        LlamaLoadProbe.noteFullWeightLoad()
        guard let loaded = llama_model_load_from_file(file.path, parameters) else { return nil }
        guard let vocabulary = llama_model_get_vocab(loaded) else {
            llama_model_free(loaded)
            return nil
        }
        return (loaded, vocabulary)
    }

    /// Swaps in the chosen model. Only safe with nothing loaded and nothing running.
    func applyPendingSpec() {
        guard let pendingSpec else { return }
        // P1-28: A model chosen while this runtime held one: the switch, not an idle unload.
        // Only when weights were actually resident — a fresh process relabelling its
        // never-loaded placeholder spec used to file "model=Gemma 4 E4B reason=switched"
        // on every launch, which read as a reload ping-pong that never happened.
        if model != nil {
            noteUnload(reason: .switched)
            shutdownNow()
        }
        spec = pendingSpec
        self.pendingSpec = nil
        // P0-18: a different file means a different vocabulary, so the cached token ids
        // describe nothing. Every swap goes through here — immediately when idle, later
        // when work held the lane (`useInstalledModel` only records it as pending).
        resetPrefixCache()
        Log.llm.info("model library: now using \(self.spec.displayName, privacy: .public)")
    }

    /// Seconds since the model last generated, or nil while it is generating, queued, or
    /// held by a voice conversation. The memory review waits for a minute of this, so a
    /// background review never makes the next voice reply slow.
    var idleSeconds: TimeInterval? {
        guard activeOperations == 0, conversationLeases.isEmpty, nativeWaiters.isEmpty, !nativeOwner else {
            return nil
        }
        return Date().timeIntervalSince(lastUse)
    }

    /// Loaded, loading, generating, queued or leased. The embedding runtime never loads
    /// while this is true, so the notes model and the embedder are never resident together.
    var isResidentOrBusy: Bool {
        model != nil || loadTask != nil || activeOperations > 0 || nativeOwner || !nativeWaiters.isEmpty
            || !conversationLeases.isEmpty
    }

    /// The usable prompt budget, once the model is loaded and its trained context is known.
    var contextTokens: Int {
        trainedContext > 0 ? min(trainedContext, Self.maxContextTokens) : Self.maxContextTokens
    }

    /// The lane a prewarm holds.
    ///
    /// Voice asks as a voice turn, but the warm-up must never hold the class the
    /// live frontend acquires: equal priority does not preempt, so a cold 4B load at
    /// `.realtimeAgent` queues the next spoken turn behind 11–25 s of weights and
    /// prefill. A prewarm at `.background` is parked at the load's checkpoint the
    /// moment the frontend asks for `.realtimeAgent`.
    ///
    /// `voice` stays in the signature for the log line; both routes warm at
    /// `.background`.
    nonisolated static func prewarmWorkClass(voice: Bool) -> WorkClass {
        .background
    }

    /// Warm the weights ahead of an agent turn, without generating and without UI.
    ///
    /// Called when someone signals they are about to use the agent — the Agent pane opens,
    /// a wake word or the shortcut opens a voice session, a voice turn routes to work —
    /// and **never at launch**. The weights are gigabytes and this runtime releases them
    /// after ten quiet minutes (`idleUnload`), so a launch-time load would hold them all day
    /// for a feature used in bursts, and would usually have let them go again before the
    /// first turn arrived. Prewarming on intent spends the same seconds while the person is
    /// still typing or speaking, and the ten-minute timer reclaims them when the signal
    /// never becomes a turn.
    ///
    /// A no-op when the weights are resident or a load is already in flight; when the
    /// agent's own routing would not use this runtime — voice always prefers the built-in
    /// model whatever the assistant role says, a typed turn asks the role, and a person on
    /// OpenRouter or Apple's model never pays for a local load; and when the model file is
    /// not on this Mac. Fire-and-forget: the caller gets the task and may cancel it, and a
    /// turn that arrives meanwhile shares the same `loadTask` rather than starting a second.
    @discardableResult
    nonisolated func prewarm(voice: Bool = false) -> Task<Void, Never> {
        Task { await self.prewarmIfNeeded(voice: voice) }
    }

    func prewarmIfNeeded(voice: Bool) async {
        // A self-test must never pull gigabytes into memory as a side effect of driving
        // the UI or a voice session; the probe is how the contract is exercised instead.
        guard !terminationRequested, !AppRuntimeEnvironment.isSelfTestActive || prewarmProbeForTesting != nil else { return }
        guard pressureSnapshot().allowsOptionalWork else { return }
        guard model == nil, loadTask == nil, !prewarmInFlight else { return }
        prewarmInFlight = true
        defer { prewarmInFlight = false }

        let available: Bool
        if let probe = prewarmProbeForTesting {
            available = probe.isModelAvailable()
        } else {
            available = await activeSpec().isDownloaded
        }
        guard available else { return }

        let isLocal: Bool
        if let probe = prewarmProbeForTesting {
            isLocal = await probe.isLocalRoute(voice)
        } else {
            isLocal = await AgentModelRouting.resolvesToLocalModel(voice: voice)
        }
        guard isLocal else { return }

        // The actor re-entered across the awaits above: a real turn may have loaded or
        // started loading the weights in that window, and a cancelled caller no longer
        // wants them.
        guard !terminationRequested, !Task.isCancelled, model == nil, loadTask == nil,
              pressureSnapshot().allowsOptionalWork else { return }

        if let probe = prewarmProbeForTesting {
            await probe.onPrewarm()
            return
        }
        let workClass = Self.prewarmWorkClass(voice: voice)
        let route = voice ? "voice" : "typed"
        Log.llm.info(
            "model prewarm lane=\(workClass.rawValue, privacy: .public) route=\(route, privacy: .public)")
        do {
            try await prepareForConversation(workClass: workClass, voice: voice, optional: true)
        } catch {
            Log.llm.info("model prewarm skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Loads the weights without generating, so the first meeting to finish doesn't pay the
    /// cold start on top of transcription.
    func prepare() async throws {
        try await withBackgroundLane { jobID in
            try await loadIfNeeded(schedulerJobID: jobID)
        }
        // A prewarm can be the only use of this model. Give it the same idle
        // eviction as a completed answer instead of pinning the weights.
        lastUse = Date()
        scheduleIdleUnload()
    }

    /// Speculative future work never reloads an evicted model while pressure persists.
    /// Required notes/cleanup/voice calls retain their existing load behavior.
    @discardableResult
    func prepareForOptionalUse() async -> Bool {
        guard pressureSnapshot().allowsOptionalWork, !Task.isCancelled else { return false }
        do {
            try await withBackgroundLane { jobID in
                try checkOptionalAdmission()
                try await loadIfNeeded(schedulerJobID: jobID, optional: true)
            }
            try checkOptionalAdmission()
            guard model != nil || optionalLoadProbeForTesting != nil else { return false }
            lastUse = Date()
            scheduleIdleUnload()
            return true
        } catch {
            return false
        }
    }

    func checkOptionalAdmission() throws {
        try Task.checkCancellation()
        guard pressureSnapshot().allowsOptionalWork else { throw CancellationError() }
    }

    /// Warm the inference context and its first prefill, not only the weight file.
    /// The first reply otherwise still pays Metal/context initialization after
    /// `prepare()` has reported success.
    ///
    /// `voice` selects which system prompt the warm-up prefills (P0-18), each rendered
    /// through the loaded family's own prefix and decoded with no sampling. A warm-up whose
    /// prefix the live KV cache already starts with is skipped, so typing in the Agent pane
    /// costs nothing after the first keystroke.
    ///
    /// The old body prefilled the **voice** prompt whatever the route and returned early
    /// whenever a context existed, so the typed prewarm warmed the wrong tokens — the
    /// difference between the two prompts is most of the prefix a typed turn needs.
    ///
    /// P1-02 changed which prompt the typed route sends: a typed turn is a planner round,
    /// so the typed prewarm now prefills `RealtimeAgent.typedWarmSystem()`. Warming the
    /// response-header prompt a typed turn no longer sends cost the first reply a whole
    /// prefill — measured 913 tokens decoded before, 1,731 after.
    func prepareForConversation(
        workClass: WorkClass = .realtimeAgent, voice: Bool = false, optional: Bool = false
    ) async throws {
        try await withLane(workClass) { jobID in
            if optional { try checkOptionalAdmission() }
            try await loadIfNeeded(schedulerJobID: jobID, optional: optional)
            let system = voice
                ? RealtimeAgent.voiceRoutingSystem(voice: true)
                : await RealtimeAgent.typedWarmSystem()
            if optional { try checkOptionalAdmission() }
            let prefix = ChatTemplate.renderPrefix(family, system: system)
            guard let vocabulary else { throw LlamaError.notLoaded }
            let tokens = try tokenizePrompt(prefix, vocabulary: vocabulary)
            guard !tokens.isEmpty else { throw LlamaError.decodeFailed }
            guard tokens.count + 1 + Self.contextHeadroom <= contextTokens else {
                throw LlamaError.inputTooLong
            }
            // The cache already holds this prefix — nothing to decode, and decoding the
            // same text again for no reason is the work this prewarm exists to save.
            if !kvTokens.starts(with: tokens) {
                let context = try ensureContext(promptTokens: tokens.count, maxTokens: 1)
                _ = try await preparePrefix(tokens, context: context, jobID: jobID, optional: optional)
            }
        }
        lastUse = Date()
        scheduleIdleUnload()
    }

    /// Try one installed file for real and report what it did.
    ///
    /// Opening is not answering. A GGUF can open — llama.cpp reads its metadata and
    /// vocabulary happily — and then fail to build a context, which is exactly what an MTP
    /// draft head does. So the trial loads **this exact file**, builds a context, decodes a
    /// fixed prompt and samples up to eight tokens; only a generated token becomes
    /// `.answered(tokens:seconds:)`. A context or decode failure is
    /// `.opensButCannotAnswer`, and a file that will not open at all is `.cannotOpen`.
    ///
    /// It never touches `InstalledModelLibrary` — the caller records the verdict on the row
    /// — and it restores the previous spec and frees the weights before it returns, so a
    /// trial on a scratch file cannot leave a model resident. While it holds the native
    /// context, `useInstalledModel` records a model choice as pending rather than applying
    /// it, which is what keeps a trial from racing the switch it exists to guard.
    func trial(_ model: InstalledLocalModel) async -> ModelTrialResult {
        // A voice session's lease is a deliberate hold on the resident weights, and a
        // session can last minutes. The trial must not free them out from under it, so the
        // caller is told to retry rather than made to wait.
        guard conversationLeases.isEmpty else { return .cannotOpen("busy") }
        do {
            return try await withLane(.background) { jobID in
                await self.trialWhileScheduled(jobID: jobID, installed: model)
            }
        } catch is CancellationError {
            return .cannotOpen("busy")
        } catch {
            return .opensButCannotAnswer(error.localizedDescription)
        }
    }


    /// Up to this many sampled tokens. Enough that a model which opens but cannot answer
    /// (an MTP head, a context llama.cpp cannot run) fails at the context or the decode,
    /// few enough that a trial on a real model costs a second.
    static let trialMaxTokens = 8




















    // MARK: - Dictation cleanup admission

    /// What is resident, readable without entering this actor.
    ///
    /// A cold `load` opens the GGUF synchronously on this actor's executor (14–49 s
    /// measured for MiniCPM5-2B), so *any* call into the actor during it — even an
    /// availability question — waits the whole load. Dictation cleanup reads this box
    /// instead and answers with Apple rather than queueing behind weights.
    struct Residency: Sendable, Equatable {
        /// The file whose weights are open, or nil.
        var loadedFile: URL?
        /// A load task is in flight (the actor may be blocked inside it).
        var loading: Bool
    }

    nonisolated let residency = LockedBox(Residency(loadedFile: nil, loading: false))


    /// Why a dictation cleanup pass was not admitted. Thrown before anything waits.
    struct CleanupAdmissionRefused: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }



    enum CleanupRestoreReadiness { case ready, wait, skip }









    var queuedNativeWaiters: Int { nativeWaiters.count }










    enum PressureReleaseOutcome: String, Sendable { case absent, deferred, released }


    /// Why a model was released. Five reasons, because five is what the call sites actually are;
    /// a sixth invented now would be a reason nothing can produce.
    enum UnloadReason: String, Sendable {
        case idle, pressure, switched, trial, shutdown, error
    }






    // MARK: - Prompt





    // MARK: - Sampling

    /// Same native sampler values, with an explicit benchmark receipt. No role,
    /// Settings key or normal-launch override is introduced.
    struct SamplingParameters: Sendable {
        let arm: String?
        let temperature: Float
        let topP: Float
        let minP: Float
        let repeatPenalty: Float
        let penaltyWindow: Int32
        let seed: UInt32
        var receipt: String {
            String(format: "arm=%@ temperature=%g top_p=%g min_p=%g repeat_penalty=%g seed=%u penalty_window=%d",
                   arm ?? "none", Double(temperature), Double(topP), Double(minP),
                   Double(repeatPenalty), seed, penaltyWindow)
        }
    }



    static let temperature: Float = 0.6
    static let topP: Float = 0.9
    static let minP: Float = 0.05
    static let repeatPenalty: Float = 1.05
    static let penaltyWindow: Int32 = 256
    static let seed: UInt32 = 0x5EED

    // MARK: - Loading






}

extension Duration {
    /// The duration in seconds as a `Double`. `components.seconds` alone drops the
    /// sub-second part, which is most of a warm prefill.
    var inSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

actor NotesShutdownProbeGate {
    var started = false
    var released = false
    var waiter: CheckedContinuation<Void, Never>?

    func park() async {
        started = true
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

actor NativeReservationProbe {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

actor PrewarmProbeCounter {
    var count = 0
    func increment() { count += 1 }
}

/// The result of one `--selftest-voice-scheduling` drain probe: the text a committed
/// turn produced, or the error it threw, whichever came first.
struct VoiceDrainOutcome: Sendable {
    let text: String
    let error: String?
}

/// Counts `setGenerationForTesting` calls. The generator is synchronous, so the count
/// cannot live in an actor.
final class VoiceDrainProbeCounter: @unchecked Sendable {
    let lock = NSLock()
    var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }

    var count: Int { lock.withLock { value } }
}
