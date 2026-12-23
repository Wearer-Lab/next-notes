import Foundation

extension RealtimeAgent {
    func runPlannedToolLoop(
        _ prompt: String, speech: AgentToolSpeechTracker?, voice: Bool, owner: Int, background: Bool,
        work: VoiceConversationWork?, manifest initialManifest: AgentCapabilityManifest,
        provider chosenProvider: any LLMProvider, allowFallback: Bool = true,
        completedDirectSteps: [CompletedDirectStep] = [], hasRecoveredReadSeed: Bool = false
    ) async -> PlannedTurnResult {
        // The turn's provider, mutable for the single in-turn fallback: a file that fails a
        // real load here re-resolves once to something that can run, and never reports the
        // load failure as the plan's answer.
        var provider = chosenProvider
        var fellBackOnce = false
        // The turn's one manifest. It changes in exactly one place: a call to an allowed tool
        // outside the schema widens the catalogue for the next round, so the model is not
        // asked the same question twice with the same omission. The runner owns the widened
        // value; the loop mirrors it into the prompt it is about to build.
        var manifest = initialManifest
        let clock = ContinuousClock()
        // P1-02 step 6: once per plan, the reader's real window and the persona depth.
        // `window` and `depth` are what P1-06's per-round budget and its final answer-only
        // round read; the cap itself is `AgentAnswerBudget`'s rule, never a literal.
        let window = await AgentAnswerBudget.readerContextTokens(for: provider)
        let depth = answerDepthForTesting ?? Settings.shared.agentResponsiveness
        let budget = budgetForTesting
            ?? ToolLoopBudget.forTurn(
                provider: provider.id, voice: voice, background: background || isVoiceWorker)
        // Charge model/read compute, not the time the person spends speaking or reviewing an
        // approval: `waitForVoiceInput` and a write's own `execute()` are outside every charge
        // below. A ceiling is not an attention budget, it is the plan's own clock — and the
        // runner holds it, so a round and a read cannot disagree about what the plan has spent.
        // P1-06 step 2: the cold-load allowance. The app's own model can be asked to answer
        // before its weights are resident, and a first token can be 11–25 s away — which the
        // round's own deadline would otherwise spend before the model has decided anything.
        // Only the first round gets it, and only when the model really is cold.
        let runtimeCold = provider.id == .appLLM && localModelProviderForTesting == nil
            ? !(await NotesModelRuntime.shared.isLoaded) : false
        let cold = coldForTesting ?? runtimeCold
        if cold { beginWork(title: Self.coldModelTitle) }
        var results: [String] = []
        // One depth for the whole plan: the visible cap of every round, the call cap and the
        // round backstop all read `depth` (which is the persona setting, or the self-test's
        // override of it). Reading the setting a second time here is how the roadmap's cases
        // ended up asserting a fast turn's arithmetic against a deep turn's numbers.
        let callCap = min(AgentToolLoop.defaultMaxCalls, depth.toolCallLimit)
        // P1-06 step 8 (H1 #18): rounds follow calls. `clampedMaxRounds` is 4 at fast and
        // balanced, and one rebuttal or one repair then ended "search, read, summarise" —
        // three tool rounds and the answer round it never got to — with nothing to show.
        // Time is bounded by the ceiling; this is only a backstop, and it is derived from the
        // *un-overridden* call cap so a self-test that raises the call cap to make rounds run
        // out still gets the answer round a person would have.
        let maxRounds = ToolLoopBudget.plannerMaxRounds(maxCalls: callCap)
        // The self-test override raises the *call* cap only, so a case can make rounds run
        // out before calls do. It is nil in production, where the cap is the setting's.
        let maxCalls = maxCallsForTesting ?? callCap
        if SelfTest.isRunning,
           (SelfTest.requested == "--selftest-c04-result-context"
            || SelfTest.requested == "--selftest-c04-final-result-context") {
            beforeMemoryGroundingForTesting?()
        }
        let memoryGrounding = NextMemory.shared.grounding(for: prompt)
        // P1-18, and the second of the two literals this replaced. `provider.contextTokens`
        // is the 32,768 ceiling for a llama reader, not the loaded model's window, so it was
        // the wrong number as well as a fixed one; `window` is the reader's real one.
        let plannerHistoryBudget = AgentHistoryBudget.characters(contextTokens: window)
        let conversation = AgentSession.shared.contextForCurrentTurn(
            maxCharacters: plannerHistoryBudget, scrubToolClaims: true,
            perMessageCharacters: AgentHistoryBudget.perMessageCap(budget: plannerHistoryBudget))
        // Beside P0-05's per-round `answer budget` line, and for the same reason: when a turn
        // answers from too little history, the number to read first is how much it was given.
        Log.agent.info("history budget · window=\(window, privacy: .public) chars=\(plannerHistoryBudget, privacy: .public) shown=\(conversation.count, privacy: .public)")
        var contextSections: [String] = []
        if !conversation.isEmpty {
            contextSections.append(Self.conversationSectionLabel + "\n" + conversation)
        }
        if !memoryGrounding.isEmpty {
            contextSections.append("Relevant local memory for names and labels:\n\(memoryGrounding)")
        }
        contextSections.append("Current user request:\n\(prompt)")

        var rounds = 0
        // One re-plan, and only one: a model that denies the same capability twice is
        // telling us something the correction cannot fix, and a loop here would cost the
        // user another prefill for nothing.
        var rebutted = false
        // P1-11's own budget, for the same reason and independently of the one above: one
        // claim correction, then the honest sentence rather than the text.
        var claimCorrected = false
        var continuedPromise = false
        var requirePromisedCall = false
        // P1-04: repairs and repeats are the two ways a turn costs itself another round, and
        // both are capped inside the runner. The cap is what makes the tolerant parser safe to
        // have: a model that keeps writing the same wrong call spends two rounds learning it,
        // not twenty.
        //
        // Everything per-*call* lives in `runner` from here on — the signature dedupe, the
        // provenance, the executor and the classified outcome — because Apple's `Tool.call`
        // body is a second caller of exactly those lines, and one rule with two callers is how
        // a write stops waiting for a person. The loop keeps the round, the results and every
        // sentence a person reads.
        let runner = ToolStepRunner(
            agent: self, owner: owner, work: work, provider: provider, manifest: manifest,
            budget: budget, ceilingRemaining: budget.ceiling, request: prompt,
            maxCalls: maxCalls, readerContextTokens: window,
            untrustedOutputs: AgentSession.shared.recentAssistantTexts())
        // An explicit fact or named built-in setup supplies its owned call already.
        // Produce it before asking a model to plan; the normal runner/card remains
        // the approval boundary. The existing runner still binds provenance, checks
        // effect validity, executes the guards and records only successful completions.
        if !hasRecoveredReadSeed, !prompt.hasPrefix(PendingAction.confirmedPrefix),
           work?.followUps.isEmpty ?? true,
           let call = AgentDirectIntent.memorySaveCall(prompt) ?? CatchUpTemplate.setupCall(prompt) {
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
                    results.append(carried(step.canonicalID, output))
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
        }
        // P1-05: which backend this turn's reader gets, decided once before the first round
        // from the provider the turn already resolved and the manifest it was given.
        // `--planner native|prompt` on the command line overrides it for one process, which is
        // how the live eval compares the two without touching a preference.
        var backendChoice = await PlannerBackends.make(for: provider, manifest: manifest)
        Log.agent.info(
            "tool plan backend · \(backendChoice.label, privacy: .public) model=\(provider.displayModelName, privacy: .public)")
        func confirmed(_ reply: String) -> String {
            let missing = runner.memoryConfirmations.filter { !reply.contains($0) }
            return missing.isEmpty ? reply : (missing + [reply]).joined(separator: " ")
        }
        // P1-10a step 1: every result enters the prompt through here, and it enters capped
        // for the reader this plan resolved. One append site, so a new result cannot forget
        // — the append that forgot it is what let a ten-page document end a turn as "The
        // text is longer than the model's context." A document-reading tool gets twice the
        // reader's cap, which is still a cap.
        func carried(_ toolID: String, _ output: String) -> String {
            AgentPrompts.toolResult(
                name: toolID,
                output: ToolResultBudget.cap(
                    output, readerContextTokens: window, toolID: toolID))
        }
        for step in completedDirectSteps {
            runner.seedCompletedDirectCall(step.tool, arguments: step.arguments, output: step.output,
                                           recoveredRead: hasRecoveredReadSeed && step.tool == "filesystem.read")
            results.append(carried(step.tool, step.output))
            AgentSession.shared.noteToolOutput(step.output)
        }
        // P0-5 printed "Did search_email, get_agenda (step 2/8). Timed out on
        // meeting.decisions. Remaining steps are unfinished." — four registry ids, a step
        // count and a sentence about the plan, read by a person who asked a question. The
        // live eval grades two of those as leaks. P1-10b replaces the whole sentence with
        // `.timedOut`: the verified result leads, and the timeout is one line under it.
        // `completed` and `inFlight` stay as arguments because the ids belong in the audit
        // log and the usage log — the trace below is one of the two places that keeps them.
        func incomplete(_ reason: String, completed: [String], inFlight: String?) -> String {
            plannerTraceForTesting?(.stopped(reason: "completed=\(completed.joined(separator: ",")) "
                + "inFlight=\(inFlight ?? "-") reason=\(reason)"))
            return confirmed(AgentReplyRenderer.render(
                .timedOut(lastVerified: runner.lastVerifiedResult), voice: voice))
        }
        // Every exit from the loop reports the same three facts, so "the plan used tools" is
        // a property of the result rather than of the branch a turn happened to leave by.
        func planned(_ reply: String) -> PlannedTurnResult {
            PlannedTurnResult(
                reply: reply, usedTools: !runner.completedToolIDs.isEmpty,
                calledToolIDs: runner.completedToolIDs)
        }
        func failed(_ reply: String) -> PlannedTurnResult {
            PlannedTurnResult(taskOutcome: .failed(reply), reply: reply,
                usedTools: !runner.completedToolIDs.isEmpty, calledToolIDs: runner.completedToolIDs)
        }
        // P1-04: an end that keeps what the plan already verified and says nothing about
        // steps. `incomplete(_:completed:inFlight:)` is the *timeout* sentence, and its
        // "Remaining steps are unfinished." trailer is what the live eval grades as a leak,
        // so a repair that ran out of budget cannot use it.
        func stopped(_ reason: String) -> String {
            plannerTraceForTesting?(.stopped(reason: reason))
            guard let lastVerifiedResult = runner.lastVerifiedResult else { return confirmed(reason) }
            return confirmed(ToolResultBudget.cap(lastVerifiedResult, to: 1_200)
                + "\n\n" + reason)
        }
        // P1-06 step 9 (H1 #18, #19). Why a plan ended without an answer of its own, so the
        // log line and the fallback can name it.
        enum FinalRoundReason: String {
            case roundsExhausted, callsExhausted, repeatedCall
            case needleFirst
            /// P1-24: the plan was about to answer without having read the account the person
            /// asked about, so the app ran the read and this round answers from it. Logged like
            /// the other three because "why did that take two rounds" is a question the log has
            /// to be able to answer.
            case accountRead
        }
        // The last prompt this plan sent, so the final round answers the request as it stands
        // and not as it stood before a correction.
        var lastGroundedPrompt = contextSections.joined(separator: "\n\n")
        // Both ordinary and answer-only rounds admit the same capped results through this
        // existing fitting policy. Keep the caller's exact grounded request string; only an
        // exact leading earlier-conversation section may be removed under measured pressure.
        // Reserve the visible floor, not the wanted budget: AgentAnswerBudget shrinks the
        // desired output to available room. This preserves narrow-window ordinary callers.
        let promptRoom = window - AgentAnswerBudget.floorTokens - AgentAnswerBudget.safetyTokens
        func fitPrompt(
            original: String, earlierConversation: String?, carriedResults: [String],
            system: String, promptProvider: any LLMProvider, suffix: String = ""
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
        // ONE model call with no tools: the plan's own results, answered in plain language. It
        // is the only thing standing between "ran out of rounds" and a person reading a
        // sentence about the plan instead of an answer, and it is deliberately not used for a
        // timeout — a plan cut off by a deadline has said its deadline out loud already.
        //
        // It never executes anything: the system prompt carries no catalogue and no tool-call
        // format, and anything the model still writes as a call is dropped by the parser and
        // its prose kept. It runs at most once per plan, and it is not charged to the
        // ceiling, because a plan that spent its whole allowance still owes the person a reply.
        func finalAnswerRound(reason: FinalRoundReason) async -> PlannedTurnResult {
            let finalSystem = Self.plannerSystem(
                manifest: runner.manifest, voice: voice, request: prompt, catalogue: false, contextTokens: window)
            let (finalUser, promptTokens) = await fitPrompt(
                original: lastGroundedPrompt,
                earlierConversation: contextSections.first { $0.hasPrefix(Self.conversationSectionLabel) },
                carriedResults: results, system: finalSystem, promptProvider: provider,
                suffix: "\n\nAnswer now from what you have; no tool calls.")
            guard promptTokens <= promptRoom else {
                speech?.cancel()
                plannerTraceForTesting?(.stopped(reason: "context overflow at "
                    + "\(promptTokens) tokens of \(window)"))
                return failed(confirmed(AgentReplyRenderer.render(
                    .contextOverflow(lastVerified: runner.lastVerifiedResult), voice: voice)))
            }
            let visible = AgentAnswerBudget.tokens(
                kind: .finalAnswer, contextTokens: window, promptTokens: promptTokens, depth: depth)
            Log.agent.info(
                """
                tool plan final round · reason=\(reason.rawValue, privacy: .public) \
                visible=\(visible) read=\(results.count, privacy: .public) \
                backend=\(backendChoice.label, privacy: .public)
                """)
            // Captured by value, like the round's: `provider` is mutable for the one
            // in-turn fallback and this closure is `@Sendable`.
            let finalProvider = provider
            // P1-06: this round is told to answer and carries no catalogue, so it is asked
            // through `complete(…)` and never through a grammar. A grammar over the manifest
            // would steer a round that has nothing it is allowed to run, and the
            // prompt-convention path is the right one for it either way.
            // P1-10b / J L8: the whole completion, not just its text. `finishedByLimit` is the
            // model's own word for "I spent my allowance" — Apple's estimate, llama's generated
            // count, an OpenAI-compatible server's `finish_reason == "length"`, OpenRouter's cut
            // — and a provider that cannot tell leaves it false. The final answer is the one
            // place it matters most: this is the sentence a person reads.
            // `withBoundedWait` is generic over the closure's own return type, so the `try?`
            // makes `T` an `LLMCompletion?` and the result an `LLMCompletion??`; the trailing
            // `?? nil` flattens it. The old line took `.text` off the optional and threw the
            // rest of the completion away, which is the only place `finishedByLimit` lived.
            let completion: LLMCompletion? = await withBoundedWait(budget.perRound, joinCancelledWork: requiresVoiceChildJoin) {
                () -> LLMCompletion? in
                try? await finalProvider.complete(
                    system: finalSystem, user: finalUser, maxTokens: visible)
            } ?? nil
            if let completion {
                plannerTraceForTesting?(.round(
                    index: rounds + 1, systemCharacters: finalSystem.count,
                    userCharacters: finalUser.count, maxTokens: visible,
                    raw: completion.text, seconds: completion.duration))
            }
            let cutOff = completion?.finishedByLimit == true
            // A model that emits a call anyway keeps its prose and loses the call.
            let prose = completion.map { AgentToolCallParser.parse($0.text, knownNames: []).prose } ?? ""
            guard !prose.isEmpty else {
                return failed(incomplete("I couldn’t finish the tool plan within the safe limit.",
                                  completed: runner.completedToolIDs, inFlight: nil))
            }
            // An answer-only pass must uphold the ordinary planner's claim rule too.
            // Needle's first read is not evidence that a write happened. Use the same
            // claim grammar and preserve the verified result, without another model pass.
            if !ToolClaimGuard.unsupported(
                ToolClaimGuard.claims(in: prose, roster: ToolClaimGuard.roster(for: runner.manifest)),
                completed: runner.completedToolIDs).isEmpty {
                speech?.cancel()
                return failed(stopped(ToolClaimGuard.honestReply))
            }
            // `confirmed` keeps the memory confirmations, which the call-cap exit used to drop.
            guard cutOff else { return planned(confirmed(prose)) }
            return planned(confirmed(AgentReplyRenderer.render(.cutShort(prose), voice: voice)))
        }
        // Benchmark only. Needle replaces the first planning round when it finds a call;
        // the call still crosses the same manifest, grounding and approval boundary as a
        // call written by the base model. A one-step result needs only an answer pass.
#if DEBUG || NEXTNOTES_SELFTEST
        if SelfTest.isRunning && ToolLoopLiveEval.needleFirstForTesting {
            let needleBegan = clock.now
            let firstCall = await ToolLoopLiveEval.needleFirstCall(
                request: prompt, manifest: manifest)
            runner.charge(needleBegan.duration(to: clock.now))
            if let firstCall {
                let step = await runner.execute(firstCall)
                guard isCurrent(owner) else { return failed("I stopped the tool plan.") }
                if let output = step.output {
                    results.append(carried(step.canonicalID, output))
                    AgentSession.shared.noteToolOutput(output)
                    speech?.recordVerifiedResult(toolID: step.canonicalID, output: output)
                }
                if runner.revisionIsCurrent() {
                    switch step.disposition {
                    case .completed:
                        if !ToolLoopLiveEval.needleNeedsContinuation(firstCall, request: prompt) {
                            return await finalAnswerRound(reason: .needleFirst)
                        }
                        // A compound request may need another tool using this result. Resume
                        // the ordinary planner with the verified output already in `results`.
                    case .repaired(let toolID, let note):
                        requirePromisedCall = requirePromisedCall || step.requiresNextCall
                        results.append(carried(toolID, note))
                    case .skipped:
                        break
                    case .answerNow(let reason):
                        return await finalAnswerRound(
                            reason: reason == .repeatedCall ? .repeatedCall : .callsExhausted)
                    case .outOfTime:
                        return failed(incomplete("I stopped the tool plan because it took too long.",
                                                 completed: runner.completedToolIDs,
                                                 inFlight: step.canonicalID))
                    case .endTurn(let end):
                        switch end {
                        case .notReady(let sentence), .stopped(let sentence):
                            return failed(confirmed(sentence))
                        case .denied(let sentence):
                            return failed(confirmed(AgentReplyRenderer.render(
                                .denied(sentence), voice: voice)))
                        case .infrastructure(let sentence):
                            return failed(confirmed(AgentReplyRenderer.render(
                                .infrastructure(sentence), voice: voice)))
                        }
                    }
                }
            }
        }
#endif
        // P1-06 step 10 (H1 #17): a correction starts the round clock over, and once every
        // ten seconds tops the ceiling back up to half of what the budget allows.
        // P1-05: Apple's session runs its own call loop, so the rounds below are not this
        // turn's path at all. One branch, and the turn's own renderings still apply: the
        // runner already did every call through the same executor, so `completedToolIDs`,
        // `lastVerifiedResult` and the memory confirmations are the loop's own values.
        if case .wholeTurn(let wholeTurn) = backendChoice {
            let nativeRevision = work?.revision ?? 0
            let currentRequest = work?.prompt ?? prompt
            runner.request = currentRequest
            runner.plannedVoiceApprovalRevision = work.map { _ in nativeRevision }
            runner.revisionIsCurrent = { [work] in (work?.revision ?? 0) == nativeRevision }
            contextSections[contextSections.count - 1] = "Current user request:\n" + currentRequest
            lastGroundedPrompt = contextSections.joined(separator: "\n\n")
            let wholeSystem = Self.plannerSystem(
                manifest: runner.manifest, voice: voice, request: currentRequest, contextTokens: window)
            runner.verifiedResultObserver = { [self] toolID, output in
                guard isCurrent(owner) else { return }
                results.append(carried(toolID, output))
                AgentSession.shared.noteToolOutput(output)
                speech?.recordVerifiedResult(toolID: toolID, output: output)
            }
            defer { runner.verifiedResultObserver = nil }
            let wholeUser = lastGroundedPrompt
            let wholeTokens = (try? await provider.countTokens(wholeSystem + "\n" + wholeUser))
                ?? (wholeSystem.count + wholeUser.count) / 4
            let wholeVisible = AgentAnswerBudget.tokens(
                kind: .finalAnswer, contextTokens: window, promptTokens: wholeTokens, depth: depth)
            Log.agent.info(
                "tool plan whole turn · backend=\(backendChoice.label, privacy: .public) tools=\(runner.manifest.selected.count, privacy: .public)")
            do {
                // `withBoundedWait` takes a non-throwing body, so the throw is carried out
                // and rethrown here: a whole turn that failed is handled below, and a
                // whole turn that timed out is the same plain sentence as any other.
                let nativeBegan = clock.now
                let executionTimeBefore = runner.executionUnionTime(at: nativeBegan)
                let whole = await withBoundedWait(budget.ceiling, joinCancelledWork: requiresVoiceChildJoin) { () -> Result<String, Error> in
                    do {
                        return .success(try await wholeTurn.runTurn(
                            system: wholeSystem, request: wholeUser, manifest: runner.manifest,
                            executor: runner, maxTokens: wholeVisible))
                    } catch {
                        return .failure(error)
                    }
                }
                let nativeEnded = clock.now
                let nonModelTime = runner.executionUnionTime(at: nativeEnded) - executionTimeBefore
                runner.charge(max(.zero, nativeBegan.duration(to: nativeEnded) - nonModelTime))
                guard isCurrent(owner) else { return failed("I stopped the tool plan.") }
                // A timed-out framework child can still unwind through its executor.
                // Never hand that same runner to a new plan while cancellation unwinds.
                guard let whole else {
                    speech?.cancel()
                    return failed(incomplete("I stopped the tool plan because it took too long.",
                                             completed: runner.completedToolIDs,
                                             inFlight: runner.currentToolID))
                }
                if nativeRevision != (work?.revision ?? 0) {
                    // The framework turn was planned against old words. Reuse this
                    // provider, runner and budget in the ordinary revised round loop.
                    backendChoice = .rounds(PromptConventionPlanner(provider: provider))
                } else {
                    let text: String
                    switch whole {
                    case .success(let answer):
                        text = answer
                    case .failure(let error):
                        throw error

                    }
                    return planned(confirmed(text))
                }
            } catch let error as PlannerRoundError {
                switch error {
                case .modelUnavailable:
                    speech?.cancel()
                    if allowFallback, !fellBackOnce,
                       let replacement = await fallbackProvider(for: prompt, voice: voice),
                       replacement.id != provider.id {
                        fellBackOnce = true
                        provider = replacement
                        runner.adopt(provider: replacement)
                        backendChoice = await PlannerBackends.make(
                            for: replacement, manifest: runner.manifest)
                        publishAnsweringModel(replacement)
                    } else {
                        publishAnsweringModel(nil)
                        return failed(confirmed(Self.noModelReply))
                    }
                case .cutOff:
                    speech?.cancel()
                    return failed(confirmed(
                        OpenRouterError.cutOff(visibleText: false).localizedDescription))
                case .contextOverflow:
                    speech?.cancel()
                    return failed(confirmed(AgentReplyRenderer.render(
                        .contextOverflow(lastVerified: runner.lastVerifiedResult), voice: voice)))
                case .failed(let message):
                    speech?.cancel()
                    return failed(confirmed(AgentReplyRenderer.render(
                        .modelFailed(message), voice: voice)))
                }
            } catch {
                speech?.cancel()
                return failed(confirmed(AgentReplyRenderer.render(
                    .modelFailed(error.localizedDescription), voice: voice)))
            }
        }
        var seenRevision = work?.revision ?? 0
        var lastRefill: ContinuousClock.Instant? = nil
        while rounds < maxRounds {
            if !isVoiceWorker { await waitForVoiceInput() }
            let revision = work?.revision ?? 0
            if revision != seenRevision {
                seenRevision = revision
                // One clock charges everything (P1-06), so a refill is charged to the runner
                // rather than to a second copy of the remaining budget.
                var remaining = runner.ceilingRemaining
                if ToolLoopBudget.refill(
                    ceilingRemaining: &remaining, budget: budget,
                    lastRefill: lastRefill, now: clock.now) {
                    // charge subtracts elapsed time; a refill is a negative charge.
                    runner.charge(runner.ceilingRemaining - remaining)
                    lastRefill = clock.now
                    Log.agent.info("tool plan ceiling refill · revision=\(revision, privacy: .public)")
                }
            }
            let currentRequest = work?.prompt ?? prompt
            let correlation = LatencyCorrelation(
                sessionID: voice ? AgentCaptureController.shared.sessionID : nil,
                workID: work?.id, revision: work?.revision)
            contextSections[contextSections.count - 1] = "Current user request:\n" + currentRequest
            let groundedPrompt = contextSections.joined(separator: "\n\n")
            lastGroundedPrompt = groundedPrompt
            // P1-06 step 6: the plan has its results now, so the pane says what it is about
            // to do rather than leaving the last tool's title standing.
            if rounds > 0 { beginWork(title: Self.composingTitle) }
            // Rebuilt per round rather than hoisted, so a widened catalogue reaches the next
            // round. The persona, memory and rules are unchanged by a widen, so the llama.cpp
            // prefix cache still holds for everything above the date line.
            manifest = runner.manifest
            runner.request = currentRequest
            runner.plannedVoiceApprovalRevision = work.map { _ in revision }
            runner.revisionIsCurrent = { [work] in
                guard let work else { return true }
                return work.revision == revision
            }
            let system = Self.plannerSystem(manifest: manifest, voice: voice, request: prompt, contextTokens: window)
            speech?.beginResponse()
            guard isCurrent(owner) else {
                plannerTraceForTesting?(.stopped(reason: "cancelled"))
                return failed("I stopped the tool plan.")
            }
            // P1-06 step 9: no calls left means the plan cannot do anything this round, so it
            // does not spend one asking. Decided here rather than only where a call is parsed,
            // because a wasted round costs a whole prefill and then discards the answer the
            // model was about to write.
            guard runner.canRunAnother else {
                return await finalAnswerRound(reason: .callsExhausted)
            }
            guard runner.ceilingRemaining > .zero else {
                return failed(incomplete("I stopped the tool plan because it took too long.",
                                         completed: runner.completedToolIDs,
                                         inFlight: runner.currentToolID))
            }
            // The manifest this round sends: a `let` for the round's closures, because
            // `manifest` is a `var` the next round's widen writes.
            let roundManifest = manifest
            // P1-05: the round's backend. Read per round rather than hoisted, because the one
            // in-turn fallback re-resolves the provider and a backend holds a copy of it — a
            // hoisted backend would keep asking a model the turn had already given up on.
            // A whole-turn planner was handled above and never reaches here.
            guard case .rounds(let roundBackend) = backendChoice else {
                return failed(confirmed(Self.noModelReply))
            }
            // P1-10a step 2: the prompt is measured, not assumed. `AgentAnswerBudget`
            // already shrinks the *visible* cap to the room left, which turns an oversized
            // prompt into a 64-token answer rather than a refusal — a refusal the person
            // reads as "The tool planner failed". So the prompt is fitted here, in a fixed
            // order, before the round is sent: the earlier conversation goes first (it is
            // the largest section and the least load-bearing), then older results fold to
            // their first line, then every result is cut to 400 characters. Three steps and
            // no more — a fourth idea would be a second policy for the same problem.
            // Captured by value: the stream closures are `@Sendable`, and `provider` is
            // mutable for the one fallback below. Bound before the fitter, which counts
            // against this round's reader.
            let currentProvider = provider
            let roundKind = AgentAnswerBudget.Kind.plannerRound(background: background)
            // Reserve the existing visible floor/headroom, then shrink the desired output
            // budget as before. The shared policy makes one count when the prompt fits.
            let (user, promptTokens) = await fitPrompt(
                original: groundedPrompt,
                earlierConversation: contextSections.first { $0.hasPrefix(Self.conversationSectionLabel) },
                carriedResults: results, system: system, promptProvider: currentProvider)
            if promptTokens > promptRoom {
                speech?.cancel()
                plannerTraceForTesting?(.stopped(reason: "context overflow at "
                    + "\(promptTokens) tokens of \(window)"))
                return failed(confirmed(AgentReplyRenderer.render(
                    .contextOverflow(lastVerified: runner.lastVerifiedResult), voice: voice)))
            }
            let spokenConfirmations = runner.memoryConfirmations.joined(separator: " ")
            // P1-06 step 3: this round's own deadline, never more than the ceiling has left.
            // The cold allowance rides on round zero only — it pays for weights, and there are
            // weights once.
            let roundLimit = budget.roundLimit(
                round: rounds, cold: cold, ceilingRemaining: runner.ceilingRemaining)
            let completionBegan = clock.now
            speech?.noteModel(currentProvider)
            let roundRecorder = ModelPassRecorder(
                feature: (background || isVoiceWorker) ? .agentWorker : .agentTyped,
                pass: "planner", provider: currentProvider, round: rounds + 1,
                ids: UsageCorrelation(
                    turnID: currentTurnID,
                    conversationID: (background || isVoiceWorker)
                        ? nil : AgentSession.shared.sessionID,
                    workID: work?.id, revision: work?.revision),
                requestedRole: .agent)
            var roundReason = "stop"
            defer { roundRecorder.finish(reason: roundReason) }
            // P1-02 step 6: the round's visible cap comes from the reader's real window and
            // the persona depth, counted against the prompt this round actually sends. The
            // literal 256 truncated tool calls mid-argument (H1 #3), and a planner round
            // that must hold a call plus its arguments is not a first-pass voice answer.
            let roundMaxTokens = AgentAnswerBudget.tokens(
                kind: roundKind, contextTokens: window, promptTokens: promptTokens, depth: depth)
            Log.agent.info(
                """
                answer budget · kind=\(roundKind.label, privacy: .public) \
                window=\(window) prompt=\(promptTokens) visible=\(roundMaxTokens)
                """
            )
            // P1-05: the round now comes from an `AgentPlannerBackend` rather than from
            // `provider.stream` directly, so the same round runs on a GBNF grammar, on
            // Apple's native tools, on an OpenAI-style `tools` array, or on the prompt
            // convention. `interactive` is the only difference between the two lanes, and it
            // is the voice frontend's own round.
            let callRequiredRound = requirePromisedCall
            let executingBackend: any AgentPlannerBackend
            if callRequiredRound, roundBackend.provider.enforcesGrammar {
                let grammar = LlamaGrammarPlanner.grammar(
                    for: roundManifest, maxTokens: roundMaxTokens, requireCall: true)
                guard grammar.structuralProblems().isEmpty else {
                    return failed("I couldn't carry out that next step.")
                }
                executingBackend = LlamaGrammarPlanner(provider: roundBackend.provider, grammar: grammar)
            } else {
                executingBackend = roundBackend
            }
            let completion: Result<PlannerRound, PlannerRoundError>? = await withBoundedWait(roundLimit, joinCancelledWork: requiresVoiceChildJoin) {
                do {
                    return .success(try await ModelPassRecorder.$current.withValue(roundRecorder) {
                        try await LatencyCorrelation.$current.withValue(correlation) {
                            try await executingBackend.round(
                                system: system, messages: [.init(role: .user, content: user)],
                                manifest: roundManifest, maxTokens: roundMaxTokens,
                                interactive: voice && !background
                            ) { assembled in
                                if !assembled.isEmpty { roundRecorder.noteFirstToken() }
                                guard let speech else { return }
                                // A memory write is said out loud: its confirmation leads the
                                // spoken answer, unless this response turns out to be a call.
                                let leading = assembled.trimmingCharacters(in: .whitespacesAndNewlines)
                                let prefix = spokenConfirmations.isEmpty || leading.isEmpty
                                    || leading.hasPrefix("<") || leading.hasPrefix("{")
                                    ? "" : spokenConfirmations + " "
                                let snapshot = prefix + assembled
                                if !AgentRefusalGuard.mayBeDenial(assembled),
                                   !ToolClaimGuard.mayBeClaim(assembled) {
                                    await speech.receive(snapshot)
                                }
                            }
                        }
                    })
                } catch let error as PlannerRoundError {
                    // A truncated plan keeps what it wrote, and a plan with nothing visible
                    // says why in its own words rather than as "The tool planner failed:".
                    return .failure(error)
                } catch {
                    return .failure(LlamaGrammarPlanner.roundError(from: error, visible: ""))
                }
            }
            runner.charge(completionBegan.duration(to: clock.now))
            roundRecorder.noteModelEnd()
            if !isVoiceWorker { await waitForVoiceInput() }
            guard isCurrent(owner) else {
                roundReason = "cancelled"
                plannerTraceForTesting?(.stopped(reason: "cancelled"))
                return failed("I stopped the tool plan.")
            }
            if revision != (work?.revision ?? 0) {
                roundReason = "cancelled"
                continue
            }
            rounds += 1
            guard let completion else {
                speech?.cancel()
                roundReason = "timeout"
                roundRecorder.fail(message: "The model took too long to answer.")
                return failed(incomplete("I stopped the tool plan because it took too long.",
                                         completed: runner.completedToolIDs,
                                         inFlight: runner.currentToolID))
            }
            let round: PlannerRound
            let replyWasCutOff: Bool
            switch completion {
            case .success(let produced):
                round = produced
                replyWasCutOff = produced.cutOff
            case .failure(.contextOverflow(let message)):
                // P1-10a step 3: a prompt that did not fit the reader is a plain sentence
                // about the size of the answer, not a planner failure and not a model
                // failure. It is checked before the in-turn fallback because a fallback
                // would try the same prompt again and be refused the same way.
                speech?.cancel()
                roundReason = "error"
                roundRecorder.fail(message: message)
                return failed(confirmed(AgentReplyRenderer.render(
                    .contextOverflow(lastVerified: runner.lastVerifiedResult), voice: voice)))
            case .failure(.modelUnavailable(let message)):
                speech?.cancel()
                roundReason = "error"
                roundRecorder.fail(message: message)
                roundRecorder.fellBack(.modelUnavailable)
                if allowFallback, !fellBackOnce,
                   let replacement = await fallbackProvider(for: prompt, voice: voice),
                   replacement.id != provider.id {
                    fellBackOnce = true
                    provider = replacement
                    runner.adopt(provider: replacement)
                    backendChoice = await PlannerBackends.make(
                        for: replacement, manifest: runner.manifest)
                    publishAnsweringModel(replacement)
                    continue
                }
                publishAnsweringModel(nil)
                return failed(confirmed(Self.noModelReply))
            case .failure(.failed(let message)):
                // P1-10b: the raw reason goes to the usage log above; a person gets the
                // one sentence, which names no provider, no id and no error text.
                speech?.cancel()
                roundReason = "error"
                roundRecorder.fail(message: message)
                return failed(confirmed(AgentReplyRenderer.render(
                    .modelFailed(message), voice: voice)))
            case .failure(.cutOff):
                // The model spent its whole answer thinking: that is not a planner
                // failure, and the cut-off's sentence is the whole reply.
                speech?.cancel()
                roundReason = "length"
                return failed(confirmed(OpenRouterError.cutOff(visibleText: false).localizedDescription))
            }
            // P1-04: the tolerant parser, given this turn's roster, is where a round's calls
            // are read — including on the native backends, because the grammar produces Hermes
            // JSON the same parser reads and there is one reader rather than two. A grammar or
            // native round's `malformed` is always empty; that is what the constraint buys,
            // and the repair legs below stay for a model that is not under one.
            let parsedCalls = round.calls
            requirePromisedCall = false
            plannerTraceForTesting?(.round(
                index: rounds, systemCharacters: system.count, userCharacters: user.count,
                maxTokens: roundMaxTokens, raw: round.raw,
                seconds: completionBegan.duration(to: clock.now).secondsValue))
            roundRecorder.proposed(parsedCalls.map {
                AgentToolRegistry.shared.tool(named: $0.name)?.id ?? $0.name
            })
            speech?.finish(hasToolCalls: !parsedCalls.isEmpty)
            if parsedCalls.isEmpty, !round.malformed.isEmpty {
                // The model reached for a tool and the call could not be read. The excerpt
                // goes to the model and to the log; the person is told nothing about it now,
                // because on the next round there is either a call or an answer.
                for malformed in round.malformed {
                    Log.agent.info("""
                        tool planner call unreadable: kind=\(malformed.kind.rawValue, privacy: .public) \
                        name=\(malformed.nameGuess ?? "-", privacy: .public) \
                        text=\(String(malformed.excerpt.prefix(200)), privacy: .public)
                        """)
                }
                guard runner.canRunAnother else {
                    return failed(stopped(
                        "I couldn't read that request, so I stopped there."))
                }
                var repairsSpent = 0
                results.append(contentsOf: round.malformed.map { malformed in
                    // A name the model wrote for a tool this turn does not have is a
                    // different repair from an unreadable one, and the useful one: the
                    // resolver says what does exist.
                    if let guess = malformed.nameGuess,
                       case .unknown(let suggestions) = ToolCallNameResolver.resolve(
                        guess, allowed: manifest.allowed) {
                        return carried(guess, ToolRepair(
                            kind: .unknownTool,
                            message: "There is no tool called \(guess).",
                            options: suggestions).modelText)
                    }
                    repairsSpent += 1
                    return carried("tool", ToolRepair(
                        kind: malformed.kind == .truncated ? .truncatedCall : .malformedCall,
                        message: (malformed.kind == .truncated
                            ? "Your last request was cut off: "
                            : "Your last request could not be read: ")
                            + malformed.excerpt
                            + " Send it again, complete, as one request."
                    ).modelText)
                })
                // The repair budget is the runner's, so a round that could not be read and a
                // call that could not be executed are charged the same way. One `execute` of a
                // call nothing can resolve is how the two stay one number.
                runner.chargeRepairs(repairsSpent)
                continue
            }
            if parsedCalls.isEmpty {
                let reply = round.text
                if callRequiredRound {
                    speech?.cancel()
                    return failed("I haven't done that yet.")
                }
                if reply.isEmpty, !runner.memoryConfirmations.isEmpty {
                    return planned(runner.memoryConfirmations.joined(separator: " "))
                }
                if replyWasCutOff {
                    // The typed header pass used to add this note, and P1-02 removed that
                    // pass — so the planner's own round is where it has to be added now
                    // (P0-17 f). Voice adds nothing: a spoken sentence interrupted mid-way
                    // is heard as one, which is the asymmetry that code always had.
                    return planned(reply.isEmpty
                        ? OpenRouterError.cutOff(visibleText: false).localizedDescription
                        : confirmed(reply) + (voice ? "" : "\n\n(The answer was cut off.)"))
                }
                // "I cannot open the 'next project' folder yet…" — 20:46:06Z, with both
                // file tools in this very roster. Hand the planner the contradiction and
                // let it try once more rather than speaking a refusal that is not true.
                // A requested, eligible file or calendar read supplies evidence before a capability
                // correction. Execution stays below the unsupported-action claim check.
                let pendingRead = AgentAccountRead.pendingRead(
                    reply: reply, selectedIntents: manifest.selectedIntents,
                    completedThisTurn: runner.completedToolIDs,
                    completedThisSession: AgentSession.shared.completedToolIDs,
                    toolIDFor: { intent in
                        AccountReadTools.toolID(for: intent, manifest: manifest, request: currentRequest)
                    },
                    request: currentRequest, now: SelfTest.fixtureClock ?? Date(), manifest: manifest)
                if pendingRead?.intent != .files, pendingRead?.intent != .calendar, !rebutted,
                   let note = AgentRefusalGuard.rebuttal(for: reply, manifest: manifest) {
                    rebutted = true
                    speech?.cancel()
                    results.append(ToolResultBudget.cap(note, to: 1_200))
                    AgentAuditLog.shared.record(kind: .reply, title: "Re-planned after a false refusal",
                                                detail: String(reply.prefix(120)))
                    continue
                }
                // P1-11 (G N5). "I ran the get_agenda tool. Your main calendar for today shows
                // no booked events." — four of nine Apple FM turns, typed, 2026-09-23. The
                // prompt already forbids inventing a result; this is what catches the model
                // that ignored it, and it costs one re-plan rather than the turn. A claim a
                // call in this turn backs is not a claim and falls through untouched.
                let unsupportedClaims = ToolClaimGuard.unsupported(
                    ToolClaimGuard.claims(
                        in: reply, roster: ToolClaimGuard.roster(for: manifest)),
                    completed: runner.completedToolIDs)
                // P1-14, measured and rejected. A third leg was written here beside this
                // one — a reply that answers as though something had been looked up when
                // nothing of that class ran ("I'll remember that", "Here are the action items
                // from your last meeting", "The frontmost app is currently [app name]", and
                // F03's "I'll email it to Marcus now" after a *file* search), with a re-plan
                // and the same honest sentence on the second strike. It detected every one of
                // them and it was a net loss, so it is not here:
                //
                // - It fixed **none** of Y01, Y02, K02 or K03. The re-plan note is a tool
                //   result, and this model answers prose after a re-plan whatever the note
                //   says — the same measurement as the read-miss repair, and the same answer.
                // - It replaced two **correct, grounded** answers with "I haven't checked
                //   that yet.": K01 after `meeting.decisions`, and A04 after
                //   `computer.active_app`. A turn that read the thing it is answering about
                //   must never be re-planned for saying so, and the check could not tell the
                //   difference reliably.
                // - It cost M04 outright: the note ("call the tool that can look it up now")
                //   turned a round that was about to call `draft_email` into a round that
                //   wrote the draft out instead.
                //
                // P1-11's guard below is the leg that measures. Widening *its* list to reach
                // these sentences would have redefined the live eval's `FABRICATED` verdict
                // class to catch a new case, which is the one thing a verdict bar may not do;
                // a second guard with its own grammar and its own budget was the alternative,
                // and it is the alternative that lost. What is left in place for these turns
                // is what was already true and is still true: a false claim of a *completed
                // tool call* is re-planned once and then replaced by the honest sentence.
                if !unsupportedClaims.isEmpty {
                    speech?.cancel()
                    AgentAuditLog.shared.record(
                        kind: .reply, title: "Re-planned after an unsupported tool claim",
                        detail: String(reply.prefix(120)))
                    if claimCorrected {
                        return planned(confirmed(AgentReplyRenderer.render(
                            .answer(ToolClaimGuard.honestReply), voice: voice)))
                    }
                    claimCorrected = true
                    results.append(ToolClaimGuard.replanNote)
                    continue
                }
                // P1-24. This is the only place in the plan that can be a *final* reply carrying
                // no call, so it is the only place a missing read can be repaired at all.
                //
                // The app runs the read; the model is not asked to. That is the whole difference
                // from the re-plan note P1-14 measured and deleted, and the comment above says
                // why that one lost: "the model answers prose after a re-plan whatever the note
                // says". A read is not a note. It runs through `ToolStepRunner`, so it is the
                // same executor, the same risk classes and the same approval policy as any other
                // call — and it is a read, so it runs by itself exactly where reads run by
                // themselves today.
                if let pending = pendingRead {
                    speech?.cancel()
                    let call = AgentToolCall(name: pending.toolID,
                                             arguments: pending.arguments,
                                             rationale: "read before answering", evidence: nil)
                    let step = await runner.execute(call)
                    guard isCurrent(owner) else { return failed("I stopped the tool plan.") }
                    if let usage = step.usage { roundRecorder.executed(usage) }
                    if let output = step.output {
                        AgentSession.shared.noteToolCompleted(pending.toolID)
                        AgentSession.shared.noteToolOutput(output)
                        results.append(carried(pending.toolID, output))
                    }
                    if revision != (work?.revision ?? 0) { continue }
                    if case .completed = step.disposition, step.output != nil {
                        beginWork(title: Self.composingTitle)
                        // This forced read completes only one step of a compound
                        // request. Keep its verified result in the same bounded
                        // planner so the remaining action can reach normal approval.
                        if ModelRoleStore.likelyMultiStep(currentRequest), (rounds < maxRounds),
                           runner.canRunAnother, runner.ceilingRemaining > .zero { continue }
                        return await finalAnswerRound(reason: .accountRead)
                    }
                    // The read did not complete. The honest sentence is the answer, and it is a
                    // *statement* so the pending action can carry it and "yes" can run the read.
                    AgentAuditLog.shared.record(
                        kind: .reply, title: "The read behind an answer did not complete",
                        detail: pending.toolID)
                    let sentence = AgentAccountRead.notReadYet(pending.intent)
                    armTypedPending(PendingAction.unreadOffer(
                        request: currentRequest, toolID: pending.toolID,
                        sessionID: AgentSession.shared.sessionID))
                    return failed(confirmed(sentence))
                }
                // P1-24 rule 3: "is this coming from my emails?" asked after an answer nothing
                // was read for. Answered from the record — one line — and then the read runs, so
                // the sentence and the evidence arrive together rather than one promising the
                // other. Exact signatures, because this is a gate that removes a model answer.
                if AgentAccountRead.asksProvenance(reply),
                   AgentSession.shared.completedToolIDs.isEmpty,
                   let intent = manifest.selectedIntents
                       .intersection(AgentAccountRead.classes).first,
                   let read = AgentAccountRead.defaultRead(for: intent, request: currentRequest) {
                    speech?.cancel()
                    let call = AgentToolCall(name: read.toolID, arguments: read.arguments,
                                             rationale: "provenance question", evidence: nil)
                    let step = await runner.execute(call)
                    guard isCurrent(owner) else { return failed("I stopped the tool plan.") }
                    if let usage = step.usage { roundRecorder.executed(usage) }
                    if let output = step.output {
                        AgentSession.shared.noteToolCompleted(read.toolID)
                        AgentSession.shared.noteToolOutput(output)
                        speech?.recordVerifiedResult(toolID: read.toolID, output: output)
                        results.append(carried(read.toolID, output))
                    }
                    if revision != (work?.revision ?? 0) { continue }
                    if case .completed = step.disposition, step.output != nil {
                        beginWork(title: Self.composingTitle)
                        return await finalAnswerRound(reason: .accountRead)
                    }
                }
                let subjectRepair = AgentToolLoop.draftSubjectRepair(
                    in: reply, request: currentRequest, manifest: manifest, repairsUsed: runner.repairs)
                // One future-action continuation inside the SAME calls, repair and
                // ceiling budgets. Completed class work stays untouched (P1-14).
                if !continuedPromise, rounds < maxRounds, runner.canRepair,
                   runner.callsUsed + runner.repairs + 1 < maxCalls,
                   runner.ceilingRemaining > .zero,
                   let intent = subjectRepair != nil ? AgentIntentClass.mail
                       : AgentToolLoop.promisedIntent(in: reply, manifest: manifest, request: currentRequest,
                           repairsUsed: runner.repairs,
                           acknowledgedReply: voice || background ? nil
                               : AgentSession.shared.recentAssistantTexts(limit: 1).last),
                   !AgentToolLoop.promiseIsCompleted(
                       intent: intent, reply: reply, request: currentRequest,
                       manifest: manifest, completedToolIDs: runner.completedToolIDs) {
                    continuedPromise = true
                    requirePromisedCall = true
                    runner.chargeRepairs(1)
                    speech?.cancel()
                    results.append(subjectRepair ?? ("You said: " + reply + "\nThat promised action has not run. "
                        + "Call a selected tool for that action now; do not answer with another promise. "
                        + "If a required address or id is missing, leave it missing; never invent it."))
                    continue
                }
                return reply.isEmpty ? failed("The tool plan did not produce an answer.") : planned(confirmed(reply))
            }

            for call in parsedCalls {
                if !isVoiceWorker { await waitForVoiceInput() }
                guard isCurrent(owner) else {
                    plannerTraceForTesting?(.stopped(reason: "cancelled"))
                    return failed("I stopped the tool plan.")
                }
                if revision != (work?.revision ?? 0) { break }
                // P1-05: one call is one call. The name the model wrote is resolved, checked
                // against the manifest, grounded against what the user said, executed through
                // `ToolStepRunner` — the only caller of `AgentToolExecutor.run` in the
                // planner — and classified. None of that is here, because Apple's
                // `Tool.call` body does the same work from inside the model framework and two
                // copies of the permission boundary is how a write stops waiting for a person.
                //
                // What is here is what the runner cannot do: speak. Every sentence a person
                // reads is rendered by the loop, from the runner's disposition.
                let step = await runner.execute(call)
                guard isCurrent(owner) else { return failed("I stopped the tool plan.") }
                if let usage = step.usage { roundRecorder.executed(usage) }
                if let output = step.output {
                    results.append(carried(step.canonicalID, output))
                    // P1-25: the raw result, not the capped one that goes to the model. The
                    // point of the store is "the person was shown this", and the cap is applied
                    // for the reader's window -- a document id near the end of a long listing
                    // would be cut before the model saw it and must not be un-grounded for that.
                    AgentSession.shared.noteToolOutput(output)
                    speech?.recordVerifiedResult(toolID: step.canonicalID, output: output)
                }
                // A legally completed operation keeps its evidence across correction.
                // Only the stale proposal's disposition is discarded before replanning.
                if revision != (work?.revision ?? 0) { break }
                switch step.disposition {
                case .completed:
                    // Only the missing draft subject sets this flag inside a call batch.
                    if step.canonicalID == "draft_email" { requirePromisedCall = false }
                    continue
                case .repaired(let toolID, let note):
                    requirePromisedCall = requirePromisedCall || step.requiresNextCall
                    results.append(carried(toolID, note))
                    continue
                case .skipped:
                    continue
                case .answerNow(let reason):
                    return await finalAnswerRound(
                        reason: reason == .repeatedCall ? .repeatedCall : .callsExhausted)
                case .outOfTime:
                    return failed(incomplete("I stopped the tool plan because it took too long.",
                                             completed: runner.completedToolIDs,
                                             inFlight: step.canonicalID))
                case .endTurn(let end):
                    switch end {
                    case .notReady(let sentence), .stopped(let sentence):
                        return failed(confirmed(sentence))
                    case .denied(let sentence):
                        return failed(confirmed(AgentReplyRenderer.render(
                            .denied(sentence), voice: voice)))
                    case .infrastructure(let sentence):
                        // P1-10b: the id leaves this sentence. The reason is already plain —
                        // the store's own — and the audit log is where the id belongs.
                        return failed(confirmed(AgentReplyRenderer.render(
                            .infrastructure(sentence), voice: voice)))
                    }
                }
            }
        }
        return await finalAnswerRound(reason: .roundsExhausted)
    }

}
