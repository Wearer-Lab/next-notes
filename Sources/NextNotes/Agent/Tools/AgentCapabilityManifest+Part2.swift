import Foundation

enum AgentCapabilityManifestBuilder {
    /// Native registry tools the planner has never been offered. Preserves today's behaviour
    /// exactly (the old 63-id allowlist minus these == the old 63); widening it is a separate
    /// decision measured by `--selftest-toolloop-live`, not a side effect of this task.
    ///
    /// Verified on 2026-09-26 against `AgentToolRegistry.shared.tools(upTo: .send)`: the set is
    /// that list minus the allowlist `--selftest-capability-manifest` pins, and every id here is
    /// genuinely registered. `filesystem.delete` and `browser.purchase` are not listed because
    /// the `.send` ceiling already excludes them — the two lists are the same fact, and only
    /// one of them is written down. The ACP and Codex-handoff tools are not listed either: they
    /// are never registered (a local `AgentTool` value, or `.privileged`), so naming them here
    /// would be a claim about ids that do not exist.
    static let nativePlannerExclusions: Set<String> = [
        "computer.scroll", "computer.drag", "computer.double_click", "computer.right_click",
        "computer.wait_for", "shell.status", "shell.cancel", "browser.download",
        "browser.cdp_status", "browser.relaunch_debug", "browser.read_page", "browser.wait",
    ]

    /// Always selected (today's `coreToolIDs`), when allowed.
    ///
    /// The floor for a turn that named no class at all, so it is deliberately narrow: a core
    /// id is in **every** turn's schema whatever the turn is about, so an id here is a tool
    /// offered to a question it has nothing to do with. `search_email` was one until
    /// 2026-09-26, and the live eval measured what that costs — a YouTube request called
    /// `search_email(query: "Cortech latest video")` beside `browser.navigate`, and "what did
    /// Sarah say about the budget" called `search_email(query: "from:sarah subject:budget")`
    /// and leaked the call as its answer. Mail is a whole class the lexicon selects, from
    /// "email", "mail", "inbox", "gmail", "unread", "sender", "reply", "draft" or a newsletter,
    /// and a class that is selected is selected whole — so nothing about mail is lost by
    /// taking the id out of the floor. Nothing is lost from `allowed` either: `coreIDs` decides
    /// what the model is *shown*, and the execution allowlist, the refusal guard, "what can
    /// you do" and the direct-intent shortcut all read `allowed`, which is the parity set.
    static let coreIDs: Set<String> = [
        "get_agenda", "filesystem.search", "filesystem.find", "filesystem.tree",
        "filesystem.reveal", "computer.active_app", "computer.open_app", "browser.navigate",
    ]

    /// The two tools that read the indexed folders rather than the disk.
    static let fileIndexToolIDs: Set<String> = [FileToolCatalogue.findID, FileToolCatalogue.treeID]

    /// The tools that read the indexed folders rather than the disk, and the two graph reads.
    static let cloudRestrictedIDs: Set<String> = [
        FileToolCatalogue.findID, FileToolCatalogue.treeID, "expand_node", "timeline",
    ]

    /// Tokens the catalogue may spend, by reader. A 4,096-token window is Apple's floor and the
    /// worst case a manifest is ever fitted for; a local GGUF has room for more.
    static func catalogueBudget(for reader: AgentCapabilityManifest.Reader) -> Int {
        reader.contextTokens <= 4_096 ? 700 : 1_600
    }

    /// P1-01's `RealtimeAgent.toolGatesForTesting`, replaced: a self-test hands the builder an
    /// `AgentCapabilityInputs` instead of four booleans, which is what lets a fixture carry
    /// consent, readiness and a reader as well as the switches. Nil in production, and read
    /// only under `SelfTest.isRunning`, so a stray assignment cannot change a real turn's
    /// roster.
    @MainActor
    static var inputsOverrideForTesting: AgentCapabilityInputs?

    /// Characters per token, the same estimate the budget's own fallback uses.
    static let charactersPerToken = 4

    static func estimatedTokens(_ text: String) -> Int {
        (text.count + charactersPerToken - 1) / charactersPerToken
    }

    // MARK: - Intent

    /// The class a tool belongs to. By namespace, then by id for Workspace.
    static func intent(for tool: AgentTool) -> AgentIntentClass {
        switch tool.namespace {
        case .workspace:
            switch tool.id {
            case "get_agenda", "create_event": return .calendar
            case "search_email", "draft_email", "send_email", "reply_email", "read_email":
                return .mail
            case "find_drive_files", "read_doc", "create_doc", "append_doc", "upload_to_drive":
                return .drive
            default: return .drive
            }
        case .meeting: return .meetings
        case .knowledge: return .knowledge
        case .schedule: return .reminders
        case .memory: return .memory
        case .filesystem: return .files
        case .computer: return .screen
        case .browser: return .browser
        case .shell: return .shell
        case .skills: return .skills
        case .github, .notion, .slack, .mcp: return .integrations
        }
    }

    /// A deterministic lexicon. Extend the table; remove a row only when a word has been
    /// measured selecting a class it does not mean. Every row added needs a fixture in
    /// `--selftest-capability-manifest`, because a lexicon that is never tested is a lexicon
    /// that silently stops selecting — and every row removed needs one too, since a word that
    /// stops selecting is as silent as one that never did.
    ///
    /// Word-bounded alternatives, applied to the lowercased request after "to-do"/"e-mail" are
    /// normalised. A miss is not fatal — the allowlist still executes any allowed tool and a
    /// wrong-class call widens the next round — but a miss costs a narrower schema, so the
    /// table is where the eval's `MISSED_TOOL` rows get answered. A *hit* that means nothing
    /// is worse than a miss: it widens the schema for a turn the word never described, which
    /// is how a browser request was handed `computer.open_url`. So a word that two classes
    /// both use does not go in the table; `namesKnownApp` is how the screen class is reached
    /// by a name rather than by a verb.
    static let lexicon: [AgentIntentClass: [String]] = [
        .calendar: [
            "calendar", "calendars", "agenda", "event", "events", "booked", "busy",
            "am i free", "what do i have", "free at",
            // "schedule" means a reminder when a reminder is what is being asked for, and
            // the negative lookahead is how one word means two different capabilities.
            "schedul(e|ed|ing)?(?!\\s+(a|an|me|my|it|them)?\\s*(reminder|reminders|task|tasks|to\\b|to-do))",
            "meetings?\\s+(today|tomorrow|this week|next)",
        ],
        .mail: [
            "e?mails?", "inbox", "gmail", "unread", "messages? from", "sender", "senders",
            "repl(y|ied|ies)", "draft", "drafts", "newsletter",
        ],
        .drive: ["drive", "google docs?", "sheets?", "slides?", "shared with me"],
        .files: [
            "files?", "folders?", "documents?", "docs?", "pdf", "projects?",
            "desktop", "downloads", "repo", "repos", "repository", "repositories",
        ],
        .meetings: [
            "meetings?", "call (with|yesterday|earlier)", "calls (with|yesterday|earlier)",
            "transcript", "transcripts", "action items?", "decid(e|ed|es|ing)", "decision",
            "decisions", "[a-z']+ said", "minutes",
        ],
        .knowledge: [
            "what did (we|i|they)", "last time", "remind me what", "notes? (about|from|on)",
            "history", "(summari[sz]e|everything).*(know|about me)", "did we say",
        ],
        .reminders: [
            "remind", "reminds", "reminder", "reminders", "reminding", "todo", "to do list",
            "to-do", "tasks?", "routine", "routines",
            "every (day|night|morning|evening|week|weekend|monday|tuesday|wednesday|thursday|friday|saturday|sunday)",
            "alarm", "alarms",
        ],
        .memory: [
            "remember", "remembers", "forget", "forgets", "about me", "who am i",
            "my (name|brother|sister|wife|husband|partner|job|email address)",
        ],
        .screen: [
            // No bare "open". It introduces a site ("open youtube"), an app ("open Slack")
            // and a file ("open the pricing document") equally, so on its own it selected
            // the whole screen class for almost every request — and `computer.open_url` then
            // won a YouTube request from `browser.navigate` (A02, WRONG_TOOL, 2026-09-26).
            // P1-13's own lesson applies to a table: a word that means two capabilities is
            // not evidence of either. An app named by name is the evidence, and that is
            // `namesKnownApp` below rather than a second list of app names here.
            "launch", "click", "type", "press", "app", "apps",
            "application", "applications", "window", "windows", "frontmost", "screen",
            "screens", "quit", "menus?", "buttons?",
        ],
        .browser: [
            "website", "web sites?", "web ?pages?", "page", "pages", "url", "browser",
            "chrome", "safari", "youtube", "google (it|for)", "search (the web|online|for)",
        ],
        .shell: ["terminal", "shell", "command line", "run the command", "run a command"],
        .skills: ["skill", "skills"],
    ]

    /// What the request is about. `toolNames` adds the connected-app class: a registered MCP
    /// server's own name, and any word of four letters or more in an MCP tool's name.
    static func intents(in request: String, toolNames: [String] = []) -> Set<AgentIntentClass> {
        let text = normalized(request)
        guard !text.isEmpty else { return [] }
        var matched: Set<AgentIntentClass> = []
        for (intent, alternatives) in lexicon {
            if alternatives.contains(where: { matches(text, $0) }) { matched.insert(intent) }
        }
        if AgentAccountRead.requestsProjectMemoryRead(request) { matched.insert(.memory) }
        if namesKnownApp(text) { matched.insert(.screen) }
        if looksLikeURL(text) { matched.insert(.browser) }
        if mentionsConnectedApp(text, toolNames: toolNames) { matched.insert(.integrations) }
        // Calendar and named-speaker past questions already have shared question routes.
        // Reuse them when the lexicon found no source; explicit mail/files/etc stay chosen.
        if matched.isEmpty,
           let question = AgentDirectIntent.questionRoute(in: request, readyIntents: [.calendar, .meetings]) {
            matched.insert(question)
        }
        return matched
    }

    /// Whether the sentence asks to open a named application — the signal the bare verb
    /// "open" used to be.
    ///
    /// `AgentDirectIntent` holds the only list of app names in the tree and already decides
    /// "this sentence opens an app rather than a page", so this asks it rather than keeping a
    /// second copy of the names that could disagree. A page beside the app still counts
    /// ("open Chrome and go to youtube.com" is a screen request as well as a browser one); a
    /// page on its own does not ("open youtube and play the latest Cortech video"), which is
    /// the half that was wrong.
    ///
    /// Asked with the shortcut's looser sentence rule, because this is a narrower question:
    /// not "is this whole sentence one open action" but "does it name an app to open", so a
    /// second step in the sentence does not hide the app behind it.
    static func namesKnownApp(_ text: String) -> Bool {
        switch AgentDirectIntent.parse(text, wholeSentence: false) {
        case .openApp: return true
        case .openURL(_, let app): return app != nil
        case .locate, .none: return false
        }
    }

    /// The two spellings that would otherwise be missed, applied before the table runs.
    static func normalized(_ request: String) -> String {
        var text = request.lowercased()
        for (from, to) in [("to-do", "todo"), ("to do", "todo"), ("e-mail", "email")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        return text
    }

    /// Whether the lowercased request contains one lexicon alternative as a whole word.
    static func matches(_ text: String, _ alternative: String) -> Bool {
        guard let regex = bounded(alternative) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Word boundaries around one alternative, without doubling a boundary it already carries.
    static func bounded(_ alternative: String) -> NSRegularExpression? {
        // Built once per call site in practice: the table is small and this runs on a
        // background-free path, so a cache would be noise. `NSRegularExpression` is the
        // system's, so `\b` means what the rest of the tree's regexes mean by it.
        let core = alternative.hasSuffix("\\b") ? String(alternative.dropLast(2)) : alternative
        let pattern = "\\b(?:" + core + ")\\b"
        // A malformed alternative is a typo in the table, not a reason to answer wrongly:
        // fall back to a pattern that matches nothing.
        return try? NSRegularExpression(pattern: pattern)
    }

    static func looksLikeURL(_ text: String) -> Bool {
        if text.contains("www.") { return true }
        guard let regex = try? NSRegularExpression(
            pattern: "\\b[a-z0-9-]+\\.(com|org|net|io|co|dev|app|ai|edu|gov)\\b") else {
            return false
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func mentionsConnectedApp(_ text: String, toolNames: [String]) -> Bool {
        for name in ["github", "slack", "notion", "linear", "jira"] where text.contains(name) {
            return true
        }
        guard !toolNames.isEmpty else { return false }
        for name in toolNames {
            for word in name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                guard word.count >= 4 else { continue }
                if matches(text, String(word)) { return true }
            }
        }
        return false
    }

    // MARK: - Build

    static func build(
        _ inputs: AgentCapabilityInputs, request: String,
        previousRequest: String? = nil, maxRisk: AgentRisk = .send
    ) -> AgentCapabilityManifest {
        let candidates = admitted(inputs, maxRisk: maxRisk)
        let ready = candidates.filter { $0.readiness.isReady }
        let unavailable = candidates.filter { !$0.readiness.isReady }

        var matched = intents(in: request, toolNames: toolNames(inputs.tools))
        // A short or anaphoric turn ("those", "yes", "do it") says nothing about capability on
        // its own; the previous request is what it means. `previousRequest` is the earlier turn
        // the caller passed, never the same string again.
        if matched.isEmpty || isShortOrAnaphoric(request) {
            if let previousRequest {
                matched.formUnion(intents(in: previousRequest, toolNames: toolNames(inputs.tools)))
            }
        }
        // A question about what was decided and a question about the past are the same
        // question asked two ways, and the tools that answer them are the same tools.
        if matched.contains(.knowledge) { matched.insert(.meetings) }
        if matched.contains(.meetings) { matched.insert(.knowledge) }

        let core = ready.filter { coreIDs.contains($0.id) }
        let chosen = ready.filter { matched.contains($0.intent) }
        var selected = dedupe(core + chosen).sorted { $0.id < $1.id }
        // The classes this turn was *asked about*, which is not the same as the classes the
        // core set happens to touch: `coreIDs` is a handful of ids, and a class reaching the
        // schema because one of its members is a core id says nothing about the request. A
        // matched class is whole; an unmatched class is not, and `ruleLines()` reads this
        // rather than guessing from the ids.
        let intents = matched

        let budget = catalogueBudget(for: inputs.reader)
        var compact = false
        var estimate = estimatedTokens(catalogue(selected, compact: false))
        if estimate > budget {
            compact = true
            estimate = estimatedTokens(catalogue(selected, compact: true))
        }
        if estimate > budget {
            // Core entries whose class the request did not match go first: they are a floor
            // for a request that named nothing, not an answer to one that did. A matched class
            // is never truncated — P1-10's per-round token check handles the overflow instead.
            let trimmed = selected.filter { matched.contains($0.intent) || coreIDs.contains($0.id) }
            let droppedCore = selected.filter { !trimmed.contains($0) && coreIDs.contains($0.id) }
            if !droppedCore.isEmpty {
                selected = trimmed
                estimate = estimatedTokens(catalogue(selected, compact: true))
                if estimate > budget {
                    Log.agent.info("manifest over budget: \(estimate) tokens")
                }
            }
        }
        return AgentCapabilityManifest(
            reader: inputs.reader, maxRisk: maxRisk,
            allowed: ready, unavailable: unavailable, selected: selected,
            selectedIntents: intents, compactCatalogue: compact, catalogueTokens: estimate)
    }

    static func catalogue(
        _ entries: [AgentCapabilityManifest.Entry], compact: Bool
    ) -> String {
        AgentCapabilityManifest.renderCatalogue(entries, compact: compact)
    }

    static func dedupe(_ entries: [AgentCapabilityManifest.Entry]) -> [AgentCapabilityManifest.Entry] {
        var seen: Set<String> = []
        return entries.filter { seen.insert($0.id).inserted }
    }

    /// Whether a turn says nothing about capability on its own. Short is one test; anaphora is
    /// the other, and the words are matched whole so "what is it about" is not a pronoun —
    /// reading it as one would union the previous turn's classes into a question that named
    /// its own, which is a wider schema than the request asked for.
    static let anaphors = [
        "those", "them", "it", "that one", "the last one", "yes", "do it", "go on", "again",
    ]
    static func isShortOrAnaphoric(_ request: String) -> Bool {
        let text = request.lowercased()
        if text.split(whereSeparator: \.isWhitespace).count <= 6 { return true }
        return anaphors.contains { matches(text, $0) }
    }

    static func toolNames(_ tools: [AgentTool]) -> [String] {
        tools.filter { $0.source == .mcp || $0.source == .composio }.map(\.id)
    }

    // MARK: - The filters, in the order they are written down

    /// Every tool this turn could use, with its readiness decided. Two lists out of one pass:
    /// ready and not-yet.
    static func admitted(
        _ inputs: AgentCapabilityInputs, maxRisk: AgentRisk
    ) -> [AgentCapabilityManifest.Entry] {
        var entries: [AgentCapabilityManifest.Entry] = []
        let natives = inputs.tools.filter { $0.source == .native }
        let nativeIDs = Set(natives.map(\.id))
        let nativeNames = Set(natives.map { $0.name.lowercased() })
        for tool in inputs.tools where tool.risk <= maxRisk {
            switch tool.source {
            case .native:
                if nativePlannerExclusions.contains(tool.id) { continue }
            case .mcp, .composio:
                // Third-party text never enters the planner above `.send`, and never shadows
                // a native implementation of the same capability. "Same capability" is the
                // tool's *name*: an MCP Gmail search arrives as `workspace.search_email`, and
                // the id comparison alone would let it through beside the native one.
                if tool.risk > inputs.mcpMaxRisk { continue }
                if nativeIDs.contains(tool.id) { continue }
                if nativeNames.contains(tool.name.lowercased()) { continue }
            case .acp:
                continue
            }
            guard passes(tool, inputs) else { continue }
            entries.append(entry(for: tool, inputs: inputs))
        }
        return entries.sorted { $0.id < $1.id }
    }

    /// The four switches and the two consents. Mirrors today's gates exactly; the knowledge
    /// pair is `KnowledgeToolGate.isAvailable` read as it stands, so P1-17 changes the rule in
    /// one place rather than in a second copy here.
    static func passes(_ tool: AgentTool, _ inputs: AgentCapabilityInputs) -> Bool {
        switch tool.namespace {
        case .memory: guard inputs.switches.memory else { return false }
        case .schedule: guard inputs.switches.schedules else { return false }
        case .knowledge: guard inputs.switches.knowledgeTools else { return false }
        case .skills: guard inputs.switches.skills else { return false }
        default: break
        }
        if inputs.reader.isCloud {
            if cloudRestrictedIDs.contains(tool.id) {
                if tool.id == "expand_node" || tool.id == "timeline" {
                    guard inputs.consent.knowledgeGraphCloud else { return false }
                } else {
                    guard inputs.consent.filesCloud else { return false }
                }
            }
        }
        return true
    }

    /// Cached state only. Nothing here launches a process, prompts for a permission, or waits.
    static func entry(
        for tool: AgentTool, inputs: AgentCapabilityInputs
    ) -> AgentCapabilityManifest.Entry {
        makeEntry(for: tool, readiness: readiness(for: tool, inputs: inputs))
    }

    /// One entry for one tool with nothing to wait for. What a caller holding a roster of ids
    /// rather than a set of inputs needs — the refusal guard's id-set entry point — and what
    /// keeps the alias, intent and description rules in one place for it to inherit.
    static func readyEntry(for tool: AgentTool) -> AgentCapabilityManifest.Entry {
        makeEntry(for: tool, readiness: .ready)
    }

    static func makeEntry(
        for tool: AgentTool, readiness: AgentCapabilityManifest.Readiness
    ) -> AgentCapabilityManifest.Entry {
        let source = tool.source
        return AgentCapabilityManifest.Entry(
            id: tool.id,
            aliases: aliases(for: tool),
            namespace: tool.namespace,
            intent: intent(for: tool),
            source: source,
            risk: tool.risk,
            executionMode: tool.executionMode,
            modelDescription: description(for: tool, source: source),
            parameters: tool.parameters,
            readiness: readiness,
            userPhrase: userPhrase(for: intent(for: tool)))
    }

    /// The spellings the registry resolves to this tool. The canonical id is never repeated
    /// here: `entry(named:)` checks it first.
    static func aliases(for tool: AgentTool) -> [String] {
        var out: [String] = []
        if tool.namespace != .workspace {
            out.append("\(tool.namespace.rawValue).\(tool.name)")
        } else {
            out.append("workspace.\(tool.name)")
        }
        if tool.namespace == .filesystem,
           FileToolCatalogue.aliasIDs.contains(tool.name) {
            out.append("files.\(tool.name)")
        }
        if tool.source == .mcp || tool.source == .composio {
            out.append("mcp.\(tool.name)")
        }
        return out.filter { $0 != tool.id }
    }

    /// Third-party text, sanitized. An MCP description is written by a stranger and is read
    /// by a model that will also be asked to call it, so the shape a prompt line may not
    /// have — angle brackets, backticks, newlines — is removed rather than trusted.
    static func sanitize(_ text: String, cap: Int = 160) -> String {
        var out = text
        for character in ["<", ">", "`", "\n", "\r", "\t"] {
            out = out.replacingOccurrences(of: character, with: " ")
        }
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(out.prefix(cap))
    }

    static func description(for tool: AgentTool, source: AgentToolSource) -> String {
        let sanitized = sanitize(tool.description)
        switch source {
        case .mcp, .composio: return "(connected app) " + String(sanitized.prefix(140))
        case .native, .acp: return sanitized
        }
    }

    static func userPhrase(for intent: AgentIntentClass) -> String {
        AgentCapabilityManifest.phrases(for: intent).first ?? "this Mac"
    }

    static func readiness(
        for tool: AgentTool, inputs: AgentCapabilityInputs
    ) -> AgentCapabilityManifest.Readiness {
        switch tool.namespace {
        case .workspace:
            if let gap = inputs.workspaceGaps[tool.id] { return .needsSetup(gap) }
            switch inputs.workspace {
            case .signedIn:
                return .ready
            case .unknown, .checking: return .ready
            case .notInstalled, .needsOAuthClient, .signedOut, .failed:
                return .needsSetup(InputsText.workspaceSetup)
            }
        case .computer:
            if accessibilityTools.contains(tool.id), inputs.accessibilityGranted == false {
                return .needsPermission(InputsText.accessibilitySetup)
            }
        case .filesystem:
            if fileIndexToolIDs.contains(tool.id), !inputs.fileIndexAvailable {
                return .needsSetup(InputsText.fileIndexSetup)
            }
        default:
            break
        }
        // A cloud reader's own consent is the gate above, not a second statement of it here:
        // two copies of one rule is the drift this file exists to remove, and a tool that was
        // admitted is ready by definition.
        return .ready
    }

    /// The computer tools that need the Accessibility grant, from the task's list.
    static let accessibilityTools: Set<String> = [
        "computer.click", "computer.type", "computer.press_key", "computer.set_text",
        "computer.inspect_ui", "computer.focus", "computer.get_selection",
    ]

    /// One sentence per missing thing, in a person's words. They reach the app's own prose —
    /// the grounding sentence and "what can you do" — never a prompt's tool list, and they
    /// name no id.
    enum InputsText {
        static let workspaceSetup =
            "Email, calendar and Drive need Google connected in Settings ▸ Workspace."
        static let accessibilitySetup =
            "Working with apps needs Accessibility for this app in System Settings ▸ Privacy."
        static let fileIndexSetup =
            "Add a folder in Settings ▸ Files so I can search it."
        static let graphConsent =
            "An online model may not read the life map. Allow that in Settings ▸ Knowledge."
        static let filesConsent =
            "An online model may not see your folder and file names. Allow that in Settings ▸ Knowledge."
    }
}

extension AgentCapabilityManifest.Reader {
    /// The conversational frontend's reader: Apple's on-device model, whose window the
    /// provider itself reports (4,096 on the first generation, 8,192 measured since).
    static let voiceFrontend = AgentCapabilityManifest.Reader(
        provider: .appleFoundation, displayName: "Apple",
        contextTokens: FoundationModelLLMProvider().contextTokens)

    /// The reader bound to the turn in flight. `runPlannedTurn` publishes the provider it
    /// resolved, so the refusal guard, the grounding and the voice gates size themselves for
    /// the model that will actually see the prompt rather than for a guess.
    ///
    /// Falls back to the app's own runtime when nothing has published — a voice gate asked
    /// outside a turn, for instance.
    @MainActor static var agentRole: AgentCapabilityManifest.Reader {
        if let published = AgentCapabilityManifestRuntime.publishedReader { return published }
        // The same read `LLMProviders.make` does for `.appLLM`, so the fallback names the file
        // the runtime will load rather than the built-in that shipped this release.
        let provider = LlamaLLMProvider(modelName: InstalledModelLibrary.shared.activeModel?.displayName)
        return AgentCapabilityManifest.Reader(
            provider: provider.id, displayName: provider.displayModelName,
            contextTokens: provider.contextTokens)
    }
}

/// The per-turn state a manifest cannot carry in itself: which reader the turn resolved, and
/// the one cache every out-of-turn reader shares.
///
/// `current()` is called from the grounding publish, the voice gates, the refusal guard and
/// the direct-intent shortcut — none of which may pay for a registry walk on a user's turn,
/// and none of which can await. So the build is cached by a fingerprint of everything it
/// reads, and a turn that changes one of them gets a new value on the next call. The
/// fingerprint is the cache key *and* the invalidation: a reader built from a stale key would
/// be a second roster, which is the thing this whole type exists to prevent.
/// The last manifest any build produced, for the readers that run without the main actor.
///
/// A lock rather than an actor for the same reason `AgentGroundingCache` and
/// `MemorySnapshotCache` are: the prompt builders are `nonisolated` and cannot await, and the
/// facts they need are the ones a build already decided. It holds prose, not ids, so the
/// reader needs neither the registry nor an actor to render it.
final class AgentCapabilityMirror: @unchecked Sendable {
    static let shared = AgentCapabilityMirror()

    let lock = NSLock()
    var manifest: AgentCapabilityManifest?

    func publish(_ value: AgentCapabilityManifest) {
        lock.lock()
        defer { lock.unlock() }
        manifest = value
    }

    /// Empty before anything has been built: a prompt that has not asked may say nothing
    /// about what is reachable, and must never claim a capability nobody has confirmed.
    var current: AgentCapabilityManifest? {
        lock.lock()
        defer { lock.unlock() }
        return manifest
    }
}

@MainActor
enum AgentCapabilityManifestRuntime {
    /// Published by `runPlannedTurn` immediately after its single provider resolution.
    static var publishedReader: AgentCapabilityManifest.Reader?

    struct CacheKey: Equatable {
        let switches: AgentCapabilityInputs.Switches
        let consent: AgentCapabilityInputs.Consent
        let workspace: VoiceCapabilitySnapshot.WorkspaceStatus
        let workspaceGaps: [String: String]
        let accessibilityGranted: Bool?
        let fileIndexAvailable: Bool
        let registryCount: Int
        let reader: AgentCapabilityManifest.Reader
    }

    static var cachedKey: CacheKey?
    static var cachedManifest: AgentCapabilityManifest?

    static func publish(_ manifest: AgentCapabilityManifest) {
        AgentCapabilityMirror.shared.publish(manifest)
    }

    /// The manifest for a reader, from the app's own state. Cached by fingerprint; the
    /// registry walk and the two `UserDefaults` reads happen only when something moved.
    static func current(reader: AgentCapabilityManifest.Reader) -> AgentCapabilityManifest {
        if let override = AgentCapabilityManifestBuilder.inputsOverrideForTesting, AppRuntimeEnvironment.isSelfTestActive {
            return override.manifest(request: "")
        }
        let live = AgentCapabilityInputs.live(reader: reader)
        let key = CacheKey(
            switches: live.switches, consent: live.consent, workspace: live.workspace,
            workspaceGaps: live.workspaceGaps,
            accessibilityGranted: live.accessibilityGranted,
            fileIndexAvailable: live.fileIndexAvailable,
            registryCount: live.tools.count, reader: live.reader)
        if let cachedKey, cachedKey == key, let cachedManifest { return cachedManifest }
        let manifest = AgentCapabilityManifestBuilder.build(live, request: "")
        cachedKey = key
        cachedManifest = manifest
        publish(manifest)
        return manifest
    }

    /// A test that needs a manifest with a particular reader to go through the same cache.
}

extension AgentCapabilityManifest {
    /// The manifest for this reader, right now, from the app's own state. What every caller
    /// outside a planner turn reads: the grounding publish, the voice gates, the refusal
    /// guard, the direct-intent shortcut. A turn builds its own with the request in hand and
    /// never comes here — the ranking is per request, and an empty one is the wrong answer
    /// to "what's on my calendar".
    @MainActor
    static func current(reader: AgentCapabilityManifest.Reader = .agentRole) -> AgentCapabilityManifest {
        AgentCapabilityManifestRuntime.current(reader: reader)
    }
}

extension AgentCapabilityInputs {
    /// The manifest these inputs describe. Named so the override above reads as what it is:
    /// inputs in, one manifest out.
    func manifest(request: String) -> AgentCapabilityManifest {
        AgentCapabilityManifestBuilder.build(self, request: request)
    }
}
