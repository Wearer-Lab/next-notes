import Foundation
import FoundationModels
import NextNotesGrammar

/// The map/collapse producer selects source evidence rather than producing unsupported
/// paraphrases. IDs are local to this one generation; nothing is stored or looked up.
enum NotesEvidence {
    struct Source: Sendable {
        let id: Int
        let text: String
        let prefix: String
        var line: String { prefix + text }
    }

    struct Entry: Codable, Equatable, Sendable {
        let source: Int
        let quote: String
    }

    struct Admission: Sendable {
        let entries: [Entry]
        let incomplete: Bool
    }

    struct Batch: Sendable {
        let sources: [Source]
        let text: String
        init(sources: [Source]) {
            self.sources = sources
            text = sources.map(\.line).joined(separator: "\n")
        }
        init(text: String) {
            sources = []
            self.text = text
        }
    }

    /// The model can only emit bounded IDs actually shown at this extraction step.
    /// Restrict the integer terminal as well as validating it: unbounded digits are not
    /// a useful selection and can consume the complete generation allowance.
    static func selectionGrammar(sources: [Source]) -> GBNFGrammar {
        let json = GBNFGrammar.json(.array(.integer, maxItems: 24))
        return restrictingIDs(in: json, sources: sources)
    }

    static func restrictingIDs(in grammar: GBNFGrammar, sources: [Source]) -> GBNFGrammar {
        let choices = sources.map { "\"\($0.id)\"" }.joined(separator: " | ")
        let rules = grammar.text.components(separatedBy: .newlines).map { line in
            if line.hasPrefix("int ::=") { return "int ::= " + (choices.isEmpty ? "\"0\"" : "(" + choices + ")") }
            if line.hasPrefix("ws ::=") { return "ws ::= [ ]{0,1}" }
            return line
        }
        return GBNFGrammar(text: rules.joined(separator: "\n"), root: grammar.root)
    }

    static func admitIndices(_ output: String, sources: [Source]) -> Admission {
        let body = NotesFormatter.stripCodeFence(NotesFormatter.stripThinking(output))
        guard let ids = try? JSONDecoder().decode([Int].self, from: Data(body.utf8)) else {
            return Admission(entries: [], incomplete: true)
        }
        let lookup = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var entries: [Entry] = []
        var incomplete = ids.isEmpty || ids.count > 24
        for id in ids.prefix(24) {
            guard let source = lookup[id] else { incomplete = true; continue }
            let entry = Entry(source: source.id, quote: source.text)
            if !entries.contains(entry) { entries.append(entry) }
        }
        entries.sort { $0.source < $1.source }
        return Admission(entries: entries, incomplete: incomplete)
    }

    static let grammar: GBNFGrammar = {
        let json = GBNFGrammar.composed { builder in
            let item = builder.rule(for: .object([
                ("source", .integer), ("quote", .string(maxLength: 768)),
            ]), name: "evidence")
            // JSON strings escape newlines, so complete records survive a cut final line.
            return "\"[]\" | \(item) (\"\\n\" \(item)){0,23}"
        }
        // The shared JSON builder allows pretty-print whitespace. This particular
        // producer is JSONL: only record separators may contain physical newlines.
        let rules = json.text.components(separatedBy: .newlines).map {
            $0.hasPrefix("ws ::=") ? "ws ::= [ \\t]{0,8}" : $0
        }
        return GBNFGrammar(text: rules.joined(separator: "\n"), root: json.root)
    }()

    static func sources(_ segments: [TranscriptSegment],
                        speakerNames: [String: String]) -> [Source] {
        segments.filter(\.includeInMeetingNotes).enumerated().map { index, segment in
            let speaker = speakerNames[segment.displaySpeaker] ?? segment.displaySpeaker
            return Source(id: index + 1, text: segment.text,
                prefix: "[S\(index + 1)] [\(segment.start.counterText)] \(speaker): ")
        }
    }

    static func chunks(_ sources: [Source], targetTokens: Int,
                       transcriptCharacters: Int, transcriptTokens: Int) -> [[Source]] {
        guard targetTokens > 0, !sources.isEmpty else { return [] }
        let ratio = max(1.0, Double(transcriptCharacters) / Double(max(1, transcriptTokens)))
        let limit = Int(Double(targetTokens) * ratio)
        var result: [[Source]] = []
        var current: [Source] = []
        var characters = 0
        for source in sources {
            if !current.isEmpty, characters + source.line.count > limit {
                result.append(current); current = []; characters = 0
            }
            current.append(source); characters += source.line.count + 1
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// A quote match proves provenance, not intent, a decision or an accepted action.
    /// Require exact contiguous source words before the existing matcher checks clause
    /// negation. Its fuzzy/LCS acceptance alone is insufficient for factual extraction.
    static func admit(_ output: String, sources: [Source],
                      allowedEvidence: String? = nil) -> Admission {
        let lines = NotesFormatter.stripCodeFence(NotesFormatter.stripThinking(output))
            .components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let lookup = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var entries: [Entry] = []
        var incomplete = lines.isEmpty
        for line in lines.prefix(24) {
            guard let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)),
                  let source = lookup[entry.source], !entry.quote.isEmpty,
                  entry.quote.count <= 768, source.text.contains(entry.quote),
                  entry.quote == source.text
                    || MeetingEvidenceMatcher.match(quote: entry.quote, in: source.text) == entry.quote else {
                incomplete = true; continue
            }
            if let allowedEvidence,
               !allowedEvidence.components(separatedBy: .newlines).contains(source.prefix + entry.quote) {
                incomplete = true; continue
            }
            if !entries.contains(entry) { entries.append(entry) }
        }
        if lines.count > 24 || entries.isEmpty { incomplete = true }
        // Source order is code-owned even when the model reorders its selection.
        entries.sort { $0.source < $1.source }
        return Admission(entries: entries, incomplete: incomplete)
    }

    static func render(_ entries: [Entry], sources: [Source]) -> String {
        let lookup = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.prefix) })
        return entries.compactMap { entry in
            lookup[entry.source].map { $0 + entry.quote }
        }.joined(separator: "\n")
    }
}

/// Makes a model's output into the document the Notes tab expects.
///
/// Two failures are common enough to be worth correcting rather than rejecting: a hybrid
/// reasoning model leaking part of its `<think>` block, and a small model dropping a section
/// it had nothing to put in. Neither is worth losing a whole meeting's notes over.
enum NotesFormatter {
    /// Removes a `<think>` block, and the far more common half of one — the prompt supplies
    /// an already-closed block, so a model that opens a second one often emits only the
    /// closing tag.
    static func stripThinking(_ text: String) -> String {
        var result = text
        while let open = result.range(of: "<think>"),
              let close = result.range(of: "</think>", range: open.upperBound..<result.endIndex) {
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result
            .replacingOccurrences(of: "</think>", with: "")
            .replacingOccurrences(of: "<think>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips a code fence wrapping the entire answer. Models asked for markdown reliably
    /// hand back markdown *inside* a ```markdown fence perhaps one time in five.
    static func stripCodeFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```"), trimmed.hasSuffix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        guard lines.count > 2 else { return trimmed }
        lines.removeFirst()
        lines.removeLast()
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The six sections, in order, each present exactly once.
    ///
    /// `cutShort` switches the filler for the sections the model never reached (M-13).
    /// Without it a truncated answer is dressed up as a complete one: `_None._` under
    /// ## Decisions reads as "nothing was decided", and the reader has no way to tell it
    /// from a meeting where that is true.
    static func tidy(_ text: String, cutShort: Bool = false) -> String {
        let cleaned = stripCodeFence(stripThinking(text))
        var sections: [String: [String]] = [:]
        var preamble: [String] = []
        var current: String?

        for line in cleaned.components(separatedBy: .newlines) {
            if let heading = headingName(in: line) {
                current = heading
                if sections[heading] == nil { sections[heading] = [] }
                continue
            }
            if let current {
                sections[current, default: []].append(line)
            } else {
                preamble.append(line)
            }
        }

        // Anything written before the first heading is the summary the model forgot to
        // label — keeping it is strictly better than dropping the one paragraph a reader
        // was most likely to want.
        let orphan = preamble.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !orphan.isEmpty {
            let summary = NotesPrompts.headings[0]
            sections[summary] = [orphan] + (sections[summary] ?? [])
        }

        return NotesPrompts.headings.map { heading in
            var lines = sections[heading] ?? []
            // A no-action placeholder is not a task. Under ## Action items, a bullet like
            // `- no specific action`, `- **Unassigned** — _None._`, or `- nothing to do`
            // would otherwise read as a real action and be chunked/extracted into one.
            // Filter it; a section left with no real action becomes the empty marker.
            if heading == NotesPrompts.actionItemsHeading {
                lines = lines.filter { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return true }
                    // Keep the empty marker itself; drop no-action placeholder bullets.
                    if trimmed == NotesPrompts.emptyMarker { return true }
                    if trimmed == NotesPrompts.cutShortMarker { return true }
                    return !MeetingActionSemantics.isNoActionPlaceholder(line)
                }
            }
            let body = lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let filler = cutShort ? NotesPrompts.cutShortMarker : NotesPrompts.emptyMarker
            return "## \(heading)\n\(body.isEmpty ? filler : body)"
        }
        .joined(separator: "\n\n") + "\n"
    }

    /// True when every section came back empty — a model that answered with nothing, which
    /// `tidy` would otherwise dress up as a complete document of five empty headings.
    static func isBlank(_ markdown: String) -> Bool {
        markdown
            .components(separatedBy: .newlines)
            .allSatisfy { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty
                    || trimmed == NotesPrompts.emptyMarker
                    || headingName(in: trimmed) != nil
            }
    }

    /// Replaces one section's body with the empty marker, whatever the model wrote there.
    ///
    /// The no-context rule is stated in the prompt, and the first live run of this feature
    /// had Apple's model write a connection to nothing anyway — "the read path touches
    /// billing — this aligns with known concerns", with no Known context block in the
    /// message at all. That is the lesson `SpokenStructure` taught: a rule a deterministic
    /// stage can enforce is not a rule to leave to a prompt. With no block there is nothing
    /// true to say, so the section is emptied rather than trusted.
    static func emptySection(_ name: String, in markdown: String) -> String {
        var result: [String] = []
        var inside = false
        for line in markdown.components(separatedBy: .newlines) {
            if let heading = headingName(in: line) {
                inside = heading == name
                result.append(line)
                if inside { result.append(NotesPrompts.emptyMarker) }
                continue
            }
            if inside { continue }
            result.append(line)
        }
        return result.joined(separator: "\n")
    }

    /// Recognises a section heading however the model chose to mark it up.
    static func headingName(in line: String) -> String? {
        var candidate = line.trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty else { return nil }
        while candidate.hasPrefix("#") { candidate.removeFirst() }
        candidate = candidate
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty else { return nil }
        // Bare text is not a heading: a bullet reading "Decisions were deferred" must not
        // open a section. Only a line that was marked up as one, and matches, counts.
        guard line.trimmingCharacters(in: .whitespaces).hasPrefix("#")
            || line.trimmingCharacters(in: .whitespaces).hasPrefix("**")
        else { return nil }
        return NotesPrompts.headings.first { $0.caseInsensitiveCompare(candidate) == .orderedSame }
    }
}

enum NotesError: LocalizedError {
    case emptyTranscript
    case emptyNotes
    case contextTooSmall
    case noProvider
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            "There is nothing in this transcript to write notes from."
        case .emptyNotes:
            "The model found nothing to write about in this transcript."
        case .contextTooSmall:
            "This meeting is too long for the selected model to summarise in one go."
        case .noProvider:
            "Your assistant\u{2019}s brain isn\u{2019}t downloaded yet \u{2014} get it in "
                + "Settings \u{25b8} Models, or turn on Apple Intelligence."
        case .saveFailed:
            "The notes couldn't be saved. Check that this Mac has free space, then try again."
        }
    }
}
