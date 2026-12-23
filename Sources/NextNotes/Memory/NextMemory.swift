import Foundation
import Observation
import NextNotesDictionary

/// The small, local memory the Agent keeps about the person using it.
///
/// Two tiers live in one replaceable JSON file, `next-memory.json`:
///
/// - **Core memory** — `MemoryEntry` rows of kind `profile` (facts about the user) and
///   `note` (what the Agent has learned about working here). Small, character-budgeted,
///   declarative, and injected into prompts as a snapshot frozen per session.
/// - **Activity items** — names and labels Next Notes already knows (meeting attendees and
///   titles, dictionary vocabulary, project roots, tool preferences), matched per request.
///   Never transcript bodies or mail contents. They are derived and rebuild themselves.
///
/// A corrupted file can be discarded without affecting meetings or dictation history.
enum NextMemoryKind: String, Codable, CaseIterable, Sendable {
    case person
    case project
    case vocabulary
    case meeting
    case commitment
    case file
    case toolPreference
    case recurringAction
}

struct NextMemoryItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { "\(kind.rawValue):\(key)" }
    let kind: NextMemoryKind
    let key: String
    var value: String
    var source: String
    var updatedAt: Date
    var useCount: Int
}

/// One core-memory fact. Activity items keep their own `NextMemoryItem` record: they are
/// keyed labels that rebuild from app state, not sentences someone said.
struct MemoryEntry: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        /// Facts about the user. "The user prefers answers under two sentences."
        case profile
        /// What the Agent has learned about working here.
        case note

        var displayName: String {
            switch self {
            case .profile: "About you"
            case .note: "Notes"
            }
        }

        /// Characters, not tokens, so a budget does not change with the model.
        ///
        /// This is the size of the *store*, not of the prompt. What actually reaches a model
        /// is bounded again, per path, by `AgentPromptPath.budget.memoryLimit` through
        /// `MemorySnapshotCache.render`, which fits whole entries newest-first. Raised from
        /// 1,200 / 2,000 once memory started learning from dictations and meetings as well
        /// as conversations: at the old size a real profile filled up in a week and every
        /// later fact was refused.
        var budget: Int {
            switch self {
            case .profile: 2_400
            case .note: 4_000
            }
        }
    }

    enum Source: String, Codable, CaseIterable, Sendable {
        /// Saved during a conversation from something the user said.
        case userSaid
        /// Saved by the background memory review reading what the user said.
        case review
        /// Promoted from app activity.
        case activity
        /// Typed in Settings.
        case manual
        /// Brought in from a file or from another assistant, after the person reviewed it.
        /// `MemoryEntry.importedFrom` names which one.
        case imported

        var displayName: String {
            switch self {
            case .userSaid: "You said"
            case .review: "Learned"
            case .activity: "From activity"
            case .manual: "Added by you"
            case .imported: "Imported"
            }
        }

        /// Whether the person made this write themselves rather than the Agent making it.
        /// Those two are the writes that still happen while *Remember what I tell the
        /// Agent* is off: the switch is a promise about what the Agent saves on its own,
        /// not a lock on the person's own list.
        var isPersonsOwnWrite: Bool {
            switch self {
            case .manual, .imported: true
            case .userSaid, .review, .activity: false
            }
        }
    }

    let id: UUID
    var kind: Kind
    /// One declarative sentence.
    var text: String
    var source: Source
    /// The conversation it came from.
    var sessionID: UUID?
    var createdAt: Date
    var updatedAt: Date
    /// The entry this replaced, kept in `NextMemory.superseded` for undo and Forget.
    var supersedes: UUID?
    /// Where an imported fact came from — "Grok", "a file", "ChatGPT". Shown beside it in
    /// the list so nobody has to wonder later where a sentence came from.
    ///
    /// Optional so a `next-memory.json` written before this field existed still loads.
    var importedFrom: String?
    /// The one import this entry arrived in, so the whole batch can be undone together.
    var importBatchID: UUID?
    /// Which of the user's own channels the words came from. Optional so a `next-memory.json`
    /// written before memory learned from anything but conversations still decodes.
    var origin: MemoryProvenance.TrustedSource?
    /// "your dictation on 19 Sep", "your call with Mathieu" — the rest of the plain-words
    /// phrase the Memories list shows beside the fact.
    var sourceLabel: String?
    /// 0…1. How sure the Agent is, by channel: what you told it outranks what the life map
    /// inferred. Shown as words, never as a number.
    var confidence: Double?
    /// Historical descriptors, not a persisted live provenance/permission gate.
    /// Nil means this older or manual row has no recorded provenance.
    var lineage: MemoryLineage?

    enum CodingKeys: String, CodingKey {
        case id, kind, text, source, sessionID, createdAt, updatedAt, supersedes
        case importedFrom, importBatchID, origin, sourceLabel, confidence, lineage
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Defaults are additive only: damaged required identity/content is never invented.
        func required<T: Decodable>(_ type: T.Type, _ key: CodingKeys) throws -> T {
            guard let value = try values.decodeIfPresent(type, forKey: key) else {
                throw DecodingError.keyNotFound(key, .init(codingPath: values.codingPath,
                                                          debugDescription: "Missing required memory field"))
            }
            return value
        }
        id = try required(UUID.self, .id)
        kind = try required(Kind.self, .kind)
        text = try required(String.self, .text)
        source = try required(Source.self, .source)
        sessionID = try values.decodeIfPresent(UUID.self, forKey: .sessionID)
        createdAt = try required(Date.self, .createdAt)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        supersedes = try values.decodeIfPresent(UUID.self, forKey: .supersedes)
        importedFrom = try values.decodeIfPresent(String.self, forKey: .importedFrom)
        importBatchID = try values.decodeIfPresent(UUID.self, forKey: .importBatchID)
        origin = try values.decodeIfPresent(MemoryProvenance.TrustedSource.self, forKey: .origin)
        sourceLabel = try values.decodeIfPresent(String.self, forKey: .sourceLabel)
        confidence = try values.decodeIfPresent(Double.self, forKey: .confidence)
        lineage = try values.decodeIfPresent(MemoryLineage.self, forKey: .lineage)
    }

    init(
        id: UUID = UUID(), kind: Kind, text: String, source: Source, sessionID: UUID? = nil,
        createdAt: Date, updatedAt: Date? = nil, supersedes: UUID? = nil,
        importedFrom: String? = nil, importBatchID: UUID? = nil,
        origin: MemoryProvenance.TrustedSource? = nil, sourceLabel: String? = nil,
        confidence: Double? = nil, lineage: MemoryLineage? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.source = source
        self.sessionID = sessionID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.supersedes = supersedes
        self.importedFrom = importedFrom
        self.importBatchID = importBatchID
        self.origin = origin
        self.sourceLabel = sourceLabel
        self.confidence = confidence
        self.lineage = lineage
    }

    /// Where this fact came from, in the words a non-technical person would use:
    /// "You told me, 20 Sep", "From your dictation on 19 Sep", "From your call with Mathieu".
    var whereFrom: String {
        if let label = importLabel { return label }
        let day = createdAt.formatted(.dateTime.day().month(.abbreviated))
        guard let origin else {
            // Written before origins existed, or typed in Settings.
            return source == .manual ? "Added by you, \(day)" : "\(source.displayName), \(day)"
        }
        if let sourceLabel, !sourceLabel.isEmpty {
            return "\(origin.displayName) \(sourceLabel)"
        }
        return "\(origin.displayName), \(day)"
    }

    /// "Imported from Grok, 19 Sep 2026", or nil when it was not imported.
    var importLabel: String? {
        guard let importedFrom else { return nil }
        return "Imported from \(importedFrom), "
            + createdAt.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

/// Why a core-memory write did not happen. The message is what the model and Settings see.
/// Overflow and match errors carry the current entries, so the model can merge or replace
/// in the same turn instead of the store silently dropping the oldest fact.
enum MemoryWriteError: Error, LocalizedError, Equatable {
    case disabled
    case empty
    case tooLong(limit: Int)
    case notDeclarative
    case invalidKind
    case blocked(String)
    case provenance(String)
    /// Mostly the model's wording rather than the user's; it may retry in their words.
    case notUserWords(String)
    case overBudget(kind: MemoryEntry.Kind, used: Int, adding: Int, current: [MemoryEntry])
    case noMatch(match: String, current: [MemoryEntry])
    case ambiguous(match: String, candidates: [MemoryEntry])
    case storage(String)

    /// The model can fix these itself on the next step of the same turn.
    var isRecoverable: Bool {
        switch self {
        case .overBudget, .noMatch, .ambiguous, .notDeclarative, .tooLong, .empty, .invalidKind, .notUserWords: true
        case .disabled, .blocked, .provenance, .storage: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .disabled:
            return "Memory is turned off in Settings."
        case .empty:
            return "There was nothing to remember."
        case .tooLong(let limit):
            return "A memory is one sentence of at most \(limit) characters."
        case .notDeclarative:
            return "Write the memory as a fact, not a command — for example "
                + "\"The user prefers short answers.\""
        case .invalidKind:
            return "kind must be profile or note."
        case .blocked(let reason):
            return "Not saved: \(reason)"
        case .provenance(let reason), .notUserWords(let reason):
            return "Not saved: \(reason)"
        case .overBudget(let kind, let used, let adding, let current):
            return "Not saved: \(kind.rawValue) memory is full (\(used) of \(kind.budget) characters "
                + "used; this adds \(adding)). Merge or replace an entry with memory.update, or "
                + "remove one with memory.forget. Current \(kind.rawValue) entries (data): "
                + Self.render(current)
        case .noMatch(let match, let current):
            return "No remembered fact contains \"\(match)\". Current entries (data): "
                + Self.render(current)
        case .ambiguous(let match, let candidates):
            return "\"\(match)\" matches more than one remembered fact; use a longer part of one. "
                + "Matches (data): " + Self.render(candidates)
        case .storage(let reason):
            return "Memory could not be saved: \(reason)"
        }
    }

    /// JSON, so remembered text stays data inside an error the model reads.
    static func render(_ entries: [MemoryEntry]) -> String {
        let rows = entries.map { ["kind": $0.kind.rawValue, "text": $0.text] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(rows),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }
}

@MainActor
@Observable
final class NextMemory {
    /// The production store. A self-test never touches the user's `next-memory.json`: it
    /// gets a per-process temporary directory.
    static let shared: NextMemory = {
        if AppStorageEnvironment.isIsolated {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("NextNotesSelfTest-memory-\(ProcessInfo.processInfo.processIdentifier)",
                                        isDirectory: true)
            return NextMemory(directory: directory, snapshotCache: .shared)
        }
        return NextMemory(directory: AppIdentity.applicationSupportDirectory, snapshotCache: .shared,
                          isEnabled: { MemorySnapshotCache.defaultsEnabled },
                          resolvedPeople: { PersonResolutionService.shared.memoryPeople() },
                          graphCloudConsent: { KnowledgeIndexer.shared.settings.graphCloudConsent })
    }()

    // Explicit diagnostic activity replaces only these existing input collaborators.
    // Normal turns retain the live sources; an expired installed scope never falls back.
    static var activityForTesting: (() -> (dictionary: [DictionaryEntry], people: MemoryPeople,
                                                  meetings: [Meeting], tasks: [AgentTask]))?
    static var activityRootForTesting: URL?

    @discardableResult
    static func installActivityContextForTesting(root: URL, bridge: TaskBridge) -> Bool {
        guard ["--selftest-voice-duplex-work", "--selftest-voice-delivery", "--selftest-island", "--selftest-task-recovery"].contains(AppStorageEnvironment.activeScope ?? ""),
              VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge),
              activityForTesting == nil else { return false }
        activityRootForTesting = root
        activityForTesting = { [weak bridge] in
            guard let bridge,
                  VoiceCapabilitySnapshot.contextIsAdmittedForTesting(root: root, bridge: bridge) else {
                SelfTest.diagnostic("CONFINED_MEMORY_ACTIVITY_INVALID")
                return ([], .notLoaded, [], [])
            }
            return ([], .notLoaded, [], [])
        }
        return true
    }

    static func finishActivityContextForTesting(root: URL) {
        guard activityRootForTesting == root else { return }
        activityForTesting = nil
        activityRootForTesting = nil
    }

    static let fileName = "next-memory.json"
    /// `nonisolated`, with the four pure helpers below, because the import pipeline screens
    /// and normalises text off the main actor before any of it reaches the store. None of
    /// them touches instance state — they are string functions that happen to live here.
    nonisolated static let maxEntryLength = 300

    var items: [NextMemoryItem] = []
    /// Active profile and note entries, oldest first.
    var entries: [MemoryEntry] = []
    /// Entries replaced by `update`, kept so a change can be undone and fully forgotten.
    var superseded: [MemoryEntry] = []
    /// Entries that failed the injection scan on load. Listed, never injected.
    var flagged: [UUID: String] = [:]
    /// When the Memories list was last closed; review saves after this carry a *New* badge.
    var listViewedAt: Date?

    let fileURL: URL?
    let snapshotCache: MemorySnapshotCache
    let enabledProvider: () -> Bool
    /// Resolved people from the knowledge graph (Part 4, Phase D).
    let resolvedPeopleProvider: () -> MemoryPeople
    /// Whether the user let a cloud model read the graph (`knowledgeGraphCloudConsent`).
    let graphCloudConsentProvider: () -> Bool
    let now: () -> Date
    /// An unfamiliar schema must remain intact until a build that understands it opens it.
    var unsupportedStorageVersion = false
    static let maxItems = 240
    static let maxValueLength = 240

    /// - Parameters:
    ///   - directory: where `next-memory.json` lives; `nil` keeps everything in memory.
    ///   - snapshotCache: where the frozen prompt snapshot is published.
    init(
        directory: URL?,
        snapshotCache: MemorySnapshotCache = MemorySnapshotCache(isEnabled: { true }),
        isEnabled: @escaping () -> Bool = { true },
        resolvedPeople: @escaping () -> MemoryPeople = { .graphOff },
        graphCloudConsent: @escaping () -> Bool = { false },
        now: @escaping () -> Date = Date.init
    ) {
        fileURL = directory?.appendingPathComponent(Self.fileName)
        self.snapshotCache = snapshotCache
        enabledProvider = isEnabled
        resolvedPeopleProvider = resolvedPeople
        graphCloudConsentProvider = graphCloudConsent
        self.now = now
        load()
        beginSession()
    }

    var isEnabled: Bool { enabledProvider() }

    // MARK: - Activity items

    /// Rebuilds only from local activity that already has a stable typed representation.
    /// It is cheap enough to call before an agent turn and does not read raw transcripts.
    func refreshFromActivity() {
        guard !unsupportedStorageVersion else { return }
        var changed = false
        let activity = Self.activityForTesting?()

        for entry in activity?.dictionary ?? DictionaryStore.shared.entries where entry.isEnabled {
            switch entry.kind {
            case .term:
                changed = upsert(
                    kind: .vocabulary,
                    key: entry.write,
                    value: entry.write,
                    source: "dictionary"
                ) || changed
            case .correction:
                changed = upsert(
                    kind: .vocabulary,
                    key: entry.hear,
                    value: entry.write,
                    source: "dictionary"
                ) || changed
            }
        }

        // Resolved people replace keyword-matched attendee names: one person, one item.
        let people = applyMemoryPeople(activity?.people ?? resolvedPeopleProvider())
        changed = people.changed || changed
        let resolvedNames = people.names
        for meeting in activity?.meetings ?? MeetingStore.shared.meetings {
            // M1-a: a placeholder (`Meeting · …`, `.auto`) is not a name to learn.
            // Renames flip to `.user` first (see `MeetingStore.rename`), so what lands
            // here was chosen by the person.
            if !meeting.isProvisionalTitle {
                changed = upsert(
                    kind: .meeting,
                    key: meeting.title,
                    value: meeting.title,
                    source: "meeting:\(meeting.id.uuidString)"
                ) || changed
            }
            // A meeting not in the graph yet still contributes its attendees.
            for attendee in meeting.attendees where !resolvedNames.contains(Self.normalize(attendee)) {
                changed = upsert(
                    kind: .person,
                    key: attendee,
                    value: attendee,
                    source: "meeting:\(meeting.id.uuidString)"
                ) || changed
            }
        }

        for task in activity?.tasks ?? AgentTaskManager.shared.tasks {
            for reference in task.contextReferences where reference.hasPrefix("project://") {
                let path = String(reference.dropFirst("project://".count))
                changed = upsert(
                    kind: .project,
                    key: path,
                    value: path,
                    source: "task:\(task.id)"
                ) || changed
            }
            if !task.acpCLI.isEmpty {
                changed = upsert(
                    kind: .toolPreference,
                    key: task.acpCLI,
                    value: task.acpCLI,
                    source: "task:\(task.id)"
                ) || changed
            }
        }

        if changed { try? persist() }
    }

    /// Makes the person items exactly one per resolved person: the name that heads the
    /// person as the key, every other name they were mentioned as in the value — so "S.K."
    /// finds Serge — and the person's node id (`person:…`) as the source. Attendee items naming a resolved person
    /// go; attendees the graph has not seen, and person items saved any other way, stay. Does not persist; the caller does.
    /// - Returns: whether anything changed.
    @discardableResult
    func applyResolvedPeople(_ people: [ResolvedPerson]) -> Bool {
        let before = items
        let covered = Set(people.flatMap { [$0.name] + $0.aliases }.map(Self.normalize))
        items.removeAll { item in
            item.kind == .person && (item.source.hasPrefix("person:")
                || (item.source.hasPrefix("meeting:") && covered.contains(Self.normalize(item.key))))
        }
        for person in people.sorted(by: { $0.id < $1.id }) {
            let aliases = person.aliases.filter { Self.normalize($0) != Self.normalize(person.name) }
            let value = aliases.isEmpty ? person.name : "\(person.name) (also \(aliases.joined(separator: ", ")))"
            // Carry a previous item's use count across the rewrite.
            let previous = before.first { $0.kind == .person && $0.source == person.id }
            // A person item saved another way already has this name: it stays as it is.
            guard !items.contains(where: { $0.kind == .person && Self.normalize($0.key) == Self.normalize(person.name) })
            else { continue }
            let clipped = String(value.prefix(Self.maxValueLength))
            items.append(NextMemoryItem(kind: .person, key: person.name, value: clipped, source: person.id,
                                        updatedAt: previous.map { $0.value == clipped ? $0.updatedAt : now() } ?? now(),
                                        useCount: previous?.useCount ?? 1))
        }
        if items.count > Self.maxItems {
            items.sort { $0.updatedAt > $1.updatedAt }
            items = Array(items.prefix(Self.maxItems))
        }
        return items != before
    }

    /// What resolution says about people, applied: resolved people become the person items,
    /// the graph switched off removes the ones it made, not loaded yet keeps what is there.
    /// Does not persist; the caller does.
    /// - Returns: whether anything changed, and the normalised names now covered by a person item.
    func applyMemoryPeople(_ state: MemoryPeople) -> (changed: Bool, names: Set<String>) {
        switch state {
        case .resolved(let resolved):
            let changed = applyResolvedPeople(resolved)
            return (changed, Set(resolved.flatMap { [$0.name] + $0.aliases }.map(Self.normalize)))
        case .graphOff:
            // Nothing the graph derived outlives the graph; attendees come back from meetings.
            return (removeResolvedPeople(), [])
        case .notLoaded:
            return (false, [])
        }
    }

    /// Removes every person item the knowledge graph made (`person:…` sources).
    /// - Returns: whether anything changed.
    @discardableResult
    func removeResolvedPeople() -> Bool {
        let count = items.count
        items.removeAll { Self.isGraphPerson($0) }
        return items.count != count
    }

    static func isGraphPerson(_ item: NextMemoryItem) -> Bool {
        item.kind == .person && item.source.hasPrefix("person:")
    }

    /// Whether `reader` may see graph-derived person items. They carry names the graph
    /// extracted (action item owners, renamed speakers, addresses), so like `expand_node`
    /// they reach a cloud model, or an unknown reader, only with `knowledgeGraphCloudConsent`.
    func mayShareGraphPeople(with reader: LLMProviderID?) -> Bool {
        KnowledgeGraphScope.mayRead(reader: reader, cloudConsent: graphCloudConsentProvider())
    }

    /// M1-a backstop: how many `Meeting · …` placeholders were refused. Counted, and
    /// visible in `--selftest-memory`, so a placeholder that reaches the store is seen.
    nonisolated(unsafe) static var placeholderRefusals = 0

    nonisolated static var placeholderPattern: String { #"^Meeting · \d"# }

    nonisolated static func isPlaceholderMeetingTitle(_ text: String) -> Bool {
        text.range(of: placeholderPattern, options: .regularExpression) != nil
    }

    nonisolated static func resetPlaceholderRefusals() { placeholderRefusals = 0 }

    /// Adds a single activity label, replacing the old value for that key and kind.
    ///
    /// M1-a backstop: a `meeting`-kind write whose key or value is a placeholder is
    /// refused with a counted skip — it returns false and never touches the store.
    @discardableResult
    func remember(
        _ kind: NextMemoryKind,
        key: String,
        value: String,
        source: String
    ) -> Bool {
        if kind == .meeting, Self.isPlaceholderMeetingTitle(key) || Self.isPlaceholderMeetingTitle(value) {
            Self.placeholderRefusals += 1
            return false
        }
        let changed = upsert(kind: kind, key: key, value: value, source: source)
        if changed { try? persist() }
        return changed
    }

    /// Returns the best bounded matches for a spoken phrase. Exact values win, then
    /// contains matches, then token overlap. A query never causes a new memory entry.
    /// - Parameter includeGraphPeople: false leaves out person items the knowledge graph made.
    ///
    /// M1-a: provisional (`.auto`) meeting titles never match. They are placeholders, not
    /// names, and matching one would ground a turn in "Meeting · 14:30".
    func matches(_ query: String, limit: Int = 8, includeGraphPeople: Bool = true) -> [NextMemoryItem] {
        let needle = Self.normalize(query)
        guard !needle.isEmpty, limit > 0 else { return [] }
        let queryTokens = Set(needle.split(separator: " ").map(String.init))
        return items
            .filter { includeGraphPeople || !Self.isGraphPerson($0) }
            .filter { item in
                guard item.kind == .meeting else { return true }
                if Self.isPlaceholderMeetingTitle(item.key) || Self.isPlaceholderMeetingTitle(item.value) { return false }
                if let id = Self.meetingID(from: item.source),
                   let meeting = MeetingStore.shared.meeting(id: id), meeting.isProvisionalTitle { return false }
                return true
            }
            .map { item in
                let key = Self.normalize(item.key)
                let value = Self.normalize(item.value)
                let score: Int
                if key == needle || value == needle {
                    score = 1000
                } else if key.contains(needle) || value.contains(needle) {
                    score = 700 + item.useCount
                } else {
                    let tokens = Set((key + " " + value).split(separator: " ").map(String.init))
                    let overlap = tokens.intersection(queryTokens).count
                    score = overlap > 0 ? overlap * 100 + item.useCount : 0
                }
                return (item, score)
            }
            .filter { $0.1 > 0 }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.0.updatedAt > $1.0.updatedAt
            }
            .prefix(limit)
            .map(\.0)
    }

    /// JSON keeps activity-sourced labels on one data line. Meeting titles and attendee
    /// names can be supplied by other people, so they must never become prompt syntax.
    /// - Parameter reader: the model the grounding goes to; graph-derived people reach a cloud
    ///   one only with the graph's cloud consent. Defaults to the turn's `KnowledgeGraphScope`.
    func grounding(for query: String, limit: Int = 8, reader: LLMProviderID? = KnowledgeGraphScope.reader) -> String {
        let facts = matches(query, limit: limit, includeGraphPeople: mayShareGraphPeople(with: reader)).map {
            ["kind": $0.kind.rawValue, "value": $0.value]
        }
        guard !facts.isEmpty,
              let data = try? JSONEncoder().encode(facts),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return json
    }

    func clearForTesting() {
        items = []
        entries = []
        superseded = []
        flagged = [:]
    }

    // MARK: - Core memory: reads

    func used(_ kind: MemoryEntry.Kind) -> Int {
        entries.filter { $0.kind == kind }.reduce(0) { $0 + $1.text.count }
    }

    /// Newest first, as the Memories list shows them.
    func entries(of kind: MemoryEntry.Kind) -> [MemoryEntry] {
        entries.filter { $0.kind == kind }.sorted { $0.createdAt > $1.createdAt }
    }

    func entry(id: UUID) -> MemoryEntry? { entries.first { $0.id == id } }

    /// A review save the user has not seen in the Memories list yet.
    func isNew(_ entry: MemoryEntry) -> Bool {
        entry.source == .review && entry.createdAt > (listViewedAt ?? .distantPast)
    }

    var newCount: Int { entries.filter(isNew).count }

    /// `memory.recall`: core entries whose words overlap the query, then activity matches.
    /// The Part 4 index replaces the second half later.
    func recall(_ query: String, limit: Int = 8,
                reader: LLMProviderID? = KnowledgeGraphScope.reader) -> (entries: [MemoryEntry], activity: [NextMemoryItem]) {
        let queryTokens = Set(MemoryGuard.tokens(query))
        var scored: [(entry: MemoryEntry, score: Int)] = []
        for entry in entries where flagged[entry.id] == nil {
            let score = Set(MemoryGuard.tokens(entry.text)).intersection(queryTokens).count
            if queryTokens.isEmpty || score > 0 { scored.append((entry, score)) }
        }
        scored.sort { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.entry.createdAt > rhs.entry.createdAt
        }
        let found: [MemoryEntry] = scored.prefix(limit).map { $0.entry }
        return (found, queryTokens.isEmpty ? []
                : matches(query, limit: limit, includeGraphPeople: mayShareGraphPeople(with: reader)))
    }

    // MARK: - Core memory: writes

    /// Result of a write the store accepted.
    struct WriteOutcome: Sendable {
        let entry: MemoryEntry
        /// The entry it replaced, for `update`.
        let replaced: MemoryEntry?
        /// The same fact was already remembered; nothing changed.
        let wasDuplicate: Bool
    }

    /// Adds one fact. Rejects a write that would exceed the kind's budget rather than trim.
    @discardableResult
    func remember(
        kind: MemoryEntry.Kind, text raw: String, source: MemoryEntry.Source, sessionID: UUID? = nil,
        importedFrom: String? = nil, importBatchID: UUID? = nil,
        origin: MemoryProvenance.TrustedSource? = nil, sourceLabel: String? = nil,
        lineage: MemoryLineage? = nil
    ) throws -> WriteOutcome {
        if !source.isPersonsOwnWrite, !isEnabled { throw MemoryWriteError.disabled }
        let text = try Self.validated(raw)
        let key = Self.normalize(text)
        if let existing = entries.first(where: { $0.kind == kind && Self.normalize($0.text) == key }) {
            return WriteOutcome(entry: existing, replaced: nil, wasDuplicate: true)
        }
        // The same fact said twice in different words is one fact. The channel the Agent
        // trusts more keeps its wording; the other write reports it as already known.
        if let near = nearDuplicate(kind: kind, text: text) {
            return WriteOutcome(entry: near, replaced: nil, wasDuplicate: true)
        }
        let used = used(kind)
        guard used + text.count <= kind.budget else {
            throw MemoryWriteError.overBudget(kind: kind, used: used, adding: text.count,
                                              current: unflaggedEntries(of: kind))
        }
        let date = now()
        let entry = MemoryEntry(kind: kind, text: text, source: source, sessionID: sessionID,
                                createdAt: date, importedFrom: importedFrom, importBatchID: importBatchID,
                                origin: origin, sourceLabel: sourceLabel, confidence: origin?.confidence,
                                lineage: lineage)
        try commit { $0.entries.append(entry) }
        return WriteOutcome(entry: entry, replaced: nil, wasDuplicate: false)
    }

    /// An active entry of the same kind that says the same thing in different words, or nil.
    /// `MemoryGuard.saysTheSameFact` is the bar the review's own skip rule uses too, so a
    /// fact rejected there and a fact merged here are judged alike — including the
    /// containment half that catches "The user is in Paris." against "The user lives in
    /// Paris.", which the review re-proposed from current memory.
    func nearDuplicate(kind: MemoryEntry.Kind, text: String) -> MemoryEntry? {
        guard !Set(MemoryGuard.contentTokens(text)).isEmpty else { return nil }
        return entries.first { entry in
            guard entry.kind == kind, flagged[entry.id] == nil else { return false }
            return MemoryGuard.saysTheSameFact(text, entry.text)
        }
    }



    /// Texts a write's provenance may lean on: the user said each of them when it was saved.
    var rememberedTexts: [String] {
        entries.filter { flagged[$0.id] == nil }.map(\.text)
    }




    /// Called after *Forget everything*. `KnowledgeIndexer.connect` sets it on the shared
    /// store, so the indexed conversations go with the memories.
    @ObservationIgnored var onForgetEverything: (() -> Void)?





    // MARK: - The frozen snapshot



    // MARK: - Export


    // MARK: - Portability

    /// Every active fact, for the portable package. Flagged entries go too: they are the
    /// person's own data, and the importer re-runs the scan on the way back in.
    var packageMemories: [MemoryPackage.Memory] {
        entries.sorted { $0.createdAt < $1.createdAt }.map(MemoryPackage.Memory.init)
    }

    var packageActivity: [MemoryPackage.ActivityLabel] {
        items.sorted { $0.updatedAt < $1.updatedAt }.map(MemoryPackage.ActivityLabel.init)
    }

    /// What one import did, so the list can say it in a sentence and offer it back.
    struct ImportReceipt: Sendable {
        let batchID: UUID
        var saved: [MemoryEntry] = []
        /// Facts that did not fit, with why — a full budget, usually.
        var notSaved: [(text: String, reason: String)] = []
        /// Already remembered word for word; nothing was written for these.
        var alreadyKnown: [String] = []

        var isEmpty: Bool { saved.isEmpty }
    }




    enum RestoreMode: String, CaseIterable, Sendable {
        /// Everything currently remembered is replaced by the file's contents.
        case replace
        /// The file's facts are added beside what is already there.
        case merge
    }


    /// What a replace is allowed to put back, and what it must leave out.
    struct RestoreScreening {
        var entries: [MemoryEntry] = []
        /// Ids the injection scan caught, with its sentence. Listed in Settings, never injected.
        var flagged: [UUID: String] = [:]
        /// Rows that broke a rule the store enforces on every write, with why.
        var refused: [(text: String, reason: String)] = []
        /// Rows from a newer build whose kind this version does not have.
        var unplaceable = 0
    }


    // MARK: - Private





    struct State {
        var entries: [MemoryEntry]
        var superseded: [MemoryEntry]
        var items: [NextMemoryItem]
    }



    /// Version 3 adds optional provenance; version 1 was a bare activity array.
    struct StoredFile: Codable {
        var version: Int
        var entries: [MemoryEntry]
        var superseded: [MemoryEntry]
        var activity: [NextMemoryItem]
        var listViewedAt: Date?
    }




}

/// The core-memory snapshot as prompts hear it, frozen per session.
///
/// Thread-safe rather than `@MainActor`, for the same reason as `PersonaStore`: the prompt
/// builders that read it run on the Foundation Models frontend actor and in nonisolated
/// code. `NextMemory` publishes into it; nothing else writes.
final class MemorySnapshotCache: @unchecked Sendable {
    /// Shared with `Settings.agentMemoryEnabled`.
    static let enabledDefaultsKey = "agentMemoryEnabled"

    static var defaultsEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    static let shared = MemorySnapshotCache(isEnabled: {
        AppStorageEnvironment.isIsolated ? true : MemorySnapshotCache.defaultsEnabled
    })

    let lock = NSLock()
    var profile: [String] = []
    var notes: [String] = []
    let enabledProvider: @Sendable () -> Bool

    init(isEnabled: @escaping @Sendable () -> Bool) {
        enabledProvider = isEnabled
    }

    var isEnabled: Bool { enabledProvider() }

    /// Newest first.
    func freeze(profile: [String], notes: [String]) {
        lock.lock()
        defer { lock.unlock() }
        self.profile = profile
        self.notes = notes
    }

    /// Removes forgotten facts without re-reading the store, so the rest of the frozen
    /// snapshot (and the cached prompt prefix) stays as the session began.
    func drop(_ texts: [String]) {
        lock.lock()
        defer { lock.unlock() }
        profile.removeAll { texts.contains($0) }
        notes.removeAll { texts.contains($0) }
    }

    /// The memory section value for a path, within its budget, or empty.
    func text(for path: AgentPromptPath, contextTokens: Int? = nil) -> String {
        guard isEnabled else { return "" }
        let limit = path.memoryLimit(contextTokens: contextTokens)
        guard limit > 0 else { return "" }
        lock.lock()
        let profile = self.profile
        let notes = self.notes
        lock.unlock()
        let includeNotes = switch path {
        case .toolLoop, .localModel, .scheduledRun: true
        case .voiceAnswer, .voiceRoute, .meetingAssistant, .knowledgeAsk, .acpAgent: false
        }
        return Self.render(profile: profile, notes: includeNotes ? notes : [], limit: limit)
    }

    /// One JSON array per kind, so stored text cannot act as prompt syntax. Whole entries
    /// only, newest first: a sentence cut in half can change its meaning.
    static func render(profile: [String], notes: [String], limit: Int) -> String {
        var remaining = limit
        func fit(_ label: String, _ texts: [String]) -> String? {
            var kept: [String] = []
            var line = ""
            for text in texts {
                let candidate = label + ": " + json(kept + [text])
                if candidate.count <= remaining {
                    kept.append(text)
                    line = candidate
                }
            }
            guard !kept.isEmpty else { return nil }
            remaining -= line.count + 1
            return line
        }
        return [fit("profile", profile), fit("notes", notes)]
            .compactMap { $0 }
            .joined(separator: "\n")
    }

    static func json(_ texts: [String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(texts), let string = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return string
    }
}
