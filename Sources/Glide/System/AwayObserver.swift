import AppKit

/// Reports that nobody can see the screen any more: the Mac goes to sleep, the display turns off, the screen
/// locks or another user's session comes to the front.
@MainActor
final class AwayObserver: NSObject {
    /// Posted by macOS; there is no public constant for it.
    nonisolated static let screenLocked = Notification.Name("com.apple.screenIsLocked")

    private static let workspaceEvents = [
        NSWorkspace.willSleepNotification,
        NSWorkspace.screensDidSleepNotification,
        NSWorkspace.sessionDidResignActiveNotification,
    ]

    private let workspaceCenter: NotificationCenter
    private let lockCenter: DistributedNotificationCenter
    private let onAway: @MainActor () -> Void

    init(workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         lockCenter: DistributedNotificationCenter = .default(),
         lockEvent: Notification.Name = AwayObserver.screenLocked,
         onAway: @escaping @MainActor () -> Void) {
        self.workspaceCenter = workspaceCenter
        self.lockCenter = lockCenter
        self.onAway = onAway
        super.init()
        for event in Self.workspaceEvents {
            workspaceCenter.addObserver(self, selector: #selector(userLeft), name: event, object: nil)
        }
        // By default macOS holds distributed notifications back while the app is inactive, as a menu-bar app mostly is.
        lockCenter.addObserver(self, selector: #selector(userLeft), name: lockEvent, object: nil,
                               suspensionBehavior: .deliverImmediately)
    }

    func stop() {
        workspaceCenter.removeObserver(self)
        lockCenter.removeObserver(self)
    }

    @objc private func userLeft() { onAway() }
}
