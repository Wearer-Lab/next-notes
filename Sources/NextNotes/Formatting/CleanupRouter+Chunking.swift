#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import NextNotesCore

extension CleanupRouter {
    static func structurePlanFailures() async -> [String] {
        var failures: [String] = []
        let markdownApp = OutputProfile(
            bundleID: "md.obsidian",
            displayName: "Obsidian",
            capabilities: [.markdown, .bullets, .numbered, .tables, .code]
        )
        let text = StructureFixtures.realDictation
        let sentences = SpokenStructure.sentenceSplit(text)

        guard sentences.count >= 12 else {
            failures.append(
                "the real dictation split into \(sentences.count) sentences; the layout "
                    + "fixtures need it to split into at least 12"
            )
            return failures
        }
        if sentences.joined(separator: " ") != text.replacingOccurrences(of: "\n", with: " ") {
            failures.append("the sentence split did not preserve the dictation")
        }

        /// The sentence the speaker began with these words. The plan is scripted, but its
        /// numbers are found rather than typed, so a change to the sentence split shows up
        /// as a failure here instead of as four silently wrong item boundaries.
        func sentence(startingWith prefix: String) -> Int? {
            sentences.firstIndex { $0.hasPrefix(prefix) }.map { $0 + 1 }
        }

        guard let firstItem = sentence(startingWith: "Let's see how we can improve the graph"),
              let secondItem = sentence(startingWith: "The second thing"),
              let thirdItem = sentence(startingWith: "Third thing"),
              let fourthItem = sentence(startingWith: "Last but not least"),
              let signOff = sentence(startingWith: "That is it")
        else {
            failures.append("the real dictation no longer splits where the layout fixtures expect")
            return failures
        }

        // What a model that read this passage properly would answer.
        let good = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: firstItem - 1),
            .init(
                kind: .numbered,
                from: firstItem,
                to: signOff - 1,
                itemStarts: [firstItem, secondItem, thirdItem, fourthItem],
                stripWords: [0, 3, 2, 4]
            ),
            .init(kind: .prose, from: signOff, to: sentences.count),
        ])

        if let problem = good.rejection(sentenceCount: sentences.count) {
            failures.append("a correct layout plan was rejected: \(problem)")
        }
        guard let rendered = good.rendered(sentences: sentences, target: markdownApp) else {
            failures.append("a correct layout plan rendered nothing")
            return failures
        }
        for needle in [
            "Okay, a few things that I need to change here.",
            "1. Let's see how we can improve the graph",
            "2. The skills, the skills it seems like",
            "3. On the setting page",
            "4. On the search tab does it include",
            // Long items must keep every sentence they hold.
            "make it more sleek, improved, modern, etc.",
            "Keep going with the black and white design that we have.",
            "Make sure that this is all served by the retrieval engine",
            "\nThat is it.",
        ] where !rendered.text.contains(needle) {
            failures.append(
                "the rendered layout is missing \(needle.debugDescription)\n      got: "
                    + oneLine(rendered.text)
            )
        }
        for needle in ["5. ", "Last but not least", "The second thing,"]
        where rendered.text.contains(needle) {
            failures.append("the rendered layout still contains \(needle.debugDescription)")
        }
        if rendered.applied != [.list] {
            failures.append("the rendered layout applied \(rendered.applied.map(\.rawValue)), expected [list]")
        }
        // The list numbering is this app's punctuation, not the speaker's, so it comes off
        // before the "nothing was invented" question is asked.
        func withoutSyntax(_ rendered: String) -> String {
            rendered.split(separator: "\n", omittingEmptySubsequences: true).map { line in
                var text = line.trimmingCharacters(in: .whitespaces)
                if let match = text.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
                    text = String(text[match.upperBound...])
                }
                for marker in ["- ", "\u{2022} ", "> "] where text.hasPrefix(marker) {
                    text = String(text.dropFirst(marker.count))
                }
                return text
            }.joined(separator: " ")
        }
        if !StructurePlan.saysNothingNew(withoutSyntax(rendered.text), source: text) {
            failures.append("rendering a layout plan produced a word the speaker never said")
        }
        // Nothing may be invented even when the plan asks for the maximum strip everywhere.
        let greedy = StructurePlan(blocks: [
            .init(
                kind: .numbered,
                from: 1,
                to: sentences.count,
                itemStarts: [1, secondItem, thirdItem, fourthItem],
                stripWords: Array(repeating: StructurePlan.Limits.maxStripWords, count: 4)
            ),
        ])
        if let greedyRender = greedy.rendered(sentences: sentences, target: markdownApp) {
            if !StructurePlan.saysNothingNew(withoutSyntax(greedyRender.text), source: text) {
                failures.append("a maximum-strip layout invented a word")
            }
            if StructurePlan.dropping(99, from: "Third thing on the setting page").isEmpty {
                failures.append("a large marker strip emptied a sentence")
            }
        } else {
            failures.append("a valid plan with the maximum marker strip rendered nothing")
        }

        // Every way a plan can be wrong has to be caught before it is rendered, because a
        // plan is the one thing in this pass that a model wrote.
        let hostile: [(String, StructurePlan)] = [
            ("a gap between blocks", StructurePlan(blocks: [
                .init(kind: .prose, from: 1, to: 3),
                .init(kind: .prose, from: 5, to: sentences.count),
            ])),
            ("overlapping blocks", StructurePlan(blocks: [
                .init(kind: .prose, from: 1, to: 5),
                .init(kind: .prose, from: 4, to: sentences.count),
            ])),
            ("a block past the end", StructurePlan(blocks: [
                .init(kind: .prose, from: 1, to: sentences.count + 40),
            ])),
            ("a plan that stops early", StructurePlan(blocks: [
                .init(kind: .prose, from: 1, to: 3),
            ])),
            ("a plan that starts late", StructurePlan(blocks: [
                .init(kind: .prose, from: 2, to: sentences.count),
            ])),
            ("an empty plan", StructurePlan(blocks: [])),
            ("a one-item list", StructurePlan(blocks: [
                .init(kind: .numbered, from: 1, to: sentences.count, itemStarts: [1]),
            ])),
            ("a list whose first item does not start it", StructurePlan(blocks: [
                .init(
                    kind: .numbered, from: 1, to: sentences.count,
                    itemStarts: [2, secondItem, thirdItem]
                ),
            ])),
            ("list items out of order", StructurePlan(blocks: [
                .init(
                    kind: .numbered, from: 1, to: sentences.count,
                    itemStarts: [1, thirdItem, secondItem]
                ),
            ])),
            ("a list item past its block", StructurePlan(blocks: [
                .init(kind: .numbered, from: 1, to: 4, itemStarts: [1, 3, 9]),
                .init(kind: .prose, from: 5, to: sentences.count),
            ])),
            ("an outsized marker strip", StructurePlan(blocks: [
                .init(
                    kind: .numbered, from: 1, to: sentences.count,
                    itemStarts: [1, secondItem, thirdItem], stripWords: [0, 3, 99]
                ),
            ])),
            ("marker lengths that do not match the items", StructurePlan(blocks: [
                .init(
                    kind: .numbered, from: 1, to: sentences.count,
                    itemStarts: [1, secondItem, thirdItem], stripWords: [0, 3]
                ),
            ])),
        ]
        for (label, plan) in hostile {
            if plan.rejection(sentenceCount: sentences.count) == nil {
                failures.append("\(label) was accepted as a layout plan")
            }
            if plan.rendered(sentences: sentences, target: markdownApp) != nil {
                failures.append("\(label) was rendered instead of refused")
            }
        }

        // A model that finds a list in prose is the failure this pass has actually been
        // measured doing, so it is the one the fixtures lead with. Corroboration is what
        // stops it: the speaker has to have announced the items out loud.
        for (label, sentence, announced) in [
            ("an ordinal opener", "The second thing, the skills need more room.", true),
            ("a spoken closer", "Last but not least, look at the search tab.", true),
            ("an additive opener", "Another thing, the settings page is too tall.", true),
            ("a conjunction and an opener", "And one more thing, check the search tab.", true),
            ("ordinary prose", "The release is scheduled for Friday afternoon.", false),
            ("a mid-sentence ordinal", "I will send the notes round for the second time.", false),
            ("prose about a first time", "The first time I tried it nothing happened.", false),
        ] where SpokenStructure.opensAnItem(sentence) != announced {
            failures.append(
                "\(label): \(sentence.debugDescription) was read as "
                    + "\(announced ? "not announcing" : "announcing") an item"
            )
        }

        let inventedList = StructurePlan(blocks: [
            .init(
                kind: .numbered, from: 1, to: sentences.count,
                itemStarts: [1, firstItem, firstItem + 1]
            ),
        ])
        if inventedList.rejection(sentenceCount: sentences.count) != nil {
            failures.append("the invented-list fixture is malformed, so it tests nothing")
        }
        if inventedList.corroborationFailure(sentences: sentences) == nil {
            failures.append("a list whose items nobody announced was corroborated anyway")
        }
        if inventedList.rendered(sentences: sentences, target: markdownApp) != nil {
            failures.append("a list whose items nobody announced was rendered anyway")
        }
        if good.corroborationFailure(sentences: sentences) != nil {
            failures.append("the four items the speaker really announced were not corroborated")
        }

        // Extractive corroboration: the model quotes the speaker's own announcing
        // words, and the quote is checked against the sentence — in whatever language
        // was spoken, with no lexicon. The fixture is French throughout, with no
        // English opener anywhere, so the legacy check cannot be what accepts it.
        let french = [
            "Voici comment je vois la sortie de crise.",
            "Premièrement, on gèle les embauches jusqu'en janvier.",
            "Deuxièmement, on reporte le déménagement du bureau.",
            "Enfin, on prévient les clients avant vendredi.",
            "C'est tout pour moi.",
        ]
        let frenchPlan = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: 1),
            .init(
                kind: .numbered, from: 2, to: 4,
                itemStarts: [2, 3, 4],
                stripWords: [1, 1, 1],
                announcerQuotes: ["Premièrement,", "Deuxièmement,", "Enfin,"]
            ),
            .init(kind: .prose, from: 5, to: 5),
        ])
        if frenchPlan.rejection(sentenceCount: french.count) != nil {
            failures.append("a well-formed quoted plan was rejected on shape")
        }
        if frenchPlan.corroborationFailure(sentences: french) != nil {
            failures.append("verified French announcements did not corroborate the list")
        }
        // The same plan with no quotes must fall back to the English check — and fail
        // it, because there is no English opener here. This is the assertion that the
        // quotes did the work above rather than something else.
        let unquoted = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: 1),
            .init(kind: .numbered, from: 2, to: 4, itemStarts: [2, 3, 4]),
            .init(kind: .prose, from: 5, to: 5),
        ])
        if unquoted.corroborationFailure(sentences: french) == nil {
            failures.append("a French list with no quotable announcement was corroborated anyway")
        }
        guard let frenchRendered = frenchPlan.rendered(sentences: french, target: markdownApp) else {
            failures.append("a corroborated quoted plan rendered nothing")
            return failures
        }
        for needle in ["1. On gèle les embauches", "2. On reporte le déménagement", "3. On prévient les clients"]
        where !frenchRendered.text.contains(needle) {
            failures.append("the rendered French layout is missing \(needle.debugDescription)")
        }
        for needle in ["Premièrement", "Deuxièmement", "Enfin,"] where frenchRendered.text.contains(needle) {
            failures.append("the rendered French layout kept its announcement \(needle.debugDescription)")
        }
        // A fabricated announcement is not the speaker's words, so it verifies against
        // nothing: two of three quotes invented leaves one corroborated item of three,
        // below the two the bar asks for.
        let fabulated = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: 1),
            .init(
                kind: .numbered, from: 2, to: 4,
                itemStarts: [2, 3, 4],
                announcerQuotes: ["Blah,", "Blah blah,", "Enfin,"]
            ),
            .init(kind: .prose, from: 5, to: 5),
        ])
        if fabulated.rejection(sentenceCount: french.count) != nil {
            failures.append("a fabulated-quote plan was rejected on shape instead of evidence")
        }
        if fabulated.corroborationFailure(sentences: french) == nil {
            failures.append("invented announcements corroborated a list")
        }
        if fabulated.rendered(sentences: french, target: markdownApp) != nil {
            failures.append("a list backed by invented announcements was rendered anyway")
        }
        // A verified quote outranks the model's own count: the plan below asks to
        // strip nothing, but the quoted announcements are really there, so they go.
        let quoteWins = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: 1),
            .init(
                kind: .numbered, from: 2, to: 4,
                itemStarts: [2, 3, 4],
                stripWords: [0, 0, 0],
                announcerQuotes: ["Premièrement,", "Deuxièmement,", "Enfin,"]
            ),
            .init(kind: .prose, from: 5, to: 5),
        ])
        guard let quoteWinsRendered = quoteWins.rendered(sentences: french, target: markdownApp) else {
            failures.append("a quoted plan with zero strip counts rendered nothing")
            return failures
        }
        for needle in ["1. On gèle les embauches", "3. On prévient les clients"]
        where !quoteWinsRendered.text.contains(needle) {
            failures.append(
                "verified quotes did not outrank zero strip counts: "
                    + "missing \(needle.debugDescription)"
            )
        }
        // And the reverse: an unverified quote moves no count. The plan below is
        // accepted the legacy way — English openers — while carrying a fabricated
        // quote on its first item, so the first item must render whole.
        let quoteLoses = StructurePlan(blocks: [
            .init(kind: .prose, from: 1, to: firstItem - 1),
            .init(
                kind: .numbered,
                from: firstItem,
                to: signOff - 1,
                itemStarts: [firstItem, secondItem, thirdItem, fourthItem],
                stripWords: [0, 3, 2, 4],
                announcerQuotes: ["Blah blah,", "", "", ""]
            ),
            .init(kind: .prose, from: signOff, to: sentences.count),
        ])
        guard let quoteLosesRendered = quoteLoses.rendered(
            sentences: sentences, target: markdownApp
        ) else {
            failures.append("a legacy-accepted plan with one bad quote rendered nothing")
            return failures
        }
        if !quoteLosesRendered.text.contains("1. Let's see how we can improve the graph") {
            failures.append("an unverified quote stripped words the count had kept")
        }
        // The quote check itself, apart from any plan.
        let quoteChecks: [(String, String, Bool)] = [
            ("Premièrement,", french[1], true),
            ("the second THING", "The second thing, the skills need more room.", true),
            ("", french[1], false),
            (french[1], french[1], false),
            ("Blah blah,", french[1], false),
            ("les embauches jusqu'en janvier et bien plus encore demain", french[1], false),
        ]
        for (quote, sentence, expected) in quoteChecks
        where StructurePlan.quoteVerifies(quote, against: sentence) != expected {
            failures.append(
                "quoteVerifies(\(quote.debugDescription)) was \(!expected), expected \(expected)"
            )
        }
        // Re-mapping carries the quotes with the items they belong to.
        if frenchPlan.remapped(from: french, to: french) != frenchPlan {
            failures.append("re-mapping a quoted plan onto the same sentences changed it")
        }

        // End to end through the router, which is the only place that can prove the plan
        // path *runs*. A pass that quietly never asks for a plan would satisfy every check
        // above and be exactly the bug this workstream started from.
        //
        // The passage is prose with no ordinal in it, because that is where Stage D earns
        // its keep: Stage C declines it, and one block of eighty words becomes paragraphs.
        let longProse = "We finished the review this morning and everyone signed off on "
            + "the plan. The release is scheduled for Friday afternoon as discussed. "
            + "I will send the notes round once the build is green. Separately, the "
            + "onboarding copy still reads as though we charge for the trial. "
            + "Marketing have a rewrite in hand and it should land this week. "
            + "There is nothing else outstanding on my side at the moment."
        // The plan is built from the sentences the planner is actually handed, not from a
        // count taken here: the rules pass runs first in the router, and a fixture that
        // assumed its own numbering would fail for a reason that has nothing to do with
        // what is under test.
        let paragraphs = ScriptedStructurePlanner { sentences in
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
        let planTrace = CleanupTrace()
        let plannedOutput = await CleanupRouter(
            semantic: KeepAsIsFormatter(),
            engine: .apple,
            formatsLists: true,
            targetRendersLists: true,
            target: markdownApp,
            trace: planTrace,
            structurePlanner: paragraphs
        ).format(longProse)
        if !plannedOutput.contains("build is green.\n\nSeparately") {
            failures.append(
                "the router did not use the layout plan's paragraph break\n      got: "
                    + oneLine(plannedOutput)
            )
        }
        let plannedRecord = planTrace.snapshot
        if plannedRecord.structureSource != "model plan" {
            failures.append(
                "the record says the layout came from "
                    + "\(plannedRecord.structureSource ?? "nothing"), expected the model plan"
            )
        }
        if plannedRecord.structurePlanModel != "scripted" {
            failures.append("the record does not name the model that laid the text out")
        }
        if plannedRecord.structurePlanRejected != nil {
            failures.append("a plan that was used was also recorded as rejected")
        }

        // The same prose, with a model that claims to have found a list in it. Nothing
        // announced an item, so the text must come out exactly as it went in.
        let hallucinationTrace = CleanupTrace()
        let hallucinated = await CleanupRouter(
            semantic: KeepAsIsFormatter(),
            engine: .apple,
            formatsLists: true,
            targetRendersLists: true,
            target: markdownApp,
            trace: hallucinationTrace,
            structurePlanner: ScriptedStructurePlanner { sentences in
                StructurePlanOutcome(
                    plan: StructurePlan(blocks: [
                        .init(
                            kind: .numbered, from: 1, to: sentences.count,
                            itemStarts: [1, 2, 3]
                        ),
                    ]),
                    rejection: nil,
                    seconds: 0
                )
            }
        ).format(longProse)
        if hallucinated.contains("1. ") || hallucinated.contains("2. ") {
            failures.append(
                "a list the model invented in ordinary prose was rendered\n      got: "
                    + oneLine(hallucinated)
            )
        }
        if hallucinationTrace.snapshot.structureSource != "none" {
            failures.append("an uncorroborated list was recorded as structure anyway")
        }
        if hallucinationTrace.snapshot.structurePlanRejected == nil {
            failures.append("a layout plan that was turned down recorded no reason")
        }

        // The dictation this workstream started from. Stage C finds all four items with no
        // model at all, so the plan pass must not be reached — and the guard must not turn
        // down a list that is only the user's own sentences rearranged.
        let fallbackTrace = CleanupTrace()
        let fallbackOutput = await CleanupRouter(
            semantic: KeepAsIsFormatter(),
            engine: .apple,
            formatsLists: true,
            targetRendersLists: true,
            target: markdownApp,
            trace: fallbackTrace,
            structurePlanner: ScriptedStructurePlanner { _ in
                .failed("should not have been asked", seconds: 0)
            }
        ).format(text)
        for needle in ["1. Let's see how we can improve the graph",
                       "2. The skills", "3. On the setting page", "4. On the search tab"]
        where !fallbackOutput.contains(needle) {
            failures.append(
                "the rule-based detector lost \(needle.debugDescription)\n      got: "
                    + oneLine(fallbackOutput)
            )
        }
        if let verdict = CleanupGuard.rejection(
            original: text,
            cleaned: fallbackOutput,
            mode: .grammar
        ) {
            failures.append("the guard rejected a layout of the user's own words: \(verdict)")
        }
        let fallbackRecord = fallbackTrace.snapshot
        if fallbackRecord.structureSource != "rules" {
            failures.append(
                "a rule-detected list left the record saying "
                    + "\(fallbackRecord.structureSource ?? "nothing"), expected the rules"
            )
        }
        if fallbackRecord.structurePlanModel != nil {
            failures.append("a list the rules had already found was sent for a layout plan")
        }
        if fallbackRecord.structureMarkersSeen != true {
            failures.append(
                "the record still says no spoken structure was seen in a dictation that "
                    + "enumerated four things"
            )
        }

        // Short dictation must not grow a model call for a list it cannot contain. The
        // planner records having been asked, so "was it reached" is a question the trace
        // answers rather than a counter this test has to keep.
        let shortTrace = CleanupTrace()
        _ = await CleanupRouter(
            semantic: KeepAsIsFormatter(),
            engine: .apple,
            formatsLists: true,
            target: markdownApp,
            trace: shortTrace,
            structurePlanner: ScriptedStructurePlanner(planName: "counted") { _ in
                StructurePlanOutcome(plan: nil, rejection: "should not have been asked", seconds: 0)
            }
        ).format("The build is green.")
        if shortTrace.snapshot.structurePlanModel != nil {
            failures.append("a four-word dictation was sent for a layout plan")
        }

        if StructurePlan.isWorthPlanning(
            sentences: ["The build is green."],
            wordCount: 4,
            sawMarkers: false
        ) {
            failures.append("a four-word dictation was considered worth a layout call")
        }
        if !StructurePlan.isWorthPlanning(
            sentences: sentences,
            wordCount: 220,
            sawMarkers: true
        ) {
            failures.append("the real dictation was not considered worth a layout call")
        }

        // An explicit envelope is an instruction Stage C has already carried out, so the
        // plan pass must not be asked to second-guess it.
        let envelopeTrace = CleanupTrace()
        _ = await CleanupRouter(
            semantic: KeepAsIsFormatter(),
            engine: .apple,
            formatsLists: true,
            target: markdownApp,
            trace: envelopeTrace,
            structurePlanner: ScriptedStructurePlanner(planName: "counted") { _ in
                StructurePlanOutcome(plan: nil, rejection: "should not have been asked", seconds: 0)
            }
        ).format(
            "Here is the plan. Start the list. First point, ship the installer. "
                + "Second point, write the release note. Third point, tell the beta group. "
                + "Close the list."
        )
        if envelopeTrace.snapshot.structurePlanModel != nil {
            failures.append("a spoken \u{201C}start the list\u{201D} envelope was sent for a layout plan anyway")
        }

        // The budget scales with the passage. A flat three seconds is what the 41-second
        // dictation of 2026-09-20T20:47:25Z hit, at 3.01s, and a ceiling that does not grow
        // with the work is a ceiling set by the shortest input.
        let budgets = [3, 12, 25, 40, 200].map {
            ($0, AppleStructurePlanner.budget(forSentences: $0))
        }
        for (count, budget) in budgets where budget < .seconds(2.5) || budget > .seconds(6) {
            failures.append("a \(count)-sentence passage was given a layout budget of \(budget)")
        }
        if AppleStructurePlanner.budget(forSentences: 25)
            <= AppleStructurePlanner.budget(forSentences: 5) {
            failures.append("the layout budget does not grow with the passage")
        }
        // The dictation that timed out has to be given more than it spent.
        let timedOut = SpokenStructure.sentenceSplit(StructureFixtures.labelledDictation)
        if AppleStructurePlanner.budget(forSentences: timedOut.count) <= .seconds(3.01) {
            failures.append(
                "the dictation that timed out at 3.01s would still be given "
                    + "\(AppleStructurePlanner.budget(forSentences: timedOut.count))"
            )
        }

        // The prompt is smaller than the passage, and still carries every boundary. A
        // boundary lives in the first words of a sentence and the last words of the one
        // before it, which is exactly what survives the elision.
        let full = sentences.enumerated()
            .map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let compact = StructurePlanPrompt.user(sentences: sentences)
        if compact.count >= full.count {
            failures.append("the layout prompt is no smaller than the passage it describes")
        }
        for opener in ["The second thing", "Third thing on the setting page",
                       "Last but not least"] where !compact.contains(opener) {
            failures.append("the layout prompt elided the announcement \(opener.debugDescription)")
        }
        if StructurePlanPrompt.abbreviated("Short enough to show whole.")
            != "Short enough to show whole." {
            failures.append("a short sentence was elided")
        }

        // The plan is made against the rule-cleaned sentences and rendered against the
        // grammar-cleaned ones, because the two passes now run at the same time.
        if good.remapped(from: sentences, to: sentences) != good {
            failures.append("re-mapping a plan onto the same sentences changed it")
        }
        // One sentence split in two: every number after it moves by one, and the plan has
        // to follow. Split the sign-off, which is its own prose block at the end.
        var split = sentences
        split[signOff - 1] = "That is."
        split.insert("It.", at: signOff)
        guard let remapped = good.remapped(from: sentences, to: split) else {
            failures.append(
                "a plan could not be re-mapped after the model split one sentence in two"
            )
            return failures
        }
        if remapped.rejection(sentenceCount: split.count) != nil {
            failures.append("a re-mapped plan does not cover the sentences it was mapped onto")
        }
        if remapped.blocks.last?.from != signOff {
            failures.append(
                "a re-mapped plan put the closing prose at sentence "
                    + "\(remapped.blocks.last?.from ?? 0), expected \(signOff)"
            )
        }
        // ...and a passage that is no longer the same passage is refused rather than
        // rendered at the wrong boundaries.
        if good.remapped(
            from: sentences,
            to: ["Something else entirely.", "Nothing to do with it.", "Not this at all."]
        ) != nil {
            failures.append("a plan was re-mapped onto sentences that are not the same speech")
        }

        // Asked *while* the grammar pass runs, not after it. A planner that records when it
        // was called is the only way to assert an overlap without timing the suite.
        let concurrentTrace = CleanupTrace()
        let slowModel = SlowFormatter(delay: .milliseconds(300))
        let overlapBegan = ContinuousClock.now
        _ = await CleanupRouter(
            semantic: slowModel,
            engine: .apple,
            formatsLists: true,
            targetRendersLists: true,
            target: markdownApp,
            trace: concurrentTrace,
            structurePlanner: ScriptedStructurePlanner(planName: "slow") { _ in
                try? await Task.sleep(for: .milliseconds(300))
                return .failed("scripted", seconds: 0.3)
            }
        ).format(longProse)
        let overlapped = ContinuousClock.now - overlapBegan
        if concurrentTrace.snapshot.structurePlanModel != "slow" {
            failures.append("the layout pass was not asked on a long prose dictation")
        }
        // Two 300 ms passes run one after the other take 600; run together they take 300.
        // Generous slack for a loaded machine, and still nowhere near the sum.
        if overlapped > .milliseconds(520) {
            failures.append(
                "the layout pass did not overlap the cleanup pass: two 300ms passes took "
                    + "\(overlapped)"
            )
        }

        // A run with no structure has to say why, in one field, in plain language.
        let noStructureCases: [(String, Bool, Bool, String?, String)] = [
            ("nothing spoken", false, false, nil, "nothing in the dictation"),
            ("not worth asking", true, false, nil, "not worth a model call"),
            ("asked and refused", true, true, "the layout pass ran out of time after 6.0s",
             "ran out of time"),
            ("asked and silent", false, true, nil, "proposed no arrangement"),
        ]
        for (label, markers, asked, rejection, needle) in noStructureCases {
            let line = whyNoStructure(
                markersSeen: markers,
                planWasAsked: asked,
                planRejection: rejection
            )
            if !line.contains(needle) {
                failures.append("\(label): the record says \(line.debugDescription)")
            }
        }
        if concurrentTrace.snapshot.noStructureReason?.contains("scripted") != true {
            failures.append(
                "a run that formatted nothing did not record why: "
                    + (concurrentTrace.snapshot.noStructureReason ?? "nothing")
            )
        }
        // ...and a run that *did* format something must not claim it did not.
        if fallbackTrace.snapshot.noStructureReason != nil {
            failures.append("a run that rendered a list also recorded why it rendered none")
        }

        failures += await layoutDeadlineFailures(prose: longProse)

        // The grammar the constrained providers use has to describe the same shape the
        // decoder accepts, or the on-device model's plans are refused on arrival.
        let grammar = StructurePlanPrompt.grammar()
        for problem in grammar.structuralProblems() {
            failures.append("the layout grammar is malformed: \(problem)")
        }
        let sample = #"{"blocks": [{"kind": "prose", "from": 1, "to": 2}, "#
            + #"{"kind": "numbered", "from": 3, "to": 9, "itemStarts": [3, 6], "stripWords": [0, 3]}]}"#
        if (try? JSONDecoder().decode(StructurePlan.self, from: Data(sample.utf8))) == nil {
            failures.append("a plan in the grammar's own shape did not decode")
        }
        if LLMStructurePlanner.firstJSONObject(in: "```json\n\(sample)\n```") != sample {
            failures.append("a fenced layout plan was not recovered from the answer")
        }

        return failures
    }

    /// D-09: the layout pass is budgeted against the cleanup pass it runs beside.
    ///
    /// The pass used to carry its own wall-clock ceiling — `min(6, max(3.5, 0.3 ×
    /// sentences))` seconds, counted from the moment it started — and it was started
    /// *before* the cleanup, so every second of that ceiling was a second of a wait the
    /// user was already having. On this Mac it was asked six times and one answer was used;
    /// four were "the layout pass ran out of time after 3.5s" while the user went on
    /// waiting another 3.4–8 s for the cleanup. The deadline saved nothing.
    ///
    /// Now the pass has a hard ceiling (`layoutPassCeiling`) so a model call always ends,
    /// and the *router* decides how long to wait for it, measured from the plan's own
    /// start: the nominal budget already spent, plus a grace. A plan that answers while
    /// the cleanup is still running is therefore always used, and a plan that has not
    /// answers by the time the cleanup is finished gets `layoutGrace` and no more.
}
#endif
