import AppKit
import Foundation

extension BrowserCDPClient {
    /// Explicit private diagnostic only: no DOM injection, action, activity write or
    /// snapshot-cache replacement. Full reply caps are not yet a production contract.
    @MainActor
    static func meetingParticipantAXObservation(targetID: String, expectedURL: String) async throws -> String {
        guard MeetingParticipantObservationProbe.isRequested else {
            throw AgentError.backendUnavailable("The participant diagnostic was not requested.")
        }
        guard let before = await probe(),
              case .selected(let beforeIndex) = MeetingParticipantObservationProbe.meetSelection(before.targets) else {
            throw AgentError.backendUnavailable("The selected Meet tab is unavailable or ambiguous.")
        }
        let target = before.targets[beforeIndex]
        guard target.id == targetID, target.url == expectedURL else {
            throw AgentError.backendUnavailable("The selected Meet tab changed before observation.")
        }
        try Task.checkCancellation()
        let raw = try await command("Accessibility.getFullAXTree", params: [:],
            webSocketURL: target.webSocketDebuggerURL)
        try Task.checkCancellation()
        guard let after = await probe(),
              case .selected(let afterIndex) = MeetingParticipantObservationProbe.meetSelection(after.targets) else {
            throw AgentError.backendUnavailable("The Meet tab became unavailable or ambiguous.")
        }
        let current = after.targets[afterIndex]
        guard current.id == target.id, current.url == expectedURL,
              current.webSocketDebuggerURL == target.webSocketDebuggerURL else {
            throw AgentError.backendUnavailable("The Meet tab changed during observation.")
        }
        return raw
    }

    static func evaluate(_ expression: String, webSocketURL: String) async throws -> String {
        let raw = try await command(
            "Runtime.evaluate",
            params: ["expression": expression, "returnByValue": true],
            webSocketURL: webSocketURL
        )
        return raw
    }

    static func command(
        _ method: String,
        params: [String: Any],
        webSocketURL: String
    ) async throws -> String {
        let task = try await CDPConnectionPool.shared.socket(for: webSocketURL)
        do {
            return try await sendCommand(method, params: params, task: task)
        } catch CommandError.unsupportedMethod {
            throw CommandError.unsupportedMethod
        } catch {
            // Reconnect once if a pooled socket closed between commands.
            await CDPConnectionPool.shared.invalidate(webSocketURL)
            let fresh = try await CDPConnectionPool.shared.socket(for: webSocketURL)
            return try await sendCommand(method, params: params, task: fresh)
        }
    }

    static func sendCommand(
        _ method: String, params: [String: Any], task: URLSessionWebSocketTask, isAction: Bool = false
    ) async throws -> String {
        if isAction, await !HumanInputWatch.mayPostAnotherEvent() { return await HumanInputWatch.pausedSentence }
        let id = await CDPConnectionPool.shared.nextID()
        let payload = encode(method: method, params: params, id: id)
        // CDP is a text-frame protocol. Measured against real Chrome 153 on 2026-09-22:
        // the same envelope sent as a binary `.data` frame makes the DevTools server tear
        // the TCP socket down without a CLOSE frame, so the command reads as "did not
        // answer"; sent as a text frame it replies in milliseconds. The python CDP
        // fixture accepted binary frames, which is why `--selftest-browser` never saw
        // this and a real browser did.
        let didSend = await withBoundedWait(.seconds(4)) { () -> Bool in
            do {
                try await task.send(.string(String(decoding: payload, as: UTF8.self)))
                return true
            } catch {
                return false
            }
        }
        guard didSend == true else {
            throw AgentError.backendUnavailable("Browser debugger did not accept \(method).")
        }
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            // `receive()` itself has no deadline. A debugger that accepts the
            // socket but never replies must not park authorization forever.
            let remaining = Duration.milliseconds(
                Int64(max(1, deadline.timeIntervalSinceNow * 1_000))
            )
            let received = await withBoundedWait(remaining) { () -> URLSessionWebSocketTask.Message? in
                try? await task.receive()
            }
            guard let message = received ?? nil else {
                throw AgentError.backendUnavailable("Browser debugger did not answer \(method).")
            }
            let data: Data
            switch message {
            case .data(let value):
                data = value
            case .string(let value):
                data = Data(value.utf8)
            @unknown default:
                continue
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["id"] as? Int) == id
            else {
                continue
            }
            if let error = object["error"] as? [String: Any] {
                if error["code"] as? Int == -32601 {
                    throw CommandError.unsupportedMethod
                }
                throw AgentError.backendUnavailable(String(describing: error))
            }
            if let result = object["result"] as? [String: Any] {
                if result["exceptionDetails"] != nil {
                    throw AgentError.backendUnavailable("The browser could not complete the action.")
                }
                if let inner = result["result"] as? [String: Any],
                   let value = inner["value"] {
                    return String(describing: value)
                }
                if let text = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
                   let string = String(data: text, encoding: .utf8) {
                    return string
                }
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw AgentError.backendUnavailable("Browser debugger did not answer \(method).")
    }

    static func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AgentError.backendUnavailable("Browser debugger HTTP \(http.statusCode)")
        }
        return data
    }
}
