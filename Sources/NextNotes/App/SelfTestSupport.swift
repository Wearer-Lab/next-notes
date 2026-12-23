import AppKit
import Foundation

/// Release builds compile `SelfTest.requested` to `nil` and `SelfTest.isRunning` to `false`
/// so the optimizer dead-code-eliminates all self-test branches from production code.
enum SelfTest {
    @MainActor static var failed = false

    @MainActor static func requestTermination() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
            }
        }
    }

    static let downloadNotesModelFlag = "--download-notes-model"
    static let probeLocalModelsFlag = "--probe-local-models"
    static let outputFlag = "--selftest-out"
    static let timeoutFlag = "--selftest-timeout"

    static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func value(after flag: String) -> String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
            return nil
        }
        let next = arguments[index + 1]
        guard !next.hasPrefix("--") else { return nil }
        return next
    }

    static func parseFixtureClock(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

#if DEBUG || NEXTNOTES_SELFTEST
    private static let harnessFlags: Set<String> = [outputFlag, timeoutFlag]

    static let requested: String? = {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let named = arguments.filter { $0.hasPrefix("--selftest") && !harnessFlags.contains($0) }
        if arguments.contains("--selftest-acp-offered-options") {
            let allowed: Set<String> = ["--selftest-acp-offered-options", outputFlag, timeoutFlag]
            let extraFlags = arguments.filter { $0.hasPrefix("-") && !allowed.contains($0) }
            guard named == ["--selftest-acp-offered-options"], extraFlags.isEmpty else {
                print("ACP_OFFERED_OPTIONS_INVALID: conflicting diagnostic or live modifier")
                exit(1)
            }
        }
        if arguments.contains("--selftest-settings-sheet") {
            let allowed: Set<String> = [
                "--selftest-settings-sheet", outputFlag, timeoutFlag,
                "--settings-pane", "--settings-all-panes", "--width", "--via-open"
            ]
            let extraFlags = arguments.filter { $0.hasPrefix("-") && !allowed.contains($0) }
            guard named == ["--selftest-settings-sheet"], extraFlags.isEmpty else {
                print("SETTINGS_SHEET_FIXTURE_FAILED: conflicting live modifier or extra test flag")
                exit(1)
            }
        }
        if arguments.contains("--selftest-meeting-participant-observation") {
            let flag = "--selftest-meeting-participant-observation"
            let allowed: Set<String> = [flag, "--selftest-out", "--selftest-timeout"]
            let extraFlags = arguments.filter { $0.hasPrefix("-") && !allowed.contains($0) }
            let participantNamed = arguments.filter {
                $0.hasPrefix("--selftest") && !harnessFlags.contains($0)
            }
            let index = arguments.firstIndex(of: flag)!
            let mode = index + 1 < arguments.count ? arguments[index + 1] : ""
            guard participantNamed == [flag], extraFlags.isEmpty,
                  ["zoom", "meet", "contracts"].contains(mode) else {
                print("MEETING_PARTICIPANT_OBSERVATION_FAILED: invalid-or-conflicting-diagnostic")
                exit(1)
            }
        }
        if arguments.contains("--selftest-native-termination") {
            let allowed: Set<String> = ["--selftest-native-termination", "--native-termination-model",
                                        "--native-startup-case", "--native-startup-assets",
                                        "--native-termination-recording-mode",
                                        "--native-llama-owner-case", "--native-llama-owner-model",
                                        outputFlag, timeoutFlag]
            let extraFlags = arguments.filter { $0.hasPrefix("-") && !allowed.contains($0) }
            let hasStartupCase = arguments.contains("--native-startup-case")
            let hasStartupAssets = arguments.contains("--native-startup-assets")
            let mixedStartup = hasStartupCase
                && (arguments.contains("--native-termination-recording-mode")
                    || arguments.contains("--native-termination-model"))
            let hasOtherCase = arguments.contains("--native-llama-owner-case")
            let hasOtherModel = arguments.contains("--native-llama-owner-model")
            let mixedOther = hasOtherCase && (hasStartupCase || hasStartupAssets
                || arguments.contains("--native-termination-recording-mode")
                || arguments.contains("--native-termination-model"))
            guard named == ["--selftest-native-termination"], extraFlags.isEmpty,
                  hasStartupCase == hasStartupAssets, !mixedStartup,
                  hasOtherCase == hasOtherModel, !mixedOther else {
                print("NATIVE_TERMINATION_FAILED: conflicting diagnostic or live modifier")
                exit(1)
            }
        }
        return named.first
    }()

    static var isRunning: Bool { requested != nil }

    static func checkedSettingsFixturePath(_ candidate: URL) -> URL {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.standardizedFileURL
        let canonicalTemporary = temporary.resolvingSymlinksInPath()
        let raw = candidate.standardizedFileURL
        let canonical = raw.resolvingSymlinksInPath()
        let base = [temporary, canonicalTemporary].first { raw.path.hasPrefix($0.path + "/") }
        guard let base, canonical.path.hasPrefix(canonicalTemporary.path + "/") else {
            print("SETTINGS_SHEET_FIXTURE_FAILED: temporary input path escaped its root")
            exit(1)
        }
        var cursor = raw
        while cursor.path != base.path {
            let attributes = try? manager.attributesOfItem(atPath: cursor.path)
            if attributes?[.type] as? FileAttributeType == .typeSymbolicLink {
                print("SETTINGS_SHEET_FIXTURE_FAILED: temporary input contains a symlink entry")
                exit(1)
            }
            cursor.deleteLastPathComponent()
        }
        return canonical
    }

    @MainActor static func diagnostic(_ line: String) {
        let text = line + "\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        guard isRunning, let path = outputPath else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    static var fixtureClock: Date? {
        guard requested == "--selftest-toolloop-live",
              let value = value(after: "--fixture-now") else { return nil }
        return parseFixtureClock(value)
    }

    static let timeout: Double = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: timeoutFlag),
              index + 1 < arguments.count,
              let seconds = Double(arguments[index + 1]), seconds > 0
        else { return defaultTimeout }
        return seconds
    }()

    private static var defaultTimeout: Double {
        let flat: Double = 300
        if requested == "--selftest-toolloop-live" {
            let caseCount: Int
            if CommandLine.arguments.contains("--quick") {
                caseCount = LiveEvalCases.quickIDs.count
            } else if let only = value(after: "--only") {
                caseCount = only.split(separator: ",").filter { !$0.isEmpty }.count
            } else {
                caseCount = LiveEvalCases.all.count
            }
            return max(flat, Double(caseCount) * 300 + 300)
        }
        guard requested == "--selftest-cleanup" else { return flat }

        let modelBacked: Set<String> = [
            "apple", "apple-grammar", "s1", "chain", "app-llm", "minicpm",
        ]
        let choice = value(after: "--selftest-cleanup") ?? "all"
        let passes = choice == "all"
            ? modelBacked.count
            : choice == "app-llm-compare" ? 4
            : (modelBacked.contains(choice) ? 1 : 0)
        guard passes > 0 else { return flat }

        let perFixture: Double = 90
        return max(flat, Double(passes * CleanupEvalCases.all.count) * perFixture)
    }

    static let outputPath: String? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: outputFlag), index + 1 < arguments.count else {
            return nil
        }
        return arguments[index + 1]
    }()
#else
    static let requested: String? = nil
    static var isRunning: Bool { false }
    static var fixtureClock: Date? { nil }
    static let timeout: Double = 300
    static let outputPath: String? = nil

    static func checkedSettingsFixturePath(_ candidate: URL) -> URL {
        candidate.standardizedFileURL
    }

    @MainActor static func diagnostic(_ line: String) {
        let text = line + "\n"
        FileHandle.standardOutput.write(Data(text.utf8))
    }
#endif
}
