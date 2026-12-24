import NextNotesDictionary
import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog

extension DictationController {
    static func incrementalClosureFailures() async -> [String] {
        guard AppRuntimeEnvironment.isSelfTestActive, Settings.shared.usesHarnessPreferencesForTesting else {
            return ["incremental closure fixture requires isolated preferences"]
        }
        struct RecordingFormatter: TextFormatter {
            let inputs: LockedBox<[String]>
            func format(_ raw: String) async -> String {
                inputs.value.append(raw)
                return raw.uppercased()
            }
        }
        let settings = Settings.shared
        let old = (settings.cleanupEnabled, settings.cleanupEngine, settings.cleanupFixesGrammar)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DictationClosure-\(UUID().uuidString)")
        defer {
            settings.cleanupEnabled = old.0
            settings.cleanupEngine = old.1
            settings.cleanupFixesGrammar = old.2
            try? FileManager.default.removeItem(at: root)
        }
        settings.cleanupEnabled = true
        settings.cleanupEngine = .apple
        settings.cleanupFixesGrammar = true
        let inputs = LockedBox<[String]>([])
        let semantic = RecordingFormatter(inputs: inputs)
        let trace = CleanupTrace()
        let usage = UsageLog(directory: root)
        var delivered = ""
        let controller = DictationController(
            insert: { text, _ in delivered = text; return .superseded },
            record: { _ in }, log: .selfTest, outcome: { _ in }, usage: usage,
            cleanupPieces: { CleanupPieces(preclean: semantic, pass: { head in
                CleanupRouter(semantic: semantic, engine: .apple, trace: trace,
                              head: head, pressureSample: { .idle })
            }) },
            contextCapture: { .empty }
        )
        guard let producer = controller.makeIncrementalCleanup() else {
            return ["actual controller did not create its pre-clean producer"]
        }
        var failures: [String] = []
        let first = "The first sentence is ready."
        let open = first + " The next sentence is still"
        await producer.notePartial(open, committed: open)
        let early = await producer.head()
        for task in early.cleaned { _ = await task.value }
        if early.rawPrefix != first {
            failures.append("actual pre-clean manufactures a full stop and closes an unfinished sentence")
        }
        let final = open + " being spoken."
        await producer.notePartial(final, committed: final)
        let head = await producer.head()
        for task in head.cleaned { _ = await task.value }
        controller.incrementalCleanup = producer
        controller.transcript = final
        controller.holdStarted = Date().addingTimeInterval(-30)
        controller.releasedAt = Date()
        controller.state = .finishing
        controller.captureDrainTask = Task { true }
        await controller.runTail(session: controller.session, audio: nil)
        usage.flush()
        if inputs.value != [first, "The next sentence is still being spoken."]
            || trace.snapshot.precleanedGroups != 2 || delivered != final.uppercased() {
            failures.append("actual finishing consumer repeats full cleanup after an unchanged committed prefix grows")
        }
        return failures
    }

    func showFinishingPreview(_ text: String, session: Int) {
        guard self.session == session, state == .finishing, !text.isEmpty else { return }
        if firstFinishingPreviewAt == nil { firstFinishingPreviewAt = Date() }
        if transcript != text { transcript = text }
    }

    /// Actual tail/router/UI data path, held before layout completion. No owner
    /// history, microphone or destination is touched.
    static func finishingPreviewFailures() async -> [String] {
        guard AppRuntimeEnvironment.isSelfTestActive, Settings.shared.usesHarnessPreferencesForTesting else {
            return ["finishing preview fixture requires isolated preferences"]
        }
        struct Polish: TextFormatter {
            let text: String
            func format(_ raw: String) async -> String { text }
        }
        let settings = Settings.shared
        let wasEnabled = settings.cleanupEnabled
        settings.cleanupEnabled = true
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationPreview-\(UUID().uuidString)")
        defer {
            settings.cleanupEnabled = wasEnabled
            try? FileManager.default.removeItem(at: root)
        }
        let raw = ("The project is ready for review. We have finished the first draft. "
            + "Everyone can check the updated version today. "
            + String(repeating: "We will consider every detail carefully before sending it to the whole team. ", count: 4))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let polished = raw.uppercased()
        let release = AsyncStream<Void>.makeStream()
        let shown = AsyncStream<Void>.makeStream()
        let planner = ScriptedStructurePlanner { sentences in
            for await _ in release.stream { break }
            return StructurePlanOutcome(plan: StructurePlan(blocks: [
                .init(kind: .prose, from: 1, to: 1),
                .init(kind: .prose, from: 2, to: sentences.count),
            ]), rejection: nil, seconds: 0)
        }
        let usage = UsageLog(directory: root)
        var delivered = ""
        let controller = DictationController(
            formatter: CleanupRouter(semantic: Polish(text: polished), engine: .apple,
                rules: KeepAsIsFormatter(), formatsLists: true,
                structurePlanner: planner, pressureSample: { .idle }),
            insert: { text, _ in delivered = text; return .superseded },
            record: { _ in }, log: .selfTest, outcome: { _ in }, usage: usage)
        controller.transcript = raw
        controller.holdStarted = Date().addingTimeInterval(-30)
        controller.releasedAt = Date()
        controller.state = .finishing
        withObservationTracking { _ = controller.transcript } onChange: { shown.continuation.yield(()) }
        let tail = Task { await controller.runTail(session: controller.session, audio: nil) }
        let visible = await withBoundedWait(.milliseconds(250)) {
            for await _ in shown.stream { return true }
            return false
        }
        var failures: [String] = []
        if visible != true || controller.transcript != polished || !delivered.isEmpty {
            failures.append("actual controller keeps raw text hidden behind final layout instead of showing completed cleanup")
        }
        release.continuation.yield(())
        release.continuation.finish()
        shown.continuation.finish()
        await tail.value
        usage.flush()
        if !delivered.contains("\n\n") || delivered.replacingOccurrences(of: "\n\n", with: " ") != polished {
            failures.append("finishing preview changes or prematurely delivers final formatting")
        }
        controller.state = .finishing
        controller.transcript = "New hold"
        let oldSession = controller.session
        controller.session += 1
        controller.showFinishingPreview("Old preview", session: oldSession)
        if controller.transcript != "New hold" { failures.append("stale preview overwrites a successor hold") }
        controller.state = .idle
        controller.showFinishingPreview("Late preview", session: controller.session)
        if controller.transcript != "New hold" { failures.append("late preview revives a completed hold") }
        return failures
    }

    /// Real-time file audio through the real recognizer, live consumer, pre-clean producer
    /// and complete finishing path. Only context, history and external insertion are
    /// isolated. This measures text ready for insertion, not an Accessibility delivery.
    static func runPolishingReplay(
        path: String, choice: CleanupEngineChoice, warmFirst: Bool,
        maximumWER: Double? = nil, log: @MainActor (String) -> Void
    ) async -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, Settings.shared.usesHarnessPreferencesForTesting else { return false }
        let rate = 16_000
        guard let samples = try? AudioConversion.monoSamples(
            fromFileAt: URL(fileURLWithPath: (path as NSString).expandingTildeInPath),
            sampleRate: Double(rate)), samples.count > rate else {
            log("DICTATION_POLISH_FAILED: could not read the audio fixture")
            return false
        }
        let gold = SelfTest.value(after: "--dictation-gold").flatMap {
            try? String(contentsOfFile: ($0 as NSString).expandingTildeInPath, encoding: .utf8)
        }
        if maximumWER != nil, gold == nil {
            log("DICTATION_POLISH_FAILED: could not read the required independent transcript")
            return false
        }
        let settings = Settings.shared
        let old = (settings.cleanupEnabled, settings.cleanupEngine, settings.cleanupFixesGrammar,
                   settings.cleanupFormatsLists, settings.cleanupSkipsModelWhenBusy,
                   settings.cleanupTone, settings.cleanupContext)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DictationPolish-\(UUID().uuidString)")
        defer {
            settings.cleanupEnabled = old.0; settings.cleanupEngine = old.1
            settings.cleanupFixesGrammar = old.2; settings.cleanupFormatsLists = old.3
            settings.cleanupSkipsModelWhenBusy = old.4
            settings.cleanupTone = old.5; settings.cleanupContext = old.6
            try? FileManager.default.removeItem(at: root)
        }
        settings.cleanupEnabled = true; settings.cleanupEngine = choice
        settings.cleanupFixesGrammar = true; settings.cleanupFormatsLists = true
        settings.cleanupSkipsModelWhenBusy = false
        settings.cleanupTone = .balanced; settings.cleanupContext = .general
        if warmFirst, choice == .miniCPM {
            let began = Date()
            let ready = await MiniCPMModels.preload()
            log(String(format: "DICTATION_POLISH_PREPARE: resident=%@ seconds=%.3f",
                       String(ready), Date().timeIntervalSince(began)))
        }
        let profile = OutputProfile(bundleID: "fixture.dictation", displayName: "the fixture",
                                    capabilities: [.markdown, .bullets, .numbered, .code])
        var ok = true
        for round in 1...2 {
            var delivered = ""
            var run: DictationRun?
            var firstAt: Date?
            var finalAt: Date?
            var finalASR = ""
            let usage = UsageLog(directory: root.appendingPathComponent("round-\(round)"))
            let controller = DictationController(
                insert: { text, _ in delivered = text; return .superseded },
                record: { run = $0 }, log: .selfTest, outcome: { _ in }, usage: usage,
                contextCapture: { .empty }, referenceProfile: profile
            )
            controller.stageCleanupSessions()
            let engine = ParakeetEngine()
            let stream: AsyncThrowingStream<TranscriptionChunk, Error>
            let startupBegan = Date()
            do { stream = try await engine.start() } catch {
                log("DICTATION_POLISH_FAILED: recognition could not start")
                return false
            }
            guard let format = await engine.preferredInputFormat() else { return false }
            let startupMs = Date().timeIntervalSince(startupBegan) * 1000
            controller.engine = engine
            controller.incrementalCleanup = controller.makeIncrementalCleanup()
            let producer = controller.incrementalCleanup
            controller.state = .listening
            let began = Date()
            controller.holdStarted = began
            controller.consumeTask = Task { @MainActor in
                do {
                    for try await chunk in stream {
                        if !chunk.text.isEmpty, firstAt == nil { firstAt = Date() }
                        if chunk.isFinal { finalAt = Date(); finalASR = chunk.text }
                        await controller.acceptTranscriptChunk(chunk, session: controller.session)
                    }
                } catch { ok = false }
            }
            let clock = ContinuousClock()
            let start = clock.now
            var index = 0
            while index < samples.count {
                let end = min(index + rate / 10, samples.count)
                // Real audio time, not a fast batch that hides whether work fits in speech.
                try? await clock.sleep(until: start + .seconds(Double(end) / Double(rate)))
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(end - index)),
                    let channel = buffer.floatChannelData?.pointee else { return false }
                buffer.frameLength = AVAudioFrameCount(end - index)
                for offset in 0..<(end - index) { channel[offset] = samples[index + offset] }
                await engine.feed(AudioChunk(buffer: buffer))
                index = end
            }
            let released = Date()
            let visibleWords = Self.wordCount(controller.transcript)
            controller.releasedAt = released
            controller.state = .finishing
            controller.captureDrainTask = Task { true }
            await controller.runTail(session: controller.session, audio: nil)
            let readyMs = Date().timeIntervalSince(released) * 1000
            let record = run?.cleanup
            log(String(format: "DICTATION_POLISH_PREVIEW: round=%d cleanupReady=%.0fms finalReady=%.0fms publicationOnly=true",
                round, controller.firstFinishingPreviewAt.map { $0.timeIntervalSince(released) * 1000 } ?? -1,
                readyMs))
            log(String(format: "DICTATION_POLISH: round=%d engine=%@ hold=%.2fs first=%.0fms visibleWords=%d ASRfinal=%.0fms ready=%.0fms finalWords=%d head=%d answeredHead=%d fallback=%@ layout=%.3fs cached=%d model=%.3fs",
                round, choice.rawValue, released.timeIntervalSince(began),
                firstAt.map { $0.timeIntervalSince(began) * 1000 } ?? -1, visibleWords,
                finalAt.map { $0.timeIntervalSince(released) * 1000 } ?? -1,
                readyMs, Self.wordCount(delivered), record?.precleanedGroups ?? 0,
                record?.precleanAnsweredGroups ?? -1, record?.precleanFallback ?? "none", record?.structurePlanSeconds ?? 0,
                record?.cachedTokens ?? 0, record?.modelSeconds ?? 0))
            log(String(format: "DICTATION_POLISH_TARGET: round=%d startup=%.0fms polishedUnder2s=%@ liveAtRelease=%@ layoutOutcome=%@",
                       round, startupMs, String(readyMs <= 2_000), String(visibleWords > 0),
                       record?.structurePlanRejected ?? "accepted or not requested"))
            if let gold {
                let rawWER = DictationSegmentsSelfTest.wordErrorRate(reference: gold, hypothesis: finalASR)
                let finalWER = DictationSegmentsSelfTest.wordErrorRate(reference: gold, hypothesis: delivered)
                log(String(format: "DICTATION_POLISH_WER: round=%d raw=%.3f final=%.3f",
                    round, rawWER, finalWER))
                if let maximumWER, rawWER > maximumWER || finalWER > maximumWER {
                    log("DICTATION_POLISH_WRONG: round=\(round) raw or final independent WER exceeds required \(maximumWER)")
                    ok = false
                }
            }
            if let output = SelfTest.value(after: "--dictation-asr-output") {
                try? finalASR.write(toFile: output + ".\(round).txt", atomically: true, encoding: .utf8)
            }
            if let output = SelfTest.value(after: "--dictation-polish-output") {
                try? delivered.write(toFile: output + ".\(round).txt", atomically: true, encoding: .utf8)
            }
            if delivered.isEmpty || firstAt == nil || finalAt == nil { ok = false }
            // Join the same owned groups after measuring; no pre-clean survives the fixture.
            if let producer {
                let head = await producer.head()
                for task in head.cleaned { _ = await task.value }
            }
            usage.flush()
        }
        log(ok ? "DICTATION_POLISH_OK: full finishing path reached isolated insertion twice"
               : "DICTATION_POLISH_FAILED: incomplete live or final output")
        return ok
    }

    /// Actual finishing path with an already recognized sentence; tests context admission,
    /// narrowing, dictionary, tagging, history and delivery without a microphone or model.
    static func fileTaggingLatencyFailures() async -> [String] {
        guard AppRuntimeEnvironment.isSelfTestActive, Settings.shared.usesHarnessPreferencesForTesting else {
            return ["file-tag fixture requires isolated self-test preferences"]
        }
        let settings = Settings.shared
        let enabled = settings.cleanupEnabled
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DictationTags-\(UUID().uuidString)")
        defer {
            settings.cleanupEnabled = enabled
            try? FileManager.default.removeItem(at: root)
        }
        settings.cleanupEnabled = false
        let profile = OutputProfile(bundleID: "com.todesktop.230313mzl4w4u92", displayName: "Cursor",
                                    pathReference: .atRelative)
        let context = ScreenContext(
            bundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor",
            candidates: [CandidateName(text: "login.ts", path: "src/login.ts", kind: .activeTab, rank: 0)],
            projectRoot: nil, truncation: [], elapsed: .zero
        )
        var captures = 0
        var recorded = ""
        var inserted = ""
        let usage = UsageLog(directory: root)
        let controller = DictationController(
            // Stops at the insertion boundary; no shared target cleanup or external effect.
            insert: { text, _ in inserted = text; return .superseded },
            record: { recorded = $0.text }, log: .selfTest, outcome: { _ in },
            usage: usage,
            contextCapture: { captures += 1; return context }, referenceProfile: profile
        )
        controller.transcript = "Please check login.ts."
        controller.holdStarted = Date().addingTimeInterval(-1)
        controller.releasedAt = Date()
        controller.state = .finishing
        controller.captureDrainTask = Task { true }
        await controller.runTail(session: controller.session, audio: nil)
        usage.flush()
        if captures != 1 || !recorded.contains("@src/login.ts") || inserted != recorded {
            return ["polishing off skips captured context and loses file tagging in the actual finishing path"]
        }
        return []
    }

    /// The last hold that ended with nothing typed, with its audio (D-03).
    ///
    /// One slot, memory only, replaced by whichever failed hold came later and cleared
    /// by the next one that succeeds. Filled by `fail` *before* it disowns the slots,
    /// which is why the audio is copied off the counter first.
    var lastFailedHold: FailedHold?

    /// Whether "Try again" is offered: a failed hold is kept and no hold is running.
    ///
    /// The second half is what stops the island and the status menu from starting a
    /// replay into a hold that is already in flight — the slot survives the whole tail,
    /// so without it a second click would be a second engine over one set of slots.
    var canRetryLastHold: Bool { lastFailedHold != nil && canStartHold }

    /// Moves a hold's kept audio into the one retry slot (D-03), dropping it when there
    /// is nothing worth keeping. Called from `fail` for the paths a recording can be
    /// recovered from; a hold whose audio is already somewhere else (an injection that
    /// fell back to the clipboard) does not call it.
    func keepForRetry(_ audio: DictationAudioCounter?) {
        guard let audio, recordingIntent.kind == .dictation else { return }
        let chunks = audio.kept
        guard !chunks.isEmpty else { return }
        if audio.isRecordingCapped {
            Log.speech.info("kept failed hold hit the recording cap; the tail is missing")
        }
        lastFailedHold = FailedHold(
            chunks: chunks,
            capturedFrames: audio.frames,
            voicedFrames: audio.voicedFrames,
            format: audio.captureFormat
        )
    }

    // MARK: - Lifecycle

    /// - Returns: `false` if the hotkey tap couldn't be installed (missing Accessibility).
    @discardableResult
    func activate() -> Bool {
        // `activate()` is also used by the Accessibility retry path. Always tear down a
        // possibly stale optional tap before deciding whether it is safe to arm again.
        commandHotkey.stop()
        hotkey.key = Settings.shared.pushToTalkKey
        hotkey.onPress = { [weak self] in self?.beginDictation(intent: .dictation) }
        hotkey.onRelease = { [weak self] in self?.endDictation(expected: .dictation) }
        guard hotkey.start() else {
            hotkeyReady = false
            return false
        }
        hotkeyReady = true

        let settings = Settings.shared
        if settings.commandModeEnabled {
            guard FoundationModelCommandProcessor.isAvailable else {
                Log.hotkey.info("Command Mode model unavailable; command hotkey not armed")
                return true
            }
            guard settings.commandModeKey != settings.pushToTalkKey else {
                Log.hotkey.error("Command Mode key conflicts with push-to-talk; command hotkey not armed")
                return true
            }
            arm(commandHotkey, forCommandModeOn: settings.commandModeKey)
            if !commandHotkey.start() {
                Log.hotkey.error("Command Mode hotkey could not be armed")
            }
        }

        return true
    }

    func deactivate() {
        hotkeyReady = false
        hotkey.stop()
        commandHotkey.stop()
        cancelDictation()
    }

    /// Re-arms the tap after the user picks a different push-to-talk key.
    @discardableResult
    func reloadHotkey() -> Bool {
        hotkeyReady = false
        hotkey.stop()
        commandHotkey.stop()
        return activate()
    }

    // MARK: - Button-driven recording

    /// A press may start a hold immediately from `.idle` or from a visible `.error` card —
    /// the card's whole point is "hold the key again" (D-05). Ordinary dictation presses
    /// during `.finishing` queue one hold into D-02's pre-roll (D-13 / F-02); presses in
    /// `.starting`, `.listening`, or while a hold is already queued stay refused.
    var canStartHold: Bool {
        if case .idle = state { return true }
        if case .error = state { return true }
        return false
    }

    /// Whether an ordinary dictation press during `.finishing` can queue a second hold
    /// immediately into D-02's pre-roll (D-13 / F-02). At most one queued hold is allowed.
    var canQueueHold: Bool {
        state == .finishing
            && queuedHold == nil
            && !isComparing
            && !Settings.shared.compareMode
            && recordingIntent.kind == .dictation
    }

    /// Starts a recording from a Record button rather than the hotkey.
    ///
    /// Wispr Flow's hotkey is held down for the duration **only in compare mode**. Reaching
    /// into another app is a comparison affordance; during ordinary dictation it would mean
    /// every recording silently shipped your audio to a third party's servers.
    func startButtonRecording() {
        if canQueueHold {
            queueDictationHold()
            return
        }
        guard canStartHold else { reportRefusedPress(); return }
        if Settings.shared.compareMode { WisprTrigger.press() }
        beginDictation(intent: .dictation)
    }

    /// Releases Wispr's hotkey first, so its upload starts while our own engines are still
    /// finishing — otherwise every run would wait the full round trip end to end.
    func stopButtonRecording() {
        WisprTrigger.release()
        endDictation()
    }

    /// The capture boundary used by both key-up paths; accepts an isolated hub in tests.
    static func stopDictationCapture(on hub: AudioCaptureHub = .shared) -> Task<Bool, Never> {
        hub.stopAndDrain(.dictation)
    }

    // MARK: - Command Mode

    /// How long the Command Mode key must be held before anything happens.
    ///
    /// Long enough that no shortcut reaches it — ⌘C is tens of milliseconds from press to
    /// press — and short enough that somebody holding the key deliberately does not think
    /// the app is dead. The chord guard in `HotkeyMonitor` is the real protection; this is
    /// what stops a stray tap from putting something on screen.
    static let commandHoldThreshold = Duration.milliseconds(400)

    /// Points a monitor at the Command Mode key and hands it the three answers it needs.
    ///
    /// Unlike push-to-talk, this key is usually ⌘ — the modifier every shortcut on the
    /// machine is built out of. Firing on key-down meant ⌘C opened the microphone against
    /// the selection the user was copying, and a bare tap raised a heads-up display and then
    /// nothing. A hold now has to outlast the threshold with nothing else struck or clicked
    /// inside it; a tap and a chord produce nothing at all.
    ///
    /// This is a named function rather than five lines inside `activate()` because it *is*
    /// the contract: delete the `holdThreshold` line and the original bug comes straight
    /// back, silently, with every unit of the gate still passing. `--selftest-commandkey`
    /// arms a throwaway monitor through here and checks what came out, which is the only
    /// way that regression is catchable without a keyboard and an Accessibility grant.
    func arm(_ monitor: HotkeyMonitor, forCommandModeOn key: PushToTalkKey) {
        monitor.key = key
        monitor.holdThreshold = Self.commandHoldThreshold
        monitor.onPress = { [weak self] in self?.beginCommandMode() }
        monitor.onRelease = { [weak self] in self?.endDictation(expected: .command) }
        monitor.onCancel = { [weak self] in self?.cancelCommandMode() }
    }

    /// The Command Mode key was held long enough to mean it.
    ///
    /// Internal rather than private so `--selftest-commandkey` can drive it: everything
    /// this decides happens before the microphone opens, and none of it is reachable from a
    /// terminal through the event tap.
    func beginCommandMode() {
        guard canStartHold else { reportRefusedPress(); return }
        guard FoundationModelCommandProcessor.isAvailable else {
            // Not `fail`. `fail` is the dictation failure path: it sets `.error`, which the
            // island draws as a dictation card with nothing in it — the wordless animation
            // this feature was reported for. Command Mode says its own piece instead.
            showCommandMode(.problem(FoundationModelCommandProcessor.unavailableReason
                ?? "This Mac can\u{2019}t rewrite text on its own yet."))
            return
        }
        guard let selection = captureSelection() else {
            showCommandMode(.needsSelection)
            return
        }
        showCommandMode(.listening)
        beginDictation(intent: .command(selection))
    }

    /// The key turned out to be part of a shortcut after the hold had already started.
    ///
    /// Silent on purpose: the user pressed ⌘ and then another key, which is an ordinary
    /// thing to do and not something to be told about. Whatever had started is unwound.
    func cancelCommandMode() {
        guard commandMode != nil else { return }
        showCommandMode(nil)
        if state.isActive, recordingIntent.kind == .command { cancelDictation() }
    }

    /// Puts a Command Mode message up, and takes it down again when it has had its time.
    ///
    /// `nil` clears immediately. The token makes a stale timer harmless: without it, the
    /// four-second life of "Select some text first" would erase a listening card the user
    /// started two seconds later.
    func showCommandMode(_ status: CommandModeStatus?) {
        commandModeToken &+= 1
        commandMode = status
        guard let lifetime = status?.lifetime else { return }
        let token = commandModeToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: lifetime)
            guard let self, self.commandModeToken == token else { return }
            self.commandMode = nil
        }
    }

    // MARK: - Dictation

    /// Re-runs the kept failed hold through a fresh engine and the normal tail (D-03).
    ///
    /// A new hold, not a rewind: its own session, its own `recordRun`, and the origin
    /// captured at the moment of the click. The island and the status menu do not take
    /// focus, so the words go wherever the user is when they press the button — never
    /// back to whatever app had focus when they were spoken, which by now may not exist.
    ///
    /// The kept audio is pre-yielded into the engine's stream and the stream is finished
    /// before anything starts, so this is D-02's released-during-start-up path with the
    /// microphone left out of it: the tail runs as soon as the engine has started. Never
    /// automatic — only this and the menu item call it, and both are a person's click.
}
