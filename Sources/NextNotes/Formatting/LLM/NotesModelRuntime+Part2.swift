import Foundation
import llama
import NextNotesComputeCore
import NextNotesGrammar

extension NotesModelRuntime {
    /// The body of `trial`, already holding the background lane and the native context.
    func trialWhileScheduled(
        jobID: UUID, installed: InstalledLocalModel
    ) async -> ModelTrialResult {
        // The actor re-entered while the lane was being acquired; a session that opened in
        // that window still owns the weights.
        guard conversationLeases.isEmpty else { return .cannotOpen("busy") }

        let candidate = Self.spec(for: installed)
        let previous = spec
        let wasDeferred = deferredShutdown
        let pendingBefore = pendingSpec
        defer {
            // A model chosen while the trial held the lane — or one already waiting for
            // it — is a pending switch, not something this trial may drop. Put the
            // deferral back so `withLane` applies it the moment the lane is free, and
            // leave `spec` where it was.
            let deferred = wasDeferred || deferredShutdown
            shutdownNow()
            spec = previous
            if pendingSpec == nil { pendingSpec = pendingBefore }
            deferredShutdown = deferred
        }
        // P1-28: The trial verified the model and dropped it — a trial is a load with a purpose, not a load.
        noteUnload(reason: .trial)
        shutdownNow()
        spec = candidate
        pendingSpec = nil

        var parameters = llama_model_default_params()
        parameters.n_gpu_layers = gpuLayers
        parameters.load_mode = LLAMA_LOAD_MODE_MMAP
        parameters.use_extra_bufts = false
        await LlamaBackend.shared.initialize()
        guard !terminationRequested, !Task.isCancelled else { return .cannotOpen("busy") }
        guard let (loaded, loadedVocabulary) = Self.openNative(candidate, parameters: parameters) else {
            return .cannotOpen("the file would not open")
        }
        model = loaded
        vocabulary = loadedVocabulary
        trainedContext = Int(llama_model_n_ctx_train(loaded))
        let metadata = GGUFMetadata.read(candidate.fileURL)
        let template = Self.chatTemplate(for: loaded) ?? metadata?.chatTemplate
        family = ChatTemplate.detect(
            template: template,
            architecture: metadata?.architecture,
            preTokenizer: metadata?.preTokenizer)
        // A file whose turn markers this build cannot spell would open and then answer in
        // a format the parser cannot read. The trial is where that is refused (P0-04).
        guard family != .unsupported else {
            return .opensButCannotAnswer("Next Notes can’t talk to this model yet.")
        }
        explicitBOS = ChatTemplate.needsExplicitBOS(
            template: template,
            vocabularyAddsBOS: llama_vocab_get_add_bos(loadedVocabulary))

        do {
            return try await decodeTrialToken(jobID: jobID, vocabulary: loadedVocabulary)
        } catch {
            return .opensButCannotAnswer(error.localizedDescription)
        }
    }

    /// Builds a context, decodes the fixed trial prompt and samples until EOG or the cap.
    func decodeTrialToken(
        jobID: UUID, vocabulary: OpaquePointer
    ) async throws -> ModelTrialResult {
        // The system line is deliberately neutral. Measured on this Mac: S1-mini — a
        // normalizer, not an assistant — ends its turn on the first token when the system
        // line itself reads as the instruction ("Answer with the single word OK."), and a
        // trial that reports a working file as unable to answer is the bug this guards.
        // "You are a helpful assistant." answers on S1-mini (1 token) and on Qwen3 (1).
        let prompt = Self.render(
            forFamily: family,
            system: "You are a helpful assistant.",
            messages: [.init(role: .user, content: "Reply with the single word OK.")])
        let tokens = try tokenizePrompt(prompt, vocabulary: vocabulary)
        let context = try ensureContext(promptTokens: tokens.count, maxTokens: Self.trialMaxTokens)
        llama_memory_clear(llama_get_memory(context), true)
        kvTokens = []
        try await decodePromptWhileScheduled(tokens, context: context, jobID: jobID)
        // The trial never reuses a prefix, but it still has to keep the ledger honest about
        // what is in the memory while it is held; the trial's own teardown clears both.
        kvTokens = tokens

        guard let sampler = try makeSampler(vocabulary: vocabulary, grammar: nil) else {
            throw LlamaError.samplerFailed
        }
        defer { llama_sampler_free(sampler) }

        let began = Date()
        var generated = 0
        var position = llama_pos(tokens.count)
        var batch = llama_batch_init(1, 0, 1)
        defer { llama_batch_free(batch) }
        while generated < Self.trialMaxTokens {
            try Task.checkCancellation()
            await ComputeScheduler.shared.checkpoint(jobID)
            try checkTerminationAdmission()
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            generated += 1
            batch.n_tokens = 0
            LlamaHelpers.add(token, position: position, logits: true, to: &batch)
            guard decodeNative(context, batch) == 0 else { throw LlamaError.decodeFailed }
            kvTokens.append(token)
            position += 1
        }
        let seconds = Date().timeIntervalSince(began)
        guard generated > 0 else {
            return .opensButCannotAnswer("the model ended its turn without a token")
        }
        return .answered(tokens: generated, seconds: seconds)
    }

    /// Keep the already selected on-device model resident while a voice session is open.
    /// Pressure release waits for this lease instead of evicting an interactive owner.
    func beginConversationSession(_ sessionID: UUID) {
        conversationLeases.insert(sessionID)
        idleTask?.cancel()
        idleTask = nil
        // Conversation uses the independent frontend. Opening its microphone
        // must not load and prefill a 4B worker before there is any work. The
        // first real worker request owns loadIfNeeded; the lease then keeps it.
    }

    func endConversationSession(_ sessionID: UUID) {
        conversationLeases.remove(sessionID)
        lastUse = Date()
        finishDeferredShutdownIfIdle()
        scheduleIdleUnload()
    }

    /// Destroy and reload the notes owner after an unrecoverable runtime error.
    /// The owner performs both operations; the registry observes the unload and
    /// the fresh generation created by the subsequent load.
    func recover() async throws {
        try await withBackgroundLane { jobID in
            // The lane waits for any generation using these pointers to finish.
            // Calling shutdown() before the wait could free its sampler/context.
            // P1-28: Recovery after a failure: the pointers were freed because something went wrong.
            noteUnload(reason: .error)
            shutdownNow()
            try await loadIfNeeded(schedulerJobID: jobID)
        }
    }

    func countTokens(_ text: String) async throws -> Int {
        try await withBackgroundLane { jobID in
            try await loadIfNeeded(schedulerJobID: jobID)
            guard let vocabulary else { throw LlamaError.notLoaded }
            return try LlamaHelpers.tokenize(text, vocabulary: vocabulary).count
        }
    }

    /// Floor-only vocabulary preparation, through the exact native prompt renderer
    /// and BOS rule used by streamWhileScheduled. Does not prefill or generate.
    func floorPromptTokenCount(system: String, user: String) async throws -> Int {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-llm-metal",
              CommandLine.arguments.contains("--floor") else { throw LlamaError.tokenizationFailed }
        return try await withBackgroundLane { jobID in
            try await loadIfNeeded(schedulerJobID: jobID)
            guard let vocabulary else { throw LlamaError.notLoaded }
            let prompt = Self.render(forFamily: family, system: system,
                                     messages: [.init(role: .user, content: user)])
            return try tokenizePrompt(prompt, vocabulary: vocabulary).count
        }
    }

    /// One ChatML turn, generated greedily-but-not-quite (see the sampler below).
    func complete(system: String, user: String, maxTokens: Int) async throws -> LLMCompletion {
        try await complete(system: system, user: user, maxTokens: maxTokens, grammar: nil)
    }

    /// One ChatML turn whose output is constrained to `grammar`: every sampled token must keep
    /// the text a prefix of a sentence the grammar accepts, and end-of-generation is only
    /// allowed once it is a whole one. A grammar llama.cpp cannot parse throws
    /// `LlamaError.grammarInvalid` before anything is decoded.
    func complete(system: String, user: String, maxTokens: Int, grammar: GBNFGrammar?) async throws -> LLMCompletion {
        try await withBackgroundLane { jobID in
            try await completeWhileScheduled(
                jobID: jobID, system: system, user: user, maxTokens: maxTokens, grammar: grammar)
        }
    }

    /// Live context refinement is optional background work. Keep its admission
    /// inside the existing native lane so pressure arriving while it waits cannot
    /// turn a rejected refinement into a required model reload.
    func completeForOptionalUse(system: String, user: String, maxTokens: Int,
                                grammar: GBNFGrammar? = nil) async throws -> LLMCompletion {
        try checkOptionalAdmission()
        let completion = try await withBackgroundLane { jobID in
            try await completeWhileScheduled(
                jobID: jobID, system: system, user: user, maxTokens: maxTokens, grammar: grammar, optional: true)
        }
        try checkOptionalAdmission()
        return completion
    }

    /// Native token stream for interactive agent answers. The task is owned by the
    /// returned sequence, so cancelling a consumer reaches the llama loop between tokens.
    ///
    /// Special rendering is on: this is the typed planner's own path
    /// (`LlamaLLMProvider.stream` → here `stream` → `streamPrompt`), and a model whose
    /// `<tool_call>` is a control token loses it otherwise (P0-04, P0-14b's calendar turn).
    func stream(
        system: String,
        user: String,
        maxTokens: Int
    ) -> AsyncThrowingStream<String, Error> {
        streamPrompt(
            system: system,
            messages: [.init(role: .user, content: user)],
            maxTokens: maxTokens,
            renderSpecial: true
        )
    }

    func streamConversation(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        grammar: GBNFGrammar? = nil
    ) -> AsyncThrowingStream<String, Error> {
        streamPrompt(
            system: system,
            messages: messages,
            maxTokens: maxTokens,
            renderSpecial: true,
            grammar: grammar
        )
    }

    func streamInteractiveConversation(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        grammar: GBNFGrammar? = nil
    ) -> AsyncThrowingStream<String, Error> {
        streamPrompt(
            system: system,
            messages: messages,
            maxTokens: maxTokens,
            workClass: .realtimeAgent,
            renderSpecial: true,
            grammar: grammar
        )
    }

    func streamPrompt(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        workClass: WorkClass = .background,
        renderSpecial: Bool = false,
        grammar: GBNFGrammar? = nil
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.withLane(workClass) { jobID in
                        try await self.streamWhileScheduled(
                            jobID: jobID,
                            system: system,
                            messages: messages,
                            maxTokens: maxTokens,
                            renderSpecial: renderSpecial,
                            grammar: grammar,
                            yield: { piece in continuation.yield(piece) }
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Decodes `prompt` into the live context, reusing the KV entries of the cached prefix
    /// (P0-18).
    ///
    /// The longest common token prefix stays; the rest is removed with
    /// `llama_memory_seq_rm(memory, 0, keep, -1)`. `llama.h` documents that call as returning
    /// false when a partial sequence cannot be removed (hybrid, recurrent or sliding-window
    /// memory may refuse one) — and a refused removal leaves the cache in a state this code
    /// cannot describe, so the only safe fallback is `llama_memory_clear` and `keep = 0`.
    /// That is also what an empty or different first token gives: reuse is exact tokens, not
    /// similar text.
    ///
    /// `PrefixReuse.keepCount` never returns the whole prompt, so at least one token is
    /// decoded here and the sampler has the logits of the last prompt position. Returns the
    /// number of prompt tokens the context now holds.
    func preparePrefix(
        _ prompt: [llama_token], context: OpaquePointer, jobID: UUID, optional: Bool = false
    ) async throws -> Int {
        let began = ContinuousClock.now
        let memory = llama_get_memory(context)
        var keep = PrefixReuse.keepCount(cached: kvTokens, prompt: prompt)
        if keep == 0 {
            llama_memory_clear(memory, true)
        } else if !llama_memory_seq_rm(memory, 0, llama_pos(keep), -1) {
            llama_memory_clear(memory, true)
            keep = 0
        }
        kvTokens = Array(kvTokens.prefix(keep))
        cleanupProbe?.notePrefillStarted(promptTokens: prompt.count, reused: keep)
        do {
            try await decodePromptWhileScheduled(
                Array(prompt[keep...]), startPosition: keep, context: context, jobID: jobID,
                optional: optional)
        } catch {
            // Cancellation is checked between successful native chunks, whose exact
            // positions are already retained. A failed native decode remains unknown.
            if !(error is CancellationError) {
                llama_memory_clear(memory, true)
                kvTokens = []
            }
            throw error
        }
        lastPrefillStats = PrefillStats(
            promptTokens: prompt.count,
            reused: keep,
            decoded: prompt.count - keep,
            seconds: began.duration(to: .now).inSeconds)
        cleanupProbe?.notePrefillFinished(seconds: began.duration(to: .now).inSeconds)
        return prompt.count
    }
}
