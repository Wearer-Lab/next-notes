import Foundation
import LocalAuthentication
import NextNotesCore
import Observation
import Security

enum OpenRouterError: LocalizedError {
    case missingKey
    case missingModel
    case invalidResponse
    case keychain(Int)
    case http(Int, String)
    case speedProbe(String)
    /// The model hit the answer limit. `visibleText` says whether any of its answer was
    /// already shown: a cut-off with text keeps it, one without says why nothing came.
    case cutOff(visibleText: Bool)
    /// The vision call refused to build: consent is off, so no `image_url` part
    /// exists and nothing left the Mac.
    case visionBlocked

    var errorDescription: String? {
        return switch self {
        case .missingKey: "Add or re-enter your OpenRouter API key in Models settings."
        case .missingModel: "Choose an OpenRouter model in Models settings."
        case .invalidResponse: "OpenRouter returned an unreadable response."
        case .keychain(let status): "Keychain error \(status). The API key was not saved."
        case .http(429, _): "OpenRouter rate-limited this model. Choose another Agent model or try again later."
        case .http(let status, let message): "OpenRouter HTTP \(status): \(message)"
        case .speedProbe(let message): "OpenRouter speed check: \(message)"
        case .cutOff(let visibleText):
            visibleText
                ? "The answer was cut off."
                : "The model spent its whole answer thinking and wrote nothing. Try again, or pick a model without the Reasoning label in Settings ▸ Agent."
        case .visionBlocked: "The screenshot was not sent: vision consent is off. Nothing left this Mac."
        }
    }
}

/// P0-7 error mapping only: every OpenRouter failure gets a voice code.
extension OpenRouterError: VoiceCodedError {
    var voiceCode: VoiceProviderErrorCode {
        switch self {
        case .missingKey: .notConfigured
        case .missingModel: .modelMissing
        case .invalidResponse: .unavailable
        case .keychain: .notConfigured
        case .http(let status, let message):
            Self.voiceCode(status: status, message: message)
        case .speedProbe: .unavailable
        case .cutOff: .unavailable
        case .visionBlocked: .unavailable
        }
    }

    /// A single expression so the caller can stay a switch expression.
    static func voiceCode(status: Int, message: String) -> VoiceProviderErrorCode {
        let lower = message.lowercased()
        if lower.contains("quota") || lower.contains("credit") || lower.contains("balance")
            || lower.contains("usage limit") {
            return .quotaExceeded
        }
        switch status {
        case 429: return .rateLimited
        case 401, 403: return .notConfigured
        case 408, 504: return .timeout
        case 500...599: return .unavailable
        default: return .unknown
        }
    }
}

enum OpenRouterKeyStore {
    static let service = "ai.pivotstudio.nextnotes.openrouter"
    static let account = "api-key"
    static var legacyQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// The data-protection keychain grants the same signed app access after an
    /// update. Older builds stored this item in the legacy macOS keychain,
    /// whose access prompt can block SecItemCopyMatching indefinitely.
    static var query: [String: Any] {
        var request = legacyQuery
        request[kSecUseDataProtectionKeychain as String] = true
        return request
    }

    static func read(_ base: [String: Any]) -> String? {
        var request = base
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        request[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static var key: String? {
        if let current = read(query) { return current }
        guard let legacy = read(legacyQuery) else { return nil }
        // Migrate silently only when this build is already allowed to read the
        // old item. A denied legacy lookup never displays a Keychain prompt.
        try? save(legacy)
        return legacy
    }

    /// Security framework lookups can wait for keychain authorization even
    /// when prompts are disabled. Run one off the UI actor and share its result
    /// across catalog, speed and completion requests in this process.
    @MainActor static var cachedKey: String?
    @MainActor static var didReadKey = false
    @MainActor static var keyWaiters: [CheckedContinuation<String?, Never>] = []
    @MainActor static var keyGeneration = 0

    @MainActor static func invalidateCache() {
        keyGeneration &+= 1
        cachedKey = nil
        didReadKey = false
        let waiters = keyWaiters
        keyWaiters = []
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    @MainActor
    static func keyAsync() async -> String? {
        if didReadKey { return cachedKey }
        return await withCheckedContinuation { waiter in
            keyWaiters.append(waiter)
            guard keyWaiters.count == 1 else { return }
            let generation = keyGeneration
            DispatchQueue.global(qos: .userInitiated).async {
                let result = key
                Task { @MainActor in
                    guard keyGeneration == generation else { return }
                    cachedKey = result
                    didReadKey = true
                    let waiters = keyWaiters
                    keyWaiters = []
                    for waiter in waiters { waiter.resume(returning: result) }
                }
            }
        }
    }

    @MainActor
    static func hasKeyAsync() async -> Bool {
        await keyAsync() != nil
    }

    static func saveAsync(_ value: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try save(value)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func clearAsync() async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try clear()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func save(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OpenRouterError.missingKey }
        var item = query
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update = [kSecValueData as String: Data(trimmed.utf8)]
            let updated = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            guard updated == errSecSuccess else { throw OpenRouterError.keychain(Int(updated)) }
        } else if status != errSecSuccess {
            throw OpenRouterError.keychain(Int(status))
        }
    }

    static func clear() throws {
        let current = SecItemDelete(query as CFDictionary)
        guard current == errSecSuccess || current == errSecItemNotFound else {
            throw OpenRouterError.keychain(Int(current))
        }
        var legacy = legacyQuery
        let context = LAContext()
        context.interactionNotAllowed = true
        legacy[kSecUseAuthenticationContext as String] = context
        let previous = SecItemDelete(legacy as CFDictionary)
        guard previous == errSecSuccess || previous == errSecItemNotFound else {
            throw OpenRouterError.keychain(Int(previous))
        }
    }
}

struct OpenRouterModel: Decodable, Identifiable, Sendable {
    struct Architecture: Decodable, Sendable {
        let input_modalities: [String]?
        let output_modalities: [String]?
    }
    struct Pricing: Decodable, Sendable {
        let prompt: String?
        let completion: String?
    }

    let id: String
    let name: String
    let description: String?
    let context_length: Int?
    let supported_parameters: [String]?
    let architecture: Architecture?
    let pricing: Pricing?

    var isTextModel: Bool {
        (architecture?.input_modalities?.contains("text") ?? true)
            && (architecture?.output_modalities?.contains("text") ?? true)
    }
    var supportsTools: Bool { supported_parameters?.contains("tools") ?? false }
    var supportsReasoning: Bool { supported_parameters?.contains("reasoning") ?? false }
    var isFree: Bool { id.hasSuffix(":free") }
    var providerName: String { String(id.split(separator: "/").first ?? "") }
    var tags: [String] {
        var result = ["Text"]
        if supportsTools { result.append("Agent tools") }
        if supportsReasoning { result.append("Reasoning") }
        if architecture?.input_modalities?.contains("image") == true { result.append("Vision") }
        if isFree { result.append("Free") }
        return result
    }
    var priceLabel: String {
        guard let prompt = pricing?.prompt.flatMap(Double.init),
              let completion = pricing?.completion.flatMap(Double.init) else { return "Price unavailable" }
        return String(format: "$%.2f / $%.2f per 1M in/out", prompt * 1_000_000, completion * 1_000_000)
    }
}

struct OpenRouterModelSpeed: Equatable, Sendable {
    let tokensPerSecond: Double
    let provider: String
}

enum OpenRouterModelFilter: String, CaseIterable, Identifiable {
    case all = "All text"
    case agent = "Agent tools"
    case reasoning = "Reasoning"
    case vision = "Vision"
    case free = "Free"
    var id: String { rawValue }

    func includes(_ model: OpenRouterModel) -> Bool {
        guard model.isTextModel else { return false }
        return switch self {
        case .all: true
        case .agent: model.supportsTools
        case .reasoning: model.supportsReasoning
        case .vision: model.architecture?.input_modalities?.contains("image") == true
        case .free: model.isFree
        }
    }
}

@MainActor @Observable
final class OpenRouterCatalog {
    static let shared = OpenRouterCatalog()
    var models: [OpenRouterModel] = []
    var isLoading = false
    var problem: String?
    var speeds: [String: OpenRouterModelSpeed] = [:]
    var checkedSpeedIDs: Set<String> = []
    var failedSpeedIDs: Set<String> = []
    var speedFailure: String?
    var loadingSpeedIDs: Set<String> = []
    var speedGeneration: UInt64 = 0

    func model(id: String) -> OpenRouterModel? { models.first { $0.id == id } }

    func clear() {
        speedGeneration &+= 1
        models = []
        problem = nil
        speeds = [:]
        checkedSpeedIDs = []
        failedSpeedIDs = []
        speedFailure = nil
        loadingSpeedIDs = []
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            guard let key = await OpenRouterKeyStore.keyAsync() else { throw OpenRouterError.missingKey }
            // OpenRouter ranks by recent p50 throughput. Its list response does
            // not include the numeric rate, which comes from endpoint details.
            var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/models?output_modalities=text&sort=throughput-high-to-low")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 30
            let (data, response) = try await PrivateURLSession.shared.data(for: request)
            try OpenRouterLLMProvider.validate(response, data: data)
            guard await OpenRouterKeyStore.keyAsync() == key else { return }
            let decoded = try JSONDecoder().decode(ModelResponse.self, from: data)
            speedGeneration &+= 1
            models = decoded.data.filter(\.isTextModel)
            speeds = [:]
            checkedSpeedIDs = []
            failedSpeedIDs = []
            speedFailure = nil
            loadingSpeedIDs = []
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Fetch rates only for rows currently visible in the picker. The catalog
    /// may contain hundreds of models; loading every endpoint on open would
    /// create hundreds of requests and delay the Settings screen.
    func loadSpeeds(for ids: [String]) async {
        guard let key = await OpenRouterKeyStore.keyAsync() else { return }
        let generation = speedGeneration
        var seen = Set<String>()
        let wanted = ids.filter {
            seen.insert($0).inserted && !checkedSpeedIDs.contains($0)
                && !loadingSpeedIDs.contains($0)
        }
        loadingSpeedIDs.formUnion(wanted)
        for id in wanted {
            if Task.isCancelled || speedGeneration != generation { break }
            do {
                let speed = try await Self.fetchSpeed(for: id, key: key)
                guard speedGeneration == generation else { break }
                failedSpeedIDs.remove(id)
                checkedSpeedIDs.insert(id)
                if let speed { speeds[id] = speed }
            } catch {
                guard speedGeneration == generation else { break }
                failedSpeedIDs.insert(id)
                if speedFailure == nil { speedFailure = error.localizedDescription }
            }
            loadingSpeedIDs.remove(id)
        }
        if speedGeneration == generation { loadingSpeedIDs.subtract(wanted) }
    }

    nonisolated static func fetchSpeed(for id: String, key: String) async throws -> OpenRouterModelSpeed? {
        var components = URLComponents(string: "https://openrouter.ai")!
        components.path = "/api/v1/models/\(id)/endpoints"
        guard let url = components.url else { throw OpenRouterError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        let (data, response) = try await PrivateURLSession.shared.data(for: request)
        try OpenRouterLLMProvider.validate(response, data: data)
        return try parseSpeed(data)
    }

    nonisolated static func parseSpeed(_ data: Data) throws -> OpenRouterModelSpeed? {
        let response = try JSONDecoder().decode(EndpointResponse.self, from: data)
        return response.data.endpoints.compactMap { endpoint in
            guard let rate = endpoint.throughput_last_30m?.p50,
                  rate.isFinite, rate > 0 else { return nil }
            return OpenRouterModelSpeed(tokensPerSecond: rate, provider: endpoint.provider_name)
        }.max { $0.tokensPerSecond < $1.tokensPerSecond }
    }

    struct EndpointResponse: Decodable {
        let data: ModelEndpoints
    }
    struct ModelEndpoints: Decodable {
        let endpoints: [ModelEndpoint]
    }
    struct ModelEndpoint: Decodable {
        struct Throughput: Decodable { let p50: Double? }
        let provider_name: String
        let throughput_last_30m: Throughput?
    }

    struct ModelResponse: Decodable { let data: [OpenRouterModel] }
}
