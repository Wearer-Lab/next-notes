import Foundation
import NextNotesCore

extension SpokenStructure {
    /// Every case is a sentence somebody can say out loud, and the assertion is what has to
    /// appear on the page afterwards. Runs as `--selftest-cleanup-structure`, and again
    /// inside `--selftest-cleanup-router`, because a pass that silently stops rendering lists
    /// is indistinguishable from the bug this file exists to fix.
    ///
    /// Pure text in, text out — no model, no permission, no microphone.
    static func selfTestFailures() -> [String] {
        var failures: [String] = []

        // Every pattern in this file has to *compile*, and nothing else in it checks that.
        //
        // `scan` builds each regex with `try?` and skips the ones that throw, and
        // `String.range(of:options:.regularExpression)` answers nil for an invalid pattern
        // exactly as it does for one that did not match — so a malformed pattern is a rule
        // that silently stops existing. Measured, painfully: `\u{2019}` inside a Swift *raw*
        // string is five literal characters and not an apostrophe, which ICU rejects, and
        // that one typo had quietly turned off the sign-off detector and every ordinal in
        // the scanner. `\#u{2019}` is the escape a raw string takes.
        for (index, pattern) in patterns.enumerated() {
            do {
                _ = try NSRegularExpression(pattern: pattern.regex, options: [.caseInsensitive])
            } catch {
                failures.append("marker pattern \(index) does not compile: \(pattern.regex)")
            }
        }
        let namedPatterns = [("sign-off", signOffPattern), ("item opener", itemOpener)]
            + closingRemarkPatterns.enumerated().map { ("closing remark \($0.offset)", $0.element) }
        for (name, pattern) in namedPatterns {
            do {
                _ = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            } catch {
                failures.append("the \(name) pattern does not compile: \(pattern)")
            }
        }

        let markdownApp = OutputProfile(
            bundleID: "md.obsidian",
            displayName: "Obsidian",
            capabilities: [.markdown, .bullets, .numbered, .tables, .code]
        )
        let bulletsOnly = OutputProfile(
            bundleID: "com.apple.Notes",
            displayName: "Notes",
            capabilities: [.bullets, .numbered]
        )
        let plainApp = OutputProfile.plain(bundleID: "com.apple.MobileSMS", displayName: "Messages")

        struct Expectation {
            let id: String
            let input: String
            let target: OutputProfile
            var enabled = true
            /// Substrings that must all appear in the output.
            var contains: [String] = []
            /// Substrings that must not appear.
            var excludes: [String] = []
            var applies: [Kind] = []
        }

        let spokenList = "Here is the plan. Start the list. First point, ship the installer. "
            + "Second point, write the release note. Third point, tell the beta group. "
            + "Close the list. That is all."
        let bareEnumeration = "First point, milk. Second point, eggs. Third point, bread."

        let cases: [Expectation] = [
            Expectation(
                id: "explicit-list-markdown",
                input: spokenList,
                target: markdownApp,
                contains: ["1. Ship the installer", "2. Write the release note",
                           "3. Tell the beta group"],
                excludes: ["Start the list", "First point", "Close the list"],
                applies: [.list]
            ),
            Expectation(
                id: "explicit-list-plain-app",
                input: spokenList,
                target: plainApp,
                contains: ["1. Ship the installer", "2. Write the release note"],
                excludes: ["start the list", "- Ship"],
                applies: [.list]
            ),
            Expectation(
                id: "bare-enumeration",
                input: bareEnumeration,
                target: bulletsOnly,
                contains: ["1. Milk", "2. Eggs", "3. Bread"],
                excludes: ["First point"],
                applies: [.list]
            ),
            // The user's own dictation of 2026-09-20, which arrived as prose: the ordinals
            // are *mentioned* inside item one, and the third is announced mid-sentence.
            Expectation(
                id: "mentioned-ordinals-real-dictation",
                input: "So here's a new list that you do for dictation. First point, I'm reading "
                    + "the dictate nothing, something, first point, second point, etc. Second point, "
                    + "you want me to hold the right command key and try to edit it and yes we can "
                    + "at the third point yes we can download the model it's fine go for it.",
                target: markdownApp,
                contains: ["So here's a new list", "1. I'm reading the dictate nothing, something, first point, second point, etc",
                           "2. You want me to hold the right command key",
                           "3. Yes we can download the model"],
                excludes: ["we can at the\n", "Second point, you want"],
                applies: [.list]
            ),
            // The 89-second dictation of 2026-09-20T15:37:30Z, verbatim from `runs.jsonl`,
            // which was typed as one wall of prose. Every one of the four failures this
            // case covers is a different way real people announce an item:
            //   1. "Open up this first thing first." \u{2014} an idiom, not a mention.
            //   2. "The second thing," \u{2014} a determiner in front of the ordinal.
            //   3. "Last but not least" \u{2014} a closer standing in for "fourth".
            //   4. "That is it." \u{2014} a sign-off that is not the fourth item.
            Expectation(
                id: "natural-enumeration-real-dictation",
                input: StructureFixtures.realDictation,
                target: markdownApp,
                contains: [
                    "Okay, a few things that I need to change here.",
                    "1. Let's see how we can improve the graph",
                    "2. The skills, the skills it seems like",
                    "3. On the setting page",
                    "4. On the search tab does it include",
                    "\nThat is it.",
                ],
                excludes: [
                    "Open up this first thing first",
                    "The second thing,",
                    "Last but not least",
                    "5. ",
                ],
                applies: [.list]
            ),
            // Each item is several sentences long and every sentence has to survive inside
            // the item it belongs to.
            Expectation(
                id: "natural-enumeration-keeps-whole-items",
                input: StructureFixtures.realDictation,
                target: markdownApp,
                contains: [
                    "make it more sleek, improved, modern, etc.",
                    "Keep going with the black and white design that we have.",
                    "check that is it normal if not please reorganize it.",
                    "Make sure that this is all served by the retrieval engine",
                ],
                applies: [.list]
            ),
            // The 41-second dictation of 2026-09-20T20:47:25Z. Two items, and not one of
            // them announced the way a written list announces itself:
            //   1. "So there's one thing first."   \u{2014} a promise, which stays prose.
            //   2. "That's the first thing."       \u{2014} item one, labelled afterwards.
            //   3. "The second thing is you should\u{2026}" \u{2014} item two, copular.
            //   4. "We need to focus on the agent now." \u{2014} closing remarks, not an item.
            Expectation(
                id: "retrospective-labels-real-dictation",
                input: StructureFixtures.labelledDictation,
                target: markdownApp,
                contains: [
                    "So I check the dictation and the agent. So there's one thing first.",
                    "1. Triggering the agent takes a lot of time.",
                    "I had to go to the agent tab to start the conversation.",
                    "2. You should check the agent conversation log.",
                    "doesn't know me, he's not have doesn't have access to the file.",
                    "\nWe need to focus on the agent now.",
                    "There's a lot of things that need to be improved on. And I'll really.",
                ],
                excludes: [
                    "That's the first thing",
                    "The second thing is",
                    "3. ",
                ],
                applies: [.list]
            ),
            // The unnumbered openers, which people reach for constantly and which a scanner
            // that only counts cannot see at all.
            Expectation(
                id: "unnumbered-openers-are-items",
                input: "Okay, a few things that I want to raise. The graph looks blunt and "
                    + "needs a rethink. Another thing is the skills page wastes the margins. "
                    + "One more thing, the settings page has a huge gap above it.",
                target: markdownApp,
                // Bulleted, not numbered: the speaker never counted, so neither does the
                // page. "Another thing" says *one more*, not *the third*.
                contains: [
                    "Okay, a few things that I want to raise.",
                    "- The graph looks blunt and needs a rethink.",
                    "- The skills page wastes the margins.",
                    "- The settings page has a huge gap above it.",
                ],
                excludes: ["Another thing", "One more thing"],
                applies: [.list]
            ),
            // ...and the counter-case, because "another thing" in the middle of a paragraph
            // with nothing announced is a turn of phrase.
            Expectation(
                id: "one-additional-opener-is-not-a-list",
                input: "The review went fine this morning. Another thing worth saying is "
                    + "that everyone signed off.",
                target: markdownApp,
                contains: ["The review went fine this morning."],
                excludes: ["1. ", "2. "],
                applies: []
            ),
            // An announcer with nothing to announce must not become a one-item list.
            Expectation(
                id: "an-announcer-alone-is-not-a-list",
                input: "There are a couple of things I wanted to mention before we start the "
                    + "call this afternoon.",
                target: markdownApp,
                contains: ["There are a couple of things I wanted to mention"],
                excludes: ["1. ", "- "],
                applies: []
            ),
            Expectation(
                id: "ordinals-in-prose-stay-prose",
                input: "My first thought was to wait. The second time I tried it worked, "
                    + "and a third option never came up.",
                target: markdownApp,
                contains: ["My first thought was to wait."],
                excludes: ["1. "],
                applies: []
            ),
            Expectation(
                id: "numbered-words",
                input: "The steps are these. Number one, open the app. Number two, hold the key. "
                    + "Number three, start talking.",
                target: markdownApp,
                contains: ["1. Open the app", "2. Hold the key", "3. Start talking"],
                applies: [.list]
            ),
            Expectation(
                id: "switch-off-leaves-words",
                input: bareEnumeration,
                target: markdownApp,
                enabled: false,
                contains: ["First point"],
                excludes: ["1. Milk"],
                applies: []
            ),
            Expectation(
                id: "quote-markdown",
                input: "She said, quote, the build is green, end quote, and left.",
                target: markdownApp,
                contains: ["> The build is green"],
                excludes: ["end quote"],
                applies: [.quote]
            ),
            Expectation(
                id: "quote-plain-app",
                input: "She said, quote, the build is green, end quote, and left.",
                target: plainApp,
                contains: ["\u{201C}The build is green\u{201D}"],
                excludes: ["end quote"],
                applies: [.quote]
            ),
            Expectation(
                id: "code-fenced",
                input: "Run this. Start the code. npm run dev. End the code. Then reload.",
                target: markdownApp,
                contains: ["```", "npm run dev"],
                excludes: ["Start the code", "End the code"],
                applies: [.code]
            ),
            Expectation(
                id: "code-plain-app",
                input: "Run this. Start the code. npm run dev. End the code. Then reload.",
                target: plainApp,
                contains: ["npm run dev"],
                excludes: ["```", "Start the code"],
                applies: [.code]
            ),
            Expectation(
                id: "table",
                input: "Start a table. Columns name, role and city. Row one, Ada, engineer, "
                    + "London. Row two, Grace, captain, New York. End the table.",
                target: markdownApp,
                contains: ["| Name | Role | City |", "| Ada | engineer | London |"],
                excludes: ["Row one"],
                applies: [.table]
            ),
            Expectation(
                id: "table-plain-app",
                input: "Start a table. Columns name, role and city. Row one, Ada, engineer, "
                    + "London. Row two, Grace, captain, New York. End the table.",
                target: plainApp,
                contains: ["Name: Ada, Role: engineer, City: London"],
                excludes: ["|"],
                applies: [.table]
            ),

            // Taken from this user's own history: "Open a list." was said out loud and typed
            // out as a sentence, because nothing downstream had ever been told what it meant.
            Expectation(
                id: "single-item-list-still-drops-the-instruction",
                input: "Open a list. The first thing we need is the installer, and that is "
                    + "really all there is to it.",
                target: markdownApp,
                contains: ["The first thing we need is the installer"],
                excludes: ["Open a list"],
                applies: []
            ),

            // The sentence this user actually dictated on 2026-09-19, describing the bug.
            // The envelope words are inside a clause, and the "items" between them are
            // empty, so none of it is an instruction: every word has to survive, and the
            // sentence has to stay one sentence.
            Expectation(
                id: "envelope-inside-a-sentence-is-left-alone",
                input: "Or even sometime I verbally said start the list, first point, second "
                    + "point, close the list. You can check the log, it does not format it "
                    + "properly on the list.",
                target: markdownApp,
                contains: ["I verbally said start the list, first point, second point, "
                    + "close the list. You can check the log"],
                applies: []
            ),
            // Prose on both sides of an envelope that renders nothing: the instruction goes
            // and the two halves stay contiguous, with no paragraph break invented between
            // them.
            Expectation(
                id: "unrenderable-envelope-keeps-the-prose-contiguous",
                input: "Here is the plan. Open a list. That is really the only thing left to do.",
                target: markdownApp,
                contains: ["Here is the plan. That is really the only thing left to do."],
                excludes: ["Open a list"],
                applies: []
            ),
            // A list *of* something is a noun phrase.
            Expectation(
                id: "a-list-of-something-is-not-an-envelope",
                input: "I need to open a list of the attendees before the meeting.",
                target: markdownApp,
                contains: ["I need to open a list of the attendees before the meeting."],
                applies: []
            ),
            Expectation(
                id: "open-the-list-in-the-sidebar-is-not-an-envelope",
                input: "Please open the list in the sidebar and check the third row.",
                target: markdownApp,
                contains: ["Please open the list in the sidebar and check the third row."],
                applies: []
            ),
            // ...but an envelope that is closed and really holds items is still an envelope,
            // wherever in the sentence the speaker started it.
            Expectation(
                id: "closed-envelope-mid-sentence-still-renders",
                input: "Okay so, start the list, first point milk, second point eggs, close the list.",
                target: markdownApp,
                contains: ["1. Milk", "2. Eggs"],
                excludes: ["start the list", "close the list"],
                applies: [.list]
            ),
            // An unclosed envelope stops at the paragraph, not at the end of everything the
            // speaker went on to say.
            Expectation(
                id: "unclosed-envelope-stops-at-the-paragraph",
                input: "Start the list. Milk. Eggs.\n\nAnyway, that is the shopping done.",
                target: markdownApp,
                contains: ["- Milk", "- Eggs", "Anyway, that is the shopping done."],
                excludes: ["- Anyway"],
                applies: [.list]
            ),

            // The other half of the bar: prose must stay prose.
            Expectation(
                id: "prose-untouched",
                input: "We should ship on Friday and tell the beta group afterwards.",
                target: markdownApp,
                contains: ["We should ship on Friday"],
                excludes: ["1. ", "- "],
                applies: []
            ),
            Expectation(
                id: "first-of-all-is-not-a-list",
                input: "First of all, we need the installer. Second of all, nobody has tested it.",
                target: markdownApp,
                contains: ["First of all"],
                excludes: ["1. "],
                applies: []
            ),
            Expectation(
                id: "two-ordinals-are-not-a-list",
                input: "The first release was rough and the second one was worse.",
                target: markdownApp,
                excludes: ["1. ", "2. "],
                applies: []
            ),
            // The counter-cases for the loosened clause test. Every one of these would be a
            // list if "a determiner in front of the ordinal still counts" were the whole
            // rule, and none of them is one.
            Expectation(
                id: "the-first-time-the-second-time-is-prose",
                input: "The first time I saw it I had no idea what it did. "
                    + "The second time it made rather more sense.",
                target: markdownApp,
                contains: ["The first time I saw it"],
                excludes: ["1. ", "2. "],
                applies: []
            ),
            Expectation(
                id: "at-first-is-not-item-one",
                input: "At first it looked like a network problem. The second time it "
                    + "crashed outright. A third attempt crashed in the same place.",
                target: markdownApp,
                contains: ["At first it looked like a network problem."],
                excludes: ["1. ", "2. ", "3. "],
                applies: []
            ),
            Expectation(
                id: "second-to-none-is-not-an-item",
                input: "Their support is second to none. We should say so on the site. "
                    + "The third party stuff is where it gets awkward.",
                target: markdownApp,
                contains: ["Their support is second to none."],
                excludes: ["1. ", "2. "],
                applies: []
            ),
            Expectation(
                id: "a-lone-sign-off-is-not-an-enumeration",
                input: "Last but not least, thanks to everyone who helped with the release.",
                target: markdownApp,
                contains: ["Last but not least, thanks to everyone who helped"],
                excludes: ["1. ", "- "],
                applies: []
            ),
            Expectation(
                id: "lastly-alone-is-not-an-enumeration",
                input: "Lastly I wanted to say that the design is looking much better now.",
                target: markdownApp,
                contains: ["Lastly I wanted to say"],
                excludes: ["1. "],
                applies: []
            ),
            // ...but the same closer *does* finish a run that was already counting, which is
            // the half of it the real dictation needed.
            Expectation(
                id: "a-closer-stands-in-for-the-last-ordinal",
                input: "Here is what I need. First thing, fix the graph. "
                    + "And the second thing, tidy the skills page. So third, check the "
                    + "settings. Last but not least, look at the search tab.",
                target: markdownApp,
                contains: ["Here is what I need.", "1. Fix the graph", "2. Tidy the skills page",
                           "3. Check the settings", "4. Look at the search tab"],
                excludes: ["Last but not least", "And the second thing"],
                applies: [.list]
            ),
            Expectation(
                id: "unpaired-quote-stays-a-word",
                input: "Please quote me a price for the whole job.",
                target: markdownApp,
                contains: ["quote me a price"],
                excludes: ["> "],
                applies: []
            ),
            Expectation(
                id: "already-formatted-is-left-alone",
                input: "The plan:\n1. Ship the installer\n2. Write the release note",
                target: markdownApp,
                contains: ["1. Ship the installer"],
                applies: []
            ),
        ]

        for test in cases {
            let result = apply(to: test.input, target: test.target, isEnabled: test.enabled)
            for needle in test.contains where !result.text.contains(needle) {
                failures.append(
                    "\(test.id): output is missing \(needle.debugDescription)\n      got: "
                        + oneLine(result.text)
                )
            }
            for needle in test.excludes where result.text.localizedCaseInsensitiveContains(needle) {
                failures.append(
                    "\(test.id): output still contains \(needle.debugDescription)\n      got: "
                        + oneLine(result.text)
                )
            }
            if Set(result.applied) != Set(test.applies) {
                failures.append(
                    "\(test.id): rendered \(result.applied.map(\.rawValue)), "
                        + "expected \(test.applies.map(\.rawValue))"
                )
            }
        }

        // The two scopes. `explicitOnly` is what a caller uses when it wants the spoken
        // instructions carried out and the enumerations left as words for a later pass to
        // read as prose — an envelope is an instruction a model would delete, an ordinal is
        // ordinary English that survives it.
        let envelopeOnly = apply(
            to: spokenList,
            target: markdownApp,
            isEnabled: true,
            scope: .explicitOnly
        )
        if !envelopeOnly.text.contains("1. Ship the installer") {
            failures.append("explicitOnly declined an envelope the speaker asked for out loud")
        }
        let enumerationOnly = apply(
            to: bareEnumeration,
            target: markdownApp,
            isEnabled: true,
            scope: .explicitOnly
        )
        if enumerationOnly.text != bareEnumeration || !enumerationOnly.applied.isEmpty {
            failures.append(
                "explicitOnly rendered a bare enumeration\n      got: "
                    + oneLine(enumerationOnly.text)
            )
        }

        // Idempotence. Stage C runs on whatever the model returned, and a model that already
        // produced the list must not make it a list of lists.
        let once = apply(to: spokenList, target: markdownApp, isEnabled: true)
        let twice = apply(to: once.text, target: markdownApp, isEnabled: true)
        if twice.text != once.text {
            failures.append("structure pass is not idempotent\n      once: " + oneLine(once.text)
                + "\n      twice: " + oneLine(twice.text))
        }

        return failures
    }

    @discardableResult
    static func runSelfTest() -> Bool {
        let failures = selfTestFailures()
        guard failures.isEmpty else {
            for failure in failures { CleanupSelfTestLog.emit("  \(failure)") }
            CleanupSelfTestLog.emit("CLEANUP_STRUCTURE_FAILED: \(failures.count) case(s)")
            return false
        }
        CleanupSelfTestLog.emit("CLEANUP_STRUCTURE_OK")
        return true
    }

    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " \u{21B5} ")
    }
}
