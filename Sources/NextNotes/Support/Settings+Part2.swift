import AppKit
import Foundation
import NextNotesCore
import Observation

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
