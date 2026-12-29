import AppKit
import GlideCore

/// One lifetime per selected copy. Losing the front invalidates reads AND the rest of the action,
/// even if activation brings the app back before the next check.
@MainActor
final class TaskPlace {
    let app: TaskApp
    let pid: pid_t
    private let host: RemoteTasks.Host
    let copy: InstalledApps.Copy
    private let remote: RemoteAccess
    private let end: (AgentTaskReason) -> Void
    private var returning: Task<Void, Never>?
    private var deadline: UInt64?
    private var ended = false
    private(set) var revision = 0
    var invalidate: (() -> Void)?

    init(app: TaskApp, copy: InstalledApps.Copy, host: RemoteTasks.Host, remote: RemoteAccess,
         end: @escaping (AgentTaskReason) -> Void) {
        self.app = app
        self.copy = copy
        pid = copy.process
        self.host = host
        self.remote = remote
        self.end = end
    }

    func close() {
        ended = true
        returning?.cancel()
        returning = nil
        invalidate?()
    }

    var inFront: Bool {
        guard !ended, remote.isAccessOn, !ended else { return false }
        guard remote.host.presence().blockers.isEmpty else { end(.macLocked); return false }
        guard pid > 0, host.running(app.bundleID).contains(copy) else { end(.appFailed); return false }
        let now = remote.host.now()
        if let deadline, now > deadline { end(.appLeft); return false }
        if host.front() == pid {
            deadline = nil
            return true
        }
        if let deadline {
            if now >= deadline { end(.appLeft) }
            return false
        }
        guard revision == 0 else { end(.appLeft); return false }
        revision += 1
        deadline = now + 5 * NSEC_PER_SEC
        invalidate?()
        host.activate(copy)
        returning = Task { [weak self, sleep = remote.host.sleep] in
            while !Task.isCancelled, self?.inFront == false, self?.ended == false {
                await sleep(.milliseconds(50))
            }
        }
        return false
    }

    func ready() async -> (pid: pid_t, revision: Int)? {
        guard !Task.isCancelled else { return nil }
        if !inFront {
            await returning?.value
            guard !Task.isCancelled, inFront else { return nil }
        }
        return (pid, revision)
    }
}
