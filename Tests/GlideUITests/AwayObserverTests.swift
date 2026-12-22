import AppKit
import XCTest
@testable import Glide

@MainActor
final class AwayObserverTests: XCTestCase {
    /// Never the real lock notification: other apps on this Mac listen to it.
    private let lockEvent = Notification.Name("app.hyperglide.tests.locked.\(UUID().uuidString)")

    func testSleepDisplaySleepAndSessionSwitchReportAway() {
        let center = NotificationCenter()
        var count = 0
        let observer = AwayObserver(workspaceCenter: center, lockEvent: lockEvent) { count += 1 }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(count, 3)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(count, 3, "coming back is not leaving")
        observer.stop()
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(count, 3, "stopped")
    }

    func testLockingTheScreenReportsAway() async throws {
        XCTAssertEqual(AwayObserver.screenLocked.rawValue, "com.apple.screenIsLocked")
        var count = 0
        let observer = AwayObserver(workspaceCenter: NotificationCenter(), lockEvent: lockEvent) { count += 1 }
        defer { observer.stop() }
        DistributedNotificationCenter.default().postNotificationName(lockEvent, object: nil, userInfo: nil, deliverImmediately: true)
        for _ in 0..<200 where count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(count, 1)
    }
}
