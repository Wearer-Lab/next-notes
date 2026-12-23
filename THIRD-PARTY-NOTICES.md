# Third-Party Notices & Model Licenses

Next Notes bundles or downloads (on user request) the following open-source libraries and
on-device speech/language models:

## On-Device Speech & Language Models (Benchmark-Locked Defaults)
- **Phonon-2 CoreML (English ASR):** Local CoreML speech recognition engine.
- **Voz CoreML (Multilingual ASR):** Local CoreML multilingual speech recognition engine.
- **Parakeet v3 (FluidAudio ASR Fallback):** NVIDIA NeMo Parakeet CoreML/FluidAudio weights (CC-BY-4.0 / Apache-2.0; verify commercial terms per upstream model card prior to paid launch).
- **Phonon31m (`xn-ptts` TTS Default):** Local neural text-to-speech engine.
- **PocketTTS-int8 (FluidAudio TTS Fallback):** Local quantized TTS fallback.
- **MiniCPM5-2B Q4_K_M (Local LLM Default):** OpenBMB MiniCPM model family (Apache-2.0 / MiniCPM Model License; verify commercial terms per upstream model card prior to paid launch).
- **Silero VAD & Smart Turn v3.1:** Local voice-activity and semantic end-of-turn detection models (MIT / BSD-2-Clause).

## Native Runtime Libraries
- **LlamaFramework / llama.cpp:** MIT License.
- **FluidAudio:** Apache-2.0 / MIT License.
- **Sparkle 2 (Commercial Auto-Updater):** MIT License.
- **SQLite3 & Darwin libproc / CryptoKit / Vision / ScreenCaptureKit / Network:** macOS system frameworks.
