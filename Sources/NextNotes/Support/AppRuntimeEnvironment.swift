/// Central runtime boundary separating shipping code from selftest/diagnostic flags.
///
/// In `DEBUG` and `NEXTNOTES_SELFTEST` builds, properties delegate directly to `SelfTest`.
/// In Release builds, all values compile to constants so the optimizer can dead-strip
/// selftest branches with zero runtime overhead.
enum AppRuntimeEnvironment: Sendable {
    #if DEBUG || NEXTNOTES_SELFTEST
    nonisolated static var isSelfTestActive: Bool {
        SelfTest.isRunning
    }

    nonisolated static var requestedSelfTestFlag: String? {
        SelfTest.requested
    }
    #else
    nonisolated static let isSelfTestActive: Bool = false
    nonisolated static let requestedSelfTestFlag: String? = nil
    #endif

    /// Returns `true` when the active selftest launch flag exactly matches `flag`.
    nonisolated static func isRequested(_ flag: String) -> Bool {
        #if DEBUG || NEXTNOTES_SELFTEST
        SelfTest.requested == flag
        #else
        false
        #endif
    }

    /// Returns `true` when the active selftest launch flag is contained in `flags`.
    nonisolated static func isAnyRequested(_ flags: Set<String>) -> Bool {
        #if DEBUG || NEXTNOTES_SELFTEST
        guard let requested = SelfTest.requested else { return false }
        return flags.contains(requested)
        #else
        false
        #endif
    }
}
