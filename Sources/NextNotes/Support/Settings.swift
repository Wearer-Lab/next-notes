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

@MainActor
@Observable
final class Settings {
    static let shared = Settings()

    /// Master choices only; behavior-specific preferences remain unchanged when a module is off.
    /// Missing keys keep Dictation and Meetings available for existing users.
    var moduleDictationEnabled: Bool {
        didSet { defaults.set(moduleDictationEnabled, forKey: Keys.moduleDictationEnabled) }
    }

    var moduleMeetingsEnabled: Bool {
        didSet { defaults.set(moduleMeetingsEnabled, forKey: Keys.moduleMeetingsEnabled) }
    }


    var pushToTalkKey: PushToTalkKey {
        didSet {
            if commandModeEnabled, commandModeKey == pushToTalkKey {
                commandModeEnabled = false
            }
            defaults.set(pushToTalkKey.rawValue, forKey: Keys.pushToTalkKey)
        }
    }

    /// Opt-in because a second global modifier key must never be intercepted unexpectedly.
    var commandModeEnabled: Bool {
        didSet {
            // Two event taps consuming the same modifier would start two recordings and make
            // the key unusable. Refuse that persisted/configured state by switching the
            // optional feature back off.
            if commandModeEnabled, commandModeKey == pushToTalkKey {
                commandModeEnabled = false
            }
            defaults.set(commandModeEnabled, forKey: Keys.commandModeEnabled)
        }
    }

    /// Hold this key after selecting editable text, then speak an editing instruction.
    var commandModeKey: PushToTalkKey {
        didSet {
            if commandModeEnabled, commandModeKey == pushToTalkKey {
                commandModeEnabled = false
            }
            defaults.set(commandModeKey.rawValue, forKey: Keys.commandModeKey)
        }
    }

    var dictationLanguage: DictationLanguage {
        didSet { defaults.set(dictationLanguage.rawValue, forKey: Keys.dictationLanguage) }
    }

    var resolvedSpeechEngine: SpeechEngineChoice {
        ASRModelCatalog.resolved(engine, language: dictationLanguage)
    }

    var engine: SpeechEngineChoice {
        didSet { defaults.set(engine.rawValue, forKey: Keys.engine) }
    }

    /// Run every engine on each recording and show them side by side, instead of
    /// transcribing with one. Nothing is typed into the focused app in this mode.
    var compareMode: Bool {
        didSet { defaults.set(compareMode, forKey: Keys.compareMode) }
    }

    /// Run the cleanup pass before injecting. Off = raw engine output.
    var cleanupEnabled: Bool {
        didSet { defaults.set(cleanupEnabled, forKey: Keys.cleanupEnabled) }
    }

    /// Choose between the entirely local semantic cleanup engines.
    var cleanupEngine: CleanupEngineChoice {
        didSet { defaults.set(cleanupEngine.rawValue, forKey: Keys.cleanupEngine) }
    }

    /// Repair grammar, not only punctuation — the Grammarly job, done locally.
    ///
    /// Only the Apple engine can do this. S1-mini is a purpose-trained punctuation and
    /// capitalisation model, not an instruction-following one; it has no grammar mode to
    /// switch on. `activeFormatter` therefore uses Apple alone when this is on, even if the
    /// cleanup picker says S1-mini — chaining the two was a second wait that often timed
    /// out and left the unformatted S1 text as what got typed.
    ///
    /// On by default because it measured both better and faster than the alternative: over
    /// the 28 evaluation cases, Apple returned 19 clean against the app LLM's 14
    /// (Qwen3.5-4B at the time), at a warm median
    /// of 0.686s against 7.41s. See `--selftest-cleanup apple-grammar`.
    ///
    /// The 2026-09-30 head-to-head (`--selftest-cleanup app-llm-compare`, 42
    /// cases) moved the picture: MiniCPM5-2B answers 39 clean at 0.59 s median
    /// against Apple's 42 at 3.03 s — the speed-for-quality trade, not a sweep.
    /// MiniCPM is a picker row for that reason; Apple stays the default for the
    /// reason above it. This switch only names the grammar-capable default path.
    var cleanupFixesGrammar: Bool {
        didSet { defaults.set(cleanupFixesGrammar, forKey: Keys.cleanupFixesGrammar) }
    }

    var cleanupTone: CleanupTone {
        didSet { defaults.set(cleanupTone.rawValue, forKey: Keys.cleanupTone) }
    }

    var cleanupFormatsLists: Bool {
        didSet { defaults.set(cleanupFormatsLists, forKey: Keys.cleanupFormatsLists) }
    }

    var cleanupContext: CleanupContext {
        didSet { defaults.set(cleanupContext.rawValue, forKey: Keys.cleanupContext) }
    }

    /// Let short dictations skip the cleanup model while the Mac is busy — memory pressure, a
    /// hot or Low Power Mac, or live transcription or meeting notes holding the model — and take
    /// rule-based cleanup instead. `CleanupRouter` is where this is read.
    ///
    /// Off by default, because rule-based cleanup on its own is not good enough to type into
    /// somebody's document: it keeps "acoustic dash echo dot md" as spoken, leaves repeated
    /// clauses in, and cannot fix a misheard word. The switch is for somebody who would rather
    /// have rough text immediately than good text a moment later when the machine is
    /// struggling. A dictation that names something on screen still uses the model, because
    /// rules cannot write the reference at all.
    var cleanupSkipsModelWhenBusy: Bool {
        didSet { defaults.set(cleanupSkipsModelWhenBusy, forKey: Keys.cleanupSkipsModelWhenBusy) }
    }

    /// Read the file, folder and tab names visible in the app being dictated into, and use them
    /// to resolve a spoken file name. See `ScreenContextStore`, which owns the harvest itself
    /// and reads this through `isEnabled`.
    ///
    /// On by default. The harvest costs up to 250 ms of a window in which the user is holding a key
    /// anyway, and it is scoped to three hand-tested editors — everywhere else the answer is
    /// already "no adapter", so the switch has nothing to turn off. Off is for somebody who does
    /// not want another application's window read at all, which is a position worth honouring
    /// without argument.
    var screenContextEnabled: Bool {
        didSet { defaults.set(screenContextEnabled, forKey: Keys.screenContextEnabled) }
    }

    /// Where the dictation HUD appears.
    ///
    /// The default is decided by the hardware rather than fixed: on a Mac with a notch the
    /// island grows out of a strip of screen that is already dead, and on one without it
    /// the same capsule would sit over the top of whatever the user is typing into — so
    /// that machine keeps the HUD above the Dock. Only dictation is placed by this; the
    /// island still announces meetings and notes either way, because those are
    /// notifications rather than a live readout of something being held down.
    var hudPlacement: HUDPlacement {
        didSet { defaults.set(hudPlacement.rawValue, forKey: Keys.hudPlacement) }
    }

    /// What happens to a dictation when the user changes apps before it is ready.
    ///
    /// Only consulted when they actually switched: staying put takes the same path it
    /// always did.
    var switchAwayBehavior: SwitchAwayBehavior {
        didSet { defaults.set(switchAwayBehavior.rawValue, forKey: Keys.switchAwayBehavior) }
    }

    /// How much dictation history to keep.
    ///
    /// Off by default: `.forever` is the shipped behaviour, and the only thing this
    /// setting can do is delete a transcript the user has not asked to lose.
    var dictationHistoryRetention: DictationHistoryRetention {
        didSet {
            defaults.set(dictationHistoryRetention.rawValue, forKey: Keys.dictationHistoryRetention)
        }
    }

    /// Press Return after the text is typed, so Slack / Messages / mail send it.
    ///
    /// On by default: the point of dictating into a composer is usually to send, and a
    /// leftover Return the user has to press themselves is the one extra step this
    /// setting exists to remove. Off is for people who want that step back everywhere
    /// except the apps they list in `autoSendApps`.
    var autoSendEnabled: Bool {
        didSet { defaults.set(autoSendEnabled, forKey: Keys.autoSendEnabled) }
    }

    /// Apps that still press Return when `autoSendEnabled` is off, keyed by bundle
    /// identifier to the name a person would recognise.
    var autoSendApps: [String: String] {
        didSet { defaults.set(autoSendApps, forKey: Keys.autoSendApps) }
    }

    /// Whether editing a past transcript teaches the dictionary.
    var dictionaryLearning: DictionaryLearning {
        didSet { defaults.set(dictionaryLearning.rawValue, forKey: Keys.dictionaryLearning) }
    }

    /// Fingerprint of the suspicious dictionary rules the review notice was last
    /// dismissed for. A new suspicious rule changes the fingerprint, so the notice
    /// shows again; keeping the rules hides it until then.
    var dictionaryReviewDismissedFingerprint: String {
        didSet {
            defaults.set(
                dictionaryReviewDismissedFingerprint,
                forKey: Keys.dictionaryReviewDismissedFingerprint)
        }
    }

    /// Play a short tick when capture starts and stops.
    var soundEnabled: Bool {
        didSet { defaults.set(soundEnabled, forKey: Keys.soundEnabled) }
    }

    /// Let llama.cpp use the GPU. The escape hatch for the Metal backend wedging
    /// MTLCompilerService on some macOS 26 builds; takes effect at next launch because the
    /// backend is initialized once per process.
    var llmMetalEnabled: Bool {
        didSet { defaults.set(llmMetalEnabled, forKey: Keys.llmMetalEnabled) }
    }

    /// Keep the recorded meeting audio next to the transcript.
    ///
    /// Off by default: an hour of two-channel 16 kHz audio is roughly 230 MB, and the
    /// transcript — the thing the notes are actually written from — is a few kilobytes.
    /// Turn it on to be able to listen back. Diarization does not need it: a meeting that
    /// is going to have its speakers identified records audio either way and drops it again
    /// afterwards.
    var meetingsKeepAudio: Bool {
        didSet { defaults.set(meetingsKeepAudio, forKey: Keys.meetingsKeepAudio) }
    }

    /// Tell the other participants apart on the system track once a meeting has finished.
    ///
    /// On by default once the models are on disk (M-15). It used to be off because it
    /// needs a second model and a temporary recording, and a fresh install therefore
    /// labelled every remote voice "Others" with the notes' action items Unassigned until
    /// the owner found this switch. The cost only exists on a Mac that has not paid it
    /// yet, so the effective answer with nothing stored follows the models, and a
    /// meeting that actually needs it offers it (`DiarizationOffer`) rather than turning
    /// it on behind somebody's back. An explicit answer, in either direction, always
    /// wins — `chooseDiarization(_:)` is the only writer a person's tap goes through.
    var meetingsDiarize: Bool

    /// The person's own answer, or nil when they have never touched the switch.
    ///
    /// What separates "off because they said no" from "off because the models are not here
    /// yet" — the one distinction this setting cannot get wrong, because getting it wrong
    /// re-asks a person who already answered.
    var meetingsDiarizeChoice: Bool?



    /// Whether the one-time offer has already been answered (M-15).
    var meetingsDiarizeOfferDismissed: Bool {
        didSet { defaults.set(meetingsDiarizeOfferDismissed, forKey: Keys.meetingsDiarizeOfferDismissed) }
    }



    /// Re-transcribe each meeting track in long windows after Stop (M-01).
    ///
    /// On by default: the 2–5 s live windows flip short French stretches into
    /// English-sounding text, and the pass fixes most of it at ≤ 5 % of the meeting's
    /// length. Records a temporary file when nothing else would, released with it.
    var meetingsFinalPass: Bool {
        didSet { defaults.set(meetingsFinalPass, forKey: Keys.meetingsFinalPass) }
    }

    /// Re-read the live transcript while the meeting is still running, so topics and
    /// requests appear during the call instead of only in the notes afterwards (M-14).
    ///
    /// Three states, and **no stored value is the point**: automatic. With nothing stored the
    /// pass follows the model that would answer — on when it runs on this Mac (the model Next
    /// Notes runs itself, or Apple's), off when it is an online model or a model app reached
    /// over the network, because a minute of live meeting text is not something to send
    /// somewhere every minute unasked. Turning it on here *is* the consent for exactly that;
    /// turning it off means it never runs, whatever the model is.
    ///
    /// `MeetingContextReconciler.isEnabled` is the one place that answer is computed, from
    /// this and the role store's decision — the effective value is not written here, so
    /// nothing can be stored that disagrees with it.
    var meetingLiveUnderstanding: Bool? {
        didSet {
            if let meetingLiveUnderstanding {
                defaults.set(meetingLiveUnderstanding, forKey: Keys.meetingLiveUnderstanding)
            } else {
                // Not `set(nil, forKey:)`: that stores NSNull rather than removing the key,
                // so the third state would come back as a value that is neither yes nor no.
                defaults.removeObject(forKey: Keys.meetingLiveUnderstanding)
            }
        }
    }

    /// Throw the recording away once the notes have been written.
    ///
    /// For keeping the audio only as long as the things made from it need it — diarization
    /// reads the system channel, and nothing after that does. Ignored when the audio isn't
    /// being kept in the first place; a meeting recorded only so its speakers could be
    /// identified always drops its audio afterwards.
    var meetingsDeleteAudioAfterNotes: Bool {
        didSet { defaults.set(meetingsDeleteAudioAfterNotes, forKey: Keys.meetingsDeleteAudioAfterNotes) }
    }

    /// Start recording by itself when a calendar meeting begins.
    ///
    /// On by default because a note-taker that has to be remembered is a note-taker that
    /// misses the meeting you most wanted notes from. Every event is still individually
    /// refusable through `meetingAutoRecordOverrides`, and the scheduler only ever claims
    /// events that look like real meetings.
    var meetingsAutoRecord: Bool {
        didSet { defaults.set(meetingsAutoRecord, forKey: Keys.meetingsAutoRecord) }
    }

    /// How many minutes before the start time the meeting is armed and announced.
    ///
    /// One minute by default: long enough to press Skip on the notification, short enough
    /// that the armed row isn't sitting there through the previous meeting.
    var meetingLeadMinutes: Int {
        didSet { defaults.set(meetingLeadMinutes, forKey: Keys.meetingLeadMinutes) }
    }

    /// Per-event answers to "record this one?", keyed by `MeetingEvent.overrideKey`.
    ///
    /// An explicit answer beats both the heuristic and the global switch, in either
    /// direction: the one recurring stand-up you never want recorded, and the one-to-one
    /// with no conference link that you do.
    var meetingAutoRecordOverrides: [String: Bool] {
        didSet { defaults.set(meetingAutoRecordOverrides, forKey: Keys.meetingAutoRecordOverrides) }
    }



































































    let defaults = AppStorageEnvironment.isIsolated ? SelfTestHarnessDefaults.suite : UserDefaults.standard








    init() {
        moduleDictationEnabled = Self.initialModuleEnabled(.dictation, from: defaults)
        moduleMeetingsEnabled = Self.initialModuleEnabled(.meetings, from: defaults)
        let raw = defaults.string(forKey: Keys.pushToTalkKey) ?? PushToTalkKey.rightOption.rawValue
        pushToTalkKey = PushToTalkKey(rawValue: raw) ?? .rightOption
        commandModeEnabled = defaults.object(forKey: Keys.commandModeEnabled) as? Bool ?? false
        let commandRaw = defaults.string(forKey: Keys.commandModeKey)
            ?? PushToTalkKey.rightCommand.rawValue
        commandModeKey = PushToTalkKey(rawValue: commandRaw) ?? .rightCommand
        dictationLanguage = Self.initialDictationLanguage(from: defaults)
        // Preserve deliberate existing choices; new selections use the language default.
        engine = Self.initialSpeechChoice(from: defaults)
        cleanupEnabled = defaults.object(forKey: Keys.cleanupEnabled) as? Bool ?? true
        cleanupFixesGrammar = defaults.object(forKey: Keys.cleanupFixesGrammar) as? Bool ?? true
        cleanupSkipsModelWhenBusy = defaults.object(forKey: Keys.cleanupSkipsModelWhenBusy) as? Bool ?? false
        if let rawCleanupEngine = defaults.string(forKey: Keys.cleanupEngine) {
            cleanupEngine = CleanupEngineChoice(rawValue: rawCleanupEngine) ?? .miniCPM
        } else {
            // Benchmark winner (ADR 01): MiniCPM5-2B Q4_K_M on Metal (0.59s median);
            // falls back transparently to Apple FoundationModels when not downloaded.
            cleanupEngine = .miniCPM
            if defaults.bool(forKey: Keys.legacySmartCleanup) {
                defaults.set(CleanupEngineChoice.miniCPM.rawValue, forKey: Keys.cleanupEngine)
            }
        }
        cleanupTone = CleanupTone(
            rawValue: defaults.string(forKey: Keys.cleanupTone) ?? ""
        ) ?? .balanced
        cleanupFormatsLists = defaults.object(forKey: Keys.cleanupFormatsLists) as? Bool ?? true
        cleanupContext = CleanupContext(
            rawValue: defaults.string(forKey: Keys.cleanupContext) ?? ""
        ) ?? .general
        screenContextEnabled = defaults.object(forKey: Keys.screenContextEnabled) as? Bool ?? true
        compareMode = defaults.object(forKey: Keys.compareMode) as? Bool ?? false
        soundEnabled = defaults.object(forKey: Keys.soundEnabled) as? Bool ?? true
        llmMetalEnabled = defaults.object(forKey: Keys.llmMetalEnabled) as? Bool ?? true
        hudPlacement = HUDPlacement(
            rawValue: defaults.string(forKey: Keys.hudPlacement) ?? ""
        ) ?? (IslandGeometry.hasNotch ? .notch : .bottom)
        // Defaults to returning: the alternative was losing the text outright, which is
        // the bug this setting was added alongside.
        dictionaryLearning = DictionaryLearning(
            rawValue: defaults.string(forKey: Keys.dictionaryLearning) ?? ""
        ) ?? .ask
        dictionaryReviewDismissedFingerprint =
            defaults.string(forKey: Keys.dictionaryReviewDismissedFingerprint) ?? ""
        switchAwayBehavior = SwitchAwayBehavior(
            rawValue: defaults.string(forKey: Keys.switchAwayBehavior) ?? ""
        ) ?? .returnToApp
        // Forever, deliberately: this setting can only delete the user's own transcripts,
        // and nothing else in the app prunes `runs.jsonl`.
        dictationHistoryRetention = DictationHistoryRetention(
            rawValue: defaults.string(forKey: Keys.dictationHistoryRetention) ?? ""
        ) ?? .forever
        autoSendEnabled = defaults.object(forKey: Keys.autoSendEnabled) as? Bool ?? true
        autoSendApps = defaults.dictionary(forKey: Keys.autoSendApps) as? [String: String] ?? [:]
        hasCompletedOnboarding = defaults.object(forKey: Keys.hasCompletedOnboarding) as? Bool ?? false
        googleSource = defaults.string(forKey: Keys.googleSource).flatMap(GoogleSource.init(rawValue:))
        meetingsKeepAudio = defaults.object(forKey: Keys.meetingsKeepAudio) as? Bool ?? false
        // Nothing stored means nobody has been asked, so the models decide — and nothing
        // is written here: `didSet` does not fire from `init`, and the stored key is
        // reserved for a person's own answer.
        let diarizeChoice = defaults.object(forKey: Keys.meetingsDiarize) as? Bool
        meetingsDiarizeChoice = diarizeChoice
        meetingsDiarize = Self.diarizationDefault(
            stored: diarizeChoice,
            modelsPresent: MeetingDiarizer.isDownloaded
        )
        meetingsDiarizeOfferDismissed = defaults.object(forKey: Keys.meetingsDiarizeOfferDismissed)
            as? Bool ?? false
        meetingsFinalPass = defaults.object(forKey: Keys.meetingsFinalPass) as? Bool ?? true
        // `as? NSNumber` rather than `as? Bool`: a key that somehow holds NSNull is a value
        // that is neither answer, and it must read back as "never touched" (automatic).
        meetingLiveUnderstanding = (defaults.object(
            forKey: Keys.meetingLiveUnderstanding
        ) as? NSNumber)?.boolValue
        meetingsDeleteAudioAfterNotes = defaults.object(forKey: Keys.meetingsDeleteAudioAfterNotes)
            as? Bool ?? false
        notesAutoGenerate = defaults.object(forKey: Keys.notesAutoGenerate) as? Bool ?? true
        notesRelatedContext = defaults.object(forKey: Keys.notesRelatedContext) as? Bool ?? true
        agentModelProvider = LLMProviderID(
            rawValue: defaults.string(forKey: Keys.agentModelProvider) ?? ""
        ) ?? .appLLM
        openRouterNotesModelID = defaults.string(forKey: Keys.openRouterNotesModelID) ?? ""
        openRouterAgentModelID = defaults.string(forKey: Keys.openRouterAgentModelID) ?? ""
        openRouterNotesContextTokens = defaults.integer(forKey: Keys.openRouterNotesContextTokens)
        openRouterAgentContextTokens = defaults.integer(forKey: Keys.openRouterAgentContextTokens)
        openRouterModelReasons = defaults.dictionary(forKey: Keys.openRouterModelReasons)
            as? [String: Bool] ?? [:]
        meetingsAutoRecord = defaults.object(forKey: Keys.meetingsAutoRecord) as? Bool ?? true
        // Clamped on read as well as on write: a hand-edited or corrupted default of 0 or
        // 4000 would either arm at the start time or arm every meeting of the week.
        let leadMinutes = defaults.object(forKey: Keys.meetingLeadMinutes) as? Int ?? 1
        meetingLeadMinutes = min(max(leadMinutes, Self.leadMinutesRange.lowerBound), Self.leadMinutesRange.upperBound)
        meetingAutoRecordOverrides = defaults.dictionary(forKey: Keys.meetingAutoRecordOverrides)
            as? [String: Bool] ?? [:]
        callDetectionEnabled = defaults.object(forKey: Keys.callDetectionEnabled) as? Bool ?? true
        callDetectionAutoRecord = defaults.object(forKey: Keys.callDetectionAutoRecord) as? Bool ?? false
        callAppAnswers = defaults.dictionary(forKey: Keys.callAppAnswers) as? [String: String] ?? [:]
        callAppsSeen = defaults.dictionary(forKey: Keys.callAppsSeen) as? [String: String] ?? [:]
        calendarEventKitEnabled = defaults.object(forKey: Keys.calendarEventKitEnabled) as? Bool ?? true
        calendarGoogleEnabled = defaults.object(forKey: Keys.calendarGoogleEnabled) as? Bool ?? false
        googleClientID = defaults.string(forKey: Keys.googleClientID) ?? ""
        googleClientSecret = defaults.string(forKey: Keys.googleClientSecret) ?? ""
        googleCalendarIDs = defaults.stringArray(forKey: Keys.googleCalendarIDs) ?? []
        agentEnabled = Self.initialModuleEnabled(.assistant, from: defaults)
        imessageEnabled = defaults.object(forKey: Keys.imessageEnabled) as? Bool ?? false
        agentAutoRunReadTools = defaults.object(forKey: Keys.agentAutoRunReadTools) as? Bool ?? true
        agentLiveDuringMeeting = defaults.object(forKey: Keys.agentLiveDuringMeeting) as? Bool ?? false
        voiceWakeEnabled = defaults.object(forKey: Keys.voiceWakeEnabled) as? Bool ?? false
        agentVoiceIdentifier = defaults.string(forKey: Keys.agentVoiceIdentifier) ?? ""
        let storedVoiceEngine = defaults.string(forKey: Keys.agentVoiceEngine)
        let normalizedVoice = BenchmarkEnginePolicy.normalizedVoiceEngineID(storedVoiceEngine)
        if ["phonon", "pocket", "apple"].contains(normalizedVoice) {
            agentVoiceEngine = normalizedVoice
        } else {
            agentVoiceEngine = BenchmarkEnginePolicy.defaultVoiceEngineID
        }
        agentPocketVoice = defaults.string(forKey: Keys.agentPocketVoice) ?? "alba"
        agentPersonaEnabled = defaults.object(forKey: Keys.agentPersonaEnabled) as? Bool ?? true
        agentMemoryEnabled = defaults.object(forKey: Keys.agentMemoryEnabled) as? Bool ?? true
        agentMemoryReviewModel = defaults.string(forKey: Keys.agentMemoryReviewModel)
            ?? MemoryReviewModelChoice.auto.rawValue
        agentSessionIdleMinutes = defaults.object(forKey: Keys.agentSessionIdleMinutes) as? Int
            ?? AgentSessionBoundary.defaultIdleMinutes
        agentSchedulesEnabled = defaults.object(forKey: Keys.agentSchedulesEnabled) as? Bool ?? true
        agentQuietHoursStart = defaults.string(forKey: Keys.agentQuietHoursStart) ?? "21:00"
        agentQuietHoursEnd = defaults.string(forKey: Keys.agentQuietHoursEnd) ?? "08:00"
        agentRoutineSpeech = defaults.string(forKey: Keys.agentRoutineSpeech) ?? "whenPresent"
        agentLaunchAtLogin = defaults.object(forKey: Keys.agentLaunchAtLogin) as? Bool ?? false
        knowledgeIndexEnabled = Self.initialKnowledgeIndexEnabled(from: defaults)
        knowledgeIncludeConversations = defaults.object(forKey: Keys.knowledgeIncludeConversations) as? Bool ?? true
        knowledgeIncludeDictation = defaults.object(forKey: Keys.knowledgeIncludeDictation) as? Bool ?? false
        knowledgeIncludeRoutines = defaults.object(forKey: Keys.knowledgeIncludeRoutines) as? Bool ?? false
        knowledgeEmbedder = defaults.string(forKey: Keys.knowledgeEmbedder) ?? KnowledgeEmbedderChoice.none.rawValue
        knowledgeAgentToolsEnabled = Self.initialKnowledgeAgentToolsEnabled(from: defaults)
        knowledgeGraphEnabled = defaults.object(forKey: Keys.knowledgeGraphEnabled) as? Bool ?? false
        knowledgeGraphCloudConsent = defaults.object(forKey: Keys.knowledgeGraphCloudConsent) as? Bool ?? false
        visionCloudConsent = defaults.object(forKey: Keys.visionCloudConsent) as? Bool ?? false
        wakePhrase = defaults.string(forKey: Keys.wakePhrase) ?? WakeWordConfiguration.defaultPhrase
        wakeSensitivity = defaults.object(forKey: Keys.wakeSensitivity) as? Double ?? 0.5
        listenWhileSleeping = defaults.object(forKey: Keys.listenWhileSleeping) as? Bool ?? true
        agentShortcutEnabled = defaults.object(forKey: Keys.agentShortcutEnabled) as? Bool ?? true
        agentShortcut = AgentShortcut(rawValue: defaults.string(forKey: Keys.agentShortcut) ?? "") ?? .shiftCommandSpace
        agentBackend = AgentBackendKind(rawValue: defaults.string(forKey: Keys.agentBackend) ?? "") ?? .local
        agentResponsiveness = AgentResponsiveness(
            rawValue: defaults.string(forKey: Keys.agentResponsiveness) ?? ""
        ) ?? .balanced
        acpBackendID = defaults.string(forKey: Keys.acpBackendID) ?? ""
        agentAutoSearchFiles = defaults.object(forKey: Keys.agentAutoSearchFiles) as? Bool ?? false
        agentAllowComputerControl = defaults.object(forKey: Keys.agentAllowComputerControl) as? Bool ?? false
        composioEnabled = defaults.object(forKey: Keys.composioEnabled) as? Bool ?? false
        composioAPIKey = defaults.string(forKey: Keys.composioAPIKey) ?? ""
        composioURL = defaults.string(forKey: Keys.composioURL) ?? ComposioProvider.defaultURL
        composioAllowlist = defaults.stringArray(forKey: Keys.composioAllowlist) ?? []
        mcpServersJSON = defaults.string(forKey: Keys.mcpServersJSON) ?? ""

        // Old/default values can be loaded without invoking property observers.
        if commandModeEnabled, commandModeKey == pushToTalkKey {
            commandModeEnabled = false
        }
        migrateCallAnswersToOwnersIfNeeded()
    }

    /// What the lead-time stepper offers, and what a stored value is clamped to.
    static let leadMinutesRange = 0...15

}
