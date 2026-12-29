import AppKit
import CoreGraphics
import GlideCore

/// Snapshot of macOS session and display presence read live right before opening a microphone.
/// Missing or unreadable fields fail closed into `.sessionStateUnknown`.
struct LiveSystemPresence: Equatable, Sendable {
    /// True when the screen is locked (`CGSSessionScreenIsLocked`). Nil when the session dictionary could not be read.
    var screenLocked: Bool?
    /// True when this user session is on the active console (`kCGSSessionOnConsoleKey`). Nil when unreadable.
    var sessionOnConsole: Bool?
    /// True when all online displays are asleep (`CGDisplayIsAsleep`). Nil when displays could not be enumerated.
    var displaysAsleep: Bool?

    /// Converts the raw reading into the set of standby pause reasons.
    /// Any uncertainty (nil session dictionary, missing console flag, unreadable displays) maps to `.sessionStateUnknown`.
    var blockers: Set<StandbyPauseReason> {
        var reasons: Set<StandbyPauseReason> = []
        guard let screenLocked, let sessionOnConsole else {
            reasons.insert(.sessionStateUnknown)
            if displaysAsleep == true { reasons.insert(.displayAsleep) }
            return reasons
        }
        if screenLocked { reasons.insert(.screenLocked) }
        if !sessionOnConsole { reasons.insert(.sessionInactive) }
        switch displaysAsleep {
        case .none:
            reasons.insert(.sessionStateUnknown)
        case .some(true):
            reasons.insert(.displayAsleep)
        case .some(false):
            break
        }
        return reasons
    }

    /// Interprets a `CGSessionCopyCurrentDictionary()` dictionary and display-sleep check.
    /// When `sessionDictionary` is nil, fails closed (`screenLocked = nil`, `sessionOnConsole = nil`).
    static func from(sessionDictionary: [String: Any]?, displaysAsleep: Bool?) -> LiveSystemPresence {
        guard let dict = sessionDictionary else {
            return LiveSystemPresence(screenLocked: nil, sessionOnConsole: nil, displaysAsleep: displaysAsleep)
        }
        // The key is there only while the screen is locked. Something else than an answer under it isn't "unlocked".
        let locked = dict["CGSSessionScreenIsLocked"].map(Self.boolValue) ?? false
        let onConsole = Self.boolValue(dict["kCGSSessionOnConsoleKey"])
        return LiveSystemPresence(screenLocked: locked, sessionOnConsole: onConsole, displaysAsleep: displaysAsleep)
    }

    /// Live macOS reading via `CGSessionCopyCurrentDictionary` and `CGDisplayIsAsleep`.
    nonisolated static func readLive() -> LiveSystemPresence {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        return from(sessionDictionary: dict, displaysAsleep: readLiveDisplaysAsleep())
    }

    private nonisolated static func boolValue(_ raw: Any?) -> Bool? {
        if let bool = raw as? Bool { return bool }
        if let number = raw as? NSNumber { return number.boolValue }
        return nil
    }

    private nonisolated static func readLiveDisplaysAsleep() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 else { return nil }
        return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
    }
}

/// Reports departures (sleep, display sleep, screen lock, another user's session) and returns
/// (wake, display wake, screen unlock, session active), and reads live macOS presence before
/// opening standby's microphone so a woken-but-locked Mac or a start on a locked Mac never listens.
@MainActor
final class AwayObserver: NSObject {
    /// Posted by macOS; there is no public constant for it.
    nonisolated static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    /// Posted by macOS when the screen is unlocked.
    nonisolated static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    private static let workspaceAwayEvents: [(Notification.Name, StandbyPauseReason)] = [
        (NSWorkspace.willSleepNotification, .systemAsleep),
        (NSWorkspace.screensDidSleepNotification, .displayAsleep),
        (NSWorkspace.sessionDidResignActiveNotification, .sessionInactive),
    ]

    private static let workspaceReturnEvents: [(Notification.Name, StandbyPauseReason)] = [
        (NSWorkspace.didWakeNotification, .systemAsleep),
        (NSWorkspace.screensDidWakeNotification, .displayAsleep),
        (NSWorkspace.sessionDidBecomeActiveNotification, .sessionInactive),
    ]

    private let workspaceCenter: NotificationCenter
    private let lockCenter: DistributedNotificationCenter
    private let lockEvent: Notification.Name
    private let unlockEvent: Notification.Name
    private let onAway: @MainActor () -> Void
    private let onReasonChange: (@MainActor (StandbyPauseReason, Bool) -> Void)?
    private let readPresence: @Sendable () -> LiveSystemPresence

    init(workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         lockCenter: DistributedNotificationCenter = .default(),
         lockEvent: Notification.Name = AwayObserver.screenLocked,
         unlockEvent: Notification.Name = AwayObserver.screenUnlocked,
         readPresence: @escaping @Sendable () -> LiveSystemPresence = { LiveSystemPresence.readLive() },
         onReasonChange: (@MainActor (StandbyPauseReason, Bool) -> Void)? = nil,
         onAway: @escaping @MainActor () -> Void) {
        self.workspaceCenter = workspaceCenter
        self.lockCenter = lockCenter
        self.lockEvent = lockEvent
        self.unlockEvent = unlockEvent
        self.readPresence = readPresence
        self.onReasonChange = onReasonChange
        self.onAway = onAway
        super.init()
        for (event, _) in Self.workspaceAwayEvents {
            workspaceCenter.addObserver(self, selector: #selector(handleWorkspaceAway(_:)), name: event, object: nil)
        }
        for (event, _) in Self.workspaceReturnEvents {
            workspaceCenter.addObserver(self, selector: #selector(handleWorkspaceReturn(_:)), name: event, object: nil)
        }
        // By default macOS holds distributed notifications back while the app is inactive, as a menu-bar app mostly is.
        lockCenter.addObserver(self, selector: #selector(handleScreenLocked), name: lockEvent, object: nil,
                               suspensionBehavior: .deliverImmediately)
        lockCenter.addObserver(self, selector: #selector(handleScreenUnlocked), name: unlockEvent, object: nil,
                               suspensionBehavior: .deliverImmediately)
    }

    /// Reads the live macOS session and display state. Never trusts cached notifications alone.
    func livePresenceBlockers() -> Set<StandbyPauseReason> {
        readPresence().blockers
    }

    func stop() {
        workspaceCenter.removeObserver(self)
        lockCenter.removeObserver(self)
    }

    @objc private func handleWorkspaceAway(_ note: Notification) {
        if let reason = Self.workspaceAwayEvents.first(where: { $0.0 == note.name })?.1 {
            onReasonChange?(reason, true)
        }
        onAway()
    }

    @objc private func handleWorkspaceReturn(_ note: Notification) {
        if let reason = Self.workspaceReturnEvents.first(where: { $0.0 == note.name })?.1 {
            onReasonChange?(reason, false)
        }
    }

    @objc private func handleScreenLocked() {
        onReasonChange?(.screenLocked, true)
        onAway()
    }

    @objc private func handleScreenUnlocked() {
        onReasonChange?(.screenLocked, false)
    }
}
