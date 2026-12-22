import Foundation
import IOKit.pwr_mgt

struct AgentSessionPowerAssertion: Sendable {
    var acquire: @Sendable () -> UInt32?
    var release: @Sendable (UInt32) -> Void

    static let live = Self.live(reason: "CodexBar: local agent session is live")
    static let resetCredit = Self.live(reason: "CodexBar: waiting to apply a Codex reset credit")

    private static func live(reason: String) -> Self {
        Self(acquire: {
            var assertion: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &assertion)
            return result == kIOReturnSuccess ? assertion : nil
        }, release: { _ = IOPMAssertionRelease($0) })
    }
}
