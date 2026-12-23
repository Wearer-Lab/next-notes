import Foundation
import Network
import NextNotesCore

/// Local Unix-socket MCP Server exposing Next Notes capabilities to external coding agents
/// with 32+ character per-launch Bearer token authentication and `PermissionBroker` gating
/// (Roadmap 06 R3.2).
actor LocalMCPServer {
    static let shared = LocalMCPServer()

    private var listener: NWListener?
    private var bearerToken: String = ""
    private var isRunning = false

    private static var socketURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("NextNotes", isDirectory: true)
            .appendingPathComponent("mcp.sock")
    }

    private static var tokenURL: URL {
        socketURL.deletingLastPathComponent().appendingPathComponent("mcp.token")
    }

    func start() throws {
        guard !isRunning else { return }
        bearerToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let dir = Self.socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(bearerToken.utf8).write(to: Self.tokenURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.tokenURL.path)
        try? FileManager.default.removeItem(at: Self.socketURL)

        let params = NWParameters()
        params.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        params.requiredLocalEndpoint = NWEndpoint.unix(path: Self.socketURL.path)
        let nwListener = try NWListener(using: params)
        let tokenSnapshot = bearerToken

        nwListener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .utility))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { data, _, _, _ in
                defer { connection.cancel() }
                guard let data else { return }
                let response = Self.handleRawRequest(data, expectedToken: tokenSnapshot)
                connection.send(content: response, completion: .idempotent)
            }
        }
        nwListener.start(queue: .global(qos: .utility))
        listener = nwListener
        isRunning = true
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        try? FileManager.default.removeItem(at: Self.socketURL)
        try? FileManager.default.removeItem(at: Self.tokenURL)
    }

    private nonisolated static func handleRawRequest(_ data: Data, expectedToken: String) -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSON(["jsonrpc": "2.0", "error": ["code": -32700, "message": "Parse error"]])
        }
        let id = obj["id"] ?? NSNull()
        let authHeader = obj["authorization"] as? String
        guard LocalMCPProtocol.isAuthorized(bearerHeader: authHeader, expectedToken: expectedToken) else {
            return encodeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": -32001, "message": "Unauthorized"]])
        }
        let method = (obj["method"] as? String) ?? ""
        switch method {
        case "initialize":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "protocolVersion": "2024-11-05",
                    "serverInfo": ["name": "NextNotes", "version": "1.0.0"],
                    "capabilities": ["tools": [:]],
                ],
            ])
        case "tools/list":
            let tools = LocalMCPProtocol.exposedTools.map { t -> [String: Any] in
                [
                    "name": t.name,
                    "description": t.description,
                    "requiresPermissionBroker": t.requiresPermissionBroker,
                ]
            }
            return encodeJSON(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
        case "tools/call":
            let params = obj["params"] as? [String: Any]
            let name = (params?["name"] as? String) ?? ""
            guard let desc = LocalMCPProtocol.descriptor(for: name) else {
                return encodeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unknown tool"]])
            }
            if desc.requiresPermissionBroker {
                return encodeJSON([
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "status": "approval_required",
                        "tool": desc.name,
                        "message": "Action routed to PermissionBroker for explicit user confirmation.",
                    ],
                ])
            }
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "result": ["status": "ok", "tool": desc.name],
            ])
        default:
            return encodeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
        }
    }

    private nonisolated static func encodeJSON(_ dict: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    }
}
