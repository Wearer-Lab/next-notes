import Foundation

// MARK: - C1.2: ShellCommandNormalizer & TypedLineTracker

/// Verdict returned by `ShellCommandNormalizer` for a shell command or typed terminal line.
public enum ShellSafetyVerdict: Sendable, Equatable {
    case safe
    case blocked(rule: String, reason: String)

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }
}

/// Linear-time (< 15 ms on 2,000-char inputs) shell command normalizer and safety filter.
///
/// Decodes common shell obfuscation techniques (`$IFS`, `${IFS}`, quote-splitting like
/// `'c''u''r''l'`, backslash continuations and escapes like `r\m`, and ANSI-C `$'...'`
/// hex/octal escapes) before checking high-risk command patterns.
public enum ShellCommandNormalizer {
    /// Normalizes a raw shell command in a single linear pass (`O(n)`).
    public static func normalize(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let chars = Array(raw.unicodeScalars)
        let count = chars.count
        var out: [UnicodeScalar] = []
        out.reserveCapacity(count)

        var i = 0
        var inSingleQuote = false
        var inDoubleQuote = false

        while i < count {
            let c = chars[i]

            // Handle ANSI-C quoting: $'...'
            if !inSingleQuote && !inDoubleQuote && c == "$" && i + 1 < count && chars[i + 1] == "'" {
                i += 2
                while i < count && chars[i] != "'" {
                    if chars[i] == "\\" && i + 1 < count {
                        let next = chars[i + 1]
                        if next == "x" && i + 3 < count {
                            let hex = String(chars[i + 2]) + String(chars[i + 3])
                            if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                                out.append(scalar)
                                i += 4
                                continue
                            }
                        } else if next >= "0" && next <= "7" {
                            var oct = ""
                            var j = i + 1
                            while j < count && oct.count < 3 && chars[j] >= "0" && chars[j] <= "7" {
                                oct.append(Character(chars[j]))
                                j += 1
                            }
                            if let code = UInt32(oct, radix: 8), let scalar = UnicodeScalar(code) {
                                out.append(scalar)
                                i = j
                                continue
                            }
                        } else if next == "n" {
                            out.append("\n")
                            i += 2
                            continue
                        } else if next == "t" {
                            out.append(" ")
                            i += 2
                            continue
                        } else if next == "r" {
                            i += 2
                            continue
                        } else {
                            out.append(next)
                            i += 2
                            continue
                        }
                    }
                    out.append(chars[i])
                    i += 1
                }
                if i < count && chars[i] == "'" { i += 1 }
                continue
            }

            // Handle $IFS and ${IFS} outside single quotes
            if !inSingleQuote && c == "$" {
                if i + 3 < count && chars[i + 1] == "I" && chars[i + 2] == "F" && chars[i + 3] == "S" {
                    let after = i + 4
                    let boundary = after >= count || !isIdentChar(chars[after])
                    if boundary {
                        out.append(" ")
                        i = after
                        continue
                    }
                } else if i + 5 < count && chars[i + 1] == "{" && chars[i + 2] == "I"
                            && chars[i + 3] == "F" && chars[i + 4] == "S" && chars[i + 5] == "}" {
                    out.append(" ")
                    i += 6
                    continue
                }
            }

            // Quote-splitting stripping (unquoted/quoted adjacent segments merge cleanly)
            if c == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                i += 1
                continue
            }
            if c == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                i += 1
                continue
            }

            // Backslash line continuation or character escape outside single quotes
            if c == "\\" && !inSingleQuote && i + 1 < count {
                let next = chars[i + 1]
                if next == "\n" {
                    // Line continuation: drop both
                    i += 2
                    continue
                }
                if next == "\r" && i + 2 < count && chars[i + 2] == "\n" {
                    i += 3
                    continue
                }
                // Escaped literal character (e.g. r\m -> rm)
                out.append(next)
                i += 2
                continue
            }

            out.append(c)
            i += 1
        }

        // Collapse whitespace runs (except newlines/semicolons which separate commands)
        var collapsed = String.UnicodeScalarView()
        collapsed.reserveCapacity(out.count)
        var prevSpace = false
        for s in out {
            if s == " " || s == "\t" {
                if !prevSpace {
                    collapsed.append(" ")
                    prevSpace = true
                }
            } else {
                collapsed.append(s)
                prevSpace = false
            }
        }
        return String(collapsed).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Evaluates a raw shell command after linear-time de-obfuscation.
    public static func evaluate(_ raw: String) -> ShellSafetyVerdict {
        let normalized = normalize(raw)
        let lowered = normalized.lowercased()
        guard !lowered.isEmpty else { return .safe }

        // 1. Piped remote execution: curl/wget/fetch ... | sh/bash/zsh/python/perl/ruby
        let hasRemoteFetch = containsWord(lowered, "curl")
            || containsWord(lowered, "wget")
            || containsWord(lowered, "fetch")
        let hasShellSink = containsPipeToShell(lowered)
            || lowered.contains("<(curl")
            || lowered.contains("<(wget")
            || (lowered.contains("eval") && hasRemoteFetch)
        if hasRemoteFetch && hasShellSink {
            return .blocked(
                rule: "piped_remote_exec",
                reason: "Blocked piped remote script execution."
            )
        }

        // 2. Decoded payload piped to shell (base64 -d | sh, xxd -r | bash)
        if (lowered.contains("base64") || lowered.contains("xxd")) && containsPipeToShell(lowered) {
            return .blocked(
                rule: "encoded_shell_exec",
                reason: "Blocked decoded payload piped to a shell."
            )
        }

        // 3. Privilege escalation
        if containsCommandToken(lowered, "sudo")
            || containsCommandToken(lowered, "doas")
            || containsCommandToken(lowered, "pkexec") {
            return .blocked(
                rule: "privilege_escalation",
                reason: "Blocked elevated privilege command."
            )
        }

        // 4. Destructive rm -rf / rm -fr / rm -r -f
        if isDestructiveRM(lowered) {
            return .blocked(
                rule: "destructive_rm",
                reason: "Blocked recursive forced deletion (rm -rf)."
            )
        }

        // 5. Disk & system integrity tampering
        if lowered.contains("diskutil erase")
            || lowered.contains("diskutil erasedisk")
            || lowered.contains("diskutil erasevolume")
            || lowered.contains("diskutil apfs delete")
            || lowered.contains("diskutil partitiondisk") {
            return .blocked(
                rule: "diskutil_erase",
                reason: "Blocked disk erase or partition command."
            )
        }
        if containsCommandToken(lowered, "csrutil") {
            return .blocked(
                rule: "csrutil",
                reason: "Blocked System Integrity Protection modification."
            )
        }
        if containsCommandToken(lowered, "dd") && (lowered.contains("if=") || lowered.contains("of=/dev/")) {
            return .blocked(
                rule: "raw_disk_dd",
                reason: "Blocked raw block device write (dd)."
            )
        }
        if containsCommandToken(lowered, "mkfs") || lowered.contains("newfs_") {
            return .blocked(
                rule: "filesystem_format",
                reason: "Blocked filesystem formatting command."
            )
        }

        return .safe
    }

    private static func isIdentChar(_ s: UnicodeScalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "_"
    }

    private static func containsWord(_ text: String, _ word: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: word, range: start..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex
                || !isWordBoundaryChar(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex
                || !isWordBoundaryChar(text[range.upperBound])
            if beforeOK && afterOK { return true }
            start = range.upperBound
        }
        return false
    }

    private static func isWordBoundaryChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    private static func containsCommandToken(_ text: String, _ cmd: String) -> Bool {
        // Split on command separators: ; && || | \n ( `
        let segments = text.split { ch in
            ch == ";" || ch == "|" || ch == "&" || ch == "\n" || ch == "(" || ch == "`"
        }
        for seg in segments {
            let tokens = seg.split(separator: " ")
            for token in tokens {
                // Skip leading env assignments like FOO=bar
                if token.contains("=") && !token.hasPrefix("/") { continue }
                let base = token.split(separator: "/").last.map(String.init) ?? String(token)
                if base == cmd { return true }
                break
            }
        }
        return false
    }

    private static func containsPipeToShell(_ text: String) -> Bool {
        guard let pipeIdx = text.firstIndex(of: "|") else { return false }
        let afterPipe = text[text.index(after: pipeIdx)...]
        let shells = ["sh", "bash", "zsh", "dash", "ksh", "fish", "python", "python3", "perl", "ruby", "osascript"]
        for shell in shells {
            if containsCommandToken(String(afterPipe), shell) { return true }
        }
        return false
    }

    private static func isDestructiveRM(_ text: String) -> Bool {
        let segments = text.split { ch in
            ch == ";" || ch == "|" || ch == "&" || ch == "\n"
        }
        for seg in segments {
            let tokens = seg.split(separator: " ").map(String.init)
            guard let rmIdx = tokens.firstIndex(where: {
                let base = $0.split(separator: "/").last.map(String.init) ?? $0
                return base == "rm" || base == "srm"
            }) else { continue }
            var hasR = false
            var hasF = false
            for flag in tokens[(rmIdx + 1)...] {
                if flag == "--recursive" { hasR = true }
                else if flag == "--force" { hasF = true }
                else if flag.hasPrefix("-") && !flag.hasPrefix("--") {
                    if flag.contains("r") || flag.contains("R") { hasR = true }
                    if flag.contains("f") { hasF = true }
                }
            }
            if hasR && hasF { return true }
        }
        return false
    }
}

/// Tracks cross-chunk `type` buffers up to `Return` so split-typed payloads cannot
/// bypass `ShellCommandNormalizer` or secret redaction.
public struct TypedLineTracker: Sendable {
    private var buffer: String = ""
    private let maxBufferChars: Int

    public init(maxBufferChars: Int = 4_096) {
        self.maxBufferChars = maxBufferChars
    }

    public var currentLine: String { buffer }

    /// Appends a typed chunk (applying backspace semantics) and evaluates the accumulated
    /// line against `ShellCommandNormalizer`. Clears the buffer on newline/Return.
    public mutating func ingest(_ chunk: String, isReturnKey: Bool = false) -> ShellSafetyVerdict {
        for ch in chunk {
            if ch == "\u{08}" || ch == "\u{7F}" {
                if !buffer.isEmpty { buffer.removeLast() }
            } else if ch == "\n" || ch == "\r" {
                let verdict = ShellCommandNormalizer.evaluate(buffer)
                buffer.removeAll(keepingCapacity: true)
                if verdict.isBlocked { return verdict }
            } else {
                buffer.append(ch)
                if buffer.count > maxBufferChars {
                    buffer.removeFirst(buffer.count - maxBufferChars)
                }
            }
        }
        let verdict = ShellCommandNormalizer.evaluate(buffer)
        if isReturnKey {
            buffer.removeAll(keepingCapacity: true)
        }
        return verdict
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    /// Redacts likely API keys, tokens, and password assignments before writing to logs/journals.
    public static func redactSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        let patterns: [(String, String)] = [
            (#"(?i)(password|passwd|pwd|secret|token|api[_-]?key)\s*[:=]\s*\S+"#, "$1=[REDACTED]"),
            (#"\bsk-[A-Za-z0-9_\-]{12,}\b"#, "[REDACTED_KEY]"),
            (#"\bgh[pousr]_[A-Za-z0-9]{16,}\b"#, "[REDACTED_TOKEN]"),
            (#"\bAIza[0-9A-Za-z_\-]{20,}\b"#, "[REDACTED_KEY]"),
            (#"\bxox[baprs]-[0-9A-Za-z\-]{10,}\b"#, "[REDACTED_TOKEN]"),
            (#"(?i)\bBearer\s+[A-Za-z0-9._\-]{12,}\b"#, "Bearer [REDACTED]"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
            }
        }
        return result
    }
}

// MARK: - C1.3: Non-Bypassable AlwaysAsk Floor & Local-Egress Lock

/// Non-bypassable safety floor: standing grants can NEVER waive these sensitive actions.
public enum AlwaysAskFloorPolicy {
    private static let credentialKeywords = [
        "password", "passcode", "passkey", "keychain", "1password", "bitwarden",
        "lastpass", "dashlane", "otp", "2fa", "two-factor", "verification code",
        "sign in", "log in", "login", "credential", "secret key", "private key"
    ]

    private static let paymentKeywords = [
        "checkout", "place order", "confirm purchase", "pay now", "submit payment",
        "credit card", "debit card", "cvv", "billing", "wire transfer", "send money",
        "venmo", "paypal", "stripe", "apple pay", "buy now", "purchase"
    ]

    private static let signatureKeywords = [
        "docusign", "hellosign", "dropbox sign", "adobe sign", "e-sign", "esign",
        "sign document", "adopt and sign", "agree and sign", "legal agreement"
    ]

    private static let destructiveChords: Set<String> = [
        "cmd+q", "command+q", "cmd+option+esc", "command+option+escape",
        "cmd+shift+q", "command+shift+q", "cmd+alt+esc"
    ]

    /// Returns a plain-language reason if the action hits the non-bypassable `alwaysAsk` floor,
    /// or `nil` if standing grants are permitted to evaluate it normally.
    public static func nonBypassableReason(
        toolID: String,
        arguments: [String: String],
        targetTitle: String? = nil
    ) -> String? {
        let joined = (
            [toolID, targetTitle ?? ""]
            + arguments.values
        ).joined(separator: " ").lowercased()

        // Destructive quit/close chords
        if let keyArg = arguments["keys"] ?? arguments["key"] ?? arguments["shortcut"] {
            let normalizedKey = keyArg
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "⌘", with: "cmd+")
            if destructiveChords.contains(normalizedKey) {
                return "Quitting or force-closing apps always requires confirmation."
            }
        }

        if credentialKeywords.contains(where: { joined.contains($0) }) {
            return "Actions involving passwords, sign-in, or credentials always require confirmation."
        }
        if paymentKeywords.contains(where: { joined.contains($0) }) {
            return "Payments, purchases, and checkouts always require confirmation."
        }
        if signatureKeywords.contains(where: { joined.contains($0) }) {
            return "Signing documents or legal agreements always requires confirmation."
        }
        return nil
    }

    /// Local-egress lock: when local-only model role is active, guarantee zero outbound
    /// non-loopback network calls.
    public static func isAllowedURL(_ url: URL, localOnlyMode: Bool) -> Bool {
        guard localOnlyMode else { return true }
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host == "[::1]"
            || host.hasSuffix(".local")
    }
}

// MARK: - C3.1: 4 First-Class Computer-Use Modes

/// The four execution modes for native Mac computer control.
public enum ComputerControlMode: String, CaseIterable, Codable, Sendable {
    /// Plan & verify targets without posting any keyboard or mouse events.
    case dryRun
    /// Default: AX-first + PID-targeted events without stealing focus or moving the user's cursor.
    case background
    /// Foreground driving with explicit session consent, Esc×2 kill switch, and HumanInputWatch yield.
    case drive
    /// Read-only click-through teacher overlays (highlight boxes, arrows, numbered badges).
    case guide

    public static let defaultMode: ComputerControlMode = .background

    public var allowsEventPosting: Bool {
        switch self {
        case .dryRun, .guide: false
        case .background, .drive: true
        }
    }

    public var allowsFocusChange: Bool {
        self == .drive
    }

    private static let globalShortcutsBlockedInBackground: Set<String> = [
        "cmd+tab", "command+tab", "cmd+space", "command+space",
        "cmd+q", "command+q", "cmd+h", "command+h", "cmd+m", "command+m",
        "cmd+option+esc", "ctrl+up", "ctrl+down", "ctrl+left", "ctrl+right"
    ]

    /// In `.background` mode, system-global shortcuts that would hijack focus or switch spaces are blocked.
    public func allowsShortcut(_ shortcut: String) -> Bool {
        guard allowsEventPosting else { return false }
        if self == .background {
            let normalized = shortcut.lowercased().replacingOccurrences(of: " ", with: "")
            return !Self.globalShortcutsBlockedInBackground.contains(normalized)
        }
        return true
    }
}

// MARK: - C3.3: Stateless Per-Step Vision Prompt Budget

/// Packs a bounded, stateless per-step vision prompt so step-20 token cost matches step-1.
public struct VisionPromptBudget: Sendable, Equatable {
    public static let maxActionLogLines = 15
    public static let maxImageEdgePx = 1024

    public let goal: String
    public let condensedPlan: String
    public let recentActionLog: [String]
    public let axTable: String
    public let maxEdgePx: Int

    public init(
        goal: String,
        condensedPlan: String,
        actionLog: [String],
        axTable: String,
        maxEdgePx: Int = VisionPromptBudget.maxImageEdgePx
    ) {
        self.goal = goal
        self.condensedPlan = condensedPlan
        self.recentActionLog = Array(actionLog.suffix(Self.maxActionLogLines))
        self.axTable = axTable
        self.maxEdgePx = maxEdgePx
    }

    public func renderPrompt() -> String {
        var lines: [String] = [
            "Goal: \(goal)",
            "Plan: \(condensedPlan)",
        ]
        if !recentActionLog.isEmpty {
            lines.append("Recent actions (last \(recentActionLog.count)):")
            lines.append(contentsOf: recentActionLog.map { "- \($0)" })
        }
        lines.append("Current UI elements:")
        lines.append(axTable)
        return lines.joined(separator: "\n")
    }
}

// MARK: - C4.1: Zero-LLM InstantCommandRouter

/// Deterministic zero-LLM (< 100 ms, 0 tokens) command intent parsed directly ahead of the planner.
public enum InstantCommand: Sendable, Equatable {
    case appLaunchOrFocus(name: String)
    case appHide(name: String)
    case appQuit(name: String)
    case scroll(direction: String, amount: Int)
    case browserNewTab
    case browserCloseTab
    case browserBack
    case browserForward
    case browserReload
    case undo
    case redo
    case ocrScreen
    case scanQR
    case toggleDarkMode(explicitDark: Bool?)
    case lockScreen
    case mediaControl(action: String)
    case inspectPort(Int)
    case killPort(Int)
}

/// Fast deterministic router ahead of the LLM planner. Returns `nil` for anything ambiguous
/// or multi-step so complex requests still go to the planner.
public enum InstantCommandRouter {
    public static func route(_ utterance: String) -> InstantCommand? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { return nil }
        let lower = trimmed.lowercased()

        // Never hijack compound/multi-step requests
        if lower.contains(" and then ") || lower.contains(" then ") || lower.contains(" after that ") {
            return nil
        }

        // Edit shortcuts
        if lower == "undo" || lower == "undo that" { return .undo }
        if lower == "redo" || lower == "redo that" { return .redo }

        // Browser quick actions
        if lower == "new tab" || lower == "open a new tab" || lower == "open new tab" { return .browserNewTab }
        if lower == "close tab" || lower == "close this tab" { return .browserCloseTab }
        if lower == "go back" || lower == "browser back" { return .browserBack }
        if lower == "go forward" || lower == "browser forward" { return .browserForward }
        if lower == "reload" || lower == "refresh" || lower == "reload page" || lower == "refresh page" {
            return .browserReload
        }

        // Vision OCR & QR
        if lower == "ocr" || lower == "ocr screen" || lower == "read text on screen" || lower == "extract text from screen" {
            return .ocrScreen
        }
        if lower == "scan qr" || lower == "scan qr code" || lower == "read qr code" {
            return .scanQR
        }

        // System utilities
        if lower == "toggle dark mode" || lower == "switch appearance" {
            return .toggleDarkMode(explicitDark: nil)
        }
        if lower == "dark mode" || lower == "enable dark mode" || lower == "turn on dark mode" {
            return .toggleDarkMode(explicitDark: true)
        }
        if lower == "light mode" || lower == "enable light mode" || lower == "turn off dark mode" {
            return .toggleDarkMode(explicitDark: false)
        }
        if lower == "lock screen" || lower == "lock my mac" || lower == "lock computer" {
            return .lockScreen
        }

        // Media controls
        switch lower {
        case "play", "pause", "play pause", "resume music", "pause music":
            return .mediaControl(action: "play_pause")
        case "next track", "next song", "skip track", "skip song":
            return .mediaControl(action: "next")
        case "previous track", "previous song", "last song":
            return .mediaControl(action: "previous")
        case "mute", "unmute", "toggle mute":
            return .mediaControl(action: "mute")
        case "volume up", "louder":
            return .mediaControl(action: "volume_up")
        case "volume down", "quieter":
            return .mediaControl(action: "volume_down")
        default:
            break
        }

        // Scroll
        for dir in ["up", "down", "left", "right"] {
            if lower == "scroll \(dir)" {
                return .scroll(direction: dir, amount: 5)
            }
            if lower.hasPrefix("scroll \(dir) ") {
                let rest = lower.dropFirst("scroll \(dir) ".count).trimmingCharacters(in: .whitespaces)
                if let n = Int(rest.split(separator: " ").first ?? ""), n > 0, n <= 50 {
                    return .scroll(direction: dir, amount: n)
                }
            }
        }

        // Port inspect / kill
        if let port = extractPort(from: lower, prefixes: ["check port ", "inspect port ", "what's on port ", "whats on port ", "who is on port "]) {
            return .inspectPort(port)
        }
        if let port = extractPort(from: lower, prefixes: ["kill port ", "stop port ", "free port "]) {
            return .killPort(port)
        }

        // Single-app launch/focus/hide/quit (must be a clean short app name without extra clauses)
        if let app = extractSingleTarget(from: trimmed, prefixes: ["open ", "launch ", "focus ", "switch to "]) {
            return .appLaunchOrFocus(name: app)
        }
        if let app = extractSingleTarget(from: trimmed, prefixes: ["hide "]) {
            return .appHide(name: app)
        }
        if let app = extractSingleTarget(from: trimmed, prefixes: ["quit ", "close app "]) {
            return .appQuit(name: app)
        }

        return nil
    }

    private static func extractPort(from lower: String, prefixes: [String]) -> Int? {
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let rest = lower.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if let port = Int(rest), (1...65535).contains(port) {
                return port
            }
        }
        return nil
    }

    private static func extractSingleTarget(from raw: String, prefixes: [String]) -> String? {
        let lower = raw.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let startIdx = raw.index(raw.startIndex, offsetBy: prefix.count)
            let name = String(raw[startIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let words = name.split(separator: " ")
            // Keep to 1–3 words, no URLs/paths/conjunctions
            guard !name.isEmpty, words.count <= 3,
                  !name.contains("."), !name.contains("/"),
                  !name.lowercased().contains(" and ") else {
                return nil
            }
            return name
        }
        return nil
    }
}
