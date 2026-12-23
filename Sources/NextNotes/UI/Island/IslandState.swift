import Foundation
import Observation

/// One thing an agent has offered to do, reduced to what the island can show.
///
/// Deliberately not Phase 7's `AgentProposal`: the island shows a title, a sentence and two
/// buttons, and coupling it to a tool catalogue that doesn't exist yet would mean the
/// island couldn't be finished until the agent was. Phase 7 maps its proposals onto this.
struct IslandProposal: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let meetingID: UUID?
    /// Whether this card may only send the user to the meeting. Set for anything that would
    /// speak in their name: two lines under the notch cannot show the message that would go
    /// out, and a button that approves what it doesn't show is not a permission model.
    var needsReview = false
    /// Approve-to-execute. System-audio candidates are never true; the microphone is the
    /// only source that can authorise a run, and even then the executor still asks
    /// `PermissionBroker` for destructive work.
    var canExecute = true
    /// A live meeting candidate, not a Workspace tool proposal.
    var isCandidate = false
    /// How many things the user has to answer before this could run at all. The island is
    /// two lines under a notch, so it says the number and sends them somewhere they can
    /// type — it does not try to be a form. Zero is the ordinary case.
    var needsCount = 0

    /// The collapsed line. "2 things needed" is the whole point of the count: a card that
    /// only says "Send an email to Marie" hides that it has no address.
    var needsSummary: String? {
        guard needsCount > 0 else { return nil }
        return needsCount == 1 ? "1 thing needed" : "\(needsCount) things needed"
    }

    /// Which button the island leads with. System-audio candidates are Prepare; a send
    /// that needs the full message is Review; everything else that may run is Approve.
    var leadAction: LeadAction {
        // Nothing with an unanswered field can be approved from here, whatever else it is:
        // the answer has to be typed, and this card cannot take typing.
        if needsCount > 0 { return .review }
        if canExecute && !needsReview { return .approve }
        if isCandidate { return .prepare }
        return .review
    }

    enum LeadAction: Equatable, Sendable {
        case approve
        case prepare
        case review
    }
}
