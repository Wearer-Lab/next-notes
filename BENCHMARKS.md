# Next Notes — Benchmark Ledger & Engine ADR

**Updated:** 2026-12-23  
**Reference Hardware:** 16 GB / 256 GB Apple Silicon MacBook Air (M2–M3) with ASR + voice running concurrently  
**Benchmark Harness:** `Benchmarks/BenchmarksHarness/` (standalone non-shipping Swift package — never linked into `Next Notes.app`)

## Locked Engine Architecture (ADR 01)

| Modality | Shipping Default | Primary Neural Fallback | Zero-Download Emergency Fallback | Pruned from Shipping Binary |
|---|---|---|---|---|
| **ASR** | **Phonon-2 CoreML** (EN: 466× RTF, 99.26% acc, 5.25 ms final) + **Voz CoreML** (Multi: 375× RTF, 28/58 ms final) | **Parakeet v3** (`FluidAudio`: FR 90.1% acc & meeting diarization) | Apple `SpeechTranscriber` | `mlx-audio-swift` (`Qwen3-ASR`), `Parakeet Redux`, `Whistle` (80.1% FR acc) |
| **TTS** | **Phonon31m** (`xn-ptts` 0.4.0: 7.8 ms warm PCM, 8.3 ms first after prep, 45 ms render, 264 ms acoustic) | **PocketTTS-int8** (`FluidAudio`: 59 ms warm PCM, 293 ms acoustic, 30/30 quiet) | Apple `AVSpeechSynthesizer` (1,039 ms cold first PCM) | `mlx-audio-swift` (`Qwen3-TTS`: 2,709 ms PCM, 4.64 GB peak RAM), `Kokoro` |
| **Local LLM / Cleanup** | **MiniCPM5-2B Q4_K_M** (`LlamaFramework` Metal: 0.59 s cleanup, 42.2 tok/s under ASR overlap) | User-selected GGUF via `LlamaFramework` | Apple `FoundationModels` (3.03 s cleanup, 14/14 failed typed layout) | `Qwen3.5-4B` (8.58 s), `Gemma 4 E4B` (2.6–8.5 s) as defaults |

## Architecture & Runtime Optimization Targets

| Metric | Pre-Optimization Baseline | Target | Status |
|---|---|---|---|
| Clean release build / compiler RAM | 922–1,060 s / 3–5 GB | < 120 s / < 2 GB | `mlx-audio-swift` & 270 self-test files pruned from release |
| Cold launch to interactive / passive RAM | 21.5 s / 889–894 MB | < 200 ms / < 250 MB | 4-stage post-first-frame deferred bootstrap implemented |
| File index crawl disk writes | 2.15 GB / 178 s | < 10 MB / < 2 s | Incremental `(path, mtime, size)` SQLite diff implemented |
| Meeting post-stop PCM memory | ~230 MB/hr/channel | ~2 MB bounded | Streaming `MeetingFileSampleSource` promoted to production |
| Shipping `*SelfTest*` files in release | 298 files (118,311 LOC) | 0 | Gated behind `#if DEBUG || NEXTNOTES_SELFTEST` |

## Running Future Bake-Offs

```bash
cd Benchmarks/BenchmarksHarness
swift build
swift run BenchmarksHarness
```
