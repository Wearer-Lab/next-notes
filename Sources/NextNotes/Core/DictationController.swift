import NextNotesDictionary
import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog
import NextNotesContextCore
import NextNotesCore

/// Where the dictation controller's error lines go (D-15c).
///
/// A seam, not a `SelfTest.isRunning` branch: the controller asks `log` where an error goes
/// and never knows which of the two it was handed.
///
/// `--selftest-dictation` drives the real state machine with deliberately tiny deadlines —
/// a 2-second transcription bound against an injected engine that never finishes on cue — so
/// every one of those holds logs exactly the sentences a production failure logs. In the
/// unified log they were indistinguishable from the real thing (I1-19 counted 8 + 4 + 4 of
/// them on 2026-09-23), which is a slower audit and a real failure that a reader could talk
/// herself out of. `.selfTest` writes the same sentences at **info** in a `selftest`
/// category with a `[selftest]` prefix, so a run that injected the failure says so in the
/// line itself and `--last 3m` greps for it by category.
///
/// Two closures rather than the single `error` the seam was specified with: `fail` writes
/// under the `app` category and the three deadline lines under `speech`, and collapsing them
/// would move a user-facing failure message into the speech category in production, which
/// is a change nobody asked for. Production here is byte-identical to before.
struct DictationLogger: Sendable {
    var speechError: @Sendable (String) -> Void
    var appError: @Sendable (String) -> Void

    static let production = DictationLogger(
        speechError: { message in
            Log.speech.error("\(message, privacy: .public)")
        },
        appError: { message in
            Log.app.error("\(message, privacy: .public)")
        }
    )

    static let selfTest = DictationLogger(
        speechError: { SelfTestLogger.shared.error($0) },
        appError: { SelfTestLogger.shared.error($0) }
    )
}

/// The one logger `--selftest-dictation`'s failures are written to. A type of its own so the
/// category string is spelled once, and lazily created so an ordinary run pays nothing.
struct SelfTestLogger {
    static let shared = SelfTestLogger()

    let logger = Logger(subsystem: AppIdentity.bundleIdentifier, category: "selftest")

    func error(_ message: String) {
        logger.info("[selftest] \(message, privacy: .public)")
    }
}

/// Builds the engine named by the current setting.
///
/// Deliberately at file scope rather than a static on `DictationController`: the class is
/// `@MainActor`, which would make a static method main-actor-isolated and therefore
/// ineligible to be `@Sendable`. Reading the setting per-utterance is what lets the menu's
/// engine picker take effect on the very next hold instead of needing a restart.
@MainActor
func engineForCurrentSetting() -> any TranscriptionEngine {
    let settings = Settings.shared
    let selected = settings.resolvedSpeechEngine
    let store = ASRModelStore.shared
    let ready = ASRModelCatalog.readyChoice(settings.engine, language: settings.dictationLanguage,
                                          readyModel: store.readyModel)
    if ready != selected, store.preparing == nil, store.failure == nil { store.prepare(selected) }
    return engineForSetting(ready, language: settings.dictationLanguage)
}

@MainActor
func engineForSetting(_ choice: SpeechEngineChoice, language: DictationLanguage) -> any TranscriptionEngine {
    let resolved = ASRModelCatalog.resolved(choice, language: language)
    if resolved == .apple {
        return AppleSpeechEngine(locale: language == .english ? Locale(identifier: "en-US") : .current)
    }
    return ParakeetEngine(model: resolved, englishOnly: language == .english)
}

/// Resumes its caller with whichever of two racers arrives first, and drops the other.
///
/// A one-shot latch rather than a task group, and the difference is the whole point: a
/// group awaits every child before it returns, so the child that hung would still be
/// awaited after the timeout fired.
actor RaceGate<T: Sendable> {
    var waiter: CheckedContinuation<T?, Never>?
    var settled = false
    var result: T?

    func settle(_ value: T?) {
        guard !settled else { return }
        settled = true
        result = value
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: value)
        }
    }

    func value() async -> T? {
        if settled { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}

/// Serializes text injection across holds so a queued hold's words always land
/// after the previous hold's, in key-down order (D-13 / F-02).
actor InjectionQueue {
    var busy = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            busy = false
        }
    }
}

/// Counts buffers that actually made it through the shared hub into this hold.
/// The audio callback is off the main actor, while key-up reads the result there.
final class DictationAudioCounter: @unchecked Sendable {
    let lock = NSLock()
    var count = 0
    /// 20 ms windows at or above the speech threshold (D-03), counted through
    /// the injected `speechDetector` on the capture callback.
    var voiced = 0
    /// Frames yielded into the engine stream but not yet fed (D-02 pre-roll depth).
    var pending = 0
    /// Hub worker overflows and pre-roll cap drops (D-01b's `droppedHubBuffers`
    /// and `droppedStreamBuffers`; filed once the usage rows land).
    var hubDrops = 0
    var streamDrops = 0
    /// The hold's captured audio (D-03), kept in memory until its outcome is known
    /// so a hold that came back with nothing can be tried again. Memory only: never
    /// written to disk, never filed into a run or a usage row.
    var recording: [AudioChunk] = []
    var recordingFrames = 0
    var recordingCapped = false
    /// The format capture opened in (D-03). A kept hold is only replayable into an
    /// engine that wants this one — SpeechAnalyzer aborts the process on anything
    /// but int16 — so the retry compares before it feeds.
    var inputFormat: AVAudioFormat?

    func add(_ frames: Int) {
        lock.lock()
        count += frames
        lock.unlock()
    }

    func addVoiced(_ windows: Int) {
        lock.lock()
        voiced += windows
        lock.unlock()
    }

    func noteFormat(_ format: AVAudioFormat) {
        lock.lock()
        inputFormat = format
        lock.unlock()
    }

    /// Keeps the chunk for "Try again" (D-03), up to `capFrames` of audio. Past the
    /// cap the appends stop and the hold is marked truncated rather than growing
    /// without bound; what it kept is still retryable.
    func keep(_ chunk: AudioChunk, capFrames: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !recordingCapped else { return }
        let frames = Int(chunk.buffer.frameLength)
        guard recordingFrames + frames <= capFrames else {
            recordingCapped = true
            return
        }
        recording.append(chunk)
        recordingFrames += frames
    }

    /// Restores a kept failed hold into a fresh counter (D-03's retry), so the replay
    /// is an ordinary hold whose "capture" is the audio the last one kept. `pending`
    /// is seeded alongside the frame count so the drain's `release` stays balanced.
    func seed(chunks: [AudioChunk], frames: Int, voicedWindows: Int, format: AVAudioFormat?) {
        lock.lock()
        defer { lock.unlock() }
        recording = chunks
        recordingFrames = frames
        recordingCapped = false
        count = frames
        pending = frames
        voiced = voicedWindows
        inputFormat = format
    }

    /// The kept audio, and whether the 180 s cap cut it short (D-01b's `truncated`).
    var kept: [AudioChunk] {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }

    var isRecordingCapped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recordingCapped
    }

    var captureFormat: AVAudioFormat? {
        lock.lock()
        defer { lock.unlock() }
        return inputFormat
    }

    /// Reserve room for `frames` more under `cap`. False means the buffer is not
    /// yielded and the drop is counted; the hold still transcribes what it kept.
    func reserve(_ frames: Int, cap: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending + frames <= cap else {
            streamDrops += 1
            return false
        }
        pending += frames
        return true
    }

    func release(_ frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        pending = max(0, pending - frames)
    }

    func addHubDrops(_ n: Int) {
        lock.lock()
        defer { lock.unlock() }
        hubDrops += n
    }

    /// Read at outcome time for the hold's `droppedHubBuffers` count (D-01b).
    var hubDropCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hubDrops
    }

    /// Read at outcome time for the hold's `droppedStreamBuffers` count (D-01b).
    var streamDropCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return streamDrops
    }

    var frames: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    var voicedFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return voiced
    }
}

/// Default speech-energy detector (D-03): counts the 20 ms windows in a buffer
/// at or above the meeting silence gate (RMS 0.01 ≈ −40 dBFS — the kept limit
/// reused here, never changed). First channel only, float or int16, whichever
/// the engine's input format carries. A partial trailing window is ignored.
@Sendable func defaultSpeechDetector(_ buffer: AVAudioPCMBuffer) -> Int {
    let count = Int(buffer.frameLength)
    guard count > 0 else { return 0 }
    let window = 320
    let threshold: Float = 0.01
    let stride = buffer.stride
    if let samples = buffer.floatChannelData?[0] {
        var voiced = 0
        var start = 0
        while start + window <= count {
            var sum: Float = 0
            for i in 0..<window {
                let s = samples[(start + i) * stride]
                sum += s * s
            }
            if (sum / Float(window)).squareRoot() >= threshold { voiced += 1 }
            start += window
        }
        return voiced
    } else if let samples = buffer.int16ChannelData?[0] {
        var voiced = 0
        var start = 0
        while start + window <= count {
            var sum: Float = 0
            for i in 0..<window {
                let s = Float(samples[(start + i) * stride]) / 32_768
                sum += s * s
            }
            if (sum / Float(window)).squareRoot() >= threshold { voiced += 1 }
            start += window
        }
        return voiced
    }
    return 0
}

/// One failed hold's audio, kept in memory so the user can say "Try again" (D-03).
///
/// Exactly one of these exists at a time and it is never written anywhere — not to
/// disk, not into a run row, not into a usage row. The counts ride along because the
/// retry is a new hold that still has to make the same empty-vs-silence decision, and
/// `format` because a kept hold is only replayable into an engine that wants the format
/// it was captured in.
struct FailedHold {
    let chunks: [AudioChunk]
    let capturedFrames: Int
    let voicedFrames: Int
    let format: AVAudioFormat?
}

/// Runs `work` with a deadline. Returns `nil` — and abandons the work — if it overruns.
///
/// Every await in the `endDictation` tail is behind this. Unbounded, any one of them
/// (`finish()` waiting on a model load, a cleanup pass, a transcript stream nobody
/// finished) leaves the controller in `.finishing` for as long as it takes, and
/// `.finishing` is indistinguishable from recording in the HUD and the island. A
/// dictation that fails loudly after N seconds and returns to `.idle` is strictly
/// better than one that never comes back.
///
/// The losing task is cancelled, but cancellation is only a request: CoreML inference
/// and a llama.cpp decode loop both run to completion regardless. That is accepted —
/// what matters is that the *user's* wait is bounded, not that the CPU stops.
func withBoundedWait<T: Sendable>(
    _ limit: Duration,
    joinCancelledWork: Bool = false,
    _ work: @escaping @Sendable () async -> T
) async -> T? {
    let gate = RaceGate<T>()
    let job = Task(priority: .userInitiated) { await gate.settle(await work()) }
    let timer = Task {
        try? await Task.sleep(for: limit)
        await gate.settle(nil)
    }

    return await withTaskCancellationHandler {
        let result = await gate.value()
        timer.cancel()
        if result == nil {
            job.cancel()
            // Background voice ownership cannot report return while its SAME
            // cancelled child is still entered. Foreground callers keep their
            // existing bounded return; cancellation receipts never await this drain.
            if joinCancelledWork { await job.value }
        }
        return result
    } onCancel: {
        // A new spoken turn cancels the old planner's parent task. Without
        // forwarding that cancellation, its unstructured model job kept
        // running until the deadline and competed with live ASR/TTS.
        job.cancel()
        timer.cancel()
        Task { await gate.settle(nil) }
    }
}

@MainActor
@Observable
final class DictationController {
    enum State: Equatable {
        case idle
        case starting
        case listening
        case finishing
        case error(String)

        var isActive: Bool {
            switch self {
            case .starting, .listening, .finishing: true
            case .idle, .error: false
            }
        }

        /// Errors stay visible for their three-second lifetime without being considered an
        /// active recording by state guards, menu indicators, or waveform animation.
        var shouldShowHUD: Bool { self != .idle }
    }

    var state: State = .idle
    /// The actual injector's latest successful outcome. Memory only: the usage row
    /// deliberately carries no words, and the history row is written before insertion.
    struct Delivery: Equatable {
        enum Kind: Equatable { case inserted, copied }
        let id: UUID
        let text: String
        let kind: Kind
    }
    var latestDelivery: Delivery?

    /// One mounted practice surface may observe accepted holds synchronously. Sampling
    /// focus here avoids inferring key-down focus from a later SwiftUI state update.
    @ObservationIgnored var holdPresentationObserver:
        (owner: UUID, receive: (UUID) -> Void)?

    func observeHoldBeginnings(owner: UUID, receive: @escaping (UUID) -> Void) {
        holdPresentationObserver = (owner, receive)
    }

    func stopObservingHoldBeginnings(owner: UUID) {
        guard holdPresentationObserver?.owner == owner else { return }
        holdPresentationObserver = nil
    }
    /// Whether the global event tap is actually armed. Accessibility can appear enabled in
    /// System Settings while a rebuilt/ad-hoc-signed binary is no longer trusted.
    var hotkeyReady = false
    /// Live transcript, updated as the engine revises it. Drives the HUD.
    var transcript = ""
    /// Smoothed 0…1 mic level for the waveform.
    var level: Float = 0
    var audioCounter: DictationAudioCounter?
    /// Open from `.listening` until the first non-empty ASR chunk — speech → first partial.
    var firstPartialTrace: LatencyTrace?
    /// Open from key-down until hub subscribe succeeds — keyDown → capture started.
    var keyDownToCaptureTrace: LatencyTrace?
    /// Key-down → hub subscribe, in seconds, set when the pre-roll subscribe succeeds.
    /// Read by `--selftest-dictation` (D-02 case c); D-01b files it as
    /// `counts["keyDownToCaptureMs"]` on the hold row, absent when capture never started.
    var keyDownToCaptureSeconds: TimeInterval?
    /// True from the pre-roll hub subscribe until the microphone closes. The island
    /// and the HUD read it so a hold shows as capturing while `.starting` (D-02):
    /// the mic is open and the utterance is being kept, even though no partial
    /// has arrived yet.
    var isCapturingAudio = false
    /// Which half of the tail a `.finishing` hold is in. The tail already runs these as
    /// separate legs (`runTail`: transcribe, then clean up); this only publishes which one
    /// it is on, so the HUD and the island can say "Writing it out…" and then "Tidying
    /// up…" over the words already heard instead of one opaque "Finishing…". Read only
    /// while `state == .finishing`; every entry into `.finishing` resets it.
    enum FinishingStage: Equatable { case transcribing, tidying }
    var finishingStage: FinishingStage = .transcribing
    /// The session whose key was released while `.starting`. The start Task feeds
    /// that session's pre-roll into the engine and runs the normal tail for it
    /// instead of failing (D-02). Reset on every new hold.
    var releasedDuringStartup: Int?

    let hotkey = HotkeyMonitor()
    let commandHotkey = HotkeyMonitor()
    let makeEngine: @MainActor @Sendable () -> any TranscriptionEngine

    /// Injected only by tests; production reads the setting per-utterance below.
    let formatter: (any TextFormatter)?
    /// Injected only by tests; production types into whatever had focus. A self-test that
    /// used the real injector would type its fixture into the terminal that started it.
    let insert: (@MainActor (String, TextInjector.Origin?) async -> TextInjector.Outcome)?
    /// Injected only by tests; production files the run for the Dictation list. A self-test
    /// that used the real log would write its fixtures into the user's own history — which
    /// it did, until this seam existed.
    let record: @MainActor (DictationRun) -> Void
    /// Where this controller's error sentences go (D-15c). Production writes them at error
    /// level; `--selftest-dictation` writes the same sentences at info in a `selftest`
    /// category, because that run injects the failures on purpose.
    let log: DictationLogger
    /// Where one hold's outcome row goes (D-01b). Production writes a `dictation.hold`
    /// row through `UsageLog.shared`; a self-test passes its own sink so it can assert on
    /// the outcomes without touching any store.
    let outcomeSink: @MainActor (DictationHoldOutcome) -> Void
    /// Where the dictation's usage rows go (P0-20c). Injected only by tests; production
    /// appends to the real `usage.jsonl`, and a test injects a directory of its own so it
    /// can read the rows back without touching the harness temp store.
    let usage: UsageLog
    let commandProcessor: any TextCommandProcessor

    /// Chosen per-utterance so the menu toggle applies to the very next hold.
    ///
    /// A function rather than a computed property because of `context`: the names visible on
    /// screen are harvested on a detached task and have to be awaited, and a property has
    /// nowhere to put the await. It stays private, so nothing outside this file is affected.
    func activeFormatter(
        context: ScreenContext,
        trace: CleanupTrace?,
        head: CleanupHead? = nil
    ) -> any TextFormatter {
        if let formatter { return formatter }
        let settings = Settings.shared
        // What the app about to receive this text can actually render, captured at
        // key-down. Resolving it here rather than at injection time is the whole point:
        // formatting a list as Slack bullets and then dropping it into Mail is worse than
        // not formatting at all.
        let target = referenceProfile ?? OutputProfileStore.shared.capturedProfile
        // Rules first, then the engine this hold already would have built — on every
        // transcript unless the user opted into skipping it while the Mac is busy. The
        // picker, the S1-takes-no-instructions rule, "grammar on means Apple alone" and the
        // busy shortcut all live on the router so this switch cannot drift from the policy.
        return CleanupRouter.production(
            choice: settings.cleanupEngine,
            preferences: settings.cleanupPreferences,
            fixesGrammar: settings.cleanupFixesGrammar,
            target: target,
            context: context,
            skipsModelWhenBusy: settings.cleanupSkipsModelWhenBusy,
            // Filed on the run afterwards. Without it, "the model does no grammar" and "the
            // model's answer was rejected" and "the model timed out" all look identical in
            // `runs.jsonl`, which stores only the finished string.
            trace: trace,
            // What the hold tidied while the key was down (D-12). Nil on a hold that closed
            // no group, and on every hold that is not a plain dictation.
            head: head
        )
    }

    /// The hold's pre-clean session, or nil when this hold cannot use one. (D-12.)
    ///
    /// Ordinary dictation, cleanup switched on, and the engine the router would use anyway
    /// being Apple or MiniCPM — the engines with the budget to be worth running beside a live
    /// recogniser, and the only one whose answer the guard can check. Command Mode and
    /// compare mode get nothing: the first never reaches this formatter, and the second runs
    /// every engine over the same recording and must not be handed a head.
    ///
    /// `context: .empty` on purpose. The screen-name harvest is started at key-down and is
    /// still walking when `.listening` is reached, so a pre-cleaned group is tidied without
    /// the names on screen. A spoken file name in a *finished* sentence is still written by
    /// `FileReferences` after the dictionary, in code, which is the pass that has always
    /// resolved them.
    func makeIncrementalCleanup() -> IncrementalCleanupSession? {
        guard recordingIntent.kind == .dictation, !isComparing else { return nil }
        let settings = Settings.shared
        let engine = CleanupRouter.preferredEngine(
            choice: settings.cleanupEngine,
            fixesGrammar: settings.cleanupFixesGrammar
        )
        guard settings.cleanupEnabled, engine == .apple || engine == .miniCPM else { return nil }
        let rules: @Sendable (String) -> String = { RuleBasedFormatter().apply($0, isFinal: false) }
        if let cleanupPieces {
            return IncrementalCleanupSession(semantic: cleanupPieces().preclean, rules: rules)
        }
        // The bare-formatter seam replaces the whole chain, so there is no Stage B here to
        // pre-clean with and no way to hand it a head.
        guard formatter == nil else { return nil }
        return IncrementalCleanupSession(
            // The same Stage B the router builds: the guard and D-11's clause salvage
            // included, and no trace — a pre-clean runs before this hold's record exists.
            semantic: CleanupRouter.makeSemantic(
                engine,
                preferences: settings.cleanupPreferences,
                fixesGrammar: settings.cleanupFixesGrammar,
                target: referenceProfile ?? OutputProfileStore.shared.capturedProfile,
                context: .empty
            ),
            rules: rules
        )
    }

    /// Give up this hold's pre-cleans. (D-12.)
    ///
    /// A hold that is over — an error card, a cancel, a new press — must not leave model
    /// work running behind it, and must not let a superseded hold's groups be handed to
    /// this one's tail. Idempotent, so every exit can call it without asking first.
    func dropIncrementalCleanup() {
        guard let session = incrementalCleanup else { return }
        incrementalCleanup = nil
        Task { await session.cancel() }
    }

    /// Whether the formatter this hold is about to build can be told anything at all about
    /// the screen. False means the harvest is not merely unused but must not be *scored*.
    ///
    /// Mirrors `activeFormatter(context:)` above, and has to be read against it rather than
    /// guessed at: the injected `formatter` test seam ignores the context, and punctuation-only
    /// S1-mini takes no instructions — but S1-mini *with* grammar repair uses Apple, which
    /// does honour it, so the engine alone does not answer the question.
    /// Rewrites the file names the speaker clearly said as the target app's reference syntax.
    /// See `FileReferences` for what "clearly" means, and why this is code rather than a
    /// prompt rule.
    ///
    /// Off the main actor, and with the loose match limited to the names narrowing already found
    /// plausible. Both for the same measurement: a 344-word dictation against 67 names took
    /// 1,986 ms in the debug build `make install` ships when every name could fall back to the
    /// loose match, and 171 ms with that limited to five — the first is a frozen HUD, and the
    /// second is still no business of the thread drawing it.
    func tagFileReferences(in text: String, screen: ScreenContext) async -> String {
        guard tagsFileReferences, !screen.isEmpty else { return text }
        let style: FileReferences.Style
        switch (referenceProfile ?? OutputProfileStore.shared.capturedProfile).pathReference {
        case .plain: return text
        case .atRelative: style = .atPath
        case .backtickPath: style = .backtickPath
        }
        // The harvest's own file-or-folder answer rather than a guess from the string: it is the
        // only thing that knows `Makefile` is a file and `src` is not.
        let candidates = screen.candidates.map {
            FileReferences.Candidate(reference: $0.reference, isFile: $0.isFile)
        }
        let plausible = screen.mentionCount
        let tagged = await Task.detached(priority: .userInitiated) {
            FileReferences.tag(text, candidates: candidates, style: style, looseMatchLimit: plausible)
        }.value
        if !tagged.references.isEmpty {
            Log.speech.info("file references · tagged \(tagged.references.count, privacy: .public)")
        }
        return tagged.text
    }

    /// Whether the app this hold is going into resolves file references, so a spoken file name
    /// is worth rewriting as one after cleanup — whichever engine ran. `FileReferences` does
    /// that in code, which is what lets S1-mini, with no prompt to carry the names, tag files
    /// too. The test seam opts out for the same reason it does above.
    var tagsFileReferences: Bool {
        if formatter != nil { return false }
        return (referenceProfile ?? OutputProfileStore.shared.capturedProfile).resolvesPaths
    }

    var formatterUsesContext: Bool {
        if formatter != nil { return false }
        let settings = Settings.shared
        return settings.cleanupEngine != .s1Mini || settings.cleanupFixesGrammar
    }

    /// The harvested names, narrowed to the ones this transcript plausibly mentions.
    ///
    /// The second read of the harvest that started at key-down, and the patient one: by now the
    /// walk finished seconds ago, so a full second of budget is a formality that only matters
    /// for an utterance short enough to beat a slow tree.
    ///
    /// `narrowed(toMentionsIn:)` is what keeps this list honest. The prompt gets up to
    /// `ScreenContext.promptNameLimit` names rather than the ten the recognizer got, and that is
    /// safe for a reason the recognizer's cap does not share: this pass is editing text that
    /// already exists, so a name nothing was said about is inert here instead of being a word
    /// the model can reach for on quiet audio.
    ///
    /// It is also the most expensive pure computation in the app, and this method exists
    /// because it used to run inline on the main actor. Every candidate is scored against every
    /// window of up to six transcript tokens, so with a Cursor sidebar's 200 names it measured
    /// 3 s for a one-minute utterance in the debug configuration `make install` builds — three
    /// seconds of frozen HUD between transcription and injection, billed to `cleanup` in the
    /// tail log, and paid in full even where the result was thrown away. So: skipped outright
    /// when no formatter can read it, run off the main actor, and bounded.
    ///
    /// The bound stops the *waiting*, not the arithmetic — there is no cancellation point
    /// inside the scoring — so a run that overshoots finishes unobserved on a background
    /// thread while the prompt is built from `rankLimited()`. That is the right trade for a
    /// list whose ordering is an optimisation: rank order is what the ASR slice already uses,
    /// and it is a worse list rather than no list.
    func screenNames(mentionedIn raw: String) async -> ScreenContext {
        guard formatterUsesContext || tagsFileReferences else { return .empty }

        let harvested: ScreenContext
        if let contextCapture {
            harvested = await contextCapture()
        } else {
            harvested = await ScreenContextStore.shared.awaitCapture(within: .seconds(1))
        }
        guard !harvested.isEmpty else { return harvested }

        // Not `Task.detached`: `withBoundedWait` runs its closure in a task started from a
        // nonisolated function, so the body is already off the main actor. One mechanism for
        // the bound and the hop, rather than two nested ones.
        let narrowed = await withBoundedWait(limits.narrow) {
            harvested.narrowed(toMentionsIn: raw)
        }
        if let narrowed { return narrowed }
        log.speechError("""
            narrowing \(harvested.candidates.count) screen name(s) did not \
            finish within \(String(describing: self.limits.narrow)) — \
            using rank order
            """)
        return harvested.rankLimited()
    }

    /// Per-hold slots for a hold queued while the previous hold is `.finishing` (D-13 / F-02).
    ///
    /// Captures immediately into D-02's pre-roll so no speech is lost while the prior hold's
    /// tail is still running. At most one queued hold may exist; a third press is refused
    /// and filed as `dictation.press_refused`.
    struct QueuedHold {
        let session: Int
        let holdID: UUID
        let origin: TextInjector.Origin?
        let target: OutputTarget?
        let holdStarted: Date
        let audioCounter: DictationAudioCounter
        var keyDownToCaptureTrace: LatencyTrace?
        var keyDownToCaptureSeconds: TimeInterval?
        var engine: (any TranscriptionEngine)?
        var audioStream: AsyncStream<AudioChunk>?
        var audioContinuation: AsyncStream<AudioChunk>.Continuation?
        var captureDrainTask: Task<Bool, Never>?
        var isCapturingAudio = false
        var isReleased = false
        var releasedAt: Date?
        var holdKeyUpAt: Date?
        var holdMsAtKeyUp: Int?
        var outcomeReported = false
        var setupTask: Task<Bool, Never>?
    }

    var engine: (any TranscriptionEngine)?
    var consumeTask: Task<Void, Never>?
    /// Drains the captured buffers into the engine, in capture order. The recording
    /// itself is kept on the hold's counter (D-03), not returned from here.
    var feedTask: Task<Void, Never>?
    var audioContinuation: AsyncStream<AudioChunk>.Continuation?
    /// The existing hub worker's accepted packets at key-up, owned by this hold.
    var captureDrainTask: Task<Bool, Never>?
    /// The most recent `.dictation` stop-and-drain task so a queued hold waits for the
    /// prior hold's hub worker to finish draining before subscribing `.dictation` (D-13).
    var activeCaptureDrainTask: Task<Bool, Never>?
    /// Pre-roll stream carried across promotion when a queued hold's setup finishes
    /// either before or during promotion (D-13).
    var pendingPromotedStream: AsyncStream<AudioChunk>?
    /// At most one hold queued behind a `.finishing` hold (D-13 / F-02).
    var queuedHold: QueuedHold?
    /// Serializes injection across holds so a queued hold's text always lands in order (D-13).
    let injectionQueue = InjectionQueue()

    /// Controller-owned `.realtimeASR` lane for Apple (Parakeet holds its own
    /// inside `ParakeetEngine`). Nil when idle or when Parakeet is the engine.
    /// Paired with `asrLaneSession` so a superseded start releases *its* id
    /// without clearing a later hold's.
    var asrLaneID: UUID?
    var asrLaneSession = 0

    /// The sentences tidied while the key was still down (D-12). One slot, like the three
    /// above it: created at `.listening`, fed by the `consumeTask`, taken by the tail, and
    /// dropped by every exit that ends a hold. A hold with none is the old behaviour in
    /// full, which is why nothing here is required for the pass at key-up to work.
    var incrementalCleanup: IncrementalCleanupSession?

    /// Which hold the active slots above belong to.
    ///
    /// `engine`, `consumeTask`, `feedTask` and `audioContinuation` are one slot each, and
    /// starting a recording is *slow* — `engine.start()` loads Parakeet, which is eleven
    /// seconds cold. So a hold that is released during start-up, followed by a second
    /// hold, has two start-up tasks in flight against one set of slots. Left unguarded the
    /// late one writes its engine over the live one's, and then `endDictation` calls
    /// `finish()` on engine B while awaiting the transcript stream of engine A — a stream
    /// nobody will ever finish. That await never returns and the controller stays in
    /// `.finishing` forever.
    ///
    /// Every continuation that writes back into those slots re-checks this first, and a
    /// start-up that finds it has been superseded tears down *its own* objects and touches
    /// nothing else. `queuedHold` holds its own distinct session minted from `nextSession`
    /// so the finishing hold and the queued hold never collide (D-13).
    var session = 0
    var nextSession = 0

    func mintSession() -> Int {
        nextSession = max(nextSession, session) &+ 1
        return nextSession
    }

    /// Deadlines for the legs of a hold. Generous against measurements on this machine —
    /// Parakeet runs at ~57× realtime once warm and S1-mini cleans a normal utterance in
    /// about a second — so a run that trips one of these has gone wrong rather than merely
    /// being long.
    ///
    /// Injectable so `--selftest-dictation` can prove the deadlines fire without taking
    /// two minutes to do it. Production always uses `.standard`.
    struct Limits: Sendable {
        /// `engine.start()`. Loading Parakeet from disk takes ~11s; the first-ever run
        /// downloads ~470 MB, which is what the message on timeout points at.
        var startup = Duration.seconds(45)
        /// Draining the buffers already captured into the engine.
        var drain = Duration.seconds(10)
        /// `finish()` plus the transcript stream: the actual transcription.
        var transcribe = Duration.seconds(90)
        /// Smart cleanup. On timeout the raw transcript is used — never dropped.
        var cleanup = Duration.seconds(30)
        /// Scoring the harvested names against the transcript.
        ///
        /// Pure arithmetic, but not free arithmetic: every candidate is scored against every
        /// window of up to six transcript tokens, so the cost is linear in the utterance and
        /// multiplied by up to `AXHarvester.Budget.maxCandidates` names. Measured on this
        /// machine with 200 names — a full Cursor sidebar — a 136-word transcript takes 0.13s
        /// optimised and 2.9s at `-Onone`, which is the debug configuration `make install`
        /// actually builds. Two seconds therefore leaves a release build an order of magnitude
        /// of headroom and covers a debug build for anything up to about a minute of speech;
        /// past that the rank-ordered list is the better trade, because this sits between
        /// transcription and injection and the user is waiting on it.
        var narrow = Duration.seconds(2)
        /// Command Mode's model pass.
        var command = Duration.seconds(60)

        static let standard = Limits()
    }

    let limits: Limits

    /// Timestamps for the dashboard: when the key went down, and when it came up.
    /// When the current hold began. Readable so a view that is built *during* a recording
    /// — switching sections mid-utterance does exactly that — can show the true elapsed
    /// time instead of starting its own clock from zero.
    var holdStarted: Date?
    var releasedAt: Date?
    var engineName = ""


    // MARK: One hold's outcome row (D-01b)

    /// Minted at key-down. The tail mints its run id from this same id, so one id joins
    /// `runs.jsonl`, the P0-20c rows and the hold row.
    var holdID = UUID()
    /// `reportOutcome`'s exactly-one-row guard: true between holds, false from
    /// `beginDictation` until the hold's outcome is filed.
    var outcomeReported = true
    /// Key-up, kept for the hold row: `recordRun` clears `releasedAt` before
    /// `finishIdle` reports, and a cancel mid-tail clears the slots under the tail.
    var holdKeyUpAt: Date?
    /// Key-down → key-up in milliseconds, captured at key-up for the same reason.
    /// A retry hold measures the kept audio it replays instead of its own click.
    var holdMsAtKeyUp: Int?
    /// Words in this hold's transcript, stashed where the tail knows it. The row
    /// carries a count, never the text.
    var lastHoldWords = 0
    /// This hold's cleanup record, stashed before injection so the row can say
    /// whether the model was prewarmed and whether its pass timed out.
    var lastHoldCleanupRecord: CleanupRecord?
    var lastHoldCleanupTimedOut = false
    /// First cleanup-ready text published to the live view, not a physical paint receipt.
    var firstFinishingPreviewAt: Date?

    /// What the current recording will do after transcription. Command Mode captures the
    /// selection on key-down so a later focus change can be detected instead of overwriting
    /// an unrelated field.
    enum RecordingIntent {
        case dictation
        case command(TextInjector.Selection)

        var kind: RecordingKind {
            switch self {
            case .dictation: .dictation
            case .command: .command
            }
        }
    }

    enum RecordingKind {
        case dictation
        case command
    }

    var recordingIntent = RecordingIntent.dictation

    /// What Command Mode is saying right now, or `nil` when this hold is ordinary dictation.
    ///
    /// The single switch behind the whole feature's visibility. While it is set the
    /// heads-up display draws `CommandModeCard` and is shown whatever the placement setting
    /// says, and the notch island stands down — so a Command Mode hold is described in one
    /// place, in words, instead of appearing at the notch as a wordless orb borrowed from
    /// dictation.
    var commandMode: CommandModeStatus?

    /// True while Command Mode owns the heads-up display. Read by the island so the two
    /// surfaces never narrate the same hold at once.
    ///
    /// Not simply "a message exists". A message is allowed to outlive the hold that raised
    /// it — "Select some text first" is only useful if it stays up long enough to read — and
    /// for those four seconds a plain "is there a status?" test handed the next recording,
    /// whatever it was, to the Command Mode card. `beginDictation` clears a stale message, so
    /// this should never be the thing that saves us; it is here because the cost of being
    /// wrong is the user's dictation disappearing from the only surface they watch.
    var commandModeOwnsHUD: Bool {
        Self.commandModeOwnsHUD(
            status: commandMode,
            isRecording: state.isActive,
            isCommandRecording: recordingIntent.kind == .command
        )
    }

    /// The rule behind `commandModeOwnsHUD`, as a function of the three facts it turns on.
    ///
    /// Pure and static so `--selftest-commandkey` can walk the whole table — including the
    /// combination this exists to get right, a leftover message over a running dictation —
    /// without a microphone, a hotkey or a screen.
    static func commandModeOwnsHUD(
        status: CommandModeStatus?,
        isRecording: Bool,
        isCommandRecording: Bool
    ) -> Bool {
        guard status != nil else { return false }
        // An idle message owns the display on its own; a live one only while the recording
        // it is describing is the one actually running.
        return !isRecording || isCommandRecording
    }

    /// Generation counter for the self-dismissing Command Mode messages, so a message that
    /// has already been replaced cannot clear its successor when its own timer fires.
    var commandModeToken = 0

    /// Generation counter for the self-clearing `.error` card, so a stale timer clears
    /// neither a hold started from the card nor a newer error (D-05). The state check
    /// alone is not enough: a second failure within 3 s is still `.error`.
    var errorToken = 0

    /// The app that was frontmost when this hold began.
    ///
    /// Captured at key-down rather than read at insertion time, because the tail between
    /// the two is seconds long — drain, transcribe, cleanup — and the user is free to
    /// switch apps inside it. Without this the text goes wherever they ended up, which in
    /// practice means it vanishes.
    var origin: TextInjector.Origin?

    /// Compare mode only: the recording, kept so every engine sees identical audio.
    var recorded: [AudioChunk] = []
    var isComparing = false

    init(
        formatter: (any TextFormatter)? = nil,
        commandProcessor: any TextCommandProcessor = FoundationModelCommandProcessor(),
        makeEngine: @escaping @MainActor @Sendable () -> any TranscriptionEngine = engineForCurrentSetting,
        limits: Limits = .standard,
        insert: (@MainActor (String, TextInjector.Origin?) async -> TextInjector.Outcome)? = nil,
        record: @escaping @MainActor (DictationRun) -> Void = { RunLog.record($0) },
        // D-15c: a self-test passes `.selfTest` so the deadlines it injects on purpose do
        // not read as production failures in the user's unified log.
        log: DictationLogger = .production,
        // D-01b: one `dictation.hold` row per hold, whatever happened.
        outcome: @escaping @MainActor (DictationHoldOutcome) -> Void = {
            UsageLog.shared.record($0.usageRecord())
        },
        usage: UsageLog = .shared,
        // Injectable for the same reason `insert` is: reading the selection needs
        // Accessibility and a focused text field in another app, neither of which a
        // self-test has, and the branch worth checking is the one where there is no
        // selection at all.
        captureSelection: @escaping @MainActor () -> TextInjector.Selection?
            = { TextInjector.captureSelection() },
        // Injected only by tests. Production asks macOS for the microphone; a self-test
        // cannot, because the grant belongs to the responsible process and an ordinary
        // `--selftest-usage-log` run is not the app (AGENTS.md). `--selftest-dictation`
        // launches through LaunchServices instead and uses the real call.
        requestMicrophone: @escaping @MainActor () async -> Bool
            = { await Permissions.requestMicrophone() },
        // Speech-energy check on empty transcripts (D-03): returns the voiced
        // 20 ms frames in a buffer. Production passes the RMS default; only
        // self-tests pass anything else.
        speechDetector: @escaping @Sendable (AVAudioPCMBuffer) -> Int = defaultSpeechDetector,
        // D-12: the two halves of a hold's cleanup, for a self-test that needs to watch both
        // with one fake. Nil in production, which builds them from `Settings` — the
        // pre-clean's Stage B in `makeIncrementalCleanup()`, the key-up pass in
        // `activeFormatter(context:trace:head:)`.
        cleanupPieces: (@MainActor @Sendable () -> CleanupPieces)? = nil,
        // The final context boundary, isolated in tests instead of inspecting a real app.
        contextCapture: (@MainActor @Sendable () async -> ScreenContext)? = nil,
        referenceProfile: OutputProfile? = nil
    ) {
        self.formatter = formatter
        self.commandProcessor = commandProcessor
        self.makeEngine = makeEngine
        self.limits = limits
        self.insert = insert
        self.record = record
        self.log = log
        self.outcomeSink = outcome
        self.usage = usage
        self.captureSelection = captureSelection
        self.requestMicrophone = requestMicrophone
        self.speechDetector = speechDetector
        self.cleanupPieces = cleanupPieces
        self.contextCapture = contextCapture
        self.referenceProfile = referenceProfile
    }

    let captureSelection: @MainActor () -> TextInjector.Selection?
    let requestMicrophone: @MainActor () async -> Bool
    let speechDetector: @Sendable (AVAudioPCMBuffer) -> Int
    let cleanupPieces: (@MainActor @Sendable () -> CleanupPieces)?
    let contextCapture: (@MainActor @Sendable () async -> ScreenContext)?
    let referenceProfile: OutputProfile?

    /// The last hold that ended with nothing typed, with its audio (D-03).
    ///
    /// One slot, memory only, replaced by whichever failed hold came later and cleared
    /// by the next one that succeeds. Filled by `fail` *before* it disowns the slots,
    /// which is why the audio is copied off the counter first.
    var lastFailedHold: FailedHold?

    /// Actual pre-clean producer and finishing consumer, with no model or owner history.
}
