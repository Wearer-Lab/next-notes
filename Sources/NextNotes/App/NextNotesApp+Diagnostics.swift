import AVFoundation
import AppKit
import CoreText
import Darwin
import FluidAudio
import IOKit.ps
import NextNotesDictionary
import os
import SwiftUI

@MainActor
extension AppDelegate {
    func runUsageReport() {
        Task { @MainActor in
            for line in await UsageReport.run(arguments: CommandLine.arguments) {
                writeSelfTest(line)
            }
            SelfTest.requestTermination()
        }
    }

    /// `--meeting-quality-report`: one `MeetingQualityProbe.line(…)` per finished
    /// meeting, newest last, then `MEETING_QUALITY_REPORT_DONE`.
    ///
    /// Read-only: it calls no `save`, no `repairInterruptedMeetings` and no
    /// pipeline, and it loads no model. Like `--notes-context-live` it must run
    /// outside `SelfTest.isRunning`, because the harness isolates the stores
    /// and a report over an empty harness store would prove nothing.
    /// `writeSelfTest` honours `--selftest-out`, so a LaunchServices launch
    /// with no stdout still leaves its rows in a file.

#if DEBUG || NEXTNOTES_SELFTEST
    func runIMessagePairNow() {
        Task { @MainActor in
            for line in await IMessagePairNow.run() { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }

    /// `--imessage-send-test <text>`: sends the owner's own words to the paired
    /// self-conversation and watches for the row. A diagnostic that sends and reads
    /// the real stores, so it runs before `runRequestedSelfTest` with
    /// `SelfTest.isRunning` still false. `writeSelfTest` honours `--selftest-out`.
    func runIMessageSendTest() {
        Task { @MainActor in
            let text = SelfTest.value(after: IMessageSendTest.flag) ?? ""
            for line in await IMessageSendTest.run(text: text) { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }

    /// `--imessage-report [--imessage-days N] [--imessage-chat <guid>]`: counts,
    /// states and durations from the real stores. A diagnostic over live data,
    /// so it runs before `runRequestedSelfTest`. A guid accepted for scoping is
    /// validated and counted over, never printed back.
    func runIMessageReport() {
        Task { @MainActor in
            let days = Int(SelfTest.value(after: "--imessage-days") ?? "") ?? IMessageReport.defaultDays
            let chat = SelfTest.value(after: "--imessage-chat")
            let report = await IMessageReportReader.read(days: days, chatGUID: chat)
            for line in report.lines { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }

    /// `--imessage-address-probe`: learns which participant reference form Messages
    /// resolves, with reads only. A diagnostic over the real settings, so it runs
    /// before `runRequestedSelfTest` with `SelfTest.isRunning` still false.
    /// `writeSelfTest` honours `--selftest-out`.
    func runIMessageAddressProbe() {
        Task { @MainActor in
            for line in await IMessageAddressProbe.run() { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }


    func runNotesContextLiveProbe() {
        Task { @MainActor in
            _ = await MeetingNotesContextLiveProbe.run { writeSelfTest($0) }
            SelfTest.requestTermination()
        }
    }

    /// `--imessage-send-path`: gate G2, task IM-02. **Read-only, and it sends nothing.**
    ///
    /// Asks the one question that decides whether the remote feature is possible at all: can
    /// Next Notes address a conversation in Messages.app, and can the conversation with yourself
    /// be addressed? The read is what provokes the Automation prompt, so this must be launched
    /// through LaunchServices (`--via-open`) or TCC blames Terminal and the refusal means nothing.
    func runIMessageSendPath() {
        Task { @MainActor in
            for line in await MessagesSendPathProbe.run() { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }

    /// `--imessage-self-flow`: IM-01's three questions, answered off this Mac's own
    /// Messages database.
    ///
    /// A diagnostic, not a `--selftest-*` flag, for the two reasons its own file gives: it
    /// needs a grant and a real `chat.db`, and the harness would swap both away.
    /// `writeSelfTest` honours `--selftest-out`, so a LaunchServices launch with no stdout
    /// still leaves its rows in a file.
    func runIMessageSelfFlow() {
        Task { @MainActor in
            for line in await MessagesSelfFlowReport.run() { writeSelfTest(line) }
            SelfTest.requestTermination()
        }
    }

    /// `--usage-report [--usage-days N] [--usage-feature <prefix>]`: one line per model
    /// or engine that ran, read from this machine's own `usage.jsonl`.
    ///
    /// A diagnostic, not a `--selftest-*` flag, for the reason AGENTS.md documents for
    /// `--notes-context-live`: under the harness `UsageLog.shared` is an empty temp store,
    /// so the report would prove nothing. It therefore runs before
    /// `runRequestedSelfTest`, while `SelfTest.isRunning` is still false. `writeSelfTest`
    /// honours `--selftest-out`, so a LaunchServices launch with no stdout still leaves
    /// its rows in a file.
    /// Downloads the built-in notes/Agent model through the app's own `ModelDownloader`,
    /// which is the only path that gets the resume, the size check and the digest.
    ///
    /// The disk guard is `LocalModelStore`'s own arithmetic, copied rather than re-derived:
    /// the file plus `ModelDownloader.minimumFreeBytesAfterDownload`. A download that fills
    /// the disk is the one failure this app must not cause, and a second copy of the rule is
    /// a second answer to it.
    func runNotesModelDownload() {
        Task { @MainActor in
            if NotesModels.isDownloaded {
                writeSelfTest("NOTES_MODEL_DOWNLOAD_ALREADY: \(NotesModels.spec.displayName) is on disk")
                SelfTest.requestTermination()
                return
            }
            let free = ModelDownloader.availableDiskBytes()
            let needed = NotesModels.spec.expectedBytes
                + ModelDownloader.minimumFreeBytesAfterDownload
            guard free >= needed else {
                writeSelfTest("""
                    NOTES_MODEL_DOWNLOAD_NO_ROOM: \(SelfTest.byteText(free)) free, \
                    \(SelfTest.byteText(needed)) needed
                    """)
                SelfTest.requestTermination()
                return
            }
            writeSelfTest("""
                NOTES_MODEL_DOWNLOAD_START: \(NotesModels.spec.displayName) \
                \(NotesModels.spec.displaySize) from \
                \(NotesModels.spec.url.host ?? "the hub")
                """)
            // The progress callback is `@Sendable` and runs off the main actor, so the
            // "have I printed this 5% band yet" latch is a lock rather than a captured `var` —
            // the same `OSAllocatedUnfairLock` the wake telemetry uses for its throttle.
            let printed = OSAllocatedUnfairLock(initialState: -1)
            do {
                try await NotesModels.download { fraction in
                    let percent = Int((fraction * 100).rounded())
                    guard printed.withLock({ seen -> Bool in
                        guard seen != percent / 5 else { return false }
                        seen = percent / 5
                        return true
                    }) else { return }
                    // The callback is synchronous, so the hop is a detached task rather than
                    // `MainActor.run` — and a progress line is not worth an await the
                    // downloader would have to wait on.
                    Task { @MainActor in
                        self.writeSelfTest("NOTES_MODEL_DOWNLOAD: \(percent)%")
                    }
                }
                // The spec's digest is still `nil`, and AGENTS.md's instruction is that the
                // downloader computes it and **the next agent pins it** — so it is reported
                // here rather than written, because a flag that edits a source file is a
                // second way for a build to change.
                let url = NotesModels.spec.fileURL
                writeSelfTest("""
                    NOTES_MODEL_DOWNLOAD_OK: \(NotesModels.spec.displayName) at \
                    \(url.lastPathComponent) bytes=\(ModelDownloader.fileSize(at: url)) \
                    sha256=\(((try? ModelDownloader.sha256(of: url)) ?? "unavailable"))
                    """)
                InstalledModelLibrary.shared.refresh()
            } catch {
                writeSelfTest("NOTES_MODEL_DOWNLOAD_FAILED: \(error.localizedDescription)")
            }
            SelfTest.requestTermination()
        }
    }

    /// One line per model file in the real `Models/` folder: the architecture the header
    /// claims, whether this build can open it, and the answer the library now holds.
    func runLocalModelProbe() {
        Task { @MainActor in
            let library = InstalledModelLibrary.shared
            // This flag is **not** a `--selftest-*` run, so `SelfTest.isRunning` is false and
            // the library's own `refresh()` did start a probe at launch. Drain it before
            // ending the process — llama frees its Metal device from a static destructor, and
            // a probe still inside `llama_model_load_from_file` when that happens is the
            // measured crash of 2026-09-28.
            await library.drainProbes()
            await library.refreshSupportVerdicts()
            library.refresh()
            await library.drainProbes()
            guard !library.models.isEmpty else {
                writeSelfTest("LOCAL_MODEL_PROBE_EMPTY: nothing to classify")
                SelfTest.requestTermination()
                return
            }
            for model in library.models {
                writeSelfTest(String(
                    format: "LOCAL_MODEL_PROBE: %@ arch=%@ verdict=%@ usable=%@ bytes=%lld",
                    model.id,
                    model.support?.detail ?? "-",
                    model.support?.verdict.rawValue ?? "unclassified",
                    String(library.usableModels.contains { $0.id == model.id }),
                    model.bytes))
            }
            writeSelfTest("LOCAL_MODEL_PROBE_OK: \(library.models.count) model(s)")
            SelfTest.requestTermination()
        }
    }


    func runMeetingQualityReport() {
        Task { @MainActor in
            let meetings = MeetingStore.shared.meetings
                .filter { $0.status == .done }
                .sorted { $0.start < $1.start }
            for meeting in meetings {
                let segments = MeetingStore.shared.transcript(for: meeting.id)
                var row = MeetingQualityProbe.line(
                    for: meeting,
                    quality: MeetingQualityProbe.measure(meeting: meeting, segments: segments)
                )
                // M-01: when the final pass ran, the live tier it replaced is the
                // before number every improvement is measured against.
                let live = MeetingStore.shared.liveTranscript(for: meeting.id)
                if !live.isEmpty {
                    let liveQuality = MeetingQualityProbe.measure(meeting: meeting, segments: live)
                    row += " live-wrong=\(Int((liveQuality.wrongLanguageShare * 100).rounded()))%"
                }
                writeSelfTest(row)
            }
            writeSelfTest("MEETING_QUALITY_REPORT_DONE: \(meetings.count) meeting(s)")
            SelfTest.requestTermination()
        }
    }

    /// `--avatar-sheet [path]` — every avatar state at three instants, into one PNG.
    ///
    /// Takes its path with `SelfTest.value(after:)`, which refuses a value that starts with
    /// `--`: without that rule a missing path would be read as the next flag and the sheet
    /// would be written to a file named `--selftest-avatar`.
    func runAvatarSheet() {
        Task { @MainActor in
            let path = SelfTest.value(after: "--avatar-sheet")
                ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("nextnotes-avatar-sheet.png").path
            if AgentAvatarSheet.write(to: path) {
                writeSelfTest("AVATAR_SHEET_OK \(path)")
                SelfTest.failed = false
            } else {
                writeSelfTest("AVATAR_SHEET_FAILED")
                SelfTest.failed = true
            }
            SelfTest.requestTermination()
        }
    }

    /// `--settings-sheet [dir] [--width <pt>]` — every Settings pane at the widths it
    /// meets, one PNG each. The same path rule as `--avatar-sheet`: a value beginning
    /// with `--` is never read as an argument.
    func runSettingsSheet() {
        Task { @MainActor in
            let directory = SelfTest.value(after: "--settings-sheet")
                ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("nextnotes-settings-sheet", isDirectory: true).path
            var widths = SettingsSheet.widths
            if let value = SelfTest.value(after: "--width"), let width = Double(value) {
                widths = [CGFloat(width)]
            }
            if SettingsSheet.write(to: directory, controller: controller, widths: widths) {
                writeSelfTest("SETTINGS_SHEET_OK \(directory)")
                SelfTest.failed = false
            } else {
                writeSelfTest("SETTINGS_SHEET_FAILED")
                SelfTest.failed = true
            }
            SelfTest.requestTermination()
        }
    }

    /// The meeting window at its real content size, with a fresh fixture meeting.
    func runMeetingConsolePreview() {
        Task { @MainActor in
            let directory = SelfTest.value(after: "--meeting-console-preview")
                ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("nextnotes-meeting-console-preview", isDirectory: true).path
            let passed = MeetingConsolePreview.write(to: directory)
            writeSelfTest(passed ? "MEETING_CONSOLE_PREVIEW_OK \(directory)"
                                 : "MEETING_CONSOLE_PREVIEW_FAILED")
            SelfTest.failed = !passed
            SelfTest.requestTermination()
        }
    }

    /// Runs the diarizer over the same file and labels the segments with what it found.
    ///
    /// The whole file rather than one channel: this takes a plain recording, not a meeting's
    /// two-channel `audio.caf`, so there is no system track to isolate — every segment
    /// `transcribeFile` produced is already marked `.system`, which is what `assign` labels.
    ///
    /// - Returns: the labelled segments, or the originals when nothing could be identified.
    ///   A diarization that fails is reported and then stepped over: the point of the flag is
    ///   to see the labels, and losing the notes as well would answer one question with two
    ///   failures.
#endif
}
