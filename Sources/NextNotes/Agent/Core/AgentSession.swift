import Foundation
import Observation

/// Durable local conversation used by both the sidebar and model follow-up context.
///
/// The rows on disk are one history; the model reads only the current session of it, with
/// older turns of a long session folded into one labelled summary (`AgentSessionBoundary`).
@MainActor
@Observable
final class AgentSession {
    /// A self-test never reads or writes the user's `agent-conversation.json`.
    static let shared = AgentSession(
        fileURL: AppRuntimeEnvironment.isSelfTestActive ? nil : AppIdentity.applicationSupportDirectory
            .appendingPathComponent(fileName),
        idleMinutes: { AgentSessionBoundary.defaultsIdleMinutes },
        beginMemorySession: { NextMemory.shared.beginSession() }
    )

    static let fileName = "agent-conversation.json"

    /// Tools that have completed since this conversation began, for `AgentAccountRead`'s second
    /// condition. **In memory and conversation-scoped on purpose**, and it lives here because
    /// this is the conversation: the audit log is the whole process and carries no session id,
    /// so it cannot answer "has this conversation read my mail", and building a second log to
    /// answer it is the one thing AGENTS.md forbids. A read is a fact about the conversation
    /// that asked for it. P1-29 is the task that makes these ids joinable *across* the logs on
    /// disk; this set is the same idea held for one conversation.
    var completedToolIDs: Set<String> = []

    /// One call site, from the tool loop, so a tool cannot be planned and missed by the guard.
    func noteToolCompleted(_ toolID: String) { completedToolIDs.insert(toolID) }

    /// What the conversation has actually been *shown*, for P1-25's id check. Bounded on both
    /// axes and conversation-scoped, like `completedToolIDs`, because an id that was never
    /// printed to anybody is an id nobody could have copied.
    ///
    /// A bounded window rather than "everything": it holds the last few results so a follow-up
    /// turn ("append to that one") can still ground, and it stops there rather than growing with
    /// a long conversation. The alternative — the full transcript — is what the planner is
    /// already handed and is capped elsewhere; a second unbounded copy of it is the thing
    /// AGENTS.md warns about, so this is capped at 12 results and 8,000 characters.
    var toolOutputLines: [String] = []
    static let toolOutputLimit = 12
    static let toolOutputCharacters = 8_000

    func noteToolOutput(_ output: String) {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return }
        toolOutputLines.append(trimmed)
        if toolOutputLines.count > Self.toolOutputLimit {
            toolOutputLines.removeFirst(toolOutputLines.count - Self.toolOutputLimit)
        }
    }

    /// Everything the conversation has been shown, plus what the person said. One string, because
    /// the matcher is a single substring test and two haystacks would be two chances to
    /// disagree about what was in scope.
    func groundingHaystack(now: Date = Date()) -> String {
        let said = recentUserTexts(limit: 8).joined(separator: "\n")
        return ([said] + toolOutputLines).joined(separator: "\n")
    }
    /// A background task's announcement, recorded as a tool-backed row.
    static let backgroundTaskContextKind = "backgroundTask"
    /// The one routine offer a session gets. Not an answer: voice bookkeeping skips it.
    static let routineSuggestionContextKind = "routineSuggestion"

    struct Message: Identifiable, Equatable, Codable {
        var id = UUID()
        let role: String
        let text: String
        var contextKind: String? = nil
        /// Successful tool results made available to this answer, not evidence for every claim.
        var toolResultIDs: [String]? = nil
        /// Existing conversation row carries only the answer claims and source descriptors.
        var knowledgeClaims: [KnowledgeClaim]? = nil
        var knowledgeCitations: [KnowledgeCitation]? = nil
        var at = Date()
        /// Nil for conversations saved before input sources were recorded.
        var source: String? = nil
        /// Optional so previously saved conversation rows still decode.
        var speechDelivery: VoiceSpeechDelivery? = nil
        /// Visible save feedback, separate from words the person or model said.
        /// Optional keeps earlier conversation files readable; it never enters prompts.
        var rememberedFacts: [String]? = nil
        /// The session this row belongs to. Nil for rows saved before sessions existed;
        /// `AgentSessionBoundary.assignSessions` splits those on load.
        var sessionID: UUID? = nil

        var modelContextText: String {
            guard let speechDelivery else { return text }
            if speechDelivery.status == "completed", speechDelivery.completedText == text { return text }
            let spoken = speechDelivery.completedText.isEmpty
                ? "No complete spoken clause was acknowledged."
                : "Completed spoken clauses: " + speechDelivery.completedText
            return spoken + "\n[Voice delivery " + speechDelivery.status
                + ". The following generated result remains available in the feed; do not assume the user heard it.]\n" + text
        }
    }

    /// P1-18: the fold point, which the compaction table and the prompt budget share.
    var workingBudget: Int
    static let maxMessages = 120
    static let maxStoredCharacters = 12_000
    /// P1-18: the ceiling is the largest budget there is. It was 10,000 while a caller could
    /// ask for 24,000, so the largest budget was unreachable and the clip was silent — the
    /// worst of the three ways a limit can be wrong.
    static let contextCharacters = AgentHistoryBudget.maximumCharacters

    /// Why a session was handed to the memory review.
    enum ReviewReason: String, Sendable {
        /// `agentSessionIdleMinutes` of silence.
        case idle
        /// The person's deleting action: "Forget all conversations".
        case cleared
        /// "New conversation" — a session boundary with nothing deleted behind it.
        case newConversation
        /// Every `AgentSessionBoundary.reviewEveryUserTurns` user turns inside a long session.
        case turnInterval
        /// A session that ended while the app was not running.
        case launch
    }

    /// The rows of one session, captured when it ends (or reaches its turn interval). The
    /// review reads this copy: *Clear conversation* removes the rows themselves.
    struct ReviewRequest: Sendable {
        let sessionID: UUID
        let reason: ReviewReason
        let messages: [Message]
    }

    /// Nil under self-tests for `shared`, so the user's conversation is never read or written.
    let fileURL: URL?
    let now: () -> Date
    let idleMinutes: () -> Int
    /// Re-reads core memory's frozen snapshot: at session start and after a compaction.
    let beginMemorySession: () -> Void

    var messages: [Message]
    var lastSuppressedVoice: (text: String, at: Date)?
    /// The conversation a memory saved now came from. Continues across a relaunch inside
    /// the idle window; new after `agentSessionIdleMinutes` of silence and on *Clear
    /// conversation*.
    var sessionID = UUID()
    /// The first row of the current session the prompt carries whole. Rows of the session
    /// before it are read as the compaction summary. Nil: nothing is folded.
    var compactedTailStartID: UUID?
    /// How many times this process has compacted, for `--selftest-memory`.
    var compactionCount = 0
    var userTurnsSinceReview = 0
    var routineOfferChecked = false

    /// Receives a session to review. Set by `MemoryReviewScheduler.start`; nil under most
    /// self-tests, so recording rows there reviews nothing.
    var onReviewRequest: ((ReviewRequest) -> Void)?
    /// A routine suggestion to offer once, in a session after the one that found it.
    var routineOfferProvider: ((UUID) -> String?)?
    /// Receives a session that ended by idle time — never one ended by *Clear conversation*.
    /// Set by `KnowledgeIndexer.connect`, which indexes ended sessions.
    var onSessionEnded: ((ReviewRequest) -> Void)?
    /// *Clear conversation* removed every row. `KnowledgeIndexer` removes its chunks.
    var onConversationCleared: (() -> Void)?

    init(
        fileURL: URL?,
        now: @escaping () -> Date = Date.init,
        idleMinutes: @escaping () -> Int = { AgentSessionBoundary.defaultIdleMinutes },
        beginMemorySession: @escaping () -> Void = {},
        workingBudget: Int = AgentSessionBoundary.workingBudget
    ) {
        self.workingBudget = workingBudget
        self.fileURL = fileURL
        self.now = now
        self.idleMinutes = idleMinutes
        self.beginMemorySession = beginMemorySession
        let loaded = fileURL.map { Self.load(from: $0) } ?? []
        messages = AgentSessionBoundary.assignSessions(Array(loaded.suffix(Self.maxMessages)),
                                                       idleMinutes: idleMinutes())
        // A relaunch inside the idle window continues the conversation it left.
        if let last = messages.last, let id = last.sessionID,
           !AgentSessionBoundary.isIdleBoundary(lastActivity: last.at, now: now(), idleMinutes: idleMinutes()) {
            sessionID = id
            // The session had its first answer before the relaunch; an offer now would land mid-session.
            routineOfferChecked = true
        }
    }

    // MARK: - Sessions

    /// Where the current session starts in `messages`.
    var sessionStartIndex: Int {
        var index = messages.endIndex
        while index > messages.startIndex, messages[index - 1].sessionID == sessionID { index -= 1 }
        return index
    }

    /// The current session's rows, oldest first.
    var currentSessionMessages: ArraySlice<Message> { messages[sessionStartIndex...] }

    /// Where the prompt's whole-turn tail starts; rows before it (in this session) are summarised.
    var tailStartIndex: Int {
        let start = sessionStartIndex
        guard let id = compactedTailStartID,
              let index = messages[start...].firstIndex(where: { $0.id == id }) else { return start }
        return index
    }

    /// Rows of earlier sessions, grouped by session, for the review to catch up on at launch.
    func endedSessions() -> [ReviewRequest] {
        var groups: [(UUID, [Message])] = []
        for message in messages[..<sessionStartIndex] {
            guard let id = message.sessionID else { continue }
            if let lastIndex = groups.indices.last, groups[lastIndex].0 == id {
                groups[lastIndex].1.append(message)
            } else {
                groups.append((id, [message]))
            }
        }
        return groups.map { ReviewRequest(sessionID: $0.0, reason: .launch, messages: $0.1) }
    }

    /// Ends the session when it has been silent for `agentSessionIdleMinutes`. The review
    /// loop calls this, so a session ends even if nobody speaks again.
    @discardableResult
    func endSessionIfIdle() -> Bool {
        let session = currentSessionMessages
        guard let last = session.last,
              AgentSessionBoundary.isIdleBoundary(lastActivity: last.at, now: now(), idleMinutes: idleMinutes())
        else { return false }
        endSession(.idle)
        return true
    }

    func endSession(_ reason: ReviewReason) {
        let session = Array(currentSessionMessages)
        // P1-29: the moment a conversation stops existing is the one moment nothing else
        // records. "New conversation" and "Forget all conversations" are indistinguishable
        // in every log that existed, which is the finding that produced this row — and a
        // person asking "when did it erase my history?" deserves an answer that is not a
        // guess. Counts only: a summary of what was lost is still the text that was lost.
        AgentAuditLog.shared.record(
            kind: .request, title: "Session ended",
            detail: "\(reason.rawValue) · \(session.count) message(s) · \(compactionCount) compaction(s).",
            turnID: RealtimeAgent.shared.currentTurnID, conversationID: sessionID)
        if !session.isEmpty {
            let request = ReviewRequest(sessionID: sessionID, reason: reason, messages: session)
            // P1-30: a *deleted* conversation is not reviewed either. P1-26 stopped the
            // indexing half of this and left the review half running, so pressing "Forget all
            // conversations" erased the transcript and then wrote its texts — including other
            // people's side talk — straight into `agent-memory-review.json`. The delete has to
            // mean the delete: the one action a person takes precisely to get rid of something
            // must not be the one action that preserves a copy of it.
            // P1-30: the review is told about the clear as well, because
            // `MemoryReviewScheduler.enqueue` is where a deleted conversation is purged from
            // the queue and its watermark moved past — and this is the only signal that
            // reaches that queue. The scheduler does not review it; that is the whole point,
            // and the rule lives in one writer rather than in a branch here that another
            // caller could route around.
            onReviewRequest?(request)
            // "New conversation" is an ordinary boundary and is treated as one, which is
            // the whole of P1-26: the previous code deleted the index because the only
            // boundary a person could cause was also the only one that erased history.
            if reason != .cleared { onSessionEnded?(request) }
        }
        sessionID = UUID()
        compactedTailStartID = nil
        userTurnsSinceReview = 0
        routineOfferChecked = false
        // P1-24: the conversation's reads belong to the conversation. Without this a two-turn
        // exchange ("summarise my emails" → "is this from my emails?") would have turn 2 re-read
        // an account turn 1 had already read, which is the cost of the guard this set feeds.
        completedToolIDs = []
        toolOutputLines = []
        // A new session: the core-memory snapshot is read again, picking up the last one's saves.
        beginMemorySession()
    }

    /// Folds older turns into the summary once the working history is over budget. Never
    /// the last turn, and never inside a turn, so a tool result stays with its request.
    func compactIfNeeded() {
        let start = sessionStartIndex
        let current = tailStartIndex
        let next = AgentSessionBoundary.compactionStart(
            messages[start...], current: current, budget: workingBudget)
        guard next > current, messages.indices.contains(next) else { return }
        compactedTailStartID = messages[next].id
        compactionCount += 1
        // P1-29: compaction is the one operation that makes a conversation shorter **while
        // the person is still in it**, and nothing recorded that it had happened — the visible
        // count of turns and the model's actual history are two different numbers, and a person
        // asking "what did it forget?" had no way to find the boundary. Counted, not quoted:
        // the summary is where the erased words now live.
        AgentAuditLog.shared.record(
            kind: .request, title: "History compacted",
            detail: "\(next - start) message(s) folded into a summary · \(compactionCount) total.",
            turnID: RealtimeAgent.shared.currentTurnID, conversationID: sessionID)
        // The summary replaced turns the snapshot was frozen beside; read memory again.
        beginMemorySession()
    }

    /// The summary of this session's folded turns within `limit`, or empty.
    func compactionSummary(limit: Int = AgentSessionBoundary.summaryLimit) -> String {
        let start = sessionStartIndex
        let tail = tailStartIndex
        guard tail > start else { return "" }
        return AgentSessionBoundary.summary(of: messages[start..<tail], limit: limit)
    }

    var hasPriorAssistantTurn: Bool {
        currentSessionMessages.dropLast().contains { $0.role == "assistant" }
    }

    /// The last user row is the active request; include only completed earlier turns.
    /// Fit whole turns from the tail so a long tool answer cannot erase its question.
    /// Turns folded by compaction arrive first, as one summary labelled reference-only.
    ///
    /// `scrubToolClaims` is P1-11's: the two views a model is shown this turn (the planner's
    /// string context and the first pass's chat history) ask for the claim sentences to be
    /// dropped, because a 4B model copies an earlier turn's fabricated sentence out of the
    /// history rather than inventing one (G turns A1, A6, A7). The stored rows and the
    /// sidebar are not touched, and every other caller keeps the plain view.
    /// P1-18: `perMessageCharacters` defaults to 1,800 and **must keep doing so**. It is not
    /// "the old constant": the voice frontend asks for 1,400 in total and passes nothing here,
    /// and `perMessageCap(budget: 1_400)` is 560, so defaulting to the budget's own share would
    /// silently halve voice history. The three typed sites pass the cap explicitly.
    func contextForCurrentTurn(maxCharacters: Int? = nil, scrubToolClaims: Bool = false,
                               perMessageCharacters: Int = 1_800) -> String {
        let tail = messages[tailStartIndex...]
        let earlier = tail.last?.role == "user" ? tail.dropLast() : tail
        var remaining = min(Self.contextCharacters, max(0, maxCharacters ?? Self.contextCharacters))
        let summary = compactionSummary(limit: min(AgentSessionBoundary.summaryLimit, remaining / 3))
        remaining -= summary.isEmpty ? 0 : summary.count + 2
        var selected: [String] = []
        for message in earlier.reversed() {
            var label: String
            if message.role == "user" {
                label = switch message.source {
                case "voice": "User [voice]"
                case "text": "User [typed]"
                case "meeting": "User [meeting]"
                default: "User"
                }
            } else {
                let resultKind = message.toolResultIDs.flatMap { $0.isEmpty ? nil : $0.joined(separator: ", ") }
                    ?? message.contextKind
                label = "Assistant\(resultKind.map { " [\($0) result]" } ?? "")"
            }
            // Assistant rows only. What the person said is evidence about the request and is
            // never edited; a row that was entirely a claim leaves nothing to show, so it is
            // dropped rather than shown as a bare label.
            let body = scrubToolClaims && message.role != "user"
                ? ToolClaimGuard.scrubHistory(
                    message.modelContextText, roster: ToolClaimGuard.registryNames)
                : message.modelContextText
            guard !body.isEmpty else { continue }
            // P1-18: this message's share of the budget, so one long tool result cannot take
            // the room four exchanges need. The suffix is counted *inside* the room, because a
            // marker that pushes the context over the ceiling it is explaining is the same bug
            // one character to the right.
            let marker = AgentHistoryBudget.clippedSuffix
            let room = min(perMessageCharacters, remaining - label.count - 2)
            guard room > 0 else { break }
            let clipped = body.count > room
            let text = String(body.prefix(clipped ? max(0, room - marker.count) : room))
            let line = "\(label): \(text)\(clipped ? marker : "")"
            selected.append(line)
            // The separator counts too, so the joined context stays inside the budget.
            remaining -= line.count + 2
        }
        return ([summary] + selected.reversed()).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Keep the speaker roles intact for chat models. The previous string
    /// context put every past Assistant answer inside the current User message;
    /// The local model then copied a past answer when the person asked about an error.
    ///
    /// `scrubToolClaims` is P1-11's, and it drops sentences from **assistant** rows only:
    /// what the person said is evidence about the request and stays exactly as written.
    /// `perMessageCharacters` defaults to 1,800 for the voice frontend's sake, exactly as
    /// `contextForCurrentTurn`'s does — see that doc comment before changing either.
    func chatHistoryForCurrentTurn(maxCharacters: Int, excludingLastUser: Bool = true,
                                  includeDeliveryNotes: Bool = true,
                                  scrubToolClaims: Bool = false,
                                  perMessageCharacters: Int = 1_800) -> [LLMChatMessage] {
        let tail = messages[tailStartIndex...]
        let earlier = excludingLastUser && tail.last?.role == "user" ? tail.dropLast() : tail
        var remaining = max(0, maxCharacters)
        // Folded turns lead as one message whose header says they are not new requests.
        let summary = compactionSummary(limit: min(AgentSessionBoundary.summaryLimit, remaining / 3))
        remaining -= summary.count
        var selected: [LLMChatMessage] = []
        for message in earlier.reversed() {
            guard message.role == "user" || message.role == "assistant" else { continue }
            // P1-18, and the same rule as `contextForCurrentTurn`. This call site's default
            // stays 1,800 — the voice frontend passes 1,400 in total and P4-08 owns its
            // history, and `perMessageCap(budget: 1_400)` would be 560.
            let marker = AgentHistoryBudget.clippedSuffix
            let room = min(perMessageCharacters, remaining)
            guard room > 0 else { break }
            let raw = includeDeliveryNotes ? message.modelContextText : message.text
            // Assistant rows only, for the reason `contextForCurrentTurn` gives: the claim
            // sentences in an earlier answer are the ones a model copies back as its own.
            let body = scrubToolClaims && message.role == "assistant"
                ? ToolClaimGuard.scrubHistory(raw, roster: ToolClaimGuard.registryNames)
                : raw
            guard !body.isEmpty else { continue }
            let clipped = body.count > room
            let content = String(body.prefix(clipped ? max(0, room - marker.count) : room))
                + (clipped ? marker : "")
            selected.append(LLMChatMessage(
                role: message.role == "user" ? .user : .assistant,
                content: content
            ))
            remaining -= content.count
        }
        let history = Array(selected.reversed())
        return summary.isEmpty ? history : [LLMChatMessage(role: .user, content: summary)] + history
    }

    /// Delivery is application context, not words the assistant said. Keep it
    /// separate from transcript roles so a model cannot imitate diagnostic prose.
    var latestVoiceDeliveryContext: String {
        guard let message = messages.last(where: {
            $0.role == "assistant" && $0.contextKind != Self.routineSuggestionContextKind
        }),
              let delivery = message.speechDelivery else { return "" }
        if delivery.status == "completed" { return "The previous answer finished playing." }
        if delivery.completedText.isEmpty {
            return "The previous answer was not fully played; no complete sentence is confirmed heard."
        }
        return "The previous answer was not fully played. Confirmed heard text (data): "
            + String(delivery.completedText.prefix(350))
    }

    @discardableResult
    func recordUser(_ text: String, source: AgentUtteranceSource? = nil, deferReview: Bool = false) -> UUID {
        if lastSuppressedVoice?.text != Self.normalized(text) {
            lastSuppressedVoice = nil
        }
        // Silence long enough ends the session before this row opens the next one.
        endSessionIfIdle()
        let message = Message(role: "user", text: String(text.prefix(Self.maxStoredCharacters)), source: source?.rawValue)
        append(message)
        if !deferReview { admitUserReview(message.id) }
        return message.id
    }

    /// Same review counter/callback, admitted only after a pending voice turn is classified.
    func admitUserReview(_ id: UUID) {
        guard messages.contains(where: { $0.id == id && $0.role == "user" && $0.source != "meeting" && $0.sessionID == sessionID }) else { return }
        userTurnsSinceReview += 1
        if userTurnsSinceReview >= AgentSessionBoundary.reviewEveryUserTurns {
            userTurnsSinceReview = 0
            onReviewRequest?(ReviewRequest(sessionID: sessionID, reason: .turnInterval,
                                           messages: Array(currentSessionMessages)))
        }
    }

    /// Remove only the actual captured user row; never borrow a later same-text turn.
    @discardableResult
    func retractLastUser(_ text: String, id: UUID? = nil) -> Bool {
        let index: Int?
        if let id { index = messages.firstIndex(where: { $0.id == id }) }
        else { index = messages.indices.last }
        guard let index, messages[index].role == "user", messages[index].source == "voice",
              messages[index].sessionID == sessionID,
              messages[index].text == String(text.prefix(Self.maxStoredCharacters)) else { return false }
        messages.remove(at: index)
        if let fileURL {
            do { try MainActorSection.run("session.save") { try Self.save(messages, to: fileURL) } }
            catch { Log.agent.error("Could not save Agent conversation: \(error.localizedDescription, privacy: .public)") }
        }
        return true
    }

    /// Recognizes literal committed user words, then uses the existing memory guards.
    /// No earlier user turn, tool output, generated reply or inferred identity is a source.
    func rememberExplicitStatement(_ text: String, store: NextMemory = .shared) {
        guard Settings.shared.agentMemoryEnabled, store.isEnabled,
              let index = messages.indices.last,
              messages[index].role == "user", messages[index].contextKind == nil,
              ["text", "voice"].contains(messages[index].source ?? ""),
              messages[index].sessionID == sessionID, messages[index].text == text,
              messages[index].rememberedFacts == nil else { return }
        // The existing explicit-command producer owns Remember directives, including
        // its verified confirmation. Do not issue a second save beside that action.
        guard AgentDirectIntent.memorySaveCall(text) == nil else { return }
        let provenance = MemoryProvenance(origin: .userConversation,
            occurredAt: messages[index].at, sessionID: sessionID,
            userText: [text], untrustedText: [])
        var feedback: [String] = []
        for fact in ExplicitMemoryStatement.extract(text, userName: "") {
            do {
                let outcome = try MemoryToolExecutor.remember(kind: .profile, text: fact,
                    provenance: provenance, store: store)
                guard store.entry(id: outcome.entry.id)?.text == outcome.entry.text else { continue }
                feedback.append((outcome.wasDuplicate ? "Already remembered: " : "Remembered: ")
                    + outcome.entry.text)
            } catch {
                // Error descriptions can contain the full memory budget. Record only
                // bounded refusal metadata, never fact text or stored private contents.
                let category: String
                if case MemoryWriteError.overBudget = error { category = "full" }
                else if case MemoryWriteError.storage = error { category = "storage" }
                else { category = "guard" }
                AgentAuditLog.shared.record(kind: .tool, title: "Memory not saved", detail: category)
            }
        }
        if !feedback.isEmpty { messages[index].rememberedFacts = feedback }
        // The next ordinary conversation append persists this optional feedback with
        // the existing snapshot. A second full-history save on the input path is avoided.
    }

    @discardableResult
    func recordAssistant(_ text: String, contextKind: String? = nil,
                         toolResultIDs: [String]? = nil,
                         source: AgentUtteranceSource? = nil,
                         messageID: UUID? = nil, at: Date? = nil,
                         knowledgeClaims: [KnowledgeClaim]? = nil,
                         knowledgeCitations: [KnowledgeCitation]? = nil) -> UUID {
        let storedText = String(text.prefix(Self.maxStoredCharacters))
        // Only the current result's canonical successful IDs, bounded by the existing call cap.
        // Conversation-global completed IDs say nothing about this answer's provenance.
        let verifiedIDs = Array(Set((toolResultIDs ?? []).filter {
            AgentToolRegistry.shared.tool(named: $0)?.id == $0
        })).sorted().prefix(AgentToolLoop.defaultMaxCalls)
        let claimedText = knowledgeClaims?.map(\.text).joined(separator: " ")
        func normalized(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        }
        // Source rows are another rendering of this same stored message. A capped or
        // mismatched answer must use its canonical plain row, never a longer duplicate.
        let retainsSourceRows = claimedText.map {
            text == storedText && $0.count <= Self.maxStoredCharacters
                && normalized($0) == normalized(storedText)
        } ?? false
        let message = Message(
            id: messageID ?? UUID(),
            role: "assistant", text: storedText,
            contextKind: contextKind, toolResultIDs: verifiedIDs.isEmpty ? nil : Array(verifiedIDs),
            knowledgeClaims: retainsSourceRows ? knowledgeClaims : nil,
            knowledgeCitations: retainsSourceRows ? knowledgeCitations : nil, at: at ?? Date(), source: source?.rawValue,
            speechDelivery: source == .voice ? VoiceSpeechDelivery() : nil)
        // An explicitly supplied `at` is the visible draft's own time (the answer the
        // pane already showed); the commit keeps that row identity and position rather
        // than re-stamping it at commit time. Rows without one keep the clock stamp.
        append(message, at: at)
        // Only after an answer to the user, not a background task's announcement.
        if contextKind != Self.backgroundTaskContextKind { offerRoutineSuggestionOnce() }
        return message.id
    }

    /// A routine suggestion the review recorded in an earlier session is offered once, after
    /// the first answer of a later one. It is shown, not spoken, and never creates anything:
    /// a yes goes through `schedule.create` and its confirmation like any other request.
    func offerRoutineSuggestionOnce() {
        guard !routineOfferChecked, let routineOfferProvider else { return }
        routineOfferChecked = true
        guard let offer = routineOfferProvider(sessionID) else { return }
        append(Message(role: "assistant", text: offer, contextKind: Self.routineSuggestionContextKind))
    }

    func updateSpeech(messageID: UUID, delivery: VoiceSpeechDelivery) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].speechDelivery != delivery else { return }
        messages[index].speechDelivery = delivery
        guard let fileURL else { return }
        // P2-01: re-encoding and atomically writing the whole conversation on the main actor
        // is one of the named candidates for a turn's stall, so it is labelled rather than
        // guessed at. Whether it *is* the stall is the probe's answer, not this comment's.
        do {
            try MainActorSection.run("session.save") { try Self.save(messages, to: fileURL) }
        } catch {
            Log.agent.error("Could not save speech delivery: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// SpeechAnalyzer sometimes revises a cumulative snapshot after an endpoint.
    /// Replaying that same voice text must not re-run a cloud search or write.
    /// A text request remains repeatable; a voice request is deduped briefly.
    func isRecentDuplicateVoiceTurn(_ text: String, now: Date = Date()) -> Bool {
        let normalized = Self.normalized(text)
        if let lastSuppressedVoice,
           now.timeIntervalSince(lastSuppressedVoice.at) < 12,
           lastSuppressedVoice.text == normalized {
            self.lastSuppressedVoice = (normalized, now)
            return true
        }
        // The routine offer follows an answer without being one.
        let answered = messages.filter { $0.contextKind != Self.routineSuggestionContextKind }
        guard answered.count >= 2 else { return false }
        let last = answered[answered.count - 1]
        let previous = answered[answered.count - 2]
        guard last.role == "assistant", previous.role == "user", previous.source == "voice",
              now.timeIntervalSince(previous.at) < 12 else { return false }
        guard Self.normalized(previous.text) == normalized else { return false }
        lastSuppressedVoice = (normalized, now)
        return true
    }

    static func normalized(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// **Start a new conversation.** The session ends the way an idle one does — so it *is*
    /// indexed and reviewed — and the pane shows an empty chat. Nothing is deleted.
    ///
    /// This was `clear()`, and the button that called it was labelled "Clear conversation" with
    /// a trash can: the same method reached through a hook that removed **every** conversation
    /// ever indexed, not the current one. The design comment said so and `--selftest-index`
    /// pinned it as correct, so nothing failed and nothing logged — but a person reads a trash
    /// icon labelled "Clear conversation" as "tidy this chat", and on 27 September the audit
    /// found deleted chunks for about 21 sessions still in `knowledge.sqlite-wal`'s free pages.
    /// P1-26 splits the two meanings: this starts a conversation, and `forgetAllConversations()`
    /// is the one that deletes, behind a confirmation that says what it removes.
    func startNewConversation() {
        let erased = messages.count
        endSession(.newConversation)
        messages.removeAll()
        lastSuppressedVoice = nil
        completedToolIDs = []
        toolOutputLines = []
        if let fileURL { try? Self.emptyPayload.write(to: fileURL) }
        AgentAuditLog.shared.record(
            kind: .request, title: "New conversation",
            detail: "\(erased) message(s) left behind.")
    }

    /// *Forget all conversations*: the person's own deleting action, and the only path that
    /// removes anything from the index. The session is ended and handed to the review first, so
    /// the memory side keeps what it needs, and then every row goes.
    func forgetAllConversations() {
        let erased = messages.count
        endSession(.cleared)
        messages.removeAll()
        lastSuppressedVoice = nil
        completedToolIDs = []
        toolOutputLines = []
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        onConversationCleared?()
        AgentAuditLog.shared.record(
            kind: .request, title: "Conversations forgotten",
            detail: "\(erased) message(s) deleted.")
    }

    /// What an empty `agent-conversation.json` holds. Written by `startNewConversation` rather
    /// than removing the file, so the next session loads an empty store from a file that exists
    /// — a missing file is what the old path produced, and "absent" and "empty" are different
    /// states to anything reading it.
    static let emptyPayload = Data("{\"sessions\":[]}".utf8)

    /// What the user said recently, for memory provenance. Meeting-sourced rows are left
    /// out: a meeting transcript line is evidence, not the user talking to the Agent.
    func recentUserTexts(limit: Int = 6) -> [String] {
        messages.filter { $0.role == "user" && $0.source != "meeting" }
            .suffix(limit)
            .map(\.text)
    }

    /// Recent assistant turns. Every one may carry tool output (mail, files, calendar, a task
    /// or voice-worker result), and not every path tags its reply, so memory provenance
    /// treats them all as content the user did not write.
    func recentAssistantTexts(limit: Int = 6) -> [String] {
        messages.filter { $0.role == "assistant" }
            .suffix(limit)
            .map(\.text)
    }

    func append(_ message: Message, at: Date? = nil) {
        var message = message
        // The clock stamp is the default so idle boundaries and the fake-clock seam
        // keep working; a caller-supplied `at` (the committed visible draft) wins.
        message.at = at ?? now()
        message.sessionID = sessionID
        messages.append(message)
        if messages.count > Self.maxMessages {
            messages.removeFirst(messages.count - Self.maxMessages)
        }
        compactIfNeeded()
        guard let fileURL else { return }
        // P2-01: labelled, not blamed. See `updateSpeech`.
        do {
            try MainActorSection.run("session.save") { try Self.save(messages, to: fileURL) }
        } catch {
            Log.agent.error("Could not save Agent conversation: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func load(from url: URL) -> [Message] {
        guard let data = try? Data(contentsOf: url),
              let loaded = try? JSONDecoder().decode([Message].self, from: data)
        else { return [] }
        return loaded
    }

    static func save(_ rows: [Message], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode(rows).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
    }

    static func persistenceSelfTest() -> Bool {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nextnotes-agent-session-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let sample = [
            Message(role: "user", text: "What's today?", source: "text"),
            Message(role: "assistant", text: "The budget is 42.", contextKind: "files")
        ]
        do {
            try save(sample, to: url)
            let loaded = load(from: url)
            return loaded.count == 2 && loaded[0].id == sample[0].id
                && loaded[0].source == "text"
                && loaded[1].text == sample[1].text
                && loaded[1].contextKind == "files"
                && loaded[1].source == nil
        } catch { return false }
    }
}

/// Registered real-model voice probes deliberately reach the frontend without a fixture.
enum VoiceRealModelSelfTests {
    static let flags = ["--selftest-voice-pipeline", "--selftest-voice-latency",
                        "--selftest-voice-frontend", "--selftest-voice-local",
                        "--selftest-voice-capabilities-live"]
    static var isRunning: Bool { flags.contains(where: CommandLine.arguments.contains) }
}
