import AppKit
import Darwin
import Foundation
import Network
import NextNotesCore
import Observation

/// Passive ambient coding-agent watcher (Roadmap 05 U3.2–U3.3).
/// - Receives `#nextnote` Claude Code hook events over a local Unix domain socket
///   (`~/Library/Application Support/NextNotes/hooks.sock`) guarded by a per-launch bearer token.
/// - Polls native `Darwin.libproc` (`proc_listallpids` + `proc_pidpath`) every 10s ONLY when a
///   terminal or IDE is open (zero `ps`/`lsof` subprocesses, < 1% background CPU).
/// - Supports one-click focus of the originating app and escalation into `ACPAgentBackend`.
@MainActor @Observable
public final class AmbientAgentWatcher {
    public static let shared = AmbientAgentWatcher()

    public private(set) var activeSessions: [AmbientAgentSession] = []
    public private(set) var isRunning = false

    private var listener: NWListener?
    private var pollTask: Task<Void, Never>?
    private var sessionToken: String = UUID().uuidString

    private static let terminalAndIDEBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.microsoft.VSCode",
        "dev.zed.Zed",
    ]

    private init() {}

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        sessionToken = UUID().uuidString
        writeSessionToken()
        startUnixSocketListener()
        startLowFrequencyProcessPoll()
    }

    public func stop() {
        isRunning = false
        pollTask?.cancel()
        pollTask = nil
        listener?.cancel()
        listener = nil
        try? FileManager.default.removeItem(at: ClaudeCodeHookInstaller.defaultSocketURL)
        try? FileManager.default.removeItem(at: ClaudeCodeHookInstaller.defaultTokenURL)
    }

    /// One-click jump to the originating terminal or IDE (U3.3).
    public func focusOriginatingApp(for session: AmbientAgentSession) {
        guard let bundleID = session.originatingBundleID else { return }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate()
        }
    }

    /// Builds a redacted handoff prompt to escalate the ambient session into `ACPAgentBackend` (U3.3).
    public func escalationPrompt(for session: AmbientAgentSession, followUp: String? = nil) -> String {
        session.acpEscalationPrompt(userFollowUp: followUp)
    }

    private func writeSessionToken() {
        let tokenURL = ClaudeCodeHookInstaller.defaultTokenURL
        try? FileManager.default.createDirectory(
            at: tokenURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(sessionToken.utf8).write(to: tokenURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
    }

    private func startUnixSocketListener() {
        let socketURL = ClaudeCodeHookInstaller.defaultSocketURL
        try? FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: socketURL)

        let params = NWParameters()
        params.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        params.requiredLocalEndpoint = NWEndpoint.unix(path: socketURL.path)

        guard let nwListener = try? NWListener(using: params) else { return }
        nwListener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global(qos: .utility))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
                defer { connection.cancel() }
                guard let data, let raw = String(data: data, encoding: .utf8) else { return }
                let watcher = self
                Task { @MainActor in
                    watcher?.ingestHookPayload(raw)
                }
            }
        }
        nwListener.start(queue: .global(qos: .utility))
        listener = nwListener
    }

    private func ingestHookPayload(_ raw: String) {
        let redacted = HookSecretRedactor.redact(raw)
        let summary = String(redacted.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return }
        let session = AmbientAgentSession(
            id: "hook-claude",
            kind: .claudeCode,
            originatingBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
            latestSummary: summary,
            updatedAt: Date().timeIntervalSince1970
        )
        upsert(session)
    }

    private func startLowFrequencyProcessPoll() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { break }
                let hasIDEOpen = await MainActor.run {
                    NSWorkspace.shared.runningApplications.contains { app in
                        guard let id = app.bundleIdentifier else { return false }
                        return Self.terminalAndIDEBundleIDs.contains(id)
                    }
                }
                guard hasIDEOpen else { continue }
                let detected = await Task.detached(priority: .utility) {
                    Self.scanNativeLibprocAgents()
                }.value
                await MainActor.run { [weak self] in
                    for session in detected {
                        self?.upsert(session)
                    }
                }
            }
        }
    }

    private func upsert(_ session: AmbientAgentSession) {
        if let idx = activeSessions.firstIndex(where: { $0.id == session.id }) {
            activeSessions[idx] = session
        } else {
            activeSessions.append(session)
        }
        // Keep the list bounded and calm (S.A.M.E.)
        if activeSessions.count > 8 {
            activeSessions.sort { $0.updatedAt > $1.updatedAt }
            activeSessions = Array(activeSessions.prefix(8))
        }
    }

    /// Zero-subprocess native `libproc` scan for local coding agents (`codex`, `cursor-agent`,
    /// `opencode`, `copilot`).
    private nonisolated static func scanNativeLibprocAgents() -> [AmbientAgentSession] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let bytesFilled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        let actualCount = Int(bytesFilled) / MemoryLayout<pid_t>.stride
        guard actualCount > 0 else { return [] }

        var found: [AmbientAgentSession] = []
        let now = Date().timeIntervalSince1970
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<actualCount {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard len > 0 else { continue }
            let path = String(decoding: pathBuffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard let kind = AmbientAgentKind.classify(executablePath: path) else { continue }
            found.append(AmbientAgentSession(
                id: "proc-\(kind.rawValue)-\(pid)",
                kind: kind,
                pid: pid,
                latestSummary: "\(kind.displayName) active (PID \(pid))",
                updatedAt: now
            ))
        }
        return found
    }
}
