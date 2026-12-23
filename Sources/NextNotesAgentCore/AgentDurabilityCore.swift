import Foundation

// MARK: - G1.1: OpenRouter Prompt Caching (`cache_control: {"type": "ephemeral"}`)

public struct EphemeralCacheControl: Codable, Equatable, Sendable {
    public let type: String

    public init(type: String = "ephemeral") {
        self.type = type
    }

    public static let ephemeral = EphemeralCacheControl(type: "ephemeral")
}

public struct OpenRouterContentBlock: Codable, Equatable, Sendable {
    public let type: String
    public let text: String
    public let cache_control: EphemeralCacheControl?

    public init(text: String, ephemeralCache: Bool = false) {
        self.type = "text"
        self.text = text
        self.cache_control = ephemeralCache ? .ephemeral : nil
    }
}

public enum OpenRouterCacheControl {
    /// Minimum character length before adding a cache breakpoint (avoids tiny system prompts
    /// where cache write overhead exceeds savings).
    public static let minimumCacheableCharacters = 256

    /// Models/providers known to honor OpenRouter `cache_control: {"type": "ephemeral"}`
    /// breakpoints on system prompts and tool definitions.
    public static func supportsExplicitCacheControl(modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.hasPrefix("anthropic/")
            || lower.hasPrefix("google/")
            || lower.hasPrefix("openai/")
            || lower.contains("claude")
            || lower.contains("gemini")
    }

    /// Formats a static system prompt as an array of content blocks with an ephemeral cache
    /// breakpoint when eligible, or returns `nil` when plain string encoding should be kept.
    public static func systemContentBlocks(
        for text: String,
        modelID: String
    ) -> [OpenRouterContentBlock]? {
        guard text.count >= minimumCacheableCharacters,
              supportsExplicitCacheControl(modelID: modelID)
        else { return nil }
        return [OpenRouterContentBlock(text: text, ephemeralCache: true)]
    }

    /// Dictionary representation for `JSONSerialization`-based request builders (`chatBody`).
    public static func systemMessageObject(
        system: String,
        modelID: String
    ) -> [String: Any] {
        guard system.count >= minimumCacheableCharacters,
              supportsExplicitCacheControl(modelID: modelID)
        else {
            return ["role": "system", "content": system]
        }
        return [
            "role": "system",
            "content": [
                [
                    "type": "text",
                    "text": system,
                    "cache_control": ["type": "ephemeral"],
                ]
            ],
        ]
    }

    /// Stamps `cache_control: {"type": "ephemeral"}` onto the final tool envelope in an
    /// array of tool definitions so the entire tool schema prefix is cached across rounds.
    public static func stampToolsCacheBreakpoint(
        _ envelopes: [[String: Any]],
        modelID: String
    ) -> [[String: Any]] {
        guard !envelopes.isEmpty,
              supportsExplicitCacheControl(modelID: modelID)
        else { return envelopes }
        var updated = envelopes
        var last = updated[updated.count - 1]
        last["cache_control"] = ["type": "ephemeral"]
        updated[updated.count - 1] = last
        return updated
    }
}

// MARK: - G1.2: Append-Only Tool Transcript (KV / Prompt Cache Prefix Preserving)

public struct AppendOnlyToolMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case system
        case user
        case assistant
        case tool
    }

    public struct ToolCallRecord: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let argumentsJSON: String

        public init(id: String, name: String, argumentsJSON: String) {
            self.id = id
            self.name = name
            self.argumentsJSON = argumentsJSON
        }
    }

    public let role: Role
    public let content: String
    public let toolCalls: [ToolCallRecord]
    public let toolCallID: String?

    public init(
        role: Role,
        content: String,
        toolCalls: [ToolCallRecord] = [],
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }
}

/// Maintains an append-only message transcript (`system`, `user`, `assistant(tool_calls)`,
/// `tool(tool_call_id)`) so prior prefix bytes never mutate across tool-loop rounds.
public struct AppendOnlyToolTranscript: Equatable, Sendable {
    public private(set) var messages: [AppendOnlyToolMessage]

    public init(system: String, user: String) {
        self.messages = [
            AppendOnlyToolMessage(role: .system, content: system),
            AppendOnlyToolMessage(role: .user, content: user),
        ]
    }

    public mutating func appendAssistantToolCalls(
        text: String = "",
        calls: [AppendOnlyToolMessage.ToolCallRecord]
    ) {
        messages.append(
            AppendOnlyToolMessage(role: .assistant, content: text, toolCalls: calls)
        )
    }

    public mutating func appendToolResult(callID: String, output: String) {
        messages.append(
            AppendOnlyToolMessage(role: .tool, content: output, toolCallID: callID)
        )
    }

    /// Verifies that `older` is an exact byte-for-byte prefix of `self`, guaranteeing
    /// prompt/KV cache reuse across rounds.
    public func preservesPrefix(of older: AppendOnlyToolTranscript) -> Bool {
        guard older.messages.count <= messages.count else { return false }
        return Array(messages.prefix(older.messages.count)) == older.messages
    }
}

// MARK: - G1.3: Anti-Resend Guard for Side-Effecting `.send` Tools

public struct SendActionFingerprint: Hashable, Codable, Sendable {
    public let turnID: String
    public let toolID: String
    public let target: String
    public let payloadHash: String

    public init(turnID: String, toolID: String, target: String, payload: String) {
        self.turnID = turnID
        self.toolID = toolID.lowercased()
        self.target = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.payloadHash = Self.fnv1aHex(payload.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func fnv1aHex(_ string: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }
}

/// Prevents retries or verification rounds from double-sending messages, emails, or external
/// side effects within a turn or task unless the user explicitly grants a re-send.
public final class AntiResendGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Set<SendActionFingerprint> = []

    /// Tool IDs classified as external send/dispatch actions that must never be silently
    /// duplicated on retry.
    public static let sendToolIDs: Set<String> = [
        "send_email",
        "gmail.send",
        "mail.send",
        "imessage.send",
        "messages.send",
        "slack.send",
        "chat.send",
        "calendar.invite",
    ]

    public init() {}

    public static func isSendTool(_ toolID: String) -> Bool {
        let lower = toolID.lowercased()
        return sendToolIDs.contains(lower) || lower.hasSuffix(".send") || lower.hasPrefix("send_")
    }

    public enum Decision: Equatable, Sendable {
        case allow
        case blockedDuplicate(SendActionFingerprint)
    }

    public func check(
        turnID: String,
        toolID: String,
        arguments: [String: String],
        explicitResendApproved: Bool = false
    ) -> Decision {
        guard Self.isSendTool(toolID) else { return .allow }
        let target = arguments["to"] ?? arguments["recipient"] ?? arguments["channel"] ?? arguments["chat"] ?? ""
        let payload = (arguments["subject"] ?? "") + "\n" + (arguments["body"] ?? arguments["text"] ?? arguments["message"] ?? "")
        let fp = SendActionFingerprint(turnID: turnID, toolID: toolID, target: target, payload: payload)
        lock.lock()
        defer { lock.unlock() }
        if completed.contains(fp) && !explicitResendApproved {
            return .blockedDuplicate(fp)
        }
        return .allow
    }

    public func recordCompleted(
        turnID: String,
        toolID: String,
        arguments: [String: String]
    ) {
        guard Self.isSendTool(toolID) else { return }
        let target = arguments["to"] ?? arguments["recipient"] ?? arguments["channel"] ?? arguments["chat"] ?? ""
        let payload = (arguments["subject"] ?? "") + "\n" + (arguments["body"] ?? arguments["text"] ?? arguments["message"] ?? "")
        let fp = SendActionFingerprint(turnID: turnID, toolID: toolID, target: target, payload: payload)
        lock.lock()
        completed.insert(fp)
        lock.unlock()
    }

    public func reset(turnID: String) {
        lock.lock()
        completed = completed.filter { $0.turnID != turnID }
        lock.unlock()
    }
}

// MARK: - G1.4: Small-Model Compatibility Policy (Opt-In 4B Heuristics)

public struct SmallModelCompatibilityPolicy: Equatable, Sendable {
    public let enableLegacy4BRegexHeuristics: Bool
    public let enforceStrictGBNFGrammar: Bool

    public init(enableLegacy4BRegexHeuristics: Bool, enforceStrictGBNFGrammar: Bool) {
        self.enableLegacy4BRegexHeuristics = enableLegacy4BRegexHeuristics
        self.enforceStrictGBNFGrammar = enforceStrictGBNFGrammar
    }

    /// Frontier cloud models and structured-tool models use strict schema decoding and do not
    /// need brittle 4B regex rewrites. Legacy 4B local models opt in explicitly.
    public static func forModel(
        modelID: String,
        supportsStructuredTools: Bool,
        isLocalGGUF: Bool
    ) -> SmallModelCompatibilityPolicy {
        let lower = modelID.lowercased()
        let isTinyLegacyModel = isLocalGGUF
            && (lower.contains("4b") || lower.contains("3b") || lower.contains("2b") || lower.contains("1.5b"))
        return SmallModelCompatibilityPolicy(
            enableLegacy4BRegexHeuristics: isTinyLegacyModel && !supportsStructuredTools,
            enforceStrictGBNFGrammar: isLocalGGUF
        )
    }
}

// MARK: - G2: Durable Conversations, Request Dedup, Checkpoints & Recovery (DS-00...DS-12)

public struct DurableConversationIdentity: Codable, Equatable, Hashable, Sendable {
    public let conversationID: String
    public let captureSessionID: String?
    public let requestID: String

    public init(conversationID: String, captureSessionID: String? = nil, requestID: String) {
        self.conversationID = conversationID
        self.captureSessionID = captureSessionID
        self.requestID = requestID
    }
}

public struct DurableTurnRecord: Codable, Equatable, Sendable {
    public let turnID: String
    public let conversationID: String
    public let requestID: String
    public let role: String
    public let content: String
    public let createdAt: TimeInterval
    public let isCompacted: Bool
    public let originalRetained: Bool

    public init(
        turnID: String,
        conversationID: String,
        requestID: String,
        role: String,
        content: String,
        createdAt: TimeInterval,
        isCompacted: Bool = false,
        originalRetained: Bool = true
    ) {
        self.turnID = turnID
        self.conversationID = conversationID
        self.requestID = requestID
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.isCompacted = isCompacted
        self.originalRetained = originalRetained
    }
}

public struct ExecutionCheckpointRecord: Codable, Equatable, Sendable {
    public let checkpointID: String
    public let conversationID: String
    public let taskID: String
    public let stepIndex: Int
    public let phase: String
    public let acpReceiptID: String?
    public let updatedAt: TimeInterval

    public init(
        checkpointID: String,
        conversationID: String,
        taskID: String,
        stepIndex: Int,
        phase: String,
        acpReceiptID: String? = nil,
        updatedAt: TimeInterval
    ) {
        self.checkpointID = checkpointID
        self.conversationID = conversationID
        self.taskID = taskID
        self.stepIndex = stepIndex
        self.phase = phase
        self.acpReceiptID = acpReceiptID
        self.updatedAt = updatedAt
    }
}

public struct PendingApprovalRecord: Codable, Equatable, Sendable {
    public let approvalID: String
    public let conversationID: String
    public let taskID: String
    public let toolID: String
    public let summary: String
    public let argumentsJSON: String
    public let createdAt: TimeInterval

    public init(
        approvalID: String,
        conversationID: String,
        taskID: String,
        toolID: String,
        summary: String,
        argumentsJSON: String,
        createdAt: TimeInterval
    ) {
        self.approvalID = approvalID
        self.conversationID = conversationID
        self.taskID = taskID
        self.toolID = toolID
        self.summary = summary
        self.argumentsJSON = argumentsJSON
        self.createdAt = createdAt
    }
}

/// Deduplicates retried user turns / webhook inputs by `requestID` and tracks deletion
/// tombstones so deleted conversations never resurrect on legacy JSON re-import (DS-05, DS-06).
public struct RequestDeduplicator: Sendable {
    private var seenRequestIDs: Set<String> = []
    private var deletedConversationTombstones: Set<String> = []

    public init(
        seenRequestIDs: Set<String> = [],
        deletedConversationTombstones: Set<String> = []
    ) {
        self.seenRequestIDs = seenRequestIDs
        self.deletedConversationTombstones = deletedConversationTombstones
    }

    public mutating func admitRequest(requestID: String, conversationID: String) -> Bool {
        guard !deletedConversationTombstones.contains(conversationID) else { return false }
        return seenRequestIDs.insert(requestID).inserted
    }

    public mutating func markDeleted(conversationID: String) {
        deletedConversationTombstones.insert(conversationID)
    }

    public func isDeleted(conversationID: String) -> Bool {
        deletedConversationTombstones.contains(conversationID)
    }
}

/// Whole-turn compaction that retains original turn rows while producing a bounded context
/// projection for the LLM (DS-09).
public enum WholeTurnCompactor {
    public struct CompactionResult: Equatable, Sendable {
        public let summaryBlock: String
        public let activeRecentTurns: [DurableTurnRecord]
        public let retainedOriginalCount: Int
    }

    public static func compact(
        turns: [DurableTurnRecord],
        keepRecentCount: Int = 6,
        maxSummaryCharacters: Int = 1_200
    ) -> CompactionResult {
        guard turns.count > keepRecentCount else {
            return CompactionResult(
                summaryBlock: "",
                activeRecentTurns: turns,
                retainedOriginalCount: turns.count
            )
        }
        let older = Array(turns.dropLast(keepRecentCount))
        let recent = Array(turns.suffix(keepRecentCount))
        var lines: [String] = []
        var total = 0
        for turn in older {
            let clipped = String(turn.content.prefix(140)).replacingOccurrences(of: "\n", with: " ")
            let line = "[\(turn.role)] \(clipped)"
            if total + line.count + 1 > maxSummaryCharacters { break }
            lines.append(line)
            total += line.count + 1
        }
        return CompactionResult(
            summaryBlock: lines.joined(separator: "\n"),
            activeRecentTurns: recent,
            retainedOriginalCount: turns.count
        )
    }
}

/// Individually qualified automatic recovery policy (DS-12): decides after a crash/restart
/// whether an interrupted task can auto-resume, must restore a pending approval card, or
/// must surface an honest interrupted state (never auto-replaying side effects).
public enum QualifiedRecoveryPolicy {
    public enum RecoveryDisposition: Equatable, Sendable {
        case autoResumeReadOnly(checkpoint: ExecutionCheckpointRecord)
        case restorePendingApproval(PendingApprovalRecord)
        case markInterruptedNeedsUserReview(reason: String)
    }

    public static func evaluate(
        lastToolID: String?,
        checkpoint: ExecutionCheckpointRecord?,
        pendingApproval: PendingApprovalRecord?
    ) -> RecoveryDisposition {
        if let pendingApproval {
            return .restorePendingApproval(pendingApproval)
        }
        if let toolID = lastToolID, AntiResendGuard.isSendTool(toolID) {
            return .markInterruptedNeedsUserReview(
                reason: "Interrupted near side-effecting tool '\(toolID)'; manual review required."
            )
        }
        if let checkpoint, checkpoint.acpReceiptID != nil || checkpoint.phase == "read" {
            return .autoResumeReadOnly(checkpoint: checkpoint)
        }
        return .markInterruptedNeedsUserReview(
            reason: "Interrupted without a verified read-only checkpoint or ACP receipt."
        )
    }
}

// MARK: - G3.2 & G3.3: Resident Decision Gate & Stale Calendar Selection Cleanup

public enum ResidentDecisionGatePolicy {
    /// Enforces in-process or single-resident routing (never per-proposal subprocess spawn).
    public static let maxPerProposalSubprocessSpawns = 0
    public static let targetDecisionLatencyMs = 90.0
}

public enum StaleCalendarSelectionCleaner {
    public struct CleanupOutcome: Equatable, Sendable {
        public let retainedCalendarIDs: [String]
        public let retiredCalendarIDs: [String]
    }

    /// Retires deleted or missing Google Calendar IDs cleanly instead of looping on 404/notFound
    /// errors every 5 minutes (Roadmap 04 G3.3).
    public static func reconcile(
        selectedIDs: [String],
        availableIDs: Set<String>
    ) -> CleanupOutcome {
        var retained: [String] = []
        var retired: [String] = []
        for id in selectedIDs {
            if availableIDs.contains(id) {
                retained.append(id)
            } else {
                retired.append(id)
            }
        }
        return CleanupOutcome(retainedCalendarIDs: retained, retiredCalendarIDs: retired)
    }
}
