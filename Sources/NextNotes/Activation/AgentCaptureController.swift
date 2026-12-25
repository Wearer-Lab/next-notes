import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation
import NextNotesCore

final class TurnAudioSequence: @unchecked Sendable {
    let lock = NSLock()
    var value = 0
    var frames: Int64 = 0
    func next(frames count: Int) -> (Int, Int64) {
        lock.lock()
        defer { lock.unlock() }
        value &+= 1
        frames += Int64(count)
        return (value, frames)
    }
    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The sink can deliver 10 ms hardware buffers while a cold EOU model takes
/// seconds to prepare. Bound queued *audio time*, not the number of callbacks.
final class TurnAudioBacklog: @unchecked Sendable {
    typealias Entry = (AudioChunk, Date, Int, Int64, VoiceInputProducerProbe.Input?, Bool)
    struct Reset: Sendable {
        let through: Int64
        let epoch: Int
        let eou: LocalVoiceTurnDetector.Callback
        let partial: LocalVoiceTurnDetector.Callback
        var replaySequence: Int? = nil
        var replaysTail = false
    }
    let lock = NSLock()
    let maxFrames = 96_000 // six seconds of canonical 16 kHz mono
    var entries: [Entry] = []
    var frames = 0
    var latestSampleEnd: Int64 = 0
    var replayedThrough: Int64 = 0
    var closed = false
    var pendingReset: Reset?
    let events: AsyncStream<Void>
    let signal: AsyncStream<Void>.Continuation

    init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        signal = pair.continuation
    }

    func enqueue(_ entry: Entry) -> Int {
        lock.lock()
        guard !closed, entry.3 > replayedThrough else { lock.unlock(); return 0 }
        entries.append(entry)
        latestSampleEnd = max(latestSampleEnd, entry.3)
        frames += Int(entry.0.buffer.frameLength)
        var dropped = 0
        while frames > maxFrames && !entries.isEmpty {
            frames -= Int(entries.removeFirst().0.buffer.frameLength)
            dropped += 1
        }
        lock.unlock()
        signal.yield(())
        return dropped
    }

    func take() -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard !entries.isEmpty else { return nil }
        let entry = entries.removeFirst()
        frames -= Int(entry.0.buffer.frameLength)
        return entry
    }
    func capturedEnd() -> Int64 {
        lock.lock(); defer { lock.unlock() }; return latestSampleEnd
    }
    func coveredByReplay(_ entry: Entry) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !entry.5 && entry.3 <= replayedThrough
    }
    func requestReset(_ reset: Reset) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        pendingReset = reset
        lock.unlock()
        signal.yield(())
    }
    func takeReset() -> Reset? {
        lock.lock(); defer { lock.unlock() }
        let reset = pendingReset
        pendingReset = nil
        return reset
    }
    /// Only the serial drain returns its one already-popped successor chunk.
    /// Reuse this same bounded queue when a retiring native pass crossed a reset.
    @discardableResult
    func returnToFront(_ entry: Entry) -> Int {
        lock.lock()
        guard !closed, entry.3 > replayedThrough else { lock.unlock(); return 0 }
        entries.insert(entry, at: 0)
        frames += Int(entry.0.buffer.frameLength)
        var dropped = 0
        while frames > maxFrames && !entries.isEmpty {
            frames -= Int(entries.removeFirst().0.buffer.frameLength)
            dropped += 1
        }
        lock.unlock()
        signal.yield(())
        return dropped
    }
    /// The ring owns all PCM through replayEnd. Replace overlapping queue
    /// entries once; a late capture callback cannot enqueue that PCM twice.
    func installReset(_ reset: Reset, successor: Entry?, replayEnd: Int64, sequence: Int) -> Int {
        lock.lock()
        guard !closed else { lock.unlock(); return 0 }
        entries.removeAll { $0.3 <= replayEnd }
        if let successor { entries.insert(successor, at: 0) }
        frames = entries.reduce(0) { $0 + Int($1.0.buffer.frameLength) }
        var dropped = 0
        while frames > maxFrames && !entries.isEmpty {
            frames -= Int(entries.removeFirst().0.buffer.frameLength)
            dropped += 1
        }
        latestSampleEnd = max(latestSampleEnd, replayEnd)
        replayedThrough = max(replayedThrough, replayEnd)
        var reset = reset
        reset.replaySequence = sequence
        reset.replaysTail = successor != nil
        pendingReset = reset
        lock.unlock()
        signal.yield(())
        return dropped
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func queuedFrames() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func finish() {
        lock.lock()
        closed = true
        entries.removeAll()
        pendingReset = nil
        frames = 0
        lock.unlock()
        signal.finish()
    }
}


/// Bounded input state within Capture's session. Capture closes admission and
/// joins the retained load/probe handles; this has no audio stream or backlog.
final class CaptureVoiceActivityInput: @unchecked Sendable {
    struct Probe: Sendable {
        let captureID: UUID
        let outputGeneration: UInt64?
        let probability: Float
        let echoOK: Bool
        let at: UInt64
        var sampleEnd: Int64? = nil
    }
    struct Snapshot: Sendable {
        let ready: Bool
        let prepared: Bool
        let artifact: String?
        let failure: String?
        let nativeProbes: Int
    }
    let lock = NSLock()
    var captureID: UUID?
    var pendingCaptureID: UUID?
    let callback: @Sendable (Probe) async -> Void
    var active = true
    var closed = false
    var manager: VadManager?
    var frameModel: SileroFrameModel?
    var artifact: String?
    var failure: String?
    var nativeProbes = 0
    var samples: [Float] = []
    var newSamples = 0
    var nearEvidence: (generation: UInt64, at: UInt64)?
    var windowGeneration: UInt64?
    var busy = false
    var loadTask: Task<Void, Never>?
    var probeTask: Task<Void, Never>?

    init(captureID: UUID?, retiring: Task<Void, Never>?,
         cachedOnly: Bool = false, cachedModel: URL? = nil, skipModelForTesting: Bool = false,
         callback: @escaping @Sendable (Probe) async -> Void) {
        self.captureID = captureID
        self.callback = callback
        active = captureID != nil
        if AppRuntimeEnvironment.isSelfTestActive && skipModelForTesting { return }
        let offline = AppRuntimeEnvironment.isSelfTestActive
        loadTask = Task.detached(priority: .utility) { [self] in
            await retiring?.value
            do {
                try Task.checkCancellation()
                if cachedOnly {
                    let quiet = await ComputeScheduler.shared.occupancy().busy.isEmpty
                    guard quiet, ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork,
                          ProcessInfo.processInfo.thermalState == .nominal else {
                        finishLoad(nil, artifact: nil, failure: "Optional VAD preparation was not admitted.")
                        return
                    }
                }
                let config = VadConfig(defaultThreshold: 0.5,
                    computeUnits: .cpuAndNeuralEngine)
                let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                    in: .userDomainMask)[0].appendingPathComponent("FluidAudio/Models/silero-vad-coreml")
                let present = cachedModel ?? Self.cachedModelURL(offline: offline)
                // Prefer the pinned 32 ms recurrent export. The older SDK graph
                // remains a compatibility fallback, never a second VAD stream.
                if cachedModel == nil && VoiceTurnAssets.enabled {
                    do {
                        let fastURL = try await VoiceTurnAssets.prepare(.silero,
                            cachedOnly: offline || cachedOnly)
                        let fast = try SileroFrameModel(directory: fastURL)
                        try Task.checkCancellation()
                        finishFrameLoad(fast, artifact: fastURL.absoluteString)
                        return
                    } catch is CancellationError { throw CancellationError() }
                    catch { /* A missing optional export retains the existing SDK fallback. */ }
                }
                let loaded: VadManager
                let description: String
                if let present {
                    let configuration = MLModelConfiguration()
                    configuration.computeUnits = config.computeUnits
                    let model = try MLModel(contentsOf: present, configuration: configuration)
                    try Task.checkCancellation()
                    loaded = VadManager(config: config, vadModel: model)
                    description = present.absoluteString
                } else {
                    // Diagnostic/optional cached preparation never downloads. Only the
                    // unchanged ordinary capture fallback uses FluidAudio's ModelHub.
                    guard !offline && !cachedOnly else { throw CocoaError(.fileNoSuchFile) }
                    loaded = try await VadManager(config: config)
                    description = directory.appendingPathComponent(
                        "silero-vad-unified-256ms-v6.2.1.mlmodelc").absoluteString
                }
                try Task.checkCancellation()
                if cachedOnly {
                    // Prime the SAME stateless graph; no invented PCM enters capture's ring,
                    // no generation-bound probe/callback or conversation effect is emitted.
                    let primed = try await loaded.process([Float](repeating: 0, count: VadManager.chunkSize))
                    _ = try Self.validProbability(primed)
                    try Task.checkCancellation()
                    guard ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork else {
                        finishLoad(nil, artifact: nil, failure: "Optional VAD preparation was released under pressure.")
                        return
                    }
                }
                finishLoad(loaded, artifact: description, failure: nil)
            } catch {
                finishLoad(nil, artifact: nil, failure: error.localizedDescription)
            }
        }
    }

    static func cachedModelURL(offline: Bool) -> URL? {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory,
            in: .userDomainMask)[0].appendingPathComponent("FluidAudio/Models/silero-vad-coreml")
        let names = offline ? ["silero-vad-unified-256ms-v6.0.0.mlmodelc"]
            : ["silero-vad-unified-256ms-v6.2.1.mlmodelc",
               "silero-vad-unified-256ms-v6.0.0.mlmodelc"]
        return names.map { directory.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func finishLoad(_ manager: VadManager?, artifact: String?, failure: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        self.manager = manager
        self.artifact = artifact
        self.failure = failure
    }
    func finishFrameLoad(_ model: SileroFrameModel, artifact: String) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        frameModel = model
        self.artifact = artifact
        failure = nil
    }
    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(ready: active && (manager != nil || frameModel != nil),
                        prepared: manager != nil || frameModel != nil, artifact: artifact,
                        failure: failure, nativeProbes: nativeProbes)
    }
    func waitUntilLoaded() async { await loadTask?.value }

    /// Reopen the SAME model owner; retire native work off the capture/key-down path.
    /// Incoming new-session PCM stays bounded while that native drain settles.
    func activate(captureID: UUID, retiring: Task<Void, Never>?) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        let loading = loadTask
        self.captureID = nil
        pendingCaptureID = captureID
        active = false
        samples.removeAll(keepingCapacity: true)
        newSamples = 0
        nearEvidence = nil
        windowGeneration = nil
        nativeProbes = 0
        loadTask = Task.detached(priority: .utility) { [self] in
            await retiring?.value
            await loading?.value
            guard !Task.isCancelled else { return }
            finishActivation(captureID)
        }
        lock.unlock()
    }
    func finishActivation(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, pendingCaptureID == id else { return }
        captureID = id
        pendingCaptureID = nil
        active = true
    }

    /// Refuse callbacks/PCM now, join the existing native handles, retain only weights.
    func suspend() -> Task<Void, Never> {
        lock.lock()
        active = false
        captureID = nil
        pendingCaptureID = nil
        samples.removeAll(keepingCapacity: true)
        newSamples = 0
        nearEvidence = nil
        windowGeneration = nil
        let loading = loadTask, probing = probeTask
        lock.unlock()
        probing?.cancel()
        return Task.detached(priority: .utility) { [self] in
            await loading?.value
            await probing?.value
            // A pressure event may have arrived while this capture was active.
            if !ModelResidencyPolicy.pressureSnapshot.allowsOptionalWork {
                releaseAfterSuspendIfIdle()
            }
        }
    }
    func releaseAfterSuspendIfIdle() {
        lock.lock()
        defer { lock.unlock() }
        guard !active, captureID == nil, pendingCaptureID == nil else { return }
        manager = nil
        frameModel = nil
        artifact = nil
        failure = "Voice activity model was released under pressure."
    }
    func retainedProbe() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return probeTask
    }
    func waitForProbe() async { await retainedProbe()?.value }

    func ingest(_ buffer: AVAudioPCMBuffer, evidence: AcousticEchoProcessor.Evidence,
                outputGeneration: UInt64?, at: UInt64, sampleEnd: Int64? = nil) {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              buffer.format.sampleRate == 16_000, buffer.format.channelCount == 1,
              !buffer.format.isInterleaved, let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        lock.lock()
        guard !closed, captureID != nil || pendingCaptureID != nil else { lock.unlock(); return }
        if windowGeneration != outputGeneration {
            samples.removeAll(keepingCapacity: true)
            newSamples = 0
            nearEvidence = nil
            windowGeneration = outputGeneration
        }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
        let frames = frameModel == nil ? VadManager.chunkSize : SileroFrameModel.frames
        let capacity = frameModel == nil ? frames : frames * 2
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
        newSamples = min(frames, newSamples + count)
        // The probability describes the whole256ms window. Match independent
        // near evidence to that same window, rather than only its last10ms chunk.
        // Keep it bound to the current output so an older utterance cannot duck
        // a successor reply.
        if nearEvidence?.generation != outputGeneration { nearEvidence = nil }
        if let outputGeneration,
           evidence.independentNearCandidate || evidence.nearCandidate {
            nearEvidence = (outputGeneration, at)
        }
        guard active, samples.count >= frames, newSamples >= (frameModel == nil ? 800 : frames),
              VoiceTurnAssets.enabled || outputGeneration != nil,
              !busy, manager != nil || frameModel != nil, let captureID else { lock.unlock(); return }
        let fast = frameModel, manager = manager
        newSamples %= frameModel == nil ? 800 : frames
        busy = true
        let window = Array(fast == nil ? samples.suffix(frames) : samples.prefix(frames))
        if fast != nil { samples.removeFirst(frames); newSamples = samples.count }
        let probeAt = fast == nil ? at : at - min(at, UInt64(samples.count) * 62_500)
        let probeSampleEnd = sampleEnd.map { $0 - (fast == nil ? 0 : Int64(samples.count)) }
        let predecessor = probeTask
        let windowNanos = UInt64(VadManager.chunkSize) * 62_500
        let echoOK = !evidence.recentReference || (nearEvidence.map {
            $0.generation == outputGeneration && at >= $0.at && at - $0.at <= windowNanos
        } ?? false)
        probeTask = Task.detached(priority: .userInitiated) { [self] in
            await predecessor?.value
            do {
                try Task.checkCancellation()
                let probability: Float
                if let fast { probability = try fast.probability(window, endNanos: probeAt) }
                else if let manager { probability = try Self.validProbability(await manager.process(window)) }
                else { throw CocoaError(.fileNoSuchFile) }
                try Task.checkCancellation()
                let admitted = completedProbe(captureID: captureID)
                if admitted {
                    await callback(Probe(captureID: captureID, outputGeneration: outputGeneration,
                        probability: probability, echoOK: echoOK, at: probeAt, sampleEnd: probeSampleEnd))
                }
            } catch {
                if !(error is CancellationError) { disable(error.localizedDescription) }
            }
            finishProbe()
        }
        lock.unlock()
    }
    static func validProbability(_ results: [VadResult]) throws -> Float {
        guard results.count == 1, let result = results.first,
              result.probability.isFinite, (0...1).contains(result.probability) else {
            throw CocoaError(.coderInvalidValue)
        }
        return result.probability
    }

    func completedProbe(captureID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active, self.captureID == captureID else { return false }
        nativeProbes += 1
        return true
    }
    func disable(_ message: String) {
        lock.lock()
        manager = nil
        frameModel = nil
        failure = message
        lock.unlock()
    }
    func finishProbe() {
        lock.lock()
        busy = false
        lock.unlock()
    }


    /// The real ingest owns the window. This isolated test skips only model
    /// construction and observes its actual PCM/state before native submission.
    static func windowGenerationSelfTestFailures() async -> [String] {
        guard AppRuntimeEnvironment.isSelfTestActive else { return ["VAD window fixture requires self-test mode"] }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
            let pcm = buffer.floatChannelData?[0] else { return ["VAD window fixture PCM unavailable"] }
        buffer.frameLength = 160
        let input = CaptureVoiceActivityInput(captureID: UUID(), retiring: nil,
            skipModelForTesting: true) { _ in }
        var failures: [String] = []
        var time: UInt64 = 1_000_000_000
        func ingest(_ generation: UInt64?, near: Bool, value: Float) {
            for index in 0..<160 { pcm[index] = value }
            time += 10_000_000
            let evidence = AcousticEchoProcessor.Evidence(aecProcessed: true,
                recentReference: true, nearCandidate: near, independentNearCandidate: near,
                echoCoherence: 0, bestCoherence: 0, bestLagSamples: 0,
                referenceUnderflow: false, queuedReferenceSamples: 160,
                rawRMS: 0.1, cleanedRMS: 0.1, referenceRMS: 0.1)
            input.ingest(buffer, evidence: evidence, outputGeneration: generation, at: time)
        }
        func window() -> (frames: Int, pending: Int, first: Float?, near: UInt64?) {
            input.lock.lock()
            defer { input.lock.unlock() }
            return (input.samples.count, input.newSamples, input.samples.first,
                    input.nearEvidence?.generation)
        }
        ingest(1, near: true, value: 0.25)
        ingest(1, near: false, value: 0.25)
        if window().frames != 320 || window().pending != 320 || window().near != 1 {
            failures.append("same output generation failed to retain actual warm PCM/evidence")
        }
        ingest(2, near: false, value: -0.5)
        if window().frames != 160 || window().pending != 160
            || window().first != -0.5 || window().near != nil {
            failures.append("successor VAD window retained prior output PCM or pending frames")
        }
        ingest(nil, near: false, value: 0.125)
        if window().frames != 160 || window().pending != 160
            || window().first != 0.125 || window().near != nil {
            failures.append("idle VAD window retained prior speaking output PCM")
        }
        ingest(nil, near: false, value: 0.125)
        if window().frames != 320 { failures.append("unchanged idle input failed to retain bounded PCM") }
        ingest(3, near: true, value: -0.25)
        if window().frames != 160 || window().pending != 160
            || window().first != -0.25 || window().near != 3 {
            failures.append("new output VAD window retained idle PCM or lost fresh near evidence")
        }
        ingest(3, near: false, value: -0.25)
        if window().frames != 320 || window().near != 3 {
            failures.append("same successor generation discarded warm PCM/near evidence")
        }
        for _ in 0..<30 { ingest(3, near: false, value: -0.25) }
        if window().frames != VadManager.chunkSize || window().pending != VadManager.chunkSize
            || input.snapshot().ready || input.snapshot().nativeProbes != 0 {
            failures.append("isolated actual VAD input lost its bounded window or launched a native probe")
        }
        await input.close().value
        ingest(4, near: true, value: 0.5)
        if window().frames != 0 || input.snapshot().ready || input.snapshot().nativeProbes != 0 {
            failures.append("closed input admitted new window PCM or native work")
        }
        return failures
    }
    func nativeManagerForResidentTesting() -> VadManager? {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-turns",
              CommandLine.arguments.contains("--voice-duck-resident") else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return manager
    }

    func holdProbeForResidentTesting(_ hold: VoiceInputProducerProbe) {
        guard AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-voice-turns",
              CommandLine.arguments.contains("--voice-duck-resident") else { return }
        lock.lock()
        let predecessor = probeTask
        probeTask = Task.detached {
            await predecessor?.value
            await hold.holdPreparedDecoder()
        }
        lock.unlock()
    }

    func resetSamplesForTesting() {
        guard AppRuntimeEnvironment.isSelfTestActive else { return }
        lock.lock()
        samples.removeAll()
        newSamples = 0
        nearEvidence = nil
        lock.unlock()
    }
    func close() -> Task<Void, Never> {
        lock.lock()
        active = false
        closed = true
        captureID = nil
        pendingCaptureID = nil
        samples.removeAll()
        newSamples = 0
        nearEvidence = nil
        windowGeneration = nil
        manager = nil
        frameModel = nil
        let loading = loadTask, probing = probeTask
        lock.unlock()
        loading?.cancel()
        probing?.cancel()
        return Task.detached(priority: .utility) {
            await loading?.value
            await probing?.value
        }
    }
}

/// Continuous agent listen: wake or ⇧⌘ Space opens a session; local EOU endpoints one
/// turn; the session stays open until Done, idle, or goodbye.
///
/// End-of-utterance comes from a local Parakeet streaming model when available.
/// Apple SpeechAnalyzer supplies the user-facing text. Dictation stays push-to-talk.
@MainActor
@Observable
final class AgentCaptureController {
    static var loadedShared: AgentCaptureController?
    static var shared: AgentCaptureController {
        if let loadedShared { return loadedShared }
        let capture = AgentCaptureController()
        loadedShared = capture
        return capture
    }
    static var sharedIfLoaded: AgentCaptureController? { loadedShared }

    enum Limits {
        static let speechLevel: Float = 0.06
        static let silenceLevel: Float = 0.04
        /// After speech, this much quiet commits the turn. The local model's provider VAD is
        /// typically a sub-second endpoint; 900 ms is enough to finish a clause.
        static let endpointSilence: TimeInterval = 0.9
        /// A volatile recognition snapshot can arrive after mic energy falls.
        /// Give its last revision a brief chance to settle before submitting it.
        static let transcriptSettle: TimeInterval = 0.35
        static let minSpeech: TimeInterval = 0.25
        static let minCharacters = 2
        /// No speech after a reply: go back to sleep, like the local model's SleepController.
        static let idleSession: TimeInterval = 25
        static let tick: Duration = .milliseconds(100)
    }

    enum EndpointSource: String, Sendable {
        case smartTurn
        case localEOU
        case vad
        case goodbye
        case done
        case disowned
        case notAddressed
        case idle
        case none
    }

    /// What asked `tick` to evaluate the endpoint. The VAD loop owns `.loop`;
    /// a confirmed local EOU owns `.eou` (P0-10). Diagnostic and self-test only.
    enum EndpointTrigger: String, Sendable {
        case eou
        case loop
    }

    var transcript = ""
    var level: Float = 0
    /// VAD still tracks the mic while the model speaks. Keeping its 10 Hz meter
    /// out of Observation avoids repainting the Agent view during generation.
    @ObservationIgnored var inputLevel: Float = 0
    var lastReply = ""
    var isSessionActive = false
    /// What closed the last turn. `--selftest-realtime` fails unless a reply came from `vad`.
    var lastEndpoint: EndpointSource = .none

    var engine: (any TranscriptionEngine)?
    var consumeTask: Task<Void, Never>?
    var feedTask: Task<Void, Never>?
    @ObservationIgnored var voiceActivityInput: CaptureVoiceActivityInput?
    @ObservationIgnored var voiceActivityDrain: Task<Void, Never>?
    @ObservationIgnored var smartTurn: SmartTurnEndpoint?
    @ObservationIgnored var smartTurnDrain: Task<Void, Never>?
    @ObservationIgnored var selectedSmartToken: SmartTurnEndpoint.Token?
    @ObservationIgnored var selectedSmartBoundary: Int64?
    @ObservationIgnored var selectedDecoderStamp: VoiceDecoderProgress.Stamp?
    @ObservationIgnored var decoderResetPrepared = false
    @ObservationIgnored var voiceActivityConsecutive = 0
    @ObservationIgnored var voiceActivityGeneration: UInt64?
    @ObservationIgnored var voiceActivityLastProbe: UInt64?
    @ObservationIgnored var voiceActivityQuietSince: UInt64?
    @ObservationIgnored var voiceActivityObserverForTesting:
        (@MainActor (CaptureVoiceActivityInput.Probe) -> Void)?
    var fileFeedTask: Task<Void, Never>?
    var fileFeedCompletedAt: Date?
    var deferredFileFeed: (URL, AVAudioFormat, @Sendable (AudioChunk) -> Void)?
    var fileCaptureFormat: AVAudioFormat?
    var fileDeliveryForTesting: (@Sendable (AudioChunk) -> Void)?
    var fileFeedFailure: String?
    var fileCommittedTurns = 0
    var fileInputStartedAt: Date?
    var fileInputOriginNanos: UInt64?
    var fileFirstVoiceAt: Date?
    var fileSecondInputStartedAt: Date?
    var fileLastVoiceAt: Date?
    var fileEndpointAt: Date?
    var filePacingErrorsMS: [Double] = []
    var fileFirstNovelASRAt: Date?
    var fileMaxCleanedLevel: Float = 0
    var fileASRChunkCount = 0
    var fileFirstAppleASRAt: Date?
    var fileLastASRText = ""
    var fileLastFilteredASRText = ""
    var fileASRFeedChunks = 0
    var fileASRFeedPeak: Float = 0
    var fileASRFeedFrames = 0
    var fileModelPartialCount = 0
    var fileLastModelPartialText = ""
    var fileFirstEOUProcessSeconds: TimeInterval?
    var fileEOUResets = 0
    var audioContinuation: AsyncStream<AudioChunk>.Continuation?
    var turnDetector: LocalVoiceTurnDetector?
    @ObservationIgnored var inputProducerProbeForTesting: VoiceInputProducerProbe?
    // The latest task also retains/joins its retiring predecessor off the input path.
    var turnDetectorTask: Task<Void, Never>?
    var eouPreparationPending = false
    var eouTerminationRequested = false
    var turnAudioBacklog: TurnAudioBacklog?
    var turnDetectorReady = false
    /// The local decoder owns the visible/preparation candidate only after it
    /// has reached live cadence and produced a nonempty partial for this turn.
    /// `localDecoderCaughtUp` is session-liveness state; ownership is per turn.
    var localDecoderCaughtUp = false
    var localOwnsPartial = false
    var deferFrontendForEOU = false
    var modelEOUAt: Date?
    /// One endpoint evaluation at a time. `tick` awaits, so the 100 ms VAD
    /// loop and an immediate EOU evaluation could otherwise interleave and
    /// commit the same turn twice (P0-10).
    @ObservationIgnored var tickInFlight = false
    /// The trigger of the endpoint evaluation in flight. `startVAD` sets
    /// `.loop` before each of its ticks; the local EOU callback sets `.eou`
    /// before its own immediate evaluation (P0-10).
    @ObservationIgnored var lastEndpointTrigger: EndpointTrigger = .loop
    /// The trigger of the commit that carried the last confirmed model EOU.
    /// `nil` when no EOU committed a turn. Read by `--selftest-voice-pipeline`.
    @ObservationIgnored var fileEOUCommitTrigger: EndpointTrigger?
    var wordlessModelEOU = false
    var modelPartialText = ""
    var modelTextChangedAt: Date?
    var appleAudioThrough: Int64?
    var modelFinalText = ""
    var appleEchoRecognition = RealtimeAudioSession.EchoRecognitionState()
    var localEchoRecognition = RealtimeAudioSession.EchoRecognitionState()
    var frontendStagedForTurn = false
    var lastPreparedPartial = ""
    var acousticFloorHeldForTurn = false
    var eouDroppedChunks = 0
    /// A callback already queued from the preceding utterance cannot end this one.
    var turnEpoch = 0
    var vadTask: Task<Void, Never>?
    /// A tool or permission request belongs to a turn, not to the VAD timer.
    /// The timer must keep endpointing speech while this task is suspended.
    var activeTurnTask: Task<Void, Never>?
    @ObservationIgnored var islandTurnObserverForTesting:
        (@MainActor (Task<Void, Never>, String, Bool) -> Void)?
    @ObservationIgnored var islandTurnScopeForTesting: (@MainActor () -> Bool)?
    var turnGeneration = 0
    /// A suspended fake lets `--selftest-realtime` prove the next endpoint does
    /// not wait for a previous tool. Never installed during normal operation.
    @ObservationIgnored var turnHandlerForTesting: (@MainActor (String) async -> Void)?
    var heardSpeech = false
    var voiceShadowTurn: TurnID?
    var voiceShadowQueuedTurn: TurnID?
    var voiceShadowQueuedObserverForTesting: (@MainActor () -> Void)?
    var voiceShadowCurrentTurn: TurnID? { voiceShadowTurn }
    var heardSpeechForTesting: Bool { heardSpeech }
    var voiceShadowHasFloor: Bool {
        isSessionActive && ((heardSpeech && (acousticFloorHeldForTurn
            || (!lastPreparedPartial.isEmpty && speechBeganAt.map {
                Date().timeIntervalSince($0) >= Limits.minSpeech
            } == true)))
            || VoiceTurnPolicy.isHesitation(lastEmittedRequest))
            && VoiceConversationCoordinator.shared.inputPending
    }
    func shadowTurnIfNeeded() -> TurnID {
        if let voiceShadowTurn { return voiceShadowTurn }
        let turn = VoiceSession.shared.beginTurnIfNeeded()
        voiceShadowTurn = turn
        return turn
    }
    /// A short backchannel only has its conversational meaning if it began
    /// while assistant audio was playing. Playback can finish before endpoint.
    var overlappedAssistantSpeech = false
    var speechBeganAt: Date?
    var lastSpeechAt: Date?
    var lastActivityAt: Date?
    /// Last full SpeechAnalyzer snapshot accepted at an endpoint. Using the
    /// full snapshot matters: the analyzer can revise its volatile tail later.
    var committedPrefix = ""
    var latestFullTranscript = ""
    var lastTranscriptChangeAt: Date?
    /// Unfiltered SpeechAnalyzer turn. Keep this for cumulative-prefix tracking;
    /// `transcript` is the person-only form shown and sent to the Agent.
    var rawTranscript = ""
    var lastEmittedRequest = ""
    var captureAudio = true
    var captureSessionID: UUID?
    var sessionID: UUID? { captureSessionID }
    var echoProbeReceiptsForTesting: (asrFrames: Int, eouProcessed: Bool, eouReady: Bool) {
        (fileASRFeedFrames, fileFirstEOUProcessSeconds != nil, turnDetectorReady)
    }

    /// UUID ownership keeps a late prewarm from pinning a newer conversation.
    var modelConversationID: UUID?

    func begin() async {
        await beginSession(captureAudio: !AppRuntimeEnvironment.isSelfTestActive)
    }

    var wakeConfirmationPending = false
    var wakeRemainder = ""

}

// Applied native diagnostic. Compilation and actual native verdict are pending.
// Root owns registration and the one final OK/FAILED marker. No fake/native fallback.
