#if DEBUG || NEXTNOTES_SELFTEST
import Foundation

extension CleanupRouter {
    static func layoutDeadlineFailures(prose: String) async -> [String] {
        var failures: [String] = []
        let markdownApp = OutputProfile(
            bundleID: "md.obsidian",
            displayName: "Obsidian",
            capabilities: [.markdown, .bullets, .numbered, .tables, .code]
        )
        // Milliseconds rather than seconds, so a case is not a second of suite time, and a
        // nominal well clear of the grace so the two are distinguishable.
        let nominal = Duration.milliseconds(300)
        let grace = Duration.milliseconds(100)
        let waits: @Sendable (Int) -> Duration = { _ in nominal }
        let busy = CleanupComputePressure.simulated(realtimeASRBusy: true)

        /// The plan a model that read this passage properly would answer: one paragraph
        /// break after the third sentence. Built from the sentences it was handed rather
        /// than typed, so a change to the split shows up here instead of as a silently
        /// different layout.
        @Sendable func paragraphPlan(_ sentences: [String]) -> StructurePlanOutcome {
            guard sentences.count >= 4 else { return .failed("too short to lay out", seconds: 0) }
            return StructurePlanOutcome(
                plan: StructurePlan(blocks: [
                    .init(kind: .prose, from: 1, to: 3),
                    .init(kind: .prose, from: 4, to: sentences.count),
                ]),
                rejection: nil,
                seconds: 0
            )
        }

        /// One router, run end to end, answering the two questions every case below asks:
        /// how long the hold took, and what the record says.
        @discardableResult
        func run(
            semantic: any TextFormatter,
            planner: ScriptedStructurePlanner,
            busy defersToRules: Bool = false
        ) async -> (record: CleanupRecord, elapsed: Double) {
            let trace = CleanupTrace()
            let began = ContinuousClock.now
            _ = await CleanupRouter(
                semantic: semantic,
                engine: .apple,
                formatsLists: true,
                targetRendersLists: true,
                skipsModelWhenBusy: defersToRules,
                target: markdownApp,
                trace: trace,
                structurePlanner: planner,
                layoutWait: waits,
                layoutGrace: grace,
                pressureSample: { defersToRules ? busy : .idle }
            ).format(prose)
            return (trace.snapshot, seconds(ContinuousClock.now - began))
        }

        // a. The plan answers at 500 ms, the cleanup at 700 ms: the plan came back while
        // the user was still waiting, so it is used — and the pass was handed the hard
        // ceiling rather than the nominal 300 ms it is about to be given on the wall.
        do {
            let planner = ScriptedStructurePlanner(planName: "half-second") { sentences in
                try? await Task.sleep(for: .milliseconds(500))
                return paragraphPlan(sentences)
            }
            let (record, _) = await run(
                semantic: SlowFormatter(delay: .milliseconds(700)),
                planner: planner
            )
            if record.structureSource != "model plan" {
                failures.append(
                    "a layout plan that finished while the cleanup was still running was not "
                        + "used — the record says "
                        + (record.structureSource ?? "nothing")
                        + " (\(record.structurePlanRejected ?? "no reason given"))"
                )
            }
            if record.structurePlanModel != "half-second" {
                failures.append("a used layout plan was not recorded as one")
            }
            if record.structurePlanRejected != nil {
                failures.append(
                    "a layout plan that was used was also recorded as rejected: "
                        + (record.structurePlanRejected ?? "")
                )
            }
            if planner.lastDeadline.value != layoutPassCeiling {
                failures.append(
                    "the layout pass was given \(planner.lastDeadline.value.map(String.init) ?? "no deadline")"
                        + " on the model route, expected the ceiling \(layoutPassCeiling)"
                )
            }
        }

        // b. The plan would answer at 1,500 ms and the cleanup at 700 ms. The user waits the
        // 100 ms grace past the cleanup and no longer: the old code waited the full 1.5 s.
        do {
            let planner = ScriptedStructurePlanner(planName: "one-and-a-half") { sentences in
                try? await Task.sleep(for: .milliseconds(1500))
                return paragraphPlan(sentences)
            }
            let (record, elapsed) = await run(
                semantic: SlowFormatter(delay: .milliseconds(700)),
                planner: planner
            )
            // 800 ms nominal, 1,100 ms with room for a loaded machine. The old code's 1,500 ms
            // is outside it, which is the case.
            if elapsed > 1.1 {
                failures.append(
                    "the router waited \(elapsed)s for a layout plan that had already been given "
                        + "its whole budget, expected about 0.8s"
                )
            }
            if record.structurePlanRejected?.contains("ran out of time") != true {
                failures.append(
                    "a layout plan dropped for time recorded "
                        + (record.structurePlanRejected.map { "\"\($0)\"" } ?? "no reason")
                )
            }
            if record.structureSource == "model plan" {
                failures.append("a layout plan that arrived after the router gave up was still used")
            }
        }

        // c. The plan answers at 500 ms, the cleanup at 100 ms. There is no wait left to
        // hide it in, so it is dropped at the nominal budget — which is what happens today,
        // and what makes b a change rather than a different number for the same rule.
        do {
            let planner = ScriptedStructurePlanner(planName: "late") { sentences in
                try? await Task.sleep(for: .milliseconds(500))
                return paragraphPlan(sentences)
            }
            let (record, elapsed) = await run(
                semantic: SlowFormatter(delay: .milliseconds(100)),
                planner: planner
            )
            if elapsed > 0.75 {
                failures.append(
                    "a slow layout plan beside a fast cleanup held the hold for \(elapsed)s, "
                        + "expected about 0.3s"
                )
            }
            if record.structurePlanRejected?.contains("ran out of time") != true {
                failures.append(
                    "a layout plan dropped at its nominal budget recorded "
                        + (record.structurePlanRejected.map { "\"\($0)\"" } ?? "no reason")
                )
            }
        }

        // d. The rules route has no cleanup pass to hide a plan inside, so the planner's own
        // budget stands and the router does not hand it a deadline. The budget-growth rules
        // above are that budget, and they stay.
        do {
            let planner = ScriptedStructurePlanner(planName: "rules-route") { sentences in
                paragraphPlan(sentences)
            }
            let (record, _) = await run(
                semantic: KeepAsIsFormatter(),
                planner: planner,
                busy: true
            )
            if record.route != "rules" {
                failures.append(
                    "the rules-route case ran \(record.route ?? "no route"), so it proves nothing"
                )
            }
            if planner.lastDeadline.value != nil {
                failures.append(
                    "the layout pass was given \(planner.lastDeadline.value.map(String.init) ?? "")"
                        + " on the rules route, expected no deadline"
                )
            }
            // ...and it is still asked, and still used, on that route: the deadline is the
            // only thing D-09 changes.
            if record.structureSource != "model plan" {
                failures.append(
                    "the rules route stopped using a layout plan it was given: the record says "
                        + (record.structureSource ?? "nothing")
                )
            }
        }

        // e. The rules route with a slow plan. The rules text is ready at once, so the user
        // waits the grace and no more — the old route awaited the plan unbounded (3.5–9.2 s
        // measured on this Mac), which turned "skip the model, I want speed" into the
        // slowest dictations of the day.
        do {
            let planner = ScriptedStructurePlanner(planName: "rules-route-slow") { sentences in
                try? await Task.sleep(for: .milliseconds(1500))
                return paragraphPlan(sentences)
            }
            let (record, elapsed) = await run(
                semantic: KeepAsIsFormatter(),
                planner: planner,
                busy: true
            )
            if record.route != "rules" {
                failures.append("the slow rules-route case ran \(record.route ?? "no route")")
            }
            if elapsed > 0.6 {
                failures.append(
                    "the rules route waited \(elapsed)s for a layout plan, expected about the "
                        + "0.1s grace"
                )
            }
            if record.structurePlanRejected?.contains("ran out of time") != true {
                failures.append(
                    "a rules-route plan dropped for time recorded "
                        + (record.structurePlanRejected.map { "\"\($0)\"" } ?? "no reason")
                )
            }
        }

        return failures
    }

    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " \u{21B5} ")
    }

    /// The transcript back out of a whole user prompt.
    ///
    /// `CleanupModelCall.respond` is handed the prompt the model would have been given, and
    /// a fake model that answers "the same text" has to take the transcript out of it — a
    /// prompt echoed back reads to the guard as invented words, and the case would then fail
    /// for the guard rather than for the thing it is about.
    static func transcript(fromPrompt prompt: String) -> String {
        String(prompt.split(separator: "\n\n", maxSplits: 1).last ?? "")
    }

    /// One value, for a failure line that has to name it. `nil` and empty both read "none",
    /// the same as the list form, so the two can be used in the same sentence.
    static func quoted(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "none" }
        return "\"\(value)\""
    }

    /// A list of values, for a failure line that has to name them.
    static func quoted(_ values: [String]?) -> String {
        guard let values, !values.isEmpty else { return "none" }
        return values.map { "\"\($0)\"" }.joined(separator: ", ")
    }

    /// One bad sentence must not cost the user every repair in the other five.
    ///
    /// The fixture is this user's own transcript and Apple's own answer to it, recorded on
    /// 2026-09-20: the plural they asked for was fixed, one clause was rewritten further
    /// than the guard allows, and the whole thing was discarded for it.
    static func salvageFailures() -> [String] {
        var failures: [String] = []
        // Verbatim: `CleanupEvalCases.shipped` R1-agreement, and the answer Apple's model
        // gave it on this Mac.
        let original = "Also, there is some lags between when the user is recording. "
            + "When the animation shows, it doesn't show on the notch. "
            + "I don't know what's happening, so you need to make sure that the user can "
            + "see that the computer is actually recording."
        let cleaned = "Also, there are some lags between when the user is recording. "
            + "When the animation shows, it does not appear on the notch. "
            + "I do not know what is happening, so you need to make sure that the user can "
            + "see that the computer is actually recording."

        guard CleanupGuard.rejection(original: original, cleaned: cleaned, mode: .grammar) != nil
        else {
            failures.append("the salvage fixture is no longer rejected as a whole, so it "
                + "tests nothing")
            return failures
        }
        guard let salvage = CleanupGuard.salvage(
            original: original,
            cleaned: cleaned,
            mode: .grammar
        ) else {
            failures.append("a rejected answer with one bad sentence in it salvaged nothing")
            return failures
        }
        if salvage.text.contains("there is some lags") {
            failures.append("the salvaged text put back an agreement error the model had fixed")
        }
        if !salvage.text.contains("it doesn't show on the notch") {
            failures.append("the salvaged text kept a sentence the guard turned down")
        }
        if salvage.rejectedSentences != 1 {
            failures.append(
                "expected one sentence to be put back, got \(salvage.rejectedSentences) "
                    + "of \(salvage.totalSentences)"
            )
        }
        // A single sentence replaced wholesale cannot be salvaged, and must not be.
        if CleanupGuard.salvage(
            original: "Check localhost three thousand.",
            cleaned: "Paris is lovely this time of year.",
            mode: .grammar
        ) != nil {
            failures.append("a wholesale rewrite was salvaged instead of rejected")
        }
        failures += clauseSalvageFailures()
        // The four-letter mis-hearing the old edit budget called an invention.
        if !CleanupGuard.related("walk", "work") {
            failures.append("\"walk\"/\"work\" is still not recognised as a mis-hearing")
        }
        if CleanupGuard.related("paris", "what") {
            failures.append("\"paris\"/\"what\" is now being treated as a mis-hearing")
        }
        return failures
    }

    /// D-11: a long run-on salvaged clause by clause, and nothing else moved.
    ///
    /// Parakeet returns one long sentence with no internal full stops, and `salvage` used to
    /// give up on exactly that shape (`guard sources.count > 1`). At 2026-09-22 03:42Z a
    /// 110-word dictation was rejected for one invented word — "ui ux" expanded to "user
    /// interface" — and every filler removal and repair in the other 108 words was thrown
    /// away after five seconds of waiting. The guard was right; the grain was wrong.
    ///
    /// Pure text in and a verdict out, so it belongs here rather than in the model suite.
    static func clauseSalvageFailures() -> [String] {
        var failures: [String] = []
        // 110 words, one sentence, the shape the recogniser actually returns. "um" three
        // times, "you know" twice, and the one phrase the model cannot help expanding.
        let spoken = "um I was basically talking to the team about the app, "
            + "you know the flow needs a rewrite before we touch anything else, "
            + "the ui ux of the app is confusing, "
            + "um the reason is the onboarding takes too long for a new user, "
            + "so people drop off in the middle of the flow and they never really come back "
            + "at all, but we cannot tell which screen is the problem, "
            + "and I think we need someone to watch ten sessions before we change it, "
            + "um you know that is the one thing I would like to raise on the call, "
            + "so can we put twenty minutes on the agenda"
        // The answer the model actually gave: every filler gone, and "ui ux" expanded.
        let answered = "I was talking to the team about the app, "
            + "the flow needs a rewrite before we touch anything else, "
            + "the user interface and user experience of the app is confusing, "
            + "the reason is the onboarding takes too long for a new user, "
            + "so people drop off in the middle of the flow and they never really come back "
            + "at all, but we cannot tell which screen is the problem, "
            + "and I think we need someone to watch ten sessions before we change it, "
            + "that is the one thing I would like to raise on the call, "
            + "so can we put twenty minutes on the agenda for it."

        guard CleanupGuard.rejection(original: spoken, cleaned: answered, mode: .grammar) != nil
        else {
            failures.append("the run-on fixture is no longer rejected as a whole, so it "
                + "tests nothing")
            return failures
        }
        guard let salvage = CleanupGuard.salvage(
            original: spoken,
            cleaned: answered,
            mode: .grammar
        ) else {
            failures.append("a 110-word run-on with one invented clause salvaged nothing")
            return failures
        }
        for filler in [" um ", "you know"] where salvage.text.contains(filler) {
            failures.append("clause-salvage: \(filler.debugDescription) survived the repair")
        }
        if !salvage.text.contains("ui ux") {
            failures.append("clause-salvage: the clause the model invented was used")
        }
        if salvage.text.contains("interface") {
            failures.append("clause-salvage: an invented word reached the text")
        }
        if !salvage.usedClauses {
            failures.append("clause-salvage: the record would still say \"sentences\"")
        }
        if !salvage.plainReason.contains("parts") {
            failures.append("clause-salvage: the reason does not name the grain it used")
        }
        // Below the clause threshold, nothing changes: one short sentence, one invention, no
        // salvage. The finer grain must not start reaching answers it could not reach before.
        let shortSpoken = "um the ui ux of the app is really confusing and the whole design "
            + "team is worried about it now"
        let shortAnswered = "The user interface and user experience of the app is really "
            + "confusing, and the whole design team is worried about it now."
        if CleanupGuard.salvage(
            original: shortSpoken,
            cleaned: shortAnswered,
            mode: .grammar
        ) != nil {
            failures.append("clause-salvage: a 20-word sentence salvaged, which it never did")
        }
        if CleanupGuard.salvage(
            original: "The build is green and it is passing every test, but the release notes "
                + "still say the old date and nobody has read them since we rewrote the "
                + "installer, and I am not going to sign it off until the docs agree with what "
                + "the app actually does today, because that is the whole problem, and you know "
                + "what, we can talk about it on the call.",
            cleaned: "The build is green, and it is passing every test, but the release notes "
                + "still say the old date, and nobody has read them since we rewrote the "
                + "installer, and I am not going to sign it off until the docs agree with what "
                + "the app actually does today, because that is the whole problem, and you know "
                + "what, we can talk about it on the call.",
            mode: .grammar
        ) != nil {
            failures.append("clause-salvage: a run-on nothing was wrong with was salvaged")
        }
        return failures
    }

    /// The record has to say what happened, or "check the dictation logs" is still not a
    /// thing anyone can do.
    static func traceFailures() -> [String] {
        var failures: [String] = []
        let trace = CleanupTrace()
        trace.noteInput(raw: "the tests is passing", afterRules: "The tests is passing.")
        trace.noteSettings(
            engine: "apple",
            fixesGrammar: true,
            formatsStructure: true,
            targetName: "Obsidian",
            targetRenders: ["bullets"]
        )
        trace.noteRoute("semantic", reasons: ["grammar"])
        trace.noteModelRejected(reason: "changed too much", seconds: 0.4)
        trace.noteStructure(markersSeen: false, applied: [])
        trace.noteOutput("The tests is passing.", seconds: 0.5)

        let record = trace.snapshot
        if record.rawText != "the tests is passing" {
            failures.append("the trace lost the raw transcript")
        }
        if record.guardVerdict != "rejected" {
            failures.append("a rejected model answer was not recorded as rejected")
        }
        if record.grammarWasPossible {
            failures.append("a rejected answer still reports that grammar was applied")
        }
        // Old rows must still load: every key is optional, so an empty object decodes.
        guard let empty = "{}".data(using: .utf8),
              (try? JSONDecoder().decode(CleanupRecord.self, from: empty)) != nil else {
            failures.append("CleanupRecord cannot decode a row written before it existed")
            return failures
        }
        guard let encoded = try? JSONEncoder().encode(record),
              let cycled = try? JSONDecoder().decode(CleanupRecord.self, from: encoded),
              cycled == record else {
            failures.append("CleanupRecord does not survive a round trip")
            return failures
        }
        return failures
    }

    /// D-01a: the prewarm bit has to be on the trace *before* the model answers, or a
    /// timed-out run files `sessionPrewarmed: null` and the cold-start claim stays
    /// unprovable per run. All three cases use the `CleanupModelCall` seam, so no model
    /// is woken.
    static func prewarmTraceFailures() async -> [String] {
        var failures: [String] = []
        let text = "okay so this is a short test"

        // a. A call that never answers: the trace still carries the prewarm, and the
        // record says the run timed out.
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            // The 6-word input's warm budget is ~4.4 s; scaled to ~310 ms. (D-07 replaced
            // D-01a's fixed override with this multiplier.)
            formatter.timeScale = 0.07
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { _ in
                    try await Task.sleep(for: .seconds(30))
                    return ""
                }
            )
            _ = await formatter.format(text)
            let snapshot = trace.snapshot
            if snapshot.sessionPrewarmed != false {
                failures.append(
                    "  prewarm: timeout recorded \(String(describing: snapshot.sessionPrewarmed))"
                )
            }
            if !(snapshot.fallbackReason?.contains("timed out") ?? false) {
                failures.append(
                    "  prewarm: timeout fallbackReason was \(snapshot.fallbackReason ?? "nil")"
                )
            }
        }
        // b. A call that throws: the prewarm was still known before the throw.
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            formatter.timeScale = 0.07
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in true },
                respond: { _ in throw PrewarmTestError.boom }
            )
            _ = await formatter.format(text)
            let snapshot = trace.snapshot
            if snapshot.sessionPrewarmed != true {
                failures.append(
                    "  prewarm: throw recorded \(String(describing: snapshot.sessionPrewarmed))"
                )
            }
        }
        // c. A call that answers with the input unchanged: prewarm false, verdict accepted.
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            formatter.timeScale = 0.07
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { _ in text }
            )
            _ = await formatter.format(text)
            let snapshot = trace.snapshot
            if snapshot.sessionPrewarmed != false {
                failures.append(
                    "  prewarm: accepted recorded \(String(describing: snapshot.sessionPrewarmed))"
                )
            }
            if snapshot.guardVerdict != "accepted" {
                failures.append(
                    "  prewarm: accepted verdict was \(snapshot.guardVerdict ?? "nil")"
                )
            }
        }
        return failures
    }

    /// Stands in for the inner formatter of a chunked pass: sleeps long enough that the
    /// wave loop's budget check is what decides whether the next wave starts. (D-07.)
    struct SlowTestFormatter: TextFormatter {
        func format(_ raw: String) async -> String {
            try? await Task.sleep(for: .milliseconds(100))
            return raw
        }
    }

    /// Seconds in a `Duration`, for comparisons with a tolerance.
    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// D-07: the per-call budget answers to warmth — a cold first call gets the wake-up's
    /// measured cost on top of the warm floor, a staged session keeps the tight budget,
    /// and a chunked pass spends the warm ceiling from its second wave on. Pure cases pin
    /// the formula; the integration cases run the real `format` and the real wave loop on
    /// the model seam with the clock scaled down (`timeScale`), so no model is woken and
    /// no case waits seconds.
    static func warmthTimeoutFailures() async -> [String] {
        var failures: [String] = []
        let tenWords = String(repeating: "word ", count: 9) + "word"

        // Pure: the formula.
        do {
            let cold = FoundationModelFormatter.timeout(for: tenWords, warmth: .cold)
            if seconds(cold) + 0.01 < 9.2 {
                failures.append("  warmth: cold 10-word budget was \(seconds(cold)) s, expected ≥ 9.2 s")
            }
            let staged = FoundationModelFormatter.timeout(for: tenWords, warmth: .staged)
            if abs(seconds(staged) - 4.7) > 0.01 {
                failures.append("  warmth: staged 10-word budget was \(seconds(staged)) s, expected 4.7 s")
            }
            let coldLong = FoundationModelFormatter.timeout(
                for: String(repeating: "word ", count: 200), warmth: .cold)
            if abs(seconds(coldLong) - 16.0) > 0.01 {
                failures.append("  warmth: cold 200-word budget was \(seconds(coldLong)) s, expected the 16 s cap")
            }
            let warm = FoundationModelFormatter.timeout(for: tenWords, warmth: .warmProcess)
            if warm != staged {
                failures.append("  warmth: warmProcess \(seconds(warm)) s differed from staged \(seconds(staged)) s")
            }
        }

        // Integration: a cold call that answers inside its longer budget is accepted, and
        // the trace says which warmth the budget assumed. `warmWindow = -1 s` makes every
        // elapsed reading fall outside it, which is the injection point for "cold".
        let savedWindow = await MainActor.run { AppleModelWarmth.warmWindow }
        await MainActor.run { AppleModelWarmth.warmWindow = .seconds(-1) }
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            formatter.timeScale = 0.05
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { _ in
                    try await Task.sleep(for: .milliseconds(240))
                    // The answer comes back unchanged, so the guard accepts it and the case
                    // measures the budget alone rather than the guard as well.
                    return tenWords
                }
            )
            _ = await formatter.format(tenWords)
            let snapshot = trace.snapshot
            if snapshot.guardVerdict != "accepted" {
                failures.append(
                    "  warmth: cold 240 ms answer was \(snapshot.guardVerdict ?? "nil") (fallbackReason \(snapshot.fallbackReason ?? "nil")), expected accepted inside the 460 ms cold budget"
                )
            }
            if snapshot.assumedWarmth != Warmth.cold.rawValue {
                failures.append("  warmth: cold run recorded assumedWarmth \(snapshot.assumedWarmth ?? "nil")")
            }
        }
        // A cold call that stalls past even the cold budget still ends.
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            formatter.timeScale = 0.05
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in false },
                respond: { _ in
                    try await Task.sleep(for: .seconds(1))
                    return tenWords
                }
            )
            _ = await formatter.format(tenWords)
            if !(trace.snapshot.fallbackReason?.contains("timed out") ?? false) {
                failures.append(
                    "  warmth: 1 s cold answer was not timed out (fallbackReason \(trace.snapshot.fallbackReason ?? "nil"))"
                )
            }
        }
        // A staged session keeps the tight budget: the same 300 ms answer misses it.
        do {
            let trace = CleanupTrace()
            var formatter = FoundationModelFormatter(trace: trace)
            formatter.timeScale = 0.05
            formatter.modelCall = CleanupModelCall(
                takeSession: { _ in true },
                respond: { _ in
                    try await Task.sleep(for: .milliseconds(300))
                    return tenWords
                }
            )
            _ = await formatter.format(tenWords)
            if !(trace.snapshot.fallbackReason?.contains("timed out") ?? false) {
                failures.append(
                    "  warmth: 300 ms answer on a staged session was not timed out at the 221 ms staged budget"
                )
            }
        }
        // Chunk budget: a cold first wave does not starve the later waves — from wave 2 on
        // the warm ceiling is the honest one, so every group still starts inside the pass
        // budget. Three sentence groups, width 2, scaled budget 1.25 s, cold ceiling 1.2 s,
        // warm ceiling 0.1 s, 100 ms per call.
        do {
            let text = [
                "alpha one two three four five six seven eight nine.",
                "bravo one two three four five six seven eight nine.",
                "charlie one two three four five six seven eight nine.",
            ].joined(separator: " ")
            let trace = CleanupTrace()
            let chunked = ChunkedFormatter(
                inner: SlowTestFormatter(),
                maxWords: 10,
                trace: trace,
                budget: .seconds(1.25),
                perCallTimeout: { _ in .seconds(1.2) },
                perCallTimeoutAfterFirstWave: { _ in .seconds(0.1) }
            )
            _ = await chunked.format(text)
            let snapshot = trace.snapshot
            if let reason = snapshot.fallbackReason {
                failures.append("  warmth: chunked pass truncated after a cold first wave: \(reason)")
            }
            if (snapshot.chunks ?? 0) < 3 {
                failures.append("  warmth: chunk budget case produced \(snapshot.chunks ?? 0) group(s), expected 3")
            }
        }
        await MainActor.run { AppleModelWarmth.warmWindow = savedWindow }
        return failures
    }

    /// D-06: the launch warm-up decision is one table, and the warmth window flips with
    /// the clock. Pure policy on injected values, so no model, no Settings, no permission.
    @MainActor static func launchWarmupFailures() -> [String] {
        var failures: [String] = []
        struct Row {
            let id: String
            let cleanupEnabled: Bool
            let choice: CleanupEngineChoice
            let fixesGrammar: Bool
            let s1Downloaded: Bool
            let appleAvailable: Bool
            let miniCPMDownloaded: Bool
            let expected: Set<LaunchWarmup.Action>
        }
        let rows: [Row] = [
            // The decision table: what `applicationDidFinishLaunching` must do exactly.
            Row(id: "cleanup off", cleanupEnabled: false, choice: .s1Mini, fixesGrammar: true,
                s1Downloaded: true, appleAvailable: true, miniCPMDownloaded: true, expected: []),
            Row(id: "s1, grammar off", cleanupEnabled: true, choice: .s1Mini, fixesGrammar: false,
                s1Downloaded: true, appleAvailable: true, miniCPMDownloaded: true,
                expected: [.loadS1Mini]),
            Row(id: "s1, grammar on", cleanupEnabled: true, choice: .s1Mini, fixesGrammar: true,
                s1Downloaded: true, appleAvailable: true, miniCPMDownloaded: true,
                expected: [.warmApple]),
            Row(id: "apple choice", cleanupEnabled: true, choice: .apple, fixesGrammar: true,
                s1Downloaded: true, appleAvailable: true, miniCPMDownloaded: true,
                expected: [.warmApple]),
            // MiniCPM loads when routed and the file is here; Apple warms beside
            // it either way as its fallback. Nothing loads for a file that is not.
            Row(id: "minicpm choice", cleanupEnabled: true, choice: .miniCPM, fixesGrammar: true,
                s1Downloaded: true, appleAvailable: true, miniCPMDownloaded: true,
                expected: [.warmApple, .loadCleanupModel]),
            Row(id: "minicpm, grammar off", cleanupEnabled: true, choice: .miniCPM,
                fixesGrammar: false, s1Downloaded: true, appleAvailable: true,
                miniCPMDownloaded: true, expected: [.warmApple, .loadCleanupModel]),
            Row(id: "minicpm not downloaded", cleanupEnabled: true, choice: .miniCPM,
                fixesGrammar: true, s1Downloaded: true, appleAvailable: true,
                miniCPMDownloaded: false, expected: [.warmApple]),
            Row(id: "minicpm, apple unavailable", cleanupEnabled: true, choice: .miniCPM,
                fixesGrammar: true, s1Downloaded: true, appleAvailable: false,
                miniCPMDownloaded: true, expected: [.loadCleanupModel]),
            // The two absence variants.
            Row(id: "s1 not downloaded", cleanupEnabled: true, choice: .s1Mini, fixesGrammar: false,
                s1Downloaded: false, appleAvailable: true, miniCPMDownloaded: true, expected: []),
            Row(id: "apple unavailable", cleanupEnabled: true, choice: .apple, fixesGrammar: true,
                s1Downloaded: true, appleAvailable: false, miniCPMDownloaded: true, expected: []),
        ]
        func describe(_ set: Set<LaunchWarmup.Action>) -> String {
            guard !set.isEmpty else { return "[]" }
            return "[" + set.map { "\($0)" }.sorted().joined(separator: ", ") + "]"
        }
        for row in rows {
            let gave = LaunchWarmup.plan(
                cleanupEnabled: row.cleanupEnabled,
                choice: row.choice,
                fixesGrammar: row.fixesGrammar,
                s1Downloaded: row.s1Downloaded,
                appleAvailable: row.appleAvailable,
                miniCPMDownloaded: row.miniCPMDownloaded
            )
            if gave != row.expected {
                failures.append(
                    "launch warm-up: \(row.id) gave \(describe(gave)), expected \(describe(row.expected))"
                )
            }
        }

        // The residency rule beside the launch table: MiniCPM keeps its weights
        // only while routed, switched on, and present. Anything else unloads on
        // the idle timer like every other model.
        let residency: [(String, CleanupEngineChoice, Bool, Bool, Bool)] = [
            ("routed and present", .miniCPM, true, true, true),
            ("cleanup off", .miniCPM, false, true, false),
            ("another engine", .apple, true, true, false),
            ("file absent", .miniCPM, true, false, false),
        ]
        for (id, choice, enabled, downloaded, expected) in residency {
            let stays = MiniCPMModels.staysResident(
                choice: choice, cleanupEnabled: enabled, downloaded: downloaded
            )
            if stays != expected {
                failures.append(
                    "launch warm-up: residency \(id) was \(stays), expected \(expected)"
                )
            }
        }

        // The warmth window flips on injected dates: an activity inside `warmWindow`
        // reads .warmProcess, the same moment past it reads .cold.
        let now = Date(timeIntervalSince1970: 1_000_000)
        AppleModelWarmth.noteActivity(now)
        let window = Double(AppleModelWarmth.warmWindow.components.seconds)
            + Double(AppleModelWarmth.warmWindow.components.attoseconds) / 1e18
        if AppleModelWarmth.current(now: now) != .warmProcess {
            failures.append(
                "launch warm-up: an activity at now read \(AppleModelWarmth.current(now: now).rawValue), expected warmProcess"
            )
        }
        if AppleModelWarmth.current(now: now.addingTimeInterval(window - 1)) != .warmProcess {
            failures.append(
                "launch warm-up: \(Int(window - 1))s after the last activity read "
                    + "\(AppleModelWarmth.current(now: now.addingTimeInterval(window - 1)).rawValue), expected warmProcess"
            )
        }
        if AppleModelWarmth.current(now: now.addingTimeInterval(window + 1)) != .cold {
            failures.append(
                "launch warm-up: \(Int(window + 1))s after the last activity read "
                    + "\(AppleModelWarmth.current(now: now.addingTimeInterval(window + 1)).rawValue), expected cold"
            )
        }
        // Leave the suite with a stale, cold warmth, so nothing later in this process is
        // told the model is warm when nothing warmed it.
        AppleModelWarmth.noteActivity(now.addingTimeInterval(-3_600))
        if AppleModelWarmth.current() != .cold {
            failures.append("launch warm-up: a stale activity still read warmProcess")
        }
        return failures
    }

    static func emit(_ line: String) {
        CleanupSelfTestLog.emit(line)
    }
}

/// A model that fails on cue, for the D-01a prewarm-trace cases.
enum PrewarmTestError: Error {
    case boom
}

extension CleanupRouter {
    static func words(in text: String) -> [String] {
        text.split { $0.isWhitespace || $0.isNewline }.map(String.init)
    }

    static func folded(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
    }

    static let leftoverFillers: Set<String> = [
        "um", "uh", "erm", "uhm", "hmm", "mhm", "heu", "euh"
    ]

    static func isDisfluent(_ text: String) -> Bool {
        let haystack = folded(text)
        if haystack.contains("i mean") || haystack.contains("you know") { return true }
        let tokens = haystack.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return tokens.filter { leftoverFillers.contains($0) }.count >= 2
    }

    static func hasSelfCorrection(_ text: String) -> Bool {
        let haystack = folded(text)
        return haystack.contains("no wait")
            || haystack.contains("make that")
            || haystack.contains("actually,")
    }

    static func hasStutter(_ text: String) -> Bool {
        let tokens = words(in: folded(text)).map {
            $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }.filter { !$0.isEmpty }
        guard tokens.count >= 2 else { return false }
        for index in 1..<tokens.count where tokens[index] == tokens[index - 1] {
            return true
        }
        return false
    }

    static let grammarMarkers = [
        "tests is", "they was", "we was", "they is", "we is",
        "i were", "he were", "she were", "it are",
        "gotta fixes", "need for me", "yesterday i go",
    ]

    static func hasGrammarMarker(_ text: String) -> Bool {
        let haystack = folded(text)
        return grammarMarkers.contains { haystack.contains($0) }
    }

    static func needsTerminalPunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last.isLetter || last.isNumber
    }

    static func looksLikeSpokenList(_ text: String) -> Bool {
        let haystack = folded(text)
        let markers = ["first", "second", "third", "number one", "number two"]
        return markers.filter { haystack.contains($0) }.count >= 2
    }
}

/// Increments on every `format` call so the self-test can see a model invocation
/// without loading one.
struct CountingFormatter: TextFormatter {
    let box: CounterBox

    func format(_ raw: String) async -> String {
        await box.increment()
        return raw
    }
}

actor CounterBox {
    var count = 0
    func increment() { count += 1 }
}

/// A model that upper-cases what it was given and remembers every call.
///
/// Both halves matter for D-12: upper-casing is a pure function of the input, so the text a
/// partly-pre-cleaned pass produces can be compared byte for byte with the text one pass
/// over the whole transcript produces; and the log is what turns "the key-up pass cleaned
/// only the tail" into something a case can assert rather than infer.
struct UppercasingFormatter: TextFormatter {
    let log: CallLogBox
    /// A model that takes its time, for the case that has to prove the wait is bounded.
    var delay: Duration = .zero
    /// ...and only for the first call, which is the pre-clean: a slow model is the thing
    /// under test, so the tail that follows it must not be slow too or the case would be
    /// measuring the wrong wait.
    var slowFirstCallOnly = false

    func format(_ raw: String) async -> String {
        let first = await log.isEmpty()
        await log.record(raw)
        if delay > .zero, !slowFirstCallOnly || first {
            try? await Task.sleep(for: delay)
        }
        return raw.uppercased()
    }
}

actor CallLogBox {
    var calls: [String] = []
    func record(_ text: String) { calls.append(text) }
    func isEmpty() -> Bool { calls.isEmpty }
}

/// A model that always spends its whole ceiling, the way a stalled one does. Stands in for
/// the timeout `ChunkedFormatter` has to budget around, with no model to download.
struct StallingFormatter: TextFormatter {
    let ceiling: Duration
    let box: CounterBox

    func format(_ raw: String) async -> String {
        await box.increment()
        try? await Task.sleep(for: ceiling)
        return raw
    }
}

/// A model that takes a fixed time to answer. Stands in for the cleanup pass when what is
/// under test is whether something else ran *beside* it.
struct SlowFormatter: TextFormatter {
    let delay: Duration

    func format(_ raw: String) async -> String {
        try? await Task.sleep(for: delay)
        return raw
    }
}

/// A model that flattens formatting back into prose — what Apple's on-device model does to
/// a spoken quotation, reproduced deterministically.
struct ProsifyingFormatter: TextFormatter {
    func format(_ raw: String) async -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                var text = line.trimmingCharacters(in: .whitespaces)
                for marker in ["- ", "\u{2022} ", "> ", "```"] where text.hasPrefix(marker) {
                    text = String(text.dropFirst(marker.count))
                }
                if let match = text.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
                    text = String(text[match.upperBound...])
                }
                return text
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// A model that answers one call at a time, the shape D-08 exists for.
///
/// Apple's on-device model runs a second `respond` on the same process after the first has
/// finished, so a wave of two takes two calls' worth of wall and the second call's ceiling
/// has to be sized for that. Reproduced with a plain queue rather than a timer, so the case
/// measures the ceiling and not the scheduler.
actor SerialCallGate {
    var held = false
    var waiting: [CheckedContinuation<Void, Never>] = []

    /// Takes the model for `duration` and gives it back, cancelling cleanly.
    func hold(_ duration: Duration) async throws {
        if held {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            held = true
        }
        do {
            try await Task.sleep(for: duration)
        } catch {
            release()
            throw error
        }
        release()
    }

    func release() {
        if waiting.isEmpty {
            held = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// Records what `ChunkedFormatter.stageNext` was asked to stage, in the order it was asked.
/// The self-test's stand-in for `CleanupSessionWarmer`, which needs a real model to mean
/// anything. (D-08.)
actor StagedGroupBox {
    var texts: [String] = []
    func record(_ text: String) { texts.append(text) }
}

/// Two real formatters behind one seam, chosen by which sentence group arrived, so a chunked
/// pass can be given a group that answers and a group that does not. (D-08.)
struct GroupScriptedFormatter: TextFormatter {
    let marker: String
    let first: any TextFormatter
    let second: any TextFormatter

    func format(_ raw: String) async -> String {
        await (raw == marker ? second : first).format(raw)
    }
}
#endif
