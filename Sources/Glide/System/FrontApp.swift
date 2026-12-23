import AppKit

/// The app in front with its real process. macOS reports the process -1 for some running apps (Discord, Steam): two of
/// them would look like the same app, and nothing can be asked of that process or sent to it.
struct FrontApp {
    /// As macOS reports it; from `current` always the real one.
    var pid: pid_t
    var bundleID: String?
    var launchDate: Date?
    var isTerminated = false
    /// The `NSRunningApplication`, only to compare.
    var object: NSObject?
    var name: String?

    /// The app in front. When macOS reports no process for it, the owner of the front window, if that is provably the same
    /// app. Nil in any doubt. Two readings are comparable only when both come from here.
    @MainActor
    static func current(_ probe: FrontAppProbe = FrontAppProbe()) -> FrontApp? {
        guard var app = probe.frontmost() else { return nil }
        guard app.pid <= 0 else { return app }
        guard !app.isTerminated, let owner = probe.frontWindowOwner(), owner > 0, owner != probe.ownPID,
              let running = probe.running(owner), !running.isTerminated, running.isSame(as: app) else { return nil }
        app.pid = owner
        return app
    }

    /// The same, but an app whose process can't be found stays as macOS reports it (-1): it can be named, and everything that
    /// needs its process refuses.
    @MainActor
    static func known(_ probe: FrontAppProbe = FrontAppProbe()) -> FrontApp? { current(probe) ?? probe.frontmost() }

    @MainActor
    static func pid(_ probe: FrontAppProbe = FrontAppProbe()) -> pid_t? { current(probe)?.pid }

    /// Equal objects, and the same known bundle and launch date. Equal objects alone are not enough: how macOS compares two
    /// apps that both report -1 is not documented. The bundle and date alone are not either: a helper may share them.
    private func isSame(as other: FrontApp) -> Bool {
        guard let bundleID, bundleID == other.bundleID, let launchDate, launchDate == other.launchDate,
              let object, let otherObject = other.object else { return false }
        return object.isEqual(otherObject)
    }
}

extension FrontApp {
    init(_ app: NSRunningApplication) {
        self.init(pid: app.processIdentifier, bundleID: app.bundleIdentifier, launchDate: app.launchDate,
                  isTerminated: app.isTerminated, object: app, name: app.localizedName)
    }
}

/// What `FrontApp` asks of macOS. Tests answer it.
struct FrontAppProbe {
    var frontmost: @MainActor () -> FrontApp? = { NSWorkspace.shared.frontmostApplication.map { FrontApp($0) } }
    /// The process that owns the front ordinary window on screen, whichever app it is.
    var frontWindowOwner: @MainActor () -> pid_t? = { CommandTargetReader.frontWindow()?.owner }
    var running: @MainActor (pid_t) -> FrontApp? = { NSRunningApplication(processIdentifier: $0).map { FrontApp($0) } }
    var ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
}
