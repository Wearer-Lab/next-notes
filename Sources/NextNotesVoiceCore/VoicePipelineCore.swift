import Foundation

/// Pure-Swift core policies and DSP utilities for Roadmap 02 (Voice, Full-Duplex Audio & Dictation).
/// Kept free of AppKit / AVFoundation / CoreML so unit tests compile and run cleanly in `NextNotesCore`.
public enum VoiceTurnPolicyCore {
    public enum Decision: String, Sendable, Equatable {
        case wait
        case complete
        case fallback
    }

    /// 160 ms at 16 kHz — post-speech acoustic decay tail required from the streaming ASR decoder
    /// before committing a semantic endpoint so rising-intonation question tails are never clipped.
    public static let decoderTailMarginSamples: Int64 = 2_560

    /// Borderline probability settle window (300 ms) vs. high-confidence instant commit (200 ms).
    public static let highConfidenceThreshold: Float = 0.65
    public static let completeThreshold: Float = 0.50
    public static let fastQuietSeconds: Double = 0.20
    public static let borderlineQuietSeconds: Double = 0.30
    public static let incompleteMaxQuietSeconds: Double = 5.0

    public static func requiredCoverageSample(speechEnd: Int64, endSample: Int64) -> Int64 {
        min(endSample, speechEnd + decoderTailMarginSamples)
    }

    public static func decide(
        quiet: Double,
        probability: Float?,
        inferencePending: Bool,
        modelAvailable: Bool,
        transcriptReady: Bool,
        legacyEligible: Bool
    ) -> Decision {
        guard transcriptReady, quiet >= fastQuietSeconds else { return .wait }
        if let probability {
            if probability >= highConfidenceThreshold {
                return .complete
            }
            if probability >= completeThreshold {
                return quiet >= borderlineQuietSeconds ? .complete : .wait
            }
            return quiet >= incompleteMaxQuietSeconds ? .fallback : .wait
        }
        if modelAvailable && inferencePending { return .wait }
        return legacyEligible ? .fallback : .wait
    }
}

/// Enforces Roadmap 02 V3.1: hard 400 ms budget on post-cleanup layout planning
/// with instant deterministic fallback.
public enum LayoutBudgetPolicy {
    public static let maxWaitMilliseconds: Int = 400

    public static func boundedWaitMilliseconds(requestedMs: Int, spentMs: Int, graceMs: Int) -> Int {
        let remaining = max(0, requestedMs - max(0, spentMs))
        let desired = max(remaining, max(0, graceMs))
        return min(desired, maxWaitMilliseconds)
    }
}

/// Gradbot-style TurnID binding for TTS audio chunks (Roadmap 02 V2.4).
/// Every audio chunk is tagged with the TurnID that produced it; barge-in increments
/// or clears the active turn so stale audio chunks are dropped immediately.
public struct TurnAudioChunkGuard: Sendable, Equatable {
    public private(set) var activeTurnID: UInt64?

    public init(activeTurnID: UInt64? = nil) {
        self.activeTurnID = activeTurnID
    }

    public mutating func bind(turnID: UInt64?) {
        activeTurnID = turnID
    }

    public mutating func invalidateForBargeIn() {
        activeTurnID = nil
    }

    public func shouldPlay(chunkTurnID: UInt64?) -> Bool {
        guard let activeTurnID else { return chunkTurnID == nil }
        guard let chunkTurnID else { return true }
        return chunkTurnID == activeTurnID
    }
}

/// Lightweight, allocation-minimal linear PCM resampler for 16 kHz ↔ 24 kHz ↔ 48 kHz
/// audio transport (Cloud Realtime WebSocket frontend & Bluetooth/process-tap parity).
public enum PCMResampler {
    public static func resampleFloat32(_ input: [Float], fromRate: Double, toRate: Double) -> [Float] {
        guard !input.isEmpty, fromRate > 0, toRate > 0 else { return [] }
        if abs(fromRate - toRate) < 1e-6 { return input }
        let ratio = fromRate / toRate
        let outCount = max(1, Int((Double(input.count) / ratio).rounded()))
        var output = [Float](repeating: 0, count: outCount)
        let lastIndex = input.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx = min(lastIndex, Int(srcPos))
            let nextIdx = min(lastIndex, idx + 1)
            let frac = Float(srcPos - Double(idx))
            let a = input[idx].isFinite ? input[idx] : 0
            let b = input[nextIdx].isFinite ? input[nextIdx] : 0
            output[i] = a + (b - a) * frac
        }
        return output
    }

    public static func float32ToPCM16LE(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample.isFinite ? sample : 0))
            let scaled = Int16((clamped * 32767.0).rounded())
            var le = scaled.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func pcm16LEToFloat32(_ data: Data) -> [Float] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let value = Int16(littleEndian: ptr[i])
                output[i] = Float(value) / 32768.0
            }
        }
        return output
    }
}
