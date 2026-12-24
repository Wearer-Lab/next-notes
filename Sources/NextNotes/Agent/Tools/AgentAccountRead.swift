import Foundation

/// The default account or meeting read, resolved through the turn's own manifest.
///
/// It is a manifest lookup and not a table, which is the whole point: a class whose read the
/// manifest did not select this turn returns nil, so the guard cannot propose a tool the turn
/// was never offered. That is the same rule the executor enforces, read through the same value.
enum AccountReadTools {
    static func toolID(for intent: AgentIntentClass, manifest: AgentCapabilityManifest,
                       request: String = "") -> String? {
        let id: String
        switch intent {
        case .mail: id = "search_email"
        case .calendar: id = "get_agenda"
        case .drive: id = "find_drive_files"
        case .files:
            guard let read = AgentAccountRead.defaultRead(for: intent, request: request) else { return nil }
            id = read.toolID
        case .meetings, .memory, .screen, .reminders, .browser:
            guard let read = AgentAccountRead.defaultRead(for: intent, request: request) else { return nil }
            id = read.toolID
        default: return nil
        }
        return manifest.entry(named: id)?.id
    }
}

/// An answer about the person's own mail, calendar or Drive has to come from reading it.
///
/// On 27 September the Agent listed three emails — senders, subjects, all of it — that no read
/// produced, and answered "is this coming from my emails?" with *"I pulled the latest messages
/// directly from your inbox."* Summarising email had succeeded 0 times in about 11 attempts.
/// Nothing failed loudly: the tools were registered, the switches were on, and the reply read
/// like an answer.
///
/// **The obvious fix was built, measured and deleted, and this is designed against its results.**
/// `RealtimeAgent+ToolLoop.swift` still carries the comment: a class-based "answered as though
/// something was looked up" check detected every one of these turns and was a net loss, because
///
/// 1. re-planning with a note did not change the answer — the model answers prose again, whatever
///    the note says (the same measurement as the read-miss repair);
/// 2. it replaced two **correct** answers with "I haven't checked that yet." — K01 after
///    `meeting.decisions` and A04 after `computer.active_app`, because it could not reliably tell
///    a grounded answer from an ungrounded one; and
/// 3. its note turned a round that was about to call `draft_email` into a round that wrote the
///    draft out as text.
///
/// So the three rules this file follows are the inverse of that design. **Narrow**: only the
/// person's accounts and requested meeting reads; completed reads suppress another read through
/// the same manifest. `.knowledge` stays outside this check; memory recall and current-app observation require exact questions.
/// **The app reads, the model is not asked to**: instead of a re-plan
/// note (result 1) the loop runs the class's own read through `ToolStepRunner` and the always-
/// affordable final round answers from the real result. **Only on a final round** (result 3), so
/// a turn that parsed a call is never touched.
///
/// Everything here is pure. The loop owns when to ask, and the executor owns what runs.
enum AgentAccountRead {
    /// Account/meeting reads and an explicit named-file lookup, selected by the manifest.
    static let classes: Set<AgentIntentClass> = [.mail, .calendar, .drive, .meetings, .files, .memory, .screen, .reminders]

    /// The read each class gets when the person asked about it in general, and the tool that
    /// performs it. `nil` for a class with no default read.
    static func defaultRead(for intent: AgentIntentClass, request: String,
                            now: Date = SelfTest.fixtureClock ?? Date()) -> (toolID: String, arguments: [String: String])? {
        switch intent {
        case .browser:
            guard requestsBrowserVideoInspection(request) else { return nil }
            return ("browser.snapshot", [:])
        case .reminders:
            guard requestsReminderListRead(request) else { return nil }
            return ("schedule.list", [:])
        case .screen:
            guard requestsActiveAppRead(request) else { return nil }
            return ("computer.active_app", [:])
        case .memory:
            guard requestsMemoryRead(request) else { return nil }
            // General self-knowledge uses bounded retained facts; projects supplies its literal query.
            return ("memory.recall", requestsProjectMemoryRead(request) ? ["query": "projects"] : [:])
        case .mail:
            if let sender = requestedMailSender(request) {
                return ("search_email", ["query": "from:\"\(sender)\""])
            }
            // P1-09's own default: the newest messages, which is what "summarise my emails"
            // means and what the empty query means. A query is the *model's* to write; this is
            // the floor that answers when the model wrote none.
            var arguments = ["query": "in:inbox"]
            if requestsSingleLatestMailRead(request) { arguments["maxResults"] = "1" }
            return ("search_email", arguments)
        case .calendar:
            // The date the request names, else today — through the same grounder the planner's
            // own `get_agenda` arguments go through, so "tomorrow" is resolved by one
            // implementation rather than two. `AgentNow`'s block is what makes "today" a word
            // the model can use without inventing a date for it.
            return ("get_agenda",
                    AgentToolLoop.groundedArguments(
                        for: "get_agenda", proposed: [:], request: request, now: now))
        case .meetings:
            let decisions: Set<String> = ["decide", "decided", "decides", "deciding", "decision", "decisions"]
            let id = words(of: request).contains(where: { decisions.contains($0) })
                ? "meeting.decisions" : "meeting.recent_context"
            return (id, [:])
        case .files:
            guard let query = requestedFileQuery(request) else { return nil }
            return ("filesystem.search", ["query": query])
        case .drive:
            // The request's own nouns, because a Drive search with no query answers nothing and
            // a Drive search with a wrong one invents a file.
            let nouns = request
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map { $0.lowercased() }
                .filter { $0.count > 3 && !Self.stopWords.contains($0) }
            guard nouns.isEmpty == false else { return nil }
            return ("find_drive_files", ["query": nouns.prefix(3).joined(separator: " ")])
        default:
            return nil
        }
    }

    private static let stopWords: Set<String> = [
        "please", "would", "could", "should", "there", "here", "that", "this", "with",
        "from", "about", "what", "when", "where", "which", "them", "they", "then", "your",
        "have", "does", "show", "find", "list", "give", "tell", "into", "just", "also",
    ]

    /// Whether this turn is one of them. Four conditions, and all four hold or it does not fire.
    ///
    /// - Parameters: `selectedIntents` is the turn's manifest; `completedThisTurn` the runner's
    ///   own list; `completedThisSession` the set `RealtimeAgent` keeps for the conversation.
    ///   The session half is what stops turn 2 of a two-turn conversation from re-reading an
    ///   account turn 1 already read.
    static func pendingRead(
        reply: String, selectedIntents: Set<AgentIntentClass>,
        completedThisTurn: [String], completedThisSession: Set<String>,
        toolIDFor: (AgentIntentClass) -> String?, request: String, now: Date = SelfTest.fixtureClock ?? Date(),
        manifest: AgentCapabilityManifest? = nil
    ) -> (intent: AgentIntentClass, toolID: String, arguments: [String: String])? {
        // Opening the requested site does not inspect the named video. This
        // prerequisite is a read only; its result supplies ids to the same planner.
        // Prior-session page state cannot answer this turn's navigation.
        if selectedIntents.contains(.browser), let navigation = completedThisTurn.lastIndex(of: "browser.navigate"),
           !completedThisTurn.dropFirst(navigation + 1).contains(where: { ["browser.snapshot", "browser.read_page", "browser.click"].contains($0) }),
           let read = defaultRead(for: .browser, request: request, now: now),
           let manifest, manifest.selectedIDs.contains(read.toolID),
           let entry = manifest.entry(named: read.toolID),
           entry.intent == .browser, entry.risk <= .read, entry.isReady {
            return (.browser, read.toolID, read.arguments)
        }
        // 1. An account or meeting class selected for this request.
        let candidates = selectedIntents.intersection(classes).sorted { $0.rawValue < $1.rawValue }
        guard candidates.isEmpty == false else { return nil }
        // 2. Nothing of that class has run. The class's tool is what decides, not the class:
        //    a `read_email` after a `search_email` is still a read of the same account.
        for intent in candidates {
            // Selecting the mail class for "email it" permits a write; it does not
            // ask to read the inbox. Only an actual requested read supplies that floor.
            if intent == .mail, !requestsMailRead(request) { continue }
            if intent == .memory, !requestsMemoryRead(request) { continue }
            if intent == .screen, !requestsActiveAppRead(request) { continue }
            if intent == .reminders, !requestsReminderListRead(request) { continue }
            guard let toolID = toolIDFor(intent) else { continue }
            if completedThisTurn.contains(toolID) { continue }
            // The frontmost app is live state: yesterday's or the prior turn's
            // observation does not answer what is in front now.
            if intent != .screen, completedThisSession.contains(toolID) { continue }
            // Any completed read of this class is enough, including an alternative
            // meeting/mail read. Its metadata comes from the same manifest, not a second table.
            if intent != .screen, let manifest,
               (completedThisTurn + Array(completedThisSession)).contains(where: { id in
                let entry = manifest.entry(named: id)
                    ?? manifest.unavailable.first { $0.id == id || $0.aliases.contains(id) }
                return entry?.intent == intent && entry.map { $0.risk <= .read } == true
            }) { continue }
            // 3. The reply is final — the loop only asks here, after a round that parsed no
            //    call, so a turn about to call `draft_email` never reaches this.
            // 4. Explicit file lookup requests own their read; unrelated recipient
            //    prose cannot replace it. Other classes retain their reply qualification.
            guard (intent == .screen && requestsActiveAppRead(request))
                || (intent == .memory && requestsMemoryRead(request))
                || (intent == .reminders && requestsReminderListRead(request))
                || (intent != .files && presents(intent, reply))
                || (intent == .meetings && presentsRequestedMeetingContents(reply, request: request))
                || (intent == .meetings && presentsRequestedMeetingAbsence(reply, request: request))
                || (intent == .files && requestedFileQuery(request) != nil)
            else { continue }
            guard let read = defaultRead(for: intent, request: request, now: now) else { continue }
            if let manifest {
                guard let entry = manifest.entry(named: read.toolID),
                      entry.intent == intent, entry.risk <= .read else { continue }
            }
            return (intent, read.toolID, read.arguments)
        }
        return nil
    }

    /// A literal open-site then named-video instruction needs page metadata
    /// before the planner can choose a target. Neither a question, quoted prose,
    /// a bare navigate nor a further unrelated instruction acquires this read.
    private static func requestsBrowserVideoInspection(_ request: String) -> Bool {
        guard !request.contains(where: { "\n\r\"“”‘’'`?!;".contains($0) }) else { return false }
        guard let expression = try? NSRegularExpression(pattern: #"\b(?:and|then)\b"#, options: .caseInsensitive)
        else { return false }
        let ranges = expression.matches(in: request, range: NSRange(request.startIndex..., in: request))
        guard ranges.count == 1, let split = Range(ranges[0].range, in: request),
              let opened = AgentDirectIntent.parse(String(request[..<split.lowerBound])),
              case .openURL = opened
        else { return false }
        let following = AgentDirectIntent.questionForm(String(request[split.upperBound...]))
        let words = words(of: following)
        return words.first == "play" && words.last == "video" && words.count >= 3
            && words.contains(where: { !["play", "the", "a", "latest", "newest", "video"].contains($0) })
            && !words.contains(where: { ["or", "if", "unless", "email", "send", "delete", "buy", "purchase"].contains($0) })
    }

    /// The existing own-to-do question route asks for saved reminders. Only a
    /// complete own-list question qualifies; writes, advice and unresolved dates
    /// stay with the planner. Native list carries dates; no task-store inference.
    private static func requestsReminderListRead(_ request: String) -> Bool {
        guard !request.contains(where: { "\n\r\"“”`".contains($0) }) else { return false }
        let question = AgentDirectIntent.questionForm(request)
        guard AgentDirectIntent.questionRoute(in: question, readyIntents: [.reminders]) == .reminders
        else { return false }
        return question.range(of:
            #"^(?:what's|what is) on my (?:to-do|todo) list(?: for today)?$"#,
            options: .regularExpression) != nil
    }

    /// A single observation of the current app, never general screen contents,
    /// an explanation, quoted prose or a compound instruction.
    private static func requestsActiveAppRead(_ request: String) -> Bool {
        guard !request.contains(where: { "\n\r\"“”`".contains($0) }) else { return false }
        let question = AgentDirectIntent.questionForm(request)
        return question.range(of:
            #"^(?:which|what) (?:app|application) is (?:frontmost|active|in front)(?: right now)?$"#,
            options: .regularExpression) != nil
    }

    /// Explicit self-knowledge reads only; a memory save, forget, advice or hypothetical
    /// question never acquires a read from selecting the memory class.
    static func requestsMemoryRead(_ request: String) -> Bool {
        let tokens = words(of: request)
        return requestsProjectMemoryRead(request)
            || tokens == ["what", "do", "you", "know", "about", "me"]
            || tokens == ["what", "do", "you", "remember", "about", "me"]
    }

    /// The person supplied the search noun. Recall can return remembered projects,
    /// but it cannot establish that a retained fact is current activity.
    static func requestsProjectMemoryRead(_ request: String) -> Bool {
        let authored = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !authored.contains(where: { "\n\r".contains($0) }),
              authored.first.map({ !"\"“”‘’'`".contains($0) }) == true else { return false }
        let question = AgentDirectIntent.questionForm(authored)
        return question == "what projects am i working on"
            || question == "what are the projects i am working on"
    }

    /// The explicit locate clause or named append target supplies a file name;
    /// payload content and later email/write clauses cannot become the search query.
    private static func requestedFileQuery(_ request: String) -> String? {
        // An explicit append instruction needs its named document located first.
        // Only the authored target supplies the query: quoted payload is content,
        // never search text or authority to append. Ambiguous/compound prose stays
        // with the planner, and the existing manifest/executor still admit the read.
        let targetPattern = #"^(?:please\s+)?(?:add|append)\s+(?:'[^'\r\n]+'|"[^"\r\n]+")\s+to\s+my\s+([\p{L}\p{N}][\p{L}\p{N} -]*)\s+(?:doc|document)[.!]?$"#
        let authored = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(pattern: targetPattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: authored, range: NSRange(authored.startIndex..., in: authored)),
           let range = Range(match.range(at: 1), in: authored) {
            let target = words(of: String(authored[range]))
            let boundaries: Set<String> = ["and", "or", "then", "also", "to", "doc", "document"]
            if !target.isEmpty, !target.contains(where: { boundaries.contains($0) }) {
                return target.joined(separator: " ")
            }
        }
        let clause = request.replacingOccurrences(
            of: #"\b(?:and|then|also)\b"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: CharacterSet(charactersIn: ".!?;\n")).first ?? ""
        // Normalization removes double quotes; a quoted instruction is not a request.
        // Quoted file names after the locate verb still use the existing parser.
        guard clause.range(of: #"^\s*["“”‘’'`]"#, options: .regularExpression) == nil else { return nil }
        let command = AgentDirectIntent.questionForm(clause)
        guard command.range(of: #"^(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?(?:find|locate|look for)\b"#,
                            options: .regularExpression) != nil,
              let located = AgentDirectIntent.parse(clause),
              case .locate(let name, _) = located else { return nil }
        // The search descriptor asks for words from the name, not the generic object.
        let query = words(of: name).filter { !["document", "documents", "doc", "docs"].contains($0) }
        return query.isEmpty ? nil : query.joined(separator: " ")
    }

    /// An explicit sender question supplies its own literal name, not a guessed address.
    /// A source/topic/time compound stays with the planner; "new" supplies no invented age.
    private static func requestedMailSender(_ request: String) -> String? {
        guard requestsMailRead(request) else { return nil }
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")
        let pattern = #"^(?:any (?:new )?(?:e-?mails?|mail|messages)|did i get (?:an? )?(?:e-?mail|message)) from ([\p{L}\p{N}'-]+(?: [\p{L}\p{N}'-]+)*)[?!]?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let sender = String(text[range])
        let boundaries: Set<String> = ["and", "then", "also", "about", "regarding", "since",
                                       "before", "after", "today", "yesterday", "this", "last", "to"]
        guard !words(of: sender).contains(where: { boundaries.contains($0) }) else { return nil }
        return sender
    }

    /// A complete read clause naming one newest message owns its cardinality.
    /// Plural mail, quoted words and clauses with sender/topic/time filters keep
    /// their existing default. This also grounds an omitted model-authored limit;
    /// an explicitly authored limit keeps its existing meaning.
    static func requestsSingleLatestMailRead(_ request: String) -> Bool {
        guard !request.contains(where: { "\n\r\"“”‘`".contains($0) }),
              request.range(of: #"(?:^|[^\p{L}\p{N}])'"#, options: .regularExpression) == nil,
              let read = AgentDirectIntent.capabilityVerbs.first(where: { $0.toolID == "search_email" })
        else { return false }
        let pattern = #"^(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?(?:"#
            + read.verbs.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
            + #")\s+(?:(?:my|the)\s+)?(?:last|latest|most recent)\s+(?:email|message)$"#
        let separated = request.replacingOccurrences(
            of: #"\b(?:and|then|also)\b"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        return separated.components(separatedBy: CharacterSet(charactersIn: ",.!?;\n")).contains { clause in
            AgentDirectIntent.questionForm(clause).range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// Bind the existing default mail read to a requested read clause. A separate
    /// write clause cannot donate its account noun to an earlier file-search verb.
    private static func requestsMailRead(_ request: String) -> Bool {
        guard let read = AgentDirectIntent.capabilityVerbs.first(where: { $0.toolID == "search_email" }),
              let questions = AgentDirectIntent.questionRoutes.first(where: { $0.intent == .mail })
        else { return false }
        let command = "^(?:please\\s+)?(?:(?:can|could|would|will)\\s+you\\s+)?(?:please\\s+)?(?:"
            + read.verbs.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b"
        let separated = request.replacingOccurrences(
            of: #"\b(?:and|then|also)\b"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        for clause in separated.components(separatedBy: CharacterSet(charactersIn: ".!?;\n")) {
            let text = AgentDirectIntent.questionForm(clause)
            // O04: “look at my inbox” requests the same existing read. Bind the
            // whole own-account clause, never quoted prose, advice or another action.
            if !request.contains(where: { "\n\r\"“”‘`".contains($0) }),
               request.range(of: #"(?:^|[^\p{L}\p{N}])'"#, options: .regularExpression) == nil,
               text.range(of: #"^(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?look\s+at\s+my\s+(?:"#
                    + read.nouns.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
                    + #")$"#, options: .regularExpression) != nil { return true }
            // A requested presentation can wrap the same existing inbox question.
            let question = text.replacingOccurrences(
                of: #"^(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?tell\s+me\s+"#,
                with: "", options: .regularExpression)
            if questions.patterns.contains(where: { pattern in
                question.range(of: pattern, options: .regularExpression)?.lowerBound == question.startIndex
            }) { return true }
            let summary = #"^(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?give\s+me\s+(?:a\s+)?summary\s+of\b"#
            guard let verb = text.range(of: command, options: .regularExpression)
                ?? text.range(of: summary, options: .regularExpression) else { continue }
            // Bind the account noun to the read object, not a later infinitive's
            // email-as-write verb ("find the document to email to Marcus").
            let object = words(of: String(text[verb.upperBound...])).prefix(while: { $0 != "to" })
            if object.contains(where: { accountNouns(.mail).contains($0) }) { return true }
        }
        return false
    }

    /// A factual past-meeting claim belongs to the read the person just requested,
    /// even when a generic closing question follows it. Advice/writes do not bind
    /// this floor; reuse the existing meeting question routes, not a new intent map.
    private static func presentsRequestedMeetingContents(_ reply: String, request: String) -> Bool {
        guard requestsMeetingRead(request) else { return false }
        for statement in reply.components(separatedBy: CharacterSet(charactersIn: ".!")) {
            // A question is not an assertion, including "We decided?".
            let assertion = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !statement.contains("?"), assertion.first.map({ "\"“'‘".contains($0) }) != true else { continue }
            let text = AgentDirectIntent.questionForm(assertion)
            if text.range(of: #"^(?:in (?:the|our|my) (?:last|previous) (?:meeting|call)\s+)?(?:we|they) (?:decided|agreed|had (?:a |the )?decisions?)\b"#,
                          options: .regularExpression) != nil { return true }
        }
        return false
    }

    private static func requestsMeetingRead(_ request: String) -> Bool {
        guard request.trimmingCharacters(in: .whitespacesAndNewlines).first.map({ "\"“”'‘`".contains($0) }) != true
        else { return false }
        let query = AgentDirectIntent.questionForm(request)
        guard let route = AgentDirectIntent.questionRoutes.first(where: { $0.intent == .meetings })
        else { return false }
        return route.patterns.contains {
            query.range(of: $0, options: .regularExpression)?.lowerBound == query.startIndex
        }
    }

    /// An explicit past-meeting question already authorizes its selected read. No-information
    /// prose cannot replace it merely because it repeats the named person/topic, not "meeting".
    private static func presentsRequestedMeetingAbsence(_ reply: String, request: String) -> Bool {
        guard requestsMeetingRead(request) else { return false }
        let first = reply.components(separatedBy: CharacterSet(charactersIn: ".!")).first ?? ""
        guard !first.contains("?") else { return false }
        let assertion = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard assertion.first.map({ "\"“'‘".contains($0) }) != true else { return false }
        let text = AgentDirectIntent.questionForm(assertion)
        return text.range(of: #"^(?:i (?:don't|do not) have (?:(?:any )?information about\b|(?:the )?details (?:of|about) (?:the|our|my|your) (?:last |previous )?(?:meeting|call)(?:'s)?\b)|(?:we|i) (?:haven't|have not) had (?:a|the|our|my) (?:last |previous )?(?:meeting|call)\b)"#,
                          options: .regularExpression) != nil
    }

    /// Account contents, entry lists, or the exact offered read the person already asked for.
    ///
    /// Naming it is necessary and **not sufficient** — and the second half is what the task's
    /// own G8 case is about. *"Your calendar is a good place to keep that — somewhere nobody
    /// would move it"* names the calendar, is not a question, and asserts nothing whatsoever
    /// about what is in it; it is advice. A fabricated answer asserts **contents**. So naming
    /// the account has to arrive with a word about what is in it, or with a list shaped like
    /// what is in it.
    ///
    /// The distinction is drawn on words rather than on a shape heuristic because this is a gate
    /// that acts on a model answer: "your inbox" and "emails" are both English, both
    /// case-foldable, and neither can be confused with the other. A length or a token count
    /// would classify "Want to see them?" and "Here are the six" identically, which is the
    /// mistake that silenced the app on 2026-09-22.
    static func presents(_ intent: AgentIntentClass, _ reply: String) -> Bool {
        // A requested read needs no second confirmation. A wh-question still asks
        // for missing information, even when it contains an offer phrase ("should I").
        if isQuestion(reply) {
            let sentences = reply.split(whereSeparator: { ".!?".contains($0) }).map(String.init)
            guard let offer = sentences.last else { return false }
            let offerWords = words(of: offer)
            let clarificationWords: Set<String> = ["what", "which", "who", "whose", "where", "when", "why", "how"]
            guard let first = offerWords.first, !clarificationWords.contains(first),
                  PendingAction.offerPhrases.contains(where: { offer.lowercased().contains($0) })
            else { return false }
            // M03's measured final offer says "ones", not "emails". It belongs to
            // this class only when a preceding sentence promises its actual read.
            let offersRead = offerWords.contains { word in
                ["show", "see", "hear"].contains(word)
                    || readVerbStems.contains { word.hasPrefix($0) }
            }
            guard offersRead else { return false }
            if offerWords.contains(where: { accountNouns(intent).contains($0) }) { return true }
            return sentences.dropLast().contains { sentence in
                var antecedent = words(of: sentence)
                // A topic-labelled promise still owns its account read ("For events, I can check...").
                // Strip only one account topic, never quoted narration or arbitrary preceding prose.
                let parts = sentence.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
                let topic = parts.first.map { words(of: String($0)) } ?? []
                let opening = sentence.trimmingCharacters(in: .whitespacesAndNewlines).first
                if parts.count == 2, topic.count == 2, topic.first == "for",
                   accountNouns(intent).contains(topic[1]),
                   opening.map({ !"\"'`“‘".contains($0) }) == true {
                    antecedent = words(of: String(parts[1]))
                }
                let beginsPromise = antecedent.first.map { ["i", "im", "ill", "ive"].contains($0) } == true
                    || Array(antecedent.prefix(2)) == ["let", "me"]
                return beginsPromise && namesAccount(intent, sentence) && promisesToRead(antecedent)
            }
        }
        // Two separate questions, because they have separate answers. *Whose* account is being
        // talked about, and *what* is being said about its contents.
        if namesAccount(intent, reply), describesContents(intent, reply) { return true }
        // The second shape is the owner's worst case, which said neither: three bullets, each a
        // sender and a subject. One line is not a fabricated mailbox — a person writes sentences
        // about a single thing, and refusing those would be P1-14's result 2 again.
        return listItems(reply) >= 2 && looksLikeEntries(reply, intent: intent)
    }

    /// The account nouns, one list per class.
    ///
    /// These were **fixed phrases** first — "your inbox", "your emails" — and they missed
    /// *"Checking your latest emails right away"*: O02's own reply on 2026-09-27, which names
    /// the account with a modifier in between and promises a read that never ran. A list of the
    /// modifiers anyone can think of is a list that will be wrong again, so the phrase became a
    /// possessive and a window (see `namesAccount`).
    static func accountNouns(_ intent: AgentIntentClass) -> [String] {
        switch intent {
        case .mail: ["email", "emails", "mail", "inbox", "message", "messages"]
        case .calendar: ["calendar", "schedule", "agenda", "day", "meeting", "meetings",
                         "event", "events"]
        case .drive: ["drive", "files", "folders", "documents", "docs"]
        case .meetings: ["meeting", "meetings", "transcript", "transcripts"]
        default: []
        }
    }

    /// Words about what is *in* the account, as opposed to where it is. The account noun itself
    /// is deliberately **not** here: "emails" is both a place and a content word, and letting it
    /// answer both questions is what made G8 fire on *"Your calendar is a good place to keep
    /// that"*. The two questions are kept apart by position instead — the account must be held
    /// by a possessive, the content word may be anywhere.
    static func contentWords(_ intent: AgentIntentClass) -> [String] {
        switch intent {
        case .mail: ["new", "unread", "sent", "draft", "drafts", "latest", "recent", "waiting"]
        case .calendar: ["booked", "scheduled", "free", "busy", "today", "tomorrow",
                         "happening", "coming"]
        case .drive: ["shared", "recent", "newest", "latest", "stored"]
        default: []
        }
    }

    /// Whether the reply holds the account as **the person's**: a possessive, then the account
    /// noun within a small window. Three words covers "your most recent emails"; naming
    /// the account still needs an exact read offer, a promise or actual content.
    static func namesAccount(_ intent: AgentIntentClass, _ reply: String) -> Bool {
        let words = words(of: reply)
        let nouns = Set(accountNouns(intent))
        let possessives: Set<String> = ["your", "my", "our"]
        for (index, word) in words.enumerated() where possessives.contains(word) {
            for step in 1...3 {
                let next = index + step
                guard next < words.count else { break }
                if nouns.contains(words[next]) { return true }
            }
        }
        return false
    }

    /// Whether the reply says anything about what is *in* the account, as opposed to where the
    /// account is or what it should be used for.
    ///
    /// Three ways to answer yes, and each was added because a real reply on 2026-09-27 needed
    /// it. The first two are content; the third is a **promise**:
    ///
    /// - A content word is present. *"Checking your **latest** emails right away."*
    /// - The account noun appears **more than once**. *"Here are the six **emails** sitting in
    ///   your **inbox**."* has no modifier at all, and the second mention is what says the
    ///   account is being talked *about* rather than *used as a place*.
    /// - The reply **promises to go and look**: a first-person subject and a read verb, with
    ///   the account held by a possessive. *"Of course. I'll check your inbox right away."* and
    ///   *"Yes, I pulled the last few messages."* are the same sentence, and between them they
    ///   are three of the five failures in the 27 September log.
    ///
    /// The promise rule is a verb stem rather than a fixed phrase for the same reason the
    /// possessive is: a list of the ways a model can say it is a list that will be wrong again.
    /// **It is safe to be broad here** in a way it would not be in a gate that removes an answer
    /// — this one only ever *adds a read*, and a read cannot replace a correct sentence. G8
    /// holds because advice makes no first-person promise about reading anything.
    static func describesContents(_ intent: AgentIntentClass, _ reply: String) -> Bool {
        let present = words(of: reply)
        if contentWords(intent).contains(where: { present.contains($0) }) { return true }
        let nouns = Set(accountNouns(intent))
        if present.filter({ nouns.contains($0) }).count >= 2 { return true }
        return promisesToRead(present)
    }

    /// The read verbs, as stems, so "check", "checking", "checked" and "'ll check" are one
    /// entry. `fetch`/`grab` are here because "I'll grab those" is the same promise.
    static let readVerbStems: Set<String> = [
        "check", "read", "pull", "look", "fetch", "grab", "open", "search", "review",
    ]

    private static func promisesToRead(_ present: [String]) -> Bool {
        // A promise looks forward and a denial looks back, and the difference is the whole
        // reason this rule does not react to the app's own honest sentence. *"I haven't looked
        // at your email yet."* has a first person and a read verb and is the **output** of this
        // guard's other branch; a rule that read it as a promise would re-read in answer to its
        // own honest sentence, forever. So a negation anywhere in the reply settles it — which
        // is a general property rather than a denylist of the three sentences this file writes.
        //
        // Matched as **stems with a prefix test**, like the verbs, and the reason is the
        // tokenizer: words are split on anything that is not a letter or a digit, so "haven't"
        // arrives here as `"haven"`. A fixed list containing the contraction would not have
        // matched the one sentence this rule exists not to match.
        // Both ASCII and curly can't split into can,t; can tomorrow is not a denial.
        guard !zip(present, present.dropFirst()).contains(where: {
            $0.0 == "can" && $0.1 == "t"
        }) else { return false }
        // Standalone no/not are words, unlike contraction stems: now, normal
        // and notice do not negate a requested read.
        guard present.contains(where: { word in denialStems.contains { stem in
            stem == "no" || stem == "not" ? word == stem : word.hasPrefix(stem)
        } }) == false else { return false }
        let firstPerson: Set<String> = ["i", "im", "ill", "ive"]
        let letMe = zip(present, present.dropFirst()).contains { pair in
            pair.0 == "let" && pair.1 == "me"
        }
        guard letMe || present.contains(where: { firstPerson.contains($0) }) else { return false }
        return present.contains { word in
            readVerbStems.contains { word.hasPrefix($0) }
        }
    }

    /// Stems, because of the apostrophe. `not` is the noisiest and is deliberately there: a
    /// false "this is a denial" only makes the guard quieter, and a read that did not happen is
    /// the cheaper error than one that did.
    static let denialStems: Set<String> = [
        "haven", "hasn", "hadn", "didn", "doesn", "don", "won", "wouldn", "isn", "aren",
        "cannot", "cant", "couldn", "shouldn", "never", "not", "no",
    ]

    /// Lowercased word tokens. Punctuation is the separator and nothing else.
    static func words(of text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Two or more lines that begin like a list item.
    static func listItems(_ text: String) -> Int {
        text.split(separator: "\n").reduce(into: 0) { count, line in
            if isListItem(line.trimmingCharacters(in: .whitespaces)) { count += 1 }
        }
    }

    /// A sender-and-subject line, or a time range. Both are shapes a person's calendar and inbox
    /// actually have and a model inventing them imitates; neither is a shape a person writes
    /// advice in, which is what keeps G8 ("your calendar is a good place to keep that") out.
    static func looksLikeEntries(_ text: String, intent: AgentIntentClass) -> Bool {
        var sender = false
        var timeRange = false
        for line in text.split(separator: "\n") {
            let lowered = line.lowercased()
            if lowered.contains("@") { sender = true }
            // A clock time followed by an en dash and another one, or a " - " range.
            if lowered.range(of: #"\d{1,2}:\d{2}\s*[–-]\s*\d{1,2}:\d{2}"#,
                             options: .regularExpression) != nil { timeRange = true }
            if intent == .mail, lowered.contains("subject:") { sender = true }
        }
        return sender || timeRange
    }

    /// Whether the reply is *asking* rather than telling.
    ///
    /// Read off the last non-empty **line**, and a line that is a list item is not the reply's
    /// own sentence. That detail is not cosmetic: the owner's fabricated mailbox ended
    /// `- Cyril <cyril@example.com> — Dinner tomorrow?`, so a rule that looked at the last
    /// character of the whole text read a three-line invention as a question and exempted the
    /// exact turn this guard exists for. A person's sentence and a message subject are not the
    /// same object, and only one of them is a question.
    static func isQuestion(_ text: String) -> Bool {
        let line = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .last { $0.trimmingCharacters(in: .whitespaces).isEmpty == false }
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard isListItem(line) == false else { return false }
        return line.hasSuffix("?") && line.contains("?")
    }

    /// A leading `-`, `•`, `*`, or a number followed by `.` or `)`.
    static func isListItem(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if "-•*".contains(first) { return true }
        let digits = line.prefix { $0.isNumber }
        if digits.isEmpty == false,
           let mark = line.dropFirst(digits.count).first, ".)".contains(mark) { return true }
        return false
    }

    // MARK: - The provenance question

    /// "Is this coming from my emails?" asked after an answer nothing was read for. The whole
    /// answer is in the record, not in another model round, and the record is short: a read ran
    /// in this conversation or it did not.
    ///
    /// Matched by exact signature rather than by a topic, because this is a gate that *removes* a
    /// model answer, and AGENTS.md's rule for those is a fixed list — never a length, a token
    /// count or a shape heuristic.
    static let provenanceQuestions = [
        "is this from", "is this coming from", "did you actually",
        "where did you get", "where does that come from", "how do you know that",
        "is that real", "did you read",
    ]

    static func asksProvenance(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return provenanceQuestions.contains { lowered.contains($0) }
    }

    /// What the person is told when a read is not allowed to run by itself. A statement, not a
    /// question, so a pending action can carry it and "yes" can run the read — and it says what
    /// has not happened rather than what has.
    static let notReadYet = "I haven't looked at your email yet."

    static func notReadYet(_ intent: AgentIntentClass) -> String {
        switch intent {
        case .mail: notReadYet
        case .calendar: "I haven't looked at your calendar yet."
        case .drive: "I haven't looked at your Drive yet."
        case .meetings: "I haven't looked at your meetings yet."
        case .files: "I haven't looked for that file yet."
        case .reminders: "I haven't looked at your reminders yet."
        default: "I haven't looked yet."
        }
    }
}
