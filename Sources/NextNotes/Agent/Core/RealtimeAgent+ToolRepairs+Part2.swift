import Foundation

extension RealtimeAgent {
    /// Fits a planner or final-answer prompt within `promptRoom` by dropping earlier conversation
    /// first, folding older results next, and finally capping each carried result to 400 chars.
    func fitToolLoopPrompt(
        original: String,
        earlierConversation: String?,
        carriedResults: [String],
        system: String,
        promptProvider: any LLMProvider,
        window: Int,
        promptRoom: Int,
        suffix: String = ""
    ) async -> (user: String, tokens: Int) {
        var fitOriginal = original
        var fitResults = carriedResults
        func fittedPrompt() async -> (user: String, tokens: Int) {
            let message = AgentToolLoop.userMessage(
                original: fitOriginal, results: fitResults,
                readerContextTokens: window, foldOlderResults: false) + suffix
            let counted = (try? await promptProvider.countTokens(system + "\n" + message))
                ?? (system.count + message.count) / 4
            return (message, counted)
        }
        var (fittedUser, promptTokens) = await fittedPrompt()
        var droppedConversation = false, foldedResults = false, cappedResults = false
        while promptTokens > promptRoom {
            if !droppedConversation, let earlierConversation,
               fitOriginal.hasPrefix(earlierConversation + "\n\n") {
                fitOriginal.removeFirst((earlierConversation + "\n\n").count)
                droppedConversation = true
            } else if !foldedResults {
                fitResults = ToolResultBudget.fold(fitResults, keepFull: 1)
                foldedResults = true
            } else if !cappedResults {
                fitResults = fitResults.map { ToolResultBudget.cap($0, to: 400) }
                cappedResults = true
            } else {
                break
            }
            (fittedUser, promptTokens) = await fittedPrompt()
        }
        return (fittedUser, promptTokens)
    }

    /// Executes an explicit direct-intent call (memory save or catch-up setup) before asking a
    /// planner model, returning a terminal `PlannedTurnResult` when the turn completes on the same
    /// revision or `nil` when a mid-execution revision change requires continuing into the loop.
    func executeDirectIntentFastPath(
        call: AgentToolCall,
        manifest: AgentCapabilityManifest,
        owner: Int,
        voice: Bool,
        background: Bool,
        work: VoiceConversationWork?,
        clock: ContinuousClock,
        speech: AgentToolSpeechTracker?,
        runner: ToolStepRunner,
        results: inout [String],
        window: Int
    ) async -> PlannedTurnResult? {
        let failureReply = call.name == "schedule.create" ? "I couldn’t set up that catch-up." : "I couldn't save that memory."
        guard manifest.allowedIDs.contains(call.name) else {
            return PlannedTurnResult(taskOutcome: .failed(failureReply),
                                     reply: failureReply, usedTools: false, calledToolIDs: [])
        }
        if !isVoiceWorker { await waitForVoiceInput() }
        guard isCurrent(owner) else {
            return PlannedTurnResult(taskOutcome: .failed("I stopped that."), reply: "I stopped that.", usedTools: false, calledToolIDs: [])
        }
        speech?.cancel()
        let began = clock.now
        let saveRevision = work?.revision ?? 0
        let step = await runner.execute(call)
        UsageLog.shared.record(UsageRecord(
            id: UUID(), ts: Date(),
            feature: ((background || isVoiceWorker) ? UsageFeature.agentWorker : .agentTyped).rawValue,
            pass: call.name == "schedule.create" ? "explicit-catch-up-setup" : "explicit-memory-save", provider: UsageProvider.rules.rawValue,
            modelID: "direct-intent", locality: "local",
            totalMs: max(0, ModelPassRecorder.milliseconds(began.duration(to: clock.now))
                            - (step.usage?.ms ?? 0)),
            finishReason: runner.completedToolIDs.isEmpty ? "error" : "stop",
            toolsProposed: [call.name], toolsExecuted: step.usage.map { [$0] },
            turnID: currentTurnID, conversationID: AgentSession.shared.sessionID,
            workID: work?.id, revision: work?.revision))
        guard isCurrent(owner) else {
            return PlannedTurnResult(taskOutcome: .failed("I stopped that."), reply: "I stopped that.", usedTools: false, calledToolIDs: [])
        }
        if let output = step.output {
            AgentSession.shared.noteToolOutput(output)
            speech?.recordVerifiedResult(toolID: step.canonicalID, output: output)
            if saveRevision != (work?.revision ?? 0) {
                results.append(AgentPrompts.toolResult(
                    name: step.canonicalID,
                    output: ToolResultBudget.cap(output, readerContextTokens: window, toolID: step.canonicalID)))
            }
        }
        if saveRevision == (work?.revision ?? 0) {
            let reply: String
            switch step.disposition {
            case .completed(let output):
                reply = output
            case .endTurn(let end):
                switch end {
                case .notReady(let sentence), .stopped(let sentence): reply = sentence
                case .denied(let sentence): reply = AgentReplyRenderer.render(.denied(sentence), voice: voice)
                case .infrastructure(let sentence):
                    reply = AgentReplyRenderer.render(.infrastructure(sentence), voice: voice)
                }
            case .repaired, .skipped, .answerNow, .outOfTime:
                // No model rewrite/retry of a rejected fact, and no success acknowledgment.
                reply = failureReply
            }
            let taskOutcome: AgentTaskOutcome?
            if case .completed = step.disposition { taskOutcome = nil } else { taskOutcome = .failed(reply) }
            return PlannedTurnResult(taskOutcome: taskOutcome, reply: reply,
                usedTools: !runner.completedToolIDs.isEmpty, calledToolIDs: runner.completedToolIDs)
        }
        return nil
    }

    /// Logs unreadable tool calls and returns capped repair entries plus the repair budget spent.
    static func buildMalformedCallRepairs(
        _ malformedCalls: [MalformedToolCall],
        manifest: AgentCapabilityManifest,
        window: Int
    ) -> (entries: [String], repairsSpent: Int) {
        for malformed in malformedCalls {
            Log.agent.info("""
                tool planner call unreadable: kind=\(malformed.kind.rawValue, privacy: .public) \
                name=\(malformed.nameGuess ?? "-", privacy: .public) \
                text=\(String(malformed.excerpt.prefix(200)), privacy: .public)
                """)
        }
        var repairsSpent = 0
        let entries = malformedCalls.map { malformed -> String in
            if let guess = malformed.nameGuess,
               case .unknown(let suggestions) = ToolCallNameResolver.resolve(
                guess, allowed: manifest.allowed) {
                let text = ToolRepair(
                    kind: .unknownTool,
                    message: "There is no tool called \(guess).",
                    options: suggestions).modelText
                return AgentPrompts.toolResult(
                    name: guess,
                    output: ToolResultBudget.cap(text, readerContextTokens: window, toolID: guess))
            }
            repairsSpent += 1
            let text = ToolRepair(
                kind: malformed.kind == .truncated ? .truncatedCall : .malformedCall,
                message: (malformed.kind == .truncated
                    ? "Your last request was cut off: "
                    : "Your last request could not be read: ")
                    + malformed.excerpt
                    + " Send it again, complete, as one request."
            ).modelText
            return AgentPrompts.toolResult(
                name: "tool",
                output: ToolResultBudget.cap(text, readerContextTokens: window, toolID: "tool"))
        }
        return (entries, repairsSpent)
    }
}
