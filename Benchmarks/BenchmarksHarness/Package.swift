// swift-tools-version: 6.0
import PackageDescription

/// Standalone non-shipping benchmark harness for multi-engine ASR, TTS, and LLM bake-offs.
///
/// Standing Rule (ADR 01): Experimental or losing ML frameworks (e.g., `mlx-audio-swift`,
/// `Kokoro`, `Whistle`, `Parakeet Redux`, alternative GGUF/CoreML candidates) live here
/// and are NEVER linked into `Next Notes.app`.
let package = Package(
    name: "BenchmarksHarness",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "benchmarks-harness", targets: ["BenchmarksHarness"]),
    ],
    dependencies: [
        // Add experimental or candidate engine packages here for head-to-head bake-offs.
        // Example:
        // .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", revision: "a3f66a67"),
    ],
    targets: [
        .executableTarget(
            name: "BenchmarksHarness",
            path: "Sources/BenchmarksHarness"
        ),
    ]
)
