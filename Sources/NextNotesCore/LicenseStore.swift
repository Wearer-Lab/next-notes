import CryptoKit
import Foundation
import NextNotesLicensingCore
import Observation

/// Manages offline Ed25519 licensing and 7-day trial state (Roadmap 06 R2.1).
/// Source builds (without `-DPAID_BUILD`) are always `.openSourceUngated`.
@MainActor @Observable
public final class LicenseStore {
    public static let shared = LicenseStore()

    #if PAID_BUILD
    public static let isPaidBuild = true
    #else
    public static let isPaidBuild = false
    #endif

    private static let licenseKeyDefaultsKey = "nextnotes.license.key.v1"
    private static let firstLaunchDefaultsKey = "nextnotes.trial.firstLaunchAt.v1"

    /// Embedded Ed25519 public key (base64url) used for offline verification in `PAID_BUILD`.
    /// Replaced at release time by the production public key matching the offline private key.
    private static let productionPublicKeyBase64URL =
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    private(set) var verifiedLicense: LicensePayload?
    private(set) var lastError: String?

    private init() {
        ensureFirstLaunchRecorded()
        if let saved = UserDefaults.standard.string(forKey: Self.licenseKeyDefaultsKey) {
            _ = activate(licenseKey: saved)
        }
    }

    public var status: TrialEntitlementPolicy.Status {
        let firstLaunch = UserDefaults.standard.double(forKey: Self.firstLaunchDefaultsKey)
        return TrialEntitlementPolicy.status(
            isPaidBuild: Self.isPaidBuild,
            verifiedLicense: verifiedLicense,
            firstLaunchAt: firstLaunch,
            now: Date().timeIntervalSince1970
        )
    }

    public func allows(_ capability: FeatureCapability) -> Bool {
        TrialEntitlementPolicy.allows(capability: capability, status: status)
    }

    @discardableResult
    public func activate(
        licenseKey: String,
        publicKeyOverride: Curve25519.Signing.PublicKey? = nil
    ) -> Bool {
        guard let pubKey = publicKeyOverride ?? Self.loadEmbeddedPublicKey() else {
            lastError = "License verification key is unavailable."
            return false
        }
        do {
            let payload = try OfflineLicenseCodec.verify(licenseKey: licenseKey, publicKey: pubKey)
            verifiedLicense = payload
            lastError = nil
            UserDefaults.standard.set(
                licenseKey.trimmingCharacters(in: .whitespacesAndNewlines),
                forKey: Self.licenseKeyDefaultsKey
            )
            return true
        } catch {
            lastError = "That license key could not be verified. Check for typos and try again."
            return false
        }
    }

    public func clearLicense() {
        verifiedLicense = nil
        lastError = nil
        UserDefaults.standard.removeObject(forKey: Self.licenseKeyDefaultsKey)
    }

    private func ensureFirstLaunchRecorded() {
        if UserDefaults.standard.double(forKey: Self.firstLaunchDefaultsKey) == 0 {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.firstLaunchDefaultsKey)
        }
    }

    private static func loadEmbeddedPublicKey() -> Curve25519.Signing.PublicKey? {
        guard let raw = Base64URL.decode(productionPublicKeyBase64URL), raw.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }
}
