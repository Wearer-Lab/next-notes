#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import FluidAudio

/// `--selftest-wake-live`: the wake word made measurable (roadmap P0-1, demo D7).
///
/// Plays the committed fixture set through the production bounded first-hit window and
/// resident-only confirmation, with scratch keywords at the
/// three shipped grid points (sensitivities 0, 0.6 and 1.0, the exact rows of the
/// `WakeWordTuning` header table) and prints hit / false-accept rates plus per-variant
/// attribution. The per-sensitivity grid it prints **replaces** the one-off synthesised
/// runs the tuning header was measured on: same question, committed corpus, re-runnable.
///
/// Fixture set (`Tests/Fixtures/wake/`, see its README for the recipe):
/// - `hits/`: ≥20 clips of the manifest phrase across voices and speech rates, half
///   with a request after the phrase. Optional local microphone captures in
///   `Application Support/Next Notes/WakeWord/LiveFixtures/*.wav` are spotted too and
///   reported as `WAKE_MIC` — rooms no synthesis can fake — but never committed.
/// - `near-miss/`: 32 adversarial negatives grown from the three seeds named in the
///   `WakeWordTuning` header ("hey Bill …", "I will send …", "hey we need …").
/// - `manifest.json`: the phrase, the file list, and what each file is.
///
/// Verdict (printed as `WAKE_HIT n/N`, `WAKE_FALSE n/N`, `WAKE_HIT_RATE x`, then
/// `WAKE_LIVE_OK` / `WAKE_LIVE_FAILED`, the last line being what
/// `Scripts/run-selftest.sh` greps for):
///
/// - The bar is evaluated at the **shipped default, sensitivity 0.6** — what the user
///   experiences. `WAKE_HIT_RATE` is the hit rate there; it fails under 0.8 (D7 needs
///   ≥16/20), and `WAKE_FALSE` fails over 2 — the measured cost of the default in the
///   tuning header, on the same 32 negatives.
/// - The 0.0 and 1.0 columns are diagnostics, not gates: they show the grid the
///   default was chosen from.
///
/// Per-variant attribution comes from `WakeWordKeywords.diagnosticFile` (one display
/// name per pronunciation, sensitivity 1.0): every hit is re-spotted through it and
/// counted under its rule (`WAKE_VARIANT "dropped the h …": 7`), so a red run says
/// *which pronunciations* miss rather than just how many.
///
/// Dual-listener design is kept: the configured listener decides (hit/miss), the
/// generous one only explains (`heardAs`). The test never touches the live
/// `keywords.txt` — every keywords file it writes goes to a temp scratch directory.
///
/// Dispatch lives in `NextNotesApp.runRequestedSelfTest` (that file is not owned by
/// this change; the snippet is returned with it):
///
/// ```swift
/// if arguments.contains("--selftest-wake-live") {
///     Task { @MainActor in
///         let result = WakeWordLiveSelfTest.run(
///             fixtureDirectory: SelfTest.value(after: "--selftest-wake-live").map { URL(fileURLWithPath: $0) }
///         )
///         for line in result.summary { writeSelfTest(line) }
///         writeSelfTest(result.passed ? "WAKE_LIVE_OK: \(result.headline)" : "WAKE_LIVE_FAILED: \(result.headline)")
///         NSApp.terminate(nil)
///     }
///     return true
/// }
/// ```
///
/// Run from the repo root so the default fixture directory resolves:
/// `Scripts/run-selftest.sh --selftest-wake-live [fixture-dir]`.
enum WakeWordLiveSelfTest {
    struct Clip: Decodable, Sendable {
        var file: String
        var text: String
        var voice: String
        var rate: Int
    }

    struct Manifest: Decodable, Sendable {
        var phrase: String
        var hits: [Clip]
        var nearMisses: [Clip]
    }

    struct Outcome: Sendable {
        /// Lines for `writeSelfTest` (stdout + `--selftest-out` + the failed flag).
        var summary: [String]
        var headline: String
        var passed: Bool
    }

    /// The shipped default: what the user experiences, and therefore what the bar
    /// is evaluated at.
    static let headlineSensitivity = 0.6
    /// The grid re-run against the committed set.
    static let gridSensitivities = [0.0, 0.6, 1.0]
    /// D7 needs ≥16/20.
    static let minimumHitRate = 0.8
    /// The tuning header's measured cost of the default on 32 negatives.
    static let maximumFalseAccepts = 2

    /// Optional local microphone captures. Same probe, uncommitted voices in real
    /// rooms. Informational only: a miss here names the file for the user to check
    /// (it may not even contain the phrase) rather than failing the run.
    static var liveFixturesDirectory: URL {
        AppIdentity.applicationSupportDirectory
            .appendingPathComponent("WakeWord/LiveFixtures", isDirectory: true)
    }

    /// Audio files the live-capture probe (and the room recorder) recognise.
    static let captureFileExtensions: Set<String> = ["wav", "aiff", "caf"]

    @MainActor
    static func run(fixtureDirectory: URL?) async -> Outcome {
        var failures: [String] = []
        func fail(_ line: String, _ reasons: inout [String]) {
            SelfTest.diagnostic(line)
            reasons.append(line)
        }

        let resetFailures = SherpaKeywordSpotter.independentAudioResetFailuresForTesting()
        let resetChecks: [(Int32, String)] = [
            (1, "continuous reset preserves stream/audio state"),
            (2, "independent reset succeeds"),
            (4, "independent reset creates only a stream and disposes the old stream"),
            (8, "independent reset clears queued audio and input-finished state"),
            (16, "independent reset retains the model and clears the keyword"),
            (32, "each independent clip receives another fresh stream"),
            (64, "stream allocation failure is refused"),
            (128, "allocation failure disposes stale audio"),
            (256, "allocation failure admits no audio or finish call"),
            (512, "an explicit later reset can recover"),
            (1024, "missing spotter is refused")
        ]
        for (bit, name) in resetChecks where resetFailures & bit != 0 {
            fail("WAKE_STREAM_ISOLATION_FAILED: \(name)", &failures)
        }
        SelfTest.diagnostic("WAKE_STREAM_ISOLATION_CHECKS: \(resetChecks.count) failuresMask=\(resetFailures)")
        if CommandLine.arguments.contains("--wake-stream-isolation-only") {
            return Outcome(summary: [], headline: "independent audio adapter",
                passed: failures.isEmpty)
        }

        guard let directory = resolveFixtureDirectory(explicit: fixtureDirectory) else {
            let hint = "WAKE_LIVE_FIXTURES_MISSING: no manifest.json under Tests/Fixtures/wake "
                + "(run from the repo root, or pass a fixture directory: --selftest-wake-live <dir>)"
            SelfTest.diagnostic(hint)
            return Outcome(
                summary: ["WAKE_HIT 0/0", "WAKE_FALSE 0/0", "WAKE_HIT_RATE 0.00"],
                headline: "no fixture set",
                passed: false
            )
        }

        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData)
        else {
            SelfTest.diagnostic("WAKE_LIVE_FIXTURES_MISSING: cannot decode \(manifestURL.path)")
            return Outcome(
                summary: ["WAKE_HIT 0/0", "WAKE_FALSE 0/0", "WAKE_HIT_RATE 0.00"],
                headline: "manifest unreadable",
                passed: false
            )
        }

        guard WakeWordModelManager.isReadyToLoad else {
            SelfTest.diagnostic("WAKE_LIVE_MODEL_MISSING: \(WakeWordModelManager.unavailableReason)")
            return Outcome(
                summary: ["WAKE_HIT 0/\(manifest.hits.count)", "WAKE_FALSE 0/\(manifest.nearMisses.count)", "WAKE_HIT_RATE 0.00"],
                headline: "keyword model not downloaded",
                passed: false
            )
        }

        let residentBefore = await ParakeetModels.shared.residentManager() != nil
        SelfTest.diagnostic("  WAKE_ASR_RESIDENT_BEFORE: \(residentBefore)")
        // This diagnostic starts before ordinary app warmup. Prepare the SAME
        // installed owner once here; actual wake hits remain resident-only.
        if !residentBefore {
            guard ParakeetModels.isDownloaded else {
                SelfTest.diagnostic("WAKE_LIVE_ASR_UNAVAILABLE: installed ASR artifacts are incomplete; no download attempted")
                return Outcome(summary: [], headline: "ASR is not installed", passed: false)
            }
            // manager() reuses FluidAudio's loader. Its existing offline switch
            // also refuses load-error redownload/cache deletion, not just requests.
            let previousOffline = ModelHub.offlineMode
            ModelHub.offlineMode = true
            defer { ModelHub.offlineMode = previousOffline }
            do {
                _ = try await ParakeetModels.shared.manager()
            } catch {
                SelfTest.diagnostic("WAKE_LIVE_ASR_UNAVAILABLE: \(error.localizedDescription)")
                return Outcome(summary: [], headline: "installed ASR could not load", passed: false)
            }
        }
        guard await ParakeetModels.shared.residentManager() != nil else {
            SelfTest.diagnostic("WAKE_LIVE_ASR_UNAVAILABLE: preparation did not retain a resident manager")
            return Outcome(summary: [], headline: "ASR is not resident", passed: false)
        }
        SelfTest.diagnostic("  WAKE_ASR_RESIDENT_READY: true")

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("nextnotes-wake-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            SelfTest.diagnostic("WAKE_LIVE_FAILED: cannot create scratch dir: \(error.localizedDescription)")
            return Outcome(summary: [], headline: "no scratch dir", passed: false)
        }

        // One listener per grid point, plus the generous explainer. Scratch paths only:
        // writing the manifest phrase into the live keywords.txt is how `--selftest-wake`
        // used to replace the user's configured phrase on disk.
        var spotters: [(sensitivity: Double, spotter: SherpaKeywordSpotter)] = []
        for sensitivity in gridSensitivities {
            let tuning = WakeWordTuning.forSensitivity(sensitivity)
            guard let text = WakeWordKeywords.file(for: manifest.phrase, tuning: tuning) else {
                SelfTest.diagnostic("WAKE_LIVE_FAILED: manifest phrase cannot be encoded for the keyword model")
                return Outcome(summary: [], headline: "phrase unusable", passed: false)
            }
            let url = scratch.appendingPathComponent("keywords-\(sensitivity).txt")
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                spotters.append((sensitivity, try WakeWordModelManager.loadSpotter(keywords: url, tuning: tuning)))
            } catch {
                SelfTest.diagnostic("WAKE_LIVE_FAILED: spotter did not load at sensitivity \(sensitivity): \(error.localizedDescription)")
                return Outcome(summary: [], headline: "spotter failed to load", passed: false)
            }
        }
        var generousRules: [String: String] = [:]
        var generous: SherpaKeywordSpotter?
        if let diagnostic = WakeWordKeywords.diagnosticFile(for: manifest.phrase, tuning: .forSensitivity(1)) {
            let url = scratch.appendingPathComponent("keywords-diagnostic.txt")
            if (try? diagnostic.text.write(to: url, atomically: true, encoding: .utf8)) != nil,
               let loaded = try? WakeWordModelManager.loadSpotter(keywords: url, tuning: .forSensitivity(1)) {
                generous = loaded
                generousRules = diagnostic.rules
            }
        }

        SelfTest.diagnostic(
            "  WAKE_LIVE_PHRASE: \(manifest.phrase) "
                + "(\(manifest.hits.count) hits, \(manifest.nearMisses.count) near-misses from \(directory.path))"
        )

        // MARK: Hits
        var stageOneHits: [Double: Int] = [:]
        var stageOneFalse: [Double: Int] = [:]
        var unavailablePerSensitivity: [Double: Int] = [:]
        var hitsPerSensitivity: [Double: Int] = [:]
        var variantCounts: [String: Int] = [:]
        var missing = 0
        for clip in manifest.hits {
            let url = directory.appendingPathComponent(clip.file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                missing += 1
                fail("  WAKE_LIVE_FIXTURE_MISSING: \(clip.file)", &failures)
                continue
            }
            var fired: [Double] = []
            for (sensitivity, spotter) in spotters {
                guard spotter.reset(independentAudio: true) else {
                    fail("WAKE_LIVE_FAILED: fresh stream unavailable for \(clip.file) @\(sensitivity)", &failures)
                    continue
                }
                let judged = try? await WakeWordAudioMonitor.confirmationForCorpus(
                    wav: url, spotter: spotter, phrase: manifest.phrase,
                    observation: { frames, hitFrame, text, checked in
                        reportConfirmationDetail(file: clip.file, kind: "hit", sensitivity: sensitivity,
                            frames: frames, hitFrame: hitFrame, text: text, checked: checked)
                    })
                if judged != nil { stageOneHits[sensitivity, default: 0] += 1 }
                if judged == .unavailable { unavailablePerSensitivity[sensitivity, default: 0] += 1 }
                if case .confirmed(_)? = judged {
                    hitsPerSensitivity[sensitivity, default: 0] += 1
                    fired.append(sensitivity)
                }
            }
            var rule = generousRules.isEmpty ? "as written" : "unattributed"
            if let explainer = generous {
                guard explainer.reset(independentAudio: true) else {
                    fail("WAKE_LIVE_FAILED: fresh attribution stream unavailable for \(clip.file)", &failures)
                    continue
                }
                if let tag = try? explainer.spot(wav: url) {
                    rule = generousRules[tag] ?? "as written"
                    if fired.contains(1.0) { variantCounts[rule, default: 0] += 1 }
                }
            }
            let marks = gridSensitivities.map { fired.contains($0) ? "hit" : "miss" }.joined(separator: "/")
            SelfTest.diagnostic("  WAKE_LIVE_CLIP \(clip.file) [\(marks)] as \"\(rule)\"")
        }

        // MARK: Near-misses
        var falsePerSensitivity: [Double: Int] = [:]
        for clip in manifest.nearMisses {
            let url = directory.appendingPathComponent(clip.file)
            guard FileManager.default.fileExists(atPath: url.path) else {
                missing += 1
                fail("  WAKE_LIVE_FIXTURE_MISSING: \(clip.file)", &failures)
                continue
            }
            for (sensitivity, spotter) in spotters {
                guard spotter.reset(independentAudio: true) else {
                    fail("WAKE_LIVE_FAILED: fresh stream unavailable for \(clip.file) @\(sensitivity)", &failures)
                    continue
                }
                let judged = try? await WakeWordAudioMonitor.confirmationForCorpus(
                    wav: url, spotter: spotter, phrase: manifest.phrase,
                    observation: { frames, hitFrame, text, checked in
                        reportConfirmationDetail(file: clip.file, kind: "near-miss", sensitivity: sensitivity,
                            frames: frames, hitFrame: hitFrame, text: text, checked: checked)
                    })
                if judged != nil { stageOneFalse[sensitivity, default: 0] += 1 }
                if judged == .unavailable { unavailablePerSensitivity[sensitivity, default: 0] += 1 }
                if case .confirmed(_)? = judged {
                    falsePerSensitivity[sensitivity, default: 0] += 1
                    var rule = ""
                    if let explainer = generous, sensitivity == headlineSensitivity {
                        guard explainer.reset(independentAudio: true) else {
                            fail("WAKE_LIVE_FAILED: fresh attribution stream unavailable for \(clip.file)", &failures)
                            continue
                        }
                        if let tag = try? explainer.spot(wav: url) {
                            rule = " as \"\(generousRules[tag] ?? tag)\""
                        }
                    }
                    SelfTest.diagnostic("  WAKE_LIVE_FALSE_ACCEPT \(clip.file) @\(sensitivity)\(rule) — “\(clip.text)”")
                }
            }
        }

        // Stage-one diagnostics remain distinct: confirmation cannot recover a miss.
        for sensitivity in gridSensitivities {
            SelfTest.diagnostic("  WAKE_STAGE_ONE_GRID sens=\(sensitivity) hits=\(stageOneHits[sensitivity] ?? 0)/\(manifest.hits.count) false=\(stageOneFalse[sensitivity] ?? 0)/\(manifest.nearMisses.count)")
            SelfTest.diagnostic("  WAKE_CONFIRMATION_UNAVAILABLE sens=\(sensitivity) candidates=\(unavailablePerSensitivity[sensitivity] ?? 0)")
        }
        // MARK: Grid (production two-stage verdict, unchanged acceptance bars)
        for sensitivity in gridSensitivities {
            let hits = hitsPerSensitivity[sensitivity] ?? 0
            let falses = falsePerSensitivity[sensitivity] ?? 0
            SelfTest.diagnostic(
                "  WAKE_LIVE_GRID sens=\(sensitivity) hits=\(hits)/\(manifest.hits.count) false=\(falses)/\(manifest.nearMisses.count)"
            )
        }
        for rule in variantCounts.keys.sorted() {
            SelfTest.diagnostic("  WAKE_VARIANT \"\(rule)\": \(variantCounts[rule] ?? 0)")
        }

        // MARK: Local microphone captures (stage-one informational only)
        if !CommandLine.arguments.contains("--wake-corpus-only") {
            reportLiveCaptures(generous: generous, generousRules: generousRules)
        }

        let headlineHits = hitsPerSensitivity[headlineSensitivity] ?? 0
        let headlineFalse = falsePerSensitivity[headlineSensitivity] ?? 0
        let hitRate = manifest.hits.isEmpty ? 0 : Double(headlineHits) / Double(manifest.hits.count)
        let unavailable = unavailablePerSensitivity[headlineSensitivity] ?? 0
        if unavailable > 0 {
            failures.append("wake confirmation unavailable for \(unavailable) candidate(s); resident ASR required for acoustic acceptance")
        }
        if missing > 0 { failures.append("\(missing) fixture file(s) missing") }
        if hitRate < minimumHitRate {
            failures.append("hit rate \(String(format: "%.2f", hitRate)) under \(minimumHitRate) at sensitivity \(headlineSensitivity)")
        }
        if headlineFalse > maximumFalseAccepts {
            failures.append("\(headlineFalse) false accepts over \(maximumFalseAccepts) at sensitivity \(headlineSensitivity)")
        }

        let summary = [
            "WAKE_HIT \(headlineHits)/\(manifest.hits.count)",
            "WAKE_FALSE \(headlineFalse)/\(manifest.nearMisses.count)",
            "WAKE_HIT_RATE \(String(format: "%.2f", hitRate))",
            "WAKE_CONFIRMATION_UNAVAILABLE \(unavailable)",
        ]
        let headline = "\(headlineHits)/\(manifest.hits.count) hits, "
            + "\(headlineFalse)/\(manifest.nearMisses.count) false at sens \(headlineSensitivity)"
            + (failures.isEmpty ? "" : " — \(failures.joined(separator: "; "))")
        return Outcome(summary: summary, headline: headline, passed: failures.isEmpty)
    }

    // MARK: - Fixture resolution

    /// Escaped text from the same recognized authored-fixture window, not a
    /// transcription of optional local microphone captures or a second ASR pass.
    @MainActor
    private static func reportConfirmationDetail(file: String, kind: String, sensitivity: Double,
        frames: Int, hitFrame: Int, text: String, checked: WakePhraseConfirmation.Result) {
        guard SelfTest.isRunning, CommandLine.arguments.contains("--selftest-wake-live"),
              CommandLine.arguments.contains("--wake-corpus-only"),
              CommandLine.arguments.contains("--wake-confirmation-details") else { return }
        let detail: [String: Any] = [
            "file": file, "kind": kind, "sensitivity": sensitivity,
            "windowFrames": frames, "firstHitFrame": hitFrame, "sampleRate": 16_000,
            "transcript": text, "accepted": checked.accepted, "closeness": checked.closeness,
            "reason": checked.reason, "matchedWords": checked.matchedWords, "remainder": checked.remainder,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else {
            SelfTest.diagnostic("WAKE_CONFIRMATION_DETAIL_UNAVAILABLE: output encoding failed")
            return
        }
        SelfTest.diagnostic("WAKE_CONFIRMATION_DETAIL " + line)
    }

    /// Explicit path first, then `Tests/Fixtures/wake` under the working directory
    /// (true when launched via `Scripts/run-selftest.sh` from the repo root).
    static func resolveFixtureDirectory(explicit: URL?) -> URL? {
        if let explicit {
            let manifest = explicit.appendingPathComponent("manifest.json")
            if FileManager.default.fileExists(atPath: manifest.path) { return explicit }
            return nil
        }
        let relative = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/Fixtures/wake", isDirectory: true)
        if FileManager.default.fileExists(atPath: relative.appendingPathComponent("manifest.json").path) {
            return relative
        }
        return nil
    }

    @MainActor
    private static func reportLiveCaptures(
        generous: SherpaKeywordSpotter?,
        generousRules: [String: String]
    ) {
        let directory = liveFixturesDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter({ captureFileExtensions.contains($0.pathExtension.lowercased()) }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) else {
            SelfTest.diagnostic("  WAKE_MIC: no local captures (record into \(directory.path) to cover real rooms)")
            return
        }
        guard !files.isEmpty else {
            SelfTest.diagnostic("  WAKE_MIC: no local captures (record into \(directory.path) to cover real rooms)")
            return
        }
        // Reuse the wide-open grid listener for captures: the question is audibility,
        // not the shipped threshold.
        let tuning = WakeWordTuning.forSensitivity(1)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("nextnotes-wake-live-captures-\(UUID().uuidString).txt")
        guard let phrase = currentManifestPhrase(),
              let text = WakeWordKeywords.file(for: phrase, tuning: tuning),
              (try? text.write(to: scratch, atomically: true, encoding: .utf8)) != nil,
              let spotter = try? WakeWordModelManager.loadSpotter(keywords: scratch, tuning: tuning)
        else {
            SelfTest.diagnostic("  WAKE_MIC: could not build a listener for local captures")
            return
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        var heard = 0
        for file in files {
            spotter.reset()
            let hit = (try? spotter.spot(wav: file)) != nil
            if hit { heard += 1 }
            var rule = ""
            if let explainer = generous {
                explainer.reset()
                if let tag = try? explainer.spot(wav: file) {
                    rule = " as \"\(generousRules[tag] ?? tag)\""
                }
            }
            SelfTest.diagnostic(hit
                ? "  WAKE_MIC_HIT \(file.lastPathComponent)\(rule)"
                : "  WAKE_MIC_MISS \(file.lastPathComponent)\(rule) — check it contains the phrase")
        }
        SelfTest.diagnostic("  WAKE_MIC: \(heard)/\(files.count) local captures heard (stage one only; room acceptance remains open)")
    }

    static func currentManifestPhrase() -> String? {
        guard let directory = resolveFixtureDirectory(explicit: nil),
              let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return nil }
        return manifest.phrase
    }
}
#else
import Foundation

enum WakeWordLiveSelfTest {
    static var liveFixturesDirectory: URL {
        AppIdentity.applicationSupportDirectory
            .appendingPathComponent("WakeWord/LiveFixtures", isDirectory: true)
    }
    static let captureFileExtensions: Set<String> = ["wav", "aiff", "caf"]
    @MainActor
    static func currentManifestPhrase() -> String? { nil }
}
#endif
