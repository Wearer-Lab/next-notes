import Foundation
import NextNotesCore

/// One-click installer/uninstaller for `#nextnote`-tagged Claude Code async hooks in
/// `~/.claude/settings.json` (Roadmap 05 U3.1).
public enum ClaudeCodeHookInstaller {
    public static var defaultSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    public static var defaultSocketURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("NextNotes", isDirectory: true)
            .appendingPathComponent("hooks.sock")
    }

    public static var defaultTokenURL: URL {
        defaultSocketURL.deletingLastPathComponent().appendingPathComponent("hooks.token")
    }

    public static func install(
        settingsURL: URL = defaultSettingsURL,
        socketURL: URL = defaultSocketURL,
        tokenURL: URL = defaultTokenURL
    ) throws {
        let existing = loadJSON(at: settingsURL)
        let merged = ClaudeCodeHookConfigMerger.mergeHooks(
            into: existing,
            socketPath: socketURL.path,
            bearerTokenPath: tokenURL.path
        )
        try saveJSON(merged, to: settingsURL)
    }

    public static func uninstall(settingsURL: URL = defaultSettingsURL) throws {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return }
        let existing = loadJSON(at: settingsURL)
        let cleaned = ClaudeCodeHookConfigMerger.removeHooks(from: existing)
        try saveJSON(cleaned, to: settingsURL)
    }

    private static func loadJSON(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    private static func saveJSON(_ dict: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONSerialization.data(
            withJSONObject: dict,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url, options: .atomic)
    }
}
