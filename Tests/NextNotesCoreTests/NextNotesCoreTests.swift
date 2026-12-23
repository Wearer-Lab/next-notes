import Foundation
import Testing
@testable import NextNotesCore

@Suite("NextNotesCore Architecture & Runtime Contracts")
struct NextNotesCoreTests {
    private struct MockFileEntry: Sendable, Equatable {
        let path: String
        let mtime: Double
        let size: Int64
    }

    @Test("FileIndexDiffer skips unchanged rows and classifies inserts, updates, and deletes")
    func fileIndexIncrementalDiff() {
        let existing: [String: FileIndexFingerprint] = [
            "/docs/unchanged.md": FileIndexFingerprint(mtime: 100.0, size: 512),
            "/docs/modified_time.md": FileIndexFingerprint(mtime: 100.0, size: 512),
            "/docs/modified_size.md": FileIndexFingerprint(mtime: 100.0, size: 512),
            "/docs/deleted.md": FileIndexFingerprint(mtime: 90.0, size: 128),
        ]

        let scanned: [MockFileEntry] = [
            MockFileEntry(path: "/docs/unchanged.md", mtime: 100.0, size: 512),
            MockFileEntry(path: "/docs/modified_time.md", mtime: 105.0, size: 512),
            MockFileEntry(path: "/docs/modified_size.md", mtime: 100.0, size: 640),
            MockFileEntry(path: "/docs/new.md", mtime: 200.0, size: 1024),
        ]

        let diff = FileIndexDiffer.diff(
            existing: existing,
            scanned: scanned,
            path: \.path,
            fingerprint: { FileIndexFingerprint(mtime: $0.mtime, size: $0.size) }
        )

        #expect(diff.unchangedCount == 1)
        #expect(diff.pathsToDelete == ["/docs/deleted.md"])
        #expect(diff.toInsert.map(\.path) == ["/docs/new.md"])
        #expect(diff.toUpdate.map(\.path) == ["/docs/modified_time.md", "/docs/modified_size.md"])
        #expect(diff.hasChanges)
    }

    @Test("FileIndexDiffer reports no changes when scan matches existing index")
    func fileIndexNoOpCrawl() {
        let existing: [String: FileIndexFingerprint] = [
            "/a.txt": FileIndexFingerprint(mtime: 1.0, size: 10),
            "/b.txt": FileIndexFingerprint(mtime: 2.0, size: 20),
        ]
        let scanned = [
            MockFileEntry(path: "/a.txt", mtime: 1.0, size: 10),
            MockFileEntry(path: "/b.txt", mtime: 2.0, size: 20),
        ]

        let diff = FileIndexDiffer.diff(
            existing: existing,
            scanned: scanned,
            path: \.path,
            fingerprint: { FileIndexFingerprint(mtime: $0.mtime, size: $0.size) }
        )

        #expect(!diff.hasChanges)
        #expect(diff.unchangedCount == 2)
        #expect(diff.pathsToDelete.isEmpty)
        #expect(diff.toInsert.isEmpty)
        #expect(diff.toUpdate.isEmpty)
    }

    @Test("BenchmarkEnginePolicy migrates pruned TTS engines and preserves fallback order")
    func voiceEngineMigrationAndFallback() {
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID(nil) == "phonon")
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID("") == "phonon")
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID("qwen") == "phonon")
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID("kokoro") == "phonon")
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID("pocket") == "pocket")
        #expect(BenchmarkEnginePolicy.normalizedVoiceEngineID("apple") == "apple")

        #expect(BenchmarkEnginePolicy.voiceFallbackChain(preferred: "phonon") == ["phonon", "pocket", "apple"])
        #expect(BenchmarkEnginePolicy.voiceFallbackChain(preferred: "qwen") == ["phonon", "pocket", "apple"])
        #expect(BenchmarkEnginePolicy.voiceFallbackChain(preferred: "pocket") == ["pocket", "phonon", "apple"])
    }

    @Test("VoiceTurnPolicyCore protects borderline question tails while committing confident turns fast")
    func voiceTurnQuestionTailProtection() {
        // High confidence (>= 0.65) commits immediately at 200 ms.
        #expect(VoiceTurnPolicyCore.decide(
            quiet: 0.20, probability: 0.80, inferencePending: false,
            modelAvailable: true, transcriptReady: true, legacyEligible: false
        ) == .complete)

        // Borderline question probability (0.50..<0.65) waits at 200 ms and commits at 300 ms.
        #expect(VoiceTurnPolicyCore.decide(
            quiet: 0.20, probability: 0.56, inferencePending: false,
            modelAvailable: true, transcriptReady: true, legacyEligible: false
        ) == .wait)
        #expect(VoiceTurnPolicyCore.decide(
            quiet: 0.30, probability: 0.56, inferencePending: false,
            modelAvailable: true, transcriptReady: true, legacyEligible: false
        ) == .complete)

        // Post-speech tail margin requires 160 ms (2,560 samples) when available.
        #expect(VoiceTurnPolicyCore.requiredCoverageSample(speechEnd: 16_000, endSample: 20_000) == 18_560)
        #expect(VoiceTurnPolicyCore.requiredCoverageSample(speechEnd: 16_000, endSample: 17_000) == 17_000)
    }

    @Test("LayoutBudgetPolicy enforces hard 400 ms ceiling")
    func layoutBudgetCeiling() {
        #expect(LayoutBudgetPolicy.boundedWaitMilliseconds(requestedMs: 6000, spentMs: 500, graceMs: 500) == 400)
        #expect(LayoutBudgetPolicy.boundedWaitMilliseconds(requestedMs: 300, spentMs: 100, graceMs: 150) == 200)
    }

    @Test("TurnAudioChunkGuard drops stale chunks immediately on barge-in")
    func turnAudioChunkGuard() {
        var guardState = TurnAudioChunkGuard()
        guardState.bind(turnID: 42)
        #expect(guardState.shouldPlay(chunkTurnID: 42))
        #expect(!guardState.shouldPlay(chunkTurnID: 41))
        guardState.invalidateForBargeIn()
        #expect(!guardState.shouldPlay(chunkTurnID: 42))
    }

    @Test("PCMResampler accurately resamples 16 kHz <-> 24 kHz and roundtrips PCM16LE")
    func pcmResamplerAndCodec() {
        let input16k = (0..<160).map { Float(sin(2.0 * Double.pi * Double($0) / 16.0)) * 0.5 }
        let up24k = PCMResampler.resampleFloat32(input16k, fromRate: 16_000, toRate: 24_000)
        #expect(up24k.count == 240)
        let pcm16 = PCMResampler.float32ToPCM16LE(up24k)
        #expect(pcm16.count == 480)
        let decoded = PCMResampler.pcm16LEToFloat32(pcm16)
        #expect(decoded.count == 240)
        let maxErr = zip(up24k, decoded).map { abs($0 - $1) }.max() ?? 1.0
        #expect(maxErr < 0.001)
    }
}
