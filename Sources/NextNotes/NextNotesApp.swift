import AVFoundation
import AppKit
import CoreText
import Darwin
import FluidAudio
import IOKit.ps
import NextNotesDictionary
import os
import SwiftUI

private enum AppLaunchTelemetry {
    nonisolated(unsafe) private static var entryNanos: UInt64 = 0

    nonisolated static func markProcessEntry() {
        entryNanos = DispatchTime.now().uptimeNanoseconds
    }

    nonisolated static func markStage(_ label: String) {
        let env = ProcessInfo.processInfo.environment
        guard (env["NEXTNOTES_BENCHMARK_FIRST_FRAME"] == "1" || env["NEXTNOTES_BENCHMARK_FIRST_FRAME_OUT"] != nil),
              entryNanos > 0 else { return }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- entryNanos) / 1_000_000.0
        let line = String(format: "LAUNCH_STAGE_%@=%.1f\n", label, elapsedMs)
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    nonisolated static func emitFirstFrameIfBenchmarked() {
        let env = ProcessInfo.processInfo.environment
        let outPath = env["NEXTNOTES_BENCHMARK_FIRST_FRAME_OUT"]
        guard (env["NEXTNOTES_BENCHMARK_FIRST_FRAME"] == "1" || outPath != nil),
              entryNanos > 0 else { return }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- entryNanos) / 1_000_000.0
        let line = String(format: "FIRST_FRAME_MS=%.1f\n", elapsedMs)
        FileHandle.standardOutput.write(Data(line.utf8))
        if let outPath, !outPath.isEmpty {
            try? line.write(toFile: outPath, atomically: true, encoding: .utf8)
        }
    }
}

@main
@MainActor
enum NextNotesEntryPoint {
    static func main() {
        AppLaunchTelemetry.markProcessEntry()
        if CommandLine.arguments.dropFirst().contains(UsageReport.flag) {
            exit(UsageReport.runStandalone(arguments: Array(CommandLine.arguments.dropFirst())))
        }
        // Explicit owner-ledger diagnostic: no SwiftUI scene, delegate, migration or
        // eagerly constructed meeting/dictation/usage owner before the read-only report.
        if CommandLine.arguments.dropFirst().contains("--jobs-report") {
            exit(JobReport.runStandalone(arguments: Array(CommandLine.arguments.dropFirst())))
        }
#if DEBUG || NEXTNOTES_SELFTEST
        if CommandLine.arguments.contains("--selftest-turn-policy") {
            VoiceTurnBenchmark.runStandalone(policyOnly: true)
        }
        if CommandLine.arguments.contains("--selftest-turn-benchmark") {
            VoiceTurnBenchmark.runStandalone(policyOnly: false)
        }
        if CommandLine.arguments.contains("--selftest-asr-settings") { ASRSettingsSelfTest.runStandalone() }
        if CommandLine.arguments.contains("--selftest-asr-live") { ASRLiveAppBenchmark.runStandalone() }
        if CommandLine.arguments.contains("--selftest-tts-source") {
            TTSFirstAudioBenchmark.runSourceContractStandalone()
        }
        if CommandLine.arguments.contains("--selftest-tts-benchmark") {
            TTSFirstAudioBenchmark.runStandalone()
        }
        if CommandLine.arguments.dropFirst().contains(UsageReportReaderSelfTest.flag) {
            exit(UsageReportReaderSelfTest.runStandalone(arguments: Array(CommandLine.arguments.dropFirst())))
        }
        // The original reader regression must run before any owner-backed UI is built.
        // Every other launch retains SwiftUI App's existing entry and scene lifecycle.
        if CommandLine.arguments.dropFirst().contains("--selftest-task-harness-read") {
            exit(TaskHarnessReadIsolationSelfTest.runStandalone())
        }
        if CommandLine.arguments.dropFirst().contains("--selftest-acp-offered-options") {
            ACPOfferedOptionStandaloneFixture.runStandalone()
            return
        }
        if CommandLine.arguments.dropFirst().contains("--selftest-native-termination") {
            NativeTerminationSelfTest.runStandalone()
            return
        }
        // The pure meeting self-tests answer their question without a window, so
        // they run before SwiftUI starts: a terminal, a headless session and CI
        // all get the same answer the app gives.
        let arguments = Array(CommandLine.arguments.dropFirst())
        if MeetingHeadlessSelfTest.isRequested(in: arguments) {
            MeetingHeadlessSelfTest.runStandalone(arguments: arguments)
        }
#endif

        AppLaunchTelemetry.markStage("BEFORE_APP_MAIN")
        NextNotesApp.main()
    }
}

struct NextNotesApp: App {
    let validatedDiagnosticLaunch: Void = { _ = AppRuntimeEnvironment.requestedSelfTestFlag }()

    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // The main window. A `Window` rather than a `WindowGroup`: this app has one front
        // panel, and letting ⌘N spawn a second copy of a tape deck makes no sense.
        //
        // `.presented` is load-bearing on macOS 26+: without it, a restored-or-suppressed
        // window plus a failed menu-bar extra lets SwiftUI decide no scene is keeping the
        // process alive, and the app exits voluntarily in about a second with no crash log.
        Window(AppDelegate.mainWindowTitle, id: AppDelegate.mainWindowID) {
            MainWindow(controller: delegate.controller)
        }
        .defaultSize(width: DS.Size.windowMin.width, height: DS.Size.windowMin.height)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .newItem) {
                MeetingCommands()
                Divider()
            }
            CommandGroup(after: .appInfo) {
                Button("Reveal Dictionary File") {
                    NSWorkspace.shared.activateFileViewerSelecting([DictionaryStore.fileURL])
                }
            }
        }

        // Fully qualified: this app has its own `Settings` type, which otherwise shadows
        // SwiftUI's settings scene.
        SwiftUI.Settings {
            // The one host that guarantees `settingsWindowMinWidth`: the window is pinned
            // to it by `SettingsWindowFrame`, and `windowResizability(.contentMinSize)`
            // reads this minimum as the window's own. The main window's copy passes
            // nothing, because its detail column is narrower than this.
            SettingsWindow(
                controller: delegate.controller,
                hostMinimumWidth: DS.Size.settingsWindowMinWidth
            )
        }
        .defaultSize(width: DS.Size.settingsWindowWidth, height: DS.Size.settingsWindowMinHeight)
        .windowResizability(.contentMinSize)
        // Unified compact keeps the sidebar toggle on the same row as the traffic
        // lights instead of the tall large-title bar `.automatic` picks for a
        // `.sidebarAdaptable` TabView. Paired with `.toolbarTitleDisplayMode(.inline)`
        // in SettingsWindow.
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))

        // Menu bar item is an AppKit `NSStatusItem` owned by `AppDelegate`, not a
        // `MenuBarExtra`. On macOS 26 MenuBarAgent can accept the SwiftUI extra and then
        // report "No server elements for status item"; SwiftUI tears the scene down and the
        // whole process exits. A manual status item stays alive when the icon is hidden.
    }
}

/// Whether the process was launched to run one of the `--selftest-…` flags.
///
/// The scene graph is declarative, so the main window is still built during a self-test even
/// though `applicationDidFinishLaunching` returns early. Anything that would put a modal on
/// screen has to check this: a sheet keeps `NSApp.terminate` from ever completing, and the
/// test then prints its result and hangs forever instead of exiting.

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller: DictationController = {
        AppLaunchTelemetry.markStage("DELEGATE_INIT_START")
        let c = DictationController()
        AppLaunchTelemetry.markStage("DELEGATE_INIT_END")
        return c
    }()
    /// The running delegate, for code that must read dictation state from outside the view
    /// tree (the reminder presence rule). The SwiftUI adaptor hides it from `NSApp.delegate`.
    static weak var current: AppDelegate?
    /// Meetings run from a singleton because the menu bar, the Meetings section and the
    /// scheduler all have to reach the same session. Lazily initialized so cold launch
    /// never constructs `MeetingController.shared` before the first frame paints.
    private var _meetings: MeetingController?
    var meetingsIfLoaded: MeetingController? { _meetings }
    var meetings: MeetingController {
        if let existing = _meetings { return existing }
        #if DEBUG || NEXTNOTES_SELFTEST
        if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination" {
            let instance = MeetingController(store: (NativeRecordingQuitSelfTest.isRequested
                || NativeFinalTranscriptQuitSelfTest.isRequested || NativeDiarizationQuitSelfTest.isRequested)
                ? MeetingStore.shared : MeetingStore.isolated())
            _meetings = instance
            MeetingMenuBridge.shared.meetings = instance
            return instance
        }
        #endif
        let instance = MeetingController.shared
        _meetings = instance
        MeetingMenuBridge.shared.meetings = instance
        return instance
    }
    var hud: HUDPanel?
    /// The notch island. Created once and kept for the life of the process: it is a window
    /// that shows and hides itself, not one that is made and thrown away.
    var island: IslandPanel?
    var stateObservation: NSObjectProtocol?
    /// Menu-bar icon. Held strongly: AppKit will not keep it alive for us, and SwiftUI's
    /// `MenuBarExtra` is unsafe on macOS 26 when MenuBarAgent hosts no server elements.
    var statusItem: NSStatusItem?
    /// D-06: the wake observer that re-warms Apple's cleanup model after sleep. Held so
    /// the token stays addressable, the way `CalendarService` holds its observers.
    var warmObserver: NSObjectProtocol?

    var nativeTerminationTask: Task<Void, Never>?

    var terminationFixtureForTesting: (
        service: NotesService, runtime: NotesModelRuntime,
        reply: @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @MainActor () -> Void
    )?

    func configureNativeTerminationFixture(
        service: NotesService, runtime: NotesModelRuntime,
        reply: @escaping @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @escaping @MainActor () -> Void
    ) throws {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination",
              terminationFixtureForTesting == nil else { throw CocoaError(.fileWriteNoPermission) }
        terminationFixtureForTesting = (service, runtime, reply, willExit)
    }

    var recordingQuitFixtureForTesting: (
        runtime: NotesModelRuntime, isRecording: Bool,
        stop: @MainActor () async -> Void,
        reply: @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @MainActor () -> Void
    )?

    func configureRecordingQuitFixture(
        runtime: NotesModelRuntime, isRecording: Bool,
        stop: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @escaping @MainActor () -> Void
    ) throws {
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination",
              NativeRecordingQuitSelfTest.isRequested,
              recordingQuitFixtureForTesting == nil, terminationFixtureForTesting == nil else {
            throw CocoaError(.fileWriteNoPermission)
        }
        recordingQuitFixtureForTesting = (runtime, isRecording, stop, reply, willExit)
    }

    var startupTerminationFixtureForTesting: (
        parakeet: ParakeetModels?, pocket: PocketAgentVoice?, queue: TranscriptionQueue?, diarizer: MeetingDiarizer?,
        finalReply: (@MainActor (Bool) -> Bool)?,
        reply: @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @MainActor () -> Void
    )?

    func configureStartupTerminationFixture(
        parakeet: ParakeetModels?, pocket: PocketAgentVoice?, queue: TranscriptionQueue? = nil, diarizer: MeetingDiarizer? = nil,
        finalReply: (@MainActor (Bool) -> Bool)? = nil,
        reply: @escaping @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @escaping @MainActor () -> Void
    ) throws {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination",
              CommandLine.arguments.contains("--native-startup-case"),
              startupTerminationFixtureForTesting == nil,
              terminationFixtureForTesting == nil, recordingQuitFixtureForTesting == nil,
              (parakeet != nil ? 1 : 0) + (pocket != nil ? 1 : 0) + (queue != nil ? 1 : 0) + (diarizer != nil ? 1 : 0) == 1,
              queue == nil || queue === TranscriptionQueue.shared,
              diarizer == nil || (NativeDiarizationQuitSelfTest.isRequested && diarizer === MeetingDiarizer.shared),
              finalReply == nil || (diarizer != nil && NativeDiarizationQuitSelfTest.isRequested) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        startupTerminationFixtureForTesting = (parakeet, pocket, queue, diarizer, finalReply, reply, willExit)
    }

    var otherLlamaTerminationFixtureForTesting: (
        s1: S1MiniRuntime?, embedding: EmbeddingRuntime, library: InstalledModelLibrary?,
        finalReply: (@MainActor (Bool) -> Bool)?,
        safetyDrain: (@MainActor () async -> Void)?,
        reply: @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @MainActor () -> Void
    )?

    func configureOtherLlamaTerminationFixture(
        s1: S1MiniRuntime?, embedding: EmbeddingRuntime, library: InstalledModelLibrary?,
        finalReply: (@MainActor (Bool) -> Bool)? = nil,
        safetyDrain: (@MainActor () async -> Void)? = nil,
        reply: @escaping @MainActor (NSApplication.TerminateReply) -> Void,
        willExit: @escaping @MainActor () -> Void
    ) throws {
        guard NativeOtherLlamaQuitSelfTest.isRequested,
              otherLlamaTerminationFixtureForTesting == nil,
              terminationFixtureForTesting == nil, startupTerminationFixtureForTesting == nil,
              recordingQuitFixtureForTesting == nil else { throw CocoaError(.fileWriteNoPermission) }
        otherLlamaTerminationFixtureForTesting = (s1, embedding, library, finalReply, safetyDrain, reply, willExit)
    }

    func observedTerminationReply(_ reply: NSApplication.TerminateReply) -> NSApplication.TerminateReply {
        terminationFixtureForTesting?.reply(reply)
        startupTerminationFixtureForTesting?.reply(reply)
        recordingQuitFixtureForTesting?.reply(reply)
        otherLlamaTerminationFixtureForTesting?.reply(reply)
        return reply
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLaunchTelemetry.markStage("DID_FINISH_LAUNCHING")
        // UX-11: fixed light site theme — set by the app before any window appears,
        // never inherited from the Mac.
        ThemeFixed.apply()
        Self.current = self
        if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination" {
            // Standalone AppKit fixture owns only a concrete isolated delegate:
            // no SwiftUI scene tree or normal-launch owner initialization.
            _ = runRequestedSelfTest()
            return
        }
        // Before the self-test check: a notification the user actioned while Next Notes was
        // closed is delivered the instant the app launches, and a delegate installed after
        // that never sees it.
        Notifications.shared.configure()
        if !AppRuntimeEnvironment.isSelfTestActive { ModelResidencyPolicy.installPressureObserver() }

        // P0-20d: `--usage-report` reads this machine's real `usage.jsonl`.
        if CommandLine.arguments.contains("--usage-report") {
            runUsageReport()
            return
        }

#if DEBUG || NEXTNOTES_SELFTEST
        if CommandLine.arguments.contains("--notes-context-live") {
            runNotesContextLiveProbe()
            return
        }

        // `--download-notes-model`: a **modifier**, not a `--selftest-*` flag, in the shape of
        // `--fake-calendar` and `--wake-mic-record` — it changes the machine rather than
        // answering a question about it.
        //
        // It exists because the only other path to the built-in model is the Models tab, and
        // driving that needs Accessibility, which an agent on this machine is refused
        // (`AXIsProcessTrusted()` answers false even through LaunchServices). The model is
        // also the thing the Agent role is meant to use, so every model-dependent gate —
        // `--selftest-tool-awareness`, `--selftest-voice-grounding`, and the Phase 1 exit
        // score — is unreachable without it. That is AGENTS.md's own case for a flag: most of
        // this app needs a permission, a model or an account a coding agent cannot obtain.
        //
        // It prints one line per 5% and a final `NOTES_MODEL_DOWNLOAD_*`, and it reports the
        // digest the spec is waiting to pin rather than pinning it itself.
        if CommandLine.arguments.contains(SelfTest.downloadNotesModelFlag) {
            runNotesModelDownload()
            return
        }

        // `--probe-local-models`: a **modifier**, and the companion of `--download-notes-model`.
        //
        // A model dropped into `Models/` is invisible until it has been classified, because
        // `usableModels` leaves out any row whose support verdict is missing — and the only
        // code that writes a verdict is `refreshSupportVerdicts`, reached from
        // `InstalledModelLibrary.shared`. Under a `--selftest-*` flag `SelfTest.isRunning` is
        // true and `.shared` is a per-process temp copy, so **no self-test can classify the
        // owner's real folder**, and the harness is right to: that is the whole point of store
        // isolation. A flag with no `--selftest-` prefix runs before the harness is armed, so
        // it reads and writes the real one.
        //
        // The verdict itself is still the app's own: `general.architecture` from the GGUF
        // header, cross-checked against the linked llama.cpp build, and a vocabulary open.
        // This flag adds no judgement of its own.
        if CommandLine.arguments.contains(SelfTest.probeLocalModelsFlag) {
            runLocalModelProbe()
            return
        }

        // NextNotes-iMessage IM-02 / gate G2: the same shape and the same two reasons — it needs
        // an Automation grant no agent can obtain, and its answer is a read of the *real* Messages
        // scripting interface rather than anything the harness stands in for. Read-only: it sends
        // nothing, and the grant it provokes is the one IM-09's `send` would need.
        if CommandLine.arguments.contains(MessagesSendPathProbe.flag) {
            runIMessageSendPath()
            return
        }

        // NextNotes-iMessage IM-04a: the same shape, for the same reason. It needs a real
        // grant and a real Messages database, so it can never be a `--selftest-*` flag, and
        // it reads the owner's own history rather than a temp store, so it must run before
        // `runRequestedSelfTest` with `SelfTest.isRunning` still false.
        if CommandLine.arguments.contains(MessagesSelfFlowReport.flag) {
            runIMessageSelfFlow()
            return
        }

        // NextNotes-iMessage IM-07/IM-09: the same shape, for the same reason. Pairs the
        // self-channel on the newest "Hi Next" already in the live database and writes
        // the real `imessage-settings.json`, so it can never be a `--selftest-*` flag.
        // A branch inside `runRequestedSelfTest` never runs: `SelfTest.isRunning` is false
        // for a flag without the `--selftest` prefix, so the guard at the top of that
        // function returns before any such branch is reached and the runner waits for a
        // verdict line that never comes.
        if CommandLine.arguments.contains(IMessagePairNow.flag) {
            runIMessagePairNow()
            return
        }

        // NextNotes-iMessage IM-09/IM-10: the same shape, for the same reasons. Sends
        // owner-approved words (the flag's own argument — there is no default text) to
        // the paired self-conversation and watches for the row. Needs the Automation
        // grant for the send and Full Disk Access for the watch, so `--via-open`.
        if CommandLine.arguments.contains(IMessageSendTest.flag) {
            runIMessageSendTest()
            return
        }

        // NextNotes-iMessage IM-17f: `--imessage-report`, the honest diagnostic.
        // Reads the real outbound ledger, the real chat.db and the real usage
        // history — so it runs here, before `runRequestedSelfTest`, with
        // `SelfTest.isRunning` still false. `writeSelfTest` honours
        // `--selftest-out`, so a LaunchServices launch with no stdout still
        // leaves its rows in a file.
        if CommandLine.arguments.contains("--imessage-report") {
            runIMessageReport()
            return
        }

        // NextNotes-iMessage IM-09: the same shape, for the same reason. Learns which
        // participant reference form Messages.app resolves, with reads only — never a
        // send. Needs the Automation grant, so `--via-open`.
        if CommandLine.arguments.contains(IMessageAddressProbe.flag) {
            runIMessageAddressProbe()
            return
        }

        // M-16a: the same shape, for the same reason. The quality report reads
        // the real `MeetingStore.shared`, which the harness must not touch and
        // should not be replaced under `SelfTest.isRunning` either — it exists
        // to read real meetings, so it runs before `runRequestedSelfTest` and
        // is a diagnostic, never a `--selftest-*` flag.
        if CommandLine.arguments.contains("--meeting-quality-report") {
            runMeetingQualityReport()
            return
        }

        // The same shape, for the same reason: `--avatar-sheet` reads the saved face and
        // draws every state with `ImageRenderer`, which needs no Screen Recording grant —
        // so the character can be reviewed by eye on a machine where the real UI cannot be
        // screenshotted at all.
        if CommandLine.arguments.contains("--avatar-sheet") {
            runAvatarSheet()
            return
        }

        // The same shape again, for the same reason: `--settings-sheet` renders every
        // Settings pane at the widths it meets, which is the only way to review a layout
        // fix by eye on a machine that cannot screenshot the real window.
        if CommandLine.arguments.contains("--settings-sheet") {
            runSettingsSheet()
            return
        }

        if CommandLine.arguments.contains("--meeting-console-preview") {
            runMeetingConsolePreview()
            return
        }

        // Interactive, not a self-test: records real-room wake-phrase captures into the
        // LiveFixtures directory `--selftest-wake-live` grades. Returns before every other
        // subsystem, so no scheduler, wake monitor or agent starts behind the microphone.
        if WakeWordRoomRecorder.isRequested {
            WakeWordRoomRecorder.runAndExit()
            return
        }
#endif

        if runRequestedSelfTest() { return }

        // Dictation, the island and the menu bar must outlive an empty window list. Without
        // this, macOS 26's MenuBarExtra failure path ends in a voluntary exit (~1 s, no
        // crash report) once AppKit decides nothing is keeping the process open.
        ProcessInfo.processInfo.disableAutomaticTermination("Next Notes stays armed")

        // A regular app now: dock icon, app menu, standard windows.
        NSApp.setActivationPolicy(.regular)

        // Bring the main window onto a real Space immediately so first-frame interactive
        // latency stays under 200 ms; status item (whose MenuContent references
        // MeetingController/CalendarService), auxiliary panels, hotkey activation, and
        // background services defer until after the initial AppKit display turn completes.
        Self.showMainWindow()
        AppLaunchTelemetry.markStage("SHOW_MAIN_WINDOW")

        // A4.1: Post-first-frame staggered lazy bootstrap.
        scheduleDeferredBootstrap()
    }

    var deferredBootstrapTask: Task<Void, Never>?
    var didScheduleDeferredBootstrap = false
    var isTerminating = false

    /// Staggered post-first-frame startup so the window and menu bar paint their first frame
    /// immediately (< 200 ms) without blocking on panels, Accessibility taps, or disk scans.
    func scheduleDeferredBootstrap() {
        guard !didScheduleDeferredBootstrap, !isTerminating else { return }
        didScheduleDeferredBootstrap = true

        // Yield until the current AppKit launch/display turn finishes so the initial window
        // frame commits before constructing auxiliary panels or activating event taps.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isTerminating else { return }
                AppLaunchTelemetry.emitFirstFrameIfBenchmarked()

                // Stage 0 (post-first-frame): status bar item, HUD, Island, dictation hotkey tap, and observers.
                self.installStatusItem()
                self.hud = HUDPanel(controller: self.controller)
                self.island = IslandPanel()
                IslandState.shared.start(dictation: self.controller)

                if !self.controller.activate() {
                    Permissions.promptForAccessibility()
                    self.retryActivation()
                }

                self.observeState()
                self.observeMeetingBadge()
                Log.app.info("Next Notes ready — hold \(Settings.shared.pushToTalkKey.displayName) to dictate")

                // Stage 1 (+50 ms): core interactive agent services.
                self.deferredBootstrapTask = Task { @MainActor [weak self] in
                    guard (try? await Task.sleep(for: .milliseconds(50))) != nil,
                          !Task.isCancelled,
                          let self, !self.isTerminating else { return }

                    _ = AgentToolRegistry.shared
                    ActivationController.shared.start()
                    AgentService.shared.start()
                    AgentTaskManager.shared.restorePendingInteractions()
                    FunctionCallWatcher.shared.start()
                    AgentScheduler.shared.start()
                    AgentNowPublisher.startObserving()
                    OnboardingModelResume.start()
                    Task { await Notifications.shared.requestAuthorization() }

                    // Stage 2 (+150 ms cumulative): calendar, meeting recovery, housekeeping.
                    guard (try? await Task.sleep(for: .milliseconds(100))) != nil,
                          !Task.isCancelled, !self.isTerminating else { return }
                    _ = PrivateURLSession.purgeLegacyCache()
                    let retention = Settings.shared.dictationHistoryRetention
                    if retention != .forever {
                        let pruned = RunLog.pruneIfDue(policy: retention)
                        if pruned > 0 {
                            Log.app.info("Dictation history · pruned \(pruned) old run(s) under the \(retention.rawValue) limit")
                        }
                    }
                    _ = await ModelRoleStore.shared.repairUnanswerableRoles()
                    guard !Task.isCancelled, !self.isTerminating else { return }

                    let resumePlan = MeetingStore.shared.repairInterruptedMeetings()
                    if !AppRuntimeEnvironment.isSelfTestActive {
                        for (id, _) in resumePlan {
                            if let meeting = MeetingStore.shared.meeting(id: id), meeting.captureSummary != nil {
                                Notifications.shared.postMeetingRecovery(meeting: meeting)
                            }
                        }
                        Task(priority: .utility) { @MainActor in
                            await MeetingResumer(
                                store: .shared,
                                finalPass: { FinalTranscriptService.shared.process($0, store: .shared) },
                                afterTranscript: { _ = MeetingPipeline.afterFinalPass($0, store: .shared) },
                                diarize: { DiarizationService.shared.process($0) },
                                notes: { NotesService.shared.summarize($0, announce: true) },
                                isBusy: {
                                    LiveKnowledgeIndexEnvironment.isForegroundBusy(
                                        excludingMeetingIDs: Set(resumePlan.map(\.0))
                                    )
                                        || LiveKnowledgeIndexEnvironment.isVoiceBusy
                                }
                            ).resume(resumePlan)
                        }
                    }

                    CalendarService.shared.start()
                    MeetingScheduler.shared.start()

                    // Stage 3 (+500 ms cumulative): background indexers, skills, Composio, memory.
                    guard (try? await Task.sleep(for: .milliseconds(350))) != nil,
                          !Task.isCancelled, !self.isTerminating else { return }
                    Task(priority: .background) { await SkillLibrary.shared.rescan() }
                    MemoryReviewScheduler.shared.start()
                    KnowledgeIndexer.shared.start()
                    if IndexedFoldersStore.shared.isEnabled {
                        FileIndexer.shared.start()
                        FileIndexer.shared.scanAll()
                    }
                    NextMemory.shared.refreshFromActivity()
                    if ComposioProvider.isConfigured {
                        Task(priority: .utility) { @MainActor in
                            do {
                                _ = try await ComposioProvider.connectAndRefresh()
                            } catch {
                                Log.agent.error("Composio refresh failed: \(error.localizedDescription, privacy: .public)")
                            }
                        }
                    }

                    // Stage 4 (+1.5 s cumulative): memory-pressure-gated model warmups.
                    guard (try? await Task.sleep(for: .seconds(1))) != nil,
                          !Task.isCancelled, !self.isTerminating else { return }
                    self.startDeferredModelWarmups()
                }
            }
        }
    }

    func startDeferredModelWarmups() {
        guard ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork else { return }
        let selectedSpeech = Settings.shared.resolvedSpeechEngine
        if !Settings.shared.compareMode, selectedSpeech != .apple, selectedSpeech != .parakeet {
            ASRModelStore.shared.prepare(selectedSpeech)
        }
        let willUseParakeet = Settings.shared.compareMode || Settings.shared.engine == .parakeet
        if willUseParakeet, ParakeetModels.isDownloaded {
            LocalModelStore.shared.prepareParakeet()
        }
        AppleModelWarmth.dictation = controller
        let warmup = LaunchWarmup.plan(
            cleanupEnabled: Settings.shared.cleanupEnabled,
            choice: Settings.shared.cleanupEngine,
            fixesGrammar: Settings.shared.cleanupFixesGrammar,
            s1Downloaded: S1MiniModels.isDownloaded,
            appleAvailable: FoundationModelFormatter.isAvailable,
            miniCPMDownloaded: MiniCPMModels.isDownloaded
        )
        if warmup.contains(.loadS1Mini) {
            LocalModelStore.shared.prepareS1Mini()
        }
        let cleanupSteps = LlamaLaunchWarmup.steps(
            plan: warmup,
            parakeetPlanned: willUseParakeet && ParakeetModels.isDownloaded,
            selfTestRunning: AppRuntimeEnvironment.isSelfTestActive
        )
        if !cleanupSteps.isEmpty {
            Task(priority: .utility) {
                for step in cleanupSteps {
                    switch step {
                    case .awaitParakeetSettled: _ = try? await ParakeetModels.shared.manager()
                    case .initializeBackend: await LlamaBackend.shared.initialize(origin: .launchWarmup)
                    case .preloadCleanupModel: await MiniCPMModels.preload()
                    }
                }
            }
        }
        if warmup.contains(.warmApple) {
            warmObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in await AppleModelWarmth.warmProcess() }
            }
            Task(priority: .utility) {
                try? await Task.sleep(for: .seconds(5))
                await AppleModelWarmth.warmProcess()
            }
        }
    }

    /// Status and the hotkey while you're working in another app.
    ///
    /// Built as an AppKit status item rather than SwiftUI `MenuBarExtra` because on macOS 26
    /// MenuBarAgent can accept the client, log "No server elements for status item", and then
    /// invalidate the workspace — after which SwiftUI exits the process voluntarily. An
    /// `NSStatusItem` we own simply becomes invisible when the system hides it.
    func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusItemImage(active: controller.state.isActive)
        item.menu = NSHostingMenu(rootView: MenuContent(controller: controller))
        statusItem = item
        observeStatusItemIcon()
    }

    func observeStatusItemIcon() {
        withObservationTracking {
            _ = controller.state.isActive
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.statusItem?.button?.image = self.statusItemImage(active: self.controller.state.isActive)
                self.observeStatusItemIcon()
            }
        }
    }

    func statusItemImage(active: Bool) -> NSImage? {
        let name = active ? "waveform.circle.fill" : "waveform"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Next Notes")
        image?.isTemplate = true
        return image
    }

    /// Model-only smoke tests that avoid microphone, Accessibility, and text injection.
    /// They make the two large local runtimes testable after installation and in support.

#if !(DEBUG || NEXTNOTES_SELFTEST)
    func runRequestedSelfTest() -> Bool { false }
#endif

    /// Self-test output goes to stdout and to the unified log.
    ///
    /// The log copy is not redundant. A self-test launched through LaunchServices — which is
    /// the only way to run one with the app itself as TCC's responsible process, rather than
    /// the shell that spawned it — has nowhere for stdout to go, and TCC answers differ
    /// between those two launches. `log show --predicate 'subsystem == "ai.pivotstudio.nextnotes"'`
    /// is how you read one back.
    func writeSelfTest(_ line: String) {
        recordSelfTest(line, includeSystemLog: true)
    }

    /// Copied meeting replay contains private speech/model output. Keep its output
    /// in the caller's explicit diagnostic destination, outside the system log.
    func writePrivateSelfTest(_ line: String) {
        recordSelfTest(line, includeSystemLog: false)
    }

    func recordSelfTest(_ line: String, includeSystemLog: Bool) {
        if line.split(whereSeparator: \.isNewline).contains(where: { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            let marker = trimmed.prefix {
                $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_")
            }
            guard marker.first?.isUppercase == true,
                  ["_FAILED", "_SILENT", "_TIMEOUT", "_MISSING"].contains(where: marker.hasSuffix)
            else { return false }
            let following = trimmed.dropFirst(marker.count).first
            guard let following else { return true }
            return following == ":" || !(following.isLetter || following.isNumber || following == "_")
        }) {
            SelfTest.failed = true
        }
        let text = "\(line)\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        if includeSystemLog { Log.app.info("selftest · \(line, privacy: .public)") }
        guard let path = SelfTest.outputPath else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// `nextnotes://show` — a scriptable way to raise the window on Comparison. It used
    /// to open a second window; now it steers the one that exists to the Settings pane
    /// that replaced the old sidebar section.

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "nextnotes" {
            switch url.host {
            case "show":
                RunStore.shared.reload()
                NavigationState.shared.showComparison()
                Self.showMainWindow()
            default:
                break
            }
        }
    }

    /// Raises the main window without needing SwiftUI's `openWindow` environment value —
    /// usable from the app delegate, the menu bar, and the URL handler.
    ///
    /// Not matched on title: each sidebar section sets its own `navigationTitle`, so the
    /// window is called "Dictation" or "Dictionary" depending on where you left it. SwiftUI
    /// does decorate the scene id into the window identifier, but that shape isn't API —
    /// hence the fallback to the first window that can actually become main, which excludes
    /// the HUD panel by construction.
    static func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let window = NSApp.windows.first { $0.identifier?.rawValue.contains(mainWindowID) == true }
            ?? NSApp.windows.first { $0.canBecomeMain }
        guard let window else { return }
        // A frame restored onto a disconnected display, or with a null Space id, leaves the
        // window "open" for SwiftUI and invisible to the user — and AppKit may still claim
        // there are no windows for automatic-termination purposes. Pull it onto this screen.
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            var frame = window.frame
            if !visible.intersects(frame) {
                frame.origin.x = visible.midX - frame.width / 2
                frame.origin.y = visible.midY - frame.height / 2
                window.setFrame(frame, display: true)
            }
        }
        window.makeKeyAndOrderFront(nil)
    }

    static let mainWindowTitle = "Next Notes"
    static let mainWindowID = "main"

    /// Closing the main window must not quit: push-to-talk, the island and the menu bar are
    /// the steady state, and the window is only one way in.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock click / reopen while the window is closed.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.showMainWindow()
        }
        return true
    }

    /// ⌘Q while a meeting is recording asks first (M-08).
    ///
    /// One alert, because quitting is the one moment a recording is lost by choice rather
    /// than by accident: "Stop and Quit" closes the meeting with everything said so far —
    /// the transcript is written and the next launch resumes the rest of the pipeline — and
    /// "Keep Recording" calls the whole thing off. Never shown under `SelfTest.isRunning`,
    /// where a modal would keep `NSApp.terminate` from ever completing.
    ///
    /// This delegate handles AppKit quit. The install script's SIGTERM does not invoke
    /// this asynchronous drain; no signal-handler shutdown guarantee is implied.
}

/// The main menu's meeting command, and the keyboard shortcut that goes with it.
///
/// Its own view rather than a plain `Button` in the `CommandGroup` so the title can follow
/// the controller: a menu item that says "Record Meeting" while one is recording is a menu
/// item that lies. Application menus are only live while Next Notes is frontmost — starting a
/// meeting from inside the call you are in is what the menu-bar item is for.
@MainActor
@Observable
final class MeetingMenuBridge {
    static let shared = MeetingMenuBridge()
    var meetings: MeetingController?
}

struct MeetingCommands: View {
    @State private var bridge = MeetingMenuBridge.shared

    var body: some View {
        let isRecording = bridge.meetings?.isRecording == true
        let isFinishing = bridge.meetings?.isFinishing == true
        Button(isRecording ? "Stop Meeting" : "Record Meeting") {
            Task {
                let meetings = AppDelegate.current?.meetings ?? MeetingController.shared
                MeetingMenuBridge.shared.meetings = meetings
                if meetings.isRecording {
                    await meetings.stop()
                } else {
                    await meetings.startAdHoc()
                }
            }
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(isFinishing)
    }
}

/// The menu-bar menu.
///
/// Status and the two ways out of it — nothing configurable. Every setting used to be
/// duplicated here and in the Settings window, which meant two places to look and two
/// places to keep in step; the menu now points at the one that owns them.
struct MenuContent: View {
    @Bindable var controller: DictationController
    @State var settings = Settings.shared
    @State var meetings = MeetingController.shared
    @State var calendar = CalendarService.shared
    @State var scheduler = MeetingScheduler.shared

    var body: some View {
        Text(statusLine)

        // The next meeting, and whether Next Notes intends to record it. This is the whole
        // reason to look at the menu while a call is about to start.
        if let next = calendar.next, !meetings.isRecording {
            Text(nextMeetingLine(next))
        }

        Divider()

        // The reason the menu still exists: starting a meeting from whatever app you are
        // actually in, without raising a window over the call you are joining.
        Button(meetingCommand) {
            Task {
                if meetings.isRecording {
                    await meetings.stop()
                } else {
                    await meetings.startAdHoc()
                }
            }
        }
        .disabled(meetings.isFinishing)

        // D-03: a hold that came back with nothing to type is kept in memory so it can be
        // tried again. The island's card only shows for as long as the message does; this
        // is the path that outlives it, and it is here whenever there is something kept.
        if controller.canRetryLastHold {
            Button("Try the last recording again") {
                controller.retryLastFailedHold()
            }
        }

        Divider()

        Button("Open Next Notes") { AppDelegate.showMainWindow() }
            .keyboardShortcut("o")

        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit Next Notes") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// "Standup · 14:30 · will record" — the answer to "is this being taken care of?"
    func nextMeetingLine(_ event: MeetingEvent) -> String {
        let time = event.start.formatted(date: .omitted, time: .shortened)
        let intent = scheduler.willAutoRecord(event) ? "will record" : "won\u{2019}t record"
        return "\(event.title) \u{00B7} \(time) \u{00B7} \(intent)"
    }

    var meetingCommand: String {
        if meetings.isFinishing { return "Finishing meeting\u{2026}" }
        return meetings.isRecording
            ? "Stop meeting \u{00B7} \(meetings.elapsed.counterText)"
            : "Record meeting now"
    }

    var statusLine: String {
        switch controller.state {
        case .idle:
            controller.hotkeyReady
                ? "Hold \(settings.pushToTalkKey.displayName) to dictate"
                : "Push-to-talk is not armed"
        case .starting, .listening: "Listening…"
        case .finishing: "Transcribing…"
        case .error(let message): message
        }
    }
}


