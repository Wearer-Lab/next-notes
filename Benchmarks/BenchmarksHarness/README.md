# BenchmarksHarness (Non-Shipping)

Standalone SwiftPM package for evaluating candidate ASR, TTS, and local LLM engines head-to-head without linking experimental or losing ML frameworks into `Next Notes.app`.

## Standing Rule
- **Never** add experimental or bake-off dependencies (`mlx-audio-swift`, `Kokoro`, `Whistle`, `Parakeet Redux`, etc.) to the root `Package.swift`.
- Add candidate packages to `Benchmarks/BenchmarksHarness/Package.swift`, run reproducible trials, record results under `Benchmarks/runs/`, and promote only verified winners into the shipping app.

## Usage
```bash
cd Benchmarks/BenchmarksHarness
swift run benchmarks-harness --summary
```
