#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import NextNotesCore

/// `--selftest-toolloop-live` (P1-01): the one number that says whether the Agent got
/// better at using tools.
///
/// Thirty canonical requests go through the real `RealtimeAgent.handle(_, source: .text)`
/// on the model the Agent role resolves to, with every tool answered by a fixture — nothing
/// is sent, nothing personal is read, and no approval card appears. Each case gets one
/// verdict; the score is the Phase 1 metric, and `--quick` (the fixed 10-case subset) is the
/// per-task gate.
///
/// It reads the owner's saved Agent-role choice without moving any key. Under the harness
/// `.shared` reads an empty isolated suite, so the stored `modelRoles.agent` token is read
/// directly and read-only — the same read the two allow-listed flags perform — and the
/// resolved file is adopted explicitly through the runtime, because the harness otherwise
/// keeps the built-in spec.
@MainActor
enum ToolLoopLiveEval {
    /// Enabled only by this self-test. The production Agent never asks Needle to plan a turn.
    static var needleFirstForTesting = false
    static var needleTurnsForTesting = 0
    static var needleCallsForTesting = 0
    static var needleErrorsForTesting = 0
    static var needleResponseForTesting: ((String, [FunctionCallTool]) async throws -> NeedleResponse)?

    struct ResolvedModel {
        let provider: any LLMProvider
        let label: String
        let roleChoice: String
        let isFallback: Bool
        var artifact: InstalledLocalModel? = nil
    }

    struct Options {
        var model: String?
        var samplerArm: String?
        var fixtureNow: String?
        var contextTokens: Int?
        var only: [String]?
        var report: String?
        var passAt: Int?
        var turnLimit: Duration = .seconds(150)
        var allowCloud = false
        var quick = false
        var needleFirst = false
    }

    struct TurnTiming: Codable, Sendable {
        let turn: Int
        let firstVerifiedResultSeconds: Double?
        /// Completion of the first reply, not first-token or audible latency.
        let answerSeconds: Double
    }

    struct NeedleAttempt: Codable, Sendable {
        let seconds: Double
        let proposedTool: String?
        let acceptedTool: String?
        let confidence: Double?
        let outcome: String
    }
    static var needleAttemptsForTesting: [NeedleAttempt] = []

    struct CaseResult {
        let evalCase: LiveEvalCase
        let verdict: LiveEvalVerdict
        let seconds: Double
        let replies: [String]
        let calls: [LiveEvalLoggedCall]
        let trace: [PlannerTraceEvent]
        let usage: [UsageRecord]
        let infrastructureError: String?
        let timing: [TurnTiming]
        let needle: [NeedleAttempt]
        let process: ProcessSnapshot
    }

    // MARK: - Entry

    private static func clockFailure(options: Options, clockRequested: Bool) -> String? {
        if clockRequested, options.fixtureNow.flatMap(SelfTest.parseFixtureClock) == nil {
            return "--fixture-now requires an ISO8601 date and time"
        }
        if options.fixtureNow != nil, options.model == nil || options.model == "agent" {
            return "a pinned fixture clock requires an explicit --model"
        }
        return nil
    }

    private static func samplerFailure(options: Options, arguments: [String]) -> String? {
        let indices = arguments.indices.filter { arguments[$0] == "--sampler-arm" }
        guard !indices.isEmpty else { return nil }
        guard indices.count == 1, let index = indices.first, index + 1 < arguments.count,
              ["baseline", "minicpm-vendor"].contains(arguments[index + 1]),
              options.samplerArm == arguments[index + 1] else {
            return "--sampler-arm requires one baseline or minicpm-vendor value"
        }
        guard let model = options.model, !model.isEmpty, !model.hasPrefix("--"),
              model != "agent", model != "apple",
              !model.hasPrefix("openrouter:") else {
            return "--sampler-arm requires an explicit local GGUF --model"
        }
        return nil
    }

    static func runSelfTest() async -> Bool {
        let options = parseOptions()
        if let failure = samplerFailure(options: options, arguments: CommandLine.arguments) {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: \(failure)")
            return false
        }
        if let failure = clockFailure(
            options: options, clockRequested: CommandLine.arguments.contains("--fixture-now")) {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: \(failure)")
            return false
        }
        if options.quick, options.only != nil {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: --quick and --only are exclusive")
            return false
        }
        if let unknown = options.only?.first(where: { LiveEvalCases.caseWithID(id: $0) == nil }) {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: unknown case \(unknown)")
            return false
        }
        let selected = selectCases(options)
        // A substituted provider diagnoses clock propagation through the same case runner.
        // It cannot be used to qualify a model or run the quick/full quality gates.
        if options.model == "scripted-clock",
           SelfTest.fixtureClock == nil || options.needleFirst || options.quick
            || options.only != ["C01", "C04"] {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: scripted-clock requires --only C01,C04 and --fixture-now")
            return false
        }
        guard !selected.isEmpty else {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: no cases selected")
            return false
        }
        if let pin = options.fixtureNow {
            SelfTest.diagnostic("TOOLLOOP_LIVE_CLOCK: \(pin) timezone=\(TimeZone.current.identifier)")
        }
        if options.needleFirst && !NeedleModels.isDownloaded {
            SelfTest.diagnostic("TOOLLOOP_LIVE_ABSENT: Needle 3 is not installed")
            return false
        }
        needleTurnsForTesting = 0
        needleCallsForTesting = 0
        needleErrorsForTesting = 0
        guard let resolved = await resolveModel(
            argument: options.model, allowCloud: options.allowCloud,
            contextTokens: options.contextTokens
        ) else {
            let role = agentRoleChoice().token
            SelfTest.diagnostic(
                "TOOLLOOP_LIVE_ABSENT: no answerable model for the Agent role (role: \(role))")
            return false
        }

        SelfTest.diagnostic(
            "TOOLLOOP_LIVE_MODEL: \(resolved.provider.id.rawValue) "
                + "\"\(resolved.provider.displayModelName)\" ctx=\(resolved.provider.contextTokens) "
                + "role=\(resolved.roleChoice)\(resolved.isFallback ? " FALLBACK" : "")")
        // N02 asks the reply to name the model that is running; the grader can only check
        // that against the model this run actually resolved.
        LiveEvalGrader.modelName = resolved.provider.displayModelName

        // The run must not touch the owner's stores. Capture first; compare after.
        let before = StoreSnapshot.capture()

        do {
            if resolved.provider.id == .appLLM {
                try await NotesModelRuntime.shared.prepareForConversation()
            }
            if let arm = options.samplerArm {
                let sampling = NotesModelRuntime.samplerParametersForProcess(
                    arguments: CommandLine.arguments, requested: SelfTest.requested)
                let family = await NotesModelRuntime.shared.family
                guard resolved.provider.id == .appLLM, resolved.artifact != nil, !resolved.isFallback,
                      sampling.arm == arm,
                      arm != "minicpm-vendor" || family == .minicpm5 else {
                    SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: requested sampler arm is unavailable for this model")
                    return false
                }
                SelfTest.diagnostic("TOOLLOOP_LIVE_SAMPLER: " + sampling.receipt)
            }
            _ = try await resolved.provider.complete(
                system: "Reply with the single word OK.", user: "Ready?", maxTokens: 4)
        } catch {
            SelfTest.diagnostic(
                "TOOLLOOP_LIVE_FAILED: \(resolved.label) did not answer a warm-up "
                    + "(\(error.localizedDescription))")
            return false
        }

        let began = ContinuousClock.now
        let results = await runCases(
            selected, options: options, fixtures: LiveEvalFixtures(), provider: resolved.provider)
        let clockFailures = options.model == "scripted-clock"
            ? LiveEvalClockProvider.checkDefaults() : []
        for failure in clockFailures { SelfTest.diagnostic("TOOLLOOP_LIVE_CLOCK_FAILED: " + failure) }
        let elapsed = began.duration(to: .now).secondsValue

        // P1-27: the score counts the thirty and only the thirty. The owner-log set is
        // reported beside it, and the gate that reads it is the Phase 1 exit — so a red owner
        // case is a fact this run records rather than a verdict it withholds.
        let scored = results.filter { $0.evalCase.scored }
        let passed = scored.filter { $0.verdict.isPass }.count
        let owner = LiveEvalCases.ownerLogSubset(of: results.map {
            ($0.evalCase.id, $0.verdict.isPass)
        })
        let baseBar = options.passAt ?? 25
        // The bar scales with the *scored* cases, not the selected ones: appending the owner
        // set to a full run must not move a threshold, and a run that selected owner cases
        // only has no score to gate on at all.
        let bar: Int
        if scored.isEmpty {
            bar = 0
        } else if options.quick || options.only != nil {
            bar = Int(ceil(Double(baseBar) * Double(scored.count) / 30.0))
        } else {
            bar = baseBar
        }
        let tag = options.quick ? " (quick)" : ""
        let interrupted = (options.needleFirst && needleErrorsForTesting > 0
            ? "Needle failed on \(needleErrorsForTesting) turn(s)" : nil)
            ?? results.last?.infrastructureError ??
            (results.last?.verdict == .timeout ? "a model turn exceeded the time limit" : nil)
        if options.needleFirst {
            SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE turns=\(needleTurnsForTesting) "
                + "calls=\(needleCallsForTesting) errors=\(needleErrorsForTesting)")
        }

        printClassTally(results)
        if interrupted == nil {
            SelfTest.diagnostic("TOOLLOOP_LIVE_SCORE \(passed)/\(scored.count)\(tag)")
        } else {
            SelfTest.diagnostic("TOOLLOOP_LIVE_PARTIAL \(passed)/\(scored.count)\(tag)")
        }
        if owner.isEmpty == false && interrupted == nil {
            let ownerPassed = owner.filter(\.isPass).count
            SelfTest.diagnostic("TOOLLOOP_LIVE_OWNER \(ownerPassed)/\(owner.count)")
        }
        guard let reportPath = writeReport(
            results: results, model: resolved, bar: bar, options: options, elapsed: elapsed,
            interrupted: interrupted
        ) else { return false }
        SelfTest.diagnostic("TOOLLOOP_LIVE_REPORT \(reportPath)")
        SelfTest.diagnostic("TOOLLOOP_LIVE_ELAPSED \(String(format: "%.1f", elapsed))")

        if let change = StoreSnapshot.firstDifference(before, StoreSnapshot.capture()) {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: the run changed \(change)")
            return false
        }
        if let interrupted {
            SelfTest.diagnostic("TOOLLOOP_LIVE_INCOMPLETE: \(interrupted); "
                + "\(results.count)/\(selected.count) cases attempted")
            return false
        }
        guard scored.isEmpty == false else {
            // `--only O07` is a diagnostic, not a gate. Saying so in words beats printing
            // `TOOLLOOP_LIVE_OK: 0/0`, which reads like a score of nothing against everything.
            SelfTest.diagnostic(
                "TOOLLOOP_LIVE_OK: no scored case in this selection — the "
                    + "TOOLLOOP_LIVE_OWNER line above is the result")
            return true
        }
        if !clockFailures.isEmpty {
            SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: scripted clock defaults failed (\(clockFailures.count))")
            return false
        }
        if passed >= bar {
            SelfTest.diagnostic(
                "TOOLLOOP_LIVE_OK: \(passed)/\(scored.count)\(tag) on \(resolved.label)")
            return true
        }
        SelfTest.diagnostic(
            "TOOLLOOP_LIVE_FAILED: \(passed)/\(scored.count)\(tag) on \(resolved.label) — "
                + "below the pass bar \(bar)")
        return false
    }

    // MARK: - Options and cases

    private static func parseOptions() -> Options {
        var options = Options()
        options.model = SelfTest.value(after: "--model")
        options.samplerArm = SelfTest.value(after: "--sampler-arm")
        options.fixtureNow = SelfTest.value(after: "--fixture-now")
        options.contextTokens = SelfTest.value(after: "--context-tokens")
            .flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
        if let only = SelfTest.value(after: "--only") {
            options.only = only.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        options.report = SelfTest.value(after: "--report")
        options.passAt = SelfTest.value(after: "--pass-at").flatMap(Int.init)
        if let seconds = SelfTest.value(after: "--turn-limit").flatMap(Double.init), seconds > 0 {
            options.turnLimit = .seconds(seconds)
        }
        options.allowCloud = CommandLine.arguments.contains("--allow-cloud")
        options.quick = CommandLine.arguments.contains("--quick")
        options.needleFirst = CommandLine.arguments.contains("--needle-first")
        return options
    }

    private static func selectCases(_ options: Options) -> [LiveEvalCase] {
        if options.quick {
            return LiveEvalCases.quickIDs.compactMap { LiveEvalCases.caseWithID(id: $0) }
        }
        if let only = options.only {
            return only.compactMap { LiveEvalCases.caseWithID(id: $0) }
        }
        // Everything, P1-27: the thirty that are scored and the owner's ten that are only
        // reported. `--quick` is still the fixed scored subset, so the per-task gate costs
        // what it cost before the owner set existed.
        return LiveEvalCases.all
    }

    /// Benchmark only: Needle proposes one first step from the Agent's existing manifest.
    /// The planner passes it directly to `ToolStepRunner`, the one executor seam.
    static func needleFirstCall(
        request: String, manifest: AgentCapabilityManifest
    ) async -> AgentToolCall? {
        guard needleFirstForTesting, SelfTest.isRunning else { return nil }
        guard !manifest.selectedIntents.isEmpty else { return nil }
        needleTurnsForTesting += 1
        // Keep the manifest's matched intent classes intact. If they do not fit Needle's
        // window, leave the first step to the ordinary planner rather than split a class.
        let matched = manifest.selected.filter { manifest.selectedIntents.contains($0.intent) }
        guard !matched.isEmpty, matched.count <= FunctionCallCatalogue.maxTools else {
            needleAttemptsForTesting.append(NeedleAttempt(seconds: 0, proposedTool: nil,
                acceptedTool: nil, confidence: nil, outcome: "class-does-not-fit"))
            SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_TURN none: matched tool class does not fit")
            return nil
        }
        let shortlist = matched
        SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_TOOLS "
            + shortlist.map(\.id).joined(separator: ","))
        let tools = needleTools(shortlist)
        let started = ContinuousClock.now
        var proposed: String?
        var accepted: String?
        var confidence: Double?
        var outcome = "error"
        defer {
            let seconds = started.duration(to: .now).secondsValue
            needleAttemptsForTesting.append(NeedleAttempt(seconds: seconds, proposedTool: proposed,
                acceptedTool: accepted, confidence: confidence, outcome: outcome))
            // A diagnostic Needle pass uses the existing isolated usage sink, correlated
            // with its actual Agent turn. No prompt, reasoning or argument is persisted.
            UsageLog.shared.record(UsageRecord(
                id: UUID(), ts: Date(), feature: UsageFeature.agentTyped.rawValue,
                pass: "needle-first", provider: UsageProvider.needle.rawValue,
                modelID: "needle3", locality: "local", totalMs: Int(seconds * 1_000),
                finishReason: outcome == "error" ? "error" : "stop",
                toolsProposed: proposed.flatMap { id in
                    shortlist.contains(where: { $0.id == id }) ? [id] : nil },
                counts: ["accepted": accepted == nil ? 0 : 1],
                turnID: RealtimeAgent.shared.currentTurnID,
                conversationID: AgentSession.shared.sessionID))
        }
        do {
            let response: NeedleResponse
            if let override = needleResponseForTesting {
                response = try await override(request, tools)
            } else {
                response = try await NeedleRunner.shared.run(input: request, tools: tools, facts: [])
            }
            let seconds = started.duration(to: .now).secondsValue
            proposed = response.functionCalls.first?.name
            confidence = response.confidence
            if response.success == false {
                needleErrorsForTesting += 1
                SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_ERROR "
                    + (response.errorCode ?? response.error ?? "engine failed"))
                return nil
            }
            guard let call = validatedNeedleCall(response, request: request, shortlist: shortlist) else {
                outcome = response.validation?.negation == true ? "negated" :
                    (proposed == nil || proposed == FunctionCallRelevance.abstentionToolID
                        ? "abstained" : "rejected")
                SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_TURN none \(String(format: "%.3f", seconds))s")
                return nil
            }
            needleCallsForTesting += 1
            accepted = call.name
            outcome = "accepted"
            SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_TURN \(call.name) "
                + "confidence=\(String(format: "%.3f", response.confidence ?? 0)) "
                + "\(String(format: "%.3f", seconds))s")
            return call
        } catch {
            needleErrorsForTesting += 1
            SelfTest.diagnostic("TOOLLOOP_LIVE_NEEDLE_ERROR \(error.localizedDescription)")
            return nil
        }
    }

    /// Separate from the passive meeting watcher's catalogue: this seam is pinned by
    /// the production-loop regression test without running either model.
    static func needleTools(_ shortlist: [AgentCapabilityManifest.Entry]) -> [FunctionCallTool] {
        let tools = shortlist.map { entry in
            FunctionCallTool(
                id: entry.id, description: entry.modelDescription,
                parameters: entry.parameters.map { parameter in
                    FunctionCallTool.Parameter(name: parameter.name, description: parameter.description,
                                               isRequired: parameter.isRequired)
                })
        }
        return tools + [FunctionCallTool(
            id: FunctionCallRelevance.abstentionToolID,
            description: "No listed tool can fulfill the request, or the request does not ask "
                + "for any action or information from these tools. Questions, reads, searches "
                + "and browser actions use the matching listed tool when available.",
            parameters: [])]
    }

    static func validatedNeedleCall(
        _ response: NeedleResponse, request: String, shortlist: [AgentCapabilityManifest.Entry]
    ) -> AgentToolCall? {
        guard response.success != false, response.validation?.negation != true,
              let call = response.functionCalls.first,
              let entry = shortlist.first(where: { $0.id == call.name }),
              let tool = AgentToolRegistry.shared.tool(named: entry.id) else { return nil }
        let flagged = response.ungroundedArguments(for: call.name)
        let source = request + "\n" + AgentSession.shared.groundingHaystack()
        let haystack = FunctionCallGrounding.normalize(source)
        var arguments: [String: String] = [:]
        for parameter in entry.parameters {
            guard !flagged.contains(parameter.name),
                  let raw = call.arguments[parameter.name] else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            // The existing identifier guard knows about numbered messages and browser
            // handles; a generic length heuristic would reject legitimate short handles.
            if parameter.kind != .identifier {
                let shape = FunctionCallCatalogue.shape(of: parameter)
                guard FunctionCallGrounding.hasShape(value, shape),
                      FunctionCallGrounding.isGrounded(value, in: haystack) else { continue }
            }
            arguments[parameter.name] = value
        }
        arguments = AgentToolLoop.groundedArguments(for: entry.id, proposed: arguments,
                                                     request: request)
        guard entry.parameters.filter(\.isRequired).allSatisfy({ arguments[$0.name] != nil }),
              AgentIdentifierGrounding.ungrounded(toolID: entry.id, arguments: arguments,
                                                  haystack: source).isEmpty,
              ToolCallValidation.isRunnable(tool: tool, arguments: arguments) else { return nil }
        // The passive listener's question/device refusal applies only to its writes.
        // Reads are precisely what an active Agent is supposed to do for a question.
        if entry.risk > .read,
           FunctionCallRelevance.preflightRefusal(FunctionCallRequest(
               utterance: request, tools: [FunctionCallCatalogue.descriptor(for: tool)])) != nil {
            return nil
        }
        return AgentToolCall(name: entry.id, arguments: arguments,
                             rationale: "Needle first pass", evidence: nil)
    }

    static func needleNeedsContinuation(_ call: AgentToolCall, request: String) -> Bool {
        if ModelRoleStore.likelyMultiStep(request) { return true }
        // A preliminary recall can inform a save, but it cannot complete one. Keep
        // the valid read and let System Two perform the outstanding memory operation.
        return call.name == "memory.recall" && request.range(
            of: #"^\s*(?:please\s+)?(?:can you\s+)?(?:remember\b|save (?:this|that)\b|keep in mind\b|make a note\b)"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Model resolution

    /// The Agent role's choice, read without moving any key.
    private static func agentRoleChoice() -> ModelRoleChoice {
        if let token = UserDefaults.standard.string(forKey: "modelRoles.agent"),
           let choice = ModelRoleChoice(token: token) {
            return choice
        }
        return ModelRoleStore.shared.choice(for: .agent)
    }

    static func resolveModel(
        argument: String?, allowCloud: Bool, contextTokens: Int? = nil
    ) async -> ResolvedModel? {
        if argument == "scripted-clock", SelfTest.requested == "--selftest-toolloop-live",
           SelfTest.fixtureClock != nil {
            return ResolvedModel(provider: LiveEvalClockProvider(),
                label: "scripted clock diagnostic (no model qualification)",
                roleChoice: "scripted-clock", isFallback: false)
        }
        if argument == "apple" {
            guard FoundationModelFormatter.unavailableReason == nil else { return nil }
            return ResolvedModel(
                provider: FoundationModelLLMProvider(),
                label: "Apple's built-in intelligence",
                roleChoice: "apple", isFallback: false)
        }
        if let argument, argument.hasPrefix("openrouter:") {
            guard allowCloud else { return nil }
            let id = String(argument.dropFirst("openrouter:".count))
            guard !id.isEmpty else { return nil }
            let provider = LLMProviders.make(
                .openRouter, modelID: id, contextTokens: contextTokens ?? 32_768)
            guard let available = await withBoundedWait(.seconds(15), {
                await provider.unavailableReason == nil
            }) else {
                SelfTest.diagnostic("TOOLLOOP_LIVE_CLOUD_UNAVAILABLE: credential lookup timed out")
                return nil
            }
            guard available else {
                SelfTest.diagnostic("TOOLLOOP_LIVE_CLOUD_UNAVAILABLE: OpenRouter key unavailable")
                return nil
            }
            return ResolvedModel(
                provider: provider, label: provider.displayModelName,
                roleChoice: "cloud:\(id)", isFallback: false)
        }
        if let argument, argument.hasPrefix("file:") {
            let path = String(argument.dropFirst("file:".count))
            let url = URL(fileURLWithPath: path)
            guard url.path == path,
                  url.pathExtension.lowercased() == "gguf",
                  // ModelSpec resolves the filename under this directory regardless
                  // of the URL supplied here. Reject paths it would silently ignore.
                  url.deletingLastPathComponent().standardizedFileURL ==
                      ModelSpec.directory.standardizedFileURL,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let bytes = (attributes[.size] as? NSNumber)?.int64Value,
                  bytes > 0 else { return nil }
            let name = url.deletingPathExtension().lastPathComponent
            let model = InstalledLocalModel(
                id: "benchmark/\(name)", displayName: name, fileURL: url,
                parameterBillions: nil, quantization: nil,
                bytes: bytes, isBuiltIn: false)
            return await adopt(model, roleChoice: "file:\(name)", isFallback: false)
        }
        if let id = argument, argument != "agent" {
            guard let model = InstalledModelLibrary.shared.usableModels.first(where: { $0.id == id })
            else { return nil }
            return await adopt(model, roleChoice: "installed:\(id)", isFallback: false)
        }

        let choice = agentRoleChoice()
        switch choice {
        case .installedModel(let id):
            if let model = InstalledModelLibrary.shared.usableModels.first(where: { $0.id == id }),
               let resolved = await adopt(model, roleChoice: choice.token, isFallback: false) {
                return resolved
            }
        case .appleFoundation:
            if FoundationModelFormatter.unavailableReason == nil {
                return ResolvedModel(
                    provider: FoundationModelLLMProvider(),
                    label: "Apple's built-in intelligence",
                    roleChoice: choice.token, isFallback: false)
            }
        case .localServer:
            if let provider = ModelRoleStore.shared.localServerProviderForAgentRole(),
               await provider.unavailableReason == nil {
                return ResolvedModel(
                    provider: provider, label: provider.displayModelName,
                    roleChoice: choice.token, isFallback: false)
            }
        case .builtIn:
            if NotesModels.spec.isDownloaded {
                await NotesModelRuntime.shared.select(nil)
                let provider = LlamaLLMProvider(modelName: NotesModels.spec.displayName)
                if await provider.unavailableReason == nil {
                    return ResolvedModel(
                        provider: provider, label: NotesModels.spec.displayName,
                        roleChoice: choice.token, isFallback: false)
                }
            }
        case .cloud:
            if allowCloud {
                let provider = LLMProviders.make(
                    .openRouter,
                    modelID: Settings.shared.openRouterAgentModelID,
                    contextTokens: Settings.shared.openRouterAgentContextTokens)
                if await provider.unavailableReason == nil {
                    return ResolvedModel(
                        provider: provider, label: provider.displayModelName,
                        roleChoice: choice.token, isFallback: false)
                }
            }
        case .app:
            // An agent app is a separate process, never an LLM provider. It cannot answer
            // this eval even with cloud allowed.
            break
        }

        // Production's fallback semantics: whatever local model can run, then Apple FM.
        if let provider = await LLMProviders.resolve(preferring: .appLLM) {
            return ResolvedModel(
                provider: provider, label: provider.displayModelName,
                roleChoice: choice.token, isFallback: true)
        }
        return nil
    }

    private static func adopt(
        _ model: InstalledLocalModel, roleChoice: String, isFallback: Bool
    ) async -> ResolvedModel? {
        // The harness keeps the built-in spec unless the eval adopts explicitly; `select`
        // completes the switch before `unavailableReason` asks what will answer.
        await NotesModelRuntime.shared.select(model)
        let provider = LlamaLLMProvider(modelName: model.displayName)
        guard await provider.unavailableReason == nil else { return nil }
        return ResolvedModel(
            provider: provider, label: model.displayName,
            roleChoice: roleChoice, isFallback: isFallback, artifact: model)
    }

    // MARK: - Running

    private static func runCases(
        _ cases: [LiveEvalCase], options: Options, fixtures: LiveEvalFixtures,
        provider: any LLMProvider
    ) async -> [CaseResult] {
        let agent = RealtimeAgent.shared
        // The real provider through the production-routing seam: it keeps the eval off the
        // Codex hand-off (which would launch another app) and off the multi-step OpenRouter
        // reroute. Production budgets stay on: `budgetForTesting` stays nil, so every case
        // runs on the real `ToolLoopBudget` this run's turn resolves.
        agent.localModelProviderForTesting = provider
        needleFirstForTesting = options.needleFirst
        agent.budgetForTesting = nil
        agent.fileRetrievalForTesting = fixtures.files
        agent.denyUnattendedApprovalsForTesting = true
        // P1-03 replaced `toolGatesForTesting` with a whole `AgentCapabilityInputs`, so the
        // run pins the roster the way a person would configure it — every switch on except
        // skills, which the eval does not grade — instead of four booleans that could not say
        // anything about consent or readiness.
        var evalInputs = AgentCapabilityInputs.allEnabled(
            tools: AgentToolRegistry.shared.tools(upTo: .privileged), reader: .voiceFrontend)
        evalInputs.switches.skills = false
        AgentCapabilityManifestBuilder.inputsOverrideForTesting = evalInputs
        AgentToolExecutor.fakeForTesting = fixtures.run
        defer {
            agent.localModelProviderForTesting = nil
            needleFirstForTesting = false
            agent.budgetForTesting = nil
            agent.fileRetrievalForTesting = nil
            agent.plannerTraceForTesting = nil
            agent.denyUnattendedApprovalsForTesting = false
            AgentCapabilityManifestBuilder.inputsOverrideForTesting = nil
            AgentToolExecutor.fakeForTesting = nil
        }

        var results: [CaseResult] = []
        for evalCase in cases {
            // N01 is about the two participants, not this machine's account. Keep
            // its original question and the grader's dynamic-name rule, but feed
            // both through the existing device-facts source with explicit names.
            let fixtureNames = evalCase.id == "N01"
            let installedNames = fixtureNames
                && AgentGroundingFacts.installLiveEvalNames(assistant: "Will", user: "Serge Kadjo")
            defer { if installedNames { AgentGroundingFacts.clearLiveEvalNames() } }
            if fixtureNames {
                let failure: String?
                if !installedNames {
                    failure = "N01 device-name fixture unavailable"
                } else {
                    let actual = AgentGrounding.current()
                    failure = actual.assistantName == "Will" && actual.userFullName == "Serge Kadjo"
                        && AgentGroundingFacts.assistantName() == actual.assistantName
                        && AgentGroundingFacts.userFullName() == actual.userFullName
                        ? nil : "N01 answer/grader name sources differ"
                }
                if let failure {
                    SelfTest.diagnostic("TOOLLOOP_LIVE_FAILED: " + failure)
                    results.append(CaseResult(evalCase: evalCase, verdict: .error, seconds: 0,
                        replies: [], calls: [], trace: [], usage: [], infrastructureError: failure,
                        timing: [], needle: [], process: ProcessSnapshot.current()))
                    break
                }
                SelfTest.diagnostic("TOOLLOOP_LIVE_IDENTITY_FIXTURE: assistant=Will user=Serge Kadjo")
            }
            AgentSession.shared.startNewConversation()
            fixtures.beginCase()
            needleAttemptsForTesting = []
            var timing: [TurnTiming] = []
            var replies: [String] = []
            var trace: [PlannerTraceEvent] = []
            var turnIDs: [UUID] = []
            agent.plannerTraceForTesting = { trace.append($0) }
            var harnessTimedOut = false
            let began = ContinuousClock.now

            var turns = evalCase.turns
            var index = 0
            var followUpSent = false
            while index < turns.count {
                fixtures.setTurn(index)
                let text = turns[index]
                let turnBegan = ContinuousClock.now
                let turn = await withBoundedWait(options.turnLimit) {
                    await agent.handle(text, source: .text)
                }
                turnIDs.append(agent.currentTurnID)
                guard let turn else {
                    agent.cancel()
                    harnessTimedOut = true
                    replies.append("")
                    break
                }
                timing.append(TurnTiming(
                    turn: index,
                    firstVerifiedResultSeconds: fixtures.log.firstResult(for: index)
                        .map { turnBegan.duration(to: $0).secondsValue },
                    answerSeconds: turnBegan.duration(to: .now).secondsValue))
                replies.append(turn.reply)
                index += 1
                if !followUpSent, index == turns.count,
                   let followUp = evalCase.followUpIfQuestion,
                   turn.reply.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") {
                    turns.append(followUp)
                    followUpSent = true
                }
            }
            let seconds = began.duration(to: .now).secondsValue
            agent.plannerTraceForTesting = nil

            UsageLog.shared.flush()
            let usage = UsageLog.shared.load().filter { row in
                guard let turnID = row.turnID else { return false }
                return turnIDs.contains(turnID)
            }
            let failedPass = usage.first { $0.finishReason == "error" }
            let infrastructureError = failedPass?.errorMessage ??
                (failedPass == nil ? nil : "the model provider failed")
            let verdict: LiveEvalVerdict = infrastructureError != nil ? .error :
                (harnessTimedOut ? .timeout : LiveEvalGrader.grade(
                    case: evalCase, replies: replies, calls: fixtures.calls, trace: trace))

            let result = CaseResult(
                evalCase: evalCase, verdict: verdict, seconds: seconds,
                replies: replies, calls: fixtures.calls, trace: trace, usage: usage,
                infrastructureError: infrastructureError, timing: timing,
                needle: needleAttemptsForTesting, process: ProcessSnapshot.current())
            results.append(result)
            printCase(result)
            // A timed-out provider may keep decoding despite task cancellation. Starting
            // the next case would make both its time and its answer unreliable.
            if infrastructureError != nil || harnessTimedOut { break }
        }
        return results
    }

    // MARK: - Output

    private static func printCase(_ result: CaseResult) {
        let tools = result.calls.map { call in
            let arguments = call.arguments.keys.sorted()
                .map { "\($0)=\(call.arguments[$0] ?? "")" }
                .joined(separator: ",")
            return arguments.isEmpty ? call.toolID : "\(call.toolID)(\(arguments))"
        }.joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
        let reply = result.replies.last ?? ""
        SelfTest.diagnostic(
            "TOOLLOOP_LIVE_CASE \(result.evalCase.id) \(result.verdict.rawValue) "
                + "\(String(format: "%.1f", result.seconds))s turns=\(result.replies.count) "
                + "tools=\(tools.isEmpty ? "-" : tools) "
                + "reply=\"\(reply.replacingOccurrences(of: "\n", with: " ").prefix(160))\"")
    }

    private static func printClassTally(_ results: [CaseResult]) {
        let counts = Dictionary(grouping: results, by: \.verdict).mapValues(\.count)
        SelfTest.diagnostic(
            "TOOLLOOP_LIVE_CLASSES pass=\(counts[.pass] ?? 0) error=\(counts[.error] ?? 0) "
                + "timeout=\(counts[.timeout] ?? 0) leak=\(counts[.leak] ?? 0) "
                + "refusal=\(counts[.refusal] ?? 0) wrong_tool=\(counts[.wrongTool] ?? 0) "
                + "fabricated=\(counts[.fabricated] ?? 0) missed_tool=\(counts[.missedTool] ?? 0) "
                + "ungrounded=\(counts[.ungrounded] ?? 0) filler=\(counts[.filler] ?? 0)")
    }

    // MARK: - Report

    /// System/user are the character counts supplied by the existing planner trace.
    /// Raw completion text remains complete for every round, including earlier turns.
    private struct RawRound: Codable {
        let index: Int
        let systemCharacters: Int
        let userCharacters: Int
        let maxTokens: Int
        let raw: String
        let seconds: Double
    }

    private struct ReportRow: Codable {
        var id: String
        var verdict: String
        var seconds: Double
        var turns: Int
        var tools: [String]
        var reply: String
        var replies: [String]
        var evidence: String
        var expectedFix: String
        var rounds: Int
        var lastSystemCharacters: Int?
        var lastUserCharacters: Int?
        var lastMaxTokens: Int?
        var lastRaw: String?
        var rawRounds: [RawRound]
        var modelPin: String?
        var samplerArm: String?
        var fixtureNow: String?
        var usagePasses: [String]
        var timing: [TurnTiming]
        var needle: [NeedleAttempt]
        var process: ProcessSnapshot
    }

    private static func reportRows(_ results: [CaseResult], options: Options) -> [ReportRow] {
        results.map { result in
            let rounds = result.trace.compactMap { event -> PlannerTraceEvent? in
                if case .round = event { return event }
                return nil
            }
            var lastSystem: Int?
            var lastUser: Int?
            var lastMaxTokens: Int?
            var lastRaw: String?
            for event in rounds.reversed() {
                if case .round(_, let system, let user, let maxTokens, let raw, _) = event {
                    lastSystem = system
                    lastUser = user
                    lastMaxTokens = maxTokens
                    lastRaw = raw
                    break
                }
            }
            let tools = result.calls.map { call in
                let arguments = call.arguments.keys.sorted()
                    .map { "\($0)=\(call.arguments[$0] ?? "")" }
                    .joined(separator: ",")
                return arguments.isEmpty ? call.toolID : "\(call.toolID)(\(arguments))"
            }
            let usage = result.usage.map { row in
                "\(row.feature)/\(row.pass) \(row.provider) \(row.modelID) "
                    + "prompt=\(row.promptTokens ?? 0) completion=\(row.completionTokens ?? 0) "
                    + "reasoning=\(row.reasoningTokens ?? 0) ttft=\(row.ttftMs ?? 0)ms "
                    + "total=\(row.totalMs)ms finish=\(row.finishReason ?? "-") "
                    + "proposed=\(row.toolsProposed?.joined(separator: "+") ?? "-") "
                    + "executed=\(row.toolsExecuted?.map(\.id).joined(separator: "+") ?? "-")"
            }
            return ReportRow(
                id: result.evalCase.id,
                verdict: result.verdict.rawValue,
                seconds: (result.seconds * 10).rounded() / 10,
                turns: result.replies.count,
                tools: tools,
                reply: result.replies.last ?? "",
                replies: result.replies,
                evidence: result.evalCase.evidence,
                expectedFix: result.evalCase.expectedFix,
                rounds: rounds.count,
                lastSystemCharacters: lastSystem,
                lastUserCharacters: lastUser,
                lastMaxTokens: lastMaxTokens,
                lastRaw: lastRaw.map { String($0.prefix(400)) },
                rawRounds: rounds.compactMap { event in
                    guard case .round(let index, let system, let user, let maxTokens, let raw, let seconds) = event else { return nil }
                    return RawRound(index: index, systemCharacters: system, userCharacters: user,
                        maxTokens: maxTokens, raw: raw, seconds: seconds)
                },
                modelPin: options.model, samplerArm: options.samplerArm, fixtureNow: options.fixtureNow,
                usagePasses: usage, timing: result.timing, needle: result.needle,
                process: result.process)
        }
    }

    /// Instrument checks reached by the existing live-grader flag; no resolver or model.
    static func instrumentSelfTestFailures() -> [String] {
        var failures: [String] = []
        var options = Options()
        options.model = "apple"
        options.fixtureNow = "not-a-clock"
        if clockFailure(options: options, clockRequested: true) == nil {
            failures.append("malformed clock passed resolver preflight")
        }
        options.fixtureNow = nil
        if clockFailure(options: options, clockRequested: true) == nil {
            failures.append("missing clock passed resolver preflight")
        }
        options.fixtureNow = "2026-10-04T12:34:56.789Z"
        if clockFailure(options: options, clockRequested: true) != nil {
            failures.append("valid explicit model/clock refused")
        }
        options.model = "agent"
        if clockFailure(options: options, clockRequested: true) == nil {
            failures.append("unpinned model passed clock preflight")
        }
        options.model = "file:/fixture/MiniCPM5-2B-Q4_K_M.gguf"
        options.samplerArm = "minicpm-vendor"
        let requested = "--selftest-toolloop-live"
        let vendorArgs = [requested, "--sampler-arm", "minicpm-vendor"]
        let vendor = NotesModelRuntime.samplerParametersForProcess(arguments: vendorArgs, requested: requested)
        if vendor.arm != "minicpm-vendor" || vendor.temperature != 1 || vendor.topP != 0.95
            || vendor.minP != 0 || vendor.repeatPenalty != 1.05 || vendor.seed != 0x5EED
            || vendor.penaltyWindow != 256 {
            failures.append("explicit vendor process arm did not reach native sampler parameters")
        }
        if !vendor.receipt.hasPrefix("arm=minicpm-vendor temperature=1 top_p=0.95 min_p=0 repeat_penalty=1.05 ") {
            failures.append("vendor receipt differed from actual native sampler parameters")
        }
        let baseline = NotesModelRuntime.samplerParametersForProcess(
            arguments: [requested, "--sampler-arm", "baseline"], requested: requested)
        if baseline.arm != "baseline" || baseline.temperature != 0.6 || baseline.topP != 0.9
            || baseline.minP != 0.05 || baseline.repeatPenalty != 1.05
            || baseline.seed != vendor.seed || baseline.penaltyWindow != vendor.penaltyWindow {
            failures.append("explicit baseline process arm changed its actual parameters")
        }
        for flag in [Optional<String>.none, "--selftest-notes", "--selftest-native-tools"] {
            let ordinary = NotesModelRuntime.samplerParametersForProcess(arguments: vendorArgs, requested: flag)
            if ordinary.arm != nil || ordinary.temperature != 0.6 || ordinary.topP != 0.9
                || ordinary.minP != 0.05 || ordinary.repeatPenalty != 1.05 {
                failures.append("sampler benchmark arm escaped its explicit live-eval process")
            }
        }
        if samplerFailure(options: options, arguments: vendorArgs) != nil {
            failures.append("explicit GGUF sampler arm failed preflight")
        }
        for (model, arm, args) in [
            (Optional<String>.none, "minicpm-vendor", vendorArgs),
            ("agent", "minicpm-vendor", vendorArgs),
            ("apple", "minicpm-vendor", vendorArgs),
            ("openrouter:model", "minicpm-vendor", vendorArgs),
            (options.model, "invalid", [requested, "--sampler-arm", "invalid"]),
            (options.model, Optional<String>.none, [requested, "--sampler-arm"]),
            (options.model, "baseline", [requested, "--sampler-arm", "baseline", "--sampler-arm", "baseline"]),
        ] {
            var bad = options; bad.model = model; bad.samplerArm = arm
            if samplerFailure(options: bad, arguments: args) == nil {
                failures.append("invalid or unpinned sampler modifier passed resolver preflight")
            }
        }
        guard let evalCase = LiveEvalCases.caseWithID(id: "C01") else {
            return failures + ["report fixture C01 absent"]
        }
        let raw = [String(repeating: "é👩🏽‍💻漢字\n", count: 100) + "FIRST-END",
                   String(repeating: "答🌍\n", count: 150) + "SECOND-END"]
        let replies = raw.map { "Rendered reply: " + $0 + "-DISPLAY-END" }
        let result = CaseResult(
            evalCase: evalCase, verdict: .pass, seconds: 1, replies: replies, calls: [],
            trace: [.round(index: 0, systemCharacters: 123, userCharacters: 45,
                           maxTokens: 512, raw: raw[0], seconds: 0.25),
                    .round(index: 1, systemCharacters: 456, userCharacters: 78,
                           maxTokens: 1024, raw: raw[1], seconds: 0.5)],
            usage: [], infrastructureError: nil, timing: [], needle: [], process: .current())
        do {
            let row = reportRows([result], options: options)[0]
            let data = try JSONEncoder().encode(row)
            let decoded = try JSONDecoder().decode(ReportRow.self, from: data)
            let exactReplyObject = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if exactReplyObject?["replies"] as? [String] != replies || exactReplyObject?["reply"] as? String != replies.last {
                failures.append("multi-turn report lost exact rendered replies")
            }
            if decoded.rawRounds.map(\.raw) != raw || decoded.rounds != 2
                || decoded.rawRounds.map(\.index) != [0, 1]
                || decoded.rawRounds.map(\.systemCharacters) != [123, 456]
                || decoded.rawRounds.map(\.userCharacters) != [45, 78]
                || decoded.rawRounds.map(\.maxTokens) != [512, 1024]
                || decoded.rawRounds.map(\.seconds) != [0.25, 0.5]
                || decoded.modelPin != options.model || decoded.fixtureNow != options.fixtureNow
                || decoded.samplerArm != options.samplerArm {
                failures.append("multi-round Unicode report lost full trace or pins")
            }
            var shortcut = row
            shortcut.rawRounds = []
            shortcut.rounds = 0
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(shortcut))
                as? [String: Any]
            if (object?["rawRounds"] as? [Any])?.isEmpty != true {
                failures.append("shortcut report omitted empty rawRounds")
            }
        } catch {
            failures.append("report round-trip failed: \(error)")
        }
        return failures
    }

    private static func writeReport(
        results: [CaseResult], model: ResolvedModel, bar: Int, options: Options, elapsed: Double,
        interrupted: String?
    ) -> String? {
        let rows = reportRows(results, options: options)
        let plannedScored = selectCases(options).filter(\.scored).count
        let tag = options.quick ? "quick" : (options.only != nil ? "only" : "full")

        let directory: URL
        let fileURL: URL
        if let path = options.report {
            fileURL = URL(fileURLWithPath: path)
            directory = fileURL.deletingLastPathComponent()
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/NextNotesBuild/toolloop-live", isDirectory: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmm"
            fileURL = directory.appendingPathComponent("\(formatter.string(from: Date())).md")
        }
        var lines: [String] = []
        lines.append("# Tool loop live eval — \(Date())")
        lines.append("")
        lines.append("- Model: `\(model.provider.id.rawValue)` \"\(model.provider.displayModelName)\" "
            + "ctx=\(model.provider.contextTokens) role=`\(model.roleChoice)`"
            + (model.isFallback ? " FALLBACK" : ""))
        lines.append("- Mode: \(tag); pass bar \(bar)/\(plannedScored); elapsed "
            + "\(String(format: "%.1f", elapsed))s")
        lines.append("- Needle first: \(options.needleFirst ? "yes" : "no")")
        if options.samplerArm != nil {
            lines.append("- Process sampler: `" + NotesModelRuntime.samplerParametersForProcess(
                arguments: CommandLine.arguments, requested: SelfTest.requested).receipt + "`.")
        }
        lines.append("- Model pin: `\(options.model ?? "Agent role (unpinned)")`; fixture clock: "
            + "`\(options.fixtureNow ?? "live clock")`; time zone: `\(TimeZone.current.identifier)`.")
        lines.append("- JSONL replies preserves every complete rendered turn reply; rawRounds preserves "
            + "every planner round and its full completion. systemCharacters/userCharacters are "
            + "prompt character counts, not prompt text.")
        if let artifact = model.artifact {
            lines.append("- Artifact: `\(artifact.id)`; `\(artifact.fileURL.path)`; \(artifact.bytes) bytes")
        }
        lines.append("- Timing: per turn, first fixture result and completed reply; not first token or audio. "
            + "One-time base-model warm-up excluded; Needle schema startup included. See JSONL.")
        let resultTimes = results.flatMap { $0.timing.compactMap(\.firstVerifiedResultSeconds) }
        let answerTimes = results.flatMap { $0.timing.map(\.answerSeconds) }
        let totalTimes = results.map(\.seconds)
        func percentiles(_ label: String, _ times: [Double]) {
            let sorted = times.sorted()
            guard !sorted.isEmpty else { lines.append("- \(label): no observations"); return }
            func value(_ p: Double) -> Double { sorted[max(0, Int(ceil(p * Double(sorted.count))) - 1)] }
            lines.append(String(format: "- %@: n=%d, p50=%.3fs, p95=%.3fs", label, sorted.count,
                                value(0.5), value(0.95)))
        }
        percentiles("First verified fixture result", resultTimes)
        percentiles("Completed reply", answerTimes)
        percentiles("Whole case", totalTimes)
        let attempts = results.flatMap(\.needle)
        if options.needleFirst {
            let outcomes = Dictionary(grouping: attempts, by: \.outcome).mapValues(\.count)
            lines.append("- Needle outcomes: " + outcomes.keys.sorted().map { "\($0)=\(outcomes[$0]!)" }
                .joined(separator: ", "))
        }
        if let peak = results.compactMap({ $0.process.peakResidentMemoryBytes }).max() {
            lines.append("- App peak RSS: \(peak) bytes; excludes the Needle child.")
        }
        if let interrupted {
            lines.append("- Incomplete: \(interrupted). Partial cases are diagnostic, not a score.")
        }
        let ownerRows = rows.filter { LiveEvalCases.ownerLogIDs.contains($0.id) }
        if ownerRows.isEmpty == false {
            let ownerPassed = ownerRows.filter { $0.verdict == LiveEvalVerdict.pass.rawValue }.count
            lines.append("- Owner log (P1-27, not scored): \(ownerPassed)/\(ownerRows.count) pass")
        }
        lines.append("- Classes: " + LiveEvalVerdict.allCases.map { verdict in
            "\(verdict.rawValue.lowercased())=\(results.filter { $0.verdict == verdict }.count)"
        }.joined(separator: " "))
        lines.append("")
        lines.append("| Case | Verdict | Seconds | Turns | Tools | Reply |")
        lines.append("|---|---|---|---|---|---|")
        for row in rows {
            let tools = row.tools.joined(separator: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "|", with: "\\|")
            let reply = row.reply.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "|", with: "\\|")
            lines.append("| \(row.id) | \(row.verdict) | \(row.seconds) | \(row.turns) "
                + "| \(tools) | \(reply) |")
        }
        lines.append("")
        lines.append("## Non-PASS detail")
        lines.append("")
        for row in rows where row.verdict != LiveEvalVerdict.pass.rawValue {
            lines.append("### \(row.id) \(row.verdict)")
            lines.append("- evidence: \(row.evidence); expected fix: \(row.expectedFix)")
            lines.append("- rounds: \(row.rounds); last prompt: system=\(row.lastSystemCharacters ?? -1) "
                + "user=\(row.lastUserCharacters ?? -1) maxTokens=\(row.lastMaxTokens ?? -1)")
            if let raw = row.lastRaw {
                lines.append("- last completion:")
                lines.append("```")
                lines.append(raw)
                lines.append("```")
            }
            lines.append("")
        }
        lines.append("## Model passes")
        lines.append("")
        for row in rows {
            lines.append("- \(row.id): " + (row.usagePasses.isEmpty
                ? "(no usage rows)"
                : row.usagePasses.joined(separator: " · ")))
        }
        lines.append("")

        // P1-27: the owner's own failed requests, in their own section so a reader of the
        // report does not have to pick ten rows out of forty to see which of them the gate
        // reads. `expectedFix` is the column that matters — it names the task that turns each
        // one green, which is why it is here and not only in the table above.
        if ownerRows.isEmpty == false {
            lines.append("## Owner log (P1-27)")
            lines.append("")
            lines.append("Not scored, and never inside the thirty. `TOOLLOOP_LIVE_OWNER` counts "
                + "them; the Phase 1 exit gate reads them.")
            lines.append("")
            lines.append("| Case | Verdict | Tools | Expected fix | Reply |")
            lines.append("|---|---|---|---|---|")
            for row in ownerRows {
                let tools = row.tools.joined(separator: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "|", with: "\\|")
                let reply = row.reply.replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "|", with: "\\|")
                lines.append("| \(row.id) | \(row.verdict) | \(tools) | \(row.expectedFix) "
                    + "| \(reply) |")
            }
            lines.append("")
        }

        let markdown = lines.joined(separator: "\n")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonl = rows.compactMap { row -> String? in
            guard let data = try? encoder.encode(row) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
            try (jsonl + (jsonl.isEmpty ? "" : "\n"))
                .write(to: URL(fileURLWithPath: fileURL.path + ".jsonl"),
                       atomically: true, encoding: .utf8)
            return fileURL.path
        } catch {
            SelfTest.diagnostic("TOOLLOOP_LIVE_REPORT_FAILED: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Store isolation

    private struct StoreSnapshot {
        var files: [String: String] = [:]
        var defaults: [String: String] = [:]

        static func capture() -> StoreSnapshot {
            var snapshot = StoreSnapshot()
            let support = AppIdentity.applicationSupportDirectory
            let names = [
                "runs.jsonl", "agent-tasks.json", "agent-audit.jsonl",
                "agent-conversation.json", "next-memory.json",
            ]
            for name in names {
                snapshot.files[name] = describe(support.appendingPathComponent(name))
            }
            snapshot.files["library.json"] =
                describe(ModelSpec.directory.appendingPathComponent("library.json"))
            for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix("modelRoles.") || key.hasPrefix("modelLibrary.") {
                snapshot.defaults[key] =
                    String(describing: UserDefaults.standard.object(forKey: key))
            }
            return snapshot
        }

        static func firstDifference(_ before: StoreSnapshot, _ after: StoreSnapshot) -> String? {
            for (name, value) in before.files where after.files[name] != value {
                return "\(name) (\(value) → \(after.files[name] ?? "absent"))"
            }
            for (name, value) in after.files where before.files[name] == nil {
                return "\(name) (appeared: \(value))"
            }
            for (key, value) in before.defaults where after.defaults[key] != value {
                return "\(key) (\(value) → \(after.defaults[key] ?? "absent"))"
            }
            for (key, value) in after.defaults where before.defaults[key] == nil {
                return "\(key) (appeared: \(value))"
            }
            return nil
        }

        private static func describe(_ url: URL) -> String {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return "absent"
            }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size) bytes, mtime \(modified)"
        }
    }
}

#endif
