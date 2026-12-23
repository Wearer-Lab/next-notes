import Foundation

/// Entry point for the standalone multi-engine benchmark harness.
/// Keeps experimental ML dependencies completely isolated from the shipping `NextNotes` target.
@main
struct BenchmarksHarnessCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") || args.isEmpty {
            print("""
            BenchmarksHarness — Standalone multi-engine bake-off runner (non-shipping)

            Usage:
              swift run benchmarks-harness --summary     Print locked benchmark winners (ADR 01)
              swift run benchmarks-harness --list-runs   List recorded benchmark runs in Benchmarks/runs/

            Add candidate ML packages to Benchmarks/BenchmarksHarness/Package.swift to evaluate
            new ASR, TTS, or local LLM engines without linking them into Next Notes.app.
            """)
            return
        }

        if args.contains("--summary") {
            print("""
            Locked Shipping Winners (ADR 01 — 16 GB Apple Silicon):
              ASR:       Phonon-2 CoreML (EN) + Voz CoreML (Multi) | Fallback: Parakeet v3 | Emergency: Apple SpeechTranscriber
              TTS:       Phonon31m (xn-ptts) | Fallback: PocketTTS-int8 | Emergency: Apple AVSpeechSynthesizer
              Local LLM: MiniCPM5-2B Q4_K_M (LlamaFramework Metal) | Emergency: Apple FoundationModels
            """)
            return
        }

        if args.contains("--list-runs") {
            let fm = FileManager.default
            let runsPath = URL(fileURLWithPath: fm.currentDirectoryPath)
                .appendingPathComponent("Benchmarks/runs", isDirectory: true)
            let entries = (try? fm.contentsOfDirectory(atPath: runsPath.path))?.sorted() ?? []
            if entries.isEmpty {
                print("No runs found at \(runsPath.path)")
            } else {
                for entry in entries { print(entry) }
            }
            return
        }

        fputs("Unknown arguments: \(args.joined(separator: " "))\nRun with --help for usage.\n", stderr)
        exit(2)
    }
}
