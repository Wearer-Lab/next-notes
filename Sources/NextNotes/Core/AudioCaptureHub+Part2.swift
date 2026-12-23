import AVFoundation
import Foundation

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

final class LiveCaptureRecorder: @unchecked Sendable {
    let lock = NSLock()
    var buffers = 0
    var samples = 0
    var peak: Float = 0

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

final class CaptureSelfTestRecorder: @unchecked Sendable {
    let lock = NSLock()
    var values: [Float] = []
    var hostTimes: [UInt64] = []
    var overflowCount = 0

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
