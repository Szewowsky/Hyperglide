import Foundation

/// Waits until `condition` holds, at most `limit` of real time, and returns either way: the assertion after it decides.
/// For results that a timer or another main-thread task brings. A fixed sleep fails when a busy machine runs that task late.
@MainActor
func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
}
