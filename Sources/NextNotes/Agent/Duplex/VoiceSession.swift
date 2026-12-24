import Foundation

/// Authoritative voice session reducer and sole owner of live voice state
/// and Island voice projection (Roadmap 02 V2.1 — promoted out of shadow mode).
@MainActor final class VoiceSession {
    enum Mode { case active }
    let mode = Mode.active
    static let shared = VoiceSession()
    private(set) var state = VoiceSessionState()
    var nowForTesting: VoiceSessionInstant?
    private(set) var divergences: [String] = []
    private(set) var divergenceCount = 0
    private(set) var recentCommands: [VoiceCommand] = []
    private(set) var eventCount = 0
    private(set) var outputPresenceComparisonCount = 0
    private(set) var comparisonCounts: [String: Int] = [:]
    private(set) var unavailableCounts: [String: Int] = [:]
    private let reference = ContinuousClock.now
    private var observers: [UUID: AsyncStream<VoiceEvent>.Continuation] = [:]
    private var comparison: Task<Void, Never>?
    private var comparisonEvent = ""
    private var recorder: FileHandle?
    private var reservedTurn: TurnID?
    private var bareBarrierFloor = false
    private var islandProjectionForTesting = false
    private weak var publishedIsland: IslandState?

    /// Preparation only. Normal product publication stays legacy until the
    /// complete P3-09 sole-writer contracts qualify; no default promotion.
    func admitIslandProjectionForTesting() -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive,
              ["--selftest-voice-playback-projection", "--selftest-voice-playback-resume-receipt",
               "--selftest-apple-resume-owner"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? ""),
              !islandProjectionForTesting, !AgentCaptureController.shared.isSessionActive,
              !AgentSpeechSynthesizer.shared.isSpeaking,
              !VoiceConversationCoordinator.shared.hasActiveWork,
              PermissionGate.shared.pending == nil, state.phase == .closed else { return false }
        islandProjectionForTesting = true
        return true
    }
    func finishIslandProjectionForTesting() -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive,
              ["--selftest-voice-playback-projection", "--selftest-voice-playback-resume-receipt",
               "--selftest-apple-resume-owner"].contains(AppRuntimeEnvironment.requestedSelfTestFlag ?? ""),
              !AgentCaptureController.shared.isSessionActive,
              publishedIsland?.voiceProjection == nil else { return false }
        islandProjectionForTesting = false
        return true
    }

    struct LegacyProjection {
        var effectsHeld: Bool
        var turnPending: TurnID?
        var output: VoiceSessionState.Output?
        var floor: Bool?
    }

    private init() {
        guard AppRuntimeEnvironment.isSelfTestActive, let index = CommandLine.arguments.firstIndex(of: "--record-voice-trace"),
              CommandLine.arguments.indices.contains(index + 1) else { return }
        let url = URL(fileURLWithPath: CommandLine.arguments[index + 1]).standardizedFileURL.resolvingSymlinksInPath()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.resolvingSymlinksInPath()
        if let support, url.path == support.path || url.path.hasPrefix(support.path + "/") {
            print("VOICE_SESSION_TRACE_REFUSED: trace path is inside Application Support")
            SelfTest.failed = true
            return
        }
        do {
            if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: nil) }
            recorder = try FileHandle(forWritingTo: url)
            try recorder?.truncate(atOffset: 0)
        } catch { print("VOICE_SESSION_TRACE_FAILED: \(error.localizedDescription)"); SelfTest.failed = true }
    }
    func beginTurnIfNeeded() -> TurnID {
        if case .userProvisional(let turn) = state.floor { return turn }
        if let turn = reservedTurn, state.lastCommittedTurn == nil || turn > state.lastCommittedTurn! { return turn }
        let turn = VoiceIDMint.shared.nextTurn()
        reservedTurn = turn
        return turn
    }
    func currentTurn() -> TurnID? {
        if case .userProvisional(let turn) = state.floor { return turn }
        return state.response?.turn ?? state.turnPending
    }
    func send(_ event: VoiceEvent) { apply(event) }
    func interrupt(_ value: Interruption) { apply(.interruption(value)) }
    func events() -> AsyncStream<VoiceEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            observers[id] = continuation
            continuation.onTermination = { _ in Task { @MainActor in VoiceSession.shared.observers.removeValue(forKey: id) } }
        }
    }
    /// A bare coordinator fixture raises a real barrier without an acoustic
    /// producer. Its floor reference is explicitly unavailable, not fabricated.
    func noteBareBarrierActivity() { bareBarrierFloor = true }
    func noteFloorProducer() { bareBarrierFloor = false }
    private func apply(_ event: VoiceEvent) {
        let now = nowForTesting ?? .init(milliseconds: reference.duration(to: .now).wholeMilliseconds)
        let (next, commands) = VoiceSessionReducer.reduce(state, event, at: now)
        state = next
        eventCount += 1
        recentCommands += commands
        if recentCommands.count > 200 { recentCommands.removeFirst(recentCommands.count - 200) }
        if case .sessionClosed = event { reservedTurn = nil; bareBarrierFloor = false }
        if case .inputWithdrawn = event { reservedTurn = nil; bareBarrierFloor = false }
        for observer in observers.values { observer.yield(event) }
#if DEBUG || NEXTNOTES_SELFTEST
        if let recorder {
            do {
                var data = try JSONEncoder().encode(VoiceSessionReducerSelfTest.RecordedFrame(at: now.milliseconds, event: event))
                data.append(10)
                try recorder.write(contentsOf: data)
            } catch { print("VOICE_SESSION_TRACE_FAILED: \(error.localizedDescription)"); SelfTest.failed = true }
        }
#endif
        // Only presentation adopts the existing reducer command. Audio, effect,
        // timer and response commands remain diagnostics; their owners are unchanged.
        if IslandOwnership.isEnabled || islandProjectionForTesting { for command in commands {
            if case .publishIsland(let projection) = command, let sessionID = state.sessionID {
                let capture = AgentCaptureController.shared
                if projection == .none {
                    // A pure reducer replay must never construct the live Island.
                    // A reopened capture keeps its own presentation during old close.
                    guard !capture.isSessionActive, let island = publishedIsland else { continue }
                    IslandWriteScope.$isVoiceSession.withValue(true) {
                        island.applyVoiceProjection(projection, sessionID: sessionID, transcript: "", level: 0)
                        island.applyTaskIndicator(nil)
                    }
                    publishedIsland = nil
                } else {
                    guard capture.isSessionActive, capture.sessionID == sessionID else { continue }
                    let island = IslandState.shared
                    publishedIsland = island
                    IslandWriteScope.$isVoiceSession.withValue(true) {
                        island.applyVoiceProjection(projection, sessionID: sessionID,
                            transcript: capture.transcript, level: capture.level)
                        if projection == .thinking { ActivationController.shared.markWorking() }
                        else if projection == .listening || projection == .speaking { ActivationController.shared.markListening() }
                    }
                    publishTaskIndicator()
                }
            }
        } }
        if IslandOwnership.isEnabled {
            switch event {
            case .task, .approvalPending, .approvalResolved: publishTaskIndicator()
            default: break
            }
        }
        producerDidSettle(after: event)
    }
    /// Capture remains the input producer. Only the Session writes its live feed.
    func listeningFeed(transcript: String, level: Float, force: Bool = false) {
        guard IslandOwnership.sessionOwnsIsland else {
            IslandState.shared.showAgentListening(transcript: transcript, level: level); return
        }
        guard state.phase == .open, let session = state.sessionID,
              AgentCaptureController.shared.sessionID == session,
              let island = publishedIsland else { return }
        guard force || state.island == .listening || state.island == .speaking else { return }
        IslandWriteScope.$isVoiceSession.withValue(true) {
            // A speaking card carries no imagined transcript or microphone meter.
            island.applyVoiceProjection(state.island, sessionID: session,
                transcript: state.island == .speaking ? "" : transcript,
                level: state.island == .speaking ? 0 : level)
        }
    }
    func publishTaskIndicator() {
        guard IslandOwnership.sessionOwnsIsland, let session = state.sessionID,
              AgentCaptureController.shared.sessionID == session,
              let island = publishedIsland else { return }
        let indicator = VoiceConversationCoordinator.shared.taskBridge.islandIndicator(sessionID: session)
        IslandWriteScope.$isVoiceSession.withValue(true) { island.applyTaskIndicator(indicator) }
    }

    /// Retained as a lightweight hook for callers after shadow-mode retirement.
    /// VoiceSession is now the sole authoritative voice state owner.
    func producerDidSettle(after event: VoiceEvent? = nil) {
        if let event { comparisonEvent = String(describing: event).split(separator: "(").first.map(String.init) ?? "event" }
    }
    func resetDiagnosticsForTesting() {
        guard AppRuntimeEnvironment.isSelfTestActive else { return }
        divergences.removeAll(); divergenceCount = 0; comparisonCounts.removeAll(); unavailableCounts.removeAll(); eventCount = 0; outputPresenceComparisonCount = 0
    }
    func printDiagnostics() {
        print("VOICE_SESSION_ACTIVE: events=\(eventCount) divergences=\(divergenceCount)")
    }
}
