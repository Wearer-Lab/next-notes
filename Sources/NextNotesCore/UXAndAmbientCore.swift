import Foundation

// MARK: - U1.2 & U1.4: Seven-Beat Turn Experience & Zero-Homework Onboarding (K.I.S.S. / S.A.M.E. / O.N.E.S.)

public enum TurnBeat: String, Codable, CaseIterable, Equatable, Sendable {
    case received
    case working
    case approvalNeeded
    case waitingForInput
    case answering
    case durableFinish
    case interrupted

    /// Plain-English user-facing label (zero developer jargon, S.A.M.E.).
    public var displayLabel: String {
        switch self {
        case .received: return "Heard you"
        case .working: return "Working"
        case .approvalNeeded: return "Needs your OK"
        case .waitingForInput: return "Quick question"
        case .answering: return "Replying"
        case .durableFinish: return "Done"
        case .interrupted: return "Paused"
        }
    }

    /// VoiceOver accessibility announcement for `UX-10`.
    public var accessibilityLabel: String {
        switch self {
        case .received: return "Next Notes heard your request"
        case .working: return "Next Notes is working on your request"
        case .approvalNeeded: return "Approval needed before continuing"
        case .waitingForInput: return "Next Notes has a quick question"
        case .answering: return "Next Notes is replying"
        case .durableFinish: return "Request finished and saved"
        case .interrupted: return "Request paused and can be resumed"
        }
    }

    public var isTerminal: Bool {
        self == .durableFinish || self == .interrupted
    }
}

public struct OnboardingDefaultBundle: Equatable, Sendable {
    public let asrEnglishID: String
    public let asrMultilingualID: String
    public let ttsDefaultID: String
    public let ttsFallbackID: String
    public let localLLMID: String
    public let estimatedDownloadMB: Int
    public let requiresAccount: Bool
    public let requiresAPIKey: Bool

    /// Benchmark-locked zero-homework defaults (ADR 01 + Roadmap 05 U1.4).
    public static let benchmarkRecommended = OnboardingDefaultBundle(
        asrEnglishID: "phonon-2-coreml",
        asrMultilingualID: "voz-coreml",
        ttsDefaultID: "phonon31m",
        ttsFallbackID: "pocket-tts-int8",
        localLLMID: "minicpm5-2b-q4_k_m",
        estimatedDownloadMB: 1_850,
        requiresAccount: false,
        requiresAPIKey: false
    )
}

// MARK: - U2.1: Mic-Only Spoken Approval Policy on PermissionGate Cards

public enum ApprovalAudioSource: String, Codable, Equatable, Sendable {
    case microphone
    case systemAudio
    case meetingAudio
    case unknown
}

public enum SpokenApprovalDecision: Equatable, Sendable {
    case approve
    case deny
    case ignore(reason: String)
}

/// Evaluates short spoken responses on `PermissionGate` approval cards.
/// Strictly enforces `ActionAuthority`: system or meeting audio can NEVER approve or deny.
public enum SpokenApprovalPolicy {
    private static let approvePhrases: Set<String> = [
        "yes", "yeah", "yep", "allow", "approve", "approved", "ok", "okay",
        "go ahead", "do it", "confirm", "sure", "send it", "run it",
    ]
    private static let denyPhrases: Set<String> = [
        "no", "nope", "nah", "cancel", "deny", "denied", "stop", "don't",
        "do not", "abort", "never mind", "nevermind", "reject",
    ]

    public static func evaluate(
        transcript: String,
        audioSource: ApprovalAudioSource,
        cardIsVisible: Bool
    ) -> SpokenApprovalDecision {
        guard cardIsVisible else {
            return .ignore(reason: "Approval card is not visible")
        }
        guard audioSource == .microphone else {
            return .ignore(reason: "Non-microphone audio source '\(audioSource.rawValue)' cannot authorize actions")
        }
        let normalized = transcript
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !normalized.isEmpty else {
            return .ignore(reason: "Empty transcript")
        }
        if denyPhrases.contains(normalized) {
            return .deny
        }
        if approvePhrases.contains(normalized) {
            return .approve
        }
        return .ignore(reason: "Unrecognized phrase '\(normalized)'")
    }
}

// MARK: - U2.3: Opt-In Ambient Island Tiles (Focus Timer & Pre-Meeting Mirror)

public struct FocusTimerState: Equatable, Sendable {
    public let isRunning: Bool
    public let remainingSeconds: Int
    public let holdNonUrgentReminders: Bool

    public init(isRunning: Bool, remainingSeconds: Int, holdNonUrgentReminders: Bool = true) {
        self.isRunning = isRunning
        self.remainingSeconds = max(0, remainingSeconds)
        self.holdNonUrgentReminders = holdNonUrgentReminders
    }

    public func shouldSuppressNotification(isUrgent: Bool) -> Bool {
        isRunning && holdNonUrgentReminders && !isUrgent
    }
}

public enum PreMeetingMirrorPolicy {
    /// Triggers the 15-second Pre-Meeting Camera Mirror 60–120 seconds before a video call.
    public static func shouldShowMirror(
        secondsUntilVideoMeeting: TimeInterval,
        isMirrorOptInEnabled: Bool,
        alreadyDismissedForMeeting: Bool
    ) -> Bool {
        guard isMirrorOptInEnabled, !alreadyDismissedForMeeting else { return false }
        return secondsUntilVideoMeeting >= 0 && secondsUntilVideoMeeting <= 120
    }

    public static let defaultAutoDismissSeconds: TimeInterval = 15
}

// MARK: - U3.1: Claude Code Hook Config Merger (`#nextnote` tagged)

public enum ClaudeCodeHookConfigMerger {
    public static let hookTag = "#nextnote"

    /// Safely merges `#nextnote`-tagged async hooks into a Claude Code `settings.json`
    /// dictionary without disturbing any existing user hooks or unrelated settings.
    public static func mergeHooks(
        into existingJSON: [String: Any],
        socketPath: String,
        bearerTokenPath: String
    ) -> [String: Any] {
        var root = existingJSON
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        let hookCommand = "NEXTNOTES_SOCK=\"\(socketPath)\" NEXTNOTES_TOKEN_FILE=\"\(bearerTokenPath)\" "
            + "sh -c 'cat | nc -U \"$NEXTNOTES_SOCK\" >/dev/null 2>&1 &' \(hookTag)"

        let events = ["PreToolUse", "PostToolUse", "Notification", "Stop"]
        for event in events {
            var entries = (hooks[event] as? [[String: Any]]) ?? []
            // Remove any prior #nextnote entry so merging is idempotent
            entries.removeAll { entry in
                containsNextNoteTag(entry)
            }
            entries.append([
                "matcher": "*",
                "hooks": [
                    [
                        "type": "command",
                        "command": hookCommand,
                        "async": true,
                    ]
                ],
            ])
            hooks[event] = entries
        }
        root["hooks"] = hooks
        return root
    }

    /// Cleanly removes only `#nextnote`-tagged hooks while leaving every other hook intact.
    public static func removeHooks(from existingJSON: [String: Any]) -> [String: Any] {
        var root = existingJSON
        guard var hooks = root["hooks"] as? [String: Any] else { return root }
        for (event, value) in hooks {
            guard var entries = value as? [[String: Any]] else { continue }
            entries.removeAll { containsNextNoteTag($0) }
            if entries.isEmpty {
                hooks.removeValue(forKey: event)
            } else {
                hooks[event] = entries
            }
        }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        return root
    }

    private static func containsNextNoteTag(_ entry: [String: Any]) -> Bool {
        if let cmd = entry["command"] as? String, cmd.contains(hookTag) {
            return true
        }
        if let nested = entry["hooks"] as? [[String: Any]] {
            return nested.contains { ($0["command"] as? String)?.contains(hookTag) == true }
        }
        return false
    }
}

// MARK: - U3.2 & U3.3: Ambient Coding-Agent Watcher, Secret Redaction & ACP Escalation

public enum HookSecretRedactor {
    private static let patterns: [(String, String)] = [
        (#"(?i)(sk-[a-z0-9_-]{16,})"#, "[REDACTED_KEY]"),
        (#"(?i)(gh[pousr]_[a-z0-9]{20,})"#, "[REDACTED_GH_TOKEN]"),
        (#"(?i)(bearer\s+[a-z0-9._\-]{16,})"#, "Bearer [REDACTED]"),
        (#"(?i)((?:api[_-]?key|token|secret|password)\s*[=:]\s*['\"]?)([^\s'\",;]{8,})"#, "$1[REDACTED]"),
        (#"(?i)(AKIA[0-9A-Z]{16})"#, "[REDACTED_AWS_KEY]"),
    ]

    public static func redact(_ text: String) -> String {
        var result = text
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
            }
        }
        return result
    }
}

public enum AmbientAgentKind: String, Codable, CaseIterable, Equatable, Sendable {
    case claudeCode = "claude"
    case codex = "codex"
    case cursorAgent = "cursor-agent"
    case openCode = "opencode"
    case copilot = "copilot"

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .cursorAgent: return "Cursor Agent"
        case .openCode: return "OpenCode"
        case .copilot: return "Copilot"
        }
    }

    public static func classify(executablePath: String) -> AmbientAgentKind? {
        let base = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
        switch base {
        case "claude", "claude-code": return .claudeCode
        case "codex": return .codex
        case "cursor-agent": return .cursorAgent
        case "opencode": return .openCode
        case "copilot", "github-copilot": return .copilot
        default: return nil
        }
    }
}

public struct AmbientAgentSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: AmbientAgentKind
    public let pid: Int32?
    public let repoPath: String?
    public let originatingBundleID: String?
    public let latestSummary: String
    public let updatedAt: TimeInterval

    public init(
        id: String,
        kind: AmbientAgentKind,
        pid: Int32? = nil,
        repoPath: String? = nil,
        originatingBundleID: String? = nil,
        latestSummary: String,
        updatedAt: TimeInterval
    ) {
        self.id = id
        self.kind = kind
        self.pid = pid
        self.repoPath = repoPath
        self.originatingBundleID = originatingBundleID
        self.latestSummary = HookSecretRedactor.redact(latestSummary)
        self.updatedAt = updatedAt
    }

    /// Builds a clean, secret-redacted handoff prompt for "Continue in Next Notes (ACP)" (U3.3).
    public func acpEscalationPrompt(userFollowUp: String? = nil) -> String {
        var parts: [String] = ["Continue work from \(kind.displayName)."]
        if let repoPath, !repoPath.isEmpty {
            parts.append("Repository: \(repoPath)")
        }
        if !latestSummary.isEmpty {
            parts.append("Recent context: \(HookSecretRedactor.redact(latestSummary))")
        }
        if let followUp = userFollowUp?.trimmingCharacters(in: .whitespacesAndNewlines), !followUp.isEmpty {
            parts.append("Next step: \(followUp)")
        }
        return parts.joined(separator: "\n")
    }
}
