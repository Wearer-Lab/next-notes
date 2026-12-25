import Foundation
import NextNotesCore

extension SpokenStructure {
    /// The whole pass. Pure, synchronous and cheap — no model, no permission, no I/O.
    ///
    /// - Parameters:
    ///   - text: the cleaned transcript, after rules and after any model.
    ///   - target: what the receiving app renders. Decides syntax, never whether to act.
    ///   - isEnabled: the user's "format what you say" switch. Off means the markers are
    ///     left exactly as spoken, which is the honest reading of the switch being off.
    static func apply(
        to text: String,
        target: OutputProfile,
        isEnabled: Bool,
        scope: Scope = .all
    ) -> Result {
        let markers = scan(text)
        let ns = text as NSString
        let renderable = hasStructure(markers, ns: ns, scope: scope)
        // Two different questions, and conflating them is why the 2026-09-20T20:47:25Z
        // record said `structureMarkersSeen: false` about a dictation that opened with
        // "there's one thing first" and went on to say "That's the first thing." Whether
        // this pass can *render* something is a question about these rules; whether the
        // speaker spoke structure is a question about the speaker.
        let seen = renderable || signalsEnumeration(markers)
        guard isEnabled, renderable else {
            return Result(text: text, applied: [], markersSeen: seen)
        }
        let rendered = build(text: text, markers: markers, target: target, scope: scope)
        return Result(text: rendered.text, applied: rendered.applied, markersSeen: true)
    }

    /// Whether this text still carries spoken structure markers. Used by the router's log
    /// line and by `--selftest-cleanup-structure`; never used to decide anything on its own.
    static func containsMarkers(_ text: String) -> Bool {
        let markers = scan(text)
        return hasStructure(markers, ns: text as NSString, scope: .all)
            || signalsEnumeration(markers)
    }

    /// The speaker used the language of a list, whether or not these rules can lay one out.
    ///
    /// Deliberately weaker than `hasStructure`: it decides nothing about the text and only
    /// ever feeds the record and the question of whether a layout pass is worth a model
    /// call. An announcer or a retrospective label is on its own enough — both are things
    /// people say only about lists — while bare ordinals need two that open their own clause,
    /// which is the same floor the run detector starts from.
    static func signalsEnumeration(_ markers: [Marker]) -> Bool {
        if markers.contains(where: { isAnnouncer($0.kind) || isTrailingLabel($0.kind) }) {
            return true
        }
        return markers.count { isEnumerator($0.kind) && $0.isClauseStart } >= 2
    }

    /// A rendered line with two list markers on it, reduced to one.
    ///
    /// Stage C runs *before* the cleanup model as well as after it, which is what stops the
    /// model eating "quote … end quote" — but it also means the model is handed text that
    /// is already a list, and Apple's on-device model, measured on this Mac on 2026-09-20,
    /// helpfully adds a bullet to a numbered line it thinks is under-formatted:
    ///
    ///     1. Triggering the agent takes a lot of time.   ->   1. - Triggering the agent…
    ///
    /// Nothing else notices. The guard sees a line whose words are all the speaker's, the
    /// line count is unchanged so the "un-formatted my list" check does not fire, and the
    /// user gets a numbered list with a stray dash inside every item. Deterministic, so it
    /// is fixed deterministically, on the way out.
    static func collapsingDoubledMarkers(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let string = String(line)
                guard let outer = string.range(
                    of: #"^\s*(?:\d{1,2}[.)]|[-*\#u{2022}])\s+"#,
                    options: .regularExpression
                ) else { return string }
                // The marker as this app writes it: at the left margin, one space after.
                // Apple's model indents a list line it has decided to re-format, and a
                // leading space is what turns a Markdown list into a code block in some of
                // the apps this text is typed into.
                let marker = string[outer]
                    .trimmingCharacters(in: .whitespaces) + " "
                var rest = String(string[outer.upperBound...])
                if let inner = rest.range(
                    of: #"^(?:\d{1,2}[.)]|[-*\#u{2022}])\s+"#,
                    options: .regularExpression
                ) {
                    rest = String(rest[inner.upperBound...])
                }
                return marker + rest
            }
            .joined(separator: "\n")
    }

    /// How many lines of `text` read as rendered structure: a numbered or bulleted item, a
    /// quotation, a fence, a table row.
    ///
    /// Used to notice a model that un-formatted work this pass had already done. It is a
    /// count and not a parse on purpose — the question is only "is there less of it than
    /// there was", and any answer that needs to be exact here is answering the wrong thing.
    static func renderedLineCount(_ text: String) -> Int {
        text.split(separator: "\n", omittingEmptySubsequences: true).reduce(into: 0) { total, line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("\u{2022} ") || trimmed.hasPrefix("> ")
                || trimmed.hasPrefix("```") || trimmed.hasPrefix("|") {
                total += 1
                return
            }
            if trimmed.range(of: #"^\d+[.)]\s"#, options: .regularExpression) != nil {
                total += 1
            }
        }
    }

    /// `.ordinal`, `.lastItem` or `.additional` — the kinds that can open an item.
    static func isEnumerator(_ kind: Kindly) -> Bool {
        switch kind {
        case .ordinal, .lastItem, .additional: return true
        default: return false
        }
    }

    static func isTrailingLabel(_ kind: Kindly) -> Bool {
        if case .trailingLabel = kind { return true }
        return false
    }

    static func isAnnouncer(_ kind: Kindly) -> Bool {
        kind == .announcer
    }

    /// A marker that has no bearing on whether an enumeration is still running. An
    /// announcer sits *inside* a passage that is enumerating ("there are a few more things")
    /// without interrupting it, so it must not break a run the way a quotation would.
    static func isNeutral(_ kind: Kindly) -> Bool {
        isEnumerator(kind) || isAnnouncer(kind) || isTrailingLabel(kind)
    }

    static func ordinalValue(in phrase: String) -> Int? {
        for word in phrase.lowercased().split(whereSeparator: { !$0.isLetter }) {
            if let value = ordinalWords[String(word)] { return value }
        }
        return nil
    }

    /// Every marker in the text, left to right, with overlaps resolved by pattern priority.
    static func scan(_ text: String) -> [Marker] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        var claimed: [NSRange] = []
        var markers: [Marker] = []

        for pattern in patterns {
            guard let regex = pattern.expression else { continue }
            regex.enumerateMatches(in: text, options: [], range: whole) { match, _, _ in
                guard let match else { return }
                let matched = ns.substring(with: match.range)
                guard let kind = pattern.classify(matched) else { return }

                // A marker owns the words that announced it, not just the ordinal itself.
                // "The second thing," is one announcement; leaving "The" behind ends the
                // previous item on a dangling determiner.
                var range = match.range
                var isStart = false
                if pattern.swallowsClause {
                    isStart = true
                    if let extended = clauseSwallow(ns, at: range.location, maxWords: 5) {
                        range = NSRange(location: extended, length: NSMaxRange(range) - extended)
                    }
                } else if let extended = clauseOpening(ns, at: range.location) {
                    isStart = true
                    range = NSRange(location: extended, length: NSMaxRange(range) - extended)
                }

                // Priority, not longest-match: a range an earlier pattern already owns is
                // not up for grabs, which is what stops "end quote" being read as "quote".
                if claimed.contains(where: { NSIntersectionRange($0, range).length > 0 }) { return }
                claimed.append(range)
                markers.append(Marker(
                    kind: kind,
                    range: range,
                    text: matched,
                    isClauseStart: isStart
                ))
            }
        }

        return markers.sorted { $0.range.location < $1.range.location }
    }
}
