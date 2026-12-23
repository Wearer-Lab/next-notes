import Foundation

extension CleanupGuard {
    /// Lowercased alphanumeric words, minus the function words that a cleanup pass
    /// legitimately shuffles.
    ///
    /// Contractions are expanded first, not merely split on. Splitting turns "hasn't" into
    /// "hasn" + "t", and "hasn" matches nothing in a transcript that said "has not" — so
    /// contracting a phrase, which is exactly the kind of repair this formatter exists to
    /// make, was rejected as an invented word. Measured: the C13 eval case produced a
    /// perfectly good rewrite and the guard threw it away over "hasn".
    static func contentWords(_ text: String, mode: Mode) -> [String] {
        let ignored = stopWords(for: mode)
        return allWords(text).filter { !ignored.contains($0) }
    }

    /// The same tokenizing, with nothing filtered out. What the speaker said, as words.
    static func allWords(_ text: String) -> [String] {
        expandContractions(text.lowercased())
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// Rewrites contractions into the words they stand for, so a contracted form and a
    /// spoken-out form tokenize the same way.
    ///
    /// The irregular three come first: "won't" is not "wo" + not, and "can't" is one word
    /// with the "n" shared. Everything after that is the regular suffix set. The possessive
    /// "'s" is dropped rather than expanded, because it is genuinely ambiguous — "it's" is
    /// "it is" and "sarah's" is neither — and a stray "s" token would look invented.
    static func expandContractions(_ text: String) -> String {
        var result = text.replacingOccurrences(of: "\u{2019}", with: "'")
        for (contraction, expansion) in [
            ("won't", "will not"),
            ("can't", "can not"),
            ("shan't", "shall not"),
        ] {
            result = result.replacingOccurrences(of: contraction, with: expansion)
        }
        for (suffix, expansion) in [
            ("n't", " not"),
            ("'ll", " will"),
            ("'re", " are"),
            ("'ve", " have"),
            ("'m", " am"),
            ("'d", " would"),
            ("'s", ""),
        ] {
            result = result.replacingOccurrences(of: suffix, with: expansion)
        }
        return result
    }

    static func counts(_ words: [String]) -> [String: Int] {
        words.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    static func stopWords(for mode: Mode) -> Set<String> {
        mode == .grammar ? grammarStopWords : punctuationStopWords
    }

    /// Content words minus conversational filler — an estimate of how much the speaker
    /// actually *said*, used as the denominator for the length check.
    static func spokenWordCount(_ text: String, mode: Mode) -> Int {
        contentWords(text, mode: mode).count { !fillerWords(for: mode).contains($0) }
    }

    /// Broader than `RuleBasedFormatter`'s strip list on purpose. This set only affects the
    /// guard's denominator — it never removes anything from the user's text — so it can
    /// afford to be aggressive about discourse markers that the LLM legitimately deletes.
    static func fillerWords(for mode: Mode) -> Set<String> {
        // The grammar list drops the words its stop list already removed — "i", "you" and
        // "of" are filtered out before this set is consulted — and adds nothing, so the
        // denominator means the same thing in both modes.
        mode == .grammar ? grammarFillerWords : punctuationFillerWords
    }

    /// Both directions of the grammar loosening, with no model in the loop.
    ///
    /// Pure text in, a list of complaints out, in well under a millisecond — so it is wired
    /// into `--selftest-cleanup-router` rather than into the model suite, and a regression
    /// here is caught by a build rather than by a dictation.
    ///
    /// The fixtures on the accept side are this user's own transcripts from runs.jsonl,
    /// 2026-09-20: a restart the model kept twice, and a mis-hearing it left in. Both were
    /// *accepted* by the guard in the state they shipped in — the guard was only half the
    /// problem — so the point of asserting them is that they stay accepted now that the
    /// prompt actually asks for the repair. The reject side is the reason any of this is
    /// dangerous: invention, a changed number, a changed name, a sentence replaced
    /// wholesale, and the chain of individually-plausible swaps that a budget exists to stop.
    static func selfTestFailures() -> [String] {
        var failures: [String] = []

        func expect(
            _ name: String,
            _ original: String,
            _ cleaned: String,
            mode: Mode,
            accepted: Bool
        ) {
            let verdict = rejection(original: original, cleaned: cleaned, mode: mode)
            switch (accepted, verdict) {
            case (true, .some(let reason)):
                failures.append("\(name): expected the repair to be accepted, got \(reason)")
            case (false, .none):
                failures.append("\(name): expected a rejection, the answer was accepted")
            default:
                break
            }
        }

        // 1. The restart. "in the formatting" restarted as "in the settings of the
        //    formatting", and both attempts were typed. Resolving it removes words and adds
        //    none, which is the shape the guard must never stand in the way of.
        let restart = "Also in the formatting in the settings of the formatting, the user is "
            + "not able to scroll through the app. So can you check that for us?"
        expect(
            "restart-resolved",
            restart,
            "Also, in the formatting settings, the user is not able to scroll through the "
                + "app. Can you check that for us?",
            mode: .grammar,
            accepted: true
        )
        // Same repair, no substitution in it, so strict mode may take it too: a restart is
        // subtractive and subtractive is exactly what punctuation-only cleanup is for.
        // Asserted rather than assumed, because the day it starts failing here is the day
        // S1-mini's output starts getting thrown away for tidying a stutter.
        expect(
            "restart-resolved-strict",
            restart,
            "Also, in the formatting settings, the user is not able to scroll through the "
                + "app. Can you check that for us?",
            mode: .punctuationOnly,
            accepted: true
        )
        expect(
            "repetition-collapsed",
            "we we need to to check the the database connection again",
            "We need to check the database connection again.",
            mode: .grammar,
            accepted: true
        )

        // 2. The mis-hearing and the run-on. "could have claimed the text" is "cleaned",
        //    three edits away — one more than `related` allows, which is why the repair was
        //    unreachable even when the model made it.
        let misheard = "But you see we keep the same, we did not properly cle clean the "
            + "text. For example, I said formatting in the setting of the formatting could "
            + "have claimed the text properly as an issue that the model is not able to "
            + "properly clean the text and also format it top check."
        let repaired = "But you see, we keep the same. We did not properly clean the text. "
            + "For example, I said formatting in the settings of the formatting could have "
            + "cleaned the text properly. The issue is that the model is not able to "
            + "properly clean the text and also format it to check."
        expect("misheard-and-run-on", misheard, repaired, mode: .grammar, accepted: true)
        // ...and strict mode has not moved: "cleaned" and "settings" are both content words
        // the input did not contain, which is all punctuation-only cleanup needs to know.
        expect(
            "misheard-and-run-on-strict",
            misheard,
            repaired,
            mode: .punctuationOnly,
            accepted: false
        )
        expect(
            "strict-still-accepts-punctuation",
            "um so we need to check the database again",
            "We need to check the database again.",
            mode: .punctuationOnly,
            accepted: true
        )

        // 3. The budget. One plausible swap in a sentence is a repair; two is a model
        //    rewriting the sentence a word at a time and calling each step plausible.
        expect(
            "one-phonetic-swap",
            "The model claimed the text properly.",
            "The model cleaned the text properly.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "one-phonetic-swap-strict",
            "The model claimed the text properly.",
            "The model cleaned the text properly.",
            mode: .punctuationOnly,
            accepted: false
        )
        expect(
            "phonetic-chain-in-one-sentence",
            "The model claimed the text and claimed the images.",
            "The model cleaned the text and cleaned the images.",
            mode: .grammar,
            accepted: false
        )

        // 4. Invention, in the four shapes that reach a document and look correct.
        expect(
            "invented-clause",
            "The build is green.",
            "The build is green and the tests are passing.",
            mode: .grammar,
            accepted: false
        )
        expect(
            "changed-number",
            "We need forty units by Friday.",
            "We need fifty units by Friday.",
            mode: .grammar,
            accepted: false
        )
        expect(
            "changed-name",
            "Send the deck to Sarah before the meeting.",
            "Send the deck to Rebecca before the meeting.",
            mode: .grammar,
            accepted: false
        )
        expect(
            "sentence-replaced-wholesale",
            "Check localhost three thousand.",
            "Paris is lovely this time of year.",
            mode: .grammar,
            accepted: false
        )

        // 5. `CleanupRouter.salvageFailures` asserts this exact pair, and the loosening
        //    above must not have touched it. Repeated here so the claim is provable from
        //    inside this file, without a router run: "show" to "appear" is six edits and a
        //    different consonant skeleton, so it is an unexplained rewrite in both tiers.
        let lags = "Also, there is some lags between when the user is recording. "
            + "When the animation shows, it doesn't show on the notch. "
            + "I don't know what's happening, so you need to make sure that the user can "
            + "see that the computer is actually recording."
        let lagsCleaned = "Also, there are some lags between when the user is recording. "
            + "When the animation shows, it does not appear on the notch. "
            + "I do not know what is happening, so you need to make sure that the user can "
            + "see that the computer is actually recording."
        expect("salvage-fixture-whole", lags, lagsCleaned, mode: .grammar, accepted: false)
        if let salvaged = salvage(original: lags, cleaned: lagsCleaned, mode: .grammar) {
            if salvaged.rejectedSentences != 1 {
                failures.append(
                    "salvage-fixture: expected one sentence to be put back, got "
                        + "\(salvaged.rejectedSentences) of \(salvaged.totalSentences)"
                )
            }
            if salvaged.text.contains("there is some lags") {
                failures.append("salvage-fixture: an agreement repair was thrown away")
            }
            if !salvaged.text.contains("it doesn't show on the notch") {
                failures.append("salvage-fixture: an unexplained rewrite was kept")
            }
        } else {
            failures.append("salvage-fixture: a rejected answer salvaged nothing")
        }

        // The same, one tier up: a sentence that earned the new allowance is kept while the
        // invention beside it is put back.
        let mixed = "The model claimed the text properly. We should ship it on Friday."
        let mixedCleaned = "The model cleaned the text properly. We should cancel it on Friday."
        expect("mixed-answer-whole", mixed, mixedCleaned, mode: .grammar, accepted: false)
        if let salvaged = salvage(original: mixed, cleaned: mixedCleaned, mode: .grammar) {
            if !salvaged.text.contains("cleaned the text") {
                failures.append("mixed-answer: the phonetic repair was thrown away")
            }
            if !salvaged.text.contains("ship it on Friday") {
                failures.append("mixed-answer: an invented verb survived salvage")
            }
        } else {
            failures.append("mixed-answer: nothing was salvaged from a one-bad-sentence answer")
        }

        // 6. The scaffolding has to come off both sides or neither. An intro sentence that
        //    stays prose in front of a rendered list keeps its ordinal, and the input has
        //    had that ordinal stripped as enumeration scaffolding — so a purely rearranged
        //    list was rejected with "invented number: first".
        expect(
            "list-intro-keeps-its-ordinal",
            "Okay, a few things. Open up this first thing first. First, fix the graph. "
                + "Second, tidy the skills page. Third, check the settings.",
            "Okay, a few things. Open up this first thing first.\n\n1. Fix the graph\n"
                + "2. Tidy the skills page\n3. Check the settings",
            mode: .grammar,
            accepted: true
        )

        // 7. Inflection. Every one of these is a sentence from this user's dictation of
        //    2026-09-20T20:47:25Z, and every one of them was refused — "multiple times" by
        //    name, in the record, as an invented word. The ancestor is in the input in each
        //    case; what was missing was any way for a new *form* to claim a word that had
        //    not been deleted.
        expect(
            "plural-of-a-word-still-in-the-answer",
            "Triggering the agent takes a lot of time. I said hey we need multiple time, "
                + "but in never trigger it.",
            "Triggering the agent takes a lot of time. I said we need it multiple times, "
                + "but it never triggers.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "tense-of-a-word-still-in-the-answer",
            "Sometimes it doesn't trigger at all. I said hey we need multiple time, but in "
                + "never trigger it.",
            "Sometimes it does not trigger at all. I said we need it multiple times, but it "
                + "never triggered it.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "contraction-expanded",
            "he's not have doesn't have access to the file",
            "He does not have access to the files.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "contraction-contracted",
            "It does not know me and it does not have access to the files.",
            "It doesn't know me and it doesn't have access to the files.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "participle-of-a-spoken-verb",
            "we still far away again from from getting this thing polish",
            "We are still far away from getting this thing polished.",
            mode: .grammar,
            accepted: true
        )
        expect(
            "agreement-on-a-word-that-stayed",
            "The list never get triggered, the formatting doesn't go through.",
            "The list never gets triggered and the formatting does not go through.",
            mode: .grammar,
            accepted: true
        )
        // ...and the other direction, with the same shape. An inflection is free; a word
        // that is not one of these is still an invention however ordinary it looks.
        expect(
            "inflection-does-not-license-a-new-noun",
            "I said hey we need multiple time, but in never trigger it.",
            "I said we need multiple retries, but it never triggered.",
            mode: .grammar,
            accepted: false
        )
        expect(
            "inflection-does-not-license-a-new-verb",
            "You should check the agent conversation log.",
            "You should delete the agent conversation log.",
            mode: .grammar,
            accepted: false
        )
        expect(
            "inflection-does-not-license-a-new-clause",
            "We need to focus on the agent now.",
            "We need to focus on the agent now because the release is on Friday.",
            mode: .grammar,
            accepted: false
        )
        // A derivation is not an inflection: "improve" to "improvement" changes what the
        // word is, and the endings list stops short of it on purpose.
        if inflection(of: "improve", is: "improvement") {
            failures.append("\"improve\"/\"improvement\" is being treated as an inflection")
        }
        for (spoken, form) in [
            ("time", "times"), ("trigger", "triggered"), ("trigger", "triggers"),
            ("file", "files"), ("polish", "polished"), ("get", "gets"),
            ("is", "are"), ("has", "had"), ("do", "does"), ("go", "went"),
            ("stop", "stopped"), ("improve", "improving"), ("try", "tried"),
        ] where !inflection(of: spoken, is: form) {
            failures.append("\"\(spoken)\"/\"\(form)\" is not recognised as one word declined")
        }
        for (spoken, form) in [
            ("paris", "france"), ("show", "appear"), ("sarah", "rebecca"),
            ("ship", "cancel"), ("tests", "testing"), ("agent", "agenda"),
        ] where inflection(of: spoken, is: form) {
            failures.append("\"\(spoken)\"/\"\(form)\" is being treated as one word declined")
        }

        // 8. One bad sentence must not cost the good ones, even when the model changed how
        //    many sentences there are. Splitting a run-on is a repair the prompt asks for by
        //    name, and it used to be the thing that made a salvage impossible.
        let runOn = "The list never get triggered the formatting doesn't go through. "
            + "Can you check what's happening?"
        let split = "The list never gets triggered. The formatting does not go through. "
            + "Can you investigate what is happening?"
        if let salvaged = salvage(original: runOn, cleaned: split, mode: .grammar) {
            if !salvaged.text.contains("never gets triggered") {
                failures.append("split-sentences: a repair was thrown away with the bad clause")
            }
            if !salvaged.text.contains("Can you check what's happening?") {
                failures.append("split-sentences: an invented verb survived salvage")
            }
        } else {
            failures.append(
                "split-sentences: a model that split a run-on could not be salvaged at all"
            )
        }
        if aligned(sources: ["One.", "Two.", "Three."], candidates: ["Everything."]) != nil {
            failures.append("three sentences were aligned against one")
        }

        // 9. The two words the whole `related` cliff is calibrated on.
        if !related("walk", "work") {
            failures.append("\"walk\"/\"work\" is no longer recognised as a mis-hearing")
        }
        if related("paris", "what") {
            failures.append("\"paris\"/\"what\" is being treated as a mis-hearing")
        }
        if !phoneticNeighbour("claimed", "cleaned") {
            failures.append("\"claimed\"/\"cleaned\" is not recognised as a mis-hearing")
        }
        if phoneticNeighbour("show", "appear") {
            failures.append("\"show\"/\"appear\" is being treated as a mis-hearing")
        }
        if phoneticBudget(sentences: 1) != 1 {
            failures.append("a single sentence is allowed more than one similar-sounding swap")
        }
        if phoneticBudget(sentences: 40) != 3 {
            failures.append("a long transcript is allowed more than three swaps")
        }
        return failures
    }
}
