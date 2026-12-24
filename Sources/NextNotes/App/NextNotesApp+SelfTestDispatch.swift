#if DEBUG || NEXTNOTES_SELFTEST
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
    func runRequestedSelfTest() -> Bool {
        guard SelfTest.isRunning else { return false }
        // The pure meeting tests are dispatched by one shared implementation, so
        // the app and a headless terminal answer them the same way.
        let headlessArguments = Array(CommandLine.arguments.dropFirst())
        if headlessArguments.contains(where: { MeetingHeadlessSelfTest.flags.contains($0) }) {
            Task { @MainActor in
                _ = await MeetingHeadlessSelfTest.run(
                    arguments: headlessArguments, write: { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        // An in-process exit watchdog could recreate the unsafe native teardown.
        // This exact process-owning fixture uses the parent's owned-process watchdog.
        if SelfTest.requested != "--selftest-native-termination" { startSelfTestWatchdog() }
        let arguments = Set(CommandLine.arguments.dropFirst())
        if arguments.contains("--selftest-meeting-participant-observation") {
            Task { @MainActor in
                let marker = await MeetingParticipantObservationProbe.run(
                    mode: SelfTest.value(after: MeetingParticipantObservationProbe.flag))
                // Raw participant labels/URLs go only to the private JSON writer.
                writePrivateSelfTest(marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-native-termination") {
            Task { @MainActor in
                do {
                    if NativeRecordingQuitSelfTest.isRequested {
                        try await NativeRecordingQuitSelfTest.arm()
                    } else {
                        try await NativeTerminationSelfTest.arm()
                    }
                } catch {
                    SelfTest.failed = true
                    SelfTest.diagnostic("NATIVE_TERMINATION_FAILED: INPUT/native preparation unavailable")
                    SelfTest.requestTermination()
                }
                // Native hook requests quit; do not issue a premature second quit.
            }
            return true
        }
        if arguments.contains("--selftest-meeting-agent-evidence") {
            Task { @MainActor in
                let problems = await MeetingEvidenceSelfTest.failures()
                for problem in problems { print("MEETING_EVIDENCE_WRONG: " + problem) }
                SelfTest.failed = !problems.isEmpty
                let result = problems.isEmpty ? "MEETING_EVIDENCE_OK: 89 checks" : "MEETING_EVIDENCE_FAILED: \(problems.count)"
                writeSelfTest(result)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-agent-fit") {
            Task { @MainActor in
                let failures = await MeetingReviewFitSelfTest.failures()
                for failure in failures { print("MEETING_REVIEW_FIT_WRONG: " + failure) }
                let marker = failures.isEmpty ? "MEETING_REVIEW_FIT_OK" : "MEETING_REVIEW_FIT_FAILED: \(failures.count)"
                print(marker)
                writeSelfTest(marker)
                SelfTest.failed = !failures.isEmpty
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-model-roles") {
            Task { @MainActor in
                let failures = await ModelRoleSelfTest.run()
                for failure in failures { SelfTest.diagnostic("model-roles · \(failure)") }
                writeSelfTest(failures.isEmpty
                    ? "MODEL_ROLES_OK: fallback, routing, call paths, discovery and tool-call bridging verified"
                    : "MODEL_ROLES_FAILED: \(failures.count) problem(s)")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-usage-log") {
            Task { @MainActor in
                // P0-20d's R1–R3 ride this flag's one marker: `UsageLogSelfTest`'s
                // `USAGE_LOG_OK` / `USAGE_LOG_FAILED` is the verdict, the summary cases
                // print as `USAGE_LOG_WRONG` lines, and a combined verdict is written
                // last when they fail.
                let coreOK = await UsageLogSelfTest.run()
                let summaryProblems = UsageSummarySelfTest.problems()
                for problem in summaryProblems { writeSelfTest("USAGE_LOG_WRONG: \(problem)") }
                if !summaryProblems.isEmpty {
                    writeSelfTest("USAGE_LOG_FAILED: \(summaryProblems.count) problem(s) in the summary cases")
                }
                SelfTest.failed = !coreOK || !summaryProblems.isEmpty
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-llm-prefix-cache") {
            Task { @MainActor in
                SelfTest.failed = !(await PrefixCacheSelfTest.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-llama-backend-warmup") {
            Task { @MainActor in
                SelfTest.failed = !(await LlamaBackendWarmupSelfTest.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-chat-template") {
            Task { @MainActor in
                SelfTest.failed = !(await ChatTemplateSelfTest.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-store-isolation") {
            Task { @MainActor in
                writeSelfTest(await StoreIsolationSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-model-unopenable") {
            Task { @MainActor in
                SelfTest.failed = !(await ModelSupportSelfTest.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-agent-answers") {
            Task { @MainActor in
                SelfTest.failed = !(await AgentAnswersSelfTest.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-private-network") {
            Task { @MainActor in
                SelfTest.failed = !(await PrivateNetworkingSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tool-review") {
            Task { @MainActor in
                SelfTest.failed = !(await ToolCallReviewSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-openrouter-contract") {
            SelfTest.failed = !OpenRouterContractSelfTest.run()
            writeSelfTest(SelfTest.failed ? "OPENROUTER_CONTRACT_FAILED" : "OPENROUTER_CONTRACT_OK")
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-openrouter") {
            Task { @MainActor in
                do {
                    let details = try await OpenRouterSelfTest.run()
                    writeSelfTest("OPENROUTER_OK: \(details)")
                } catch {
                    SelfTest.failed = true
                    writeSelfTest("OPENROUTER_FAILED: \(error.localizedDescription)")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-openrouter-speed") {
            Task { @MainActor in
                do {
                    let details = try await OpenRouterSpeedSelfTest.run()
                    writeSelfTest("OPENROUTER_SPEED_OK: \(details)")
                } catch {
                    SelfTest.failed = true
                    writeSelfTest("OPENROUTER_SPEED_FAILED: \(error.localizedDescription)")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-s1") {
            Task { @MainActor in
                do {
                    let output = try await S1MiniRuntime.shared.normalize(
                        "so um i need to send the report by friday no wait make that thursday",
                        preferences: CleanupPreferences(
                            tone: .semiFormal,
                            formatsLists: true,
                            context: .general
                        )
                    )
                    writeSelfTest("S1_MINI_OK: \(output)")
                } catch {
                    writeSelfTest("S1_MINI_FAILED: \(error.localizedDescription)")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-systemaudio") {
            runSystemAudioSelfTest()
            return true
        }
        if arguments.contains("--selftest-acoustic-measure") {
            guard let path = SelfTest.value(after: "--selftest-acoustic-measure") else {
                SelfTest.failed = true
                writeSelfTest("ACOUSTIC_MEASURE_FAILED: supply a speech audio file path")
                SelfTest.requestTermination()
                return true
            }
            Task { @MainActor in
                do {
                    let result = try await AcousticEchoProbe.run(fileURL: URL(fileURLWithPath: path))
                    writeSelfTest("ACOUSTIC_MEASURE_OK: \(result)")
                } catch {
                    SelfTest.failed = true
                    writeSelfTest("ACOUSTIC_MEASURE_FAILED: \(error.localizedDescription)")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-systemaudio-timeout") {
            Task { @MainActor in
                SelfTest.failed = !(await SystemAudioCapture.runStartTimeoutSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-calendar") {
            runCalendarSelfTest()
            return true
        }
        if let path = SelfTest.value(after: "--selftest-transcribe") {
            runTranscribeSelfTest(path: path)
            return true
        }
        if let path = SelfTest.value(after: "--selftest-notes") {
            runNotesSelfTest(path: path, diarize: arguments.contains("--diarize"))
            return true
        }
        if arguments.contains("--selftest-notes-context") {
            runNotesContextSelfTest()
            return true
        }
        if arguments.contains("--selftest-llm-metal") {
            runMetalSelfTest()
            return true
        }
        if arguments.contains("--selftest-calls") {
            runCallsSelfTest()
            return true
        }
        if arguments.contains("--selftest-island") {
            runIslandSelfTest()
            return true
        }
        if arguments.contains("--selftest-orb") {
            runOrbSelfTest()
            return true
        }
        if arguments.contains("--selftest-gws") {
            runWorkspaceCLISelfTest()
            return true
        }
        if let path = SelfTest.value(after: "--selftest-agent") {
            runAgentSelfTest(directory: path)
            return true
        }
        if arguments.contains("--selftest-cleanup") {
            runCleanupSelfTest(engine: SelfTest.value(after: "--selftest-cleanup") ?? "all")
            return true
        }
        if arguments.contains("--selftest-cleanup-router") {
            Task { @MainActor in
                // `SelfTest.failed`, not `_`. This branch is reached before the second
                // `--selftest-cleanup-router` block further down, so the discarded result was
                // the only one that ran: the flag reported every failure on stdout and still
                // exited 0, which is a green suite that never passed.
                SelfTest.failed = !(await CleanupRouter.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-cleanup-structure") {
            Task { @MainActor in
                SelfTest.failed = !SpokenStructure.runSelfTest()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-commandkey") {
            Task { @MainActor in
                SelfTest.failed = !(await CommandKeySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-learn") {
            runLearnSelfTest()
            return true
        }
        if arguments.contains("--selftest-axreadback") {
            runAXReadbackSelfTest()
            return true
        }
        if arguments.contains("--selftest-context") {
            runScreenContextSelfTest(
                bundleID: SelfTest.value(after: "--selftest-context") ?? Self.defaultContextBundleID
            )
            return true
        }
        if arguments.contains("--selftest-dictation") {
            runDictationSelfTest()
            return true
        }
        if arguments.contains("--selftest-dictation-hygiene") {
            // D-15a/D-15b: the history file and the clipboard. No microphone, no grant and
            // no model — everything it touches is behind an injected directory or a private
            // pasteboard, which is why this is INTEGRATION rather than CORE.
            Task { @MainActor in
                let problems = await DictationHygieneSelfTest.run()
                for problem in problems { writeSelfTest("DICTATION_HYGIENE_WRONG: \(problem)") }
                writeSelfTest(problems.isEmpty
                    ? "DICTATION_HYGIENE_OK: history appends in memory, retention is opt-in, the clipboard survives"
                    : "DICTATION_HYGIENE_FAILED: \(problems.count) problem(s)")
                SelfTest.failed = !problems.isEmpty
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tools") {
            runToolsSelfTest()
            return true
        }
        if arguments.contains("--selftest-action-runtime") {
            Task { @MainActor in
                let ok = await ActionOrchestrator.runSelfTest()
                writeSelfTest(ok ? "ACTION_RUNTIME_OK" : "ACTION_RUNTIME_FAILED: lifecycle")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-memory") {
            Task { @MainActor in
                SelfTest.failed = !(await MemorySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-memory-review") {
            Task { @MainActor in
                SelfTest.failed = !(await MemoryReviewSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-memory-portability") {
            Task { @MainActor in
                SelfTest.failed = !(await MemoryPortabilitySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-schedule") {
            Task { @MainActor in
                SelfTest.failed = !(await ScheduleSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-routine-authority") {
            Task { @MainActor in
                SelfTest.failed = !(await RoutineAuthoritySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        // PL-11: `--selftest-digest` and `--selftest-podcast` are the retired names of this suite.
        if arguments.contains("--selftest-catch-up") || arguments.contains("--selftest-digest")
            || arguments.contains("--selftest-podcast") {
            Task { @MainActor in
                SelfTest.failed = !(await CatchUpSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-guided") {
            Task { @MainActor in
                SelfTest.failed = !GuidedFirstSuccessSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-google-connect") {
            Task { @MainActor in
                SelfTest.failed = !(await GoogleConnectSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-mac-accounts") {
            Task { @MainActor in
                SelfTest.failed = !(await MacAccountsSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-mac-accounts-live") {
            Task { @MainActor in
                SelfTest.failed = !(await MacAccountsLiveSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-ui-strings") {
            SelfTest.failed = !UIStringsLint.run()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-agent-panes") {
            Task { @MainActor in
                SelfTest.failed = !AgentPaneSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-index") {
            Task { @MainActor in
                SelfTest.failed = !(await KnowledgeIndexSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-embed") {
            Task { @MainActor in
                SelfTest.failed = !(await KnowledgeEmbedSelfTest.run(text: SelfTest.value(after: "--selftest-embed")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-search") {
            Task { @MainActor in
                SelfTest.failed = !(await KnowledgeSearchSelfTest.run(query: SelfTest.value(after: "--selftest-search")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-ask") {
            Task { @MainActor in
                SelfTest.failed = !(await KnowledgeAskSelfTest.run(question: SelfTest.value(after: "--selftest-ask")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-extract") {
            Task { @MainActor in
                SelfTest.failed = !(await KnowledgeExtractSelfTest.run(path: SelfTest.value(after: "--selftest-extract")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-resolve") {
            Task { @MainActor in
                SelfTest.failed = !(await EntityResolveSelfTest.run(path: SelfTest.value(after: "--selftest-resolve")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-graph-layout") {
            Task { @MainActor in
                SelfTest.failed = !(await GraphLayoutSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-assemble") {
            Task { @MainActor in
                SelfTest.failed = !(await AssemblerSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-portrait") {
            Task { @MainActor in
                SelfTest.failed = !(await PortraitSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-file-index") {
            Task { @MainActor in
                SelfTest.failed = !(await FileIndexSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-persona") {
            Task { @MainActor in
                SelfTest.failed = !PersonaSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-now-block") {
            Task { @MainActor in
                SelfTest.failed = !AgentNowSelfTest.runSelfTest()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-onboarding") {
            Task { @MainActor in
                let fontFailures = bundledThemeFontFailures()
                if !fontFailures.isEmpty {
                    SelfTest.failed = true
                    for failure in fontFailures { writeSelfTest("ONBOARDING_WRONG: \(failure)") }
                    writeSelfTest("ONBOARDING_FAILED: packaged fonts unavailable or mismatched")
                } else {
                    SelfTest.failed = SelfTest.failed || !OnboardingSelfTest.run()
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-avatar") {
            Task { @MainActor in
                SelfTest.failed = !AgentAvatarSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-skills") {
            Task { @MainActor in
                SelfTest.failed = !(await SkillsSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-wake") {
            runWakeSelfTest()
            return true
        }
        if arguments.contains("--selftest-wake-live") {
            Task { @MainActor in
                let result = await WakeWordLiveSelfTest.run(
                    fixtureDirectory: SelfTest.value(after: "--selftest-wake-live")
                        .map { URL(fileURLWithPath: $0) }
                )
                SelfTest.failed = !result.passed
                for line in result.summary { writeSelfTest(line) }
                writeSelfTest(
                    result.passed
                        ? "WAKE_LIVE_OK: \(result.headline)"
                        : "WAKE_LIVE_FAILED: \(result.headline)"
                )
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-durability") {
            Task { @MainActor in
                writeSelfTest(await TaskStoreSelfTest.runIncludingToolBoundary())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-recovery") {
            Task { @MainActor in
                if arguments.contains("--repeated-recovered-read-child") {
                    guard let root = SelfTest.value(after: "--repeated-recovered-read-child") else {
                        writeSelfTest("TASK_REPEATED_READ_FAILED: INPUT_INVALID child root")
                        SelfTest.requestTermination()
                        return
                    }
                    await TaskRepeatedRecoveredReadSelfTest.runSecondChild(root: URL(fileURLWithPath: root, isDirectory: true),
                        empty: arguments.contains("--repeated-read-empty-attempt"))
                } else if arguments.contains("--repeated-recovered-read-explicit") {
                    writeSelfTest(await TaskRepeatedRecoveredReadSelfTest.run(empty: arguments.contains("--repeated-read-empty-attempt"),
                        sourceChanged: arguments.contains("--repeated-read-source-changed")))
                } else if arguments.contains("--recovered-read-child") {
                    guard let root = SelfTest.value(after: "--recovered-read-child") else {
                        writeSelfTest("TASK_RECOVERED_READ_FAILED: INPUT_INVALID child root")
                        SelfTest.requestTermination()
                        return
                    }
                    await TaskRecoveredReadSelfTest.runChild(root: URL(fileURLWithPath: root, isDirectory: true))
                } else if arguments.contains("--recovered-read-explicit") {
                    writeSelfTest(await TaskRecoveredReadSelfTest.run())
                } else {
                    writeSelfTest(await TaskRecoverySelfTest.runIncludingDelegation())
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-authority") {
            Task { @MainActor in
                writeSelfTest(await TaskAuthoritySelfTest.runIncludingSubmission())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-restoration") {
            Task { @MainActor in
                writeSelfTest(await TaskRestorationProductionSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-worker-attempt") {
            Task { @MainActor in
                let marker = await TaskWorkerAttemptSelfTest.run()
                SelfTest.failed = SelfTest.failed || marker.contains("_FAILED")
                writeSelfTest(marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-receipt-persistence") {
            Task { @MainActor in
                let marker = await ReceiptPersistenceRuntimeSelfTest.run()
                SelfTest.failed = SelfTest.failed || marker.contains("_FAILED")
                writeSelfTest(marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-task-history-repair") {
            Task { @MainActor in
                writeSelfTest(TaskHistoryRepairSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-agent-presentation") {
            Task { @MainActor in
                SelfTest.failed = !(await AgentPresentationSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-settings-sheet") {
            Task { @MainActor in
                guard SelfTest.requested == "--selftest-settings-sheet",
                      let directory = SelfTest.value(after: "--selftest-settings-sheet") else {
                    SelfTest.failed = true
                    writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: isolated flag and output folder required")
                    SelfTest.requestTermination()
                    return
                }
                let fonts = bundledThemeFontFailures()
                guard fonts.isEmpty else {
                    SelfTest.failed = true
                    writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: packaged font gate has \(fonts.count) failure(s)")
                    SelfTest.requestTermination()
                    return
                }
                var tabs = SettingsSheet.fixtureTabs
                var widths = SettingsSheet.fixtureWidths
                if arguments.contains("--settings-all-panes") {
                    tabs = SettingsTab.allCases
                    widths = SettingsSheet.widths
                }
                if arguments.contains("--settings-pane") {
                    guard let raw = SelfTest.value(after: "--settings-pane") else {
                        SelfTest.failed = true
                        writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: pane value required")
                        SelfTest.requestTermination()
                        return
                    }
                    guard let tab = SettingsTab(rawValue: raw), !arguments.contains("--settings-all-panes") else {
                        SelfTest.failed = true
                        writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: choose one known pane or the full matrix")
                        SelfTest.requestTermination()
                        return
                    }
                    tabs = [tab]
                }
                if arguments.contains("--width") {
                    guard let raw = SelfTest.value(after: "--width") else {
                        SelfTest.failed = true
                        writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: width value required")
                        SelfTest.requestTermination()
                        return
                    }
                    guard let maximumWidth = SettingsSheet.widths.max(),
                          let width = Double(raw), width.isFinite,
                          width >= Double(DS.Size.settingsPaneMinWidth), width <= Double(maximumWidth) else {
                        SelfTest.failed = true
                        writeSelfTest("SETTINGS_SHEET_FIXTURE_FAILED: width must stay within the existing diagnostic range")
                        SelfTest.requestTermination()
                        return
                    }
                    widths = [CGFloat(width)]
                }
                let ok = await SettingsSheet.writeFixture(to: directory, controller: controller, widths: widths, tabs: tabs)
                SelfTest.failed = SelfTest.failed || !ok
                SelfTest.requestTermination()
            }
            return true
        }

        if arguments.contains("--selftest-onboarding-sheet") {
            Task { @MainActor in
                guard let directory = SelfTest.value(after: "--selftest-onboarding-sheet"),
                      !directory.hasPrefix("--") else {
                    SelfTest.failed = true
                    writeSelfTest("ONBOARDING_SHEET_FAILED: an output folder is required")
                    SelfTest.requestTermination()
                    return
                }
                let fontFailures = bundledThemeFontFailures()
                guard fontFailures.isEmpty else {
                    SelfTest.failed = true
                    for failure in fontFailures { writeSelfTest("ONBOARDING_SHEET_WRONG: \(failure)") }
                    writeSelfTest("ONBOARDING_SHEET_FAILED: packaged fonts unavailable or mismatched")
                    SelfTest.requestTermination()
                    return
                }
                let ok = OnboardingSheet.write(to: directory, controller: controller)
                SelfTest.failed = SelfTest.failed || !ok
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-experience-sheet") {
            Task { @MainActor in
                guard let directory = SelfTest.value(after: "--selftest-experience-sheet") else {
                    writeSelfTest("EXPERIENCE_SHEET_FAILED: an output folder is required")
                    SelfTest.requestTermination()
                    return
                }
                SelfTest.failed = !ExperienceSheet.write(to: directory)
                if !SelfTest.failed, arguments.contains("--experience-preview") {
                    SelfTest.failed = !ExperiencePreview.show()
                    if !SelfTest.failed { return }
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-apple-resume-owner") {
            Task { @MainActor in
                let result = await AppleResumeOwnerSelfTest.run()
                if !result.hasPrefix("APPLE_RESUME_OWNER_OK:") { SelfTest.failed = true }
                writeSelfTest(result)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-apple-playback-timeline") {
            Task { @MainActor in
                let result = await ApplePlaybackTimelineSelfTest.run()
                if !result.hasPrefix("APPLE_PLAYBACK_TIMELINE_OK:") { SelfTest.failed = true }
                writeSelfTest(result)
                SelfTest.requestTermination()
            }
            return true
        }

// Proposed additive NextNotesApp dispatcher branch; root owns registration.

if arguments.contains("--selftest-voice-playback-resume-receipt") {
    Task { @MainActor in
        let result = await VoicePlaybackResumeReceiptSelfTest.run()
        if !result.hasPrefix("VOICE_PLAYBACK_RESUME_RECEIPT_OK:") { SelfTest.failed = true }
        writeSelfTest(result)
        SelfTest.requestTermination()
    }
    return true
}
        if arguments.contains("--selftest-voice-playback-projection") {
            Task { @MainActor in
                let result = await VoicePlaybackProjectionSelfTest.run()
                if !result.hasPrefix("VOICE_PLAYBACK_PROJECTION_OK:") { SelfTest.failed = true }
                writeSelfTest(result)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-session-reducer") {
            Task { @MainActor in
                if !(await VoiceSessionReducerSelfTest.run(tracePath: SelfTest.value(after: "--selftest-voice-session-reducer"))) { SelfTest.failed = true }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-duplex-work") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceDuplexWorkSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tasks") {
            runTasksSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-context") {
            runMeetingContextSelfTest()
            return true
        }
        if arguments.contains("--selftest-realtime") {
            runRealtimeSelfTest()
            return true
        }
        if arguments.contains("--selftest-computer") {
            runComputerSelfTest()
            return true
        }
        if arguments.contains("--selftest-computer-vision") {
            SelfTest.failed = !ComputerVisionSelfTest.run()
            writeSelfTest(
                SelfTest.failed
                    ? "COMPUTER_VISION_FAILED"
                    : "COMPUTER_VISION_OK: stub-gated screenshots, consent gate, pixel budget and one-retry policy verified"
            )
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-computer-actions") {
            Task { @MainActor in
                let ok = await ComputerActionsSelfTest.run()
                SelfTest.failed = !ok
                writeSelfTest(
                    ok
                        ? "COMPUTER_ACTIONS_OK: scroll moved the text view both ways, double_click selected a word, "
                            + "wait_for found its text and timed out honestly, and drag and right_click reported what they could not verify"
                        : "COMPUTER_ACTIONS_FAILED"
                )
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-click-coordinate") {
            Task { @MainActor in
                let ok = await ClickCoordinateSelfTest.run()
                SelfTest.failed = !ok
                writeSelfTest(
                    ok
                        ? "CLICK_COORDINATE_OK: the fraction grammar refused out-of-range and missing values, the element id "
                            + "outranked the coordinate, and the target-line parser held against canned completions"
                        : "CLICK_COORDINATE_FAILED"
                )
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-computer-yield") {
            Task { @MainActor in
                // P1-23. The live half needs the Accessibility grant, which a shell-launched
                // run is denied (AGENTS.md: TCC keys a grant to the responsible process), so
                // this is a `via-open` flag like `--selftest-computer-actions`. The grant-free
                // half is what INTEGRATION runs, and it is here too so one flag answers both
                // questions rather than printing a half-answer.
                let free = await ComputerYieldSelfTest.grantFreeFailures()
                guard free.isEmpty else {
                    ComputerYieldSelfTest.report(free, marker: "unused")
                    SelfTest.failed = true
                    SelfTest.requestTermination()
                    return
                }
                let live = await ComputerYieldLiveSelfTest.run()
                let all = free + live
                if all.isEmpty {
                    // Broken up rather than one nested ternary: the type checker gives up on the
                    // combined string, and a self-test flag that does not compile is a flag
                    // nobody runs.
                    var summary = "COMPUTER_YIELD_OK: \(ComputerYieldSelfTest.grantFreeCount) "
                        + "grant-free cases, and "
                    if live.isEmpty {
                        summary += "the live half was not run (no Accessibility grant)"
                    } else {
                        let ms = ComputerYieldLiveSelfTest.lastLatencyMilliseconds
                        summary += "\(live.count) live cases; yield latency \(ms) ms"
                    }
                    writeSelfTest(summary)
                } else {
                    ComputerYieldSelfTest.report(all, marker: "unused")
                    SelfTest.failed = true
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-seat-grid") {
            Task { @MainActor in
                let ok = await SeatGridSelfTest.run()
                SelfTest.failed = !ok
                writeSelfTest(
                    ok
                        ? "SEAT_GRID_OK: snapshot, screenshot gate, click retry, cap check, consent block and receipt verified"
                        : "SEAT_GRID_FAILED"
                )
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-mcp") {
            runMCPSelfTest()
            return true
        }
        if arguments.contains("--selftest-composio") {
            runComposioSelfTest()
            return true
        }
        if arguments.contains("--selftest-acp") {
            runACPSelfTest()
            return true
        }
        if arguments.contains("--selftest-acp-live") {
            runACPProviderSelfTest()
            return true
        }
        if arguments.contains("--selftest-activity") {
            runActivitySelfTest()
            return true
        }
        if arguments.contains("--selftest-fs") {
            runFilesystemSelfTest()
            return true
        }
        if arguments.contains("--selftest-browser") {
            runBrowserSelfTest()
            return true
        }
        if arguments.contains("--selftest-cdp") {
            // P2-A: CDP end to end against a real Chromium binary. No TCC grant is
            // involved — the browser is launched headless on an ephemeral port with a
            // temp profile, so the only thing the test can fail on is the thing it
            // names: the debugger answering, the snapshot coming back, the page being
            // read, and a wait that must both succeed and time out honestly.
            Task { @MainActor in
            var failures: [String] = []
            // The name of a `check` here is the **failure description**, not the pass. So
            // "no row recorded that a card was shown" is passed `titles.contains("Approval asked")`
            // — false is the failure. P1-29's first draft had three of its four assertions
            // backwards against this convention and reported a leak, a miscount and a
            // wrong-answer that had not happened; the code was right and the test was lying.
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }
                do {
                    for (id, risk) in [
                        ("browser.cdp_status", AgentRisk.observe),
                        ("browser.relaunch_debug", AgentRisk.modify),
                        ("browser.read_page", AgentRisk.observe),
                        ("browser.wait", AgentRisk.observe),
                    ] {
                        guard let tool = AgentToolRegistry.shared.tool(named: id) else {
                            check("\(id) is not registered", false)
                            continue
                        }
                        check("\(id) registered with the wrong risk (\(tool.risk.rawValue))", tool.risk == risk)
                    }

                    guard let browser = DebugBrowser.installed() else {
                        SelfTest.failed = true
                        writeSelfTest("CDP_ABSENT: no Chromium-family browser installed")
                        SelfTest.requestTermination()
                        return
                    }
                    let marker = "CDP-SELFTEST-MARKER-9182"
                    let tempRoot = FileManager.default.temporaryDirectory
                        .appendingPathComponent("nextnotes-cdp-selftest-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: tempRoot) }
                    let fixture = tempRoot.appendingPathComponent("cdp-fixture.html")
                    try """
                        <!doctype html>
                        <html><head><title>CDP fixture page</title></head>
                        <body><h1>CDP fixture heading</h1><p>Marker: \(marker)</p>
                        <button>OK</button></body></html>
                        """.write(to: fixture, atomically: true, encoding: .utf8)
                    func freePort() -> Int? {
                        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                        guard fd >= 0 else { return nil }
                        defer { close(fd) }
                        var address = sockaddr_in()
                        address.sin_family = sa_family_t(AF_INET)
                        address.sin_port = 0
                        address.sin_addr = in_addr(s_addr: INADDR_ANY)
                        let bound = withUnsafePointer(to: &address) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                        guard bound == 0, listen(fd, 1) == 0 else { return nil }
                        var boundAddress = sockaddr_in()
                        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                        let named = withUnsafeMutablePointer(to: &boundAddress) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                getsockname(fd, $0, &length)
                            }
                        }
                        guard named == 0 else { return nil }
                        return Int(UInt16(bigEndian: boundAddress.sin_port))
                    }
                    guard let port = freePort() else {
                        throw NSError(
                            domain: "CDPSelfTest", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "no ephemeral port could be bound"]
                        )
                    }
                    let process = try DebugBrowser.launch(browser.url, arguments: [
                        "--headless=new",
                        "--remote-debugging-port=\(port)",
                        "--user-data-dir=\(tempRoot.appendingPathComponent("profile", isDirectory: true).path)",
                        "--no-first-run",
                        "--no-default-browser-check",
                        fixture.absoluteString,
                    ])
                    defer {
                        if process.isRunning { process.terminate() }
                        let deadline = Date().addingTimeInterval(5)
                        while process.isRunning && Date() < deadline {
                            usleep(100_000)
                        }
                        if process.isRunning {
                            Darwin.kill(process.processIdentifier, SIGKILL)
                        }
                    }
                    var probe: BrowserCDPClient.Probe?
                    let deadline = Date().addingTimeInterval(25)
                    while probe == nil && Date() < deadline {
                        probe = await BrowserCDPClient.probe(host: "127.0.0.1", port: port)
                        if probe == nil { try? await Task.sleep(for: .milliseconds(250)) }
                    }
                    guard let probe else {
                        throw NSError(
                            domain: "CDPSelfTest", code: 2,
                            userInfo: [NSLocalizedDescriptionKey:
                                "the headless debugger never answered on port \(port)"]
                        )
                    }
                    check(
                        "probe reported no browser",
                        probe.browser.isEmpty == false
                    )
                    let targets = try await BrowserCDPClient.listTargets(
                        baseURL: URL(string: "http://127.0.0.1:\(port)")!
                    )
                    guard let fixtureTarget = targets.first(where: {
                        $0.url.contains("cdp-fixture.html")
                    }) else {
                        throw NSError(
                            domain: "CDPSelfTest", code: 3,
                            userInfo: [NSLocalizedDescriptionKey:
                                "the target list never advertised the fixture page "
                                + "(saw \(targets.map(\.url).joined(separator: ", ")))"]
                        )
                    }
                    check(
                        "the fixture tab was not in the probe",
                        probe.targets.contains { $0.id == fixtureTarget.id }
                    )
                    let snapshot = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.snapshot")!,
                        arguments: ["targetId": fixtureTarget.id],
                        host: "127.0.0.1",
                        port: port
                    )
                    check(
                        "the CDP snapshot did not name the fixture tab",
                        snapshot.summary.contains("CDP targetId:")
                            && snapshot.summary.contains("cdp-fixture.html")
                            && snapshot.summary.contains("DOM:")
                    )
                    let read = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.read_page")!,
                        arguments: ["targetId": fixtureTarget.id],
                        host: "127.0.0.1",
                        port: port
                    )
                    check(
                        "read_page did not return the marker text",
                        read.summary.contains(marker)
                    )
                    check(
                        "read_page did not return the fixture title",
                        read.summary.contains("CDP fixture page")
                    )
                    let waited = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.wait")!,
                        arguments: [
                            "expectedURL": "cdp-fixture.html",
                            "targetId": fixtureTarget.id,
                        ],
                        host: "127.0.0.1",
                        port: port
                    )
                    check(
                        "wait claimed nothing about a URL that was already there",
                        waited.verification != nil
                            && waited.summary.contains(fixtureTarget.id)
                    )
                    let impossibleAt = Date()
                    do {
                        let impossible = try await BrowserCDPClient.run(
                            AgentToolRegistry.shared.tool(named: "browser.wait")!,
                            arguments: [
                                "expectedURL": "never-appears-cdp-selftest",
                                "timeoutSeconds": "2",
                                "targetId": fixtureTarget.id,
                            ],
                            host: "127.0.0.1",
                            port: port
                        )
                        let took = Date().timeIntervalSince(impossibleAt)
                        check(
                            "an impossible wait claimed success",
                            impossible.verification == nil
                                && impossible.summary.contains("never-appears-cdp-selftest")
                        )
                        check(
                            "the impossible wait gave up in \(String(format: "%.1f", took))s instead of roughly its 2s timeout",
                            took >= 1.5 && took < 8
                        )
                    } catch {
                        failures.append(
                            "the impossible wait threw instead of reporting honestly: "
                                + error.localizedDescription
                        )
                    }
                    failures.append(contentsOf: await BrowserActionValiditySelfTest.failures(
                        host: "127.0.0.1", port: port, target: fixtureTarget))
                } catch {
                    failures.append(error.localizedDescription)
                }
                for failure in failures { writeSelfTest("  CDP_WRONG: \(failure)") }
                writeSelfTest(failures.isEmpty
                              ? "CDP_OK: real Chromium debugger answered targets, snapshot, read_page, "
                                  + "a waited URL and an honest timeout"
                              : "CDP_FAILED: \(failures.count) leg(s) wrong")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-settings") {
            runSettingsSelfTest()
            return true
        }
        if arguments.contains("--selftest-metrics") {
            let thermalFailures = Self.floorThermalAdmissionProblems()
            for failure in thermalFailures { writeSelfTest("METRICS_WRONG: " + failure) }
            let metricsPassed = LatencyTrace.runSelfTest()
            if !thermalFailures.isEmpty { print("METRICS_FAILED: floor thermal admission") }
            SelfTest.failed = !metricsPassed || !thermalFailures.isEmpty
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-meeting-quality") {
            let failures = MeetingQualityProbe.runSelfTest()
            for failure in failures { writeSelfTest("MEETING_QUALITY_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                ? "MEETING_QUALITY_OK"
                : "MEETING_QUALITY_FAILED: \(failures.count) check(s) wrong")
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-notes-longform") {
            runNotesLongformSelfTest()
            return true
        }
        if arguments.contains("--selftest-notes-prompt-contract") {
            Task { @MainActor in
                SelfTest.failed = !(await NotesPromptContractSelfTest.run(write: writeSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-notes-replay-trace") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingNotesReplaySelfTest.runTraceForwardingSelfTest(write: writeSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-notes-replay") {
            Task { @MainActor in
                do {
                    let arm = try NotesPrompts.parseReplayPromptArm(arguments: CommandLine.arguments)
                    guard arm == nil || !arguments.contains("--notes-source-indices") else {
                        throw NotesPrompts.ReplayPromptArmError.invalidArgument
                    }
                } catch {
                    SelfTest.failed = true
                    writePrivateSelfTest("NOTES_REPLAY_FAILED: invalid or conflicting prompt arm")
                    SelfTest.requestTermination()
                    return
                }
                guard let input = SelfTest.value(after: "--selftest-meeting-notes-replay"),
                      let model = SelfTest.value(after: "--notes-model"),
                      let provider = await Self.benchmarkProvider(model) else {
                    SelfTest.failed = true
                    writeSelfTest("NOTES_REPLAY_FAILED: a copied fixture and selected model are required")
                    SelfTest.requestTermination()
                    return
                }
                let rawWindow = SelfTest.value(after: "--notes-replay-window")
                guard rawWindow == nil || rawWindow.flatMap(Int.init) != nil else {
                    SelfTest.failed = true
                    writeSelfTest("NOTES_REPLAY_FAILED: invalid reader window")
                    SelfTest.requestTermination()
                    return
                }
                SelfTest.failed = !(await MeetingNotesReplaySelfTest.run(
                    input: input, provider: provider, window: rawWindow.flatMap(Int.init),
                    write: writePrivateSelfTest,
                    sourceIndices: arguments.contains("--notes-source-indices"),
                    tracePasses: arguments.contains("--notes-trace-passes")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-notes-truncation") {
            runNotesTruncationSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-finals") {
            runMeetingFinalsSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-integrity") {
            Task { @MainActor in
                let processArguments = ProcessInfo.processInfo.arguments
                if let stage = processArguments.firstIndex(of: "--meeting-integrity-process") {
                    if processArguments.count > stage + 2 {
                        SelfTest.failed = !(await MeetingIntegritySelfTest.runProcessStage(
                            processArguments[stage + 1], root: URL(fileURLWithPath: processArguments[stage + 2]),
                            log: { writeSelfTest($0) }))
                    } else {
                        writeSelfTest("MEETING_INTEGRITY_FAILED: incomplete process fixture arguments")
                        SelfTest.failed = true
                    }
                } else {
                    SelfTest.failed = !(await MeetingIntegritySelfTest.run { writeSelfTest($0) })
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-resource-policy") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingResourcePolicySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-resources") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingResourceSelfTest.run { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-resources-live") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingResourceLiveProbe.run { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-health") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingHealthSelfTest.run { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-performance") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingPerformanceSummarySelfTest.run { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-notes-evidence") {
            Task { @MainActor in
                let evidenceOK = await NotesEvidenceSelfTest.run { writeSelfTest($0) }
                let extractiveOK = await NotesExtractiveReplaySelfTest.runSourceChecks(write: writeSelfTest)
                SelfTest.failed = !(evidenceOK && extractiveOK)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-action-input-contract") {
            Task { @MainActor in
                let fixture = SelfTest.value(after: "--notes-action-fixture")
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                SelfTest.failed = !(await MeetingActionInputContractSelfTest.run(
                    privateFixture: fixture, write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-bounded-audio") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingBoundedAudioSelfTest.run(write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-quiet-input") {
            Task { @MainActor in
                if arguments.contains("--meeting-quiet-pause-boundaries") {
                    SelfTest.failed = !(await MeetingPauseBoundarySelfTest.run(write: writePrivateSelfTest))
                    SelfTest.requestTermination()
                    return
                }
                let corpus = SelfTest.value(after: "--meeting-quiet-corpus")
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                SelfTest.failed = !(await MeetingQuietInputSelfTest.run(
                    directory: corpus, native: arguments.contains("--meeting-quiet-native"),
                    write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-topic-merge") {
            Task { @MainActor in
                let corpus = SelfTest.value(after: "--meeting-topic-merge-corpus")
                    .map { URL(fileURLWithPath: $0, isDirectory: true) }
                SelfTest.failed = !(await MeetingTopicMergeSelfTest.run(
                    privateDirectory: corpus, write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-action-intent-replay") {
            Task { @MainActor in
                guard let input = SelfTest.value(after: "--selftest-meeting-action-intent-replay"),
                      let model = SelfTest.value(after: "--notes-model"),
                      let provider = await Self.benchmarkProvider(model) else {
                    writeSelfTest("MEETING_ACTION_INTENT_REPLAY_FAILED: copied input and explicit local model required")
                    SelfTest.failed = true
                    SelfTest.requestTermination()
                    return
                }
                SelfTest.failed = !(await MeetingActionIntentReplaySelfTest.run(
                    input: input, provider: provider,
                    production: arguments.contains("--notes-intent-production"), write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-notes-extractive") {
            Task { @MainActor in
                guard let input = SelfTest.value(after: "--selftest-meeting-notes-extractive"),
                      let model = SelfTest.value(after: "--notes-model"),
                      let provider = await Self.benchmarkProvider(model) else {
                    writeSelfTest("NOTES_EXTRACTIVE_REPLAY_FAILED: copied input and explicit local model required")
                    SelfTest.failed = true
                    SelfTest.requestTermination()
                    return
                }
                SelfTest.failed = !(await MeetingNotesReplaySelfTest.runExtractive(
                    input: input, provider: provider, write: writePrivateSelfTest,
                    indicesOnly: arguments.contains("--notes-selection-indices")))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-resume") {
            runMeetingResumeSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-backlog") {
            runMeetingBacklogSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-tap-retry") {
            runMeetingTapRetrySelfTest()
            return true
        }
        if arguments.contains("--selftest-audio-retention") {
            runAudioRetentionSelfTest()
            return true
        }
        if arguments.contains("--selftest-meeting-retention-choices") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingRetentionChoiceSelfTest.run { writeSelfTest($0) })
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-scratchpad") {
            Task { @MainActor in
                SelfTest.failed = !MeetingScratchpadSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-tidier") {
            Task { @MainActor in
                SelfTest.failed = !MeetingScratchpadTidierSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-recall") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingRecallSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-console") {
            Task { @MainActor in
                SelfTest.failed = !MeetingConsoleSelfTest.run()
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-diarize-assign") {
            let failures = DiarizeAssignSelfTest.run { writeSelfTest($0) }
            for failure in failures { writeSelfTest("DIARIZE_ASSIGN_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                ? "DIARIZE_ASSIGN_OK"
                : "DIARIZE_ASSIGN_FAILED: \(failures.count) check(s) wrong")
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-diarize-hints") {
            Task { @MainActor in
                let failures = await DiarizeHintsSelfTest.run { writeSelfTest($0) }
                for failure in failures { writeSelfTest("DIARIZE_HINTS_WRONG: \(failure)") }
                writeSelfTest(failures.isEmpty
                    ? "DIARIZE_HINTS_OK"
                    : "DIARIZE_HINTS_FAILED: \(failures.count) check(s) wrong")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-cleanup-router") {
            Task { @MainActor in
                SelfTest.failed = !(await CleanupRouter.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-live") {
            SelfTest.failed = !MeetingLiveAgent.runSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-meeting-live-tools") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingLiveToolSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tts") {
            SelfTest.failed = !AgentSpeechPolicy.runSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-tts-stream") {
            SelfTest.failed = !AgentSpeechPolicy.runStreamSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-tts-pocket") {
            Task { @MainActor in
                SelfTest.failed = !(await PocketAgentVoice.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-local-model-stream") {
            Task { @MainActor in
                SelfTest.failed = !(await RealtimeAgentLocalModelSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-toolloop") {
            Task { @MainActor in
                SelfTest.failed = !(await AgentToolLoop.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-concurrent-voice") {
            Task { @MainActor in
                SelfTest.failed = !(await ConcurrentVoiceSelfTest.run())
                writeSelfTest(SelfTest.failed ? "CONCURRENT_VOICE_FAILED" : "CONCURRENT_VOICE_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-prompt-probe") {
            Task { @MainActor in
                SelfTest.failed = !(await LocalVoicePromptProbe.run())
                writeSelfTest(SelfTest.failed ? "VOICE_PROMPT_PROBE_FAILED" : "VOICE_PROMPT_PROBE_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-capabilities")
            || arguments.contains("--selftest-voice-capabilities-live") {
            Task { @MainActor in
                let live = arguments.contains("--selftest-voice-capabilities-live")
                let passed = live
                    ? await VoiceCapabilityConversationSelfTest.runLive()
                    : await VoiceCapabilityConversationSelfTest.run()
                SelfTest.failed = SelfTest.failed || !passed
                writeSelfTest(SelfTest.failed ? "VOICE_CAPABILITIES_FAILED" : "VOICE_CAPABILITIES_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-speculation") {
            Task { @MainActor in
                SelfTest.failed = !(await LocalVoiceFrontendSpeculationSelfTest.run())
                writeSelfTest(SelfTest.failed ? "VOICE_SPECULATION_FAILED" : "VOICE_SPECULATION_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tts-pocket-session") {
            Task { @MainActor in
                SelfTest.failed = !(await PocketTtsSessionSelfTest.run())
                writeSelfTest(SelfTest.failed ? "POCKET_SESSION_FAILED" : "POCKET_SESSION_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-rapid") {
            Task { @MainActor in
                let args = CommandLine.arguments
                guard let index = args.firstIndex(of: "--selftest-voice-rapid"),
                      index + 2 < args.count,
                      !args[index + 1].hasPrefix("--"), !args[index + 2].hasPrefix("--") else {
                    SelfTest.failed = true
                    writeSelfTest("VOICE_RAPID_FAILED: first and second WAV paths required")
                    SelfTest.requestTermination()
                    return
                }
                let failures = await AgentCaptureController.runVoiceRapidTurnsSelfTest(
                    first: URL(fileURLWithPath: args[index + 1]),
                    second: URL(fileURLWithPath: args[index + 2]))
                for failure in failures { writeSelfTest("VOICE_RAPID_WRONG: \(failure)") }
                SelfTest.failed = !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "VOICE_RAPID_FAILED" : "VOICE_RAPID_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-pcm-reconfiguration") {
            Task { @MainActor in
                let passed = await AgentPCMRenderer.runConfigurationRecoverySelfTest()
                SelfTest.failed = SelfTest.failed || !passed
                writeSelfTest(SelfTest.failed ? "PCM_RECONFIGURATION_FAILED" : "PCM_RECONFIGURATION_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-pcm-callback") {
            Task { @MainActor in
                SelfTest.failed = !(await AgentPCMRenderer.runReverseCallbackIsolationSelfTest())
                writeSelfTest(SelfTest.failed ? "PCM_CALLBACK_FAILED" : "PCM_CALLBACK_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-pcm-source") {
            Task { @MainActor in
                guard let path = SelfTest.value(after: "--selftest-pcm-source") else {
                    SelfTest.failed = true
                    writeSelfTest("PCM_SOURCE_FAILED: far speech WAV required")
                    SelfTest.requestTermination()
                    return
                }
                let result = await AgentPCMSourceProbe.run(farURL: URL(fileURLWithPath: path))
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-hybrid") {
            Task { @MainActor in
                guard let path = SelfTest.value(after: "--selftest-acoustic-hybrid") else {
                    SelfTest.failed = true
                    writeSelfTest("ECHO_HYBRID_FAILED: near speech WAV required")
                    SelfTest.requestTermination()
                    return
                }
                let result = await AcousticHybridProbe.run(voice: "selected", nearURL: URL(fileURLWithPath: path))
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-suspend") {
            Task { @MainActor in
                let failures = AgentSpeechSynthesizer.runSuspendSelfTest()
                for failure in failures { writeSelfTest("VOICE_SUSPEND_WRONG: \(failure)") }
                SelfTest.failed = !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "VOICE_SUSPEND_FAILED" : "VOICE_SUSPEND_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-suspend-live") {
            Task { @MainActor in
                let result = await AgentSpeechSynthesizer.runLiveSuspendSelfTest()
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-int16") || arguments.contains("--selftest-acoustic-cold") {
            Task { @MainActor in
                let cold = arguments.contains("--selftest-acoustic-cold")
                let flag = cold ? "--selftest-acoustic-cold" : "--selftest-acoustic-int16"
                guard let path = SelfTest.value(after: flag) else {
                    SelfTest.failed = true
                    writeSelfTest("ECHO_INT16_FAILED: far WAV path required")
                    SelfTest.requestTermination()
                    return
                }
                let result = cold
                    ? AcousticEchoProcessor.runColdFarOnlySelfTest(farURL: URL(fileURLWithPath: path))
                    : AcousticEchoProcessor.runInt16ReplaySelfTest(farURL: URL(fileURLWithPath: path))
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-live") {
            Task { @MainActor in
                let result = await AcousticLiveProbe.run(
                    voice: SelfTest.value(after: "--selftest-acoustic-live") ?? "selected")
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-speech") || arguments.contains("--selftest-acoustic-early")
            || arguments.contains("--selftest-acoustic-speech-tail")
            || arguments.contains("--selftest-acoustic-aec3-speech") {
            Task { @MainActor in
                let args = CommandLine.arguments
                let early = args.contains("--selftest-acoustic-early")
                let tail = args.contains("--selftest-acoustic-speech-tail")
                let aec3 = args.contains("--selftest-acoustic-aec3-speech")
                let flag = aec3 ? "--selftest-acoustic-aec3-speech" : tail ? "--selftest-acoustic-speech-tail"
                    : (early ? "--selftest-acoustic-early" : "--selftest-acoustic-speech")
                guard let index = args.firstIndex(of: flag), index + 2 < args.count,
                      !args[index + 1].hasPrefix("--"), !args[index + 2].hasPrefix("--") else {
                    SelfTest.failed = true
                    writeSelfTest("ECHO_SPEECH_FAILED: far and near WAV paths required")
                    SelfTest.requestTermination()
                    return
                }
                let far = URL(fileURLWithPath: args[index + 1])
                let near = URL(fileURLWithPath: args[index + 2])
                let result = aec3
                    ? AcousticEchoProcessor.runAEC3SpeechReplaySelfTest(farURL: far, nearURL: near)
                    : (tail
                        ? AcousticEchoProcessor.runSpeechTailSelfTest(farURL: far, nearURL: near)
                        : (early
                        ? AcousticEchoProcessor.runEarlyDoubleTalkSelfTest(farURL: far, nearURL: near)
                        : AcousticEchoProcessor.runSpeechReplaySelfTest(farURL: far, nearURL: near)))
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-echo-live") {
            Task { @MainActor in
                let result = await VoiceEchoLiveProbe.run()
                SelfTest.failed = SelfTest.failed || !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-frontend") {
            Task { @MainActor in
                SelfTest.failed = !(await LocalVoiceFrontendSelfTest.run())
                writeSelfTest(SelfTest.failed ? "VOICE_FRONTEND_FAILED" : "VOICE_FRONTEND_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-barge") {
            Task { @MainActor in
                guard let path = SelfTest.value(after: "--selftest-voice-barge") else {
                    SelfTest.failed = true
                    writeSelfTest("VOICE_BARGE_FAILED: WAV path required")
                    SelfTest.requestTermination()
                    return
                }
                let failures = await AgentCaptureController.runVoiceBargeSelfTest(
                    wav: URL(fileURLWithPath: path),
                    appleFastResults: !arguments.contains("--voice-apple-standard"))
                for failure in failures { writeSelfTest("VOICE_BARGE_WRONG: \(failure)") }
                SelfTest.failed = SelfTest.failed || !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "VOICE_BARGE_FAILED" : "VOICE_BARGE_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-pipeline") {
            Task { @MainActor in
                guard let path = SelfTest.value(after: "--selftest-voice-pipeline") else {
                    SelfTest.failed = true
                    writeSelfTest("VOICE_PIPELINE_FAILED: WAV path required")
                    SelfTest.requestTermination()
                    return
                }
                let failures = await AgentCaptureController.runVoicePipelineSelfTest(
                    wav: URL(fileURLWithPath: path),
                    appleFastResults: !arguments.contains("--voice-apple-standard"))
                for failure in failures { writeSelfTest("VOICE_PIPELINE_WRONG: \(failure)") }
                SelfTest.failed = SelfTest.failed || !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "VOICE_PIPELINE_FAILED" : "VOICE_PIPELINE_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-input-producer") {
            Task { @MainActor in
                let orderedArguments = CommandLine.arguments
                guard let index = orderedArguments.firstIndex(of: "--selftest-voice-input-producer"),
                      index + 2 < orderedArguments.count,
                      !orderedArguments[index + 1].hasPrefix("--"),
                      !orderedArguments[index + 2].hasPrefix("--") else {
                    SelfTest.failed = true
                    writeSelfTest("NATIVE_INPUT_FAILED: two fixture WAV paths are required")
                    SelfTest.requestTermination()
                    return
                }
                let before = SelfTestStoreGuard.take()
                var failures = await AgentCaptureController.runNativeInputProducerFixtureSelfTest(
                    first: URL(fileURLWithPath: orderedArguments[index + 1]),
                    second: URL(fileURLWithPath: orderedArguments[index + 2]),
                    coldOnly: !arguments.contains("--voice-input-all"))
                failures += SelfTestStoreGuard.diff(before, SelfTestStoreGuard.take())
                    .map { "owner store changed: \($0)" }
                for failure in failures { writeSelfTest("NATIVE_INPUT_WRONG: \(failure)") }
                SelfTest.failed = SelfTest.failed || !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "NATIVE_INPUT_FAILED" : "NATIVE_INPUT_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-latency") {
            Task { @MainActor in
                // P2-01. The marker is the run's own verdict, including the ABSENT form, so
                // the acceptance runner can classify a missing precondition as a skip
                // without reading anything else.
                let result = await VoiceLatencySelfTest.run()
                SelfTest.failed = SelfTest.failed || !result.ok
                writeSelfTest(result.marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-eou") {
            Task { @MainActor in
                guard let path = SelfTest.value(after: "--selftest-voice-eou") else {
                    SelfTest.failed = true
                    writeSelfTest("VOICE_EOU_FAILED: WAV path required")
                    SelfTest.requestTermination()
                    return
                }
                let wav = URL(fileURLWithPath: path)
                let failures = CommandLine.arguments.contains("--voice-eou-reuse")
                    ? await AgentCaptureController.runEOUReuseSelfTest(wav: wav)
                    : await LocalVoiceTurnDetector.selfTest(wav: wav)
                for failure in failures { writeSelfTest("VOICE_EOU_WRONG: \(failure)") }
                SelfTest.failed = !failures.isEmpty
                writeSelfTest(SelfTest.failed ? "VOICE_EOU_FAILED" : "VOICE_EOU_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-tail") {
            Task { @MainActor in
                let result = AcousticEchoProcessor.runStopTailSelfTest()
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acoustic-replay") {
            Task { @MainActor in
                let result = AcousticEchoProcessor.runReplaySelfTest()
                SelfTest.failed = !result.0
                writeSelfTest(result.1)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-conversation") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceConversationSelfTest.run())
                if SelfTest.outputPath != nil {
                    writeSelfTest(SelfTest.failed ? "VOICE_CONVERSATION_FAILED" : "VOICE_CONVERSATION_OK")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-work-lifecycle") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceWorkLifecycleSelfTest.run())
                if SelfTest.outputPath != nil {
                    writeSelfTest(SelfTest.failed ? "VOICE_WORK_LIFECYCLE_FAILED" : "VOICE_WORK_LIFECYCLE_OK")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-delivery") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceDeliverySelfTest.run())
                if SelfTest.outputPath != nil {
                    writeSelfTest(SelfTest.failed ? "VOICE_DELIVERY_FAILED" : "VOICE_DELIVERY_OK")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-turns") {
            Task { @MainActor in
                var failures = AgentCaptureController.turnPolicySelfTestFailures()
                failures += await AgentCaptureController.overlappingBackchannelSelfTestFailures()
                failures += await AgentCaptureController.reversibleListeningSelfTestFailures()
                failures += await AgentCaptureController.disownSelfTestFailures()
                for failure in failures { print("VOICE_TURNS_WRONG: \(failure)") }
                SelfTest.failed = !failures.isEmpty
                writeSelfTest(failures.isEmpty ? "VOICE_TURNS_OK" : "VOICE_TURNS_FAILED")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-turn-routing") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceCapabilityConversationSelfTest.runTurnRouting())
                writeSelfTest(SelfTest.failed ? "VOICE_TURN_ROUTING_FAILED" : "VOICE_TURN_ROUTING_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-playback-ledger") {
            Task { @MainActor in
                let failures = AgentSpeechSynthesizer.runPlaybackLedgerSelfTest()
                for failure in failures { print("PLAYBACK_LEDGER_WRONG: \(failure)") }
                SelfTest.failed = !failures.isEmpty
                writeSelfTest(failures.isEmpty ? "PLAYBACK_LEDGER_OK" : "PLAYBACK_LEDGER_FAILED")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-scheduling") {
            Task { @MainActor in
                SelfTest.failed = !(await NotesModelRuntime.conversationSchedulingSelfTest())
                writeSelfTest(SelfTest.failed ? "VOICE_SCHEDULING_FAILED" : "VOICE_SCHEDULING_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-local") {
            Task { @MainActor in
                SelfTest.failed = !(await VoiceConversationSelfTest.runLocalBenchmark())
                if SelfTest.outputPath != nil {
                    writeSelfTest(SelfTest.failed ? "VOICE_LOCAL_FAILED" : "VOICE_LOCAL_OK")
                }
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-c04-result-context") {
            Task { @MainActor in
                let marker = await C04ResultContextSelfTest.run()
                if !marker.hasPrefix("C04_RESULT_CONTEXT_OK ") { SelfTest.failed = true }
                writeSelfTest(marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-c04-final-result-context") {
            Task { @MainActor in
                let marker = await C04FinalResultContextSelfTest.run()
                if !marker.hasPrefix("C04_FINAL_RESULT_CONTEXT_OK ") { SelfTest.failed = true }
                writeSelfTest(marker)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-toolloop-production") {
            Task { @MainActor in
                SelfTest.failed = !(await RealtimeAgentToolLoopSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-toolloop-live-grader") {
            Task { @MainActor in
                SelfTest.failed = !(await LiveEvalGrader.runSelfTest())
                writeSelfTest(SelfTest.failed
                    ? "TOOLLOOP_LIVE_GRADER_FAILED"
                    : "TOOLLOOP_LIVE_GRADER_OK")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-toolloop-live") {
            Task { @MainActor in
                SelfTest.failed = !(await ToolLoopLiveEval.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-native-tools") {
            Task { @MainActor in
                SelfTest.failed = !(await NativeToolsSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-capability-manifest") {
            Task { @MainActor in
                SelfTest.failed = !(await AgentCapabilityManifestSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-voice-grounding") {
            Task { @MainActor in
                SelfTest.failed = !(await RealtimeAgentToolLoopSelfTest.runVoiceGrounding())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-tool-awareness") {
            Task { @MainActor in
                SelfTest.failed = !(await RealtimeAgentToolLoopSelfTest.runToolAwareness())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-acp-confirm") {
            SelfTest.failed = !ACPConfirmation.runSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-scheduler") {
            Task { @MainActor in
                SelfTest.failed = !(await ComputeScheduler.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-capture") {
            Task { @MainActor in
                SelfTest.failed = !(await AudioCaptureHub.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-microphone") || arguments.contains("--selftest-microphone-sink") {
            Task { @MainActor in
                let (passed, report) = await AudioCaptureHub.runLiveMicrophoneSelfTest()
                SelfTest.failed = !passed
                writeSelfTest(report)
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-reconcile") {
            SelfTest.failed = !MeetingActionReconciler.runSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-meeting-ingest-order") {
            Task { @MainActor in
                SelfTest.failed = !(await MeetingContextIngestOrderSelfTest.run(write: writePrivateSelfTest))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-meeting-reconcile-llm") {
            Task { @MainActor in
                let existing = MeetingContextReconciler.runSelfTest(reportVerdict: false)
                let admission = await MeetingContextReconciler.runResourceAdmissionSelfTest(log: writeSelfTest)
                SelfTest.failed = !(existing && admission)
                writeSelfTest(SelfTest.failed ? "MEETING_RECONCILE_LLM_FAILED" : "MEETING_RECONCILE_LLM_OK: existing grounding and optional pressure admission")
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-stream") {
            SelfTest.failed = !StreamingASR.runSelfTest()
            SelfTest.requestTermination()
            return true
        }
        if arguments.contains("--selftest-dictation-segments") {
            // The pure segment / key-up / pre-clean rules need no model; a WAV argument adds
            // a real-time replay through the production ParakeetEngine.
            Task { @MainActor in
                SelfTest.failed = !(await DictationSegmentsSelfTest.run(
                    wavPath: SelfTest.value(after: "--selftest-dictation-segments"),
                    log: writeSelfTest
                ))
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-model-fit") {
            Task { @MainActor in
                SelfTest.failed = !(await ModelLibrarySelfTests.runModelFitSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-hf-search") {
            Task { @MainActor in
                SelfTest.failed = !(await ModelLibrarySelfTests.runSearchSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-model-library") {
            Task { @MainActor in
                SelfTest.failed = !(await ModelLibrarySelfTests.runModelLibrarySelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-transcript-bus") {
            Task { @MainActor in
                SelfTest.failed = !(await TranscriptBus.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-function-calls") {
            Task { @MainActor in
                SelfTest.failed = !(await FunctionCallSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-duplex") {
            Task { @MainActor in
                SelfTest.failed = !(await RealtimeAudioSession.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-contention") {
            Task { @MainActor in
                SelfTest.failed = !(await ContentionSelfTests.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-residency") {
            Task { @MainActor in
                SelfTest.failed = !(await ModelResidencyPolicy.runSelfTest())
                SelfTest.requestTermination()
            }
            return true
        }
        if arguments.contains("--selftest-parakeet") {
            Task { @MainActor in
                do {
                    let manager = try await ParakeetModels.shared.manager()
                    var decoderState = try TdtDecoderState()
                    let result = try await manager.transcribe(
                        [Float](repeating: 0, count: 16_000),
                        decoderState: &decoderState
                    )
                    // D-04: 0.2 s of audio must transcribe, not throw the model's
                    // 0.3 s floor. Prefers the fixture's first 0.2 s; silence
                    // still exercises the padding. Needs the model on disk like
                    // the inference above; an absent model keeps that failure.
                    let shortSamples = parakeetShortFixtureSamples(count: 3_200)
                        ?? [Float](repeating: 0, count: 3_200)
                    let shortEngine = ParakeetEngine()
                    let shortStream = try await shortEngine.start()
                    let shortConsumer = Task { () throws -> String? in
                        var final: String?
                        for try await chunk in shortStream {
                            if chunk.isFinal { final = chunk.text }
                        }
                        return final
                    }
                    if let shortFormat = await shortEngine.preferredInputFormat(),
                       let shortBuffer = AVAudioPCMBuffer(
                           pcmFormat: shortFormat,
                           frameCapacity: AVAudioFrameCount(shortSamples.count)) {
                        shortBuffer.frameLength = AVAudioFrameCount(shortSamples.count)
                        if let channel = shortBuffer.floatChannelData?.pointee {
                            for (index, sample) in shortSamples.enumerated() {
                                channel[index] = sample
                            }
                        }
                        await shortEngine.feed(AudioChunk(buffer: shortBuffer))
                    }
                    await shortEngine.finish()
                    let shortText = (try await shortConsumer.value) ?? ""
                    writeSelfTest("PARAKEET_SHORT: \(shortText.isEmpty ? "empty" : shortText)")
                    writeSelfTest("PARAKEET_OK: inference completed (\(result.text))")
                } catch {
                    writeSelfTest("PARAKEET_FAILED: \(error.localizedDescription)")
                }
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-04: a read-only chat.db. No TCC grant required — it runs
        // entirely against the sanitised fixtures in Tests/Fixtures/chatdb/, which is why it
        // is not a `via-open` entry. IM-04a adds the FDA probe cases to the same flag.
        if arguments.contains("--selftest-imessage-db") {
            Task { @MainActor in
                writeSelfTest(await MessagesDatabaseSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-05: the `attributedBody` decoder. Runs against the same
        // generated fixtures — and the corpus holds no real typedstream yet, so the
        // decode-identically assertion is reported as blocked on IM-01 rather than faked.
        if arguments.contains("--selftest-imessage-decode") {
            Task { @MainActor in
                writeSelfTest(await MessagesDecoderSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-08a: the classification, as a pure function. No grant, no
        // pairing, no model and no store — it decides what a turn *is*, which is the one
        // decision the whole remote path rests on and the one worth pinning on its own.
        if arguments.contains("--selftest-imessage-class") {
            Task { @MainActor in
                writeSelfTest(await MessagesClassSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-08b: the outbound ledger, and the breaker that stops a
        // message Next Notes itself sent from coming back as a command. CORE, because
        // replying to yourself is the failure the whole ledger exists to prevent.
        if arguments.contains("--selftest-imessage-loop") {
            Task { @MainActor in
                writeSelfTest(await MessagesLedgerSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-06: the WAL watcher. Every case runs against a fixture copy
        // of chat.db, so no live database and no grant — it is CORE because it is the one
        // flag that proves the watcher is event-driven rather than a poll.
        if arguments.contains("--selftest-imessage-watch") {
            Task { @MainActor in
                writeSelfTest(await MessagesWatcherSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-07: self-channel pairing. The pure decision, the store
        // round-trip, the older-shape decode and the service cycle. No grant, no device
        // and no live database — the pairing logic is a function of the row and the
        // window, and that is the part that must be pinned.
        if arguments.contains("--selftest-imessage-pairing") {
            Task { @MainActor in
                writeSelfTest(await SelfChannelSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-13/IM-17, applied early: the agent-name prefix that tells
        // a self-conversation's two authors apart. Pure cases — no grant, no pairing,
        // no store and no model.
        if arguments.contains("--selftest-imessage-format") {
            Task { @MainActor in
                for line in AgentMessageFormat.runSelfTest() { writeSelfTest(line) }
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-12: remote authority. The broker under a remote
        // origin, the suspension and pairing gates, and the authority decoding the
        // context was added beside. No grant, no pairing, no model.
        if arguments.contains("--selftest-imessage-authority") {
            Task { @MainActor in
                writeSelfTest(await IMessageAuthoritySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-13: approval over iMessage. Offers, expiry,
        // matching, firing-payload equality and the receipt linkage. No grant, no
        // pairing, no model, no live database.
        if arguments.contains("--selftest-imessage-approval") {
            Task { @MainActor in
                writeSelfTest(await IMessageApprovalSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-16: bounded recovery scaffold. Isolated temp roots
        // only — no production watcher host, no resend-on-wake, no second ledger.
        // CORE with the watcher/ledger set: recovery that double-fires is a send
        // the user never approved.
        if arguments.contains("--selftest-imessage-recovery") {
            Task { @MainActor in
                writeSelfTest(IMessageRecoverySelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-14: inbound attachments. Copy-out, bounds, path
        // safety and the untrusted marking. Temp files only — no grant, no live
        // database, no model.
        if arguments.contains("--selftest-imessage-attachment") {
            Task { @MainActor in
                writeSelfTest(await IMessageAttachmentSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-17a: the consent decision as a pure value. No
        // grant, no pairing, no model, no store.
        if arguments.contains("--selftest-imessage-consent") {
            Task { @MainActor in
                writeSelfTest(IMessageConsentSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // NextNotes-iMessage IM-17e: the canary over decode outcomes. Pure counts
        // and a clock — no grant, no store, no notification posted.
        if arguments.contains("--selftest-imessage-observe") {
            Task { @MainActor in
                writeSelfTest(IMessageObserveSelfTest.run())
                SelfTest.requestTermination()
            }
            return true
        }

        // Reached only when a `--selftest-…` flag was given that no branch above claimed —
        // in practice one whose required argument was left off, since `value(after:)`
        // returns nil for a trailing flag. Falling through to `return false` would launch
        // the app instead, which looks exactly like a self-test that hangs forever: it took
        // ten minutes to diagnose once. Say so and exit non-zero.
        writeSelfTest("SELFTEST_FAILED: \(SelfTest.requested ?? "unknown") needs an argument, "
                      + "or is not a self-test this build knows.")
        SelfTest.requestTermination()
        return true
    }

    /// Runs `CleanupEvalCases` through one or more formatters and prints what each did,
    /// with the latency of every single pass.
    ///
    /// This is the only honest way to compare them. `runs.jsonl` records `processSeconds`
    /// from key release to injected text, which bundles transcription, cleanup and the
    /// dictionary together — a number in which a Parakeet batch decode can hide a cleanup
    /// pass entirely. This harness times the cleanup call and nothing else.
    ///
    /// `--selftest-cleanup rules|apple|apple-grammar|s1|chain|app-llm|minicpm|plan|app-llm-compare|all`. The first case a
    /// model-backed formatter sees pays its cold start and is reported separately, because
    /// on a machine where the model has idled out that is the latency a real dictation gets.
    /// Does correcting a transcript teach the right thing, and refuse the wrong thing?
    ///
    /// `CorrectionLearner` is a pure function of two strings, so this is the one part of the
    /// learning pipeline that can be tested without a microphone, a grant, or another app.
    /// The rejections matter more than the acceptances: a dictionary rule fires on every
    /// future transcript, so learning "I think" -> "we should" from someone rewriting a
    /// sentence is far worse than learning nothing at all.
    /// `--imessage-pair-now`: pairs the self-channel on the newest "Hi Next" already
    /// in the live database. A diagnostic that writes the real settings file, so it
    /// runs before `runRequestedSelfTest` with `SelfTest.isRunning` still false.
    /// `writeSelfTest` honours `--selftest-out`, so a LaunchServices launch with no
    /// stdout still leaves its verdict in a file.

    func startSelfTestWatchdog() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(SelfTest.timeout))
            writeSelfTest("""
                SELFTEST_TIMEOUT: \(SelfTest.requested ?? "unknown") did not finish within \
                \(Int(SelfTest.timeout))s — it is hung, not slow
                """)
            exit(1)
        }
    }

}
#endif
