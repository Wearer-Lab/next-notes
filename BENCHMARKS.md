# Next Notes — Benchmark Ledger

> **Auto-generated** by `Scripts/generate-benchmarks-md.py` from `Benchmarks/runs/*.json`.
> Do not hand-edit this file; re-run `python3 Scripts/generate-benchmarks-md.py` after adding or updating benchmark runs.

## Benchmark-Locked Shipping Engines (ADR 01)

| Role | Locked Engine | Policy |
| --- | --- | --- |
| ASR (English primary) | Phonon-2 (`phonon`) | Default EN live & file transcription |
| ASR (Multilingual) | Voz (`voz`) | Default non-English / multilingual ASR |
| TTS (Default) | Phonon31m (`phonon31m`) | Default local neural speech synthesis |
| TTS (Fallback) | PocketTTS (`pockettts`) | Secondary local neural TTS fallback |
| Local LLM | MiniCPM5-2B (Metal Q4) | Default on-device cleanup & agent model |
| Emergency Fallback | Apple Speech / AVSpeech / FM | Zero-download fallback only (never primary) |

## Recorded Benchmark Runs Summary

Total recorded benchmark runs: **89** across **8** categories.

| Category | Runs | Latest Run Date |
| --- | ---: | --- |
| `agent` | 1 | 2026-10-08 |
| `asr` | 33 | 2026-10-22 |
| `dictation` | 6 | 2026-10-07 |
| `meetings` | 1 | 2026-10-13 |
| `models` | 7 | 2026-10-22 |
| `tts` | 30 | 2026-10-23 |
| `voice` | 10 | 2026-10-23 |
| `workflows` | 1 | 2026-10-01 |

## Category: `agent`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-08 | `2026-10-08-agent-acceptance` | partial | Agent quality, voice and model workload audit | Quick 9–10/10; full 25/30 and 23/30; owner 8/9. Full acceptance remains open. |

## Category: `asr`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-22 | `2026-10-22-asr-whistle` | measured | Whistle | English 150.2× throughput, 5.15% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-voz` | measured | Voz (CoreML CLI) | English 375.3× throughput, 3.68% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-ultra` | measured | Parakeet Ultra (CoreML) | English 256.1× throughput, 4.41% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-signed-app-whistle` | measured | Whistle signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-voz` | measured | Voz signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-ultra` | measured | Parakeet Ultra signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-redux` | measured | Parakeet Redux signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-qwen-17b` | measured | Qwen3-ASR 1.7B signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-qwen-06b` | measured | Qwen3-ASR 0.6B signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-phonon` | measured | Phonon-2 signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-signed-app-parakeet` | measured | Parakeet v3 signed-app live ASR | Three warmed holds per supported language; each model downloaded, tested, unloaded and removed before the next. English… |
| 2026-10-22 | `2026-10-22-asr-redux` | measured | Parakeet Redux (CoreML) | English 102.0× throughput, 5.15% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-qwen-17b` | measured | Qwen3-ASR 1.7B (4-bit MLX) | English 14.3× throughput, 3.68% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-qwen-06b` | measured | Qwen3-ASR 0.6B (4-bit MLX) | English 31.6× throughput, 0.74% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-phonon` | measured | Phonon-2 (CoreML) | English 466.0× throughput, 0.74% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-parakeet-v3-runtime` | measured | Parakeet v3 (cached FluidAudio) | English 247.1× throughput, 4.41% word error. App provider acceptance remains open. |
| 2026-10-22 | `2026-10-22-asr-paced-whistle` | partial | Whistle paced ASR latency | Six authored short holds completed under machine pressure; no default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-voz` | blocked | Voz (CoreML CLI) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-ultra` | blocked | Parakeet Ultra (CoreML) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-whistle` | measured | Whistle resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-voz` | measured | Voz (CoreML CLI) resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-ultra` | measured | Parakeet Ultra resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-redux` | measured | Parakeet Redux resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-qwen-17b` | measured | Qwen3-ASR 1.7B (4-bit MLX) resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-qwen-06b` | measured | Qwen3-ASR 0.6B 4-bit resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-phonon` | measured | Phonon-2 (CoreML) resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-resumed-parakeet-v3` | measured | Parakeet v3 resumed paced ASR latency | Three warmed paced trials per language; quiet serial candidate window, no app/default promotion. |
| 2026-10-22 | `2026-10-22-asr-paced-redux` | blocked | Parakeet Redux (CoreML) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-qwen-17b` | blocked | Qwen3-ASR 1.7B (4-bit MLX) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-qwen-06b` | blocked | Qwen3-ASR 0.6B (4-bit MLX) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-phonon` | blocked | Phonon-2 (CoreML) paced ASR latency | Not started: insufficient internal storage after pressure incident; model not downloaded. |
| 2026-10-22 | `2026-10-22-asr-paced-parakeet-v3` | blocked | Parakeet v3 (cached FluidAudio) paced ASR latency | Cached model short-prefix warmup aborted during disk/swap pressure; no timing accepted. |
| 2026-10-22 | `2026-10-22-asr-live-pending` | partial | Paced speech recognition in the signed app | All eight signed-app model cases passed across 45 warmed paced holds. Live text, committed text and release-final clock… |

## Category: `dictation`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-07 | `2026-10-07-dictation-latency` | partial | Dictation release-to-delivery investigation | Cleanup dominates retained slow turns; final polished delivery target remains open. |
| 2026-09-30 | `2026-09-30-cleanup-qwen35` | measured | Qwen3.5-4B Q4_K_M | 11/42 failed assertions; 8.58 s median cleanup. Historical tested configuration. |
| 2026-09-30 | `2026-09-30-cleanup-qwen3` | measured | Qwen3-4B Instruct 2507 Q4_K_M | 8/42 failed assertions; 1.61 s median cleanup. Historical tested configuration. |
| 2026-09-30 | `2026-09-30-cleanup-minicpm5` | measured | MiniCPM5-2B Q4_K_M | 3/42 failed assertions; 0.59 s median cleanup. Historical tested configuration. |
| 2026-09-30 | `2026-09-30-cleanup-gemma` | partial | Gemma 4 E4B Q4_K_M variability | 3–11 failed assertions; 2.62–8.51 s median across retained conditions. No single ranking. |
| 2026-09-30 | `2026-09-30-cleanup-apple` | measured | Apple Foundation Models grammar | 0/42 failed assertions; 3.03 s median cleanup. Historical tested configuration. |

## Category: `meetings`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-13 | `2026-10-13-meeting-full-pipeline` | partial | Whole meeting pipeline baseline | 21 scoped checks pass; saved audio coverage, hardware routes and semantic acceptance remain open. |

## Category: `models`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-22 | `2026-10-22-archived-runtime-integration` | partial | Archived runtime producer integration | Optimized build and11native rootflags pass: Google402assertions, stream658/0, notes, scriptedclock2/2 andonce-onlynativ… |
| 2026-10-06 | `2026-10-06-minicpm-asr-overlap-decode` | measured | MiniCPM5-2B decode with ASR overlapping | 42.20 tokens/s median over 96 rounds and 604.28 s with ASR overlap. Combined voice remains unqualified. |
| 2026-09-23 | `2026-09-23-decision-needle-serve` | measured | Needle resident server | 73.2% exact-tool accuracy; 277.0 ms median decision latency on 112 fixtures. |
| 2026-09-23 | `2026-09-23-decision-needle` | measured | Needle per-proposal process | 73.2% exact-tool accuracy; 994.7 ms median decision latency on 112 fixtures. |
| 2026-09-23 | `2026-09-23-decision-laya-typed-decisions` | measured | Laya typed decisions | 74.1% exact-tool accuracy; 462.3 ms median decision latency on 112 fixtures. |
| 2026-09-23 | `2026-09-23-decision-laya-multilingual` | measured | Laya multilingual | 69.6% exact-tool accuracy; 89.3 ms median decision latency on 112 fixtures. |
| 2026-09-23 | `2026-09-23-decision-gate` | measured | Decision model comparison | Historical measured candidate results and separately labelled published-only candidates retained. |

## Category: `tts`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-23 | `2026-10-23-tts-qwen-speaker-serial` | blocked | Qwen3-TTS0.6B4bit: serial speaker continuation | No completed trial: Insufficient disk headroom for this one model. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-qwen-speaker-calibrated` | partial | Qwen3-TTS0.6B4bit: volume-bound serial speaker attempt | 27/30 warm pickups qualified. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-pocket-speaker-serial` | measured | Pocket: serial speaker continuation | 30/30 warm pickups qualified. Accepted median and p95 for this route and workload. |
| 2026-10-23 | `2026-10-23-tts-pocket-speaker-calibrated` | blocked | Pocket: volume-bound serial speaker attempt | No completed trial: Insufficient disk headroom for this one model. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-phonon-speaker-serial` | measured | Phonon31m: serial speaker continuation | 30/30 warm pickups qualified. Accepted median and p95 for this route and workload. |
| 2026-10-23 | `2026-10-23-tts-phonon-speaker-calibrated` | failed | Phonon31m: volume-bound serial speaker attempt | No completed trial: Disk guard stopped the owned process group before cleanup. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-kokoro-speaker-serial` | blocked | Kokoro: serial speaker continuation | No completed trial: Insufficient disk headroom for this one model. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-kokoro-speaker-calibrated` | blocked | Kokoro: volume-bound serial speaker attempt | No completed trial: Insufficient disk headroom for this one model. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-apple-speaker-serial` | failed | macOS: serial speaker continuation | No completed trial: Disk guard stopped the owned process group before cleanup. No warm acoustic median accepted. |
| 2026-10-23 | `2026-10-23-tts-apple-speaker-calibrated` | measured | macOS: volume-bound serial speaker attempt | 30/30 warm pickups qualified. Accepted median and p95 for this route and workload. |
| 2026-10-22 | `2026-10-22-tts-qwen-speaker-quiet` | failed | Qwen3-TTS0.6B4bit: quiet-room speaker-output attempt | No completed native-format trial: Disk guard stopped the owned process group before cleanup. No acoustic median or fast… |
| 2026-10-22 | `2026-10-22-tts-qwen-speaker-output` | partial | Qwen3-TTS0.6B4bit: native speaker-output experiment | 1/3 warm pickups qualified. No acoustic median or fastest-default decision accepted. Background audio was present; all… |
| 2026-10-22 | `2026-10-22-tts-qwen-native` | measured | Qwen3-TTS-0.6B-CustomVoice-4bit@08c72cad5e2fd0f41730c8bd1f28149585e4636… | Warm median 2709.30 ms across 5 back-to-back runs; first synthesis after preparation 3093.75 ms. Result saved, child jo… |
| 2026-10-22 | `2026-10-22-tts-pocket-speaker-quiet` | measured | Pocket: quiet-room speaker-output attempt | 30/30 warm pickups qualified. Complete threshold-qualified microphone median accepted for this route/workload; default… |
| 2026-10-22 | `2026-10-22-tts-pocket-speaker-output` | partial | Pocket: native speaker-output experiment | 27/30 warm pickups qualified. No acoustic median or fastest-default decision accepted. Background audio was present; al… |
| 2026-10-22 | `2026-10-22-tts-pocket-native` | measured | FluidAudio/PocketTTS-int8/alba: native first generated audio | Warm median 59.00 ms across 5 back-to-back runs; first synthesis after preparation 1096.68 ms. Result saved, child join… |
| 2026-10-22 | `2026-10-22-tts-phonon-speaker-quiet` | partial | Phonon31m: quiet-room speaker-output attempt | 19/30 warm pickups qualified. No acoustic median or fastest-default decision accepted; all attempts and refusals remain… |
| 2026-10-22 | `2026-10-22-tts-phonon-speaker-output` | blocked | Phonon31m: native speaker-output experiment | No native-format trial started: disk admission refused. No acoustic median or fastest-default decision accepted. Backgr… |
| 2026-10-22 | `2026-10-22-tts-phonon-native` | measured | Phonon31m-CoreML/v0.4.0: native first generated audio | Warm median 7.80 ms across 5 back-to-back runs; first synthesis after preparation 8.32 ms. Result saved, child joined a… |
| 2026-10-22 | `2026-10-22-tts-native` | partial | Five native TTS generation results; speaker timing pending | All five generation results are saved individually. Speaker output and ASR-plus-voice qualification remain pending; no… |
| 2026-10-22 | `2026-10-22-tts-kokoro-speaker-quiet` | partial | Kokoro: quiet-room speaker-output attempt | 18/30 warm pickups qualified. No acoustic median or fastest-default decision accepted; all attempts and refusals remain… |
| 2026-10-22 | `2026-10-22-tts-kokoro-speaker-output` | partial | Kokoro: native speaker-output experiment | 26/30 warm pickups qualified. No acoustic median or fastest-default decision accepted. Background audio was present; al… |
| 2026-10-22 | `2026-10-22-tts-kokoro-native` | measured | FluidAudio/Kokoro82M/af_heart: native first generated audio | Warm median 224.11 ms across 5 back-to-back runs; first synthesis after preparation 904.19 ms. Result saved, child join… |
| 2026-10-22 | `2026-10-22-tts-apple-speaker-quiet` | partial | macOS: quiet-room speaker-output attempt | 29/30 warm pickups qualified. No acoustic median or fastest-default decision accepted; all attempts and refusals remain… |
| 2026-10-22 | `2026-10-22-tts-apple-speaker-output` | partial | macOS: native speaker-output experiment | 28/30 warm pickups qualified. No acoustic median or fastest-default decision accepted. Background audio was present; al… |
| 2026-10-22 | `2026-10-22-tts-apple-speaker-calibration` | partial | macOS voice: physical speaker-to-microphone calibration | Original collector returned1247ms then299ms microphone pickup. Later loaded tests exposed converted-buffer host-window… |
| 2026-10-22 | `2026-10-22-tts-apple-native` | measured | AVSpeechSynthesizer/system-default: native first generated audio | Warm median 8.98 ms across 5 back-to-back runs; first synthesis after preparation 1039.27 ms. Result saved, child joine… |
| 2026-09-13 | `2026-09-13-tts-piper` | measured | Piper 1.8.0 / lessac medium | Historical warm first generated PCM range 98–109 ms; actual playback unmeasured. |
| 2026-09-13 | `2026-09-13-tts-kokoro` | measured | Kokoro ONNX v1.0 / af_sarah | Historical warm first generated PCM range 3200–3400 ms; actual playback unmeasured. |
| 2026-09-13 | `2026-09-13-tts-apple` | measured | Apple short-response synthesis | 201.8 ms warm median first generated PCM; 450.3 ms first trial. |

## Category: `voice`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-23 | `2026-10-23-voice-turn-v31-endpoint-repair` | partial | Smart Turn v3.1 premature-turn repair | Premature duplicate trials15/21→0/21; exactly one semantic commit each. Paused-request tails12/18→18/18; three complete… |
| 2026-10-23 | `2026-10-23-voice-turn-production-endpoint-replay` | failed | Silero and Smart Turn production endpoint replay | 21 native trials:15 premature duplicate splits at400–1500ms protected pauses; nine unverified final tails. Candidate re… |
| 2026-10-23 | `2026-10-23-voice-turn-native-coreml-components` | failed | Silero32ms and Smart Turn v3.2 native components | Completed question inference median2.50ms; all six protected split-synthesized pause snapshots misclassified complete.… |
| 2026-10-23 | `2026-10-23-voice-turn-cache-isolation` | partial | Voice diagnostic compiler-cache isolation | All7 trials commit once through SmartTurn. Five newly created compiler bundles removed after join; shared owner cache u… |
| 2026-10-23 | `2026-10-23-voice-turn-asr-eou-diagnostic` | failed | Native ASR EOU pause diagnostic | Confirmed/debounced EOU still fires inside long protected pauses. Rejected as an added endpoint gate. |
| 2026-10-23 | `2026-10-23-smart-turn-v32-original-snapshots` | failed | Smart Turn v3.2 original pause snapshots | 6/13 wrong decisions; unfinished-prefix errors 6/6. Diagnostic only. |
| 2026-10-23 | `2026-10-23-smart-turn-v31-original-snapshots` | partial | Smart Turn v3.1 original pause snapshots | 0/13 wrong decisions; unfinished-prefix errors 0/6. Diagnostic only. |
| 2026-10-23 | `2026-10-23-smart-turn-v31-native-quiet-sweep` | partial | Smart Turn v3.1 native pause sweep | 129 protected snapshots hold; all164 native/reference decisions agree. Three of35 final snapshots remain incomplete. Ac… |
| 2026-10-23 | `2026-10-23-smart-turn-v30-original-snapshots` | partial | Smart Turn v3.0 original pause snapshots | 0/13 wrong decisions; unfinished-prefix errors 0/6. Diagnostic only. |
| 2026-10-08 | `2026-10-08-voice-latency` | partial | Voice response latency audit | First-audio median improved from 3.78 s to 2.65 s; 0.9 s target remains unmet. |

## Category: `workflows`

| Date | Run ID | Status | Title | Summary |
| --- | --- | --- | --- | --- |
| 2026-10-01 | `2026-10-01-workflow-durability` | partial | Durable tasks and workflow checks | Bounded regression evidence exists; broad recovery, retry and remote authority remain separate contracts. |
