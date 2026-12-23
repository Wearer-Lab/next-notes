import CryptoKit
import Foundation

extension WorkspaceToolRunner {
    /// How much of a tool's answer is fed back to the model, in characters. A Drive listing
    /// or a long thread would otherwise eat the context the transcript needs.
    ///
    /// P1-10: the cap is the reader's, not a constant. Inside a planned turn the planner
    /// binds `ToolResultBudget.$readerContextTokens`, so a 262,144-token reader is allowed
    /// twelve thousand characters and a 4,096-token one seven hundred; outside one — the
    /// meeting agent, a scheduled routine, any caller with no bound reader — this is the
    /// historical 2,000, which is what those callers measured against.
    static func maxResultCharacters(toolID: String) -> Int {
        // 2,000 is the no-reader fallback: the meeting agent and a scheduled routine
        // answer on a model whose window this function cannot know, and 2,000 is what they
        // have measured against.
        guard let reader = ToolResultBudget.readerContextTokens else { return 2_000 }
        return ToolResultBudget.characterCap(readerContextTokens: reader, toolID: toolID)
    }

    static func run(
        _ proposal: AgentProposal,
        cli: any WorkspaceCLIRunning = GoogleWorkspaceCLI.shared
    ) async throws -> WorkspaceToolResult {
        // P1-10: the reader of the plan in flight. The planner binds it around
        // `AgentToolExecutor.run`, so every answer this runner shapes below is capped for
        // the model that will read it. Rebinding it to whatever is already in scope is a
        // no-op inside a planned turn and leaves `nil` — today's 2,000 — everywhere else.
        try await ToolResultBudget.$readerContextTokens.withValue(
            ToolResultBudget.readerContextTokens
        ) {
            try await runBounded(proposal, cli: cli)
        }
    }

    static func runBounded(
        _ proposal: AgentProposal,
        cli: any WorkspaceCLIRunning
    ) async throws -> WorkspaceToolResult {
        guard let tool = proposal.definition else {
            throw AgentError.unknownTool(proposal.tool)
        }
        for parameter in tool.parameters where parameter.isRequired {
            let value = proposal.arguments[parameter.name]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !value.isEmpty else {
                throw AgentError.missingArgument(name: parameter.name, tool: tool.name)
            }
        }

        let arguments = proposal.arguments
        // PL-09: with "this Mac" as the Google source, mail and calendar are answered by the
        // Mac's own Mail and Calendar; the same tool ids, the same shapes, no `gws`.
        if let mac = await GoogleSource.macWorkspace(forTool: tool.name, cli: cli) {
            return try await runOnMac(tool: tool.name, arguments: arguments, mac: mac, accountTag: proposal.accountTag)
        }
        switch tool.name {
        case "search_email": return try await searchEmail(arguments, cli: cli)
        case "read_email": return try await readEmail(arguments, cli: cli)
        case "get_agenda": return try await agenda(arguments, cli: cli)
        case "find_drive_files": return try await findDriveFiles(arguments, cli: cli)
        case "read_doc": return try await readDoc(arguments, cli: cli)
        case "create_doc": return try await createDoc(arguments, cli: cli)
        case "append_doc": return try await appendDoc(arguments, cli: cli)
        case "upload_to_drive": return try await uploadToDrive(arguments, cli: cli)
        case "create_event":
            return try await createEvent(arguments, cli: cli, proposalID: proposal.id)
        case "draft_email": return try await sendEmail(arguments, cli: cli, asDraft: true)
        case "send_email": return try await sendEmail(arguments, cli: cli, asDraft: false)
        case "reply_email": return try await replyEmail(arguments, cli: cli)
        default: throw AgentError.unknownTool(tool.name)
        }
    }
}
