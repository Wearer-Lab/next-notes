#!/usr/bin/env swift
import CryptoKit
import Foundation

// Single-file offline Ed25519 license issuance CLI for Next Notes (Roadmap 06 R2.2).
// Usage:
//   swift Tools/makelicense.swift keygen
//   swift Tools/makelicense.swift mint <private-key-b64url> <email> [edition]

func b64urlEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func b64urlDecode(_ str: String) -> Data? {
    var s = str.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
    return Data(base64Encoded: s)
}

struct Payload: Codable {
    let version: Int
    let email: String
    let issuedAt: String
    let edition: String
    let majorVersion: Int
}

let args = CommandLine.arguments.dropFirst()
guard let cmd = args.first else {
    fputs("Usage: makelicense.swift keygen | mint <private-key-b64url> <email> [edition]\n", stderr)
    exit(1)
}

switch cmd {
case "keygen":
    let priv = Curve25519.Signing.PrivateKey()
    print("PRIVATE_KEY_B64URL=\(b64urlEncode(priv.rawRepresentation))")
    print("PUBLIC_KEY_B64URL=\(b64urlEncode(priv.publicKey.rawRepresentation))")

case "mint":
    let rest = Array(args.dropFirst())
    guard rest.count >= 2, let privRaw = b64urlDecode(rest[0]),
          let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: privRaw)
    else {
        fputs("Error: provide valid <private-key-b64url> and <email>.\n", stderr)
        exit(1)
    }
    let email = rest[1]
    let edition = rest.count >= 3 ? rest[2] : "personal"
    let iso = ISO8601DateFormatter().string(from: Date())
    let payload = Payload(version: 1, email: email, issuedAt: iso, edition: edition, majorVersion: 1)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let payloadData = try? encoder.encode(payload),
          let sig = try? priv.signature(for: payloadData)
    else {
        fputs("Error: failed to sign license payload.\n", stderr)
        exit(1)
    }
    print("NN1.\(b64urlEncode(payloadData)).\(b64urlEncode(sig))")

default:
    fputs("Unknown command: \(cmd)\n", stderr)
    exit(1)
}
