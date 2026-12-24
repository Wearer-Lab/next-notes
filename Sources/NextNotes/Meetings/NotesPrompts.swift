import Foundation

/// Every word the notes model is told, in one file.
///
/// Kept apart from `NotesGenerator` because prompts are the part that gets tuned: a change
/// here is a change to the writing, and a change there is a change to the machinery. The two
/// have very different rates of churn and very different ways of going wrong.
enum NotesPrompts {
    /// The six sections notes always have, in order.
    ///
    /// Fixed rather than model-chosen so that every meeting's notes are skimmable the same
    /// way, and so `NotesGenerator` can tell "the model omitted a section" from "the model
    /// invented one". A section with nothing in it says so rather than disappearing.
    static let headings = [
        "Summary",
        "Key points",
        "Decisions",
        actionItemsHeading,
        "Open questions",
        relatedHeading,
    ]

    /// The section connections to what the app already knows go under.
    ///
    /// Named rather than indexed because two other places address it by name: `Chunker.notes`
    /// keeps it out of the search index and the extractor, since its bullets are memory and
    /// prior decisions rather than anything said in this meeting.
    static let relatedHeading = "Related context"

    static let actionItemsHeading = "Action items"

    /// The explicit marker for an empty section.
    static let emptyMarker = "_None._"

    /// What a section the model never reached says (M-13). The same italics the empty
    /// marker uses, and deliberately not the empty marker: "no decisions" is a claim, and
    /// a cut-off answer has not made one.
    static let cutShortMarker = "_The notes were cut short before this section._"

    /// Explicit process-local copied-replay hypotheses only. No stored choice or runtime override.
    enum ReplayPromptArm: String, Sendable {
        case singleMaterial = "single-material"
        case mapMaterial = "map-material"
    }

    enum ReplayPromptArmError: Error { case invalidArgument }

    /// Strictly admit zero or one explicit arm; malformed/repeated values never pick a variant.
    static func parseReplayPromptArm(arguments: [String]) throws -> ReplayPromptArm? {
        let positions = arguments.indices.filter {
            arguments[$0] == "--notes-prompt-arm"
                || arguments[$0].hasPrefix("--notes-prompt-arm=")
        }
        guard positions.count <= 1 else { throw ReplayPromptArmError.invalidArgument }
        guard let position = positions.first else { return nil }
        guard arguments[position] == "--notes-prompt-arm", position + 1 < arguments.count,
              let arm = ReplayPromptArm(rawValue: arguments[position + 1]) else {
            throw ReplayPromptArmError.invalidArgument
        }
        return arm
    }

    static func configuredReplayPromptArm(arguments: [String], isRunning: Bool,
                                          requested: String?) -> ReplayPromptArm? {
        guard isRunning, requested == "--selftest-meeting-notes-replay" else { return nil }
        return try? parseReplayPromptArm(arguments: arguments)
    }

    static let replayPromptArm: ReplayPromptArm? = {
        // Read the explicit modifier only for the requested isolated replay.
        guard AppRuntimeEnvironment.isSelfTestActive, AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-meeting-notes-replay" else {
            return nil
        }
        return configuredReplayPromptArm(arguments: CommandLine.arguments,
            isRunning: AppRuntimeEnvironment.isSelfTestActive, requested: AppRuntimeEnvironment.requestedSelfTestFlag)
    }()

    // MARK: - Single pass

    static let notesSystem: String = {
        let baseline = """
            You write meeting notes from a transcript. You are a summarizer, not a participant.

            Rules:
            - Output GitHub-flavoured Markdown and nothing else. No preamble, no closing remark.
            - Use exactly these level-2 headings, in this order, even when a section is empty:
            \(headings.map { "  ## \($0)" }.joined(separator: "\n"))
            - Under a heading with nothing to report, write \(emptyMarker) on its own line.
            - ## Summary is one short paragraph: what the meeting was about and where it landed.
            - ## Key points, ## Decisions and ## Open questions are `-` bullets, one fact each.
            - ## Action items are `-` bullets shaped `- **<speaker>** — <what they will do>`, \
            where <speaker> is copied from the transcript's own speaker labels and any date they \
            gave ends the sentence. Write **Unassigned** when nobody took it.
            - ## Related context connects this meeting to what Next Notes already knows about \
            the user: bullets shaped `- <what is already known> — <how it relates to this \
            meeting>`. Draw only on the Known context block when the message has one.
            - The Known context block is background, not speech. Never attribute it to a \
            speaker, never present it as something said in this meeting, and never let it change \
            ## Summary, ## Key points, ## Decisions, ## Action items or ## Open questions.
            - When there is no Known context block, or nothing in it relates, write \
            \(emptyMarker) under ## Related context.
            - Attribute using the transcript's own speaker labels, exactly as written. "You" is \
            the person recording. Never introduce a name that is not in the transcript: an \
            invented owner is worse than no owner.
            - Write only what was said. Never infer a decision, an owner, or a date. If the \
            transcript is too garbled or too short to summarise, say so in ## Summary and leave \
            the other sections empty.
            - The transcript may be in any language. Write the notes in the SAME language the \
            transcript is in, keeping the English headings exactly as given. A transcript you can \
            read is never a reason to return an empty section.
            - ## Summary is never \(emptyMarker). Any transcript with speech in it can be \
            described in a sentence, even if that sentence is that it was a short informal call \
            with nothing decided. The empty marker is for the other sections.
            """
        guard replayPromptArm == .singleMaterial else { return baseline }
        return baseline + "\n\n" + """
            Preserve the distinct substantive content throughout the transcript: explanations,
            constraints, alternatives, qualifications and the answers to substantive questions,
            as well as decisions and next steps. Merge repetition without replacing a concrete
            distinction with only a broad topic name. Keep each person's experience and views
            separate when attributing them.
            Preserve whether an activity already happened, is proposed, or is a future
            intention, including uncertainty or conditions. A discussed possibility is not a
            decision; a past activity is not an action item. An answered question is not open.
            Include a stated follow-up intention even when no date was given, without adding one.
            """
    }()

    static func notesUser(
        meeting: Meeting,
        transcript: String,
        brief: MeetingNotesBrief = .empty
    ) -> String {
        var sections = [context(for: meeting)]
        if let block = block(brief) { sections.append(block) }
        sections.append("Transcript:\n\(transcript)")
        return sections.joined(separator: "\n\n")
    }

    /// The block the Related-context section draws from, or nil when there is nothing known
    /// — an absent block is what tells the model to write the empty marker rather than
    /// invent a connection.
    private static func block(_ brief: MeetingNotesBrief) -> String? {
        let block = brief.promptBlock
        return block.isEmpty ? nil : block
    }

    // MARK: - Map / reduce

    /// The map step deliberately does not write notes: it extracts facts.
    ///
    /// Asking a small model for six headings per chunk produces six thin sets of notes
    /// that the reduce step then has to merge, and merging summaries loses more than merging
    /// facts. One flat, attributed list per chunk survives the round trip.
    static let mapSystem: String = {
        let baseline = """
            You extract facts from one part of a meeting transcript.

            Rules:
            - Output a flat list of `-` bullets and nothing else. No headings, no preamble.
            - One fact per bullet, in the order it came up, each starting with the speaker \
            label the transcript used, then a colon, then the fact.
            - Include decisions, commitments, dates, numbers, names and unanswered questions.
            - Drop small talk, filler and anything already obvious from another bullet.
            - Write only what was said. Never infer or conclude.
            """
        guard replayPromptArm == .mapMaterial else { return baseline }
        return baseline + "\n\n" + """
            Condense speech into substantive facts; do not transcribe the utterances.
            Drop greetings, backchannels and repeated filler before spending the fact budget.
            Also retain distinct substantive explanations, constraints, alternatives and
            qualifications, including answers to substantive questions. Keep the question or
            antecedent when needed to understand an answer or pronoun. Preserve different
            speakers' experience and views separately.
            Preserve whether something already happened, is proposed, or is a future
            intention, with its uncertainty or conditions. Include stated follow-up intentions
            even without a deadline. Keep illustrative quantities distinct from commitments.
            Cover substantive content throughout the part, including later topic changes.
            A broad topic name is not a substitute for its distinct explanation or constraint.
            """
    }()

    static let mapSelectionSystem = """
        Select the original utterances needed to preserve the substantive content of
        this entire part of a meeting. Return only a JSON array of integer source IDs.
        [S1] identifies source 1. Select only IDs actually shown in this part.
        The code retains each complete original utterance and its real speaker.

        Preserve every distinct main topic, explanation, proposal, constraint and
        contrast within the available utterance-word budget. Preserve different
        speakers' experience and qualifications separately. Include substantive
        questions with the answers or explanations needed to understand them.
        Include future intentions, requests and follow-up plans even when no deadline
        or formal agreement was given. Keep statements about completed activities
        separate from future plans. Select neighboring utterances when a short answer
        or pronoun needs its question or antecedent.

        Remove filler and genuinely repeated information. Do not stop after one
        representative passage: check later topic changes and distinct details before
        finishing. Prioritize broad substantive coverage over repeated supporting
        examples when the budget is tight. Never fill the array with irrelevant speech
        merely to reach a count; the number selected is not a coverage guarantee.
        Do not supply quotations, paraphrases, names, owners, dates or new words.
        At most 24 IDs, in source order. Return [] only if there is no substantive speech.
        """

    /// Appended to a map part when the transcript's own clock cannot be trusted: the map
    /// step is the only pass that reads speech in order, so it is the only one that can
    /// be told the order may be wrong. The notes page carries the same fact to the person
    /// through `NotesCoverageDisclosure`; this line is for the model, and it never
    /// reaches an intact meeting's prompt.
    static let mapUncertainChronologyLine =
        "Some parts of this conversation may be missing, and the segments may not be in the "
        + "order they happened. Order your bullets by the timestamps shown in the transcript. "
        + "Report only what each segment actually says, and do not infer events, decisions or "
        + "commitments that no segment states."

    static func mapUser(
        meeting: Meeting,
        part: Int,
        of total: Int,
        transcript: String,
        wordLimit: Int? = nil,
        sourceIndices: Bool = false,
        uncertainChronology: Bool = false
    ) -> String {
        var prompt = """
        \(context(for: meeting))

        Part \(part) of \(total) of the transcript:
        \(transcript)
        """
        if uncertainChronology {
            prompt += "\n\n\(mapUncertainChronologyLine)"
        }
        if let wordLimit {
            prompt += sourceIndices
                ? "\n\nThe retained original utterances should total under about \(wordLimit) words. Use this allowance for the distinct substantive content throughout the part; it is an upper budget, not a reason to keep only an opening example."
                : "\n\nKeep this list under about \(wordLimit) words."
        }
        return prompt
    }

    /// The reduce step is the single-pass prompt again, fed facts instead of speech — so
    /// there is one description of what notes look like, not two that can drift apart.
    static let reduceSystem = notesSystem

    static func reduceUser(
        meeting: Meeting,
        facts: String,
        brief: MeetingNotesBrief = .empty,
        sourceIndices: Bool = false
    ) -> String {
        var sections = [context(for: meeting)]
        if let block = block(brief) { sections.append(block) }
        let introduction = sourceIndices
            ? "These are original quoted utterances selected from the meeting, in order. They are source evidence, not verified decisions or commitments. Write notes from them without changing who said what or whether something already happened."
            : "These are the facts extracted from the meeting, in order. Write the notes from them."
        sections.append("\(introduction)\n\n\(facts)")
        return sections.joined(separator: "\n\n")
    }

    // MARK: - Collapse (M-05)

    /// The collapse step shortens fact lists so they fit the reduce window. Like the map
    /// step it never sees the brief: its job is "shorten what was said", and context
    /// facts in this prompt would come back as claims someone made.
    static let collapseSystem = """
        You shorten a list of facts from a meeting so it takes less space.

        Rules:
        - Output a flat list of `-` bullets and nothing else.
        - Keep every decision, commitment, owner, date, number, name and unanswered question.
        - Keep the speaker label at the start of each bullet.
        - Merge bullets that say the same thing. Remove repetition and small talk only.
        - Keep the order. Never add anything that is not in the list.
        """

    static let collapseSelectionSystem = """
        Select original source utterances that preserve the distinct substantive
        information throughout this input. Return only a JSON array of integer source IDs.
        Select only IDs actually shown here. The code retains the complete utterance,
        real speaker, qualifications, negation and tense without rewriting.
        Remove genuine repetition and filler first. Preserve different topics,
        contrasting views and experience, explanations, constraints, decisions,
        substantive questions and their necessary answers, and future follow-up
        intentions with their qualifications. Keep needed adjacent context together.
        Do not reduce the entire input to one representative example when it contains
        other distinct substantive points. At most 24 IDs, in source order; do not add
        irrelevant speech to fill a quota. Return [] only if no substantive speech.
        Do not supply quotations, paraphrases, names, owners, dates or any new words.
        """

    static func collapseUser(meeting: Meeting, facts: String) -> String {
        """
        \(context(for: meeting))

        Shorten these facts:

        \(facts)
        """
    }

    /// The honest last line when even the collapse pass could not fit: nothing is ever
    /// dropped without saying so on the page.
    static func truncatedLine(dropped: Int, of total: Int) -> String {
        "_Part of this meeting could not be included in these notes "
            + "(\(dropped) of \(total) parts left out)._"
    }

    // MARK: - Shared header

    /// The invite, as far as it is known. Titles and attendee names are what let the model
    /// resolve "Ana said" against a transcript that only knows "Others".
    private static func context(for meeting: Meeting) -> String {
        var lines = ["Meeting: \(meeting.title)"]
        lines.append("Date: \(meeting.start.formatted(date: .abbreviated, time: .shortened))")
        if !meeting.attendees.isEmpty {
            lines.append("Invited: \(meeting.attendees.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}
