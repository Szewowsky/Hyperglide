import Foundation
import os

/// One disk read at a time, away from the main thread. A timeout releases the caller, but only the disk can free the slot.
public final class AllowedAppsReader: Sendable {
    private let list: AllowedApps
    private let limit: TimeInterval
    private let slot = DispatchSemaphore(value: 1)

    public init(_ list: AllowedApps, limit: TimeInterval = 2) {
        self.list = list
        self.limit = limit
    }

    /// nil when another read is still running or the disk didn't answer in time.
    public func read<T: Sendable>(_ body: @escaping @Sendable (AllowedApps) -> T) async -> T? {
        await withCheckedContinuation { waiting in
            guard slot.wait(timeout: .now()) == .success else { return waiting.resume(returning: nil) }
            let pending = OSAllocatedUnfairLock(initialState: Optional(waiting))
            @Sendable func answer(_ value: T?) {
                pending.withLock { ticket in
                    defer { ticket = nil }
                    return ticket
                }?.resume(returning: value)
            }
            let queue = DispatchQueue.global(qos: .userInitiated)
            queue.asyncAfter(deadline: .now() + limit) { answer(nil) }
            queue.async { [list, slot] in
                let result = body(list)
                slot.signal()
                answer(result)
            }
        }
    }
}
