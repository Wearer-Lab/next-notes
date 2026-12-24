import Foundation

/// The only place a tool actually runs. Every path — meeting review, realtime turn, task
/// backend, MCP — comes through here so the broker cannot be skipped.
enum AgentToolExecutor {
    /// A self-test's stand-in for every tool, consulted after the registry lookup and before
    /// any validation, card or executor. Ignored outside a self-test, so a stray assignment in
    /// production can never replace a real action with a fixture.
    typealias FakeToolRun = @MainActor @Sendable (AgentTool, [String: String]) async throws -> AgentToolResult
    @MainActor static var fakeForTesting: FakeToolRun?
    /// Replaces only the external effect, after real approval, validity and argument checks.
    @MainActor static var fireOverrideForTesting: FakeToolRun?
    // An authored fixture supplies only its already-navigated page URL. Scope,
    // authorization, prepared metadata and final argument/fire checks remain real.
    @MainActor private static var browserPageURLForTesting: (() -> String?)?
    @MainActor private static var browserPageRootForTesting: URL?
    @MainActor
    private static func browserPageFixtureIsAdmitted(_ root: URL) -> Bool {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        var directory: ObjCBool = false
        return AppRuntimeEnvironment.isSelfTestActive && AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-toolloop-production"
            && fireOverrideForTesting != nil && fakeForTesting == nil
            && root.standardizedFileURL.path == resolved.path
            && resolved.deletingLastPathComponent().path == temporary.path
            && UUID(uuidString: resolved.lastPathComponent) != nil
            && FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory) && directory.boolValue
    }
    // A nil URL under an installed fixture must not fall back to the owner's browser.
    @MainActor
    static func browserPageReadbackForTesting() -> (isFixture: Bool, url: String?) {
        guard AppRuntimeEnvironment.isSelfTestActive, let provider = browserPageURLForTesting else { return (false, nil) }
        guard let root = browserPageRootForTesting, browserPageFixtureIsAdmitted(root) else { return (true, nil) }
        return (true, provider())
    }
    @MainActor
    @discardableResult
    static func setBrowserPageURLForTesting(_ provider: (() -> String?)?, root: URL) -> Bool {
        guard browserPageFixtureIsAdmitted(root),
              provider == nil ? browserPageRootForTesting == root : browserPageURLForTesting == nil else { return false }
        browserPageURLForTesting = provider
        browserPageRootForTesting = provider == nil ? nil : root
        return true
    }
    /// Opt-in only for the admitted duplex caller. Other overrides still bypass
    /// presentation; the real activity statements below remain the only producer.
    @MainActor private static var fireProjectionRootForTesting: URL?
    @MainActor private static var fireProjectionAdmissionForTesting: ((String?) -> Bool)?
    @MainActor
    static func installFireProjectionForTesting(root: URL, bridge: TaskBridge) -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-duplex-work",
              fireProjectionAdmissionForTesting == nil, fireProjectionRootForTesting == nil,
              VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge),
              IslandState.sharedContextMatchesForTesting(root: root, bridge: bridge),
              VoiceConversationCoordinator.shared.taskBridgeOverrideForTesting === bridge else { return false }
        fireProjectionRootForTesting = root
        fireProjectionAdmissionForTesting = { [weak bridge] taskID in
            guard let bridge, let taskID,
                  let progress = AgentWorkPresentationScope.voiceProgress,
                  progress.bridge === bridge, progress.taskID == taskID,
                  progress.currentRevision(taskID: taskID) != nil else { return false }
            return AppRuntimeEnvironment.isSelfTestActive && AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-duplex-work"
                && VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge)
                && IslandState.sharedContextMatchesForTesting(root: root, bridge: bridge)
                && VoiceConversationCoordinator.shared.taskBridgeOverrideForTesting === bridge
        }
        return true
    }
    @MainActor
    static func finishFireProjectionForTesting(root: URL) -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-duplex-work",
              fireProjectionRootForTesting == root else { return false }
        fireProjectionAdmissionForTesting = nil; fireProjectionRootForTesting = nil
        return true
    }
    @MainActor static var workspaceCLIForTesting: (any WorkspaceCLIRunning)?
    /// Fixture policy only; the real broker, review and final validity still run.
    @MainActor static var policyOverrideForTesting: PermissionPolicy?

    /// P1-17: every (tool, would-it-ask) this process decided, under the harness only.
    /// Appended, not assigned, so a multi-turn case can see the order as well as the values.
    @MainActor static var recordedReadApprovalsForTesting: [(tool: String, autoApproved: Bool)] = []

    @MainActor
    static func run(
        _ name: String,
        arguments: [String: String],
        policy: PermissionPolicy,
        meetingID: UUID? = nil,
        taskID: String? = nil,
        contextReferences: [ActionContextReference] = [],
        autoApproveReads: Bool = false,
        promptIfNeeded: Bool = false,
        authority: ActionAuthority? = nil,
        permissionAlreadyGranted: Bool = false,
        voiceApprovalBridge: TaskBridge? = nil,
        voiceApprovalGeneration: Int? = nil,
        voiceApprovalRevision: Int? = nil,
        isStillValid: (@MainActor @Sendable () async -> Bool)? = nil
    ) async throws -> AgentToolResult {
        guard let tool = AgentToolRegistry.shared.tool(named: name) else {
            throw AgentError.unknownTool(name)
        }
        // P1-17: the decision this call actually made about approval, recorded for the
        // self-test. It is computed **here**, from the same two values the policy below is
        // built from, and recorded *before* the fake returns -- so what a case reads is what
        // production would have done rather than what the caller claimed. A write records
        // `false` whatever the caller passed, which is the half that stops this becoming a
        // licence to auto-approve anything.
        if AppRuntimeEnvironment.isSelfTestActive {
            recordedReadApprovalsForTesting.append(
                (tool: tool.id, autoApproved: autoApproveReads && tool.risk <= .read))
        }
        if AppRuntimeEnvironment.isSelfTestActive, let fake = fakeForTesting {
            return try await fake(tool, arguments)
        }
        // A well-formed stand-in is not an argument, and neither is an absent one. This is
        // the only place every caller passes through, so it is where "[Name]" and
        // john.doe@example.com are refused — including when they arrive from a cloud model
        // or an external harness that never drew a card.
        //
        // Where there is somebody to ask, that refusal is a question rather than an error.
        // Throwing here was the whole reason the "what is missing, fill it in" card could
        // never be reached from the Agent: a model that left `to` out got the string
        // `send_email needs "to", and it is empty.` back — schema-key jargon, no card, no
        // form — because this ran *before* `ActionOrchestrator.execute`, which is the only
        // thing that raises one. So an incomplete call now goes on to the card, which turns
        // each gap into a field and keeps Approve off until it is answered, and `fire`
        // below re-checks what the user actually approved.
        //
        // Nobody can answer a card for a scheduled run, for arguments already approved on
        // one, or for a proposal replayed off disk, so those keep the hard refusal.
        let mayAskTheUser = promptIfNeeded
            && !permissionAlreadyGranted
            && !(authority?.isScheduled ?? false)
        if !mayAskTheUser {
            for parameter in tool.parameters where parameter.isRequired {
                let value = arguments[parameter.name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !value.isEmpty else {
                    throw AgentError.missingArgument(name: parameter.name, tool: tool.id)
                }
            }
            if let problem = ToolCallValidation.problem(tool: tool, arguments: arguments) {
                throw AgentError.permissionDenied(problem)
            }
        }

        let capturedWorkspaceCLI = AppRuntimeEnvironment.isSelfTestActive ? workspaceCLIForTesting : nil
        var effective = AppRuntimeEnvironment.isSelfTestActive ? (policyOverrideForTesting ?? policy) : policy
        if autoApproveReads, tool.risk <= .read {
            effective.autoRead = true
            effective.autoObserve = true
        }

        var authorizedArguments = arguments
        let restoredContext = TaskEventJournal.current.flatMap {
            permissionAlreadyGranted && $0.taskID == taskID && $0.restoredPermission != nil ? $0 : nil
        }
        if let restoredContext {
            guard restoredContext.restoredPermission?.taskID == taskID,
                  restoredContext.restoredPermission?.toolID == tool.id,
                  restoredContext.restoredArguments == arguments else {
                throw AgentError.permissionDenied("The action changed since you reviewed it. Please review it again.")
            }
        }
        authorizedArguments.removeValue(forKey: "_browserBackend")
        authorizedArguments.removeValue(forKey: "_authorizedPageURL")
        if tool.namespace == .browser {
            if AppRuntimeEnvironment.isSelfTestActive, let fixtureURL = browserPageURLForTesting {
                guard let root = browserPageRootForTesting, browserPageFixtureIsAdmitted(root),
                      authorizedArguments["targetId"] == nil else {
                    throw AgentError.backendUnavailable("The isolated browser fixture is no longer available.")
                }
                authorizedArguments["_browserBackend"] = "accessibility"
                if tool.name != "navigate" && tool.name != "download" {
                    guard let pageURL = fixtureURL(), !pageURL.isEmpty else {
                        throw AgentError.backendUnavailable("The isolated browser document URL could not be identified.")
                    }
                    authorizedArguments["_authorizedPageURL"] = pageURL
                }
            } else if await BrowserCDPClient.isReachable() {
                guard let targetID = await BrowserCDPClient.targetID(
                    for: tool, arguments: authorizedArguments
                ) else {
                    throw AgentError.backendUnavailable("The active browser tab could not be identified. Choose a targetId and try again.")
                }
                // Keep the target and backend selected for authorization fixed
                // through a permission prompt and the eventual action.
                authorizedArguments["targetId"] = targetID
                authorizedArguments["_browserBackend"] = "cdp"
                if tool.name != "navigate" && tool.name != "download" {
                    guard let pageURL = await BrowserCDPClient.targetURL(
                        for: tool, arguments: authorizedArguments
                    ), !pageURL.isEmpty else {
                        throw AgentError.backendUnavailable(
                            "The selected browser tab URL could not be identified. Snapshot again."
                        )
                    }
                    authorizedArguments["_authorizedPageURL"] = pageURL
                }
            } else {
                guard authorizedArguments["targetId"] == nil else {
                    throw AgentError.backendUnavailable("The selected browser target is no longer available. Snapshot again.")
                }
                authorizedArguments["_browserBackend"] = "accessibility"
                if tool.name != "navigate" && tool.name != "download" {
                    guard let pageURL = BrowserToolExecutor.currentURL() else {
                        throw AgentError.backendUnavailable("The focused browser document URL could not be identified.")
                    }
                    authorizedArguments["_authorizedPageURL"] = pageURL
                }
            }
        }
        if let restoredContext, tool.namespace == .browser {
            // Browser discovery must confirm the approved binding. It cannot replace
            // it with a newly focused page when a durable approval is consumed.
            guard let approved = restoredContext.restoredArguments,
                  approved["_browserBackend"] != nil,
                  approved["_browserBackend"] == authorizedArguments["_browserBackend"],
                  approved["_authorizedPageURL"] == authorizedArguments["_authorizedPageURL"],
                  approved["targetId"] == authorizedArguments["targetId"] else {
                throw AgentError.permissionDenied("The browser page changed. Please review this action again.")
            }
        }
        let scope = await PermissionScopeResolver.inferredAsync(tool: tool, arguments: authorizedArguments)
        if scope.kind == .unresolved {
            throw AgentError.permissionDenied(
                "The active browser tab could not be identified, so \(tool.id) was not run."
            )
        }
        let publicTitle = AgentActivityProjector.title(for: tool, arguments: authorizedArguments)
        // A meeting-origin call is derived context unless the caller explicitly passes the
        // user's approval. This prevents a future meeting mutation from inheriting authority
        // merely because it used the generic executor API.
        let actionAuthority = authority ?? (meetingID == nil ? .user : .systemDerived)
        let source: ActionSource = actionAuthority.isScheduled ? .scheduled : meetingID == nil ? .agent : .meeting
        // Runs cannot create schedules — not even a read of them is in a run's ceiling, and a
        // write would be a job making jobs.
        if actionAuthority.isScheduled, tool.namespace == .schedule {
            throw AgentError.permissionDenied("A routine run cannot use \(tool.id).")
        }
        // The one auto-allowed write needs both halves: the authority the runtime checks, and
        // the provenance the code running the turn bound — never the model's arguments.
        if tool.namespace == .memory, tool.risk > .read {
            let provenance = MemoryProvenance.current
            guard meetingID == nil, let provenance, provenance.requiredAuthority == actionAuthority else {
                throw MemoryWriteError.provenance(
                    "memory can only be saved from what you say in a conversation with the Agent.")
            }
        }
        // A reminder skips the card only with the user's checked yes behind it; otherwise
        // the card, whose preview is the sentence, is the confirmation.
        effective.confirmedScheduleWrite = false
        if tool.namespace == .schedule, tool.risk > .read {
            let problem = meetingID == nil && actionAuthority == .user
                ? ScheduleConfirmation.problem(
                    toolID: tool.id, arguments: authorizedArguments, provenance: MemoryProvenance.current)
                : "not the user's own request."
            effective.confirmedScheduleWrite = problem == nil
            if let problem {
                Log.agent.info("\(tool.id, privacy: .public) asks for permission: \(problem, privacy: .public)")
            }
        }
        let intent = ActionIntent(
            source: source,
            authority: actionAuthority,
            verb: tool.id,
            target: scope.value.isEmpty ? nil : scope.value,
            arguments: authorizedArguments,
            evidence: contextReferences,
            risk: tool.risk,
            confidence: 1
        )
        var completedJournalAccepted = true
        let executedResult: AgentToolResult
        let resolveUnknownOutcome: (@MainActor @Sendable (PreparedAction) async -> AgentToolResult)?
        if tool.namespace == .workspace && tool.name == "create_event" {
            resolveUnknownOutcome = { prepared in
                let proposal = AgentProposal(id: prepared.id.uuidString, meetingID: meetingID ?? UUID(),
                    tool: tool.name, arguments: prepared.executionPlan.arguments, rationale: publicTitle)
                return await WorkspaceToolRunner.unknownOutcomeResult(proposal, preparedAction: prepared,
                    calendarEventID: WorkspaceToolRunner.eventIdentifier(for: prepared.id.uuidString),
                    cli: capturedWorkspaceCLI ?? GoogleWorkspaceCLI.shared)
            }
        } else {
            resolveUnknownOutcome = nil
        }
        do {
            executedResult = try await ActionOrchestrator.shared.execute(
                intent: intent,
                tool: tool,
                title: publicTitle,
                preparedContent: PreparedContent(title: publicTitle, visiblePlan: tool.preview(for: authorizedArguments)),
                routing: ActionRouting(
                    resource: scope.value.isEmpty ? nil : scope.value,
                    taskID: taskID,
                    meetingID: meetingID
                ),
                steps: [tool.id],
                policy: effective,
                // Nobody is there to answer a card for a scheduled run.
                promptIfNeeded: promptIfNeeded && !actionAuthority.isScheduled,
                permissionAlreadyGranted: permissionAlreadyGranted && !actionAuthority.isScheduled,
                allowUnverifiedResult: (tool.namespace == .browser
                                        || tool.namespace == .computer
                                        || tool.namespace == .workspace)
                    && tool.risk > .read,
                voiceApprovalBridge: voiceApprovalBridge,
                voiceApprovalGeneration: voiceApprovalGeneration,
                voiceApprovalRevision: voiceApprovalRevision,
                isStillValid: isStillValid,
                receiptStore: (TaskEventJournal.current?.taskID == taskID
                    ? TaskEventJournal.current?.receiptStore : nil) ?? .shared,
                origin: TaskEventJournal.current?.taskID == taskID ? TaskEventJournal.current?.restoredOrigin : nil,
                resolveUnknownOutcome: resolveUnknownOutcome,
                fire: { prepared in
                    // The last word on a fabricated or absent argument. Everything above may
                    // have been a question; this is the set that would actually run — the
                    // user's edits merged over the model's draft — and it is checked again
                    // because a card raised *for* a gap must not be able to fire while the gap
                    // is still open, whatever a view drew.
                    if let problem = ToolCallValidation.problem(
                        tool: tool, arguments: prepared.executionPlan.arguments
                    ) {
                        throw AgentError.permissionDenied(problem)
                    }
                    let journal = try TaskEventJournal.toolStarted(taskID: taskID, tool: tool.id,
                        receiptID: prepared.id)
                    var backingReturned = false
                    defer {
                        completedJournalAccepted = TaskEventJournal.toolCompleted(journal, tool: tool.id,
                            succeeded: backingReturned, receiptID: prepared.id)
                    }
                    let overridden = AppRuntimeEnvironment.isSelfTestActive && fireOverrideForTesting != nil
                    let scopedProjection = overridden && VoiceWorkerScope.isWorker && fireProjectionAdmissionForTesting != nil
                    if scopedProjection, fireProjectionAdmissionForTesting?(taskID) != true {
                        throw AgentError.backendUnavailable("The isolated tool presentation context is no longer available.")
                    }
                    if !overridden || scopedProjection {
                        // A denied or waiting action must not appear as executed activity. These
                        // projections happen only after the orchestrator has received permission.
                        AgentActivityStore.shared.update(
                            taskID: taskID ?? "",
                            kind: AgentActivityProjector.kind(for: tool),
                            title: publicTitle,
                            // The avatar's state is decided here, where the tool is, rather than
                            // anywhere downstream that would have to read `publicTitle` back.
                            avatar: AgentAvatarState.forTool(
                                namespace: tool.namespace, name: tool.name, risk: tool.risk
                            )
                        )
                        // Activity and canonical progress remain live. A voice worker
                        // never attempts to replace the conversation's presentation.
                        if !(VoiceWorkerScope.isWorker && IslandOwnership.sessionOwnsIsland) {
                            if taskID == nil {
                                IslandState.shared.showAgentWork(title: publicTitle)
                            } else {
                                IslandState.shared.showBackgroundAgentWork(title: publicTitle)
                            }
                        }
                    }
                    if AppRuntimeEnvironment.isSelfTestActive, let fire = fireOverrideForTesting {
                        journal?.observeToolInvocation?(prepared.id, tool.id, true)
                        defer { journal?.observeToolInvocation?(prepared.id, tool.id, false) }
                        let result = try await fire(tool, prepared.executionPlan.arguments)
                        backingReturned = true
                        return result
                    }
                    AgentAuditLog.shared.record(
                        kind: .tool,
                        title: publicTitle,
                        detail: tool.id,
                        toolID: tool.id,
                        taskID: taskID,
                        meetingID: meetingID
                    )
                    // P0-20a timing seam: `fire` runs only after a card, a grant or an
                    // auto-allow has been resolved, so the clock `ToolExecutionTimer` starts
                    // here is execution time and never the wait for a person.
                    ToolExecutionTimer.current?.begin()
                    defer { ToolExecutionTimer.current?.end() }
                    let presentation = AgentActivityStore.shared.presentationBinding(taskID: taskID)
                    let result: AgentToolResult
                    do {
                        journal?.observeToolInvocation?(prepared.id, tool.id, true)
                        defer { journal?.observeToolInvocation?(prepared.id, tool.id, false) }
                        result = try await AgentWorkPresentationScope.$binding.withValue(presentation) {
                            try await perform(tool, arguments: prepared.executionPlan.arguments,
                                              preparedActionID: prepared.id, taskID: taskID, authority: actionAuthority)
                        }
                    }
                    backingReturned = true
                    // P1-5: a run's artifacts — the reference and the link — ride with the
                    // task id so `AgentTaskManager.execute` can fold them into the result
                    // card. Same fold `LocalAgentBackend` applies to a single-tool task.
                    AgentArtifactLedger.capture(taskID: taskID, result: result)
                    return result
                }
            )
        } catch {
            // The runtime has already retained its own receipt. A throwing backing
            // can still have caused an effect; do not turn this storage gap into a
            // claim that nothing happened.
            if !completedJournalAccepted {
                throw AgentError.backendUnavailable((AgentTaskPersistenceResult.sqlFailed.diagnostic ?? "The task history could not be saved.") + " Check the result before trying again.")
            }
            throw error
        }
        // Preserve the runtime's verified receipt before reporting the missing primary
        // task fact. A completed effect is never converted into a retryable task success.
        guard completedJournalAccepted else {
            throw AgentError.backendUnavailable((AgentTaskPersistenceResult.sqlFailed.diagnostic ?? "The task history could not be saved.") + " Check the result before trying again.")
        }
        return executedResult
    }

    /// The Workspace runner, kept as the implementation for the eleven existing tools.
    @MainActor
    static func run(
        _ proposal: AgentProposal,
        policy: PermissionPolicy? = nil,
        cli: GoogleWorkspaceCLI = .shared,
        approvedByUser: Bool = false,
        receiptStore: ActionReceiptStore? = nil
    ) async throws -> AgentToolResult {
        // A persisted proposal is evidence of model intent, never approval. The only
        // caller allowed to set this bit is the UI approval path; read lookups continue
        // through the broker and may auto-run according to policy.
        if proposal.risk >= .modify && !approvedByUser {
            throw AgentError.permissionDenied("This action needs your approval before it can run.")
        }
        if let tool = AgentToolRegistry.shared.tool(named: proposal.tool),
           tool.namespace != .workspace {
            return try await run(
                proposal.tool,
                arguments: proposal.arguments,
                policy: policy ?? .fromSettings(),
                meetingID: proposal.meetingID,
                autoApproveReads: false,
                authority: approvedByUser ? .user : .systemDerived,
                permissionAlreadyGranted: approvedByUser
            )
        }
        guard let definition = proposal.definition else {
            throw AgentError.unknownTool(proposal.tool)
        }
        guard definition.risk == proposal.risk else {
            throw AgentError.permissionDenied("The proposal risk no longer matches the Workspace tool catalogue.")
        }
        // The Workspace path does not go through `run(_:arguments:…)`, so it needs the same
        // refusal: a proposal that has been sitting in `proposals.json` since before this
        // check existed can still be carrying "[Name]" in its recipient.
        if let problem = ToolCallValidation.problem(
            tool: AgentTool.workspace(definition), arguments: proposal.arguments
        ) {
            throw AgentError.permissionDenied(problem)
        }
        let workspaceTool = AgentTool.workspace(proposal.definition ?? WorkspaceTool(
            name: proposal.tool,
            summary: proposal.rationale,
            risk: proposal.risk,
            parameters: [],
            titleBuilder: { _ in proposal.tool },
            previewBuilder: nil
        ))
        let intent = ActionIntent(
            source: .meeting,
            authority: approvedByUser ? .user : .systemDerived,
            verb: workspaceTool.id,
            target: proposal.arguments["to"] ?? proposal.arguments["path"],
            arguments: proposal.arguments,
            risk: workspaceTool.risk,
            confidence: 1
        )
        return try await ActionOrchestrator.shared.execute(
            intent: intent,
            tool: workspaceTool,
            title: proposal.title,
            preparedContent: PreparedContent(
                title: proposal.title,
                body: proposal.messagePreview,
                visiblePlan: proposal.reviewPreview
            ),
            routing: ActionRouting(
                integration: "Google Workspace",
                resource: proposal.arguments["to"] ?? proposal.arguments["calendarId"],
                meetingID: proposal.meetingID
            ),
            steps: [workspaceTool.id],
            policy: policy ?? .fromSettings(),
            promptIfNeeded: false,
            permissionAlreadyGranted: approvedByUser,
            allowUnverifiedResult: workspaceTool.risk > .read,
            // Reuse the Runtime's existing injected writer. Its SelfTest constructor
            // and record boundary admit only safe temporary files; nil keeps normal shared ownership.
            receiptStore: receiptStore ?? .shared,
            // P1-21: this is the caller that can answer "did it go out", because it owns the
            // Workspace tools. Passing it is what turns a timed-out send into "I'm not sure"
            // with a read behind it, rather than into a failure the person retries.
            resolveUnknownOutcome: { prepared in
                await WorkspaceToolRunner.unknownOutcomeResult(proposal, preparedAction: prepared,
                    calendarEventID: proposal.tool == "create_event"
                        ? WorkspaceToolRunner.eventIdentifier(for: proposal.id) : nil, cli: cli)
            },
            fire: { prepared in
                var frozen = proposal
                frozen.arguments = prepared.executionPlan.arguments
                return try await WorkspaceToolRunner.run(frozen, cli: cli)
            }
        )
    }

    /// P1-19: the moment a workspace card names, from the catalogue's own date parameter.
    /// `MeetingAgent.startsAt(in:arguments:)` is the same rule over an `AgentTool`; this is the
    /// name-only form for the path that has one, so the two cannot drift into two parsers.
    private static func proposalStartsAt(toolName: String,
                                         arguments: [String: String]) -> Date? {
        guard let tool = WorkspaceTools.all.first(where: { $0.name == toolName })
        else { return nil }
        return MeetingAgent.startsAt(
            in: AgentTool.workspace(tool), arguments: arguments)
    }

    @MainActor
    private static func perform(
        _ tool: AgentTool,
        arguments: [String: String],
        preparedActionID: UUID,
        taskID: String? = nil,
        authority: ActionAuthority? = nil
    ) async throws -> AgentToolResult {
        switch tool.source {
        case .mcp, .composio:
            return try await MCPClientStore.shared.call(tool: tool, arguments: arguments)
        case .acp:
            throw AgentError.backendUnavailable("ACP tools run as tasks, not as immediate calls.")
        case .native:
            break
        }

        switch tool.namespace {
        case .workspace:
            if AppRuntimeEnvironment.isSelfTestActive, let cli = workspaceCLIForTesting {
                let proposal = AgentProposal(id: preparedActionID.uuidString, meetingID: UUID(), tool: tool.name,
                    arguments: arguments, rationale: "", accountTag: nil,
                    startsAt: proposalStartsAt(toolName: tool.name, arguments: arguments))
                return try await WorkspaceToolRunner.run(proposal, cli: cli)
            }
            let proposal = AgentProposal(
                id: preparedActionID.uuidString,
                meetingID: UUID(),
                tool: tool.name,
                arguments: arguments,
                rationale: "",
                // P1-19: the account and the moment this card names, so a card approved later
                // can notice that either has moved. See `AgentProposal` for why both are
                // optional and why a nil accountTag skips the check rather than refusing.
                // `GoogleWorkspaceCLI.shared` because this is the name/arguments entry point,
                // which has no CLI of its own to ask; the read is cached after the first call.
                accountTag: await GoogleSource.accountTag(),
                startsAt: proposalStartsAt(toolName: tool.name, arguments: arguments)
            )
            // §8.2's two-step ingestion consent: the first read from a newly connected
            // account runs look → show findings → ask, even under auto-allow reads. Where
            // nobody can answer — a scheduled run — the look does not happen at all, and the
            // refusal says so. A self-test must not raise a card over the person's screen
            // for an account it may legitimately hold, so the gate is skipped there.
            if tool.risk <= .read, !AppRuntimeEnvironment.isSelfTestActive,
               let account = await FirstIngestionGate.unreviewedWorkspaceAccount() {
                if authority?.isScheduled == true {
                    return WorkspaceToolResult(summary: FirstIngestionGate.noConsentPathLine(toolID: tool.id))
                }
                // The look happens first; the findings decide the card, not the idea of it.
                let looked = try await WorkspaceToolRunner.run(proposal)
                let approved = await PermissionGate.shared.ask(
                    FirstIngestionGate.consentRequest(
                        toolID: tool.id, account: account, findings: looked.summary))
                guard approved else {
                    return WorkspaceToolResult(summary: FirstIngestionGate.notUsedLine(toolID: tool.id))
                }
                FirstIngestionGate.shared.markReviewed(account: account, viaTool: tool.id)
                return looked
            }
            return try await WorkspaceToolRunner.run(proposal)
        case .meeting:
            return try MeetingToolExecutor.run(tool, arguments: arguments)
        case .computer:
            return try await ComputerToolExecutor.run(tool, arguments: arguments)
        case .filesystem:
            return try FilesystemExecutor.run(tool, arguments: arguments)
        case .shell:
            return try await ShellExecutor.run(tool, arguments: arguments)
        case .memory:
            var knowledge = KnowledgeIndexer.shared.recall
            if tool.name == "recall" { await knowledge?.prepare(for: arguments["query"] ?? "") }
            return try MemoryToolExecutor.run(tool, arguments: arguments, provenance: MemoryProvenance.current,
                                              knowledge: knowledge)
        case .knowledge:
            // Checked at the call, not only when planning: a routine's allowed tools outlive
            // the switch, and turning it off must stop the next run too.
            guard KnowledgeToolGate.mayRun, let context = KnowledgeIndexer.shared.toolContext else {
                throw KnowledgeToolError.off
            }
            // The assembler records the run's four steps itself, so it needs the task id the
            // search tools never do.
            if tool.id == AssemblerToolCatalogue.assembleID {
                return try await AssemblerToolExecutor.run(
                    tool, arguments: arguments, context: context,
                    graph: KnowledgeIndexer.shared.graph, taskID: taskID)
            }
            return try await KnowledgeToolExecutor.run(tool, arguments: arguments, context: context)
        case .skills:
            // Same rule as knowledge: the switch is checked at the call, not only when the
            // planner was told the tool existed.
            return try await SkillToolExecutor.run(tool, arguments: arguments)
        case .schedule:
            return try await ScheduleToolExecutor.run(
                tool, arguments: arguments, sessionID: AgentSession.shared.sessionID)
        case .browser:
            let result = try await BrowserExecutor.run(tool, arguments: arguments)
            if tool.risk > .read {
                let noAction = ["No snapshot", "Snapshot id", "Snapshot no longer", "Browser is not", "not a browser"]
                if noAction.contains(where: { result.summary.localizedCaseInsensitiveContains($0) }) {
                    throw AgentError.backendUnavailable(result.summary)
                }
            }
            return result
        case .github, .notion, .slack, .mcp:
            throw AgentError.noIntegration(tool.id)
        }
    }
}
