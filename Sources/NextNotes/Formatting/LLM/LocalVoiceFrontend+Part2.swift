import Foundation
import FoundationModels

extension FrontendResponder {
    func streamSplitDecisionBody(
        system: String,
        messages: [LLMChatMessage],
        maxTokens: Int,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        timing: GenerationTiming, schedulerJob: UUID?
    ) async throws -> Bool {
        guard let routePlan = LocalVoiceSplitResponse.routePlan(messages: messages) else {
            throw FrontendError.unavailable("split_route_missing_latest_user")
        }
        let stagedRoute = takeStagedSplitSession(.route, plan: routePlan, generation: timing.id)
        let routeSession = stagedRoute ?? LanguageModelSession(transcript: LocalVoicePrompt.transcript(for: routePlan))
        if timing.id == nextGenerationTimingID {
            VoiceLatencyTimeline.shared.note("route_staging", stagedRoute == nil ? "fresh" : "staged")
            VoiceLatencyTimeline.shared.note("answer_staging", "not_requested")
        }
        Self.emitTiming(timing, stagedRoute == nil ? "route_session_fresh" : "route_session_staged")
        if timing.id == nextGenerationTimingID {
            VoiceLatencyTimeline.shared.mark(.routeStarted)
        }
        let routeStream = routeSession.streamResponse(
            to: routePlan.latestUser,
            generating: LocalVoiceRoute.self,
            options: GenerationOptions(
                temperature: 0.2,
                maximumResponseTokens: LocalVoiceSplitResponse.routeMaximumResponseTokens
            )
        )
        // `collect()` drains the stream and materializes the non-partial
        // Generable value. Partial snapshots are intentionally never routed.
        let routeCollectStarted = ContinuousClock.now
        let routeResponse = try await routeStream.collect()
        Self.emitTiming(timing, "typed_route_collect_done", durationFrom: routeCollectStarted)
        try Task.checkCancellation()
        if timing.id == nextGenerationTimingID {
            VoiceLatencyTimeline.shared.mark(.routeDone)
        }
        let route = routeResponse.content
        // Log the decision boundary, not private conversation content. A live
        // routing failure must be distinguishable from an answer-stage failure.
        Log.agent.info("voice route · \(String(describing: route.intent), privacy: .public)")
        if AppRuntimeEnvironment.isSelfTestActive {
            print("VOICE_SPLIT_ROUTE intent=\(route.intent) task=\(route.taskNumber.map(String.init) ?? "none")")
        }

        let payload: FrontendDecisionPayload
        switch route.intent {
        case .describeCapabilities: payload = FrontendDecisionPayload(intent: "capabilities")
        case .startExternalTask:
            guard let value = FrontendToolContract.payload(.spawn, arguments: .init(objective: route.objective), acknowledgement: route.acknowledgement) else { throw FrontendError.typedDecisionIncomplete }
            payload = value
        case .reviseRunningTask:
            guard let number = route.taskNumber, number > 0 else { throw FrontendError.typedDecisionIncomplete }
            payload = FrontendDecisionPayload(intent: "revise", taskNumber: number, objective: route.objective)
        case .cancelRunningTask:
            guard let value = FrontendToolContract.payload(.cancel, arguments: .init(task: route.taskNumber)) else { throw FrontendError.typedDecisionIncomplete }
            payload = value
        case .checkTaskStatus:
            guard let value = FrontendToolContract.payload(.status, arguments: .init(task: route.taskNumber)) else { throw FrontendError.typedDecisionIncomplete }
            payload = value
        case .answerApproval:
            let change = route.approvalChange.isEmpty ? nil : route.approvalChange
            guard let value = FrontendToolContract.payload(.approval, arguments: .init(decision: route.approvalDecision, change: change)) else { throw FrontendError.typedDecisionIncomplete }
            payload = value
        case .notAddressedToMe: payload = FrontendDecisionPayload(intent: "not_addressed")
        case .answerQuestion: payload = FrontendDecisionPayload(intent: "answer")
        }
        switch route.intent {
        case .describeCapabilities, .startExternalTask, .reviseRunningTask, .cancelRunningTask, .checkTaskStatus, .answerApproval, .notAddressedToMe:
            if mayDeliver(timing) { continuation.yield(try payload.controlChunk()) }
            return true
        case .answerQuestion:
            try Task.checkCancellation()
            guard let answerPlan = LocalVoiceSplitResponse.answerPlan(
                system: system, messages: messages
            ) else {
                throw FrontendError.unavailable("split_answer_missing_latest_user")
            }
            if latencyAnswerProvider is LlamaLLMProvider, let schedulerJob {
                // Defensive for a caller retaining a legacy ticket: native answers
                // acquire their own existing context reservation and compute lane.
                await ComputeScheduler.shared.release(schedulerJob)
            }
            let stagedAnswer = latencyAnswerProvider is LlamaLLMProvider ? nil
                : takeStagedSplitSession(.answer, plan: answerPlan, generation: timing.id)
            let answerSession = latencyAnswerProvider is LlamaLLMProvider ? nil
                : (stagedAnswer ?? LanguageModelSession(transcript: LocalVoicePrompt.transcript(for: answerPlan)))
            let answerStaging = latencyAnswerProvider is LlamaLLMProvider ? "native"
                : stagedAnswer == nil ? "fresh" : "staged"
            if timing.id == nextGenerationTimingID {
                VoiceLatencyTimeline.shared.note("answer_staging", answerStaging)
            }
            Self.emitTiming(timing, "answer_session_" + answerStaging)
            return try await streamSplitAnswer(
                session: answerSession, plan: answerPlan,
                maxTokens: maxTokens,
                continuation: continuation, timing: timing
            )
        }
    }

    /// Stream only the answer-stage prose. The envelope is owned by this
    /// frontend, so an answer-stage model cannot request an effect.
    ///
    /// P0-20a: one `agent.voice`/`frontend-answer` row per answer pass.
    func streamSplitAnswer(
        session: LanguageModelSession?, plan: LocalVoicePrompt.Plan,
        maxTokens: Int,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        timing: GenerationTiming
    ) async throws -> Bool {
        let provider = latencyAnswerProvider ?? FoundationModelLLMProvider()
        let recorder = ModelPassRecorder(
            feature: .agentVoice, pass: "frontend-answer",
            provider: provider,
            ids: ModelPassRecorder.correlation ?? UsageCorrelation(),
            requestedRole: nil)
        do {
            let produced = try await streamSplitAnswerBody(
                session: session, plan: plan, provider: provider, maxTokens: maxTokens,
                continuation: continuation, timing: timing, recorder: recorder)
            recorder.finish(reason: "stop")
            return produced
        } catch {
            recorder.fail(error)
            recorder.finish(reason: error is CancellationError ? "cancelled" : "error")
            throw error
        }
    }

    func streamSplitAnswerBody(
        session: LanguageModelSession?, plan: LocalVoicePrompt.Plan,
        provider: any LLMProvider,
        maxTokens: Int,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        timing: GenerationTiming,
        recorder: ModelPassRecorder
    ) async throws -> Bool {
        var previous = ""
        var started = false
        func consume(_ current: String) throws {
            try Task.checkCancellation()
            guard current.hasPrefix(previous) else {
                throw FrontendError.revisedSnapshot
            }
            if current.contains("<decision>") || current.contains("</decision>") || current.contains("<status") || current.contains("<answer/>") || current.contains("<capabilities/>")
                || current.contains("<use_tools/>") || current.contains("<revise ")
                || current.contains("<cancel ") {
                throw FrontendError.splitAnswerProtocolViolation
            }
            if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !started {
                    recorder.noteFirstToken()
                    if mayDeliver(timing) { continuation.yield(try FrontendDecisionPayload(intent: "answer").controlChunk()) }
                    started = true
                    Self.emitTiming(timing, "first_answer_text")
                }
                let delta = String(current.dropFirst(previous.count))
                if !delta.isEmpty, mayDeliver(timing) { continuation.yield(delta) }
            }
            previous = current
        }
        if let local = provider as? LlamaLLMProvider {
            let messages = plan.history.map { LLMChatMessage(role: $0.role, content: $0.content) }
                + [LLMChatMessage(role: .user, content: plan.latestUser)]
            // The runtime's producer Task inherits this recorder at stream creation,
            // as in the existing tool loop. Consume text on this same actor afterwards.
            let response = await ModelPassRecorder.$current.withValue(recorder) {
                await local.streamInteractiveConversation(
                    system: plan.instructions, messages: messages, maxTokens: maxTokens)
            }
            var current = ""
            for try await delta in response {
                current += delta
                try consume(current)
            }
        } else {
            guard let session else { throw FrontendError.emptyResponse }
            let response = session.streamResponse(
                to: plan.latestUser,
                options: GenerationOptions(temperature: 0.2, maximumResponseTokens: maxTokens))
            for try await snapshot in response { try consume(snapshot.content) }
            guard started else { throw FrontendError.emptyResponse }
            recorder.report(
                promptTokens: max(1, plan.latestUser.count / 4),
                cachedTokens: nil,
                completionTokens: max(1, previous.count / 4),
                reasoningTokens: nil,
                finishReason: nil,
                estimated: true)
        }
        guard started else { throw FrontendError.emptyResponse }
        return true
    }

    /// Consume structured snapshots without exposing the model's partial object
    /// to the coordinator. Only an answer's monotonic speech field is streamed;
    /// controls are emitted once the final intent and required task number exist.
    func streamTypedResponse(
        session: LanguageModelSession,
        prompt: String,
        maxTokens: Int,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        timing: GenerationTiming
    ) async throws -> Bool {
        let response = session.streamResponse(
            to: prompt,
            generating: LocalVoiceDecision.self,
            options: GenerationOptions(
                temperature: 0.2,
                maximumResponseTokens: maxTokens
            )
        )
        var selectedIntent: LocalVoiceDecision.Intent?
        var latestTaskNumber: Int?
        var previousSpeech = ""
        var emittedSpeech = ""
        var reportedFirstAnswerText = false

        for try await snapshot in response {
            try Task.checkCancellation()
            let partial = snapshot.content
            if let intent = partial.intent {
                if let selectedIntent, selectedIntent != intent {
                    throw FrontendError.typedDecisionRevised
                }
                selectedIntent = intent
            }
            if let taskNumber = partial.taskNumber {
                latestTaskNumber = taskNumber
            }
            if let speech = partial.speech {
                guard speech.hasPrefix(previousSpeech) else {
                    throw FrontendError.typedDecisionRevised
                }
                previousSpeech = speech
                if selectedIntent == .answer, !speech.isEmpty {
                    if !reportedFirstAnswerText {
                        reportedFirstAnswerText = true
                        Self.emitTiming(timing, "first_answer_text")
                    }
                    if emittedSpeech.isEmpty {
                        if mayDeliver(timing) { continuation.yield("<answer/>") }
                    }
                    let delta = String(speech.dropFirst(emittedSpeech.count))
                    if !delta.isEmpty, mayDeliver(timing) { continuation.yield(delta) }
                    emittedSpeech = speech
                }
            }
        }

        guard let selectedIntent else { throw FrontendError.typedDecisionIncomplete }
        if AppRuntimeEnvironment.isSelfTestActive {
            print("VOICE_TYPED_DECISION intent=\(selectedIntent) task=\(latestTaskNumber.map(String.init) ?? "none") speech_chars=\(previousSpeech.count)")
        }
        switch selectedIntent {
        case .answer:
            guard !previousSpeech.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw FrontendError.typedDecisionIncomplete
            }
            return !emittedSpeech.isEmpty
        case .capabilities:
            if mayDeliver(timing) { continuation.yield("<capabilities/>") }
            return true
        case .newWork:
            if mayDeliver(timing) { continuation.yield("<use_tools/>") }
            return true
        case .revise:
            guard let taskNumber = latestTaskNumber, taskNumber > 0 else {
                throw FrontendError.typedDecisionIncomplete
            }
            if mayDeliver(timing) { continuation.yield("<revise id=\"\(taskNumber)\"/>") }
            return true
        case .cancel:
            guard let taskNumber = latestTaskNumber, taskNumber > 0 else {
                throw FrontendError.typedDecisionIncomplete
            }
            if mayDeliver(timing) { continuation.yield("<cancel id=\"\(taskNumber)\"/>") }
            return true
        }
    }

    /// False once a later turn has detached from this generation: the producer
    /// must stop delivering text, because the turn that owned it has moved on.
    func mayDeliver(_ timing: GenerationTiming) -> Bool {
        timing.id >= abandonedGeneration
    }

    func takeStagedSession() -> LanguageModelSession? {
        defer { stagedSession = nil }
        return stagedSession
    }

    static func controlEnvelopePrefix(_ text: String) -> String? {
        switch VoiceFrontendEnvelope.parse(text) {
        case .newWork, .revise, .cancel, .status:
            guard let end = text.range(of: "/>") else { return nil }
            return String(text[..<end.upperBound])
        default:
            return nil
        }
    }
}
