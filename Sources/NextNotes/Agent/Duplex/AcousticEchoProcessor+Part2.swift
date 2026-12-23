import AVFoundation
import Foundation
import SpeexEcho

extension AcousticEchoProcessor {
    /// Evaluation-only accounting probe. It deliberately uses the same
    /// production `feedRendered` and `process` entry points, but no devices,
    /// models, or synthetic route changes. The three cases catch idle source
    /// silence, a stopped graph's tail being resurrected by silence, and sparse
    /// reference underflow being counted as adaptation.
    static func runActiveReferenceAccountingSelfTest() -> (Bool, String) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16_000, channels: 1,
                                         interleaved: false) else {
            return (false, "ECHO_ACTIVE_REFERENCE_FAILED: PCM format unavailable")
        }

        func buffer(_ sample: (Int) -> Float) -> AVAudioPCMBuffer? {
            guard let result = AVAudioPCMBuffer(pcmFormat: format,
                                                frameCapacity: 160),
                  let samples = result.floatChannelData?[0] else { return nil }
            result.frameLength = 160
            for index in 0..<160 { samples[index] = sample(index) }
            return result
        }

        func rms(_ buffer: AVAudioPCMBuffer) -> Double {
            guard let samples = buffer.floatChannelData?[0] else { return 0 }
            var squares = 0.0
            for index in 0..<Int(buffer.frameLength) {
                squares += Double(samples[index] * samples[index])
            }
            return sqrt(squares / Double(max(1, Int(buffer.frameLength))))
        }

        func near(_ frame: Int) -> Float {
            let sample = frame * 160
            return Float(0.12 * sin(Double(sample) * 2 * .pi * 419 / 16_000))
        }

        // Case 1: an idle source graph emits zero placeholders for over two
        // seconds. It must not become an active reference or train the filter.
        let startup = AcousticEchoProcessor()
        var startupInput = 0.0
        var startupOutput = 0.0
        for frame in 0..<240 {
            guard let zero = buffer({ _ in 0 }),
                  let microphone = buffer({ index in
                      Float(0.12 * sin(Double(frame * 160 + index)
                                      * 2 * .pi * 419 / 16_000))
                  }) else {
                return (false, "ECHO_ACTIVE_REFERENCE_FAILED: startup buffers")
            }
            startup.feedRendered(zero)
            let inputRMS = rms(microphone)
            let output = startup.process(AudioChunk(buffer: microphone)).buffer
            if frame >= 40 {
                startupInput += inputRMS
                startupOutput += rms(output)
            }
        }
        let startupEvidence = startup.evidenceSnapshot()
        let startupReference = startup.referenceSnapshot()
        let startupAccounting = startup.activeReferenceAccountingSnapshot()
        let startupGain = startupOutput / max(startupInput, 1e-9)
        let startupPass = startupReference.frames > 32_000
            && startupAccounting.adapted == 0
            && !startupEvidence.aecProcessed && startupGain > 0.9

        // Case 2: after a real reference and stopPlayback, later zero render
        // buffers must not clear the tail or reopen the stopped graph. The
        // final near window is after the fixed tail has been consumed.
        let stopped = AcousticEchoProcessor()
        for frame in 0..<80 {
            guard let far = buffer({ index in
                let sample = frame * 160 + index
                return Float(0.16 * sin(Double(sample) * 2 * .pi * 277 / 16_000)
                           + 0.09 * sin(Double(sample) * 2 * .pi * 631 / 16_000))
            }), let microphone = buffer({ _ in 0 }) else {
                return (false, "ECHO_ACTIVE_REFERENCE_FAILED: stop buffers")
            }
            stopped.feedRendered(far)
            _ = stopped.process(AudioChunk(buffer: microphone))
        }
        stopped.stopPlayback()
        var stoppedInput = 0.0
        var stoppedOutput = 0.0
        for frame in 0..<320 {
            guard let zero = buffer({ _ in 0 }),
                  let microphone = buffer({ _ in near(frame) }) else {
                return (false, "ECHO_ACTIVE_REFERENCE_FAILED: stopped-tail buffers")
            }
            stopped.feedRendered(zero)
            let inputRMS = rms(microphone)
            let output = stopped.process(AudioChunk(buffer: microphone)).buffer
            if frame >= 80 {
                stoppedInput += inputRMS
                stoppedOutput += rms(output)
            }
        }
        let stoppedEvidence = stopped.evidenceSnapshot()
        let stoppedAccounting = stopped.activeReferenceAccountingSnapshot()
        let stoppedGain = stoppedOutput / max(stoppedInput, 1e-9)
        let stoppedPass = !stoppedEvidence.recentReference
            && stoppedAccounting.adapted <= 12_800 && stoppedGain > 0.9

        // Case 3: a sparse render stream with zero placeholders and genuine
        // queue underflow must train only on the energetic paired frames.
        let sparse = AcousticEchoProcessor()
        var sparseInput = 0.0
        var sparseOutput = 0.0
        var sparseUnderflowSeen = false
        for frame in 0..<360 {
            if frame % 6 == 0 {
                guard let far = buffer({ index in
                    let sample = frame * 160 + index
                    return Float(0.16 * sin(Double(sample) * 2 * .pi * 277 / 16_000)
                               + 0.09 * sin(Double(sample) * 2 * .pi * 631 / 16_000))
                }) else {
                    return (false, "ECHO_ACTIVE_REFERENCE_FAILED: sparse far buffer")
                }
                sparse.feedRendered(far)
            } else if frame % 6 != 5 {
                guard let zero = buffer({ _ in 0 }) else {
                    return (false, "ECHO_ACTIVE_REFERENCE_FAILED: sparse zero buffer")
                }
                sparse.feedRendered(zero)
            }
            guard let microphone = buffer({ _ in near(frame) }) else {
                return (false, "ECHO_ACTIVE_REFERENCE_FAILED: sparse mic buffer")
            }
            let inputRMS = rms(microphone)
            let output = sparse.process(AudioChunk(buffer: microphone)).buffer
            sparseUnderflowSeen = sparseUnderflowSeen
                || sparse.evidenceSnapshot().referenceUnderflow
            if frame >= 80 {
                sparseInput += inputRMS
                sparseOutput += rms(output)
            }
        }
        let sparseEvidence = sparse.evidenceSnapshot()
        let sparseAccounting = sparse.activeReferenceAccountingSnapshot()
        let sparseGain = sparseOutput / max(sparseInput, 1e-9)
        let sparsePass = sparseUnderflowSeen
            && sparseAccounting.adapted < 16_000
            && !sparseEvidence.aecProcessed && sparseGain > 0.9

        let passed = startupPass && stoppedPass && sparsePass
        let detail = String(format:
            "startup observed=%d adapted=%d gain=%.2f; stopped recent=%@ adapted=%d gain=%.2f; sparse underflow=%@ adapted=%d active=%@ gain=%.2f",
            startupReference.frames, startupAccounting.adapted, startupGain,
            stoppedEvidence.recentReference ? "true" : "false", stoppedAccounting.adapted,
            stoppedGain,
            sparseUnderflowSeen ? "true" : "false",
            sparseAccounting.adapted,
            sparseEvidence.aecProcessed ? "true" : "false", sparseGain)
        return (passed, "ECHO_ACTIVE_REFERENCE_\(passed ? "OK" : "FAILED"): \(detail)")
    }

    static func runStopTailSelfTest() -> (Bool, String) {
        let processor = AcousticEchoProcessor()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16_000, channels: 1,
                                         interleaved: false) else {
            return (false, "ECHO_TAIL_FAILED: PCM format unavailable")
        }
        func far(_ sample: Int) -> Float {
            guard sample >= 0, sample < 300 * 160 else { return 0 }
            return Float(0.18 * sin(Double(sample) * 2 * .pi * 317 / 16_000)
                       + 0.08 * sin(Double(sample) * 2 * .pi * 743 / 16_000))
        }
        var rawTail = 0.0
        var cleanTail = 0.0
        var nearEnergy = 0.0
        var nearOutputEnergy = 0.0
        var nearCross = 0.0
        var rawFrameEnergy = [Double](repeating: 0, count: 10)
        var cleanFrameEnergy = [Double](repeating: 0, count: 10)
        for frame in 0..<335 {
            guard let speaker = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                  let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                  let output = speaker.floatChannelData?[0],
                  let input = mic.floatChannelData?[0] else {
                return (false, "ECHO_TAIL_FAILED: PCM buffers unavailable")
            }
            speaker.frameLength = 160
            mic.frameLength = 160
            if frame == 300 { processor.stopPlayback() }
            for index in 0..<160 {
                let time = frame * 160 + index
                output[index] = far(time) * 0.7
                let echo = far(time - 320) * 0.48 + far(time - 725) * 0.18
                let near: Float = frame >= 309
                    ? Float(0.12 * sin(Double(time) * 2 * .pi * 419 / 16_000)) : 0
                input[index] = echo + near
            }
            if frame < 300 { processor.feedRendered(speaker) }
            let cleaned = processor.process(AudioChunk(buffer: mic)).buffer
            guard let values = cleaned.floatChannelData?[0] else {
                return (false, "ECHO_TAIL_FAILED: missing processed microphone")
            }
            for index in 0..<160 {
                let time = frame * 160 + index
                if frame >= 300 && frame < 305 {
                    rawTail += Double(input[index] * input[index])
                }
                if frame >= 300 && frame < 310 {
                    rawFrameEnergy[frame - 300] += Double(input[index] * input[index])
                    cleanFrameEnergy[frame - 300] += Double(values[index] * values[index])
                }
                // The fixed AEC frame plus Speex overlap/add frame delay
                // shift cleaned output by exactly 320 samples. Compare the
                // same acoustic interval, not two different transient spans.
                if frame >= 302 && frame < 307 {
                    cleanTail += Double(values[index] * values[index])
                }
                if frame >= 318 && frame < 330 {
                    let near = 0.12 * sin(Double(time - 320) * 2 * .pi * 419 / 16_000)
                    nearEnergy += near * near
                    nearOutputEnergy += Double(values[index] * values[index])
                    nearCross += near * Double(values[index])
                }
            }
        }
        let erle = 10 * log10(rawTail / max(cleanTail, 1e-12))
        let correlation = nearCross / sqrt(max(nearEnergy * nearOutputEnergy, 1e-12))
        let gain = nearCross / max(nearEnergy, 1e-12)
        let passed = rawTail > 0.01 && erle >= 10
            && correlation >= 0.7 && gain >= 0.45
        let frameLevels = zip(rawFrameEnergy, cleanFrameEnergy).map {
            String(format: "%.3f/%.3f", $0, $1)
        }.joined(separator: ",")
        return (passed, String(format:
            "ECHO_TAIL_%@: post-stop echo %.1f dB ERLE, near correlation %.2f, gain %.2f; frames raw/clean %@",
            passed ? "OK" : "FAILED", erle, correlation, gain, frameLevels))
    }

    static func runSpeechReplaySelfTest(farURL: URL, nearURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            let near = try AudioConversion.monoSamples(fromFileAt: nearURL, sampleRate: 16_000)
            guard far.count >= 96_000, near.count >= 96_000,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000, channels: 1,
                                             interleaved: false) else {
                return (false, "ECHO_SPEECH_FAILED: speech files must be at least six seconds")
            }
            let processor = AcousticEchoProcessor()
            let frames = min(far.count, near.count) / 160
            var echoEnergy = 0.0
            var residualEnergy = 0.0
            var nearEnergy = 0.0
            var nearOutputEnergy = 0.0
            var nearCross = 0.0
            var inputEchoEnergy = 0.0
            for frame in 0..<frames {
                guard let render = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let microphone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let output = render.floatChannelData?[0],
                      let input = microphone.floatChannelData?[0]
                else { return (false, "ECHO_SPEECH_FAILED: buffer allocation") }
                render.frameLength = 160
                microphone.frameLength = 160
                let halfway = frames / 2
                for index in 0..<160 {
                    let time = frame * 160 + index
                    output[index] = far[time] * 0.65
                    // Multi-tap speaker→room→microphone impulse response.
                    let echo = (time >= 320 ? far[time - 320] * 0.28 : 0)
                        + (time >= 571 ? far[time - 571] * 0.16 : 0)
                        + (time >= 1_083 ? far[time - 1_083] * 0.08 : 0)
                    input[index] = echo + (frame >= halfway ? near[time] * 0.55 : 0)
                }
                processor.feedRendered(render)
                let cleaned = processor.process(AudioChunk(buffer: microphone)).buffer
                guard let processed = cleaned.floatChannelData?[0] else {
                    return (false, "ECHO_SPEECH_FAILED: processed output missing")
                }
                // The cold-start raw preservation lasts the first second and
                // crosses to learned AEC over the second. Score the converged
                // far-only segment; the separate early test scores cold speech.
                guard frame >= max(210, frames / 4) else { continue }
                for index in 0..<160 {
                    let time = frame * 160 + index
                    if frame < halfway {
                        echoEnergy += Double(input[index] * input[index])
                        residualEnergy += Double(processed[index] * processed[index])
                    } else {
                        // AEC framing and Speex's spectral overlap/add
                        // postfilter each contribute one 160-sample frame.
                        let nearSample = Double(near[time - 320]) * 0.55
                        nearEnergy += nearSample * nearSample
                        nearOutputEnergy += Double(processed[index] * processed[index])
                        nearCross += Double(processed[index]) * nearSample
                        inputEchoEnergy += Double(input[index] * input[index])
                    }
                }
            }
            let erle = 10 * log10(echoEnergy / max(residualEnergy, 1e-12))
            let correlation = nearCross / sqrt(max(nearEnergy * nearOutputEnergy, 1e-12))
            let nearGain = nearCross / max(nearEnergy, 1e-12)
            let passed = erle >= 15 && correlation >= 0.7 && nearGain >= 0.45
                && nearOutputEnergy > inputEchoEnergy * 0.08
            return (passed, String(format:
                "ECHO_SPEECH_%@: echo ERLE %.1f dB, near correlation %.2f, near gain %.2f",
                passed ? "OK" : "FAILED", erle, correlation, nearGain))
        } catch {
            return (false, "ECHO_SPEECH_FAILED: \(error.localizedDescription)")
        }
    }

    /// AEC3 evaluation-only replay. Measure a *separate near-only* processor's
    /// fixed latency first, then use that exact lag for the mixed speech gate.
    /// There is no best-lag optimization against the double-talk output.
    static func runAEC3SpeechReplaySelfTest(farURL: URL, nearURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            let near = try AudioConversion.monoSamples(fromFileAt: nearURL, sampleRate: 16_000)
            let frames = min(far.count, near.count) / 160
            guard frames >= 600,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000, channels: 1,
                                             interleaved: false) else {
                return (false, "ECHO_AEC3_SPEECH_FAILED: six-second far/near WAVs required")
            }
            func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
                guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let output = result.floatChannelData?[0] else { return nil }
                result.frameLength = 160
                for index in 0..<160 { output[index] = samples[index] }
                return result
            }
            let nearOnly = AcousticEchoProcessor()
            guard nearOnly.backendName == "aec3-evaluation", nearOnly.backendAvailable else {
                return (false, "ECHO_AEC3_SPEECH_FAILED: AEC3 evaluation bridge unavailable")
            }
            var isolated = [Float]()
            for frame in 0..<min(frames, 400) {
                guard let silentFar = buffer([Float](repeating: 0, count: 160)),
                      let mic = buffer((0..<160).map { near[frame * 160 + $0] * 0.55 })
                else { return (false, "ECHO_AEC3_SPEECH_FAILED: near-only PCM") }
                // Run the *same* AEC3 reverse-stream schedule as the mixed
                // experiment. Omitting it changes the engine's internal
                // capture latency, producing a deceptively perfect but wrong
                // near-only lag for double-talk comparison.
                nearOnly.feedRendered(silentFar)
                let outputBuffer = nearOnly.process(AudioChunk(buffer: mic)).buffer
                guard let output = outputBuffer.floatChannelData?[0] else {
                    return (false, "ECHO_AEC3_SPEECH_FAILED: near-only output")
                }
                isolated.append(contentsOf: (0..<160).map { output[$0] })
            }
            let lo = 8_000
            let hi = min(isolated.count - 480, 48_000)
            guard hi > lo else { return (false, "ECHO_AEC3_SPEECH_FAILED: near-only interval") }
            let isolatedEnergy = (lo..<hi).reduce(0.0) {
                $0 + Double(isolated[$1] * isolated[$1])
            }
            let latency = (0...480).max { a, b in
                func score(_ lag: Int) -> Double {
                    (lo..<hi).reduce(0.0) {
                        $0 + Double(isolated[$1] * near[$1 - lag])
                    }
                }
                return score(a) < score(b)
            } ?? 0
            let nearSourceEnergy = (lo..<hi).reduce(0.0) {
                $0 + pow(Double(near[$1 - latency]) * 0.55, 2)
            }
            let nearOnlyGain = (lo..<hi).reduce(0.0) {
                $0 + Double(isolated[$1] * near[$1 - latency]) * 0.55
            } / max(nearSourceEnergy, 1e-12)
            let nearOnlyCorrelation = nearOnlyGain * sqrt(nearSourceEnergy
                / max(isolatedEnergy, 1e-12))

            func onset(_ samples: [Float]) -> Int {
                for index in stride(from: 0, through: samples.count - 320, by: 160) {
                    let energy = samples[index..<(index + 320)].reduce(0.0) {
                        $0 + Double($1 * $1)
                    }
                    if sqrt(energy / 320) > 0.025 { return index }
                }
                return 0
            }
            let farStart = onset(far)
            let nearStart = onset(near)
            guard far.count >= farStart + 16_000, near.count >= nearStart + 16_000 else {
                return (false, "ECHO_AEC3_SPEECH_FAILED: early spoken onset unavailable")
            }
            let early = AcousticEchoProcessor()
            var firstIndependentFrame: Int?
            var earlyEnergy = 0.0
            var earlyOutput = 0.0
            var earlyCross = 0.0
            for frame in 0..<100 {
                let time = frame * 160
                let rendered = (0..<160).map { far[farStart + time + $0] * 0.65 }
                let micSamples: [Float] = (0..<160).map { index in
                    let sample = time + index
                    let echo = sample >= 320
                        ? far[farStart + sample - 320] * 0.28 : 0
                    return echo + near[nearStart + sample] * 0.55
                }
                guard let speaker = buffer(rendered), let mic = buffer(micSamples) else {
                    return (false, "ECHO_AEC3_SPEECH_FAILED: early PCM")
                }
                early.feedRendered(speaker)
                let result = early.process(AudioChunk(buffer: mic)).buffer
                if firstIndependentFrame == nil,
                   early.evidenceSnapshot().independentNearCandidate {
                    firstIndependentFrame = frame
                }
                guard let output = result.floatChannelData?[0] else {
                    return (false, "ECHO_AEC3_SPEECH_FAILED: early output")
                }
                if frame >= 4 && frame < 14 {
                    for index in 0..<160 {
                        let sample = time + index - latency
                        let voice = Double(near[nearStart + sample]) * 0.55
                        earlyEnergy += voice * voice
                        earlyOutput += Double(output[index] * output[index])
                        earlyCross += voice * Double(output[index])
                    }
                }
            }
            let earlyCorrelation = earlyCross
                / sqrt(max(earlyEnergy * earlyOutput, 1e-12))
            let earlyGain = earlyCross / max(earlyEnergy, 1e-12)

            let processor = AcousticEchoProcessor()
            var rawEcho = 0.0
            var cleanedEcho = 0.0
            var nearEnergy = 0.0
            var nearOutput = 0.0
            var nearCross = 0.0
            for frame in 0..<frames {
                let time = frame * 160
                let rendered = (0..<160).map { far[time + $0] * 0.65 }
                let micSamples: [Float] = (0..<160).map { index in
                    let sample = time + index
                    let echo = (sample >= 320 ? far[sample - 320] * 0.28 : 0)
                        + (sample >= 571 ? far[sample - 571] * 0.16 : 0)
                        + (sample >= 1_083 ? far[sample - 1_083] * 0.08 : 0)
                    return echo + (frame >= frames / 2 ? near[sample] * 0.55 : 0)
                }
                guard let speaker = buffer(rendered), let microphone = buffer(micSamples) else {
                    return (false, "ECHO_AEC3_SPEECH_FAILED: mixed PCM")
                }
                processor.feedRendered(speaker)
                let result = processor.process(AudioChunk(buffer: microphone)).buffer
                guard let output = result.floatChannelData?[0] else {
                    return (false, "ECHO_AEC3_SPEECH_FAILED: mixed output")
                }
                for index in 0..<160 {
                    let sample = time + index
                    if frame >= 220 && frame < frames / 2 - 20 {
                        rawEcho += Double(micSamples[index] * micSamples[index])
                        cleanedEcho += Double(output[index] * output[index])
                    } else if frame >= frames / 2 + 30 {
                        let voice = Double(near[sample - latency]) * 0.55
                        nearEnergy += voice * voice
                        nearOutput += Double(output[index] * output[index])
                        nearCross += voice * Double(output[index])
                    }
                }
            }
            let erle = 10 * log10(rawEcho / max(cleanedEcho, 1e-12))
            let correlation = nearCross / sqrt(max(nearEnergy * nearOutput, 1e-12))
            let gain = nearCross / max(nearEnergy, 1e-12)
            let passed = rawEcho > 0.01 && nearEnergy > 0.05
                && erle >= 15 && nearOnlyCorrelation >= 0.90
                && nearOnlyGain >= 0.70 && correlation >= 0.70 && gain >= 0.45
                && earlyEnergy > 0.05 && earlyCorrelation >= 0.70
                && earlyGain >= 0.45 && (firstIndependentFrame ?? 999) <= 10
            return (passed, String(format:
                "ECHO_AEC3_SPEECH_%@: fixed near-only lag %d samples; echo %.1f dB ERLE; near-only corr %.2f/gain %.2f; double-talk corr %.2f/gain %.2f; first100ms corr %.2f/gain %.2f, candidate %dms",
                passed ? "OK" : "FAILED", latency, erle,
                nearOnlyCorrelation, nearOnlyGain, correlation, gain,
                earlyCorrelation, earlyGain, (firstIndependentFrame ?? 999) * 10))
        } catch {
            return (false, "ECHO_AEC3_SPEECH_FAILED: \(error.localizedDescription)")
        }
    }

    /// Regression for SpeechAnalyzer choosing 16 kHz signed 16-bit input.
    /// Equal rate and channel count must not bypass Float32 Speex processing.
    static func runInt16ReplaySelfTest(farURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            guard far.count >= 80_000,
                  let floatFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                  sampleRate: 16_000, channels: 1,
                                                  interleaved: false),
                  let intFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                sampleRate: 16_000, channels: 1,
                                                interleaved: false) else {
                return (false, "ECHO_INT16_FAILED: 5-second WAV or PCM formats unavailable")
            }
            let processor = AcousticEchoProcessor()
            var raw = 0.0
            var clean = 0.0
            var convertedFrames = 0
            for frame in 0..<min(far.count / 160, 500) {
                guard let render = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: 160),
                      let microphone = AVAudioPCMBuffer(pcmFormat: intFormat, frameCapacity: 160),
                      let speaker = render.floatChannelData?[0],
                      let input = microphone.int16ChannelData?[0] else {
                    return (false, "ECHO_INT16_FAILED: buffer allocation")
                }
                render.frameLength = 160
                microphone.frameLength = 160
                for index in 0..<160 {
                    let time = frame * 160 + index
                    speaker[index] = far[time] * 0.65
                    let echo = (time >= 320 ? far[time - 320] * 0.28 : 0)
                        + (time >= 571 ? far[time - 571] * 0.16 : 0)
                        + (time >= 1_083 ? far[time - 1_083] * 0.08 : 0)
                    input[index] = pcm16(echo)
                }
                processor.feedRendered(render)
                let result = processor.process(AudioChunk(buffer: microphone)).buffer
                guard result.format.commonFormat == .pcmFormatInt16,
                      result.frameLength == 160,
                      let output = result.int16ChannelData?[0] else {
                    return (false, "ECHO_INT16_FAILED: processed format or frame count changed")
                }
                convertedFrames += Int(result.frameLength)
                if frame >= 240 {
                    for index in 0..<160 {
                        raw += pow(Double(input[index]) / 32768, 2)
                        clean += pow(Double(output[index]) / 32768, 2)
                    }
                }
            }
            let erle = 10 * log10(raw / max(clean, 1e-12))
            let passed = raw > 0.01 && convertedFrames == 80_000 && erle >= 10
            return (passed, String(format:
                "ECHO_INT16_%@: %.1f dB ERLE, %d converted samples",
                passed ? "OK" : "FAILED", erle, convertedFrames))
        } catch {
            return (false, "ECHO_INT16_FAILED: \(error.localizedDescription)")
        }
    }

    /// Cold first answer with no near speaker: acoustic echo must be removed
    /// before the one-second learned-filter clock matures. Otherwise the
    /// warm-up strategy merely protects barge-in by leaking the whole reply.
    static func runColdFarOnlySelfTest(farURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            guard far.count >= 32_000,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000, channels: 1,
                                             interleaved: false) else {
                return (false, "ECHO_COLD_FAILED: two-second far WAV required")
            }
            let processor = AcousticEchoProcessor()
            var raw = 0.0
            var cleaned = 0.0
            var falseNearChunks = 0
            for frame in 0..<150 {
                guard let speaker = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let rendered = speaker.floatChannelData?[0],
                      let input = mic.floatChannelData?[0] else {
                    return (false, "ECHO_COLD_FAILED: PCM buffers unavailable")
                }
                speaker.frameLength = 160
                mic.frameLength = 160
                for index in 0..<160 {
                    let time = frame * 160 + index
                    rendered[index] = far[time] * 0.65
                    input[index] = (time >= 320 ? far[time - 320] * 0.28 : 0)
                        + (time >= 571 ? far[time - 571] * 0.16 : 0)
                        + (time >= 1_083 ? far[time - 1_083] * 0.08 : 0)
                }
                processor.feedRendered(speaker)
                let output = processor.process(AudioChunk(buffer: mic)).buffer
                if processor.evidenceSnapshot().independentNearCandidate {
                    falseNearChunks += 1
                }
                guard let values = output.floatChannelData?[0] else {
                    return (false, "ECHO_COLD_FAILED: output unavailable")
                }
                if frame >= 10 && frame < 100 {
                    for index in 0..<160 {
                        raw += Double(input[index] * input[index])
                    }
                }
                if frame >= 12 && frame < 102 {
                    for index in 0..<160 {
                        cleaned += Double(values[index] * values[index])
                    }
                }
            }
            let erle = 10 * log10(raw / max(cleaned, 1e-12))
            let passed = raw > 0.01 && erle >= 8 && falseNearChunks == 0
            return (passed, String(format:
                "ECHO_COLD_%@: first-second ERLE %.1f dB, false-near %d chunks",
                passed ? "OK" : "FAILED", erle, falseNearChunks))
        } catch {
            return (false, "ECHO_COLD_FAILED: \(error.localizedDescription)")
        }
    }

    /// First-100-ms barge-in pressure test. Unlike the longer replay, the
    /// canceller has no seconds of far-only speech in which to adapt before a
    /// separate near speaker arrives. It judges preservation of the near voice
    /// early, not echo ERLE (the room filter has not converged yet).
    static func runEarlyDoubleTalkSelfTest(farURL: URL, nearURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            let near = try AudioConversion.monoSamples(fromFileAt: nearURL, sampleRate: 16_000)
            func onset(_ samples: [Float]) -> Int {
                guard samples.count > 8_000 else { return 0 }
                for index in stride(from: 0, through: samples.count - 320, by: 160) {
                    let rms = sqrt(samples[index..<(index + 320)].reduce(0.0) {
                        $0 + Double($1 * $1)
                    } / 320)
                    if rms > 0.025 { return index }
                }
                return 0
            }
            let farStart = onset(far)
            let nearStart = onset(near)
            guard far.count > farStart + 20_000, near.count > nearStart + 20_000,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000, channels: 1,
                                             interleaved: false) else {
                return (false, "ECHO_EARLY_FAILED: insufficient spoken PCM")
            }
            let processor = AcousticEchoProcessor()
            var nearEnergy = 0.0
            var outputEnergy = 0.0
            var cross = 0.0
            var firstIndependentFrame: Int?
            for frame in 0..<100 {
                guard let speaker = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let f = speaker.floatChannelData?[0],
                      let m = mic.floatChannelData?[0] else {
                    return (false, "ECHO_EARLY_FAILED: no buffers")
                }
                speaker.frameLength = 160
                mic.frameLength = 160
                for index in 0..<160 {
                    let time = frame * 160 + index
                    f[index] = far[farStart + time] * 0.65
                    let echo = time >= 320 ? far[farStart + time - 320] * 0.28 : 0
                    m[index] = echo + near[nearStart + time] * 0.55
                }
                processor.feedRendered(speaker)
                let cleaned = processor.process(AudioChunk(buffer: mic)).buffer
                if firstIndependentFrame == nil,
                   processor.evidenceSnapshot().independentNearCandidate {
                    firstIndependentFrame = frame
                }
                guard let values = cleaned.floatChannelData?[0] else {
                    return (false, "ECHO_EARLY_FAILED: no processed samples")
                }
                // Frames4–13 are the first 100ms of near speech after the
                // fixed 2-frame DSP latency. No best-lag fit is performed.
                if frame >= 4 && frame < 14 {
                    for index in 0..<160 {
                        let time = frame * 160 + index - 320
                        let nearSample = Double(near[nearStart + time]) * 0.55
                        nearEnergy += nearSample * nearSample
                        outputEnergy += Double(values[index] * values[index])
                        cross += Double(values[index]) * nearSample
                    }
                }
            }
            let correlation = cross / sqrt(max(nearEnergy * outputEnergy, 1e-12))
            let gain = cross / max(nearEnergy, 1e-12)
            let passed = nearEnergy > 0.05 && correlation >= 0.7 && gain >= 0.45
                && (firstIndependentFrame ?? 999) <= 10
            return (passed, String(format:
                "ECHO_EARLY_%@: first 100ms near correlation %.2f, gain %.2f, independent at %dms",
                passed ? "OK" : "FAILED", correlation, gain,
                (firstIndependentFrame ?? 999) * 10))
        } catch {
            return (false, "ECHO_EARLY_FAILED: \(error.localizedDescription)")
        }
    }

    /// Real speech stop-tail fixture. The older sine-wave stress probe remains
    /// separate: its 6 dB transient is an unresolved limit, not a green gate.
    /// This compares the same acoustic samples after the exact two-frame
    /// wrapper+Speex latency and checks a distinct spoken near voice after stop.
    static func runSpeechTailSelfTest(farURL: URL, nearURL: URL) -> (Bool, String) {
        do {
            let far = try AudioConversion.monoSamples(fromFileAt: farURL, sampleRate: 16_000)
            let near = try AudioConversion.monoSamples(fromFileAt: nearURL, sampleRate: 16_000)
            let totalFrames = far.count / 160
            guard totalFrames > 650, near.count > 8_000,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000, channels: 1,
                                             interleaved: false) else {
                return (false, "ECHO_SPEECH_TAIL_FAILED: fixtures too short")
            }
            let upper = min(600, totalFrames - 40)
            let stop = (250..<upper).max { left, right in
                func energy(_ frame: Int) -> Double {
                    far[((frame - 5) * 160)..<(frame * 160)].reduce(0.0) {
                        $0 + Double($1 * $1)
                    }
                }
                return energy(left) < energy(right)
            } ?? 350
            let nearStart = stride(from: 0, through: near.count - 320, by: 160)
                .first(where: { index in
                    sqrt(near[index..<(index + 320)].reduce(0.0) {
                        $0 + Double($1 * $1)
                    } / 320) > 0.025
                }) ?? 0
            guard near.count > nearStart + 4_500 else {
                return (false, "ECHO_SPEECH_TAIL_FAILED: near voice too short")
            }
            let processor = AcousticEchoProcessor()
            var rawEcho = 0.0
            var cleanEcho = 0.0
            var nearEnergy = 0.0
            var nearOutput = 0.0
            var nearCross = 0.0
            for frame in 0..<(stop + 35) {
                guard let render = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let mic = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
                      let speaker = render.floatChannelData?[0],
                      let input = mic.floatChannelData?[0] else {
                    return (false, "ECHO_SPEECH_TAIL_FAILED: PCM allocation")
                }
                render.frameLength = 160
                mic.frameLength = 160
                if frame == stop { processor.stopPlayback() }
                for index in 0..<160 {
                    let time = frame * 160 + index
                    speaker[index] = frame < stop ? far[time] * 0.65 : 0
                    var echo: Float = 0
                    let reflections: [(Int, Float)] = [(320, 0.28), (571, 0.16), (1_083, 0.08)]
                    for (delay, gain) in reflections {
                        if time >= delay && time - delay < stop * 160 {
                            echo += far[time - delay] * gain
                        }
                    }
                    let nearIndex = nearStart + time - (stop + 9) * 160
                    let voice = frame >= stop + 9 && nearIndex >= 0
                        && nearIndex < near.count ? near[nearIndex] * 0.55 : 0
                    input[index] = echo + voice
                }
                if frame < stop { processor.feedRendered(render) }
                let cleaned = processor.process(AudioChunk(buffer: mic)).buffer
                guard let values = cleaned.floatChannelData?[0] else {
                    return (false, "ECHO_SPEECH_TAIL_FAILED: no output")
                }
                for index in 0..<160 {
                    if frame >= stop && frame < stop + 5 {
                        rawEcho += Double(input[index] * input[index])
                    }
                    if frame >= stop + 2 && frame < stop + 7 {
                        cleanEcho += Double(values[index] * values[index])
                    }
                    if frame >= stop + 18 && frame < stop + 30 {
                        let source = nearStart + (frame - stop - 11) * 160 + index
                        let voice = Double(near[source]) * 0.55
                        nearEnergy += voice * voice
                        nearOutput += Double(values[index] * values[index])
                        nearCross += voice * Double(values[index])
                    }
                }
            }
            let erle = 10 * log10(rawEcho / max(cleanEcho, 1e-12))
            let correlation = nearCross / sqrt(max(nearEnergy * nearOutput, 1e-12))
            let gain = nearCross / max(nearEnergy, 1e-12)
            let passed = rawEcho > 0.01 && nearEnergy > 0.05
                && erle >= 10 && correlation >= 0.7 && gain >= 0.45
            return (passed, String(format:
                "ECHO_SPEECH_TAIL_%@: echo %.1f dB ERLE, near correlation %.2f, gain %.2f",
                passed ? "OK" : "FAILED", erle, correlation, gain))
        } catch {
            return (false, "ECHO_SPEECH_TAIL_FAILED: \(error.localizedDescription)")
        }
    }
}
