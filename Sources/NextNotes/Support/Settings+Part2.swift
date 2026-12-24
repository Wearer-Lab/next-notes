import AppKit
import Foundation
import NextNotesCore
import Observation

/// Which speech engine transcribes an utterance.
enum SpeechEngineChoice: String, CaseIterable, Sendable {
    case automatic, phonon, voz, parakeet, ultra, apple
    var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .phonon: "Phonon 2"
        case .voz: "Voz"
        case .parakeet: "Parakeet v3"
        case .ultra: "Parakeet Ultra"
        case .apple: "Apple (no download)"
        }
    }
    var showsLiveText: Bool { true }
}

/// Which local model performs the semantic cleanup pass.
enum CleanupEngineChoice: String, CaseIterable, Sendable {
    case apple
    case s1Mini
    case miniCPM

    var displayName: String {
        switch self {
        case .apple: "Apple Foundation Model"
        case .s1Mini: "S1-mini by Superwhisper"
        case .miniCPM: "MiniCPM 5"
        }
    }
}

/// User-facing tone names. S1-mini has four trained control values; `balanced` deliberately
/// maps to its recommended `semi-formal` register rather than inventing an unsupported token.
enum CleanupTone: String, CaseIterable, Sendable {
    case casual
    case semiCasual
    case balanced
    case semiFormal
    case formal

    var displayName: String {
        switch self {
        case .casual: "Casual"
        case .semiCasual: "Semi-casual"
        case .balanced: "Balanced"
        case .semiFormal: "Semi-formal"
        case .formal: "Formal"
        }
    }

    var s1MiniValue: String {
        switch self {
        case .casual: "casual"
        case .semiCasual: "semi-casual"
        case .balanced, .semiFormal: "semi-formal"
        case .formal: "formal"
        }
    }
}

/// Voice-agent effort only. Dictation and meeting recording never read this preference.
enum AgentResponsiveness: String, CaseIterable, Sendable, Identifiable {
    case fast
    case balanced
    case deep

    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }

    var localAnswerTokenBudget: Int {
        switch self {
        case .fast: 128
        case .balanced: 256
        case .deep: 500
        }
    }

    var toolRoundLimit: Int {
        switch self {
        case .fast, .balanced: 4
        case .deep: 8
        }
    }

    var toolCallLimit: Int {
        switch self {
        case .fast: 4
        case .balanced, .deep: 8
        }
    }
}

/// Where the app shows what it is hearing while you dictate.
/// What to do when the user switches apps while a dictation is still being transcribed.
///
/// The tail between releasing the key and having text to insert is seconds long — drain,
/// transcribe, then cleanup — and the user is free to walk away inside it. Something has to
/// happen to that text, and which thing is genuinely a matter of taste: interrupting to
/// deliver it, or holding it somewhere safe.
enum SwitchAwayBehavior: String, CaseIterable, Sendable, Identifiable {
    /// Bring the original app back to the front and type it there.
    case returnToApp
    /// Type it wherever the caret happens to be now.
    case insertWhereFocused
    /// Copy it and leave the front app alone.
    case copyToClipboard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .returnToApp: "Switch back and insert it"
        case .insertWhereFocused: "Insert it wherever I am"
        case .copyToClipboard: "Copy it to the clipboard"
        }
    }

    var explanation: String {
        switch self {
        case .returnToApp:
            "The app you dictated into comes back to the front. This interrupts whatever "
                + "you moved on to, which is the price of the text arriving where you meant it."
        case .insertWhereFocused:
            "Whatever you have moved to receives the text. If that is not a text field, "
                + "the dictation is lost — this is how Next Notes behaved before the setting "
                + "existed."
        case .copyToClipboard:
            "Nothing is typed and nothing is interrupted; press ⌘V when you are ready. "
                + "Your previous clipboard contents are replaced."
        }
    }
}

/// What to do with the corrections implied by editing a past transcript.
enum DictionaryLearning: String, CaseIterable, Sendable, Identifiable {
    /// Show what was learned and let the user pick. The default, because a dictionary rule
    /// applies to every future transcript and a wrong one is quietly expensive.
    case ask
    /// Trust the edit and file it.
    case automatic
    /// Edit the transcript, learn nothing from it.
    case off

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ask: "Ask before adding it"
        case .automatic: "Add it to the dictionary"
        case .off: "Don't learn from edits"
        }
    }

    var explanation: String {
        switch self {
        case .ask:
            "Correcting a past transcript proposes the change as a dictionary rule, and "
                + "you choose which ones to keep."
        case .automatic:
            "Corrections are filed as you make them. Faster, but a rule you did not mean "
                + "applies to every transcript after it — the Dictionary tab is where to undo one."
        case .off:
            "Transcripts stay editable; nothing is inferred from the edit."
        }
    }
}

/// Whether Return is pressed after a dictation lands in a text field.
///
/// On (the default) means every app. Off means only the apps the user picked — and none
/// at all until they pick one. The origin is the app captured at key-down, not whichever
/// one happens to be frontmost after the tail.
enum AutoSendPolicy {
    static func shouldSend(
        enabled: Bool,
        selectedApps: [String: String],
        bundleID: String?
    ) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if bundleID == AppIdentity.bundleIdentifier { return false }
        if enabled { return true }
        return selectedApps[bundleID] != nil
    }

    /// What `--selftest-settings` asks of the policy: the four combinations a toggle and
    /// a list can produce, plus the two title-cleaning cases rename depends on. Pure, so
    /// it fails without a grant or a key event.
    static func selfTestFailures() -> [String] {
        var failures: [String] = []
        let slack = "com.tinyspeck.slackmacgap"
        if !shouldSend(enabled: true, selectedApps: [:], bundleID: slack) {
            failures.append("auto-send on should send in any app")
        }
        if shouldSend(enabled: true, selectedApps: [:], bundleID: nil) {
            failures.append("auto-send on should not send without an origin app")
        }
        if shouldSend(enabled: true, selectedApps: [:], bundleID: AppIdentity.bundleIdentifier) {
            failures.append("auto-send should never press Return in Next Notes")
        }
        if shouldSend(enabled: false, selectedApps: [:], bundleID: slack) {
            failures.append("auto-send off with no apps should be manual")
        }
        if !shouldSend(
            enabled: false,
            selectedApps: [slack: "Slack"],
            bundleID: slack
        ) {
            failures.append("auto-send off should send in a selected app")
        }
        if shouldSend(
            enabled: false,
            selectedApps: [slack: "Slack"],
            bundleID: "com.apple.mail"
        ) {
            failures.append("auto-send off should stay manual in other apps")
        }
        if MeetingTitle.cleaned("  Stand-up  ") != "Stand-up" {
            failures.append("meeting title should trim")
        }
        if MeetingTitle.cleaned("   ") != nil {
            failures.append("blank meeting title should be rejected")
        }
        return failures
    }
}

enum HUDPlacement: String, CaseIterable, Sendable, Identifiable {
    /// The island at the top of the screen — hugging the notch on a Mac that has one, and
    /// a capsule under the menu bar on one that doesn't.
    case notch
    /// The floating capsule above the Dock, which is where the HUD has always been.
    case bottom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .notch: "At the top of the screen"
        case .bottom: "Above the Dock"
        }
    }
}

enum CleanupContext: String, CaseIterable, Sendable {
    case general
    case email

    var displayName: String { self == .general ? "General" : "Email" }
}

/// How much dictation history to keep (D-15a).
///
/// Forever is the default and stays the default: a transcript is the only copy of
/// something the user said, and deleting one is a decision they make, not one the app
/// makes for them. The two limits exist because `runs.jsonl` grows without bound — about
/// 1.5 KB a run with its cleanup record — and nothing else in the app prunes it.
enum DictationHistoryRetention: String, CaseIterable, Sendable, Identifiable {
    case forever
    case days90
    case rows5000

    var id: String { rawValue }

    /// What the picker says, in the words a person would use.
    var displayName: String {
        switch self {
        case .forever: "Forever"
        case .days90: "90 days"
        case .rows5000: "Last 5,000"
        }
    }

    /// The sentence under the picker, per choice.
    var explanation: String {
        switch self {
        case .forever:
            "Nothing is deleted. A transcript is the only copy of what you said, so this "
                + "is what the app ships with."
        case .days90:
            "Transcripts older than 90 days are removed, at launch, once a day."
        case .rows5000:
            "Only the most recent 5,000 transcripts are kept. Older ones are removed, at "
                + "launch, once a day."
        }
    }

    /// Runs older than this are pruned; `nil` when age is not the limit.
    var maxAgeDays: Double? {
        switch self {
        case .forever, .rows5000: nil
        case .days90: 90
        }
    }

    /// How many runs are kept, oldest first; `nil` when the count is not the limit.
    var maxRuns: Int? {
        switch self {
        case .forever, .days90: nil
        case .rows5000: 5_000
        }
    }
}

struct CleanupPreferences: Sendable {
    let tone: CleanupTone
    let formatsLists: Bool
    let context: CleanupContext
}

extension Settings {
    /// Assistant activation uses the existing Workspace choice, not a second switch.
    func isModuleEnabled(_ module: AppModule) -> Bool {
        ModulePolicy.isEnabled(module, dictation: moduleDictationEnabled,
            meetings: moduleMeetingsEnabled, assistant: agentEnabled)
    }

    /// Records an explicit answer, in either direction.
    ///
    /// Also the only writer of the stored key, which keeps that key meaning exactly one
    /// thing: that somebody said so. A default applied because models arrived must not
    /// leave a stored answer behind, or the next launch would read it as a decision.
    func chooseDiarization(_ on: Bool) {
        meetingsDiarizeChoice = on
        meetingsDiarize = on
        defaults.set(on, forKey: Keys.meetingsDiarize)
    }

    /// Re-applies the default when the models arrive mid-session.
    ///
    /// The Models tab and the one-time offer both fetch the speaker models without
    /// touching the switch, and a Mac that downloaded them an hour ago should not have to
    /// be relaunched to be believed. Refuses while a stored answer exists, in either
    /// direction.
    func applyDiarizationDefaultIfUnchosen() {
        guard meetingsDiarizeChoice == nil else { return }
        let resolved = Self.diarizationDefault(stored: nil, modelsPresent: MeetingDiarizer.isDownloaded)
        if meetingsDiarize != resolved { meetingsDiarize = resolved }
    }

    /// The answer with no stored choice: the models' presence, and nothing else.
    ///
    /// Pure, nonisolated, and taking the models as an argument so a self-test can ask it
    /// about a throwaway defaults suite and a hypothetical machine rather than about this
    /// Mac's disk — the same shape as `initialKnowledgeIndexEnabled(from:)` below.
    nonisolated static func diarizationDefault(stored: Bool?, modelsPresent: Bool) -> Bool {
        stored ?? modelsPresent
    }

    /// The same answer, read from a defaults suite. What `--selftest-onboarding` drives.
    nonisolated static func initialDiarize(from defaults: UserDefaults, modelsPresent: Bool) -> Bool {
        diarizationDefault(
            stored: defaults.object(forKey: Keys.meetingsDiarize) as? Bool,
            modelsPresent: modelsPresent
        )
    }

    /// The stored answer for one event, or nil when the heuristic decides.
    func autoRecordOverride(forEvent key: String) -> Bool? {
        meetingAutoRecordOverrides[key]
    }

    /// Records or clears one event's answer. `nil` hands the event back to the heuristic.
    func setAutoRecordOverride(_ value: Bool?, forEvent key: String) {
        var overrides = meetingAutoRecordOverrides
        overrides[key] = value
        meetingAutoRecordOverrides = overrides
    }

    /// The stored answer for one app's calls, or nil when the global switch decides.
    func callAnswer(forApp bundleID: String) -> CallPolicy.AppAnswer? {
        callAppAnswers[bundleID].flatMap(CallPolicy.AppAnswer.init(rawValue:))
    }

    /// Records or clears one app's answer. `nil` hands its calls back to the global switch.
    func setCallAnswer(_ value: CallPolicy.AppAnswer?, forApp bundleID: String) {
        var answers = callAppAnswers
        answers[bundleID] = value?.rawValue
        callAppAnswers = answers
    }

    /// Notes that an app has used the microphone, so it can be answered for.
    ///
    /// The name is refreshed as well as the identifier: an app that was running unbundled
    /// the first time it was seen, or was renamed, should not be listed forever under
    /// whatever it was called then.
    func rememberCallApp(bundleID: String, name: String) {
        var seen = callAppsSeen
        seen[bundleID] = name
        callAppsSeen = seen
    }

    /// M-02: answers stored against a helper id belong to the owning app.
    ///
    /// One-shot, guarded by `callAnswersOwnerMigrationV1`: moves `*.helper` rows in
    /// `callAppAnswers` / `callAppsSeen` to the installed owner, keeping the more
    /// cautious answer on a collision and dropping denied ids. Never runs under the
    /// self-test harness — the harness must not touch the user's defaults; the
    /// self-test calls the pure `AudioProcessOwner.migrate` directly.
    func migrateCallAnswersToOwnersIfNeeded() {
        guard !AppStorageEnvironment.isIsolated else { return }
        guard !defaults.bool(forKey: Keys.callAnswersOwnerMigrationV1) else { return }
        let migrated = AudioProcessOwner.migrate(
            answers: callAppAnswers,
            seen: callAppsSeen,
            installedApp: {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
            }
        )
        let moved = (Set(callAppAnswers.keys).subtracting(migrated.answers.keys).sorted()
            + Set(callAppsSeen.keys).subtracting(migrated.seen.keys).sorted()
            .map { "seen:\($0)" })
            .joined(separator: ", ")
        callAppAnswers = migrated.answers
        callAppsSeen = migrated.seen
        // `didSet` does not fire during `init`, so write through by hand.
        defaults.set(migrated.answers, forKey: Keys.callAppAnswers)
        defaults.set(migrated.seen, forKey: Keys.callAppsSeen)
        defaults.set(true, forKey: Keys.callAnswersOwnerMigrationV1)
        // Bundle ids are not personal data.
        Log.calls.info("migrated call answers to owning apps: \(moved, privacy: .public)")
    }

    /// Whether Return should follow a successful insert into this app.
    ///
    /// `bundleID` is the app the text actually landed in — the origin captured at
    /// key-down, or the frontmost app when the user asked to insert wherever they are.
    func shouldAutoSend(to bundleID: String?) -> Bool {
        AutoSendPolicy.shouldSend(
            enabled: autoSendEnabled,
            selectedApps: autoSendApps,
            bundleID: bundleID
        )
    }

    func addAutoSendApp(bundleID: String, name: String) {
        var apps = autoSendApps
        apps[bundleID] = name
        autoSendApps = apps
    }

    func removeAutoSendApp(bundleID: String) {
        var apps = autoSendApps
        apps[bundleID] = nil
        autoSendApps = apps
    }

    /// Exercise the actual settings writers and a fresh reader of their domain.
    /// Refuse before writing if a harness accidentally selected the owner's domain.
    func harnessPreferenceFailures() -> [String] {
        guard usesHarnessPreferencesForTesting else {
            return ["Settings does not use isolated harness preferences"]
        }
        let ownerBefore = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        let savedKeep = meetingsKeepAudio
        let savedFinal = meetingsFinalPass
        let savedNotes = notesAutoGenerate
        defer {
            meetingsKeepAudio = savedKeep
            meetingsFinalPass = savedFinal
            notesAutoGenerate = savedNotes
        }
        meetingsKeepAudio.toggle()
        meetingsFinalPass.toggle()
        notesAutoGenerate.toggle()
        guard let reader = UserDefaults(suiteName: SelfTestHarnessDefaults.suiteName) else {
            return ["Isolated preference reader unavailable"]
        }
        var failures: [String] = []
        for (key, expected) in [
            (Keys.meetingsKeepAudio, meetingsKeepAudio),
            (Keys.meetingsFinalPass, meetingsFinalPass),
            (Keys.notesAutoGenerate, notesAutoGenerate),
        ] where reader.object(forKey: key) == nil || reader.bool(forKey: key) != expected {
            failures.append("Isolated preference did not reach fresh reader: \(key)")
        }
        if !ownerBefore.isEqual(to: UserDefaults.standard.dictionaryRepresentation()) {
            failures.append("Settings writes changed owner preferences")
        }
        return failures
    }

    /// The knowledge-index switch with no stored value, from the one constant. Taking the
    /// defaults instance is what lets a self-test read a throwaway suite rather than the
    /// user's own keys.
    nonisolated static func initialKnowledgeIndexEnabled(from defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.knowledgeIndexEnabled) as? Bool ?? KnowledgeIndexSettings.defaultEnabled
    }

    /// The Agent's knowledge-tools switch with no stored value, from the one constant.
    nonisolated static func initialKnowledgeAgentToolsEnabled(from defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.knowledgeAgentToolsEnabled) as? Bool ?? KnowledgeToolGate.defaultEnabled
    }

    /// The same reader used at launch, with an isolated defaults suite available to tests.
    nonisolated static func initialModuleEnabled(_ module: AppModule, from defaults: UserDefaults) -> Bool {
        switch module {
        case .dictation: defaults.object(forKey: Keys.moduleDictationEnabled) as? Bool ?? true
        case .meetings: defaults.object(forKey: Keys.moduleMeetingsEnabled) as? Bool ?? true
        case .assistant: defaults.object(forKey: Keys.agentEnabled) as? Bool ?? false
        }
    }

    nonisolated static func initialSpeechChoice(from defaults: UserDefaults) -> SpeechEngineChoice {
        SpeechEngineChoice(rawValue: defaults.string(forKey: Keys.engine) ?? "") ?? .automatic
    }

    nonisolated static func initialDictationLanguage(from defaults: UserDefaults) -> DictationLanguage {
        DictationLanguage(rawValue: defaults.string(forKey: Keys.dictationLanguage) ?? "") ?? .multi
    }
}
