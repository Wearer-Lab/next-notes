import Foundation
import llama
import NextNotesComputeCore
import NextNotesGrammar

extension NotesModelRuntime {
    /// Prefill must yield too: a long tool prompt used to monopolize the GPU before
    /// the first token checkpoint. The native-context reservation remains held across
    /// these awaits, so another request cannot clear the in-flight KV cache.
    ///
    /// `startPosition` is where this slice begins in the context (P0-18): reuse decodes only
    /// the suffix, and its KV positions have to land after the entries already there. Logits
    /// are requested for the final token only — the one the sampler reads.
    func decodePromptWhileScheduled(
        _ tokens: [llama_token], startPosition: Int = 0, context: OpaquePointer, jobID: UUID,
        optional: Bool = false
    ) async throws {
        guard !tokens.isEmpty else { throw LlamaError.decodeFailed }
        let chunk = Int(Self.batchTokens)
        var batch = llama_batch_init(Int32(min(chunk, tokens.count)), 0, 1)
        defer { llama_batch_free(batch) }
        var index = 0
        while index < tokens.count {
            await timedCheckpoint(jobID)
            try checkTerminationAdmission()
            try Task.checkCancellation()
            if optional { try checkOptionalAdmission() }
            let end = min(index + chunk, tokens.count)
            batch.n_tokens = 0
            for offset in index..<end {
                LlamaHelpers.add(tokens[offset], position: llama_pos(startPosition + offset),
                    logits: offset == tokens.count - 1, to: &batch)
            }
            guard decodeNative(context, batch) == 0 else { throw LlamaError.decodeFailed }
            kvTokens.append(contentsOf: tokens[index..<end])
            index = end
            cleanupProbe?.notePrefilled(index)
            prefillChunkObserverForTesting?()
        }
    }

    /// Generation body that already holds the background lane.
    func completeWhileScheduled(
        jobID: UUID,
        system: String,
        user: String,
        maxTokens: Int,
        grammar: GBNFGrammar? = nil,
        optional: Bool = false
    ) async throws -> LLMCompletion {
        let firstTokenTrace = LatencyTrace.start(.modelFirstToken)
        var reportedFirstToken = false
        defer {
            if !reportedFirstToken {
                firstTokenTrace.end(note: "app_llm job=\(jobID) complete no_token=true")
            }
        }
        if optional { try checkOptionalAdmission() }
        let wasLoaded = model != nil && vocabulary != nil
        let loadBegan = ContinuousClock.now
        try await loadIfNeeded(schedulerJobID: jobID, optional: optional)
        if optional { try checkOptionalAdmission() }
        Self.reportUsageLoad(warm: wasLoaded, began: loadBegan)
        // On every exit, not just the successful one: a transcript that was too long, a
        // failed decode or a cancelled generation leaves the weights just as resident as a
        // generation that worked, and without this they would stay that way until quit.
        defer {
            lastUse = Date()
            scheduleIdleUnload()
        }
        guard let vocabulary else { throw LlamaError.notLoaded }

        let prompt = Self.render(
            forFamily: family,
            system: system,
            messages: [.init(role: .user, content: user)])
        let promptTokens = try tokenizePrompt(prompt, vocabulary: vocabulary)
        guard promptTokens.count + maxTokens + Self.contextHeadroom <= contextTokens else {
            throw LlamaError.inputTooLong
        }

        if optional { try checkOptionalAdmission() }
        let contextTrace = LatencyTrace.start(.modelContext)
        let hadContext = context != nil
        var contextReady = false
        let context: OpaquePointer
        do {
            defer {
                contextTrace.end(note: "app_llm job=\(jobID) complete had_context=\(hadContext) ready=\(contextReady) tokens=\(contextSize)")
            }
            let sizeBefore = contextSize
            context = try ensureContext(promptTokens: promptTokens.count, maxTokens: maxTokens)
            contextReady = true
            // A new or grown context starts empty: every cached prefix entry is gone.
            cleanupProbe?.noteContext(rebuilt: !hadContext || contextSize != sizeBefore)
        }
        // Built before the prefill, so a grammar the native parser refuses costs nothing.
        guard let sampler = try makeSampler(vocabulary: vocabulary, grammar: grammar) else {
            throw LlamaError.samplerFailed
        }
        defer { llama_sampler_free(sampler) }

        let prefillTrace = LatencyTrace.start(.modelPrefill)
        var prefillReady = false
        do {
            defer {
                // A failed prefill must not borrow counts from the previous pass.
                let counts = prefillReady ? " reused=\(lastPrefillStats?.reused ?? 0) decoded=\(lastPrefillStats?.decoded ?? 0)" : " counts=unavailable"
                prefillTrace.end(note: "app_llm job=\(jobID) complete ready=\(prefillReady) prompt_tokens=\(promptTokens.count)" + counts)
            }
            _ = try await preparePrefix(promptTokens, context: context, jobID: jobID, optional: optional)
            prefillReady = true
        }
        if optional { try checkOptionalAdmission() }

        let began = Date()
        var output = ""
        var generated = 0
        var position = llama_pos(promptTokens.count)
        // The family's own turn boundary, not ChatML's: some GGUF conversions emit the
        // terminator as text rather than as an end-of-generation token, and without this
        // the model keeps writing a second turn.
        let turnEnd = ChatTemplate.stopMarker(family)

        var batch = llama_batch_init(1, 0, 1)
        defer { llama_batch_free(batch) }

        do {
            while generated < maxTokens {
                // Cancellation matters here in a way it doesn't for dictation cleanup: this loop
                // can run for minutes, and a user who deleted the meeting shouldn't have to wait
                // for the notes to finish being written for it.
                try Task.checkCancellation()
                // Let a queued realtimeASR job take the lane between tokens.
                await timedCheckpoint(jobID)
                try checkTerminationAdmission()

                if optional { try checkOptionalAdmission() }

                let token = llama_sampler_sample(sampler, context, -1)
                if llama_vocab_is_eog(vocabulary, token) { break }
                if !reportedFirstToken {
                    reportedFirstToken = true
                    firstTokenTrace.end(note: "app_llm job=\(jobID) complete")
                }
                output += LlamaHelpers.piece(token, vocabulary: vocabulary)
                generated += 1
                cleanupProbe?.noteToken()
                if !turnEnd.isEmpty, output.hasSuffix(turnEnd) {
                    output.removeLast(turnEnd.count)
                    break
                }

                batch.n_tokens = 0
                LlamaHelpers.add(token, position: position, logits: true, to: &batch)
                guard decodeNative(context, batch) == 0 else { throw LlamaError.decodeFailed }
                // P0-18: this token's KV entry is at `position`, so the ledger grows with it.
                kvTokens.append(token)
                position += 1
            }
        } catch {
            // Cooperative cancellation is checked at a token boundary; each successful
            // native decode has already appended its exact tokens above. Preserve that
            // same prefix, as the streaming producer does. An actual decode failure
            // still leaves unknown state and must clear both native memory and ledger.
            if !(error is CancellationError) {
                llama_memory_clear(llama_get_memory(context), true)
                kvTokens = []
            }
            throw error
        }

        cleanupProbe?.noteDone()
        // Control markers never reach the notes text: MiniCPM5's `<function …>` and every
        // family's turn markers are vocabulary tokens, not words anyone wrote.
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ChatTemplate.controlMarkers(family) {
            text = text.replacingOccurrences(of: marker, with: "")
        }
        // P0-20a: exact counts from the in-process tokenizer, after the pass, never
        // blocking the stream.
        if let stats = lastPrefillStats {
            ModelPassRecorder.current?.noteCounts([
                "prefillMs": Int((stats.seconds * 1000).rounded()),
                "prefillDecodedTokens": stats.decoded,
                "generationMs": Int((Date().timeIntervalSince(began) * 1000).rounded()),
            ])
        }
        ModelPassRecorder.current?.report(
            promptTokens: promptTokens.count,
            cachedTokens: lastPrefillStats?.reused,
            completionTokens: generated,
            reasoningTokens: nil,
            finishReason: nil,
            estimated: false)
        return LLMCompletion(
            text: text,
            generatedTokens: generated,
            duration: Date().timeIntervalSince(began),
            // M-13: the loop above only leaves for three reasons — an end-of-generation
            // token, the family's turn marker, or the allowance running out — and the
            // third is the one a caller cannot see in the text. A model that happened to
            // stop at exactly maxTokens is counted as cut, which costs one retry.
            finishedByLimit: generated >= maxTokens
        )
    }

    /// The streaming twin of `completeWhileScheduled`. Keep token sampling in this actor:
    /// the context is shared with notes generation and must never be touched concurrently.
    func streamWhileScheduled(
        jobID: UUID,
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        renderSpecial: Bool = false,
        grammar: GBNFGrammar? = nil,
        yield: @escaping @Sendable (String) -> Void
    ) async throws {
        let firstTokenTrace = LatencyTrace.start(.modelFirstToken)
        let wasLoaded = model != nil && vocabulary != nil
        let loadBegan = ContinuousClock.now
        try await loadIfNeeded(schedulerJobID: jobID)
        Self.reportUsageLoad(warm: wasLoaded, began: loadBegan)
        defer {
            lastUse = Date()
            scheduleIdleUnload()
        }
        guard let vocabulary else { throw LlamaError.notLoaded }

        // Rendered here, after the load: the family is only known once the file is open,
        // and a prompt rendered before that would use the wrong template on a cold start.
        let prompt = Self.render(forFamily: family, system: system, messages: messages)
        let promptTokens = try tokenizePrompt(prompt, vocabulary: vocabulary)
        guard promptTokens.count + maxTokens + Self.contextHeadroom <= contextTokens else {
            throw LlamaError.inputTooLong
        }

        // Built before the prefill, so a grammar the native parser refuses costs nothing —
        // the same rule `completeWhileScheduled` follows, and the reason it matters more here:
        // this path is the one a user's turn waits on.
        guard let sampler = try makeSampler(vocabulary: vocabulary, grammar: grammar) else {
            throw LlamaError.samplerFailed
        }
        defer { llama_sampler_free(sampler) }

        let contextTrace = LatencyTrace.start(.modelContext)
        let hadContext = context != nil
        let context = try ensureContext(promptTokens: promptTokens.count, maxTokens: maxTokens)
        contextTrace.end(note: "app_llm had_context=\(hadContext) tokens=\(contextSize)")
        let prefillTrace = LatencyTrace.start(.modelPrefill)
        _ = try await preparePrefix(promptTokens, context: context, jobID: jobID)
        let reused = lastPrefillStats?.reused ?? 0
        prefillTrace.end(
            note: "app_llm prompt_tokens=\(promptTokens.count) reused=\(reused) "
                + "decoded=\(promptTokens.count - reused)")

        var output = ChatTemplateStreamOutput(family: family, renderSpecial: renderSpecial)
        var generated = 0
        var endedNormally = false
        var reportedFirstToken = false
        var position = llama_pos(promptTokens.count)
        var batch = llama_batch_init(1, 0, 1)
        defer { llama_batch_free(batch) }

        do {
            while generated < maxTokens {
                try Task.checkCancellation()
                await ComputeScheduler.shared.checkpoint(jobID)
                try checkTerminationAdmission()

                let token = llama_sampler_sample(sampler, context, -1)
                if llama_vocab_is_eog(vocabulary, token) {
                    endedNormally = true
                    break
                }
                let piece = LlamaHelpers.piece(
                    token, vocabulary: vocabulary, renderSpecial: renderSpecial)
                if !reportedFirstToken {
                    reportedFirstToken = true
                    firstTokenTrace.end(note: "app_llm")
                }
                generated += 1
                output.consume(piece, yield: yield)
                if output.stopped {
                    endedNormally = true
                    break
                }

                batch.n_tokens = 0
                LlamaHelpers.add(token, position: position, logits: true, to: &batch)
                guard decodeNative(context, batch) == 0 else { throw LlamaError.decodeFailed }
                // P0-18: this token's KV entry is at `position`, so the ledger grows with it.
                kvTokens.append(token)
                position += 1
            }
        } catch {
            // Cancellation arrives at a token boundary; every successful native token is
            // recorded above. Never reuse a context after an actual decode failure.
            if !(error is CancellationError) {
                llama_memory_clear(llama_get_memory(context), true)
                kvTokens = []
            }
            throw error
        }
        output.finish(yield: yield)
        // P0-20a: exact prompt, reused-prefix and generated counts, measured after the
        // stream ended so the pass is never held up by bookkeeping.
        ModelPassRecorder.current?.report(
            promptTokens: promptTokens.count,
            cachedTokens: reused,
            completionTokens: generated,
            reasoningTokens: nil,
            finishReason: endedNormally ? "stop" : "length",
            estimated: false)
    }

    /// Scripted decoded pieces at the native output boundary, with the real stream
    /// consumer. No scheduler, model, settings or owner stores are involved.
    nonisolated static func streamPiecesForTesting(
        _ pieces: [String], family: ChatTemplateFamily, renderSpecial: Bool = true
    ) -> AsyncThrowingStream<String, Error> {
        precondition(AppRuntimeEnvironment.isSelfTestActive)
        return AsyncThrowingStream { continuation in
            var output = ChatTemplateStreamOutput(family: family, renderSpecial: renderSpecial)
            for piece in pieces {
                output.consume(piece, yield: { continuation.yield($0) })
                if output.stopped { break }
            }
            output.finish(yield: { continuation.yield($0) })
            continuation.finish()
        }
    }

    /// P0-20a: report whether this pass paid the model load, and how long it took. Shared
    /// by the streaming and non-streaming entrances so both rows carry the same answer.
    static func reportUsageLoad(warm: Bool, began: ContinuousClock.Instant) {
        guard let recorder = ModelPassRecorder.current else { return }
        guard !warm else {
            recorder.noteLoad(warm: true, ms: nil)
            return
        }
        recorder.noteLoad(
            warm: false,
            ms: ModelPassRecorder.milliseconds(began.duration(to: .now)))
    }

    func publishResidency() {
        residency.value = Residency(
            loadedFile: model == nil ? nil : spec.fileURL,
            loading: loadTask != nil)
    }

    /// One dictation cleanup pass that runs **now or not at all**.
    ///
    /// Admitted only when `file`'s weights are already resident, no load is in flight,
    /// nobody owns the native context, and the scheduler grants `.realtimeAgent` without
    /// queueing (which preempts background work but never live ASR or voice). Every
    /// refusal is thrown before the first suspension that could wait, so the caller's
    /// fallback (a staged Apple session) answers at once. `admitted` fires once the lane
    /// is held — the caller's generation clock starts there, never during a queue wait.
    /// The one exception is this runtime's own background restore of the cleanup prefix,
    /// which is cancelled and joined (one chunk at most) rather than treated as other work.
    ///
    /// `probe`, when given, receives this pass's phase counters as they happen (context,
    /// prefill progress, parked time, first token, decode), so a caller that stops waiting
    /// can still say where the pass stood.
    ///
    /// Does not touch `LlamaBackend`'s cleanup gate (see `AppLLMCleanupFormatter`).
    func completeForDictationCleanup(
        file: URL,
        system: String,
        user: String,
        maxTokens: Int,
        probe: CleanupPassProbe? = nil,
        admitted: @Sendable () -> Void
    ) async throws -> (completion: LLMCompletion, promptTokens: Int, cachedTokens: Int) {
        // The one wait before admission: a background re-prefill of this pass's own system
        // prefix stops at its next chunk boundary (≤128 tokens) and keeps what it decoded.
        // Refusing instead would hand the dictation to Apple for work done on its behalf.
        // Bounded on the caller's side by the formatter's admission grace.
        if nativeOwner, restoringCleanupPrefix, nativeWaiters.isEmpty,
           let restore = cleanupPrefixRestore {
            restore.cancel()
            await restore.value
            try Task.checkCancellation()
        }
        guard !terminationRequested else { throw CleanupAdmissionRefused(reason: "quitting") }
        guard loadTask == nil else { throw CleanupAdmissionRefused(reason: "the model is still loading") }
        guard model != nil, vocabulary != nil, spec.fileURL == file else {
            throw CleanupAdmissionRefused(reason: "the cleanup model is not loaded")
        }
        if let pendingSpec, pendingSpec.fileURL != file {
            throw CleanupAdmissionRefused(reason: "another model is about to replace it")
        }
        guard !nativeOwner, nativeWaiters.isEmpty else {
            throw CleanupAdmissionRefused(reason: "the model is busy with other work")
        }
        // Synchronous reservation: no suspension between the checks above and this.
        nativeOwner = true
        cleanupPassActive = true
        cleanupProbe = probe
        // Declared first, so it runs after the release below: the release must see this
        // pass as a cleanup and schedule nothing.
        defer {
            cleanupPassActive = false
            cleanupProbe = nil
        }
        defer { releaseNativeContext() }
        activeOperations += 1
        defer {
            activeOperations -= 1
            lastUse = Date()
        }
        guard let jobID = await ComputeScheduler.shared.tryAcquire(.realtimeAgent) else {
            throw CleanupAdmissionRefused(reason: "live speech recognition holds the lane")
        }
        do {
            try checkTerminationAdmission()
            admitted()
            let completion = try await completeWhileScheduled(
                jobID: jobID, system: system, user: user, maxTokens: maxTokens)
            await ComputeScheduler.shared.release(jobID)
            lastCleanupSystem = system
            lastCleanupFile = file
            return (completion, lastPrefillStats?.promptTokens ?? 0, lastPrefillStats?.reused ?? 0)
        } catch {
            await ComputeScheduler.shared.release(jobID)
            throw error
        }
    }

    /// The scheduler checkpoint every decode loop takes, timed for a dictation cleanup pass:
    /// a park behind more urgent work is the one queue a pass can meet after admission, and
    /// its budget counts it. A no-op checkpoint records nothing.
    func timedCheckpoint(_ jobID: UUID) async {
        guard let probe = cleanupProbe else {
            await ComputeScheduler.shared.checkpoint(jobID)
            return
        }
        let began = ContinuousClock.now
        await ComputeScheduler.shared.checkpoint(jobID)
        let waited = began.duration(to: .now)
        if waited > .milliseconds(1) { probe.noteParked(seconds: waited.inSeconds) }
    }

    /// After a foreign pass released the context, put the last cleanup system prefix back
    /// once the runtime has been quiet for `cleanupPrefixRestoreQuiet` — off every clock, on
    /// the background class, now-or-never (never a native waiter, never a scheduler queue),
    /// and cancelled by the next dictation, which keeps whatever chunks it already decoded.
    func scheduleCleanupPrefixRestoreIfNeeded() {
        guard !AppRuntimeEnvironment.isSelfTestActive || cleanupPrefixRestoreEnabledForTesting,
              !cleanupPassActive, !restoringCleanupPrefix, cleanupPrefixRestore == nil,
              lastCleanupSystem != nil, model != nil, spec.fileURL == lastCleanupFile,
              conversationLeases.isEmpty, !terminationRequested else { return }
        let quiet = cleanupPrefixRestoreQuiet
        cleanupPrefixRestore = Task(priority: .utility) {
            // Bounded: a runtime busy for a minute straight is left to the next release.
            for _ in 0..<12 {
                try? await Task.sleep(for: quiet)
                if Task.isCancelled { break }
                let readiness = self.cleanupRestoreReadiness(quiet: quiet)
                if readiness == .wait { continue }
                if readiness == .ready { await self.restoreCleanupPrefix() }
                break
            }
            self.clearCleanupPrefixRestore()
        }
    }

    func clearCleanupPrefixRestore() { cleanupPrefixRestore = nil }

    func cleanupRestoreReadiness(quiet: Duration) -> CleanupRestoreReadiness {
        guard lastCleanupSystem != nil, model != nil, vocabulary != nil, loadTask == nil,
              pendingSpec == nil, spec.fileURL == lastCleanupFile, conversationLeases.isEmpty,
              !terminationRequested,
              pressureSnapshot().allowsOptionalWork else { return .skip }
        if nativeOwner || !nativeWaiters.isEmpty || activeOperations > 0
            || Date().timeIntervalSince(lastUse) < quiet.inSeconds {
            return .wait
        }
        return .ready
    }

    /// Decodes the last cleanup system prefix into the KV cache when the cache no longer
    /// starts with it. Does not touch `lastUse`: putting a prefix back is not use, and the
    /// idle and memory-review clocks must not read it as such.
    func restoreCleanupPrefix() async {
        guard let system = lastCleanupSystem, let vocabulary, model != nil,
              !nativeOwner, nativeWaiters.isEmpty,
              let tokens = try? tokenizePrompt(
                ChatTemplate.renderPrefix(family, system: system), vocabulary: vocabulary),
              tokens.count > 1, tokens.count + 1 + Self.contextHeadroom <= contextTokens,
              !kvTokens.starts(with: tokens) else { return }
        nativeOwner = true
        restoringCleanupPrefix = true
        // One block, in order: the release must still see the restore and reschedule nothing.
        defer {
            releaseNativeContext()
            restoringCleanupPrefix = false
        }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let jobID = await ComputeScheduler.shared.tryAcquire(.background) else { return }
        let began = ContinuousClock.now
        do {
            try checkTerminationAdmission()
            try checkOptionalAdmission()
            let context = try ensureContext(promptTokens: tokens.count, maxTokens: 1)
            let reused = PrefixReuse.keepCount(cached: kvTokens, prompt: tokens)
            _ = try await preparePrefix(tokens, context: context, jobID: jobID, optional: true)
            Log.llm.info("""
                dictation cleanup prefix restored after another pass: \(tokens.count - reused) of \
                \(tokens.count) tokens in \(began.duration(to: .now).inSeconds, format: .fixed(precision: 2))s
                """)
        } catch {
            // A dictation or memory pressure stopped it. Cancellation keeps every chunk that
            // decoded (`preparePrefix`), so the dictation reuses whatever landed.
        }
        await ComputeScheduler.shared.release(jobID)
    }

    /// Acquires the shared background lane for the duration of `body`.
    func withBackgroundLane<T>(
        _ body: (UUID) async throws -> T
    ) async throws -> T {
        try await withLane(.background, body)
    }

    func withLane<T>(
        _ workClass: WorkClass,
        _ body: (UUID) async throws -> T
    ) async throws -> T {
        let queueTrace = LatencyTrace.start(.modelQueue)
        guard await reserveNativeContext(for: workClass) else {
            queueTrace.end(note: "app_llm class=\(workClass.rawValue) canceled")
            throw CancellationError()
        }
        defer { releaseNativeContext() }
        try checkTerminationAdmission()
        activeOperations += 1
        defer {
            activeOperations -= 1
            lastUse = Date()
        }
        let jobID = await ComputeScheduler.shared.acquireCancellable(workClass)
        guard let jobID else {
            queueTrace.end(note: "app_llm class=\(workClass.rawValue) canceled")
            throw CancellationError()
        }
        queueTrace.end(note: "app_llm class=\(workClass.rawValue)")
        do {
            try checkTerminationAdmission()
            let result = try await body(jobID)
            await ComputeScheduler.shared.release(jobID)
            return result
        } catch {
            await ComputeScheduler.shared.release(jobID)
            throw error
        }
    }

    /// One llama context and sampler must have one owner even when the actor re-enters
    /// at a scheduler checkpoint. Voice wins the next reservation after current work ends.
    func reserveNativeContext(
        for workClass: WorkClass, duringTermination: Bool = false
    ) async -> Bool {
        guard !terminationRequested || duringTermination else { return false }
        if !nativeOwner {
            nativeOwner = true
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    nativeWaiters.append((waiterID, workClass, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelNativeWaiter(waiterID) }
        }
    }

    func cancelNativeWaiter(_ id: UUID) {
        guard let index = nativeWaiters.firstIndex(where: { $0.id == id }) else { return }
        nativeWaiters.remove(at: index).continuation.resume(returning: false)
    }

    /// Real optional completion ownership/admission with only native loading replaced.
    static func optionalCompletionAdmissionChecksForTesting() async -> [(String, Bool)] {
        guard AppRuntimeEnvironment.isSelfTestActive else { return [("optional completion isolation", false)] }
        var checks: [(String, Bool)] = []
        let guardian = ModelResidencyGuardian(releaseForTesting: {})
        let missing = ModelSpec(displayName: "Admission fixture", fileName: "missing-\(UUID().uuidString).gguf",
            url: URL(string: "http://127.0.0.1:1/no-fetch")!, expectedBytes: 1, expectedSHA256: nil)
        let missingSelection = InstalledLocalModel(id: "admission-fixture", displayName: missing.displayName,
            fileURL: missing.fileURL, parameterBillions: nil, quantization: nil,
            bytes: missing.expectedBytes, isBuiltIn: false)
        let nativeLoadsBefore = LlamaLoadProbe.fullWeightLoadCount()
        let runtime = NotesModelRuntime(spec: missing, gpuLayers: 0, pressureSnapshot: { guardian.snapshot })
        let loads = NativeReservationProbe()
        await runtime.setOptionalLoadProbeForTesting { await loads.append("load") }
        let provider = LlamaLLMProvider(modelName: "Admission fixture", runtime: runtime)
        func request(_ id: UUID) async -> Bool {
            // A missing custom file resets the runtime to its built-in fallback.
            // Re-select the absent fixture for every request, including mutations
            // of admission, so none can load an installed model on the next call.
            await runtime.useInstalledModel(missingSelection)
            do {
                _ = try await MeetingContextReconciler.ModelCompleter.recordedComplete(
                    system: "fixture", user: "fixture", provider: provider, meetingID: id,
                    maxTokens: 1, optionalAdmission: { true })
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        let immediateID = UUID()
        guardian.receive(.warning)
        checks.append(("actual local reconcile denied under pressure", await request(immediateID)))
        checks.append(("pressure reached native optional loader", await loads.values.isEmpty))
        let deniedRows = UsageLog.shared.load().filter { $0.meetingID == immediateID }
        checks.append(("denied reconcile emitted success usage", deniedRows.count == 1
            && deniedRows.allSatisfy { $0.finishReason == "cancelled" && $0.errorClass != nil }))

        guardian.receive(.normal)
        let asr = await ComputeScheduler.shared.acquire(.realtimeASR)
        let delayed = Task { await request(UUID()) }
        for _ in 0..<100 {
            if await runtime.activeOperations > 0 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let reserved = await runtime.activeOperations > 0
        guardian.receive(.critical)
        await ComputeScheduler.shared.release(asr)
        checks.append(("optional completion never reached scheduler wait", reserved))
        checks.append(("pressure after scheduler wait admitted reconcile", await delayed.value))
        checks.append(("scheduler-wait denial reached native loader", await loads.values.isEmpty))

        guardian.receive(.normal)
        let gate = NotesShutdownProbeGate()
        let current = Task { try? await runtime.withLane(.background) { _ in await gate.park() } }
        for _ in 0..<100 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let held = await gate.started
        let queued = Task { await request(UUID()) }
        for _ in 0..<100 {
            if await runtime.queuedNativeWaiters > 0 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let waited = await runtime.queuedNativeWaiters > 0
        guardian.receive(.warning)
        await gate.release()
        _ = await current.result
        checks.append(("native ownership fixture did not hold and queue", held && waited))
        checks.append(("pressure after native ownership wait admitted reconcile", await queued.value))
        checks.append(("native-wait denial reached native loader", await loads.values.isEmpty))
        let active = await runtime.activeOperations
        let waiters = await runtime.queuedNativeWaiters
        let owns = await runtime.nativeOwner
        checks.append(("optional denial left native ownership active", active == 0 && waiters == 0 && !owns))

        guardian.receive(.normal)
        await runtime.setOptionalLoadProbeForTesting {
            await loads.append("load")
            guardian.receive(.warning)
        }
        checks.append(("pressure after optional load await claimed completion", await request(UUID())))
        checks.append(("late pressure missed actual optional loading seam", await loads.values.count == 1))
        guardian.receive(.critical)
        await runtime.useInstalledModel(missingSelection)
        let requiredAttemptsBefore = await runtime.loadAttemptCount
        do {
            _ = try await runtime.complete(system: "fixture", user: "fixture", maxTokens: 1)
            checks.append(("required completion did not reach absent file", false))
        } catch is CancellationError {
            checks.append(("pressure suppressed required completion", false))
        } catch LlamaError.modelMissing {
            checks.append(("required completion retained normal loading contract",
                           await runtime.loadAttemptCount == requiredAttemptsBefore + 1))
        } catch {
            checks.append(("required completion returned wrong absent-file error", false))
        }
        checks.append(("admission fixture opened installed native weights",
                       LlamaLoadProbe.fullWeightLoadCount() == nativeLoadsBefore))
        _ = await runtime.shutdown()
        return checks
    }

    /// Deterministic reservation probe; no GGUF, permissions, or user history.
    static func conversationSchedulingSelfTest() async -> Bool {
        let runtime = NotesModelRuntime(spec: NotesModels.spec, gpuLayers: 0)
        let lease = UUID()
        await runtime.beginConversationSession(lease)
        let cold = await !runtime.isLoaded
        let active = await runtime.activeOperations
        let ownsNativeContext = await runtime.nativeOwner
        let retained = await runtime.conversationLeases.contains(lease)
        await runtime.endConversationSession(lease)
        let released = await runtime.conversationLeases.isEmpty
        guard cold, active == 0, !ownsNativeContext, retained, released else { return false }
        let gate = NotesShutdownProbeGate()
        let order = NativeReservationProbe()
        let current = Task {
            try? await runtime.withLane(.background) { _ in
                await gate.park()
            }
        }
        for _ in 0..<50 {
            if await gate.started { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard await gate.started else {
            current.cancel()
            await gate.release()
            return false
        }
        let background = Task {
            try? await runtime.withLane(.background) { _ in
                await order.append("background")
            }
        }
        let canceled = Task {
            try? await runtime.withLane(.background) { _ in
                await order.append("canceled")
            }
        }
        let voice = Task {
            try? await runtime.withLane(.realtimeAgent) { _ in
                await order.append("voice")
            }
        }
        for _ in 0..<50 {
            if await runtime.queuedNativeWaiters == 3 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let allQueued = await runtime.queuedNativeWaiters == 3
        canceled.cancel()
        _ = await canceled.result
        let canceledRemoved = await runtime.queuedNativeWaiters == 2
        await gate.release()
        _ = await current.result
        _ = await voice.result
        _ = await background.result
        let observed = await order.values
        guard allQueued && canceledRemoved && observed == ["voice", "background"] else { return false }
        var failures: [String] = []

        // Case 1 — the prewarm lane does not block the frontend. A prewarm held at
        // `prewarmWorkClass(voice: true)` must not delay an acquire of the class the
        // live frontend takes (`.realtimeAgent`): the prewarm has to be preemptible.
        let prewarmClass = NotesModelRuntime.prewarmWorkClass(voice: true)
        let holder = await ComputeScheduler.shared.acquire(prewarmClass)
        let frontendWaiter = Task { await ComputeScheduler.shared.acquire(.realtimeAgent) }
        let acquired = await withBoundedWait(.milliseconds(200)) { await frontendWaiter.value }
        await ComputeScheduler.shared.release(holder)
        let frontendJob = await frontendWaiter.value
        await ComputeScheduler.shared.release(frontendJob)
        if acquired == nil {
            failures.append(
                "prewarm lane: a prewarm at \(prewarmClass.rawValue) blocked a realtimeAgent acquire past 200 ms")
        }

        // Case 2 — a cancelled acquire leaves the queue. The waiter returns nil and
        // stops occupying a place behind the lane holder.
        let lane = await ComputeScheduler.shared.acquire(.realtimeAgent)
        let cancelledWaiter = Task { await ComputeScheduler.shared.acquireCancellable(.background) }
        try? await Task.sleep(for: .milliseconds(50))
        cancelledWaiter.cancel()
        let cancellationResult = await withBoundedWait(.milliseconds(100)) { await cancelledWaiter.value }
        let backgroundStillQueued = await ComputeScheduler.shared.isBusy(.background)
        await ComputeScheduler.shared.release(lane)
        if let leaked = await cancelledWaiter.value {
            await ComputeScheduler.shared.release(leaked)
        }
        if cancellationResult == nil {
            failures.append("cancellable acquire: a cancelled waiter did not return within 100 ms")
        } else if cancellationResult! != nil {
            failures.append("cancellable acquire: a cancelled waiter returned a job id instead of nil")
        }
        if backgroundStillQueued {
            failures.append("cancellable acquire: a cancelled waiter stayed in the scheduler queue")
        }

        // Case 3 — a drain-barrier timeout detaches. The first generation stays open
        // past the 2 s barrier, so the next committed turn must continue on a fresh
        // session instead of failing with `FrontendError.unavailable`.
        let frontend = LocalVoiceFrontend.shared
        let generatorCalls = VoiceDrainProbeCounter()
        await frontend.setGenerationForTesting { _, _, _ in
            if generatorCalls.next() == 1 {
                return AsyncThrowingStream { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                        continuation.finish()
                    }
                }
            }
            return AsyncThrowingStream { continuation in
                continuation.yield("Second.")
                continuation.finish()
            }
        }
        let system = "Voice scheduling probe."
        let firstRequest: [LLMChatMessage] = [
            .init(role: .user, content: "Latest user speech:\nFirst turn.")
        ]
        let secondRequest: [LLMChatMessage] = [
            .init(role: .user, content: "Latest user speech:\nSecond turn.")
        ]
        // Turn 1: a speculation whose producer stays open past the barrier.
        await frontend.speculate(system: system, messages: firstRequest, maxTokens: 64, revision: 1)
        var speculationStarted = false
        for _ in 0..<100 {
            if generatorCalls.count >= 1 { speculationStarted = true; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !speculationStarted {
            failures.append("drain detach: the probe speculation never reached the generator")
        }
        // Turn 2: commit the same request, which records the drain barrier. The
        // returned buffer is consumed by a task nothing cancels, so the old
        // producer is not torn down before the next turn's drain.
        let committed = await frontend.stream(
            system: system, messages: firstRequest, maxTokens: 64, commitRevision: 2)
        Task {
            do { for try await _ in committed {} } catch {}
        }
        try? await Task.sleep(for: .milliseconds(100))
        // Turn 3: the next committed turn must detach from the stuck producer.
        let next = await frontend.stream(
            system: system, messages: secondRequest, maxTokens: 64, commitRevision: 3)
        let outcome = await withBoundedWait(.milliseconds(2_500)) { () -> VoiceDrainOutcome in
            var text = ""
            do {
                for try await delta in next { text += delta }
                return VoiceDrainOutcome(text: text, error: nil)
            } catch {
                return VoiceDrainOutcome(text: text, error: error.localizedDescription)
            }
        }
        await frontend.setGenerationForTesting(nil)
        if let outcome {
            if let error = outcome.error {
                failures.append("drain detach: the next turn failed instead of detaching: \(error)")
            } else if outcome.text != "Second." {
                failures.append(
                    "drain detach: the next turn answered '\(outcome.text)' instead of detaching to a fresh session")
            }
        } else {
            failures.append("drain detach: the next turn did not answer within 2.5 s")
        }

        for failure in failures {
            await MainActor.run { SelfTest.diagnostic("VOICE_SCHEDULING_WRONG: \(failure)") }
        }
        if !failures.isEmpty { return false }
        return await prewarmSelfTest()
    }
}
