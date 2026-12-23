import CryptoKit
import Foundation

// MARK: - R2.1: Offline Ed25519 Licensing (`NN1.<base64url(payload)>.<base64url(sig)>`)

public struct LicensePayload: Codable, Equatable, Sendable {
    public let version: Int
    public let email: String
    public let issuedAt: String
    public let edition: String
    public let majorVersion: Int

    public init(
        version: Int = 1,
        email: String,
        issuedAt: String,
        edition: String = "personal",
        majorVersion: Int = 1
    ) {
        self.version = version
        self.email = email
        self.issuedAt = issuedAt
        self.edition = edition
        self.majorVersion = majorVersion
    }
}

public enum LicenseError: Error, Equatable, Sendable {
    case invalidFormat
    case invalidBase64
    case invalidSignature
    case invalidPayload
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

public enum OfflineLicenseCodec {
    public static let prefix = "NN1"

    /// Mints a signed `NN1.<base64url(payload)>.<base64url(Ed25519_sig)>` license string
    /// using an offline Ed25519 private key.
    public static func mint(
        payload: LicensePayload,
        privateKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let signature = try privateKey.signature(for: payloadData)
        return "\(prefix).\(Base64URL.encode(payloadData)).\(Base64URL.encode(signature))"
    }

    /// Verifies a `NN1.<payload>.<sig>` license string completely offline with `CryptoKit`.
    public static func verify(
        licenseKey: String,
        publicKey: Curve25519.Signing.PublicKey
    ) throws -> LicensePayload {
        let trimmed = licenseKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == Substring(prefix) else {
            throw LicenseError.invalidFormat
        }
        guard let payloadData = Base64URL.decode(String(parts[1])),
              let signatureData = Base64URL.decode(String(parts[2]))
        else {
            throw LicenseError.invalidBase64
        }
        guard publicKey.isValidSignature(signatureData, for: payloadData) else {
            throw LicenseError.invalidSignature
        }
        guard let payload = try? JSONDecoder().decode(LicensePayload.self, from: payloadData),
              payload.version == 1,
              !payload.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw LicenseError.invalidPayload
        }
        return payload
    }
}

public enum FeatureCapability: String, Equatable, Sendable {
    case dictation
    case meetingRecording
    case settings
    case readNotesAndTranscripts
}

/// Enforces the locked commercial boundary:
/// - Source builds (`isPaidBuild == false`) are 100% ungated.
/// - Paid builds grant a 7-day no-card trial; after expiry, ONLY dictation & meeting recording
///   are gated—Settings and existing notes/transcripts remain permanently accessible.
public enum TrialEntitlementPolicy {
    public static let trialDurationSeconds: TimeInterval = 7 * 24 * 60 * 60

    public enum Status: Equatable, Sendable {
        case openSourceUngated
        case licensed(LicensePayload)
        case trialActive(daysRemaining: Int)
        case trialExpired
    }

    public static func status(
        isPaidBuild: Bool,
        verifiedLicense: LicensePayload?,
        firstLaunchAt: TimeInterval,
        now: TimeInterval
    ) -> Status {
        guard isPaidBuild else { return .openSourceUngated }
        if let verifiedLicense { return .licensed(verifiedLicense) }
        let elapsed = max(0, now - firstLaunchAt)
        if elapsed < trialDurationSeconds {
            let remainingDays = max(1, Int(ceil((trialDurationSeconds - elapsed) / 86_400)))
            return .trialActive(daysRemaining: remainingDays)
        }
        return .trialExpired
    }

    public static func allows(capability: FeatureCapability, status: Status) -> Bool {
        switch capability {
        case .settings, .readNotesAndTranscripts:
            return true
        case .dictation, .meetingRecording:
            switch status {
            case .openSourceUngated, .licensed, .trialActive:
                return true
            case .trialExpired:
                return false
            }
        }
    }
}

// MARK: - R3.2: Local MCP Server Protocol Core

public struct MCPToolDescriptor: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let requiresPermissionBroker: Bool

    public init(name: String, description: String, requiresPermissionBroker: Bool) {
        self.name = name
        self.description = description
        self.requiresPermissionBroker = requiresPermissionBroker
    }
}

public enum LocalMCPProtocol {
    public static let minimumBearerTokenLength = 32

    public static let exposedTools: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "nextnotes_meetings_search",
            description: "Search local meeting transcripts and summaries.",
            requiresPermissionBroker: false
        ),
        MCPToolDescriptor(
            name: "nextnotes_memory_query",
            description: "Query persistent user memory facts and preferences.",
            requiresPermissionBroker: false
        ),
        MCPToolDescriptor(
            name: "nextnotes_knowledge_search",
            description: "Search indexed local knowledge and notes.",
            requiresPermissionBroker: false
        ),
        MCPToolDescriptor(
            name: "nextnotes_computer_observe",
            description: "Read the current accessibility tree or active window context.",
            requiresPermissionBroker: true
        ),
        MCPToolDescriptor(
            name: "nextnotes_computer_act",
            description: "Perform a gated UI or browser action via PermissionBroker.",
            requiresPermissionBroker: true
        ),
        MCPToolDescriptor(
            name: "nextnotes_run_task",
            description: "Submit a durable agent task through AgentTaskManager.",
            requiresPermissionBroker: true
        ),
    ]

    /// Constant-time comparison for Bearer tokens (>= 32 chars required).
    public static func isAuthorized(bearerHeader: String?, expectedToken: String) -> Bool {
        guard expectedToken.count >= minimumBearerTokenLength,
              let header = bearerHeader,
              header.hasPrefix("Bearer ")
        else { return false }
        let provided = String(header.dropFirst("Bearer ".count))
        let a = Array(provided.utf8)
        let b = Array(expectedToken.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= (a[i] ^ b[i])
        }
        return diff == 0
    }

    public static func descriptor(for toolName: String) -> MCPToolDescriptor? {
        exposedTools.first { $0.name == toolName }
    }
}
