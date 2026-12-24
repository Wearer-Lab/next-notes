import AVFoundation
import Foundation
import SpeexEcho

/// Agent-only acoustic echo cancellation. The render reference is the PCM
/// observed at the output engine's mixer, after per-voice gain and scheduling.
/// Capture uses the 16 kHz hub delivery lane, so neither Speex nor conversion
/// runs on the microphone or speaker realtime callbacks.
final class AcousticEchoProcessor: @unchecked Sendable {
    struct Evidence: Sendable {
        let aecProcessed: Bool
        let recentReference: Bool
        let nearCandidate: Bool
        let independentNearCandidate: Bool
        let echoCoherence: Double
        let bestCoherence: Double
        let bestLagSamples: Int
        let referenceUnderflow: Bool
        let queuedReferenceSamples: Int
        let rawRMS: Double
        let cleanedRMS: Double
        let referenceRMS: Double
    }

    static let shared = AcousticEchoProcessor()
    let lock = NSLock()
    let conversionLock = NSLock()
    let aec3Requested = AppRuntimeEnvironment.isSelfTestActive
        && CommandLine.arguments.contains("--acoustic-aec3")
    /// Evaluation-only Speex path. The normal production path keeps the
    /// soundcard-delay playback queue; this flag compares the direct API
    /// against it without changing trust, timing, or adaptation policy.
    let synchronousSpeexRequested = AppRuntimeEnvironment.isSelfTestActive
        && CommandLine.arguments.contains("--acoustic-speex-synchronous")
        && !CommandLine.arguments.contains("--acoustic-aec3")
    /// Evaluation-only reference bookkeeping. The production path deliberately
    /// retains its existing accounting until the paired-reference regression is
    /// measured on the real output routes.
    let activeReferenceAccountingRequested = AppRuntimeEnvironment.isSelfTestActive
        && CommandLine.arguments.contains("--acoustic-active-reference-accounting")
        && !CommandLine.arguments.contains("--acoustic-aec3")
    var aec3: AEC3ProbeBridge?
    var aec3ProcessingFailures = 0
    var aec3Rendered: [Float] = []
    var aec3RenderStartSeconds: Double?
    var aec3Captured: [Float] = []
    var aec3Ready: [Float] = [Float](repeating: 0, count: 160)
    var aec3CaptureStartHostTime: UInt64?
    var renderTiming = TimingAccumulator()
    var renderTapTiming = TimingAccumulator()
    var renderDispatchTiming = TimingAccumulator()
    var captureTiming = TimingAccumulator()
    var renderBufferFrames = TimingAccumulator()
    var captureBufferFrames = TimingAccumulator()
    var missingRenderTimestamps = 0
    var missingCaptureTimestamps = 0
    var convertedInputFormat: AVAudioFormat?
    var downConverter: AVAudioConverter?
    var upConverter: AVAudioConverter?
    let frameSize = 160
    var state: OpaquePointer?
    var postfilter: OpaquePointer?
    var playback: [Int16] = []
    var captured: [Int16] = []
    var processed: [Int16] = []
    var rawDelay: [Int16] = [Int16](repeating: 0, count: 160)
    var rawReady: [Int16] = [Int16](repeating: 0, count: 160)
    var coherenceFar: [Int16] = []
    var coherenceMic: [Int16] = []
    /// Microphone frames actually processed while the output reference was
    /// present. Rendered frames alone do not prove the filter has adapted.
    var adaptedMicFrames = 0
    var independentNearFrames = 0
    var previousRate: Double = 0
    var renderPhase: Double = 0
    var lastReference = Date.distantPast
    var tailRemainingSamples = 0
    var tailStarted = Date.distantPast
    var outputStopped = false
    /// In the opt-in accounting path, silence is retained only while an active
    /// reference is still recent enough to keep the render/capture clocks paired.
    var hasActiveReference = false
    var referenceSquares = 0.0
    var referenceFrames = 0
    /// Opt-in diagnostic count of every converted renderer receipt, including
    /// zero clock placeholders that are intentionally not queued for Speex.
    var observedReferenceSquares = 0.0
    var observedReferenceFrames = 0
    var latestReferenceRMS = 0.0
    var evidence = Evidence(aecProcessed: false, recentReference: false,
                                    nearCandidate: false, independentNearCandidate: false,
                                    echoCoherence: 0, bestCoherence: 0,
                                    bestLagSamples: 0, referenceUnderflow: false,
                                    queuedReferenceSamples: 0, rawRMS: 0,
                                    cleanedRMS: 0, referenceRMS: 0)

    struct TimingAccumulator {
        var count = 0
        var sum = 0.0
        var minimum = Double.infinity
        var maximum = -Double.infinity
        mutating func add(_ milliseconds: Double) {
            guard milliseconds.isFinite, abs(milliseconds) < 10_000 else { return }
            count += 1
            sum += milliseconds
            minimum = min(minimum, milliseconds)
            maximum = max(maximum, milliseconds)
        }
        var description: String {
            guard count > 0 else { return "unavailable" }
            return String(format: "%.1fms [%.1f..%.1f] n=%d",
                          sum / Double(count), minimum, maximum, count)
        }
        var frameDescription: String {
            guard count > 0 else { return "unavailable" }
            return String(format: "%.0f [%.0f..%.0f] n=%d",
                          sum / Double(count), minimum, maximum, count)
        }
    }

    init() {
        if aec3Requested { aec3 = AEC3ProbeBridge() }
        state = speex_echo_state_init(160, 5_600)
        var rate: Int32 = 16_000
        if let state { _ = speex_echo_ctl(state, Int32(SPEEX_ECHO_SET_SAMPLING_RATE), &rate) }
        postfilter = speex_preprocess_state_init(160, 16_000)
        if let postfilter, let state {
            // SET_ECHO_STATE takes the state address itself (the GET request
            // alone takes a pointer-to-pointer). Passing &state corrupts the
            // postfilter's echo estimate and can crash on the first frame.
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_ECHO_STATE),
                                     UnsafeMutableRawPointer(state))
            // In Speex the "denoise" switch controls *all* spectral gains,
            // including residual-echo suppression. Keep it enabled, but set
            // ordinary noise attenuation to a gentle -3 dB to preserve voice.
            var enabled: Int32 = 1
            var disabled: Int32 = 0
            var noiseSuppress: Int32 = -3
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_DENOISE), &enabled)
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_NOISE_SUPPRESS), &noiseSuppress)
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_AGC), &disabled)
            var suppress: Int32 = -55
            var suppressNear: Int32 = -18
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_ECHO_SUPPRESS), &suppress)
            _ = speex_preprocess_ctl(postfilter, Int32(SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE), &suppressNear)
        }
    }

    deinit {
        if let postfilter { speex_preprocess_state_destroy(postfilter) }
        if let state { speex_echo_state_destroy(state) }
    }

    /// After barge-in, the speaker and room can continue reflecting PCM already
    /// rendered before output stop. Retain that reference and Speex's learned
    /// filter for at most 350 ms of microphone audio, feeding zero far frames
    /// when the buffered reference runs out. Full reset belongs to session
    /// begin/end or an input/output route change.
    func stopPlayback() {
        lock.lock()
        outputStopped = true
        if Date().timeIntervalSince(lastReference) < 0.3 && referenceFrames > 0 {
            tailRemainingSamples = 5_600
            tailStarted = Date()
        } else {
            playback.removeAll()
            captured.removeAll()
            processed.removeAll()
            tailRemainingSamples = 0
            lastReference = .distantPast
        }
        lock.unlock()
    }

    /// Invalidate pending speaker samples on interruption or output-route reset.
    func reset() {
        lock.lock()
        if aec3Requested { aec3 = AEC3ProbeBridge() }
        aec3Rendered.removeAll()
        aec3ProcessingFailures = 0
        aec3RenderStartSeconds = nil
        aec3Captured.removeAll()
        aec3Ready = [Float](repeating: 0, count: frameSize)
        aec3CaptureStartHostTime = nil
        renderTiming = TimingAccumulator()
        renderTapTiming = TimingAccumulator()
        renderDispatchTiming = TimingAccumulator()
        captureTiming = TimingAccumulator()
        renderBufferFrames = TimingAccumulator()
        captureBufferFrames = TimingAccumulator()
        missingRenderTimestamps = 0
        missingCaptureTimestamps = 0
        playback.removeAll()
        captured.removeAll()
        processed.removeAll()
        rawDelay = [Int16](repeating: 0, count: frameSize)
        rawReady = [Int16](repeating: 0, count: frameSize)
        coherenceFar.removeAll()
        coherenceMic.removeAll()
        adaptedMicFrames = 0
        independentNearFrames = 0
        lastReference = .distantPast
        tailRemainingSamples = 0
        tailStarted = .distantPast
        outputStopped = false
        hasActiveReference = false
        referenceSquares = 0
        referenceFrames = 0
        observedReferenceSquares = 0
        observedReferenceFrames = 0
        latestReferenceRMS = 0
        evidence = Evidence(aecProcessed: false, recentReference: false,
                            nearCandidate: false, independentNearCandidate: false,
                            echoCoherence: 0, bestCoherence: 0,
                            bestLagSamples: 0, referenceUnderflow: false,
                            queuedReferenceSamples: 0, rawRMS: 0,
                            cleanedRMS: 0, referenceRMS: 0)
        renderPhase = 0
        if let state { speex_echo_state_reset(state) }
        lock.unlock()
    }

    /// Feed samples actually rendered by the output mixer, not TTS frames merely
    /// scheduled for later. A 500 ms ceiling bounds reference memory if capture
    /// pauses while output continues.
    func feedRendered(_ buffer: AVAudioPCMBuffer, renderHostTime: UInt64? = nil,
                      tapArrivalHostTime: UInt64? = nil,
                      outputPresentationLatency: TimeInterval = 0) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let count = Int(buffer.frameLength)
        let rate = buffer.format.sampleRate
        guard rate >= 8_000, rate <= 192_000 else { return }
        let channelCount = Int(buffer.format.channelCount)
        lock.lock()
        defer { lock.unlock() }

        // The source renderer emits zero-filled buffers while its graph stays
        // alive. In the opt-in path, inspect their RMS before any lifecycle
        // mutation: an idle zero buffer must neither clear the acoustic tail nor
        // resurrect a stopped output session. The actual samples still enter
        // `playback` while an energetic reference is recent, preserving the
        // render/capture clock pairing needed by Speex.
        var preflightReferenceRMS = 0.0
        var preflightReferenceSquares = 0.0
        var preflightReferenceFrames = 0
        if activeReferenceAccountingRequested {
            var phase = renderPhase
            while phase < Double(count) {
                let source = min(count - 1, Int(phase))
                let next = min(count - 1, source + 1)
                let fraction = Float(phase - Double(source))
                var sample: Float = 0
                for channel in 0..<channelCount {
                    sample += channels[channel][source] * (1 - fraction)
                        + channels[channel][next] * fraction
                }
                sample /= Float(channelCount)
                preflightReferenceSquares += Double(sample * sample)
                preflightReferenceFrames += 1
                phase += rate / 16_000
            }
            preflightReferenceRMS = sqrt(preflightReferenceSquares
                / Double(max(preflightReferenceFrames, 1)))
            // Keep receipt diagnostics truthful without putting bypassed
            // silence into the Speex FIFO or its adaptation accounting.
            observedReferenceSquares += preflightReferenceSquares
            observedReferenceFrames += preflightReferenceFrames
        }
        if aec3Requested {
            renderBufferFrames.add(Double(count))
            if let renderHostTime, let tapArrivalHostTime {
                let renderFirst = AVAudioTime.seconds(forHostTime: renderHostTime)
                    + outputPresentationLatency
                let tapArrival = AVAudioTime.seconds(forHostTime: tapArrivalHostTime)
                renderTapTiming.add((renderFirst - tapArrival) * 1_000)
                renderDispatchTiming.add((AVAudioTime.seconds(forHostTime: mach_absolute_time())
                    - tapArrival) * 1_000)
            }
        }
        let energeticReference = preflightReferenceRMS > 0.005
        if activeReferenceAccountingRequested {
            if energeticReference {
                if tailRemainingSamples > 0 {
                    // A new utterance begins: prior room tail must not be
                    // interpreted as the first PCM reference of this answer.
                    playback.removeAll()
                    captured.removeAll()
                    processed.removeAll()
                    rawDelay = [Int16](repeating: 0, count: frameSize)
                    rawReady = [Int16](repeating: 0, count: frameSize)
                    tailRemainingSamples = 0
                    tailStarted = .distantPast
                }
                outputStopped = false
                hasActiveReference = true
            } else {
                let stale = !hasActiveReference
                    || outputStopped
                    || tailRemainingSamples > 0
                    || Date().timeIntervalSince(lastReference) >= 0.3
                if stale {
                    // No output is currently active. Do not accumulate idle
                    // zero placeholders while the processor is intentionally
                    // bypassing; a later energetic buffer starts a fresh FIFO.
                    if hasActiveReference,
                       Date().timeIntervalSince(lastReference) >= 0.3 {
                        playback.removeAll()
                        hasActiveReference = false
                    }
                    if !outputStopped && tailRemainingSamples == 0 {
                        captured.removeAll()
                        processed.removeAll()
                        rawDelay = [Int16](repeating: 0, count: frameSize)
                        rawReady = [Int16](repeating: 0, count: frameSize)
                    }
                    return
                }
                // Recent silence is retained below so the far/mic clocks stay
                // paired across an active output gap.
            }
        } else if tailRemainingSamples > 0 {
            // A new utterance begins: prior room tail must not be interpreted
            // as the first PCM reference of this different answer.
            playback.removeAll()
            captured.removeAll()
            processed.removeAll()
            rawDelay = [Int16](repeating: 0, count: frameSize)
            rawReady = [Int16](repeating: 0, count: frameSize)
            tailRemainingSamples = 0
            tailStarted = .distantPast
        }
        if !activeReferenceAccountingRequested { outputStopped = false }
        if previousRate != rate {
            playback.removeAll()
            aec3Rendered.removeAll()
            aec3RenderStartSeconds = nil
            renderPhase = 0
            if let state { speex_echo_state_reset(state) }
            previousRate = rate
            if activeReferenceAccountingRequested {
                hasActiveReference = energeticReference
            }
        }
        let step = rate / 16_000
        var latestSquares = 0.0
        var latestFrames = 0
        while renderPhase < Double(count) {
            let source = min(count - 1, Int(renderPhase))
            let next = min(count - 1, source + 1)
            let fraction = Float(renderPhase - Double(source))
            var sample: Float = 0
            for channel in 0..<channelCount {
                sample += channels[channel][source] * (1 - fraction)
                    + channels[channel][next] * fraction
            }
            sample /= Float(channelCount)
            referenceSquares += Double(sample * sample)
            referenceFrames += 1
            latestSquares += Double(sample * sample)
            latestFrames += 1
            playback.append(Self.pcm16(sample))
            if let aec3 {
                if aec3Rendered.isEmpty {
                    aec3RenderStartSeconds = renderHostTime.map {
                        AVAudioTime.seconds(forHostTime: $0)
                            + renderPhase / rate + outputPresentationLatency
                    }
                }
                aec3Rendered.append(sample)
                while aec3Rendered.count >= frameSize {
                    let frame = Array(aec3Rendered.prefix(frameSize))
                    aec3Rendered.removeFirst(frameSize)
                    if let renderSeconds = aec3RenderStartSeconds {
                        let analyzedSeconds = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                        renderTiming.add((renderSeconds - analyzedSeconds) * 1_000)
                        aec3RenderStartSeconds = renderSeconds + 0.010
                    } else {
                        missingRenderTimestamps += 1
                    }
                    if !aec3.feedRendered(frame) { Log.agent.error("AEC3 render feed failed") }
                }
            }
            renderPhase += step
        }
        renderPhase -= Double(count)
        latestReferenceRMS = sqrt(latestSquares / Double(max(latestFrames, 1)))
        if playback.count > 8_000 { playback.removeFirst(playback.count - 8_000) }
        if !activeReferenceAccountingRequested || energeticReference {
            lastReference = Date()
        }
    }

    func referenceSnapshot() -> (rms: Double, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        if activeReferenceAccountingRequested {
            return (sqrt(observedReferenceSquares
                / Double(max(observedReferenceFrames, 1))), observedReferenceFrames)
        }
        return (sqrt(referenceSquares / Double(max(referenceFrames, 1))), referenceFrames)
    }

    func activeReferenceAccountingSnapshot() -> (observed: Int, adapted: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (observedReferenceFrames, adaptedMicFrames)
    }

    /// Measured clock components of AEC3's stream-delay API. The render
    /// component includes AVAudioOutputNode's estimated presentation latency;
    /// neither component includes physical acoustic room propagation. These
    /// observations do not silently alter the configured AEC3 delay.
    func timingSnapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "render-to-hardware \(renderTiming.description), capture-to-process "
            + "\(captureTiming.description), missing timestamps "
            + "\(missingRenderTimestamps)/\(missingCaptureTimestamps); render tap "
            + "\(renderTapTiming.description), dispatch \(renderDispatchTiming.description), "
            + "render frames \(renderBufferFrames.frameDescription), mic frames "
            + "\(captureBufferFrames.frameDescription)"
    }

    var backendAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !aec3Requested || aec3 != nil
    }

    var backendName: String {
        lock.lock()
        defer { lock.unlock() }
        if aec3Requested { return aec3?.outputMode ?? "aec3-unavailable" }
        return synchronousSpeexRequested ? "speex-sync-evaluation" : "speex"
    }

    var backendProcessingFailures: Int {
        lock.lock()
        defer { lock.unlock() }
        return aec3ProcessingFailures
    }

    /// Synchronous advisory for the voice turn policy. It reports that actual
    /// render-reference PCM was available and processed; `nearCandidate` is
    /// deliberately conservative, not proof of a human speaker. Both recognizers
    /// hear the same residual echo; even agreement cannot establish identity.
    /// This advisory must never override textual echo protection.
    func evidenceSnapshot() -> Evidence {
        lock.lock()
        defer { lock.unlock() }
        return evidence
    }

    /// Called inside the Agent's serial 16 kHz capture lane. The input and
    /// reference frame clocks can differ by one callback; Speex's playback /
    /// capture API accommodates that jitter with its internal playback queue.
    /// No reference means untouched microphone audio, preserving near speech.
    func process(_ chunk: AudioChunk) -> AudioChunk {
        let input = chunk.buffer
        if input.format.sampleRate != 16_000 || input.format.channelCount != 1
            || input.format.commonFormat != .pcmFormatFloat32
            || input.format.isInterleaved {
            guard let internalFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                channels: 1, interleaved: false
            ) else { return chunk }
            conversionLock.lock()
            if convertedInputFormat != input.format {
                convertedInputFormat = input.format
                downConverter = AVAudioConverter(from: input.format, to: internalFormat)
                upConverter = AVAudioConverter(from: internalFormat, to: input.format)
                reset()
            }
            guard let downConverter,
                  let converted = AudioConversion.convert(
                    input, to: internalFormat, using: downConverter
                  ) else {
                conversionLock.unlock()
                return chunk
            }
            conversionLock.unlock()
            let cleaned = process(AudioChunk(buffer: converted,
                captureHostTime: chunk.captureHostTime)).buffer
            conversionLock.lock()
            let restored = upConverter.flatMap {
                AudioConversion.convert(cleaned, to: input.format, using: $0)
            }
            conversionLock.unlock()
            guard let restored else { return chunk }
            return AudioChunk(buffer: restored, captureHostTime: chunk.captureHostTime)
        }
        guard input.format.sampleRate == 16_000,
              input.format.channelCount == 1,
              let samples = input.floatChannelData?[0],
              let output = AudioConversion.copy(input),
              let result = output.floatChannelData?[0] else { return chunk }
        lock.lock()
        defer { lock.unlock() }
        if aec3Requested {
            guard let aec3 else { return chunk }
            let count = Int(input.frameLength)
            captureBufferFrames.add(Double(count))
            if aec3Captured.isEmpty {
                aec3CaptureStartHostTime = chunk.captureHostTime
            }
            aec3Captured.append(contentsOf: (0..<count).map { samples[$0] })
            while aec3Captured.count >= frameSize {
                let frame = Array(aec3Captured.prefix(frameSize))
                aec3Captured.removeFirst(frameSize)
                if let captureHostTime = aec3CaptureStartHostTime {
                    let capturedSeconds = AVAudioTime.seconds(forHostTime: captureHostTime)
                    let processedSeconds = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                    captureTiming.add((processedSeconds - capturedSeconds) * 1_000)
                    aec3CaptureStartHostTime = AVAudioTime.hostTime(
                        forSeconds: capturedSeconds + 0.010)
                } else {
                    missingCaptureTimestamps += 1
                }
                guard let rendered = aec3.process(frame) else {
                    aec3ProcessingFailures += 1
                    return chunk
                }
                aec3Ready.append(contentsOf: rendered)
            }
            guard aec3Ready.count >= count else { return chunk }
            for index in 0..<count { result[index] = aec3Ready[index] }
            aec3Ready.removeFirst(count)
            var rawSquares = 0.0
            var cleanSquares = 0.0
            for index in 0..<count {
                rawSquares += Double(samples[index] * samples[index])
                cleanSquares += Double(result[index] * result[index])
            }
            let rawRMS = sqrt(rawSquares / Double(max(1, count)))
            let cleanedRMS = sqrt(cleanSquares / Double(max(1, count)))
            let referenceActive = !outputStopped
                && Date().timeIntervalSince(lastReference) < 0.3
                && latestReferenceRMS > 0.005
            // AEC3's processed output keeps near speech but reduces echo.
            // Demand consecutive energetic cleaned frames and preserved mic
            // energy; an output-side model EOU and novel ASR still decide if
            // the candidate is a human turn, not this level estimate alone.
            let independentNow = referenceActive && cleanedRMS > 0.025
                && cleanedRMS > rawRMS * 0.65
            independentNearFrames = independentNow
                ? min(16_000, independentNearFrames + count) : 0
            let near = independentNearFrames >= 480
            evidence = Evidence(aecProcessed: referenceActive,
                recentReference: referenceActive,
                nearCandidate: near, independentNearCandidate: near,
                echoCoherence: 0, bestCoherence: 0, bestLagSamples: 0,
                referenceUnderflow: false, queuedReferenceSamples: 0,
                rawRMS: rawRMS, cleanedRMS: cleanedRMS,
                referenceRMS: latestReferenceRMS)
            return AudioChunk(buffer: output, captureHostTime: chunk.captureHostTime)
        }
        let tailActive = tailRemainingSamples > 0
            && Date().timeIntervalSince(tailStarted) < 0.5
        guard let state,
              (!outputStopped && Date().timeIntervalSince(lastReference) < 0.3)
                || tailActive else {
            if tailRemainingSamples > 0 {
                playback.removeAll()
                captured.removeAll()
                processed.removeAll()
                rawDelay = [Int16](repeating: 0, count: frameSize)
                rawReady = [Int16](repeating: 0, count: frameSize)
                tailRemainingSamples = 0
            }
            independentNearFrames = 0
            evidence = Evidence(aecProcessed: false, recentReference: false,
                                nearCandidate: false, independentNearCandidate: false,
                                echoCoherence: 0, bestCoherence: 0,
                                bestLagSamples: 0, referenceUnderflow: false,
                                queuedReferenceSamples: playback.count, rawRMS: 0,
                                cleanedRMS: 0, referenceRMS: latestReferenceRMS)
            return chunk
        }
        let count = Int(input.frameLength)
        // 160-sample frames avoid synthetic zeros at callback boundaries.
        captured.append(contentsOf: (0..<count).map { Self.pcm16(samples[$0]) })
        let queuedAtEntry = playback.count
        var referenceUnderflow = false
        if processed.isEmpty { processed = [Int16](repeating: 0, count: frameSize) }
        while captured.count >= frameSize {
            let mic = Array(captured.prefix(frameSize))
            captured.removeFirst(frameSize)
            let far: [Int16]
            let hadReference = playback.count >= frameSize
            if !hadReference { referenceUnderflow = true }
            if hadReference {
                far = Array(playback.prefix(frameSize))
                playback.removeFirst(frameSize)
            } else {
                far = [Int16](repeating: 0, count: frameSize)
            }
            if activeReferenceAccountingRequested {
                // Only a consumed pair with an energetic far frame proves that
                // Speex had a real reference for this microphone frame. A
                // missing queue frame or an idle zero placeholder must not
                // advance adaptation trust.
                if hadReference && !outputStopped && Self.hasEnergeticReference(far) {
                    adaptedMicFrames += frameSize
                }
            }
            coherenceFar.append(contentsOf: far)
            coherenceMic.append(contentsOf: mic)
            if coherenceFar.count > 2_560 { coherenceFar.removeFirst(coherenceFar.count - 2_560) }
            if coherenceMic.count > 640 { coherenceMic.removeFirst(coherenceMic.count - 640) }
            var near = [Int16](repeating: 0, count: frameSize)
            mic.withUnsafeBufferPointer { source in
                near.withUnsafeMutableBufferPointer { destination in
                    if synchronousSpeexRequested {
                        // The direct API has no implicit two-frame soundcard
                        // delay. Underflow still uses the same zero far frame
                        // assembled above, preserving this path's paired data.
                        far.withUnsafeBufferPointer { reference in
                            speex_echo_cancellation(state, source.baseAddress,
                                reference.baseAddress, destination.baseAddress)
                        }
                    } else {
                        if hadReference || tailActive {
                            far.withUnsafeBufferPointer { reference in
                                speex_echo_playback(state, reference.baseAddress)
                            }
                        }
                        speex_echo_capture(state, source.baseAddress, destination.baseAddress)
                    }
                }
            }
            if let postfilter {
                near.withUnsafeMutableBufferPointer { output in
                    _ = speex_preprocess_run(postfilter, output.baseAddress)
                }
            }
            processed.append(contentsOf: near)
            rawDelay.append(contentsOf: mic)
            rawReady.append(contentsOf: rawDelay.prefix(frameSize))
            rawDelay.removeFirst(frameSize)
        }
        // One fixed 10 ms frame of latency keeps the microphone and filter
        // frame clocks aligned without dropping a syllable at callback edges.
        guard processed.count >= count, rawReady.count >= count else { return chunk }
        if !activeReferenceAccountingRequested, !outputStopped {
            // Preserve the original production accounting until the opt-in
            // replay proves the paired-reference replacement safe.
            adaptedMicFrames += count
        }
        // A cold Speex filter can suppress independent near speech. Keep its
        // 20-ms-matched raw path when the microphone is incoherent with the
        // rendered speaker reference; use cancellation immediately when a
        // room-delayed far signal explains the mic. This avoids leaking the
        // whole first reply through an unconditional raw warm-up. Speex still
        // adapts continuously, and after convergence we trust its cleaned
        // output even during double-talk.
        let trainedFrames = min(referenceFrames, adaptedMicFrames)
        let trainedTrust = Float(max(0, min(1, Double(trainedFrames - 16_000) / 16_000)))
        let echoCoherence = Self.echoCoherence(microphone: coherenceMic, reference: coherenceFar)
        let diagnostic = AppRuntimeEnvironment.isSelfTestActive
            ? Self.bestEchoCoherence(microphone: coherenceMic,
                consumedReference: coherenceFar,
                futureReference: Array(playback.prefix(2_400)))
            : (score: echoCoherence, lag: 0)
        let trust = max(trainedTrust, echoCoherence >= 0.70 ? 1 : 0)
        for index in 0..<count {
            result[index] = (Float(rawReady[index]) * (1 - trust)
                             + Float(processed[index]) * trust) / 32768
        }
        processed.removeFirst(count)
        rawReady.removeFirst(count)
        if tailActive { tailRemainingSamples = max(0, tailRemainingSamples - count) }
        var rawSquares = 0.0
        var cleanSquares = 0.0
        for index in 0..<count {
            rawSquares += Double(samples[index] * samples[index])
            cleanSquares += Double(result[index] * result[index])
        }
        let rawRMS = sqrt(rawSquares / Double(max(count, 1)))
        let cleanedRMS = sqrt(cleanSquares / Double(max(count, 1)))
        let independentNow = !outputStopped && latestReferenceRMS > 0.005
            && echoCoherence > 0 && echoCoherence < 0.55 && rawRMS > 0.025
        independentNearFrames = independentNow
            ? min(16_000, independentNearFrames + count) : 0
        let independentNearCandidate = independentNearFrames >= 480
        let nearCandidate = trust >= 1
            && echoCoherence < 0.70
            && referenceFrames >= 16_000
            && latestReferenceRMS > 0.005
            && cleanedRMS > 0.015
            && cleanedRMS > rawRMS * 0.6
        evidence = Evidence(aecProcessed: trust >= 1, recentReference: tailActive ||
                                (!outputStopped && Date().timeIntervalSince(lastReference) < 0.3),
                            nearCandidate: nearCandidate,
                            independentNearCandidate: independentNearCandidate,
                            echoCoherence: echoCoherence,
                            bestCoherence: diagnostic.score,
                            bestLagSamples: diagnostic.lag,
                            referenceUnderflow: referenceUnderflow,
                            queuedReferenceSamples: queuedAtEntry,
                            rawRMS: rawRMS, cleanedRMS: cleanedRMS,
                            referenceRMS: latestReferenceRMS)
        return AudioChunk(buffer: output, captureHostTime: chunk.captureHostTime)
    }

    /// Short-window normalized correlation over plausible speaker-to-mic
    /// delays. A separate near voice lowers this score even if the raw level
    /// rises. The search occurs on the serial Agent worker, never an audio IO
    /// callback, and is bounded to ~45 × 640 multiply-adds per 10-ms frame.
    static func echoCoherence(microphone: [Int16], reference: [Int16]) -> Double {
        let width = 640
        guard microphone.count >= width, reference.count >= width + 160 else { return 0 }
        let micEnergy = microphone.suffix(width).reduce(0.0) {
            $0 + Double($1) * Double($1)
        }
        guard micEnergy > 640 * 100 * 100 else { return 0 }
        let end = reference.count
        var highest = 0.0
        for lag in stride(from: 160, through: 1_920, by: 40) where end >= width + lag {
            let start = end - width - lag
            var dot = 0.0
            var farEnergy = 0.0
            for index in 0..<width {
                let near = Double(microphone[microphone.count - width + index])
                let far = Double(reference[start + index])
                dot += near * far
                farEnergy += far * far
            }
            if farEnergy > 640 * 100 * 100 {
                highest = max(highest, abs(dot) / sqrt(micEnergy * farEnergy))
            }
        }
        return highest
    }

    /// Probe-only signed lag search. Negative lag means the best acoustic
    /// speaker match is still queued *ahead* of the reference frame consumed
    /// by Speex; positive lag points into already consumed render history.
    static func bestEchoCoherence(
        microphone: [Int16], consumedReference: [Int16], futureReference: [Int16]
    ) -> (score: Double, lag: Int) {
        let width = 640
        guard microphone.count >= width else { return (0, 0) }
        let reference = consumedReference + futureReference
        let boundary = consumedReference.count
        let micEnergy = microphone.suffix(width).reduce(0.0) {
            $0 + Double($1) * Double($1)
        }
        guard micEnergy > 640 * 100 * 100 else { return (0, 0) }
        var best = (score: 0.0, lag: 0)
        for lag in stride(from: -1_760, through: 1_920, by: 40) {
            let start = boundary - width - lag
            guard start >= 0, start + width <= reference.count else { continue }
            var dot = 0.0
            var energy = 0.0
            for index in 0..<width {
                let near = Double(microphone[microphone.count - width + index])
                let far = Double(reference[start + index])
                dot += near * far
                energy += far * far
            }
            if energy > 640 * 100 * 100 {
                let score = abs(dot) / sqrt(micEnergy * energy)
                if score > best.score { best = (score, lag) }
            }
        }
        return best
    }

    static func pcm16(_ sample: Float) -> Int16 {
        Int16(max(-32768, min(32767, Int((sample.isFinite ? sample : 0) * 32767))))
    }

    /// Reuse the existing reference-activity criterion for paired training.
    /// The conversion to Int16 happens before Speex, so compare in that same
    /// scale rather than introducing a second acoustic threshold.
    static func hasEnergeticReference(_ frame: [Int16]) -> Bool {
        guard !frame.isEmpty else { return false }
        let threshold = 0.005 * 32767.0
        let minimumEnergy = threshold * threshold * Double(frame.count)
        let energy = frame.reduce(0.0) { total, sample in
            total + Double(sample) * Double(sample)
        }
        return energy > minimumEnergy
    }

    /// Acoustic replay: far speech reflects into the microphone two frames
    /// later; a separate near voice overlaps for the last half. The test fails
    /// if the echo remains or double-talk loses the local speaker. It executes
    /// the exact production processor and rendered-reference entry point.
    static func runReplaySelfTest() -> (Bool, String) {
        if AppRuntimeEnvironment.isSelfTestActive && CommandLine.arguments.contains(
            "--acoustic-active-reference-accounting") {
            return runActiveReferenceAccountingSelfTest()
        }
        let processor = AcousticEchoProcessor()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
            channels: 1, interleaved: false
        ) else { return (false, "ECHO_FAILED: no PCM format") }
        var rawEcho: Double = 0
        var cleanedEcho: Double = 0
        var rawNear: Double = 0
        var cleanedNear: Double = 0
        let totalFrames = 500
        for frame in 0..<totalFrames {
            guard let far = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                  let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                  let f = far.floatChannelData?[0], let m = mic.floatChannelData?[0]
            else { return (false, "ECHO_FAILED: no PCM buffers") }
            far.frameLength = 160
            mic.frameLength = 160
            for index in 0..<160 {
                let sample = frame * 160 + index
                func signal(_ time: Int) -> Float {
                    Float(0.16 * sin(Double(time) * 2 * .pi * 277 / 16_000)
                          + 0.09 * sin(Double(time) * 2 * .pi * 631 / 16_000))
                }
                f[index] = signal(sample)
                let echo = sample >= 320 ? signal(sample - 320) * 0.45 : 0
                let near = frame >= 250
                    ? Float(0.11 * sin(Double(sample) * 2 * .pi * 419 / 16_000)) : 0
                m[index] = echo + near
            }
            processor.feedRendered(far)
            let result = processor.process(AudioChunk(buffer: mic)).buffer
            guard let cleaned = result.floatChannelData?[0] else {
                return (false, "ECHO_FAILED: no processed samples")
            }
            if frame >= 125 && frame < 245 {
                for index in 0..<160 {
                    rawEcho += Double(m[index] * m[index])
                    cleanedEcho += Double(cleaned[index] * cleaned[index])
                }
            }
            if frame >= 375 && frame < 495 {
                for index in 0..<160 {
                    rawNear += Double(m[index] * m[index])
                    cleanedNear += Double(cleaned[index] * cleaned[index])
                }
            }
        }
        let echoRatio = sqrt(cleanedEcho / max(rawEcho, 1e-12))
        let nearRatio = sqrt(cleanedNear / max(rawNear, 1e-12))
        let passed = echoRatio < 0.8 && nearRatio > 0.22
        let detail = String(format: "echo residual %.2f, double-talk output %.2f", echoRatio, nearRatio)
        return (passed, "ECHO_\(passed ? "OK" : "FAILED"): \(detail)")
    }








}
