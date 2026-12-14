import Foundation

/// Normalizes explicit empty markers at the notes and extraction boundaries.
enum MeetingActionSemantics {
    private static let emptyOwners: Set<String> = [
        "", "null", "none", "n/a", "unknown", "unassigned", "not assigned",
        "no owner", "no one", "nobody", "tbd", "-", "—", "–",
    ]
    private static let emptyDeadlines: Set<String> = [
        "", "null", "none", "n/a", "unknown", "no deadline", "no due date", "tbd", "-",
    ]
    private static let emptyActions: Set<String> = [
        "", "none", "null", "n/a", "nothing to do", "nothing actionable",
        "not actionable", "the notes were cut short before this section",
    ]
    private static let noActionPattern =
        #"^no (?:(?:specific|clear|explicit) )?(?:action(?: items?)?|actions|tasks?|follow[- ]?ups?|commitments?)(?:(?: was| were| is| are)? (?:needed|required|necessary|identified|noted|discussed|specified|assigned))?(?: (?:in|for) this meeting)?$"#

    static func isNoActionPlaceholder(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bullet = ["- ", "* ", "+ ", "• "].contains { line.hasPrefix($0) }
        let content = bullet ? String(line.dropFirst(2)) : line
        if isEmptyAction(content) { return true }

        // A dash in a real task cannot turn its last words into a placeholder.
        guard content.hasPrefix("**"), let closing = content.dropFirst(2).range(of: "**") else {
            return false
        }
        let tail = content[closing.upperBound...].trimmingCharacters(in: .whitespaces)
        guard let separator = tail.first, "—–-:".contains(separator) else { return false }
        return isEmptyAction(String(tail.dropFirst()))
    }

    static func normalizedOwner(_ owner: String?) -> String? {
        guard let value = owner?.trimmingCharacters(in: .whitespacesAndNewlines),
              !emptyOwners.contains(marker(value)) else { return nil }
        return value
    }

    static func cleanDueSentinel(_ due: String?) -> String? {
        guard let value = due?.trimmingCharacters(in: .whitespacesAndNewlines),
              !emptyDeadlines.contains(marker(value)) else { return nil }
        return value
    }

    private static func isEmptyAction(_ value: String) -> Bool {
        let text = marker(value)
        return emptyActions.contains(text) || text.range(of: noActionPattern, options: .regularExpression) != nil
    }

    private static func marker(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "*_\"'“”‘’.!")))
            .lowercased()
    }
}
