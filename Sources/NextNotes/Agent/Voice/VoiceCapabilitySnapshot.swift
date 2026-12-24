import Foundation

/// A short, truthful capability description for the on-device voice frontend.
///
/// The tool names come from `AgentCapabilityManifest`, which is the same value the general
/// tool loop is fitted to. Building this is synchronous: it reads cached app state and one
/// synchronous Accessibility status query. It does not launch a process, await an account
/// probe, or prompt for a permission.
struct VoiceCapabilitySnapshot: Sendable, Equatable {
    enum WorkspaceStatus: Sendable, Equatable {
        case unknown
        case checking
        case notInstalled
        case needsOAuthClient
        case signedOut
        case signedIn(method: String)
        case failed(String)

        static func cached(_ state: WorkspaceAuthState, isProbing: Bool) -> Self {
            if isProbing { return .checking }
            switch state {
            case .notInstalled: return .notInstalled
            case .needsOAuthClient: return .needsOAuthClient
            case .signedOut: return .signedOut
            case .signedIn(let method): return .signedIn(method: method)
            case .failed(let reason): return .failed(reason)
            }
        }
    }

    struct Availability: Sendable, Equatable {
        /// `nil` means this process has not measured the permission.
        var accessibilityGranted: Bool?
        var workspace: WorkspaceStatus
        /// This setting controls post-meeting proposals, not direct voice tool calls.
        var automaticMeetingFollowUpsEnabled: Bool?
        /// P0-7: whether the voice model weights are resident. `nil` means not yet
        /// probed. Only live-backed capabilities are claimed.
        var modelResident: Bool?
        /// P0-7: whether the `gws` helper CLI is on PATH. `nil` means not yet probed.
        var cliOnPATH: Bool?

        init(
            accessibilityGranted: Bool? = nil,
            workspace: WorkspaceStatus = .unknown,
            automaticMeetingFollowUpsEnabled: Bool? = nil,
            modelResident: Bool? = nil,
            cliOnPATH: Bool? = nil
        ) {
            self.accessibilityGranted = accessibilityGranted
            self.workspace = workspace
            self.automaticMeetingFollowUpsEnabled = automaticMeetingFollowUpsEnabled
            self.modelResident = modelResident
            self.cliOnPATH = cliOnPATH
        }
    }

    /// Text intended to be inserted into the frontend's model context.
    let promptText: String
    /// The exact planner-visible ids represented by this snapshot.
    let toolIDs: [String]
    let availability: Availability
    /// The manifest's own spoken answer: what this turn can do, in a person's words. Set by
    /// `make(manifest:)` — the only production path. Empty means the caller supplied a tool
    /// list rather than a turn, which only the self-test fixtures do, and the id-derived
    /// fallback below answers for them.
    var capabilities: String = ""

    /// Alias for callers that want the snapshot as a prompt section.
    var text: String { promptText }

    /// Introspection is application data. A semantic frontend decision selects
    /// this view; the model does not invent the roster or its availability.
    var spokenSummary: String {
        // P0-7: with no voice model resident nothing below can be delivered hands-free.
        // Name the missing piece instead of listing capabilities.
        if availability.modelResident == false {
            return "My voice model isn't ready yet. Open Settings ▸ Models to get it."
        }
        if !capabilities.isEmpty { return qualified(capabilities) }
        let ids = Set(toolIDs)
        var features: [String] = []
        if ids.contains("meeting.transcript") { features.append("read meeting transcripts and notes") }
        if ids.contains("get_agenda") { features.append("check your calendar") }
        if ids.contains("search_email") {
            features.append(ids.contains("read_email") ? "search and read email" : "search email")
        }
        if ids.contains("find_drive_files") { features.append("find Drive files") }
        if ids.contains("read_doc") { features.append("read Google documents") }
        if ids.contains("computer.inspect_ui") {
            features.append(ids.contains("computer.click") ? "inspect and control Mac apps" : "inspect Mac apps")
        }
        if ids.contains("browser.snapshot") {
            features.append(ids.contains("browser.click") ? "inspect and interact with browser pages" : "inspect browser pages")
        }
        if ids.contains("filesystem.read") {
            features.append(ids.contains("filesystem.write") ? "read and write local files" : "read local files")
        } else if ids.contains("filesystem.search") { features.append("search local files") }
        if ids.contains("shell.run") { features.append("run approved shell commands") }
        if ids.contains("memory.remember") { features.append("remember what you tell me about yourself") }
        if ids.contains("schedule.create") { features.append("set reminders") }
        guard !features.isEmpty else { return "No application tools are currently enabled." }
        var reply = "I can " + features.joined(separator: ", ") + "."
        var changes: [String] = []
        if ids.contains("create_event") { changes.append("calendar events") }
        if ids.contains("create_doc") { changes.append("documents") }
        if ids.contains("send_email") { changes.append("emails") }
        if !changes.isEmpty { reply += " I can prepare " + changes.joined(separator: ", ") + " for approval." }
        return qualified(reply)
    }

    /// The qualifiers that belong to every answer: the account state the words above cannot
    /// claim for themselves, the helper, the grant, and the approval boundary. The manifest
    /// already names its own missing connections; this adds the two things only this struct
    /// knows — whether the helper is on PATH and whether Accessibility is granted — plus the
    /// sentence about approval, which is the app's promise rather than a capability.
    private func qualified(_ answer: String) -> String {
        let ids = Set(toolIDs)
        var reply = answer
        let workspaceTools = ids.contains("get_agenda") || ids.contains("search_email")
            || ids.contains("find_drive_files")
        if workspaceTools {
            switch availability.workspace {
            case .signedIn: break
            case .unknown, .checking, .failed:
                reply += " Google features require a connection that I haven't confirmed yet."
            case .notInstalled, .needsOAuthClient, .signedOut:
                reply += " Google features need connection setup."
            }
            if availability.cliOnPATH == false {
                reply += " The Workspace helper isn't installed, so mail, calendar and Drive need setup first."
            }
        }
        if ids.contains("computer.click"), availability.accessibilityGranted != true {
            reply += " App control needs Accessibility permission."
        }
        reply += ids.contains("memory.remember")
            ? " Changes and sends wait for your approval; memories save as you tell me them, and you can forget any in Settings."
            : " Changes and sends wait for your approval."
        return reply
    }

    /// Reads cached account state, the planner roster and current Accessibility status.
    /// No subprocess, account refresh or permission prompt runs here.
    @MainActor
    private static var contextForTesting: (() -> Self)?
    @MainActor
    private static var contextRootForTesting: URL?
    @MainActor
    private static weak var contextBridgeForTesting: TaskBridge?

    @MainActor
    static func contextIsAdmittedForTesting(root: URL, bridge: TaskBridge) -> Bool {
        contextForTesting != nil && contextRootForTesting == root && contextBridgeForTesting === bridge
            && permitsContextRootForTesting(root) && bridge.permitsHarness
    }

    @MainActor
    static var requiresContextForTesting: Bool {
        DictionaryStore.hasRootAdmissionForTesting
    }

    @MainActor
    private static func missingContextForTesting() -> Self {
        SelfTest.diagnostic("CONFINED_CONTEXT_INVALID missingAdmission=true")
        // No registry, service, identity, dictionary or live facts are constructed.
        AgentGroundingCache.shared.publishConfinedEmptyForTesting()
        AgentNowCache.shared.publish(AgentNowFacts())
        return make(tools: [], availability: Availability())
    }

    @MainActor
    static func permitsContextRootForTesting(_ root: URL) -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive,
              ["--selftest-voice-turn-routing-live", "--selftest-voice-duplex-work", "--selftest-voice-work-lifecycle", "--selftest-voice-delivery", "--selftest-island", "--selftest-task-recovery"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? "") else { return false }
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        var directory: ObjCBool = false
        return root == resolved && root.deletingLastPathComponent() == temp
            && UUID(uuidString: root.lastPathComponent) != nil
            && FileManager.default.fileExists(atPath: root.path, isDirectory: &directory) && directory.boolValue
    }

    /// Authored capability inputs use the existing manifest builder. They describe
    /// diagnostic policy, never a measured account, grant or installed capability.
    @MainActor
    static func installContextForTesting(root: URL, bridge: TaskBridge, inputs: AgentCapabilityInputs) -> Bool {
        guard permitsContextRootForTesting(root), bridge.permitsHarness, DictionaryStore.rootIsPreparedForTesting(root),
              contextForTesting == nil, AgentCapabilityManifestBuilder.inputsOverrideForTesting == nil else { return false }
        contextRootForTesting = root; contextBridgeForTesting = bridge
        AgentCapabilityManifestBuilder.inputsOverrideForTesting = inputs
        contextForTesting = { [weak bridge] in
            let admitted = permitsContextRootForTesting(root) && bridge?.permitsHarness == true
            var confined = inputs
            if !admitted {
                SelfTest.diagnostic("CONFINED_CONTEXT_INVALID")
                confined.tools = []
            }
            // An expired scope never returns to the eager live-store path.
            AgentCapabilityManifestBuilder.inputsOverrideForTesting = confined
            let manifest = AgentCapabilityManifest.current(reader: .voiceFrontend)
            AgentCapabilityManifestRuntime.publish(manifest)
            AgentGroundingCache.shared.publish(folders: [], indexedItems: 0, manifest: manifest,
                                                assistantName: "Next", userFullName: "")
            AgentNowCache.shared.publish(AgentNowFacts())
            return make(manifest: manifest, availability: Availability())
        }
        _ = contextForTesting?()
        return true
    }

    @MainActor
    static func finishContextForTesting(root: URL) {
        guard contextRootForTesting == root else { return }
        contextForTesting = nil; contextRootForTesting = nil; contextBridgeForTesting = nil
        AgentCapabilityManifestBuilder.inputsOverrideForTesting = nil
        AgentGroundingCache.shared.resetForTesting()
        AgentNowCache.shared.resetForTesting()
    }

    @MainActor
    static func publishContextForTestingIfInstalled() -> Bool {
        guard let contextForTesting else {
            guard requiresContextForTesting else { return false }
            _ = missingContextForTesting()
            return true
        }
        _ = contextForTesting()
        return true
    }

    @MainActor
    static func current(maxCharacters: Int = 1_650) -> Self {
        if let contextForTesting { return contextForTesting() }
        if requiresContextForTesting { return missingContextForTesting() }
        // The voice frontend's prompt is assembled off the main actor moments from now, and
        // this is the last main-actor step before it. Publish the folder list, the row count
        // and the live roster so `AgentGrounding` has them.
        RealtimeAgent.publishGrounding()
        let manifest = AgentCapabilityManifest.current(reader: .voiceFrontend)
        let availability = Availability(
            accessibilityGranted: Permissions.hasAccessibility,
            workspace: workspaceStatus(),
            automaticMeetingFollowUpsEnabled: Settings.shared.agentEnabled,
            modelResident: VoiceCapabilityProbeCache.cached().modelResident,
            cliOnPATH: VoiceCapabilityProbeCache.cached().cliOnPATH
        )
        return make(
            manifest: manifest,
            availability: availability,
            maxCharacters: maxCharacters
        )
    }

    /// The cached account answer, and nothing more. `AgentCapabilityInputs.live` reads the
    /// same three fields, which is why the manifest and this snapshot cannot disagree about
    /// whether Google is connected.
    @MainActor
    static func workspaceStatus() -> WorkspaceStatus {
        let service = AgentService.shared
        if service.isProbing { return .checking }
        if !service.hasCachedAuthStatus { return .unknown }
        return WorkspaceStatus.cached(service.authState, isProbing: false)
    }

    /// The manifest's own entries, in the order this prompt lists them. A self-test that has
    /// a manifest builds from it; a caller with only a tool list goes through `make(tools:)`.
    @MainActor
    static func make(
        manifest: AgentCapabilityManifest,
        availability: Availability = Availability(),
        maxCharacters: Int = 1_650
    ) -> Self {
        var snapshot = make(
            tools: manifest.allowed.compactMap { AgentToolRegistry.shared.tool(named: $0.id) },
            availability: availability, maxCharacters: maxCharacters)
        snapshot.capabilities = manifest.capabilitiesAnswer(voice: true)
        return snapshot
    }

    /// Pure builder used by `current` and by self-tests with known registry/availability
    /// seams. The supplied tools should already be the manifest's allowed set.
    nonisolated static func make(
        tools: [AgentTool],
        availability: Availability = Availability(),
        maxCharacters: Int = 1_650,
        manifest: AgentCapabilityManifest? = nil
    ) -> Self {
        let orderedTools = tools.sorted { $0.id < $1.id }
        let toolIDs = orderedTools.map(\.id)
        var sections: [String] = ["Supported capabilities from the execution registry:"]

        // Keep evidence and the approval boundary at the front of the prompt. A bounded
        // context must never retain a list of names while dropping the state that qualifies
        // those names.
        sections.append("Accessibility: \(accessibilityLine(availability.accessibilityGranted)).")
        sections.append("Google Workspace: \(workspaceLine(availability.workspace)).")
        sections.append("Voice model: \(modelLine(availability.modelResident)).")
        sections.append("Helper CLI: \(cliLine(availability.cliOnPATH)).")
        sections.append(
            "Reads follow Settings; changes, commands and sends require approval. "
                + "Support does not prove an account, target or permission is ready."
        )

        let categories: [(AgentToolNamespace, String, String)] = [
            (.meeting, "Meeting context", "Read transcripts and notes."),
            (.workspace, "Google Workspace", "Gmail, Calendar, Drive and Docs."),
            (.computer, "Frontmost Mac UI", "Inspect and control apps."),
            (.browser, "Browser pages", "Inspect and interact."),
            (.filesystem, "Local files", "Search, read and manage files."),
            (.shell, "Shell", "Run approved local commands."),
            (.memory, "Memory", "Remember, update and forget facts the user states; saves need no approval."),
            (.schedule, "Reminders and routines", "Set, list, pause and delete them."),
            (.knowledge, "Past meetings and conversations", "Search them and answer with citations.")
        ]
        for (namespace, title, description) in categories {
            let names = orderedTools
                .filter { $0.namespace.rawValue == namespace.rawValue }
                .map(\.id)
            guard !names.isEmpty else { continue }
            sections.append("\(title): \(description) Tools: \(names.joined(separator: ", ")).")
        }

        return Self(
            promptText: bounded(sections, maxCharacters: maxCharacters),
            toolIDs: toolIDs,
            availability: availability
        )
    }

    private nonisolated static func accessibilityLine(_ granted: Bool?) -> String {
        switch granted {
        case true: "granted (current check)"
        case false: "not granted (current check)"
        case nil: "not checked"
        }
    }

    private nonisolated static func workspaceLine(_ status: WorkspaceStatus) -> String {
        switch status {
        case .unknown: "connection not checked"
        case .checking: "checking in the background; connection not yet confirmed"
        case .notInstalled: "the cached check did not find the Workspace CLI"
        case .needsOAuthClient: "the cached check found no OAuth client"
        case .signedOut: "not connected (cached)"
        case .signedIn: "connected (cached sign-in evidence)"
        case .failed: "connection check failed; availability unknown"
        }
    }

    private nonisolated static func modelLine(_ resident: Bool?) -> String {
        switch resident {
        case true: "ready (cached probe)"
        case false: "not downloaded"
        case nil: "not checked"
        }
    }

    private nonisolated static func cliLine(_ onPATH: Bool?) -> String {
        switch onPATH {
        case true: "on PATH (cached probe)"
        case false: "not found"
        case nil: "not checked"
        }
    }

    private nonisolated static func followUpLine(_ enabled: Bool?) -> String {
        switch enabled {
        case true: "enabled in Settings"
        case false: "off in Settings"
        case nil: "setting not read"
        }
    }

    private nonisolated static func bounded(_ sections: [String], maxCharacters: Int) -> String {
        let limit = max(256, maxCharacters)
        var result = ""
        for section in sections {
            let candidate = result.isEmpty ? section : result + "\n" + section
            if candidate.count <= limit {
                result = candidate
                continue
            }

            // Preserve every category's heading under the normal budget, even if a caller
            // requests a very small bound. The complete ids remain available in `toolIDs`.
            let description = section.components(separatedBy: " Tools:").first ?? section
            let compact = result.isEmpty ? String(section.prefix(limit)) : description
            let withCompact = result.isEmpty ? compact : result + "\n" + compact
            if withCompact.count <= limit { result = withCompact }
        }
        return result
    }
}

/// Timestamped P0-7 availability probes. `current()` reads the cache synchronously
/// (`nil` = unknown, and unknown is qualified, never claimed); call `refresh()` from
/// a task when a fresh answer is worth an async hop. The `gws` credential itself is
/// the existing `Availability.workspace` cached auth state, not a second field.
@MainActor
enum VoiceCapabilityProbeCache {
    private static var modelResidentValue: Bool?
    private static var cliOnPATHValue: Bool?
    private(set) static var probedAt: Date?

    static func cached() -> (modelResident: Bool?, cliOnPATH: Bool?) {
        (modelResidentValue, cliOnPATHValue)
    }

    static func record(modelResident: Bool?, cliOnPATH: Bool?) {
        modelResidentValue = modelResident
        cliOnPATHValue = cliOnPATH
        probedAt = Date()
    }

    /// Async probe; records a timestamped cache. Reads residency and PATH only:
    /// never loads a model, never prompts, never spawns a shell.
    static func refresh() async {
        record(modelResident: await NotesModelRuntime.shared.isLoaded,
               cliOnPATH: cliPresent())
    }

    /// Synchronous `gws`-on-PATH check over the candidate locations the Workspace CLI
    /// itself probes. File-existence only: no process, no prompt.
    nonisolated static func cliPresent() -> Bool {
        let home = NSHomeDirectory()
        let candidates = [
            "/opt/homebrew/bin/gws",
            "/usr/local/bin/gws",
            home + "/.cargo/bin/gws",
            home + "/.npm-global/bin/gws",
        ]
        return candidates.contains { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
