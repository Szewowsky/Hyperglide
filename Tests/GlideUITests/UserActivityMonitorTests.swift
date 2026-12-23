import XCTest
@testable import Glide

@MainActor
final class UserActivityMonitorTests: XCTestCase {
    func testThePointerIsWatchedOnlyWhileTheAgentWorks() {
        let monitor = UserActivityMonitor()
        monitor.agentActive = true
        XCTAssertFalse(monitor.isWatchingPointerForTesting, "not started")
        monitor.agentActive = false
        monitor.start()
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
        monitor.agentActive = true
        XCTAssertTrue(monitor.isWatchingPointerForTesting)
        monitor.start()
        monitor.agentActive = false
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
        monitor.agentActive = true
        monitor.stop()
        XCTAssertFalse(monitor.isWatchingPointerForTesting)
    }
}
