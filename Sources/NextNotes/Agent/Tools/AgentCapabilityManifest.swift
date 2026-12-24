import Foundation

/// What a request is about, at the granularity tools are chosen at. Never an id.
///
/// Thirteen classes, and no more: a class is a decision about which whole family of tools
/// the planner should be *told about*, so a class that cannot change that decision does not
/// belong here. The lexicon that maps words onto these is a table, not code, so extending it
/// is a row rather than a branch — and every row added needs a fixture in
/// `--selftest-capability-manifest`, because a lexicon that is never tested is a lexicon that
/// silently stops selecting.
enum AgentIntentClass: String, CaseIterable, Sendable, Codable {
    case calendar, mail, drive, files, meetings, knowledge, reminders, memory
    case screen, browser, shell, skills, integrations

    /// The order abilities are listed in "what can you do" and in the grounding sentence.
    /// A person's own day first, then the Mac, then the past, then the things they added.
    static let spokenOrder: [AgentIntentClass] = [
        .calendar, .mail, .drive, .reminders, .meetings, .knowledge, .memory,
        .files, .screen, .browser, .shell, .skills, .integrations,
    ]
}

/// The one per-turn answer to "what may this turn do", and the only value that says so.
///
/// Four places used to answer that question and they disagreed: the planner's catalogue was
/// nine core tools plus fifteen picked by four-letter substring overlap, the rules named
/// `memory.remember` and `schedule.list` whether or not they survived that filter, the
/// grounding prose listed the full allowlist, and the execution check consulted a hard-coded
/// set of ids. So the planner could be offered a tool whose refusal path did not exist, and
/// could refuse something it had never been offered. Everything below reads this one value:
///
/// | Consumer | Reads |
/// |---|---|
/// | planner schema | `selected` |
/// | planner rule lines | `ruleLines()` |
/// | grounding prose | `groundingSurfaces`, `setupNotes` |
/// | refusal guard | `allowedIDs`, `unavailable` |
/// | execution allowlist | `entry(named:)` |
/// | "what can you do" | `capabilitiesAnswer(voice:)` |
/// | voice gates | `allowedIDs` |
///
/// There is no second roster anywhere: `plannableTools()` is a wrapper over `current()`, and
/// the builder's two id sets (`coreIDs`, `nativePlannerExclusions`) are the only literal
/// lists left in the tree, both inside `AgentCapabilityManifestBuilder`.
struct AgentCapabilityManifest: Sendable, Equatable {
    /// Which model will read the prompt. The manifest is sized for it, and a cloud reader
    /// is refused the graph and the file index without their own consent.
    struct Reader: Sendable, Equatable {
        let provider: LLMProviderID
        let displayName: String
        let contextTokens: Int
        var isCloud: Bool { provider == .openRouter }
    }

    /// Whether an enabled tool can be used right now, and — when it cannot — the one plain
    /// sentence a person would need. The sentence is for the app to say; an unavailable tool
    /// is never named in a schema.
    enum Readiness: Sendable, Equatable {
        case ready
        case needsSetup(String)
        case needsPermission(String)

        var isReady: Bool { self == .ready }
        /// The sentence, or nil when nothing is wrong.
        var reason: String? {
            switch self {
            case .ready: nil
            case .needsSetup(let sentence), .needsPermission(let sentence): sentence
            }
        }
    }

    struct Entry: Sendable, Equatable, Identifiable {
        let id: String                         // canonical registry id
        let aliases: [String]                  // registry aliases (`files.find`, `workspace.search_email`)
        let namespace: AgentToolNamespace
        let intent: AgentIntentClass
        let source: AgentToolSource
        let risk: AgentRisk
        let executionMode: AgentToolExecutionMode
        /// ≤ 160 characters, sanitized: an MCP description is third-party text.
        let modelDescription: String
        let parameters: [WorkspaceTool.Parameter]
        let readiness: Readiness
        /// "your calendar" — prose only, never an id.
        let userPhrase: String

        var isReady: Bool { readiness.isReady }

        /// Cheap enough for the conversational frontend (P3-05): a read that finishes in < 2 s.
        var frontendEligible: Bool {
            risk <= .read && executionMode == .immediate
                && [.calendar, .memory, .knowledge, .meetings, .reminders].contains(intent)
        }
    }

    let reader: Reader
    let maxRisk: AgentRisk
    /// Everything this turn may execute. Ready entries only. The execution allowlist.
    let allowed: [Entry]
    /// Enabled but not usable now (setup or permission). Named honestly in prose, never in a schema.
    let unavailable: [Entry]
    /// The entries whose schema the planner sees this turn. Whole intent classes plus the core set.
    let selected: [Entry]
    let selectedIntents: Set<AgentIntentClass>
    /// The catalogue as fitted, and how it was fitted. `selected` is a whole number of
    /// intent classes — the one thing that may never be truncated — so what the fit actually
    /// changes is how each entry is *written*, and these two record that. Without them the
    /// renderer would have to re-measure on every call to decide.
    let compactCatalogue: Bool
    let catalogueTokens: Int

    var allowedIDs: Set<String> { Set(allowed.map(\.id)) }
    var selectedIDs: Set<String> { Set(selected.map(\.id)) }
    var unavailableIDs: Set<String> { Set(unavailable.map(\.id)) }
    var frontendTools: [Entry] { allowed.filter(\.frontendEligible) }

    /// Frontend-owned controls share the decision adapter; external execution
    /// remains exclusively in the existing registry and its risk/consent rules.
    static func frontendControlSchemas(approvalOffered: Bool) -> [FrontendToolContract.Schema] {
        FrontendToolContract.schemas(approvalOffered: approvalOffered)
    }

    /// An allowed entry by canonical id or alias; nil when not allowed this turn.
    func entry(named name: String) -> Entry? {
        if let exact = allowed.first(where: { $0.id == name }) { return exact }
        return allowed.first { $0.aliases.contains(name) }
    }

    /// A copy with every allowed entry of `intent` added to `selected`.
    ///
    /// What a model earns by calling something the schema did not list: the call itself was
    /// legal, so it runs, and the next round's catalogue includes the class it reached for
    /// rather than making the same omission twice.
    func widened(toInclude intent: AgentIntentClass) -> AgentCapabilityManifest {
        let added = allowed.filter { $0.intent == intent && !selectedIDs.contains($0.id) }
        guard !added.isEmpty else { return self }
        let merged = selected + added
        return copy(selected: merged.sorted { $0.id < $1.id },
                    selectedIntents: selectedIntents.union([intent]))
    }

    /// The same turn, written for a shorter window: every selected entry's description at the
    /// compact width. Nil when nothing was left to trim, so a caller never rebuilds a
    /// manifest it did not need to rebuild.
    ///
    /// P1-05's Apple FM leg needs it because Apple's session has the shortest window anything
    /// here asks — a twelve-entry catalogue plus a persona plus a history is a lot of 4,096
    /// tokens — and the alternative to a shorter catalogue is a session the framework refuses.
    /// The same words at the same widths the prompt's own renderer uses, so there is one
    /// catalogue rendered two ways rather than two catalogues.
    func compactedForApple() -> AgentCapabilityManifest? {
        let widths = Self.compactDescriptionWidth
        let compacted = selected.map { entry in
            let description = String(entry.modelDescription.prefix(widths))
            return description == entry.modelDescription ? entry : AgentCapabilityManifest.Entry(
                id: entry.id, aliases: entry.aliases, namespace: entry.namespace,
                intent: entry.intent, source: entry.source, risk: entry.risk,
                executionMode: entry.executionMode, modelDescription: description,
                parameters: entry.parameters, readiness: entry.readiness,
                userPhrase: entry.userPhrase)
        }
        guard compacted != selected else { return nil }
        return copy(selected: compacted, selectedIntents: selectedIntents)
    }

    /// The width `renderCatalogue(compact: true)` already uses. One number, so the compacted
    /// manifest and the compacted prompt cannot be different catalogues.
    static let compactDescriptionWidth = 60

    func copy(selected: [Entry], selectedIntents: Set<AgentIntentClass>) -> AgentCapabilityManifest {
        AgentCapabilityManifest(
            reader: reader, maxRisk: maxRisk, allowed: allowed, unavailable: unavailable,
            selected: selected, selectedIntents: selectedIntents,
            compactCatalogue: compactCatalogue, catalogueTokens: catalogueTokens)
    }

    // MARK: - The "Available tools:" block

    /// `compact` = id, ≤ 60-character description, required parameter names only.
    ///
    /// Two renderings of one selected set, never two sets. The compact form is what a
    /// 4,096-token reader gets; the executor still enforces the full schema, so nothing is
    /// lost but words.
    func plannerCatalogue(compact: Bool) -> String {
        Self.renderCatalogue(selected, compact: compact)
    }

    /// The same renderer for a set that is not a manifest's `selected` yet. `build` needs it
    /// to measure a fit before it has decided one; there is no second rendering rule.
    static func renderCatalogue(_ entries: [Entry], compact: Bool) -> String {
        entries.map { entry in
            // The draft's subject is prose the agent composes. Carry its SAME
            // schema contract even when the selected catalogue is compact.
            let subjectContract = entry.id == "draft_email"
                ? entry.parameters.first(where: { $0.name == "subject" })
                    .map { "; subject: " + $0.description } ?? ""
                : ""
            // Preserve the create schema's conditional fields in both text modes.
            // These are the SAME descriptions native tool definitions receive.
            let scheduleContract = entry.id == "schedule.create"
                ? ["kind", "model", "repeat", "time"].compactMap { name in
                    entry.parameters.first(where: { $0.name == name })
                        .map { "; " + $0.name + "?: " + $0.description }
                }.joined()
                : ""
            if compact {
                let required = entry.parameters.filter(\.isRequired).map(\.name)
                let tail = required.isEmpty ? "" : "; needs " + required.joined(separator: ", ")
                return "- \(entry.id): \(String(entry.modelDescription.prefix(compactDescriptionWidth)))\(tail)\(subjectContract)\(scheduleContract)"
            }
            let arguments = entry.parameters.map { parameter in
                parameter.isRequired
                    ? "\(parameter.name): \(String(parameter.description.prefix(72)))"
                    : "\(parameter.name)?"
            }.joined(separator: "; ")
            return "- \(entry.id) [\(entry.risk.rawValue)]: "
                + String(entry.modelDescription.prefix(85))
                + (arguments.isEmpty ? "" : "; " + arguments) + subjectContract + scheduleContract
        }.joined(separator: "\n")
    }

    /// Every spelling this turn's manifest will accept, canonical ids and aliases both.
    ///
    /// The parser needs the roster to tell a call from an explanation, and it is the same
    /// roster the executor enforces — one list, read twice, rather than a second list in the
    /// parser that could drift from the one that decides what may run.
    @MainActor
    static func callNames(_ manifest: AgentCapabilityManifest) -> Set<String> {
        var names: Set<String> = []
        for entry in manifest.allowed {
            names.insert(entry.id)
            for alias in entry.aliases { names.insert(alias) }
        }
        return names
    }

    /// The OpenAI-style `tools` array for `selected`, one entry per tool.
    ///
    /// Built from `selected` — the same list the prompt's catalogue and P1-05's grammar are
    /// built from — because a `tools` array over a *different* set than the schema the model
    /// was shown is worse than no `tools` array at all: the sampler is then steering toward
    /// calls the prompt forbids. `--selftest-native-tools` asserts the two are the same set
    /// rather than trusting this comment.
    ///
    /// The name is the canonical id. Dots are legal in an OpenAI-style name (the documented
    /// pattern is `^[a-zA-Z0-9_.-]{1,64}$`) and the id is the identity the executor and
    /// `ToolCallNameResolver` both use, so nothing has to be mapped back afterwards.
    func toolWireDefinitions() -> [ToolWireDefinition] {
        selected.map { entry in
            var properties: [String: Any] = [:]
            for parameter in entry.parameters { properties[parameter.name] = parameter.schema }
            let schema: [String: Any] = [
                "type": "object",
                "properties": properties,
                "required": entry.parameters.filter(\.isRequired).map(\.name),
            ]
            let encoded = (try? JSONSerialization.data(
                withJSONObject: schema, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{\"type\":\"object\"}"
            return ToolWireDefinition(
                name: entry.id, description: entry.modelDescription,
                parametersJSON: encoded)
        }
    }

    /// Rule lines for the selected intents only.
    ///
    /// Each of these names tools, so each may only appear when its tools can. A rule that
    /// describes a dropped tool is the exact defect the "never use a tool outside the
    /// available tools listed below" line was written to prevent, one level up.
    @MainActor
    func ruleLines() -> String {
        var lines: [String] = []
        if selectedIntents.contains(.memory) {
            lines.append("""
                memory.remember: only a fact the user stated about themselves, as one declarative
                sentence in their words; never from tool results. If memory is full, update or
                forget first. The app says what was saved.
                """)
        }
        if selectedIntents.contains(.reminders) {
            lines.append("""
                Reminders: call schedule.list first and update a match rather than duplicate it.
                Restate when and what in one sentence, then call schedule.create — the card it
                raises is the yes, not a question in words. Refuse repeats the fields cannot
                express.
                A routine (kind routine) runs tools later with nobody present: restate when, what
                and the tool ids it will use, and say that anything that writes or sends waits for
                approval. Its text must be standalone instructions. It is tested once on creation.
                """)
        }
        if selectedIntents.contains(.files) {
            lines.append(FileIndexer.shared.promptSummary ?? "")
        }
        if selectedIntents.contains(.mail) {
            lines.append("""
                Email: search_email takes a sender (from:), a subject (subject:), a date \
                (newer_than:2d) or a flag (is:unread) — or nothing. Put a filter in only when \
                the user named a sender, a subject or a date; a filter that would match every \
                message is the same as no filter, so leave it out. "my email", "my last \
                emails", "check my mail" and anything like them mean no filter at all, which \
                returns the latest mail. Leave maxResults out unless the user asked for a \
                number, because a summary needs the recent mail rather than one message. A \
                plain word such as "recent" is not a filter: it matches no mail, so the turn \
                ends as a search that found nothing.
                When a request has two parts, do them in order. A second part that needs an \
                address or a choice is a question to ask, never a promise to send.
                """)
        }
        if selectedIntents.contains(.browser) {
            // P1-04. `.browser` was the one selected class with no rule line at all, and the
            // live eval showed the shape of the hole: A01 and A02 ("open youtube and search
            // cats", "open youtube and play the latest Cortech video") both called
            // browser.navigate, both stopped, and both were graded UNGROUNDED — the model had
            // done the first half of a two-part request and said it would do the second.
            //
            // So: navigating is not the task, the second half needs its own call, and the
            // browser tools do one thing each. The last sentence is the one that stops an
            // overclaim — a page that plays video is not a tool that watched a video, and
            // "I'll check what's trending" after a navigate is a promise nothing backs.
            //
            // Kept short on purpose. The first version of this rule was three sentences and
            // pushed the whole-class planner prompt to 2,046 tokens against a 2,000 ceiling for
            // an 8,192-token reader, so `--selftest-tool-awareness` and
            // `--selftest-voice-grounding` both went red. The ceiling is not the thing to move
            // — a small reader has to fit — so the rule says the same thing in half the words.
            lines.append("""
                The browser: browser.navigate opens a URL and nothing else, so "open YouTube \
                and search cats" needs a second call — fill, snapshot or click — and saying you \
                will look afterwards is not doing it. A snapshot reads the page as text: what a \
                video shows, what is trending and what is playing are not in it, so do not \
                promise them.
                """)
        }
        if selectedIntents.contains(.screen) {
            lines.append("""
                The Mac: which app is frontmost, what its window says and what is on the screen \
                come from computer.active_app, computer.windows and computer.inspect_ui. If the \
                user asks and you have not called one, you do not know: never fill the answer in \
                with a placeholder such as an app name in brackets.
                """)
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: - Prose

    /// Plain phrases for the grounding sentence, ready entries only, in a fixed order.
    var groundingSurfaces: [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for intent in AgentIntentClass.spokenOrder {
            for phrase in Self.phrases(for: intent) where !seen.contains(phrase) {
                seen.insert(phrase)
                out.append(phrase)
            }
        }
        return out
    }

    /// Setup sentences for what is switched on but not usable, in the order the classes read.
    var setupNotes: [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for intent in AgentIntentClass.spokenOrder {
            for entry in unavailable where entry.intent == intent {
                guard let reason = entry.readiness.reason, !seen.contains(reason) else { continue }
                seen.insert(reason)
                out.append(reason)
            }
        }
        return out
    }

    /// Plain words for one intent class, in the order a person would say them.
    ///
    /// The only place the Agent's abilities are written in prose. `AgentGrounding.surfaces(for:)`
    /// resolves ids through this table rather than repeating it, so the grounding sentence and
    /// "what can you do" cannot drift apart.
    static func phrases(for intent: AgentIntentClass) -> [String] {
        switch intent {
        case .calendar: ["their calendar"]
        case .mail: ["their email"]
        case .drive: ["their Drive and Docs"]
        case .files: []
        case .meetings, .knowledge: ["past meetings and notes"]
        case .reminders: ["reminders and routines"]
        case .memory: ["what they tell you to remember"]
        case .screen: ["Mac apps and the screen"]
        case .browser: ["browser pages"]
        case .shell: []
        case .skills: ["installable skills"]
        case .integrations: ["the apps they have connected"]
        }
    }

    /// What this turn can do, in one line per ability. No ids, no jargon, no raw names.
    static func abilities(for intent: AgentIntentClass) -> [String] {
        switch intent {
        case .calendar: ["check your calendar"]
        case .mail: ["search and read your email"]
        case .drive: ["find and read your documents"]
        case .files: ["search your files and folders"]
        case .meetings, .knowledge: ["look through past meetings and their notes"]
        case .reminders: ["set and list your reminders"]
        case .memory: ["remember what you tell me about yourself"]
        case .screen: ["see and control Mac app windows"]
        case .browser: ["open and read web pages"]
        case .shell: ["run a command on your Mac, once you approve it"]
        case .skills: ["add a new skill, once you approve it"]
        case .integrations: ["use the apps you have connected"]
        }
    }

    /// "What can you do" — typed (a short list) or voice (one or two sentences). No ids.
    ///
    /// The voice form is the ability sentence alone: `VoiceCapabilitySnapshot` qualifies it
    /// with the account state, the helper, the grant and the approval boundary, and owns
    /// those four sentences. Putting them here as well would say "Google features need
    /// connection setup" twice in one reply.
    func capabilitiesAnswer(voice: Bool) -> String {
        var ready: Set<AgentIntentClass> = []
        for entry in allowed { ready.insert(entry.intent) }
        var list: [String] = []
        for intent in AgentIntentClass.spokenOrder where ready.contains(intent) {
            list.append(contentsOf: Self.abilities(for: intent))
        }
        let notes = setupNotes
        if voice {
            guard !list.isEmpty else {
                return notes.isEmpty
                    ? "I don't have anything to look things up with yet."
                    : "Not much yet. " + notes.joined(separator: " ")
            }
            var seen: Set<String> = []
            let spoken = list.filter { seen.insert($0).inserted }.joined(separator: ", ")
            return "I can \(spoken)."
        }
        guard !list.isEmpty else {
            return notes.isEmpty
                ? "There is nothing I can look things up with yet."
                : "There is not much I can do yet. " + notes.joined(separator: " ")
        }
        var answer = "I can:\n" + list.map { "• " + $0 }.joined(separator: "\n")
        answer += "\nAnything that changes or sends something waits for your approval."
        if !notes.isEmpty { answer += "\n" + notes.joined(separator: " ") }
        return answer
    }
}

/// Everything the builder reads. `live(reader:)` reads the app; tests pass fixtures.
///
/// Cached state only, never a probe: a manifest is built on the path the user's turn sits on,
/// and a `gws` launch or a permission prompt in that path is a stall. `VoiceCapabilitySnapshot`
/// already publishes the same answers for the voice path, and this reads what it published.
struct AgentCapabilityInputs: Sendable {
    struct Switches: Sendable, Equatable { var memory, schedules, knowledgeTools, skills: Bool }
    struct Consent: Sendable, Equatable { var knowledgeGraphCloud, filesCloud: Bool }
    /// Registry snapshot, all sources, up to `.privileged`.
    var tools: [AgentTool]
    var switches: Switches
    var consent: Consent
    var workspace: VoiceCapabilitySnapshot.WorkspaceStatus
    /// Google tools that are connected but lack one thing (an unticked permission, Full Disk
    /// Access for mail), each with its plain sentence. Empty means no known gap (PL-09).
    var workspaceGaps: [String: String] = [:]
    /// `nil` means this process has not measured it, and unknown must not become a denial.
    var accessibilityGranted: Bool?
    var fileIndexAvailable: Bool
    var reader: AgentCapabilityManifest.Reader
    var mcpMaxRisk: AgentRisk = .send

    /// Every switch on, every grant present, a signed-in account. For a self-test whose
    /// subject is the catalogue rather than this Mac, and for the parity check: one input
    /// value, every gate open, so what the manifest answers is the roster and nothing else.
    @MainActor
    static func allEnabled(
        tools: [AgentTool], reader: AgentCapabilityManifest.Reader
    ) -> Self {
        Self(
            tools: tools,
            switches: Switches(memory: true, schedules: true, knowledgeTools: true, skills: true),
            consent: Consent(knowledgeGraphCloud: true, filesCloud: true),
            workspace: .signedIn(method: "fixture"),
            accessibilityGranted: true,
            fileIndexAvailable: true,
            reader: reader)
    }

    @MainActor
    static func live(reader: AgentCapabilityManifest.Reader, service: AgentService = .shared) -> AgentCapabilityInputs {
        // The production planner builds from these inputs, not Runtime.current.
        // Keep a fixture turn independent of this Mac's grants and account state.
        if AppRuntimeEnvironment.isSelfTestActive,
           var fixture = AgentCapabilityManifestBuilder.inputsOverrideForTesting {
            fixture.reader = reader
            return fixture
        }
        let workspace: VoiceCapabilitySnapshot.WorkspaceStatus
        if service.isProbing {
            workspace = .checking
        } else if !service.hasCachedAuthStatus {
            workspace = .unknown
        } else {
            workspace = VoiceCapabilitySnapshot.WorkspaceStatus.cached(service.authState, isProbing: false)
        }
        return AgentCapabilityInputs(
            tools: AgentToolRegistry.shared.tools(upTo: .privileged),
            switches: Switches(
                memory: MemorySnapshotCache.shared.isEnabled,
                schedules: Settings.shared.agentSchedulesEnabled,
                knowledgeTools: KnowledgeToolGate.isAvailable,
                skills: SkillToolGate.isAvailable),
            consent: Consent(
                knowledgeGraphCloud: Settings.shared.knowledgeGraphCloudConsent,
                filesCloud: UserDefaults.standard.bool(forKey: IndexedFoldersStore.cloudConsentKey)),
            workspace: workspace,
            workspaceGaps: service.workspaceGaps,
            accessibilityGranted: Permissions.hasAccessibility,
            fileIndexAvailable: LiveFileRetrieval().isAvailable,
            reader: reader)
    }
}
