import Foundation
import LocalAuthentication
import NextNotesCore
import Observation
import Security

enum OpenRouterContractSelfTest {
    /// One canned pass through `drain`, filled in by its own task and read after the
    /// bounded wait. `@unchecked Sendable`: every access goes through `lock`.
    final class DrainProbe: @unchecked Sendable {
        let lock = NSLock()
        var summary: OpenRouterStreamSummary?
        var failure: Error?
        var retries = 0
        var visible = ""

        func noteRetry() { lock.lock(); retries += 1; lock.unlock() }
        func noteYield(_ text: String) { lock.lock(); visible += text; lock.unlock() }
        func note(summary: OpenRouterStreamSummary) { lock.lock(); self.summary = summary; lock.unlock() }
        func note(failure: Error) { lock.lock(); self.failure = failure; lock.unlock() }

        var readSummary: OpenRouterStreamSummary? {
            lock.lock(); defer { lock.unlock() }; return summary
        }
        var readFailure: Error? {
            lock.lock(); defer { lock.unlock() }; return failure
        }
        var retryCalls: Int {
            lock.lock(); defer { lock.unlock() }; return retries
        }
        var visibleText: String {
            lock.lock(); defer { lock.unlock() }; return visible
        }
    }

    static func cannedStream(_ lines: [String]) -> AsyncStream<String> {
        AsyncStream { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
    }

    /// The flag runs before the run loop, synchronously, so the one case that needs an
    /// async sequence is bridged on its own task with a bounded wait. `drain` is nonisolated
    /// and touches no actor, so the wait cannot deadlock it.
    static func drainProbe(_ lines: [String], retry: Bool) -> DrainProbe {
        let probe = DrainProbe()
        let semaphore = DispatchSemaphore(value: 0)
        let retryFactory: (@Sendable () async throws -> AsyncStream<String>)?
        if retry {
            retryFactory = {
                probe.noteRetry()
                return cannedStream(lines)
            }
        } else {
            retryFactory = nil
        }
        Task.detached {
            do {
                let summary = try await OpenRouterLLMProvider.drain(
                    lines: cannedStream(lines),
                    retry: retryFactory,
                    yield: { probe.noteYield($0) }
                )
                probe.note(summary: summary)
            } catch {
                probe.note(failure: error)
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10)
        return probe
    }

    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        let fixture = """
        {"id":"example/agent:free","name":"Example Agent","context_length":32768,
         "architecture":{"input_modalities":["text"],"output_modalities":["text"]},
         "supported_parameters":["tools","reasoning"],
         "pricing":{"prompt":"0","completion":"0"}}
        """
        let decoded = fixture.data(using: .utf8)
            .flatMap { try? JSONDecoder().decode(OpenRouterModel.self, from: $0) }
        check("the model fixture did not decode", decoded != nil)
        if let model = decoded {
            check("the model fixture lost text-ness", model.isTextModel)
            check("the model fixture lost Agent tools", model.supportsTools)
            check("the model fixture lost the Reasoning label", model.supportsReasoning)
            check("the model fixture lost Free", model.isFree)
            check("the Agent filter dropped the fixture", OpenRouterModelFilter.agent.includes(model))
            check("the Free filter dropped the fixture", OpenRouterModelFilter.free.includes(model))
            check("the model fixture lost its $0.00 price", model.priceLabel.contains("$0.00"))
        }

        let endpointData = """
            {"data":{"endpoints":[
              {"provider_name":"Slow","throughput_last_30m":{"p50":34.5}},
              {"provider_name":"Fast","throughput_last_30m":{"p50":102.3}},
              {"provider_name":"Unknown","throughput_last_30m":null}
            ]}}
            """.data(using: .utf8)
        let speed = endpointData.flatMap { try? OpenRouterCatalog.parseSpeed($0) }
        check("the endpoint fixture picked \(speed?.provider ?? "nothing"), expected Fast",
              speed?.provider == "Fast" && speed?.tokensPerSecond == 102.3)

        check("a content line did not decode",
              (try? OpenRouterLLMProvider.parseStreamLine(
                  "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}")) == "OK")
        check("a provider comment line decoded as content",
              (try? OpenRouterLLMProvider.parseStreamLine(": OPENROUTER PROCESSING")) == nil)
        check("the DONE line decoded as content",
              (try? OpenRouterLLMProvider.parseStreamLine("data: [DONE]")) == nil)
        do {
            _ = try OpenRouterLLMProvider.parseStreamLine(
                "data: {\"error\":{\"code\":429,\"message\":\"Rate limited\"}}"
            )
            failures.append("an error line did not throw")
        } catch OpenRouterError.http(let status, _) {
            check("an error line lost its 429", status == 429)
        } catch {
            failures.append("an error line threw a different error")
        }

        // P1-2: no image_url part is ever built when consent is off — the vision
        // gate, pinned without a network or a window. The contract reader is nil
        // (no TaskLocal set), so consent alone decides, exactly as in production.
        let visionImage = LLMImage(
            data: Data([0xFF, 0xD8]), mimeType: "image/jpeg",
            thumbnail: Data([0xFF, 0xD8]), pixelWidth: 2, pixelHeight: 1
        )
        check("vision consent off still built an image part",
              OpenRouterLLMProvider.imageParts([visionImage], consent: false).isEmpty)
        let consented = OpenRouterLLMProvider.imageParts([visionImage], consent: true)
        check("vision consent on did not build the data URL",
              consented.count == 1
                  && (consented[0]["image_url"] as? [String: String])?["url"]?
                      .hasPrefix("data:image/jpeg;base64,") == true)

        // P0-17 a. The request body pays the reasoning allowance on top of the visible
        // budget, and only when the policy says the model reasons.
        let userMessage = LLMChatMessage(role: .user, content: "Say OK.")
        let cappedData = try? OpenRouterLLMProvider.requestBody(
            model: "example/agent:free", messages: [userMessage],
            visibleMaxTokens: 112, stream: true,
            policy: .capped(allowance: OpenRouterReasoningPolicy.defaultAllowance)
        )
        if let cappedData,
           let body = try? JSONSerialization.jsonObject(with: cappedData) as? [String: Any] {
            let reasoning = body["reasoning"] as? [String: Any]
            check("a capped body lost its reasoning effort", reasoning?["effort"] as? String == "low")
            check("a capped body did not exclude the reasoning text", reasoning?["exclude"] as? Bool == true)
            check("a capped body asked for \(body["max_tokens"] ?? "no max_tokens"), expected 1136",
                  body["max_tokens"] as? Int == 1_136)
        } else {
            failures.append("a capped request body did not encode as JSON")
        }
        let offData = try? OpenRouterLLMProvider.requestBody(
            model: "example/agent:free", messages: [userMessage],
            visibleMaxTokens: 112, stream: true, policy: .off
        )
        if let offData,
           let body = try? JSONSerialization.jsonObject(with: offData) as? [String: Any] {
            check("a non-reasoning body carried a reasoning key", body["reasoning"] == nil)
            check("a non-reasoning body asked for \(body["max_tokens"] ?? "no max_tokens"), expected 112",
                  body["max_tokens"] as? Int == 112)
        } else {
            failures.append("a non-reasoning request body did not encode as JSON")
        }

        // P0-17 b. The stream decoder reads content, reasoning, finish_reason and usage.
        let reasoningLine = "data: {\"choices\":[{\"delta\":{\"reasoning\":\"Thinking…\"}}]}"
        check("a content line decoded to the wrong events",
              (try? OpenRouterLLMProvider.parseStreamEvents(
                  "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}")) == [.content("OK")])
        check("a reasoning delta was not counted exactly once",
              (try? OpenRouterLLMProvider.parseStreamEvents(reasoningLine)) == [.reasoning(characters: 9)])
        // The one line on disk from G turn O5: prompt 1,726 (512 cached), completion 112,
        // reasoning 105, finish_reason "length".
        let lengthLine = """
        data: {"choices":[{"delta":{},"finish_reason":"length"}],"usage":{"prompt_tokens":1726,"completion_tokens":112,"prompt_tokens_details":{"cached_tokens":512},"completion_tokens_details":{"reasoning_tokens":105}}}
        """
        let lengthEvents = (try? OpenRouterLLMProvider.parseStreamEvents(lengthLine)) ?? []
        let o5 = OpenRouterUsage(
            promptTokens: 1_726, cachedTokens: 512, completionTokens: 112, reasoningTokens: 105)
        check("the finish_reason was dropped from the stream", lengthEvents.contains(.finish("length")))
        check("the O5 usage numbers were dropped", lengthEvents.contains(.usage(o5)))
        check("the finish line decoded as \(lengthEvents.count) event(s), expected 2",
              lengthEvents.count == 2)

        // P0-17 c. An all-reasoning stream that ends at the limit retries once and then
        // reports the cut-off honestly — never silently, never as an invalid response.
        var thinkingOnly = Array(repeating: reasoningLine, count: 105)
        thinkingOnly.append(lengthLine)
        let thinking = drainProbe(thinkingOnly, retry: true)
        if let summary = thinking.readSummary {
            failures.append("an all-reasoning stream finished silently "
                + "(visible \(summary.visibleCharacters), finish \(summary.finishReason ?? "none"))")
        }
        switch thinking.readFailure as? OpenRouterError {
        case .some(.cutOff(let visibleText)):
            check("an all-reasoning cut-off claimed visible text", visibleText == false)
        case .some(let other):
            failures.append("an all-reasoning stream threw \(other), expected cutOff(false)")
        case .none:
            failures.append("an all-reasoning stream ended without a verdict")
        }
        check("an all-reasoning stream retried \(thinking.retryCalls) time(s), expected exactly 1",
              thinking.retryCalls == 1)

        // P0-17 d. A cut-off that already showed text keeps it and says so.
        let truncated = drainProbe([
            "data: {\"choices\":[{\"delta\":{\"content\":\"I have \"}}]}",
            lengthLine,
        ], retry: false)
        check("the visible text before a cut-off was not yielded",
              truncated.visibleText == "I have ")
        switch truncated.readFailure as? OpenRouterError {
        case .some(.cutOff(let visibleText)):
            check("a cut-off after visible text claimed no visible text", visibleText == true)
        case .some(let other):
            failures.append("a truncated answer threw \(other), expected cutOff(true)")
        case .none:
            failures.append("a truncated answer did not report the cut-off")
        }
        check("a cut-off after visible text retried \(truncated.retryCalls) time(s), expected 0",
              truncated.retryCalls == 0)

        for failure in failures { print("OPENROUTER_CONTRACT_WRONG: \(failure)") }
        return failures.isEmpty
    }
}
