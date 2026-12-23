import CryptoKit
import Foundation

/// Turns one tool call into `gws` invocations and their answer into something short.
///
/// Written as a switch rather than as data hung off each catalogue entry because three of
/// these are two commands rather than one — creating a Doc is `documents create` followed by
/// `+write`, searching mail is a list followed by a read of each hit — and a declarative
/// invocation format able to express "use the id from the previous step" is a small
/// interpreter nobody would be able to read afterwards.
///
/// Every command here was checked against `gws --help` for that helper; the flag names are
/// not guesses.
enum WorkspaceToolRunner {

    /// How many messages a search lists, and how many it reads metadata for. The search's own
    /// `maxResults` argument can ask for fewer; it is clamped to `maxSearchResults`.
    static let maxSearchResults = 25
    static let defaultSearchResults = 10
    /// `gws` spawns a process per call, so a search that fetched ten messages one at a time
    /// paid ten process launches. Five at a time is where the launch cost stops being the
    /// thing being measured, and it is the number the task pins rather than a preference.
    static let metadataConcurrency = 5



    // MARK: - Read









    static let snippetCharacters = 140



    /// Gmail's own search language, as a small model writes it.
    ///
    /// Gmail answers an operator it does not have with a 400, which reaches a person as a
    /// refusal and a model as an error and is the dead end this type removes. The rewrites
    /// below are the spellings measured in this app's own turns, and a `word:` whose word is
    /// not an operator is refused here — with the operators that work named — so the tool
    /// loop can hand it back as a repair and the next call can be right.
    ///
    /// Two rules it deliberately does **not** apply, because each would be a guess:
    /// - The *value* of a known operator is passed through (`has:nothing` is `has:nothing`).
    ///   Gmail's own 400 is the answer, and the classifier treats a 400 as recoverable.
    /// - Free text is never rewritten. `"pricing sheet v3"` reaches Gmail as written.
    enum GmailQuery {
        /// What an empty search means. Not a guess: "the latest mail" with no filter is the
        /// inbox, and a model that has nothing to filter by can be told so.
        static let inbox = "in:inbox"

        /// Everything Gmail accepts after a colon. Adding a row is a widening; removing one
        /// turns a real query into a dead end, so this table only grows.
        static let operators: Set<String> = [
            "from", "to", "cc", "bcc", "subject", "label", "in", "is", "has", "filename",
            "after", "before", "older", "newer", "older_than", "newer_than", "category",
            "larger", "smaller", "list", "deliveredto", "rfc822msgid",
        ]

        /// The invented spellings and what Gmail calls them. `older`/`newer` are real search
        /// words in Gmail's own help text and are not operators, which is why they are the
        /// two models reach for most.
        static let rewrites: [String: String] = ["older": "older_than", "newer": "newer_than"]

        /// `in:` takes a folder. A model writing a date range as `in:after 2026-09-04` is
        /// naming two operators, and Gmail would read the second as a folder that does not
        /// exist — so the pair becomes the date it was reaching for.
        static let folderOperators: Set<String> = ["in", "label"]

        static func normalize(_ raw: String) throws -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return trimmed }
            var out: [String] = []
            // `in:after` hands its value to the *next* token, so the loop carries it.
            var awaitingValue: (name: String, negated: Bool)?
            for token in tokens(of: trimmed) {
                if let pending = awaitingValue {
                    awaitingValue = nil
                    out.append(apply(pending.name, to: token, negated: pending.negated))
                    continue
                }
                guard let colon = token.firstIndex(of: ":"), !token.hasPrefix("\"") else {
                    // Free text, or a quoted phrase. Gmail wants both exactly as written.
                    out.append(token)
                    continue
                }
                let negated = token.hasPrefix("-")
                let name = String(token[(negated ? token.index(after: token.startIndex)
                                               : token.startIndex)..<colon]).lowercased()
                let value = String(token[token.index(after: colon)...])
                guard !value.isEmpty else {
                    throw WorkspaceCLIError.invalidRequest(
                        "Gmail search \u{201c}\(name):\u{201d} has nothing after the colon. "
                        + "Useful ones: from:, subject:, newer_than:2d, is:unread, after:YYYY/MM/DD.")
                }
                guard operators.contains(name) else {
                    throw WorkspaceCLIError.invalidRequest(noSuchOperator(name))
                }
                if folderOperators.contains(name),
                   ["after", "before", "older", "newer"].contains(value.lowercased()) {
                    awaitingValue = (rewrites[value.lowercased()] ?? value.lowercased(), negated)
                    continue
                }
                out.append(apply(name, to: value, negated: negated))
            }
            if awaitingValue != nil {
                throw WorkspaceCLIError.invalidRequest(
                    "Gmail search \u{201c}in:\u{201d} needs the date after it, as after:YYYY/MM/DD.")
            }
            return out.joined(separator: " ")
        }

        /// One rewritten `name:value` token, or the same token when there is nothing to do.
        static func apply(_ name: String, to value: String, negated: Bool) -> String {
            let prefix = negated ? "-" : ""
            let written = rewrites[name] ?? name
            if written == "after" || written == "before" {
                // Gmail's date operators want `YYYY/MM/DD`; a model writes `YYYY-MM-DD`,
                // which is the one date format it has seen most.
                return prefix + written + ":" + slashes(in: value)
            }
            return prefix + written + ":" + value
        }

        /// Gmail's date operators want `YYYY/MM/DD`; a model writes `YYYY-MM-DD`, which is
        /// the one date format it has seen most. A quoted value is unquoted on the way —
        /// `after:"2026-09-04"` and `after:2026/09/04` mean the same to Gmail, and leaving the
        /// quote in would make the rewrite silently not apply.
        static func slashes(in value: String) -> String {
            let bare = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let parts = bare.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
                  parts[0].count == 4, parts[1].count == 2, parts[2].count == 2
            else { return value }
            return "\(parts[0])/\(parts[1])/\(parts[2])"
        }

        /// The sentence the model gets back. It names the operators that work rather than
        /// insisting on the one that did not, because what comes next is a corrected call.
        static func noSuchOperator(_ name: String) -> String {
            "Gmail has no \u{201c}\(name):\u{201d} search. Useful ones: from:, subject:, "
            + "newer_than:2d, is:unread, after:YYYY/MM/DD."
        }

        /// Whitespace-separated tokens, with a quoted phrase kept whole.
        ///
        /// A search is not `split(separator:)`-safe: `"pricing sheet v3"` is one term to
        /// Gmail and three to a naive split, and the second reading silently changes what is
        /// being asked for. A phrase that *starts* its own token is what needs merging here;
        /// a phrase inside a value (`subject:"quarterly report"`) survives on its own,
        /// because the tokens are rejoined with the same single space and the colon belongs
        /// to the operator in front of it.
        ///
        /// Internal rather than private because the live eval's mailbox is a second reader of
        /// Gmail's grammar: it has to take a query apart to answer it, and one tokenizer is
        /// the whole point of this type.
        static func tokens(of text: String) -> [String] {
            var out: [String] = []
            var pending: [String] = []
            for word in text.split(separator: " ", omittingEmptySubsequences: true) {
                if pending.isEmpty, !word.hasPrefix("\"") {
                    out.append(String(word))
                    continue
                }
                pending.append(String(word))
                if word.hasSuffix("\"") {
                    out.append(pending.joined(separator: " "))
                    pending = []
                }
            }
            // An unterminated quote is still one term to Gmail, so it is passed on whole.
            if !pending.isEmpty { out.append(pending.joined(separator: " ")) }
            return out
        }
    }

    /// The numbers a search printed, and the message ids behind them.
    ///
    /// In memory only, and replaced rather than appended: a second search's "1)" is a
    /// different message, so a list that accumulated would let the model read a stale number
    /// and get somebody else's mail. Nothing here reaches disk — the map exists to stop a
    /// Gmail id appearing in text a person or a model reads.
    @MainActor
    final class MailReferenceCache {
        static let shared = MailReferenceCache()

        var ids: [String] = []

        /// Stores this search's ids and returns the references to print beside them.
        func store(_ newIDs: [String]) -> [String] {
            ids = newIDs
            return newIDs.enumerated().map { "\($0.offset + 1)" }
        }

        /// A number from the last search, or a raw id the caller already had.
        func resolve(_ reference: String) -> String? {
            let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = Int(trimmed), index >= 1, index <= ids.count { return ids[index - 1] }
            // A Gmail message id is at least 12 hex characters; a short one is a typo, and
            // passing a typo to the API is how "no such message" becomes the answer.
            guard trimmed.count >= 12, trimmed.allSatisfy(\.isHexDigit) else { return nil }
            return trimmed
        }
    }




    // MARK: - Write










    // MARK: - Send




    // MARK: - JSON














}

/// One message's metadata, as the search needs it: enough to rank, print and re-find, and
/// nothing else. A value rather than a dictionary because the three consumers — the sort, the
/// numbered line and the cache — each want one field, and a dictionary would let a fourth
/// consumer reach for the body.
struct WorkspaceMailSummary: Sendable {
    let id: String
    /// Epoch milliseconds, `0` when the message carried no `internalDate`.
    let stamp: Int
    let from: String
    let subject: String
    let snippet: String
    var contextReference: ActionContextReference? = nil
    /// Nil when metadata supplies no valid labels; never infer READ from absence.
    var isUnread: Bool? = nil
}

// MARK: - The fixture half of `--selftest-gws`
//
// Every shape below is **synthetic**: invented names, subjects and addresses, written as
// string constants so the file is readable and no real mail can ever reach the repository.
// What they copy is the *shape*, which was measured against this Mac's own `gws` on
// 2026-09-26 by printing key paths only (`jq 'paths(scalars)'`) and reading the types:
//
// - `gmail users messages list` → `{"messages":[{"id","threadId"}],"resultSizeEstimate"}`.
// - `gmail users messages get --format metadata` → `payload.headers[].name/.value`,
//   `internalDate` as a **string** of epoch milliseconds. No `snippet`: Gmail only returns
//   one for `format: full`, and that answer measured 71,698 bytes against metadata's 601
//   for the same message because it carries the whole base64 body. The "do not read bodies
//   in a search" rule and the snippet are the same trade, and the body is the expensive half.
// - `gmail +read --headers --format json` → `from: {name, email}`, `to: [ {name, email} ]`,
//   `subject`, `date` (RFC 2822), `body_text`, `body_html`. **No** `payload.headers[]` and no
//   top-level string `from`, which is why the sender read as "unknown sender" on 5 of 5 rows.
//
// The whole half needs no binary, no keyring, no account and no model, which is the point:
// the rules being pinned are about the arguments the runner builds and the JSON it reads
// back, and both are reachable without asking Google anything.
extension WorkspaceToolRunner {

    /// Runs the cases and returns one line per failure. Empty means green.
    ///
    /// `MainActor` because `MailReferenceCache` is: the number→id map is app state, and a
    /// fixture that resolved a number through some other copy of it would be testing a
    /// different map than the one a turn reads.
    @MainActor
    static func selfTestFailures() async -> [String] {
        var failures: [String] = []
        func wrong(_ message: String) { failures.append(message) }

        // M02: the same sender search must carry already-fetched read status.
        // This invokes the REAL list/get JSON reader and formatter, not LiveEvalFixtures.
        let marcus = [
            WorkspaceSelfTestMail(id: "m02-pricing", internalDate: "1791194400000",
                fromName: "Marcus Lee", fromAddress: "marcus@productflo.example",
                subject: "Pricing sheet v3", body: "Here is the updated pricing sheet…",
                labelsJSON: #"["INBOX"]"#),
            WorkspaceSelfTestMail(id: "m02-contract", internalDate: "1790416800000",
                fromName: "Marcus Lee", fromAddress: "marcus@productflo.example",
                subject: "Re: contract renewal", body: "The renewal terms are attached.",
                labelsJSON: #"["INBOX","UNREAD"]"#),
        ]
        let statusCLI = FakeWorkspaceCLI(messages: marcus)
        do {
            let result = try await run(AgentProposal(meetingID: UUID(), tool: "search_email",
                arguments: ["query": "Marcus", "maxResults": ""], rationale: ""), cli: statusCLI)
            let lines = result.summary.split(separator: "\n").map(String.init)
            if !lines.contains(where: { $0.contains("Pricing sheet v3") && $0.hasSuffix(" · Read") }) {
                wrong("M02 actual Gmail metadata reader omitted known READ pricing status")
            }
            if !lines.contains(where: { $0.contains("Re: contract renewal") && $0.hasSuffix(" · Unread") }) {
                wrong("M02 actual Gmail metadata reader omitted known UNREAD contract status")
            }
            if statusCLI.listQuery != "Marcus" || statusCLI.listMaxResults != defaultSearchResults
                || Set(statusCLI.readIDs) != Set(marcus.map(\.id)) || statusCLI.readID != nil {
                wrong("M02 read-status observation changed query/count or fetched message bodies")
            }
        } catch { wrong("M02 read-status metadata pipeline failed: \(error.localizedDescription)") }
        // Missing/invalid labels provide no READ assertion; valid empty labels do.
        for (json, knownRead) in [("", false), ("null", false), (#""UNREAD""#, false),
                                  (#"["INBOX",5]"#, false), ("[]", true)] {
            let mail = WorkspaceSelfTestMail(id: "m02-label-control", internalDate: "1791194400000",
                fromName: "Marcus Lee", fromAddress: "marcus@productflo.example",
                subject: "Status control", body: "", labelsJSON: json)
            do {
                let result = try await run(AgentProposal(meetingID: UUID(), tool: "search_email",
                    arguments: ["query": "Marcus"], rationale: ""), cli: FakeWorkspaceCLI(messages: [mail]))
                let line = result.summary.split(separator: "\n").first.map(String.init) ?? ""
                if line.hasSuffix(" · Read") != knownRead || line.hasSuffix(" · Unread") {
                    wrong("M02 absent/malformed labels acquired a known status, or valid empty labels lost READ")
                }
            } catch { wrong("M02 label control metadata pipeline failed: \(error.localizedDescription)") }
        }

        // MARK: 1 — an empty query means the inbox, and ten is the answer
        let defaults = FakeWorkspaceCLI()
        do {
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email", arguments: [:], rationale: ""),
                cli: defaults)
            if defaults.listQuery != "in:inbox" {
                wrong("an empty query asked Gmail for \(defaults.listQuery ?? "nothing") "
                    + "rather than the inbox")
            }
            if defaults.listMaxResults != defaultSearchResults {
                wrong("a search with no count asked for \(defaults.listMaxResults.map(String.init) ?? "nothing") "
                    + "rather than \(defaultSearchResults)")
            }
        } catch {
            wrong("a search with no query failed instead of listing the latest mail: "
                + "\(error.localizedDescription)")
        }

        // MARK: 2 — three messages, three real senders, no ids in the text
        let three = FakeWorkspaceCLI(messages: SelfTestFixtures.threeMessages)
        do {
            let result = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email", arguments: [:], rationale: ""),
                cli: three)
            let text = result.summary
            for expected in ["Marcus Lee", "Ana Ruiz", "GitHub"] where !text.contains(expected) {
                wrong("a search over three fixtures did not name the sender \(expected): \(bounded(text))")
            }
            if text.contains("unknown sender") {
                wrong("a search still reads senders as unknown: \(bounded(text))")
            }
            for id in SelfTestFixtures.ids where text.contains(id) {
                wrong("a Gmail id reached text the model reads: \(id)")
            }
            // Newest first, and one numbered line per message. The order is the assertion
            // rather than the rendered date, which is locale-shaped and would be a test of
            // the machine's region settings.
            let numbers = text.split(separator: "\n").compactMap { line -> Int? in
                let head = line.split(separator: ")").first.map(String.init) ?? ""
                return Int(head.trimmingCharacters(in: .whitespaces))
            }
            if numbers != [1, 2, 3] {
                wrong("a search's lines are not numbered 1, 2, 3: \(numbers)")
            }
            let subjectsInOrder = ["Pricing sheet v3", "Deck for Friday", "CI passed on main"]
            var cursor = text.startIndex
            for subject in subjectsInOrder {
                guard let range = text.range(of: subject, range: cursor..<text.endIndex) else {
                    wrong("a search did not list \(subject) in newest-first order: \(bounded(text))")
                    break
                }
                cursor = range.upperBound
            }
            for expected in ["Marcus", "marcus@", "Pricing"] where !text.contains(expected) {
                wrong("a search dropped \(expected): \(bounded(text))")
            }
        } catch {
            wrong("a search over three fixtures failed: \(error.localizedDescription)")
        }

        // MARK: 3 — `read_email` reads the number the last search printed
        do {
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email", arguments: [:], rationale: ""),
                cli: three)
            let reader = FakeWorkspaceCLI(messages: SelfTestFixtures.threeMessages)
            let result = try await run(AgentProposal(
                meetingID: UUID(), tool: "read_email", arguments: ["message": "2"], rationale: ""),
                cli: reader)
            if reader.readID != SelfTestFixtures.ids[1] {
                wrong("read_email(\"2\") asked for \(reader.readID ?? "nothing") "
                    + "rather than the second id of the last search")
            }
            if !result.summary.contains("Ana Ruiz") {
                wrong("read_email lost the sender: \(bounded(result.summary))")
            }
            if !result.summary.contains("Can you send the deck by Friday") {
                wrong("read_email lost the body: \(bounded(result.summary))")
            }
            if result.summary.count > maxResultCharacters(toolID: "read_email") + 40 {
                wrong("read_email returned \(result.summary.count) characters, over the cap")
            }
        } catch {
            wrong("read_email over a fixture failed: \(error.localizedDescription)")
        }
        // A number nobody printed is a bad argument, not a message that does not exist.
        do {
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "read_email", arguments: ["message": "9"], rationale: ""),
                cli: FakeWorkspaceCLI(messages: SelfTestFixtures.threeMessages))
            wrong("read_email accepted a number the last search never printed")
        } catch WorkspaceCLIError.invalidRequest(let detail) {
            if detail.contains("9") == false {
                wrong("an unknown reference is refused without saying which: \(detail)")
            }
        } catch {
            wrong("an unknown reference failed as \(type(of: error)) rather than a request "
                + "the model can correct")
        }

        // MARK: 4 — the invented operators, both directions
        for (raw, expected) in [
            ("older:1d", "older_than:1d"),
            ("newer:2d", "newer_than:2d"),
            ("after:2026-09-04", "after:2026/09/04"),
            ("in:after 2026-09-04", "after:2026/09/04"),
            ("from:ana@x.com deck", "from:ana@x.com deck"),
            ("is:unread", "is:unread"),
            ("in:inbox", "in:inbox"),
            ("newer_than:2d -is:read", "newer_than:2d -is:read"),
            ("subject:\"quarterly report\"", "subject:\"quarterly report\""),
            ("after:\"2026-09-04\"", "after:2026/09/04"),
            ("\"pricing sheet v3\"", "\"pricing sheet v3\""),
        ] {
            do {
                let normalized = try GmailQuery.normalize(raw)
                if normalized != expected {
                    wrong("normalize(\(raw)) is \(normalized), not \(expected)")
                }
            } catch {
                wrong("normalize(\(raw)) was refused: \(error.localizedDescription)")
            }
        }
        for raw in ["foo:bar", "older_than:"] {
            do {
                let normalized = try GmailQuery.normalize(raw)
                wrong("normalize(\(raw)) accepted it as \(normalized)")
            } catch WorkspaceCLIError.invalidRequest(let detail) {
                // The message is the whole point: it is what the tool loop hands back to the
                // model as a repair, and a bare "invalid" would be the dead end this removes.
                if detail.contains("newer_than:2d") == false {
                    wrong("an unknown operator's message names no usable operator: \(detail)")
                }
            } catch {
                wrong("normalize(\(raw)) threw \(type(of: error)) rather than invalidRequest")
            }
        }
        // A known operator with an odd *value* is passed through, not second-guessed here:
        // Gmail's own 400 is the answer, and the tool loop classifies a 400 as recoverable.
        // Inventing a value table here would be a guess about a list that changes.
        if let passthrough = try? GmailQuery.normalize("has:nothing"), passthrough != "has:nothing" {
            wrong("normalize(\"has:nothing\") rewrote a known operator's value to \(passthrough)")
        }

        // MARK: 5 — the count is clamped, and a bad one is not a failure
        let wide = FakeWorkspaceCLI()
        do {
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email",
                arguments: ["maxResults": "40"], rationale: ""), cli: wide)
            if wide.listMaxResults != maxSearchResults {
                wrong("maxResults \"40\" asked Gmail for \(wide.listMaxResults.map(String.init) ?? "nothing") "
                    + "rather than the \(maxSearchResults)-message ceiling")
            }
            let narrow = FakeWorkspaceCLI()
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email",
                arguments: ["maxResults": "0"], rationale: ""), cli: narrow)
            if narrow.listMaxResults != 1 {
                wrong("maxResults \"0\" asked for \(narrow.listMaxResults.map(String.init) ?? "nothing") "
                    + "rather than one message")
            }
            let nonsense = FakeWorkspaceCLI()
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email",
                arguments: ["maxResults": "all"], rationale: ""), cli: nonsense)
            if nonsense.listMaxResults != defaultSearchResults {
                wrong("maxResults \"all\" asked for \(nonsense.listMaxResults.map(String.init) ?? "nothing") "
                    + "rather than the default \(defaultSearchResults)")
            }
        } catch {
            wrong("search_email refused a maxResults it should have clamped: \(error.localizedDescription)")
        }

        // MARK: 5b — P1-22: the raw insert carries an identifier the receipt already owns, and
        // a refused duplicate is the outcome rather than a failure.
        //
        // The fixture bodies are the shapes `gws` printed on 2026-09-28 against this Mac, not
        // guesses: an insert answering `{"id": …, "htmlLink": …, "status": "confirmed"}`, and a
        // refused repeat answering
        // `{"error":{"code":409,"message":"The requested identifier already exists.","reason":"duplicate"}}`
        // with exit 1.
        do {
            // The identifier, and the property that makes the feature work at all.
            let proposalID = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
            let id = eventIdentifier(for: proposalID)
            if id != "3f2504e04f8941d39a0c0305e82c3301" {
                wrong("the event identifier is \"\(id)\", expected the proposal id's hex")
            }
            if id.contains("-") || id.count != 32 {
                wrong("the event identifier is not 32 dash-free hex characters: \(id)")
            }
            if eventIdentifier(for: "not-a-uuid") != eventIdentifier(for: "not-a-uuid") {
                wrong("the event identifier is not stable for a non-UUID proposal id")
            }
            if eventIdentifier(for: "a") == eventIdentifier(for: "b") {
                wrong("two proposals share an event identifier")
            }
            // The duplicate, recognised where it happens.
            if isDuplicateEvent(.apiFailed("The requested identifier already exists.")) == false {
                wrong("a refused duplicate id is not recognised as a duplicate")
            }
            if isDuplicateEvent(.apiFailed("Something else went wrong")) {
                wrong("an unrelated API failure is read as a duplicate")
            }
            if isDuplicateEvent(.timedOut(60)) {
                wrong("a timeout is read as a duplicate")
            }

            // The same authored matching event already exists. Insert always refuses;
            // the existing readback returns that exact body when the caller asks for it.
            final class DuplicateEventCLI: WorkspaceCLIRunning, @unchecked Sendable {
                var insertArguments: [[String]] = []
                func run(_ arguments: [String], timeout: TimeInterval) async throws
                    -> WorkspaceCLIOutput {
                    if arguments.contains("insert") {
                        insertArguments.append(arguments)
                        throw WorkspaceCLIError.apiFailed("The requested identifier already exists.")
                    }
                    guard arguments.prefix(3) == ["calendar", "events", "get"],
                          let body = insertArguments.last?.last,
                          let data = body.data(using: .utf8) else { throw WorkspaceCLIError.badOutput }
                    return WorkspaceCLIOutput(standardOutput: data, standardError: "", exitCode: 0)
                }
            }
            let cli = DuplicateEventCLI()
            let first = (try? await run(AgentProposal(
                id: proposalID, meetingID: UUID(), tool: "create_event",
                arguments: ["title": "Design review", "start": "2026-10-01T09:00:00-04:00",
                            "end": "2026-10-01T09:30:00-04:00"],
                rationale: ""), cli: cli))
            if first?.summary != "It was already on your calendar." {
                wrong("a refused duplicate reads \"\(first?.summary ?? "nothing")\", expected "
                    + "\"It was already on your calendar.\"")
            }
            // The same card pressed twice inserts the same id both times: that is the whole
            // point, and a per-call UUID would have made two events.
            _ = try? await run(AgentProposal(
                id: proposalID, meetingID: UUID(), tool: "create_event",
                arguments: ["title": "Design review", "start": "2026-10-01T09:00:00-04:00",
                            "end": "2026-10-01T09:30:00-04:00"],
                rationale: ""), cli: cli)
            // The body is the argument that carries the summary. **Not** the one that starts
            // with `{"id"`, which was the first guess: `json()` sorts keys, so a body with an
            // `end` begins `{"end":…` and the id is nowhere near the front.
            let bodies = cli.insertArguments.compactMap { list -> String? in
                list.first(where: { $0.contains("\"summary\"") })
            }
            if cli.insertArguments.count != 2 {
                wrong("two approvals made \(cli.insertArguments.count) inserts, expected 2")
            }
            if Set(bodies).count != 1 {
                wrong("two approvals of one card sent different event bodies: \(bodies)")
            }
            if bodies.first?.contains("\"id\":\"\(id)\"") != true {
                wrong("the insert body does not carry the receipt's identifier "
                    + "\(id): \(bodies.first ?? "none")")
            }
            // And the command is the raw insert, not the `+insert` helper: one call per tool.
            let command = cli.insertArguments.first ?? []
            if command.first != "calendar" || command.dropFirst().first != "events"
                || !command.contains("insert") {
                wrong("create_event is not the raw calendar events insert: \(command)")
            }
            if command.contains("+insert") {
                wrong("create_event still uses the +insert helper alongside the raw path")
            }
            // The body carries the id, the summary and both times.
            let body = command.first(where: { $0.contains("\"summary\"") }) ?? ""
            for needed in ["\"id\"", "\"summary\"", "\"start\"", "\"end\"", "Design review",
                           "2026-10-01T09:00:00-04:00"] {
                if body.contains(needed) == false {
                    wrong("the insert body is missing \(needed): \(body)")
                }
            }
            // And the caller's arguments are unchanged: no magic added to `title`.
            if body.contains(proposalID) {
                wrong("the proposal id leaked into the event's text")
            }
        }

        // MARK: 6 — a filter that matches nothing is an answer, and says what it searched
        do {
            let empty = FakeWorkspaceCLI(messages: [])
            let result = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email",
                arguments: ["query": "older:1d"], rationale: ""), cli: empty)
            if result.summary.contains("older_than:1d") == false {
                wrong("an empty result does not show the query that was actually run: "
                    + result.summary)
            }
            if empty.readIDs.isEmpty == false {
                wrong("a search that matched nothing still fetched \(empty.readIDs.count) messages")
            }
        } catch {
            wrong("a search that matched nothing failed: \(error.localizedDescription)")
        }

        // MARK: 7 — five at a time, never more
        let many = FakeWorkspaceCLI(messages: SelfTestFixtures.tenMessages)
        do {
            _ = try await run(AgentProposal(
                meetingID: UUID(), tool: "search_email", arguments: [:], rationale: ""), cli: many)
            if many.peakConcurrency > metadataConcurrency {
                wrong("a search ran \(many.peakConcurrency) metadata reads at once, over the "
                    + "cap of \(metadataConcurrency)")
            }
            if many.readIDs.count != SelfTestFixtures.tenMessages.count {
                wrong("a search of ten messages fetched \(many.readIDs.count)")
            }
        } catch {
            wrong("a ten-message search failed: \(error.localizedDescription)")
        }

        // MARK: 8 — the registry and the roster
        if WorkspaceTools.tool(named: "read_email") == nil {
            wrong("read_email is not in the Workspace catalogue, so nothing can be routed to it")
        } else {
            let registered = AgentToolRegistry.shared.tool(named: "read_email")
            if registered == nil {
                wrong("read_email is not registered in the tool registry")
            } else if registered?.risk != .read {
                wrong("read_email is \(registered?.risk.rawValue ?? "?") rather than a read, so "
                    + "reading somebody's mail would ask for approval it does not need")
            }
            if AgentToolRegistry.shared.tool(named: "workspace.read_email") == nil {
                wrong("read_email has no workspace alias")
            }
        }
        if AgentCapabilityManifestBuilder.intent(
            for: AgentToolRegistry.shared.tool(named: "read_email")
                ?? AgentTool.workspace(WorkspaceTool(
                    name: "read_email", summary: "", risk: .read, parameters: [],
                    titleBuilder: { $0["message"] ?? "" }, previewBuilder: nil))
        ) != .mail {
            wrong("read_email is not in the mail class, so a question about email does not reach it")
        }
        let mailCapability = AgentRefusalGuard.capabilities.first {
            $0.toolIDs.contains("search_email")
        }
        if mailCapability?.toolIDs.contains("read_email") == false {
            wrong("the refusal guard's email capability does not name read_email, so denying "
                + "it is not corrected")
        }

        // MARK: 9 — the write half is unreachable from a fixture run
        //
        defer { try? FileManager.default.removeItem(at: SelfTestFixtures.fixtureFile) }
        //
        // Not a formality: this half runs under a `--selftest-*` flag on a Mac whose `gws` is
        // signed in, so anything that reached a write tool here would send on a real account.
        // The fixtures answer reads and nothing else, and this case is what says so.
        for tool in WorkspaceTools.all where tool.risk > .read {
            let arguments = SelfTestFixtures.writeArguments(for: tool.name)
            do {
                let result = try await run(AgentProposal(
                    meetingID: UUID(), tool: tool.name, arguments: arguments, rationale: ""),
                    cli: FakeWorkspaceCLI(messages: SelfTestFixtures.threeMessages))
                wrong("\(tool.name) is a \(tool.risk.rawValue) tool and a read-shaped fake "
                    + "answered it: \(bounded(result.summary))")
            } catch WorkspaceCLIError.notInstalled, WorkspaceCLIError.notAuthenticated {
                // Right: the fake is not a Workspace account, and a write is refused before
                // any command is built.
            } catch {
                // Any other refusal is a refusal. Nothing above `.read` may succeed here.
            }
        }

        return failures
    }

    static func bounded(_ text: String) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " | ")
        return String(oneLine.prefix(220))
    }
}

/// A `gws` that answers from a dictionary instead of from Google.
///
/// Keyed by the argument list, because that is the thing worth asserting: the shape of the
/// command the runner builds. Records the list query, the count, every id it was asked to
/// read, and the high-water mark of concurrent reads, so "five at a time" is measured rather
/// than asserted in a comment. Every write tool raises `notInstalled` instead of answering,
/// which is what keeps this half from performing one even if the catalogue is edited.
final class FakeWorkspaceCLI: WorkspaceCLIRunning, @unchecked Sendable {
    /// The verbs that change something, refused before anything is parsed.
    ///
    /// `insert` joined the list with P1-22, which moved `create_event` off the `+insert` helper
    /// onto the raw `calendar events insert` — and a fake that did not know the new verb would
    /// have fallen through to `badOutput` instead of refusing, which reads like a bug in the
    /// runner rather than a refusal by the fake. The siblings are here so the next write tool
    /// does not re-open the same hole: a list of verbs that must be kept true is a list that
    /// gets forgotten, and a fake that fails open is worse than no fake.
    static let writeCommands: Set<String> = [
        "+send", "+reply", "+insert", "+write", "+upload", "create", "trash", "delete",
        "batchUpdate", "insert", "send", "import", "patch", "update", "copy", "move", "purge",
    ]

    let messages: [WorkspaceSelfTestMail]
    let lock = NSLock()
    var listQueryValue: String?
    var listMaxResultsValue: Int?
    var readIDsValue: [String] = []
    var readIDValue: String?
    var inFlight = 0
    var peakInFlight = 0

    init(messages: [WorkspaceSelfTestMail] = []) {
        self.messages = messages
    }

    var listQuery: String? { lock.withLock { listQueryValue } }
    var listMaxResults: Int? { lock.withLock { listMaxResultsValue } }
    var readIDs: [String] { lock.withLock { readIDsValue } }
    var readID: String? { lock.withLock { readIDValue } }
    var peakConcurrency: Int { lock.withLock { peakInFlight } }

    func run(_ arguments: [String], timeout: TimeInterval) async throws -> WorkspaceCLIOutput {
        // Every command that creates or sends is refused here, by verb, before anything is
        // parsed: this fake has no account and must never be the reason one is used. The verbs
        // are the `gws` helper names and the one generated `create` that mutates.
        let verbs: [String] = arguments.dropFirst()
            .filter { !$0.hasPrefix("-") }
            .prefix(3)
            .map { String($0) }
        if verbs.contains(where: Self.writeCommands.contains) {
            throw WorkspaceCLIError.notInstalled
        }
        if arguments.contains("+read") {
            let id = Self.value(after: "--id", in: arguments) ?? ""
            lock.withLock { readIDValue = id }
            guard let mail = messages.first(where: { $0.id == id }) else {
                throw WorkspaceCLIError.apiFailed("404 not found")
            }
            return json(mail.readFixture)
        }
        if arguments.contains("list") {
            let params = Self.value(after: "--params", in: arguments) ?? ""
            lock.withLock {
                listQueryValue = Self.string(in: params, key: "q")
                listMaxResultsValue = Self.int(in: params, key: "maxResults")
            }
            return json(["messages": messages.map { ["id": $0.id, "threadId": "t-\($0.id)"] },
                         "resultSizeEstimate": messages.count])
        }
        if arguments.contains("get") {
            let params = Self.value(after: "--params", in: arguments) ?? ""
            let id = Self.string(in: params, key: "id") ?? ""
            lock.withLock {
                readIDsValue.append(id)
                inFlight += 1
                peakInFlight = max(peakInFlight, inFlight)
            }
            defer { lock.withLock { inFlight -= 1 } }
            guard let mail = messages.first(where: { $0.id == id }) else {
                throw WorkspaceCLIError.apiFailed("404 not found")
            }
            return json(mail.metadataFixture)
        }
        throw WorkspaceCLIError.badOutput
    }

    func json(_ object: Any) -> WorkspaceCLIOutput {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data("{}".utf8)
        return WorkspaceCLIOutput(standardOutput: data, standardError: "", exitCode: 0)
    }

    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
            return nil
        }
        return arguments[index + 1]
    }

    static func parsed(_ params: String) -> [String: Any] {
        guard let data = params.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    static func string(in params: String, key: String) -> String? {
        parsed(params)[key] as? String
    }

    static func int(in params: String, key: String) -> Int? {
        (parsed(params)[key] as? NSNumber)?.intValue
    }
}

/// One synthetic message, in the two shapes `gws` actually returned on 2026-09-26.
struct WorkspaceSelfTestMail {
    let id: String
    let internalDate: String
    let fromName: String
    let fromAddress: String
    let subject: String
    let body: String
    /// Authored JSON labels only. Nil keeps the existing fixture; empty omits the key.
    var labelsJSON: String? = nil

    /// `gmail users messages get --format metadata`, measured.
    var metadataFixture: [String: Any] {
        var fields: [String: Any] = [
            "id": id, "threadId": "t-\(id)", "internalDate": internalDate,
            "labelIds": ["INBOX", "UNREAD"],
            "sizeEstimate": 2_048,
            "payload": [
                "partId": "", "mimeType": "text/plain",
                "headers": [
                    ["name": "From", "value": "\(fromName) <\(fromAddress)>"],
                    ["name": "Subject", "value": subject],
                    ["name": "Date", "value": "Tue, 23 Sep 2026 08:12:00 -0400"],
                ],
            ] as [String: Any],
        ]
        if let labelsJSON {
            fields.removeValue(forKey: "labelIds")
            if !labelsJSON.isEmpty, let data = labelsJSON.data(using: .utf8),
               let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
                fields["labelIds"] = value
            }
        }
        return fields
    }

    /// `gmail +read --headers --format json`, measured. `from` is an object, not a string,
    /// and there is no `payload.headers[]` anywhere in it.
    var readFixture: [String: Any] {
        [
            "message_id": "\(id)@mail.example",
            "thread_id": "t-\(id)",
            "from": ["name": fromName, "email": fromAddress],
            "to": [["name": nil, "email": "reader@mail.example"]],
            "cc": NSNull(),
            "subject": subject,
            "date": "Tue, 23 Sep 2026 08:12:00 -0400",
            "references": [String](),
            "body_text": body,
            "body_html": "",
        ]
    }
}

/// The fixtures themselves. Invented people, invented companies, invented mail — the shapes
/// are measured, the content is not anybody's.
enum SelfTestFixtures {
    static let ids = ["aaa111bbb222ccc", "ddd333eee444fff", "ggg555hhh666iii"]

    /// Newest first is the order the search must produce, so `internalDate` descends with
    /// the list: 23 Sep 08:12, 22 Sep 17:40, 21 Sep 09:05.
    static let threeMessages: [WorkspaceSelfTestMail] = [
        WorkspaceSelfTestMail(
            id: ids[0], internalDate: "1790165520000",
            fromName: "Marcus Lee", fromAddress: "marcus@productflo.example",
            subject: "Pricing sheet v3",
            body: "Here is the updated pricing sheet. The deck goes out on Friday."),
        WorkspaceSelfTestMail(
            id: ids[1], internalDate: "1790079600000",
            fromName: "Ana Ruiz", fromAddress: "ana@productflo.example",
            subject: "Deck for Friday",
            body: "Can you send the deck by Friday? I need it for the review."),
        WorkspaceSelfTestMail(
            id: ids[2], internalDate: "1789991100000",
            fromName: "GitHub", fromAddress: "no-reply@github.example",
            subject: "CI passed on main",
            body: "The build finished. One warning about an unused import."),
    ]

    /// Ten, for the concurrency ceiling. Same three people, ten messages, invented subjects.
    static let tenMessages: [WorkspaceSelfTestMail] = (0..<10).map { index in
        let people = [
            ("Marcus Lee", "marcus@productflo.example"),
            ("Ana Ruiz", "ana@productflo.example"),
            ("GitHub", "no-reply@github.example"),
        ][index % 3]
        return WorkspaceSelfTestMail(
            id: String(format: "%012x", 0xA0000 + index),
            internalDate: String(1_790_000_000_000 - index * 3_600_000),
            fromName: people.0, fromAddress: people.1,
            subject: "Message \(index + 1)",
            body: "Body \(index + 1).")
    }

    /// A complete, harmless argument set per write tool, so the case in
    /// `selfTestFailures()` can offer one without ever inventing a recipient.
    static func writeArguments(for tool: String) -> [String: String] {
        switch tool {
        case "create_event":
            ["title": "Fixture event", "start": "2026-09-23T08:12:00-04:00",
             "end": "2026-09-23T08:42:00-04:00"]
        case "upload_to_drive":
            ["path": SelfTestFixtures.fixtureFile.path, "name": "fixture.txt"]
        case "reply_email":
            ["message_id": ids[0], "body": "Nothing was sent; this is a fixture."]
        case "send_email", "draft_email":
            ["to": "nobody@productflo.example", "subject": "Fixture",
             "body": "Nothing was sent; this is a fixture."]
        default:
            ["document_id": "fixture-doc", "title": "Fixture",
             "markdown": "Fixture.", "text": "Fixture."]
        }
    }

    /// A file that exists so `upload_to_drive`'s own pre-flight passes and the refusal comes
    /// from the fake, not from a missing path. In the temporary directory, and removed.
    static let fixtureFile: URL = {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nextnotes-gws-fixture-\(ProcessInfo.processInfo.processIdentifier).txt")
        try? "fixture".write(to: url, atomically: true, encoding: .utf8)
        return url
    }()
}
