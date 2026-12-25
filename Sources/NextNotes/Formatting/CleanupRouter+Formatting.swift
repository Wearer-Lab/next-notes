#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import NextNotesCore

extension CleanupRouter {
    /// Short + clean must not invoke a model seam. A counting formatter is the
    /// model; the last printed line is `CLEANUP_ROUTER_OK` or `CLEANUP_ROUTER_FAILED`.
    ///
    /// Under simulated pressure, messy-but-short and soft-only borderline cases
    /// must also skip the model seam.
    ///
    /// Runs as `--selftest-cleanup-router`. Pure policy plus a counting seam, so it needs no
    /// model and no permission.
    @discardableResult
    static func runSelfTest() async -> Bool {
        var failures = await DictationCleanupLatencySelfTest.failures()
        failures += await RuleBasedFormatter.unicodeCapitalizationFailures()
        failures += await IncrementalCleanupSession.cancelledLaneFailures()

        let s1 = preferredEngine(choice: .s1Mini, fixesGrammar: false)
        if s1 != .s1Mini {
            failures.append("preferredEngine(s1, grammar off) was \(s1), expected s1Mini")
        }
        let s1Grammar = preferredEngine(choice: .s1Mini, fixesGrammar: true)
        if s1Grammar != .apple {
            failures.append("preferredEngine(s1, grammar on) was \(s1Grammar), expected apple")
        }
        let apple = preferredEngine(choice: .apple, fixesGrammar: true)
        if apple != .apple {
            failures.append("preferredEngine(apple) was \(apple), expected apple")
        }
        // MiniCPM takes instructions either way: the grammar switch changes its
        // prompt, and Apple stays its fallback inside the formatter itself.
        let miniCPM = preferredEngine(choice: .miniCPM, fixesGrammar: true)
        if miniCPM != .miniCPM {
            failures.append("preferredEngine(miniCPM, grammar on) was \(miniCPM), expected miniCPM")
        }
        let miniCPMPunctuation = preferredEngine(choice: .miniCPM, fixesGrammar: false)
        if miniCPMPunctuation != .miniCPM {
            failures.append(
                "preferredEngine(miniCPM, grammar off) was \(miniCPMPunctuation), expected miniCPM"
            )
        }

        let onDevice = makeSemantic(
            .appLLM,
            preferences: CleanupPreferences(tone: .balanced, formatsLists: true, context: .general),
            fixesGrammar: true,
            target: .plain(bundleID: "", displayName: "the focused app"),
            context: .empty
        )
        if !(onDevice is AppLLMCleanupFormatter) {
            failures.append("makeSemantic(.appLLM) did not return AppLLMCleanupFormatter")
        }

        struct Case {
            let id: String
            let input: String
            let engine: CleanupSemanticEngine
            var formatsLists = false
            var targetRendersLists = false
            var mentionsScreenName = false
            var skipsModelWhenBusy = false
            var pressure: CleanupComputePressure = .idle
            let expectModel: Bool
        }

        let underPressure = CleanupComputePressure.simulated(realtimeASRBusy: true)
        let notesPressure = CleanupComputePressure.simulated(notesBusy: true)
        let memoryPressure = CleanupComputePressure.simulated(memoryWarning: true)

        let messyShort = "the tests is passing on my machine but they was failing in ci yesterday"
        let longClean = "We finished the review this morning and everyone signed off on the plan. "
            + "The release is scheduled for Friday afternoon as discussed."
        let spokenList = "First milk. Second eggs. Third bread."
        let namesFile = "Open the acoustic echo file."

        let cases: [Case] = [
            // Quality by default: an idle Mac sends short, tidy text to the model too.
            Case(id: "short-clean", input: "The build is green.", engine: .apple, expectModel: true),
            Case(id: "short-raw", input: "hello", engine: .apple, expectModel: true),
            Case(id: "ship-it", input: "Ship it.", engine: .s1Mini, expectModel: true),
            Case(id: "question-stays-a-question", input: "what is the capital of france",
                 engine: .apple, expectModel: true),
            // Nothing left after the rules pass is still nothing to send.
            Case(id: "filler-only", input: "um uh", engine: .apple, expectModel: false),
            Case(id: "agreement", input: messyShort, engine: .apple, expectModel: true),
            Case(id: "self-correction",
                 input: "so um i need to send the report by friday no wait make that thursday",
                 engine: .apple, expectModel: true),
            Case(id: "stutter", input: "we we need to to check the the database connection again",
                 engine: .s1Mini, expectModel: true),
            Case(id: "long-clean", input: longClean, engine: .apple, expectModel: true),
            Case(id: "spoken-list", input: spokenList, engine: .apple,
                 formatsLists: true, targetRendersLists: true, expectModel: true),
            Case(id: "spoken-list-s1-still-cleans", input: spokenList, engine: .s1Mini,
                 formatsLists: true, targetRendersLists: true, expectModel: true),
            Case(id: "names-screen-item", input: namesFile, engine: .apple,
                 mentionsScreenName: true, expectModel: true),

            // A busy Mac with the setting off — the default — skips nothing.
            Case(id: "busy-setting-off-short-clean", input: "The build is green.", engine: .apple,
                 pressure: underPressure, expectModel: true),
            Case(id: "busy-setting-off-messy-short", input: messyShort, engine: .apple,
                 pressure: memoryPressure, expectModel: true),

            // Setting on: short and soft-only stay on rules while the Mac is busy.
            Case(id: "busy-short-clean", input: "The build is green.", engine: .apple,
                 skipsModelWhenBusy: true, pressure: underPressure, expectModel: false),
            Case(id: "busy-messy-short-asr", input: messyShort, engine: .apple,
                 skipsModelWhenBusy: true, pressure: underPressure, expectModel: false),
            Case(id: "busy-messy-short-notes",
                 input: "we we need to to check the the database connection again", engine: .apple,
                 skipsModelWhenBusy: true, pressure: notesPressure, expectModel: false),
            Case(id: "busy-messy-short-memory",
                 input: "so um i need to send the report by friday no wait make that thursday",
                 engine: .apple, skipsModelWhenBusy: true, pressure: memoryPressure, expectModel: false),
            Case(id: "busy-borderline-long-clean", input: longClean, engine: .apple,
                 skipsModelWhenBusy: true, pressure: underPressure, expectModel: false),
            Case(id: "busy-borderline-spoken-list", input: spokenList, engine: .apple,
                 formatsLists: true, targetRendersLists: true,
                 skipsModelWhenBusy: true, pressure: underPressure, expectModel: false),
            // Setting on and busy: long + hard still reaches the user's Stage B engine.
            Case(id: "busy-long-hard-still-semantic",
                 input: longClean.replacingOccurrences(of: "as discussed.", with: "as discussed, but ")
                    + "the tests is still red on main and they was failing all morning.",
                 engine: .apple, skipsModelWhenBusy: true, pressure: underPressure, expectModel: true),
            // Setting on and busy: a named file keeps the model, because rules cannot tag it.
            Case(id: "busy-names-screen-item", input: namesFile, engine: .apple,
                 mentionsScreenName: true, skipsModelWhenBusy: true, pressure: underPressure,
                 expectModel: true),
            // ...but S1-mini cannot use the names, so they buy it no exemption.
            Case(id: "busy-names-screen-item-s1", input: namesFile, engine: .s1Mini,
                 mentionsScreenName: true, skipsModelWhenBusy: true, pressure: underPressure,
                 expectModel: false),
        ]

        let rules = RuleBasedFormatter()
        for test in cases {
            let afterRules = await rules.format(test.input)
            let decision = decide(
                raw: test.input,
                afterRules: afterRules,
                engine: test.engine,
                formatsLists: test.formatsLists,
                targetRendersLists: test.targetRendersLists,
                mentionsScreenName: test.mentionsScreenName,
                skipsModelWhenBusy: test.skipsModelWhenBusy,
                pressure: test.pressure
            )
            let expectsNameReason = test.mentionsScreenName && test.engine.acceptsInstructions
            if decision.reasons.contains(.namesScreenItem) != expectsNameReason {
                failures.append(
                    "\(test.id): namesScreenItem reason was "
                        + "\(decision.reasons.contains(.namesScreenItem)), expected \(expectsNameReason)"
                )
            }
            if decision.usesModel != test.expectModel {
                failures.append(
                    "\(test.id): decide used model=\(decision.usesModel) "
                        + "(\(decision.reasons.map(\.rawValue).joined(separator: ","))), "
                        + "expected \(test.expectModel)"
                )
            }
            if test.pressure.isUnderPressure, !test.expectModel {
                let idleWouldModel = decide(
                    raw: test.input,
                    afterRules: afterRules,
                    engine: test.engine,
                    formatsLists: test.formatsLists,
                    targetRendersLists: test.targetRendersLists,
                    mentionsScreenName: test.mentionsScreenName,
                    skipsModelWhenBusy: test.skipsModelWhenBusy,
                    pressure: .idle
                ).usesModel
                if idleWouldModel, !decision.reasons.contains(.deferredUnderPressure) {
                    failures.append(
                        "\(test.id): deferred under pressure without deferredUnderPressure "
                            + "(\(decision.reasons.map(\.rawValue).joined(separator: ",")))"
                    )
                }
            }

            let counter = CounterBox()
            let router = CleanupRouter(
                semantic: CountingFormatter(box: counter),
                engine: test.engine,
                rules: rules,
                formatsLists: test.formatsLists,
                targetRendersLists: test.targetRendersLists,
                mentionsScreenName: test.mentionsScreenName,
                skipsModelWhenBusy: test.skipsModelWhenBusy,
                pressureSample: { test.pressure }
            )
            _ = await router.format(test.input)
            let calls = await counter.count
            if test.expectModel, calls == 0 {
                failures.append("\(test.id): expected the model seam to run, it was not invoked")
            }
            if !test.expectModel, calls != 0 {
                failures.append("\(test.id): model seam invoked \(calls) time(s) on a rules-only case")
            }
        }

        // Probe shape: idle sample is a value type; simulated flags raise isUnderPressure.
        if CleanupComputePressure.idle.isUnderPressure {
            failures.append("CleanupComputePressure.idle reported under pressure")
        }
        if !CleanupComputePressure.simulated(realtimeASRBusy: true).isUnderPressure {
            failures.append("simulated realtimeASRBusy did not raise pressure")
        }
        if !CleanupComputePressure.simulated(notesBusy: true).isUnderPressure {
            failures.append("simulated notesBusy did not raise pressure")
        }

        // A hold's own pre-clean is not pressure on its own tail. During the hold the
        // hold's ASR owns the lane; the MiniCPM pre-clean asks the lane the way production
        // does (`tryAcquire(.realtimeAgent)`), is refused and leaves no job behind, so at
        // key-up — ASR released — the probe reads idle and a short transcript still
        // reaches the model with `cleanupSkipsModelWhenBusy` on. The old pre-clean queued
        // `.background` behind the ASR and the key-up probe read `notesBusy`.
        do {
            let lane = ComputeScheduler()
            let holdASR = await lane.acquire(.realtimeASR)
            if let stray = await lane.tryAcquire(.realtimeAgent) {
                failures.append("own pre-clean: took the lane from the hold's live ASR")
                await lane.release(stray)
            }
            await lane.release(holdASR)
            let keyUp = await CleanupPressureProbe.sample(scheduler: lane)
            if keyUp.notesBusy || keyUp.realtimeASRBusy {
                failures.append("own pre-clean: the key-up probe read the hold's own pre-clean as busy")
            }
            let decision = decide(
                raw: "so we we should ship it",
                afterRules: "So we we should ship it",
                engine: .miniCPM,
                skipsModelWhenBusy: true,
                pressure: CleanupComputePressure.simulated(
                    realtimeASRBusy: keyUp.realtimeASRBusy, notesBusy: keyUp.notesBusy)
            )
            if !decision.usesModel {
                failures.append("own pre-clean: a short tail was deferred to rules by its own pre-clean")
            }
        }

        // Stage C, end to end through the router rather than through `SpokenStructure`
        // alone: a list the speaker spoke has to survive the whole pipeline, including the
        // engine that takes no instructions and including a target app that renders nothing.
        failures += SpokenStructure.selfTestFailures()
        failures += await structureThroughRouterFailures()
        failures += await structurePlanFailures()
        failures += CleanupGuard.selfTestFailures()
        failures += RuleBasedFormatter.selfTestFailures()
        failures += SentenceChunker.selfTestFailures()
        failures += await StructurePlan.selfTestFailures()
        failures += await DictationController.finishingPreviewFailures()
        failures += await MiniCPMCleanupFormatter.selfTestFailures()
        failures += salvageFailures()
        failures += traceFailures()
        failures += await prewarmTraceFailures()
        failures += await warmthTimeoutFailures()
        failures += await launchWarmupFailures()

        // Opt-in, and off by default for a reason: this suite is the fast one every other
        // build runs, and the probe makes a dozen live model calls. `--probe-layout`
        // alongside the flag turns it on.
        if StructurePlanProbe.isRequested {
            await StructurePlanProbe.run()
        }

        // D-06, same shape: `--probe-cleanup-warmth <none|prewarm|respond>` beside the
        // flag times one real cleanup after that warm-up mode and asserts nothing.
        if CleanupWarmthProbe.isRequested {
            await CleanupWarmthProbe.run()
        }

        // D-08, same shape again: `--probe-chunk-width` beside the flag times the same two
        // groups at width 1 and width 2 on the real model and asserts nothing.
        if ChunkWidthProbe.isRequested {
            await ChunkWidthProbe.run()
        }

        if failures.isEmpty {
            emit("CLEANUP_ROUTER_OK")
            return true
        }
        for failure in failures { emit("  \(failure)") }
        emit("CLEANUP_ROUTER_FAILED: \(failures.count) case(s)")
        return false
    }

    /// The regression this whole workstream exists to stop: "first point… second point…
    /// third point…" dictated with the shipping settings (S1-mini, grammar off, a plain
    /// target) and arriving as prose.
    ///
    /// `KeepAsIsFormatter` stands in for the model so the check needs no download — which is
    /// exactly right, because the claim under test is that structure no longer depends on the
    /// model at all.
    static func structureThroughRouterFailures() async -> [String] {
        var failures: [String] = []
        let spoken = "Here is the plan. Start the list. First point, ship the installer. "
            + "Second point, write the release note. Third point, tell the beta group. "
            + "Close the list."

        let targets: [(String, OutputProfile)] = [
            ("markdown target", OutputProfile(
                bundleID: "md.obsidian",
                displayName: "Obsidian",
                capabilities: [.markdown, .bullets, .numbered, .tables, .code]
            )),
            ("plain target", .plain(bundleID: "com.apple.MobileSMS", displayName: "Messages")),
        ]

        for (label, target) in targets {
            for engine in [CleanupSemanticEngine.s1Mini, .apple] {
                let router = CleanupRouter(
                    semantic: KeepAsIsFormatter(),
                    engine: engine,
                    formatsLists: true,
                    targetRendersLists: !target.isPlain,
                    target: target
                )
                let output = await router.format(spoken)
                for line in ["1. Ship the installer", "2. Write the release note",
                             "3. Tell the beta group"] where !output.contains(line) {
                    failures.append(
                        "\(label)/\(engine.rawValue): spoken list was not formatted, "
                            + "missing \(line.debugDescription) \u{2014} got "
                            + output.replacingOccurrences(of: "\n", with: " \u{21B5} ")
                    )
                }
                if output.localizedCaseInsensitiveContains("start the list") {
                    failures.append("\(label)/\(engine.rawValue): the spoken marker was typed out")
                }
            }

            // ...and the switch has to work in the other direction too.
            let off = CleanupRouter(
                semantic: KeepAsIsFormatter(),
                engine: .s1Mini,
                formatsLists: false,
                target: target
            )
            let unformatted = await off.format(spoken)
            if unformatted.contains("1. Ship the installer") {
                failures.append("\(label): formatting was applied with the switch off")
            }
        }

        // The grammar route, stated as an assertion rather than as a comment: the engine a
        // hold reaches has to be one that can do what the switch promises.
        if !preferredEngine(choice: .s1Mini, fixesGrammar: true).acceptsInstructions {
            failures.append("grammar on still routes to an engine that takes no instructions")
        }
        if preferredEngine(choice: .s1Mini, fixesGrammar: false).acceptsInstructions {
            failures.append("grammar off no longer routes to the punctuation-only engine")
        }

        // Long transcripts are split rather than dropped.
        let long = Array(repeating: "The build is green and the tests are passing.", count: 40)
            .joined(separator: " ")
        let chunks = SentenceChunker.chunks(long, maxWords: 120)
        if chunks.count < 2 {
            failures.append("a \(SentenceChunker.wordCount(long))-word transcript was not chunked")
        }
        if chunks.joined(separator: " ") != long {
            failures.append("chunking did not preserve the transcript")
        }
        if let overlong = chunks.first(where: { SentenceChunker.wordCount($0) > 120 }) {
            failures.append("a chunk of \(SentenceChunker.wordCount(overlong)) words exceeds the budget")
        }

        // Out of time, the tail is left as spoken rather than the whole pass being lost —
        // and the record has to say so, because otherwise it is a silent partial cleanup.
        let budgetTrace = CleanupTrace()
        let starved = ChunkedFormatter(
            inner: KeepAsIsFormatter(),
            trace: budgetTrace,
            budget: .zero
        )
        let survived = await starved.format(long)
        if survived != long {
            failures.append("an out-of-budget chunked pass changed the transcript")
        }
        if budgetTrace.snapshot.fallbackReason == nil {
            failures.append("an out-of-budget chunked pass recorded no reason")
        }

        // The budget has to hold when it runs out *during* the pass, which is the only way
        // it ever runs out in production. A zero budget starts no call at all and so proves
        // nothing about the case that lost this user their cleanup: a group dispatched with
        // a sliver of budget left, running for its own full ceiling, and carrying the whole
        // stage past the controller's deadline.
        //
        // Five groups, so the third wave is the one that hits the wall: the shared `long`
        // fixture splits into four, two waves of 200 ms fit inside the 500 ms budget, and
        // the mid-pass case this block exists to prove is never exercised — a green run
        // that tested nothing, until the record assertion below caught the absence.
        let stallLong = Array(repeating: "The build is green and the tests are passing.", count: 60)
            .joined(separator: " ")
        let stallGroups = SentenceChunker.chunks(stallLong, maxWords: 120)
        if stallGroups.count < 5 {
            failures.append(
                "the mid-pass budget fixture split into \(stallGroups.count) group(s), "
                    + "too few to outlast two waves"
            )
        }
        let stallTrace = CleanupTrace()
        let stallBox = CounterBox()
        let ceiling = Duration.milliseconds(200)
        let stallBudget = Duration.milliseconds(500)
        let stalled = ChunkedFormatter(
            inner: StallingFormatter(ceiling: ceiling, box: stallBox),
            trace: stallTrace,
            budget: stallBudget,
            perCallTimeout: { _ in ceiling }
        )
        let stallBegan = ContinuousClock.now
        let stalledOutput = await stalled.format(stallLong)
        let stallElapsed = ContinuousClock.now - stallBegan
        let calls = await stallBox.count
        if calls == 0 {
            failures.append("the mid-pass budget case started no call, so it proves nothing")
        }
        // Generous slack for a loaded machine; the point is that it cannot be `budget` plus
        // a whole extra call, which is what the old check-before-dispatch allowed.
        if stallElapsed > stallBudget + ceiling {
            failures.append(
                "a chunked pass with a \(stallBudget) budget and a \(ceiling) per-call "
                    + "ceiling ran for \(stallElapsed)"
            )
        }
        if SentenceChunker.wordCount(stalledOutput) != SentenceChunker.wordCount(stallLong) {
            failures.append("the out-of-budget tail was not left as spoken")
        }
        if stallTrace.snapshot.fallbackReason == nil {
            failures.append("a pass that ran out of budget mid-way recorded no reason")
        }

        // A model that flattens the formatting back into prose must not be allowed to. This
        // is Apple's on-device model on a spoken quotation, and before Stage C moved in
        // front of the model it was the reason "quote … end quote" came out as neither.
        for (label, target) in targets {
            let prosifyTrace = CleanupTrace()
            let router = CleanupRouter(
                semantic: ProsifyingFormatter(),
                engine: .apple,
                formatsLists: true,
                targetRendersLists: !target.isPlain,
                target: target,
                trace: prosifyTrace
            )
            let output = await router.format(spoken)
            for line in ["1. Ship the installer", "2. Write the release note"]
            where !output.contains(line) {
                failures.append(
                    "\(label): a model that un-formats the text lost \(line.debugDescription) "
                        + "\u{2014} got " + output.replacingOccurrences(of: "\n", with: " \u{21B5} ")
                )
            }
            if prosifyTrace.snapshot.structureApplied?.isEmpty != false {
                failures.append("\(label): structure was applied but the record does not say so")
            }
        }

        failures += await chunkedWaveFailures()
        failures += await incrementalFailures()

        return failures
    }

    /// D-08: a chunked pass against a model that answers one call at a time.
    ///
    /// Width 2 sends two sentence groups into the model together and times each as if it had
    /// the machine to itself. Apple's model does not: the second request waits for the first.
    /// Three of this Mac's chunked runs since 2026-09-23 lost their whole cleanup that way
    /// (Σ model 18.79 s in a 9.77 s wall, timed out) with the 26 s pass budget barely
    /// touched, and only the group the key-down staged session happens to serve ever ran
    /// prewarmed.
    static func chunkedWaveFailures() async -> [String] {
        var failures: [String] = []
        // Every case forces cold, so the budget a call is given is a number this test chose
        // rather than whatever the process last measured — `warmWindow = -1 s` makes every
        // elapsed reading fall outside it, which is D-07's injection point.
        let savedWindow = await MainActor.run { AppleModelWarmth.warmWindow }
        await MainActor.run { AppleModelWarmth.warmWindow = .seconds(-1) }

        // Three sentences, each longer than `maxWords: 10`, so the fixture splits into
        // exactly three groups of one whole sentence each.
        let alpha = "We are shipping the installer on Friday and the release note the day after."
        let bravo = "The beta group gets the announcement on Monday morning before the launch."
        let charlie = "Support will keep watching the forum for the first week of the rollout."
        let pair = alpha + " " + bravo
        let groups = SentenceChunker.chunks(alpha + " " + bravo + " " + charlie, maxWords: 10)
        if groups != [alpha, bravo, charlie] {
            failures.append(
                "the chunk fixtures split into \(groups.count) group(s) instead of three, "
                    + "so the wave cases prove nothing"
            )
        }
        // One call's own budget, pinned: a cold call on `alpha`, scaled to 250 ms. A
        // serialised wave of two needs twice that on the wall, which is the whole point.
        let solo = FoundationModelFormatter.timeout(for: alpha, warmth: .cold)
        let soloScale = 0.25 / seconds(solo)

        // a. The second call in a serialised wave finishes at ~400 ms, which is inside a
        // ceiling of `2 × 250 ms` and outside a ceiling of one call's own 250 ms.
        do {
            let trace = CleanupTrace()
            let gate = SerialCallGate()
            var inner = FoundationModelFormatter(trace: trace)
            inner.timeScale = soloScale
            inner.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { prompt in
                    try await gate.hold(.milliseconds(200))
                    // The transcript back out of the prompt, so the case measures the
                    // ceiling and not the guard.
                    return Self.transcript(fromPrompt: prompt)
                }
            )
            let began = ContinuousClock.now
            let output = await ChunkedFormatter(
                inner: inner,
                maxWords: 10,
                trace: trace,
                perCallTimeout: { _ in .milliseconds(200) },
                width: 2,
                serialisesCalls: true
            ).format(pair)
            let elapsed = ContinuousClock.now - began
            let snapshot = trace.snapshot
            if snapshot.groupVerdicts != ["accepted", "accepted"] {
                failures.append(
                    "  chunk width: a serialised wave of two gave \(quoted(snapshot.groupVerdicts)) "
                        + "(run verdict \(snapshot.guardVerdict ?? "nil"), reason "
                        + "\(snapshot.fallbackReason ?? "nil")), expected two accepted groups"
                )
            }
            if SentenceChunker.wordCount(output) != SentenceChunker.wordCount(pair) {
                failures.append("  chunk width: a serialised wave changed the transcript's length")
            }
            // Two 200 ms calls in a row is ~400 ms; anything near the doubled budget is a
            // ceiling being waited out rather than a call being answered.
            if elapsed > .milliseconds(900) {
                failures.append("  chunk width: two serialised 200 ms calls took \(elapsed)")
            }
        }

        // b. The wave's ceiling is the *sum* of its calls' ceilings when the engine
        // serialises, so a wave that could not finish is not started. The control runs the
        // same fixture with the max, which does fit — otherwise this case would pass for
        // any reason at all.
        do {
            let serialisedBox = CounterBox()
            let serialisedTrace = CleanupTrace()
            let serialisedOut = await ChunkedFormatter(
                inner: StallingFormatter(ceiling: .milliseconds(200), box: serialisedBox),
                maxWords: 10,
                trace: serialisedTrace,
                budget: .milliseconds(300),
                perCallTimeout: { _ in .milliseconds(200) },
                width: 2,
                serialisesCalls: true
            ).format(pair)
            let serialisedCalls = await serialisedBox.count
            if serialisedCalls != 0 {
                failures.append(
                    "  chunk width: a serialised wave of two 200 ms ceilings started with "
                        + "300 ms of budget left (\(serialisedCalls) call(s))"
                )
            }
            if serialisedTrace.snapshot.fallbackReason == nil {
                failures.append("  chunk width: the refused wave recorded no reason")
            }
            if SentenceChunker.wordCount(serialisedOut) != SentenceChunker.wordCount(pair) {
                failures.append("  chunk width: the refused wave did not leave the text as spoken")
            }
            let plainBox = CounterBox()
            _ = await ChunkedFormatter(
                inner: StallingFormatter(ceiling: .milliseconds(200), box: plainBox),
                maxWords: 10,
                budget: .milliseconds(300),
                perCallTimeout: { _ in .milliseconds(200) },
                width: 2
            ).format(pair)
            if await plainBox.count == 0 {
                failures.append(
                    "  chunk width: the control wave started no call either, so the sum is not "
                        + "what refused it"
                )
            }
        }

        // c. Every group after the first gets a session staged for it before its wave is
        // awaited, so a chunked pass is prewarmed throughout and not only for the group the
        // key-down staged session happens to serve.
        do {
            let staged = StagedGroupBox()
            _ = await ChunkedFormatter(
                inner: KeepAsIsFormatter(),
                maxWords: 10,
                budget: .seconds(5),
                perCallTimeout: { _ in .milliseconds(200) },
                width: 2,
                stageNext: { text in await staged.record(text) }
            ).format(alpha + " " + bravo + " " + charlie)
            let recorded = await staged.texts
            if recorded != [bravo, charlie] {
                failures.append(
                    "  chunk width: stageNext was called for \(quoted(recorded)), expected the two "
                        + "groups after the first"
                )
            }
        }

        // d. One group answers and one does not: the record says which, and the run's own
        // verdict is the worse of the two rather than whichever group happened to write
        // last — today a run that lost its cleanup reports `accepted`.
        do {
            let trace = CleanupTrace()
            var answers = FoundationModelFormatter(trace: trace)
            answers.timeScale = soloScale
            answers.modelCall = CleanupModelCall(
                takeSession: { _ in true },
                respond: { prompt in
                    try await Task.sleep(for: .milliseconds(40))
                    return Self.transcript(fromPrompt: prompt)
                }
            )
            var stalls = FoundationModelFormatter(trace: trace)
            stalls.timeScale = soloScale
            stalls.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { _ in
                    try await Task.sleep(for: .seconds(30))
                    return ""
                }
            )
            let output = await ChunkedFormatter(
                inner: GroupScriptedFormatter(marker: bravo, first: answers, second: stalls),
                maxWords: 10,
                trace: trace,
                budget: .seconds(5),
                perCallTimeout: { _ in .milliseconds(200) },
                width: 2,
                serialisesCalls: true
            ).format(pair)
            let snapshot = trace.snapshot
            if snapshot.groupVerdicts != ["accepted", "not reached"] {
                failures.append(
                    "  chunk width: per-group verdicts were \(quoted(snapshot.groupVerdicts)), "
                        + "expected [accepted, not reached]"
                )
            }
            if snapshot.guardVerdict != "not reached" {
                failures.append(
                    "  chunk width: a run that lost a group recorded "
                        + "\(snapshot.guardVerdict ?? "nil"), expected the worse verdict"
                )
            }
            if snapshot.groupSeconds?.count != 2 {
                failures.append(
                    "  chunk width: \(snapshot.groupSeconds?.count ?? 0) group second(s) recorded, expected 2"
                )
            }
            if snapshot.groupPrewarmed != [true, false] {
                failures.append(
                    "  chunk width: per-group prewarm was \(String(describing: snapshot.groupPrewarmed)), "
                        + "expected [true, false]"
                )
            }
            if !(snapshot.fallbackReason?.contains("1 of 2 parts") ?? false) {
                failures.append(
                    "  chunk width: the run's reason did not name the failed group count "
                        + "(\(snapshot.fallbackReason ?? "nil"))"
                )
            }
            if !output.localizedCaseInsensitiveContains("installer") {
                failures.append("  chunk width: the group that answered lost its own words")
            }
        }

        await MainActor.run { AppleModelWarmth.warmWindow = savedWindow }
        return failures
    }

    /// D-12: the sentences tidied while the key was still down.
    ///
    /// The shape of the whole feature in one assertion: feed a hold's worth of partials to
    /// a session, then run the key-up pass with the head it produced. The model fake counts
    /// its calls, so "the key-up pass cleaned only the tail" is a fact about the *calls* and
    /// not about the text, and "the text is what one pass would have produced" is a
    /// byte-for-byte comparison against the same fake on the same transcript with no head.
}
#endif
