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
}
