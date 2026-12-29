import Foundation
import IOKit.pwr_mgt

/// Keeps the screen on without touching any setting of the Mac. macOS drops the request by itself when the process ends.
enum ScreenAwake {
    /// Returns what takes the request back, or nil when macOS refused it.
    @MainActor
    static func keep() -> (@MainActor () -> Void)? {
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Hyperglide: remote access" as CFString, &id)
        guard result == kIOReturnSuccess else { return nil }
        return { IOPMAssertionRelease(id) }
    }
}
