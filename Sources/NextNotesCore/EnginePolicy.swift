import Foundation

/// Locked benchmark-driven engine defaults and migration policy (ADR 01).
///
/// Benchmarks on 16 GB M2/M3 MacBook Air established:
/// - ASR: Phonon-2 CoreML (EN) + Voz CoreML (Multi) -> Parakeet v3 fallback -> Apple Speech emergency fallback.
/// - TTS: Phonon31m (`xn-ptts`) -> PocketTTS-int8 fallback -> Apple AVSpeech emergency fallback.
/// - Local LLM / Cleanup: MiniCPM5-2B Q4_K_M (Metal) -> user GGUF -> Apple FoundationModels emergency fallback.
public enum BenchmarkEnginePolicy {
    public static let defaultVoiceEngineID = "phonon"
    public static let primaryFallbackVoiceEngineID = "pocket"
    public static let emergencyFallbackVoiceEngineID = "apple"

    public static let prunedVoiceEngineIDs: Set<String> = ["qwen", "kokoro"]
    public static let prunedASREngineIDs: Set<String> = ["qwenSmall", "qwenLarge", "redux", "whistle"]

    /// Migrates retired/pruned persisted voice engine identifiers to the locked shipping default.
    public static func normalizedVoiceEngineID(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return defaultVoiceEngineID
        }
        if prunedVoiceEngineIDs.contains(trimmed.lowercased()) {
            return defaultVoiceEngineID
        }
        return trimmed
    }

    /// Ordered TTS fallback chain starting from the requested engine.
    public static func voiceFallbackChain(preferred: String?) -> [String] {
        let primary = normalizedVoiceEngineID(preferred)
        var chain: [String] = [primary]
        for candidate in [defaultVoiceEngineID, primaryFallbackVoiceEngineID, emergencyFallbackVoiceEngineID] {
            if !chain.contains(candidate) {
                chain.append(candidate)
            }
        }
        return chain
    }
}
