import Foundation
import llama

/// S1-mini by Superwhisper, a local 0.6B post-ASR text normalizer.
///
/// The GGUF is downloaded once into Application Support and inference runs in-process through
/// llama.cpp on the CPU. The model's control prompt is intentionally exact: S1-mini was trained on
/// this protocol and its authors warn that rewording it produces degraded or garbled output.
struct S1MiniFormatter: TextFormatter {
    private let preferences: CleanupPreferences
    private let fallback = RuleBasedFormatter()
    /// Per-run record, so a fallback here is visible afterwards instead of looking like a
    /// model that decided to change nothing. Nil outside the live dictation path.
    private let trace: CleanupTrace?

    /// A ceiling on the model, not a target — and one that now moves with the input.
    ///
    /// It was a flat eight seconds, which is the right number for a sentence and the wrong one
    /// for a minute of speech. Measured on this machine from `metrics.jsonl`: 3.2 s of cleanup
    /// on a 19.6 s hold, 7.1 s on a 98.3 s hold. So a two-minute dictation was already at the
    /// ceiling, and past it the whole pass throws and `RuleBasedFormatter` returns raw ASR with
    /// a full stop on the end — which is precisely the "long dictations come out unfixed"
    /// report. `ChunkedFormatter` keeps a real hold under a hundred-odd words per call, and
    /// this is the second belt: four seconds plus one per twenty words, capped at fifteen, so a
    /// cold start (~2.4 s) plus a long group still fits and a stalled model still cannot sit on
    /// the tail.
    static func timeout(for text: String) -> Duration {
        let words = text.split { $0.isWhitespace || $0.isNewline }.count
        return .seconds(min(15.0, 4.0 + Double(max(0, words - 20)) / 20.0))
    }

    init(preferences: CleanupPreferences, trace: CleanupTrace? = nil) {
        self.preferences = preferences
        self.trace = trace
    }

    func format(_ raw: String) async -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        guard S1MiniModels.isDownloaded else {
            Log.speech.info("S1-mini model unavailable — using rule-based cleanup")
            trace?.noteModelFailed(reason: "the cleanup model is not downloaded yet", seconds: 0)
            return await fallback.format(trimmed)
        }

        let began = Date()
        do {
            let budget = Self.timeout(for: trimmed)
            let result = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await S1MiniRuntime.shared.normalize(trimmed, preferences: preferences)
                }
                group.addTask {
                    try await Task.sleep(for: budget)
                    throw S1MiniTimeout()
                }
                guard let first = try await group.next() else { throw S1MiniTimeout() }
                group.cancelAll()
                return first
            }
            // Empty is a documented, valid result for filler-only/noise-only transcripts.
            if result.isEmpty, Self.hasSubstantiveContent(trimmed) {
                Log.speech.info("S1-mini returned empty substantive text — using rule-based cleanup")
                trace?.noteModelRejected(
                    reason: "the cleanup model returned nothing",
                    seconds: Date().timeIntervalSince(began)
                )
                return await fallback.format(trimmed)
            }
            trace?.noteModelAccepted(seconds: Date().timeIntervalSince(began))
            return result
        } catch {
            Log.speech.error("S1-mini cleanup failed: \(error.localizedDescription, privacy: .public)")
            trace?.noteModelFailed(
                reason: error.localizedDescription,
                seconds: Date().timeIntervalSince(began)
            )
            return await fallback.format(trimmed)
        }
    }

    private static func hasSubstantiveContent(_ text: String) -> Bool {
        let fillers: Set<String> = ["um", "uh", "erm", "hmm", "like", "okay", "ok", "you", "know"]
        return text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .contains { !fillers.contains(String($0)) }
    }
}

enum S1MiniModels {
    static let spec = ModelSpec(
        displayName: "S1-mini",
        fileName: "s1-mini-q4_k_m.gguf",
        url: URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/main/s1-mini-q4_k_m.gguf")!,
        expectedBytes: 484_219_808,
        expectedSHA256: "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634"
    )

    static var fileURL: URL { spec.fileURL }
    static var isDownloaded: Bool { spec.isDownloaded }

    static func download(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await ModelDownloader.download(spec, progress: progress)
    }
}

/// Serializes access to llama.cpp's context and keeps the model resident between dictations.
actor S1MiniRuntime {
    static let shared = S1MiniRuntime()

    private static let systemPrompt = "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."

    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var vocabulary: OpaquePointer?
    private var terminationRequested = false
    private var terminationModelURLForTesting: URL?
    private var terminationTraceForTesting: OtherLlamaTerminationTrace?

    func configureTerminationFixture(modelURL: URL, trace: OtherLlamaTerminationTrace) throws {
        guard model == nil, context == nil, terminationTraceForTesting == nil else { throw CocoaError(.fileReadNoPermission) }
        terminationModelURLForTesting = try NativeOtherLlamaQuitSelfTest.validateModel(modelURL, expected: S1MiniModels.spec)
        terminationTraceForTesting = trace
    }
    var terminationResidentForTesting: Bool? {
        guard NativeOtherLlamaQuitSelfTest.isRequested else { return nil }
        return model != nil || context != nil
    }
    nonisolated func finishTermination() async { await closeForTermination() }
    private func closeForTermination() {
        terminationRequested = true
        shutdown()
        terminationTraceForTesting?.ownerClosed()
    }
    private func checkTerminationAdmission() throws {
        guard !terminationRequested else { throw CancellationError() }
        try Task.checkCancellation()
    }

    /// Loads the runtime without generating text so selecting S1-mini never makes the next
    /// dictation pay the model's cold-start cost.
    func prepare() async throws {
        try checkTerminationAdmission()
        try await loadIfNeeded()
    }

    /// Runs one cleanup pass, announcing it to `LlamaBackend` for the duration.
    ///
    /// The announcement is what keeps the notes model from loading its gigabytes of weights
    /// into the middle of a dictation the user is waiting on. Written out rather than as a
    /// `defer`, because `defer` can't await and the release must happen before the caller
    /// resumes — a `Task { }` in a `defer` would let the notes model start loading first.
    func normalize(_ transcript: String, preferences: CleanupPreferences) async throws -> String {
        try checkTerminationAdmission()
        await LlamaBackend.shared.beginCleanup()
        do {
            let result = try await performNormalize(transcript, preferences: preferences)
            await LlamaBackend.shared.endCleanup()
            return result
        } catch {
            await LlamaBackend.shared.endCleanup()
            throw error
        }
    }

    private func performNormalize(
        _ transcript: String,
        preferences: CleanupPreferences
    ) async throws -> String {
        try await loadIfNeeded()
        try checkTerminationAdmission()
        guard let context, let vocabulary else { throw RuntimeError.notLoaded }

        let structure = preferences.formatsLists ? "lists" : "prose"
        let control = "[Styling: \(preferences.tone.s1MiniValue)] [Structure: \(structure)] [Context: \(preferences.context.rawValue)]"
        let prompt = """
            <|im_start|>system
            \(Self.systemPrompt)<|im_end|>
            <|im_start|>user
            \(control)
            \(transcript)<|im_end|>
            <|im_start|>assistant
            <think>

            </think>

            """

        let promptTokens: [llama_token]
        do {
            promptTokens = try LlamaHelpers.tokenize(prompt, vocabulary: vocabulary)
        } catch {
            throw RuntimeError.tokenizationFailed
        }
        guard promptTokens.count < 1_600 else { throw RuntimeError.inputTooLong }
        llama_memory_clear(llama_get_memory(context), true)

        var promptBatch = llama_batch_init(Int32(max(1, promptTokens.count)), 0, 1)
        defer { llama_batch_free(promptBatch) }
        for (index, token) in promptTokens.enumerated() {
            LlamaHelpers.add(token, position: Int32(index), logits: false, to: &promptBatch)
        }
        promptBatch.logits[Int(promptBatch.n_tokens) - 1] = 1
        terminationTraceForTesting?.nativeEntered()
        let prefillStatus = llama_decode(context, promptBatch)
        terminationTraceForTesting?.nativeReturned(succeeded: prefillStatus == 0)
        guard prefillStatus == 0 else { throw RuntimeError.decodeFailed }

        guard let sampler = llama_sampler_init_greedy() else { throw RuntimeError.samplerFailed }
        defer { llama_sampler_free(sampler) }

        var output = ""
        var position = Int32(promptTokens.count)
        let maximumResponseTokens = 1_200
        for _ in 0..<maximumResponseTokens {
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            output += LlamaHelpers.piece(token, vocabulary: vocabulary)

            var tokenBatch = llama_batch_init(1, 0, 1)
            LlamaHelpers.add(token, position: position, logits: true, to: &tokenBatch)
            terminationTraceForTesting?.nativeEntered()
            let result = llama_decode(context, tokenBatch)
            terminationTraceForTesting?.nativeReturned(succeeded: result == 0)
            llama_batch_free(tokenBatch)
            guard result == 0 else { throw RuntimeError.decodeFailed }
            position += 1
        }

        return output
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Releases the model and context. The process-wide backend belongs to `LlamaBackend`
    /// and is torn down after every runtime has released its objects.
    func shutdown() {
        if let context {
            llama_free(context)
            self.context = nil
        }
        if let model {
            llama_model_free(model)
            self.model = nil
            vocabulary = nil
        }
    }

    private func loadIfNeeded() async throws {
        try checkTerminationAdmission()
        if model != nil, context != nil, vocabulary != nil { return }
        guard terminationModelURLForTesting != nil || S1MiniModels.isDownloaded else { throw RuntimeError.modelMissing }

        await LlamaBackend.shared.initialize()
        try checkTerminationAdmission()

        var modelParameters = llama_model_default_params()
        // Offload S1-mini to Metal when the system is not under memory pressure and the
        // larger notes model is not currently resident/busy; fall back to CPU otherwise so
        // cleanup never competes with an active meeting summary for GPU memory.
        let notesBusy = await NotesModelRuntime.shared.isResidentOrBusy
        let allowMetal = ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork && !notesBusy
        modelParameters.n_gpu_layers = allowMetal ? 99 : 0
        // Repacking Q4 weights doubles first-load memory and can take minutes under load.
        // The 0.6B model is fast enough without that one-time transformation.
        modelParameters.use_extra_bufts = false
        guard let loadedModel = llama_model_load_from_file((terminationModelURLForTesting ?? S1MiniModels.fileURL).path, modelParameters) else {
            throw RuntimeError.modelLoadFailed
        }

        var contextParameters = llama_context_default_params()
        // Dictation cleanup is short. An 8K context allocated nearly 900 MiB of KV cache
        // for this architecture; 2K leaves ample room while keeping the resident footprint
        // appropriate for an always-on utility.
        contextParameters.n_ctx = 2_048
        contextParameters.n_batch = 512
        if allowMetal {
            contextParameters.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        } else {
            contextParameters.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            contextParameters.op_offload = false
            contextParameters.offload_kqv = false
        }
        let threads = max(1, min(8, ProcessInfo.processInfo.processorCount - 2))
        contextParameters.n_threads = Int32(threads)
        contextParameters.n_threads_batch = Int32(threads)

        guard let loadedContext = llama_init_from_model(loadedModel, contextParameters) else {
            llama_model_free(loadedModel)
            throw RuntimeError.contextLoadFailed
        }
        guard let loadedVocabulary = llama_model_get_vocab(loadedModel) else {
            llama_free(loadedContext)
            llama_model_free(loadedModel)
            throw RuntimeError.modelLoadFailed
        }

        model = loadedModel
        context = loadedContext
        vocabulary = loadedVocabulary
        Log.speech.info("S1-mini by Superwhisper loaded for local cleanup")
    }

    private enum RuntimeError: LocalizedError {
        case modelMissing, modelLoadFailed, contextLoadFailed, notLoaded
        case tokenizationFailed, inputTooLong, decodeFailed, samplerFailed

        var errorDescription: String? {
            switch self {
            case .modelMissing: "S1-mini is not downloaded."
            case .modelLoadFailed: "S1-mini could not be loaded."
            case .contextLoadFailed: "S1-mini inference could not start."
            case .notLoaded: "S1-mini is unavailable."
            case .tokenizationFailed: "S1-mini could not read the transcript."
            case .inputTooLong: "The transcript is too long for S1-mini."
            case .decodeFailed: "S1-mini inference failed."
            case .samplerFailed: "S1-mini decoding could not start."
            }
        }
    }
}

/// Thrown when S1-mini outruns its ceiling. A distinct type rather than a shared one because
/// the two model formatters carry their own private error enums, and widening either into
/// shared API for one case would be the larger change.
private struct S1MiniTimeout: Error {}
