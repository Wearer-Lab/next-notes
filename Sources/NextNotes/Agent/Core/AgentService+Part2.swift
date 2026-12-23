import Foundation
import Observation

/// Event-driven live meeting intelligence: debounce context deltas, raise cards, and
/// refuse execute unless the microphone authorised it.
enum MeetingLiveAgent {
    /// 800 ms sits in the 500–1500 ms window: long enough to collapse a burst of
    /// segments, short enough that an ask still lands before the next sentence.
    static let debounceMilliseconds = 800

    static func canAuthorizeExecute(source: AudioSource) -> Bool {
        MeetingIntentDetector.mayAuthorizeExecute(source: source)
    }

    static func canAuthorizeExecute(_ candidate: MeetingCandidateAction) -> Bool {
        MeetingIntentDetector.mayAuthorizeExecute(candidate)
    }

    static func fingerprint(_ context: MeetingContext) -> String {
        let candidates = context.candidateActions.map {
            "\($0.id)|\($0.action)|\($0.object ?? "")"
        }.joined(separator: ";")
        let actions = context.actionItems.map(\.text).joined(separator: "\u{1e}")
        let mentions = context.documentsMentioned.map(\.text).joined(separator: "\u{1e}")
        return "\(context.meetingID.uuidString)|\(candidates)|\(actions)|\(mentions)"
    }

    static func islandProposal(for candidate: MeetingCandidateAction, meetingID: UUID) -> IslandProposal {
        let authorized = canAuthorizeExecute(candidate)
        return IslandProposal(
            id: candidate.id,
            title: title(for: candidate),
            detail: detail(for: candidate),
            meetingID: meetingID,
            needsReview: !authorized,
            canExecute: authorized,
            isCandidate: true
        )
    }

    static func unannouncedCards(
        from context: MeetingContext,
        announced: Set<String>
    ) -> [IslandProposal] {
        context.candidateActions
            .filter { !announced.contains($0.id) }
            .map { islandProposal(for: $0, meetingID: context.meetingID) }
    }

    static func title(for candidate: MeetingCandidateAction) -> String {
        let object = candidate.object ?? "that"
        let verb = candidate.action.prefix(1).uppercased() + candidate.action.dropFirst()
        if let recipient = candidate.recipient, !recipient.isEmpty {
            return "\(verb) \(object) to \(recipient)?"
        }
        return "\(verb) \(object)?"
    }

    /// The card's one line. It quotes the words that caused it wherever there are any:
    /// "You said this." on its own is a claim the user cannot check, and it was printed
    /// identically over calls the model had assembled out of a whole transcript.
    static func detail(for candidate: MeetingCandidateAction) -> String {
        let quote = candidate.evidence?.trimmingCharacters(in: .whitespacesAndNewlines)
        let said = (quote?.isEmpty == false) ? " \u{201c}\(quote!)\u{201d}" : ""
        if candidate.source == .system {
            let who = candidate.speaker ?? "Someone"
            return "\(who) said\(said.isEmpty ? " this in the meeting" : said). "
                + "Open it to fill in the details \u{2014} their words alone cannot run anything."
        }
        return said.isEmpty
            ? "Open it to check what would happen before anything runs."
            : "You said\(said). Open it to check the details before anything runs."
    }

    /// Prints one last `MEETING_LIVE_OK` / `MEETING_LIVE_FAILED` line, and runs the bus
    /// bridge probe (`MEETING_BUS_OK` / `FAILED`) so finals → context stay covered without
    /// a separate NextNotesApp flag. Does not start a recording, does not touch `RunLog`,
    /// and does not call `gws`.
    @MainActor
    @discardableResult
    static func runSelfTest() -> Bool {
        var failures = MeetingContextExtractor.selfTestFailures()
        // Bus → context is its own OK/FAILED line; fold the bool into this verdict so a
        // green MEETING_LIVE cannot hide a broken ingestFinal path.
        if !MeetingContextBusBridge.runSelfTest() {
            failures.append("meeting bus bridge")
        }
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        check(
            "debounce left the 500–1500 ms window",
            debounceMilliseconds >= 500 && debounceMilliseconds <= 1_500
        )

        let system = TranscriptSegment(
            start: 0, end: 2,
            text: "Can you send the deck",
            source: .system,
            speaker: "Sarah"
        )
        check("a .system segment authorised execute", !canAuthorizeExecute(source: system.source))
        check("a .system segment authorised execute", !MeetingIntentDetector.mayAuthorizeExecute(system))

        let systemCandidate = MeetingCandidateAction(
            action: "send", object: "deck", source: .system,
            evidence: "Can you send the deck"
        )
        check("a system candidate authorised execute", !canAuthorizeExecute(systemCandidate))

        let meetingID = UUID()
        let systemCard = islandProposal(for: systemCandidate, meetingID: meetingID)
        check("a system card offered Approve-to-execute", !systemCard.canExecute)
        check("a system card skipped Prepare", systemCard.leadAction == .prepare)
        check("a system card was not marked as a candidate", systemCard.isCandidate)

        let micCandidate = MeetingCandidateAction(
            action: "send", object: "deck", source: .mic,
            evidence: "Can you send the deck"
        )
        check("mic speech was refused authority", canAuthorizeExecute(micCandidate))
        let micCard = islandProposal(for: micCandidate, meetingID: meetingID)
        check("a mic card hid Approve", micCard.canExecute && micCard.leadAction == .approve)

        var context = MeetingContext.empty(meetingID: meetingID, title: "Standup", participants: ["Sam"])
        context = MeetingContextExtractor.apply(
            [TranscriptSegment(start: 0, end: 2, text: "We should write this up in a doc later.", source: .mic)],
            to: context
        )
        check(
            "a discussion produced a live card",
            unannouncedCards(from: context, announced: []).isEmpty
        )

        context = MeetingContextReconciler.apply(
            .init(proposedCandidates: [systemCandidate]),
            to: context, recentSegments: [system]
        )
        let cards = unannouncedCards(from: context, announced: [])
        check("a send-the-deck ask produced no card", !cards.isEmpty)
        check("the deck card could execute", cards.allSatisfy { !$0.canExecute })

        failures.append(contentsOf: reconcileCadenceFailures(meetingID: meetingID))
        failures.append(contentsOf: reconcileWindowFailures(meetingID: meetingID))
        failures.append(contentsOf: reconcileConsentFailures())
        failures.append(contentsOf: reconcileTaggingFailures(meetingID: meetingID))

        writeLine(failures)
        return failures.isEmpty
    }

    /// M-14: a pass runs on **speech time**, not on a count of finals.
    ///
    /// Driven through the same `Cadence` the store asks, over two minutes of two-second
    /// finals — the shape M-01 made common, at one final every two seconds. A minute of
    /// talking is what a pass is worth; eight finals arrive every ten to twenty seconds and
    /// used to ask the model several times a minute.
    static func reconcileCadenceFailures(meetingID: UUID) -> [String] {
        var failures: [String] = []
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var cadence = MeetingContextReconciler.Cadence()
        var passes = 0
        for step in 0..<60 {
            let now = start.addingTimeInterval(Double(step) * 2)
            cadence.noteIngest(speechSeconds: 2)
            if cadence.isDue(now: now) {
                passes += 1
                cadence.notePass(at: now)
            }
        }
        if passes > 3 {
            failures.append(
                "two minutes of two-second finals scheduled \(passes) pass(es), expected 3 or fewer"
            )
        }
        // And the other half of the rule: a fast talker is not summarised every ten seconds.
        var rapid = MeetingContextReconciler.Cadence()
        var rapidPasses = 0
        for step in 0..<120 {
            let now = start.addingTimeInterval(Double(step))
            rapid.noteIngest(speechSeconds: 1)
            if rapid.isDue(now: now) {
                rapidPasses += 1
                rapid.notePass(at: now)
            }
        }
        if rapidPasses > 3 {
            failures.append(
                "two minutes of continuous speech scheduled \(rapidPasses) pass(es), expected 3 or fewer"
            )
        }
        // The measured numbers, printed whether or not they are in range: this is a budget,
        // and the next person to touch the cadence should see the cost rather than infer it.
        emit(
            "MEETING_LIVE_CADENCE: \(passes) pass(es) over 2 min of 2 s finals · "
                + "\(rapidPasses) over 2 min of continuous speech · reads the last "
                + "\(Int(MeetingContextReconciler.windowMinutes)) min · "
                + "automatic: OpenRouter off, on-device on"
        )
        return failures
    }

    /// M-14: a pass reads the last three **minutes**, not the last thirty-two finals.
    ///
    /// A count of finals is a length proxy: at two seconds a final it is about a minute, at
    /// one second it is half as long again, and it is never the thing the reader meant.
    static func reconcileWindowFailures(meetingID: UUID) -> [String] {
        var failures: [String] = []
        let now: TimeInterval = 390
        let twoAndAHalfMinutesAgo = TranscriptSegment(
            start: now - 150, end: now - 148,
            text: "Priya will send the revised budget to Finance.",
            source: .mic
        )
        let fourMinutesAgo = TranscriptSegment(
            start: now - 240, end: now - 238,
            text: "Parking lot for next quarter's roadmap.",
            source: .system
        )
        let prompt = MeetingContextReconciler.ModelCompleter.prompt(
            context: .empty(meetingID: meetingID, title: "Standup", participants: ["Sam"]),
            now: now,
            segments: [fourMinutesAgo, twoAndAHalfMinutesAgo]
        )
        if !prompt.contains("revised budget") {
            failures.append("a pass could not see speech from two and a half minutes ago")
        }
        if prompt.contains("Parking lot") {
            failures.append("a pass read speech from four minutes ago")
        }
        return failures
    }

    /// M-14: the pass has its own switch, and *automatic* means on-device only.
    ///
    /// Live meeting text is not something to send to a cloud model every minute behind
    /// nobody's back, so with nothing stored an online model leaves it off. An explicit
    /// answer is the person's own decision either way.
    static func reconcileConsentFailures() -> [String] {
        var failures: [String] = []
        if MeetingContextReconciler.isEnabled(stored: nil, choice: .cloud) {
            failures.append("automatic mode ran a live pass on an OpenRouter model")
        }
        if !MeetingContextReconciler.isEnabled(stored: nil, choice: .builtIn) {
            failures.append("automatic mode left the pass off on the model on this Mac")
        }
        if MeetingContextReconciler.isEnabled(stored: false, choice: .builtIn) {
            failures.append("the pass ran with the switch off")
        }
        if !MeetingContextReconciler.isEnabled(stored: true, choice: .cloud) {
            failures.append("turning the pass on explicitly did not consent to the cloud model")
        }
        return failures
    }

    /// M-14: model-written text is never the microphone's own words.
    ///
    /// `.mic` is the source that can authorise execution, so a topic the model invented
    /// carried the same authority as a sentence the person actually said. The least-authority
    /// source and an `inferred` confidence cost nothing and remove the claim.
    static func reconcileTaggingFailures(meetingID: UUID) -> [String] {
        var failures: [String] = []
        let parsed = MeetingContextReconciler.ModelCompleter.parse(
            "{\"topics\":[\"Parking lot\"],\"unresolved\":[\"Who signs off?\"]}",
            existing: .empty(meetingID: meetingID, title: "Standup", participants: []),
            segments: []
        )
        let items = (parsed?.topics ?? []) + (parsed?.unresolvedItems ?? [])
        if items.isEmpty {
            failures.append("a model topic and an open question were both dropped")
            return failures
        }
        if items.contains(where: { $0.source == .mic }) {
            failures.append("a model-written topic claimed the microphone as its source")
        }
        if items.contains(where: { $0.confidence != "inferred" }) {
            failures.append("a model-written topic claimed a confidence it did not measure")
        }
        if items.contains(where: { $0.isAuthoritative }) {
            failures.append("a model-written item could authorise execution")
        }
        return failures
    }

    static func writeLine(_ failures: [String]) {
        for failure in failures {
            emit("  MEETING_LIVE_WRONG: \(failure)")
        }
        emit(failures.isEmpty
             ? "MEETING_LIVE_OK: cadence, cards and the authority split hold"
             : "MEETING_LIVE_FAILED: \(failures.count) rule(s) wrong")
    }

    static func emit(_ line: String) {
        let text = "\(line)\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        Log.app.info("selftest · \(line, privacy: .public)")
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
