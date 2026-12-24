import Foundation
import AppKit
import Darwin

/// Shared Judge → Verify → Prepare → Permission → Fire → Verify Result runtime. Executors
/// provide only the already prepared fire closure; they cannot expand the approved plan.
@MainActor
final class ActionOrchestrator {
    static let shared = ActionOrchestrator()

    init() {}

    // SAME synchronous post-backing boundary, diagnostics only. No normal observer or await.
    var resultVerificationBoundaryForTesting: ((UUID) -> Void)?
    var resultVerificationRootForTesting: URL?
    @discardableResult
    func setResultVerificationBoundaryForTesting(root: URL, _ observe: ((UUID) -> Void)?) -> Bool {
        let safe = root.resolvingSymlinksInPath().standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        var directory: ObjCBool = false
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-task-worker-attempt",
              root.isFileURL, root.standardizedFileURL.path == safe.path,
              safe.path.hasPrefix(temporary.path + "/"), !safe.pathComponents.contains("Application Support"),
              FileManager.default.fileExists(atPath: safe.path, isDirectory: &directory), directory.boolValue,
              resultVerificationBoundaryForTesting == nil || resultVerificationRootForTesting == safe else { return false }
        resultVerificationBoundaryForTesting = observe
        resultVerificationRootForTesting = observe == nil ? nil : safe
        return true
    }

    /// Backends with a nested protocol (ACP) can attach permission/update events to the
    /// already persisted prepared action without inventing a second receipt format.
    func appendExternalEvent(actionID: UUID, stage: ActionReceiptStatus, detail: String) {
        guard var receipt = ActionReceiptStore.shared.receipt(for: actionID) else { return }
        receipt.status = stage
        receipt.events.append(ActionReceiptEvent(stage: stage, detail: detail))
        _ = ActionReceiptStore.shared.record(receipt)
    }

    func execute(
        intent: ActionIntent,
        tool: AgentTool,
        title: String,
        preparedContent: PreparedContent? = nil,
        routing: ActionRouting,
        steps: [String] = [],
        policy: PermissionPolicy,
        promptIfNeeded: Bool,
        permissionAlreadyGranted: Bool = false,
        allowUnverifiedResult: Bool = false,
        voiceApprovalBridge: TaskBridge? = nil,
        voiceApprovalGeneration: Int? = nil,
        voiceApprovalRevision: Int? = nil,
        isStillValid: (@MainActor @Sendable () async -> Bool)? = nil,
        /// An explicitly isolated fixture uses the existing receipt writer on disk.
        /// Normal callers keep the same shared receipt store.
        receiptStore: ActionReceiptStore = .shared,
        /// IM-12: where the turn came from. Nil (the default every existing caller
        /// keeps) is local policy as before; a remote origin narrows the broker's
        /// answers without changing the authority.
        origin: ActionOriginContext? = nil,
        /// P1-21: how to find out whether a write that never answered actually went out.
        ///
        /// A parameter rather than a call into the Workspace runner from here, because this
        /// function knows nothing about Gmail or Drive and the caller that *can* answer is the
        /// one that owns the tool. It is also the only shape that cannot grow a second answer:
        /// either a caller supplies the read or the outcome stays unknown and the person is
        /// asked, and there is no default that guesses.
        resolveUnknownOutcome: (@MainActor @Sendable (PreparedAction) async -> AgentToolResult)? = nil,
        fire: @escaping @MainActor (PreparedAction) async throws -> AgentToolResult
    ) async throws -> AgentToolResult {
        // Nobody is present for a scheduled run, so nothing may wait on a person: a
        // decision that would ask records `waitingPermission` and throws instead.
        let promptIfNeeded = promptIfNeeded && !intent.authority.isScheduled
        let preparedID = UUID()
        var receipt = ActionReceipt(
            actionID: preparedID, intent: intent, source: intent.source,
            authority: intent.authority, toolID: tool.id, meetingID: routing.meetingID,
            taskID: routing.taskID
        )
        if let context = TaskEventJournal.current, context.taskID == routing.taskID,
           context.isStillValid != nil, context.attempt > 0, let owner = context.leaseOwner {
            receipt.taskAttempt = context.attempt
            receipt.taskLeaseOwner = owner
        }
        @discardableResult
        func add(_ stage: ActionReceiptStatus, _ detail: String) -> Bool {
            // ACP can append nested permission events while `fire` is suspended. Merge
            // them before writing the next stage so the outer receipt does not erase
            // evidence of what the coding agent asked the user to approve.
            if let stored = receiptStore.receipt(for: receipt.actionID) {
                let known = Set(receipt.events.map(\.id))
                receipt.events.append(contentsOf: stored.events.filter { !known.contains($0.id) })
            }
            receipt.status = stage
            receipt.events.append(ActionReceiptEvent(stage: stage, detail: detail))
            let admitted = receiptStore.record(receipt)
            if !admitted, let observed = receiptStore.sourceObservation {
                if AppRuntimeEnvironment.isSelfTestActive {
                    SelfTest.diagnostic("RECEIPT_SOURCE_DIAGNOSTIC: load=\(observed.loadQuality.rawValue) writeCheck=\(observed.lastWriteSourceCheck.rawValue)")
                }
                Log.agent.debug("Receipt save refused: load \(observed.loadQuality.rawValue, privacy: .public), last source check \(observed.lastWriteSourceCheck.rawValue, privacy: .public)")
            }
            return admitted
        }
        add(.judged, "\(intent.source.rawValue) intent for \(tool.id)")

        do {
            guard intent.confidence >= 0, intent.confidence <= 1 else {
                throw AgentError.permissionDenied("The action confidence was invalid.")
            }
            guard intent.risk == tool.risk else {
                throw AgentError.permissionDenied("The action risk changed before execution.")
            }
            let memoryReviewWrite = tool.namespace == .memory && intent.authority == .memoryReview
            if tool.risk >= .modify, intent.authority != .user, !memoryReviewWrite {
                add(.denied, "Only the user's microphone or explicit approval can authorize a mutation.")
                throw AgentError.permissionDenied("Only the user can authorize this action.")
            }
            add(.verified, "Target and authority verified")

            var prepared = PreparedAction(
                id: preparedID, intentID: intent.id, title: title,
                preparedContent: preparedContent, routing: routing,
                executionPlan: ActionExecutionPlan(toolID: tool.id, arguments: intent.arguments, steps: steps),
                evidence: intent.evidence, risk: tool.risk, status: .prepared
            )
            receipt.preparedAction = prepared
            if !add(.prepared, title), !AppRuntimeEnvironment.isSelfTestActive {
                throw AgentError.backendUnavailable("Could not save the prepared action; it was not run.")
            }

            let restoredRequest = TaskEventJournal.current.flatMap { context -> PermissionRequest? in
                guard permissionAlreadyGranted, context.taskID == routing.taskID,
                      context.restoredPermission?.taskID == routing.taskID,
                      context.restoredPermission?.toolID == tool.id else { return nil }
                return context.restoredPermission
            }
            let decision = await PermissionBroker.shared.authorize(
                tool, arguments: intent.arguments, policy: policy,
                scope: await PermissionScopeResolver.inferredAsync(tool: tool, arguments: intent.arguments),
                meetingID: routing.meetingID, taskID: routing.taskID,
                authority: intent.authority,
                trigger: restoredRequest?.trigger ?? Self.trigger(for: intent),
                // This prerequisite projects source-generated mail descriptors only.
                // Legacy transcript/schedule values remain in their original receipt/trigger,
                // never copied into the new permission metadata collection.
                evidence: intent.evidence.filter {
                    $0.kind == "mail" && $0.source == "mail" && $0.id == "mail:" + $0.value
                },
                origin: origin
            )
            switch decision {
            case .deny(let reason):
                add(.denied, reason)
                throw AgentError.permissionDenied(reason)
            case .ask(let request), .askLocal(let request):
                if !permissionAlreadyGranted,
                   let context = TaskEventJournal.current, context.taskID == request.taskID,
                   let capture = context.capturePermission {
                    // Keep the exact producer's request and review, not a title from
                    // which a restarted manager would have to invent an action.
                    let review = ToolCallReviewStore.shared.begin(request)
                    guard capture(request, origin, review) else {
                        throw AgentError.backendUnavailable("The approval could not be saved. The action was not run.")
                    }
                }
                // `.askLocal` is IM-12's band 3 (require the Mac's own card). Today
                // this arm is exactly `.ask` — every approval in this build already is
                // a Mac card. IM-13 must NOT satisfy an `.askLocal` request from the
                // phone: an iMessage approval for a require-local action is the
                // destructive-action-by-text-message bug wearing a workflow.
                guard permissionAlreadyGranted || promptIfNeeded else {
                    add(.waitingPermission, request.title)
                    throw AgentError.needsPermission(request.title)
                }
                if !permissionAlreadyGranted {
                    guard await PermissionGate.shared.ask(request, voiceBridge: voiceApprovalBridge,
                                                          voiceGeneration: voiceApprovalGeneration, voiceRevision: voiceApprovalRevision) else {
                        add(.denied, "Permission dismissed")
                        ToolCallReviewStore.shared.remove(id: request.id)
                        throw AgentError.permissionDenied("You dismissed \(request.title).")
                    }
                }
                // What the user approved is what is on the card, which is not necessarily
                // what the model proposed: a missing recipient they typed, or an invented
                // address they replaced, has to be the thing that actually runs. The card
                // refuses to approve while anything is unanswered, so an argument set that
                // arrives here is complete by construction.
                var approvalNote = permissionAlreadyGranted ? "Approved by action card" : "Approved by user"
                if let review = ToolCallReviewStore.shared.review(id: request.id) {
                    if review.wasEdited {
                        // Merged, not replaced. The card deliberately leaves the
                        // underscore-prefixed arguments out of its fields — they are
                        // machinery, not something to approve — and `_browserBackend` and
                        // `_authorizedPageURL` are precisely the authorization the executor
                        // pinned *before* this card went up. Replacing the whole set with
                        // the card's fields dropped them, and browser.click then acted on
                        // whichever tab resolved afterwards instead of the one the user was
                        // shown. Anything the user can see still wins, including clearing it.
                        prepared.executionPlan.arguments =
                            review.executionArguments(mergedOver: intent.arguments)
                        receipt.preparedAction = prepared
                        approvalNote = review.auditNote
                    }
                    ToolCallReviewStore.shared.remove(id: request.id)
                }
                guard add(.approved, approvalNote) else {
                    throw AgentError.backendUnavailable("Could not save action approval; it was not run.")
                }
            case .allow:
                guard add(.approved, "Existing permission policy") else {
                    throw AgentError.backendUnavailable("Could not save action permission; it was not run.")
                }
            }

            // A timed-out tool loop cancels its child without waiting for it to unwind. Do
            // this check after every permission await so a late approval cannot fire a stale
            // prepared action after the caller has moved on.
            try Task.checkCancellation()
            if let isStillValid, !(await isStillValid()) { throw CancellationError() }
            try Task.checkCancellation()
            guard add(.fired, title) else {
                throw AgentError.backendUnavailable("Could not save action execution; it was not run.")
            }
            let result = try await fire(prepared)
            // P6-06 §2.4.1: SAME linked receipt retains the returned scoped path before
            // readback. This is historical evidence, never permission to retry the mutation.
            if tool.namespace == .filesystem, tool.risk >= .modify {
                receipt.result = result.summary
                if let reference = result.reference { receipt.artifacts.append(reference) }
                if let link = result.link?.absoluteString { receipt.artifacts.append(link) }
                guard add(.verifying, "Scoped filesystem mutation returned; checking the result") else {
                    // The mutation already ran. Keep committed fired evidence and prevent
                    // catch from inventing a failed-action rewrite or successful delivery.
                    receipt.status = .couldNotVerify
                    throw AgentError.backendUnavailable(
                        "The action ran, but its result could not be saved. Check it before trying again.")
                }
            }
            if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-task-worker-attempt",
               let root = resultVerificationRootForTesting,
               let reference = result.reference, reference.hasPrefix(root.path + "/"),
               let context = TaskEventJournal.current, context.taskID == routing.taskID,
               context.receiptStore === receiptStore, context.isStillValid != nil {
                resultVerificationBoundaryForTesting?(prepared.id)
            }
            guard let verification = await Self.verifyResult(
                tool: tool, arguments: prepared.executionPlan.arguments, result: result
            ) else {
                add(.couldNotVerify, "The executor returned no evidence that the side effect completed")
                if allowUnverifiedResult {
                    receipt.result = result.summary
                    if let reference = result.reference { receipt.artifacts.append(reference) }
                    if let link = result.link?.absoluteString { receipt.artifacts.append(link) }
                    receipt.verification = "Unverified; inspect the target before retrying"
                    receipt.completedAt = Date()
                    guard receiptStore.record(receipt) else {
                        throw AgentError.backendUnavailable(
                            "The action ran, but its result could not be saved. Check it before trying again.")
                    }
                    return AgentToolResult(
                        summary: result.summary + "\nNext Notes could not independently verify the effect. Inspect the target before retrying.",
                        reference: result.reference,
                        link: result.link
                    )
                }
                throw AgentError.backendUnavailable("The action ran, but its result could not be verified.")
            }
            receipt.result = result.summary
            if !(tool.namespace == .filesystem && tool.risk >= .modify) {
                if let reference = result.reference { receipt.artifacts.append(reference) }
                if let link = result.link?.absoluteString { receipt.artifacts.append(link) }
            }
            receipt.verification = verification
            receipt.completedAt = Date()
            guard add(.completed, receipt.verification ?? "Verified") else {
                // The backing already ran. Preserve the last committed receipt stage
                // (.verifying for a scoped mutation), without labelling the action .failed.
                receipt.status = .couldNotVerify
                throw AgentError.backendUnavailable(
                    "The action ran, but its result could not be saved. Check it before trying again.")
            }
            return result
        } catch let error as AgentError {
            switch error {
            case .needsPermission:
                break
            default:
                if receipt.status != .denied && receipt.status != .couldNotVerify {
                    add(.failed, error.localizedDescription)
                }
            }
            throw error
        } catch {
            // P1-21: after `.fired`, the question is not "did it fail" but "does this error
            // prove nothing was sent". Only four do, and they are the ones
            // `WorkspaceCLIError.outcomeIsKnown` names; everything else left the Mac and came
            // back silent, which is `.outcomeUnknown` and not `.failed`. A read never lands
            // here in that state — nothing was created by asking.
            let status = Self.status(forThrown: error, afterFiring: receipt.status == .fired
                                     || receipt.status == .outcomeUnknown
                                     || receipt.status == .completed)
            add(status, error.localizedDescription)
            // The write left and nothing came back. Ask whatever can answer, and return its
            // sentence rather than throwing: a thrown error is rendered as a failure, and that
            // is the claim this whole task exists to stop the app making.
            if status == .outcomeUnknown, let resolve = resolveUnknownOutcome,
               let prepared = receipt.preparedAction {
                try Task.checkCancellation()
                let resolved = await resolve(prepared)
                try Task.checkCancellation()
                if let isStillValid, !(await isStillValid()) { throw CancellationError() }
                // Only the exact calendar read introduced here supplies reconciled evidence.
                // Other resolver contracts retain their existing unknown semantics.
                if tool.namespace == .workspace, tool.name == "create_event",
                   let verification = await Self.verifyResult(tool: tool,
                       arguments: prepared.executionPlan.arguments, result: resolved) {
                    receipt.result = resolved.summary
                    receipt.verification = verification
                    if let reference = resolved.reference { receipt.artifacts.append(reference) }
                    receipt.completedAt = Date()
                    guard add(.completed, verification) else {
                        throw AgentError.backendUnavailable(
                            "The action ran, but its result could not be saved. Check it before trying again.")
                    }
                }
                return resolved
            }
            throw error
        }
    }

    /// P1-21: the one place the unknown-outcome rule is decided.
    ///
    /// `afterFiring` is the receipt's own state rather than a flag threaded down, because the
    /// receipt is the record of what happened: a throw before `.fired` is an ordinary failure
    /// whatever it is. Static and pure so the rule can be pinned without a runtime.
    static func status(forThrown error: Error, afterFiring: Bool) -> ActionReceiptStatus {
        guard afterFiring else { return .failed }
        // PL-09: the Mac's own Mail and Calendar say, in the error itself, whether anything was
        // sent: only "Mail was told and did not confirm" is unknown.
        if let mac = error as? MacWorkspaceError { return mac.outcomeIsKnown ? .failed : .outcomeUnknown }
        guard let cli = error as? WorkspaceCLIError else { return .failed }
        return cli.outcomeIsKnown ? .failed : .outcomeUnknown
    }

    /// Where the card's "why" line comes from.
    ///
    /// Deliberately conservative. The old copy said "You said this." on every card, which
    /// is true of a request the user spoke and a lie about a call a model produced while
    /// chewing on a transcript — and the second kind is exactly the one worth reading
    /// twice. Anything without a quotable trigger says so.
    static func trigger(for intent: ActionIntent) -> ToolCallTrigger {
        let transcript = intent.evidence.first { $0.kind == "transcript" }?.value
        switch intent.source {
        case .meeting:
            return .saidInMeeting(transcript ?? "", speaker: nil, at: nil)
        case .scheduled:
            return .routine(intent.evidence.first { $0.kind == "schedule" }?.value ?? "A routine")
        case .agent:
            if let transcript { return .youSaid(transcript) }
            let said = AgentSession.shared.messages.last { $0.role == "user" }?.text ?? ""
            return said.isEmpty ? .unattributed : .youSaid(said)
        default:
            return transcript.map { ToolCallTrigger.youSaid($0) } ?? .unattributed
        }
    }

    /// A routine's write, prepared and never fired (Part 3, authority 4).
    ///
    /// The run has `.scheduled` authority, which `execute` refuses for anything of `.modify`
    /// risk or higher — that rule stays exactly as it is. So a routine does not go through
    /// `execute` for a write at all: it freezes the exact plan here, the receipt ends in
    /// `waitingPermission`, and the user approves it later from a notification or the
    /// Routines view. That approval is user authority and goes through `execute` like any
    /// other request. Nothing here calls `PermissionGate` or the tool's executor.
    func draft(
        intent: ActionIntent,
        tool: AgentTool,
        title: String,
        preparedContent: PreparedContent? = nil,
        routing: ActionRouting,
        steps: [String] = []
    ) throws -> PreparedAction {
        let preparedID = UUID()
        var receipt = ActionReceipt(
            actionID: preparedID, intent: intent, source: intent.source,
            authority: intent.authority, toolID: tool.id, meetingID: routing.meetingID,
            taskID: routing.taskID
        )
        func add(_ stage: ActionReceiptStatus, _ detail: String) -> Bool {
            receipt.status = stage
            receipt.events.append(ActionReceiptEvent(stage: stage, detail: detail))
            return ActionReceiptStore.shared.record(receipt)
        }
        _ = add(.judged, "\(intent.source.rawValue) intent for \(tool.id)")
        guard intent.risk == tool.risk, tool.risk >= .modify, intent.authority.isScheduled else {
            _ = add(.denied, "Only an unattended routine's write is drafted.")
            throw AgentError.permissionDenied("Only an unattended routine's write is drafted.")
        }
        _ = add(.verified, "Within the routine's allowed tools; unattended authority cannot execute it")
        var prepared = PreparedAction(
            id: preparedID, intentID: intent.id, title: title,
            preparedContent: preparedContent, routing: routing,
            executionPlan: ActionExecutionPlan(toolID: tool.id, arguments: intent.arguments, steps: steps),
            evidence: intent.evidence, risk: tool.risk, status: .awaitingPermission
        )
        receipt.preparedAction = prepared
        guard add(.prepared, title), add(.waitingPermission, "Draft awaiting the user's approval") else {
            throw AgentError.backendUnavailable("Could not save the draft's receipt; nothing was prepared.")
        }
        prepared.status = .awaitingPermission
        return prepared
    }

    /// A success sentence is not proof that a mutation happened. Read-only tools can be
    /// verified by their returned content; consequential tools need a resource reference or
    /// link supplied by the integration. Unknown mutation results fail closed.
    static func verifyResult(
        tool: AgentTool, arguments: [String: String], result: AgentToolResult
    ) async -> String? {
        let summary = result.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        // ACP confirms a protocol session, but exposes no provider resource or diff. Keep
        // that distinction explicit so a successful reply cannot be mistaken for proof that
        // a coding side effect landed.
        if tool.id == "mcp.acp_session" { return result.verification }
        if tool.risk <= .read { return "Read result returned" }
        // Memory writes read the entry back from the store before returning.
        if tool.namespace == .memory { return result.verification }
        // Schedule writes read the record back from agent-schedules.json.
        if tool.namespace == .schedule { return result.verification }

        if tool.namespace == .filesystem {
            if tool.name == "delete" {
                guard let path = arguments["path"].map({ ($0 as NSString).expandingTildeInPath }) else {
                    return nil
                }
                return FileManager.default.fileExists(atPath: path)
                    ? nil : "Source file is absent after moving it to the Trash"
            }
            guard let path = result.reference,
                  FileManager.default.fileExists(atPath: path) else { return nil }
            if tool.name == "move" {
                guard let source = arguments["from"].map({ ($0 as NSString).expandingTildeInPath }),
                      !FileManager.default.fileExists(atPath: source) else { return nil }
            }
            return "Filesystem readback found \(path)"
        }

        if tool.namespace == .shell, tool.name == "run" {
            guard result.reference != nil, summary.contains("status: completed"),
                  summary.contains("exit: 0") else { return nil }
            return "Shell completed with exit code 0"
        }

        if tool.namespace == .browser {
            let observedURL: String?
            // This diagnostic readback is the same admitted authored page binding used
            // before permission. It never reaches an owner tab or claims native DOM evidence.
            let fixture = AppRuntimeEnvironment.isSelfTestActive
                ? await AgentToolExecutor.browserPageReadbackForTesting() : (isFixture: false, url: nil as String?)
            if fixture.isFixture {
                observedURL = fixture.url
            } else if arguments["_browserBackend"] == "cdp" {
                observedURL = await BrowserCDPClient.targetURL(for: tool, arguments: arguments)
            } else {
                observedURL = BrowserToolExecutor.currentURL()
            }
            if tool.risk <= .read {
                return observedURL == nil ? nil : "Browser target read back"
            }
            if tool.name == "navigate" || tool.name == "download",
               let requested = arguments["url"], let observedURL,
               let expected = URLComponents(string: requested),
               let observed = URLComponents(string: observedURL),
               expected.scheme == observed.scheme,
               expected.host == observed.host,
               expected.path == observed.path,
               expected.query == observed.query {
                return "Browser destination read back"
            }
            // The browser executor compares a post-action DOM/URL to its pre-action
            // snapshot, or reads the exact value of a filled control. An unchanged page
            // is inconclusive even when Runtime.evaluate reported success.
            if tool.name == "purchase" {
                // The cap gate either threw (over cap, so nothing ran) or returned a
                // receipt carrying a verification string. A purchase receipt without
                // one fails closed: money out is never "verified" by a success
                // sentence alone. The receipt reference joins the run's artifacts in
                // `execute`, alongside any link.
                return result.verification
            }
            return result.verification
        }

        if tool.namespace == .computer {
            // A generic successful AX press or a nonempty later tree proves nothing.
            // set_text reads the target value; click compares the window state.
            if tool.name == "focus" || tool.name == "open_app",
               let name = arguments["name"], !name.isEmpty {
                for attempt in 0..<4 {
                    if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
                    let matched: Bool
                    if tool.name == "focus" {
                        matched = NSWorkspace.shared.frontmostApplication.map {
                            $0.localizedName?.localizedCaseInsensitiveContains(name) == true
                                || $0.bundleIdentifier?.localizedCaseInsensitiveContains(name) == true
                        } ?? false
                    } else {
                        matched = NSWorkspace.shared.runningApplications.contains {
                            $0.localizedName?.localizedCaseInsensitiveContains(name) == true
                                || $0.bundleIdentifier?.localizedCaseInsensitiveContains(name) == true
                        }
                    }
                    if matched {
                        return tool.name == "focus"
                            ? "Requested application is frontmost"
                            : "Requested application is running"
                    }
                }
            }
            return result.verification
        }

        if tool.namespace == .workspace {
            guard let reference = result.reference, !reference.isEmpty else { return nil }
            // The runner uses the same approved account to read back the exact
            // message, event, file or document after the write.
            return result.verification
        }

        if result.reference != nil || result.link != nil {
            return "Integration returned a resource reference"
        }
        return nil
    }

    @MainActor
    @discardableResult
    static func runSelfTest() async -> Bool {
        let meeting = UUID()
        let intent = ActionIntent(
            source: .meeting, authority: .otherParticipant, verb: "send_file",
            target: "Sarah", arguments: ["file": "Enclosure_v17.step"],
            evidence: [ActionContextReference(kind: "transcript", value: "Sarah asked")],
            risk: .send, confidence: 1
        )
        let tool = AgentTool.native(namespace: .workspace, name: "selftest.send", description: "test", risk: .send)
        let routing = ActionRouting(integration: "test", meetingID: meeting)
        let probe = ActionOrchestrator()
        var deniedFireCalled = false
        let denied: Bool
        do {
            _ = try await probe.execute(
                intent: intent,
                tool: tool,
                title: "Send Enclosure_v17.step to Sarah",
                routing: routing,
                policy: .denyMutations,
                promptIfNeeded: false,
                fire: { _ in
                    deniedFireCalled = true
                    return AgentToolResult(summary: "must not fire", reference: "unexpected")
                }
            )
            denied = false
        } catch let error as AgentError {
            if case .permissionDenied = error {
                denied = true
            } else {
                denied = false
            }
        } catch {
            denied = false
        }
        let readTool = AgentTool.native(
            namespace: .meeting, name: "selftest.read", description: "test", risk: .read
        )
        let readIntent = ActionIntent(
            source: .agent, authority: .user, verb: readTool.id, risk: .read, confidence: 1
        )
        var firedPlan: PreparedAction?
        let completed: Bool
        do {
            let result = try await probe.execute(
                intent: readIntent,
                tool: readTool,
                title: "Read meeting context",
                routing: ActionRouting(taskID: "selftest"),
                policy: .selfTest,
                promptIfNeeded: false,
                fire: { prepared in
                    firedPlan = prepared
                    return AgentToolResult(summary: "context read")
                }
            )
            completed = result.summary == "context read"
        } catch {
            completed = false
        }
        let frozenPlan = firedPlan?.executionPlan.toolID == readTool.id
            && firedPlan?.executionPlan.arguments.isEmpty == true
        let mutationTool = AgentTool.native(
            namespace: .filesystem, name: "selftest.mutation", description: "test", risk: .modify
        )
        let mutationIntent = ActionIntent(
            source: .agent, authority: .user, verb: mutationTool.id,
            arguments: ["path": "/tmp/action-runtime-selftest"], risk: .modify, confidence: 1
        )
        var mutationFired = false
        let mutationReturned: Bool
        do {
            _ = try await probe.execute(
                intent: mutationIntent,
                tool: mutationTool,
                title: "Unverifiable mutation",
                routing: ActionRouting(taskID: "selftest"),
                policy: .selfTest,
                promptIfNeeded: false,
                permissionAlreadyGranted: true,
                allowUnverifiedResult: true,
                fire: { _ in
                    mutationFired = true
                    return AgentToolResult(summary: "mutation completed")
                }
            )
            mutationReturned = true
        } catch {
            mutationReturned = false
        }
        let mutationReceipt = ActionReceiptStore.shared.receipt(forIntent: mutationIntent.id)
        let workspaceWrite = AgentTool.native(
            namespace: .workspace, name: "create_event", description: "test", risk: .write
        )
        let unverifiedWorkspace = await Self.verifyResult(
            tool: workspaceWrite, arguments: [:],
            result: AgentToolResult(summary: "Created event", reference: "event-1")
        )
        let verifiedWorkspace = await Self.verifyResult(
            tool: workspaceWrite, arguments: [:],
            result: AgentToolResult(
                summary: "Created event", reference: "event-1",
                verification: "Read back the event title and scheduled time"
            )
        )
        let computerClick = AgentTool.native(
            namespace: .computer, name: "click", description: "test", risk: .modify
        )
        let unverifiedClick = await Self.verifyResult(
            tool: computerClick, arguments: ["id": "1.2"],
            result: AgentToolResult(summary: "Clicked element 1.2")
        )
        let acpTool = AgentTool.native(
            namespace: .mcp, name: "acp_session", description: "test", risk: .privileged
        )
        let unverifiedACP = await Self.verifyResult(
            tool: acpTool, arguments: [:],
            result: AgentToolResult(summary: "ACP completed", reference: "file.swift")
        )
        let island = IslandState.shared
        island.apply(.agentListening(transcript: "foreground", level: 0))
        island.showBackgroundAgentWork(title: "background task")
        let backgroundPreservedForeground: Bool
        if case .agentListening(let transcript, _) = island.kind {
            backgroundPreservedForeground = transcript == "foreground"
        } else {
            backgroundPreservedForeground = false
        }
        island.apply(.hidden)
        let finalOK = denied && !deniedFireCalled && completed && frozenPlan
            && mutationReturned && mutationFired && mutationReceipt?.status == .couldNotVerify
            && unverifiedWorkspace == nil && verifiedWorkspace != nil
            && unverifiedClick == nil && unverifiedACP == nil
            && ACPWorkspaceVerification.runSelfTest()
            && backgroundPreservedForeground
            && intent.authority != .user && routing.meetingID == meeting && tool.risk == .send
        return finalOK
    }
}

/// Background work may report progress, but must not steal the island from a foreground
/// voice turn. This lives beside the action runtime so every background backend uses one
/// policy rather than each ACP/local implementation making its own UI decision.
extension IslandState {
    @MainActor
    var hasForegroundVoiceActivity: Bool {
        switch kind {
        case .agentListening, .agentWorking, .agentReply: true
        default: false
        }
    }

    @MainActor
    func showBackgroundAgentWork(title: String) {
        guard IslandOwnership.mayWrite("ActionRuntime.showBackgroundAgentWork0") else { return }
        guard !hasForegroundVoiceActivity, PermissionGate.shared.pending == nil else { return }
        showAgentWork(title: title)
    }

    @MainActor
    func showBackgroundAgentReply(_ text: String) {
        guard IslandOwnership.mayWrite("ActionRuntime.showBackgroundAgentReply1") else { return }
        guard !hasForegroundVoiceActivity, PermissionGate.shared.pending == nil else { return }
        showAgentReply(text)
    }
}
