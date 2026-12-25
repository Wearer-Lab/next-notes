#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import NextNotesCore

/// `--selftest-tool-review`: the approval card cannot present an invented value as fact,
/// and cannot offer Approve while something required is missing.
///
/// Four fixture calls — complete, missing recipient, placeholder email, invented attendee —
/// walked end to end: the review that is built from each, the state of every field, whether
/// Approve is live, what the gate does when it is pressed anyway, and what the executor's
/// own validation says about the same arguments arriving from somewhere that never drew a
/// card.
///
/// It fails, rather than passing quietly, when an invented value comes back confirmed or a
/// half-filled call comes back ready — which is the failure this whole workstream is about,
/// and the one a probe that only checked "did a review get built" would sail past.
enum ToolCallReviewSelfTest {

    @MainActor
    @discardableResult
    static func run() async -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        guard let sendEmail = WorkspaceTools.tool(named: "send_email").map(AgentTool.workspace),
              let createEvent = WorkspaceTools.tool(named: "create_event").map(AgentTool.workspace)
        else {
            print("TOOL_REVIEW_WRONG: the Workspace catalogue no longer has send_email/create_event")
            print("TOOL_REVIEW_FAILED")
            return false
        }

        // The meeting everything below is judged against: Marie was really there, with a
        // real address, and the deck was really asked for.
        var context = ToolCallContext.empty
        context.userWords = "Send the deck to marie.dupont@acme.com before Friday."
        context.transcript = """
            Marie: can you send me the deck when you get a chance?
            You: yes, I will send the deck to marie.dupont@acme.com before Friday.
            """
        context.attendees = ["marie.dupont@acme.com", "sam@acme.com"]
        context.people = ["Marie Dupont", "Sam Okonjo"]
        context.knownEmails = ["marie.dupont@acme.com", "sam@acme.com"]

        // MARK: 1 — complete

        let complete = ToolCallReviewBuilder.review(
            id: "fixture-complete", tool: sendEmail,
            arguments: [
                "to": "marie.dupont@acme.com",
                "subject": "The deck",
                "body": "Hi Marie, here is the deck we talked about. Thanks!",
            ],
            trigger: .youSaid("send the deck to marie.dupont@acme.com"),
            context: context
        )
        check("a complete call was not ready to run", complete.isReadyToRun)
        check("a complete call still reported something needed", complete.needsSummary == nil)
        check("a complete call reported a blocker", complete.blockers.isEmpty)
        check(
            "a confirmed recipient was not marked as confirmed",
            complete.field("to")?.provenance.isConfirmed == true
        )
        check(
            "the title did not name the recipient in plain language",
            complete.title == "Send an email to Marie Dupont"
        )
        check(
            "the why line did not quote what the user actually said",
            complete.why.contains("You said") && complete.why.contains("send the deck")
        )
        check(
            "a complete call did not pass its arguments through",
            complete.arguments["to"] == "marie.dupont@acme.com"
        )
        check(
            "a body was not offered as the previewable field",
            complete.previewField == "body"
        )

        // MARK: 2 — missing recipient

        let missing = ToolCallReviewBuilder.review(
            id: "fixture-missing", tool: sendEmail,
            arguments: ["subject": "The deck", "body": "Here is the deck."],
            trigger: .youSaid("send the deck"),
            context: context
        )
        check("a call with no recipient was ready to run", !missing.isReadyToRun)
        check(
            "a missing recipient did not appear as a field at all",
            missing.field("to") != nil
        )
        check(
            "a missing recipient was not reported as missing",
            missing.field("to")?.problem == .missing
        )
        check(
            "a missing recipient was reported as confirmed",
            missing.field("to")?.provenance.isConfirmed == false
        )
        check(
            "the card did not ask who it should go to",
            missing.field("to")?.statusLine == "Who should this go to?"
        )
        check("the collapsed line did not count what was needed", missing.needsSummary == "1 thing needed")
        check(
            "a missing recipient was silently filled in from the attendees",
            missing.arguments["to"] == nil
        )

        // The island card built from that state must not offer Approve.
        let islandCard = IslandProposal(
            id: missing.id, title: missing.title, detail: missing.why, meetingID: nil,
            needsReview: true, canExecute: false, needsCount: missing.blockers.count)
        check("the island offered Approve for a half-filled call",
              islandCard.leadAction == .review)
        check("the island card did not say how many answers were owed",
              islandCard.needsSummary == "1 thing needed")

        // MARK: 3 — placeholder email

        let placeholder = ToolCallReviewBuilder.review(
            id: "fixture-placeholder", tool: sendEmail,
            arguments: [
                "to": "john.doe@example.com",
                "subject": "The deck",
                "body": "Hi [Name], here is the deck.",
            ],
            trigger: .unattributed,
            context: context
        )
        check("a placeholder recipient was ready to run", !placeholder.isReadyToRun)
        check(
            "john.doe@example.com was not recognised as a stand-in",
            placeholder.field("to")?.problem == .placeholder
        )
        check(
            "a body addressed to [Name] was treated as ready to send",
            placeholder.field("body")?.problem == .placeholder
        )
        check(
            "a placeholder was reported as confirmed",
            placeholder.field("to")?.provenance.isConfirmed == false
        )
        check(
            "an unattributed call still claimed the user had asked for it",
            !placeholder.why.contains("You said")
        )
        for value in ["[Name]", "TBD", "unknown", "N/A", "<insert date>", "{{name}}",
                      "jane.doe@example.org", "(555) 555-0134", "___"] {
            check("\u{201c}\(value)\u{201d} was not recognised as a stand-in",
                  ToolCallInspector.isPlaceholder(value, kind: .text))
        }
        for value in ["Marie Dupont", "marie.dupont@acme.com", "The Q3 deck", "+33 6 12 34 56 78",
                      // A real person on a documentation domain. Refusing every
                      // example.com address outright rejects invites that genuinely use
                      // one and still misses an invented address at a real domain, so this
                      // one goes to grounding rather than to the string check.
                      "sam@example.com"] {
            check("\u{201c}\(value)\u{201d} was wrongly called a stand-in",
                  !ToolCallInspector.isPlaceholder(value, kind: .text))
        }
        var withSam = context
        withSam.attendees.append("sam@example.com")
        withSam.knownEmails.append("sam@example.com")
        check("an address that is really on the invite was called unconfirmed",
              ToolCallInspector.unverifiedTokens(
                in: "sam@example.com", kind: .email, context: withSam).isEmpty)
        check("an address nothing confirms was passed off as fact",
              ToolCallInspector.unverifiedTokens(
                in: "sam@example.com", kind: .email, context: context) == ["sam@example.com"])

        // MARK: 4 — invented attendee

        let invented = ToolCallReviewBuilder.review(
            id: "fixture-invented", tool: createEvent,
            arguments: [
                "title": "Deck review",
                "start": "2026-09-09T13:40:00-04:00",
                "end": "2026-09-09T14:10:00-04:00",
                "attendees": "priya.raman@northwind.example",
            ],
            trigger: .saidInMeeting("let's review the deck", speaker: "Marie", at: 462),
            context: context
        )
        check("an invented attendee was ready to run", !invented.isReadyToRun)
        check(
            "an invented attendee was not flagged as unconfirmed",
            invented.field("attendees")?.problem == .notConfirmed
        )
        check(
            "an invented attendee was reported as confirmed",
            invented.field("attendees")?.provenance.isConfirmed == false
        )
        check(
            "the card did not name the value it could not confirm",
            invented.field("attendees")?.statusLine.contains("priya.raman@northwind.example") == true
        )
        check(
            "an invented date was not flagged",
            invented.field("start")?.problem == .notConfirmed
        )
        check(
            "the why line dropped who said it and when",
            invented.why.contains("Marie") && invented.why.contains("07:42")
        )
        check(
            "unconfirmed values were not listed for the card to highlight",
            invented.unconfirmed.contains { $0.name == "attendees" }
        )

        check(
            "the people the app already knows were not offered for a missing recipient",
            missing.field("to")?.suggestions.contains("marie.dupont@acme.com") == true
        )
        check(
            "a missing recipient was quietly filled in from a suggestion",
            missing.field("to")?.value.isEmpty == true
        )

        // A read may show "not confirmed" and must still be runnable: the harm is in
        // acting on an invented address, not in looking one up.
        if let searchEmail = WorkspaceTools.tool(named: "search_email").map(AgentTool.workspace) {
            let lookup = ToolCallReviewBuilder.review(
                id: "fixture-read", tool: searchEmail,
                arguments: ["query": "from:priya.raman@northwind.example deck"],
                trigger: .youSaid("find the deck email"), context: context)
            check("an unconfirmed value blocked a read", lookup.isReadyToRun)
            check("an unconfirmed value in a read was not labelled",
                  lookup.field("query")?.problem == .notConfirmed)
        } else {
            failures.append("the Workspace catalogue no longer has search_email")
        }

        // A date that *was* said is not flagged, or the label means nothing.
        var spoken = context
        spoken.userWords += " Let's meet at 1:40 on Wednesday."
        let groundedDate = ToolCallReviewBuilder.review(
            id: "fixture-date", tool: createEvent,
            arguments: [
                "title": "Deck review",
                "start": "2026-09-09T13:40:00-04:00",
                "end": "2026-09-09T14:10:00-04:00",
            ],
            trigger: .youSaid("let's meet at 1:40"), context: spoken)
        check("""
            a time the user actually said was called invented \
            (problem \(String(describing: groundedDate.field("start")?.problem)), \
            unverified \(groundedDate.field("start")?.unverified ?? []))
            """,
              groundedDate.field("start")?.problem == nil)

        // MARK: 5 — the user fills it in, and that is what runs

        var edited = missing
        edited.update("to", to: "marie.dupont@acme.com")
        check("filling in the recipient did not make the call runnable", edited.isReadyToRun)
        check("an edited value did not reach the arguments",
              edited.arguments["to"] == "marie.dupont@acme.com")
        check("an edit was not recorded for the audit log", edited.wasEdited)
        check("the audit note did not name the edited field",
              edited.auditNote.contains("to"))

        var typedPlaceholder = missing
        typedPlaceholder.update("to", to: "[Name]")
        check("a placeholder typed by the user was accepted", !typedPlaceholder.isReadyToRun)

        var confirmedInvention = invented
        confirmedInvention.confirm("attendees")
        check("confirming an unconfirmed value did not clear it",
              confirmedInvention.field("attendees")?.problem == nil)
        check("a user-confirmed value was not recorded as theirs",
              confirmedInvention.field("attendees")?.provenance == .edited)
        check("confirming a value did not count as an edit", confirmedInvention.wasEdited)

        // MARK: 6 — nothing fabricated can reach the executor

        check("the executor accepted a missing required argument",
              ToolCallValidation.problem(tool: sendEmail, arguments: [
                "subject": "The deck", "body": "Here.",
              ]) != nil)
        check("the executor accepted a placeholder recipient",
              ToolCallValidation.problem(tool: sendEmail, arguments: [
                "to": "john.doe@example.com", "subject": "The deck", "body": "Here.",
              ]) != nil)
        check("the executor accepted a body with a blank to fill in",
              ToolCallValidation.problem(tool: sendEmail, arguments: [
                "to": "marie.dupont@acme.com", "subject": "The deck", "body": "Hi [Name],",
              ]) != nil)
        check("the executor refused a complete call",
              ToolCallValidation.isRunnable(tool: sendEmail, arguments: [
                "to": "marie.dupont@acme.com", "subject": "The deck", "body": "Here it is.",
              ]))
        // The same refusal has to hold for a proposal decoded off disk, which reaches the
        // Workspace runner without passing the generic executor at all.
        let stale = AgentProposal(
            meetingID: UUID(), tool: "send_email",
            arguments: ["to": "[Name]", "subject": "The deck", "body": "Here."],
            rationale: "asked for")
        check("a stored proposal carrying a placeholder was runnable",
              stale.definition.map {
                  !ToolCallValidation.isRunnable(tool: AgentTool.workspace($0),
                                                 arguments: stale.arguments)
              } == true)

        // MARK: 7 — the model's own output never carries a stand-in forward

        let parsed = AgentToolCallParser.parse(#"""
            {"name":"send_email","arguments":{"to":"[Recipient]","subject":"TBD",
            "body":"Hi Marie, here is the deck."},"rationale":"asked for"}
            """#)
        check("the parser kept a placeholder recipient", parsed?.arguments["to"] == nil)
        check("the parser dropped a real body", parsed?.arguments["body"] != nil)
        // The parser has read a name, not looked a tool up, so the whole-value stand-in
        // list is not its to apply: "TBD" is furniture as an email subject and a perfectly
        // ordinary thing to search a folder for. It survives here and is judged one step
        // later, where the tool's risk is known.
        check("the parser applied a judgement it had no tool to make",
              parsed?.arguments["subject"] == "TBD")

        let stripped = AgentToolLoop.grounded(AgentToolCall(
            name: "send_email",
            arguments: ["to": "john.doe@example.com", "subject": "TBD", "body": "Here."],
            rationale: "asked for", evidence: nil))
        check("the tool loop passed an invented recipient to the executor",
              stripped.arguments["to"] == nil)
        check("the tool loop kept a stand-in subject on a send",
              stripped.arguments["subject"] == nil)
        let keptSubject = AgentToolLoop.grounded(AgentToolCall(
            name: "send_email",
            arguments: ["to": "marie.dupont@acme.com", "subject": "The deck", "body": "Here."],
            rationale: "asked for", evidence: nil))
        check("the tool loop dropped an argument that was fine",
              keptSubject.arguments["subject"] == "The deck")

        // …and the same list must not be applied to a lookup's own search box. "Find files
        // with todo in them" is the user's question, not the model failing to know one.
        for (toolID, name, value, others) in [
            ("filesystem.search", "query", "todo", [String: String]()),
            ("filesystem.search", "query", "pending", [:]),
            ("browser.fill", "text", "N/A", ["id": "12"]),
            ("browser.select", "value", "None", ["id": "12"]),
        ] {
            guard let definition = AgentToolRegistry.shared.tool(named: toolID) else {
                failures.append("the catalogue no longer has \(toolID)")
                continue
            }
            var arguments = others
            arguments[name] = value
            let kept = AgentToolLoop.grounded(AgentToolCall(
                name: toolID, arguments: arguments, rationale: "asked for", evidence: nil))
            check("the tool loop dropped \u{201c}\(value)\u{201d} from \(toolID) \(name)",
                  kept.arguments[name] == value)
            check("\(toolID) was refused for having \u{201c}\(value)\u{201d} in \(name)",
                  ToolCallValidation.problem(tool: definition, arguments: kept.arguments) == nil)
        }

        // MARK: 8 — the gate refuses the press, not only the button

        let request = PermissionRequest(
            id: "fixture-gate", toolID: "send_email",
            title: "Send an email", detail: "",
            risk: .send,
            arguments: ["subject": "The deck", "body": "Here."],
            trigger: .youSaid("send the deck"))
        ToolCallReviewStore.shared.remove(id: request.id)
        _ = ToolCallReviewStore.shared.begin(request)
        check("the store built a runnable review for a call with no recipient",
              !ToolCallReviewStore.shared.isReadyToRun(id: request.id))

        let waiting = Task { await PermissionGate.shared.ask(request) }
        for _ in 0..<100 where PermissionGate.shared.pending?.id != request.id {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if PermissionGate.shared.pending?.id == request.id {
            let accepted = PermissionGate.shared.respond(id: request.id, approved: true)
            check("the gate approved a call that was still missing a required field", !accepted)
            ToolCallReviewStore.shared.update(id: request.id, field: "to",
                                              to: "marie.dupont@acme.com")
            let acceptedAfterFill = PermissionGate.shared.respond(id: request.id, approved: true)
            check("the gate refused a call the user had completed", acceptedAfterFill)
        } else {
            failures.append("the gate never presented the fixture request")
        }
        PermissionGate.shared.cancelPending(id: request.id)
        _ = await withBoundedWait(.seconds(1)) { await waiting.value }
        ToolCallReviewStore.shared.remove(id: request.id)

        // MARK: 9 — the card is *reachable* from the executor, not only from a watcher

        // A missing required argument used to be thrown out at the top of
        // `AgentToolExecutor.run`, before anything could raise a card: the model got
        // `send_email needs "to", and it is empty.` back and the user got nothing. Where
        // somebody can be asked, the gap has to become a question.
        let raised = Task { @MainActor in
            try await AgentToolExecutor.run(
                "send_email",
                arguments: ["subject": "The deck", "body": "Here is the deck."],
                policy: .selfTest,
                promptIfNeeded: true
            )
        }
        var presented: PermissionRequest?
        for _ in 0..<200 {
            if let pending = PermissionGate.shared.pending, pending.toolID == "send_email" {
                presented = pending
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        check("an incomplete call was refused before anybody could be asked about it",
              presented != nil)
        if let presented {
            let card = ToolCallReviewStore.shared.review(for: presented)
            check("the card raised for an incomplete call did not ask for the missing value",
                  card.field("to")?.problem == .missing)
            check("the card raised for an incomplete call offered to run it",
                  !card.isReadyToRun)
            check("approving the card ran a call that was still incomplete",
                  !PermissionGate.shared.respond(id: presented.id, approved: true))
            PermissionGate.shared.cancelPending(id: presented.id)
        }
        raised.cancel()
        _ = await withBoundedWait(.seconds(2)) { try? await raised.value }
        PermissionGate.shared.cancelPending()

        // MARK: 10 — an edit keeps the authorization the card never showed

        var browserEdit = ToolCallReviewBuilder.review(
            id: "fixture-browser",
            tool: AgentTool.native(
                namespace: .browser, name: "fill", description: "Type into an element.",
                risk: .modify,
                parameters: [
                    .init(name: "id", description: "The element id."),
                    .init(name: "text", description: "The text to type."),
                ]),
            arguments: [
                "id": "12", "text": "N/A",
                "_browserBackend": "cdp",
                "_authorizedPageURL": "https://example.org/form",
            ],
            context: context)
        check("an internal authorization key was put on the card",
              browserEdit.field("_browserBackend") == nil)
        check("\u{201c}N/A\u{201d} typed into a web form was called a stand-in",
              browserEdit.field("text")?.problem == nil)
        browserEdit.update("text", to: "None")
        let merged = browserEdit.executionArguments(mergedOver: [
            "id": "12", "text": "N/A",
            "_browserBackend": "cdp",
            "_authorizedPageURL": "https://example.org/form",
        ])
        check("an edit dropped the browser backend the executor had pinned",
              merged["_browserBackend"] == "cdp")
        check("an edit dropped the page the user was shown",
              merged["_authorizedPageURL"] == "https://example.org/form")
        check("an edited value did not reach execution", merged["text"] == "None")

        // MARK: 11 — grounding matches words, not letters inside other words

        var noisy = ToolCallContext.empty
        noisy.userWords = "Put the deck review in the calendar."
        noisy.transcript = """
            You: the analysis is nearly done and I was half asleep writing it.
            Marie: send it round when you can.
            """
        let smeared = ToolCallReviewBuilder.review(
            id: "fixture-smeared", tool: createEvent,
            arguments: [
                "title": "Deck review",
                "start": "2026-09-09T13:40:00-04:00",
                "end": "2026-09-09T14:10:00-04:00",
                "attendees": "Ana Lee",
            ],
            trigger: .youSaid("put the deck review in the calendar"),
            context: noisy)
        check("""
            an invented attendee was confirmed by letters inside other words \
            (\u{201c}ana\u{201d} in analysis, \u{201c}lee\u{201d} in asleep)
            """,
              smeared.field("attendees")?.problem == .notConfirmed)
        check("a name nobody said was presented as something somebody said",
              smeared.field("attendees")?.provenance.isConfirmed == false)
        check("a name that really was said stopped being recognised",
              ToolCallInspector.unverifiedTokens(
                in: "Marie Dupont", kind: .person, context: context).isEmpty)
        check("a name written the other way round stopped being recognised",
              ToolCallInspector.unverifiedTokens(
                in: "Dupont Marie", kind: .person, context: context).isEmpty)

        // MARK: 12 — the meeting card is not a trap

        // Typing the right address into the proposal sheet has to make the card runnable.
        // It did not: the card rebuilt its review from the saved arguments on every redraw,
        // so a correct address nobody had said out loud came back "not confirmed" forever
        // and Approve stayed off however many times it was filled in.
        let proposalID = "fixture-proposal"
        ToolCallReviewStore.shared.remove(id: proposalID)
        let meetingCard = ToolCallReviewStore.shared.beginProposal(
            id: proposalID, toolID: "send_email",
            arguments: ["subject": "The deck", "body": "Here is the deck."],
            meetingID: nil, evidence: "send me the deck", risk: .send,
            title: "Send an email")
        check("a proposal with no recipient was ready to run", !meetingCard.isReadyToRun)
        ToolCallReviewStore.shared.applyEdits(id: proposalID, arguments: [
            "to": "priya.raman@northwind.example",
            "subject": "The deck",
            "body": "Here is the deck.",
        ])
        let filled = ToolCallReviewStore.shared.review(id: proposalID)
        check("an address the user typed into the sheet came back unconfirmed",
              filled?.field("to")?.provenance == .edited)
        check("a proposal the user had completed still could not be approved",
              filled?.isReadyToRun == true)
        check("the edit was not recorded for the audit log",
              filled?.auditNote.contains("to") == true)
        // Building it again must not throw the user's answer away.
        let again = ToolCallReviewStore.shared.beginProposal(
            id: proposalID, toolID: "send_email",
            arguments: [
                "to": "priya.raman@northwind.example",
                "subject": "The deck",
                "body": "Here is the deck.",
            ],
            meetingID: nil, evidence: "send me the deck", risk: .send,
            title: "Send an email")
        check("a redraw threw the user's answer away", again.isReadyToRun)

        // The other way out: a value the app cannot confirm, vouched for on the row.
        ToolCallReviewStore.shared.remove(id: proposalID)
        ToolCallReviewStore.shared.beginProposal(
            id: proposalID, toolID: "send_email",
            arguments: [
                "to": "priya.raman@northwind.example",
                "subject": "The deck",
                "body": "Here is the deck.",
            ],
            meetingID: nil, evidence: "send me the deck", risk: .send,
            title: "Send an email")
        check("an address nothing confirms was offered as ready to send",
              ToolCallReviewStore.shared.isReadyToRun(id: proposalID) == false)
        ToolCallReviewStore.shared.confirm(id: proposalID, field: "to")
        check("saying \u{201c}that's right\u{201d} did not unblock the proposal",
              ToolCallReviewStore.shared.isReadyToRun(id: proposalID))
        ToolCallReviewStore.shared.remove(id: proposalID)

        failures += await p119FreshnessCases(check: check)
        failures += await p121UnknownOutcomeCases(check: check)

        for failure in failures { print("TOOL_REVIEW_WRONG: \(failure)") }
        print(failures.isEmpty ? "TOOL_REVIEW_OK" : "TOOL_REVIEW_FAILED")
        return failures.isEmpty
    }

    /// P1-21: a write whose result never came back is "not sure", never "failed".
    ///
    /// Driven with a fake CLI, so nothing is sent and no account is read. The rule is pure and is
    /// pinned first (which errors prove nothing was sent), then the read, then the sentence —
    /// and the store's decode, which is the half that loses data rather than mislabelling it.
    @MainActor
    static func p121UnknownOutcomeCases(check: (String, Bool) -> Void) async -> [String] {
        var failures: [String] = []
        func fail(_ name: String) { failures.append(name); check(name, false) }

        // The rule. Four errors prove nothing left the Mac; everything else after launch does not.
        for (error, known) in [
            (WorkspaceCLIError.notInstalled, true),
            (.notAuthenticated, true),
            (.invalidRequest("bad flag"), true),
            (.launchFailed("no such file"), true),
            (.apiFailed("500"), false),
            (.timedOut(60), false),
            (.badOutput, false),
        ] as [(WorkspaceCLIError, Bool)] {
            if error.outcomeIsKnown != known {
                fail("\(error) says the outcome is "
                    + "\(error.outcomeIsKnown ? "known" : "unknown"), expected "
                    + "\(known ? "known" : "unknown")")
            }
            // And the receipt status that follows, with the receipt in the `.fired` state.
            let status = ActionOrchestrator.status(forThrown: error, afterFiring: true)
            if status != (known ? ActionReceiptStatus.failed : .outcomeUnknown) {
                fail("\(error) after firing records \(status), expected "
                    + "\(known ? "failed" : "outcomeUnknown")")
            }
        }
        // Before firing, everything is an ordinary failure — the receipt is the record of what
        // happened, and nothing had left yet.
        if ActionOrchestrator.status(forThrown: WorkspaceCLIError.badOutput, afterFiring: false)
            != .failed {
            fail("an error before firing recorded something other than failed")
        }

        // The read. A fake that times out the send and then answers the Sent search.
        final class ScriptedCLI: WorkspaceCLIRunning, @unchecked Sendable {
            var sends = 0
            var searches = 0
            var sentFolderHasIt: Bool
            init(sentFolderHasIt: Bool) { self.sentFolderHasIt = sentFolderHasIt }
            func run(_ arguments: [String], timeout: TimeInterval) async throws
                -> WorkspaceCLIOutput {
                let verb = arguments.joined(separator: " ")
                if verb.contains("messages send") || verb.contains("messages send")
                    || verb.contains("send") {
                    sends += 1
                    throw WorkspaceCLIError.timedOut(60)
                }
                if verb.contains("messages list") {
                    searches += 1
                    let body = sentFolderHasIt
                        ? #"{"messages":[{"id":"m-1","threadId":"t-1"}]}"#
                        : #"{"messages":[]}"#
                    return WorkspaceCLIOutput(
                        standardOutput: Data(body.utf8), standardError: "", exitCode: 0)
                }
                throw WorkspaceCLIError.badOutput
            }
        }
        let proposal = AgentProposal(
            meetingID: UUID(), tool: "send_email",
            arguments: ["to": "ana@example.com", "subject": "The deck",
                        "body": "Here it is."],
            rationale: "")

        // B. The read finds it: "It went out." — and the send counter is **zero**, because
        // resolving is a read. The task's case A ("the send counter is 1") belongs to the whole
        // write path through `ActionOrchestrator.execute`, which the rule above pins as a pure
        // function; this half proves the other thing that matters, that the resolver never
        // becomes a retry.
        let found = ScriptedCLI(sentFolderHasIt: true)
        let foundResult = await WorkspaceToolRunner.unknownOutcomeResult(proposal, cli: found)
        if foundResult.summary != "It went out." {
            fail("a send the Sent folder holds reads \"\(foundResult.summary)\", "
                + "expected \"It went out.\"")
        }
        if foundResult.outcomeUnknown == false {
            fail("a resolved unknown outcome is not marked as unknown on the result — the "
                + "caller keys on the flag, not on the sentence")
        }
        if found.sends != 0 {
            fail("resolving an unknown outcome sent the message \(found.sends) times — "
                + "resolving is a read and must never be a retry")
        }
        if found.searches != 1 {
            fail("resolving an unknown outcome ran \(found.searches) reads, expected 1")
        }

        // C. The read finds nothing: the "not sure" sentence, Check again offered, no resend.
        let missing = ScriptedCLI(sentFolderHasIt: false)
        let missingResult = await WorkspaceToolRunner.unknownOutcomeResult(proposal, cli: missing)
        let said = WorkspaceToolRunner.unknownOutcomeSentence(
            tool: "send_email", arguments: proposal.arguments, outcome: .notFound)
        if missingResult.summary != said.sentence {
            fail("a send that is not in Sent reads \"\(missingResult.summary)\", "
                + "expected \"\(said.sentence)\"")
        }
        if said.offersCheckAgain == false {
            fail("an unresolved send offers no Check again")
        }
        if missing.sends != 0 {
            fail("an unresolved send was retried automatically (\(missing.sends) sends)")
        }
        // F. The sentences carry no tool id, no schema key and no address.
        for tool in ["send_email", "draft_email", "create_event", "create_doc"] {
            for outcome in [WorkspaceToolRunner.UnknownOutcome.notFound, .noReliableRead] {
                let sentence = WorkspaceToolRunner.unknownOutcomeSentence(
                    tool: tool, arguments: ["to": "ana@example.com", "subject": "The deck"],
                    outcome: outcome).sentence
                for banned in [tool, "\"to\"", "\"subject\"", "@"] where sentence
                    .contains(banned) {
                    fail("the \(tool) sentence contains \"\(banned)\": \"\(sentence)\"")
                }
            }
        }
        // A fuzzy match is never reported as certain.
        if WorkspaceToolRunner.unknownOutcomeSentence(
            tool: "send_email", arguments: [:], outcome: .found(looksLike: true)
        ).sentence != "It looks like it went out." {
            fail("a fuzzy match is reported as certain")
        }

        // G. The actual disk store: unknown statuses remain readable/writable;
        // unreadable rows or source bytes are retained and refuse replacement.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NextNotesSelfTest-receipts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let good = ActionReceipt(actionID: UUID(), intent: ActionIntent(
            source: .meeting, authority: .systemDerived, verb: "send_email",
            arguments: [:], evidence: [], risk: .send, confidence: 1),
            source: .meeting, authority: .systemDerived, toolID: "send_email")
        var odd = ActionReceipt(
            actionID: UUID(), intent: good.intent, source: .meeting,
            authority: .systemDerived, toolID: "send_email")
        odd.status = .fired
        let file = root.appendingPathComponent("receipts.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var rows: [[String: Any]] = []
        for (index, receipt) in [good, odd, good].enumerated() {
            var row = (try? JSONSerialization.jsonObject(
                with: encoder.encode(receipt))) as? [String: Any] ?? [:]
            if index == 1 { row["status"] = "some_future_stage" }
            rows.append(row)
        }
        // The directory has to exist, and the write has to be checked. A `try?` on both is how
        // this case first read "0 of 3" for a reason that had nothing to do with the store.
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              (try? data.write(to: file, options: .atomic)) != nil else {
            fail("the receipts fixture could not be written to \(file.path)")
            return failures
        }
        // G1. An unknown **status** keeps its row, read as `couldNotVerify`. The task expected
        // two of three here; the tolerant `ActionReceiptStatus.init(from:)` does better than
        // that, and a case written to the weaker expectation would have "fixed" the decode by
        // dropping a row that is perfectly readable. Asserting the stronger behaviour is the
        // point: a downgrade must not lose an audit row.
        let store = ActionReceiptStore(fileURL: file)
        if store.count != 3 {
            fail("a receipts file with one unknown status loaded \(store.count) of 3, "
                + "expected 3 — a version difference must not lose a row")
        }
        let oddRead = store.receipts.first { $0.actionID == odd.actionID }
        if oddRead?.status != .couldNotVerify {
            fail("a row with a status this build has no word for reads "
                + "\(oddRead?.status.rawValue ?? "nothing"), expected couldNotVerify")
        }

        // A record must actually reach disk, not succeed only in the harness array.
        let freshFile = root.appendingPathComponent("fresh-record.json")
        let fresh = ActionReceiptStore(fileURL: freshFile)
        let canonicalGood = try? decoder.decode(ActionReceipt.self, from: encoder.encode(good))
        if canonicalGood == nil || !fresh.record(good) || !FileManager.default.fileExists(atPath: freshFile.path)
            || ActionReceiptStore(fileURL: freshFile).receipt(for: good.actionID) != canonicalGood {
            fail("an accepted fresh receipt did not round-trip through its actual disk writer")
        }
        let acceptedUnknown = store.record(good)
        let canonicalKnownRows = try? decoder.decode([ActionReceipt].self, from: encoder.encode(store.receipts))
        let reopenedUnknown = ActionReceiptStore(fileURL: file)
        if !acceptedUnknown || canonicalKnownRows == nil || reopenedUnknown.receipts != canonicalKnownRows
            || reopenedUnknown.count != 3 || reopenedUnknown.receipt(for: odd.actionID)?.status != .couldNotVerify {
            fail("an unknown-status receipt did not survive an exact actual accepted disk update")
        }

        // G2. A row this build genuinely cannot read — a required field of the wrong type — is
        // dropped **on its own**, and the file keeps everything else. This is the half the
        // per-element decode exists for, and it is what the old `decode([…]) ?? []` turned into
        // an empty file that the next `record` then overwrote.
        //
        // **Every row here is a `[String: Any]`, never an `ActionReceipt`.** Handing a Swift
        // struct to `JSONSerialization.data(withJSONObject:)` raises an Objective-C exception
        // that Swift cannot catch: the self-test task died there, the app fell through into the
        // AppKit run loop looking exactly like a running app, and the run reported a hang
        // instead of a crash — the same class of trap AGENTS.md records for `NSUnarchiver`.
        var broken = ActionReceipt(
            actionID: UUID(), intent: good.intent, source: .meeting,
            authority: .systemDerived, toolID: "send_email")
        broken.status = .outcomeUnknown
        let brokenRow = (try? JSONSerialization.jsonObject(
            with: encoder.encode(broken))) as? [String: Any] ?? [:]
        var unreadable = brokenRow
        unreadable["toolID"] = 42  // a number where a string is required
        let goodRow = (try? JSONSerialization.jsonObject(
            with: encoder.encode(good))) as? [String: Any] ?? [:]
        guard let mixed = try? JSONSerialization.data(withJSONObject: [goodRow, unreadable, goodRow]),
              (try? mixed.write(to: file, options: .atomic)) != nil else {
            fail("the mixed readable/unreadable receipts fixture could not be written")
            return failures
        }
        let partial = ActionReceiptStore(fileURL: file)
        if partial.count != 2 {
            fail("a receipts file with one unreadable row loaded \(partial.count) of 3, "
                + "expected 2 — one bad row must not empty the file")
        }
        // And the record that used to overwrite it. The unreadable row must still be on disk
        // afterwards: the store dropping a row it cannot read is correct, the store *erasing*
        // the file is the bug.
        if partial.record(good) {
            fail("an unreadable-row source accepted a replacing record")
        }
        if (try? Data(contentsOf: file)) != mixed {
            fail("a rejected partial receipt record changed the exact retained source bytes")
        }
        if let after = try? Data(contentsOf: file),
           let rows = try? JSONSerialization.jsonObject(with: after) as? [[String: Any]],
           rows.count != 3 {
            fail("after one record the file holds \(rows.count) rows, expected 3 — the "
                + "unreadable row was overwritten rather than left alone")
        }
        if ActionReceiptStore(fileURL: file).count != 2 {
            fail("reloading after a record lost the readable rows")
        }
        for (name, retained) in [("truncated", Data("[{\"actionID\":\"retained".utf8)),
                                 ("not-an-array", Data("{\"retained\":true}".utf8))] {
            let damagedFile = root.appendingPathComponent(name + ".json")
            guard (try? retained.write(to: damagedFile, options: .atomic)) != nil else {
                fail("the damaged receipt fixture could not be written: \(name)")
                continue
            }
            let damaged = ActionReceiptStore(fileURL: damagedFile)
            if damaged.record(good) || damaged.count != 0 || (try? Data(contentsOf: damagedFile)) != retained {
                fail("an undecodable receipt source accepted replacement or changed bytes: \(name)")
            }
        }
        do {
            let failureRoot = root.appendingPathComponent("save-failure", isDirectory: true)
            try FileManager.default.createDirectory(at: failureRoot, withIntermediateDirectories: false)
            let failureFile = failureRoot.appendingPathComponent("receipts.json")
            try encoder.encode([good]).write(to: failureFile)
            let failing = ActionReceiptStore(fileURL: failureFile)
            let committed = failing.receipts
            try FileManager.default.removeItem(at: failureFile)
            try FileManager.default.removeItem(at: failureRoot)
            let retained = Data("owned fixture parent is now a file".utf8)
            try retained.write(to: failureRoot)
            if failing.record(odd) || failing.receipts != committed || (try? Data(contentsOf: failureRoot)) != retained {
                fail("a failed disk save retained an uncommitted receipt or changed its retained fixture")
            }
            let protected = root.appendingPathComponent("Library/Application Support/Next Notes", isDirectory: true)
            try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)
            let protectedFile = protected.appendingPathComponent("receipts.json")
            let originalBytes = try encoder.encode([good]); try originalBytes.write(to: protectedFile)
            let refused = ActionReceiptStore(fileURL: protectedFile)
            if refused.count != 0 || refused.record(odd) || refused.count != 0
                || (try? Data(contentsOf: protectedFile)) != originalBytes {
                fail("an injected Application Support path was read or accepted a write")
            }
            // An explicitly owned support surrogate keeps even a broken guard
            // from inspecting owner receipts. A symlink cannot evade the boundary.
            let linked = root.appendingPathComponent("linked-support.json")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: protectedFile)
            let linkedRefusal = ActionReceiptStore(fileURL: linked)
            if linkedRefusal.count != 0 || linkedRefusal.record(odd) || linkedRefusal.count != 0
                || (try? Data(contentsOf: protectedFile)) != originalBytes {
                fail("a symlinked support injection evaded the harness file boundary")
            }
        } catch { fail("receipt persistence boundary fixture: \(error)") }
        return failures
    }

    /// P1-19: a proposal outlives the process on purpose, so the check is that the world still
    /// matches the card when it is finally approved.
    ///
    /// `now` and the current tag are injected, so case D is five days old without the suite
    /// waiting five days, and nothing here reads the real `gws`.
    @MainActor
    static func p119FreshnessCases(check: (String, Bool) -> Void) async -> [String] {
        var failures: [String] = []
        func fail(_ name: String) { failures.append(name); check(name, false) }
        let now = Date()
        let meeting = UUID()
        func proposal(createdAt: Date, accountTag: String? = nil,
                      startsAt: Date? = nil) -> AgentProposal {
            AgentProposal(meetingID: meeting, tool: "create_event",
                          arguments: ["title": "Design review",
                                      "start": "2026-09-24T15:00:00-04:00"],
                          rationale: "", createdAt: createdAt,
                          accountTag: accountTag, startsAt: startsAt)
        }
        let hour: TimeInterval = 3_600
        let day: TimeInterval = 86_400

        // A. Tag matches, an hour old, no time in it: today's path.
        check("A. a card an hour old for this account is fresh",
              ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-hour),
                                                  accountTag: "abc123"),
                                         now: now, currentAccountTag: "abc123") == .fresh)
        // A nil tag on either side skips the account check rather than refusing.
        check("A-nil-recorded. a card with no recorded account is not refused for it",
              ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-hour)),
                                         now: now, currentAccountTag: "abc123") == .fresh)
        check("A-nil-current. a card is not refused when the current account cannot be read",
              ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-hour),
                                                  accountTag: "abc123"),
                                         now: now, currentAccountTag: nil) == .fresh)

        // B. The account changed.
        if ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-hour),
                                               accountTag: "abc123"),
                                      now: now, currentAccountTag: "zzz999") != .accountChanged {
            fail("B. a card prepared for another Google account was still fresh")
        }
        // C. The time has passed.
        if ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-hour),
                                               startsAt: now.addingTimeInterval(-day)),
                                      now: now, currentAccountTag: nil) != .timeHasPassed {
            fail("C. a card whose time had passed was still fresh")
        }
        // The order: an account that changed is reported as that even when the time has passed
        // too, because the card is about a different world before it is about a moment.
        if ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-day * 5),
                                               accountTag: "abc123",
                                               startsAt: now.addingTimeInterval(-day)),
                                      now: now,
                                      currentAccountTag: "zzz999") != .accountChanged {
            fail("an account change was not reported ahead of a time that had passed")
        }

        // D. Five days old. A banner press must not fire it; the card may.
        let aged = proposal(createdAt: now.addingTimeInterval(-day * 5))
        if ApprovalFreshness.evaluate(aged, now: now, currentAccountTag: nil)
            != .aged(days: 5) {
            fail("D. a five-day-old card was not reported as aged")
        }
        check("D-banner. an aged card cannot fire from a banner",
              ApprovalFreshness.evaluate(aged, now: now, currentAccountTag: nil).mayFireFromBanner
                  == false)
        check("D-card. an aged card can still be approved from the card",
              ApprovalFreshness.evaluate(aged, now: now, currentAccountTag: nil).mayRun)
        // The boundary itself: three days is a banner press, four is not.
        check("D-boundary-3. a three-day-old card still fires from a banner",
              ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-day * 3)),
                                         now: now, currentAccountTag: nil).mayFireFromBanner)
        check("D-boundary-4. a four-day-old card does not fire from a banner",
              ApprovalFreshness.evaluate(proposal(createdAt: now.addingTimeInterval(-day * 4)),
                                         now: now, currentAccountTag: nil).mayFireFromBanner
                  == false)

        // E. An old proposal file with neither field decodes, and is fresh apart from age.
        let oldJSON = """
        {"id":"p-old","meetingID":"\(meeting.uuidString)","tool":"create_event",\
        "arguments":{"title":"Design review"},"rationale":"","createdAt":\
        \(now.addingTimeInterval(-hour).timeIntervalSince1970)}
        """
        guard let decoded = try? JSONDecoder().decode(
            AgentProposal.self, from: Data(oldJSON.utf8)) else {
            fail("E. a proposal written before this existed no longer decodes")
            return failures
        }
        check("E-fields. an old proposal decodes with no account tag and no time",
              decoded.accountTag == nil && decoded.startsAt == nil)
        check("E-fresh. an old proposal is fresh, not refused",
              ApprovalFreshness.evaluate(decoded, now: now, currentAccountTag: "abc123")
                  == .fresh)

        // F. The sentences: no tool id, no schema key, and not the phrase "account tag".
        for freshness in [ApprovalFreshness.Freshness.accountChanged,
                          .timeHasPassed, .aged(days: 5), .aged(days: 1)] {
            let sentence = freshness.refusal
            for banned in ["create_event", "accountTag", "account tag", "arguments", "\"_"] {
                check("F. the refusal for \(freshness) contains \"\(banned)\": \"\(sentence)\"",
                      sentence.contains(banned) == false)
            }
            check("F-sentence. the refusal for \(freshness) reads as a sentence: \"\(sentence)\"",
                  sentence.first != "{" && sentence.isEmpty == false)
        }
        check("F-fresh. a fresh card has nothing to refuse",
              ApprovalFreshness.Freshness.fresh.refusal.isEmpty)

        // The tag itself: 16 hex characters, stable, and not the address.
        let tag = GoogleWorkspaceCLI.tag(for: "ana@example.com")
        check("an account tag is 16 hex characters: \(tag)",
              tag.count == 16 && tag.allSatisfy { $0.isHexDigit })
        check("an account tag is the same for the same address",
              tag == GoogleWorkspaceCLI.tag(for: "ana@example.com"))
        check("an account tag is the same whatever the case",
              tag == GoogleWorkspaceCLI.tag(for: "Ana@Example.com"))
        check("two accounts get different tags",
              tag != GoogleWorkspaceCLI.tag(for: "sam@example.com"))
        check("an account tag is not the address",
              tag.contains("ana@example.com") == false)
        return failures
    }
}
#endif
