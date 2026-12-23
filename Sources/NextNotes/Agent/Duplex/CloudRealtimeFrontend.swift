import Foundation
import NextNotesCore
import Security

/// Opt-in cloud speech-to-speech realtime providers (Roadmap 02 V4.1–V4.2).
/// Local-first Phonon-2/Voz + MiniCPM + Phonon31m remains the zero-account default.
enum CloudRealtimeProvider: String, CaseIterable, Sendable {
    case openAIRealtime = "openai-realtime"
    case geminiLive = "gemini-live"

    var displayName: String {
        switch self {
        case .openAIRealtime: return "OpenAI Realtime"
        case .geminiLive: return "Gemini Live"
        }
    }

    var inputSampleRate: Double {
        switch self {
        case .openAIRealtime: return 24_000
        case .geminiLive: return 16_000
        }
    }

    var outputSampleRate: Double { 24_000 }

    func websocketURL(apiKey: String) -> URL? {
        var components = URLComponents()
        components.scheme = "wss"
        switch self {
        case .openAIRealtime:
            components.host = "api.openai.com"
            components.path = "/v1/realtime"
            components.queryItems = [URLQueryItem(name: "model", value: "gpt-4o-realtime-preview")]
        case .geminiLive:
            components.host = "generativelanguage.googleapis.com"
            components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
            components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        }
        return components.url
    }
}

/// Keychain-backed API key storage for optional cloud realtime voice.
/// Keys are never stored in UserDefaults or plaintext files.
enum CloudRealtimeKeyStore {
    private static let service = "ai.pivotstudio.nextnotes.cloud-realtime"

    @discardableResult
    static func saveKey(_ key: String, for provider: CloudRealtimeProvider) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return false }
        deleteKey(for: provider)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func loadKey(for provider: CloudRealtimeProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    @discardableResult
    static func deleteKey(for provider: CloudRealtimeProvider) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.rawValue,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Explicit user consent gate (Roadmap 02 V4.1 — K.I.S.S. / zero developer jargon).
enum CloudRealtimeConsentGate {
    private static let consentKey = "cloudRealtimeVoiceConsentGranted"
    private static let providerKey = "cloudRealtimeVoiceProvider"

    static let plainLanguageNotice =
        "Send your voice directly to OpenAI or Google for faster spoken replies. "
        + "Off by default — your voice stays private on this Mac unless you turn this on."

    static func isConsented(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: consentKey)
    }

    static func setConsented(_ granted: Bool, defaults: UserDefaults = .standard) {
        defaults.set(granted, forKey: consentKey)
    }

    static func selectedProvider(defaults: UserDefaults = .standard) -> CloudRealtimeProvider? {
        guard isConsented(defaults: defaults),
              let raw = defaults.string(forKey: providerKey),
              let provider = CloudRealtimeProvider(rawValue: raw),
              CloudRealtimeKeyStore.loadKey(for: provider) != nil else {
            return nil
        }
        return provider
    }

    static func selectProvider(_ provider: CloudRealtimeProvider?, defaults: UserDefaults = .standard) {
        if let provider {
            defaults.set(provider.rawValue, forKey: providerKey)
        } else {
            defaults.removeObject(forKey: providerKey)
        }
    }
}

/// Events emitted by an active opt-in Cloud Realtime WebSocket duplex session.
enum CloudRealtimeEvent: Sendable {
    case connected(CloudRealtimeProvider)
    case audioDeltaPCM16(Data, sampleRate: Double)
    case transcriptDelta(String)
    case responseDone
    case interrupted
    case disconnected(String?)
}

/// Opt-in full-duplex WebSocket frontend for OpenAI Realtime & Gemini Live (Roadmap 02 V4.2).
/// Stays dormant unless the user explicitly consents and configures a Keychain key;
/// all other users run 100% locally on Phonon-2/Voz + MiniCPM + Phonon31m.
actor CloudRealtimeSession {
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var activeProvider: CloudRealtimeProvider?
    private var eventContinuation: AsyncStream<CloudRealtimeEvent>.Continuation?

    var isConnected: Bool { webSocket != nil }

    func connect(
        provider: CloudRealtimeProvider,
        systemInstructions: String,
        defaults: UserDefaults = .standard
    ) throws -> AsyncStream<CloudRealtimeEvent> {
        guard CloudRealtimeConsentGate.isConsented(defaults: defaults) else {
            throw NSError(domain: "CloudRealtimeSession", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Cloud voice is off. Enable it in Settings to connect."])
        }
        guard let apiKey = CloudRealtimeKeyStore.loadKey(for: provider),
              let url = provider.websocketURL(apiKey: apiKey) else {
            throw NSError(domain: "CloudRealtimeSession", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "No API key saved for \(provider.displayName)."])
        }

        disconnect()
        var request = URLRequest(url: url)
        if provider == .openAIRealtime {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }

        let task = URLSession.shared.webSocketTask(with: request)
        self.webSocket = task
        self.activeProvider = provider
        task.resume()

        let stream = AsyncStream<CloudRealtimeEvent> { continuation in
            self.eventContinuation = continuation
        }
        eventContinuation?.yield(.connected(provider))

        Task { await self.sendSessionSetup(provider: provider, instructions: systemInstructions) }
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task, provider: provider)
        }
        return stream
    }

    /// Streams 16 kHz Float32 microphone samples, resampled to the provider's native PCM16 rate.
    func sendMicrophonePCM(_ samples16k: [Float]) async {
        guard let webSocket, let provider = activeProvider, !samples16k.isEmpty else { return }
        let resampled = PCMResampler.resampleFloat32(samples16k, fromRate: 16_000, toRate: provider.inputSampleRate)
        let pcm16 = PCMResampler.float32ToPCM16LE(resampled)
        let base64 = pcm16.base64EncodedString()
        let payload: [String: Any]
        switch provider {
        case .openAIRealtime:
            payload = ["type": "input_audio_buffer.append", "audio": base64]
        case .geminiLive:
            payload = [
                "realtimeInput": [
                    "mediaChunks": [["mimeType": "audio/pcm;rate=16000", "data": base64]]
                ]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        try? await webSocket.send(.string(text))
    }

    /// Sends an immediate server-side barge-in cancellation when local VAD detects user speech.
    func sendBargeInCancel() async {
        guard let webSocket, let provider = activeProvider else { return }
        if provider == .openAIRealtime {
            let text = #"{"type":"response.cancel"}"#
            try? await webSocket.send(.string(text))
        }
        eventContinuation?.yield(.interrupted)
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        activeProvider = nil
        eventContinuation?.finish()
        eventContinuation = nil
    }

    private func sendSessionSetup(provider: CloudRealtimeProvider, instructions: String) async {
        guard let webSocket else { return }
        let payload: [String: Any]
        switch provider {
        case .openAIRealtime:
            payload = [
                "type": "session.update",
                "session": [
                    "modalities": ["audio", "text"],
                    "instructions": instructions,
                    "input_audio_format": "pcm16",
                    "output_audio_format": "pcm16",
                    "turn_detection": ["type": "server_vad", "silence_duration_ms": 300],
                ],
            ]
        case .geminiLive:
            payload = [
                "setup": [
                    "model": "models/gemini-2.0-flash-live-001",
                    "generationConfig": ["responseModalities": ["AUDIO"]],
                    "systemInstruction": ["parts": [["text": instructions]]],
                ],
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        try? await webSocket.send(.string(text))
    }

    private func receiveLoop(task: URLSessionWebSocketTask, provider: CloudRealtimeProvider) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let rawData: Data?
                switch message {
                case .string(let text): rawData = text.data(using: .utf8)
                case .data(let data): rawData = data
                @unknown default: rawData = nil
                }
                guard let rawData,
                      let json = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
                    continue
                }
                handleIncoming(json, provider: provider)
            } catch {
                eventContinuation?.yield(.disconnected(error.localizedDescription))
                break
            }
        }
    }

    private func handleIncoming(_ json: [String: Any], provider: CloudRealtimeProvider) {
        switch provider {
        case .openAIRealtime:
            guard let type = json["type"] as? String else { return }
            switch type {
            case "response.audio.delta":
                if let b64 = json["delta"] as? String, let pcm = Data(base64Encoded: b64) {
                    eventContinuation?.yield(.audioDeltaPCM16(pcm, sampleRate: provider.outputSampleRate))
                }
            case "response.audio_transcript.delta":
                if let delta = json["delta"] as? String {
                    eventContinuation?.yield(.transcriptDelta(delta))
                }
            case "response.done":
                eventContinuation?.yield(.responseDone)
            case "input_audio_buffer.speech_started":
                eventContinuation?.yield(.interrupted)
            default:
                break
            }
        case .geminiLive:
            guard let content = json["serverContent"] as? [String: Any] else { return }
            if (content["interrupted"] as? Bool) == true {
                eventContinuation?.yield(.interrupted)
            }
            if let turn = content["modelTurn"] as? [String: Any],
               let parts = turn["parts"] as? [[String: Any]] {
                for part in parts {
                    if let inline = part["inlineData"] as? [String: Any],
                       let b64 = inline["data"] as? String,
                       let pcm = Data(base64Encoded: b64) {
                        eventContinuation?.yield(.audioDeltaPCM16(pcm, sampleRate: provider.outputSampleRate))
                    } else if let text = part["text"] as? String {
                        eventContinuation?.yield(.transcriptDelta(text))
                    }
                }
            }
            if (content["turnComplete"] as? Bool) == true {
                eventContinuation?.yield(.responseDone)
            }
        }
    }
}
