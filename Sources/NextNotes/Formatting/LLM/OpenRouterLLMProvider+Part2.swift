import Foundation
import LocalAuthentication
import NextNotesCore
import Observation
import Security

struct OpenRouterLLMProvider: LLMProvider {
    let id = LLMProviderID.openRouter
    let modelID: String
    let contextTokens: Int
    /// How a request treats this model's reasoning pass (P0-17). `.off` is the body the
    /// provider sent before reasoning control existed.
    let reasoning: OpenRouterReasoningPolicy
    var displayModelName: String { modelID }

    init(
        modelID: String,
        contextTokens: Int,
        reasoning: OpenRouterReasoningPolicy = .off
    ) {
        self.modelID = modelID
        self.reasoning = reasoning
        // The catalog provides the real context window; leave a safety margin for
        // approximate token counting and provider-specific chat templates.
        let publishedWindow = contextTokens > 0 ? contextTokens : 8_192
        self.contextTokens = max(2_048, min(publishedWindow - 2_048, 200_000))
    }

    var unavailableReason: String? {
        get async {
            if await OpenRouterKeyStore.keyAsync() == nil { return OpenRouterError.missingKey.localizedDescription }
            if modelID.isEmpty { return OpenRouterError.missingModel.localizedDescription }
            return nil
        }
    }

    func countTokens(_ text: String) async throws -> Int {
        // Conservative estimate. The server bills using the chosen model's tokenizer;
        // this number is only for splitting long meeting transcripts.
        max(1, text.utf8.count / 3)
    }

    func complete(system: String, user: String, maxTokens: Int) async throws -> LLMCompletion {
        let began = Date()
        let messages = [
            LLMChatMessage(role: .system, content: system),
            LLMChatMessage(role: .user, content: user),
        ]
        // Two one-shot recoveries: a provider that refuses the reasoning field gets the
        // same request without it, and a pass that hit the limit before writing anything
        // gets a doubled allowance. Anything else is the answer.
        var policy = reasoning
        var attempt = 0
        while true {
            attempt += 1
            do {
                let request = try await makeRequest(
                    messages: messages, maxTokens: maxTokens, stream: false, policy: policy)
                let (data, response) = try await PrivateURLSession.shared.data(for: request)
                try Self.validate(response, data: data)
                let decoded = try JSONDecoder().decode(CompletionResponse.self, from: data)
                let text = decoded.choices.first?.message.content ?? ""
                // P0-17 owns the decoding and the two one-shot recoveries below; M-13 only
                // hands its result on, so a caller that reads `finishedByLimit` and a caller
                // that catches `cutOff` are answering from the same field.
                let cutOff = decoded.choices.first?.finish_reason == "length"
                if cutOff {
                    if text.isEmpty, attempt == 1, case .capped = policy {
                        policy = policy.doubled(contextTokens: contextTokens)
                        continue
                    }
                    guard !text.isEmpty else { throw OpenRouterError.cutOff(visibleText: false) }
                    Log.agent.info(
                        "openrouter completion finish=length visible=\(text.count, privacy: .public)")
                }
                guard !text.isEmpty else { throw OpenRouterError.invalidResponse }
                // P0-20a: the non-streamed response carries a full usage object.
                ModelPassRecorder.current?.report(
                    promptTokens: decoded.usage?.prompt_tokens,
                    cachedTokens: nil,
                    completionTokens: decoded.usage?.completion_tokens,
                    reasoningTokens: nil,
                    finishReason: decoded.choices.first?.finish_reason,
                    estimated: decoded.usage == nil)
                return LLMCompletion(text: text,
                                     generatedTokens: decoded.usage?.completion_tokens ?? max(1, text.utf8.count / 3),
                                     duration: Date().timeIntervalSince(began),
                                     finishedByLimit: cutOff)
            } catch let error as OpenRouterError {
                guard attempt == 1, policy != .off, Self.rejectsReasoning(error) else { throw error }
                await Self.rememberNoReasoning(modelID: modelID)
                policy = .off
            }
        }
    }

    func stream(system: String, user: String, maxTokens: Int) async -> AsyncThrowingStream<String, Error> {
        await streamConversation(
            system: system,
            messages: [.init(role: .user, content: user)],
            maxTokens: maxTokens
        )
    }

    func streamConversation(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int
    ) async -> AsyncThrowingStream<String, Error> {
        let requestMessages = [LLMChatMessage(role: .system, content: system)] + messages
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await performStream(messages: requestMessages, maxTokens: maxTokens) {
                        continuation.yield($0)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// The same stream with the request's `tools` field filled in — the planner's whole-turn
    /// channel for a cloud reader. The calls come back as `tool_calls` deltas and are
    /// reassembled into the same `<tool_call>` tags the prompt-convention path produces, so
    /// `AgentToolCallParser` is the only reader of a planner completion either way.
    func streamConversation(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        tools: [ToolWireDefinition]
    ) async -> AsyncThrowingStream<String, Error> {
        let requestMessages = [LLMChatMessage(role: .system, content: system)] + messages
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let summary = try await performStream(
                        messages: requestMessages, maxTokens: maxTokens, tools: tools
                    ) { continuation.yield($0) }
                    // Arguments arrive in fragments, so the tags can only be handed on once
                    // the stream has ended and the JSON is complete.
                    if let tags = summary.toolCallTags, !tags.isEmpty {
                        continuation.yield(tags)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Whether the configured cloud model is recorded as accepting a `tools` array.
    ///
    /// Read from OpenRouter's own model metadata rather than assumed: a model that answers
    /// HTTP 400 for the field would end a turn on a wire detail, and the whole point of asking
    /// is to remove that class of failure. A model this process has not catalogued is
    /// `false`, which is the honest answer and the prompt-convention path.
    ///
    /// `async` because the catalogue is main-actor state and this provider is a value handed
    /// to actors. `MainActor.assumeIsolated` would read it without the hop and has crashed
    /// this app once already.
    var supportsStructuredToolCalls: Bool {
        get async { await OpenRouterCatalog.shared.model(id: modelID)?.supportsTools ?? false }
    }

    /// One streamed pass with the provider's two one-shot recoveries: a provider that
    /// refuses the reasoning field gets the same request without it, and a pass cut off
    /// before any visible text gets one retry with a doubled allowance. The summary is what
    /// the stream itself reported — visible text, reasoning characters, `finish_reason`
    /// and usage — and the live diagnostic reads it.
    func performStream(
        messages: [LLMChatMessage],
        maxTokens: Int,
        tools: [ToolWireDefinition]? = nil,
        yield: @Sendable (String) -> Void
    ) async throws -> OpenRouterStreamSummary {
        var policy = reasoning
        do {
            return try await performStream(
                messages: messages, maxTokens: maxTokens, policy: policy, tools: tools, yield: yield)
        } catch let error as OpenRouterError {
            guard policy != .off, Self.rejectsReasoning(error) else { throw error }
            await Self.rememberNoReasoning(modelID: modelID)
            policy = .off
            return try await performStream(
                messages: messages, maxTokens: maxTokens, policy: policy, tools: tools, yield: yield)
        }
    }

    func performStream(
        messages: [LLMChatMessage],
        maxTokens: Int,
        policy: OpenRouterReasoningPolicy,
        tools: [ToolWireDefinition]? = nil,
        yield: @Sendable (String) -> Void
    ) async throws -> OpenRouterStreamSummary {
        let request = try await makeRequest(
            messages: messages, maxTokens: maxTokens, stream: true, policy: policy, tools: tools)
        let (bytes, response) = try await PrivateURLSession.shared.bytes(for: request)
        let lines = try await Self.validatedLines(response, bytes: bytes)
        // The retry is built only where another attempt is allowed: a reasoning pass that
        // wrote nothing visible and still has an allowance to grow.
        var retry: (@Sendable () async throws -> AsyncLineSequence<URLSession.AsyncBytes>)?
        if case .capped(let allowance) = policy, allowance > 0 {
            let retryPolicy = policy.doubled(contextTokens: contextTokens)
            retry = {
                let request = try await makeRequest(
                    messages: messages, maxTokens: maxTokens, stream: true,
                    policy: retryPolicy, tools: tools)
                let (more, moreResponse) = try await PrivateURLSession.shared.bytes(for: request)
                return try await Self.validatedLines(moreResponse, bytes: more)
            }
        }
        let summary = try await Self.drain(lines: lines, retry: retry, yield: yield)
        // P0-20a: the stream's own usage object (P0-17's decoder), reported after the
        // stream ended so counting never holds up a token.
        ModelPassRecorder.current?.report(openRouter: summary.usage)
        return summary
    }

    /// One SSE line's events. One line can carry content, a finish reason and usage at
    /// once, so this is a list; a line that carries none is empty. Reasoning text is
    /// counted as characters and never returned as content.
    static func parseStreamEvents(_ line: String) throws -> [OpenRouterStreamEvent] {
        guard line.hasPrefix("data: ") else { return [] }
        let payload = String(line.dropFirst(6))
        guard payload != "[DONE]", let data = payload.data(using: .utf8) else { return [] }
        let event = try JSONDecoder().decode(StreamEvent.self, from: data)
        if let error = event.error {
            throw OpenRouterError.http(error.code ?? 500, error.message)
        }
        var events: [OpenRouterStreamEvent] = []
        if let choice = event.choices?.first {
            if let reasoning = choice.delta.reasoning, !reasoning.isEmpty {
                events.append(.reasoning(characters: reasoning.count))
            }
            if let content = choice.delta.content, !content.isEmpty {
                events.append(.content(content))
            }
            if let calls = choice.delta.tool_calls, !calls.isEmpty {
                // Several calls can share one delta when a model asks for two things at once,
                // and both the name and the arguments can be split across deltas — the index
                // is the only thing that pairs them.
                events.append(.toolCalls(calls.enumerated().map { offset, call in
                    OpenAICompatibleLLMProvider.ToolCallDelta(
                        index: call.index ?? offset, name: call.function?.name,
                        argumentsFragment: call.function?.arguments)
                }))
            }
            if let finish = choice.finish_reason, !finish.isEmpty {
                events.append(.finish(finish))
            }
        }
        if let usage = event.usage {
            events.append(.usage(usage.openRouterUsage))
        }
        return events
    }

    /// The pre-P0-17 view of one line: the content it carried, or nil. Kept because the
    /// older contract cases and callers read a line this way.
    static func parseStreamLine(_ line: String) throws -> String? {
        let content = try parseStreamEvents(line).compactMap { event -> String? in
            if case .content(let text) = event { return text }
            return nil
        }
        return content.isEmpty ? nil : content.joined()
    }

    /// Drains one streamed pass and reports what it produced.
    ///
    /// A pass that hits the answer limit is a cut-off, not an unreadable response: with
    /// visible text it yields that text and then throws `cutOff(visibleText: true)`; with
    /// none it throws `cutOff(visibleText: false)`. `retry` is the one second attempt such
    /// a pass is allowed — the caller builds it only when the reasoning allowance permits
    /// another try — and `[DONE]` ends a pass normally.
    static func drain<S: AsyncSequence & Sendable>(
        lines: S,
        retry: (@Sendable () async throws -> S)? = nil,
        yield: @Sendable (String) -> Void
    ) async throws -> OpenRouterStreamSummary where S.Element == String {
        var summary = try await drainOnce(lines: lines, yield: yield)
        if summary.finishReason == "length" {
            guard summary.visibleCharacters == 0, let retry else {
                throw OpenRouterError.cutOff(visibleText: summary.visibleCharacters > 0)
            }
            summary = try await drainOnce(lines: try await retry(), yield: yield)
            if summary.finishReason == "length" {
                throw OpenRouterError.cutOff(visibleText: summary.visibleCharacters > 0)
            }
        }
        // A round that called a tool and said nothing *has* written something. Counting only
        // prose would throw `invalidResponse` at the one round the `tools` channel exists for.
        guard summary.visibleCharacters > 0 || summary.toolCallCharacters > 0 else {
            throw OpenRouterError.invalidResponse
        }
        return summary
    }

    static func drainOnce<S: AsyncSequence & Sendable>(
        lines: S,
        yield: @Sendable (String) -> Void
    ) async throws -> OpenRouterStreamSummary where S.Element == String {
        var summary = OpenRouterStreamSummary()
        var calls = OpenAICompatibleLLMProvider.ToolCallAccumulator()
        for try await line in lines {
            try Task.checkCancellation()
            if line == "data: [DONE]" { break }
            for event in try Self.parseStreamEvents(line) {
                switch event {
                case .content(let text):
                    yield(text)
                    summary.visibleCharacters += text.count
                case .reasoning(let characters):
                    summary.reasoningCharacters += characters
                case .finish(let reason):
                    summary.finishReason = reason
                case .usage(let usage):
                    summary.usage = usage
                case .toolCalls(let deltas):
                    for delta in deltas { calls.apply(delta) }
                }
            }
        }
        // Arguments arrive in fragments, so a call can only be handed on once the stream has
        // finished and its JSON is complete. The tags are not yielded here: the caller
        // decides whether they join the answer or are handed over separately.
        let tags = calls.tags()
        summary.toolCallCharacters = tags.count
        summary.toolCallTags = tags.isEmpty ? nil : tags
        return summary
    }

    /// The lines of a 2xx streaming response. A non-2xx one is read as an error body, so
    /// the message can name what the provider refused — the reasoning fallback reads it.
    static func validatedLines(
        _ response: URLResponse, bytes: URLSession.AsyncBytes
    ) async throws -> AsyncLineSequence<URLSession.AsyncBytes> {
        guard let http = response as? HTTPURLResponse else { throw OpenRouterError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: body).error.message)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw OpenRouterError.http(http.statusCode, String(message.prefix(300)))
        }
        return bytes.lines
    }

    /// A provider that answers HTTP 400 and names `reasoning` means the model's recorded
    /// status was wrong. The one recovery is the same request without the field.
    static func rejectsReasoning(_ error: OpenRouterError) -> Bool {
        guard case .http(400, let message) = error else { return false }
        return message.lowercased().contains("reasoning")
    }

    /// Remember that this model refused the reasoning field, so the next request never
    /// sends it. On the main actor because `Settings` is; the API key is never logged.
    static func rememberNoReasoning(modelID: String) async {
        await MainActor.run {
            Settings.shared.openRouterModelReasons[modelID] = false
        }
    }

    /// The one place a chat request body is built. `visibleMaxTokens` is the caller's
    /// visible budget; the reasoning policy adds its allowance on top and, for a model that
    /// reasons, asks the provider to keep the reasoning text out of the visible answer.
    /// `.off` leaves the body identical to the one the provider sent before reasoning
    /// control existed.
    static func requestBody(
        model: String,
        messages: [LLMChatMessage],
        visibleMaxTokens: Int,
        stream: Bool,
        policy: OpenRouterReasoningPolicy,
        tools: [ToolWireDefinition]? = nil
    ) throws -> Data {
        try JSONEncoder().encode(ChatRequest(
            model: model,
            messages: messages.map { message in
                let cachedBlocks = message.role == .system
                    ? OpenRouterCacheControl.systemContentBlocks(for: message.content, modelID: model)
                    : nil
                return ChatRequest.Message(
                    role: message.role.rawValue,
                    content: message.content,
                    cachedBlocks: cachedBlocks,
                    tool_calls: message.toolCalls.isEmpty ? nil : message.toolCalls.map {
                        ChatRequest.MessageToolCall(
                            id: $0.id,
                            function: .init(name: $0.name, arguments: $0.argumentsJSON))
                    },
                    tool_call_id: message.toolCallID)
            },
            max_tokens: visibleMaxTokens + policy.allowance,
            stream: stream,
            reasoning: reasoningField(policy),
            tools: tools
        ))
    }

    /// What the body asks for: nothing for `.off`, the cheap capped pass otherwise.
    static func reasoningField(
        _ policy: OpenRouterReasoningPolicy
    ) -> ChatRequest.Reasoning? {
        switch policy {
        case .off: nil
        case .capped: ChatRequest.Reasoning(effort: "low", exclude: true)
        }
    }

    func makeRequest(
        messages: [LLMChatMessage], maxTokens: Int, stream: Bool,
        policy: OpenRouterReasoningPolicy? = nil, tools: [ToolWireDefinition]? = nil
    ) async throws -> URLRequest {
        guard !modelID.isEmpty else { throw OpenRouterError.missingModel }
        guard let key = await OpenRouterKeyStore.keyAsync() else { throw OpenRouterError.missingKey }
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = stream ? 120 : 300
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.requestBody(
            model: modelID,
            messages: messages,
            visibleMaxTokens: maxTokens,
            stream: stream,
            policy: await boundedPolicy(
                policy ?? reasoning, messages: messages, visible: maxTokens),
            tools: tools
        )
        return request
    }

    /// The allowance is added to the caller's visible budget, never allowed to overrun the
    /// room left in the reader's window.
    func boundedPolicy(
        _ policy: OpenRouterReasoningPolicy, messages: [LLMChatMessage], visible: Int
    ) async -> OpenRouterReasoningPolicy {
        guard case .capped = policy else { return policy }
        let promptTokens = (try? await countTokens(
            messages.map(\.content).joined(separator: "\n"))) ?? 0
        return policy.bounded(
            room: contextTokens - promptTokens - AgentAnswerBudget.safetyTokens, visible: visible)
    }

    static func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw OpenRouterError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: data).error.message)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw OpenRouterError.http(http.statusCode, String(message.prefix(300)))
        }
    }

    struct ChatRequest: Encodable {
        struct Message: Encodable, Sendable {
            let role: String
            let content: String
            let cachedBlocks: [OpenRouterContentBlock]?
            /// P1-05 step 5c: the previous round's calls go back as an assistant turn that
            /// carried them, and their results as `role: "tool"` turns keyed by id — not
            /// pasted into the user's text, which is how a tool result used to become
            /// something the model could mistake for an instruction.
            var tool_calls: [MessageToolCall]?
            var tool_call_id: String?

            enum CodingKeys: String, CodingKey {
                case role, content, tool_calls, tool_call_id
            }

            init(role: String, content: String,
                 cachedBlocks: [OpenRouterContentBlock]? = nil,
                 tool_calls: [MessageToolCall]? = nil, tool_call_id: String? = nil) {
                self.role = role
                self.content = content
                self.cachedBlocks = cachedBlocks
                self.tool_calls = tool_calls
                self.tool_call_id = tool_call_id
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(role, forKey: .role)
                if let cachedBlocks, !cachedBlocks.isEmpty {
                    try container.encode(cachedBlocks, forKey: .content)
                } else {
                    try container.encode(content, forKey: .content)
                }
                try container.encodeIfPresent(tool_calls, forKey: .tool_calls)
                try container.encodeIfPresent(tool_call_id, forKey: .tool_call_id)
            }
        }
        struct MessageToolCall: Encodable, Sendable {
            struct Function: Encodable, Sendable {
                let name: String
                let arguments: String
            }
            let id: String
            let type = "function"
            let function: Function
        }
        struct Reasoning: Encodable, Sendable { let effort: String; let exclude: Bool }
        struct Tool: Encodable, Sendable {
            let type = "function"
            let function: Function
            let cache_control: EphemeralCacheControl?
            struct Function: Encodable, Sendable {
                let name: String
                let description: String
                /// Encoded from the wire definition's own JSON, so the parameters the model
                /// is offered are byte-for-byte what the manifest wrote.
                let parameters: RawJSON
            }
        }
        let model: String
        let messages: [Message]
        let max_tokens: Int
        let stream: Bool
        /// Nil for `.off`; the synthesized encoder omits it, so that body is unchanged.
        let reasoning: Reasoning?
        /// Nil for every non-planner caller, and the field is omitted entirely then — an
        /// empty `tools` array is read by some servers as "this model has no tools", which
        /// is the opposite of what the prompt says.
        let tools: [Tool]?
        let tool_choice: String?

        /// `tools` nil, or a list where nothing encodable survived, means the field is
        /// omitted — see `tools` above for why an empty array is worse than nothing.
        init(
            model: String, messages: [Message], max_tokens: Int, stream: Bool,
            reasoning: Reasoning?, tools: [ToolWireDefinition]? = nil
        ) {
            self.model = model
            self.messages = messages
            self.max_tokens = max_tokens
            self.stream = stream
            self.reasoning = reasoning
            let rawTools = (tools ?? []).compactMap { definition -> ToolWireDefinition? in
                definition.envelope() != nil ? definition : nil
            }
            let cacheTools = OpenRouterCacheControl.supportsExplicitCacheControl(modelID: model)
            let encoded = rawTools.enumerated().map { index, definition -> Tool in
                let parts = definition.encoded
                let isLast = index == rawTools.count - 1
                return Tool(
                    function: .init(
                        name: parts.name, description: parts.description, parameters: parts.parameters),
                    cache_control: (cacheTools && isLast) ? .ephemeral : nil)
            }
            self.tools = encoded.isEmpty ? nil : encoded
            self.tool_choice = encoded.isEmpty ? nil : "auto"
        }
    }
    struct CompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
            let finish_reason: String?
        }
        struct Usage: Decodable { let prompt_tokens: Int?; let completion_tokens: Int? }
        let choices: [Choice]
        let usage: Usage?
    }
    struct StreamEvent: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCall: Decodable {
                    struct Function: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int?
                    let id: String?
                    let function: Function?
                }
                let content: String?
                let reasoning: String?
                let tool_calls: [ToolCall]?
            }
            let delta: Delta
            let finish_reason: String?
        }
        struct APIError: Decodable { let code: Int?; let message: String }
        struct Usage: Decodable {
            struct PromptDetails: Decodable { let cached_tokens: Int? }
            struct CompletionDetails: Decodable { let reasoning_tokens: Int? }
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let prompt_tokens_details: PromptDetails?
            let completion_tokens_details: CompletionDetails?

            var openRouterUsage: OpenRouterUsage {
                OpenRouterUsage(
                    promptTokens: prompt_tokens,
                    cachedTokens: prompt_tokens_details?.cached_tokens,
                    completionTokens: completion_tokens,
                    reasoningTokens: completion_tokens_details?.reasoning_tokens)
            }
        }
        let choices: [Choice]?
        let error: APIError?
        let usage: Usage?
    }
    struct ErrorResponse: Decodable {
        struct APIError: Decodable { let message: String }
        let error: APIError
    }
}

// MARK: - Vision (P1-2, image part only)

///
/// The chat protocol (`LLMProvider`) is untouched: vision enters through
/// `completeWithImages`, which the tool loop calls only after `VisionScope` and the
/// per-run consent sheet both approved. Text requests are byte-identical to before.
extension OpenRouterLLMProvider {
    /// `image_url` data-URL parts for `images` — or nothing. Fail-closed: consent off
    /// (or a cloud reader without it, via `VisionScope`) means no part is ever built,
    /// which `--selftest-openrouter-contract` pins.
    static func imageParts(_ images: [LLMImage], consent: Bool) -> [[String: Any]] {
        images.compactMap { $0.contentPart(consent: consent) }
    }

    /// Chat request body with an optional vision turn. With no consented images the
    /// user message is the same plain string `makeRequest` sends.
    /// The chat body, plus the `tools` array when a caller has one.
    ///
    /// `tools` is nil for every existing caller — this is the notes and vision path — and
    /// non-nil only for the planner, from `AgentCapabilityManifest.toolWireDefinitions()`, so
    /// the same list the prompt's catalogue names is the list the model is offered.
    /// `tool_choice: "auto"` because the planner decides whether a tool is needed, and
    /// `"required"` would make every question a call.
    static func chatBody(
        model: String, system: String, user: String,
        images: [LLMImage], consent: Bool, maxTokens: Int, stream: Bool,
        policy: OpenRouterReasoningPolicy = .off,
        tools: [ToolWireDefinition]? = nil
    ) throws -> Data {
        let parts = imageParts(images, consent: consent)
        let userMessage: [String: Any]
        if parts.isEmpty {
            userMessage = ["role": "user", "content": user]
        } else {
            userMessage = ["role": "user", "content": [["type": "text", "text": user]] + parts]
        }
        let systemMessage = OpenRouterCacheControl.systemMessageObject(system: system, modelID: model)
        var body: [String: Any] = [
            "model": model,
            "messages": [systemMessage, userMessage],
            "max_tokens": maxTokens + policy.allowance,
            "stream": stream,
        ]
        if case .capped = policy {
            body["reasoning"] = ["effort": "low", "exclude": true]
        }
        // A tool whose schema will not serialise is dropped rather than sent half-built, and a
        // `tools` array that ends up empty is not sent at all: an empty array is read by some
        // servers as "this model has no tools", which is the opposite of the prompt.
        if let tools {
            let envelopes = tools.compactMap { $0.envelope() }
            if !envelopes.isEmpty {
                body["tools"] = OpenRouterCacheControl.stampToolsCacheBreakpoint(
                    envelopes, modelID: model)
                body["tool_choice"] = "auto"
            }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// One vision completion. Throws `visionBlocked` — sending nothing — unless every
    /// image survived the consent gate.
    func completeWithImages(
        system: String, user: String, images: [LLMImage], consent: Bool, maxTokens: Int
    ) async throws -> LLMCompletion {
        guard !images.isEmpty, Self.imageParts(images, consent: consent).count == images.count else {
            throw OpenRouterError.visionBlocked
        }
        // The per-run sheet cannot be forgotten at a call site: ask here, where the
        // bytes would leave. One question for the run, the first thumbnail as the
        // preview; a denial sends nothing.
        if let preview = images.first,
           !(await VisionConsentGate.requestApproval(
               thumbnail: preview.thumbnail, reason: "send a screenshot to the online model"
           )) {
            throw OpenRouterError.visionBlocked
        }
        guard let key = await OpenRouterKeyStore.keyAsync() else { throw OpenRouterError.missingKey }
        let began = Date()
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let visionPolicy: OpenRouterReasoningPolicy
        switch reasoning {
        case .off:
            visionPolicy = .off
        case .capped:
            let promptTokens = (try? await countTokens(system + "\n" + user)) ?? 0
            visionPolicy = reasoning.bounded(
                room: contextTokens - promptTokens - AgentAnswerBudget.safetyTokens,
                visible: maxTokens)
        }
        request.httpBody = try Self.chatBody(
            model: modelID, system: system, user: user,
            images: images, consent: consent, maxTokens: maxTokens, stream: false,
            policy: visionPolicy
        )
        let (data, response) = try await PrivateURLSession.shared.data(for: request)
        try Self.validate(response, data: data)
        let decoded = try JSONDecoder().decode(CompletionResponse.self, from: data)
        guard let text = decoded.choices.first?.message.content, !text.isEmpty else {
            throw OpenRouterError.invalidResponse
        }
        return LLMCompletion(text: text,
                             generatedTokens: decoded.usage?.completion_tokens ?? max(1, text.utf8.count / 3),
                             duration: Date().timeIntervalSince(began))
    }
}

@MainActor
enum OpenRouterSelfTest {
    /// Collects streamed visible text for the diagnostic. `performStream`'s yield seam is
    /// `@Sendable`, so the collector is a locked box rather than a captured local.
    final class StreamProbe: @unchecked Sendable {
        let lock = NSLock()
        var text = ""

        func note(_ chunk: String) { lock.lock(); text += chunk; lock.unlock() }

        var collected: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    static func run() async throws -> String {
        guard let key = await OpenRouterKeyStore.keyAsync() else { throw OpenRouterError.missingKey }
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await PrivateURLSession.shared.data(for: request)
        try OpenRouterLLMProvider.validate(response, data: data)
        await OpenRouterCatalog.shared.refresh()
        if let problem = OpenRouterCatalog.shared.problem {
            throw OpenRouterError.http(0, problem)
        }
        let selected = Settings.shared.openRouterAgentModelID.isEmpty
            ? Settings.shared.openRouterNotesModelID : Settings.shared.openRouterAgentModelID
        guard let model = OpenRouterCatalog.shared.model(id: selected) else {
            throw OpenRouterError.missingModel
        }
        let policy = OpenRouterReasoningPolicy.policy(for: model.id)
        let provider = OpenRouterLLMProvider(
            modelID: model.id,
            contextTokens: model.context_length ?? 8_192,
            reasoning: policy)
        let completion = try await provider.complete(
            system: "Reply with one word.", user: "Say OK.", maxTokens: 16
        )
        guard !completion.text.isEmpty else { throw OpenRouterError.invalidResponse }
        let probe = StreamProbe()
        let summary = try await provider.performStream(
            messages: [.init(role: .user, content: "Say OK.")], maxTokens: 64
        ) { probe.note($0) }
        guard !probe.collected.isEmpty else { throw OpenRouterError.invalidResponse }
        let policyLabel = switch policy {
        case .off: "off"
        case .capped(let allowance): "capped(\(allowance))"
        }
        let streamedReasoningTokens = summary.usage?.reasoningTokens
        let reasoningLabel = streamedReasoningTokens.map { String($0) } ?? "none"
        print("OPENROUTER_REASONING: policy=\(policyLabel) finish=\(summary.finishReason ?? "none") "
            + "reasoning_tokens=\(reasoningLabel) visible=\(summary.visibleCharacters)")
        return "\(model.id) · catalog, key, completion and stream verified"
    }
}

@MainActor
enum OpenRouterSpeedSelfTest {
    static func run() async throws -> String {
        guard await OpenRouterKeyStore.keyAsync() != nil else { throw OpenRouterError.missingKey }
        let catalog = OpenRouterCatalog.shared
        await catalog.refresh()
        if let problem = catalog.problem { throw OpenRouterError.http(0, problem) }
        let ids = Array(catalog.models.prefix(12).map(\.id))
        guard !ids.isEmpty else { throw OpenRouterError.invalidResponse }
        await catalog.loadSpeeds(for: ids)
        // A visible model picker may already be fetching these same IDs.
        // loadSpeeds skips in-flight IDs, so wait for that shared work before
        // judging the result instead of reporting a false failure.
        for _ in 0..<60 {
            if ids.allSatisfy({ catalog.checkedSpeedIDs.contains($0)
                || catalog.failedSpeedIDs.contains($0) }) { break }
            try await Task.sleep(for: .seconds(1))
        }
        guard ids.allSatisfy({ catalog.checkedSpeedIDs.contains($0) }),
              ids.contains(where: { catalog.speeds[$0] != nil }) else {
            throw OpenRouterError.speedProbe(
                "checked \(catalog.checkedSpeedIDs.count)/\(ids.count), "
                    + "rates \(catalog.speeds.count), failed \(catalog.failedSpeedIDs.count). "
                    + (catalog.speedFailure ?? "No endpoint error reported."))
        }
        return "checked \(ids.count) ranked models; \(catalog.speeds.count) reported recent tok/s"
    }
}
