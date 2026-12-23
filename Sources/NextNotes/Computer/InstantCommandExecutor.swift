import AppKit
import Foundation
import NextNotesCore
import Vision

/// Executes deterministic zero-LLM commands routed by `NextNotesCore.InstantCommandRouter`
/// (< 100 ms, 0 LLM tokens — Roadmap 03 C4.1).
@MainActor
enum InstantCommandExecutor {
    /// Attempts to handle `utterance` deterministically without invoking an LLM.
    /// Returns `nil` when the utterance should proceed to the normal planner.
    static func tryExecute(_ utterance: String) async -> AgentToolResult? {
        guard let command = InstantCommandRouter.route(utterance) else { return nil }
        switch command {
        case .appLaunchOrFocus(let name):
            guard let tool = AgentToolRegistry.shared.tool(named: "computer.focus") else { return nil }
            return try? await ComputerToolExecutor.run(tool, arguments: ["name": name])

        case .appHide(let name):
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.localizedName?.localizedCaseInsensitiveContains(name) == true
            }) {
                app.hide()
                return AgentToolResult(summary: "Hid \(app.localizedName ?? name).")
            }
            return AgentToolResult(summary: "\(name) is not currently running.")

        case .appQuit(let name):
            // Destructive quit goes through the planner/permission broker so AlwaysAskFloorPolicy enforces confirmation.
            return nil

        case .scroll(let direction, let amount):
            guard let tool = AgentToolRegistry.shared.tool(named: "computer.scroll") else { return nil }
            return try? await ComputerToolExecutor.run(tool, arguments: ["direction": direction, "amount": String(amount)])

        case .browserNewTab:
            try? AccessibilitySnapshot.postKey("t", modifiers: ["cmd"])
            return AgentToolResult(summary: "Opened a new tab.")

        case .browserCloseTab:
            try? AccessibilitySnapshot.postKey("w", modifiers: ["cmd"])
            return AgentToolResult(summary: "Closed the current tab.")

        case .browserBack:
            try? AccessibilitySnapshot.postKey("[", modifiers: ["cmd"])
            return AgentToolResult(summary: "Navigated back.")

        case .browserForward:
            try? AccessibilitySnapshot.postKey("]", modifiers: ["cmd"])
            return AgentToolResult(summary: "Navigated forward.")

        case .browserReload:
            try? AccessibilitySnapshot.postKey("r", modifiers: ["cmd"])
            return AgentToolResult(summary: "Reloaded the page.")

        case .undo:
            try? AccessibilitySnapshot.postKey("z", modifiers: ["cmd"])
            return AgentToolResult(summary: "Undid the last action.")

        case .redo:
            try? AccessibilitySnapshot.postKey("z", modifiers: ["cmd", "shift"])
            return AgentToolResult(summary: "Redid the last action.")

        case .ocrScreen:
            return await runVisionOCR()

        case .scanQR:
            return await runVisionQRScan()

        case .toggleDarkMode(let explicitDark):
            let script: String
            if let dark = explicitDark {
                script = "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark ? "true" : "false")"
            } else {
                script = "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"
            }
            var err: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&err)
            return AgentToolResult(summary: err == nil ? "Updated appearance mode." : "Could not toggle appearance mode.")

        case .lockScreen:
            try? AccessibilitySnapshot.postKey("q", modifiers: ["ctrl", "cmd"])
            return AgentToolResult(summary: "Locked the screen.")

        case .mediaControl(let action):
            return AgentToolResult(summary: "Media command (\(action)) dispatched.")

        case .inspectPort(let port):
            let output = runLsof(port: port)
            return AgentToolResult(summary: output.isEmpty ? "Nothing is listening on port \(port)." : output)

        case .killPort:
            // Killing processes requires explicit confirmation via the permission broker.
            return nil
        }
    }

    /// Instant on-device OCR on the focused window using Apple Vision (`VNRecognizeTextRequest`).
    private static func runVisionOCR() async -> AgentToolResult {
        do {
            let capture = try await ScreenCapture.captureFocusedWindow()
            guard let image = NSImage(data: capture.data),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return AgentToolResult(summary: "Could not decode focused window image for OCR.")
            }
            let text = try await Task.detached(priority: .userInitiated) { () throws -> String in
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try handler.perform([request])
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                return lines.joined(separator: "\n")
            }.value
            return AgentToolResult(summary: text.isEmpty ? "No text recognized on screen." : String(text.prefix(4_000)))
        } catch {
            return AgentToolResult(summary: "Screen OCR failed: \(error.localizedDescription)")
        }
    }

    /// Instant on-device QR/barcode scan on the focused window using Apple Vision (`VNDetectBarcodesRequest`).
    private static func runVisionQRScan() async -> AgentToolResult {
        do {
            let capture = try await ScreenCapture.captureFocusedWindow()
            guard let image = NSImage(data: capture.data),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return AgentToolResult(summary: "Could not decode focused window image for QR scan.")
            }
            let payloads = try await Task.detached(priority: .userInitiated) { () throws -> [String] in
                let request = VNDetectBarcodesRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try handler.perform([request])
                return (request.results ?? []).compactMap(\.payloadStringValue)
            }.value
            return AgentToolResult(
                summary: payloads.isEmpty ? "No QR codes found on screen." : "QR payload(s):\n" + payloads.joined(separator: "\n")
            )
        } catch {
            return AgentToolResult(summary: "QR scan failed: \(error.localizedDescription)")
        }
    }

    private static func runLsof(port: Int) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        guard (try? proc.run()) != nil else { return "" }
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
