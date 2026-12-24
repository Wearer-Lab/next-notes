import Foundation

/// Central storage and environment isolation boundary for production stores.
///
/// In release builds (`!DEBUG && !NEXTNOTES_SELFTEST`), every isolation predicate is a
/// compile-time constant (`false` / `nil`), so production stores never reference `SelfTest`
/// directly and the Swift optimizer eliminates all test-only branches.
enum AppStorageEnvironment {
    /// True only when running inside a debug or self-test harness session.
    nonisolated static var isIsolated: Bool {
        AppRuntimeEnvironment.isSelfTestActive
    }

    /// The active harness scope flag (for example `"--selftest-settings-sheet"`), or `nil` in production.
    nonisolated static var activeScope: String? {
        AppRuntimeEnvironment.requestedSelfTestFlag
    }

    /// True only when running the settings-sheet fixture harness.
    nonisolated static var isSettingsFixture: Bool {
        activeScope == "--selftest-settings-sheet"
    }

    /// True when `activeScope` matches any of the given harness scopes.
    nonisolated static func matchesScope(_ scopes: Set<String>) -> Bool {
        guard let scope = activeScope else { return false }
        return scopes.contains(scope)
    }

    /// Default application support directory, redirected to an isolated per-process temp folder
    /// when `isIsolated` is true.
    nonisolated static var defaultSupportDirectory: URL {
#if DEBUG || NEXTNOTES_SELFTEST
        if AppRuntimeEnvironment.isSelfTestActive {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("NextNotesSelfTest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
#endif
        return AppIdentity.applicationSupportDirectory
    }

    /// Default `UserDefaults` suite, redirected to the isolated harness suite when `isIsolated` is true.
    nonisolated static var defaultUserDefaults: UserDefaults {
#if DEBUG || NEXTNOTES_SELFTEST
        AppRuntimeEnvironment.isSelfTestActive ? SelfTestHarnessDefaults.suite : .standard
#else
        .standard
#endif
    }

    /// Main-actor `UserDefaults` suite for stores that inherit saved model selection under harness runs.
    @MainActor static var sharedModelUserDefaults: UserDefaults {
#if DEBUG || NEXTNOTES_SELFTEST
        AppRuntimeEnvironment.isSelfTestActive ? SelfTestHarnessDefaults.shared : .standard
#else
        .standard
#endif
    }

    /// Validates a temporary settings-sheet fixture path in harness mode; returns `url` untouched in production.
    nonisolated static func resolvedSettingsFixturePath(_ url: URL) -> URL {
#if DEBUG || NEXTNOTES_SELFTEST
        if AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-settings-sheet" {
            return SelfTest.checkedSettingsFixturePath(url)
        }
#endif
        return url
    }
}
