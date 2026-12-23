import AVFoundation
import Foundation

/// Single owner of the microphone input node.
///
/// Dictation, meetings, wake KWS and the agent all subscribe here. Each consumer
/// receives its own **copy** of every buffer — never the tap's borrowed storage —
/// so wake can stay alive while a meeting records without a second
/// `AVAudioEngine` fighting for the input node.
///
/// System audio stays on `SystemAudioCapture`. Meetings remain two tracks.
@MainActor
final class AudioCaptureHub {
    static let shared = AudioCaptureHub()

    enum Consumer: Hashable, Sendable {
        case wake
        case dictation
        case meeting
        case agent
        /// Anonymous clients that still construct `AudioCapture` (calibrator, probes).
        case client(UUID)
    }

    /// True while the shared input engine is running.
    private(set) var isRunning = false
    /// How many times the input engine has been started. Overlapping subscribers
    /// must not increment this above one until a full stop.
    private(set) var inputEngineStarts = 0

    /// AEC mode for live microphone capture (Roadmap 02 V2.3).
    /// Software SpeexEcho remains the multi-consumer default; hardware
    /// VoiceProcessingIO can be enabled via `--voice-hardware-aec` or toggled
    /// for paired physical barge-in benchmarks.
    enum AECMode: String, Sendable {
        case softwareSpeex
        case hardwareVoiceProcessingIO
    }

    var aecMode: AECMode = CommandLine.arguments.contains("--voice-hardware-aec")
        ? .hardwareVoiceProcessingIO : .softwareSpeex

    /// Hardware-format diagnostic consumers use the input frame's own clock,
    /// without treating resampler output as if it began at the same sample.
    var nativeInputFormatForDiagnostics: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }

    private var engine = AVAudioEngine()
    private var sinkNode: AVAudioSinkNode?
    private var sinkRing: AudioSinkCaptureRing?
    private var configurationObserver: NSObjectProtocol?
    private var configurationGeneration = 0
    private let lock = NSLock()
    /// Read from the audio thread under `lock`; mutated only from MainActor under `lock`.
    private nonisolated(unsafe) var slots: [Consumer: Slot] = [:]
    /// When true, engine start/stop is bookkeeping only — used by `runSelfTest`.
    private let probe: Bool
    /// Opt-in hardware-sized microphone callbacks. The existing input tap
    /// remains the default until microphone, dictation, and rapid-turn probes
    /// validate this graph on the machine's actual input route.
    private var sinkSelected: Bool {
        !probe && (CommandLine.arguments.contains("--capture-sink")
            || CommandLine.arguments.contains("--selftest-microphone-sink"))
    }

    private struct Slot {
        let outputFormat: AVAudioFormat
        let onBuffer: @Sendable (AudioChunk) -> Void
        let onLevel: @Sendable (Float) -> Void
        let onOverflow: @Sendable (Int) -> Void
        var worker: AudioCaptureDeliveryWorker
    }

    init(probe: Bool = false) {
        self.probe = probe
        if !probe { observeEngineConfiguration() }
    }

    /// The meeting consumer's microphone frame-shape facts: one instance for the
    /// hub, armed by the recording's session. The delivery worker records into
    /// it, and the session counts stream yields into it — never a second copy.
    let micFrameShape = MeetingFrameShapeAccumulator()

    /// Arms the microphone frame shape for one recording: the anchor the stall
    /// window is measured from, and a clean slate for the new session.
    func beginMicFrameShape(captureStartedHostTime: UInt64) {
        micFrameShape.reset()
        micFrameShape.recordCaptureStarted(captureStartedHostTime)
    }

    private func observeEngineConfiguration() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationGeneration &+= 1
        let generation = configurationGeneration
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            // The notification can arrive on an internal audio queue. Apple warns not
            // to destroy the engine synchronously in this callback.
            Task { @MainActor [weak self] in
                guard let self, self.configurationGeneration == generation else { return }
                self.recoverAfterConfigurationChange()
            }
        }
    }

    private func recoverAfterConfigurationChange() {
        let subscribers = activeConsumers.count
        Log.audio.info("capture hub configuration changed — rebuilding for \(subscribers) consumer(s)")
        if !probe {
            engine.inputNode.removeTap(onBus: 0)
            sinkRing?.stop()
            engine.stop()
            sinkRing = nil
            sinkNode = nil
        }
        isRunning = false
        // Recreating the input engine can renegotiate Bluetooth call mode on
        // every restart, generating another configuration change before any
        // audio is delivered. Keep the input-tap engine across the restart.
        // The opt-in sink graph is still rebuilt with a fresh engine.
        if sinkSelected { engine = AVAudioEngine() }
        if !probe { observeEngineConfiguration() }
        guard subscribers > 0 else { return }
        restartSubscribers()
    }

    private func restartSubscribers() {
        do {
            try rebuildWorkers()
            try startEngine()
        } catch {
            Log.audio.error("capture hub restart failed: \(error.localizedDescription, privacy: .public)")
            let generation = configurationGeneration
            Task { @MainActor [weak self] in
                for delay in [0.5, 2.0, 5.0] {
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, self.configurationGeneration == generation,
                          !self.activeConsumers.isEmpty, !self.isRunning else { return }
                    do {
                        try self.rebuildWorkers()
                        try self.startEngine()
                        return
                    } catch {
                        Log.audio.error("capture hub retry failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
    }

    private func makeWorker(
        for consumer: Consumer,
        outputFormat: AVAudioFormat,
        onBuffer: @escaping @Sendable (AudioChunk) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void,
        onOverflow: @escaping @Sendable (Int) -> Void
    ) throws -> AudioCaptureDeliveryWorker {
        let converter: AudioConversionStream?
        if probe {
            converter = nil
        } else {
            let native = engine.inputNode.outputFormat(forBus: 0)
            guard native.sampleRate > 0, native.channelCount > 0 else {
                throw TranscriptionError.noAudioFormat
            }
            if native == outputFormat {
                converter = nil
            } else {
                guard let created = AudioConversionStream(from: native, to: outputFormat) else {
                    throw TranscriptionError.noAudioFormat
                }
                converter = created
            }
        }
        return AudioCaptureDeliveryWorker(
            maxPending: consumer == .meeting ? 256 : 8,
            outputFormat: outputFormat,
            converter: converter,
            frameShape: consumer == .meeting ? micFrameShape : nil,
            onBuffer: onBuffer,
            onLevel: onLevel,
            onOverflow: onOverflow
        )
    }

    private func rebuildWorkers() throws {
        lock.lock()
        let previous = slots
        lock.unlock()
        var replacements: [Consumer: Slot] = [:]
        for (consumer, slot) in previous {
            let worker = try makeWorker(
                for: consumer,
                outputFormat: slot.outputFormat,
                onBuffer: slot.onBuffer,
                onLevel: slot.onLevel,
                onOverflow: slot.onOverflow
            )
            replacements[consumer] = Slot(
                outputFormat: slot.outputFormat,
                onBuffer: slot.onBuffer,
                onLevel: slot.onLevel,
                onOverflow: slot.onOverflow,
                worker: worker
            )
        }
        lock.lock()
        for slot in slots.values { slot.worker.stop() }
        slots = replacements
        lock.unlock()
    }

    func isSubscribed(_ consumer: Consumer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return slots[consumer] != nil
    }

    var activeConsumers: Set<Consumer> {
        lock.lock()
        defer { lock.unlock() }
        return Set(slots.keys)
    }

    /// Register a consumer. Starts the shared input engine on the first subscriber.
    func subscribe(
        _ consumer: Consumer,
        outputFormat: AVAudioFormat,
        onBuffer: @escaping @Sendable (AudioChunk) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void = { _ in },
        onOverflow: (@Sendable (Int) -> Void)? = nil
    ) throws {
        // A device change can stop AVAudioEngine before its notification is handled.
        // Rebuild every existing converter before adding this new subscriber.
        if !probe && !activeConsumers.isEmpty && !engine.isRunning {
            recoverAfterConfigurationChange()
        }
        let overflow = onOverflow ?? { _ in
            Log.audio.error("capture delivery backlog full — dropped audio buffer")
        }
        let worker = try makeWorker(
            for: consumer,
            outputFormat: outputFormat,
            onBuffer: onBuffer,
            onLevel: onLevel,
            onOverflow: overflow
        )

        lock.lock()
        slots[consumer]?.worker.stop()
        slots[consumer] = Slot(
            outputFormat: outputFormat,
            onBuffer: onBuffer,
            onLevel: onLevel,
            onOverflow: overflow,
            worker: worker
        )
        let needsStart = !isRunning || (!probe && !engine.isRunning)
        lock.unlock()

        if needsStart {
            do {
                try startEngine()
            } catch {
                lock.lock()
                slots[consumer] = nil
                lock.unlock()
                throw error
            }
        }
    }

    /// Drop a consumer. Stops the shared input engine when the last one leaves.
    func unsubscribe(_ consumer: Consumer) {
        let (slot, shouldStop) = takeSlot(consumer)
        slot?.worker.stop()
        if shouldStop {
            stopEngine()
        }
    }

    private func takeSlot(_ consumer: Consumer) -> (Slot?, Bool) {
        lock.lock()
        let slot = slots.removeValue(forKey: consumer)
        let shouldStop = slots.isEmpty && isRunning
        lock.unlock()
        return (slot, shouldStop)
    }

    /// Stop admitting this consumer's callbacks, then deliver everything already
    /// accepted before returning. Meeting Stop uses this before closing its stream:
    /// an immediate `unsubscribe` discards the worker's pending mic buffers and leaves
    /// holes in both `audio.caf` and the transcript. The three-second ceiling keeps a
    /// wedged callback from pinning Stop indefinitely; false means the caller must
    /// report an incomplete recording.
    func unsubscribeAndDrain(_ consumer: Consumer) async -> Bool {
        await stopAndDrain(consumer).value
    }

    /// Closes capture admission synchronously, then drains the existing delivery worker.
    /// Key-up must stop the microphone before returning to the event tap, while the
    /// controller keeps its audio stream open for packets already accepted by this worker.
    func stopAndDrain(_ consumer: Consumer) -> Task<Bool, Never> {
        let (slot, shouldStop) = takeSlot(consumer)
        slot?.worker.stopAccepting()
        if shouldStop { stopEngine() }
        return Task {
            guard let slot else { return true }
            return await slot.worker.drainAndStop(timeout: 3)
        }
    }

    // MARK: - Engine

    private func startEngine() throws {
        guard !isRunning || (!probe && !engine.isRunning) else { return }
        inputEngineStarts += 1
        if probe {
            isRunning = true
            return
        }

        let input = engine.inputNode
        if aecMode == .hardwareVoiceProcessingIO {
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                Log.audio.error("hardware VoiceProcessingIO unavailable, falling back to SpeexEcho: \(error.localizedDescription, privacy: .public)")
                aecMode = .softwareSpeex
            }
        }
        let native = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        if sinkSelected {
            guard let ring = AudioSinkCaptureRing(format: native,
                deliver: Self.makeSinkDelivery(for: self),
                overflow: Self.makeSinkOverflow(for: self)) else {
                throw TranscriptionError.noAudioFormat
            }
            let sink = AVAudioSinkNode(receiverBlock: Self.makeSinkCallback(for: ring))
            engine.attach(sink)
            engine.connect(input, to: sink, format: native)
            sinkRing = ring
            sinkNode = sink
        } else {
            // The node can change format after we queried it, especially while
            // a Bluetooth route is settling. Let the tap use the node's
            // current format instead of imposing the earlier format on it.
            input.installTap(
                onBus: 0,
                bufferSize: 2048,
                format: nil,
                block: Self.makeTapCallback(for: self)
            )
        }
        engine.prepare()
        do { try engine.start() }
        catch {
            sinkRing?.stop()
            engine.stop()
            if let sinkNode { engine.detach(sinkNode) }
            sinkRing = nil
            sinkNode = nil
            throw error
        }
        isRunning = true
        Log.audio.info("capture hub started — native \(native.sampleRate)Hz · \(self.sinkSelected ? "sink" : "tap") shared input")
    }

    private func stopEngine() {
        guard isRunning else { return }
        if !probe {
            engine.inputNode.removeTap(onBus: 0)
            sinkRing?.stop()
            engine.stop()
            if let sinkNode { engine.detach(sinkNode) }
            sinkRing = nil
            sinkNode = nil
        }
        isRunning = false
        Log.audio.info("capture hub stopped")
    }

    // MARK: - Audio thread

    /// Construct the callback outside MainActor isolation. `installTap` invokes it on
    /// Core Audio's realtime queue; a closure formed in `startEngine()` inherits
    /// MainActor and traps there in release builds before `fanOut` can run.
    nonisolated private static func makeTapCallback(
        for hub: AudioCaptureHub
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak hub] buffer, time in
            hub?.fanOut(buffer, captureHostTime: time.isHostTimeValid ? time.hostTime : nil)
        }
    }

    /// AVAudioSinkNode calls this on Core Audio's realtime queue. Forming the
    /// closure in startEngine() would inherit MainActor isolation and trap.
    nonisolated private static func makeSinkCallback(
        for ring: AudioSinkCaptureRing
    ) -> AVAudioSinkNodeReceiverBlock {
        { timestamp, frames, inputData in
            ring.receive(timestamp, frames: frames, input: inputData)
            return noErr
        }
    }

    nonisolated private static func makeSinkDelivery(
        for hub: AudioCaptureHub
    ) -> @Sendable (AVAudioPCMBuffer, UInt64?) -> Void {
        { [weak hub] buffer, hostTime in
            hub?.fanOut(buffer, captureHostTime: hostTime)
        }
    }

    nonisolated private static func makeSinkOverflow(
        for hub: AudioCaptureHub
    ) -> @Sendable (Int) -> Void {
        { [weak hub] count in hub?.reportSourceOverflow(count) }
    }

    /// Copy the tap buffer, then convert/copy once per consumer. Model work stays
    /// off this thread — callbacks only enqueue.
    /// Isolated fixtures exercise the real subscription/delivery path without a microphone.
    /// A live hub refuses injection; no owner capture can be seeded by a test.
    func feedForTesting(_ buffer: AVAudioPCMBuffer, captureHostTime: UInt64? = nil) {
        guard probe else { return }
        fanOut(buffer, captureHostTime: captureHostTime)
    }

    nonisolated private func fanOut(_ buffer: AVAudioPCMBuffer, captureHostTime: UInt64? = nil) {
        lock.lock()
        let snapshot = Array(slots.values)
        lock.unlock()
        guard !snapshot.isEmpty else { return }

        // AVAudioEngine reuses the tap buffer as soon as this returns.
        guard let ownedSource = AudioConversion.copy(buffer) else { return }
        let level = AudioConversion.level(of: ownedSource)

        for slot in snapshot {
            // Conversion and consumer work are deliberately outside the tap callback. The
            // callback only makes one owned copy and performs a bounded, non-blocking enqueue.
            _ = slot.worker.enqueue(source: ownedSource, level: level, captureHostTime: captureHostTime)
        }
    }

    nonisolated private func reportSourceOverflow(_ count: Int) {
        lock.lock()
        let callbacks = slots.values.map(\.onOverflow)
        lock.unlock()
        for callback in callbacks { callback(count) }
    }
}

/// Ordered, bounded delivery lane for one microphone consumer.
///
/// `AVAudioEngine` invokes the tap on a real-time thread. Allocating a converted buffer,
/// running a KWS model, or calling an arbitrary consumer on that thread can make the engine
/// miss its deadline. A serial DispatchQueue keeps each consumer's buffers ordered while the
/// pending count puts a hard ceiling on memory when a model falls behind. The meeting
/// gets a larger lane because a missed packet would be absent from both live ASR and
/// `audio.caf`; wake and dictation retain the short-latency eight-packet lane. Overflow
/// is coalesced and reported on a utility queue; the expensive work remains on the lane.
private final class AudioCaptureDeliveryWorker: @unchecked Sendable {
    /// The normal lane has eight packets. The meeting lane has 256 native tap packets,
    /// about twelve seconds at 2048 frames/44.1 kHz, bounded to a few MB of audio.
    /// Sustained overload is still reported instead of silently corrupting a recording.
    private let maxPending: Int

    private struct Item: @unchecked Sendable {
        let source: AVAudioPCMBuffer
        let level: Float
        let captureHostTime: UInt64?
    }

    private let queue = DispatchQueue(
        label: "ai.pivotstudio.nextnotes.audio-delivery",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private let outputFormat: AVAudioFormat
    private let converter: AudioConversionStream?
    /// Frame-shape facts for the meeting consumer; nil for every other
    /// subscriber, so wake and dictation record nothing extra.
    private let frameShape: MeetingFrameShapeAccumulator?
    private let onBuffer: @Sendable (AudioChunk) -> Void
    private let onLevel: @Sendable (Float) -> Void
    private let onOverflow: @Sendable (Int) -> Void
    private var pending = 0
    private var isAccepting = true
    private var isActive = true
    private var dropped = 0
    private var overflowReportScheduled = false
    /// Includes a report already claimed by the utility callback but not yet
    /// delivered. Stop waits for it before Session inspects the capture-loss count.
    private let overflowReports = DispatchGroup()

    init(
        maxPending: Int,
        outputFormat: AVAudioFormat,
        converter: AudioConversionStream?,
        frameShape: MeetingFrameShapeAccumulator? = nil,
        onBuffer: @escaping @Sendable (AudioChunk) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void,
        onOverflow: @escaping @Sendable (Int) -> Void
    ) {
        self.maxPending = maxPending
        self.outputFormat = outputFormat
        self.converter = converter
        self.frameShape = frameShape
        self.onBuffer = onBuffer
        self.onLevel = onLevel
        self.onOverflow = onOverflow
    }

    /// Non-blocking from the audio callback. Returns false when this item was dropped.
    func enqueue(source: AVAudioPCMBuffer, level: Float, captureHostTime: UInt64? = nil) -> Bool {
        lock.lock()
        guard isAccepting else {
            lock.unlock()
            return false
        }
        guard pending < maxPending else {
            dropped += 1
            let report = !overflowReportScheduled
            overflowReportScheduled = true
            if report { overflowReports.enter() }
            lock.unlock()
            if report {
                DispatchQueue.global(qos: .utility).async { [self] in
                    flushOverflow()
                    overflowReports.leave()
                }
            }
            return false
        }
        pending += 1
        lock.unlock()

        let item = Item(source: source, level: level, captureHostTime: captureHostTime)
        queue.async { [weak self] in
            self?.deliver(item)
        }
        return true
    }

    func stop() {
        lock.lock()
        isAccepting = false
        isActive = false
        lock.unlock()
    }

    func stopAccepting() {
        lock.lock()
        isAccepting = false
        lock.unlock()
    }

    /// Claims any pending count exactly once. A utility callback queued before Stop
    /// will see zero and do nothing if the drain claimed it first. If that callback
    /// already claimed it, `overflowReports` still waits for its delivery.
    private func flushOverflow() {
        lock.lock()
        let count = dropped
        dropped = 0
        overflowReportScheduled = false
        lock.unlock()
        if count > 0 { onOverflow(count) }
    }

    /// A serial-queue barrier waits only for accepted work. There is no polling or
    /// fixed delay on the normal path; a stuck callback is cut off after the bound.
    func drainAndStop(timeout: TimeInterval) async -> Bool {
        stopAccepting()
        flushOverflow()
        let barrier = DispatchGroup()
        barrier.enter()
        queue.async { barrier.leave() }
        let drained = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let deadline = DispatchTime.now() + timeout
                let audioDone = barrier.wait(timeout: deadline) == .success
                let reportsDone = overflowReports.wait(timeout: deadline) == .success
                continuation.resume(returning: audioDone && reportsDone)
            }
        }
        stop()
        return drained
    }

    private func deliver(_ item: Item) {
        defer {
            lock.lock()
            pending = max(0, pending - 1)
            lock.unlock()
        }

        lock.lock()
        let active = isActive
        lock.unlock()
        guard active else { return }

        let shape = frameShape
        // The input side owns this track's shape: it is the domain inputSamples
        // are counted in, and the delivered format is a fixed 16 kHz contract —
        // mixing the two would read one stable converter as a layout change.
        let signature = shape == nil ? nil : MeetingFrameASBDSignature(
            item.source.format,
            numberBuffers: item.source.audioBufferList.pointee.mNumberBuffers
        )
        let sourceSamples = Int(item.source.frameLength)

        var outcome: MeetingConversionOutcome = .success
        let delivered: AVAudioPCMBuffer?
        if let converter {
            switch converter.convert(item.source) {
            case .output(let buffer):
                delivered = buffer
            case .holding:
                // The converter is holding a frame or two of lookahead and will
                // emit them with the next buffer. Nothing is lost.
                shape?.recordBuffer(
                    hostTime: item.captureHostTime, signature: signature,
                    inputSamples: sourceSamples, convertedSamples: 0,
                    outcome: .incomplete)
                return
            case .failed:
                shape?.recordBuffer(
                    hostTime: item.captureHostTime, signature: signature,
                    inputSamples: sourceSamples, convertedSamples: 0,
                    outcome: .error)
                return
            }
        } else {
            // A separate copy per consumer lets the callback retain its chunk safely and
            // preserves the old fan-out ownership guarantee.
            if let copied = AudioConversion.copy(item.source) {
                delivered = copied
                outcome = .passthrough
            } else {
                delivered = nil
                outcome = .error
            }
        }
        var convertedSamples = 0
        if let buffer = delivered {
            convertedSamples = Int(buffer.frameLength)
            if outcome == .success {
                let rate = item.source.format.sampleRate
                let expected: Int
                if rate > 0 {
                    expected = Int((Double(sourceSamples) * outputFormat.sampleRate / rate)
                        .rounded(.up))
                } else {
                    expected = sourceSamples
                }
                if convertedSamples < expected * 9 / 10 { outcome = .incomplete }
            }
        }
        shape?.recordBuffer(
            hostTime: item.captureHostTime, signature: signature,
            inputSamples: sourceSamples, convertedSamples: convertedSamples,
            outcome: outcome)
        guard let delivered else { return }

        lock.lock()
        let stillActive = isActive
        lock.unlock()
        guard stillActive else { return }
        onLevel(item.level)
        shape?.recordDelivery(
            hostTime: item.captureHostTime,
            samples: Int(delivered.frameLength),
            signature: nil
        )
        onBuffer(AudioChunk(buffer: delivered, captureHostTime: item.captureHostTime))
    }
}

extension AudioCaptureHub {
    /// Checks the real input tap and its 16 kHz delivery independently. A model-only
    /// capture probe cannot detect a microphone that stopped delivering after an OS or
    /// default-input change. Run as an app through LaunchServices for the real TCC grant.
    static func runLiveMicrophoneSelfTest() async -> (Bool, String) {
        guard await Permissions.requestMicrophone() else {
            return (false, "MICROPHONE_FAILED: microphone permission denied")
        }
        let native = shared.engine.inputNode.outputFormat(forBus: 0)
        guard native.sampleRate > 0, native.channelCount > 0,
              let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
              ) else {
            return (false, "MICROPHONE_FAILED: input format unavailable")
        }

        let raw = LiveCaptureRecorder()
        let converted = LiveCaptureRecorder()
        let rawID = Consumer.client(UUID())
        let convertedID = Consumer.client(UUID())
        do {
            try shared.subscribe(rawID, outputFormat: native, onBuffer: { raw.record($0) })
            try shared.subscribe(convertedID, outputFormat: target, onBuffer: { converted.record($0) })
        } catch {
            shared.unsubscribe(rawID)
            shared.unsubscribe(convertedID)
            return (false, "MICROPHONE_FAILED: capture start: \(error.localizedDescription)")
        }
        try? await Task.sleep(for: .seconds(1))
        let beforeRestart = (raw.snapshot(), converted.snapshot())
        raw.reset()
        converted.reset()
        shared.recoverAfterConfigurationChange()
        try? await Task.sleep(for: .seconds(2))
        shared.unsubscribe(rawID)
        shared.unsubscribe(convertedID)
        let source = raw.snapshot()
        let output = converted.snapshot()
        let detail = "native \(Int(native.sampleRate))Hz \(source.buffers) buffers/\(source.samples) samples peak \(source.peak); 16kHz \(output.buffers) buffers/\(output.samples) samples peak \(output.peak)"
        let passed = beforeRestart.0.samples > 0 && beforeRestart.1.samples > 0
            && beforeRestart.0.peak > 0 && beforeRestart.1.peak > 0
            && source.samples > 0 && output.samples > 0
            && source.peak > 0 && output.peak > 0
        return (passed, "MICROPHONE_\(passed ? "OK" : "FAILED"): \(detail)")
    }

    /// Structural probe of the fan-out owner. Never calls `RunLog.record`.
    ///
    /// Exposed by `--selftest-capture` in `NextNotesApp.runRequestedSelfTest`.
    /// ```
    @discardableResult
    static func runSelfTest() async -> Bool {
        var failures = AudioSinkCaptureRing.selfTestFailures()

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )
        guard let format else {
            print("CAPTURE_WRONG: no 16 kHz format for probe")
            print("CAPTURE_FAILED")
            return false
        }

        let hub = AudioCaptureHub(probe: true)
        let sink: @Sendable (AudioChunk) -> Void = { _ in }
        let level: @Sendable (Float) -> Void = { _ in }

        do {
            try hub.subscribe(.wake, outputFormat: format, onBuffer: sink, onLevel: level)
            try hub.subscribe(.meeting, outputFormat: format, onBuffer: sink, onLevel: level)
        } catch {
            failures.append("subscribe failed: \(error.localizedDescription)")
        }

        if hub.inputEngineStarts != 1 {
            failures.append(
                "two input engines would start (engine starts=\(hub.inputEngineStarts))"
            )
        }

        // Exercise the actual asynchronous delivery lane. The handler deliberately runs
        // slowly while the tap submits more work than the bounded queue can hold: callbacks
        // must stay ordered and at least one item must be reported as dropped.
        let delivered = CaptureSelfTestRecorder()
        let consumer = Consumer.client(UUID())
        do {
            try hub.subscribe(
                consumer,
                outputFormat: format,
                onBuffer: { chunk in
                    delivered.append(AudioConversion.samples(of: chunk.buffer).first ?? -1,
                                     hostTime: chunk.captureHostTime)
                    Thread.sleep(forTimeInterval: 0.01)
                },
                onOverflow: { count in delivered.overflow(count) }
            )
            for index in 0..<32 {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32) else { break }
                buffer.frameLength = 32
                buffer.floatChannelData?[0].initialize(repeating: Float(index), count: 32)
                hub.fanOut(buffer, captureHostTime: UInt64(index + 1000))
            }
            try? await Task.sleep(for: .milliseconds(250))
            let report = delivered.snapshot()
            if report.values.isEmpty {
                failures.append("delivery worker produced no callback")
            }
            if report.values != report.values.sorted() {
                failures.append("delivery worker reordered buffers")
            }
            if report.hostTimes != report.values.map({ UInt64($0) + 1000 }) {
                failures.append("delivery worker lost or reassigned microphone timestamps")
            }
            if report.overflow == 0 {
                failures.append("delivery worker accepted an unbounded backlog")
            }
        } catch {
            failures.append("delivery worker subscribe failed: \(error.localizedDescription)")
        }
        hub.unsubscribe(consumer)
        if !hub.isSubscribed(.wake) {
            failures.append("wake consumer disabled while meeting consumer is on")
        }
        if !hub.isSubscribed(.meeting) {
            failures.append("meeting consumer missing after subscribe")
        }

        // A short scheduling stall must not punch holes in a meeting's *file* as
        // well as its live transcript. The ordinary eight-packet lane above should
        // overflow; the meeting lane must retain the same 32-packet burst in order,
        // including every packet still queued when Stop unsubscribes it.
        let meetingDelivery = CaptureSelfTestRecorder()
        do {
            try hub.subscribe(
                .meeting,
                outputFormat: format,
                onBuffer: { chunk in
                    meetingDelivery.append(
                        AudioConversion.samples(of: chunk.buffer).first ?? -1,
                        hostTime: chunk.captureHostTime)
                    Thread.sleep(forTimeInterval: 0.01)
                },
                onOverflow: { count in meetingDelivery.overflow(count) }
            )
            for index in 0..<32 {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32) else { break }
                buffer.frameLength = 32
                buffer.floatChannelData?[0].initialize(repeating: Float(index), count: 32)
                hub.fanOut(buffer, captureHostTime: UInt64(index + 2000))
            }
            let drained = await hub.unsubscribeAndDrain(.meeting)
            let report = meetingDelivery.snapshot()
            if !drained || report.values != (0..<32).map({ Float($0) }) || report.overflow != 0 {
                failures.append("meeting Stop lost queued audio (\(report.values.count)/32, drops=\(report.overflow), drained=\(drained))")
            }
            try hub.subscribe(.meeting, outputFormat: format, onBuffer: sink, onLevel: level)
        } catch {
            failures.append("meeting delivery subscribe failed: \(error.localizedDescription)")
        }

        // Overflow is reported from a utility queue. A Stop that only drains the
        // audio queue can return before that report reaches the meeting's loss count.
        // Force overflow in a one-packet worker, then require the exact count at
        // return and no delayed duplicate from its already queued report callback.
        // The controller's real key-up boundary must retain accepted dictation packets.
        // Block its first callback so the two final packets are certainly queued at Stop.
        let dictationDelivery = CaptureSelfTestRecorder()
        let callbackEntered = CleanupAdmission()
        let resumeCallback = DispatchSemaphore(value: 0)
        do {
            try hub.subscribe(.dictation, outputFormat: format, onBuffer: { chunk in
                let value = AudioConversion.samples(of: chunk.buffer).first ?? -1
                if value == 0 {
                    callbackEntered.admit()
                    _ = resumeCallback.wait(timeout: .now() + 2)
                }
                dictationDelivery.append(value, hostTime: chunk.captureHostTime)
            })
            for index in 0..<3 {
                guard let packet = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32) else { break }
                packet.frameLength = 32
                packet.floatChannelData?[0].initialize(repeating: Float(index), count: 32)
                hub.feedForTesting(packet, captureHostTime: UInt64(index + 3000))
                if index == 0,
                   await withBoundedWait(.seconds(2), { await callbackEntered.wait() }) != true {
                    failures.append("dictation Stop fixture never entered capture callback")
                }
            }
            let stopped = DictationController.stopDictationCapture(on: hub)
            if hub.isSubscribed(.dictation) {
                failures.append("dictation Stop did not close microphone admission immediately")
            }
            resumeCallback.signal()
            let drained = await stopped.value
            let report = dictationDelivery.snapshot()
            if !drained || report.values != [0, 1, 2] {
                failures.append("dictation key-up lost accepted tail packets (\(report.values), drained=\(drained))")
            }
        } catch {
            resumeCallback.signal()
            failures.append("dictation Stop fixture failed: \(error.localizedDescription)")
        }

        let overflowAtStop = CaptureSelfTestRecorder()
        let overflowWorker = AudioCaptureDeliveryWorker(
            maxPending: 1,
            outputFormat: format,
            converter: nil,
            onBuffer: { _ in Thread.sleep(forTimeInterval: 0.02) },
            onLevel: { _ in },
            onOverflow: { count in overflowAtStop.overflow(count) }
        )
        if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32) {
            buffer.frameLength = 32
            var rejected = 0
            for _ in 0..<16 {
                if !overflowWorker.enqueue(source: buffer, level: 0) { rejected += 1 }
            }
            let drained = await overflowWorker.drainAndStop(timeout: 1)
            let atReturn = overflowAtStop.snapshot().overflow
            try? await Task.sleep(for: .milliseconds(30))
            let afterReturn = overflowAtStop.snapshot().overflow
            if !drained || rejected == 0 || atReturn != rejected || afterReturn != rejected {
                failures.append("Stop missed or doubled overflow (dropped=\(rejected), at return=\(atReturn), later=\(afterReturn), drained=\(drained))")
            }
        } else {
            failures.append("overflow drain fixture buffer unavailable")
        }

        // Dictation path must not leave the old hold latch set without a hub seat.
        WakeWordAudioMonitor.shared.beginHold()
        do {
            try hub.subscribe(.dictation, outputFormat: format, onBuffer: sink, onLevel: level)
        } catch {
            failures.append("dictation subscribe failed: \(error.localizedDescription)")
        }
        let holders = WakeWordAudioMonitor.shared.holders
        let wakeOnHub = hub.isSubscribed(.wake)
        if holders > 0 && !wakeOnHub {
            failures.append(
                "dictation start left wake holders=\(holders) with no hub subscription"
            )
        }
        // beginHold is a no-op now; holders must stay zero.
        if holders > 0 {
            failures.append("beginHold still increments holders (=\(holders))")
        }
        if hub.inputEngineStarts != 1 {
            failures.append(
                "dictation subscribe started a second input engine (starts=\(hub.inputEngineStarts))"
            )
        }

        // A route change must preserve all active subscribers while opening a fresh
        // engine. A cached isRunning flag used to leave wake alive on paper and dead
        // on the microphone after macOS stopped AVAudioEngine.
        hub.recoverAfterConfigurationChange()
        if hub.inputEngineStarts != 2 {
            failures.append("configuration change did not restart input engine")
        }
        if !hub.isSubscribed(.wake) || !hub.isSubscribed(.meeting)
            || !hub.isSubscribed(.dictation) {
            failures.append("configuration change lost a microphone subscriber")
        }

        hub.unsubscribe(.dictation)
        hub.unsubscribe(.meeting)
        hub.unsubscribe(.wake)
        WakeWordAudioMonitor.shared.endHold()

        for failure in failures {
            print("CAPTURE_WRONG: \(failure)")
        }
        print(failures.isEmpty ? "CAPTURE_OK" : "CAPTURE_FAILED")
        return failures.isEmpty
    }
}

private final class LiveCaptureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers = 0
    private var samples = 0
    private var peak: Float = 0

    func record(_ chunk: AudioChunk) {
        let values = AudioConversion.samples(of: chunk.buffer)
        lock.lock()
        buffers += 1
        samples += values.count
        for value in values { peak = max(peak, abs(value)) }
        lock.unlock()
    }

    func snapshot() -> (buffers: Int, samples: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (buffers, samples, peak)
    }

    func reset() {
        lock.lock()
        buffers = 0
        samples = 0
        peak = 0
        lock.unlock()
    }
}

private final class CaptureSelfTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Float] = []
    private var hostTimes: [UInt64] = []
    private var overflowCount = 0

    func append(_ value: Float, hostTime: UInt64? = nil) {
        lock.lock()
        values.append(value)
        hostTimes.append(hostTime ?? 0)
        lock.unlock()
    }

    func overflow(_ count: Int) {
        lock.lock()
        overflowCount += count
        lock.unlock()
    }

    func snapshot() -> (values: [Float], overflow: Int, hostTimes: [UInt64]) {
        lock.lock()
        defer { lock.unlock() }
        return (values, overflowCount, hostTimes)
    }
}
