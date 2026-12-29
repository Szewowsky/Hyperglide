import AppKit
import Combine
import GlideCore

/// The app part of a task. The loop owns it from acceptance, including the time spent opening the app.
@MainActor
final class RemoteTasks {
    struct Host {
        var setPlace: @MainActor (TaskPlace?) -> Void = { _ in }
        var running: @MainActor (String) -> [InstalledApps.Copy] = { InstalledApps.running($0) }
        var open: @MainActor (URL, Bool) async -> InstalledApps.Copy? = { await InstalledApps.open($0, activates: $1) }
        var activate: @MainActor (InstalledApps.Copy) -> Void = { AppLauncher.activateTaskCopy($0) }
        var front: @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var control: @MainActor (pid_t) async -> InstalledApps.Control = { await InstalledApps.control($0) }
        /// For the card, only while the task has its place.
        var picture: @MainActor (UUID) -> MCPTaskPicture = { _ in .none(.off) }
        var watchExit: @MainActor (pid_t, @escaping @MainActor () -> Void) -> AnyCancellable = { pid, quit in
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
                .receive(on: DispatchQueue.main)
                .sink { note in
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          app.processIdentifier == pid else { return }
                    MainActor.assumeIsolated { quit() }
                }
        }
    }

    private let remote: RemoteAccess
    private let agent: AgentController
    private let host: Host
    private var subscriptions: Set<AnyCancellable> = []
    private var place: TaskPlace?
    private var exit: AnyCancellable?
    private var deadline: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    /// Short enough for a second from the signal to silence, the release of a drag included.
    private static let interval = Duration.milliseconds(250)

    init(remote: RemoteAccess, agent: AgentController, host: Host, listening: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
         ended: @escaping (AgentTaskStatus) -> Void) {
        self.remote = remote
        self.agent = agent
        self.host = host
        let tasks = MCPTaskRegistry(now: remote.host.now, sleep: remote.host.sleep) { [weak self] id, copy, text in
            self?.begin(id, copy, text)
        }
        remote.tasks = tasks
        tasks.onWithdrawal = { [weak remote] in remote?.end(.lost(.consent)) }
        agent.agentTaskMayControl = remote.host.mayControl
        tasks.live = { [weak agent] in agent?.agentTask }
        // Until the app is open and in front, nothing says yet what may be seen.
        tasks.picture = { [weak self] id in
            guard let self, place != nil else { return .waiting }
            return self.host.picture(id)
        }
        agent.onAgentTaskEnd = { [weak self] result in
            guard let self else { return }
            deadline?.cancel()
            deadline = nil
            watch?.cancel()
            watch = nil
            exit = nil
            place?.close()
            place = nil
            host.setPlace(nil)
            self.agent.agentTaskView = nil
            if let id = tasks.runningID { tasks.finish(id, result: result) }
            ended(result.status)
            if result.status.reason == .appDenied { remote.taskApps.list.setChecked(false, for: result.app.bundleID) }
            if result.status.reason == .accessEnded, !remote.host.mayControl() { remote.end(.lost(.control)) }
        }
        // Everything outside the loop that ends a task, with its reason. The first one counts (`AgentController.endAgentTask`).
        // The agent's own side: stopped, channel closed, agent gone.
        tasks.onEnd = { [weak agent] in agent?.endAgentTask($0) }
        // The user or the Mac: user active, Mac locked.
        end(on: remote.interrupted)
        // Before the microphone listens, so that the bar lets go of the task's label and words.
        end(on: listening.filter { $0 }.map { _ in .userActive })
        end(on: remote.ended.map { _ in .accessEnded })
        end(on: remote.$apps.filter { [weak agent] apps in
            guard let id = agent?.agentTask?.app.bundleID else { return false }
            return !apps.contains { $0.id == id && $0.state == .ready }
        }.map { _ in .accessEnded })
        remote.$status.map { $0 != nil }.removeDuplicates().sink { [weak agent] on in
            if on { agent?.prewarm() }
        }.store(in: &subscriptions)
    }

    private func end(on source: some Publisher<AgentTaskReason, Never>) {
        source.sink { [weak agent] in agent?.endAgentTask($0) }.store(in: &subscriptions)
    }

    private func begin(_ id: UUID, _ copy: AllowedApps.Installation, _ text: String) {
        let start = remote.host.now()
        let app = TaskApp(bundleID: copy.app.id, name: copy.app.name, otherNames: [copy.app.fileName])
        let accepted = agent.startAgentTask(text, app: app) { [weak self] in
            guard let self else { return .accessEnded }
            return await prepare(id, copy, start, app)
        }
        guard accepted else {
            remote.tasks?.finish(id, reason: .modelFailed)
            return
        }
        arm(id, until: start + 20 * NSEC_PER_SEC, reason: .appFailed)
        watch = Task { [weak remote, sleep = remote.host.sleep] in
            while !Task.isCancelled, remote?.tasks?.runningID == id {
                await sleep(Self.interval)
                if !Task.isCancelled { remote?.checkDuringTask() }
            }
        }
    }

    /// Independent of the launch callback. Even a system that never answers cannot hold up an end.
    private func arm(_ id: UUID, until end: UInt64, reason: AgentTaskReason) {
        deadline?.cancel()
        deadline = Task { [weak self, now = remote.host.now, sleep = remote.host.sleep] in
            while !Task.isCancelled {
                let time = now()
                if time >= end {
                    if self?.remote.tasks?.runningID == id { self?.agent.endAgentTask(reason) }
                    return
                }
                await sleep(.nanoseconds(Int64(end - time)))
            }
        }
    }

    private func prepare(_ id: UUID, _ copy: AllowedApps.Installation, _ start: UInt64, _ app: TaskApp) async -> AgentTaskReason? {
        let url = URL(fileURLWithPath: copy.path)
        func live() -> Bool {
            !Task.isCancelled && remote.tasks?.runningID == id && remote.isAccessOn && remote.host.now() < start + 20 * NSEC_PER_SEC
        }
        // Ask again after registration. The periodic read may have the disk slot.
        while live() {
            if let allowed = await remote.reader.stillAllows(copy) {
                guard allowed else { return .accessEnded }
                break
            }
            await remote.host.sleep(.milliseconds(100))
        }
        guard live() else { return .appFailed }
        // Reopening a running app also asks it for a window when its last one was closed.
        guard let opened = await host.open(url, true), live() else { return .appFailed }
        // macOS may bring another copy although the checked one runs.
        guard let selected = opened.isFrom(url) ? opened : host.running(copy.app.id).first(where: { $0.isFrom(url) }) else { return .appFailed }
        let pid = selected.process
        exit = host.watchExit(pid) { [weak self] in
            if self?.remote.tasks?.runningID == id { self?.agent.endAgentTask(.appFailed) }
        }
        guard host.running(copy.app.id).contains(selected) else { return .appFailed }
        host.activate(selected)
        while live() {
            if host.front() == pid {
                let control = await host.control(pid)
                guard live() else { return .appFailed }
                if control == .denied { return .appDenied }
                if control == .allowed, host.front() == pid, host.running(copy.app.id).contains(selected) {
                    let selectedPlace = TaskPlace(app: app, copy: selected, host: host, remote: remote) { [weak self] reason in
                        if self?.remote.tasks?.runningID == id { self?.agent.endAgentTask(reason) }
                    }
                    place = selectedPlace
                    agent.agentTaskView = { [weak selectedPlace] in await selectedPlace?.ready() }
                    host.setPlace(selectedPlace)
                    arm(id, until: start + 600 * NSEC_PER_SEC, reason: .timeLimit)
                    return nil
                }
            }
            await remote.host.sleep(.milliseconds(50))
        }
        return .appFailed
    }
}
