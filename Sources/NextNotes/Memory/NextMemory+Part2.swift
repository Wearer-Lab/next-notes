import Foundation
import Observation
import NextNotesDictionary

extension NextMemory {
    /// Replaces the one fact containing `match`. The old entry is kept under `supersedes`
    /// rather than left beside the new one: a stale preference next to its replacement
    /// keeps getting followed.
    @discardableResult
    func update(
        match: String, text raw: String, source: MemoryEntry.Source, sessionID: UUID? = nil,
        origin: MemoryProvenance.TrustedSource? = nil, sourceLabel: String? = nil,
        lineage: MemoryLineage? = nil
    ) throws -> WriteOutcome {
        if !source.isPersonsOwnWrite, !isEnabled { throw MemoryWriteError.disabled }
        let old = try uniqueEntry(matching: match)
        let text = try Self.validated(raw)
        if Self.normalize(text) == Self.normalize(old.text) {
            return WriteOutcome(entry: old, replaced: nil, wasDuplicate: true)
        }
        let used = used(old.kind) - old.text.count
        guard used + text.count <= old.kind.budget else {
            throw MemoryWriteError.overBudget(kind: old.kind, used: used + old.text.count,
                                              adding: text.count - old.text.count,
                                              current: unflaggedEntries(of: old.kind))
        }
        let date = now()
        var correctionLineage = lineage
        if let last = correctionLineage?.records.indices.last,
           correctionLineage?.records[last].entryID == nil {
            correctionLineage?.records[last].entryID = old.id
        }
        let replacement = MemoryEntry(kind: old.kind, text: text, source: source, sessionID: sessionID,
                                      createdAt: date, supersedes: old.id,
                                      origin: origin, sourceLabel: sourceLabel,
                                      confidence: origin?.confidence, lineage: correctionLineage)
        try commit { state in
            state.entries.removeAll { $0.id == old.id }
            state.entries.append(replacement)
            state.superseded.append(old)
        }
        return WriteOutcome(entry: replacement, replaced: old, wasDuplicate: false)
    }

    /// The one fact containing `match`, for a tool to check before it changes it.
    func entry(matching match: String) throws -> MemoryEntry {
        try uniqueEntry(matching: match)
    }

    /// `memory.forget`: the one fact containing `match`, with every earlier version of it.
    /// The frozen snapshot only loses that fact, so this session's other saves stay out of
    /// the prompt until the next session.
    @discardableResult
    func forget(match: String) throws -> MemoryEntry {
        let entry = try uniqueEntry(matching: match)
        try forget(id: entry.id, refreezeSnapshot: false)
        return entry
    }

    /// Settings' Forget button. Removes the entry and the chain of entries it superseded,
    /// so a forgotten fact cannot come back through undo.
    func forget(id: UUID) throws {
        try forget(id: id, refreezeSnapshot: true)
    }

    func forget(id: UUID, refreezeSnapshot: Bool) throws {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        var chain: Set<UUID> = [entry.id]
        var cursor = entry.supersedes
        while let previous = cursor, let found = superseded.first(where: { $0.id == previous }) {
            chain.insert(found.id)
            cursor = found.supersedes
        }
        let texts = (entries + superseded).filter { chain.contains($0.id) }.map(\.text)
        try commit { state in
            state.entries.removeAll { chain.contains($0.id) }
            state.superseded.removeAll { chain.contains($0.id) }
        }
        flagged[id] = nil
        if refreezeSnapshot {
            freezeSnapshot()
        } else {
            snapshotCache.drop(texts)
        }
    }

    /// Settings' *Forget everything*: every core entry, its history, and the activity index
    /// (which rebuilds itself from app state) — and every indexed Agent conversation.
    func forgetEverything() throws {
        try commit { state in
            state.entries = []
            state.superseded = []
            state.items = []
        }
        flagged = [:]
        freezeSnapshot()
        onForgetEverything?()
    }

    /// Edit in place from Settings. The same guards as any other write apply, and the entry
    /// becomes the user's own: "You said" no longer describes words they rewrote.
    func edit(id: UUID, text raw: String) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let old = entries[index]
        let text = try Self.validated(raw)
        guard text != old.text else { return }
        let key = Self.normalize(text)
        if entries.contains(where: { $0.id != id && $0.kind == old.kind && Self.normalize($0.text) == key }) {
            throw MemoryWriteError.blocked("that fact is already remembered.")
        }
        let used = used(old.kind) - old.text.count
        guard used + text.count <= old.kind.budget else {
            throw MemoryWriteError.overBudget(kind: old.kind, used: used + old.text.count,
                                              adding: text.count - old.text.count,
                                              current: unflaggedEntries(of: old.kind))
        }
        let date = now()
        try commit { state in
            guard let position = state.entries.firstIndex(where: { $0.id == id }) else { return }
            state.entries[position].text = text
            state.entries[position].source = .manual
            state.entries[position].updatedAt = date
        }
        flagged[id] = nil
        freezeSnapshot()
    }

    /// Puts back the entry an update replaced, and drops the replacement.
    func undoSupersede(id: UUID) throws {
        guard let entry = entries.first(where: { $0.id == id }),
              let previousID = entry.supersedes,
              let previous = superseded.first(where: { $0.id == previousID }) else { return }
        let used = used(entry.kind) - entry.text.count
        guard used + previous.text.count <= entry.kind.budget else {
            throw MemoryWriteError.overBudget(kind: entry.kind, used: used + entry.text.count,
                                              adding: previous.text.count - entry.text.count,
                                              current: unflaggedEntries(of: entry.kind))
        }
        try commit { state in
            state.entries.removeAll { $0.id == id }
            state.superseded.removeAll { $0.id == previousID }
            state.entries.append(previous)
        }
        freezeSnapshot()
    }

    func markListViewed() {
        let date = now()
        let previous = listViewedAt
        listViewedAt = date
        do { try persist() } catch { listViewedAt = previous }
    }

    /// Core memory is read once per session and not rebuilt mid-session, so the cached
    /// prompt prefix survives. A save made during the session is already in the
    /// conversation. Called on launch, on *Clear conversation*, and after a user's own
    /// Forget or edit in Settings — a forgotten fact must leave the prompt immediately.
    func beginSession() {
        freezeSnapshot()
    }

    func freezeSnapshot() {
        let usable = entries.filter { flagged[$0.id] == nil }
            .sorted { $0.createdAt > $1.createdAt }
        snapshotCache.freeze(
            profile: usable.filter { $0.kind == .profile }.map(\.text),
            notes: usable.filter { $0.kind == .note }.map(\.text)
        )
    }

    func markdownExport() -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        var lines = ["# Next Notes memories", "", "Exported \(formatter.string(from: now())).", ""]
        for kind in MemoryEntry.Kind.allCases {
            lines.append("## \(kind.displayName) (\(used(kind)) / \(kind.budget) characters)")
            lines.append("")
            let rows = entries(of: kind)
            if rows.isEmpty { lines.append("_None._") }
            for entry in rows {
                lines.append("- \(entry.text) — \(entry.whereFrom)")
            }
            lines.append("")
        }
        lines.append("## Activity (\(items.count))")
        lines.append("")
        for item in items.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            lines.append("- \(item.kind.rawValue): \(item.value)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes the facts the person ticked in the review step, under one batch id.
    ///
    /// Every write goes through `remember`, so the injection scan, the declarative rule, the
    /// length cap and the budget all still apply — imported text is untrusted no matter how
    /// carefully the review sheet screened it first. A fact that cannot be written does not
    /// stop the rest: the receipt names it instead.
    @discardableResult
    func applyImport(
        _ facts: [(kind: MemoryEntry.Kind, text: String)], from origin: String,
        batchID: UUID = UUID()
    ) -> ImportReceipt {
        var receipt = ImportReceipt(batchID: batchID)
        for fact in facts {
            do {
                let outcome = try remember(kind: fact.kind, text: fact.text, source: .imported,
                                           importedFrom: origin, importBatchID: batchID)
                if outcome.wasDuplicate {
                    receipt.alreadyKnown.append(outcome.entry.text)
                } else {
                    receipt.saved.append(outcome.entry)
                }
            } catch {
                receipt.notSaved.append((fact.text, error.localizedDescription))
            }
        }
        if !receipt.saved.isEmpty { freezeSnapshot() }
        return receipt
    }

    /// Takes back one whole import. The batch is the unit because that is what the person
    /// did: they imported a file, not twenty separate facts.
    /// - Returns: how many entries were removed.
    @discardableResult
    func undoImport(batchID: UUID) -> Int {
        let ids = entries.filter { $0.importBatchID == batchID }.map(\.id)
        for id in ids { try? forget(id: id, refreezeSnapshot: false) }
        freezeSnapshot()
        return ids.count
    }

    /// Whether an import batch is still there to be undone.
    func importBatchCount(_ batchID: UUID) -> Int {
        entries.filter { $0.importBatchID == batchID }.count
    }

    /// Restores the memory half of one of our own packages.
    ///
    /// `replace` keeps the file's ids and dates, so the same package restored on two Macs
    /// gives the same list — that is what makes the round trip lossless rather than merely
    /// equivalent. `merge` leaves what is here and adds the rest through `applyImport`, so
    /// the added facts carry the ordinary guards and one undoable batch id.
    @discardableResult
    func restore(_ package: MemoryPackage, mode: RestoreMode, batchID: UUID = UUID()) throws -> ImportReceipt {
        switch mode {
        case .merge:
            let facts: [(kind: MemoryEntry.Kind, text: String)] = package.memories.compactMap { row in
                guard let kind = MemoryEntry.Kind(rawValue: row.kind) else { return nil }
                return (kind, row.text)
            }
            var receipt = applyImport(facts, from: package.assistant.name, batchID: batchID)
            // Labels are derived data, so a merge tops them up rather than replacing them.
            var changed = false
            for label in package.activity {
                guard let item = label.item else { continue }
                changed = upsert(kind: item.kind, key: item.key, value: item.value,
                                 source: item.source) || changed
            }
            if changed { try? persist() }
            if receipt.saved.isEmpty, receipt.notSaved.isEmpty, receipt.alreadyKnown.isEmpty {
                receipt.notSaved.append(("", "There were no memories in that file."))
            }
            return receipt
        case .replace:
            let screened = Self.screenedForRestore(package.memories)
            let labels = package.activity.compactMap(\.item)
            let restored = screened.entries
            try commit { state in
                state.entries = restored
                state.superseded = []
                state.items = Array(labels.suffix(Self.maxItems))
            }
            flagged = screened.flagged
            freezeSnapshot()
            var receipt = ImportReceipt(batchID: batchID, saved: restored)
            receipt.notSaved = screened.refused
            if screened.unplaceable > 0 {
                receipt.notSaved.append(("", "\(screened.unplaceable) memories were written by a "
                                         + "newer version of Next Notes and were left out."))
            }
            return receipt
        }
    }

    /// Screens the rows of a package the way `validated` screens a written sentence.
    ///
    /// A replace writes rows straight into `entries`, which is where `freezeSnapshot` reads
    /// the prompt prefix from — so without this a `memory.json` carrying our format string
    /// would be a way to put text of any length, in any voice, into the Agent's system
    /// prompt. Every rule `validated` enforces applies here too.
    ///
    /// The one difference is what happens to a row the injection scan catches. A written
    /// sentence is refused; a restored one is *kept and flagged*, because a package is the
    /// person's own data and `packageMemories` deliberately carries their flagged memories
    /// out so a round trip does not quietly lose them. A flagged row is listed in Settings
    /// and never reaches the prompt, so keeping it costs nothing — and the declarative rule,
    /// which exists to keep instructions out of the prompt, is therefore asked only of the
    /// rows that will actually get there.
    static func screenedForRestore(_ rows: [MemoryPackage.Memory]) -> RestoreScreening {
        var screening = RestoreScreening()
        var used: [MemoryEntry.Kind: Int] = [:]
        for row in rows {
            guard var entry = row.entry else {
                screening.unplaceable += 1
                continue
            }
            let text = collapsedWhitespace(entry.text)
            let finding = MemoryGuard.scan(text)
            func refuse(_ reason: String) {
                screening.refused.append((MemoryImportPlanner.preview(row.text), reason))
            }
            guard !text.isEmpty else {
                refuse("There was nothing in it.")
                continue
            }
            guard text.count <= maxEntryLength else {
                refuse("It's longer than one memory can be.")
                continue
            }
            if finding == nil, !MemoryGuard.isDeclarative(text) {
                refuse("It tells the assistant what to do instead of saying something about you.")
                continue
            }
            let running = used[entry.kind, default: 0]
            guard running + text.count <= entry.kind.budget else {
                refuse("“\(entry.kind.displayName)” was already full.")
                continue
            }
            used[entry.kind] = running + text.count
            entry.text = text
            screening.entries.append(entry)
            if let finding { screening.flagged[entry.id] = finding.reason }
        }
        return screening
    }

    /// What an error may show the model: a flagged entry is listed in Settings, never injected.
    func unflaggedEntries(of kind: MemoryEntry.Kind? = nil) -> [MemoryEntry] {
        (kind.map(entries(of:)) ?? entries).filter { flagged[$0.id] == nil }
    }

    func uniqueEntry(matching raw: String) throws -> MemoryEntry {
        let match = Self.normalize(raw)
        guard !match.isEmpty else { throw MemoryWriteError.noMatch(match: raw, current: unflaggedEntries()) }
        let found = entries.filter { Self.normalize($0.text).contains(match) }
        if found.count == 1 { return found[0] }
        if found.isEmpty { throw MemoryWriteError.noMatch(match: raw, current: unflaggedEntries()) }
        if let exact = found.first(where: { Self.normalize($0.text) == match }) { return exact }
        throw MemoryWriteError.ambiguous(match: raw, candidates: found.filter { flagged[$0.id] == nil })
    }

    /// Newlines and runs of spaces collapse to single spaces, so nothing hides on a second
    /// line and a stray newline is not mistaken for an invisible character.
    nonisolated static func collapsedWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .joined(separator: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One sentence, guarded. Newlines collapse to spaces before the scan so nothing hides
    /// on a second line; everything else invisible is refused, not stripped.
    nonisolated static func validated(_ raw: String) throws -> String {
        let collapsed = collapsedWhitespace(raw)
        guard !collapsed.isEmpty else { throw MemoryWriteError.empty }
        if let finding = MemoryGuard.scan(collapsed) {
            throw MemoryWriteError.blocked(finding.reason)
        }
        guard collapsed.count <= maxEntryLength else { throw MemoryWriteError.tooLong(limit: maxEntryLength) }
        guard MemoryGuard.isDeclarative(collapsed) else { throw MemoryWriteError.notDeclarative }
        guard let last = collapsed.last, ".!?".contains(last) else { return collapsed + "." }
        return collapsed
    }

    /// Applies a change and writes it. A failed write (full disk, read-only volume) restores
    /// the previous state and throws, so memory in the app never disagrees with the file.
    func commit(_ change: (inout State) -> Void) throws {
        let previous = State(entries: entries, superseded: superseded, items: items)
        var next = previous
        change(&next)
        entries = next.entries
        superseded = next.superseded
        items = next.items
        do {
            try persist()
        } catch {
            entries = previous.entries
            superseded = previous.superseded
            items = previous.items
            throw MemoryWriteError.storage(error.localizedDescription)
        }
    }

    func upsert(kind: NextMemoryKind, key: String, value: String, source: String) -> Bool {
        let cleanKey = String(key
            .split(whereSeparator: { $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(Self.maxValueLength)
        )
        let cleanValue = String(value
            .split(whereSeparator: { $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(Self.maxValueLength)
        )
        guard !cleanKey.isEmpty, !cleanValue.isEmpty else { return false }
        let normalizedKey = Self.normalize(cleanKey)
        guard !normalizedKey.isEmpty else { return false }
        if let index = items.firstIndex(where: { $0.kind == kind && Self.normalize($0.key) == normalizedKey }) {
            let old = items[index]
            guard old.value != cleanValue || old.source != source else { return false }
            items[index].value = cleanValue
            items[index].source = source
            items[index].updatedAt = now()
            items[index].useCount = old.useCount + 1
            return old.value != cleanValue || old.source != source
        }
        items.append(NextMemoryItem(
            kind: kind,
            key: cleanKey,
            value: cleanValue,
            source: source,
            updatedAt: now(),
            useCount: 1
        ))
        if items.count > Self.maxItems {
            items.sort { $0.updatedAt > $1.updatedAt }
            items = Array(items.prefix(Self.maxItems))
        }
        return true
    }

    func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = header["version"] as? Int, version != 2 && version != 3 {
            unsupportedStorageVersion = true
            Log.agent.error("next-memory.json has an unsupported version; retained without writes")
            return
        }
        if let stored = try? decoder.decode(StoredFile.self, from: data) {
            entries = stored.entries
            superseded = stored.superseded
            items = Array(stored.activity.prefix(Self.maxItems))
            listViewedAt = stored.listViewedAt
            if stored.version == 2 {
                // Existing descriptors were never recorded: nil remains unknown.
                do {
                    try persist()
                    Log.agent.info("next-memory.json migrated from version 2 to 3")
                } catch {
                    Log.agent.error("next-memory.json migration not written: \(error.localizedDescription, privacy: .public)")
                }
            }
        } else if let legacy = try? decoder.decode([NextMemoryItem].self, from: data) {
            // Migration: keep every existing activity item, start core memory empty.
            items = Array(legacy.prefix(Self.maxItems))
            do {
                try persist()
                Log.agent.info("next-memory.json migrated to version 3 with \(legacy.count) activity items")
            } catch {
                Log.agent.error("next-memory.json migration not written: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            // Unreadable: set it aside rather than overwrite it on the next write.
            let aside = fileURL.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(now().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            Log.agent.error("next-memory.json could not be read; moved aside")
        }
        // The scan runs on load as well as on write: a file edited outside the app, or an
        // entry written before a pattern existed, is listed but never injected.
        flagged = [:]
        for entry in entries {
            if let finding = MemoryGuard.scan(entry.text) { flagged[entry.id] = finding.reason }
        }
    }

    func persist() throws {
        guard !unsupportedStorageVersion else {
            throw MemoryWriteError.storage("This memory file needs a newer version of Next Notes.")
        }
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let stored = StoredFile(version: 3, entries: entries, superseded: superseded, activity: items,
                                listViewedAt: listViewedAt)
        let data = try encoder.encode(stored)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    nonisolated static func normalize(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// `meeting:<uuid>` → the id, for the M1-a `.auto` filter in `matches`.
    nonisolated static func meetingID(from source: String) -> UUID? {
        guard source.hasPrefix("meeting:") else { return nil }
        return UUID(uuidString: String(source.dropFirst("meeting:".count)))
    }
}
