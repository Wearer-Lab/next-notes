import Foundation

/// Turns structure the speaker actually *said out loud* into structure on the page.
///
/// ## Why this is code and not a prompt rule
///
/// It used to be a prompt rule, and that is precisely why it never happened. The rule lived
/// in `CleanupInstructions.system`, which only reaches an engine that takes instructions —
/// and the engine a real hold reaches with the shipping settings (S1-mini, grammar off) takes
/// none. So "first point… second point… third point" arrived as prose, every time, no matter
/// what the Settings toggles said. The same was true of "start the list … close the list",
/// "quote … end quote" and "code … end code": every one of them was a sentence the model was
/// asked to notice, and the model was a 0.6B punctuation normaliser that had never been told.
///
/// `FileReferences` already solved the identical problem the same way — it rewrites spoken
/// file names in code, so punctuation-only cleanup can tag files too. This is that pattern
/// applied to structure, and it is the reason the "Format what you say" switch now governs
/// every engine, the rule-based fallback included.
///
/// ## What it will and will not do
///
/// It fires on **explicit spoken markers only**. `formatting.txt` says "Nothing here invents
/// structure" and that still holds: prose stays prose. What changed is the other half — text
/// the speaker explicitly asked to be a list, a quotation, a code block or a table now becomes
/// one, in the syntax the receiving app renders, and in a sensible plain-text form where it
/// renders nothing. An unpaired marker ("quote" with no "end quote") is left as the word the
/// speaker said.
///
/// ## Where it runs
///
/// Stage C of `CleanupRouter`, after the rules pass and after whichever model ran. Running it
/// last means a model that already produced the list finds no markers left and this is a
/// no-op, while a model that ignored them — or never saw them — is repaired.
enum SpokenStructure {

    /// The kinds of structure a speaker can ask for out loud.
    enum Kind: String, Sendable, Codable, CaseIterable {
        case list
        case quote
        case code
        case table

        /// Plain language, for the Settings summary and the per-run log.
        var displayName: String {
            switch self {
            case .list: "list"
            case .quote: "quotation"
            case .code: "code"
            case .table: "table"
            }
        }
    }

    /// How much of the pass a caller wants.
    ///
    /// The two halves of this file have opposite relationships with the cleanup model. An
    /// explicit envelope — "start the list", "quote … end quote" — is an *instruction*, and
    /// Apple's model eats instructions: by the time a post-model pass looks, the words are
    /// gone and so is the structure the speaker asked for. A spoken enumeration is different:
    /// "the second thing" is ordinary English that survives cleanup intact.
    ///
    /// `explicitOnly` is that distinction, for a caller that wants the instructions carried
    /// out now and the enumerations left as prose for a later pass to read. The router does
    /// not use it today — its pre-model pass runs `all`, which is the behaviour every
    /// existing fixture was written against — but it is what the pre-model pass would use if
    /// the model-led layout in `StructurePlan` were ever promoted ahead of these rules, and
    /// it is exercised by `selfTestFailures()` so it cannot rot in the meantime.
    enum Scope: Sendable {
        /// Envelopes and spoken enumerations both.
        case all
        /// Only the envelopes a model would delete. Enumerations are left as words.
        case explicitOnly
    }

    struct Result: Sendable {
        var text: String
        /// What was actually rendered, in the order it appeared.
        var applied: [Kind]
        /// Whether the input still carried spoken markers when this pass saw it. False after
        /// a model that already turned them into structure, which is why "markers seen" and
        /// "structure applied" are two different questions in the log.
        var markersSeen: Bool

        var didChange: Bool { !applied.isEmpty }
    }






    // MARK: - Markers

    enum Kindly: Equatable, Sendable {
        case listOpen(bulleted: Bool)
        case listClose
        case quoteOpen
        case quoteClose
        case codeOpen
        case codeClose
        case tableOpen
        case tableClose
        /// The spoken position, 1-based. "first", "number two", "point three".
        case ordinal(Int)
        /// A closer that stands in for whatever number comes next — "last but not least",
        /// "lastly", "one last thing". People reach for these instead of saying "fourth",
        /// and a detector that only counts ordinals loses the final item every time. It
        /// carries no number because the speaker did not say one: it means "the next one,
        /// and then stop", which is exactly how `implicitRun` uses it.
        case lastItem
        /// An item announced without a number and without being the last — "another thing",
        /// "one more thing", "the other thing", "next thing". People reach for these
        /// constantly and a detector that only counts loses every one of them.
        case additional
        /// A label said *after* the item it names: "That's the first thing.", "that was
        /// number one", "so that's one".
        ///
        /// The whole of this file used to assume a label precedes its item, which is how
        /// written lists work and is not how this speaker talks. A retrospective label is a
        /// closing boundary rather than an opening one, and the words are the speaker
        /// talking to the app — they are removed, not printed.
        case trailingLabel(Int?)
        /// A promise that a list is coming: "there's one thing first", "there are three
        /// things", "a couple of things", "here's a list", "I have two points".
        ///
        /// Evidence only. It is never removed from the text and never renders anything —
        /// an announcer is an ordinary sentence a reader wants to keep. What it does is
        /// say where the list begins and lower the bar from three items to two, because a
        /// speaker who says "a few things" has already told us what follows.
        case announcer
    }





    struct Marker: Equatable {
        let kind: Kindly
        /// The whole matched phrase, including the trailing punctuation it swallowed.
        let range: NSRange
        /// Where the content after this marker begins. Same as `range` upper bound; kept
        /// separately so a marker that deliberately keeps part of its own text can move it.
        let text: String
        /// True when the phrase opens a clause of its own — it begins the text, or the only
        /// thing between it and a sentence terminator is spaces.
        ///
        /// This is the difference between an instruction and speech. An instruction to the
        /// app is said as its own clause: "…the installer. Start the list. First point…".
        /// The same words inside a sentence are the speaker *talking about* a list — "…or
        /// even sometime I verbally said start the list, first point, second point, close
        /// the list" is a sentence out of this user's own history, and treating it as an
        /// envelope deleted the words "start the list" and "close the list" out of the
        /// middle of it.
        let isClauseStart: Bool
    }

    struct Pattern {
        let regex: String
        /// Immutable patterns are reused by every scan. Matching keeps its own
        /// per-call state; recompiling the same grammar is not transcript work.
        let expression: NSRegularExpression?
        let classify: @Sendable (String) -> Kindly?
        /// True for a discourse marker that stands for the whole short clause it sits in.
        /// "Open up this first thing first." is four words of throat-clearing announcing
        /// item one, and leaving "Open up this" behind as a sentence fragment in front of
        /// the list is worse than the prose it replaced.
        var swallowsClause = false

        init(_ regex: String, swallowsClause: Bool = false, _ classify: @escaping @Sendable (String) -> Kindly?) {
            self.regex = regex
            self.expression = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive])
            self.classify = classify
            self.swallowsClause = swallowsClause
        }
    }

    /// Patterns in priority order. A later pattern never claims a range an earlier one took,
    /// which is how "end quote" wins over the bare "quote" that sits inside it.
    static let patterns: [Pattern] = [
        // Closers first — every one of them contains a word that also opens something.
        Pattern(#"\b(?:close|end)\s+(?:the\s+|that\s+|this\s+)?list\b[\s,.:;!?—–-]*"#) { _ in .listClose },
        Pattern(#"\bend\s+of\s+(?:the\s+)?list\b[\s,.:;!?—–-]*"#) { _ in .listClose },
        Pattern(#"\b(?:close|end)\s+(?:the\s+)?code(?:\s+block)?\b[\s,.:;!?—–-]*"#) { _ in .codeClose },
        Pattern(#"\bend\s+of\s+(?:the\s+)?code(?:\s+block)?\b[\s,.:;!?—–-]*"#) { _ in .codeClose },
        Pattern(#"\b(?:close|end)\s+(?:the\s+)?table\b[\s,.:;!?—–-]*"#) { _ in .tableClose },
        Pattern(#"\bend\s+of\s+(?:the\s+)?table\b[\s,.:;!?—–-]*"#) { _ in .tableClose },
        Pattern(#"\b(?:close|end)\s+quote\b[\s,.:;!?—–-]*"#) { _ in .quoteClose },
        Pattern(#"\bunquote\b[\s,.:;!?—–-]*"#) { _ in .quoteClose },

        // Openers.
        // The trailing `(?!\s*of\b)` is what keeps "open a list of the attendees" a sentence:
        // a list *of* something is a noun phrase, never an instruction.
        Pattern(
            #"\b(?:start|begin|open)(?:ing)?\s+(?:the\s+|a\s+|an\s+)?(bulleted\s+|bullet\s+|numbered\s+)?list\b[\s,.:;!?—–-]*(?!\s*of\b)"#
        ) { matched in
            let lowered = matched.lowercased()
            return .listOpen(bulleted: lowered.contains("bullet"))
        },
        Pattern(#"\b(?:start|begin|open)\s+(?:the\s+|a\s+)?code(?:\s+block)?\b[\s,.:;!?—–-]*"#) { _ in .codeOpen },
        Pattern(#"\bcode\s+block\s*:[\s]*"#) { _ in .codeOpen },
        Pattern(#"\b(?:start|begin|open)\s+(?:the\s+|a\s+)?table\b[\s,.:;!?—–-]*"#) { _ in .tableOpen },
        Pattern(#"\b(?:open|begin|start)\s+quote\b[\s,.:;!?—–-]*"#) { _ in .quoteOpen },
        // The bare word, last of the quote family. Only ever honoured when a closer follows.
        Pattern(#"\bquote\b[\s,.:;!?—–-]*"#) { _ in .quoteOpen },

        // Retrospective labels, before every ordinal pattern so the ordinal inside one is
        // never claimed on its own. "That's the first thing." is the speaker closing item
        // one, and the old scanner read it as *announcing* an item one that never came —
        // which is why the 2026-09-20T20:47:25Z dictation found no list at all.
        Pattern(
            #"\b(?:so\s+|and\s+|okay\s+|ok\s+|alright\s+|right\s+|well\s+|yeah\s+)*"#
            + #"(?:that|this)(?:\#u{2019}s|'s|\s+is|\s+was)\s+(?:the\s+|my\s+|our\s+)?"#
            + #"(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)\s+"#
            + #"(?:thing|point|item|step|one)\b[\s,.:;!?—–-]*"#
        ) { matched in .trailingLabel(ordinalValue(in: matched)) },
        Pattern(
            #"\b(?:so\s+|and\s+|okay\s+|ok\s+|alright\s+|right\s+|well\s+|yeah\s+)*"#
            + #"(?:that|this)(?:\#u{2019}s|'s|\s+is|\s+was)\s+(?:number\s+|point\s+|item\s+|step\s+)?"#
            + #"(one|two|three|four|five|six|seven|eight|nine|ten)\b(?=[\s]*[.!?;,]|\s*$)"#
            + #"[\s,.:;!?—–-]*"#
        ) { matched in .trailingLabel(ordinalValue(in: matched)) },

        // Announcers. Evidence that a list is coming, never removed and never rendered —
        // see `Kindly.announcer`. Claimed before the ordinal patterns so "there's one thing
        // first" is one announcement rather than a stray "first".
        Pattern(
            #"\bthere(?:\#u{2019}s|'s|\s+is|\s+are|\s+was|\s+were)\s+"#
            + #"(?:a\s+couple\s+of\s+|a\s+few\s+|a\s+number\s+of\s+|several\s+|some\s+|"#
            + #"two\s+|three\s+|four\s+|five\s+|six\s+|seven\s+|eight\s+|nine\s+|ten\s+|one\s+)?"#
            + #"(?:things?|points?|items?|steps?)\b(?:\s+first)?"#
        ) { _ in .announcer },
        Pattern(
            #"\b(?:a\s+couple\s+of|a\s+few|two|three|four|five|six|seven|eight|nine|ten)\s+"#
            + #"(?:things?|points?|items?|steps?)\b(?=\s*[:,.]|\s+(?:that|which|i|we|you|to)\b)"#
        ) { _ in .announcer },
        Pattern(
            #"\bhere(?:\#u{2019}s|'s|\s+is)\s+(?:a\s+|the\s+|my\s+|our\s+)?(?:new\s+|quick\s+|short\s+)?"#
            + #"(?:list|couple\s+of\s+things|few\s+things)\b"#
        ) { _ in .announcer },
        Pattern(
            #"\bi\s+(?:have|got|\#u{2019}ve\s+got|'ve\s+got)\s+"#
            + #"(?:a\s+couple\s+of\s+|a\s+few\s+|two\s+|three\s+|four\s+|five\s+|several\s+)"#
            + #"(?:things?|points?|items?|steps?)\b"#
        ) { _ in .announcer },

        // "First things first" is an idiom, not a mention of a first thing, and in this
        // user's dictation of 2026-09-20 it is how item one was announced: "Open up this
        // first thing first. Let's see how we can improve the graph." It has to be claimed
        // before the generic ordinal patterns, or they take "first thing" out of the middle
        // of it and leave a stray "first" behind.
        Pattern(#"\bfirst\s+things?\s+first\b[\s,.:;!?—–-]*"#, swallowsClause: true) { _ in .ordinal(1) },

        // Spoken closers. People finish an enumeration with one of these instead of saying
        // the number, so a run that only counts ordinals drops the speaker's last item.
        Pattern(#"\blast\s+but\s+not\s+least\b\#(copula)[\s,.:;!?—–-]*"#) { _ in .lastItem },
        Pattern(#"\b(?:one\s+|the\s+)?last\s+(?:thing|one|point|item|step)\b\#(copula)[\s,.:;!?—–-]*"#) { _ in .lastItem },
        Pattern(#"\b(?:lastly|finally)\b[\s,.:;!?—–-]*"#) { _ in .lastItem },

        // An item announced without a number. "Another thing is the settings page" is item
        // N by any human reading and was invisible to a scanner that only counted.
        Pattern(
            #"\b(?:another|the\s+other|one\s+more|the\s+next)\s+(?:thing|one|point|item|step)\b\#(copula)[\s,.:;!?—–-]*"#
        ) { _ in .additional },
        Pattern(#"\bnext\s+up\b\#(copula)[\s,.:;!?—–-]*"#) { _ in .additional },

        // Enumeration. "of all" is excluded because "first of all" is a discourse marker and
        // not an item — it was the single most common false positive on real transcripts.
        //
        // `copula` is what makes the copular shape work: "The second thing **is** you should
        // check the log" announces item two and then starts it, and leaving the "is" behind
        // rendered an item that began mid-verb.
        Pattern(
            #"\b(?:number|point|item|step)\s+(one|two|three|four|five|six|seven|eight|nine|ten)\b\#(copula)[\s,.:;!?—–-]*"#
        ) { matched in ordinalValue(in: matched).map { .ordinal($0) } },
        Pattern(
            #"\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)(?:ly)?(?!\s+of\s+all)(?:\s+(?:point|item|one|thing|step))?\b\#(copula)[\s,.:;!?—–-]*"#
        ) { matched in ordinalValue(in: matched).map { .ordinal($0) } },
    ]

    /// The copula that joins an announcement to the item it announces, optional everywhere
    /// it appears. "The second thing **is that** you should…", "another thing **was**…".
    ///
    /// Written once and interpolated rather than repeated, so the four patterns that need it
    /// cannot drift apart.
    /// The "that"/"to" is inside the copula rather than beside it: "second **to** none" is a
    /// turn of phrase, not an announcement, and an optional tail that could match on its own
    /// swallowed the "to" out of the middle of it.
    static let copula =
        #"(?:\s+(?:is|was|would\s+be|will\s+be|\#u{2019}s|'s)(?:\s+(?:that|to))?)?"#

    static let ordinalWords: [String: Int] = [
        "one": 1, "first": 1,
        "two": 2, "second": 2,
        "three": 3, "third": 3,
        "four": 4, "fourth": 4,
        "five": 5, "fifth": 5,
        "six": 6, "sixth": 6,
        "seven": 7, "seventh": 7,
        "eight": 8, "eighth": 8,
        "nine": 9, "ninth": 9,
        "ten": 10, "tenth": 10,
    ]



    /// Words that can stand between a sentence boundary and the marker without the marker
    /// ceasing to be how the speaker opened the clause.
    ///
    /// This is the fix for the dictation that started all of this. "The second thing, the
    /// skills…" is item two of an enumeration by any human reading, and the old test — a
    /// terminator and nothing but spaces — answered "no" because of one determiner.
    static let clauseLeadIns: Set<String> = [
        "the", "a", "an",
        "and", "so", "then", "but", "or", "okay", "ok", "now", "also", "well", "um", "uh",
        "next", "plus",
    ]

    /// The subset of `clauseLeadIns` that opens a clause on its own, mid-sentence. "…and
    /// last but not least on the search tab" is a new item even though the speaker never
    /// stopped for breath; "…rough and the second one" is the same shape, and is held back
    /// from becoming a list by the three-item floor rather than by this test.
    static let clauseOpeners: Set<String> = [
        "and", "so", "then", "but", "or", "okay", "ok", "now", "also", "well", "um", "uh",
        "next", "plus",
    ]




    /// A spoken list envelope, or nil when the words that look like one are just words.
    ///
    /// Two ways to earn it, and a phrase that earns it neither way is left exactly as
    /// spoken. Either the opener is a clause of its own — which is how anybody says an
    /// instruction out loud — or the speaker also said a closer *and* the body really holds
    /// two or more items. Before this pair of tests, "I need to open a list of the
    /// attendees before the meeting" became a list, and "I verbally said start the list,
    /// first point, second point, close the list" had the envelope words deleted out of the
    /// middle of the sentence.
    struct ListEnvelope {
        let body: String
        let items: [String]
        let numbered: Bool
        /// Where the whole envelope ends: past the closer when the speaker said one.
        let end: Int
    }



    /// An enumeration whose items are labelled *after* they are said, or announced without
    /// being counted.
    ///
    /// ## The dictation this exists for
    ///
    /// 2026-09-20T20:47:25Z, verbatim: "So there's one thing first. Triggering the agent
    /// takes a lot of time. … I had to go to the agent tab to start the conversation. That's
    /// the first thing. The second thing is you should check the agent conversation log."
    ///
    /// Two items, and `implicitRun` found neither, because every assumption it makes about
    /// how an item is announced is an assumption about *written* lists. There is no
    /// clause-opening "first" — the only "first" in the passage is inside "there's one thing
    /// first", which promises a list rather than starting an item, and inside "That's the
    /// first thing", which closes one. So this is the other shape, and it is at least as
    /// common in speech as the one the scanner already knew:
    ///
    /// - an **announcer** says a list is coming and says where it begins;
    /// - a **trailing label** closes the item that ran up to it;
    /// - an **opener** — numbered, unnumbered, or copular — starts the next.
    ///
    /// Runs only where `implicitRun` declined, so nothing it already handles can change
    /// shape underneath it.
    struct AnnouncedRun {
        /// Half-open character ranges, one per item.
        let items: [NSRange]
        /// Where the whole enumeration begins; everything before it stays prose.
        let start: Int
        let end: Int
        let numbered: Bool
        /// The last marker consumed, so `build` can resume after it.
        let lastMarker: Int
    }




    /// Words left dangling when an item was announced mid-sentence: "…and yes we can at the
    /// | third point, …" ends its item on "at the".
    static let danglingTail: Set<String> = [
        "and", "at", "the", "then", "so", "on", "to", "for", "in", "a", "an", "also", "um", "uh",
    ]

    /// A spoken sign-off: the sentence people say to close a list rather than to be in it.
    ///
    /// Deliberately a short closed list of formulas rather than anything clever. The cost of
    /// a false positive is a sentence moved out of the last item, so the bar is "this is the
    /// whole sentence and it says nothing else".
    static let signOffPattern =
        #"^(?:(?:so|and|okay|ok|alright|yeah|yes|right|well)[,\s]+)*"#
        + #"(?:that|this|these)(?:\#u{2019}s|'s| is| was|\s+are)\s+"#
        + #"(?:it|all|everything|about it|the lot)[.!]?$"#


    /// The other formulas people close a list with, beyond "that's it".
    ///
    /// Same bar as `isSignOff` and the same reason for it: each one is a *whole sentence*
    /// that says something about the passage rather than about the item it follows, and the
    /// cost of a false positive is bounded to moving one sentence out of the final item and
    /// into the prose underneath. On 2026-09-20T20:47:25Z the last item ended with three of
    /// them in a row — "We need to focus on the agent now.", "There's a lot of things that
    /// need to be improved on.", "And I'll really." — and every one of them read as part of
    /// "you should check the agent conversation log", which it plainly was not.
    static let closingRemarkPatterns = [
        // A forward-looking directive about the whole subject: "We need to focus on the
        // agent now." The trailing "now" is what makes it a closing and not an item.
        #"^(?:(?:so|and|okay|ok|but|anyway|alright)[,\s]+)*"#
            + #"(?:we|i|you)\s+(?:need\s+to|needs\s+to|should|have\s+to|must|will|"#
            + #"are\s+going\s+to|gonna)\b.*\bnow\b[.!]?$"#,
        // A general assessment of what is left, which is never one of the things listed.
        #"^(?:(?:so|and|okay|ok|but|anyway|alright)[,\s]+)*"#
            + #"there(?:\#u{2019}s|'s| is| are)\s+(?:a\s+lot\s+of|lots\s+of|plenty\s+of|"#
            + #"loads\s+of|many)\b.*$"#,
        // The adverbials that exist to close a topic.
        #"^(?:anyway|overall|in\s+any\s+case|in\s+general|in\s+short|in\s+summary|"#
            + #"to\s+sum\s+up|all\s+in\s+all|that\s+said)\b.*$"#,
    ]


    /// Words a sentence cannot end on, so a sentence that ends on one was cut off.
    ///
    /// "And I'll really." is where this user's microphone stopped, and a fragment is never
    /// the last thing in a list — it is the tail of the recording.
    static let cannotEndASentence: Set<String> = [
        "really", "actually", "basically", "just", "very", "quite", "rather", "also",
        "the", "a", "an", "and", "or", "but", "to", "of", "with", "that", "than",
        "is", "are", "was", "were", "be", "will", "would", "can", "could", "should",
        "have", "has", "had", "do", "does", "did", "my", "your", "our", "their", "its",
        "in", "on", "at", "for", "from", "by", "as", "into", "about",
    ]




    // MARK: - Building

    enum Block {
        case prose(String)
        case list(items: [String], numbered: Bool)
        case quote(String)
        case code(String)
        case table(header: [String], rows: [[String]])
    }






    static let itemEdges = CharacterSet(charactersIn: " \t\n\r,;:—–-")




    // MARK: - Rendering, shared with the model-led plan









    /// Anchored, and narrower than the scanner on purpose.
    ///
    /// The scanner may treat a bare ordinal as clause-opening, because the run it feeds
    /// then has to survive three more tests before anything is rendered. This predicate has
    /// no such backstop — it is the whole of the evidence a model-proposed list gets — so an
    /// ordinal only counts here when the speaker followed it with a counting noun ("the
    /// second thing"), a comma ("Second, the skills"), or "-ly". That is the line between
    /// "The first thing, fix the graph" and "The first time I tried it nothing happened",
    /// and the second of those was being read as an item.
    static let itemOpener =
        #"^(?:(?:and|so|then|okay|ok|now|also|well|um|uh|but)[,\s]+){0,2}"#
        + #"(?:the\s+|a\s+|an\s+|this\s+)?"#
        + #"(?:"#
        + #"(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)"#
        + #"(?:ly\b|\s+(?:thing|things|point|item|step|one)\b|\s*,)"#
        + #"|(?:number|point|item|step)\s+(?:one|two|three|four|five|six|seven|eight|nine|ten)\b"#
        + #"|last\s+but\s+not\s+least\b"#
        + #"|(?:one\s+|the\s+)?last\s+(?:thing|one|point|item|step)\b"#
        + #"|(?:lastly|finally)\b"#
        + #"|another\s+(?:thing|one|point|item)\b"#
        + #"|one\s+more\s+(?:thing|one|point|item)\b"#
        + #"|the\s+other\s+thing\b"#
        + #"|next\s+(?:thing|up)\b"#
        + #"|also\s*,"#
        + #")"#

    // MARK: - Rendering





}

// MARK: - Self-test

extension SpokenStructure {


}

/// One place that writes a self-test line to stdout, the unified log and `--selftest-out`.
///
/// Shared by the router and the structure pass so the two cannot drift on where their
/// output goes — a self-test launched through LaunchServices has no stdout, and a line that
/// only reaches stdout is a line nobody running it as the app will ever see.
enum CleanupSelfTestLog {
    static func emit(_ line: String) {
        let text = "\(line)\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        Log.speech.info("selftest · \(line, privacy: .public)")
        guard let path = SelfTest.outputPath else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
