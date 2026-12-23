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
    var isRunning = false
    /// How many times the input engine has been started. Overlapping subscribers
    /// must not increment this above one until a full stop.
    var inputEngineStarts = 0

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

    var engine = AVAudioEngine()
    var sinkNode: AVAudioSinkNode?
    var sinkRing: AudioSinkCaptureRing?
    var configurationObserver: NSObjectProtocol?
    var configurationGeneration = 0
    let lock = NSLock()
    /// Read from the audio thread under `lock`; mutated only from MainActor under `lock`.
    nonisolated(unsafe) var slots: [Consumer: Slot] = [:]
    /// When true, engine start/stop is bookkeeping only — used by `runSelfTest`.
    let probe: Bool
    /// Opt-in hardware-sized microphone callbacks. The existing input tap
    /// remains the default until microphone, dictation, and rapid-turn probes
    /// validate this graph on the machine's actual input route.
    var sinkSelected: Bool {
        !probe && (CommandLine.arguments.contains("--capture-sink")
            || CommandLine.arguments.contains("--selftest-microphone-sink"))
    }

    struct Slot {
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

    func observeEngineConfiguration() {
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

    func recoverAfterConfigurationChange() {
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

    func restartSubscribers() {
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

    func makeWorker(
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

    func rebuildWorkers() throws {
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

    func takeSlot(_ consumer: Consumer) -> (Slot?, Bool) {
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

    func startEngine() throws {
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

    func stopEngine() {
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
    nonisolated static func makeTapCallback(
        for hub: AudioCaptureHub
    ) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak hub] buffer, time in
            hub?.fanOut(buffer, captureHostTime: time.isHostTimeValid ? time.hostTime : nil)
        }
    }

    /// AVAudioSinkNode calls this on Core Audio's realtime queue. Forming the
    /// closure in startEngine() would inherit MainActor isolation and trap.
    nonisolated static func makeSinkCallback(
        for ring: AudioSinkCaptureRing
    ) -> AVAudioSinkNodeReceiverBlock {
        { timestamp, frames, inputData in
            ring.receive(timestamp, frames: frames, input: inputData)
            return noErr
        }
    }

    nonisolated static func makeSinkDelivery(
        for hub: AudioCaptureHub
    ) -> @Sendable (AVAudioPCMBuffer, UInt64?) -> Void {
        { [weak hub] buffer, hostTime in
            hub?.fanOut(buffer, captureHostTime: hostTime)
        }
    }

    nonisolated static func makeSinkOverflow(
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

    nonisolated func fanOut(_ buffer: AVAudioPCMBuffer, captureHostTime: UInt64? = nil) {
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

    nonisolated func reportSourceOverflow(_ count: Int) {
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
final class AudioCaptureDeliveryWorker: @unchecked Sendable {
    /// The normal lane has eight packets. The meeting lane has 256 native tap packets,
    /// about twelve seconds at 2048 frames/44.1 kHz, bounded to a few MB of audio.
    /// Sustained overload is still reported instead of silently corrupting a recording.
    let maxPending: Int

    struct Item: @unchecked Sendable {
        let source: AVAudioPCMBuffer
        let level: Float
        let captureHostTime: UInt64?
    }

    let queue = DispatchQueue(
        label: "ai.pivotstudio.nextnotes.audio-delivery",
        qos: .userInitiated
    )
    let lock = NSLock()
    let outputFormat: AVAudioFormat
    let converter: AudioConversionStream?
    /// Frame-shape facts for the meeting consumer; nil for every other
    /// subscriber, so wake and dictation record nothing extra.
    let frameShape: MeetingFrameShapeAccumulator?
    let onBuffer: @Sendable (AudioChunk) -> Void
    let onLevel: @Sendable (Float) -> Void
    let onOverflow: @Sendable (Int) -> Void
    var pending = 0
    var isAccepting = true
    var isActive = true
    var dropped = 0
    var overflowReportScheduled = false
    /// Includes a report already claimed by the utility callback but not yet
    /// delivered. Stop waits for it before Session inspects the capture-loss count.
    let overflowReports = DispatchGroup()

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
    func flushOverflow() {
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

    func deliver(_ item: Item) {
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
