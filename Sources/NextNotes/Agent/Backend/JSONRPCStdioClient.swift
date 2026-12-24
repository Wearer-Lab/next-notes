import Foundation

struct JSONRPCError: Error, LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Current metadata sampled from the exact owned child and transport. A running
/// process/open transport is not responsiveness, effect coverage or retry authority.
struct JSONRPCStdioObservation: Equatable, Sendable {
    let processID: Int32
    let isRunning: Bool
    let transportClosed: Bool
    let outputEOF: Bool
    let pendingRequestCount: Int
}

/// Newline-delimited JSON-RPC 2.0 over a child process. Also accepts LSP-style
/// `Content-Length` frames. Used by ACP and MCP — one session, one process.
final class JSONRPCStdioClient: @unchecked Sendable {
    private let process: Process
    private let stdin: Pipe
    private let stdout: Pipe
    private let lock = NSLock()
    /// JSON-RPC frames share one stdin stream. Keep writes separate from `lock`, since
    /// ingest can synchronously complete a request while a frame is being emitted.
    private let writeLock = NSLock()
    private var buffer = Data()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var incomingHandler: (@Sendable ([String: String]) async -> Data)?
    private var notificationHandler: (@Sendable ([String: String]) async -> Void)?
    /// Preserve wire order between notifications and the response that completes a
    /// request. ACP commonly emits its final message immediately before end_turn.
    private var notificationTail: Task<Void, Never>?
    private var closed = false
    // EOF is terminal only after every already-started output read dispatched
    // its final parsed frames. One stream, the existing lock, no queue/timer.
    private var activeOutputReads = 0
    private var sawOutputEOF = false

    /// Sample the same retained Process and current transport under its state lock.
    /// OS process state can change immediately afterward; this is not a health lease.
    /// Pending requests count outgoing RPCs only, never all tools or external effects.
    func currentRuntimeObservation() -> JSONRPCStdioObservation? {
        lock.withLock {
            JSONRPCStdioObservation(processID: process.processIdentifier,
                isRunning: process.isRunning, transportClosed: closed,
                outputEOF: sawOutputEOF, pendingRequestCount: pending.count)
        }
    }

    init(command: String, arguments: [String], directory: String? = nil) throws {
        guard !command.isEmpty else {
            throw JSONRPCError(message: "No command.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = arguments
        if AppRuntimeEnvironment.isSelfTestActive, command == AgentStdioFixtures.python, let script = arguments.first {
            // Foundation creates the fixture in macOS's per-user temp directory.
            // Give the Python peer the same root when the test launcher has its own TMPDIR.
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            let fixture = URL(fileURLWithPath: script).resolvingSymlinksInPath()
            if fixture.path.hasPrefix(temporary.path + "/") {
                var environment = ProcessInfo.processInfo.environment
                environment["TMPDIR"] = temporary.path
                process.environment = environment
            }
        }
        if let directory, !directory.isEmpty {
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
        }
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        self.process = process
        self.stdin = stdin
        self.stdout = stdout
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.readOutput(handle)
        }
    }

    func onIncoming(_ handler: @escaping @Sendable ([String: String]) async -> Data) {
        lock.lock()
        incomingHandler = handler
        lock.unlock()
    }

    func onNotification(_ handler: @escaping @Sendable ([String: String]) async -> Void) {
        lock.lock()
        notificationHandler = handler
        lock.unlock()
    }

    func request(
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 20
    ) async throws -> Data {
        let encoded = try JSONSerialization.data(withJSONObject: params)
        return try await request(method: method, paramsJSON: encoded, timeout: timeout)
    }

    /// Accept serialized parameters when the caller is an actor. `Data` is Sendable;
    /// a dictionary containing `Any` cannot safely cross that async boundary in Swift 6.
    func request(
        method: String,
        paramsJSON: Data,
        timeout: TimeInterval = 20
    ) async throws -> Data {
        guard let params = try JSONSerialization.jsonObject(with: paramsJSON) as? [String: Any] else {
            throw JSONRPCError(message: "JSON-RPC parameters must be a JSON object.")
        }
        let id: Int = lock.withLock {
            let value = nextID
            nextID += 1
            return value
        }
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !closed else {
                    lock.unlock()
                    continuation.resume(throwing: JSONRPCError(message: "Session closed."))
                    return
                }
                pending[id] = continuation
                lock.unlock()
                do {
                    // Register before writing. A local stdio peer can answer synchronously;
                    // writing first lets its response race the pending-table insertion and
                    // leaves the request waiting for the timeout despite a valid reply.
                    try write([
                        "jsonrpc": "2.0",
                        "id": id,
                        "method": method,
                        "params": params,
                    ])
                } catch {
                    let failed = lock.withLock { pending.removeValue(forKey: id) }
                    failed?.resume(throwing: error)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.fail(id, JSONRPCError(message: "JSON-RPC \(method) timed out."))
                }
            }
        }, onCancel: {
            self.fail(id, CancellationError())
        })
    }

    func notify(method: String, params: [String: Any] = [:]) throws {
        try write([
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ])
    }

    func reply(id: Any, resultJSON: Data) throws {
        guard let result = try JSONSerialization.jsonObject(with: resultJSON) as? [String: Any] else {
            throw JSONRPCError(message: "JSON-RPC result must be a JSON object.")
        }
        try write([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    func close() {
        lock.lock()
        let leftover = stopLocked()
        lock.unlock()
        guard let leftover else { return }
        finish(leftover, error: JSONRPCError(message: "Session closed."))
    }

    /// Caller holds the existing state lock; response/timeout/EOF/close compete
    /// for each continuation exactly once through the same pending dictionary.
    private func stopLocked() -> [Int: CheckedContinuation<Data, Error>]? {
        guard !closed else { return nil }
        closed = true
        let leftover = pending
        pending.removeAll()
        return leftover
    }

    private func finish(_ leftover: [Int: CheckedContinuation<Data, Error>], error: JSONRPCError) {
        stdout.fileHandleForReading.readabilityHandler = nil
        writeLock.lock()
        try? stdin.fileHandleForWriting.close()
        writeLock.unlock()
        if process.isRunning { process.terminate() }
        for (_, continuation) in leftover { continuation.resume(throwing: error) }
    }

    deinit {
        if process.isRunning { process.terminate() }
    }

    private func write(_ object: [String: Any]) throws {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            throw JSONRPCError(message: "Could not encode JSON-RPC.")
        }
        var line = data
        line.append(contentsOf: [UInt8(10)])
        writeLock.lock()
        defer { writeLock.unlock() }
        try stdin.fileHandleForWriting.write(contentsOf: line)
    }

    private func readOutput(_ handle: FileHandle) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        activeOutputReads += 1
        lock.unlock()
        // Do not hold the state lock across the existing FileHandle read.
        let chunk = handle.availableData
        lock.lock()
        if !closed {
            if chunk.isEmpty {
                sawOutputEOF = true
            } else {
                buffer.append(chunk)
                // Detach final responses before EOF can drain their continuations.
                while let message = popMessageLocked() { dispatchLocked(message) }
            }
        }
        activeOutputReads -= 1
        let leftover = !closed && sawOutputEOF && activeOutputReads == 0 ? stopLocked() : nil
        lock.unlock()
        if let leftover {
            finish(leftover, error: JSONRPCError(message: "The connection ended before a reply arrived."))
        }
    }

    private func popMessageLocked() -> [String: Any]? {
        if let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let header = String(decoding: buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound), as: UTF8.self)
            let length = header.split(separator: "\n").compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" else {
                    return nil
                }
                return Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
            }.first
            if let length {
                let start = headerRange.upperBound
                guard buffer.distance(from: start, to: buffer.endIndex) >= length else { return nil }
                let end = buffer.index(start, offsetBy: length)
                let payload = buffer.subdata(in: start..<end)
                buffer.removeSubrange(buffer.startIndex..<end)
                return (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
            }
        }
        guard let newline = buffer.firstIndex(of: 10) else { return nil }
        let line = buffer.subdata(in: buffer.startIndex..<newline)
        buffer.removeSubrange(buffer.startIndex...newline)
        if line.isEmpty { return popMessageLocked() }
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    private func dispatchLocked(_ message: [String: Any]) {
        if let id = Self.intID(message["id"]), message["method"] == nil {
            let continuation = pending.removeValue(forKey: id)
            let precedingNotifications = notificationTail
            if let error = message["error"] as? [String: Any] {
                let failure = JSONRPCError(message: String(describing: error["message"] ?? error))
                Task {
                    await precedingNotifications?.value
                    continuation?.resume(throwing: failure)
                }
            } else if let result = message["result"] {
                let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data()
                Task {
                    await precedingNotifications?.value
                    continuation?.resume(returning: data)
                }
            } else {
                Task {
                    await precedingNotifications?.value
                    continuation?.resume(returning: Data("{}".utf8))
                }
            }
            return
        }

        if let method = message["method"] as? String, message["id"] != nil {
            let handler = incomingHandler
            let replyID = Self.intID(message["id"]) ?? 0
            let flat = Self.flat(message)
            Task { [weak self] in
                let result = await handler?(flat) ?? Data("{}".utf8)
                try? self?.reply(id: replyID, resultJSON: result)
            }
            _ = method
            return
        }

        if message["method"] != nil {
            let flat = Self.flat(message)
            let preceding = notificationTail
            let handler = notificationHandler
            notificationTail = Task {
                await preceding?.value
                await handler?(flat)
            }
        }
    }

    private func fail(_ id: Int, _ error: Error) {
        let continuation = lock.withLock { pending.removeValue(forKey: id) }
        continuation?.resume(throwing: error)
    }

    private static func intID(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    /// Flatten one JSON-RPC object so handlers stay Sendable.
    private static func flat(_ value: Any?) -> [String: String] {
        guard let object = value as? [String: Any] else {
            if let value { return ["value": String(describing: value)] }
            return [:]
        }
        var result: [String: String] = [:]
        for (key, item) in object {
            if let text = item as? String {
                result[key] = text
            } else if let nested = item as? [String: Any] {
                if key == "params",
                   let encoded = try? JSONSerialization.data(withJSONObject: nested),
                   let json = String(data: encoded, encoding: .utf8) {
                    result["paramsJSON"] = json
                }
                let update = (nested["update"] as? [String: Any]) ?? nested
                if let title = update["title"] as? String { result["title"] = title }
                if let text = (update["content"] as? [String: Any])?["text"] as? String {
                    result["text"] = text
                }
                if let kind = update["sessionUpdate"] as? String { result["sessionUpdate"] = kind }
                result[key] = String(describing: nested)
            } else {
                result[key] = String(describing: item)
            }
        }
        return result
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
