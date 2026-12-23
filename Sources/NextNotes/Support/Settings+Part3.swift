import AppKit
import Foundation
import NextNotesCore
import Observation

extension Settings {
    /// Notice that the Mac is on a call and offer to record it.
    ///
    /// On by default, and on by itself it records nothing. Detection needs no permission at
    /// all — Core Audio's process list reads without a TCC grant — and all it ever does on
    /// its own is raise the same armed card a calendar meeting raises, with Record now and
    /// Skip on it. The switch that turns that question into a recording is the next one.
    var callDetectionEnabled: Bool {
        didSet { defaults.set(callDetectionEnabled, forKey: Keys.callDetectionEnabled) }
    }

    /// Record a detected call without asking first.
    ///
    /// **Off by default, and that default is the argument.** A calendar meeting is
    /// something the user agreed to in advance; a call that rang out of nowhere could be a
    /// doctor or a lawyer, and consent law for recording a call varies by jurisdiction —
    /// several places require every party to agree. Asking costs nothing to build, because
    /// the island already has the card. Anyone who wants the calendar behaviour turns this
    /// on, and `callAppAnswers` makes "always record Zoom" one switch without making it
    /// the answer for every app.
    var callDetectionAutoRecord: Bool {
        didSet { defaults.set(callDetectionAutoRecord, forKey: Keys.callDetectionAutoRecord) }
    }

    /// Per-app answers to "record calls in this app?", keyed by bundle identifier and
    /// holding `CallPolicy.AppAnswer` raw values.
    ///
    /// Keyed by the *app*, where `meetingAutoRecordOverrides` is keyed by the occurrence,
    /// and the difference is deliberate: a calendar event recurs, so an answer about one
    /// occurrence is worth keeping and an answer about the series would be wrong. A call
    /// happens once and never again under the same key, so a per-call answer would be a row
    /// that is written and never read. Every call in an app is the same kind of call.
    ///
    /// Strings rather than the `Bool` this held first, because the control has three
    /// positions and a `Bool?` has only two plus "unanswered" — with auto-record on there
    /// was no way to store "ask me about this one".
    var callAppAnswers: [String: String] {
        didSet { defaults.set(callAppAnswers, forKey: Keys.callAppAnswers) }
    }

    /// Apps that have actually been seen holding the microphone: bundle identifier to the
    /// name a person would recognise.
    ///
    /// Written by `CallDetector`, read by the Meetings settings tab, and the reason that
    /// tab can offer a per-app answer without anybody typing `us.zoom.xos` into a text
    /// field. A record of what happened on this Mac, not a catalogue of what exists — an
    /// app nobody has ever used the microphone in is an app with no calls to answer for.
    var callAppsSeen: [String: String] {
        didSet { defaults.set(callAppsSeen, forKey: Keys.callAppsSeen) }
    }

    /// Read meetings from the Mac's own calendars through EventKit.
    var calendarEventKitEnabled: Bool {
        didSet { defaults.set(calendarEventKitEnabled, forKey: Keys.calendarEventKitEnabled) }
    }

    /// Read meetings from Google Calendar over its HTTP API.
    ///
    /// Off by default, and useless until `googleClientID` is filled in: Google has no
    /// client credentials to give an unsigned desktop app, so the user brings their own
    /// OAuth client from Google Cloud.
    var calendarGoogleEnabled: Bool {
        didSet { defaults.set(calendarGoogleEnabled, forKey: Keys.calendarGoogleEnabled) }
    }

    /// The user's own Google Cloud OAuth client ID, of type "Desktop app".
    ///
    /// Not a secret worth hiding — desktop clients are public by design, which is exactly
    /// why the flow uses PKCE — so it lives in defaults beside the rest of the settings.
    /// The refresh token it earns does not: that goes to the Keychain.
    var googleClientID: String {
        didSet { defaults.set(googleClientID, forKey: Keys.googleClientID) }
    }

    /// The secret printed beside that client ID.
    ///
    /// Google's token endpoint asks an installed client for it even though PKCE is what
    /// actually protects the exchange — the "secret" is public by construction, since it
    /// ships inside every copy of an app that has one, so it lives in defaults next to the
    /// ID rather than in the Keychain. Left empty for a client type that doesn't need one.
    var googleClientSecret: String {
        didSet { defaults.set(googleClientSecret, forKey: Keys.googleClientSecret) }
    }

    /// Which Google calendars to read. Empty means "every calendar the account shows".
    var googleCalendarIDs: [String] {
        didSet { defaults.set(googleCalendarIDs, forKey: Keys.googleCalendarIDs) }
    }

    /// Write notes by themselves when a meeting finishes transcribing.
    ///
    /// On by default: the notes are the reason a meeting was recorded, and a summarisation
    /// that has to be asked for is one that happens after the user has already moved on.
    var notesAutoGenerate: Bool {
        didSet { defaults.set(notesAutoGenerate, forKey: Keys.notesAutoGenerate) }
    }

    /// Let the notes connect the meeting to what Next Notes already knows.
    ///
    /// On by default: a follow-up that names the wrong Sarah, or a decision that reverses one
    /// from three weeks ago without saying so, is what notes that see only this meeting miss.
    /// Every source keeps its own switch — memory, the graph and the file index each still
    /// have to be on, and their cloud consents still apply — so this is one toggle for the
    /// feature rather than a fourth copy of every privacy decision.
    var notesRelatedContext: Bool {
        didSet { defaults.set(notesRelatedContext, forKey: Keys.notesRelatedContext) }
    }

    /// The mirror of the everyday-assistant role, written by `ModelRoleStore` whenever the
    /// role changes and read by paths that predate the role screen (the background
    /// function-call proposer). The role store is the source of truth; this only keeps the
    /// old key from disagreeing with it.
    ///
    /// There is deliberately no `notesProvider` beside it: the meeting-notes role is the
    /// one place that choice lives, and a second stored copy read by a self-test and a menu
    /// label is how a notes history ends up naming a model nothing runs.
    var agentModelProvider: LLMProviderID {
        didSet { defaults.set(agentModelProvider.rawValue, forKey: Keys.agentModelProvider) }
    }

    var openRouterNotesModelID: String {
        didSet { defaults.set(openRouterNotesModelID, forKey: Keys.openRouterNotesModelID) }
    }

    var openRouterAgentModelID: String {
        didSet { defaults.set(openRouterAgentModelID, forKey: Keys.openRouterAgentModelID) }
    }

    var openRouterNotesContextTokens: Int {
        didSet { defaults.set(openRouterNotesContextTokens, forKey: Keys.openRouterNotesContextTokens) }
    }

    var openRouterAgentContextTokens: Int {
        didSet { defaults.set(openRouterAgentContextTokens, forKey: Keys.openRouterAgentContextTokens) }
    }

    /// Whether each OpenRouter model id reasons before it writes (P0-17). Written where a
    /// model is picked and where a provider refuses the reasoning field; read so a turn
    /// pays the bounded reasoning allowance for a model that thinks and sends an unchanged
    /// body for one that does not. Unknown means it may reason, because OpenRouter ignores
    /// the field for models without it.
    var openRouterModelReasons: [String: Bool] {
        didSet { defaults.set(openRouterModelReasons, forKey: Keys.openRouterModelReasons) }
    }

    /// Let the meeting agent propose follow-up actions in Google Workspace.
    ///
    /// Off until the user has signed the Workspace CLI in, because an agent with no way to
    /// perform anything is a switch that produces a list of things that can't happen. The
    /// Workspace tab turns it on as part of finishing the sign-in.
    var agentEnabled: Bool {
        didSet { defaults.set(agentEnabled, forKey: Keys.agentEnabled) }
    }

    /// Talking to the assistant from Messages. Off until the setup sheet
    /// connects: the flip opens setup and the switch itself only reads as on
    /// once pairing and the confirmation send are both observed.
    var imessageEnabled: Bool {
        didSet { defaults.set(imessageEnabled, forKey: Keys.imessageEnabled) }
    }

    /// Let the agent run read-only tools by itself while it plans.
    ///
    /// On by default, and it is the one thing the agent does without being asked: searching
    /// the user's own mail for the deck somebody promised changes nothing and is invisible
    /// to everyone else. Every tool that creates or sends is a click whatever this says.
    var agentAutoRunReadTools: Bool {
        didSet { defaults.set(agentAutoRunReadTools, forKey: Keys.agentAutoRunReadTools) }
    }

    /// Look at the last couple of minutes of a running meeting and propose as it goes.
    ///
    /// Off by default: it spends model time during the call — the moment the machine is
    /// busiest — to catch the requests that are made out loud and then forgotten. Worth
    /// turning on for meetings that end in "can you send me…", and not otherwise.
    var agentLiveDuringMeeting: Bool {
        didSet { defaults.set(agentLiveDuringMeeting, forKey: Keys.agentLiveDuringMeeting) }
    }

    /// Local wake-phrase detection. Off until the user turns it on — a hot microphone
    /// while the app is sleeping is a choice, not a default.
    var voiceWakeEnabled: Bool {
        didSet {
            defaults.set(voiceWakeEnabled, forKey: Keys.voiceWakeEnabled)
            WakeWordAudioMonitor.shared.sync()
        }
    }

    /// Installed macOS voice identifier for Agent speech. Empty means system default.
    var agentVoiceIdentifier: String {
        didSet { defaults.set(agentVoiceIdentifier, forKey: Keys.agentVoiceIdentifier) }
    }

    /// Explicitly downloaded, local neural voice; system speech remains the default.
    var agentVoiceEngine: String {
        didSet { defaults.set(agentVoiceEngine, forKey: Keys.agentVoiceEngine) }
    }

    /// Whether Agent prompts start with `persona.md`. The file is kept either way.
    var agentPersonaEnabled: Bool {
        didSet { defaults.set(agentPersonaEnabled, forKey: Keys.agentPersonaEnabled) }
    }

    /// Whether the Agent keeps and uses core memory. Entries stay on disk either way.
    var agentMemoryEnabled: Bool {
        didSet { defaults.set(agentMemoryEnabled, forKey: Keys.agentMemoryEnabled) }
    }

    /// Which model the background memory review uses: "auto" (the on-device model when it is loaded and
    /// idle and nothing is recording, else OpenRouter when configured, else wait), "local"
    /// or "cloud".
    var agentMemoryReviewModel: String {
        didSet { defaults.set(agentMemoryReviewModel, forKey: Keys.agentMemoryReviewModel) }
    }

    /// Minutes of silence after which the next Agent message starts a new session.
    var agentSessionIdleMinutes: Int {
        didSet { defaults.set(agentSessionIdleMinutes, forKey: Keys.agentSessionIdleMinutes) }
    }

    /// Whether reminders run. Off withdraws everything registered with macOS too.
    var agentSchedulesEnabled: Bool {
        didSet { defaults.set(agentSchedulesEnabled, forKey: Keys.agentSchedulesEnabled) }
    }

    /// Quiet hours, "HH:mm" in local time. Deliveries found inside them wait until they end.
    var agentQuietHoursStart: String {
        didSet { defaults.set(agentQuietHoursStart, forKey: Keys.agentQuietHoursStart) }
    }

    var agentQuietHoursEnd: String {
        didSet { defaults.set(agentQuietHoursEnd, forKey: Keys.agentQuietHoursEnd) }
    }

    /// "whenPresent" speaks reminders only when the user is at the Mac, nothing is recording
    /// and no call is active; "never" keeps them to notifications.
    var agentRoutineSpeech: String {
        didSet { defaults.set(agentRoutineSpeech, forKey: Keys.agentRoutineSpeech) }
    }

    /// Open Next Notes at login, so routines keep running. Off by default; offered when the
    /// first routine is created, and applied through `LaunchAtLogin` (`SMAppService`).
    var agentLaunchAtLogin: Bool {
        didSet { defaults.set(agentLaunchAtLogin, forKey: Keys.agentLaunchAtLogin) }
    }

    /// Whether meetings, notes and (per the switches below) conversations are chunked into
    /// `knowledge.sqlite` for Search and `memory.recall`. On by default.
    var knowledgeIndexEnabled: Bool {
        didSet { defaults.set(knowledgeIndexEnabled, forKey: Keys.knowledgeIndexEnabled) }
    }

    /// Ended Agent conversations are indexed too.
    var knowledgeIncludeConversations: Bool {
        didSet { defaults.set(knowledgeIncludeConversations, forKey: Keys.knowledgeIncludeConversations) }
    }

    /// Every dictation is indexed too — high volume, low signal, so off by default.
    var knowledgeIncludeDictation: Bool {
        didSet { defaults.set(knowledgeIncludeDictation, forKey: Keys.knowledgeIncludeDictation) }
    }

    /// Each routine run's result is indexed too. Off by default.
    var knowledgeIncludeRoutines: Bool {
        didSet { defaults.set(knowledgeIncludeRoutines, forKey: Keys.knowledgeIncludeRoutines) }
    }

    /// Which model gives the index dense vectors for hybrid search: `none`, `potion` or
    /// `embeddinggemma` (`KnowledgeEmbedderChoice`). `none` by default — search stays BM25.
    var knowledgeEmbedder: String {
        didSet { defaults.set(knowledgeEmbedder, forKey: Keys.knowledgeEmbedder) }
    }

    /// Whether the Agent may use `search_knowledge`, `expand_node` and `timeline`, and Ask
    /// may answer from the index. On by default; needs the index on as well.
    var knowledgeAgentToolsEnabled: Bool {
        didSet { defaults.set(knowledgeAgentToolsEnabled, forKey: Keys.knowledgeAgentToolsEnabled) }
    }

    /// Whether finished meetings' notes are extracted into `notes.json` and the knowledge
    /// graph — decisions, action items, open questions, people — with the on-device model.
    /// Off by default; needs the index on as well.
    var knowledgeGraphEnabled: Bool {
        didSet { defaults.set(knowledgeGraphEnabled, forKey: Keys.knowledgeGraphEnabled) }
    }

    /// Whether a cloud model (OpenRouter) may read the knowledge graph through `expand_node`
    /// and `timeline`. Off by default: separate, per-feature consent.
    var knowledgeGraphCloudConsent: Bool {
        didSet { defaults.set(knowledgeGraphCloudConsent, forKey: Keys.knowledgeGraphCloudConsent) }
    }

    /// Whether a cloud vision model may be shown screenshots (`computer.screenshot`,
    /// `browser.screenshot`). Off by default: a screenshot leaves the Mac, so this is a
    /// separate switch from the graph consent, plus a per-run thumbnail sheet.
    var visionCloudConsent: Bool {
        didSet { defaults.set(visionCloudConsent, forKey: Keys.visionCloudConsent) }
    }

    var agentPocketVoice: String {
        didSet { defaults.set(agentPocketVoice, forKey: Keys.agentPocketVoice) }
    }

    var wakePhrase: String {
        didSet { defaults.set(wakePhrase, forKey: Keys.wakePhrase) }
    }

    /// 0 = conservative, 1 = sensitive.
    var wakeSensitivity: Double {
        didSet { defaults.set(wakeSensitivity, forKey: Keys.wakeSensitivity) }
    }

    var listenWhileSleeping: Bool {
        didSet {
            defaults.set(listenWhileSleeping, forKey: Keys.listenWhileSleeping)
            WakeWordAudioMonitor.shared.sync()
        }
    }

    var agentShortcutEnabled: Bool {
        didSet { defaults.set(agentShortcutEnabled, forKey: Keys.agentShortcutEnabled) }
    }

    var agentShortcut: AgentShortcut {
        didSet { defaults.set(agentShortcut.rawValue, forKey: Keys.agentShortcut) }
    }

    var agentBackend: AgentBackendKind {
        didSet { defaults.set(agentBackend.rawValue, forKey: Keys.agentBackend) }
    }

    var agentResponsiveness: AgentResponsiveness {
        didSet { defaults.set(agentResponsiveness.rawValue, forKey: Keys.agentResponsiveness) }
    }

    /// Whether the planner asks a model for tool calls through whatever native channel the
    /// reader has — a GBNF grammar for the on-device runtime, Apple's `Tool` protocol, an
    /// OpenAI-style `tools` array — instead of the prose catalogue and the Hermes tags.
    ///
    /// **Off by default, and deliberately so.** The task's own rule is to flip this only after
    /// `--selftest-toolloop-live` scores at least as well on the prompt path on both the
    /// Agent-role model and Apple FM, with zero malformed-call repairs in the trace; that
    /// takes three full 30-case runs, which is the Phase-1-exit artefact rather than this
    /// task's. The prompt-convention path is a complete, tested, first-class backend, so
    /// nothing is waiting on this switch — and the live eval can force either path for one
    /// process with `--planner native|prompt`.
    ///
    /// No UI row: the person using this app does not choose a decoding strategy, and a
    /// defaults key they cannot see is the honest shape for a rollout switch. A rollback is
    /// `defaults write ai.pivotstudio.nextnotes agentNativeToolCalling -bool false`.
    var agentNativeToolCalling: Bool {
        get { defaults.object(forKey: Keys.agentNativeToolCalling) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.agentNativeToolCalling) }
    }

    var acpBackendID: String {
        didSet { defaults.set(acpBackendID, forKey: Keys.acpBackendID) }
    }

    var agentAutoSearchFiles: Bool {
        didSet { defaults.set(agentAutoSearchFiles, forKey: Keys.agentAutoSearchFiles) }
    }

    /// Standing yes for local click / type / open. Off by default — observe still runs.
    var agentAllowComputerControl: Bool {
        didSet { defaults.set(agentAllowComputerControl, forKey: Keys.agentAllowComputerControl) }
    }

    var composioEnabled: Bool {
        didSet { defaults.set(composioEnabled, forKey: Keys.composioEnabled) }
    }

    var composioAPIKey: String {
        didSet { defaults.set(composioAPIKey, forKey: Keys.composioAPIKey) }
    }

    var composioURL: String {
        didSet { defaults.set(composioURL, forKey: Keys.composioURL) }
    }

    var composioAllowlist: [String] {
        didSet { defaults.set(composioAllowlist, forKey: Keys.composioAllowlist) }
    }

    var mcpServersJSON: String {
        didSet { defaults.set(mcpServersJSON, forKey: Keys.mcpServersJSON) }
    }

    /// Where "my Google account" comes from (PL-09): this Mac's own accounts, or Google's sign-in.
    /// Nil until the person picks; an unset choice resolves from facts (`GoogleSource.effective`).
    var googleSource: GoogleSource? {
        didSet {
            if let googleSource { defaults.set(googleSource.rawValue, forKey: Keys.googleSource) }
            else { defaults.removeObject(forKey: Keys.googleSource) }
        }
    }

    /// Whether the first-launch permissions checklist has been dismissed. The checklist
    /// itself stays reachable from Settings, so this only decides whether it opens by
    /// itself — not whether the app is usable.
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.hasCompletedOnboarding) }
    }

    /// Check ownership before a fixture changes any preference.
    var usesHarnessPreferencesForTesting: Bool {
        AppStorageEnvironment.isIsolated && defaults === SelfTestHarnessDefaults.suite
            && defaults !== UserDefaults.standard
    }

    enum Keys {
        static let moduleDictationEnabled = "moduleDictationEnabled"
        static let moduleMeetingsEnabled = "moduleMeetingsEnabled"
        static let pushToTalkKey = "pushToTalkKey"
        static let commandModeEnabled = "commandModeEnabled"
        static let commandModeKey = "commandModeKey"
        static let cleanupEnabled = "cleanupEnabled"
        static let soundEnabled = "soundEnabled"
        static let engine = "engine"
        static let dictationLanguage = "dictationLanguage"
        static let cleanupEngine = "cleanupEngine"
        static let cleanupFixesGrammar = "cleanupFixesGrammar"
        static let cleanupTone = "cleanupTone"
        static let cleanupFormatsLists = "cleanupFormatsLists"
        static let cleanupContext = "cleanupContext"
        static let cleanupSkipsModelWhenBusy = "cleanupSkipsModelWhenBusy"
        /// The key `ScreenContextStore` wrote before this moved onto `Settings`. Unchanged on
        /// purpose: a renamed key is a silently reset preference.
        static let screenContextEnabled = "screenContextEnabled"
        static let legacySmartCleanup = "smartCleanup"
        static let compareMode = "compareMode"
        static let llmMetalEnabled = "llmMetalEnabled"
        static let hudPlacement = "hudPlacement"
        static let switchAwayBehavior = "switchAwayBehavior"
        static let dictationHistoryRetention = "dictationHistoryRetention"
        static let autoSendEnabled = "autoSendEnabled"
        static let autoSendApps = "autoSendApps"
        static let dictionaryLearning = "dictionaryLearning"
        static let dictionaryReviewDismissedFingerprint = "dictionaryReviewDismissedFingerprint"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let googleSource = "googleSource"
        static let meetingsKeepAudio = "meetingsKeepAudio"
        static let meetingsDiarize = "meetingsDiarize"
        static let meetingsDiarizeOfferDismissed = "meetingsDiarizeOfferDismissed"
        static let meetingsFinalPass = "meetingsFinalPass"
        static let meetingLiveUnderstanding = "meetingLiveUnderstanding"
        static let meetingsDeleteAudioAfterNotes = "meetingsDeleteAudioAfterNotes"
        static let notesAutoGenerate = "notesAutoGenerate"
        static let notesRelatedContext = "notesRelatedContext"
        static let agentModelProvider = "agentModelProvider"
        static let openRouterNotesModelID = "openRouterNotesModelID"
        static let openRouterAgentModelID = "openRouterAgentModelID"
        static let openRouterNotesContextTokens = "openRouterNotesContextTokens"
        static let openRouterAgentContextTokens = "openRouterAgentContextTokens"
        static let openRouterModelReasons = "openRouterModelReasons"
        static let meetingsAutoRecord = "meetingsAutoRecord"
        static let meetingLeadMinutes = "meetingLeadMinutes"
        static let meetingAutoRecordOverrides = "meetingAutoRecordOverrides"
        static let callDetectionEnabled = "callDetectionEnabled"
        static let callDetectionAutoRecord = "callDetectionAutoRecord"
        static let callAppAnswers = "callAppAnswers"
        static let callAppsSeen = "callAppsSeen"
        static let callAnswersOwnerMigrationV1 = "callAnswersOwnerMigrationV1"
        static let calendarEventKitEnabled = "calendarEventKitEnabled"
        static let calendarGoogleEnabled = "calendarGoogleEnabled"
        static let googleClientID = "googleClientID"
        static let googleClientSecret = "googleClientSecret"
        static let googleCalendarIDs = "googleCalendarIDs"
        static let agentEnabled = "agentEnabled"
        static let imessageEnabled = "imessageEnabled"
        static let agentAutoRunReadTools = "agentAutoRunReadTools"
        static let agentLiveDuringMeeting = "agentLiveDuringMeeting"
        static let voiceWakeEnabled = "voiceWakeEnabled"
        static let agentVoiceIdentifier = "agentVoiceIdentifier"
        static let agentVoiceEngine = "agentVoiceEngine"
        static let agentPersonaEnabled = PersonaStore.enabledDefaultsKey
        static let agentMemoryEnabled = MemorySnapshotCache.enabledDefaultsKey
        static let agentMemoryReviewModel = MemoryReviewModelChoice.defaultsKey
        static let agentSessionIdleMinutes = AgentSessionBoundary.idleDefaultsKey
        static let agentSchedulesEnabled = "agentSchedulesEnabled"
        static let agentQuietHoursStart = "agentQuietHoursStart"
        static let agentQuietHoursEnd = "agentQuietHoursEnd"
        static let agentNativeToolCalling = "agentNativeToolCalling"
        static let agentRoutineSpeech = "agentRoutineSpeech"
        static let agentLaunchAtLogin = "agentLaunchAtLogin"
        static let knowledgeIndexEnabled = KnowledgeIndexSettings.enabledKey
        static let knowledgeIncludeConversations = KnowledgeIndexSettings.includeConversationsKey
        static let knowledgeIncludeDictation = KnowledgeIndexSettings.includeDictationKey
        static let knowledgeIncludeRoutines = KnowledgeIndexSettings.includeRoutinesKey
        static let knowledgeEmbedder = KnowledgeIndexSettings.embedderKey
        static let knowledgeAgentToolsEnabled = KnowledgeToolGate.enabledKey
        static let knowledgeGraphEnabled = KnowledgeIndexSettings.graphKey
        static let knowledgeGraphCloudConsent = KnowledgeIndexSettings.graphCloudConsentKey
        static let visionCloudConsent = "visionCloudConsent"
        static let agentPocketVoice = "agentPocketVoice"
        static let wakePhrase = "wakePhrase"
        static let wakeSensitivity = "wakeSensitivity"
        static let listenWhileSleeping = "listenWhileSleeping"
        static let agentShortcutEnabled = "agentShortcutEnabled"
        static let agentShortcut = "agentShortcut"
        static let agentBackend = "agentBackend"
        static let agentResponsiveness = "agentResponsiveness"
        static let acpBackendID = "acpBackendID"
        static let agentAutoSearchFiles = "agentAutoSearchFiles"
        static let agentAllowComputerControl = "agentAllowComputerControl"
        static let composioEnabled = "composioEnabled"
        static let composioAPIKey = "composioAPIKey"
        static let composioURL = "composioURL"
        static let composioAllowlist = "composioAllowlist"
        static let mcpServersJSON = "mcpServersJSON"
    }

    var cleanupPreferences: CleanupPreferences {
        CleanupPreferences(
            tone: cleanupTone,
            formatsLists: cleanupFormatsLists,
            context: cleanupContext
        )
    }
}
