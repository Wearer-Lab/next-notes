import Foundation
import Observation

/// Which execution harness a turn should use. Settings is only the default when history
/// is empty — an explicit name in the utterance always wins.
enum AgentHarnessID: String, Codable, Sendable, CaseIterable {
    case local
    case claude
    case codex
    case qwen
    case opencode

    var backend: AgentBackendKind { self == .local ? .local : .acp }

    var acpCLI: String {
        switch self {
        case .local: ""
        case .claude: "claude"
        case .codex: "codex"
        case .qwen: "qwen"
        case .opencode: "opencode"
        }
    }

    var displayName: String {
        switch self {
        case .local: "local tools"
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .qwen: "Qwen Code"
        case .opencode: "OpenCode"
        }
    }

    var usingLine: String {
        self == .local ? "Using local tools" : "Using \(displayName)"
    }
}

/// Which external app, if any, an utterance belongs to. Distinct from the manifest's
/// `AgentIntentClass`, which is what a request is *about* — P1-03 needed that name, and two
/// types in one module may not share it. The raw values are unchanged, so a stored decision
/// from a build before the rename still decodes.
enum AgentHarnessClass: String, Codable, Sendable {
    case stayLocal
    case coding
    case general
}

/// What the "Writing code" / "Controlling your Mac" rows say about a turn nobody named an
/// app for.
enum AgentHarnessRoleDecision: Equatable, Sendable {
    /// Hand it to this app.
    case app(AgentHarnessID)
    /// The person chose a model rather than an app, or the work cannot leave this Mac.
    case keepHere
    /// Nobody has chosen; the older backend setting still answers.
    case unset
}

enum AgentHarnessSource: String, Codable, Sendable {
    case explicit
    case history
    case session
    case settings
}

struct AgentHarnessChoice: Equatable, Sendable {
    var id: AgentHarnessID
    var source: AgentHarnessSource
    var available: Bool
    /// Kept so existing memberwise inits still compile. The router never sets this
    /// — a missing CLI is `needsACPConfirmation`, not a silent local run.
    var fallbackToLocal: Bool = false
    var needsACPConfirmation: Bool = false
    var note: String

    var backend: AgentBackendKind { id.backend }
    var acpCLI: String { id.acpCLI }
    var usingLine: String { id.usingLine }
}

struct AgentHarnessMemory: Codable, Sendable, Equatable {
    var snippet: String
    var intentClass: String
    var harnessID: String
    var at: Date
}

/// Picks Local vs an ACP coding CLI per request. Calendar, mail, Drive, Docs and
/// click/type stay local unless the user named a harness.
@MainActor
@Observable
final class AgentHarnessRouter {
    static let shared = AgentHarnessRouter()

    private(set) var lastChoice: AgentHarnessChoice?
    private var entries: [AgentHarnessMemory] = []
    private var lastCodingID: AgentHarnessID?
    private var persistEnabled = true
    /// Self-tests inject a PATH answer so a missing CLI can be simulated on a
    /// machine that already has one installed.
    var availabilityProbe: ((String) -> Bool)?

    static var fileURL: URL {
        if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-settings-sheet" {
            let root = SelfTest.checkedSettingsFixturePath(FileManager.default.temporaryDirectory
                .appendingPathComponent("NextNotesSelfTest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))
            return SelfTest.checkedSettingsFixturePath(root.appendingPathComponent("agent-harness-history.json"))
        }
        return AppIdentity.applicationSupportDirectory.appendingPathComponent("agent-harness-history.json")
    }

    private init() {
        if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag != "--selftest-settings-sheet" {
            persistEnabled = false
            return // Every diagnostic stays isolated BEFORE any owner history lookup.
        }
        entries = Self.load()
        if let last = entries.last(where: { $0.intentClass == AgentHarnessClass.coding.rawValue }),
           let id = AgentHarnessID(rawValue: last.harnessID), id != .local {
            lastCodingID = id
        }
    }

    func choose(for text: String) -> AgentHarnessChoice {
        let choice: AgentHarnessChoice
        if let named = Self.explicitHarness(in: text) {
            choice = finalize(named, source: .explicit)
        } else if Settings.shared.agentBackend == .acp {
            choice = finalize(
                Self.settingsHarness(
                    for: text,
                    roles: ModelRoleStore.shared,
                    acpBackendID: Settings.shared.acpBackendID
                ),
                source: .settings
            )
        } else {
            choice = finalize(.local, source: .settings)
        }
        // A remembered phrase must not silently choose a coding harness for an
        // unrelated voice request. Only the user's explicit name or Settings
        // selects one; history remains an audit of those choices.
        if choice.source == .explicit, choice.id != .local {
            record(choice, snippet: text, intent: .coding)
        }
        if choice.needsACPConfirmation {
            ACPConfirmationGate.shared.offer(choice, utterance: text)
        }
        return choice
    }

    func record(_ choice: AgentHarnessChoice, snippet: String, intent: AgentHarnessClass) {
        lastChoice = choice
        guard choice.id != .local else { return }
        lastCodingID = choice.id
        let entry = AgentHarnessMemory(
            snippet: snippet.trimmingCharacters(in: .whitespacesAndNewlines),
            intentClass: intent.rawValue,
            harnessID: choice.id.rawValue,
            at: Date()
        )
        entries.append(entry)
        if entries.count > 80 { entries = Array(entries.suffix(80)) }
        save()
    }

    /// Self-tests must not wipe the user's on-disk history.
    func resetForTesting() {
        persistEnabled = false
        entries = []
        lastChoice = nil
        lastCodingID = nil
        availabilityProbe = nil
        ACPConfirmationGate.shared.resetForTesting()
    }

    func restorePersistence() {
        if AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag != "--selftest-settings-sheet" {
            resetForTesting(); return
        }
        persistEnabled = true
        availabilityProbe = nil
        entries = Self.load()
    }

    /// What Settings ▸ Agent's job rows say about where an unnamed turn should run.
    ///
    /// `.keepHere` is not the same as `.unset`, and conflating them was a real bug: someone
    /// who deliberately set "Writing code" to a model on this Mac still had the turn handed
    /// to an external CLI, because a role that named no app read exactly like a role nobody
    /// had ever touched.
    static func roleDecision(
        for text: String,
        roles: ModelRoleStore
    ) -> AgentHarnessRoleDecision {
        // Never the coding route. This router hands a task to a coding agent in a project
        // folder, which is not what "click the Save button" is. When that job is pointed at
        // Codex it goes to Codex's screen-driving helper instead, through
        // `CodexComputerUse.route` on the turn itself; otherwise Next Notes' own computer
        // tools do it here. Either way, not down this path.
        if ModelRoleStore.role(forUtterance: text) == .computerUse { return .keepHere }
        // An untouched row must not overrule a backend the person configured earlier.
        guard roles.hasExplicitChoice(for: .coding) else { return .unset }
        // A named app that is not installed falls back to this Mac, like everywhere else in
        // the roles screen — not to a different CLI, and not to an "isn't installed" card.
        if let harness = roles.codingHarness { return .app(harness) }
        return .keepHere
    }

    /// The harness a turn gets when the person did not name one in the utterance: the job
    /// rows first, the older backend setting second. Pure, so the self-test can drive every
    /// branch without writing to the person's real settings.
    static func settingsHarness(
        for text: String,
        roles: ModelRoleStore,
        acpBackendID: String
    ) -> AgentHarnessID {
        switch roleDecision(for: text, roles: roles) {
        case .app(let harness): return harness
        case .keepHere: return .local
        case .unset: return harness(forCLI: acpBackendID) ?? .claude
        }
    }

    static func intent(for text: String) -> AgentHarnessClass {
        let lowered = text.lowercased()
        if stayLocalMarks.contains(where: { lowered.contains($0) }) {
            return .stayLocal
        }
        if codingMarks.contains(where: { lowered.contains($0) }) {
            return .coding
        }
        return .general
    }

    static func explicitHarness(in text: String) -> AgentHarnessID? {
        let lowered = text.lowercased()
        let localMarks = [
            "do it locally", "do this locally", "use local", "locally only",
            "don't use an external", "do not use an external",
            "without an external agent", "no external agent",
        ]
        if localMarks.contains(where: { lowered.contains($0) }) { return .local }

        // A name can be the subject of an inspection or a recognition correction.
        // Only delegation language selects an execution backend.
        let names: [(AgentHarnessID, String)] = [
            (.claude, "claude(?: code)?"), (.qwen, "qwen(?: code)?"),
            (.codex, "codex"), (.opencode, "open ?code")
        ]
        for (id, name) in names {
            let instruction = #"(?:^|[.!?]\s+)(?:please\s+)?(?:use|ask|have)\s+(?:the\s+)?"#
                + name + #"\b"#
            let handoff = #"\b(?:delegate|hand off|hand this off|send this task)\s+to\s+"#
                + name + #"\b"#
            if lowered.range(of: instruction, options: .regularExpression) != nil
                || lowered.range(of: handoff, options: .regularExpression) != nil {
                return id
            }
        }
        return nil
    }

    /// Exact diagnostic ownership/state proof; no history snippets or paths are logged.
    func settingsSheetIsolationFailures() -> [String] {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-settings-sheet" else { return ["Wrong harness fixture scope"] }
        let expected = SelfTest.checkedSettingsFixturePath(FileManager.default.temporaryDirectory
            .appendingPathComponent("NextNotesSelfTest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))
            .appendingPathComponent("agent-harness-history.json")
        var failures: [String] = []
        if Self.fileURL.standardizedFileURL.resolvingSymlinksInPath() != expected { failures.append("Harness history escaped fixture root") }
        if !entries.isEmpty || lastCodingID != nil || lastChoice != nil { failures.append("Harness history is not the empty fixture") }
        return failures
    }

    private func finalize(
        _ id: AgentHarnessID,
        source: AgentHarnessSource
    ) -> AgentHarnessChoice {
        if id == .local {
            let choice = AgentHarnessChoice(
                id: .local, source: source, available: true, fallbackToLocal: false, note: ""
            )
            lastChoice = choice
            return choice
        }
        let available = AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-settings-sheet"
            ? false : (availabilityProbe?(id.acpCLI) ?? ACPAgentBackend.isOnPATH(id.acpCLI))
        let note = available
            ? ""
            : "\(id.displayName) isn’t installed. Run once with local tools, or cancel."
        let choice = AgentHarnessChoice(
            id: id,
            source: source,
            available: available,
            fallbackToLocal: false,
            needsACPConfirmation: !available,
            note: note
        )
        lastChoice = choice
        return choice
    }

    private static func harness(forCLI cli: String) -> AgentHarnessID? {
        AgentHarnessID.allCases.first { $0.acpCLI == cli && $0 != .local }
    }

    private func save() {
        guard persistEnabled else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    private static func load() -> [AgentHarnessMemory] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? decoder.decode([AgentHarnessMemory].self, from: data)
        else { return [] }
        return entries
    }

    static let stayLocalMarks = [
        "calendar", "agenda", "what’s on", "whats on",
        "gmail", "inbox", "email", "mail",
        "google drive", "drive file", "google docs", "google doc",
        "click", "type ", "tap the", "inspect",
        "chrome", "safari", "frontmost", "what app",
        "action item", "decision",
    ]

    private static let codingMarks = [
        "investigate", "fix the", "fix this", "write a test", "write tests",
        "run the tests", "failing test", "failing build", "the build",
        "open the project", "this repo", "the repo", "codebase",
        "refactor", "implement", "pull request", "work on this",
        "while i continue",
    ]
}
