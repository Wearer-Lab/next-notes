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
    func runLearnSelfTest() {
        Task { @MainActor in
            struct Case {
                let name: String
                let before: String
                let after: String
                /// nil means "learn nothing from this".
                let expect: (hear: String, write: String)?
            }

            let cases: [Case] = [
                .init(name: "misheard-name",
                      before: "I spoke to Kajo about the release.",
                      after: "I spoke to Kadjo about the release.",
                      expect: ("Kajo", "Kadjo")),
                .init(name: "product-name",
                      before: "let's ask cloud code to do it",
                      after: "let's ask Claude Code to do it",
                      expect: ("cloud code", "Claude Code")),
                .init(name: "capitalisation",
                      before: "we deployed to vercel last night",
                      after: "we deployed to Vercel last night",
                      expect: ("vercel", "Vercel")),
                .init(name: "homophone",
                      before: "put it over their",
                      after: "put it over there",
                      expect: ("their", "there")),
                .init(name: "rewrite-is-not-a-correction",
                      before: "I think we should ship it on Friday",
                      after: "We are shipping Thursday morning instead",
                      expect: nil),
                .init(name: "pure-deletion-teaches-nothing",
                      before: "so basically the build is green",
                      after: "the build is green",
                      expect: nil),
                .init(name: "punctuation-only",
                      before: "the build is green",
                      after: "The build is green.",
                      expect: nil),
                .init(name: "common-word-never-learned",
                      before: "send it to the team",
                      after: "send it to a team",
                      expect: nil),
                .init(name: "identical",
                      before: "nothing changed here",
                      after: "nothing changed here",
                      expect: nil),
                // D-10: the bad rule on disk must never be learned again.
                .init(name: "of-a-product",
                      before: "a nice jump plugin of a product",
                      after: "an Altium plugin for ProductFlo",
                      expect: nil),
                .init(name: "of-the",
                      before: "send the file of the day",
                      after: "send the file for the day",
                      expect: nil),
                // D-10: real corrections that must keep their answers.
                .init(name: "model-name-with-version",
                      before: "quen 2.54b is quick",
                      after: "Qwen 3.5 4b is quick",
                      expect: ("quen 2.54b", "Qwen 3.5 4b")),
                .init(name: "shouted-name",
                      before: "we use olama here",
                      after: "we use Ollama here",
                      expect: ("olama", "Ollama")),
            ]

            var failures: [String] = []
            var total = 0
            for test in cases {
                total += 1
                let got = CorrectionLearner.candidates(from: test.before, to: test.after)
                switch test.expect {
                case .none:
                    if !got.isEmpty {
                        failures.append("\(test.name): expected nothing, learned "
                                        + got.map { "\($0.hear)→\($0.write)" }.joined(separator: ", "))
                    }
                case .some(let want):
                    guard let first = got.first else {
                        failures.append("\(test.name): expected \(want.hear)→\(want.write), learned nothing")
                        continue
                    }
                    if first.hear.lowercased() != want.hear.lowercased()
                        || first.write.lowercased() != want.write.lowercased() {
                        failures.append("\(test.name): expected \(want.hear)→\(want.write), "
                                        + "got \(first.hear)→\(first.write)")
                    }
                }
            }

            func check(_ name: String, _ ok: Bool, _ detail: String = "") {
                total += 1
                if !ok { failures.append(detail.isEmpty ? name : "\(name): \(detail)") }
            }

            // D-10: automatic mode files only single-token or case-only changes.
            check("auto-add-olama",
                  CorrectionLearner.isAutoAddable(LearnedCorrection(hear: "OLAMA", write: "Ollama")))
            check("auto-add-case-only",
                  CorrectionLearner.isAutoAddable(
                    LearnedCorrection(hear: "claude code", write: "Claude Code")))
            check("auto-add-version-stays-manual",
                  !CorrectionLearner.isAutoAddable(
                    LearnedCorrection(hear: "quen 2.54b", write: "Qwen 3.5 4b")))
            // D-10: re-saving an unchanged edit teaches nothing new.
            check("re-edit-teaches-nothing",
                  CorrectionLearner.newCandidates(
                    original: "we use olama here",
                    previousEdit: "we use Ollama here",
                    edited: "we use Ollama here today"
                  ).isEmpty)
            // D-10: adding is idempotent on the trimmed, case-insensitive pair —
            // even when the existing entry is switched off.
            check("duplicate-trimmed-case",
                  DictionaryStore.isDuplicate(
                    .correction(hear: "OLAMA", write: "Ollama"),
                    in: [.correction(hear: "olama ", write: "ollama")]))
            check("duplicate-disabled-still-counts",
                  DictionaryStore.isDuplicate(
                    .correction(hear: "OLAMA", write: "Ollama"),
                    in: [DictionaryEntry(
                        kind: .correction, write: "Ollama", hear: "OLAMA", isEnabled: false)]))
            // D-10: the review list names the bad rule and the second copy, nothing else.
            let fixture: [DictionaryEntry] = [
                .correction(hear: "of a product", write: "for ProductFlo"),
                .correction(hear: "OLAMA", write: "Ollama"),
                .correction(hear: "OLAMA", write: "Ollama"),
            ]
            let suspicious = DictionaryStore.suspiciousRules(in: fixture)
            check("suspicious-rules",
                  suspicious.count == 2, "expected 2, got \(suspicious.count)")

            if failures.isEmpty {
                writeSelfTest("LEARN_OK: \(total) case(s), corrections learned and rejections held")
            } else {
                for failure in failures { writeSelfTest("  \(failure)") }
                writeSelfTest("LEARN_FAILED: \(failures.count) of \(total)")
            }
            SelfTest.requestTermination()
        }
    }

    /// Can the text we just inserted be read back out of the app it landed in?
    ///
    /// This exists to answer one question before a feature is built on the assumption: to
    /// learn corrections from the edits a user makes after a dictation, the field has to be
    /// *readable*, not merely writable. `TextInjector` already documents that Electron apps
    /// and terminals accept an AX write and silently drop it — but writing and reading are
    /// different attributes, and Chromium in particular only builds its accessibility tree
    /// once something asks for it. Guessing either way would be guessing.
    ///
    /// Walks each running app's AX tree for text elements and reports whether their value and
    /// selection range can actually be read. Bounded hard: a tree walk over a large Electron
    /// app is unbounded in principle and this must not become the hang it is measuring.
    func runAXReadbackSelfTest() {
        Task { @MainActor in
            guard Permissions.hasAccessibility else {
                writeSelfTest("AXREADBACK_FAILED: no Accessibility grant, so nothing is readable")
                SelfTest.requestTermination()
                return
            }

            let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]
            var rows: [String] = []

            for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && app.bundleIdentifier != AppIdentity.bundleIdentifier {
                let name = app.localizedName ?? app.bundleIdentifier ?? "?"
                let root = AXUIElementCreateApplication(app.processIdentifier)

                var found = 0, readableValue = 0, readableRange = 0
                var queue: [(AXUIElement, Int)] = [(root, 0)]
                var visited = 0

                while let (element, depth) = queue.first {
                    queue.removeFirst()
                    visited += 1
                    // 3000 nodes and 14 levels is enough to reach a text field in every app
                    // tried, and shallow enough that a pathological tree cannot stall this.
                    if visited > 3000 || depth > 14 { break }

                    var roleRef: CFTypeRef?
                    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
                    let role = (roleRef as? String) ?? ""

                    if textRoles.contains(role) {
                        found += 1
                        var value: CFTypeRef?
                        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
                           value as? String != nil {
                            readableValue += 1
                        }
                        var range: CFTypeRef?
                        if AXUIElementCopyAttributeValue(
                            element, kAXSelectedTextRangeAttribute as CFString, &range
                        ) == .success, range != nil {
                            readableRange += 1
                        }
                    }

                    var childrenRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                       let children = childrenRef as? [AXUIElement] {
                        for child in children.prefix(200) { queue.append((child, depth + 1)) }
                    }
                }

                let verdict = found == 0
                    ? "no text elements exposed"
                    : (readableValue > 0 && readableRange > 0
                        ? "READABLE — value and range"
                        : (readableValue > 0 ? "value only, no range" : "elements but no readable value"))
                rows.append(String(
                    format: "  %-26s fields=%-3d value=%-3d range=%-3d  %@",
                    (name as NSString).utf8String!, found, readableValue, readableRange, verdict
                ))
            }

            writeSelfTest("=== AX readback by app ===")
            for row in rows.sorted() { writeSelfTest(row) }
            writeSelfTest("AXREADBACK_OK: \(rows.count) app(s) probed")
            SelfTest.requestTermination()
        }
    }

    /// Cursor, because it is the editor this feature was read against and the one whose
    /// sidebar produces the 200 names every cap in `AXHarvester.Budget` was chosen for.
    static let defaultContextBundleID = "com.todesktop.230313mzl4w4u92"

    /// Does a harvest of a real editor come back with real file names, and in how many
    /// milliseconds?
    ///
    /// The one question this feature cannot be believed without, and the one nothing else can
    /// answer: CI cannot build this target at all, the only test target sees the platform-neutral
    /// scoring and not the walk, and the log line that carries these numbers requires a
    /// microphone, a hotkey, the Accessibility grant and grammar-repair cleanup all working at
    /// once. Reading it needs `editor.accessibilitySupport` flipped inside a third-party app,
    /// which is precisely why it has to be one command instead of a paragraph of instructions.
    ///
    /// Fails on a stub tree, a denied bundle, a missing adapter and a harvest with no names, on
    /// the `--selftest-systemaudio` principle: on this machine a probe that cannot reach the
    /// thing it is named after must say so rather than pass. It also prints the grounding block
    /// verbatim, because with a hundred names in a prompt "which names did the model actually
    /// see" is the only debuggable question and no other surface answers it.
    ///
    /// Does not go through `ScreenContextStore`: the store gates on the kill switch and on the
    /// frontmost app, and this probe wants to name its target and be told what happened.
    func runScreenContextSelfTest(bundleID: String) {
        Task { @MainActor in
            guard Permissions.hasAccessibility else {
                writeSelfTest("CONTEXT_FAILED: no Accessibility grant, so no tree is readable")
                SelfTest.requestTermination()
                return
            }
            guard AXHarvester.supports(bundleID: bundleID) else {
                writeSelfTest("CONTEXT_FAILED: \(bundleID) has no adapter, or is on the deny list")
                SelfTest.requestTermination()
                return
            }
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
                writeSelfTest("CONTEXT_FAILED: \(bundleID) is not running — open it, with a project, and retry")
                SelfTest.requestTermination()
                return
            }

            let context = AXHarvester.harvest(bundleID: bundleID, processID: app.processIdentifier)
            let reasons = context.truncation.reasons
            writeSelfTest("=== screen context: \(context.appName) (\(bundleID)) ===")
            writeSelfTest("""
                  \(context.candidates.count) name(s) in \
                \(context.elapsed.milliseconds)ms, root \(context.projectRoot ?? "—")\
                \(reasons.isEmpty ? "" : ", stopped by: " + reasons.joined(separator: ", "))
                """)
            for candidate in context.candidates.prefix(40) {
                writeSelfTest(String(
                    format: "  %-3d %-14s %@%@",
                    candidate.rank,
                    (candidate.kind.rawValue as NSString).utf8String!,
                    candidate.text,
                    candidate.path.map { " (\($0))" } ?? ""
                ))
            }
            if context.candidates.count > 40 {
                writeSelfTest("  … \(context.candidates.count - 40) more")
            }

            // The prompt as it would actually be built, for the app the names came from. The
            // narrowing is done against a sentence a person would say, so the score ordering is
            // exercised rather than the rank ordering the raw harvest already has.
            let spoken = "open the login handler file and put the config next to it"
            let profile = OutputProfileStore.shared.resolved(
                for: OutputTarget(bundleID: bundleID, displayName: context.appName)
            )
            writeSelfTest("")
            writeSelfTest("=== grounding block for \"\(spoken)\" ===")
            let rules = CleanupInstructions.groundingRules(
                for: context.narrowed(toMentionsIn: spoken),
                target: profile
            )
            for rule in rules { writeSelfTest("  - \(rule)") }
            if rules.isEmpty { writeSelfTest("  (empty)") }

            // Every ceiling shrunk at once, which is what `AXHarvester.Budget` is a struct for
            // and the only thing that exercises the truncation reporting on a healthy tree.
            //
            // Its reasons are printed rather than asserted, deliberately. At eight nodes the
            // node-floor inference in `harvest` reports `.stubTree` no matter what, and so does a
            // walk that never got a focused window at all — measured here against Cursor, where
            // a 25 ms per-call timeout is enough to lose that read — so no reason set tells those
            // two apart. What *is* worth asserting is the candidate ceiling, below: a walk that
            // returns more names than it was allowed is a cap nothing enforces, and that cannot
            // be a false positive.
            let pinched = AXHarvester.harvest(
                bundleID: bundleID,
                processID: app.processIdentifier,
                budget: AXHarvester.Budget(deadline: .milliseconds(20), maxNodes: 8, maxDepth: 2, maxCandidates: 2)
            )
            writeSelfTest("")
            writeSelfTest("""
                  shrunk budget: \(pinched.candidates.count) name(s) in \
                \(pinched.elapsed.milliseconds)ms, \
                stopped by: \(pinched.truncation.reasons.joined(separator: ", "))
                """)

            if context.truncation.contains(.stubTree) {
                writeSelfTest("""
                    CONTEXT_FAILED: \(context.appName) answered with a stub tree. \
                    \(AXAppAdapters.adapter(for: bundleID)?.remediation ?? "")
                    """)
            } else if context.candidates.isEmpty {
                writeSelfTest("CONTEXT_FAILED: the walk finished and found no names")
            } else if pinched.candidates.count > 2 {
                writeSelfTest("""
                    CONTEXT_FAILED: a budget of two candidates returned \
                    \(pinched.candidates.count)
                    """)
            } else {
                writeSelfTest("CONTEXT_OK: \(context.candidates.count) name(s) from \(context.appName)")
            }
            SelfTest.requestTermination()
        }
    }

    func runCleanupSelfTest(engine: String) {
        Task { @MainActor in
            let preferences = CleanupPreferences(
                tone: .balanced,
                formatsLists: true,
                context: .general
            )
            // What a real hold would use, printed before any fixture runs. The eval below
            // exercises engines by name; this line is the only thing that says which of them
            // the app is actually configured to reach for.
            let live = Settings.shared
            writeSelfTest("""
                  live dictation config: cleanup \(live.cleanupEnabled ? "on" : "off"), \
                engine \(live.cleanupEngine.displayName), \
                grammar \(live.cleanupFixesGrammar
                    ? (live.cleanupEngine == .s1Mini
                        ? "on, as a second Apple pass"
                        : "on, in the same pass")
                    : "off")
                """)

            // Stage C, before any model runs. It is deterministic and engine-independent, so
            // a suite that loads no model at all still fails when a spoken list stops
            // becoming a list — which is the regression this whole flag exists over.
            let structureFailures = SpokenStructure.selfTestFailures()
            if !structureFailures.isEmpty {
                for failure in structureFailures { writeSelfTest("  \(failure)") }
                writeSelfTest("CLEANUP_FAILED: \(structureFailures.count) spoken-structure case(s)")
                SelfTest.requestTermination()
                return
            }
            writeSelfTest("  spoken structure: lists, quotations, code and tables all render")

            let requested: [String]
            switch engine {
            case "all": requested = ["guard", "rules", "apple", "apple-grammar", "s1", "chain", "app-llm"]
            default: requested = [engine]
            }

            if requested.contains("guard") {
                var failures = 0
                writeSelfTest("=== guard ===")
                for vector in CleanupGuardVectors.all + CleanupGuardVectors.regressions {
                    let reason = CleanupGuard.rejection(
                        original: vector.original,
                        cleaned: vector.cleaned,
                        mode: vector.mode
                    )
                    let accepted = reason == nil
                    if accepted != vector.accepted {
                        failures += 1
                        writeSelfTest("""
                              GUARD_WRONG \(vector.name): expected \
                            \(vector.accepted ? "accept" : "reject"), got \
                            \(accepted ? "accept" : "reject: \(reason ?? "")")
                              in  : \(vector.original)
                              out : \(Self.oneLine(vector.cleaned))
                            """)
                    } else {
                        writeSelfTest("  \(vector.name)\t\(vector.accepted ? "accept" : "reject")\t"
                                      + (reason.map { "(\($0))" } ?? ""))
                    }
                }
                if failures > 0 {
                    writeSelfTest("CLEANUP_FAILED: \(failures) guard vector(s) wrong")
                    SelfTest.requestTermination()
                    return
                }
                writeSelfTest("  \(CleanupGuardVectors.all.count + CleanupGuardVectors.regressions.count) guard vectors correct")
            }

            // What the eval actually asserts, as opposed to prints. Collected across every
            // engine so one flag reports them all.
            var assertionFailures: [String] = []

            for name in requested where name != "guard" && name != "plan"
                && name != "app-llm-compare" {
                let formatter: (any TextFormatter)?
                let mode: CleanupGuard.Mode
                switch name {
                case "rules":
                    formatter = RuleBasedFormatter()
                    mode = .punctuationOnly
                case "apple":
                    formatter = FoundationModelFormatter(preferences: preferences, fixesGrammar: false)
                    mode = .punctuationOnly
                case "apple-grammar":
                    formatter = FoundationModelFormatter(preferences: preferences, fixesGrammar: true)
                    mode = .grammar
                case "s1":
                    formatter = S1MiniFormatter(preferences: preferences)
                    mode = .punctuationOnly
                case "chain":
                    // The historical S1-then-Apple path, kept so the two-pass score is still
                    // measurable. A real hold with grammar on now uses Apple alone. Judged
                    // as `.grammar`, because the second pass is allowed to change words.
                    formatter = ChainedFormatter(
                        first: S1MiniFormatter(preferences: preferences),
                        second: FoundationModelFormatter(
                            preferences: preferences,
                            fixesGrammar: true,
                            fallback: KeepAsIsFormatter()
                        )
                    )
                    mode = .grammar
                case "app-llm", "qwen":
                    formatter = AppLLMCleanupFormatter(preferences: preferences, fixesGrammar: true)
                    mode = .grammar
                case "minicpm":
                    // The experiment wiring, not the file: MiniCPM first, Apple as
                    // its fallback, over the same corpus as every other engine. On a
                    // Mac without the file Apple answers the leg — noted, not failed.
                    if !MiniCPMModels.isDownloaded {
                        writeSelfTest("  MiniCPM5-2B file absent — Apple answers this leg")
                        formatter = FoundationModelFormatter(
                            preferences: preferences, fixesGrammar: true
                        )
                    } else {
                        // The formatter only answers on resident weights (a dictation
                        // never waits for a load), so the leg loads them first — or every
                        // case would measure Apple and call it MiniCPM.
                        let loaded = await MiniCPMModels.preload()
                        writeSelfTest("  MiniCPM5-2B resident before the leg: \(loaded)")
                        formatter = MiniCPMCleanupFormatter(
                            preferences: preferences, fixesGrammar: true
                        )
                    }
                    mode = .grammar
                default:
                    formatter = nil
                    mode = .punctuationOnly
                }
                guard let formatter else {
                    writeSelfTest("CLEANUP_FAILED: unknown engine \(name)")
                    continue
                }

                writeSelfTest("")
                writeSelfTest("=== \(name) ===")
                var timings: [Double] = []
                var rejections = 0
                for testCase in CleanupEvalCases.all {
                    let began = Date()
                    let output = await formatter.format(testCase.input)
                    let seconds = Date().timeIntervalSince(began)
                    timings.append(seconds)

                    // Graded, not just printed. The text asserted against is what the app
                    // would inject — the engine's answer with the router's deterministic
                    // structure stage around it — so a case fails only where the shipped
                    // dictation would have been wrong.
                    let shipped = CleanupEvalCases.shippedText(
                        input: testCase.input,
                        modelAnswer: output
                    )
                    assertionFailures += CleanupEvalCases.failures(
                        for: testCase,
                        shipped: shipped,
                        fixesGrammar: mode == .grammar
                    ).map { "\(name): \($0)" }

                    // The formatters fall back internally, so a rejected model answer looks
                    // from out here exactly like a model that decided to change nothing.
                    // Asking the model again *without* the guard is the only way to tell
                    // those two apart, and the difference is the whole argument for or
                    // against a prompt — so the harness pays for a second call that
                    // production never makes.
                    let raw = await Self.rawCleanup(
                        name,
                        testCase.input,
                        preferences: preferences
                    )
                    var verdict = "ok"
                    if let raw {
                        if let reason = CleanupGuard.rejection(
                            original: testCase.input,
                            cleaned: raw,
                            mode: mode
                        ) {
                            verdict = "REJECTED \(reason)"
                            rejections += 1
                        } else if raw != output {
                            verdict = "drifted"
                        }
                    }

                    writeSelfTest("""
                        \(testCase.id)\t\(String(format: "%.3f", seconds))s\t\(verdict)
                          want: \(testCase.expectation)
                          in  : \(testCase.input)
                          out : \(Self.oneLine(output))
                        """)
                    if let raw, raw != output {
                        writeSelfTest("  raw : \(Self.oneLine(raw))")
                    }
                    // What the app would type, once the deterministic structure stage has
                    // run. This is the line the assertions grade, so it is the line to read.
                    if shipped != output {
                        writeSelfTest("  ship: \(Self.oneLine(shipped))")
                    }
                }
                if rejections > 0 {
                    writeSelfTest("  \(rejections) of \(CleanupEvalCases.all.count) model answers "
                                  + "were rejected and replaced by rule-based output.")
                }

                let sorted = timings.sorted()
                let cold = timings.first ?? 0
                let warm = Array(timings.dropFirst()).sorted()
                let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
                let warmMedian = warm.isEmpty ? 0 : warm[warm.count / 2]
                let warmMax = warm.max() ?? 0
                writeSelfTest("""
                    CLEANUP_SUMMARY \(name): n=\(timings.count) \
                    cold=\(String(format: "%.3f", cold))s \
                    median=\(String(format: "%.3f", median))s \
                    warm-median=\(String(format: "%.3f", warmMedian))s \
                    warm-max=\(String(format: "%.3f", warmMax))s
                    """)
            }

            // The layout leg: marker-free edge cases through the real planner.
            // Speed is the plan's own seconds per case, quality is content survival,
            // format is structure found vs invented — graded by `planFailures` below,
            // so one flag reports all three. Not part of `all`: the formatter legs
            // already size that budget, and this one spends a model call per case.
            // Run it with `--selftest-cleanup plan`.
            if requested.contains("plan") {
                writeSelfTest("")
                // Diagnostic only: same corpus/validation through the existing local
                // planner, with a private runtime. Never change a saved role or file.
                let planModel = SelfTest.value(after: "--plan-model") ?? "apple"
                let planner: any StructurePlanning
                let localRuntime: NotesModelRuntime?
                switch planModel {
                case "apple":
                    writeSelfTest("=== plan (live Apple layout pass) ===")
                    guard FoundationModelFormatter.isAvailable else {
                        writeSelfTest("CLEANUP_PLAN_ABSENT: "
                            + (FoundationModelFormatter.unavailableReason ?? "Apple Intelligence unavailable"))
                        SelfTest.requestTermination()
                        return
                    }
                    planner = AppleStructurePlanner()
                    localRuntime = nil
                case "minicpm":
                    writeSelfTest("=== plan (isolated MiniCPM layout pass) ===")
                    guard MiniCPMModels.isDownloaded else {
                        writeSelfTest("CLEANUP_PLAN_ABSENT: MiniCPM file unavailable")
                        SelfTest.requestTermination()
                        return
                    }
                    let runtime = NotesModelRuntime(spec: MiniCPMModels.spec,
                                                    gpuLayers: NotesModelRuntime.allGPULayers)
                    localRuntime = runtime
                    planner = LLMStructurePlanner(provider: LlamaLLMProvider(
                        modelName: MiniCPMModels.spec.displayName, runtime: runtime))
                default:
                    writeSelfTest("CLEANUP_PLAN_FAILED: unknown diagnostic model")
                    SelfTest.requestTermination()
                    return
                }
                var planTimings: [Double] = []
                if CommandLine.arguments.contains("--plan-prepare"), let localRuntime {
                    // A bounded planner warmup can return before uncancellable native
                    // loading finishes. Explicitly separate cold preparation from the
                    // graded warm cases; this never changes production deadlines.
                    let began = Date()
                    do {
                        try await localRuntime.prepare()
                        writeSelfTest("CLEANUP_PLAN_COLD_PREPARE: "
                            + String(format: "%.3fs", Date().timeIntervalSince(began)))
                    } catch {
                        writeSelfTest("CLEANUP_PLAN_PREPARE_FAILED: \(error.localizedDescription)")
                        _ = await localRuntime.finishTermination()
                        SelfTest.requestTermination()
                        return
                    }
                }
                // One ungraded call first: the first plan in a process pays the model's
                // cold start (P1 timed out at the 3.5 s floor twice), while a real
                // dictation finds a session staged at key-down. Grading from cold would
                // measure the warm-up, not the layout judgment.
                let warmBegan = Date()
                _ = await planner.plan(
                    for: ["The build is green.", "We will ship it on Friday.",
                          "Thanks to everyone who helped."],
                    deadline: nil
                )
                writeSelfTest(
                    "  warmup: \(String(format: "%.3f", Date().timeIntervalSince(warmBegan)))s "
                        + "(ungraded cold start)"
                )
                for testCase in CleanupEvalCases.planCases {
                    // The sentences the planner is handed in production are the rules
                    // pass's output; the leg hands it the input split directly, so this
                    // grades the layout judgment rather than the cleanup beside it.
                    let sentences = SpokenStructure.sentenceSplit(testCase.input)
                    let began = Date()
                    let outcome = await planner.plan(for: sentences, deadline: nil)
                    let seconds = Date().timeIntervalSince(began)
                    planTimings.append(seconds)
                    let plan = outcome.plan
                    if CommandLine.arguments.contains("--plan-details"), let plan,
                       let data = try? JSONEncoder().encode(plan),
                       let json = String(data: data, encoding: .utf8) {
                        writeSelfTest("  plan: " + json)
                    }
                    let laidOut = plan.flatMap {
                        $0.rendered(sentences: sentences, target: CleanupEvalCases.target)
                    }
                    // Production fallback: a plan that is rejected or turned down
                    // renders nothing, and the router falls back to the rules layout —
                    // prose here, since no plan case carries a marker the rules render.
                    let rendered = laidOut?.text ?? sentences.joined(separator: " ")
                    let fate: String
                    if let laidOut {
                        let applied = laidOut.applied.map(\.rawValue).joined(separator: ",")
                        fate = applied.isEmpty ? "prose" : "accepted (\(applied))"
                    } else {
                        let why = plan?.rejection(sentenceCount: sentences.count)
                            ?? plan?.corroborationFailure(sentences: sentences)
                            ?? outcome.rejection
                            ?? "rendered nothing"
                        fate = "turned down (\(why))"
                    }
                    assertionFailures += CleanupEvalCases.planFailures(
                        for: testCase, rendered: rendered
                    ).map { "plan: \($0)" }
                    writeSelfTest("""
                        \(testCase.id)\t\(String(format: "%.3f", seconds))s\t\(fate)
                          want: \(testCase.expectation)
                          in  : \(testCase.input)
                          ship: \(Self.oneLine(rendered))
                        """)
                }
                let sorted = planTimings.sorted()
                let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
                writeSelfTest("""
                    CLEANUP_PLAN_SUMMARY: n=\(planTimings.count) \
                    median=\(String(format: "%.3f", median))s \
                    max=\(String(format: "%.3f", planTimings.max() ?? 0))s
                    """)
                if let localRuntime {
                    // Caller return/cancellation does not prove native completion.
                    // Join the private native owner before global backend teardown.
                    guard await localRuntime.finishTermination() else {
                        writeSelfTest("CLEANUP_PLAN_FAILED: native owner did not finish")
                        SelfTest.requestTermination()
                        return
                    }
                    writeSelfTest("CLEANUP_PLAN_NATIVE_JOINED")
                }
            }

            // The head-to-head leg: the same corpus through every GGUF on this Mac.
            // One corpus, one formatter shape, one grading rule — the only thing that
            // changes between rows is the weights. Not part of `all`: four model loads
            // and four corpus passes is its own evening. Run it with
            // `--selftest-cleanup app-llm-compare`.
            if requested.contains("app-llm-compare") {
                writeSelfTest("")
                writeSelfTest("=== app-llm-compare (one corpus, every GGUF on this Mac) ===")
                do {
                    let ran = try await runModelCompareLeg(preferences: preferences)
                    guard ran else { return }
                } catch {
                    writeSelfTest("CLEANUP_MODEL_COMPARE_FAILED: \(error.localizedDescription)")
                    SelfTest.requestTermination()
                    return
                }
            }
            guard assertionFailures.isEmpty else {
                writeSelfTest("")
                for failure in assertionFailures { writeSelfTest("  \(failure)") }
                writeSelfTest("CLEANUP_FAILED: \(assertionFailures.count) assertion(s)")
                SelfTest.requestTermination()
                return
            }
            writeSelfTest("CLEANUP_OK")
            SelfTest.requestTermination()
        }
    }

    /// One GGUF the head-to-head leg looks for in the Models folder.
    struct ModelCompareCandidate {
        let displayName: String
        /// Exact file when this Mac has pinned it; scanned by substring when nil,
        /// because MiniCPM's file name is pinned nowhere.
        let fileName: String?
        let scanSubstring: String?
    }

    static let modelCompareCandidates: [ModelCompareCandidate] = [
        .init(displayName: "MiniCPM5-2B", fileName: nil, scanSubstring: "minicpm"),
        .init(
            displayName: "Qwen3-4B-Instruct-2507",
            fileName: "unsloth--Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
            scanSubstring: nil
        ),
        .init(
            displayName: "Qwen3.5-4B",
            fileName: "unsloth--Qwen3.5-4B-Q4_K_M.gguf",
            scanSubstring: nil
        ),
        .init(
            displayName: "Gemma 4 E4B",
            fileName: "gemma-4-E4B-it-Q4_K_M.gguf",
            scanSubstring: nil
        ),
    ]

    /// The same corpus through every GGUF file in the Models folder, one model
    /// resident at a time. Returns false when there was nothing to run.
    ///
    /// A benchmark, not a gate: per-model assertion counts are reported, never
    /// failed on — the table is the product. What fails the run is harness
    /// trouble (thrown out), and what skips it is an empty folder (`ABSENT`,
    /// never a green for work that never happened).
    ///
    /// Deliberately one production-faithful pass per case, not two: the
    /// `app-llm` leg pays for a second unguarded call per fixture to tell a
    /// rejection from a shrug, and four models cannot afford that doubling.
    /// Guarded shipped output is what a dictation would have typed, so it is
    /// what is graded here.
    ///
    /// The runtime is shared and real, so each row swaps it with the same
    /// awaited `select` a person's own model change uses — one resident at a
    /// time, which is what keeps four multi-gigabyte files inside a 16 GB Mac —
    /// and hands it back afterwards. Nothing here touches the saved selection:
    /// `select` moves the runtime, never the Models tab's answer.
    @MainActor
    func runModelCompareLeg(preferences: CleanupPreferences) async throws -> Bool {
        struct Row {
            let name: String
            let bytes: Int64
            let failures: [String]
            let timings: [Double]
        }
        let modelsDir = NotesModels.spec.fileURL.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(
            at: modelsDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: .skipsHiddenFiles
        )
        func url(for candidate: ModelCompareCandidate) -> URL? {
            if let fileName = candidate.fileName {
                let url = modelsDir.appendingPathComponent(fileName)
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            guard let substring = candidate.scanSubstring else { return nil }
            return files.first {
                $0.pathExtension.lowercased() == "gguf"
                    && $0.deletingPathExtension().lastPathComponent
                        .lowercased().contains(substring)
            }
        }

        // The library row when this Mac has one (bytes, display name), else the
        // file itself. Either way the runtime only ever reads the file URL —
        // `spec(for:)` is `Models/` plus the file name by construction.
        let library = InstalledModelLibrary.shared.models
        var resolved: [(candidate: ModelCompareCandidate, model: InstalledLocalModel)] = []
        var skipped: [String] = []
        // `--compare-only <display name,…>`: Scripts/model-bench.sh runs one candidate per
        // process so a sampled peak memory belongs to one model. Absent → every candidate.
        let only = SelfTest.value(after: "--compare-only").map {
            Set($0.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        }
        for candidate in Self.modelCompareCandidates
        where only?.contains(candidate.displayName.lowercased()) ?? true {
            guard let url = url(for: candidate) else {
                writeSelfTest("MODEL_COMPARE \(candidate.displayName): absent (no file)")
                skipped.append("\(candidate.displayName) (absent)")
                continue
            }
            if let row = library.first(
                where: { $0.fileURL.lastPathComponent == url.lastPathComponent }
            ) {
                resolved.append((candidate, row))
            } else {
                let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))
                    .flatMap(\.fileSize).map(Int64.init) ?? 0
                resolved.append((candidate, InstalledLocalModel(
                    id: "selftest/" + url.lastPathComponent,
                    displayName: candidate.displayName,
                    fileURL: url,
                    parameterBillions: nil,
                    quantization: nil,
                    bytes: bytes,
                    isBuiltIn: false
                )))
            }
        }
        guard !resolved.isEmpty else {
            writeSelfTest("CLEANUP_MODEL_COMPARE_ABSENT: no GGUF in the Models folder")
            SelfTest.requestTermination()
            return false
        }

        let initial = await NotesModelRuntime.shared.activeSpec()
        var rows: [Row] = []
        for (candidate, model) in resolved {
            // Vocabulary-only first: header architecture, tokenizer and
            // truncation all answer in milliseconds, and a file that cannot
            // open is skipped before it ever becomes a full-weight load.
            let probe = await LlamaLoadProbe.probe(model.fileURL)
            guard probe.verdict == .opens else {
                let why = probe.detail.map { "\(probe.verdict.rawValue) (\($0))" }
                    ?? probe.verdict.rawValue
                writeSelfTest("MODEL_COMPARE \(candidate.displayName): unopenable (\(why))")
                skipped.append("\(candidate.displayName) (\(why))")
                continue
            }
            writeSelfTest(
                "--- \(candidate.displayName) (\(SelfTest.byteText(model.bytes)); "
                    + "\(probe.detail ?? probe.verdict.rawValue)) ---"
            )
            await NotesModelRuntime.shared.select(model)
            let formatter = AppLLMCleanupFormatter(
                preferences: preferences, fixesGrammar: true
            )
            var timings: [Double] = []
            var failures: [String] = []
            for testCase in CleanupEvalCases.all {
                let began = Date()
                let output = await formatter.format(testCase.input)
                let seconds = Date().timeIntervalSince(began)
                timings.append(seconds)
                let shipped = CleanupEvalCases.shippedText(
                    input: testCase.input, modelAnswer: output
                )
                let caseFailures = CleanupEvalCases.failures(
                    for: testCase, shipped: shipped, fixesGrammar: true
                )
                failures += caseFailures.map { "\(candidate.displayName): \($0)" }
                writeSelfTest(
                    "\(testCase.id)\t\(String(format: "%.3f", seconds))s\t"
                        + (caseFailures.isEmpty ? "ok" : "FAIL \(caseFailures.count)")
                )
            }
            let sorted = timings.sorted()
            let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            writeSelfTest(
                "MODEL_COMPARE \(candidate.displayName): assertions "
                    + "\(failures.count)/\(CleanupEvalCases.all.count) "
                    + "median=\(String(format: "%.3f", median))s "
                    + "max=\(String(format: "%.3f", timings.max() ?? 0))s"
            )
            for failure in failures { writeSelfTest("  \(failure)") }
            rows.append(Row(
                name: candidate.displayName, bytes: model.bytes,
                failures: failures, timings: timings
            ))
        }

        // Back to what the runtime held. Under the harness that is always the
        // built-in default — the saved selection is never adopted mid-self-test —
        // and anything else means another leg in this process moved it, which the
        // file match still returns to the right place.
        if let back = resolved.first(where: { $0.model.fileURL == initial.fileURL }) {
            await NotesModelRuntime.shared.select(back.model)
        } else {
            await NotesModelRuntime.shared.select(nil)
        }

        writeSelfTest("")
        for row in rows {
            let sorted = row.timings.sorted()
            let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
            let medianText = String(format: "%.3f", median)
            let maxText = String(format: "%.3f", row.timings.max() ?? 0)
            let line = "MODEL_COMPARE \(row.name): \(SelfTest.byteText(row.bytes)), "
                + "assertions \(row.failures.count)/\(CleanupEvalCases.all.count), "
                + "median=\(medianText)s max=\(maxText)s"
            writeSelfTest(line)
        }
        if !skipped.isEmpty {
            writeSelfTest("MODEL_COMPARE skipped: \(skipped.joined(separator: ", "))")
        }
        let medianOf: (Row) -> Double = {
            let sorted = $0.timings.sorted()
            return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        }
        if let best = rows.min(by: { $0.failures.count < $1.failures.count }),
           let fastest = rows.min(by: { medianOf($0) < medianOf($1) }) {
            writeSelfTest(
                "CLEANUP_MODEL_COMPARE_SUMMARY: models=\(rows.count) "
                    + "best-quality=\(best.name) (\(best.failures.count) assertions) "
                    + "fastest=\(fastest.name) (\(String(format: "%.3f", medianOf(fastest)))s median)"
            )
        }
        writeSelfTest("CLEANUP_MODEL_COMPARE_OK")
        return true
    }

    /// The model's answer with no guard in front of it. nil for engines that have no
    /// separable model step. Harness only.
    static func rawCleanup(
        _ engine: String,
        _ text: String,
        preferences: CleanupPreferences
    ) async -> String? {
        switch engine {
        case "apple":
            return try? await FoundationModelFormatter.clean(
                text, preferences: preferences, fixesGrammar: false
            )
        case "apple-grammar":
            return try? await FoundationModelFormatter.clean(
                text, preferences: preferences, fixesGrammar: true
            )
        case "app-llm", "qwen":
            return try? await AppLLMCleanupFormatter.generate(
                text, preferences: preferences, fixesGrammar: true
            )
        case "minicpm":
            // The unguarded MiniCPM answer, pinned to the file: without this case
            // a rejected answer is indistinguishable from a perfect one, and the
            // number means nothing (the 28/28 rule).
            guard MiniCPMModels.isDownloaded else { return nil }
            await MiniCPMModels.selectPinned()
            return try? await AppLLMCleanupFormatter.generate(
                text, preferences: preferences, fixesGrammar: true
            )
        case "chain":
            // The punctuation stage runs guarded, exactly as it does in production — it is
            // not the stage under test. Only the grammar stage is taken raw, so a rejection
            // there is visible instead of being absorbed by `KeepAsIsFormatter` and reported
            // as a pass. Without this case the chain scored 28/28, which was not a result.
            let punctuated = await S1MiniFormatter(preferences: preferences).format(text)
            return try? await FoundationModelFormatter.clean(
                punctuated, preferences: preferences, fixesGrammar: true
            )
        default:
            return nil
        }
    }

    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " \u{21B5} ")
    }

    /// Listens to the Mac's own output for three seconds and reports what it heard.
    ///
    /// The first run of this is what triggers the system-audio TCC prompt, which is the
    /// point: it makes the grant answerable from a terminal instead of only by starting a
    /// real meeting. Play something before running it — silence is a valid, useless result.
    func runSystemAudioSelfTest() {
        Task { @MainActor in
            let capture = SystemAudioCapture()
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: ChunkedTranscriber.sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                writeSelfTest("SYSTEM_AUDIO_FAILED: no capture format")
                SelfTest.requestTermination()
                return
            }

            let meter = SelfTestMeter()
            do {
                try await capture.start(
                    outputFormat: format,
                    onBuffer: { chunk in meter.add(AudioConversion.samples(of: chunk.buffer)) },
                    onLevel: { _ in }
                )
            } catch {
                writeSelfTest("SYSTEM_AUDIO_FAILED: \(error.localizedDescription)")
                SelfTest.requestTermination()
                return
            }

            let tapFormat = capture.currentTapFormat
            let framesAtStart = meter.summary().frames
            let began = ProcessInfo.processInfo.systemUptime
            try? await Task.sleep(for: .seconds(3))
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            let (frames, rms, peak) = meter.summary()
            let shape = capture.frameShapeSnapshot()
            capture.stop()

            let delivered = frames - framesAtStart
            let expected = AudioFrameLayout.expectedFrames(
                elapsedSeconds: elapsed, sampleRate: format.sampleRate)
            let cadence = AudioFrameLayout.cadence(
                deliveredFrames: delivered, expectedFrames: expected, elapsedSeconds: elapsed)
            let description = tapFormat.map {
                "\($0.sampleRate)Hz \($0.channelCount)ch"
            } ?? "unknown"
            let measurements = """
                tap \(description) → \(Int(format.sampleRate))Hz mono, \
                \(delivered)/\(expected) frames, cadence \(cadence.rawValue), \
                \(shape.inputSamples) input frames across \(shape.bufferCount) buffers, \
                rms \(String(format: "%.5f", rms)), \
                peak \(String(format: "%.5f", peak))
                """
            // Digital silence is reported as its own result, never as success: a tap the
            // user hasn't granted behaves exactly like this — every call succeeds, the
            // IOProc runs, and every sample is zero.
            if peak == 0 {
                // Frames *and* silence separates the two causes this used to report as one.
                // A tap with no grant still runs: the aggregate device is built, the IOProc
                // fires on schedule, and every sample it hands over is zero. So frames
                // arriving with nothing in them is the permission signature; no frames at
                // all is a machine that genuinely wasn't playing anything.
                let cause = frames > 0
                    ? "frames arrived but every sample is zero, which is what a tap without "
                        + "the grant does. Before changing any setting, check how this was "
                        + "launched: TCC grants the *responsible* process, and a binary run "
                        + "straight from a shell is the shell's responsibility, not "
                        + "Next Notes's. Re-run it through LaunchServices — "
                        + "open -n -a NextNotes --args --selftest-systemaudio --selftest-out "
                        + "/tmp/out.txt — and only if that is silent too, allow Next Notes "
                        + "under Privacy & Security ▸ Screen & System Audio Recording"
                    : "no frames arrived at all, so nothing was playing"
                writeSelfTest("SYSTEM_AUDIO_SILENT: \(measurements) — \(cause).")
            } else if cadence == .aligned {
                writeSelfTest("SYSTEM_AUDIO_OK: \(measurements)")
            } else {
                SelfTest.failed = true
                writeSelfTest("SYSTEM_AUDIO_FAILED: \(measurements)")
            }
            SelfTest.requestTermination()
        }
    }

    /// Reads every enabled calendar once and prints what the scheduler would do with it.
    ///
    /// Two halves, because they fail for different reasons: the providers half needs an
    /// account and a TCC grant, and the decision half needs neither — it runs the real
    /// `shouldAutoRecord` over invented events, so a change that quietly starts recording
    /// declined invitations or all-day blocks is caught without a calendar at all.
    /// Pair it with `--fake-calendar` to see the invented meeting come through the service.
    func runCalendarSelfTest() {
        Task { @MainActor in
            if GoogleCalendarErrorSelfTest.isRequested {
                let failures = await GoogleCalendarErrorSelfTest.run()
                for failure in failures { writeSelfTest("CALENDAR_GOOGLE_WRONG: \(failure)") }
                writeSelfTest(failures.isEmpty
                    ? "CALENDAR_OK: isolated Google error consumers behave"
                    : "CALENDAR_FAILED: \(failures.count) isolated Google error problem(s)")
                // A printed failure has to fail the process: an exit code of
                // zero over a red line is the one thing a self-test must not do.
                SelfTest.failed = !failures.isEmpty
                SelfTest.requestTermination()
                return
            }
            let service = CalendarService.shared
            await service.refresh()

            for id in CalendarProviderID.calendars {
                let state = service.providerStates[id] ?? .needsAuthorization
                let detail = state.detail.map { " — \($0)" } ?? ""
                writeSelfTest("  \(id.rawValue): \(state.displayName)\(detail)")
            }
            for event in service.upcoming.prefix(20) {
                let record = MeetingScheduler.shared.willAutoRecord(event) ? "record" : "skip"
                writeSelfTest("""
                      \(event.start.formatted(date: .abbreviated, time: .shortened)) \
                    \(event.title) [\(event.providerID.rawValue)] \
                    \(event.attendees.count) attendee(s)\
                    \(event.conferenceURL == nil ? "" : " video") → \(record)
                    """)
            }

            let decisionFailures = Self.autoRecordDecisionFailures()
            let nextFailures = Self.nextEventSelectionFailures()
            let callFailures = Self.calendarCallFailures()
            for failure in decisionFailures { writeSelfTest("  DECISION_WRONG: \(failure)") }
            for failure in nextFailures { writeSelfTest("  NEXT_WRONG: \(failure)") }
            for failure in callFailures { writeSelfTest("  CALENDAR_CALL_WRONG: \(failure)") }

            let failures = decisionFailures + nextFailures + callFailures
            if failures.isEmpty {
                writeSelfTest("""
                    CALENDAR_OK: \(service.upcoming.count) upcoming event(s), \
                    decision rules behave
                    """)
            } else {
                writeSelfTest("CALENDAR_FAILED: \(failures.count) decision rule(s) wrong")
            }
            SelfTest.failed = !failures.isEmpty
            SelfTest.requestTermination()
        }
    }

    /// The auto-record rules, stated as cases. Returns the ones that came out wrong.
    static func autoRecordDecisionFailures() -> [String] {
        func event(
            attendees: [String] = [],
            conference: Bool = false,
            allDay: Bool = false,
            accepted: Bool = true
        ) -> MeetingEvent {
            MeetingEvent(
                id: UUID().uuidString,
                providerID: .fake,
                title: "Case",
                start: Date(),
                end: Date().addingTimeInterval(1800),
                attendees: attendees,
                isOrganizerOrSelfAccepted: accepted,
                conferenceURL: conference ? URL(string: "https://meet.google.com/x") : nil,
                calendarName: "Test",
                isAllDay: allDay
            )
        }

        let cases: [(String, Bool, MeetingEvent, Bool, Bool?)] = [
            ("a call with a video link records", true, event(conference: true), true, nil),
            ("a meeting with another person records", true, event(attendees: ["Sam"]), true, nil),
            ("a solo block does not", false, event(), true, nil),
            ("an all-day block does not", false, event(attendees: ["Sam"], allDay: true), true, nil),
            ("a declined invitation does not", false, event(conference: true, accepted: false), true, nil),
            ("the global switch off stops it", false, event(conference: true), false, nil),
            ("an explicit yes beats the global switch", true, event(), false, true),
            ("an explicit no beats the heuristic", false, event(conference: true), true, false),
            ("an explicit yes never overrides all-day", false, event(allDay: true), true, true),
            ("an explicit yes never overrides a decline", false, event(accepted: false), true, true),
        ]

        return cases.compactMap { name, expected, event, global, override in
            let actual = MeetingScheduler.shouldAutoRecord(
                event,
                globallyEnabled: global,
                override: override
            )
            return actual == expected ? nil : name
        }
    }

    /// What the menu bar calls "next": the soonest timed meeting that has not ended.
    ///
    /// Kept next to the auto-record cases so a filter that starts treating all-day
    /// blocks or already-finished meetings as current is caught without a calendar.
    static func nextEventSelectionFailures() -> [String] {
        let now = Date()
        func event(
            title: String,
            startOffset: TimeInterval,
            duration: TimeInterval,
            allDay: Bool = false
        ) -> MeetingEvent {
            MeetingEvent(
                id: title,
                providerID: .fake,
                title: title,
                start: now.addingTimeInterval(startOffset),
                end: now.addingTimeInterval(startOffset + duration),
                attendees: [],
                isOrganizerOrSelfAccepted: true,
                conferenceURL: nil,
                calendarName: "Test",
                isAllDay: allDay
            )
        }

        let ended = event(title: "Ended", startOffset: -3600, duration: 1800)
        let current = event(title: "Current", startOffset: -600, duration: 1800)
        let future = event(title: "Future", startOffset: 3600, duration: 1800)
        let allDay = event(title: "All day", startOffset: 0, duration: 86400, allDay: true)

        let cases: [(String, MeetingEvent?, [MeetingEvent])] = [
            ("empty list is nothing", nil, []),
            ("ended and all-day are skipped", nil, [ended, allDay]),
            ("an in-progress meeting is next", current, [ended, current, future]),
            ("all-day is skipped in favour of a timed meeting", future, [allDay, future]),
        ]

        return cases.compactMap { name, expected, events in
            let actual = CalendarService.nextEvent(in: events, now: now)
            return actual == expected ? nil : name
        }
    }

    /// What a call that has just settled does about the calendar, and what ends a
    /// recording afterwards (M-11).
    ///
    /// Four pure rules with no clock, no calendar and no microphone behind them, which is
    /// the only way a self-test can reach them: a call six minutes before a meeting is the
    /// thing this rule exists for, and there is no way to arrange one from a terminal.
    /// Every case states the instant it is about, because each of these decisions is about
    /// a distance from an end time and a wrong answer is one second from a right one.
    static func calendarCallFailures() -> [String] {
        let now = Date()
        func event(
            id: String = "auto",
            startOffset: TimeInterval,
            duration: TimeInterval = 1800,
            allDay: Bool = false
        ) -> MeetingEvent {
            MeetingEvent(
                id: id,
                providerID: .fake,
                title: "Auto meeting",
                start: now.addingTimeInterval(startOffset),
                end: now.addingTimeInterval(startOffset + duration),
                attendees: ["Sam"],
                isOrganizerOrSelfAccepted: true,
                conferenceURL: nil,
                calendarName: "Test",
                isAllDay: allDay
            )
        }
        func candidate(_ event: MeetingEvent, auto: Bool = true) -> CallPolicy.CalendarCandidate {
            CallPolicy.CalendarCandidate(event: event, isAutoRecord: auto)
        }

        // A call six minutes before a meeting is the whole use case; twelve is not a call
        // for this meeting, and an all-day block is not a meeting at all. Every offset here
        // is measured from now to the event's *start*, so a positive number is a call
        // before the meeting and a negative one is a meeting already under way.
        let matchCases: [(String, CallPolicy.CalendarMatch, [CallPolicy.CalendarCandidate])] = [
            ("joining six minutes early starts the event",
             .startCalendar(eventID: "auto"),
             [candidate(event(startOffset: 360))]),
            ("twelve minutes early is outside the correlation window",
             .none,
             [candidate(event(startOffset: 720))]),
            ("a meeting already under way is that meeting",
             .startCalendar(eventID: "auto"),
             [candidate(event(startOffset: -600))]),
            ("a meeting that ended five minutes ago still covers a call",
             .startCalendar(eventID: "auto"),
             [candidate(event(startOffset: -3000, duration: 2700))]),
            ("an event that is not agreed to is asked about, not started",
             .askCalendar(eventID: "manual"),
             [candidate(event(id: "manual", startOffset: 360), auto: false)]),
            ("an all-day block is never the meeting",
             .none,
             [candidate(event(startOffset: 0, duration: 86_400, allDay: true))]),
            ("with no events near, it is an ad-hoc call",
             .none,
             [candidate(event(startOffset: 3600))]),
            ("the nearest of two overlapping events wins",
             .startCalendar(eventID: "near"),
             [candidate(event(id: "far", startOffset: 540)),
              candidate(event(id: "near", startOffset: 120))]),
        ]

        var failures = matchCases.compactMap { name, expected, candidates in
            CallPolicy.calendarMatch(at: now, candidates: candidates) == expected ? nil : name
        }

        // The end time the overrun rule reads. Every case states its own instant as an
        // offset from it, because each of these decisions is a distance from an end time
        // and a wrong answer is one second away from a right one.
        let end = now.addingTimeInterval(3600)
        let overrunCases: [
            (String, CallPolicy.OverrunDecision, TimeInterval?, TimeInterval, TimeInterval?)
        ] = [
            // (name, expected, offset from the end, seconds since the last word, since the call went)
            ("well inside the end keeps recording", .keep, -600, 5, nil),
            ("five minutes past the end, mid-sentence, keeps recording", .keep, 300, 30, nil),
            ("five minutes past the end in a quiet room stops", .stop(.quiet), 300, 180, nil),
            ("five minutes past the end after a hang-up stops", .stop(.callEnded), 300, 30, 61),
            ("an hour past the end stops whatever is happening", .stop(.ceiling), 3600, 5, nil),
            ("just under the hour, talking, stays on", .keep, 3500, 5, nil),
            ("a detected call has no schedule to overrun", .keep, nil, 7200, nil),
        ]

        failures += overrunCases.compactMap { name, expected, offset, speechAgo, callEndedAgo in
            let at = offset.map { end.addingTimeInterval($0) } ?? now
            let decision = CallPolicy.overrunDecision(
                now: at,
                end: offset == nil ? nil : end,
                lastSpeechAt: at.addingTimeInterval(-speechAgo),
                coveringCallEndedAt: callEndedAgo.map { at.addingTimeInterval(-$0) }
            )
            return decision == expected ? nil : name
        }

        // The hang-up grace, read against one fixed instant. `endedAgo` is how long ago
        // the call that covered this meeting went.
        let hangUpCases: [
            (String, Bool, String?, String?, TimeInterval, String?)
        ] = [
            (name: "a minute after the hang-up the meeting stops",
             expected: true, covering: "call-1", ended: "call-1", endedAgo: 61, live: nil),
            ("inside the grace it is still recording",
             false, "call-1", "call-1", 30, nil),
            ("the same call coming back cancels the stop",
             false, "call-1", "call-1", 61, "call-1"),
            ("a meeting with no call is not a hang-up",
             false, nil, "call-1", 600, nil),
            ("another call's hang-up says nothing about this one",
             false, "call-1", "call-2", 600, nil),
            ("a meeting whose call never ended is not a hang-up",
             false, "call-1", nil, 600, "call-1"),
        ]

        failures += hangUpCases.compactMap { name, expected, covering, ended, endedAgo, live in
            let stop = CallPolicy.shouldStopAfterHangUp(
                coveringCallID: covering,
                endedCallID: ended,
                endedAt: now.addingTimeInterval(-endedAgo),
                liveCallID: live,
                now: now
            )
            return stop == expected ? nil : name
        }

        // The failure row a meeting that is *being recorded* must never get.
        let armed = Meeting(
            title: "Quarterly",
            start: now,
            end: now.addingTimeInterval(1800),
            calendarEventID: "quarterly",
            providerID: CalendarProviderID.fake.rawValue,
            status: .armed
        )
        var recording = armed
        recording.status = .recording
        let other = Meeting(
            title: "Something else",
            start: now,
            calendarEventID: "other",
            providerID: CalendarProviderID.fake.rawValue
        )
        let missedCases: [(String, MeetingScheduler.MissedReason?, Meeting?)] = [
            ("the running session is the meeting's own recording", nil, recording),
            ("a different recording is a real conflict", .anotherMeetingWasRecording, other),
            ("nothing running means the app was not there", .appWasNotRunning, nil),
        ]
        failures += missedCases.compactMap { name, expected, running in
            MeetingScheduler.missedReason(running: running, meeting: armed) == expected ? nil : name
        }

        return failures
    }

    /// Runs a WAV file through the meeting transcriber and prints the segments as JSON.
    ///
    /// The audio is fed a second at a time rather than in one call, so the windowing and
    /// silence detection are exercised exactly as they are during a live meeting.
    func runTranscribeSelfTest(path: String) {
        Task { @MainActor in
            do {
                let run = try await Self.transcribeFile(at: path)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                if let data = try? encoder.encode(run.segments),
                   let json = String(data: data, encoding: .utf8) {
                    writeSelfTest(json)
                }
                writeSelfTest("""
                    TRANSCRIBE_OK: \(run.segments.count) segment(s), \
                    \(String(format: "%.1f", run.audioSeconds))s audio in \
                    \(String(format: "%.1f", run.elapsed))s \
                    (\(String(format: "%.1f", run.audioSeconds / max(run.elapsed, 0.0001)))x realtime)
                    """)
            } catch {
                writeSelfTest("TRANSCRIBE_FAILED: \(error.localizedDescription)")
            }
            SelfTest.requestTermination()
        }
    }

    /// Transcribes a WAV the way a live meeting does — a second of audio at a time, through
    /// the same `ChunkedTranscriber` — so the windowing and silence detection are exercised
    /// rather than bypassed. Shared by `--selftest-transcribe` and `--selftest-notes`.
    static func transcribeFile(
        at path: String, realtime: Bool = false, loop: Bool = false,
        transcribe: @escaping ChunkedTranscriber.Transcribe = {
            try await TranscriptionQueue.shared.transcribeWithLaneWait($0)
        }
    ) async throws -> (segments: [TranscriptSegment], audioSeconds: Double, elapsed: TimeInterval) {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let samples = try AudioConversion.monoSamples(
            fromFileAt: url,
            sampleRate: ChunkedTranscriber.sampleRate
        )
        let audioSeconds = Double(samples.count) / ChunkedTranscriber.sampleRate
        guard !loop || (realtime && !samples.isEmpty) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let collector = SelfTestSegments()
        let transcriber = ChunkedTranscriber(source: .system, transcribe: transcribe) { segment in
            await collector.add(segment)
        }

        let began = Date()
        let step = Int(ChunkedTranscriber.sampleRate)
        var index = 0
        var completedSamples = 0
        let clock = ContinuousClock()
        let feedBegan = clock.now
        do {
            while index < samples.count {
                let end = min(index + step, samples.count)
                if realtime {
                    try await clock.sleep(until: feedBegan.advanced(by: .seconds(
                        Double(completedSamples + end) / ChunkedTranscriber.sampleRate)))
                    try Task.checkCancellation()
                }
                await transcriber.append(Array(samples[index..<end]))
                index = end
                if loop && index == samples.count {
                    completedSamples += samples.count
                    index = 0
                }
            }
        } catch {
            await transcriber.flush()
            throw error
        }
        await transcriber.flush()
        return (await collector.all(), audioSeconds, Date().timeIntervalSince(began))
    }

    /// Pure harness prerequisite: actual file conversion and ChunkedTranscriber,
    /// with its existing injected ASR seam. No native model, owner audio or C1 gate claim.
    static func floorFileFeedProblems() async -> [String] {
        guard SelfTest.isRunning else { return ["isolated harness required"] }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "NextNotesFloorFeed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("speech.caf")
            let seconds = 5.25
            let frames = Int(seconds * ChunkedTranscriber.sampleRate)
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: ChunkedTranscriber.sampleRate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channel = buffer.floatChannelData?[0] else { return ["fixture PCM unavailable"] }
            buffer.frameLength = AVAudioFrameCount(frames)
            for index in 0..<frames { channel[index] = index.isMultiple(of: 2) ? 0.1 : -0.1 }
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                try file.write(from: buffer)
            }
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) { if !condition { failures.append(name) } }
            for paced in [false, true] {
                let entered = LockedBox<[Double]>([])
                let began = ContinuousClock.now
                let result = try await transcribeFile(at: url.path, realtime: paced, transcribe: { samples in
                    let elapsed = began.duration(to: .now)
                    let parts = elapsed.components
                    entered.value = entered.value + [Double(parts.seconds) + Double(parts.attoseconds) / 1e18]
                    return (ASRResult(text: "Fixture speech.", confidence: 1,
                        duration: Double(samples.count) / ChunkedTranscriber.sampleRate,
                        processingTime: 0, tokenTimings: nil), 0, 0)
                })
                check("fixture frames changed", abs(result.audioSeconds - seconds) < 0.001)
                check("actual transcriber consumer absent", !entered.value.isEmpty && !result.segments.isEmpty)
                if !paced {
                    check("ordinary unpaced feeder acquired the real-time wait", result.elapsed < seconds - 0.020)
                }
                if paced {
                    check("paced fixture completed ahead of its audio clock", result.elapsed >= seconds - 0.020)
                    check("ASR received the five-second window before its real-time frames",
                          (entered.value.first ?? 0) >= ChunkedTranscriber.WindowConfig.default.maxWindowSeconds - 0.020)
                }
            }
            // Cancel both before the first packet and from the actual ASR entry seam.
            // Awaiting the SAME feeder Task must settle after the transcriber drain joins.
            for (caseIndex, afterWindow) in [false, true, true].enumerated() {
                let looping = caseIndex == 2
                let completed = LockedBox<Int>(0)
                let owner = LockedBox<Task<Void, Error>?>(nil)
                let task: Task<Void, Error> = Task {
                    _ = try await transcribeFile(at: url.path, realtime: true, loop: looping, transcribe: { samples in
                        completed.value += 1
                        if afterWindow && (!looping || completed.value >= 2) { owner.value?.cancel() }
                        return (ASRResult(text: "Fixture speech.", confidence: 1,
                            duration: Double(samples.count) / ChunkedTranscriber.sampleRate,
                            processingTime: 0, tokenTimings: nil), 0, 0)
                    })
                }
                owner.value = task
                if !afterWindow { task.cancel() }
                var cancelled = false
                do { try await task.value }
                catch is CancellationError { cancelled = true }
                catch { failures.append("cancelled feeder changed refusal: " + error.localizedDescription) }
                check("cancelled paced feeder returned success", cancelled)
                check("cancelled feeder did not settle its expected ASR work",
                      afterWindow ? completed.value > 0 : completed.value == 0)
                check("looped feeder never crossed its fixture boundary", !looping || completed.value >= 2)
                owner.value = nil
            }
            do {
                _ = try await transcribeFile(at: url.path, realtime: false, loop: true)
                failures.append("looping unpaced file was admitted")
            } catch is CocoaError { }
            let turn = UUID()
            let fixture = """
                {"v":1,"id":"\(UUID().uuidString)","ts":0,"feature":"agent.typed","pass":"floor","round":0,"provider":"app-llm","modelID":"fixture","locality":"local","completionTokens":256,"countsEstimated":false,"ttftMs":100,"totalMs":10100,"tokensPerSec":25.6,"turnID":"\(turn.uuidString)"}
                """
            let row = try JSONDecoder().decode(UsageRecord.self, from: Data(fixture.utf8))
            check("measured fixed256 usage row rejected", floorUsageProblems(rows: [row], turnIDs: [turn], expectedRuns: 1).isEmpty)
            var short = row
            short.completionTokens = 32
            check("short generation accepted as fixed256", !floorUsageProblems(rows: [short], turnIDs: [turn], expectedRuns: 1).isEmpty)
            var zero = row
            zero.completionTokens = 0
            check("zero tokens accepted", !floorUsageProblems(rows: [zero], turnIDs: [turn], expectedRuns: 1).isEmpty)
            var estimated = row
            estimated.countsEstimated = true
            check("estimated counters accepted", !floorUsageProblems(rows: [estimated], turnIDs: [turn], expectedRuns: 1).isEmpty)
            check("duplicate joined rows accepted", !floorUsageProblems(rows: [row, row], turnIDs: [turn], expectedRuns: 1).isEmpty)
            check("wrong turn row accepted", !floorUsageProblems(rows: [row], turnIDs: [UUID()], expectedRuns: 1).isEmpty)
            let secondTurn = UUID()
            var secondRow = row
            secondRow.id = UUID()
            secondRow.round = 1
            secondRow.turnID = secondTurn
            check("correct per-round turns rejected", floorUsageProblems(rows: [row, secondRow], turnIDs: [turn, secondTurn], expectedRuns: 2).isEmpty)
            var crossedFirst = row
            crossedFirst.turnID = secondTurn
            secondRow.turnID = turn
            check("crossed round/turn identity accepted", !floorUsageProblems(rows: [crossedFirst, secondRow], turnIDs: [turn, secondTurn], expectedRuns: 2).isEmpty)
            // Exact vector retained from fixed-C0.log's rounded native row output.
            // Original report chose the upper middle 52.24; the median is 52.085.
            let observedRates = [52.90, 52.89, 52.24, 45.46, 45.01, 51.93, 53.07, 52.47, 43.80, 43.73]
            check("even native-rate vector reports upper middle instead of median",
                  floorMedian(sorted: observedRates.sorted()).map { abs($0 - 52.085) < 1e-9 } == true)
            check("odd median changed", floorMedian(sorted: [1, 3, 9]) == 3)
            check("empty median manufactured a measurement", floorMedian(sorted: []) == nil)
            // Retained actual C1: ten measured passes, 13 successful native calls,
            // 983725 frames, eight per-pass intersections. The paced series was live.
            check("successful paced ASR series with eight of ten overlaps rejected",
                  floorASRLoadProblems(returned: 13, successful: 13, frames: 983725,
                      overlaps: 8, expectedRuns: 10, feederCancelled: true).isEmpty)
            check("ASR with zero frames qualified", !floorASRLoadProblems(returned: 13,
                successful: 13, frames: 0, overlaps: 8, expectedRuns: 10, feederCancelled: true).isEmpty)
            check("ASR with zero native successes qualified", !floorASRLoadProblems(returned: 0,
                successful: 0, frames: 0, overlaps: 0, expectedRuns: 10, feederCancelled: true).isEmpty)
            check("ASR with no successful native overlap qualified", !floorASRLoadProblems(returned: 13,
                successful: 13, frames: 983725, overlaps: 0, expectedRuns: 10, feederCancelled: true).isEmpty)
            check("failed native ASR qualified", !floorASRLoadProblems(returned: 14,
                successful: 13, frames: 983725, overlaps: 10, expectedRuns: 10, feederCancelled: true).isEmpty)
            check("unexpected successful early feeder exit qualified", !floorASRLoadProblems(returned: 13,
                successful: 13, frames: 983725, overlaps: 10, expectedRuns: 10, feederCancelled: false).isEmpty)
            let selectedArtifact = URL(fileURLWithPath: "/tmp/floor-selected.gguf")
            check("explicit selected artifact rejected", floorArtifactSelected(requested: selectedArtifact,
                active: URL(fileURLWithPath: "/tmp/unused/../floor-selected.gguf")))
            check("saved different artifact displaced explicit floor choice", !floorArtifactSelected(
                requested: selectedArtifact, active: URL(fileURLWithPath: "/tmp/floor-saved-other.gguf")))
            var prefill = row
            prefill.pass = "floor-prefill"
            prefill.promptTokens = 2_000
            prefill.cachedTokens = 0
            prefill.warm = false
            prefill.completionTokens = 1
            check("exact2000 cold native prefill rejected", floorPrefillQualified(row: prefill, turnID: turn))
            var wrongPrefill = prefill
            wrongPrefill.promptTokens = 1_999
            check("raw or short prompt count accepted", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill.promptTokens = 2_001
            check("template or BOS overflow accepted", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.cachedTokens = 1
            check("reused prompt qualified cold", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.warm = true
            check("warm model qualified cold", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.countsEstimated = true
            check("estimated prefill counts accepted", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.completionTokens = 0
            check("empty first output qualified prefill", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.ttftMs = nil
            check("missing first-visible-token timing accepted", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            wrongPrefill = prefill; wrongPrefill.errorClass = "other"
            check("failed prefill accepted", !floorPrefillQualified(row: wrongPrefill, turnID: turn))
            check("foreign turn qualified prefill", !floorPrefillQualified(row: prefill, turnID: UUID()))
            check("thermal clock lost first independent deadline", floorThermalNextTick(elapsed: 0) == 1)
            check("thermal clock shifted first deadline", floorThermalNextTick(elapsed: 9.5) == 1)
            check("thermal clock reused elapsed deadline", floorThermalNextTick(elapsed: 10) == 2)
            check("late thermal wake backfilled missed samples", floorThermalNextTick(elapsed: 35) == 4)
            check("negative thermal clock admitted", floorThermalNextTick(elapsed: -1) == nil)
            check("nonfinite thermal clock admitted", floorThermalNextTick(elapsed: .infinity) == nil)
            var noTTFT = row
            noTTFT.ttftMs = nil
            check("missing TTFT accepted", !floorUsageProblems(rows: [noTTFT], turnIDs: [turn], expectedRuns: 1).isEmpty)
            return failures
        } catch { return ["fixture producer error: " + error.localizedDescription] }
    }

    /// Transcribes a WAV and writes notes from it, printing the markdown and what it cost.
    ///
    /// The end-to-end shape of the feature in one command: whatever a meeting would do
    /// between the last buffer and the Notes tab, minus the microphone. Peak resident memory
    /// is printed because the number that decides whether this is viable on a 16 GB Mac is
    /// Parakeet and the notes model both being resident, which only happens in this order.
    func runNotesSelfTest(path: String, diarize: Bool) {
        Task { @MainActor in
            do {
                let run = try await Self.transcribeFile(at: path)
                guard !run.segments.isEmpty else {
                    writeSelfTest("NOTES_FAILED: nothing was transcribed from \(path)")
                    SelfTest.requestTermination()
                    return
                }

                // Before the provider check, not after: diarization is the thing `--diarize`
                // was run to see, and it should be answered even on a machine where the notes
                // model isn't downloaded.
                let segments = diarize
                    ? await Self.diarize(run.segments, fileAt: path, log: writeSelfTest)
                    : run.segments

                // The seam production uses, not a legacy setting: resolving
                // `Settings.notesProvider` tested a path nothing takes, so a machine whose
                // notes run on an installed model reported a different one here.
                let resolution = ModelRoleStore.shared.resolution(for: .meetingNotes)
                // `--notes-model <library id|apple>`: a per-process benchmark override
                // (Scripts/model-bench.sh). It moves the runtime with the same awaited
                // `select` the tool-loop eval uses and never writes a role or the library.
                let override = SelfTest.value(after: "--notes-model")
                let chosen: (any LLMProvider)?
                if let override {
                    chosen = await Self.benchmarkProvider(override)
                    guard chosen != nil else {
                        writeSelfTest("NOTES_ABSENT: --notes-model \(override) is not a usable model here")
                        SelfTest.requestTermination()
                        return
                    }
                } else {
                    chosen = await ModelRoleStore.shared.provider(for: .meetingNotes)
                }
                guard let provider = chosen else {
                    let reasons = await Self.providerReasons()
                    writeSelfTest("NOTES_FAILED: no provider available — \(reasons)")
                    SelfTest.requestTermination()
                    return
                }
                if override == nil, resolution.effective != resolution.requested,
                   let note = resolution.note {
                    writeSelfTest("  note: \(note)")
                }

                let meeting = Meeting(
                    title: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
                    start: Date(),
                    status: .transcribing
                )
                let generator = NotesGenerator(provider: provider)
                let result = try await generator.notes(for: meeting, segments: segments) { step in
                    FileHandle.standardError.write(Data("  \(step.message)\n".utf8))
                }

                writeSelfTest(result.markdown)
                let missing = NotesPrompts.headings.filter { !result.markdown.contains("## \($0)") }
                let peak = Double(Self.peakResidentBytes()) / 1_048_576
                writeSelfTest("""
                    NOTES_OK: \(provider.displayModelName)\(result.usedMapReduce ? " (map-reduce)" : ""), \
                    \(run.segments.count) segment(s) from \
                    \(String(format: "%.1f", run.audioSeconds))s audio, \
                    \(result.generatedTokens) tokens in \
                    \(String(format: "%.1f", result.duration))s \
                    (\(String(format: "%.1f", result.tokensPerSecond)) tok/s), \
                    peak RSS \(String(format: "%.0f", peak)) MB
                    """)
                if !missing.isEmpty {
                    writeSelfTest("NOTES_HEADINGS_MISSING: \(missing.joined(separator: ", "))")
                }
            } catch {
                writeSelfTest("NOTES_FAILED: \(error.localizedDescription)")
            }
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-notes-context`: fixture sources only, so it answers on a machine with no
    /// memory, no index and no model downloaded.
    func runNotesContextSelfTest() {
        Task { @MainActor in
            _ = await MeetingNotesContextSelfTest.run { writeSelfTest($0) }
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-notes-longform`: the map-reduce path keeps every fact (M-05), with a
    /// collapse pass and a visible line on the last-resort path. No model, no store.
    func runNotesLongformSelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await NotesLongformSelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-notes-truncation`: a cut-off answer says so on the page instead of
    /// claiming there was nothing to say (M-13). No model, no store.
    func runNotesTruncationSelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await NotesTruncationSelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-meeting-finals [<fixtures-dir>]`: the M-01 long-window final tier
    /// against the M-16a fixtures (default `$NEXTNOTES_FIXTURES/meetings`). Needs
    /// Parakeet on disk; uses no store (segments in memory). `--finals-window
    /// <min>:<max>` overrides the cut config for measurement (M-01 step 1).
    func runMeetingFinalsSelfTest() {
        Task { @MainActor in
            let dir = SelfTest.value(after: "--selftest-meeting-finals")
            SelfTest.failed = !(await MeetingFinalsSelfTest.run(dir: dir) { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-meeting-resume`: the M-08 resume planner, the isolated-store
    /// resume run (3/3 seeded interruptions reach `.done` with notes), the
    /// stall watchdog, and the M-16c debounced `transcript.json` write. No model,
    /// no microphone, never the user's `Meetings/`.
    func runMeetingResumeSelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await MeetingResumeSelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-meeting-backlog`: the M-07 live backlog — bounded by audio seconds,
    /// merged while the lane is behind, and nothing dropped below the bound. A fake
    /// transcriber sleeps behind the queue; no model, no store, no microphone.
    func runMeetingBacklogSelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await MeetingBacklogSelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-meeting-tap-retry`: the M-09 late tap join — the retry loop, the
    /// origin placement for the track that joins mid-meeting, and the stop
    /// cancellation, over an injected capture and transcriber. No microphone, no real
    /// tap, no model; every meeting lives in `MeetingStore.isolated()`.
    func runMeetingTapRetrySelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await MeetingTapRetrySelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--selftest-audio-retention`: M-10 — temporary audio kept 72 hours past the
    /// pipeline end or until the speakers are confirmed, the 5 GB retention and
    /// 1 GB start disk guards, the sweeper's exclusions, and the writer's
    /// stop-on-error. Everything is seeded in `MeetingStore.isolated()`; the clock
    /// and free space are injected, so it never reads this Mac's disk or touches
    /// the user's `Meetings/`.
    func runAudioRetentionSelfTest() {
        Task { @MainActor in
            SelfTest.failed = !(await AudioRetentionSelfTest.run { writeSelfTest($0) })
            SelfTest.requestTermination()
        }
    }

    /// `--notes-context-live`: the same brief against this machine's own memory, index,
    /// graph and folders. Read-only; prints `_EMPTY` rather than failing when there is
    /// legitimately nothing to connect. Must not be renamed to a `--selftest-*` flag — the
    /// harness isolates the stores and would print an empty brief that proves nothing.

    static func diarize(
        _ segments: [TranscriptSegment],
        fileAt path: String,
        log: (String) -> Void
    ) async -> [TranscriptSegment] {
        do {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            let samples = try AudioConversion.monoSamples(
                fromFileAt: url,
                sampleRate: ChunkedTranscriber.sampleRate
            )
            let began = Date()
            let runs = try await MeetingDiarizer.shared.speakerRuns(in: samples)
            let labelled = MeetingDiarizer.assign(segments, to: runs)
            let speakers = MeetingDiarizer.labels(in: labelled)

            log(labelled.plainText())
            log("""
                DIARIZE_OK: \(speakers.count) speaker(s) over \(runs.count) run(s), \
                \(labelled.filter { $0.speaker != nil }.count)/\(labelled.count) segment(s) labelled \
                in \(String(format: "%.1f", Date().timeIntervalSince(began)))s
                """)
            return labelled
        } catch {
            log("DIARIZE_FAILED: \(error.localizedDescription)")
            return segments
        }
    }

    /// The R1 gate: a Metal runtime and a CPU runtime alive in one process.
    ///
    /// `GGML_METAL_DEVICES=0` used to be set process-wide because the Metal backend wedged
    /// MTLCompilerService on some macOS 26 builds, which meant no model here could ever use
    /// the GPU. This proves the shared `LlamaBackend` lets the notes model onto Metal while
    /// S1-mini keeps running on the CPU — the whole reason Phase 0 existed. If it hangs or
    /// crashes, `Settings.llmMetalEnabled = false` restores the old behaviour.
    ///
    /// When the notes model isn't downloaded the Metal half runs against S1-mini's own GGUF
    /// instead: what is being tested is coexistence, not which weights are loaded, and a
    /// multi-gigabyte download is not a precondition for answering that question.
    func runMetalSelfTest() {
        Task { @MainActor in
            if CommandLine.arguments.contains("--floor-feed-proof") {
                let failures = await Self.floorFileFeedProblems()
                writeSelfTest(failures.isEmpty ? "LLM_FLOOR_FEED_OK" : "LLM_FLOOR_FEED_FAILED: " + failures.joined(separator: "; "))
                SelfTest.failed = !failures.isEmpty
                SelfTest.requestTermination()
                return
            }
            if CommandLine.arguments.contains("--floor") {
                await runMetalFloor()
                SelfTest.requestTermination()
                return
            }
            let usingNotesModel = NotesModels.isDownloaded
            let spec = usingNotesModel ? NotesModels.spec : S1MiniModels.spec
            guard spec.isDownloaded else {
                writeSelfTest("""
                    LLM_METAL_FAILED: neither \(NotesModels.spec.displayName) nor \
                    \(S1MiniModels.spec.displayName) is downloaded — nothing to load on the GPU.
                    """)
                SelfTest.requestTermination()
                return
            }
            if !usingNotesModel {
                writeSelfTest("""
                      note: \(NotesModels.spec.displayName) is not downloaded \
                    (\(NotesModels.spec.displaySize)); running the GPU half on \
                    \(spec.displayName) instead.
                    """)
            }

            let metalEnabled = Settings.shared.llmMetalEnabled
            let runtime = NotesModelRuntime(
                spec: spec,
                gpuLayers: NotesModelRuntime.allGPULayers
            )
            let probe = Self.metalProbe(for: spec)
            do {
                let completion = try await runtime.complete(
                    system: probe.system,
                    user: probe.user,
                    maxTokens: Self.metalProbeTokens
                )
                await LlamaBackend.shared.initialize()
                let offload = await LlamaBackend.shared.supportsGPUOffload
                let backends = await LlamaBackend.shared.systemInfo
                writeSelfTest("  backends: \(backends)")
                writeSelfTest("  gpu offload supported: \(offload)")
                writeSelfTest("""
                      GPU: \(spec.displayName) generated \(completion.generatedTokens) token(s) \
                    in \(String(format: "%.2f", completion.duration))s \
                    (\(String(format: "%.1f", completion.tokensPerSecond)) tok/s) \
                    \u{2192} \(completion.text.prefix(Self.metalProbeEcho))
                    """)
                // A run that emits nothing has proved the model loads, not that it decodes.
                // The wedge this gate exists to catch shows up mid-generation, so a probe
                // that generates no tokens is a failed probe, not a passed one.
                guard completion.generatedTokens > 0 else {
                    writeSelfTest("""
                        LLM_METAL_FAILED: \(spec.displayName) loaded on the GPU but generated \
                        no tokens.
                        """)
                    await runtime.shutdown()
                    SelfTest.requestTermination()
                    return
                }
                // Freed before S1-mini loads: the point is that both *can* run, not that a
                // self-test should hold two models resident on a 16 GB machine.
                await runtime.shutdown()

                let normalized = try await S1MiniRuntime.shared.normalize(
                    "so um i need to send the report by friday no wait make that thursday",
                    preferences: CleanupPreferences(
                        tone: .semiFormal,
                        formatsLists: true,
                        context: .general
                    )
                )
                writeSelfTest("  CPU: S1-mini normalised \u{2192} \(normalized)")

                // P0-02's agent-role leg: the model the Agent role would actually answer
                // with, tried on its own file. Read-only — no role, setting or library
                // entry is written. The trial decodes with that exact file, so a file that
                // opens but cannot answer (an MTP draft head, an architecture this build
                // cannot run) fails here instead of on the person's next turn. Apple's
                // model is informational: there is no local file to try.
                let agentChoice = ModelRoleStore.shared.choice(for: .agent)
                var agentModel: InstalledLocalModel?
                if case .installedModel(let id) = agentChoice {
                    agentModel = InstalledModelLibrary.shared.model(withID: id)
                }
                if let agentModel {
                    let result = await NotesModelRuntime.shared.trial(agentModel)
                    let tokens: Int
                    let detail: String
                    switch result {
                    case .answered(let count, let seconds):
                        tokens = count
                        detail = String(format: " in %.2fs", seconds)
                    case .opensButCannotAnswer(let reason):
                        tokens = 0
                        detail = " \u{2014} \(reason)"
                    case .cannotOpen(let reason):
                        tokens = 0
                        detail = " \u{2014} \(reason)"
                    }
                    writeSelfTest("""
                        LLM_METAL_AGENT_ROLE: \(agentModel.displayName) generated \
                        \(tokens) token(s)\(detail)
                        """)
                    guard tokens > 0 else {
                        writeSelfTest("""
                            LLM_METAL_FAILED: the model the Agent role uses did not answer a trial
                            """)
                        SelfTest.requestTermination()
                        return
                    }
                } else if agentChoice == .appleFoundation {
                    writeSelfTest("LLM_METAL_AGENT_ROLE: apple")
                }

                let peak = Double(Self.peakResidentBytes()) / 1_048_576
                writeSelfTest("""
                    LLM_METAL_OK: metal \(metalEnabled ? "on" : "off"), \
                    GPU runtime and CPU runtime both ran in one process, \
                    peak RSS \(String(format: "%.0f", peak)) MB
                    """)
            } catch {
                await runtime.shutdown()
                writeSelfTest("LLM_METAL_FAILED: \(error.localizedDescription)")
            }
            SelfTest.requestTermination()
        }
    }

    /// Prints what the island measured off every attached display, then walks its states.
    ///
    /// Two halves that fail for different reasons. The geometry half needs a screen and is
    /// the only way to see, from a terminal, whether this Mac's notch was found and what the
    /// island would be sized to — the numbers are otherwise invisible behind a panel that
    /// never takes focus. The state half needs nothing at all: it pushes notices at a fresh
    /// `IslandState` and checks that a question outranks a readout, which is the one rule
    /// the island has.
    /// Drives `DictationController` through the ways a hold can go wrong, and checks that
    /// every one of them comes back to `.idle`.
    ///
    /// This is the self-test for the report that reads "the transcription does not arrive
    /// in context, it looks like it's stuck, it keeps recording in the background". That is
    /// what the controller looks like from outside when an await in the tail never returns:
    /// the state machine parks in `.finishing`, which the HUD and the island both draw as a
    /// live recording, and the next press is refused because the state is still active.
    ///
    /// The microphone is real — there is no seam for `AudioCapture` and inventing one would
    /// test a fake. The engine, the formatter and the text injector are not: a self-test
    /// that used the real injector would type its fixtures into the terminal that started
    /// it, and one that used the real engine would be testing Parakeet.
    func bundledThemeFontFailures() -> [String] {
        let names = DS.Theme.Typography.FontResources.bundledPostScriptNames
        let status = ThemeFixed.fontStatus()
        var failures = status.failures
        if status.registered != names.sorted() {
            failures.append("the packaged setup fonts did not all register")
        }
        for name in names {
            if Bundle.main.url(forResource: name, withExtension: "ttf",
                               subdirectory: "ThemeFonts") == nil {
                failures.append("a packaged font is missing: \(name)")
            }
            let actual = CTFontCopyPostScriptName(CTFontCreateWithName(name as CFString, 14, nil)) as String
            if actual != name { failures.append("packaged font identity changed: \(name)") }
        }
        for license in ["inter-OFL", "instrument-serif-OFL"] {
            if Bundle.main.url(forResource: license, withExtension: "txt",
                               subdirectory: "ThemeFonts") == nil {
                failures.append("a packaged font license is missing")
            }
        }
        return failures
    }

    func runDictationSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            // D-01b: every hold's outcome, filed through the sink the controllers
            // below are built with. `holdsStarted` counts every press that began a
            // hold (never a refused one); case g pins the two numbers equal.
            let sink = SelfTestOutcomeSink()
            var holdsStarted = 0
            // Short enough that a deadline can be observed to fire, in the same order of
            // magnitude as the real ones.
            let limits = DictationController.Limits(
                startup: .seconds(3),
                drain: .seconds(1),
                transcribe: .seconds(2),
                cleanup: .seconds(2),
                command: .seconds(2)
            )

            /// Holds the key for `held`, lets go, and waits for the controller to come to
            /// rest. Returns nil if it never does.
            @MainActor
            func hold(
                _ controller: DictationController,
                held: Duration,
                settle: TimeInterval
            ) async -> DictationController.State? {
                let wasIdle = !controller.state.isActive
                controller.startButtonRecording()
                if wasIdle, controller.state.isActive { holdsStarted += 1 }
                try? await Task.sleep(for: held)
                let heldState = controller.state
                controller.stopButtonRecording()

                let deadline = Date().addingTimeInterval(settle)
                while Date() < deadline {
                    if case .idle = controller.state { return heldState }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                writeSelfTest("  DICTATION_STUCK: still \(controller.state) after \(settle)s")
                return nil
            }

            @MainActor
            func makeController(
                _ shape: SelfTestEngine.Shape,
                inbox: SelfTestInbox,
                speechDetector: @escaping @Sendable (AVAudioPCMBuffer) -> Int = defaultSpeechDetector
            ) -> DictationController {
                DictationController(
                    formatter: RuleBasedFormatter(),
                    makeEngine: { SelfTestEngine(shape: shape) },
                    limits: limits,
                    insert: { text, _ in
                        inbox.append(text)
                        return .inserted
                    },
                    // Discarded, not filed. These are fixtures, and the Dictation list is the
                    // user's own history — a self-test has no business appearing in it.
                    record: { _ in },
                    // D-15c: this run injects the deadlines on purpose, so its failures are
                    // written at info in a `selftest` category rather than into the error log.
                    log: .selfTest,
                    // The hold outcomes land here, never in the user's usage.jsonl: the
                    // harness runs against a temp store, and the assertions below read
                    // the sink rather than any file.
                    outcome: { sink.append($0) },
                    speechDetector: speechDetector
                )
            }

            // 1. The ordinary hold. Establishes that the microphone and the state machine
            //    work at all here — without it every other check below passes vacuously.
            //    Held 4 s because the FIRST hold of the process pays the microphone
            //    permission call and the input-device open before it can listen: measured
            //    key-down → capture 1.10 s (2026-09-25 earlier run) and 2.131 s
            //    (2026-09-25 17:57, log: `dictation.keyDown_to_capture`), with every later
            //    hold at ≤ 0.06 s. D-02 moved the hub subscribe ahead of the engine start,
            //    so that one-time cost sits inside the hold rather than behind the model
            //    load — and a 2 s hold sampled it mid-start and read `.starting`. 4 s is
            //    ~2× the worst first hold measured; later cases hold far less and are
            //    unaffected.
            let plain = SelfTestInbox()
            let caseABefore = sink.count
            MetricsStore.shared.flushForTesting()
            let insertionTimingsBefore = MetricsStore.shared.spans(named: .dictationKeyUpToInjection).count
            let controllerA = makeController(.prompt(delay: .zero), inbox: plain)
            let heldState = await hold(controllerA, held: .seconds(4), settle: 6)
            if heldState == nil {
                failures.append("an ordinary hold never came back to idle")
            } else if heldState != .listening {
                failures.append("an ordinary hold was \(heldState!) rather than listening — "
                                + "microphone access may be missing, so nothing below was really tested")
            }
            // Compared loosely on purpose: cleanup and the dictionary both run on the way
            // out, so the text that lands is not the text the engine produced.
            if plain.contents().count != 1 || plain.contents().first?.contains("transcript") != true {
                failures.append("an ordinary hold injected \(plain.contents()) rather than the transcript")
            }
            MetricsStore.shared.flushForTesting()
            if MetricsStore.shared.spans(named: .dictationKeyUpToInjection).count != insertionTimingsBefore + 1 {
                failures.append("the actual inserted hold lost its release-to-insertion timing after history recording")
            }

            // D-01b a. Exactly one `dictation.hold` outcome for the ordinary hold:
            // inserted, the held time counted, key-up → outcome present.
            let caseA = sink.outcomes(from: caseABefore)
            if heldState != nil {
                if caseA.count != 1 {
                    failures.append("the ordinary hold filed \(caseA.count) outcome(s), expected 1")
                } else {
                    let outcome = caseA[0]
                    if outcome.result != .inserted {
                        failures.append("the ordinary hold's outcome was \(outcome.result), expected inserted")
                    }
                    if let holdMs = outcome.counts["holdMs"], holdMs < 500 {
                        failures.append("the ordinary hold's holdMs was \(holdMs), expected ≥ 500")
                    } else if outcome.counts["holdMs"] == nil {
                        failures.append("the ordinary hold filed no holdMs")
                    }
                    if outcome.keyUpToOutcome == nil {
                        failures.append("the ordinary hold carried no key-up → outcome time")
                    }
                    if outcome.counts["keyDownToCaptureMs"] == nil {
                        failures.append("the ordinary hold carried no key-down → capture time")
                    }
                }
            }

            // 2. `finish()` that never returns — the engine wedged on a model load, or on a
            //    queue a meeting is holding. Bounded, this must give up and say so.
            let hung = SelfTestInbox()
            let caseBBefore = sink.count
            let controllerB = makeController(.hangsOnFinish, inbox: hung)
            if await hold(controllerB, held: .milliseconds(400), settle: 8) == nil {
                failures.append("a wedged finish() left the controller recording forever")
            }
            if !hung.contents().isEmpty {
                failures.append("a wedged finish() injected \(hung.contents())")
            }
            // D-03d. A transcribe timeout keeps the hold for retry.
            if !controllerB.canRetryLastHold {
                failures.append("a transcribe timeout kept nothing for retry")
            }

            // D-01b b. Exactly one outcome for the wedged finish: failed:transcribeTimeout.
            let caseB = sink.outcomes(from: caseBBefore)
            if caseB.count != 1 {
                failures.append("the wedged finish filed \(caseB.count) outcome(s), expected 1")
            } else if caseB[0].result != .failed(.transcribeTimeout) {
                failures.append("the wedged finish's outcome was \(caseB[0].result), "
                                + "expected failed(transcribeTimeout)")
            }

            // 3. A transcript stream nobody closes. This is the shape the single-slot
            //    engine/consumeTask pair used to produce on its own, and the reason the
            //    controller now carries a session number.
            let open = SelfTestInbox()
            let controllerC = makeController(.leavesStreamOpen, inbox: open)
            if await hold(controllerC, held: .milliseconds(400), settle: 8) == nil {
                failures.append("an unfinished transcript stream left the controller recording forever")
            }

            // 4. Released while the engine is still starting, then held again
            //    straight away — two start-ups in flight against one set of slots.
            //    D-02 inverts this case on purpose (STATUS.md → Decisions and
            //    deviations): the first hold is KEPT in the key-down pre-roll and
            //    transcribed once the engine has started, instead of failing with
            //    "still starting up". The second half is unchanged: the next hold
            //    still works.
            let raced = SelfTestInbox()
            let caseCBefore = sink.count
            let controllerD = makeController(.prompt(delay: .seconds(2)), inbox: raced)
            controllerD.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .milliseconds(200))
            controllerD.stopButtonRecording()
            if case .finishing = controllerD.state {} else {
                failures.append("a hold released during start-up went \(controllerD.state) "
                                + "instead of .finishing for the pre-roll tail")
            }

            let settled = Date().addingTimeInterval(10)
            while Date() < settled, controllerD.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if controllerD.state != .idle {
                failures.append("a hold released during start-up never came back to idle")
            }
            if raced.contents().count != 1 || raced.contents().first?.contains("transcript") != true {
                failures.append("a hold released during start-up injected \(raced.contents()) "
                                + "instead of its pre-roll transcript")
            }

            // D-01b c. D-02 inverted the original lost-at-startup case on purpose: the
            // released hold's pre-roll is transcribed, so its one outcome is inserted,
            // not lostAtStartup. The vocabulary keeps the class; the row the stats
            // script counts is this one.
            let caseC = sink.outcomes(from: caseCBefore)
            if caseC.count != 1 {
                failures.append("the released-during-start-up hold filed \(caseC.count) outcome(s), expected 1")
            } else if caseC[0].result != .inserted {
                failures.append("the released-during-start-up hold's outcome was \(caseC[0].result), "
                                + "expected inserted (D-02 transcribes the pre-roll)")
            }
            // The abandoned start-up is still in flight here; the second hold has to be
            // unaffected by it.
            if await hold(controllerD, held: .seconds(3), settle: 8) == nil {
                failures.append("the hold after an abandoned start-up never came back to idle")
            }
            if raced.contents().count != 2 || raced.contents().last?.contains("transcript") != true {
                failures.append("the hold after an abandoned start-up injected \(raced.contents())")
            }

            failures.append(contentsOf: Self.selectionPolicyFailures())

            // D-05: a press during `.error` starts a new hold. `makeEngine` reads a
            // mutable box so the hold after the failure gets a different engine.
            final class MutableEngineShape: @unchecked Sendable {
                var shape: SelfTestEngine.Shape
                init(_ shape: SelfTestEngine.Shape) { self.shape = shape }
            }
            @MainActor
            func makeRetryController(
                box: MutableEngineShape,
                inbox: SelfTestInbox,
                speechDetector: @escaping @Sendable (AVAudioPCMBuffer) -> Int = defaultSpeechDetector
            ) -> DictationController {
                DictationController(
                    formatter: RuleBasedFormatter(),
                    makeEngine: { SelfTestEngine(shape: box.shape) },
                    limits: limits,
                    insert: { text, _ in
                        inbox.append(text)
                        return .inserted
                    },
                    // Discarded, not filed: fixtures, not the user's history.
                    record: { _ in },
                    // D-15c: this run injects the deadlines on purpose, so its failures are
                    // written at info in a `selftest` category rather than into the error log.
                    log: .selfTest,
                    outcome: { sink.append($0) },
                    speechDetector: speechDetector
                )
            }

            // D-02: the controller owns the engine, so a test that wants the fed
            // frame count holds the instance through a box set inside `makeEngine`.
            final class EngineHolder: @unchecked Sendable {
                var engine: SelfTestEngine?
            }
            @MainActor
            func makePrerollController(
                box: MutableEngineShape,
                holder: EngineHolder,
                inbox: SelfTestInbox
            ) -> DictationController {
                DictationController(
                    formatter: RuleBasedFormatter(),
                    makeEngine: {
                        let engine = SelfTestEngine(shape: box.shape)
                        holder.engine = engine
                        return engine
                    },
                    limits: limits,
                    insert: { text, _ in
                        inbox.append(text)
                        return .inserted
                    },
                    // Discarded, not filed: fixtures, not the user's history.
                    record: { _ in },
                    // D-15c: this run injects the deadlines on purpose, so its failures are
                    // written at info in a `selftest` category rather than into the error log.
                    log: .selfTest,
                    outcome: { sink.append($0) }
                )
            }

            // 5. A failing hold, then 500 ms later a press with a good engine
            //    behind it: `.listening` within 1 s, and the hold injects.
            let retryBox = MutableEngineShape(.failsStart("boom"))
            let retryInbox = SelfTestInbox()
            let caseEBefore = sink.count
            let controllerE = makeRetryController(box: retryBox, inbox: retryInbox)
            controllerE.startButtonRecording()
            holdsStarted += 1
            let firstErrorBy = Date().addingTimeInterval(8)
            while Date() < firstErrorBy {
                if case .error = controllerE.state { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if case .error = controllerE.state {
                try? await Task.sleep(for: .milliseconds(500))
                retryBox.shape = .prompt(delay: .zero)

                // D-01b e. The failing hold filed exactly one failed:startup outcome.
                let failedOutcome = sink.outcomes(from: caseEBefore)
                if failedOutcome.count != 1 {
                    failures.append("the failing start filed \(failedOutcome.count) outcome(s), expected 1")
                } else if failedOutcome[0].result != .failed(.startup) {
                    failures.append("the failing start's outcome was \(failedOutcome[0].result), "
                                    + "expected failed(startup)")
                }

                controllerE.startButtonRecording()
                holdsStarted += 1
                let listeningBy = Date().addingTimeInterval(1)
                var heardListening = false
                while Date() < listeningBy {
                    if controllerE.state == .listening { heardListening = true; break }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if !heardListening {
                    failures.append("a press 500 ms after a failure stayed \(controllerE.state) "
                        + "instead of starting a new hold")
                } else {
                    controllerE.stopButtonRecording()
                    let retryDone = Date().addingTimeInterval(8)
                    while Date() < retryDone, controllerE.state != .idle {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    if controllerE.state != .idle {
                        failures.append("the hold started from the error card never came back to idle")
                    } else if retryInbox.contents().count != 1
                        || retryInbox.contents().first?.contains("transcript") != true {
                        failures.append("the hold started from the error card injected \(retryInbox.contents())")
                    }
                }
            } else {
                failures.append("a failing engine did not put the controller into .error (\(controllerE.state))")
            }

            // 6. Two failures 1 s apart: the first 3 s timer must clear neither a
            //    new hold nor the newer error, so the second plain message is still
            //    shown 2.5 s after it was raised (D-04 maps both raw errors to the
            //    same plain sentence; the token timing is what this pins).
            let tokenBox = MutableEngineShape(.failsStart("first failure"))
            let tokenInbox = SelfTestInbox()
            let controllerF = makeRetryController(box: tokenBox, inbox: tokenInbox)
            controllerF.startButtonRecording()
            holdsStarted += 1
            let tokenFirstBy = Date().addingTimeInterval(8)
            while Date() < tokenFirstBy {
                if case .error = controllerF.state { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if case .error = controllerF.state {
                try? await Task.sleep(for: .seconds(1))
                tokenBox.shape = .failsStart("second failure")
                controllerF.startButtonRecording()
                holdsStarted += 1
                try? await Task.sleep(for: .seconds(2.5))
                if case .error(let message) = controllerF.state {
                    if message != DictationErrorText.unrecognized {
                        failures.append("the second error was not the plain sentence: \(message)")
                    }
                } else {
                    failures.append("the second error was cleared early "
                        + "(state is \(controllerF.state) 2.5 s after it was raised)")
                }
            } else {
                failures.append("the first of two failures never reached .error (\(controllerF.state))")
            }

            // 7. D-04: a raw engine error must never reach the user. A finish()
            //    that throws FluidAudio's short-audio refusal shows the plain
            //    sentence, not the developer string.
            let rawShortAudio = "Invalid audio data provided. Must be at least 300ms of 16kHz audio."
            let rawInbox = SelfTestInbox()
            let controllerG = makeController(.throwsOnFinish(rawShortAudio), inbox: rawInbox)
            controllerG.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .milliseconds(400))
            controllerG.stopButtonRecording()
            // The error card shows for 3 s; read it while it is up.
            var shortError: String?
            let shortErrorBy = Date().addingTimeInterval(8)
            while Date() < shortErrorBy {
                if case .error(let message) = controllerG.state { shortError = message; break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let message = shortError {
                for banned in ["Invalid audio", "16kHz", "ms of"] where message.contains(banned) {
                    failures.append("engine error shown raw: \(message)")
                    break
                }
            } else {
                failures.append("a throwing finish() never showed an error card (state \(controllerG.state))")
            }
            if !rawInbox.contents().isEmpty {
                failures.append("a throwing finish() injected \(rawInbox.contents())")
            }
            let shortIdleBy = Date().addingTimeInterval(8)
            while Date() < shortIdleBy, controllerG.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if controllerG.state != .idle {
                failures.append("a throwing finish() never came back to idle")
            }

            // D-04 pure checks: the padding helper pads to the model floor and
            // leaves longer audio alone. Callers gate on minimumCapturedSamples.
            let paddedShort = ParakeetInput.padded([Float](repeating: 0.5, count: 3_200))
            if paddedShort.count != ParakeetInput.minimumModelSamples {
                failures.append("padded 3,200 samples gave \(paddedShort.count), not 4,800")
            } else if paddedShort.prefix(3_200).contains(where: { $0 != 0.5 }) {
                failures.append("padding rewrote the real samples")
            } else if paddedShort.suffix(1_600).contains(where: { $0 != 0 }) {
                failures.append("padding is not zero")
            }
            let paddedLong = ParakeetInput.padded([Float](repeating: 0.5, count: 6_000))
            if paddedLong.count != 6_000 {
                failures.append("padded 6,000 samples gave \(paddedLong.count), not 6,000")
            }
            let paddedNone = ParakeetInput.padded([])
            if paddedNone.count != ParakeetInput.minimumModelSamples
                || paddedNone.contains(where: { $0 != 0 }) {
                failures.append("padded 0 samples gave \(paddedNone.count) samples, not 4,800 zeros")
            }
            if ParakeetInput.minimumCapturedSamples != 1_600
                || ParakeetInput.minimumModelSamples != 4_800 {
                failures.append("ParakeetInput thresholds moved")
            }

            // D-02a. Pre-roll kept: a slow-start engine held past its start still
            // feeds (nearly) the whole hold, not just the audio after the start.
            // Threshold 24,000 = 1.5 s of audio, measured, not 0.8 × the hold:
            // the debug build takes ~0.5 s from hub subscribe to the first fed
            // buffer (D-02-diag.txt delivery curve), so a 2.5 s hold typically
            // feeds ~30k; the old code fed ~8k (only the ~0.5 s after its 1.5 s
            // start). 24k is 3× the old ceiling and 0.8× the typical new count.
            let holderA = EngineHolder()
            let inboxA = SelfTestInbox()
            let controllerH = makePrerollController(
                box: MutableEngineShape(.countsFrames(startDelay: .milliseconds(1500))),
                holder: holderA, inbox: inboxA)
            let caseHBefore = sink.count
            controllerH.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .seconds(2.5))
            let fedA = await holderA.engine?.framesFed() ?? -1
            controllerH.stopButtonRecording()
            let idleABy = Date().addingTimeInterval(8)
            while Date() < idleABy, controllerH.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if fedA < 24_000 {
                failures.append("pre-roll lost: fed \(fedA) frames of ~40000")
            } else {
                writeSelfTest("  DICTATION_NOTE: pre-roll fed \(fedA) frames of ~40000 with a 1.5 s start")
            }
            if inboxA.contents().count != 1 || inboxA.contents().first?.contains("transcript") != true {
                failures.append("a hold past a slow start injected \(inboxA.contents())")
            }
            if controllerH.state != .idle {
                failures.append("a hold past a slow start never came back to idle")
            }

            // D-02c. Capture latency: key-down → capture no longer includes the
            // model load, so it stays ≤ 150 ms although the start took 1.5 s.
            // (D-01b files the same number as counts["keyDownToCaptureMs"] on the
            // hold row; the controller read here is the same measurement.)
            if let captureSeconds = controllerH.keyDownToCaptureSeconds {
                if captureSeconds > 0.15 {
                    failures.append("key-down to capture took \(captureSeconds)s with a 1.5 s start")
                } else {
                    writeSelfTest("  DICTATION_NOTE: key-down to capture \(captureSeconds)s with a 1.5 s start")
                }
            } else {
                failures.append("no key-down to capture time recorded for a 2.5 s hold")
            }
            let caseH = sink.outcomes(from: caseHBefore)
            if caseH.count != 1 {
                failures.append("the pre-roll hold filed \(caseH.count) outcome(s), expected 1")
            } else if caseH[0].counts["keyDownToCaptureMs"] == nil {
                failures.append("the pre-roll hold's outcome carried no keyDownToCaptureMs")
            }

            // D-02b. Release during start-up transcribes: the state goes to
            // `.finishing` (not `.error`) and the pre-roll comes back as text.
            let holderB = EngineHolder()
            let inboxB = SelfTestInbox()
            let controllerI = makePrerollController(
                box: MutableEngineShape(.countsFrames(startDelay: .milliseconds(1500))),
                holder: holderB, inbox: inboxB)
            controllerI.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .seconds(1))
            controllerI.stopButtonRecording()
            if case .finishing = controllerI.state {} else {
                failures.append("a hold released during start-up went \(controllerI.state) "
                                + "instead of .finishing for the pre-roll tail")
            }
            let idleBBy = Date().addingTimeInterval(8)
            while Date() < idleBBy, controllerI.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if inboxB.contents().count != 1 || inboxB.contents().first?.contains("transcript") != true {
                failures.append("a hold released during start-up injected \(inboxB.contents()) "
                                + "instead of its pre-roll transcript")
            }
            if controllerI.state != .idle {
                failures.append("a hold released during start-up never came back to idle")
            }

            // D-02d. Supersede safety: hold 1 cancelled mid-start must not cut
            // hold 2's microphone when its late start-up unwinds. Hold 2 stays
            // capturing past hold 1's 2 s start, so an `unsubscribe` there would
            // show up as missing frames. Threshold as in D-02a (24,000): a whole
            // hold feeds ~32k here, a mic cut at hold 1's unwind ~14k.
            let supBox = MutableEngineShape(.countsFrames(startDelay: .seconds(2)))
            let holderD = EngineHolder()
            let inboxD = SelfTestInbox()
            let controllerJ = makePrerollController(box: supBox, holder: holderD, inbox: inboxD)
            let caseJBefore = sink.count
            controllerJ.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .milliseconds(500))
            controllerJ.cancelDictation()
            try? await Task.sleep(for: .milliseconds(200))
            supBox.shape = .countsFrames(startDelay: .zero)
            controllerJ.startButtonRecording()
            holdsStarted += 1
            if await hold(controllerJ, held: .milliseconds(2_500), settle: 8) == nil {
                failures.append("the hold after a cancelled start-up never came back to idle")
            }
            let fedD = await holderD.engine?.framesFed() ?? -1
            if fedD < 24_000 {
                failures.append("a superseded start-up cut the next hold's microphone: "
                                + "fed \(fedD) frames of ~40000")
            }
            if inboxD.contents().count != 1 || inboxD.contents().first?.contains("transcript") != true {
                failures.append("the hold after a cancelled start-up injected \(inboxD.contents())")
            }
            // D-01b: the cancelled hold filed its one row as cancelled, and the hold
            // after it as inserted — the pair the counters read for T5.
            let caseJ = sink.outcomes(from: caseJBefore)
            if caseJ.count == 2 {
                if caseJ[0].result != .cancelled {
                    failures.append("the cancelled start-up's outcome was \(caseJ[0].result), expected cancelled")
                }
                if caseJ[1].result != .inserted {
                    failures.append("the hold after a cancelled start-up filed \(caseJ[1].result), expected inserted")
                }
            } else {
                failures.append("the cancelled start and its successor filed \(caseJ.count) outcome(s), expected 2")
            }

            // D-02e. Tap faster than the subscribe: the release lands before the
            // microphone even opened (no await sits between the two button calls,
            // so the start Task cannot have run yet). The hold must still come
            // back to idle with its transcript — never stuck in `.finishing`.
            let tapInbox = SelfTestInbox()
            let controllerK = makeController(.prompt(delay: .zero), inbox: tapInbox)
            controllerK.startButtonRecording()
            holdsStarted += 1
            controllerK.stopButtonRecording()
            if case .finishing = controllerK.state {} else {
                failures.append("an immediate release went \(controllerK.state) instead of .finishing")
            }
            let idleEBy = Date().addingTimeInterval(8)
            while Date() < idleEBy, controllerK.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if tapInbox.contents().count != 1 || tapInbox.contents().first?.contains("transcript") != true {
                failures.append("a tap faster than the subscribe injected \(tapInbox.contents())")
            }
            if controllerK.state != .idle {
                failures.append("a tap faster than the subscribe never came back to idle")
            }

            // D-03a. Empty transcript over speech: the hold must say so on the
            // error card and keep its audio for retry — never go quietly idle.
            let speechBox = MutableEngineShape(.emptyTranscript)
            let speechInbox = SelfTestInbox()
            let caseLSpeechBefore = sink.count
            let controllerL = makeRetryController(
                box: speechBox, inbox: speechInbox, speechDetector: { _ in 100 })
            controllerL.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .milliseconds(800))
            controllerL.stopButtonRecording()
            var speechMessage: String?
            var sawSpeechIdle = false
            let speechBy = Date().addingTimeInterval(8)
            while Date() < speechBy {
                if case .error(let message) = controllerL.state { speechMessage = message; break }
                if controllerL.state == .idle { sawSpeechIdle = true; break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let message = speechMessage {
                // The app's apostrophe is typographic, and this pins the card the user
                // actually reads rather than a straight-quoted approximation of it.
                if !message.contains("couldn\u{2019}t make out") {
                    failures.append("empty transcript over speech showed the wrong card: \(message)")
                }
            } else if sawSpeechIdle {
                failures.append("empty transcript over speech went quietly idle with nothing kept")
            } else {
                failures.append("empty transcript over speech never settled (state \(controllerL.state))")
            }
            if !controllerL.canRetryLastHold {
                failures.append("empty transcript over speech kept nothing for retry")
            }
            if !speechInbox.contents().isEmpty {
                failures.append("empty transcript over speech injected \(speechInbox.contents())")
            }
            // D-01b: speech with no words files emptySpeech — the countable half of T5.
            let caseL = sink.outcomes(from: caseLSpeechBefore)
            if caseL.count != 1 {
                failures.append("the empty-over-speech hold filed \(caseL.count) outcome(s), expected 1")
            } else if caseL[0].result != .emptySpeech {
                failures.append("the empty-over-speech hold's outcome was \(caseL[0].result), expected emptySpeech")
            }
            let speechIdleBy = Date().addingTimeInterval(8)
            while Date() < speechIdleBy, controllerL.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }

            // D-03b. Empty transcript over silence stays quiet: idle, no card,
            // nothing kept. Passes before the fix too — it pins the silence half
            // so a later change cannot start nagging over room tone.
            let silentInbox = SelfTestInbox()
            let caseDBefore = sink.count
            let controllerM = makeController(
                .emptyTranscript, inbox: silentInbox, speechDetector: { _ in 0 })
            controllerM.startButtonRecording()
            holdsStarted += 1
            try? await Task.sleep(for: .milliseconds(800))
            controllerM.stopButtonRecording()
            var silentError: String?
            let silentBy = Date().addingTimeInterval(8)
            while Date() < silentBy {
                if case .error(let message) = controllerM.state { silentError = message; break }
                if controllerM.state == .idle { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let message = silentError {
                failures.append("empty transcript over silence showed an error card: \(message)")
            }
            if controllerM.state != .idle {
                failures.append("empty transcript over silence never came back to idle")
            }
            if controllerM.canRetryLastHold {
                failures.append("empty transcript over silence kept audio for retry")
            }
            if !silentInbox.contents().isEmpty {
                failures.append("empty transcript over silence injected \(silentInbox.contents())")
            }

            // D-01b d. Silence over a real hold goes quietly idle and files exactly one
            // empty row — the hold the island used to show nothing about.
            let caseD = sink.outcomes(from: caseDBefore)
            if caseD.count != 1 {
                failures.append("the silent hold filed \(caseD.count) outcome(s), expected 1")
            } else if caseD[0].result != .empty {
                failures.append("the silent hold's outcome was \(caseD[0].result), expected empty")
            }

            // D-03c. Retry: after a, swap the engine box and retry the kept
            // hold — the inbox gets the transcript and the slot clears.
            speechBox.shape = .prompt(delay: .zero)
            controllerL.retryLastFailedHold()
            holdsStarted += 1
            let retryIdleBy = Date().addingTimeInterval(10)
            while Date() < retryIdleBy, controllerL.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if controllerL.state != .idle {
                failures.append("a retried hold never came back to idle")
            } else if speechInbox.contents().count != 1
                || speechInbox.contents().first?.contains("transcript") != true {
                failures.append("a retried hold injected \(speechInbox.contents())")
            }
            if controllerL.canRetryLastHold {
                failures.append("a retried hold left its audio kept")
            }

            // F-02 / D-13 (supersedes D-01b f's single-press refusal): a press while the
            // tail is still `.finishing` queues a second hold into D-02's pre-roll and
            // injects both transcripts in order. At most one hold may be queued, so a
            // third press while queued is still refused and files `dictation.press_refused`
            // against the finishing hold with `sinceKeyUpMs` and its correlation id.
            let slowInbox = SelfTestInbox()
            let caseFBefore = sink.count
            var queuedEngineIndex = 0
            let controllerN = DictationController(
                formatter: SlowSelfTestFormatter(),
                makeEngine: {
                    queuedEngineIndex += 1
                    let text = queuedEngineIndex == 1
                        ? "first queued transcript"
                        : "second queued transcript"
                    return SelfTestEngine(shape: .prompt(delay: .zero, text: text))
                },
                limits: limits,
                insert: { text, _ in
                    slowInbox.append(text)
                    return .inserted
                },
                // Discarded, not filed: fixtures, not the user's history.
                record: { _ in },
                // D-15c: this run injects the deadlines on purpose, so its failures are
                // written at info in a `selftest` category rather than into the error log.
                log: .selfTest,
                outcome: { sink.append($0) }
            )
            controllerN.startButtonRecording()
            holdsStarted += 1
            // Let hold 1 reach `.listening` before releasing, so hold 2 lands cleanly
            // inside `.finishing` and not `.starting`.
            let listeningNBy = Date().addingTimeInterval(4)
            while Date() < listeningNBy, controllerN.state != .listening {
                try? await Task.sleep(for: .milliseconds(20))
            }
            controllerN.stopButtonRecording()
            // Hold 1's tail now runs the one-second formatter. Press hold 2 here (queued),
            // immediately press a third time (refused because a hold is already queued),
            // then release hold 2 while hold 1 is still finishing.
            try? await Task.sleep(for: .milliseconds(200))
            if controllerN.state == .finishing {
                controllerN.startButtonRecording()
                holdsStarted += 1
                // Third press while queued must still be refused.
                controllerN.startButtonRecording()
                try? await Task.sleep(for: .milliseconds(250))
                controllerN.stopButtonRecording()
            } else {
                failures.append("the hold's tail was \(controllerN.state) when the queued "
                                + "press was due, expected finishing")
            }
            let idleNBy = Date().addingTimeInterval(10)
            while Date() < idleNBy, controllerN.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if controllerN.state != .idle {
                failures.append("the queued-hold pair never came back to idle")
            }
            let queuedContents = slowInbox.contents()
            if queuedContents.count != 2
                || queuedContents.first?.contains("first queued") != true
                || queuedContents.last?.contains("second queued") != true {
                failures.append("the queued-hold pair injected \(queuedContents), expected first then second in order")
            }
            let caseF = sink.outcomes(from: caseFBefore)
            if caseF.count != 2 {
                failures.append("the queued-hold pair filed \(caseF.count) outcome(s), expected 2")
            } else if caseF[0].result != .inserted || caseF[1].result != .inserted {
                failures.append("the queued-hold pair filed \(caseF.map(\.result)), expected two inserted outcomes")
            }
            // The refused row itself (from the third press while queued): read back through
            // the harness temp store, which is where the controller's usage rows go.
            UsageLog.shared.flush()
            let refusedRows = UsageLog.shared.load().filter {
                $0.feature == UsageFeature.dictationPressRefused.rawValue
                    && $0.errorClass == "finishing"
            }
            if refusedRows.count != 1 {
                failures.append("the finishing refused press (third press while queued) filed \(refusedRows.count) row(s), expected 1")
            } else if refusedRows[0].counts?["sinceKeyUpMs"] == nil {
                failures.append("the finishing refused press carried no sinceKeyUpMs")
            } else if refusedRows[0].dictationRunID == nil {
                failures.append("the refused press row carried no correlation id for the hold it hit")
            }

            // D-12. A hold whose transcript grows while the key is down: the sentences that
            // stopped changing are tidied *during* the hold, and the pass at key-up tidies
            // only what came after them. One fake for both halves of the cleanup, so which
            // of the two ran, and on what, is a fact about the calls rather than an
            // inference from the text.
            //
            // The two sentences are 15 and 12 words because `minClose` is 15 in production
            // and this case deliberately uses the shipping number: the first group has to
            // close on its own, with nothing else making it close.
            let growingInbox = SelfTestInbox()
            let recorder = SelfTestCleanupRecorder()
            let fake = SelfTestTidyFormatter(recorder: recorder)
            let firstSentence = "We are shipping the installer on Friday and the release note "
                + "the day after that."
            let secondSentence = "Support will keep watching the forum for the first week "
                + "of the rollout."
            let growingFinal = firstSentence + " " + secondSentence
            let growing = DictationController(
                makeEngine: {
                    SelfTestEngine(shape: .partials(
                        [firstSentence, growingFinal],
                        every: .milliseconds(300)
                    ))
                },
                limits: limits,
                insert: { text, _ in
                    growingInbox.append(text)
                    return .inserted
                },
                // Discarded, not filed: fixtures, not the user's history.
                record: { _ in },
                // D-15c: this run injects the deadlines on purpose, so its failures are
                // written at info in a `selftest` category rather than into the error log.
                log: .selfTest,
                outcome: { sink.append($0) },
                cleanupPieces: {
                    CleanupPieces(
                        preclean: fake,
                        // The real router, so the head is matched, joined and recorded the
                        // way production does it rather than by a stand-in for it.
                        pass: { head in
                            CleanupRouter(semantic: fake, engine: .apple, head: head)
                        }
                    )
                }
            )
            growing.startButtonRecording()
            holdsStarted += 1
            // Wait for the last partial to be the live transcript: a hold released before
            // the transcript has grown would test nothing, and a case that passed on it
            // would be a lie.
            let growingBy = Date().addingTimeInterval(10)
            while Date() < growingBy, growing.transcript != growingFinal {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if growing.transcript != growingFinal {
                failures.append("the growing-transcript hold never reached its last partial")
            }
            // ...and for the pre-clean to land, so the call count below is about the key-up
            // pass rather than about how fast the fake is.
            let tidiedBy = Date().addingTimeInterval(4)
            while Date() < tidiedBy, await recorder.calls().count == 0 {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let beforeRelease = await recorder.calls()
            if beforeRelease != [firstSentence] {
                failures.append(
                    "while the key was still down the finished sentence was tidied "
                        + "\(beforeRelease.count) time(s) (\(beforeRelease.count == 0 ? "none" : "the wrong text")), "
                        + "expected the one finished sentence"
                )
            }

            growing.stopButtonRecording()
            let growingIdleBy = Date().addingTimeInterval(10)
            while Date() < growingIdleBy, growing.state != .idle {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if growing.state != .idle {
                failures.append("the growing-transcript hold never came back to idle")
            }
            let atKeyUp = await recorder.calls()
            if atKeyUp.count != beforeRelease.count + 1 {
                failures.append(
                    "the key-up pass made \(atKeyUp.count - beforeRelease.count) tidying call(s), "
                        + "expected 1 — only the tail should reach the model"
                )
            }
            if atKeyUp.last != secondSentence {
                failures.append(
                    "the key-up pass tidied \(atKeyUp.last.map { "\"\($0)\"" } ?? "nothing"), "
                        + "expected only the unfinished tail"
                )
            }
            // And the text is byte-for-byte what one pass over the whole transcript gives.
            let onePass = await CleanupRouter(semantic: fake, engine: .apple)
                .format(growingFinal)
            if growingInbox.contents().count != 1 {
                failures.append("the growing-transcript hold injected \(growingInbox.contents())")
            } else if growingInbox.contents().first != onePass {
                failures.append(
                    "the growing-transcript hold typed \(growingInbox.contents().first ?? "nothing"), "
                        + "not what one pass produces (\"\(onePass)\")"
                )
            }

            // A previous hold can still be inside the async injector when Cancel
            // starts a new one. Finishing that old insertion must not unsubscribe
            // the new hold's microphone or return its state to idle.
            let delayedInsert = DelayedSelfTestInsert()
            let delayedInbox = SelfTestInbox()
            let delayedOutcomeStart = sink.count
            let delayed = DictationController(
                formatter: RuleBasedFormatter(),
                makeEngine: { SelfTestEngine(shape: .prompt(delay: .zero)) },
                limits: limits,
                insert: { text, _ in
                    let wasDelayed = await delayedInsert.waitForFirst()
                    if !wasDelayed { delayedInbox.append(text) }
                    return .inserted
                },
                record: { _ in },
                log: .selfTest,
                outcome: { sink.append($0) }
            )
            delayed.startButtonRecording()
            holdsStarted += 1
            let firstListeningBy = Date().addingTimeInterval(4)
            while Date() < firstListeningBy, delayed.state != .listening {
                try? await Task.sleep(for: .milliseconds(25))
            }
            delayed.stopButtonRecording()
            let firstInsertBy = Date().addingTimeInterval(4)
            while Date() < firstInsertBy, !delayedInsert.firstIsWaiting {
                try? await Task.sleep(for: .milliseconds(25))
            }
            if !delayedInsert.firstIsWaiting {
                failures.append("the delayed-insert hold never reached injection")
            } else {
                if delayed.latestDelivery != nil {
                    failures.append("pending insertion prematurely published a delivery")
                }
                delayed.cancelDictation()
                if delayed.latestDelivery != nil {
                    failures.append("canceled insertion retained a delivery")
                }
                delayed.startButtonRecording()
                holdsStarted += 1
                let secondListeningBy = Date().addingTimeInterval(4)
                while Date() < secondListeningBy, delayed.state != .listening {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if delayed.state != .listening {
                    failures.append("the hold after a canceled injection did not start listening")
                }
                delayedInsert.releaseFirst()
                try? await Task.sleep(for: .milliseconds(100))
                if delayed.latestDelivery != nil {
                    failures.append("late canceled insertion published a delivery for the next hold")
                }
                if delayed.state != .listening {
                    failures.append("the canceled hold's late injection ended the new recording")
                }
                delayed.stopButtonRecording()
                let secondIdleBy = Date().addingTimeInterval(4)
                while Date() < secondIdleBy, delayed.state != .idle {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let successor = sink.outcomes(from: delayedOutcomeStart).last
                if delayed.latestDelivery?.id != successor?.holdID
                    || delayed.latestDelivery?.text != delayedInbox.contents().last {
                    failures.append("successor delivery did not match its actual hold and inserted words")
                }
                if delayed.state != .idle || delayedInbox.contents().count != 1 {
                    failures.append("the hold after a delayed insertion did not finish normally")
                }
            }

            // The focused meeting editor belongs to Next Notes itself. Its app
            // identity must survive key-down capture so a later app switch can be
            // handled by the same return/copy preference as any other destination.
            if TextInjector.origin(for: NSRunningApplication.current)?.app.processIdentifier
                != NSRunningApplication.current.processIdentifier {
                failures.append("Next Notes was omitted from dictation origin capture")
            }

            // UX08: actual delivery identity and practice consumer.
            for result in [
                TextInjector.Outcome.inserted,
                .copiedByChoice(appName: "Practice example"),
                .couldNotReturn(appName: "Practice example"),
            ] {
                var heldID: UUID?
                var recordedID: UUID?
                var actualOutput = ""
                var fieldText = ""
                var practice = OnboardingPracticeReceipt()
                practice.beginObserving(latestDeliveryID: nil)
                let owner = UUID()
                let before = sink.count
                let controller = DictationController(
                    formatter: RuleBasedFormatter(),
                    makeEngine: { SelfTestEngine(shape: .prompt(delay: .zero)) },
                    limits: limits,
                    insert: { text, _ in
                        actualOutput = text
                        if result == .inserted { fieldText = text }
                        return result
                    },
                    // Memory-only identity witness, never RunLog.record.
                    record: { recordedID = $0.id },
                    log: .selfTest,
                    outcome: { sink.append($0) }
                )
                controller.observeHoldBeginnings(owner: owner) { id in
                    heldID = id
                    practice.beganHold(id: id, inPracticeField: true, fieldText: fieldText)
                }
                if await hold(controller, held: .seconds(2), settle: 8) == nil {
                    failures.append("delivery receipt hold did not settle through the actual controller")
                }
                let outcomes = sink.outcomes(from: before)
                if outcomes.count != 1 || heldID == nil || recordedID != heldID
                    || outcomes.first?.holdID != heldID || actualOutput.isEmpty {
                    failures.append("delivery receipt hold identity/output did not match actual run and outcome")
                }
                let receipt = controller.latestDelivery
                switch result {
                case .inserted, .copiedByChoice:
                    let expectedKind: DictationController.Delivery.Kind =
                        result == .inserted ? .inserted : .copied
                    if receipt?.id != heldID || receipt?.text != actualOutput
                        || receipt?.kind != expectedKind {
                        failures.append("actual injector outcome did not publish the exact delivery receipt")
                    }
                    if let receipt {
                        practice.received(id: receipt.id, text: receipt.text,
                                          inserted: receipt.kind == .inserted, fieldText: fieldText)
                    }
                    if practice.hasDeliveredWords != (result == .inserted) {
                        failures.append("actual delivery incorrectly certified practice success")
                    }
                case .couldNotReturn:
                    if receipt != nil || practice.hasDeliveredWords
                        || outcomes.first?.result != .failed(.couldNotReturn) {
                        failures.append("clipboard recovery was promoted to an insertion success")
                    }
                case .superseded:
                    // The canceled delayed-insertion production case below owns this contract.
                    failures.append("unexpected superseded result in delivery fixture")
                }

                // Clearing is synchronous at accepted key-down, before mic/model awaits.
                // No additional capture wait is introduced by the presentation observer.
                let previousID = heldID
                controller.startButtonRecording()
                if controller.state.isActive { holdsStarted += 1 }
                if controller.latestDelivery != nil || heldID == previousID {
                    failures.append("next accepted hold retained its predecessor's delivery")
                }
                controller.cancelDictation()
                if controller.latestDelivery != nil {
                    failures.append("canceled next hold resurrected a delivery receipt")
                }
                controller.stopObservingHoldBeginnings(owner: owner)
            }

            // UX-08: cancel and successor capture across the existing metric actor hop.
            let metricGate = SelfTestMetricReadGate()
            defer { metricGate.release() }
            let metricUsage = UsageLog(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("NextNotesMetricTail-\(UUID().uuidString)", isDirectory: true))
            let oldMetricEngine = SelfTestMetricBlockedEngine(gate: metricGate)
            var metricEngineCount = 0
            var metricHoldIDs: [UUID] = []
            var metricOutputCount = 0
            var metricFirstOutput = ""
            let metricBefore = sink.count
            let metricController = DictationController(
                formatter: RuleBasedFormatter(),
                makeEngine: {
                    metricEngineCount += 1
                    if metricEngineCount == 1 { return oldMetricEngine }
                    return SelfTestEngine(shape: .prompt(delay: .zero))
                },
                limits: limits,
                insert: { text, _ in
                    metricOutputCount += 1
                    if metricOutputCount == 1 {
                        metricFirstOutput = text
                        Task { await oldMetricEngine.parkForMetricRead() }
                        // Harness synchronization only. No timeout/wait added to production.
                        let by = Date().addingTimeInterval(3)
                        while !metricGate.isParked, Date() < by {
                            try? await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    return .inserted
                },
                record: { _ in },
                log: .selfTest,
                outcome: {
                    sink.append($0)
                    metricUsage.record($0.usageRecord())
                },
                usage: metricUsage
            )
            let metricObserver = UUID()
            metricController.observeHoldBeginnings(owner: metricObserver) { metricHoldIDs.append($0) }
            defer { metricController.stopObservingHoldBeginnings(owner: metricObserver) }

            @MainActor
            func awaitMetricProbe(_ predicate: () -> Bool, seconds: TimeInterval) async -> Bool {
                let by = Date().addingTimeInterval(seconds)
                while Date() < by {
                    if predicate() { return true }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return predicate()
            }

            metricController.startButtonRecording()
            if metricController.state.isActive { holdsStarted += 1 }
            if !(await awaitMetricProbe({ metricController.state == .listening }, seconds: 5)) {
                failures.append("metric-tail original flow never reached actual first listening")
                metricController.cancelDictation()
                metricGate.release()
            } else {
                // Actual captured frames, not a seed or fake capture. Warm hold comparable to
                // the existing ordinary controller fixtures; microphone grant is required.
                try? await Task.sleep(for: .seconds(1))
                metricController.stopButtonRecording()
                let reached = await awaitMetricProbe({
                    metricGate.isParked && metricController.latestDelivery != nil
                        && metricController.state == .finishing
                }, seconds: 5)
                if !reached {
                    failures.append("actual metric-read suspension was not reached; regression UNVERIFIED")
                    metricController.cancelDictation()
                    metricGate.release()
                } else {
                    let oldReceipt = metricController.latestDelivery
                    if metricHoldIDs.count != 1 || oldReceipt?.id != metricHoldIDs.first
                        || oldReceipt?.text != metricFirstOutput || metricFirstOutput.isEmpty {
                        failures.append("metric suspension lacked the exact first insertion identity/output")
                    }
                    // Original failing sequence: effect returned; its metrics actor read is
                    // suspended; the user cancels and starts a new accepted live hold.
                    metricController.cancelDictation()
                    metricController.startButtonRecording()
                    if metricController.state.isActive { holdsStarted += 1 }
                    if !(await awaitMetricProbe({
                        metricController.state == .listening && metricController.isCapturingAudio
                    }, seconds: 5)) {
                        failures.append("metric-tail successor never reached actual live capture")
                    } else {
                        let successorStart = metricController.holdStarted
                        if metricHoldIDs.count != 2 || metricHoldIDs[0] == metricHoldIDs[1]
                            || metricController.latestDelivery != nil {
                            failures.append("metric-tail successor did not own a fresh cleared hold")
                        }
                        metricGate.release()
                        // Observe the actual old producer crossing its usage stage, rather
                        // than guessing that a fixed sleep was long enough for it to resume.
                        let oldTailPassedUsage = await awaitMetricProbe({
                            guard let oldID = metricHoldIDs.first else { return false }
                            return metricUsage.load().contains {
                                $0.feature == UsageFeature.dictationASR.rawValue
                                    && $0.dictationRunID == oldID
                            }
                        }, seconds: 3)
                        if !oldTailPassedUsage {
                            failures.append("metric-tail resumption/old usage was not observed; regression UNVERIFIED")
                        }
                        if metricController.state != .listening || !metricController.isCapturingAudio
                            || metricController.holdStarted != successorStart {
                            failures.append("STALE_METRIC_TAIL: old inserted tail cleared successor capture/state")
                        }
                        if sink.outcomes(from: metricBefore).count != 1 {
                            failures.append("STALE_METRIC_TAIL: old tail prematurely filed successor outcome")
                        }
                        let releasedRows = metricUsage.load()
                        if metricHoldIDs.count == 2 {
                            let oldASR = releasedRows.filter {
                                $0.feature == UsageFeature.dictationASR.rawValue
                                    && $0.dictationRunID == metricHoldIDs[0]
                            }
                            let newHolds = releasedRows.filter {
                                $0.feature == UsageFeature.dictationHold.rawValue
                                    && $0.dictationRunID == metricHoldIDs[1]
                            }
                            if oldASR.first?.stages?["laneWait"] != 1.25 {
                                failures.append("LANE_WAIT_DISPATCH: actual dictation usage lost the engine's 1.25 second measurement")
                            }
                            if oldASR.count != 1 || !newHolds.isEmpty {
                                failures.append("STALE_METRIC_TAIL: original usage was lost or successor outcome was misattributed")
                            }
                        }
                        // Keep the successor's original finish path in the test. A producer
                        // guard must preserve its microphone, exact receipt and one outcome.
                        try? await Task.sleep(for: .milliseconds(500))
                        metricController.stopButtonRecording()
                        if !(await awaitMetricProbe({ metricController.state == .idle }, seconds: 5)) {
                            failures.append("metric-tail successor never finished after barrier release")
                        }
                        let held = sink.outcomes(from: metricBefore)
                        if held.count != 2 || metricHoldIDs.count != 2
                            || held.first?.holdID != metricHoldIDs[0]
                            || held.first?.result != .cancelled
                            || held.last?.holdID != metricHoldIDs[1]
                            || held.last?.result != .inserted
                            || metricController.latestDelivery?.id != metricHoldIDs[1]
                            || metricOutputCount != 2 {
                            failures.append("metric-tail held identities, outcomes or final delivery were incorrect")
                        }
                    }
                    // Unconditional unwind if the successor's start itself failed.
                    metricGate.release()
                    if metricController.state.isActive { metricController.cancelDictation() }
                }
            }


            // D-01b g. Every hold started filed exactly one outcome: no path reports
            // twice, and no path loses a hold without a row.
            if sink.count != holdsStarted {
                failures.append("holds started \(holdsStarted) but \(sink.count) outcome row(s) were filed")
            }

            for failure in failures { writeSelfTest("  DICTATION_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                ? "DICTATION_OK: every hold came back to idle"
                : "DICTATION_FAILED: \(failures.count) problem(s)")
            SelfTest.requestTermination()
        }
    }

    /// Checks the rules behind selecting and deleting several transcriptions at once.
    ///
    /// The clicking itself cannot be tested — Next Notes is blocked from UI automation on this
    /// machine — so what is asserted here is every rule that behaviour rests on.
    static func selectionPolicyFailures() -> [String] {
        var failures: [String] = []

        let a = DictationRun(date: .now, engine: "e", audioSeconds: 1, processSeconds: 1, text: "first")
        let b = DictationRun(date: .now, engine: "e", audioSeconds: 1, processSeconds: 1, text: "second")
        let c = DictationRun(date: .now, engine: "e", audioSeconds: 1, processSeconds: 1, text: "third")
        let runs = [a, b, c]

        // One row is not worth a dialog; several are, because there is no undo.
        if DictationSelectionPolicy.needsConfirmation([a.id]) {
            failures.append("deleting one transcription asked for confirmation")
        }
        if !DictationSelectionPolicy.needsConfirmation([a.id, b.id]) {
            failures.append("deleting two transcriptions did not ask for confirmation")
        }

        // A Set has no order, so a multi-row copy has to take the list's.
        let copied = DictationSelectionPolicy.copyText(for: [c.id, a.id], from: runs)
        if copied != "first\n\nthird" {
            failures.append("copying two transcriptions gave \(copied.debugDescription), "
                            + "not the two in list order")
        }
        if !DictationSelectionPolicy.copyText(for: [], from: runs).isEmpty {
            failures.append("copying nothing produced text")
        }

        // A row can be deleted out from under the selection.
        let pruned = DictationSelectionPolicy.pruned([a.id, b.id], existing: [a, c])
        if pruned != [a.id] {
            failures.append("a selection holding a deleted transcription was not pruned")
        }

        return failures
    }

    /// `--selftest-calls` — what Core Audio says is holding the microphone and the speakers
    /// right now, and every rule `CallPolicy` applies to it.
    ///
    /// The table is the half a person reads: start a Zoom call and it should show Zoom with
    /// both flags; dictate and it should show Next Notes with input only. The assertions are
    /// the half a machine reads, and they are the reason `CallPolicy` is a separate file —
    /// the Core Audio subscription needs a real call to exercise it, the rules do not.
    ///
    /// Reads only. Nothing here starts the detector, so no listener is installed, nothing is
    /// armed and nothing is written.
    func runCallsSelfTest() {
        Task { @MainActor in
            let processes = CallDetector.audioProcesses()
            let ownPID = getpid()

            if processes.isEmpty {
                writeSelfTest("  no process is holding input or output")
            }
            for process in processes.sorted(by: { $0.pid < $1.pid }) {
                let flags = [
                    process.isRunningInput ? "input" : nil,
                    process.isRunningOutput ? "output" : nil,
                ].compactMap { $0 }.joined(separator: "+")
                let verdict = CallPolicy.isCall(process, ownPID: ownPID) ? "call" : "not a call"
                // Whether it earns a row in the Meetings tab's app list, which is a
                // different question: that list wants the microphone alone, and wants a
                // bundle id to key the answer to.
                let listed = CallPolicy.isMicrophoneApp(process, ownPID: ownPID)
                    ? "listed in Settings" : "not listed"
                writeSelfTest("""
                      pid \(process.pid) \(flags) — \(process.name) \
                    [\(process.bundleID ?? "no bundle id")] → \(verdict), \(listed)
                    """)
                if let reported = process.reportedBundleID {
                    writeSelfTest(
                        "  pid \(process.pid) reported \(reported) → owner "
                            + "\(process.bundleID ?? "no bundle id")"
                    )
                }
            }
            let ownerScore = Self.ownerTableResults()
            writeSelfTest("  owner table: \(ownerScore.passed)/\(ownerScore.total)")
            if let candidate = CallPolicy.candidate(in: processes, ownPID: ownPID, preferring: nil) {
                writeSelfTest("  live verdict: \(candidate.name) is on a call")
            } else {
                writeSelfTest("  live verdict: nobody is on a call")
            }

            // What the arming half would do with the machine as it stands. The microphone
            // line covers your own half of a call. The far end rides on the system-audio
            // tap, which has no query API at all, so it is reported as unreadable rather
            // than guessed at — `--selftest-systemaudio` is the only thing that can answer,
            // and only while something is playing.
            let readiness = CallPolicy.RecordingReadiness(hasMicrophone: Permissions.hasMicrophone)
            writeSelfTest("""
                  microphone grant: \(readiness.hasMicrophone ? "yes" : "no") — \
                system audio: not readable, run --selftest-systemaudio with audio playing
                """)
            writeSelfTest("""
                  settings: detection \
                \(Settings.shared.callDetectionEnabled ? "on" : "off"), \
                auto-record \(Settings.shared.callDetectionAutoRecord ? "on" : "off"), \
                \(Settings.shared.callAppAnswers.count) per-app answer(s), \
                \(Settings.shared.callAppsSeen.count) app(s) seen using the microphone
                """)
            for (bundleID, name) in Settings.shared.callAppsSeen.sorted(by: { $0.value < $1.value }) {
                let effective = CallPolicy.effectiveAnswer(
                    forApp: bundleID,
                    autoRecord: Settings.shared.callDetectionAutoRecord,
                    stored: Settings.shared.callAnswer(forApp: bundleID)
                )
                writeSelfTest("  \(name) [\(bundleID)] → \(effective.displayName.lowercased())")
            }
            let live = CallPolicy.armDecision(
                enabled: Settings.shared.callDetectionEnabled,
                answer: nil,
                readiness: readiness,
                meetings: MeetingStore.shared.meetings.compactMap { meeting in
                    guard !meeting.isDetectedCall,
                          meeting.status == .armed || meeting.status.isActive else { return nil }
                    return CallPolicy.MeetingWindow(
                        isActive: meeting.status.isActive,
                        start: meeting.start,
                        end: meeting.end
                    )
                },
                now: Date()
            )
            switch live {
            case .arm: writeSelfTest("  a call detected right now would arm and ask")
            case .attach: writeSelfTest("  a call detected right now would attach to a meeting already in hand")
            case .decline(let reason): writeSelfTest("  a call detected right now would be declined — \(reason.explanation)")
            }

            let failures = Self.callPolicyFailures()
            for failure in failures { writeSelfTest("  CALLS_WRONG: \(failure)") }
            if failures.isEmpty {
                writeSelfTest("""
                    CALLS_OK: \(processes.count) process(es) holding audio, \
                    own pid \(ownPID), rules behave
                    """)
            } else {
                writeSelfTest("CALLS_FAILED: \(failures.count) rule(s) wrong")
            }
            SelfTest.requestTermination()
        }
    }

    /// Every `CallPolicy` rule stated as a case, with fabricated processes so the answers do
    /// not depend on what happens to be running. Returns the ones that came out wrong.
    static func callPolicyFailures() -> [String] {
        var failures: [String] = []
        let ownPID: pid_t = 501

        func process(
            _ pid: pid_t,
            _ bundleID: String?,
            input: Bool,
            output: Bool
        ) -> CallPolicy.AudioProcess {
            CallPolicy.AudioProcess(
                pid: pid,
                bundleID: bundleID,
                reportedBundleID: nil,
                name: bundleID ?? "pid \(pid)",
                isRunningInput: input,
                isRunningOutput: output
            )
        }

        // The both-flags rule, which is the whole discriminator.
        let zoom = process(900, "us.zoom.xos", input: true, output: true)
        let dictating = process(901, "com.apple.TextEdit", input: true, output: false)
        let watching = process(902, "com.apple.Safari", input: false, output: true)
        if !CallPolicy.isCall(zoom, ownPID: ownPID) {
            failures.append("a process holding both the microphone and the speakers is not a call")
        }
        if CallPolicy.isCall(dictating, ownPID: ownPID) {
            failures.append("a microphone-only process counted as a call")
        }
        if CallPolicy.isCall(watching, ownPID: ownPID) {
            failures.append("a speakers-only process counted as a call")
        }

        // Self-exclusion, by pid and by identifier.
        let ourselves = process(ownPID, AppIdentity.bundleIdentifier, input: true, output: true)
        if CallPolicy.isCall(ourselves, ownPID: ownPID) {
            failures.append("Next Notes's own process counted as a call")
        }
        let ourHelper = process(903, AppIdentity.bundleIdentifier, input: true, output: true)
        if CallPolicy.isCall(ourHelper, ownPID: ownPID) {
            failures.append("a second Next Notes process counted as a call")
        }

        // The daemon denylist. `corespeechd` was measured holding the microphone with no
        // call in progress, repeatedly.
        let coreSpeech = process(904, "com.apple.CoreSpeech", input: true, output: true)
        if CallPolicy.isCall(coreSpeech, ownPID: ownPID) {
            failures.append("com.apple.CoreSpeech counted as a call")
        }

        // Measured 2026-10-06: Wispr Flow held input and output during dictation,
        // causing the detector to arm a meeting although no call was in progress.
        let wispr = process(799, "com.electron.wispr-flow", input: true, output: true)
        if CallPolicy.isCall(wispr, ownPID: ownPID) {
            failures.append("Wispr Flow dictation counted as a call")
        }
        if CallPolicy.isMicrophoneApp(wispr, ownPID: ownPID) {
            failures.append("Wispr Flow dictation was offered a call-recording answer")
        }
        if CallPolicy.candidate(in: [wispr, zoom], ownPID: ownPID, preferring: nil)?.pid
            != zoom.pid {
            failures.append("Wispr Flow displaced a real conferencing call")
        }
        var wisprState = CallPolicy.DebounceState.quiet
        for _ in 0..<3 {
            let candidate = CallPolicy.candidate(
                in: [wispr], ownPID: ownPID, preferring: wisprState.subject?.pid
            )
            wisprState = CallPolicy.next(
                wisprState, observing: candidate, elapsed: CallPolicy.onThreshold
            )
        }
        if wisprState.call != nil {
            failures.append("Wispr Flow alone reached the settled call that arms a meeting")
        }

        // A process with no bundle id at all — `afplay` had none — must still be judged on
        // its flags rather than dropped for being anonymous.
        let anonymous = process(905, nil, input: true, output: true)
        if !CallPolicy.isCall(anonymous, ownPID: ownPID) {
            failures.append("a process with no bundle id was refused for having none")
        }

        // Picking one out of a crowd.
        let crowd = [watching, coreSpeech, zoom, dictating, ourselves]
        if CallPolicy.candidate(in: crowd, ownPID: ownPID, preferring: nil)?.pid != zoom.pid {
            failures.append("the only real call in the list was not the one picked")
        }
        if CallPolicy.candidate(in: [watching, dictating], ownPID: ownPID, preferring: nil) != nil {
            failures.append("a candidate was found where nothing holds both flags")
        }
        let second = process(800, "net.whatsapp.WhatsApp", input: true, output: true)
        if CallPolicy.candidate(in: [second, zoom], ownPID: ownPID, preferring: zoom.pid)?.pid
            != zoom.pid {
            failures.append("a live call lost its place to another process that also qualified")
        }
        if CallPolicy.candidate(in: [second, zoom], ownPID: ownPID, preferring: nil)?.pid
            != second.pid {
            failures.append("the candidate with no incumbent was not the deterministic one")
        }

        // The debounce machine, driven through more than a minute of behaviour instantly.
        let step = CallPolicy.onThreshold / 2
        var state = CallPolicy.next(.quiet, observing: zoom, elapsed: step)
        if state.call != nil {
            failures.append("a call was announced the instant it was first seen")
        }
        state = CallPolicy.next(state, observing: zoom, elapsed: step / 2)
        if state.call != nil {
            failures.append("a call was announced before it held for onThreshold")
        }
        state = CallPolicy.next(state, observing: zoom, elapsed: CallPolicy.onThreshold)
        guard case .live(let settled) = state, settled.pid == zoom.pid else {
            failures.append("a call that held for onThreshold never settled")
            return failures
        }

        // The measured flicker: gone for a sample, back the next one, and the call never
        // stopped as far as the rest of the app is concerned.
        var flicker = CallPolicy.next(state, observing: nil, elapsed: step)
        if flicker.call?.pid != zoom.pid {
            failures.append("a live call ended on the first sample that missed it")
        }
        flicker = CallPolicy.next(flicker, observing: zoom, elapsed: step)
        if case .live = flicker {} else {
            failures.append("a call that came back after a flicker had to earn its threshold again")
        }

        // The same flicker with somebody else in the same call. Fathom is deliberately not
        // on the denylist and a browser tab beside a Zoom window behaves the same way, so
        // two processes holding both flags at once is the ordinary case rather than the
        // exotic one — and the sample where Zoom's input drops must not become a handover.
        let fathom = process(400, "video.fathom.electron", input: true, output: true)
        let zoomFlickering = process(zoom.pid, "us.zoom.xos", input: false, output: true)
        if CallPolicy.candidate(
            in: [fathom, zoomFlickering], ownPID: ownPID, preferring: zoom.pid
        ) != nil {
            failures.append("a live call whose flag flickered was answered with another process")
        }
        var crowded = CallPolicy.next(state, observing: fathom, elapsed: step)
        if crowded.call?.pid != zoom.pid {
            failures.append("a live call was dropped for another process that also qualified")
        }
        crowded = CallPolicy.next(crowded, observing: zoom, elapsed: step)
        if crowded != .live(zoom) {
            failures.append("a live call did not come back from a flicker beside a second call")
        }

        // The newcomer's turn still comes — after the call it was beside has really gone,
        // which is the wait this costs and the only thing it costs.
        var handover = CallPolicy.next(state, observing: fathom, elapsed: CallPolicy.offThreshold)
        handover = CallPolicy.next(handover, observing: fathom, elapsed: CallPolicy.offThreshold)
        if handover != .quiet {
            failures.append("a live call never faded out while another process qualified")
        }
        handover = CallPolicy.next(handover, observing: fathom, elapsed: CallPolicy.onThreshold)
        handover = CallPolicy.next(handover, observing: fathom, elapsed: CallPolicy.onThreshold)
        if handover.call?.pid != fathom.pid {
            failures.append("a second call never settled once the first had faded out")
        }

        // And a call that really is over.
        var ending = CallPolicy.next(state, observing: nil, elapsed: CallPolicy.offThreshold)
        if ending.call == nil {
            failures.append("a call ended before it had been gone for offThreshold")
        }
        ending = CallPolicy.next(ending, observing: nil, elapsed: CallPolicy.offThreshold)
        if ending.call != nil {
            failures.append("a call that had been gone for offThreshold was still reported")
        }

        // A candidate that never settled leaves nothing to fade out.
        let abandoned = CallPolicy.next(
            CallPolicy.next(.quiet, observing: zoom, elapsed: step),
            observing: nil,
            elapsed: step
        )
        if abandoned != .quiet {
            failures.append("a candidate that never settled was faded out instead of dropped")
        }

        failures.append(contentsOf: callArmingFailures())
        failures.append(contentsOf: callOwnerFailures())
        return failures
    }

    /// Phase 2's rules: correlation with a meeting already in hand, the recording grant, and
    /// ask-versus-record. Fabricated throughout, so the answers do not depend on what is on
    /// the machine's calendar or which permissions it happens to hold.
    static func callArmingFailures() -> [String] {
        var failures: [String] = []
        let now = Date()
        let granted = CallPolicy.RecordingReadiness(hasMicrophone: true)
        let denied = CallPolicy.RecordingReadiness(hasMicrophone: false)

        func decide(
            enabled: Bool = true,
            answer: CallPolicy.AppAnswer? = nil,
            readiness: CallPolicy.RecordingReadiness = granted,
            meetings: [CallPolicy.MeetingWindow] = []
        ) -> CallPolicy.ArmDecision {
            CallPolicy.armDecision(
                enabled: enabled,
                answer: answer,
                readiness: readiness,
                meetings: meetings,
                now: now
            )
        }

        // Nothing in hand and every switch on: the ordinary case.
        if decide() != .arm {
            failures.append("a detected call with nothing in its way did not arm")
        }
        if decide(enabled: false) != .decline(.detectionOff) {
            failures.append("a call was armed with detection switched off")
        }
        if decide(answer: .never) != .decline(.appNever) {
            failures.append("a call was armed for an app set never to record")
        }

        // The grant guard. Detection needs no permission; recording does, and a call armed
        // without it is a recording that cannot happen.
        if decide(readiness: denied) != .decline(.noMicrophone) {
            failures.append("a call was armed with no Microphone grant")
        }
        if decide(answer: .always, readiness: denied) != .decline(.noMicrophone) {
            failures.append("an always-record app got past the missing Microphone grant")
        }

        // Calendar correlation. A Zoom call that is on the calendar must produce exactly one
        // meeting, so anything already armed or recording over this stretch of clock wins.
        let recording = CallPolicy.MeetingWindow(
            isActive: true,
            start: now.addingTimeInterval(-30 * 60),
            end: now.addingTimeInterval(-25 * 60)
        )
        if decide(meetings: [recording]) != .attach {
            failures.append("a call detected during a live recording tried to start a second one")
        }
        let armed = CallPolicy.MeetingWindow(
            isActive: false,
            start: now.addingTimeInterval(60),
            end: now.addingTimeInterval(30 * 60)
        )
        if decide(meetings: [armed]) != .attach {
            failures.append("a call detected next to an armed meeting was armed a second time")
        }
        let joinedEarly = CallPolicy.MeetingWindow(
            isActive: false,
            start: now.addingTimeInterval(CallPolicy.correlationWindow / 2),
            end: now.addingTimeInterval(CallPolicy.correlationWindow / 2 + 30 * 60)
        )
        if decide(meetings: [joinedEarly]) != .attach {
            failures.append("a call joined before its meeting's start time was not correlated with it")
        }
        let unrelated = CallPolicy.MeetingWindow(
            isActive: false,
            start: now.addingTimeInterval(4 * 60 * 60),
            end: now.addingTimeInterval(5 * 60 * 60)
        )
        if decide(meetings: [unrelated]) != .arm {
            failures.append("a call attached itself to a meeting hours away")
        }
        let over = CallPolicy.MeetingWindow(
            isActive: false,
            start: now.addingTimeInterval(-3 * 60 * 60),
            end: now.addingTimeInterval(-2 * 60 * 60)
        )
        if decide(meetings: [over]) != .arm {
            failures.append("a call attached itself to a meeting that finished hours ago")
        }
        // Refusing the app is the user's answer and outranks correlation, which is only ever
        // the app guessing that two things are the same thing.
        if decide(answer: .never, meetings: [recording]) != .decline(.appNever) {
            failures.append("an app set never to record was overruled by a meeting already running")
        }

        // Ask versus record. The default is to ask, and that is a consent decision.
        if CallPolicy.recordsWithoutAsking(
            bundleID: "us.zoom.xos", autoRecord: false, answer: nil
        ) {
            failures.append("a detected call recorded itself without being asked to")
        }
        if !CallPolicy.recordsWithoutAsking(
            bundleID: "us.zoom.xos", autoRecord: true, answer: nil
        ) {
            failures.append("auto-record was switched on and the call still only asked")
        }
        if !CallPolicy.recordsWithoutAsking(
            bundleID: "us.zoom.xos", autoRecord: false, answer: .always
        ) {
            failures.append("an app set to always record still only asked")
        }
        if CallPolicy.recordsWithoutAsking(
            bundleID: "net.whatsapp.WhatsApp", autoRecord: true, answer: .never
        ) {
            failures.append("an app-level refusal lost to the global auto-record switch")
        }
        // R1: a browser holding both flags might be a Meet call and might be anything.
        if CallPolicy.recordsWithoutAsking(
            bundleID: "com.google.Chrome", autoRecord: true, answer: .always
        ) {
            failures.append("a plain browser tab was recorded without being asked about")
        }
        // The Meet web app carries its own identifier, so the precise case stays precise.
        if !CallPolicy.recordsWithoutAsking(
            bundleID: "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
            autoRecord: true,
            answer: nil
        ) {
            failures.append("the Google Meet web app was treated as an ordinary browser tab")
        }

        // The synthesised event, which is what makes the whole arm / skip / island path
        // reusable. Two calls in the same app are two events; one call is one event however
        // often it is looked at.
        let call = CallDetector.CallActivity(
            bundleID: "us.zoom.xos",
            pid: 910,
            displayName: "zoom.us",
            since: now,
            hasInput: true,
            hasOutput: true
        )
        let event = CallDetector.event(for: call)
        if event.providerID != .detectedCall {
            failures.append("a detected call was not marked as coming from the detector")
        }
        if event.id != CallDetector.event(for: call).id {
            failures.append("the same call produced two different events")
        }
        var later = call
        later.since = now.addingTimeInterval(3600)
        if event.id == CallDetector.event(for: later).id {
            failures.append("two separate calls in one app shared an event id")
        }
        if !CalendarProviderID.calendars.isEmpty,
           CalendarProviderID.calendars.contains(.detectedCall) {
            failures.append("the detector was listed as a calendar provider")
        }

        failures.append(contentsOf: callAppListFailures())
        return failures
    }

    /// Phase 3's rules: which apps reach the settings list, and what the three-way answer
    /// on each row means. The list is the half of this feature a person operates, and every
    /// way it can lie is a rule here.
    static func callAppListFailures() -> [String] {
        var failures: [String] = []
        let ownPID: pid_t = 501

        func process(_ pid: pid_t, _ bundleID: String?, input: Bool, output: Bool)
        -> CallPolicy.AudioProcess {
            CallPolicy.AudioProcess(
                pid: pid,
                bundleID: bundleID,
                reportedBundleID: nil,
                name: bundleID ?? "pid \(pid)",
                isRunningInput: input,
                isRunningOutput: output
            )
        }

        // What earns a row. The microphone alone is enough — the point of the list is to be
        // answerable before the first call in an app, not after it.
        if !CallPolicy.isMicrophoneApp(
            process(920, "us.zoom.xos", input: true, output: false), ownPID: ownPID
        ) {
            failures.append("an app holding the microphone was not offered a per-app answer")
        }
        if CallPolicy.isMicrophoneApp(
            process(921, "com.apple.Music", input: false, output: true), ownPID: ownPID
        ) {
            failures.append("an app that only plays audio was listed as a microphone app")
        }
        if CallPolicy.isMicrophoneApp(
            process(ownPID, AppIdentity.bundleIdentifier, input: true, output: true),
            ownPID: ownPID
        ) {
            failures.append("Next Notes listed itself as an app to answer for")
        }
        if CallPolicy.isMicrophoneApp(
            process(922, "com.apple.CoreSpeech", input: true, output: true), ownPID: ownPID
        ) {
            failures.append("a system speech daemon was offered as an app to answer for")
        }
        // Answers are stored against the app. A pid names a different program next reboot,
        // so an anonymous process gets no row rather than a row that goes stale.
        if CallPolicy.isMicrophoneApp(
            process(923, nil, input: true, output: true), ownPID: ownPID
        ) {
            failures.append("a process with no bundle id was given a per-app answer")
        }

        // R1, the ambiguous browser. "Always record" is not on offer, because
        // `recordsWithoutAsking` would refuse to honour it.
        if CallPolicy.availableAnswers(forApp: "com.google.Chrome").contains(.always) {
            failures.append("a browser was offered Always record")
        }
        if !CallPolicy.availableAnswers(forApp: "com.google.Chrome").contains(.never) {
            failures.append("a browser could not be refused")
        }
        if CallPolicy.availableAnswers(
            forApp: "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan"
        ) != CallPolicy.AppAnswer.allCases {
            failures.append("the Google Meet web app was restricted like a plain browser tab")
        }

        // What a row shows. An app nobody has answered for shows what the global switch
        // does to it, which is the only honest thing a control can say.
        func effective(_ bundleID: String, autoRecord: Bool, stored: CallPolicy.AppAnswer?)
        -> CallPolicy.AppAnswer {
            CallPolicy.effectiveAnswer(forApp: bundleID, autoRecord: autoRecord, stored: stored)
        }
        if effective("us.zoom.xos", autoRecord: false, stored: nil) != .ask {
            failures.append("an unanswered app read as something other than Ask with auto-record off")
        }
        if effective("us.zoom.xos", autoRecord: true, stored: nil) != .always {
            failures.append("an unanswered app read as Ask while auto-record was on")
        }
        if effective("us.zoom.xos", autoRecord: true, stored: .never) != .never {
            failures.append("an app answered Never read as recording anyway")
        }
        if effective("com.google.Chrome", autoRecord: true, stored: nil) != .ask {
            failures.append("a browser read as recording by itself")
        }
        if effective("com.google.Chrome", autoRecord: false, stored: .always) != .ask {
            failures.append("a browser reported an Always it would not honour")
        }

        // The state a `Bool?` could not hold, and the reason the storage changed: ask about
        // this one app while everything else records itself.
        if CallPolicy.recordsWithoutAsking(
            bundleID: "us.zoom.xos", autoRecord: true, answer: .ask
        ) {
            failures.append("an app answered Ask recorded itself because the global switch was on")
        }

        return failures
    }

    /// M-02: the installed apps the owner table resolves against. A fixture map, not a
    /// probe: the point is what the rule does with a known path, not what happens to be
    /// in `/Applications` on the machine running the test.
    static let ownerTableBundleIDs: [String: String] = [
        "/Applications/Google Chrome.app": "com.google.Chrome",
        "/Applications/Cursor.app": "com.todesktop.230313mzl4w4u92",
        "/Applications/Firefox.app": "org.mozilla.firefox",
        "/Users/owner/Applications/Chrome Apps.localized/Google Meet.app":
            "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
    ]

    /// M-02: the 8 helper-to-owner resolutions the target promises at 100 %.
    static let ownerTableCases: [(reported: String?, path: String?, expected: String?)] = [
        (
            "com.google.Chrome.helper",
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/146.0.0.0/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            "com.google.Chrome"
        ),
        (
            "com.google.Chrome.helper",
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/146.0.0.0/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
            "com.google.Chrome"
        ),
        (
            "com.todesktop.230313mzl4w4u92.helper",
            "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper",
            "com.todesktop.230313mzl4w4u92"
        ),
        (
            "org.mozilla.firefox",
            "/Applications/Firefox.app/Contents/MacOS/plugin-container.app/Contents/MacOS/plugin-container",
            "org.mozilla.firefox"
        ),
        (
            "com.apple.avconferenced",
            "/usr/libexec/avconferenced",
            "com.apple.avconferenced"
        ),
        (
            "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "/Users/owner/Applications/Chrome Apps.localized/Google Meet.app/Contents/MacOS/app_mode_loader",
            "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan"
        ),
        ("com.google.Chrome", nil, "com.google.Chrome"),
        (
            "com.unknown.helper",
            "/Applications/Unknown.app/Contents/MacOS/Unknown Helper",
            "com.unknown.helper"
        ),
    ]

    /// Grades the owner table, so the live run can print the passed/total score beside
    /// `CALLS_OK`. Pure and instant; the fake map above is the whole world it sees.
    static func ownerTableResults() -> (passed: Int, total: Int, failures: [String]) {
        var failures: [String] = []
        var passed = 0
        for (index, entry) in ownerTableCases.enumerated() {
            let actual = AudioProcessOwner.owner(
                reportedBundleID: entry.reported,
                executablePath: entry.path,
                bundleIDAt: { ownerTableBundleIDs[$0] }
            )
            if actual == entry.expected {
                passed += 1
            } else {
                failures.append(
                    "owner table case \(index) (\(entry.reported ?? "nil")) resolved to "
                        + "\(actual ?? "nil"), expected \(entry.expected ?? "nil")"
                )
            }
        }
        return (passed, ownerTableCases.count, failures)
    }

    /// M-02's rules: helper processes resolve to their owning app before any policy runs,
    /// `replayd` is never a call, helper-keyed answers migrate once, and WebKit engine
    /// processes are ask-only. Fabricated throughout, like every other list here.
    static func callOwnerFailures() -> [String] {
        var failures: [String] = []

        // a. The path rule: the outermost `.app` scanning from the root.
        let pathCases: [(path: String, expected: String?)] = [
            (
                "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/146.0.0.0/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
                "/Applications/Google Chrome.app"
            ),
            (
                "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/146.0.0.0/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)",
                "/Applications/Google Chrome.app"
            ),
            (
                "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper",
                "/Applications/Cursor.app"
            ),
            (
                "/Applications/Firefox.app/Contents/MacOS/plugin-container.app/Contents/MacOS/plugin-container",
                "/Applications/Firefox.app"
            ),
            ("/usr/libexec/avconferenced", nil),
            (
                "/Users/owner/Applications/Chrome Apps.localized/Google Meet.app/Contents/MacOS/app_mode_loader",
                "/Users/owner/Applications/Chrome Apps.localized/Google Meet.app"
            ),
        ]
        for entry in pathCases {
            let actual = AudioProcessOwner.outermostAppPath(executablePath: entry.path)
            if actual != entry.expected {
                failures.append(
                    "outermostAppPath(\(entry.path)) is \(actual ?? "nil"), "
                        + "expected \(entry.expected ?? "nil")"
                )
            }
        }

        // b. The 8-case owner table.
        let ownerResults = ownerTableResults()
        failures.append(contentsOf: ownerResults.failures)

        // c. A resolved Chrome helper is a browser: Ask/Never only, never unasked.
        let chromeOwner = AudioProcessOwner.owner(
            reportedBundleID: "com.google.Chrome.helper",
            executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/146.0.0.0/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            bundleIDAt: { ownerTableBundleIDs[$0] }
        ) ?? "com.google.Chrome.helper"
        if CallPolicy.availableAnswers(forApp: chromeOwner).contains(.always) {
            failures.append("a resolved Chrome helper was offered Always record")
        }
        if CallPolicy.recordsWithoutAsking(bundleID: chromeOwner, autoRecord: true, answer: nil) {
            failures.append("a resolved Chrome helper recorded without being asked about")
        }

        // d. Screen recording is never a call and never an app-list row.
        let replayd = CallPolicy.AudioProcess(
            pid: 930,
            bundleID: "com.apple.replayd",
            reportedBundleID: nil,
            name: "replayd",
            isRunningInput: true,
            isRunningOutput: true
        )
        if CallPolicy.isCall(replayd, ownPID: 501) {
            failures.append("com.apple.replayd counted as a call")
        }
        if CallPolicy.isMicrophoneApp(replayd, ownPID: 501) {
            failures.append("com.apple.replayd was listed as an app to answer for")
        }

        // e. Migration over this Mac's real dictionaries, copied as literals.
        let answers: [String: String] = [
            "com.google.Chrome.helper": "ask",
            "com.google.Chrome.helper.renderer": "always",
            "com.apple.replayd": "ask",
            "com.openai.codex.helper": "ask",
            "com.todesktop.230313mzl4w4u92": "always",
            "com.todesktop.230313mzl4w4u92.helper": "never",
            "net.whatsapp.WhatsApp": "ask",
        ]
        let seen: [String: String] = [
            "com.google.Chrome.helper": "Google Chrome Helper",
            "com.apple.replayd": "replayd",
        ]
        // Codex has no installed owner here; Chrome and Cursor do.
        let installed: (String) -> Bool = {
            ["com.google.Chrome", "com.todesktop.230313mzl4w4u92"].contains($0)
        }
        let migrated = AudioProcessOwner.migrate(
            answers: answers, seen: seen, installedApp: installed
        )
        if migrated.answers["com.google.Chrome"] != "ask" {
            failures.append("a Chrome helper answer did not move to com.google.Chrome as ask")
        }
        if migrated.answers["com.apple.replayd"] != nil {
            failures.append("com.apple.replayd kept an answer after migration")
        }
        if migrated.answers["com.openai.codex.helper"] != "ask" {
            failures.append("a helper with no installed owner was moved anyway")
        }
        if migrated.answers["com.todesktop.230313mzl4w4u92"] != "never" {
            failures.append("an always+never collision did not keep the more cautious answer")
        }
        if migrated.seen["com.google.Chrome"] != "Google Chrome" {
            failures.append("a Chrome helper seen-row did not move to com.google.Chrome")
        }
        if migrated.seen["com.apple.replayd"] != nil {
            failures.append("com.apple.replayd kept a seen-row after migration")
        }
        let twice = AudioProcessOwner.migrate(
            answers: migrated.answers, seen: migrated.seen, installedApp: installed
        )
        if twice.answers != migrated.answers || twice.seen != migrated.seen {
            failures.append("running the migration twice changed something")
        }

        // f. A WebKit engine process is ask-only: it could be Safari or any app's web view.
        if CallPolicy.recordsWithoutAsking(
            bundleID: "com.apple.WebKit.GPU", autoRecord: true, answer: .always
        ) {
            failures.append("a WebKit engine process recorded without being asked about")
        }

        return failures
    }

    func runIslandSelfTest() {
        Task { @MainActor in
            for screen in NSScreen.screens {
                let metrics = IslandGeometry.metrics(for: screen)
                let notch = IslandGeometry.notchWidth(of: screen)
                    .map { "\(Int($0))pt wide" } ?? "none"
                writeSelfTest("""
                      \(screen.localizedName): \(Int(screen.frame.width))x\
                    \(Int(screen.frame.height)) at \(Int(screen.frame.minX)),\
                    \(Int(screen.frame.minY)) — safe-area top \
                    \(Int(screen.safeAreaInsets.top))pt, notch \(notch)
                    """)
                writeSelfTest("""
                        \(metrics.hugsNotch ? "hugs the notch" : "floats below the menu bar"), \
                    collapsed \(Int(metrics.collapsedSize.width))x\
                    \(Int(metrics.collapsedSize.height)), expanded \
                    \(Int(metrics.expandedSize.width))x\(Int(metrics.expandedSize.height)), \
                    panel at \(Int(metrics.bounds.minX)),\(Int(metrics.bounds.minY))
                    """)
            }

            // The actual confined voice conductor is first, before older Island
            // fixtures or panel hosting can first-touch its diagnostic collaborators.
            var failures = await IslandVoiceOwnershipSelfTest.run()
            // Refused or undrained authored scope is not permission to enter
            // legacy default constructors or a mounted panel. Feature failures
            // still run every original consumer check below.
            if failures.contains(where: { $0.hasPrefix("island ownership: INPUT_INVALID") }) {
                for failure in failures { writeSelfTest("  ISLAND_WRONG: \(failure)") }
                writeSelfTest("ISLAND_FAILED: \(failures.count) rule(s) wrong")
                SelfTest.requestTermination()
                return
            }
            failures.append(contentsOf: await Self.islandStateFailures())
            failures.append(contentsOf: Self.islandViewFailures())
            failures.append(contentsOf: AgentWorkingCard.scriptedFourStepFailures())
            // The live dictation card: words open it, key-up keeps them under a stage label,
            // insertion closes it, and an open live card never takes a click.
            failures.append(contentsOf: await IslandLiveTextSelfTest.failures())
            failures.append(contentsOf: await IslandLiveTextSelfTest.bottomPanelFailures())

            // The one property this panel must never lose. A key island would take focus
            // away from the text field `TextInjector` is about to type into.
            let state = IslandState()
            let panel = IslandPanel(state: state)
            if panel.canBecomeKey { failures.append("the island panel can become key") }
            if panel.canBecomeMain { failures.append("the island panel can become main") }
            if panel.level.rawValue <= NSWindow.Level.statusBar.rawValue {
                failures.append("the island sits at or below the menu bar")
            }
            if !panel.ignoresMouseEvents {
                failures.append("a hidden island is taking mouse events")
            }

            // Actually put it on screen for a moment. Everything above this is arithmetic;
            // this is the part that fails when the hosting view, the frame or the tracking
            // loop is wrong, and none of it is visible from a terminal otherwise.
            state.announceNotesReady(Meeting(title: "Self-test", start: Date(), status: .done))
            try? await Task.sleep(for: .seconds(Self.islandSettle))
            if !panel.isVisible { failures.append("an island with something to say never appeared") }
            if panel.alphaValue < 0.99 {
                failures.append("a visible island never finished fading in")
            }
            if panel.ignoresMouseEvents {
                failures.append("an expanded island is ignoring the mouse it has buttons for")
            }
            // Compare against the screen the panel actually occupies — not
            // `screenUnderMouse()` at check time. On a multi-display desk the
            // pointer can move during the settle wait, and that would fail a
            // correctly placed island. Allow one point of rounding: Retina
            // frames often land a fraction off the pure arithmetic.
            let panelCenter = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(panelCenter) })
                ?? IslandGeometry.screenUnderMouse() {
                let expected = IslandGeometry.metrics(for: screen).bounds
                let dx = abs(panel.frame.minX - expected.minX)
                let dy = abs(panel.frame.minY - expected.minY)
                let dw = abs(panel.frame.width - expected.width)
                let dh = abs(panel.frame.height - expected.height)
                if dx > 1 || dy > 1 || dw > 1 || dh > 1 {
                    let got = "\(Int(panel.frame.minX)),\(Int(panel.frame.minY)) \(Int(panel.frame.width))x\(Int(panel.frame.height))"
                    let want = "\(Int(expected.minX)),\(Int(expected.minY)) \(Int(expected.width))x\(Int(expected.height))"
                    failures.append(
                        "the island is not where its own geometry puts it (got \(got); expected \(want) on \(screen.localizedName))"
                    )
                }
            } else {
                failures.append("the island is on no screen")
            }
            state.dismissNotice()
            try? await Task.sleep(for: .seconds(Self.islandSettle))
            if panel.isVisible { failures.append("an island with nothing to say stayed up") }

            for failure in failures { writeSelfTest("  ISLAND_WRONG: \(failure)") }
            if failures.isEmpty {
                writeSelfTest("""
                    ISLAND_OK: \(NSScreen.screens.count) display(s), \
                    \(IslandGeometry.hasNotch ? "notched" : "no notch"), \
                    placement \(Settings.shared.hudPlacement.rawValue), state machine behaves
                    """)
            } else {
                writeSelfTest("ISLAND_FAILED: \(failures.count) rule(s) wrong")
            }
            SelfTest.requestTermination()
        }
    }

    /// Long enough for the observation hop, the fade and the order-out to have happened.
    static let islandSettle: TimeInterval = 1

    /// The island's priority rules, stated as cases. Returns the ones that came out wrong.
    /// P1-16 against the **real** gate, including the path that matters most: the Needle
    /// watcher's 180 s expiry, which today leaves a card holding its only slot while nothing
    /// on screen says it is there.
    ///
    /// Only `cancelPending(id:)` is used to end an ask. `respond(approved: true)` on a request
    /// whose tool exists would *execute* it, and a self-test must never do that — so the
    /// expiry is reproduced the way the watcher produces it, by cancelling the asker.
    @MainActor
    static func pendingApprovalGateFailures() async -> [String] {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }
        guard let tool = AgentToolRegistry.shared.tool(named: "schedule.list") else {
            return ["P1-16: the fixture tool is not registered"]
        }
        // Built the way `FunctionCallWatcher.request(for:tool:trigger:)` builds one, which is
        // `static` and pure — so this is the shape that actually reaches the gate, not a
        // convenient one.
        let request = PermissionRequest(
            toolID: tool.id, title: "Reminder for 9", detail: "Set a reminder", risk: tool.risk,
            arguments: [:], scope: .any, meetingID: nil, taskID: nil,
            trigger: .youSaid("set a reminder"))
        let ask = Task { _ = await PermissionGate.shared.ask(request) }
        // The gate presents synchronously on the main actor, so one turn of the loop is enough;
        // the second attempt waits so a slow machine does not read as a failure.
        for _ in 0..<40 where PermissionGate.shared.pending == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard let pending = PermissionGate.shared.pending else {
            ask.cancel()
            return failures + ["P1-16: ask() did not present the request"]
        }
        check("the gate presented a different request than it was asked",
              pending.id == request.id)
        let live = IslandState()
        live.dismissNotice()
        if case .pendingApproval(let proposal, let waiting) = live.kind {
            check("the badge shows a different proposal than the gate's",
                  proposal.id == request.id)
            check("the badge counted something other than the one pending",
                  waiting == 1)
        } else {
            failures.append("P1-16: a default IslandState() does not show a pending approval "
                + "(\(live.kind))")
        }
        // The watcher's expiry: the asker is cancelled, and the badge must go with it.
        ask.cancel()
        for _ in 0..<40 where PermissionGate.shared.pending != nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        check("cancelling the asker did not clear the gate", PermissionGate.shared.pending == nil)
        live.refresh()
        if case .pendingApproval = live.kind {
            failures.append("P1-16: the badge outlived the request it was showing")
        }
        return failures
    }

    static func islandStateFailures() async -> [String] {
        // P1-16's fixture: a pending-approval source a case can move, so the whole live-state
        // machine is driven without a real `PermissionGate.ask` — which would need a
        // continuation resumed by a person who is not there. The *real* gate is exercised
        // separately, in `pendingApprovalGateFailures` below, including the expiry that clears it.
        final class PendingBox: @unchecked Sendable {
            var value: (IslandProposal, Int)?
        }
        let box = PendingBox()
        let state = IslandState(pendingApproval: { box.value })
        var failures: [String] = []

        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        check("a fresh island is hidden", state.kind == .hidden)

        // --- P1-16: the approval outlives its notice -------------------------------
        let p = IslandProposal(
            id: "selftest-approval", title: "Send the deck to Ana", detail: "The deck is ready.",
            meetingID: nil)
        state.propose(p)
        check("the notice shows the card as a notice", state.kind == .agentProposal(p))
        box.value = (p, 1)
        // Stands in for the eight-second lapse.
        state.dismissNotice()
        check("an approval vanished when its notice lapsed",
              state.kind == .pendingApproval(p, waiting: 1))
        check("the pending badge opened by itself", state.isExpanded == false)
        check("the pending badge has no identity of its own",
              state.kind.identity == "pending:selftest-approval:1")
        state.isHovered = true
        check("hovering did not expand a pending badge", state.isExpanded)
        state.isHovered = false
        check("hovering left the badge collapsed again", state.isExpanded == false)
        check("hovering changed the badge's kind", state.kind == .pendingApproval(p, waiting: 1))
        box.value = (p, 2)
        state.refresh()
        check("a second request is not counted", state.kind == .pendingApproval(p, waiting: 2))
        check("the count did not change the badge's identity",
              state.kind.identity == "pending:selftest-approval:2")
        box.value = nil
        state.refresh()
        check("the badge did not clear when the gate emptied", state.kind != .pendingApproval(p, waiting: 2))
        check("the badge left the island showing something else",
              state.kind == .hidden || state.kind == .agentProposal(p))

        // The priority table, graded directly. `liveKind` cannot be driven into a pending
        // approval *and* a meeting session in one test, and the order is the whole decision.
        func winner(working: Bool = false, listening: Bool = false, dictating: Bool = false,
                    pending: Bool = false, recording: Bool = false) -> IslandState.LiveSource {
            IslandState.liveWinner(working: working, listening: listening, dictating: dictating,
                                   pending: pending, recording: recording)
        }
        check("a working agent loses to a pending approval",
              winner(working: true, pending: true) == .pendingApproval)
        check("listening wins over a pending approval",
              winner(listening: true, pending: true) == .listening)
        check("dictation wins over a pending approval",
              winner(dictating: true, pending: true) == .dictating)
        check("a pending approval wins over a recording",
              winner(pending: true, recording: true) == .pendingApproval)
        check("a working agent is a working agent when nothing is pending",
              winner(working: true) == .working)
        check("a recording is still a recording",
              winner(recording: true) == .recording)
        check("nothing live is nothing", winner() == .none)

        failures.append(contentsOf: await pendingApprovalGateFailures())
        check("a hidden island is not expanded", !state.isExpanded)

        let event = MeetingEvent(
            id: "selftest",
            providerID: .fake,
            title: "Self-test",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(1_860),
            attendees: ["Sam"],
            isOrganizerOrSelfAccepted: true,
            conferenceURL: URL(string: "https://meet.google.com/x"),
            calendarName: "Test",
            isAllDay: false
        )
        state.announceArmed(event)
        check("an armed meeting shows", state.kind == .meetingArmed(event))
        check("an armed meeting opens the island by itself", state.isExpanded)
        check("an armed meeting's card identity names it", state.cardIdentity == "armed:\(event.id)")
        state.clearArmed(event)
        check("answering an armed meeting takes it down", state.kind == .hidden)
        check("answering an armed meeting hides the card", state.cardIdentity == "hidden")

        let meeting = Meeting(title: "Self-test", start: Date(), status: .done)
        state.announceNotesReady(meeting)
        check(
            "finished notes show",
            state.kind == .notesReady(meetingID: meeting.id, title: meeting.title)
        )
        check("finished notes open the island by itself", state.isExpanded)
        state.dismissNotice()
        check("dismissing finished notes takes them down", state.kind == .hidden)
        check("dismissing finished notes hides the card", state.cardIdentity == "hidden")

        let proposal = IslandProposal(
            id: "selftest",
            title: "Send the notes",
            detail: "Email the action items to Sam.",
            meetingID: meeting.id
        )
        state.propose(proposal)
        check("an agent proposal shows", state.kind == .agentProposal(proposal))
        state.dismissNotice()

        // Readouts stay collapsed until the pointer arrives; questions do not wait for it.
        check("a readout stays collapsed", !IslandState.Kind.transcribing.demandsAttention)
        check("a recording readout stays collapsed", !IslandState.Kind.dictating(
            transcript: "", level: 0, isCapturing: true
        ).demandsAttention)
        check("a question opens itself", IslandState.Kind.notesReady(
            meetingID: meeting.id, title: ""
        ).demandsAttention)
        // The panel keys off identity, not Equatable: a louder buffer must not look like
        // a different card, or `present()` restarts the fade and the island blinks.
        check("a louder dictation is still dictating", IslandState.Kind.dictating(
            transcript: "a", level: 0.1, isCapturing: true
        ).identity == IslandState.Kind.dictating(
            transcript: "ab", level: 0.9, isCapturing: true
        ).identity)
        check("letting go is a different card", IslandState.Kind.dictating(
            transcript: "", level: 0, isCapturing: true
        ).identity != IslandState.Kind.dictating(
            transcript: "", level: 0, isCapturing: false
        ).identity)

        // An orb never replaces the red dot, it sits beside it: a recording — dictation
        // or a meeting — draws both. Only the orb half is visible from here; the dot is
        // `IslandView.badge`'s, and it is drawn while the microphone is open.
        check("a recording meeting weaves", IslandState.Kind.meetingRecording(
            elapsed: 0, micLevel: 0, systemLevel: 0
        ).orb == .weaving)
        check("dictation listens", IslandState.Kind.dictating(
            transcript: "", level: 0, isCapturing: true
        ).orb == .listening)
        // A held key and a finished one must not look the same. This is the island half of
        // the "it looks like it is still recording" report: while the engine works, the
        // island says so instead of going on listening.
        check("a finished hold stops listening", IslandState.Kind.dictating(
            transcript: "", level: 0, isCapturing: false
        ).orb == .working)
        check("transcribing works", IslandState.Kind.transcribing.orb == .working)
        check("summarizing composes", IslandState.Kind.summarizing(progress: nil).orb == .composing)

        // A recording with no session, and a listen with no reply, must still have words.
        // Reaching into MeetingController / AgentCaptureController from IslandView.content
        // is what SIGSEGV'd the process (`assumeIsolated` on a view-body getter).
        let bare = IslandState()
        bare.apply(.meetingRecording(elapsed: 0, micLevel: 0, systemLevel: 0))
        check("a recording with no session still titles itself", bare.cardTitle == "Recording")
        check(
            "a listen with a transcript uses it",
            bare.listeningDetail("hello") == "hello"
        )
        check("an empty listen still has a line", !bare.listeningDetail("").isEmpty)

        // M-06: a detected call's question outlives its 8 s notice as a collapsed pill
        // until the call ends or is answered. Title is the current `event.title` path;
        // the M-02 owner name arrives with that task.
        let callEvent = MeetingEvent(
            id: "selftest-call",
            providerID: .detectedCall,
            title: "WhatsApp call",
            start: Date().addingTimeInterval(-30),
            end: Date().addingTimeInterval(-30),
            attendees: [],
            isOrganizerOrSelfAccepted: true,
            conferenceURL: nil,
            calendarName: "WhatsApp",
            isAllDay: false
        )
        let callState = IslandState()
        callState.announceArmed(callEvent)
        check("a detected call shows its card", callState.kind == .meetingArmed(callEvent))
        check("a detected call card opens by itself", callState.isExpanded)
        callState.expireNotice()
        check("kind == .callQuestion", callState.kind == .callQuestion(callEvent))
        check("the call pill stays collapsed", !callState.isExpanded)
        check("the call pill breathes", callState.kind.orb == .breathing)
        check("the call pill asks nothing red", callState.cardTitle == callEvent.title)
        check(
            "the call pill does not demand attention",
            !IslandState.Kind.callQuestion(callEvent).demandsAttention
        )
        check(
            "the call pill identity names it",
            callState.cardIdentity == "call-question:\(callEvent.id)"
        )
        callState.isHovered = true
        check("hovering the call pill expands it", callState.isExpanded)
        callState.isHovered = false

        // b. A later notice covers the pill; when it goes away the question is back.
        callState.announceNotesReady(meeting)
        check(
            "notes cover the call pill",
            callState.kind == .notesReady(meetingID: meeting.id, title: meeting.title)
        )
        callState.dismissNotice()
        check("the call pill returns after notes", callState.kind == .callQuestion(callEvent))

        // c. Answering takes the pill down for good.
        callState.clearArmed(callEvent)
        check("answering a call takes the pill down", callState.kind == .hidden)
        check("answering a call forgets it", callState.armedCall == nil)

        // d. Calendar meetings get no pill: expiry leaves nothing behind.
        let calendarState = IslandState()
        calendarState.announceArmed(event)
        calendarState.expireNotice()
        check("a calendar card leaves no pill", calendarState.kind == .hidden)
        check("a calendar card is forgotten", calendarState.armedCall == nil)

        return failures
    }

    /// Evaluates `IslandView.body` for every card, including kinds that have no session
    /// and no agent. The crash was `content.getter` — a body that cannot be built must
    /// not print `ISLAND_OK`.
    @MainActor
    static func islandViewFailures() -> [String] {
        let floating = IslandGeometry.Metrics(
            bounds: NSRect(x: 0, y: 0, width: 400, height: 180),
            collapsedSize: CGSize(width: 200, height: 32),
            expandedSize: CGSize(width: 400, height: 180),
            notchWidth: 0,
            hugsNotch: false
        )
        let hugging = IslandGeometry.Metrics(
            bounds: NSRect(x: 0, y: 0, width: 400, height: 180),
            collapsedSize: CGSize(width: 200, height: 32),
            expandedSize: CGSize(width: 400, height: 180),
            notchWidth: 80,
            hugsNotch: true
        )

        let armed = MeetingEvent(
            id: "island-view",
            providerID: .fake,
            title: "Standup",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(1_860),
            attendees: ["Sam"],
            isOrganizerOrSelfAccepted: true,
            conferenceURL: nil,
            calendarName: "Test",
            isAllDay: false
        )
        let kinds: [IslandState.Kind] = [
            .hidden,
            .dictating(transcript: "hello", level: 0.4, isCapturing: true),
            .dictating(transcript: "", level: 0, isCapturing: false),
            .dictating(transcript: "hello", level: 0, isCapturing: false, isTidying: true),
            .meetingArmed(armed),
            .meetingRecording(elapsed: 12, micLevel: 0.2, systemLevel: 0),
            .transcribing,
            .diarizing(progress: 0.3),
            .summarizing(progress: nil),
            .notesReady(meetingID: UUID(), title: "Weekly"),
            .agentProposal(IslandProposal(
                id: "view",
                title: "Send",
                detail: "Email Sam.",
                meetingID: nil
            )),
            .agentListening(transcript: "", level: 0.1),
            .agentWorking(title: "Searching mail"),
            .agentReply("Done."),
            .problem("No microphone audio reached dictation."),
            // P1-16: the live approval badge, at both waiting counts, because "1 waiting" and
            // "2 waiting" are different layouts and a card that only ever renders the first is
            // a card that has never been checked in the state it spends most of its life in.
            .pendingApproval(IslandProposal(
                id: "view-pending",
                title: "Send the deck to Ana",
                detail: "Email Sam with the deck.",
                meetingID: nil
            ), waiting: 1),
            .pendingApproval(IslandProposal(
                id: "view-pending",
                title: "Send the deck to Ana",
                detail: "Email Sam with the deck.",
                meetingID: nil
            ), waiting: 3),
        ]

        var failures: [String] = []
        let state = IslandState()
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: floating.expandedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.close() }

        for metrics in [floating, hugging] {
            for kind in kinds {
                state.apply(kind)
                state.isHovered = true
                let hosting = NSHostingView(rootView: IslandView(state: state, metrics: metrics))
                hosting.frame = NSRect(origin: .zero, size: metrics.expandedSize)
                panel.contentView = hosting
                panel.layoutIfNeeded()
                hosting.layoutSubtreeIfNeeded()
                if hosting.bounds.isEmpty {
                    failures.append("\(kind.identity) hosted in an empty frame")
                }
            }
        }

        return failures
    }

    /// Builds every orb at both sizes and checks the frames are drawable and moving.
    ///
    /// The geometry is trigonometry over tuned constants, and the failure mode of getting it
    /// wrong is not a crash but a blank patch or a single dot in the corner — which nobody
    /// notices in a 20pt badge. This asks the four questions a screenshot would answer:
    /// are there dots, are they finite, are they inside the frame, and do they move.
    /// `--selftest-settings` — every Settings pane is reachable, every heading
    /// still contains U+0020, and no pane asks for more width than the narrowest host
    /// that can show it has. A toolbar `TabView` hid Integrations, Models and
    /// Permissions behind a chevron; a compact Settings frame cropped the form off;
    /// and a view-level minimum wider than the main window's detail column drew the
    /// form past the right edge of a narrow window, clipped. The visual companion is
    /// `--settings-sheet`, which renders each pane at the widths it meets.
    func runSettingsSelfTest() {
        Task { @MainActor in
            var failures = SettingsTab.catalogFailures()
            failures.append(contentsOf: Settings.shared.harnessPreferenceFailures())
            failures.append(contentsOf: SettingsTab.renderFailures(controller: controller))
            for tab in SettingsTab.allCases {
                let titleSpaces = SettingsTab.spaceCount(in: tab.title)
                let headingSpaces = SettingsTab.spaceCount(in: tab.heading)
                writeSelfTest(
                    "  \(tab.rawValue): title \(tab.title.debugDescription) "
                    + "(\(titleSpaces) U+0020) heading \(tab.heading.debugDescription) "
                    + "(\(headingSpaces) U+0020)"
                )
            }
            writeSelfTest(
                "  agent: title \(AgentView.headingTitle.debugDescription) "
                + "(\(SettingsTab.spaceCount(in: AgentView.headingTitle)) U+0020)"
            )
            writeSelfTest(
                "  tracking: eyebrow \(DS.Font.eyebrowTracking) word \(DS.Font.wordTracking)"
            )
            for failure in failures { writeSelfTest("  SETTINGS_WRONG: \(failure)") }
            if failures.isEmpty {
                writeSelfTest(
                    "SETTINGS_OK: \(SettingsTab.allCases.count) pane(s), "
                    + "Formatting listed, "
                    + "headings contain U+0020, each form built, profile captured, "
                    + "auto-send policy, every pane fits the narrowest host"
                )
            } else {
                writeSelfTest("SETTINGS_FAILED: \(failures.count) problem(s)")
            }
            SelfTest.requestTermination()
        }
    }

    func runOrbSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            let times: [Double] = [0, 0.37, 1.7, 9.2]

            for state in OrbGeometry.State.allCases {
                for inline in [true, false] {
                    let side = inline ? DS.Size.orbInline : DS.Size.orbLarge
                    let name = "\(state.rawValue) \(inline ? "inline" : "large")"
                    var frames: [[OrbGeometry.Dot]] = []
                    for time in times {
                        frames.append(
                            OrbGeometry.frame(for: state, size: side, time: time, inline: inline)
                        )
                    }

                    guard let first = frames.first, !first.isEmpty else {
                        failures.append("\(name) draws nothing")
                        continue
                    }
                    for dots in frames {
                        if dots.contains(where: {
                            !$0.x.isFinite || !$0.y.isFinite || !$0.radius.isFinite
                                || $0.radius <= 0 || $0.opacity < 0 || $0.opacity > 1
                        }) {
                            failures.append("\(name) produced an undrawable dot")
                            break
                        }
                    }
                    // Generously outside the box: several modes deliberately swell past the
                    // radius, and what matters is that nothing has flown off to infinity.
                    let bounds = CGRect(x: -side, y: -side, width: side * 3, height: side * 3)
                    if first.contains(where: { !bounds.contains(CGPoint(x: $0.x, y: $0.y)) }) {
                        failures.append("\(name) drew outside its frame")
                    }
                    // A frozen orb is the bug this catches: a mode whose time term was
                    // dropped renders perfectly and never moves.
                    let moved = zip(first, frames[2]).contains { $0.x != $1.x || $0.y != $1.y }
                    if !moved { failures.append("\(name) does not move") }

                    writeSelfTest("  \(name): \(first.count) dots at \(Int(side))pt")
                }
            }

            for failure in failures { writeSelfTest("  ORB_WRONG: \(failure)") }
            if failures.isEmpty {
                writeSelfTest("""
                    ORB_OK: \(OrbGeometry.State.allCases.count) state(s) at two sizes, \
                    all drawable and animating
                    """)
            } else {
                writeSelfTest("ORB_FAILED: \(failures.count) problem(s)")
            }
            SelfTest.requestTermination()
        }
    }

    /// The Workspace tool layer, checked in two halves.
    ///
    /// The fixture half first, and it needs nothing: the rules worth pinning about the runner
    /// — what it asks Gmail for, what it reads back, which invented operator it refuses — are
    /// about arguments and JSON, and a fake CLI answers both without a binary, a keyring, an
    /// account or a model. It prints `GWS_FIXTURES_OK` before anything is launched, so a build
    /// whose mailbox contract is wrong is caught on a machine that has never signed in, and a
    /// run whose fixtures failed says so even when the binary half would have passed.
    ///
    /// The binary half then answers what only this Mac can: is `gws` installed, and how far
    /// along is its own setup. It reads and never writes — `--version` and `auth status` are
    /// the two commands `gws` answers without touching Google, so the second half is still
    /// runnable on a machine that has never signed in.
    func runWorkspaceCLISelfTest() {
        Task { @MainActor in
            // Printed through `writeSelfTest` and not `print`, so the `_WRONG` lines and the
            // marker keep their order: the two write to different buffers, and a mixed run
            // puts the marker before the reasons it is reporting.
            let fixtureFailures = await WorkspaceToolRunner.selfTestFailures()
            for failure in fixtureFailures { writeSelfTest("GWS_FIXTURES_WRONG: \(failure)") }
            if fixtureFailures.isEmpty {
                writeSelfTest("GWS_FIXTURES_OK: 10 cases")
            } else {
                writeSelfTest("GWS_FIXTURES_FAILED: \(fixtureFailures.count) problem(s) in 10 cases")
            }

            let cli: GoogleWorkspaceCLI
            if let fixturePath = SelfTest.value(after: "--gws-fixture-root") {
                let root = URL(fileURLWithPath: fixturePath, isDirectory: true)
                guard let fixture = GoogleWorkspaceCLI.isolatedForTesting(
                    root: root, executable: root.appendingPathComponent("gws")) else {
                    writeSelfTest("GWS_FAILED: isolated fixture refused")
                    SelfTest.failed = true
                    SelfTest.requestTermination()
                    return
                }
                cli = fixture
            } else {
                cli = GoogleWorkspaceCLI.shared
            }
            guard let binary = await cli.binaryURL() else {
                writeSelfTest("""
                    GWS_FAILED: no gws binary found. Install it from the Workspace tab, \
                    or with `brew install googleworkspace-cli`.
                    """)
                SelfTest.requestTermination()
                return
            }
            let version = await cli.version() ?? "unknown"
            let state = await cli.authState()
            writeSelfTest("  binary: \(binary.path)")
            writeSelfTest("  version: \(version)")
            writeSelfTest("  auth: \(state.displayName) — \(state.detail)")
            writeSelfTest("  client config: \(GoogleWorkspaceCLI.clientConfigURL.path)")

            if case .failed(let reason) = state {
                writeSelfTest("GWS_FAILED: \(reason)")
            } else if !fixtureFailures.isEmpty {
                // The fixtures are the part this run can be held to, so a failed one is the
                // run's verdict even when the binary answered.
                writeSelfTest("GWS_FAILED: \(fixtureFailures.count) fixture case(s) failed")
            } else {
                writeSelfTest("GWS_OK: \(version) at \(binary.path), \(state.displayName.lowercased())")
            }
            // A read against the real account, for the one number the fixtures cannot give:
            // how long ten messages actually take. Counts and a duration only — a subject, a
            // sender or a snippet on this line would put the owner's mail in a log file.
            if CommandLine.arguments.contains("--live-mail") {
                await writeLiveMailReading()
            }
            SelfTest.requestTermination()
        }
    }

    /// `GWS_LIVE_MAIL: <n> messages, <n> senders parsed, <s>s` — and nothing else.
    ///
    /// The runner's own summary is never printed. A count of lines that contain a sender and
    /// a subject is the whole claim: it says the shape was understood without saying what
    /// was in the mailbox. A failure prints the error class, not the error text, because a
    /// `gws` refusal can quote the query back.
    func writeLiveMailReading() async {
        let started = Date()
        do {
            let result = try await WorkspaceToolRunner.run(AgentProposal(
                meetingID: UUID(), tool: "search_email",
                arguments: ["maxResults": "3"], rationale: ""),
                cli: GoogleWorkspaceCLI.shared)
            let lines = result.summary.split(separator: "\n").filter { $0.contains(") ") }
            let withSender = lines.filter { !$0.contains("unknown sender") }.count
            let withSubject = lines.filter { $0.contains(" · ") }.count
            let seconds = Date().timeIntervalSince(started)
            writeSelfTest("GWS_LIVE_MAIL: \(lines.count) messages, "
                + "\(withSender) senders parsed, \(withSubject) subjects parsed, "
                + String(format: "%.2fs", seconds))
        } catch {
            writeSelfTest("GWS_LIVE_MAIL_FAILED: "
                + String(describing: type(of: error)))
        }
    }

    /// Runs the agent over a meeting folder and prints what it would propose.
    ///
    /// Nothing is executed: the policy is `dryRun`, so no read tool runs either, and every
    /// proposal is printed rather than performed. Two halves again — the catalogue and the
    /// parser are checked without a model, so a build whose tool schemas stopped being valid
    /// JSON is caught on a machine with no multi-gigabyte download and no Google account.
    ///
    /// - Parameter directory: a meeting folder under
    ///   `Application Support/Next Notes/Meetings/`.
    func runAgentSelfTest(directory path: String) {
        Task { @MainActor in
            var failures = Self.agentStaticFailures()

            // The gate that stands between a half-written proposal and a send: it refuses
            // before the CLI is even located, so asking the question here executes nothing.
            do {
                _ = try await WorkspaceToolRunner.run(AgentProposal(
                    meetingID: UUID(),
                    tool: "send_email",
                    arguments: ["to": "a@x.com", "subject": "Hi"],
                    rationale: ""
                ))
                failures.append("an email with no body was accepted")
            } catch AgentError.missingArgument {
                // Correct.
            } catch {
                failures.append("an incomplete proposal failed for the wrong reason")
            }
            for failure in failures { writeSelfTest("  AGENT_WRONG: \(failure)") }

            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let meeting = Self.loadMeeting(from: url) else {
                writeSelfTest("AGENT_FAILED: \(url.path) has no \(MeetingStore.recordFile)")
                SelfTest.requestTermination()
                return
            }
            let segments = Self.loadTranscript(from: url)
            let notes = try? String(
                contentsOf: url.appendingPathComponent(MeetingStore.notesFile),
                encoding: .utf8
            )
            writeSelfTest("""
                  meeting: "\(meeting.title)" — \(segments.count) segment(s), \
                notes \(notes == nil ? "absent" : "present")
                """)

            guard !segments.isEmpty else {
                writeSelfTest("AGENT_FAILED: nothing was transcribed in \(url.path)")
                SelfTest.requestTermination()
                return
            }
            guard let provider = await ModelRoleStore.shared.provider(for: .agent) else {
                let reasons = await Self.providerReasons()
                writeSelfTest("AGENT_FAILED: no provider available — \(reasons)")
                SelfTest.requestTermination()
                return
            }

            do {
                let began = Date()
                let proposals = try await MeetingAgent.shared.proposals(
                    for: meeting,
                    segments: segments,
                    notes: notes,
                    provider: provider,
                    policy: .dryRun
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                if let data = try? encoder.encode(proposals),
                   let json = String(data: data, encoding: .utf8) {
                    writeSelfTest(json)
                }
                // A proposal naming a tool that can't run, or missing an argument, would be
                // an Approve button that fails on press.
                for proposal in proposals where proposal.definition == nil {
                    failures.append("proposed the unknown tool \(proposal.tool)")
                }
                writeSelfTest("""
                    AGENT_\(failures.isEmpty ? "OK" : "FAILED"): \(provider.displayModelName) \
                    proposed \(proposals.count) action(s) in \
                    \(String(format: "%.1f", Date().timeIntervalSince(began)))s, \
                    nothing was executed
                    """)
            } catch {
                writeSelfTest("AGENT_FAILED: \(error.localizedDescription)")
            }
            SelfTest.requestTermination()
        }
    }

    /// The tool catalogue and the tool-call parser, checked without a model or an account.
    static func agentStaticFailures() -> [String] {
        var failures: [String] = []

        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        let names = WorkspaceTools.all.map(\.name)
        check("two tools share a name", Set(names).count == names.count)
        check("the catalogue is empty", !WorkspaceTools.all.isEmpty)

        // Every schema line has to be JSON: the model is handed these verbatim, and a
        // description with an unescaped quote in it produces a block it reads as truncated.
        let lines = WorkspaceTools.schemaJSON(for: WorkspaceTools.all)
            .split(separator: "\n")
            .map(String.init)
        check("a tool produced no schema", lines.count == WorkspaceTools.all.count)
        for line in lines where (try? JSONSerialization.jsonObject(with: Data(line.utf8))) == nil {
            failures.append("a tool schema isn't valid JSON")
        }

        // The risk gate is the permission model, so it is checked rather than assumed.
        check(
            "a send tool is offered to a write-only pass",
            WorkspaceTools.tools(upTo: .write).allSatisfy { $0.risk != .send }
        )
        check(
            "reads are not offered to a read-only pass",
            !WorkspaceTools.tools(upTo: .read).isEmpty
        )

        // The parser, over the two shapes a model actually emits.
        let output = """
            Here is what I would do.
            <tool_call>{"name": "send_email", "arguments": {"to": ["a@x.com", "b@x.com"], \
            "subject": "Notes", "body": "Attached."}, "rationale": "They asked."}</tool_call>
            <tool_call>{"name": "create_doc", "arguments": "{\\"title\\": \\"Standup\\"}"}</tool_call>
            """
        let calls = AgentToolCallParser.calls(in: output)
        check("the parser lost a tool call", calls.count == 2)
        check("the parser dropped the prose it should ignore", calls.first?.name == "send_email")
        check(
            "a list argument didn't come back comma-separated",
            calls.first?.arguments["to"] == "a@x.com, b@x.com"
        )
        check("the rationale was lost", calls.first?.rationale == "They asked.")
        check(
            "arguments encoded as a string weren't parsed",
            calls.last?.arguments["title"] == "Standup"
        )
        check("prose alone produced a call", AgentToolCallParser.calls(in: "I would send an email.").isEmpty)

        // Fail-closed: a proposal whose tool this build doesn't have must never be treated
        // as something harmless enough to run without asking.
        let unknown = AgentProposal(
            meetingID: UUID(),
            tool: "delete_everything",
            arguments: [:],
            rationale: ""
        )
        check("an unknown tool isn't treated as the most dangerous class", unknown.risk == .send)

        return failures
    }

    /// One meeting folder's record, read without going through the store — the self-test is
    /// pointed at a directory, which may not be one the running app has loaded.
    static func loadMeeting(from directory: URL) -> Meeting? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(MeetingStore.recordFile))
        else { return nil }
        return try? decoder.decode(Meeting.self, from: data)
    }

    static func loadTranscript(from directory: URL) -> [TranscriptSegment] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(MeetingStore.transcriptFile))
        else { return [] }
        return (try? decoder.decode([TranscriptSegment].self, from: data)) ?? []
    }

    /// Enough tokens to prove the GPU path decodes, few enough to finish in seconds.
    static let metalProbeTokens = 32
    /// How much of the probe's answer is echoed, so a garbled GPU decode is visible.
    static let metalProbeEcho = 80

    /// A benchmark-only provider for one named model, for one process (Scripts/model-bench.sh).
    /// `apple`, or a usable library id moved into the shared runtime with the same awaited
    /// `select` the tool-loop eval uses. Writes no role, no library selection, no file.
    @MainActor
    static func benchmarkProvider(_ id: String) async -> (any LLMProvider)? {
        if id == "apple" {
            guard FoundationModelFormatter.unavailableReason == nil else { return nil }
            return FoundationModelLLMProvider()
        }
        guard let model = InstalledModelLibrary.shared.usableModels.first(where: { $0.id == id })
        else { return nil }
        await NotesModelRuntime.shared.select(model)
        let provider = LlamaLLMProvider(modelName: model.displayName)
        return await provider.unavailableReason == nil ? provider : nil
    }

    /// PL-01 diagnostic modifiers on the existing Metal flag. Uses one private runtime,
    /// the production usage recorder and (C1) the existing paced meeting file feeder.
    /// Fixed-count decode observations are not sustained, prefill or complete floor proof.
    @MainActor
    func runMetalFloor() async {
        let runs = SelfTest.value(after: "--floor-runs").flatMap(Int.init) ?? 10
        guard runs > 0,
              let id = SelfTest.value(after: "--floor-model"),
              let model = InstalledModelLibrary.shared.usableModels.first(where: { $0.id == id }),
              model.fileIsPresent else {
            writeSelfTest("LLM_FLOOR_ABSENT: positive --floor-runs and a present usable --floor-model required")
            SelfTest.failed = true
            return
        }
        let sustainArgument = SelfTest.value(after: "--floor-sustain")
        let sustainSeconds = sustainArgument.flatMap(Double.init)
        guard sustainArgument == nil || sustainSeconds.map({ $0.isFinite && $0 > 0 }) == true else {
            SelfTest.failed = true
            writeSelfTest("LLM_FLOOR_ABSENT: positive finite --floor-sustain seconds required")
            return
        }
        let asrPath = SelfTest.value(after: "--floor-asr")
        let condition = asrPath == nil ? "C0" : "C1"
        let before = HardwareProfile.current()
        let swapBefore = MeetingResourceHealth.swapBytes().used
        var load = [Double](repeating: 0, count: 3)
        let loadKnown = getloadavg(&load, 3) == 3
        let power = IOPSCopyPowerSourcesInfo().map {
            IOPSGetProvidingPowerSourceType($0.takeRetainedValue()).takeUnretainedValue() as String
        } ?? "UNKNOWN"
        var contention: [String] = []
        if Self.floorThermalIsContended(before.thermalState, atStart: true) { contention.append("thermal") }
        if before.isLowPowerModeEnabled { contention.append("low-power") }
        if power != kIOPSACPowerValue { contention.append("power") }
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.bundleIdentifier).sorted().joined(separator: ",")
        ModelResidencyPolicy.installPressureObserver()
        // Writes are serialized by the guardian lock; callback is local metadata only.
        let pressureHistory = LockedBox<(worst: ModelResidencyPolicy.PressureLevel,
            observations: Int, generation: UInt64, gap: Bool)>((.normal, 0, 0, false))
        var pressureObservationStarted = ModelResidencyGuardian.shared.beginFloorPressureObservation { snapshot in
            var history = pressureHistory.value
            if history.observations > 0 && snapshot.generation != history.generation &&
                snapshot.generation != (history.generation &+ 1) { history.gap = true }
            if snapshot.level == .critical || (snapshot.level == .warning && history.worst == .normal) {
                history.worst = snapshot.level
            }
            history.observations += 1
            history.generation = snapshot.generation
            pressureHistory.value = history
        }
        defer {
            if pressureObservationStarted { ModelResidencyGuardian.shared.endFloorPressureObservation() }
        }
        let measurementBegan = ContinuousClock.now
        let thermalReadings = LockedBox<[(tick: Int, actual: Double, state: Int, lateness: Double, skipped: Int)]>([
            (0, 0, ProcessInfo.processInfo.thermalState.rawValue, 0, 0)
        ])
        // This diagnostic owner runs independently of MainActor/model stream pieces.
        let thermalOwner: Task<Void, Error> = Task.detached(priority: .utility) {
            let clock = ContinuousClock()
            var tick = 1
            while true {
                try Task.checkCancellation()
                try await clock.sleep(until: measurementBegan.advanced(by: .seconds(tick * 10)))
                try Task.checkCancellation()
                let elapsed = measurementBegan.duration(to: clock.now).components
                let actual = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                guard let nextTick = Self.floorThermalNextTick(elapsed: actual) else {
                    throw NSError(domain: "NextNotes.Floor.Thermal", code: 1)
                }
                let state = ProcessInfo.processInfo.thermalState.rawValue
                try Task.checkCancellation()
                thermalReadings.value = thermalReadings.value + [
                    (tick, actual, state, max(0, actual - Double(tick * 10)), max(0, nextTick - tick - 1))
                ]
                // Never backfill missed deadlines with invented thermal samples.
                tick = max(tick + 1, nextTick)
            }
        }
        func stopThermal() async -> Bool {
            thermalOwner.cancel()
            if case .failure(let error) = await thermalOwner.result { return error is CancellationError }
            return false // The owned infinite sampler must settle through cancellation.
        }
        // Existing artifact proof is cheap; a legacy usable row is hashed once for this
        // diagnostic without registering it or changing a saved role/selection.
        let artifactDigest: String
        let artifactProof: String
        let artifactStamp: VerifiedModelArtifact.FileStamp
        let executableDigest: String
        do {
            artifactStamp = try VerifiedModelArtifact.FileStamp.read(model.fileURL)
            if let proof = model.verifiedArtifact, proof.isCurrent(at: model.fileURL) {
                artifactDigest = proof.sha256
                artifactProof = "current"
            } else {
                artifactDigest = try ModelDownloader.sha256(of: model.fileURL)
                artifactProof = "diagnostic-hash-file-cache-unqualified"
            }
            guard artifactStamp == (try VerifiedModelArtifact.FileStamp.read(model.fileURL)),
                  artifactStamp.bytes == model.bytes,
                  let executable = Bundle.main.executableURL else {
                throw CocoaError(.fileReadCorruptFile)
            }
            executableDigest = try ModelDownloader.sha256(of: executable)
            if let path = asrPath {
                guard FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath),
                      ParakeetModels.isDownloaded else { throw CocoaError(.fileNoSuchFile) }
                try await TranscriptionQueue.shared.warmUp()
            }
        } catch {
            let thermalJoined = await stopThermal()
            writeSelfTest("LLM_METAL_FAILED: floor input unavailable: \(error.localizedDescription); thermal_joined=\(thermalJoined)")
            SelfTest.failed = true
            return
        }
        let runtime = NotesModelRuntime(spec: NotesModelRuntime.spec(for: model),
                                       gpuLayers: NotesModelRuntime.allGPULayers)
        // This flag may read the saved model; explicit floor choice must outrank it.
        await runtime.select(model)
        let selectedSpec = await runtime.activeSpec()
        guard Self.floorArtifactSelected(requested: model.fileURL, active: selectedSpec.fileURL) else {
            _ = await runtime.finishTermination()
            let thermalJoined = await stopThermal()
            SelfTest.failed = true
            writeSelfTest("LLM_METAL_FAILED: requested floor artifact was not selected; thermal_joined=\(thermalJoined)")
            return
        }
        let provider = LlamaLLMProvider(modelName: model.id, runtime: runtime)
        let floorSystem = "You are a thorough writer."
        let floorUser = "Describe, in many detailed paragraphs, a busy restaurant kitchen during "
            + "a full dinner service. Keep writing; do not summarise or stop early."
        let prefillUser: String
        do {
            prefillUser = try await Self.floorPrefillUser(runtime: runtime, system: floorSystem, seed: floorUser)
            // Preparation uses only the vocabulary. Its awaited call has released the
            // native reservation, so this existing private reset can make the pass cold.
            let reset = await runtime.shutdown()
            let unloaded = await !runtime.isLoaded
            guard reset && unloaded else { throw LlamaError.notLoaded }
        } catch {
            _ = await runtime.finishTermination()
            let thermalJoined = await stopThermal()
            SelfTest.failed = true
            writeSelfTest("LLM_METAL_FAILED: exact2000 preparation/cold reset: " + error.localizedDescription + "; thermal_joined=\(thermalJoined)")
            return
        }
        let prefillTurnID = UUID()
        let nativeASR = LockedBox<[(start: ContinuousClock.Instant, end: ContinuousClock.Instant, frames: Int, ok: Bool)]>([])
        let asrOwner: Task<Void, Error>? = asrPath.map { path in
            Task {
                _ = try await Self.transcribeFile(at: path, realtime: true, loop: true,
                    transcribe: { samples in
                        try await TranscriptionQueue.shared.transcribeWithLaneWait(samples,
                            nativeObservation: { start, end, ok in
                                // One serial TranscriptionQueue writer; inspect only after join.
                                nativeASR.value = nativeASR.value + [(start, end, samples.count, ok)]
                            })
                    })
            }
        }
        var turnIDs: [UUID] = []
        var decodeWindows: [(start: ContinuousClock.Instant, end: ContinuousClock.Instant)] = []
        var failures: [String] = []
        var sustainBegan = ContinuousClock.now
        var sustainStarted = false
        do {
            let recorder = ModelPassRecorder(feature: .agentTyped, pass: "floor-prefill", provider: provider,
                ids: UsageCorrelation(turnID: prefillTurnID), requestedRole: .agent)
            do {
                let stream = await ModelPassRecorder.$current.withValue(recorder) {
                    await provider.stream(system: floorSystem, user: prefillUser, maxTokens: 1)
                }
                var firstText = false
                for try await piece in stream where !piece.isEmpty {
                    if !firstText { recorder.noteFirstToken(); firstText = true }
                }
                recorder.noteModelEnd()
                if !firstText { throw LlamaError.decodeFailed }
                recorder.finish(reason: "length")
            } catch {
                recorder.noteModelEnd()
                recorder.fail(error)
                recorder.finish(reason: "error")
                throw error
            }
            sustainBegan = .now
            sustainStarted = true
            var index = 0
            while index < runs || sustainSeconds.map({ Self.floorDurationSeconds(sustainBegan.duration(to: .now)) < $0 }) == true {
                try Task.checkCancellation()
                let turnID = UUID()
                turnIDs.append(turnID)
                let recorder = ModelPassRecorder(feature: .agentTyped, pass: "floor", provider: provider,
                    round: index, ids: UsageCorrelation(turnID: turnID), requestedRole: .agent)
                var firstText: ContinuousClock.Instant?
                do {
                    let stream = await ModelPassRecorder.$current.withValue(recorder) {
                        await provider.stream(system: floorSystem, user: floorUser, maxTokens: 256)
                    }
                    // The runtime child inherits the recorder during stream creation;
                    // iteration stays on MainActor and does not transfer local telemetry.
                    for try await piece in stream where !piece.isEmpty {
                        if firstText == nil { firstText = .now; recorder.noteFirstToken() }
                    }
                    recorder.noteModelEnd()
                    guard let start = firstText else { throw LlamaError.decodeFailed }
                    decodeWindows.append((start, .now))
                    recorder.finish(reason: "stop")
                    index += 1
                    if sustainSeconds != nil {
                        // Only sustained runs inspect the existing sink per round, so
                        // zero/short/failed output cannot spin for ten minutes unnoticed.
                        UsageLog.shared.flush()
                        let measured = UsageLog.shared.load().filter {
                            $0.pass == "floor" && $0.turnID.map { turnIDs.contains($0) } == true
                        }
                        let problems = Self.floorUsageProblems(rows: measured, turnIDs: turnIDs, expectedRuns: turnIDs.count)
                        if !problems.isEmpty {
                            failures += problems
                            break
                        }
                    }
                } catch {
                    recorder.noteModelEnd()
                    recorder.fail(error)
                    recorder.finish(reason: "error")
                    throw error
                }
            }
        } catch { failures.append("model: \(error.localizedDescription)") }
        let sustainElapsed = sustainStarted ? sustainBegan.duration(to: .now) : .zero
        // The feeder's cancellation path flushes/join its one native tail. The private
        // model uses its existing termination join; shutdown alone only refuses busy work.
        asrOwner?.cancel()
        var feederCancelled = false
        if let result = await asrOwner?.result, case .failure(let error) = result {
            feederCancelled = error is CancellationError
            if !feederCancelled { failures.append("ASR: \(error.localizedDescription)") }
        }
        let modelJoined = await runtime.finishTermination()
        if !modelJoined { failures.append("private model did not join") }
        let thermalJoined = await stopThermal()
        if !thermalJoined { failures.append("thermal sampler did not join by expected cancellation") }
        if pressureObservationStarted {
            ModelResidencyGuardian.shared.endFloorPressureObservation()
            pressureObservationStarted = false
        }
        let pressureObservation = pressureHistory.value
        let pressureWorstObserved = pressureObservation.worst
        let pressureHistoryGap = pressureObservation.gap
        let thermalSamples = thermalReadings.value
        if pressureObservation.observations == 0 { failures.append("pressure event observer unavailable") }
        UsageLog.shared.flush()
        let rows = UsageLog.shared.load().filter {
            $0.pass == "floor" && $0.turnID.map { turnIDs.contains($0) } == true
        }.sorted { ($0.round ?? -1) < ($1.round ?? -1) }
        let sampleProblems = Self.floorUsageProblems(rows: rows, turnIDs: turnIDs, expectedRuns: turnIDs.count)
        failures += sampleProblems
        let prefillRows = UsageLog.shared.load().filter {
            $0.pass == "floor-prefill" && $0.turnID == prefillTurnID
        }
        var prefillRate = "NA"
        if prefillRows.count == 1, let row = prefillRows.first,
           Self.floorPrefillQualified(row: row, turnID: prefillTurnID), let ttft = row.ttftMs {
            prefillRate = String(format: "%.2f", 2_000.0 / (Double(ttft) / 1_000))
        } else { failures.append("cold prefill is not one exact2000 uncached native usage row") }
        for row in prefillRows {
            writeSelfTest("LLM_FLOOR_PREFILL: row=\(row.id) turn=\(prefillTurnID) prompt_tokens=\(row.promptTokens ?? -1) cached=\(row.cachedTokens ?? -1) completion_tokens=\(row.completionTokens ?? -1) estimated=\(row.countsEstimated.map { String($0) } ?? "NA") warm=\(row.warm.map { String($0) } ?? "NA") load_ms=\(row.loadMs.map(String.init) ?? "NA") ttft_ms=\(row.ttftMs.map(String.init) ?? "NA") prefill_tps_ttft=\(prefillRate) file_cache=UNQUALIFIED")
        }
        if let seconds = sustainSeconds, Self.floorDurationSeconds(sustainElapsed) < seconds {
            failures.append("sustain did not reach its requested clock duration")
        }
        let calls = nativeASR.value
        let successful = calls.filter(\.ok)
        let overlaps = decodeWindows.filter { model in
            successful.contains { $0.start < model.end && $0.end > model.start }
        }.count
        let asrFrames = successful.reduce(0) { $0 + $1.frames }
        let asrProblems = asrPath == nil ? [] : Self.floorASRLoadProblems(returned: calls.count,
            successful: successful.count, frames: asrFrames, overlaps: overlaps,
            expectedRuns: turnIDs.count, feederCancelled: feederCancelled)
        let asrWorkloadQualified = asrProblems.isEmpty
        failures += asrProblems
        if (try? VerifiedModelArtifact.FileStamp.read(model.fileURL)) != artifactStamp {
            failures.append("artifact changed")
        }
        let swapAfter = MeetingResourceHealth.swapBytes().used
        let swapGrowth = swapBefore.flatMap { first in swapAfter.map { Int64(clamping: $0) - Int64(clamping: first) } }
        let after = HardwareProfile.current()
        if pressureWorstObserved != .normal { contention.append("pressure") }
        if Self.floorThermalIsContended(after.thermalState, atStart: false) { contention.append("thermal-end") }
        for sample in thermalSamples {
            writeSelfTest("LLM_FLOOR_THERMAL: scheduled_s=\(sample.tick * 10) actual_s=\(String(format: "%.4f", sample.actual)) state=\(sample.state) lateness_s=\(String(format: "%.4f", sample.lateness)) skipped_deadlines=\(sample.skipped) clock=ContinuousClock")
        }
        // Preserve the actual joined metadata rows before harness cleanup removes
        // its isolated log. No second log/file/store, and no rounded counter rebuild.
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            writeSelfTest("LLM_FLOOR_USAGE: " + String(decoding: try encoder.encode(rows + prefillRows), as: UTF8.self))
        } catch { failures.append("joined usage encoding failed: " + error.localizedDescription) }
        let rates = (failures.isEmpty ? Array(rows.prefix(runs)) : []).compactMap(\.tokensPerSec).filter { $0.isFinite && $0 > 0 }.sorted()
        let median = Self.floorMedian(sorted: rates).map { String(format: "%.2f", $0) } ?? "NA"
        let p10 = rates.isEmpty ? "NA" : String(format: "%.2f", rates[Int((Double(rates.count - 1) * 0.1).rounded(.down))])
        let status = !contention.isEmpty ? "CONTENDED" : (failures.isEmpty ? "MEASURED" : "UNQUALIFIED")
        if let seconds = sustainSeconds {
            for (name, lower, upper) in [("minute1", 0.0, min(60, seconds)),
                                         ("last_requested_minute", max(0, seconds - 60), seconds)] {
                let indices = decodeWindows.indices.filter {
                    let start = Self.floorDurationSeconds(sustainBegan.duration(to: decodeWindows[$0].start))
                    let end = Self.floorDurationSeconds(sustainBegan.duration(to: decodeWindows[$0].end))
                    return start >= lower && end <= upper
                }
                let minuteRows = rows.filter { $0.round.map { indices.contains($0) } == true }
                let qualified = failures.isEmpty && !minuteRows.isEmpty
                let tokens = minuteRows.reduce(0) { $0 + ($1.completionTokens ?? 0) }
                let decodeMs = minuteRows.reduce(0) { $0 + $1.totalMs - ($1.ttftMs ?? $1.totalMs) }
                let rate = qualified && decodeMs > 0 ? String(format: "%.2f", Double(tokens) / (Double(decodeMs) / 1_000)) : "NA"
                writeSelfTest("LLM_FLOOR_SUSTAIN: condition=\(condition) status=\(status) interval=\(name) lower_s=\(lower) upper_s=\(upper) full_passes=\(minuteRows.count) tokens=\(tokens) decode_ms=\(decodeMs) decode_tps=\(rate) requested_s=\(seconds) actual_s=\(Self.floorSeconds(sustainElapsed)) ten_minutes=\(seconds >= 600 && sustainElapsed >= .seconds(600)) clock=ContinuousClock boundaries=full_passes_only")
            }
        }
        for row in rows {
            writeSelfTest("LLM_FLOOR_ROUND: condition=\(condition) status=\(status) row=\(row.id) turn=\(row.turnID?.uuidString ?? "NA") round=\(row.round ?? -1) model=\(row.modelID) tokens=\(row.completionTokens ?? -1) estimated=\(row.countsEstimated.map { String($0) } ?? "NA") ttft_ms=\(row.ttftMs.map(String.init) ?? "NA") total_ms=\(row.totalMs) decode_tps=\(row.tokensPerSec.map { String(format: "%.2f", $0) } ?? "NA") warm=\(row.warm.map { String($0) } ?? "NA") load_ms=\(row.loadMs.map(String.init) ?? "NA") cached=\(row.cachedTokens.map(String.init) ?? "NA")")
        }
        writeSelfTest("LLM_FLOOR: status=\(status) condition=\(condition) model=\(model.id) artifact_sha256=\(artifactDigest) artifact_proof=\(artifactProof) artifact_bytes=\(model.bytes) executable_sha256=\(executableDigest) chip=\(before.chipName) hardware=\(before.modelIdentifier) memory_bytes=\(before.memoryBytes) free_disk_start=\(before.freeDiskBytes) free_disk_end=\(after.freeDiskBytes) power=\(power) low_power=\(before.isLowPowerModeEnabled) load=\(loadKnown ? load.map { String(format: "%.2f", $0) }.joined(separator: ",") : "NA") requested_runs=\(runs) actual_rounds=\(turnIDs.count) fixed256_10=\(runs == 10 && turnIDs.count >= 10 && sampleProblems.isEmpty) fixed_tokens=256 decode_median=\(median) decode_p10=\(p10) peak_rss_bytes=\(Self.peakResidentBytes()) pressure_worst_observed=\(pressureWorstObserved.rawValue) pressure_history_gap=\(pressureHistoryGap) pressure_continuous=\(pressureObservation.observations > 0 ? "GUARDIAN_EVENTS" : "UNAVAILABLE") pressure_observations=\(pressureObservation.observations) swap_start=\(swapBefore.map(String.init) ?? "NA") swap_end=\(swapAfter.map(String.init) ?? "NA") swap_growth=\(swapGrowth.map(String.init) ?? "NA") thermal_samples=\(thermalSamples.map { "\(String(format: "%.2f", $0.actual)):\($0.state)" }.joined(separator: ",")) thermal_skipped_deadlines=\(thermalSamples.reduce(0) { $0 + $1.skipped }) thermal_joined=\(thermalJoined) asr_workload_qualified=\(asrWorkloadQualified) asr_native_returned=\(calls.count) asr_native_success=\(successful.count) asr_native_failed=\(calls.count - successful.count) asr_frames=\(asrFrames) decode_overlap_runs=\(overlaps) model_joined=\(modelJoined) prefill_tps_ttft=\(prefillRate) sustain_requested_s=\(sustainSeconds.map { String($0) } ?? "NA") sustain_actual_s=\(Self.floorSeconds(sustainElapsed)) C2=UNMEASURED thermal_sampling=independent_10s external_contention=UNKNOWN_REQUIRES_AUDIT open_apps=\(apps) contention=\(contention.joined(separator: ","))")
        if failures.isEmpty {
            writeSelfTest("LLM_METAL_OK: \(status) floor execution diagnostic only; full floor acceptance remains open")
        } else {
            SelfTest.failed = true
            writeSelfTest("LLM_METAL_FAILED: \(status) " + failures.joined(separator: "; "))
        }
    }

    /// A fixed actual rendered-token budget, prepared without generating an answer.
    /// A model that cannot reach exactly 2,000 is refused rather than rounded or estimated.
    @MainActor
    static func floorPrefillUser(runtime: NotesModelRuntime, system: String, seed: String) async throws -> String {
        for filler in [" kitchen", " pan", " a", " recipe"] {
            var lower = 0
            var upper = 4_096
            while lower <= upper {
                try Task.checkCancellation()
                let middle = lower + (upper - lower) / 2
                let user = seed + "\nIngredients:" + String(repeating: filler, count: middle)
                let count = try await runtime.floorPromptTokenCount(system: system, user: user)
                if count == 2_000 { return user }
                if count < 2_000 { lower = middle + 1 } else { upper = middle - 1 }
            }
        }
        throw LlamaError.tokenizationFailed
    }

    /// Thermal admission used by the actual start/end report predicates.
    private nonisolated static func floorThermalIsContended(
        _ state: ProcessInfo.ThermalState, atStart: Bool
    ) -> Bool {
        // PL-01 requires a nominal start; heating during sustain is recorded, not gated.
        atStart && state != .nominal
    }

    private nonisolated static func floorThermalAdmissionProblems() -> [String] {
        var failures: [String] = []
        // Exact mini-9c5db1b-600s recording: start0/nominal, end1/fair.
        if floorThermalIsContended(.nominal, atStart: true)
            || floorThermalIsContended(.fair, atStart: false) {
            failures.append("recorded nominal-start/fair-end sustain classified as contended")
        }
        for state in [ProcessInfo.ThermalState.fair, .serious, .critical] {
            if !floorThermalIsContended(state, atStart: true) {
                failures.append("nonnominal start admitted: " + String(state.rawValue))
            }
        }
        if floorThermalIsContended(.nominal, atStart: true)
            || floorThermalIsContended(.nominal, atStart: false) {
            failures.append("nominal start/end classified as contended")
        }
        return failures
    }

    /// Next future anchored ten-second deadline; no retroactive synthetic samples.
    private nonisolated static func floorThermalNextTick(elapsed: Double) -> Int? {
        guard elapsed.isFinite, elapsed >= 0, elapsed / 10 < Double(Int.max) else { return nil }
        return Int(elapsed / 10) + 1
    }

    static func floorDurationSeconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    static func floorSeconds(_ duration: Duration) -> String {
        String(format: "%.2f", floorDurationSeconds(duration))
    }

    /// Workload admission is separate from native fixed-count token validity.
    static func floorASRLoadProblems(returned: Int, successful: Int, frames: Int,
                                              overlaps: Int, expectedRuns: Int,
                                              feederCancelled: Bool) -> [String] {
        var failures: [String] = []
        if successful == 0 || frames == 0 || returned != successful {
            failures.append("missing or failed native ASR load")
        }
        // The existing five-second ASR batches must intersect the measured model
        // series, not every fast individual decode. Preserve the per-pass count.
        if overlaps == 0 { failures.append("native ASR did not overlap the model series") }
        if !feederCancelled { failures.append("ASR feeder did not settle by expected cancellation") }
        return failures
    }

    static func floorArtifactSelected(requested: URL, active: URL) -> Bool {
        requested.standardizedFileURL == active.standardizedFileURL
    }

    static func floorPrefillQualified(row: UsageRecord, turnID: UUID) -> Bool {
        row.pass == "floor-prefill" && row.turnID == turnID && row.promptTokens == 2_000 &&
            row.cachedTokens == 0 && row.warm == false && row.countsEstimated == false &&
            row.errorClass == nil && row.completionTokens == 1 &&
            (row.ttftMs ?? 0) > 0 && row.totalMs >= (row.ttftMs ?? Int.max)
    }

    static func floorMedian(sorted: [Double]) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// Qualified fixed-count observations, not numerical speed/quality thresholds.
    static func floorUsageProblems(rows: [UsageRecord], turnIDs: [UUID], expectedRuns: Int) -> [String] {
        var failures: [String] = []
        if rows.count != expectedRuns || Set(rows.compactMap(\.turnID)) != Set(turnIDs) {
            failures.append("missing or duplicate joined usage rows")
        }
        if Set(rows.compactMap(\.round)) != Set(0..<expectedRuns) {
            failures.append("missing or duplicate round identity")
        }
        for row in rows {
            if let round = row.round, turnIDs.indices.contains(round), row.turnID == turnIDs[round] {
                // Each row must bind the turn allocated for its exact round.
            } else { failures.append("crossed or absent round/turn binding") }
            if row.completionTokens == 0 { failures.append("zero generated tokens") }
            else if row.completionTokens != 256 { failures.append("SHORT or missing fixed256 count") }
            if row.countsEstimated != false || row.ttftMs == nil || row.errorClass != nil ||
                row.tokensPerSec.map({ $0.isFinite && $0 > 0 }) != true {
                failures.append("unmeasured or failed usage row")
            }
        }
        return failures
    }

    /// A prompt the loaded model will actually answer.
    ///
    /// S1-mini is a normalizer, not an assistant: asked a general question it returns the
    /// empty string immediately, which would make the substitute run prove nothing. Given
    /// its own control-line protocol it generates properly.
    static func metalProbe(for spec: ModelSpec) -> (system: String, user: String) {
        guard spec.fileName == S1MiniModels.spec.fileName else {
            return (
                "You answer in one short sentence.",
                "Name three things you would find in a kitchen."
            )
        }
        return (
            "You are a text normalizer for speech-to-text transcripts. The input begins with "
                + "a control line specifying the styling, structure, and context settings; "
                + "clean the transcript to match those settings and output only the cleaned text.",
            "[Styling: semi-formal] [Structure: lists] [Context: general]\n"
                + "um so the meeting is on tuesday no sorry wednesday at three"
        )
    }

    static func providerReasons() async -> String {
        var parts: [String] = []
        for id in LLMProviderID.allCases {
            let reason = await LLMProviders.make(id).unavailableReason ?? "available"
            parts.append("\(id.rawValue): \(reason)")
        }
        return parts.joined(separator: "; ")
    }

    /// High-water resident memory for this process.
    ///
    /// `resident_size_max` rather than a sample of current usage: the peak is what decides
    /// whether Parakeet and a multi-gigabyte model can both be alive on this machine, and it happens
    /// somewhere in the middle of the run rather than at the end.
    static func peakResidentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.resident_size_max : 0
    }

    /// The argument following `flag`, for self-tests that take a path.
    /// Fails a self-test that stops making progress, instead of letting it hang forever.
    ///
    /// Dies with the process, so a test that finishes normally never sees it. Exits non-zero
    /// rather than calling `NSApp.terminate`, because a timeout is a failure and a script
    /// that runs these needs to be able to tell.
    /// Registry, router and broker — no model, no account, no execution of a write.
    func runToolsSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            let registry = AgentToolRegistry.shared
            check("workspace tools are missing", registry.tool(named: "search_email") != nil)
            check("canonical workspace alias is missing", registry.tool(named: "workspace.search_email") != nil)
            check("meeting context tool is missing", registry.tool(named: "meeting.action_items") != nil)
            check("computer inspect is missing", registry.tool(named: "computer.inspect_ui") != nil)
            check("computer type is missing", registry.tool(named: "computer.type") != nil)
            check("computer click is missing", registry.tool(named: "computer.click") != nil)
            check("filesystem search is missing", registry.tool(named: "filesystem.search") != nil)
            check("shell run is missing", registry.tool(named: "shell.run") != nil)
            check("browser snapshot is missing", registry.tool(named: "browser.snapshot") != nil)

            if case .tool(let id) = ToolRouter.resolve("search_email") {
                check("router did not prefer native Gmail", id == "search_email")
            } else {
                failures.append("router lost search_email")
            }

            guard let write = registry.tool(named: "send_email") else {
                failures.append("send_email vanished")
                writeSelfTest("TOOLS_FAILED: \(failures.joined(separator: "; "))")
                SelfTest.requestTermination()
                return
            }
            let denied = await PermissionBroker.shared.authorize(
                write,
                arguments: ["to": "a@x.com", "subject": "x", "body": "y"],
                policy: .denyMutations
            )
            if case .ask = denied {
                // The broker must stop a send.
            } else {
                failures.append("a send was not held for confirmation")
            }

            let observe = registry.tool(named: "computer.active_app")!
            let allowed = await PermissionBroker.shared.authorize(
                observe,
                arguments: [:],
                policy: PermissionPolicy(autoObserve: true, autoRead: false)
            )
            check("observe was not automatic", allowed == .allow)

            do {
                _ = try await AgentToolExecutor.run(
                    "send_email",
                    arguments: ["to": "a@x.com", "subject": "x", "body": "y"],
                    policy: .denyMutations
                )
                failures.append("a send executed without the broker allowing it")
            } catch AgentError.needsPermission, AgentError.permissionDenied {
                // Expected.
            } catch {
                failures.append("send failed for the wrong reason: \(error.localizedDescription)")
            }

            check("unknown tools are not the most dangerous class", AgentProposal(
                meetingID: UUID(), tool: "delete_everything", arguments: [:], rationale: ""
            ).risk == .send)

            let click = registry.tool(named: "computer.click")!
            let chrome = PermissionScope(kind: .application, value: "com.google.Chrome")
            let safari = PermissionScope(kind: .application, value: "com.apple.Safari")
            var scoped = PermissionPolicy.denyMutations
            scoped.grants = [
                PermissionGrant(toolID: click.id, duration: .alwaysThisAction, scope: chrome)
            ]
            let chromeOK = await PermissionBroker.shared.authorize(
                click,
                arguments: ["app": "com.google.Chrome"],
                policy: scoped,
                scope: chrome
            )
            let safariHeld = await PermissionBroker.shared.authorize(
                click,
                arguments: ["app": "com.apple.Safari"],
                policy: scoped,
                scope: safari
            )
            check("a Chrome grant did not cover Chrome", chromeOK == .allow)
            if case .ask = safariHeld {
                // Expected — Safari is a different app.
            } else {
                failures.append("a Chrome grant covered Safari")
            }
            check(
                "an unrestricted grant covered an unresolved browser target",
                !PermissionScope.any.covers(
                    PermissionScope(kind: .unresolved, value: "browser-target")
                )
            )

            check(
                "canonical github mapping",
                CanonicalToolName.resolve(raw: "GITHUB_CREATE_ISSUE", server: "Composio").id
                    == "github.create_issue"
            )
            check(
                "prefixed Composio mapping",
                CanonicalToolName.resolve(raw: "mcp.Composio.GITHUB_CREATE_ISSUE", server: "Composio").id
                    == "github.create_issue"
            )
            check(
                "create_issue is not a write",
                MCPRiskHint.risk(name: "github.create_issue", annotations: [:]) == .write
            )
            check(
                "slack send is not communicate",
                MCPRiskHint.risk(name: "slack.send_message", annotations: [:]) == .send
            )
            check(
                "filesystem delete is not destructive",
                MCPRiskHint.risk(name: "filesystem.delete", annotations: [:]) == .destructive
            )
            check(
                "read_file is not a read",
                MCPRiskHint.risk(name: "filesystem.read_file", annotations: [:]) == .read
            )

            for failure in failures { writeSelfTest("  TOOLS_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "TOOLS_OK: registry, router and broker hold"
                          : "TOOLS_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    /// Accent variants. These are the difference between a wake phrase that works for
    /// one accent and one that works for the person who reported this.
    func wakeVariantFailures() -> [String] {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        let heyWill = ["HH", "EY1", "W", "IH1", "L"]
        let deep = WakeWordVariants.variants(forPhones: heyWill, depth: 6)
        check("no accent variants were generated for Hey Will", !deep.isEmpty)
        check(
            "the dropped-h pronunciation is missing — the commonest form of this accent",
            deep.contains { $0.phones == ["EY1", "W", "IH1", "L"] }
        )
        check(
            "the softened final consonant is missing",
            deep.contains { $0.phones == ["HH", "EY1", "W", "IH1"] }
        )
        check(
            "the tense-vowel pronunciation is missing",
            deep.contains { $0.phones == ["HH", "EY1", "W", "IY1", "L"] }
        )
        check("a variant repeats the canonical pronunciation", !deep.contains { $0.phones == heyWill })
        check("variants are not unique", Set(deep.map(\.phones)).count == deep.count)
        check(
            "a variant is short enough to fire on ordinary speech",
            deep.allSatisfy { $0.phones.count >= WakeWordVariants.minimumPhones }
        )
        check("depth 0 still produced variants", WakeWordVariants.variants(forPhones: heyWill, depth: 0).isEmpty)
        check("depth is not honoured", WakeWordVariants.variants(forPhones: heyWill, depth: 2).count == 2)
        check(
            "the first variant is not the most useful one for this accent",
            WakeWordVariants.variants(forPhones: heyWill, depth: 1).first?.phones == ["EY1", "W", "IH1", "L"]
        )
        check(
            "variants grow with depth",
            WakeWordVariants.variants(forPhones: heyWill, depth: 6).count
                >= WakeWordVariants.variants(forPhones: heyWill, depth: 3).count
        )
        check("every variant states a reason", deep.allSatisfy { !$0.rule.isEmpty })
        check("stress digits are lost when a vowel is rewritten",
              WakeWordVariants.tensingLastVowel(heyWill) == ["HH", "EY1", "W", "IY1", "L"])
        check("ARPAbet vowels are not recognised", WakeWordVariants.isVowel("IH1") && !WakeWordVariants.isVowel("W"))

        // The keywords file is what sherpa actually reads.
        let sensitive = WakeWordTuning.forSensitivity(1)
        guard let text = WakeWordKeywords.file(for: "Hey Will", tuning: sensitive) else {
            return failures + ["Hey Will produced no keywords file"]
        }
        let lines = text.split(separator: "\n").map(String.init)
        check("the keywords file lost the canonical pronunciation", lines.first == "HH EY1 W IH1 L @HEY_WILL")
        check("the keywords file has no accent variants at maximum sensitivity", lines.count > 1)
        check(
            "every keyword line must name the same phrase",
            lines.allSatisfy { $0.hasSuffix("@HEY_WILL") }
        )
        check(
            "variant lines carry no threshold of their own",
            lines.dropFirst().allSatisfy { $0.contains("#") }
        )
        check(
            "the canonical line must not carry a per-keyword threshold",
            !(lines.first ?? "").contains("#")
        )
        // A letter-spelled fallback here is what aborted the sherpa dylib.
        check(
            "an unpronounceable phrase produced a keywords file",
            WakeWordKeywords.file(for: "Hey Xyzzy", tuning: sensitive) == nil
        )
        check(
            "the conservative end still writes variants",
            (WakeWordKeywords.file(for: "Hey Will", tuning: .forSensitivity(0)) ?? "")
                .split(separator: "\n").count == 1
        )
        // The diagnostic file must name each pronunciation separately, or the Settings
        // test cannot say which one matched.
        guard let diagnostic = WakeWordKeywords.diagnosticFile(for: "Hey Will", tuning: sensitive) else {
            return failures + ["no diagnostic keywords file for Hey Will"]
        }
        let tags = diagnostic.text.split(separator: "\n").compactMap { line in
            line.split(separator: "@").last.map(String.init)
        }
        check("diagnostic keyword tags are not unique", Set(tags).count == tags.count)
        check("a diagnostic tag has no rule attached", tags.allSatisfy { diagnostic.rules[$0] != nil })
        return failures
    }

    /// The Sensitivity slider. It used to move one number that this model ignores.
    func wakeTuningFailures() -> [String] {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        let quiet = WakeWordTuning.forSensitivity(0)
        let middle = WakeWordTuning.forSensitivity(0.5)
        let loud = WakeWordTuning.forSensitivity(1)

        check("sensitivity does not lower the threshold", loud.threshold < quiet.threshold)
        check("the conservative end is not conservative", quiet.threshold > middle.threshold)
        // Below 0.15 recall is flat and false accepts are not, so the slider stops there.
        check("maximum sensitivity does not reach the measured recall ceiling", loud.threshold <= 0.15)
        check("sensitivity pushed the threshold past the useful floor", loud.threshold >= 0.15)
        check("the conservative end does not reach a strict threshold", quiet.threshold >= 0.40)
        check("sensitivity does not add pronunciations", loud.variantDepth > quiet.variantDepth)
        check("the conservative end listens for variants", quiet.variantDepth == 0)
        check("maximum sensitivity does not reach the measured best variant count",
              loud.variantDepth == 4)
        // The beam is the knob that makes variants worth having at all: with sherpa's
        // stock width of 4 they evict each other and recall falls. The measured plateau
        // is 16 — beam 24 held the same recall on the committed corpus while letting two
        // more near-misses through (`--selftest-wake-live`).
        check("sensitivity does not widen the decoder beam", loud.maxActivePaths > quiet.maxActivePaths)
        check("the beam is too narrow to hold the variants", loud.maxActivePaths == 16)
        check("the conservative end does not fall back to the stock beam", quiet.maxActivePaths == 4)
        check("variants are held to a looser bar than the phrase itself",
              loud.variantThreshold >= loud.threshold)
        // Two trailing blanks beat sherpa's default of one everywhere in the grid, so
        // this is a constant rather than a slider position.
        check("trailing blanks fell back to the sherpa default",
              quiet.numTrailingBlanks == 2 && loud.numTrailingBlanks == 2)
        check("tuning is not monotonic in sensitivity",
              WakeWordTuning.forSensitivity(0.1).threshold > WakeWordTuning.forSensitivity(0.4).threshold)
        check("the beam does not grow monotonically",
              WakeWordTuning.forSensitivity(0.25).maxActivePaths < middle.maxActivePaths
                  && middle.maxActivePaths < loud.maxActivePaths)
        check("out-of-range sensitivity is not clamped",
              WakeWordTuning.forSensitivity(4) == loud && WakeWordTuning.forSensitivity(-2) == quiet)
        return failures
    }

    /// The phonetic second stage: “hey we need” is the phrase, a sentence is not.
    func wakeConfirmationFailures() -> [String] {
        var failures: [String] = []
        func accepts(_ transcript: String) -> Bool {
            WakePhraseConfirmation.check(transcript: transcript, phrase: "Hey Will").accepted
        }
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        // The ASR heard this user's wake phrase as “hey we need”. Requiring the literal
        // words is why the transcript wake path never fired for him.
        check("“hey we need” was not accepted as the phrase", accepts("hey we need"))
        check("the phrase as written was not accepted", accepts("hey will"))
        check("a dropped h was not accepted", accepts("ey will"))
        check("a tense vowel was not accepted", accepts("hey weel"))
        check("a spelling variant was not accepted", accepts("hey wil"))
        check("the phrase with a request after it was not accepted", accepts("hey will open chrome"))
        // Heard clearly, so the length of the request that follows is none of this
        // stage's business.
        check(
            "a clear phrase was refused for having a long request after it",
            accepts("hey will open chrome and go to youtube and search for cats")
        )

        // Long sentences are not someone addressing the agent.
        check("a whole sentence was accepted", !accepts("hey we need to talk about the budget"))
        check("a longer sentence was accepted", !accepts("hey we need to talk about the budget tomorrow"))
        check("a greeting was accepted", !accepts("hey there how are you doing today"))
        check("unrelated speech was accepted", !accepts("let me know if you still want the report"))
        check("a sentence mentioning the name was accepted", !accepts("the meeting with william is at four"))
        check("an unrelated short phrase was accepted", !accepts("hello"))

        let withRequest = WakePhraseConfirmation.check(transcript: "hey will open chrome", phrase: "Hey Will")
        check("the request after the phrase was lost", withRequest.remainder == "open chrome")
        check("the matched word count is wrong", withRequest.matchedWords == 2)
        check("an exact match did not score 1", withRequest.closeness > 0.99)
        check(
            "closeness does not rank a near miss below an exact match",
            WakePhraseConfirmation.check(transcript: "hey we need", phrase: "Hey Will").closeness
                < withRequest.closeness
        )
        check("empty speech was accepted", !accepts(""))
        check(
            "a same-class vowel swap costs as much as a different consonant",
            WakePhraseConfirmation.substitutionCost("IH1", "IY1")
                < WakePhraseConfirmation.substitutionCost("IH1", "K")
        )
        check(
            "the same phone with different stress is treated as a mismatch",
            WakePhraseConfirmation.substitutionCost("EY1", "EY0") == 0
        )
        check(
            "an unknown word is not spelled out into phones",
            WakePhraseConfirmation.spelledOut("ey") == ["EY"]
        )

        // The transcript wake path is what carries this into meetings and dictation.
        let configuration = WakeWordConfiguration(phrase: "Hey Will", sensitivity: 1, listenWhileSleeping: true)
        check(
            "the transcript path still needs the literal phrase",
            WakeWordDetector.spot(in: "Hey we need", configuration: configuration) != nil
        )
        let literal = WakeWordDetector.spot(
            in: "Hey Will, open Chrome and go to YouTube",
            configuration: configuration
        )
        check("the literal phrase stopped being spotted", literal != nil)
        check("the literal path lost the request", literal?.remainder.lowercased().hasPrefix("open chrome") == true)
        check(
            "a sound-alike is as confident as the words themselves",
            (WakeWordDetector.spot(in: "Hey we need", configuration: configuration)?.confidence ?? 1) < 1
        )
        check(
            "the transcript path accepted a whole sentence",
            WakeWordDetector.spot(
                in: "hey we need to talk about the budget tomorrow",
                configuration: configuration
            ) == nil
        )
        let system = TranscriptSegment(start: 0, end: 1, text: "Hey we need", source: .system)
        check(
            "system audio authorised a sound-alike command",
            WakeWordDetector.command(in: system, configuration: configuration) == nil
        )
        let mic = TranscriptSegment(start: 0, end: 1, text: "Hey we need", source: .mic)
        check(
            "the microphone could not authorise a sound-alike command",
            WakeWordDetector.command(in: mic, configuration: configuration) != nil
        )
        return failures
    }

    /// The watchdog state machine: believe the microphone, not the flag.
    func wakeWatchdogFailures() -> [String] {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }
        func restarts(
            voiceWake: Bool = true,
            sleepListening: Bool = true,
            idle: Bool = true,
            believes: Bool = true,
            seat: Bool = true,
            suspended: Bool = false
        ) -> Bool {
            WakeWordAudioMonitor.watchdogShouldRestart(
                voiceWakeEnabled: voiceWake,
                listenWhileSleeping: sleepListening,
                agentIsIdle: idle,
                believesItIsListening: believes,
                hubHasWakeSeat: seat,
                suspended: suspended
            )
        }

        check("a healthy listener was restarted", !restarts())
        // The failure the user actually hit: the flag says listening, the microphone
        // is gone, and nothing ever looked again.
        check("a lost microphone seat was not noticed", restarts(seat: false))
        check("a stopped listener was not restarted", restarts(believes: false))
        check("a suspended listener was left suspended while idle", restarts(suspended: true))
        check("wake restarted with voice wake off", !restarts(voiceWake: false))
        check("wake restarted with sleep listening off", !restarts(sleepListening: false))
        check("wake restarted while the agent was mid-conversation", !restarts(idle: false, seat: false))
        check("the watchdog interval is not set", WakeWordAudioMonitor.watchdogInterval > 0)

        check(
            "the status line does not name the phrase",
            WakeWordAudioMonitor.Status.listening(phrase: "Hey Will").plainWords.contains("Hey Will")
        )
        let plain: [WakeWordAudioMonitor.Status] = [
            .listening(phrase: "Hey Will"), .busyWithAgent, .voiceWakeOff,
            .sleepListeningOff, .modelMissing("x"), .phraseUnusable, .failed("x"),
        ]
        check("a status has no plain-words form", plain.allSatisfy { !$0.plainWords.isEmpty })
        check(
            "a paused state reads as listening",
            !WakeWordAudioMonitor.Status.busyWithAgent.plainWords.hasPrefix("Listening")
        )
        return failures
    }

    func runWakeSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            check("normalize collapsed spaces", WakeWordConfiguration.normalize("  Hey   Next  ") == "Hey Next")
            check("a one-letter phrase is accepted", WakeWordConfiguration(phrase: "X", sensitivity: 0.5, listenWhileSleeping: true).validatedPhrase() == nil)
            check(
                "an unknown English word was accepted",
                WakeWordConfiguration(phrase: "Hey Xyzzy", sensitivity: 0.5, listenWhileSleeping: true).validatedPhrase() == nil
            )
            check(
                "unknownWords names the bad token",
                WakeWordKeywords.unknownWords(in: "Hey Xyzzy") == ["Xyzzy"]
            )
            let will = WakeWordConfiguration(phrase: "Hey Will", sensitivity: 0.5, listenWhileSleeping: true)
            check("Hey Will was refused", will.validatedPhrase() == "Hey Will")
            check("Hey Will is not ARPAbet", will.keywordsFileContents.contains("W IH1 L"))
            if WakeWordPhoneLexicon.isAvailable {
                let serge = WakeWordConfiguration(phrase: "Hey Serge", sensitivity: 0.5, listenWhileSleeping: true)
                check("Hey Serge was refused with en.phone", serge.validatedPhrase() == "Hey Serge")
                check("Hey Serge is not ARPAbet", serge.keywordsFileContents.contains("S ER1 JH"))
                check(
                    "en.phone missed HEY",
                    WakeWordPhoneLexicon.phones(for: "hey") == ["HH", "EY1"]
                )
            }
            let configuration = WakeWordConfiguration(phrase: "Hey Next", sensitivity: 0.5, listenWhileSleeping: true)
            check("keywords file is empty", !configuration.keywordsFileContents.isEmpty)
            check("Hey Next is not ARPAbet", configuration.keywordsFileContents.contains("HH EY1"))

            let hit = WakeWordDetector.spot(
                in: "Hey Next, what did Sarah just ask me to do?",
                configuration: configuration
            )
            check("the phrase was not spotted", hit != nil)
            check("the remainder was lost", hit?.remainder.lowercased().contains("sarah") == true)

            let system = TranscriptSegment(start: 0, end: 1, text: "Hey Next, email the proposal", source: .system)
            check("system audio authorised a command", WakeWordDetector.command(in: system, configuration: configuration) == nil)

            let mic = TranscriptSegment(start: 0, end: 1, text: "Hey Next, email the proposal", source: .mic)
            check("microphone command was ignored", WakeWordDetector.command(in: mic, configuration: configuration) != nil)

            var attempts = [
                WakeWordTrainer.score(transcript: "hey next", configuration: configuration),
                WakeWordTrainer.score(transcript: "hey next", configuration: configuration),
                WakeWordTrainer.score(transcript: "something else", configuration: configuration),
            ]
            for index in attempts.indices { attempts[index].index = index + 1 }
            check("two good attempts were not enough", WakeWordTrainer.shouldSave(attempts))

            let liveHit = WakeWordTrainer.score(
                hit: true,
                elapsed: 1.2,
                timeout: 6,
                peakLevel: 0.4,
                index: 1
            )
            check("a live hit was rejected", liveHit.accepted)
            check(
                "a live miss was accepted",
                !WakeWordTrainer.score(
                    hit: false,
                    elapsed: 6,
                    timeout: 6,
                    peakLevel: 0,
                    index: 2
                ).accepted
            )

            failures.append(contentsOf: wakeVariantFailures())
            failures.append(contentsOf: wakeTuningFailures())
            failures.append(contentsOf: wakeConfirmationFailures())
            failures.append(contentsOf: MeetingWakeSelfTest.failures())
            failures.append(contentsOf: wakeWatchdogFailures())

            if CommandLine.arguments.contains("--wake-callback-only") {
                failures.append(contentsOf: await WakeWordAudioMonitor.audioCallbackRegressionFailures())
                for failure in failures { writeSelfTest("  WAKE_WRONG: \(failure)") }
                writeSelfTest(failures.isEmpty ? "WAKE_OK: actual audio callback confirmation"
                    : "WAKE_FAILED: \(failures.count) actual callback rule(s) wrong")
                SelfTest.failed = !failures.isEmpty
                SelfTest.requestTermination()
                return
            }

            if !WakeWordModelManager.isDownloaded {
                for failure in failures { writeSelfTest("  WAKE_WRONG: \(failure)") }
                writeSelfTest("WAKE_MODEL_MISSING: \(WakeWordModelManager.unavailableReason)")
                SelfTest.requestTermination()
                return
            }

            do {
                // Never the live `keywords.txt`. Writing the test's own phrase there
                // replaced the user's configured “Hey Will” with “Hey Next” on disk,
                // which is a silent way to stop a wake word from ever firing again.
                let scratch = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nextnotes-selftest-keywords.txt")
                let liveKeywords = WakeWordModelManager.keywordsURL
                let before = try? Data(contentsOf: liveKeywords)
                try WakeWordModelManager.writeKeywords(configuration, to: scratch)
                let spotter = try WakeWordModelManager.loadSpotter(
                    keywords: scratch,
                    tuning: configuration.tuning
                )
                writeSelfTest("  WAKE_LOADED: \(WakeWordModels.encoderFile)")
                let after = try? Data(contentsOf: liveKeywords)
                if before != after {
                    failures.append("the self-test overwrote the configured wake phrase on disk")
                }
                if FileManager.default.fileExists(atPath: WakeWordModelManager.testEnglishWavURL.path),
                   FileManager.default.fileExists(atPath: WakeWordModelManager.testKeywordsURL.path) {
                    let probe = try WakeWordModelManager.loadSpotter(
                        keywords: WakeWordModelManager.testKeywordsURL,
                        tuning: .forSensitivity(1)
                    )
                    if let keyword = try probe.spot(wav: WakeWordModelManager.testEnglishWavURL) {
                        writeSelfTest("  WAKE_SPOTTED: \(keyword)")
                    } else {
                        failures.append("the loaded model did not spot the bundled English test wav")
                    }
                }
                _ = spotter
            } catch {
                failures.append("model did not load: \(error.localizedDescription)")
            }

            // ---- P1-29: a near miss is a row, with a score and without the words ----
            //
            // The text path computed a closeness score and discarded it on every rejection,
            // so "it nearly sounded right" was a number the machine knew and threw away. The
            // row carries the score and the reason; the transcript must never appear, because
            // this is written while a person is talking to their computer.
            do {
                let before = AgentAuditLog.shared.entries.count
                // A real rejection through the real detector, so this proves the feed is live
                // and not only that the writer works. This phrase is the interesting rejection:
                // it *opens* with something that sounds like the wake word and scores 0.667 —
                // above the bar — and is still refused because it arrived inside a longer
                // sentence. "hey we need" is not usable here: it scores 0.900 and is **accepted**,
                // which is the accent tolerance working, so it never reaches the rejection path.
                let rejected = WakeWordDetector.spot(
                    in: "hey world this is a long sentence about the weather",
                    configuration: will)
                check("a sound-alike inside a sentence was accepted", rejected == nil)
                // The row is written on the main actor, deliberately: the detector is
                // nonisolated real-time code and must not hop to decide whether to log, so
                // only a row that will actually be written crosses over. A test that asserted
                // in the same breath as the `spot` call was reading the list before the write
                // landed — which is not a race in production, where nothing reads it that fast.
                try? await Task.sleep(for: .milliseconds(150))
                let missRows = AgentAuditLog.shared.entries
                    .filter { $0.kind == .wakeMiss }
                check("a near miss wrote no row at all", !missRows.isEmpty)
                if let row = missRows.first(where: { $0.title == "Wake near miss" }) {
                    check(
                        "the near-miss row carried no score",
                        row.detail.contains("closeness=")
                    )
                    // The reason may name the configured phrase — that is the person's own
                    // setting, not what was said. What must never appear is the utterance.
                    let carriedWords = row.detail.contains("weather")
                        || row.detail.contains("hey world")
                    check("the near-miss row carried the transcript", !carriedWords)
                } else {
                    failures.append("no near-miss row for a rejected near phrase")
                }
                // The throttle: a second rejection inside the interval is not a second row.
                let afterFirst = AgentAuditLog.shared.entries.count
                _ = WakeWordDetector.spot(
                    in: "hey there we should probably talk about this later on",
                    configuration: will)
                try? await Task.sleep(for: .milliseconds(150))
                check(
                    "the near-miss throttle did not hold",
                    AgentAuditLog.shared.entries.count <= afterFirst + 1
                )
                // And the floor, checked with the score **ordinary conversation actually
                // scores** rather than a round zero — 0.333 is what idle chit-chat measured,
                // and a floor that let it through would turn the row into "the wake word is
                // armed", which the Settings screen already shows.
                let beforeChitChat = AgentAuditLog.shared.entries.count
                WakeWordTelemetry.recordNearMiss(
                    closeness: 0.333, reason: "the weather is nice today")
                try? await Task.sleep(for: .milliseconds(150))
                check("unrelated speech was recorded as a near miss",
                      AgentAuditLog.shared.entries.count <= beforeChitChat)
                check("the audit lost rows while a near miss was written",
                      AgentAuditLog.shared.entries.count >= before)
            } catch {
                failures.append("p1-29 near miss: \(error.localizedDescription)")
            }

            for failure in failures { writeSelfTest("  WAKE_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "WAKE_OK: model loaded; phrase spotting and authority split hold"
                          : "WAKE_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runTasksSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            let task = AgentTaskManager.shared.submit(
                objective: "Self-test observe the front app",
                tool: "computer.active_app",
                source: "selftest"
            )
            check("task was not queued or running", task.status == .queued || task.status == .running)

            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let current = AgentTaskManager.shared.task(id: task.id),
                   current.status == .completed || current.status == .failed
                    || current.status == .waitingForPermission || current.status == .cancelled {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let finished = AgentTaskManager.shared.task(id: task.id)
            check("task never left queued/running", finished?.status != .queued && finished?.status != .running)
            check("audit log stayed empty", !AgentAuditLog.shared.entries.isEmpty)

            AgentTaskManager.shared.cancel(task.id)
            check(
                "a tool run emitted no public activity",
                AgentActivityStore.shared.activities.contains {
                    AgentActivityProjector.isPublic($0.title) && !$0.title.isEmpty
                }
            )

            for failure in failures { writeSelfTest("  TASKS_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "TASKS_OK: submit, run and cancel hold"
                          : "TASKS_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runMeetingContextSelfTest() {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        let meetingID = UUID()
        var context = MeetingContext.empty(meetingID: meetingID, title: "Pricing", participants: ["Sarah"])
        let segments = [
            TranscriptSegment(start: 0, end: 2, text: "Can you send me the STEP file after the call?", source: .system, speaker: "Sarah"),
            TranscriptSegment(start: 3, end: 5, text: "We decided to ship on Friday.", source: .mic),
            TranscriptSegment(start: 6, end: 8, text: "Hey Next, email the proposal", source: .mic, kind: .agentCommand),
        ]
        context = MeetingContextExtractor.apply(segments, to: context)
        context = MeetingContextReconciler.apply(
            .init(proposedCandidates: [MeetingCandidateAction(
                action: "send", object: "STEP", source: .mic,
                evidence: segments[0].text
            )]),
            to: context, recentSegments: segments
        )

        check("a decision was missed", context.decisions.contains { $0.text.contains("Friday") })
        check("a candidate action was missed", context.candidateActions.contains { $0.source == .system })
        check("system audio became authority", context.candidateActions.allSatisfy { !MeetingIntentDetector.mayExecute(source: $0.source) || $0.source == .mic })
        check("an agent command polluted the notes text", !context.actionItems.contains { $0.text.contains("email the proposal") })
        check("that did not resolve", MeetingIntentDetector.resolveThat(in: context) != nil)

        let notes = [segments[0], segments[2]].plainText()
        check("an agent command leaked into plain text", !notes.contains("email the proposal"))
        check("ordinary speech was dropped from plain text", notes.contains("STEP"))

        check("committed speaker labels reach saved context",
              MeetingSpeakerProjectionSelfTest.run(write: writeSelfTest))
        for failure in failures { writeSelfTest("  MEETING_CONTEXT_WRONG: \(failure)") }
        writeSelfTest(failures.isEmpty
                      ? "MEETING_CONTEXT_OK: extraction and the authority split hold"
                      : "MEETING_CONTEXT_FAILED: \(failures.count) rule(s) wrong")
        SelfTest.requestTermination()
    }

    func runRealtimeSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            let local = AgentHarnessChoice(
                id: .local, source: .settings, available: true, note: ""
            )
            for request in [
                "what can you do",
                "check my email",
                "are you checking my email?",
                "just summarize",
                "do that after the meeting",
                "fix the failing build",
            ] {
                check(
                    "a phrase routed around the model: \(request)",
                    AgentTurnIntent.resolve(request, choice: local) == .toolLoop(prompt: request)
                )
            }
            let named = AgentHarnessChoice(
                id: .claude, source: .explicit, available: true, note: ""
            )
            check(
                "an explicitly named harness was not delegated",
                AgentTurnIntent.resolve("use Claude Code for this", choice: named) == .delegate
            )
            failures += AgentCaptureController.transcriptBoundarySelfTestFailures()

            // VAD and work are independent tasks: a suspended turn cannot block
            // the next endpoint, and the capture session stays open across turns.
            await AgentCaptureController.shared.endSession(source: .done)
            await AgentCaptureController.shared.beginSession(captureAudio: false)
            var starts = 0
            AgentCaptureController.shared.turnHandlerForTesting = { _ in
                starts += 1
                try? await Task.sleep(for: .seconds(5))
            }
            AgentCaptureController.shared.simulateSpeech("first turn")
            AgentCaptureController.shared.simulateSilence()
            let firstEnded = await AgentCaptureController.shared.considerEndpoint()
            await Task.yield()
            AgentCaptureController.shared.simulateSpeech("second turn")
            AgentCaptureController.shared.simulateSilence()
            let began = ContinuousClock.now
            let secondEnded = await AgentCaptureController.shared.considerEndpoint()
            let elapsed = began.duration(to: .now)
            await Task.yield()
            check("VAD did not endpoint both turns", firstEnded && secondEnded)
            check("the second turn waited for the first", elapsed < .milliseconds(500))
            check("the second turn was not delivered", starts == 2)
            check("VAD closed the duplex session", AgentCaptureController.shared.isSessionActive)
            AgentCaptureController.shared.turnHandlerForTesting = nil
            await AgentCaptureController.shared.endSession(source: .done)

            // Done must discard a partly recognized tail, not launch another
            // request after the user has closed the conversation.
            await AgentCaptureController.shared.beginSession(captureAudio: false)
            AgentCaptureController.shared.turnHandlerForTesting = { _ in starts += 1 }
            AgentCaptureController.shared.simulateSpeech("calendar for today")
            await AgentCaptureController.shared.endSession(source: .done)
            check("Done submitted its leftover transcript", starts == 2)
            AgentCaptureController.shared.turnHandlerForTesting = nil

            await AgentCaptureController.shared.beginSession(captureAudio: false)
            var cumulativeTurns: [String] = []
            AgentCaptureController.shared.turnHandlerForTesting = {
                cumulativeTurns.append($0)
            }
            AgentCaptureController.shared.simulateCumulativeSpeech("Check email.")
            AgentCaptureController.shared.simulateSilence()
            AgentCaptureController.shared.simulateLateTranscriptRevisionForTesting()
            let prematureEndpoint = await AgentCaptureController.shared.considerEndpoint()
            check("a late volatile transcript was committed before it settled", !prematureEndpoint)
            AgentCaptureController.shared.simulateSettledTranscriptForTesting()
            _ = await AgentCaptureController.shared.considerEndpoint()
            await AgentCaptureController.shared.waitForActiveTurnForTesting()
            AgentCaptureController.shared.simulateCumulativeSpeech("Check email. Open Safari now.")
            AgentCaptureController.shared.simulateSilence()
            _ = await AgentCaptureController.shared.considerEndpoint()
            await AgentCaptureController.shared.waitForActiveTurnForTesting()
            check(
                "cumulative snapshots replayed an earlier turn",
                cumulativeTurns == ["Check email.", "Open Safari now."]
            )
            AgentCaptureController.shared.turnHandlerForTesting = nil
            await AgentCaptureController.shared.endSession(source: .done)

            for failure in failures { writeSelfTest("  REALTIME_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty ? "REALTIME_OK" : "REALTIME_FAILED")
            SelfTest.requestTermination()
        }
    }

    func runComputerSelfTest() {
        Task { @MainActor in
            if !Permissions.hasAccessibility {
                writeSelfTest("COMPUTER_FAILED: Accessibility is not granted, so the window cannot be inspected.")
                SelfTest.requestTermination()
                return
            }
            let stub = AccessibilitySnapshot.capture(processID: 2_000_000, limit: 20)
            writeSelfTest(stub)
            if !AccessibilitySnapshot.isStub(stub) || stub.contains("label: OK") {
                writeSelfTest("COMPUTER_FAILED: an empty tree did not report stub/zero names")
                SelfTest.requestTermination()
                return
            }
            let harness = ComputerSelfTestHarness()
            harness.show()
            try? await Task.sleep(for: .milliseconds(400))
            do {
                let snapshot = AccessibilitySnapshot.capture(
                    processID: ProcessInfo.processInfo.processIdentifier,
                    limit: 80
                )
                writeSelfTest(snapshot)
                guard snapshot.contains("OK") else {
                    writeSelfTest("COMPUTER_FAILED: inspect did not see the self-test OK button")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                guard let buttonID = AccessibilitySnapshot.id(matching: "OK") else {
                    writeSelfTest("COMPUTER_FAILED: inspect found no OK button id")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                let click = try await ComputerToolExecutor.run(
                    AgentToolRegistry.shared.tool(named: "computer.click")!,
                    arguments: ["id": buttonID]
                )
                writeSelfTest(click.summary)
                let afterClick = AccessibilitySnapshot.capture(
                    processID: ProcessInfo.processInfo.processIdentifier,
                    limit: 80
                )
                writeSelfTest(afterClick)
                guard afterClick.contains("OK"), !AccessibilitySnapshot.isStub(afterClick) else {
                    writeSelfTest("COMPUTER_FAILED: Eve loop snapshot after click was stub or lost OK")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                guard harness.buttonClicked else {
                    writeSelfTest("COMPUTER_FAILED: click ran but the OK button was not pressed")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                guard let fieldID = AccessibilitySnapshot.firstTextFieldID() else {
                    writeSelfTest("COMPUTER_FAILED: inspect found no text field")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                let typed = try await ComputerToolExecutor.run(
                    AgentToolRegistry.shared.tool(named: "computer.type")!,
                    arguments: ["text": "hello", "id": fieldID]
                )
                writeSelfTest(typed.summary)
                let typedValue = harness.fieldValue.isEmpty
                    ? (AccessibilitySnapshot.value(of: fieldID) ?? "")
                    : harness.fieldValue
                guard typedValue == "hello" else {
                    writeSelfTest("COMPUTER_FAILED: type ran but the field reads “\(typedValue)”")
                    harness.close()
                    SelfTest.requestTermination()
                    return
                }
                writeSelfTest("COMPUTER_OK: inspected, clicked OK, typed hello")
            } catch {
                writeSelfTest("COMPUTER_FAILED: \(error.localizedDescription)")
            }
            harness.close()
            SelfTest.requestTermination()
        }
    }

    func runMCPSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            let encoded = MCPJSONRPC.request(id: 1, method: "tools/list")
            check("tools/list is not JSON", (try? JSONSerialization.jsonObject(with: encoded)) != nil)
            let result = MCPJSONRPC.parseResult(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}".utf8))
            check("a valid result was dropped", result != nil)
            let failed = MCPJSONRPC.parseResult(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1,\"message\":\"no\"}}".utf8))
            check("an error was treated as success", failed == nil)
            check("Composio URL is empty", !ComposioProvider.defaultURL.isEmpty)

            do {
                let script = try AgentStdioFixtures.writeMCP()
                let server = MCPServerConfig(
                    id: "selftest-mcp",
                    name: "fixture",
                    transport: .stdio,
                    command: AgentStdioFixtures.python,
                    arguments: [script.path],
                    allowlist: ["echo"]
                )
                let tools = try await MCPClientStore.shared.refresh(server)
                check("initialize never completed", MCPClientStore.shared.lastDidInitialize)
                check("initialize returned no session id", !MCPClientStore.shared.lastSessionID.isEmpty)
                check("tools/list did not return echo", tools.contains { $0.name == "echo" })
                check(
                    "annotations were not stored as metadata",
                    MCPClientStore.shared.annotations(for: "echo")["readOnlyHint"] != nil
                )
                if let echoTool = tools.first(where: { $0.name == "echo" }) {
                    check(
                        "echo inputSchema was discarded",
                        echoTool.parameters.contains { $0.name == "text" }
                    )
                    check("readOnlyHint did not become a read", echoTool.risk == .read)
                } else {
                    failures.append("echo vanished after refresh")
                }
                var policy = PermissionPolicy.selfTest
                if let echoTool = AgentToolRegistry.shared.tool(named: "echo") {
                    policy.grants = [PermissionGrant(toolID: echoTool.id, duration: .alwaysThisAction)]
                }
                let echo = try await AgentToolExecutor.run(
                    "echo",
                    arguments: ["text": "hello-mcp"],
                    policy: policy
                )
                check("tools/call did not echo", echo.summary.contains("hello-mcp"))

                let blocked = MCPServerConfig(
                    id: "selftest-mcp-deny",
                    name: "fixture-deny",
                    transport: .stdio,
                    command: AgentStdioFixtures.python,
                    arguments: [script.path],
                    allowlist: ["other"]
                )
                let listed = try await MCPClientStore.shared.refresh(blocked)
                check("allowlist leaked echo", !listed.contains { $0.name == "echo" })
                await MCPClientStore.shared.close(server.id)
                await MCPClientStore.shared.close(blocked.id)
            } catch {
                failures.append("handshake/list/call failed: \(error.localizedDescription)")
            }

            for failure in failures { writeSelfTest("  MCP_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "MCP_OK: initialize, session, list and call hold"
                          : "MCP_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    /// Live Connect MCP probe. Fails when no consumer key is configured — a pass without
    /// talking to `connect.composio.dev` would be worse than none. Search is read-only and
    /// does not need a linked app; linking and executing an upstream tool stay interactive.
    func runComposioSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }

            check("default Connect URL drifted", ComposioProvider.defaultURL == "https://connect.composio.dev/mcp")
            check("meta-tool catalogue is empty", !ComposioProvider.metaTools.isEmpty)

            // Browser sign-in parsing must hold even when nobody is signed in yet —
            // that is the product path; the live MCP call below still needs a key.
            let pendingJSON = Data(#"{"id":"11111111-2222-3333-4444-555555555555","expiresAt":"2099-01-01T00:00:00Z"}"#.utf8)
            if let pending = ComposioBrowserAuth.parsePendingSession(pendingJSON) {
                check("login URL missing cliKey", pending.loginURL.absoluteString.contains("cliKey="))
                check("pending id was dropped", pending.id.hasPrefix("11111111"))
            } else {
                failures.append("create-session JSON did not parse")
            }
            let linkedJSON = Data(#"{"id":"11111111-2222-3333-4444-555555555555","status":"linked","api_key":"ck_test_fixture"}"#.utf8)
            if case .linked(let linked) = ComposioBrowserAuth.parsePollResult(
                linkedJSON,
                expectedID: "11111111-2222-3333-4444-555555555555"
            ) {
                check("linked api_key was dropped", linked.apiKey == "ck_test_fixture")
            } else {
                failures.append("linked get-session JSON did not parse")
            }

            guard ComposioProvider.isConfigured else {
                for failure in failures { writeSelfTest("  COMPOSIO_WRONG: \(failure)") }
                if failures.isEmpty {
                    writeSelfTest("COMPOSIO_FAILED: not signed in — Settings ▸ Integrations ▸ Sign in with Composio")
                } else {
                    writeSelfTest("COMPOSIO_FAILED: \(failures.count) rule(s) wrong before live call")
                }
                SelfTest.requestTermination()
                return
            }
            if ComposioProvider.looksLikePlatformProjectKey {
                writeSelfTest("COMPOSIO_FAILED: got an ak_… Platform key; Connect MCP needs a For You key from Sign in")
                SelfTest.requestTermination()
                return
            }

            do {
                let tools = try await ComposioProvider.connectAndRefresh()
                check("initialize never completed", MCPClientStore.shared.lastDidInitialize)
                check("initialize returned no session id", !MCPClientStore.shared.lastSessionID.isEmpty)
                let names = Set(tools.map(\.name))
                check(
                    "COMPOSIO_SEARCH_TOOLS missing from tools/list",
                    names.contains("COMPOSIO_SEARCH_TOOLS")
                )
                check(
                    "no Connect meta-tools registered",
                    !names.intersection(ComposioProvider.metaTools).isEmpty
                )

                guard let search = tools.first(where: { $0.name == "COMPOSIO_SEARCH_TOOLS" })
                        ?? AgentToolRegistry.shared.tool(named: "COMPOSIO_SEARCH_TOOLS") else {
                    failures.append("search tool vanished after refresh")
                    for failure in failures { writeSelfTest("  COMPOSIO_WRONG: \(failure)") }
                    writeSelfTest("COMPOSIO_FAILED: \(failures.count) rule(s) wrong")
                    SelfTest.requestTermination()
                    return
                }

                var policy = PermissionPolicy.selfTest
                policy.grants = [PermissionGrant(toolID: search.id, duration: .alwaysThisAction)]
                let result = try await AgentToolExecutor.run(
                    search.name,
                    arguments: [
                        "queries": "[{\"use_case\":\"list my github repositories\"}]",
                    ],
                    policy: policy
                )
                let summary = result.summary
                check("search returned empty text", !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                check(
                    "search looks like an auth error",
                    !summary.localizedCaseInsensitiveContains("invalid consumer")
                        && !summary.localizedCaseInsensitiveContains("unauthorized")
                )
                writeSelfTest("  COMPOSIO_SEARCH: \(summary.prefix(240))")
            } catch {
                failures.append("connect/search failed: \(error.localizedDescription)")
            }

            for failure in failures { writeSelfTest("  COMPOSIO_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "COMPOSIO_OK: Connect MCP initialize, list and search hold"
                          : "COMPOSIO_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runACPSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }
            do {
                let terminalRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("NextNotesACPStdioTerminal-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: terminalRoot, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: terminalRoot) }
                try await ACPStdioTerminationSelfTest.originalCases(root: terminalRoot) { condition, name in
                    check(name, condition)
                }
                var originChecks = 0
                try await ACPSessionOriginSelfTest.originalCases(root: terminalRoot) { condition, name in
                    originChecks += 1
                    check(name, condition)
                }
                SelfTest.diagnostic("ACP_ORIGIN_CHECKS: \(originChecks)")
                var permissionResultChecks = 0
                try await ACPSessionPermissionResultSelfTest.originalCases(root: terminalRoot) { condition, name in
                    permissionResultChecks += 1
                    check(name, condition)
                }
                SelfTest.diagnostic("ACP_PERMISSION_RESULT_CHECKS: \(permissionResultChecks)")
                var currentClientChecks = 0
                try await ACPSessionCurrentClientSelfTest.originalCases(root: terminalRoot) { condition, name in
                    currentClientChecks += 1
                    check(name, condition)
                }
                SelfTest.diagnostic("ACP_CURRENT_CLIENT_CHECKS: \(currentClientChecks)")
                let script = try AgentStdioFixtures.writeACP()
                let session = ACPSession()
                let flags = ACPSelfTestFlags()
                let token = await session.subscribe { event in
                    if event.title.lowercased().contains("secret") { flags.sawThought = true }
                    if event.title == "Inspecting fixture" { flags.sawActivity = true }
                }
                try await session.start(
                    command: AgentStdioFixtures.python,
                    arguments: [script.path],
                    taskID: "selftest-acp",
                    approvePermissions: true
                )
                let reply = try await session.prompt("investigate the fixture")
                let sessionID = await session.sessionID ?? ""
                let initialized = await session.didInitialize
                let permission = await session.permissionRelayed
                let publicTitle = await session.lastPublicTitle
                await session.unsubscribe(token)
                await session.close()

                check("initialize never completed", initialized)
                check("session/new returned no sessionId", sessionID == "fixture-acp")
                check("permission was not relayed", permission)
                check("public activity was missing", flags.sawActivity && publicTitle == "Inspecting fixture")
                check("chain-of-thought leaked as activity", !flags.sawThought)
                check("session produced no reply", reply.contains("ACP session finished"))

                // Production does not set approvePermissions. Drive the actual broker
                // and PermissionGate path with a fixture request, then answer it once.
                // A relay that merely publishes a notice and auto-rejects would fail.
                let gated = ACPSession()
                try await gated.start(
                    command: AgentStdioFixtures.python,
                    arguments: [script.path],
                    taskID: "selftest-acp-gate",
                    approvePermissions: false
                )
                let answer = Task { @MainActor in
                    for _ in 0..<100 {
                        if let request = PermissionGate.shared.pending,
                           request.taskID == "selftest-acp-gate" {
                            let reviewed = request.detail.contains("Edit fixture")
                                && request.risk == .privileged
                            PermissionGate.shared.respond(id: request.id, approved: true)
                            return reviewed
                        }
                        try? await Task.sleep(for: .milliseconds(25))
                    }
                    return false
                }
                let gatedReply = try await gated.prompt("investigate with permission")
                let reviewed = await answer.value
                await gated.close()
                check("ACP request never reached a reviewable permission gate", reviewed)
                check("approved ACP permission did not resume the session", gatedReply.contains("ACP session finished"))

                let cancelledRequest = PermissionRequest(
                    toolID: "mcp.acp_nested_tool", title: "Cancelled fixture",
                    detail: "Must never be approved after cancellation", risk: .privileged,
                    arguments: [:], taskID: "selftest-acp-cancel"
                )
                let pending = Task { await PermissionGate.shared.ask(cancelledRequest) }
                for _ in 0..<40 where PermissionGate.shared.pending?.id != cancelledRequest.id {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                check("cancellation fixture never reached PermissionGate", PermissionGate.shared.pending?.id == cancelledRequest.id)
                pending.cancel()
                let cancelled = await withBoundedWait(.seconds(1)) { await pending.value }
                check("cancelled ACP permission remained pending", cancelled == false && PermissionGate.shared.pending == nil)
                PermissionGate.shared.cancelPending(id: cancelledRequest.id)
            } catch {
                failures.append("ACP session failed: \(error.localizedDescription)")
            }

            for failure in failures { writeSelfTest("  ACP_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "ACP_OK: initialize, session, subscribe and permission relay hold"
                          : "ACP_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    /// Exercises the real pinned Codex / Claude ACP adapters when they are installed.
    /// Unlike the fixture test above, this intentionally fails when no provider adapter
    /// can be resolved, so a release check cannot mistake a protocol fixture for a live
    /// provider integration.
    func runACPProviderSelfTest() {
        Task { @MainActor in
            let resolutionFailures = ACPAgentBackend.resolutionSelfTest()
            if !resolutionFailures.isEmpty {
                for failure in resolutionFailures { writeSelfTest("  ACP_LIVE_WRONG: \(failure)") }
                SelfTest.failed = true
                writeSelfTest("ACP_LIVE_FAILED: provider resolution")
                SelfTest.requestTermination()
                return
            }
            let failures = await ACPAgentBackend.runLiveProviderSelfTest()
            for failure in failures { writeSelfTest("  ACP_LIVE_WRONG: \(failure)") }
            SelfTest.failed = !failures.isEmpty
            writeSelfTest(failures.isEmpty
                          ? "ACP_LIVE_OK: official adapter initialize, session/new and prompt hold"
                          : "ACP_LIVE_FAILED: \(failures.count) provider check(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runActivitySelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }
            do {
                _ = try await AgentToolExecutor.run(
                    "computer.active_app",
                    arguments: [:],
                    policy: .selfTest
                )
                _ = try await AgentToolExecutor.run(
                    "computer.inspect_ui",
                    arguments: [:],
                    policy: .selfTest
                )
                let titles = AgentActivityStore.shared.activities.map(\.title)
                check("a tool run emitted no public activity", titles.contains { AgentActivityProjector.isPublic($0) && !$0.isEmpty })
                check(
                    "inspect did not name the visible window",
                    titles.contains { $0.hasPrefix("Looking at ") }
                )
                if let click = ComputerToolCatalogue.all.first(where: { $0.name == "click" }) {
                    let clickTitle = AgentActivityProjector.title(
                        for: click, arguments: ["id": "secret-element-id"]
                    )
                    check("element id leaked into activity", !clickTitle.contains("secret-element-id"))
                } else {
                    failures.append("click tool missing from catalogue")
                }
                if let search = FilesystemToolCatalogue.all.first(where: { $0.name == "search" }) {
                    let searchTitle = AgentActivityProjector.title(
                        for: search, arguments: ["query": "latest STEP"]
                    )
                    check("file search did not project a human title", searchTitle.contains("latest STEP"))
                    let privateTitle = AgentActivityProjector.title(
                        for: search, arguments: ["query": "secret chain of thought"]
                    )
                    check("private planner text leaked into activity", AgentActivityProjector.isPublic(privateTitle))
                } else {
                    failures.append("filesystem search tool missing from catalogue")
                }
                // IM-17f: the consumer pane's iMessage strings are exactly these
                // two — the connected title and a 2-minute recency line.
                check(
                    "imessage status strings are exactly the two",
                    IMessageStatus.connectedTitle == "iMessage · Connected"
                        && IMessageStatus.lastRequestLine(
                            lastRequest: Date(timeIntervalSince1970: 1_800_000_000),
                            now: Date(timeIntervalSince1970: 1_800_000_120))
                            == "Last request · 2 min ago"
                )
                check(
                    "activity leaked chain-of-thought",
                    titles.allSatisfy { AgentActivityProjector.isPublic($0) }
                )
            } catch {
                failures.append(error.localizedDescription)
            }

            // ---- P1-29: one turn id across the logs, and the moments that had no trace ----
            //
            // These four are the task's own promises, and each one is checked against the real
            // writer rather than a stand-in, because the whole finding was that the pieces
            // existed and did not join. A test that built its own `AgentAuditEntry` would pass
            // with the stamping removed.
            do {
                // 1. The join. The audit's one writer stamps the turn the agent is on and the
                //    conversation the session is in — the same two fields every usage row
                //    already carried, which is what makes `--usage-report` able to walk from
                //    one to the other.
                let turn = RealtimeAgent.shared.currentTurnID
                let conversation = AgentSession.shared.sessionID
                AgentAuditLog.shared.record(kind: .request, title: "p1-29 request row")
                AgentAuditLog.shared.record(kind: .reply, title: "p1-29 reply row")
                let stamped = AgentAuditLog.shared.entries.prefix(2)
                check(
                    "audit row did not carry the current turn id",
                    stamped.allSatisfy { $0.turnID == turn }
                )
                check(
                    "audit row did not carry the conversation id",
                    stamped.allSatisfy { $0.conversationID == conversation }
                )
                // And the id the agent's own usage rows are written with is this one — the
                // join is only real if both sides read the same field.
                check(
                    "the turn the agent reports and the turn the audit stamped differ",
                    RealtimeAgent.shared.currentTurnID == turn
                )

                // 2. The card lifecycle. A card that was shown and a card that went away
                //    unanswered were both invisible in every log that existed, so "did the
                //    person ever get asked?" had no answer at all.
                let request = PermissionRequest(
                    toolID: "selftest.p1_29", title: "p1-29 card", detail: "",
                    risk: .send, arguments: ["secret-argument": "must-not-be-logged"])
                let asked = Task { @MainActor in await PermissionGate.shared.ask(request) }
                // The gate is on the main actor; let the card actually go up before cancelling.
                try? await Task.sleep(for: .milliseconds(120))
                PermissionGate.shared.cancelPending()
                let approved = await asked.value
                check("the cancelled card reported approval", !approved)
                let titles = AgentAuditLog.shared.entries.prefix(6).map(\.title)
                check(
                    "no row recorded that a card was shown",
                    titles.contains("Approval asked")
                )
                check(
                    "no row recorded that a card was cancelled",
                    titles.contains("Approval cancelled")
                )
                // The arguments never reach a row: an approval request carries them, and this
                // file is read by `--usage-report`.
                // `leaked` false is the pass. Scanned over **every** row and every text field
                // the row has, not a window: the arguments must not reach a row anywhere, and a
                // test that only looked at the newest few would have missed a row the tool
                // executor wrote a moment earlier.
                let rowText = AgentAuditLog.shared.entries
                    .map { "\($0.title) \($0.detail) \($0.triggerQuote ?? "")" }
                    .joined(separator: " \u{1} ")
                let leaked = rowText.contains("secret-argument")
                    || rowText.contains("must-not-be-logged")
                // `check` records a failure when its condition is **false**, so the pass
                // direction here is "no leak" — hence the `!`. Getting this backwards is what
                // made the first version of this assertion report a leak that did not exist.
                check("a permission argument leaked into the audit", !leaked)

                // 3. Clear leaves a row, with counts and no words. "New conversation" and
                //    "Forget all conversations" were indistinguishable in every log.
                let before = AgentAuditLog.shared.entries.count
                AgentSession.shared.recordUser("p1-29 text that must not be logged")
                AgentSession.shared.recordAssistant("p1-29 answer that must not be logged")
                AgentSession.shared.startNewConversation()
                let after = AgentAuditLog.shared.entries
                check(
                    "clearing wrote no session row",
                    after.contains { $0.title == "Session ended" }
                )
                let cleared = after.first { $0.title == "Session ended" }
                check(
                    "the clear row carries no message text",
                    !(cleared.map { "\($0.title) \($0.detail)" } ?? "").contains("must not be logged")
                )
                check(
                    "the clear row carries no count",
                    (cleared?.detail ?? "").contains("message(s)")
                )

                // 4. An old line still decodes. The ids postdate the file, and a synthesized
                //    `init(from:)` would have failed on every row written before them.
                let legacy = Data("""
                    {"id":"old","at":"2026-01-02T03:04:05Z","kind":"tool",\
                    "title":"an older build wrote this","detail":"d","toolID":"t"}
                    """.replacingOccurrences(of: "\\\n", with: "\n").utf8)
                do {
                    // The same decoder the store's own `load()` uses, so this is a claim
                    // about the reader that actually reads the file.
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let row = try decoder.decode(AgentAuditEntry.self, from: legacy)
                    check("an old audit line lost its title", row.title == "an older build wrote this")
                    check("an old audit line invented a turn id", row.turnID == nil)
                } catch {
                    failures.append("an audit line without ids no longer decodes: \(error.localizedDescription)")
                }

                // 5. The file rotates. It was append-only and never trimmed, so it grew until
                //    it filled a disk; the in-memory cap was an unnamed 400 next to it.
                check(
                    "the audit file has no size budget",
                    AgentAuditLog.maxFileBytes == UsageLog.defaultMaxBytes
                )
                check(
                    "the in-memory row cap is still unnamed",
                    AgentAuditLog.memoryRows == 400
                )
            } catch {
                failures.append("p1-29: \(error.localizedDescription)")
            }

            failures += await JobReportSelfTest.problems()
            for failure in failures { writeSelfTest("  ACTIVITY_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "ACTIVITY_OK: tool runs project public titles"
                          : "ACTIVITY_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runFilesystemSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("nextnotes-fs-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let path = folder.appendingPathComponent("nextnotes-fs-probe.txt").path
                let written = try FilesystemExecutor.run(
                    AgentToolRegistry.shared.tool(named: "filesystem.write")!,
                    arguments: ["path": path, "text": "fs-probe"]
                )
                check("write produced no file", FileManager.default.fileExists(atPath: path))
                let found = try await AgentToolExecutor.run(
                    "filesystem.search",
                    arguments: ["query": "nextnotes-fs-probe", "folder": folder.path],
                    policy: .selfTest
                )
                check("search missed the file we wrote", found.summary.contains("nextnotes-fs-probe"))
                let read = try FilesystemExecutor.run(
                    AgentToolRegistry.shared.tool(named: "filesystem.read")!,
                    arguments: ["path": path]
                )
                check("read missed the written text", read.summary.contains("fs-probe"))
                _ = written
                do {
                    _ = try await ShellExecutor.run(
                        AgentToolRegistry.shared.tool(named: "shell.run")!,
                        arguments: ["command": "sudo ls"]
                    )
                    failures.append("sudo was executed")
                } catch AgentError.permissionDenied {
                    // Expected.
                } catch {
                    failures.append("sudo failed for the wrong reason: \(error.localizedDescription)")
                }
            } catch {
                failures.append(error.localizedDescription)
            }
            try? FileManager.default.removeItem(at: folder)
            for failure in failures { writeSelfTest("  FS_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "FS_OK: search, read and privileged-shell refuse hold"
                          : "FS_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

    func runBrowserSelfTest() {
        Task { @MainActor in
            var failures: [String] = []
            func check(_ name: String, _ condition: Bool) {
                if !condition { failures.append(name) }
            }
            func launchCDPFixture(_ mode: String) async -> (process: Process, port: Int)? {
                let script = try? AgentStdioFixtures.writeCDP()
                guard let script else { return nil }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: AgentStdioFixtures.python)
                process.arguments = [script.path, "0", mode]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    return nil
                }
                var port = 0
                let deadline = Date().addingTimeInterval(2)
                while Date() < deadline && port == 0 {
                    var ready = pollfd(
                        fd: pipe.fileHandleForReading.fileDescriptor,
                        events: Int16(POLLIN),
                        revents: 0
                    )
                    guard poll(&ready, 1, 50) > 0 else { continue }
                    let data = pipe.fileHandleForReading.availableData
                    if let line = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       let value = Int(line) {
                        port = value
                    }
                }
                guard port > 0 else {
                    process.terminate()
                    return nil
                }
                return (process, port)
            }
            do {
                let snap = try await BrowserToolExecutor.run(
                    AgentToolRegistry.shared.tool(named: "browser.snapshot")!,
                    arguments: [:]
                )
                check(
                    "a non-browser snapshot invented browser elements",
                    snap.summary.contains("not a browser") && AccessibilitySnapshot.isStub(snap.summary)
                )
                check("snapshot invented a Chrome control", !snap.summary.contains("label: OK"))
                let click = try await BrowserToolExecutor.run(
                    AgentToolRegistry.shared.tool(named: "browser.click")!,
                    arguments: ["id": "9.1"]
                )
                check("click ran without a real snapshot id", click.summary.contains("not a browser") || click.summary.contains("No snapshot id"))

                let encoded = BrowserCDPClient.encode(
                    method: "Page.navigate",
                    params: ["url": "https://example.com"],
                    id: 1
                )
                let object = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any]
                check("CDP encode is not JSON", object?["method"] as? String == "Page.navigate")
                check(
                    "a closed debug port reported a browser",
                    await BrowserCDPClient.probe(host: "127.0.0.1", port: 9) == nil
                )
                check(
                    "AX is not the fallback when CDP is down",
                    await BrowserExecutor.preferredBackend(host: "127.0.0.1", port: 9) == .accessibility
                )
                do {
                    _ = try await BrowserExecutor.run(
                        AgentToolRegistry.shared.tool(named: "browser.click")!,
                        arguments: ["id": "1", "targetId": "closed-debugger"],
                        host: "127.0.0.1",
                        port: 9
                    )
                    failures.append("a pinned CDP target fell through to a frontmost AX window")
                } catch {
                    check(
                        "a vanished CDP target failed for the wrong reason",
                        error.localizedDescription.contains("authorized browser target")
                    )
                }
                guard let fixture = await launchCDPFixture("single") else {
                    throw NSError(domain: "BrowserSelfTest", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "CDP fixture never printed a port"])
                }
                defer { fixture.process.terminate() }
                do {
                    let base = URL(string: "http://127.0.0.1:\(fixture.port)")!
                    let targets = try await BrowserCDPClient.listTargets(baseURL: base)
                    check("fixture tab was missed", targets.contains { $0.url.contains("example.com") })
                    check(
                        "fixture probe failed",
                        await BrowserCDPClient.probe(host: "127.0.0.1", port: fixture.port) != nil
                    )
                    check(
                        "CDP was not preferred against the fixture",
                        await BrowserExecutor.preferredBackend(host: "127.0.0.1", port: fixture.port) == .cdp
                    )
                    let structured = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.snapshot")!,
                        arguments: [:],
                        host: "127.0.0.1",
                        port: fixture.port
                    )
                    check(
                        "CDP accessibility tree was not returned",
                        structured.summary.contains("Accessibility:")
                            && structured.summary.contains("button: OK")
                    )
                    if let target = targets.first {
                        do {
                            _ = try await BrowserCDPClient.run(
                                AgentToolRegistry.shared.tool(named: "browser.click")!,
                                arguments: [
                                    "targetId": target.id,
                                    "id": "1",
                                    "_authorizedPageURL": "https://different.example/"
                                ],
                                host: "127.0.0.1",
                                port: fixture.port
                            )
                            failures.append("CDP click acted after the authorized page changed")
                        } catch {
                            check(
                                "changed CDP page failed for the wrong reason",
                                error.localizedDescription.contains("authorized browser page changed")
                            )
                        }
                    }
                }

                // An explicit missing native method permits a compatible read; a
                // refused command or unanswered socket is not a capability answer.
                for mode in ["unsupported-native", "native-refused"] {
                    guard let nativePeer = await launchCDPFixture(mode) else {
                        throw NSError(domain: "BrowserSelfTest", code: 6,
                                      userInfo: [NSLocalizedDescriptionKey: "CDP native-capability fixture never printed a port"])
                    }
                    defer { nativePeer.process.terminate() }
                    do {
                        let snapshot = try await BrowserCDPClient.run(
                            AgentToolRegistry.shared.tool(named: "browser.snapshot")!,
                            arguments: [:], host: "127.0.0.1", port: nativePeer.port)
                        if mode == "unsupported-native" {
                            check("an explicitly unsupported native method lost its compatible snapshot",
                                  snapshot.summary.contains("\"tag\": \"button\"")
                                    && snapshot.summary.contains("button: OK"))
                        } else {
                            failures.append("a refused native snapshot was hidden by a fallback read")
                        }
                    } catch {
                        check("native snapshot capability failed for the wrong reason",
                              mode == "native-refused"
                                && error.localizedDescription.contains("Native snapshot unavailable"))
                    }
                }

                guard let ambiguous = await launchCDPFixture("ambiguous") else {
                    throw NSError(domain: "BrowserSelfTest", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "CDP ambiguous fixture never printed a port"])
                }
                defer { ambiguous.process.terminate() }
                do {
                    let targets = try await BrowserCDPClient.listTargets(
                        baseURL: URL(string: "http://127.0.0.1:\(ambiguous.port)")!
                    )
                    check("CDP ambiguous fixture did not expose two tabs", targets.count == 2)
                    let ambiguousClick = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.click")!,
                        arguments: ["id": "1"],
                        host: "127.0.0.1",
                        port: ambiguous.port
                    )
                    let activeTargetID = await BrowserCDPClient.targetID(
                        for: AgentToolRegistry.shared.tool(named: "browser.click")!,
                        arguments: [:],
                        host: "127.0.0.1",
                        port: ambiguous.port
                    )
                    check(
                        "multi-tab action did not use the advertised active target (id=\(activeTargetID ?? "nil"), result=\(ambiguousClick.summary))",
                        activeTargetID == "2"
                            && ambiguousClick.summary.contains("No snapshot for target id 2")
                    )
                }

                guard let noActive = await launchCDPFixture("ambiguous-none") else {
                    throw NSError(domain: "BrowserSelfTest", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "CDP no-active fixture never printed a port"])
                }
                defer { noActive.process.terminate() }
                do {
                    _ = try await BrowserExecutor.run(
                        AgentToolRegistry.shared.tool(named: "browser.click")!,
                        arguments: ["id": "1"],
                        host: "127.0.0.1",
                        port: noActive.port
                    )
                    failures.append("ambiguous CDP target fell through to Accessibility")
                } catch {
                    check(
                        "ambiguous CDP target failed for the wrong reason",
                        error.localizedDescription.localizedCaseInsensitiveContains("target")
                    )
                }

                guard let silent = await launchCDPFixture("unresponsive") else {
                    throw NSError(domain: "BrowserSelfTest", code: 5,
                                  userInfo: [NSLocalizedDescriptionKey: "CDP unresponsive fixture never printed a port"])
                }
                defer { silent.process.terminate() }
                let stalledAt = ContinuousClock.now
                do {
                    _ = try await BrowserCDPClient.run(
                        AgentToolRegistry.shared.tool(named: "browser.snapshot")!,
                        arguments: [:],
                        host: "127.0.0.1",
                        port: silent.port
                    )
                    failures.append("an unresponsive debugger returned a snapshot")
                } catch {
                    check(
                        "an unresponsive debugger did not exercise the four-second deadline (\(error.localizedDescription), \(stalledAt.duration(to: .now)))",
                        stalledAt.duration(to: .now) >= .seconds(3)
                            && stalledAt.duration(to: .now) < .seconds(6)
                            && error.localizedDescription.contains("did not answer")
                    )
                }

                guard let stale = await launchCDPFixture("stale") else {
                    throw NSError(domain: "BrowserSelfTest", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "CDP stale fixture never printed a port"])
                }
                defer { stale.process.terminate() }
                let staleTarget = BrowserCDPTarget(
                    id: "1",
                    title: "example",
                    url: "https://example.com/",
                    webSocketDebuggerURL: "ws://127.0.0.1:\(stale.port)/devtools"
                )
                BrowserCDPClient.replaceSnapshotCache(
                    for: staleTarget,
                    with: [
                        .init(
                            id: "1",
                            tag: "input",
                            text: "Name"
                        )
                    ]
                )
                let staleClick = try await BrowserCDPClient.run(
                    AgentToolRegistry.shared.tool(named: "browser.click")!,
                    arguments: ["id": "1", "targetId": "1"],
                    host: "127.0.0.1",
                    port: stale.port
                )
                check(
                    "stale snapshot cache did not block action",
                    staleClick.summary.localizedCaseInsensitiveContains("stale")
                    || staleClick.summary.localizedCaseInsensitiveContains("snapshot first")
                )
                let newline = "attacker\nline"
                let encodedJSON = BrowserCDPClient.jsonStringLiteral(newline)
                check(
                    "malicious newline payload is not escaped",
                    !encodedJSON.contains("\n") && encodedJSON.contains("\\n")
                )
                check(
                    "unchanged browser page was treated as a verified click",
                    !BrowserCDPClient.verifiesClick(
                        beforeDOM: "Save", afterDOM: "Save",
                        beforeURL: "https://example.com/form", afterURL: "https://example.com/form",
                        expectedText: nil, expectedURL: nil
                    )
                )
                check(
                    "wrong submit confirmation was treated as verified",
                    !BrowserCDPClient.verifiesClick(
                        beforeDOM: "Save", afterDOM: "Error",
                        beforeURL: "https://example.com/form", afterURL: "https://example.com/form",
                        expectedText: "Saved successfully", expectedURL: nil
                    )
                )
                check(
                    "a generic page change without a stated postcondition was verified",
                    !BrowserCDPClient.verifiesClick(
                        beforeDOM: "Save", afterDOM: "Loading",
                        beforeURL: "https://example.com/form", afterURL: "https://example.com/form",
                        expectedText: nil, expectedURL: nil
                    )
                )
                check(
                    "matching browser destination was not verified",
                    BrowserCDPClient.verifiesClick(
                        beforeDOM: "Save", afterDOM: nil,
                        beforeURL: "https://example.com/form", afterURL: "https://example.com/done",
                        expectedText: nil, expectedURL: "https://example.com/done"
                    )
                )
                BrowserCDPClient.removeSnapshotCache(for: staleTarget)
            } catch {
                failures.append(error.localizedDescription)
            }
            for failure in failures { writeSelfTest("  BROWSER_WRONG: \(failure)") }
            writeSelfTest(failures.isEmpty
                          ? "BROWSER_OK: target binding, stale IDs, debugger deadline and AX safety hold"
                          : "BROWSER_FAILED: \(failures.count) rule(s) wrong")
            SelfTest.requestTermination()
        }
    }

}

final class ACPSelfTestFlags: @unchecked Sendable {
    var sawActivity = false
    var sawThought = false
}

/// Accumulates level statistics from the audio thread during `--selftest-systemaudio`.
final class SelfTestMeter: @unchecked Sendable {
    let lock = NSLock()
    var frames = 0
    var sumOfSquares: Double = 0
    var peak: Float = 0

    func add(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        for sample in samples {
            sumOfSquares += Double(sample) * Double(sample)
            peak = max(peak, abs(sample))
        }
        frames += samples.count
    }

    func summary() -> (frames: Int, rms: Double, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        let rms = frames > 0 ? (sumOfSquares / Double(frames)).squareRoot() : 0
        return (frames, rms, peak)
    }
}

/// Collects segments from `ChunkedTranscriber`'s handler, which runs off the main actor.
actor SelfTestSegments {
    var segments: [TranscriptSegment] = []

    func add(_ segment: TranscriptSegment) {
        segments.append(segment)
    }

    func all() -> [TranscriptSegment] { segments }
}

/// Collects what a self-test's `DictationController` would have typed.
///
/// A class rather than a captured `var`: the injector closure is stored on the controller
/// and called from inside its own task, so the self-test needs a reference to read
/// afterwards.
@MainActor
final class SelfTestInbox {
    var texts: [String] = []
    func append(_ text: String) { texts.append(text) }
    func contents() -> [String] { texts }
}

/// Holds the first injector call until the self-test has canceled that hold and
/// started another. Later calls return immediately.
@MainActor
final class DelayedSelfTestInsert {
    var first: CheckedContinuation<Void, Never>?
    var didWait = false
    var firstIsWaiting: Bool { first != nil }

    func waitForFirst() async -> Bool {
        guard !didWait else { return false }
        didWait = true
        await withCheckedContinuation { continuation in first = continuation }
        return true
    }

    func releaseFirst() {
        first?.resume()
        first = nil
    }
}

/// Collects the hold outcomes a self-test's `DictationController` filed (D-01b).
///
/// Same reason as `SelfTestInbox`: the sink closure is stored on the controller and
/// called from inside its own tasks, so the self-test needs a reference to read
/// afterwards. Outcomes arrive in hold order, so a case reads the slice at or after
/// the index it started at.
@MainActor
final class SelfTestOutcomeSink {
    var reported: [DictationHoldOutcome] = []
    func append(_ outcome: DictationHoldOutcome) { reported.append(outcome) }
    var count: Int { reported.count }
    /// The outcomes reported at or after `index` — the slice one hold's assertions read.
    func outcomes(from index: Int) -> [DictationHoldOutcome] { Array(reported.dropFirst(index)) }
}

/// A formatter that takes about a second, so a hold's `.finishing` tail is long enough
/// for a press to land inside it (D-01b case f). Otherwise identical to a pass-through.
struct SlowSelfTestFormatter: TextFormatter {
    func format(_ raw: String) async -> String {
        try? await Task.sleep(for: .seconds(1))
        return raw
    }
}

/// The model both halves of a hold's cleanup are given, and a record of every call it was
/// asked for (D-12).
///
/// Two jobs, and both are needed. Upper-casing is a pure function of the input, so the text
/// a partly-pre-cleaned dictation produces can be compared byte for byte with the text one
/// pass over the same transcript produces — which is the claim the feature makes. And the
/// log is what turns "only the tail was tidied at key-up" into something a case can assert,
/// since a call that tidied the whole transcript would still produce plausible text.
struct SelfTestTidyFormatter: TextFormatter {
    let recorder: SelfTestCleanupRecorder

    func format(_ raw: String) async -> String {
        await recorder.record(raw)
        return raw.uppercased()
    }
}

/// The calls a `SelfTestTidyFormatter` made, in order. An actor because the cleanup runs off
/// the main actor and the assertions read it from the self-test's own task.
actor SelfTestCleanupRecorder {
    private(set) var texts: [String] = []

    func record(_ text: String) { texts.append(text) }
    func calls() -> [String] { texts }
}

/// A transcription engine that can be asked to misbehave in each of the ways a real one
/// has been observed to.
///
/// Nothing here is a mock of Parakeet — it makes no attempt to transcribe. It exists to
/// put the *controller* in the situations that used to wedge it: a slow start, a `finish()`
/// that never returns, and a transcript stream nobody closes.
actor SelfTestEngine: TranscriptionEngine {
    static let transcript = "self test transcript"

    enum Shape: Sendable {
        /// Starts after `delay`, then yields the fixture (or `text`) and closes cleanly.
        case prompt(delay: Duration, text: String = SelfTestEngine.transcript)
        /// Sleeps `startDelay` in `start()` (a slow model load), counts every fed
        /// frame, and `finish()` yields `"self test transcript <frames>"`. (D-02:
        /// proves the key-down pre-roll is replayed into the engine.)
        case countsFrames(startDelay: Duration)
        /// `start()` throws — the model failed to load. (D-05.)
        case failsStart(String)
        /// `finish()` finishes the stream by throwing — a short-audio model
        /// refusal, or any engine failure on release. (D-04.)
        case throwsOnFinish(String)
        /// `finish()` yields `""` and closes — an empty transcript over real
        /// microphone audio. (D-01b step 8; D-03's speech/silence split.)
        case emptyTranscript
        /// `finish()` never returns — a model load, or a queue a meeting is holding.
        case hangsOnFinish
        /// Yields the fixture but never closes the stream, so anything awaiting the
        /// consuming task waits forever.
        case leavesStreamOpen
        /// Yields each of `partials` `every` apart, the way a streaming recogniser revises
        /// its transcript while the key is still held, then yields the last of them as the
        /// final chunk on `finish()`. (D-12: a transcript that grows *during* the hold is
        /// what the incremental cleanup exists for, and nothing else in this file grows one.)
        case partials([String], every: Duration)
    }

    let shape: Shape
    var continuation: AsyncThrowingStream<TranscriptionChunk, Error>.Continuation?
    /// Frames received through `feed`, whatever the shape. D-02 reads it to prove
    /// pre-roll audio reached the engine.
    var fedFrames = 0
    /// The scheduled partials, for `.partials` only. Canceled by `finish()`, so a closed
    /// stream is not still being written to.
    var partialTask: Task<Void, Never>?
    /// The last partial handed over, which is what `finish()` sends as the final chunk.
    var latest: String?

    init(shape: Shape) { self.shape = shape }

    /// Frames fed so far. The controller owns the engine, so the test holds it
    /// through a box set inside `makeEngine`.
    func framesFed() -> Int { fedFrames }

    func preferredInputFormat() async -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    }

    func start() async throws -> AsyncThrowingStream<TranscriptionChunk, Error> {
        if case .failsStart(let message) = shape {
            throw NSError(
                domain: "SelfTestEngine", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
        }
        let (stream, continuation) = AsyncThrowingStream<TranscriptionChunk, Error>.makeStream()
        self.continuation = continuation
        if case .prompt(let delay, _) = shape, delay > .zero {
            try await Task.sleep(for: delay)
        }
        if case .countsFrames(let startDelay) = shape, startDelay > .zero {
            try await Task.sleep(for: startDelay)
        }
        if case .partials(let texts, let every) = shape {
            // Detached, because the stream has to keep filling while the *caller* is doing
            // something else with the partials — which is the whole point of the shape. The
            // cadence is the recogniser's, not the controller's.
            partialTask = Task.detached(priority: .utility) { [weak self] in
                for text in texts {
                    try? await Task.sleep(for: every)
                    guard !Task.isCancelled else { return }
                    await self?.yield(text)
                }
            }
        }
        return stream
    }

    /// One partial transcript, non-final — so the controller treats it the way it treats a
    /// real one, and the incremental cleanup's stability rule has two of them to compare.
    func yield(_ text: String) {
        guard let continuation else { return }
        latest = text
        continuation.yield(TranscriptionChunk(text: text, isFinal: false))
    }

    func feed(_ chunk: AudioChunk) async {
        fedFrames += Int(chunk.buffer.frameLength)
    }

    func finish() async {
        partialTask?.cancel()
        partialTask = nil
        switch shape {
        case .failsStart:
            break
        case .throwsOnFinish(let message):
            continuation?.finish(throwing: NSError(
                domain: "SelfTestEngine", code: 2,
                userInfo: [NSLocalizedDescriptionKey: message]))
            continuation = nil
        case .emptyTranscript:
            continuation?.yield(TranscriptionChunk(text: "", isFinal: true))
            continuation?.finish()
            continuation = nil
        case .hangsOnFinish:
            // Deliberately unbounded. `Task.sleep` throws on cancellation, and the point is
            // to stay here even when the caller has given up, exactly as a CoreML inference
            // or a llama.cpp decode would.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3_600))
                if Task.isCancelled { break }
            }
        case .leavesStreamOpen:
            continuation?.yield(TranscriptionChunk(text: Self.transcript, isFinal: true))
        case .countsFrames:
            continuation?.yield(TranscriptionChunk(text: "\(Self.transcript) \(fedFrames)", isFinal: true))
            continuation?.finish()
            continuation = nil
        case .prompt(_, let text):
            continuation?.yield(TranscriptionChunk(text: text, isFinal: true))
            continuation?.finish()
            continuation = nil
        case .partials:
            // Whatever the recogniser last said is the final transcript, which is what a
            // real streaming engine does: `finish()` closes the session, it does not retype
            // the dictation from somewhere else.
            continuation?.yield(TranscriptionChunk(text: latest ?? Self.transcript, isFinal: true))
            continuation?.finish()
            continuation = nil
        }
    }
}

/// First `count` mono samples of the D-04 `yes16k.wav` fixture, or nil when it is
/// missing or unreadable (the `--selftest-parakeet` short-audio check then falls
/// back to silence, which still exercises the padding).
///
/// File scope rather than a method so the shared `NextNotesApp.swift` edit stays
/// an append: the `--selftest-parakeet` block is the only caller.
func parakeetShortFixtureSamples(count: Int) -> [Float]? {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/NextNotesBuild/dictation-meetings/fixtures/yes16k.wav")
    guard let file = try? AVAudioFile(forReading: url),
          file.fileFormat.sampleRate == 16_000, file.length > 0 else { return nil }
    let frames = min(count, Int(file.length))
    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: file.fileFormat.sampleRate,
        channels: file.fileFormat.channelCount,
        interleaved: false),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
    else { return nil }
    buffer.frameLength = AVAudioFrameCount(frames)
    guard (try? file.read(into: buffer)) != nil,
          let channel = buffer.floatChannelData?.pointee
    else { return nil }
    return (0..<frames).map { channel[$0] }
}

final class SelfTestMetricReadGate: @unchecked Sendable {
    let lock = NSLock()
    let semaphore = DispatchSemaphore(value: 0)
    var parked = false
    var released = false

    var isParked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parked
    }
    func park() {
        lock.lock()
        parked = true
        lock.unlock()
        // Bounded even if the harness aborts: no infinite blocked actor thread.
        _ = semaphore.wait(timeout: .now() + 15)
    }
    func release() {
        lock.lock()
        let shouldSignal = !released
        released = true
        lock.unlock()
        if shouldSignal { semaphore.signal() }
    }
}

actor SelfTestMetricBlockedEngine: TranscriptionEngine {
    // Positive producer value must reach actual existential consumer and disk usage.
    var startLaneWait: TimeInterval { 1.25 }
    let base = SelfTestEngine(shape: .prompt(delay: .zero))
    let gate: SelfTestMetricReadGate
    init(gate: SelfTestMetricReadGate) { self.gate = gate }
    func preferredInputFormat() async -> AVAudioFormat? { await base.preferredInputFormat() }
    func start() async throws -> AsyncThrowingStream<TranscriptionChunk, Error> {
        try await base.start()
    }
    func feed(_ chunk: AudioChunk) async { await base.feed(chunk) }
    func finish() async { await base.finish() }
    // Intentionally synchronous inside the actor. An async continuation wait
    // would permit actor reentrancy and would not hold the extension getter.
    func parkForMetricRead() { gate.park() }
}

#endif
