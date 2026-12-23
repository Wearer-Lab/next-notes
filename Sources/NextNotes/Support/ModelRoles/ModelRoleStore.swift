import Foundation
import Observation

/// The four jobs a person can give a different model to.
///
/// Named for what they *do*, not for how they are implemented: someone who has never heard
/// of a parameter count still knows the difference between "answer me", "drive my Mac",
/// "write code" and "summarise a meeting".
enum ModelRole: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Answers, conversation and tool planning. The default for everything.
    case agent
    /// Turns spoken to "click that", "open Safari", "read the front window".
    case computerUse
    /// Sustained work in a project — the coding agents.
    case coding
    /// Writes notes from a meeting transcript.
    case meetingNotes

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agent: "Everyday assistant"
        case .computerUse: "Controlling your Mac"
        case .coding: "Writing code"
        case .meetingNotes: "Meeting notes"
        }
    }

    var summary: String {
        switch self {
        case .agent:
            "Answers questions, reads your calendar and mail, and decides what to do next."
        case .computerUse:
            "Clicks, types and reads what’s on screen when you ask for it."
        case .coding:
            "Works inside a project for longer stretches."
        case .meetingNotes:
            "Writes notes from a meeting transcript when a meeting ends."
        }
    }

    /// Whether this job can actually be done by a choice of this kind.
    ///
    /// The picker and `resolve` both ask this, so no row can ever show a green dot for
    /// something the app structurally cannot carry out. Two limits are real rather than
    /// cosmetic, and both were being hidden:
    ///
    /// * The model runtime inside Next Notes loads exactly one of your own model files at a
    ///   time. A file from the library can therefore answer the everyday assistant and
    ///   write meeting notes — the two jobs whose provider is chosen here — and nothing
    ///   else. Owner decision 2026-10-04: both default to the same MiniCPM file the
    ///   dictation cleanup already keeps resident, so the one loaded file serves every
    ///   job and nothing swaps (see `defaultChoice(for:)`).
    /// * An agent app is a separate program handed a task in a project folder. It can take
    ///   coding work, which is what `AgentHarnessRouter` delegates. It never answers an
    ///   everyday question here.
    ///
    /// Codex is the one exception, and it is a real one rather than a courtesy: it ships a
    /// helper app that clicks and types on this Mac, and `CodexComputerUse` hands a request
    /// to it. The others were checked for the same thing and do not have one — Claude ships
    /// no screen-driving helper beside its app, and the `claude` CLI offers no such command
    /// — so they still cannot take this job however thoroughly they are installed. Whether
    /// Codex can do it *right now* is a separate question, asked by `resolve`; this only
    /// says the job is the right shape for it.
    func canUse(_ choice: ModelRoleChoice) -> Bool {
        switch choice {
        case .builtIn, .appleFoundation, .localServer, .cloud: true
        case .installedModel: self == .agent || self == .meetingNotes
        case .app(let harness):
            self == .coding || (self == .computerUse && harness == .codex)
        }
    }

    /// Why a choice of this kind cannot do this job, as a sentence to put on screen.
    /// Nil when it can. Nothing here is a fault the person can put right, so none of it is
    /// phrased as a warning.
    func unsuitedNote(for choice: ModelRoleChoice) -> String? {
        guard !canUse(choice) else { return nil }
        switch choice {
        case .installedModel:
            return "Next Notes can run one of your own model files at a time, and that one "
                + "answers your questions and writes your notes — so it uses its built-in "
                + "model here."
        case .app(let harness):
            switch self {
            case .computerUse:
                return "\(harness.displayName) works on code in a project and can't see or "
                    + "click the windows on this Mac, so Next Notes uses its own model "
                    + "to do that."
            case .agent, .coding, .meetingNotes:
                return "\(harness.displayName) works on code in a project, not everyday "
                    + "questions — so Next Notes uses its built-in model here."
            }
        case .builtIn, .appleFoundation, .localServer, .cloud:
            return nil
        }
    }
}

/// What a role has been pointed at.
///
/// Stored as a short text token rather than a nested structure, because it lives in
/// UserDefaults and has to survive the app gaining new kinds of choices without a
/// migration.
enum ModelRoleChoice: Codable, Sendable, Hashable {
    /// The model that comes with Next Notes. Always the floor, never unavailable for long.
    case builtIn
    /// Apple's on-device model, when Apple Intelligence is switched on.
    case appleFoundation
    /// A model file in the library on this Mac, by `InstalledLocalModel.id`.
    case installedModel(id: String)
    /// A model held by Ollama, LM Studio or another app running here.
    case localServer(endpointID: String, modelID: String)
    /// A model reached over the internet through OpenRouter. Which one is named in
    /// Models settings and stays there: carrying a copy here only created two places
    /// that could disagree about the same model.
    case cloud
    /// An agent app already installed on this Mac — Claude Code, Codex, and the rest.
    case app(AgentHarnessID)

    // MARK: Token form

    var token: String {
        switch self {
        case .builtIn: "builtin"
        case .appleFoundation: "apple"
        case .installedModel(let id): "installed:\(id)"
        case .localServer(let endpointID, let modelID): "server:\(endpointID)|\(modelID)"
        case .cloud: "cloud"
        case .app(let harness): "app:\(harness.rawValue)"
        }
    }

    /// Nil for anything unrecognised, so a token written by a newer build degrades to the
    /// role's default rather than to a crash.
    init?(token: String) {
        switch token {
        case "builtin": self = .builtIn; return
        case "apple": self = .appleFoundation; return
        case "cloud": self = .cloud; return
        default: break
        }
        guard let separator = token.firstIndex(of: ":") else { return nil }
        let kind = String(token[token.startIndex..<separator])
        let value = String(token[token.index(after: separator)...])
        switch kind {
        case "installed":
            guard !value.isEmpty else { return nil }
            self = .installedModel(id: value)
        case "server":
            guard let pipe = value.firstIndex(of: "|") else { return nil }
            let endpointID = String(value[value.startIndex..<pipe])
            let modelID = String(value[value.index(after: pipe)...])
            guard !endpointID.isEmpty, !modelID.isEmpty else { return nil }
            self = .localServer(endpointID: endpointID, modelID: modelID)
        case "cloud":
            // Tokens written by an earlier build carried the model id; it lives in
            // Models settings now, so the payload is read and discarded.
            self = .cloud
        case "app":
            guard let harness = AgentHarnessID(rawValue: value), harness != .local else { return nil }
            self = .app(harness)
        default:
            return nil
        }
    }

    init(from decoder: any Decoder) throws {
        let token = try decoder.singleValueContainer().decode(String.self)
        self = ModelRoleChoice(token: token) ?? .builtIn
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(token)
    }

    /// The agent app behind this choice, if it is one. Coding and computer-use routes need
    /// this; the model providers do not.
    var harness: AgentHarnessID? {
        if case .app(let harness) = self { return harness }
        return nil
    }
}

/// Everything resolution needs to know about this Mac, in one value so the decision itself
/// stays a pure function that a self-test can drive without a network or a model.
struct ModelRoleAvailability: Sendable, Equatable {
    var builtInModelReady: Bool = false
    var appleFoundationReady: Bool = false
    var installedModelIDs: Set<String> = []
    /// Endpoint id → the model ids that server is currently offering.
    var localServerModels: [String: Set<String>] = [:]
    /// Endpoint id → what to call it on screen.
    var localServerNames: [String: String] = [:]
    /// Agent apps that are actually runnable, not merely downloaded.
    var installedApps: Set<AgentHarnessID> = []
    /// An OpenRouter key and a chosen model.
    var cloudReady: Bool = false
    /// Whether handing a click to Codex would work right now — a different question from
    /// whether Codex is installed, because the part that drives the screen is a separate
    /// helper and it needs a signed-in account behind it.
    var codexComputerUse: CodexComputerUseReadiness = .codexMissing

    static let nothingInstalled = ModelRoleAvailability()
}

/// Why a role is not using what it was pointed at.
enum ModelRoleFallbackReason: Sendable, Equatable {
    /// It is using exactly what was chosen.
    case honoured
    /// It would work, but the app, server, key or file is not there right now. Something
    /// the person can put right, so the row draws attention to it.
    case notThere
    /// It could never do this job — see `ModelRole.canUse`. Nothing is missing and there is
    /// nothing to fix, so the row explains rather than warns.
    case notThisJob
}

/// What a role will actually use for the next call, and what to tell the person if that is
/// not what they picked.
struct ModelRoleResolution: Sendable, Equatable {
    let role: ModelRole
    let requested: ModelRoleChoice
    let effective: ModelRoleChoice
    /// Plain language, or nil when the choice was honoured.
    let note: String?
    let reason: ModelRoleFallbackReason

    init(
        role: ModelRole,
        requested: ModelRoleChoice,
        effective: ModelRoleChoice,
        note: String?,
        reason: ModelRoleFallbackReason = .honoured
    ) {
        self.role = role
        self.requested = requested
        self.effective = effective
        self.note = note
        self.reason = reason
    }

    var didFallBack: Bool { requested != effective }

    /// Something the person could act on — an app to install, a key to add, a server to
    /// start. A job that simply is not done by that kind of model is not a problem.
    var needsAttention: Bool { reason == .notThere }
}
