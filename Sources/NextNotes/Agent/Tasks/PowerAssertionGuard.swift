import Foundation
import IOKit.pwr_mgt

/// Holds a native macOS `IOPMAssertion` (`kIOPMAssertionTypePreventUserIdleSystemSleep`)
/// while active agent or ACP tasks are running, releasing automatically when the last
/// active task completes or cancels (Roadmap 04 G1.5).
@MainActor
final class PowerAssertionGuard {
    static let shared = PowerAssertionGuard()

    private var activeTaskIDs: Set<String> = []
    private var assertionID: IOPMAssertionID = 0
    private var isHoldingAssertion = false

    private init() {}

    var isActive: Bool { isHoldingAssertion }

    func acquire(for taskID: String, reason: String = "Next Notes agent task in progress") {
        let inserted = activeTaskIDs.insert(taskID).inserted
        guard inserted, !isHoldingAssertion else { return }
        var id: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if status == kIOReturnSuccess {
            assertionID = id
            isHoldingAssertion = true
        }
    }

    func release(for taskID: String) {
        activeTaskIDs.remove(taskID)
        guard activeTaskIDs.isEmpty, isHoldingAssertion else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isHoldingAssertion = false
    }

    func releaseAll() {
        activeTaskIDs.removeAll()
        guard isHoldingAssertion else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isHoldingAssertion = false
    }
}
