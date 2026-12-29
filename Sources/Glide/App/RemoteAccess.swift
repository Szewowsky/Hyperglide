import Combine
import Foundation
import GlideCore

/// The time for which the user let agents give Hyperglide tasks without asking about each start. It lives in memory only, so
/// Hyperglide and the Mac always start without it.
///
/// Everything here happens on the main actor, where the user's changes happen too. So a question and what follows from it are one
/// turn, and there is one end, whoever comes first.
@MainActor
final class RemoteAccess: ObservableObject, MCPTaskGate {
    /// Whether this program lets the user turn remote access on. It turns nothing on and gives no consent: every start is without it, and
    /// the user presses the button in Settings. Nothing else is asked about it, neither settings, the disk nor the way Hyperglide was started.
    nonisolated static let isReleased = true

    enum Length: CaseIterable {
        case hour, eightHours, untilOff

        var nanoseconds: UInt64? {
            switch self {
            case .hour: 3600 * NSEC_PER_SEC
            case .eightHours: 8 * 3600 * NSEC_PER_SEC
            case .untilOff: nil
            }
        }
    }

    /// What has to be there to turn it on, in the order of the window. Without any but the model it also ends.
    enum Condition: CaseIterable { case consent, app, model, control, asking }

    enum End: Equatable { case turnedOff, time, lost(Condition), quit }

    enum Problem: Equatable { case macNotOpen, screenNotKept, inputNotWatched }

    /// What the orb and the menu bar show while it is on.
    struct Status: Equatable {
        /// Rounded up. nil until turned off.
        var minutesLeft: Int?
    }

    /// The app and the Mac around it. Tests bring their own, so nothing real is kept awake or watched.
    struct Host {
        /// Of the model the user chose. nil when a task could start now.
        var modelObstacle: @MainActor () -> MCPTaskObstacle?
        /// The general consent of macOS.
        var mayControl: @MainActor () -> Bool
        var isBusy: @MainActor () -> Bool
        var show: @MainActor (SettingsSection) -> Void
        /// Whoever uses the Mac is reported to `noteInput` from now on, or no more. False when not everything can be watched.
        var watchInput: @MainActor (Bool) -> Bool
        /// Seconds since somebody last used it by what macOS itself counts. It also knows what `noteInput` never hears of, like a password.
        var sinceInput: @MainActor () -> TimeInterval
        var presence: @MainActor () -> LiveSystemPresence
        var observeAway: @MainActor (@escaping @MainActor (StandbyPauseReason, Bool) -> Void) -> AwayObserver
        /// Returns what lets the screen go again, or nil when macOS refused.
        var keepScreenOn: @MainActor () -> (@MainActor () -> Void)?
        /// Nanoseconds that also pass while the Mac sleeps and that a changed date doesn't move.
        var now: @MainActor () -> UInt64
        /// Only for showing when it ends.
        var date: @MainActor () -> Date
        var sleep: @MainActor (Duration) async -> Void
    }

    private struct Session {
        let deadline: UInt64?
        let letScreenGo: @MainActor () -> Void
    }

    /// A task waits this long after somebody used the Mac.
    static let quiet = 2 * NSEC_PER_SEC
    /// macOS puts the Mac to sleep half a minute after saying so at the latest. After this long it either slept or never will, and what
    /// it says of the screen counts again.
    static let fallingAsleep = 60 * NSEC_PER_SEC
    /// How often it looks for what nobody reports: the consent of macOS and apps gone from the disk.
    static let interval = 5 * NSEC_PER_SEC

    @Published private(set) var status: Status?
    @Published private(set) var missing: [Condition] = []
    @Published private(set) var problem: Problem?
    /// Once for every access, right after its end: the screen is let go and `isAccessOn` is false by then.
    let ended = PassthroughSubject<End, Never>()
    /// Somebody uses the Mac or it isn't open any more, while the access may well go on.
    let interrupted = PassthroughSubject<AgentTaskReason, Never>()

    var tasks: MCPTaskRegistry?
    let isAvailable: Bool
    let taskApps: TaskApps
    let host: Host
    private let settings: AppSettings
    let reader: AllowedAppsReader
    private let connections: @MainActor () -> [MCPConnection]

    private var session: Session?
    private var watcher: Task<Void, Never>?
    private var lastInput: UInt64 = 0
    /// When macOS said that the Mac goes to sleep, until it says that it is back. It calls the screen unlocked to the very end. Counts
    /// only for `fallingAsleep`: the news of waking may get lost.
    private var sleepAnnounced: UInt64?
    private var away: AwayObserver?
    /// As they came with the news of a change, which is before the owners say so themselves, or from the last look at the disk.
    @Published private(set) var apps: [AllowedApps.App] = []
    /// Of the news only.
    private(set) var appsRevision = 0
    private var asksEveryChange = false
    private var subscriptions: Set<AnyCancellable> = []

    /// - Parameter connections: with the consents as they are now.
    init(settings: AppSettings, taskApps: TaskApps, reader: AllowedAppsReader? = nil, connections: @escaping @MainActor () -> [MCPConnection], host: Host, isAvailable: Bool = RemoteAccess.isReleased) {
        self.settings = settings
        self.taskApps = taskApps
        self.reader = reader ?? AllowedAppsReader(taskApps.list)
        self.connections = connections
        self.host = host
        self.isAvailable = isAvailable
        // Where it can't be turned on, nothing is watched either.
        guard isAvailable else { return }
        taskApps.$apps.sink { [weak self] apps in
            self?.appsRevision += 1
            self?.apps = apps
            self?.conditionsChanged()
        }.store(in: &subscriptions)
        settings.$confirmEveryChange.sink { [weak self] asks in
            self?.asksEveryChange = asks
            self?.conditionsChanged()
        }.store(in: &subscriptions)
        away = host.observeAway { [weak self] reason, isAway in self?.awayChanged(reason, isAway) }
    }

    // MARK: Conditions

    /// There is a connection with T3 Code that could have the consent.
    var isConnected: Bool { connections().contains { $0.isApproved && $0.admits(.tasks) } }

    private func isMet(_ condition: Condition) -> Bool {
        switch condition {
        case .consent: connections().contains { $0.isApproved && $0.admits(.tasks) && $0.grants.contains(.tasks) }
        case .app: apps.contains { $0.state == .ready }
        case .model: host.modelObstacle() == nil
        case .control: host.mayControl()
        case .asking: !asksEveryChange
        }
    }

    /// Something it depends on may be different.
    func conditionsChanged() {
        guard isAvailable else { return }
        endIfOver()
        refresh()
    }

    /// The window comes up or gets the keyboard back, for example after a visit in System Settings.
    func appear() {
        problem = nil
        conditionsChanged()
    }

    private func refresh() {
        let missing = Condition.allCases.filter { !isMet($0) }
        if missing != self.missing { self.missing = missing }
    }

    /// Fewer questions, also for the user's own tasks. It takes a deliberate press, as a consent does.
    func stopAsking(input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard TaskApps.admits(input, now: now, voiceOver: voiceOver) else { return }
        settings.confirmEveryChange = false
    }

    // MARK: On

    /// - Parameter now: the time of `input`, not of the access.
    func turnOn(_ length: Length, input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard isAvailable, session == nil, TaskApps.admits(input, now: now, voiceOver: voiceOver) else { return }
        problem = nil
        taskApps.refresh()
        refresh()
        guard missing.isEmpty else { return }
        // Also a press from before the Mac fell asleep.
        guard isMacOpen else { return problem = .macNotOpen }
        guard let letScreenGo = host.keepScreenOn() else { return problem = .screenNotKept }
        guard host.watchInput(true) else {
            _ = host.watchInput(false)
            letScreenGo()
            return problem = .inputNotWatched
        }
        let start = host.now()
        session = Session(deadline: length.nanoseconds.map { start + $0 }, letScreenGo: letScreenGo)
        // Somebody has just pressed the button.
        lastInput = start
        showTime()
        watch()
        // Asking may take a moment. What was lost meanwhile ends it right away.
        endIfOver()
    }

    var endDate: Date? {
        guard let deadline = session?.deadline else { return nil }
        let now = host.now()
        return host.date().addingTimeInterval(TimeInterval(deadline > now ? deadline - now : 0) / TimeInterval(NSEC_PER_SEC))
    }

    /// If it was turned on now.
    func endDate(of length: Length) -> Date? {
        length.nanoseconds.map { host.date().addingTimeInterval(TimeInterval($0 / NSEC_PER_SEC)) }
    }

    private func showTime() {
        guard let session else { return }
        let now = host.now()
        let left = session.deadline.map { deadline in
            deadline > now ? Int((deadline - now + 60 * NSEC_PER_SEC - 1) / (60 * NSEC_PER_SEC)) : 1
        }
        if status != Status(minutesLeft: left) { status = Status(minutesLeft: left) }
    }

    private func watch() {
        watcher = Task { [weak self, sleep = host.sleep] in
            while !Task.isCancelled, let wait = self?.untilNextLook {
                await sleep(.nanoseconds(Int64(wait)))
                guard !Task.isCancelled else { return }
                self?.checkTime()
                self?.lookAtApps()
            }
        }
    }

    private var untilNextLook: UInt64? {
        guard let session else { return nil }
        guard let deadline = session.deadline else { return Self.interval }
        let now = host.now()
        return deadline > now ? min(deadline - now, Self.interval) : 0
    }

    /// One look at everything that can end it.
    func check() async {
        checkTime()
        await look()
    }

    private func checkTime() {
        endIfOver()
        showTime()
    }

    /// The apps are on the disk, which may be slow or silent. Nothing else waits for it, and its silence ends nothing.
    private func look() async {
        guard session != nil else { return }
        let revision = appsRevision, found = await reader.read { $0.apps }
        // The user changed something meanwhile, and that is newer.
        guard let found, revision == appsRevision, found != apps else { return }
        apps = found
        conditionsChanged()
    }

    // MARK: Off

    /// Works at once and needs no question.
    func turnOff() { end(.turnedOff) }

    private func endIfOver() {
        guard let session else { return }
        if let deadline = session.deadline, host.now() >= deadline { return end(.time) }
        // A model that isn't ready only refuses tasks: it may be back in a moment.
        if let lost = Condition.allCases.first(where: { $0 != .model && !isMet($0) }) { end(.lost(lost)) }
    }

    /// The only end. The first reason counts, and the consents and the list stay as they are.
    func end(_ reason: End) {
        guard let session else { return }
        self.session = nil
        watcher?.cancel()
        watcher = nil
        session.letScreenGo()
        _ = host.watchInput(false)
        status = nil
        refresh()
        ended.send(reason)
    }

    // MARK: For a task

    func lookAtApps() { Task { await look() } }

    var isAccessOn: Bool {
        endIfOver()
        return session != nil
    }

    var obstacle: MCPTaskObstacle? {
        guard isMacOpen else { return .macLocked }
        if let model = host.modelObstacle() { return model }
        return host.isBusy() || isInUse ? .busy : nil
    }

    private var isInUse: Bool {
        host.now() < lastInput + Self.quiet || host.sinceInput() < TimeInterval(Self.quiet) / TimeInterval(NSEC_PER_SEC)
    }

    /// Asked again and again while a task runs, for what nobody reports: a password being typed, an open menu, a Mac that doesn't say
    /// how it is, the consent of macOS. All of it was right when the task started, so whatever isn't is new.
    func checkDuringTask() {
        guard isAccessOn else { return }
        if !isMacOpen { interrupted.send(.macLocked) } else if isInUse { interrupted.send(.userActive) }
    }

    /// Unlocked, with its screens on and this user in front, and macOS says so.
    private var isMacOpen: Bool {
        if let sleepAnnounced, host.now() < sleepAnnounced + Self.fallingAsleep { return false }
        return host.presence().blockers.isEmpty
    }

    /// Somebody used the Mac. Not Hyperglide itself.
    func noteInput() {
        lastInput = host.now()
        interrupted.send(.userActive)
    }

    /// The screens and the session may still say that they are back while the Mac is falling asleep.
    private func awayChanged(_ reason: StandbyPauseReason, _ isAway: Bool) {
        if reason == .systemAsleep { sleepAnnounced = isAway ? host.now() : nil }
        if isAway { interrupted.send(.macLocked) }
        // The time ran on.
        if !isAway { conditionsChanged() }
    }
}

/// What keeps Hyperglide busy when an agent asks for a task (contract, section 2).
@MainActor
struct TaskStartBusy {
    /// A task, a command, a question, words and the work on a skill.
    let gate: SkillAgentStartGate
    /// A card with a code, or whether to share a folder: both wait for the user.
    weak var connections: MCPConnections?
    /// To the end of its analysis: a task would throw it away.
    var isClipUnderWay: @MainActor () -> Bool
    var isReadingAloud: @MainActor () -> Bool
    var isTryingMicrophone: @MainActor () -> Bool

    var isBusy: Bool {
        guard let connections else { return true }
        return connections.card != nil || connections.folderQuestion != nil
            || gate.isBusyForTask || isClipUnderWay() || isReadingAloud() || isTryingMicrophone()
    }
}

enum TaskModel {
    /// - Parameter configured: the model the user chose. A successor that stands in for it doesn't count.
    /// - Parameter mayStart: what the app's own gate says about the active model.
    @MainActor
    static func obstacle(agent: AgentController, configured: String, mayStart: Bool) -> MCPTaskObstacle? {
        if LimitedProvider(modelID: configured).flatMap(agent.activePlanLimit) != nil || agent.isSubstitutedOrHandingOver { return .planLimit }
        return mayStart ? nil : .modelNotReady
    }
}
