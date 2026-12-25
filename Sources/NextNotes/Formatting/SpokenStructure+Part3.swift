import Foundation
import NextNotesCore

extension SpokenStructure {
    /// Where the clause this marker opens actually begins, or nil when the marker is a word
    /// inside a sentence rather than the announcement of one.
    ///
    /// Returns a location at or before `location`: the marker is widened to swallow the
    /// determiners and conjunctions that announced it, so the item before it does not end on
    /// "…modern, etc. The".
    static func clauseOpening(_ ns: NSString, at location: Int) -> Int? {
        var index = location - 1
        var start = location
        var skipped = 0
        var sawOpener = false
        while index >= 0 {
            guard let scalar = UnicodeScalar(ns.character(at: index)) else { return nil }
            if scalar == "\n" || scalar == "\r" { return start }
            if CharacterSet.whitespaces.contains(scalar) {
                index -= 1
                continue
            }
            // A comma does not open a clause. "Okay so, start the list, first point milk…"
            // is a real envelope, but it earns that on the closer and the items it holds.
            if ".!?:;".unicodeScalars.contains(scalar) { return start }
            guard CharacterSet.letters.contains(scalar), skipped < 2 else {
                return sawOpener ? start : nil
            }
            let end = index
            while index >= 0, let letter = UnicodeScalar(ns.character(at: index)),
                  CharacterSet.letters.contains(letter) || letter == "'" || letter == "\u{2019}" {
                index -= 1
            }
            let wordRange = NSRange(location: index + 1, length: end - index)
            let word = ns.substring(with: wordRange).lowercased()
            guard clauseLeadIns.contains(word) else { return sawOpener ? start : nil }
            if clauseOpeners.contains(word) { sawOpener = true }
            skipped += 1
            start = wordRange.location
        }
        return start
    }

    /// Where the short clause containing a discourse marker begins, or nil when the clause
    /// is long enough to be carrying meaning of its own.
    static func clauseSwallow(_ ns: NSString, at location: Int, maxWords: Int) -> Int? {
        var index = location - 1
        var start = location
        var words = 0
        while index >= 0 {
            guard let scalar = UnicodeScalar(ns.character(at: index)) else { return nil }
            if scalar == "\n" || scalar == "\r" { return start }
            if CharacterSet.whitespaces.contains(scalar) {
                index -= 1
                continue
            }
            if ".!?:;".unicodeScalars.contains(scalar) { return start }
            guard CharacterSet.letters.contains(scalar), words < maxWords else { return nil }
            while index >= 0, let letter = UnicodeScalar(ns.character(at: index)),
                  CharacterSet.letters.contains(letter) || letter == "'" || letter == "\u{2019}" {
                index -= 1
            }
            words += 1
            start = index + 1
        }
        return start
    }

    /// Whether the markers found add up to structure anyone asked for.
    ///
    /// A list envelope has to pass `listEnvelope`, which is the same test `build` applies —
    /// one source of truth, so this can never answer "yes, structure" for something the
    /// builder then declines to render. A quote, code or table envelope needs both of its
    /// markers. A bare enumeration needs three items rising from one, because two ordinals
    /// are as often a turn of phrase as a list.
    static func hasStructure(_ markers: [Marker], ns: NSString, scope: Scope) -> Bool {
        var sawQuoteOpen = false
        var sawCodeOpen = false
        var sawTableOpen = false
        for (index, marker) in markers.enumerated() {
            switch marker.kind {
            case .listOpen:
                if listEnvelope(at: index, markers: markers, ns: ns) != nil { return true }
            case .quoteOpen: sawQuoteOpen = true
            case .quoteClose where sawQuoteOpen: return true
            case .codeOpen: sawCodeOpen = true
            case .codeClose where sawCodeOpen: return true
            case .tableOpen: sawTableOpen = true
            case .tableClose where sawTableOpen: return true
            default: break
            }
        }
        guard scope == .all else { return false }
        return implicitRun(markers, from: 0) != nil || announcedRun(markers, ns: ns) != nil
    }

    static func listEnvelope(
        at index: Int,
        markers: [Marker],
        ns: NSString
    ) -> ListEnvelope? {
        let marker = markers[index]
        guard case .listOpen(let bulleted) = marker.kind else { return nil }
        let close = firstIndex(of: markers, after: index) { $0 == .listClose }
        let bodyStart = NSMaxRange(marker.range)
        // With no spoken closer the envelope ends with the paragraph — the only other
        // boundary the text carries. It used to run to the end of the transcript, so one
        // stray "open a list" turned everything said afterwards into items.
        let bodyEnd = close.map { markers[$0].range.location }
            ?? paragraphEnd(ns: ns, after: bodyStart)
        guard bodyEnd > bodyStart else { return nil }
        let bodyRange = NSRange(location: bodyStart, length: bodyEnd - bodyStart)
        let body = ns.substring(with: bodyRange)
        let inner = markers.filter {
            $0.range.location >= bodyStart && NSMaxRange($0.range) <= bodyEnd
        }
        let items = listItems(in: body, offset: bodyStart, markers: inner, ns: ns)
        guard marker.isClauseStart || (close != nil && items.count >= 2) else { return nil }
        // Ordinals spoken inside the list mean the speaker numbered it; an envelope that
        // said "bullet list", or one with no ordinals at all, is bulleted.
        let numbered = !bulleted && inner.contains { isEnumerator($0.kind) }
        return ListEnvelope(
            body: body,
            items: items,
            numbered: numbered,
            end: close.map { NSMaxRange(markers[$0].range) } ?? bodyEnd
        )
    }

    /// The indices of an ascending 1,2,3… ordinal run starting at or after `index`.
    ///
    /// People mention ordinals inside the items they are listing — "First point, I'm testing
    /// first point, second point, etc. Second point, …" — so an ordinal that does not
    /// continue the count is a word, not the end of the list. For each position the ordinal
    /// that opens its own clause wins over one said mid-sentence, because that is how an
    /// item is announced. The run still has to start on a clause and announce at least two
    /// of its items that way: "my first thought… the second time… a third option" is prose.
    static func implicitRun(_ markers: [Marker], from index: Int) -> [Int]? {
        var start = index
        while start < markers.count {
            guard case .ordinal(1) = markers[start].kind, markers[start].isClauseStart else {
                start += 1
                continue
            }
            var run = [start]
            var expected = 2
            var cursor = start + 1
            while cursor < markers.count {
                let candidates = markers.indices[cursor...].filter {
                    if case .ordinal(let value) = markers[$0].kind { return value == expected }
                    return false
                }
                guard let next = candidates.first(where: { markers[$0].isClauseStart })
                        ?? candidates.first else {
                    // No "fourth", but perhaps "another thing" or a "last but not least". An
                    // unnumbered opener stands in for the number the speaker did not say;
                    // a spoken closer does the same and ends the run, because there is
                    // nothing after the last thing.
                    if run.count >= 2 {
                        var scan = cursor
                        while let next = markers.indices[scan...].first(where: {
                            isEnumerator(markers[$0].kind)
                        }), markers[next].isClauseStart,
                              !markers[scan..<next].contains(where: { !isNeutral($0.kind) }) {
                            switch markers[next].kind {
                            case .lastItem:
                                run.append(next)
                                scan = markers.count
                            case .additional:
                                run.append(next)
                                scan = next + 1
                            default:
                                scan = markers.count
                            }
                        }
                    }
                    break
                }
                // Anything but an enumerator in between — a quote, a second list — ends the
                // run. An announcer or a retrospective label does not: both are things a
                // speaker says *while* enumerating.
                let crossed = markers[cursor..<next].contains { !isNeutral($0.kind) }
                if crossed { break }
                run.append(next)
                expected += 1
                cursor = next + 1
            }
            let announced = run.filter { markers[$0].isClauseStart }.count
            if run.count >= 3, announced >= 2 { return run }
            start += 1
        }
        return nil
    }

    static func announcedRun(_ markers: [Marker], ns: NSString) -> AnnouncedRun? {
        // Boundaries: anything that opens or closes an item and does so as its own clause.
        let boundaries = markers.indices.filter {
            markers[$0].isClauseStart
                && (isEnumerator(markers[$0].kind) || isTrailingLabel(markers[$0].kind))
        }
        guard let first = boundaries.first else { return nil }

        let labelled = boundaries.contains { isTrailingLabel(markers[$0].kind) }
        // The announcer that promised this list: the last one before the first boundary.
        let announcer = markers.indices.last {
            isAnnouncer(markers[$0].kind)
                && NSMaxRange(markers[$0].range) <= markers[first].range.location
        }
        // Earned two ways. A retrospective label is on its own proof the speaker was
        // enumerating — nobody says "that's the first thing" about prose. Without one, an
        // announcer plus two openers is the floor, which is the "a few things" case; bare
        // openers with neither are `implicitRun`'s business and are left to it.
        guard labelled || (announcer != nil && boundaries.count >= 2) else { return nil }

        // Where the list begins. After the announcer's own sentence when there is one —
        // "Okay, a few things that I need to change here." is an introduction a reader
        // wants to keep — and otherwise at the first boundary.
        let start = announcer
            .map { sentenceEnd(ns: ns, after: NSMaxRange(markers[$0].range)) }
            .map { min($0, markers[first].range.location) }
            ?? markers[first].range.location
        let end = paragraphEnd(ns: ns, after: NSMaxRange(markers[boundaries[boundaries.count - 1]].range))

        var items: [NSRange] = []
        var cursor = start
        var last = first
        for index in boundaries {
            let marker = markers[index]
            guard marker.range.location >= cursor, NSMaxRange(marker.range) <= end else { continue }
            // Both kinds close whatever has been running since the last boundary — a
            // trailing label because that is what it is for, an opener because the item
            // before it ended where it began. After a label the gap to the next opener is
            // empty and nothing is emitted, which is what keeps the two from double-counting.
            appendItem(&items, from: cursor, to: marker.range.location, ns: ns)
            cursor = NSMaxRange(marker.range)
            last = index
        }
        appendItem(&items, from: cursor, to: end, ns: ns)

        // Two is enough when the speaker announced the list; three otherwise. An announcer
        // is a promise, and a promise is the evidence a bare pair of ordinals lacks.
        let floor = announcer != nil ? 2 : 3
        guard items.count >= floor else { return nil }
        let numbered = boundaries.contains {
            switch markers[$0].kind {
            case .ordinal, .lastItem: return true
            case .trailingLabel(let value): return value != nil
            default: return false
            }
        }
        return AnnouncedRun(items: items, start: start, end: end, numbered: numbered, lastMarker: last)
    }

    static func appendItem(_ items: inout [NSRange], from: Int, to: Int, ns: NSString) {
        guard to > from else { return }
        let range = NSRange(location: from, length: to - from)
        guard !trimItem(ns.substring(with: range)).isEmpty else { return }
        items.append(range)
    }

    /// Just past the end of the sentence `location` sits in — the announcement stays prose
    /// and the list starts on the next sentence.
    static func sentenceEnd(ns: NSString, after location: Int) -> Int {
        var index = location
        while index < ns.length {
            guard let scalar = UnicodeScalar(ns.character(at: index)) else { break }
            if ".!?".unicodeScalars.contains(scalar) {
                var next = index + 1
                while next < ns.length,
                      let following = UnicodeScalar(ns.character(at: next)),
                      CharacterSet.whitespacesAndNewlines.contains(following) {
                    next += 1
                }
                return next
            }
            index += 1
        }
        return ns.length
    }

    static func isSignOff(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.split(separator: " ").count <= 7 else { return false }
        return trimmed.range(
            of: signOffPattern,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func isClosingRemark(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.split(separator: " ").count <= 16 else { return false }
        if isSignOff(trimmed) { return true }
        return closingRemarkPatterns.contains {
            trimmed.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    static func isTrailingFragment(_ sentence: String) -> Bool {
        let words = sentence
            .split(separator: " ", omittingEmptySubsequences: true)
            .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard words.count <= 5, let last = words.last else { return false }
        return cannotEndASentence.contains(last)
    }

    /// The final item, minus the sentences that were closing the list rather than in it.
    ///
    /// Peels from the end and stops at the first sentence that is neither, so a closing
    /// remark buried in the middle of an item is safe. At least one sentence always stays:
    /// an item that is *entirely* a closing remark was not an item, and this is not the
    /// place to discover that.
    static func peelingClosingRemarks(_ item: String) -> (item: String, trailing: [String]) {
        var body = sentences(in: item)
        var trailing: [String] = []
        while body.count >= 2, let last = body.last,
              isClosingRemark(last) || isTrailingFragment(last) {
            trailing.insert(last, at: 0)
            body.removeLast()
        }
        guard !trailing.isEmpty else { return (item, []) }
        return (trimItem(body.joined(separator: " ")), trailing)
    }

    static func droppingDanglingTail(_ item: String) -> String {
        var words = item.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        while let last = words.last,
              danglingTail.contains(last.lowercased().trimmingCharacters(in: .punctuationCharacters)),
              words.count > 1 {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    static func build(
        text: String,
        markers: [Marker],
        target: OutputProfile,
        scope: Scope
    ) -> (text: String, applied: [Kind]) {
        let ns = text as NSString
        var blocks: [Block] = []
        var applied: [Kind] = []
        /// True once a spoken instruction to the app has been taken out of the user's text
        /// without a block being rendered from it. The text has changed even though nothing
        /// was formatted, so the rebuild has to be kept.
        var removedMarkers = false
        var cursor = 0          // character offset into `ns`
        var index = 0           // index into `markers`
        /// Prose since the last block was closed, held as one run rather than appended block
        /// by block. `render` joins blocks with a blank line, so emitting the two halves of
        /// one sentence as two blocks tore the sentence in half and inserted a paragraph
        /// break where the speaker had said a comma.
        var pending = ""

        func appendProse(_ piece: String) {
            guard !piece.isEmpty else { return }
            // Splicing a marker out of the middle leaves the space in front of it and the
            // space behind it. One of them is enough.
            if pending.hasSuffix(" "), piece.hasPrefix(" ") {
                pending += String(piece.drop(while: { $0 == " " }))
            } else {
                pending += piece
            }
        }

        func emitProse(upTo location: Int) {
            guard location > cursor else { return }
            appendProse(ns.substring(with: NSRange(location: cursor, length: location - cursor)))
        }

        /// Closes the run of prose, if there is one, so a block can follow it.
        func flushProse() {
            let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { blocks.append(.prose(trimmed)) }
            pending = ""
        }

        while index < markers.count {
            let marker = markers[index]
            // A marker that starts before what we have already consumed belongs to a block
            // we have finished with.
            guard marker.range.location >= cursor else {
                index += 1
                continue
            }

            switch marker.kind {
            case .listOpen:
                // Not an envelope at all: the speaker was using the words, not giving an
                // instruction. Nothing is consumed and nothing is removed.
                guard let envelope = listEnvelope(at: index, markers: markers, ns: ns) else {
                    index += 1
                    continue
                }
                guard envelope.items.count >= 2 else {
                    // One item is not a list, but a clause of its own — "Open a list." — is
                    // still an instruction the speaker gave the app rather than a sentence
                    // they wanted typed, and it *was* typed, verbatim, in this user's own
                    // history on 2026-09-19. So the envelope words go and the body stays
                    // exactly where it was, spliced back into the prose around it rather
                    // than broken out into paragraphs of its own.
                    emitProse(upTo: marker.range.location)
                    appendProse(envelope.body)
                    removedMarkers = true
                    cursor = envelope.end
                    index += 1
                    continue
                }
                emitProse(upTo: marker.range.location)
                flushProse()
                blocks.append(.list(items: envelope.items, numbered: envelope.numbered))
                applied.append(.list)
                cursor = envelope.end
                index += 1

            case .quoteOpen:
                guard let close = firstIndex(of: markers, after: index, where: { $0 == .quoteClose }) else {
                    index += 1
                    continue
                }
                let bodyStart = NSMaxRange(marker.range)
                let bodyEnd = markers[close].range.location
                guard bodyEnd > bodyStart else { index += 1; continue }
                let body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                let trimmed = trimItem(body)
                guard !trimmed.isEmpty else { index += 1; continue }
                emitProse(upTo: marker.range.location)
                flushProse()
                blocks.append(.quote(trimmed))
                applied.append(.quote)
                cursor = NSMaxRange(markers[close].range)
                index = close + 1

            case .codeOpen:
                guard let close = firstIndex(of: markers, after: index, where: { $0 == .codeClose }) else {
                    index += 1
                    continue
                }
                let bodyStart = NSMaxRange(marker.range)
                let bodyEnd = markers[close].range.location
                guard bodyEnd > bodyStart else { index += 1; continue }
                let body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                let trimmed = trimItem(body, capitalizing: false)
                guard !trimmed.isEmpty else { index += 1; continue }
                emitProse(upTo: marker.range.location)
                flushProse()
                blocks.append(.code(trimmed))
                applied.append(.code)
                cursor = NSMaxRange(markers[close].range)
                index = close + 1

            case .tableOpen:
                guard let close = firstIndex(of: markers, after: index, where: { $0 == .tableClose }) else {
                    index += 1
                    continue
                }
                let bodyStart = NSMaxRange(marker.range)
                let bodyEnd = markers[close].range.location
                guard bodyEnd > bodyStart else { index += 1; continue }
                let body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                guard let parsed = parseTable(body) else { index += 1; continue }
                emitProse(upTo: marker.range.location)
                flushProse()
                blocks.append(.table(header: parsed.header, rows: parsed.rows))
                applied.append(.table)
                cursor = NSMaxRange(markers[close].range)
                index = close + 1

            case .announcer:
                // Never removed and never rendered: it is an ordinary sentence that happens
                // to say a list is coming. `announcedRun` reads it; the text keeps it.
                index += 1

            case .ordinal, .lastItem, .additional, .trailingLabel:
                guard scope == .all else { index += 1; continue }
                guard let run = implicitRun(markers, from: index), run.first == index else {
                    // The other shape: items labelled after the fact, or announced without
                    // being counted. Tried only where the counting detector declined, so
                    // nothing it handles can change underneath it.
                    if let announced = announcedRun(markers, ns: ns),
                       announced.start >= cursor,
                       marker.range.location >= announced.start {
                        var items = announced.items.map { trimItem(ns.substring(with: $0)) }
                        var trailing: [String] = []
                        if let last = items.last {
                            let peeled = peelingClosingRemarks(last)
                            if !peeled.trailing.isEmpty, !peeled.item.isEmpty {
                                items[items.count - 1] = peeled.item
                                trailing = peeled.trailing
                            }
                        }
                        items = items.filter { !$0.isEmpty }
                        guard items.count >= 2 else { index += 1; continue }
                        emitProse(upTo: announced.start)
                        flushProse()
                        blocks.append(.list(items: items, numbered: announced.numbered))
                        applied.append(.list)
                        if !trailing.isEmpty { pending = trailing.joined(separator: " ") }
                        cursor = announced.end
                        index = announced.lastMarker + 1
                        continue
                    }
                    index += 1
                    continue
                }
                // With no spoken closer the enumeration runs to the end of its paragraph,
                // which is the only boundary the text actually carries.
                let lastMarker = markers[run[run.count - 1]]
                let end = paragraphEnd(ns: ns, after: NSMaxRange(lastMarker.range))
                var items: [String] = []
                for (offset, markerIndex) in run.enumerated() {
                    let start = NSMaxRange(markers[markerIndex].range)
                    let stop = offset + 1 < run.count ? markers[run[offset + 1]].range.location : end
                    guard stop > start else { continue }
                    var item = trimItem(ns.substring(with: NSRange(location: start, length: stop - start)))
                    if offset + 1 < run.count, !markers[run[offset + 1]].isClauseStart {
                        item = trimItem(droppingDanglingTail(item))
                    }
                    if !item.isEmpty { items.append(item) }
                }
                guard items.count >= 3 else { index += 1; continue }
                // "That is it." is the speaker closing the list, not the last thing in it.
                // The run has no spoken closer to stop on, so it swallowed the sign-off
                // into the final item — which read as though the search tab needed doing
                // and then needed being it.
                var signOff: [String] = []
                if let last = items.last {
                    let peeled = peelingClosingRemarks(last)
                    if !peeled.trailing.isEmpty, !peeled.item.isEmpty {
                        signOff = peeled.trailing
                        items[items.count - 1] = peeled.item
                    }
                }
                emitProse(upTo: markers[run[0]].range.location)
                flushProse()
                blocks.append(.list(items: items, numbered: true))
                applied.append(.list)
                if !signOff.isEmpty { pending = signOff.joined(separator: " ") }
                cursor = end
                index = run[run.count - 1] + 1

            case .listClose, .quoteClose, .codeClose, .tableClose:
                // An orphan closer is a word the speaker said. Leave it alone.
                index += 1
            }
        }

        emitProse(upTo: ns.length)
        flushProse()
        // Nothing rendered and nothing removed means this pass has no opinion about the
        // text. Returning the original rather than a rebuilt copy is what guarantees that:
        // a rebuild that changes nothing still re-joins the pieces, and re-joining is how
        // the sentence got broken in two.
        guard !applied.isEmpty || removedMarkers else { return (text, []) }
        return (render(blocks, target: target), applied)
    }

    static func firstIndex(
        of markers: [Marker],
        after index: Int,
        where predicate: (Kindly) -> Bool
    ) -> Int? {
        guard index + 1 < markers.count else { return nil }
        for candidate in (index + 1)..<markers.count where predicate(markers[candidate].kind) {
            return candidate
        }
        return nil
    }

    /// Where the paragraph containing `location` ends: the next blank line, or the end.
    static func paragraphEnd(ns: NSString, after location: Int) -> Int {
        let rest = NSRange(location: location, length: ns.length - location)
        let breakRange = ns.range(of: "\n\n", options: [], range: rest)
        return breakRange.location == NSNotFound ? ns.length : breakRange.location
    }

    /// Items inside an explicit list envelope: split on the ordinals the speaker used, or on
    /// sentence ends when they used none.
    static func listItems(
        in body: String,
        offset: Int,
        markers: [Marker],
        ns: NSString
    ) -> [String] {
        let ordinals = markers.filter { isEnumerator($0.kind) }
        guard ordinals.isEmpty else {
            var items: [String] = []
            let bodyEnd = offset + (body as NSString).length
            for (index, marker) in ordinals.enumerated() {
                let start = NSMaxRange(marker.range)
                let stop = index + 1 < ordinals.count ? ordinals[index + 1].range.location : bodyEnd
                guard stop > start else { continue }
                let item = trimItem(ns.substring(with: NSRange(location: start, length: stop - start)))
                if !item.isEmpty { items.append(item) }
            }
            return items
        }
        return sentences(in: body).map { trimItem($0) }.filter { !$0.isEmpty }
    }

    /// Sentence split that keeps the terminator with its sentence.
    ///
    /// A terminator only ends a sentence when whitespace or the end of the text follows it.
    /// Splitting on every full stop cut "ada@example.com" and "3.5" in half, which did not
    /// matter while this only fed the table parser and matters a great deal now that the
    /// numbers it produces are the numbers a model is asked to lay out.
    static func sentences(in text: String) -> [String] {
        var result: [String] = []
        var current = ""

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result.append(trimmed) }
            current = ""
        }

        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            current.append(character)
            if character == "\n" {
                flush()
            } else if ".!?".contains(character) {
                // Swallow a run of terminators and the closing punctuation that rides with
                // them — "really?!" and `he said "no."` are each one sentence.
                var next = index + 1
                while next < characters.count, ".!?\"\u{201D}'\u{2019})".contains(characters[next]) {
                    current.append(characters[next])
                    next += 1
                }
                index = next - 1
                if next >= characters.count || characters[next].isWhitespace { flush() }
            }
            index += 1
        }
        flush()
        return result
    }

    /// - Parameter capitalizing: false for a code block. A command is not a sentence, and
    ///   "npm run dev" capitalised is a command that no longer runs — which is the whole
    ///   reason the speaker fenced it.
    static func trimItem(_ text: String, capitalizing: Bool = true) -> String {
        var trimmed = text.trimmingCharacters(in: itemEdges)
        guard capitalizing, let first = trimmed.first else { return trimmed }
        // The speaker's item, capitalised the way a line of a list is. Left alone when the
        // second character is already upper case — "iPhone", "npm" in prose.
        if first.isLowercase, trimmed.dropFirst().prefix(1).first?.isUppercase != true {
            trimmed = first.uppercased() + trimmed.dropFirst()
        }
        return trimmed
    }

    /// A spoken table: a header line, then one line per row.
    ///
    /// Accepts "columns name, role and email" (or "headers …") for the header, and "row one:
    /// Ada, engineer, ada@example.com" for each row. A body with no recognisable rows is not
    /// a table and is left as prose, because an unrecognised table rendered as one column is
    /// worse than the sentence it replaced.
    static func parseTable(_ body: String) -> (header: [String], rows: [[String]])? {
        var header: [String] = []
        var rows: [[String]] = []

        for line in sentences(in: body) {
            // Matched against the line itself, case-insensitively, rather than against a
            // lowercased copy: lowercasing is not always length-preserving, so an index taken
            // from the copy is not an index into the original.
            if header.isEmpty,
               let match = line.range(of: #"^\s*(?:with\s+)?(?:columns?|headers?|fields?)\b[\s:,-]*"#,
                                      options: [.regularExpression, .caseInsensitive]) {
                header = cells(in: String(line[match.upperBound...])).map { column in
                    guard let first = column.first, first.isLowercase else { return column }
                    return first.uppercased() + column.dropFirst()
                }
                continue
            }
            if let match = line.range(of: #"^\s*(?:and\s+)?rows?\s*(?:one|two|three|four|five|six|seven|eight|nine|ten|\d+)?\b[\s:,-]*"#,
                                      options: [.regularExpression, .caseInsensitive]) {
                let cellList = cells(in: String(line[match.upperBound...]))
                if !cellList.isEmpty { rows.append(cellList) }
                continue
            }
            // Anything else inside a table envelope is a row too, as long as it separates.
            let cellList = cells(in: line)
            if cellList.count >= 2 { rows.append(cellList) }
        }

        guard !rows.isEmpty else { return nil }
        return (header, rows)
    }

    /// Cells of one spoken row: comma separated, with a final "and" treated as a comma.
    ///
    /// The last cell carries the sentence's full stop — the row was a sentence a moment ago
    /// — and a table whose right-hand column all ends in a period reads as a mistake.
    static func cells(in line: String) -> [String] {
        let normalised = line.replacingOccurrences(
            of: #",?\s+and\s+"#,
            with: ", ",
            options: [.regularExpression, .caseInsensitive]
        )
        var result = normalised
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: itemEdges) }
            .filter { !$0.isEmpty }
        if let last = result.last, last.hasSuffix(".") {
            result[result.count - 1] = String(last.dropLast())
        }
        return result
    }

    /// One list, in the syntax `target` renders. `StructurePlan` calls this rather than
    /// carrying its own copy of the rules, so a model-planned list and a rule-detected one
    /// cannot come out looking like they were made by two different apps.
    static func renderedList(_ items: [String], numbered: Bool, target: OutputProfile) -> String {
        renderList(items, numbered: numbered, target: target)
    }

    static func renderedQuote(_ body: String, target: OutputProfile) -> String {
        renderQuote(body, target: target)
    }

    static func renderedCode(_ body: String, target: OutputProfile) -> String {
        renderCode(body, target: target)
    }

    /// One item's text, trimmed and capitalised the way a line of a list is.
    static func itemText(_ text: String, capitalizing: Bool = true) -> String {
        trimItem(text, capitalizing: capitalizing)
    }

    /// The sentence split this file uses. Shared so the numbers a model is shown and the
    /// numbers a plan is rendered from are the same numbers.
    static func sentenceSplit(_ text: String) -> [String] {
        sentences(in: text)
    }

    /// Whether this sentence *announces* an item — it opens with something a speaker says
    /// to start one.
    ///
    /// This is the corroboration a model-proposed list has to earn, and it is here because
    /// of what Apple's on-device model actually did on 2026-09-20 when it was asked to lay
    /// out four sentences of ordinary prose: it answered that sentences two and three were
    /// list items. Nothing in the passage enumerated anything. A model asked "where is the
    /// list" is disposed to find one, so the question it is trusted on is narrowed to the
    /// one it is genuinely better at — where an item *ends* — while whether an item was
    /// announced at all stays a matter of what the speaker said.
    static func opensAnItem(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(
            of: itemOpener,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    /// Whether this sentence *closes* an item: a label said after the thing it names.
    ///
    /// The other half of the corroboration a model-proposed list has to earn. An item that
    /// begins with nothing at all is still corroborated when the sentence before it said
    /// "That's the first thing." — the speaker enumerated, they simply did it backwards.
    static func closesAnItem(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return scan(trimmed).contains { isTrailingLabel($0.kind) }
    }

    /// Whether this sentence promises a list: "there's one thing first", "a few things",
    /// "here's a list", "I have three points".
    static func announcesAList(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return scan(trimmed).contains { isAnnouncer($0.kind) }
    }

    static func render(_ blocks: [Block], target: OutputProfile) -> String {
        var pieces: [String] = []
        for block in blocks {
            switch block {
            case .prose(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { pieces.append(trimmed) }
            case .list(let items, let numbered):
                pieces.append(renderList(items, numbered: numbered, target: target))
            case .quote(let body):
                pieces.append(renderQuote(body, target: target))
            case .code(let body):
                pieces.append(renderCode(body, target: target))
            case .table(let header, let rows):
                pieces.append(renderTable(header: header, rows: rows, target: target))
            }
        }
        return pieces.joined(separator: "\n\n")
    }

    /// Markdown when the app draws it, and a plain-text list when it does not.
    ///
    /// The second half is the part that was missing: an app with no line in `formatting.txt`
    /// used to get nothing at all, so a spoken list dictated into Messages or a terminal came
    /// out as prose. "1. item" and "• item" are characters, not marks — they read correctly
    /// in every app there is.
    static func renderList(_ items: [String], numbered: Bool, target: OutputProfile) -> String {
        let useNumbers: Bool
        if numbered {
            useNumbers = true
        } else {
            useNumbers = !target.capabilities.contains(.bullets) && target.capabilities.contains(.numbered)
        }
        if useNumbers {
            // Identical characters whether or not the app renders Markdown — "1." and a
            // newline are not marks — so there is nothing to branch on here.
            return items.enumerated()
                .map { "\($0.offset + 1). \($0.element)" }
                .joined(separator: "\n")
        }
        let marker = target.capabilities.contains(.bullets) ? "- " : "\u{2022} "
        return items.map { marker + $0 }.joined(separator: "\n")
    }

    static func renderQuote(_ body: String, target: OutputProfile) -> String {
        guard target.capabilities.contains(.markdown) else {
            let stripped = body.trimmingCharacters(in: CharacterSet(charactersIn: "\"\u{201C}\u{201D}"))
            return "\u{201C}\(stripped)\u{201D}"
        }
        return body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
    }

    static func renderCode(_ body: String, target: OutputProfile) -> String {
        guard target.capabilities.contains(.code) else {
            // No fence: a literal ``` in an app that shows it is worse than the line alone,
            // and the line on its own paragraph is already legible as code.
            return body
        }
        return "```\n\(body)\n```"
    }

    static func renderTable(
        header: [String],
        rows: [[String]],
        target: OutputProfile
    ) -> String {
        guard target.capabilities.contains(.tables) else {
            // One readable line per row. Labelled from the header where there is one, so the
            // information in the columns is not lost with the grid.
            return rows.map { row in
                guard !header.isEmpty else { return row.joined(separator: " \u{2014} ") }
                return row.enumerated().map { index, cell in
                    index < header.count ? "\(header[index]): \(cell)" : cell
                }.joined(separator: ", ")
            }.joined(separator: "\n")
        }
        let width = max(header.count, rows.map(\.count).max() ?? 0)
        let columns = header.isEmpty
            ? (1...max(1, width)).map { "Column \($0)" }
            : header
        func line(_ cells: [String]) -> String {
            let padded = (0..<width).map { $0 < cells.count ? cells[$0] : "" }
            return "| " + padded.joined(separator: " | ") + " |"
        }
        var lines = [line(columns)]
        lines.append("| " + Array(repeating: "---", count: max(1, width)).joined(separator: " | ") + " |")
        lines += rows.map(line)
        return lines.joined(separator: "\n")
    }
}
