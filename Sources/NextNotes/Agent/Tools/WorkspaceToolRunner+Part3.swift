import CryptoKit
import Foundation

extension WorkspaceToolRunner {
    /// The latest mail, or a filter over it — sender, date and subject, newest first.
    ///
    /// Three things were wrong with the version this replaces, and each was measured rather
    /// than argued about (09-26, against this Mac's own `gws`):
    ///
    /// 1. **It read bodies.** `+read` with `--headers` still returns the whole message, so a
    ///    five-message search fetched five bodies — and `header()` then failed to find the
    ///    sender in *any* of them, because `+read` prints `from` as `{"name","email"}` and
    ///    the old reader only looked for a top-level string or a `headers` object. That is
    ///    where "from unknown sender" on 5 of 5 audit rows came from. `messages get
    ///    --format metadata` answers the same question in 601 bytes instead of 71,698, and
    ///    puts the headers where the API documents them, in `payload.headers[]`.
    /// 2. **A query was required.** "Summarize my last 5 emails" is the most ordinary
    ///    sentence in the catalogue and the tool could not answer it, so a model that had
    ///    nothing to filter by either failed or invented a filter. An empty query is
    ///    `in:inbox`, and the count is 10 unless the caller says otherwise.
    /// 3. **It cost one process launch per message, serially.** `gws` spawns a child per
    ///    call, so ten messages was ten sequential launches. Five at a time, and the cap is
    ///    a measured number rather than a preference.
    ///
    /// **No Gmail id reaches this text.** The numbering is what the model is told to use, and
    /// `MailReferenceCache` is the only thing that maps it back — a 16-character id in a
    /// summary is both noise in the context window and something a person can read aloud.
    static func searchEmail(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let written = (arguments["query"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let query = try GmailQuery.normalize(written.isEmpty ? GmailQuery.inbox : written)
        let count = searchCount(arguments["maxResults"])
        let listing = try await cli.run([
            "gmail", "users", "messages", "list",
            "--params", json(["userId": "me", "q": query, "maxResults": count]),
        ])
        let ids = (dictionary(from: listing)?["messages"] as? [[String: Any]] ?? [])
            .compactMap { $0["id"] as? String }
            .filter { !$0.isEmpty }
            .prefix(count)
        guard !ids.isEmpty else {
            // A success, not a failure, and the *normalised* query: a model that wrote
            // `older:1d` needs to see that `older_than:1d` is what was actually run, or the
            // next attempt repeats the same word.
            return WorkspaceToolResult(summary: "No message matches \(query).")
        }

        let summaries = await mailSummaries(for: Array(ids), cli: cli)
        guard !summaries.isEmpty else {
            return WorkspaceToolResult(summary: "No message matches \(query).")
        }
        // Newest first, whatever order the list came back in. Gmail's list order is
        // "most relevant", and a summary that puts an eight-day-old message above today's
        // reads as wrong to both the model and the person reading its answer.
        let ordered = summaries.sorted { $0.stamp > $1.stamp }
        let references = await MailReferenceCache.shared.store(ordered.map(\.id))
        var lines: [String] = []
        for (index, mail) in ordered.enumerated() {
            var line = "\(references[index]))"
            if let stamp = mailLabel(mail) { line += " \(stamp)" }
            line += " · \(mail.from)"
            line += " · \(mail.subject)"
            if !mail.snippet.isEmpty { line += " — \(mail.snippet)" }
            if let isUnread = mail.isUnread { line += isUnread ? " · Unread" : " · Read" }
            lines.append(line)
        }
        lines.append("To read one in full, call read_email with its number.")
        return WorkspaceToolResult(summary: truncated(lines.joined(separator: "\n"),
                                                    toolID: "search_email"),
            contextReferences: ordered.compactMap(\.contextReference))
    }

    /// Metadata for each id, at most `metadataConcurrency` at a time, in whatever order they
    /// come back — the caller sorts. A message whose metadata cannot be read is dropped
    /// rather than failed: nine answers and one gap beats ten rounds of repair.
    static func mailSummaries(
        for ids: [String], cli: any WorkspaceCLIRunning
    ) async -> [WorkspaceMailSummary] {
        var collected: [WorkspaceMailSummary] = []
        var next = 0
        await withTaskGroup(of: WorkspaceMailSummary?.self) { group in
            func addNext() {
                guard next < ids.count else { return }
                let id = ids[next]
                next += 1
                group.addTask { await Self.mailSummary(id: id, cli: cli) }
            }
            for _ in 0..<min(metadataConcurrency, ids.count) { addNext() }
            while let summary = await group.next() {
                if let summary { collected.append(summary) }
                addNext()
            }
        }
        return collected
    }

    static func mailSummary(
        id: String, cli: any WorkspaceCLIRunning
    ) async -> WorkspaceMailSummary? {
        guard let output = try? await cli.run([
            "gmail", "users", "messages", "get",
            "--params", json([
                "userId": "me", "id": id, "format": "metadata",
                "metadataHeaders": ["From", "Subject", "Date"],
            ]),
        ]) else { return nil }
        let fields = dictionary(from: output) ?? [:]
        return WorkspaceMailSummary(
            id: id,
            stamp: int(fields, "internalDate") ?? 0,
            from: header(fields, "from") ?? "unknown sender",
            subject: header(fields, "subject") ?? "(no subject)",
            // Gmail returns a snippet only for `format: full`, and that answer carries the
            // whole base64 body — 71,698 bytes against metadata's 601 for the same message.
            // Read when one is there, never at that price.
            snippet: snippet(from: string(fields, "snippet")),
            contextReference: mailContextReference(id: id, fields: fields),
            isUnread: (fields["labelIds"] as? [String]).map { $0.contains("UNREAD") })
    }

    /// One message in full, by the number the last search printed.
    ///
    /// `AgentError.notFound` would read better here, but this is a Workspace-path refusal and
    /// `WorkspaceCLIError.invalidRequest` is the one the tool loop's classifier already maps
    /// to a repair — a number nobody printed is a bad argument, and the model can correct it
    /// in the same turn rather than ending on it.
    static func readEmail(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let reference = (arguments["message"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = await MailReferenceCache.shared.resolve(reference) else {
            throw WorkspaceCLIError.invalidRequest(
                "There is no message \(reference.isEmpty ? "here" : reference) in the last "
                + "search. Search again, then use one of the numbers it prints.")
        }
        let output = try await cli.run(["gmail", "+read", "--id", id, "--headers", "--format", "json"])
        let fields = dictionary(from: output) ?? [:]
        let body = body(of: fields)
        var lines: [String] = []
        lines.append("From: \(header(fields, "from") ?? "unknown sender")")
        if let date = header(fields, "date") { lines.append("Date: \(date)") }
        lines.append("Subject: \(header(fields, "subject") ?? "(no subject)")")
        if !body.isEmpty {
            lines.append("")
            lines.append(body)
        } else {
            lines.append("")
            lines.append("The message has no text body.")
        }
        // A verified read is evidence, not a created artifact. Keep reference/link nil so
        // the mail identifier can never acquire an Open action or enter artifact capture.
        return WorkspaceToolResult(summary: truncated(lines.joined(separator: "\n"),
                                                    toolID: "read_email"),
            contextReferences: mailContextReference(id: id, fields: fields).map { [$0] } ?? [])
    }

    /// Descriptor facts from the response already fetched by this read. No subject,
    /// snippet, body, displayed number or model prose becomes evidence metadata.
    static func mailContextReference(id: String, fields: [String: Any]) -> ActionContextReference? {
        guard !id.isEmpty else { return nil }
        if let responseID = fields["id"] {
            guard let responseID = responseID as? String, responseID == id else { return nil }
        }
        let stamp = (fields["internalDate"] as? String).flatMap(Int.init) ?? 0
        return mailContextReference(id: id, sender: header(fields, "from"), stamp: stamp)
    }

    /// Shared descriptor from already-fetched mail facts, for Google and the Mac's Mail index.
    static func mailContextReference(id: String, sender rawSender: String?, stamp: Int) -> ActionContextReference? {
        guard !id.isEmpty else { return nil }
        let sender = rawSender.map {
            String($0.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
        }.flatMap { $0.isEmpty ? nil : $0 }
        let at = stamp > 0 ? Date(timeIntervalSince1970: Double(stamp) / 1_000) : nil
        guard sender != nil || at != nil else { return nil }
        let title = sender.map { sender in
            let metadata = WorkspaceMailSummary(id: id, stamp: stamp, from: sender,
                subject: "", snippet: "")
            return "Mail from " + sender + (mailLabel(metadata).map { " · " + $0 } ?? "")
        }
        return ActionContextReference(id: "mail:" + id, kind: "mail", value: id,
            title: title, at: at, source: "mail")
    }

    /// `+read` prefers plain text; an HTML-only message comes back with `body_text` empty and
    /// the markup under `body_html`, and an empty body read as "there is nothing here" when
    /// there is a page. The other field is the fallback rather than the first choice.
    static func body(of fields: [String: Any]) -> String {
        if let text = fields["body_text"] as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let html = fields["body_html"] as? String,
           !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return html.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    /// A snippet as a sentence fragment: entities resolved, runs of whitespace collapsed, and
    /// a hard stop mid-word so the model never reads a half word as a fact.
    static func snippet(from raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        var text = raw
        for entity in ["&amp;", "&lt;", "&gt;", "&quot;", "&#39;", "&apos;", "&nbsp;"] {
            text = text.replacingOccurrences(of: entity, with: " ")
        }
        text = text.replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > snippetCharacters else { return text }
        return String(text.prefix(snippetCharacters)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// `Tue 23 Sep 08:12` — enough to order by eye, short enough to fit ten on a line.
    ///
    /// `internalDate` is epoch milliseconds **as a string** in the metadata response, which
    /// is why this is a number first and a date second. The user's locale and zone, because
    /// "08:12" means nothing without knowing whose morning it is.
    static func mailLabel(_ mail: WorkspaceMailSummary) -> String? {
        guard mail.stamp > 0 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = .current
        formatter.dateFormat = "EEE d MMM HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: Double(mail.stamp) / 1000))
    }

    /// How many messages to ask for. Unparseable is the default rather than a failure: a model
    /// that wrote "all" wanted mail, and refusing the call teaches it nothing.
    static func searchCount(_ raw: String?) -> Int {
        guard let raw else { return defaultSearchResults }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else { return defaultSearchResults }
        return min(max(value, 1), maxSearchResults)
    }

    /// What is booked on one day.
    ///
    /// Asked for as that day's own bounds rather than as a horizon. `+agenda --days N`
    /// counts forward from today, so "what does next Thursday look like" came back as six
    /// days of events in chronological order — and `truncated` then cut off the end, which
    /// is exactly the day that was asked about. A model reading that answer concludes the
    /// day is free and proposes a meeting on top of an existing one, which is the mistake
    /// this tool exists to prevent. The generated `events list` takes `timeMin`/`timeMax`,
    /// so the API does the filtering and a day's worth of events cannot overflow the cap.
    ///
    /// The cost of leaving the helper behind is that this reads the user's main calendar
    /// rather than every calendar they subscribe to; the catalogue entry says so.
    static func agenda(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let calendar = Calendar.current
        let start = day(from: arguments["date"])
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        let output = try await cli.run([
            "calendar", "events", "list",
            "--params", json([
                "calendarId": "primary",
                "timeMin": timestamp(start),
                "timeMax": timestamp(end),
                "singleEvents": true,
                "orderBy": "startTime",
            ]),
        ])
        let events = dictionary(from: output)?["items"] as? [[String: Any]] ?? []
        guard !events.isEmpty else {
            return WorkspaceToolResult(summary: "Nothing is booked on \(dayLabel(start)).")
        }
        let lines = events.map { event in
            "- \(when(event)) \(string(event, "summary") ?? "(no title)")"
        }
        return WorkspaceToolResult(
            summary: truncated("On \(dayLabel(start)):\n" + lines.joined(separator: "\n"),
                             toolID: "get_agenda")
        )
    }

    static func findDriveFiles(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let query = (arguments["query"] ?? "").replacingOccurrences(of: "'", with: "\\'")
        let output = try await cli.run([
            "drive", "files", "list",
            "--params", json([
                "q": "name contains '\(query)' and trashed = false",
                "pageSize": 10,
            ]),
        ])
        let files = (dictionary(from: output)?["files"] as? [[String: Any]] ?? [])
        guard !files.isEmpty else {
            return WorkspaceToolResult(summary: "No file in Drive matches \(arguments["query"] ?? "").")
        }
        let lines = files.map { file in
            let id = file["id"] as? String ?? ""
            return "- \(file["name"] as? String ?? "(unnamed)") — id \(id)"
        }
        return WorkspaceToolResult(summary: truncated(lines.joined(separator: "\n"),
                                                    toolID: "find_drive_files"))
    }

    static func readDoc(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let id = arguments["document_id"] ?? ""
        let output = try await cli.run([
            "docs", "documents", "get", "--params", json(["documentId": id]),
        ])
        // A Docs document is a tree of structural elements, and the raw JSON is mostly
        // styling — several hundred kilobytes for a page of text. Only the runs of text are
        // any use to a model.
        let text = documentText(in: try? output.json())
        return WorkspaceToolResult(
            summary: truncated(text.isEmpty ? "The document is empty." : text, toolID: "read_doc"),
            reference: id,
            link: documentURL(id)
        )
    }

    static func createDoc(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let title = arguments["title"] ?? ""
        let created = try await cli.run([
            "docs", "documents", "create", "--json", json(["title": title]),
        ])
        guard let id = string(dictionary(from: created) ?? [:], "documentId") else {
            throw WorkspaceCLIError.badOutput
        }
        // `+write` appends plain text, so the Markdown lands as Markdown rather than as
        // headings and bullets. The alternative — a `documents.batchUpdate` carrying
        // paragraph styles — is a Markdown-to-Docs converter, and one written against a 4B
        // model's output would be wrong about more documents than it was right about.
        _ = try await cli.run([
            "docs", "+write", "--document", id, "--text", arguments["markdown"] ?? "",
        ])
        let readback = try? await cli.run([
            "docs", "documents", "get", "--params", json(["documentId": id]),
        ])
        let saved = readback.flatMap(dictionary(from:)) ?? [:]
        let verified = string(saved, "documentId") == id
            && string(saved, "title") == title
            && documentText(in: try? readback?.json()).contains(arguments["markdown"] ?? "")
        return WorkspaceToolResult(
            summary: "Created the Doc \u{201c}\(title)\u{201d}.",
            reference: id,
            link: documentURL(id),
            verification: verified ? "Read back the created document's title and content" : nil,
            artifactRecords: verified ? [AgentArtifact(id, kind: "documentIDCreated", title: title)]
                + (documentURL(id).map { [AgentArtifact($0.absoluteString, kind: "documentCreated", title: title)] } ?? []) : nil
        )
    }

    static func appendDoc(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let id = arguments["document_id"] ?? ""
        let before = try? await cli.run([
            "docs", "documents", "get", "--params", json(["documentId": id]),
        ])
        let beforeText = documentText(in: try? before?.json())
        _ = try await cli.run([
            "docs", "+write", "--document", id, "--text", arguments["text"] ?? "",
        ])
        let readback = try? await cli.run([
            "docs", "documents", "get", "--params", json(["documentId": id]),
        ])
        let afterText = documentText(in: try? readback?.json())
        let appended = arguments["text"] ?? ""
        let verified = before != nil
            && string(readback.flatMap(dictionary(from:)) ?? [:], "documentId") == id
            && !appended.isEmpty
            && afterText.count > beforeText.count
            && afterText.contains(appended)
        return WorkspaceToolResult(
            summary: "Added to the Doc.",
            reference: id,
            link: documentURL(id),
            verification: verified ? "Read back the appended document text" : nil
        )
    }

    static func uploadToDrive(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let path = ((arguments["path"] ?? "") as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else {
            throw WorkspaceCLIError.invalidRequest("there is no file at \(path)")
        }
        var command = ["drive", "+upload", path]
        if let name = arguments["name"], !name.isEmpty {
            command.append(contentsOf: ["--name", name])
        }
        let output = try await cli.run(command)
        let fields = dictionary(from: output) ?? [:]
        let id = string(fields, "id")
        guard let id else { throw WorkspaceCLIError.badOutput }
        let readback = try? await cli.run([
            "drive", "files", "get", "--params", json(["fileId": id]),
            "--fields", "id,name,trashed",
        ])
        let saved = readback.flatMap(dictionary(from:)) ?? [:]
        let expectedName = arguments["name"] ?? URL(fileURLWithPath: path).lastPathComponent
        let verified = string(saved, "id") == id
            && string(saved, "name") == expectedName
            && saved["trashed"] as? Bool != true
        return WorkspaceToolResult(
            summary: "Uploaded \(string(fields, "name") ?? URL(fileURLWithPath: path).lastPathComponent).",
            reference: id,
            link: URL(string: "https://drive.google.com/file/d/\(id)/view"),
            verification: verified ? "Read back the uploaded Drive file and name" : nil
        )
    }

    /// Coerces whatever the model wrote for a time into RFC 3339 with an offset.
    ///
    /// Asking clearly in the tool schema is the first half; this is the second. Google
    /// rejects anything else, and `gws --dry-run` does not catch it because it validates
    /// locally — so a wrong format survives every check the app can make and fails only
    /// once the user has already approved the action.
    ///
    /// An input that already parses as RFC 3339 is passed through untouched. One that
    /// doesn't is read in the local time zone, which is the one the meeting happened in.
    /// Anything unrecognisable is passed through as written, so the API's own complaint
    /// reaches the user rather than a date this function invented.
    static func rfc3339(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }

        let strict = ISO8601DateFormatter()
        strict.formatOptions = [.withInternetDateTime]
        if strict.date(from: trimmed) != nil { return trimmed }

        let fallbacks = [
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
        ]
        for format in fallbacks {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                let output = ISO8601DateFormatter()
                output.formatOptions = [.withInternetDateTime]
                output.timeZone = .current
                return output.string(from: date)
            }
        }
        return trimmed
    }

    /// The `Date` behind an argument, or nil when it is not a date this file understands.
    ///
    /// P1-19 needs the moment a `create_event` card names, so that approving "Thursday at 3" on
    /// Friday does not create an event in the past. It parses through **`rfc3339`'s own format
    /// list** rather than a second grammar: this is that function's input side, sitting beside
    /// it, so a shape the runner would send cannot be a shape this cannot read. An argument it
    /// does not recognise is nil, and a nil time is never a reason to refuse an action over.
    static func date(fromArgument value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let strict = ISO8601DateFormatter()
        strict.formatOptions = [.withInternetDateTime]
        if let date = strict.date(from: trimmed) { return date }
        strict.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = strict.date(from: trimmed) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
                        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    /// P1-22: the identifier a `create_event` is inserted under, derived from the receipt.
    ///
    /// Google accepts a client-chosen event `id` in base32hex, 5–1024 characters, and a UUID's
    /// lowercase hex digits qualify. The hex is taken **without dashes**, because a dash is not
    /// in the base32hex alphabet and the measurement showed the accepted shape was plain hex.
    ///
    /// The point is not a tidier id. It is that inserting the same id twice is **refused**
    /// (measured 2026-09-28: exit 1, `409 "The requested identifier already exists."`), so a
    /// repeated create is a no-op instead of a second event on the person's calendar.
    /// Keyed on the **proposal's** id, not on a fresh `UUID()` per call.
    ///
    /// That distinction is the whole feature. A fresh id per call would make every repeat a
    /// *different* event, which is the duplicate this task exists to prevent; the id has to be a
    /// function of the approval, so pressing the same card twice inserts the same event and
    /// Google refuses the second one.
    ///
    /// The value is 32 lowercase hex characters either way: a proposal id that already is a UUID
    /// is used as-is, and anything else is hashed to the same shape, because Google accepts
    /// base32hex and a dash is not in that alphabet.
    static func eventIdentifier(for proposalID: String) -> String {
        let stripped = proposalID.replacingOccurrences(of: "-", with: "").lowercased()
        if stripped.count == 32, stripped.allSatisfy(\.isHexDigit) { return stripped }
        let digest = SHA256.hash(data: Data(proposalID.utf8))
        let hex = digest.map { byte in
            let value = String(byte, radix: 16)
            return value.count == 1 ? "0" + value : value
        }.joined()
        return String(hex.prefix(32))
    }

    /// Whether a failed insert is Google refusing a duplicate rather than a failure.
    ///
    /// **It arrives as exit 1**, which `WorkspaceCLIError.outcomeIsKnown` deliberately calls
    /// *unknown* — the right answer for a 500 or a silent timeout, and the wrong one here. So the
    /// duplicate is recognised where it happens. That establishes an occupied resource ID;
    /// createEvent still reads back the reviewed fields before supplying verification.
    static func isDuplicateEvent(_ error: WorkspaceCLIError) -> Bool {
        guard case .apiFailed(let detail) = error else { return false }
        let lower = detail.lowercased()
        return lower.contains("identifier already exists") || lower.contains("duplicate")
    }

    static func createEvent(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning,
        proposalID: String
    ) async throws -> WorkspaceToolResult {
        // P1-22: the raw insert retains the existing proposal-derived calendar identifier.
        // `--params` takes `calendarId` and `--json` takes the body, both verified with
        // `--dry-run` before the live call, and the duplicate refusal is the 409 above.
        let id = eventIdentifier(for: proposalID)
        var body: [String: Any] = [
            "id": id,
            "summary": arguments["title"] ?? "",
            "start": ["dateTime": rfc3339(arguments["start"] ?? "")],
            "end": ["dateTime": rfc3339(arguments["end"] ?? "")],
        ]
        if let description = arguments["description"], !description.isEmpty {
            body["description"] = description
        }
        let attendees = WorkspaceTools.list(arguments["attendees"])
        if !attendees.isEmpty { body["attendees"] = attendees.map { ["email": $0] } }
        let command = [
            "calendar", "events", "insert",
            "--params", json(["calendarId": "primary"]),
            "--json", json(body),
        ]
        let fields: [String: Any]
        let duplicate: Bool
        do {
            let output = try await cli.run(command)
            fields = dictionary(from: output) ?? [:]
            duplicate = false
        } catch let error as WorkspaceCLIError where isDuplicateEvent(error) {
            // A duplicate refusal establishes that this id is occupied, not that the
            // reviewed event is there. Use the SAME existing readback before claiming it.
            fields = [:]
            duplicate = true
        }
        // Google echoes the id back, but the one it accepted is the one we sent.
        if !duplicate, string(fields, "id") == nil { throw WorkspaceCLIError.badOutput }
        let readback = try? await cli.run([
            "calendar", "events", "get", "--params", json([
                "calendarId": "primary", "eventId": id,
            ]),
        ])
        let saved = readback.flatMap(dictionary(from:)) ?? [:]
        let verified = reviewedEventMatches(saved, id: id, arguments: arguments)
        return WorkspaceToolResult(
            summary: duplicate
                ? (verified ? "It was already on your calendar."
                    : "I couldn't confirm the reviewed event. Check your calendar before trying again.")
                : "Created the event \u{201c}\(arguments["title"] ?? "")\u{201d}.",
            reference: id,
            link: string(fields, "htmlLink").flatMap(URL.init(string:)),
            verification: verified ? "Read back the reviewed event details" : nil
        )
    }

    /// Exact sent resource and approved executable fields; a read supplies no replay authority.
    static func reviewedEventMatches(_ saved: [String: Any], id: String,
                                     arguments: [String: String]) -> Bool {
        let attendees = WorkspaceTools.list(arguments["attendees"])
        let savedAttendees = saved["attendees"] as? [[String: Any]]
        let savedEmails = (savedAttendees ?? []).compactMap { $0["email"] as? String }
        let attendeesVerified = (saved["attendees"] == nil || savedAttendees != nil)
            && savedEmails.count == (savedAttendees?.count ?? 0)
            && savedEmails.map { $0.lowercased() }.sorted() == attendees.map { $0.lowercased() }.sorted()
        let savedDescription = saved["description"] as? String
        let descriptionVerified = (saved["description"] == nil || savedDescription != nil)
            && (savedDescription ?? "") == (arguments["description"] ?? "")
        return string(saved, "id") == id
            && string(saved, "summary") == arguments["title"]
            && Self.sameInstant(saved["start"], rfc3339(arguments["start"] ?? ""))
            && Self.sameInstant(saved["end"], rfc3339(arguments["end"] ?? ""))
            && descriptionVerified
            && attendeesVerified
    }

    static func sendEmail(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning,
        asDraft: Bool
    ) async throws -> WorkspaceToolResult {
        var command = [
            "gmail", "+send",
            "--to", WorkspaceTools.list(arguments["to"]).joined(separator: ","),
            "--subject", arguments["subject"] ?? "",
            "--body", arguments["body"] ?? "",
        ]
        if asDraft { command.append("--draft") }
        let output = try await cli.run(command)
        let fields = dictionary(from: output) ?? [:]
        // A draft's response wraps the message; a send's is the message itself.
        let message = fields["message"] as? [String: Any] ?? fields
        let threadID = string(message, "threadId")
        guard let id = string(fields, "id") ?? string(message, "id") else {
            throw WorkspaceCLIError.badOutput
        }
        let readback = try? await cli.run(asDraft
            ? ["gmail", "users", "drafts", "get", "--params", json(["userId": "me", "id": id])]
            : ["gmail", "users", "messages", "get", "--params", json(["userId": "me", "id": id])]
        )
        let saved = readback.flatMap(dictionary(from:)) ?? [:]
        let savedMessage = asDraft ? (saved["message"] as? [String: Any] ?? [:]) : saved
        let recipients = WorkspaceTools.list(arguments["to"])
        let savedTo = gmailHeader(savedMessage, "To") ?? ""
        let verified = string(saved, "id") == id
            && (asDraft || (saved["labelIds"] as? [String] ?? []).contains("SENT"))
            && gmailHeader(savedMessage, "Subject") == arguments["subject"]
            && !recipients.isEmpty
            && recipients.allSatisfy { savedTo.localizedCaseInsensitiveContains($0) }
        return WorkspaceToolResult(
            summary: asDraft ? "Saved the draft." : "Sent the email.",
            reference: id,
            link: threadID.flatMap { URL(string: "https://mail.google.com/mail/u/0/#all/\($0)") },
            verification: verified
                ? (asDraft ? "Read back the saved Gmail draft" : "Read back the message with its SENT label")
                : nil
        )
    }

    static func replyEmail(
        _ arguments: [String: String],
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        let output = try await cli.run([
            "gmail", "+reply",
            "--message-id", arguments["message_id"] ?? "",
            "--body", arguments["body"] ?? "",
        ])
        let fields = dictionary(from: output) ?? [:]
        let threadID = string(fields, "threadId")
        guard let id = string(fields, "id") else { throw WorkspaceCLIError.badOutput }
        let readback = try? await cli.run([
            "gmail", "users", "messages", "get", "--params", json(["userId": "me", "id": id]),
        ])
        let saved = readback.flatMap(dictionary(from:)) ?? [:]
        let verified = string(saved, "id") == id
            && (saved["labelIds"] as? [String] ?? []).contains("SENT")
            && string(saved, "threadId") == threadID
        return WorkspaceToolResult(
            summary: "Sent the reply.",
            reference: id,
            link: threadID.flatMap { URL(string: "https://mail.google.com/mail/u/0/#all/\($0)") },
            verification: verified ? "Read back the sent reply in its thread" : nil
        )
    }

    static func sameInstant(_ calendarField: Any?, _ expected: String) -> Bool {
        guard let field = calendarField as? [String: Any],
              let actual = field["dateTime"] as? String else { return false }
        func parse(_ value: String) -> Date? {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime]
            if let date = parser.date(from: value) { return date }
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser.date(from: value)
        }
        guard let actualDate = parse(actual),
              let expectedDate = parse(expected) else { return false }
        return abs(actualDate.timeIntervalSince(expectedDate)) < 1
    }

    /// The `--params` / `--json` payload. `gws` takes JSON on the command line, and a
    /// hand-built string breaks on the first apostrophe in a search query.
    /// Internal rather than private: P1-21\u{2019}s resolver lives in its own file and is
    /// part of this type, so these three are its own helpers reaching it. They are not
    /// general-purpose and are not used outside the runner.
    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func dictionary(from output: WorkspaceCLIOutput) -> [String: Any]? {
        (try? output.json()) as? [String: Any]
    }

    /// One RFC 5322 header, wherever the build that produced this JSON put it.
    ///
    /// Five shapes, and every one of them was measured on 2026-09-26 against this Mac's own
    /// `gws` before the reader was written:
    ///
    /// 1. a top-level string — what the old reader found, and the only shape it looked for;
    /// 2. an **address object**, `{"name": …, "email": …}` — what `gmail +read --headers`
    ///    actually prints, and the reason every sender read as "unknown sender";
    /// 3. a `headers` object, `{"from": "…"}` — the helper's other layout;
    /// 4. `payload.headers[]` — what `messages get --format metadata` returns;
    /// 5. a wrapped `message` object — a draft's answer wraps the message it created.
    ///
    /// Tolerant on purpose: a missing sender should cost the model one word, not the search.
    static func header(_ fields: [String: Any], _ name: String) -> String? {
        for candidate in [name, name.capitalized] {
            if let value = string(fields, candidate) { return value }
            if let address = fields[candidate] as? [String: Any],
               let value = addressLine(address) {
                return value
            }
            let nested = fields["headers"] as? [String: Any] ?? [:]
            if let value = string(nested, candidate) { return value }
        }
        if let value = gmailHeader(fields, name) { return value }
        if let message = fields["message"] as? [String: Any],
           let value = header(message, name) {
            return value
        }
        return nil
    }

    /// `Marcus Lee <marcus@productflo.example>`, or whichever half exists. Both halves are
    /// optional because senders really are sometimes one or the other, and a name with no
    /// address is still the answer to "who sent this".
    static func addressLine(_ address: [String: Any]) -> String? {
        let name = string(address, "name")
        let email = string(address, "email")
        switch (name, email) {
        case let (name?, email?): return "\(name) <\(email)>"
        case let (nil, email?): return email
        case let (name?, nil): return name
        case (nil, nil): return nil
        }
    }

    static func gmailHeader(_ message: [String: Any], _ name: String) -> String? {
        let payload = message["payload"] as? [String: Any] ?? [:]
        let headers = payload["headers"] as? [[String: Any]] ?? []
        return headers.first {
            ($0["name"] as? String)?.localizedCaseInsensitiveCompare(name) == .orderedSame
        }?["value"] as? String
    }

    static func string(_ object: [String: Any], _ key: String) -> String? {
        guard let value = object[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// A number that arrived as a number or as a string. `internalDate` is the second: the
    /// Gmail API returns epoch milliseconds as a JSON **string**, so a reader written for
    /// numbers alone gets `0` and every message sorts as undated.
    static func int(_ object: [String: Any], _ key: String) -> Int? {
        if let value = object[key] as? Int { return value }
        if let value = (object[key] as? NSNumber)?.intValue { return value }
        if let text = object[key] as? String, let value = Int(text) { return value }
        return nil
    }

    static func documentURL(_ id: String) -> URL? {
        URL(string: "https://docs.google.com/document/d/\(id)/edit")
    }

    /// Every run of text in a Docs document, in order.
    ///
    /// A recursive walk rather than a decode: the document tree is a dozen element types
    /// deep and only one of them — `textRun.content` — carries anything a summary needs.
    static func documentText(in json: Any?) -> String {
        var pieces: [String] = []
        func walk(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                if let run = dictionary["textRun"] as? [String: Any],
                   let content = run["content"] as? String {
                    pieces.append(content)
                }
                for (key, child) in dictionary where key != "textRun" { walk(child) }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        if let json { walk(json) }
        return pieces.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The cap, cut the way `ToolResultBudget` cuts: at a line boundary, and saying how
    /// much was not shown. The old constant cut mid-word and appended a bare "…", which a
    /// small model reads as the end of the answer rather than as a cut.
    static func truncated(_ text: String, toolID: String) -> String {
        ToolResultBudget.cap(text, to: maxResultCharacters(toolID: toolID))
    }

    /// The midnight the model meant. An unparseable date means today, which answers something
    /// rather than failing the whole proposal; a date in the past is honoured rather than
    /// clamped, since "was anything booked last Tuesday" has an answer.
    static func day(from value: String?) -> Date {
        let calendar = Calendar.current
        guard let value, !value.isEmpty else { return calendar.startOfDay(for: Date()) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        let date = formatter.date(from: String(value.prefix(10)))
            ?? ISO8601DateFormatter().date(from: value)
        return calendar.startOfDay(for: date ?? Date())
    }

    /// RFC 3339 in the user's own zone, which is what `timeMin`/`timeMax` want: sent as UTC,
    /// a day boundary lands hours into the previous or next day for most of the world.
    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    static func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    /// When one event starts, as short as it can be said. An all-day event has `date` rather
    /// than `dateTime`, and saying "00:00" for one would read as a midnight meeting.
    static func when(_ event: [String: Any]) -> String {
        let start = event["start"] as? [String: Any] ?? [:]
        guard let value = string(start, "dateTime"),
              let date = ISO8601DateFormatter().date(from: value)
        else { return "all day —" }
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date) + " —"
    }
}
