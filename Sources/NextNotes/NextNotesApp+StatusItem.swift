import AVFoundation
import AppKit
import CoreText
import Darwin
import FluidAudio
import IOKit.ps
import NextNotesDictionary
import os
import SwiftUI

extension AppDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if nativeTerminationTask != nil { return observedTerminationReply(.terminateLater) }
        let stopRecording = recordingQuitFixtureForTesting?.isRecording
            ?? (!AppRuntimeEnvironment.isSelfTestActive && meetingsIfLoaded?.isRecording == true)
        if stopRecording, recordingQuitFixtureForTesting == nil {
            let alert = NSAlert()
            alert.messageText = "A meeting is being recorded"
            alert.informativeText = "Stop the recording and quit? What was said so far is kept."
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: "Keep Recording")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else {
                return observedTerminationReply(.terminateCancel)
            }
        }
        // Do not initialize the notes singleton merely because an idle app quits.
        let service = terminationFixtureForTesting?.service
            ?? (stopRecording ? NotesService.shared : NotesService.sharedIfLoaded)
        // Constructing the empty shared actor starts no native/file/model work.
        let runtime = recordingQuitFixtureForTesting?.runtime
            ?? terminationFixtureForTesting?.runtime ?? NotesModelRuntime.shared
        let ownedNotesTasks = service?.beginTermination() ?? []
        // Empty singleton owns no native/file work. Close before recording stop
        // so its later default final-pass submission cannot escape quit ownership.
        let finalTranscripts = FinalTranscriptService.shared
        let ownedFinalTasks = finalTranscripts.beginTermination()
        let diarization = DiarizationService.shared
        let ownedDiarizationTasks = diarization.beginTermination()
        let diarizer = MeetingDiarizer.shared
        // Constructors retain only cheap actor/value owners; never initialize
        // LocalModelStore, load weights, fetch assets or read a saved choice here.
        let pocket = startupTerminationFixtureForTesting?.pocket ?? PocketAgentVoice.shared
        let parakeet = startupTerminationFixtureForTesting?.parakeet ?? ParakeetModels.shared
        let asrQueue = startupTerminationFixtureForTesting?.queue ?? TranscriptionQueue.shared
        // Cancel file-render callers before native admission closes; join these same handles below.
        let eouTerminationTask = AgentCaptureController.sharedIfLoaded?.beginEOUTermination()
        let catchUpRenderTasks = CatchUpTemplate.beginTermination()
        let speechPreparation = ASRModelStore.sharedIfLoaded
        speechPreparation?.beginTermination()
        pocket.beginTermination()
        let wake = WakeWordAudioMonitor.shared
        wake.beginTermination()
        // Loaded-only MainActor parents: never read a model manifest or saved role
        // merely to quit. Capture existing handles before backend closes admission.
        let modelTasks = ModelLibraryStore.sharedIfLoaded?.beginTermination() ?? []
        let library = otherLlamaTerminationFixtureForTesting?.library ?? InstalledModelLibrary.sharedIfLoaded
        library?.beginTermination()
        // S1's empty actor is cheap. FIXED embedding's empty actor resolves its
        // built-in file only on admitted load; this diagnostic injects an empty
        // private owner for non-embedding modes, avoiding the ORIGINAL eager URL.
        let s1 = otherLlamaTerminationFixtureForTesting?.s1 ?? S1MiniRuntime.shared
        let embedding: EmbeddingRuntime
        if let selected = otherLlamaTerminationFixtureForTesting?.embedding {
            embedding = selected
        } else if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-native-termination",
                  startupTerminationFixtureForTesting != nil || recordingQuitFixtureForTesting != nil {
            // Scope-preserving COMMON fixture selection ONLY for existing confined
            // standalone modes which never load Notes. This actor holds values,
            // opens no file and is not evidence for shared embedding native ownership.
            let empty = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
                .appendingPathComponent("NextNotesEmptyTerminationOwner-" + UUID().uuidString + ".gguf")
            embedding = EmbeddingRuntime(modelURL: empty, displayName: "Empty diagnostic quit owner",
                tag: "empty-diagnostic-quit", notesModelBusy: { false }, mayLoad: { _ in false })
        } else {
            // Native Notes7 already reaches shared.stopNow before its first decode;
            // ordinary flags and real production retain the actual shared selection.
            embedding = EmbeddingRuntime.shared
        }
        nativeTerminationTask = Task { @MainActor in
            await runtime.beginTermination()
            await asrQueue.beginTermination()
            await diarizer.beginTermination()
            await parakeet.beginTermination()
            await s1.finishTermination()
            await embedding.finishTermination()
            for task in modelTasks { await task.value }
            await library?.finishTermination()
            // SAME backend actor joins synchronous vocab calls. It refuses new
            // native work without llama_backend_free / a process-wide destructor.
            await LlamaBackend.shared.beginTermination()
            if stopRecording {
                // Read the immutable diagnostic callback on MainActor before the
                // existing Sendable bounded-work closure; no additional actor hop.
                let stopForTesting = self.recordingQuitFixtureForTesting?.stop
                _ = await withBoundedWait(.seconds(10)) {
                    if let stopForTesting { await stopForTesting() }
                    else { await MeetingController.shared.stop() }
                }
            }
            for task in ownedNotesTasks { await task.value }
            await asrQueue.finishTermination()
            await finalTranscripts.finishTermination(ownedFinalTasks)
            await diarization.finishTermination(ownedDiarizationTasks)
            await diarizer.finishTermination()
            if let eouTerminationTask { await eouTerminationTask.value }
            for task in catchUpRenderTasks { await task.value }
            await pocket.finishTermination()
            await wake.finishTermination()
            await parakeet.finishTermination()
            await speechPreparation?.finishTermination()
            let drained = await runtime.finishTermination()
            let diagnosticDrain = self.otherLlamaTerminationFixtureForTesting?.safetyDrain
            // Preserve the ordinary nil path's existing release/reply ordering.
            if diagnosticDrain == nil { self.nativeTerminationTask = nil }
            // Veto-only diagnostic callbacks cannot promote a false real result.
            let allowExit = drained && (self.startupTerminationFixtureForTesting?.finalReply?(drained) ?? true)
                && (self.otherLlamaTerminationFixtureForTesting?.finalReply?(drained) ?? true)
            if allowExit { self.nativeTerminationTask = nil }
            sender.reply(toApplicationShouldTerminate: allowExit)
            guard !allowExit, drained, let diagnosticDrain else {
                self.nativeTerminationTask = nil
                return
            }
            // SAME existing delegate task, AFTER first measurement and veto reply.
            // Never a new waiter, native hold, model pass, timer or product timeout.
            // Consume the diagnostic continuation once. A failed safety predicate
            // after cleanup cannot schedule an unbounded Cocoa re-quit loop.
            self.otherLlamaTerminationFixtureForTesting?.safetyDrain = nil
            await diagnosticDrain()
            self.nativeTerminationTask = nil
            SelfTest.requestTermination()
        }
        return observedTerminationReply(.terminateLater)
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        deferredBootstrapTask?.cancel()
        deferredBootstrapTask = nil
        terminationFixtureForTesting?.willExit()
        startupTerminationFixtureForTesting?.willExit()
        recordingQuitFixtureForTesting?.willExit()
        otherLlamaTerminationFixtureForTesting?.willExit()
        controller.deactivate()
        // The resident fast-listening engine is a child process and nothing kills it for us.
        // Synchronous on purpose: this method cannot await, and a `Task` here would be
        // racing process exit. A kill during its start-up is covered by the orphan record
        // `NeedleServer` leaves behind.
        NeedleRunner.shared.terminateServerNow()
        // Termination can't await, so the meeting is closed with what has already been
        // transcribed; windows still in flight are lost. Better than a meeting whose file
        // says it is still recording.
        meetingsIfLoaded?.endForTermination()
        if AppRuntimeEnvironment.isSelfTestActive && SelfTest.failed {
            exit(1)
        }
    }

    /// Shows and hides the HUD in step with the controller's state.
    func observeState() {
        withObservationTracking {
            _ = controller.state
            _ = controller.commandMode
            _ = Settings.shared.hudPlacement
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // The island takes dictation instead whenever it is the chosen placement,
                // and it derives that for itself — this only has to stay out of its way.
                //
                // Command Mode is the exception and is shown here whatever the placement
                // says: it is the only state in the app that has to explain itself in a
                // sentence, and the island has no room for one. The island stands down for
                // it in `IslandState.liveKind`, so only one of the two ever appears.
                if self.controller.commandModeOwnsHUD
                    || (self.controller.state.shouldShowHUD
                        && Settings.shared.hudPlacement == .bottom) {
                    self.hud?.present()
                } else {
                    self.hud?.dismiss()
                }
                self.observeState()
            }
        }
    }

    /// Keeps the Dock badge in step with a running meeting.
    ///
    /// The window is usually behind the call being recorded and the menu-bar item is a 16pt
    /// glyph, so the Dock icon is the only place "Next Notes is listening to this" is visible
    /// from across the desk. The badge is red without being asked, which is the one colour
    /// rule this app has.
    func observeMeetingBadge() {
        NSApp.dockTile.badgeLabel = meetings.isRecording ? Self.recordingBadge : nil
        withObservationTracking {
            _ = meetings.isRecording
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeMeetingBadge()
            }
        }
    }

    static let recordingBadge = "REC"

    func retryActivation() {
        Task { @MainActor in
            // A stale TCC entry can make the toggle look enabled while event-tap creation
            // still fails. Keep checking the operation itself, not just the displayed grant.
            while true {
                if Permissions.hasAccessibility, controller.activate() { break }
                try? await Task.sleep(for: .seconds(1))
            }
            Log.app.info("Accessibility granted — hotkey armed")
        }
    }
}
