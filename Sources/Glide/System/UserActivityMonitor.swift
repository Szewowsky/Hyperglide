import AppKit

/// Notices when the user grabs the mouse or keyboard while the agent is working, and when
/// they press Escape twice to stop it.
///
/// Uses an `NSEvent` global monitor (input aimed at other apps) plus a local `.keyDown`
/// monitor (Glide's own windows, used only for Escape counting). Events Glide posts
/// itself are recognized by `SyntheticInput.eventTag` (or, as a backup, by carrying
/// Glide's process id as their source) and never count as user input. There is
/// deliberately no timing heuristic: the agent posts events every few milliseconds while it
/// works, so any "arrived just after a post" window would swallow the user's real Escape
/// presses and takeover input exactly when they matter.
///
/// - Important: Global *key* monitoring needs Accessibility permission. Without it the
///   global monitor still reports mouse events but key presses silently never arrive, so
///   neither keyboard takeover nor double Escape in other apps can be detected.
@MainActor
final class UserActivityMonitor: UserActivityMonitoring {

    var agentActive = false {
        didSet {
            guard agentActive != oldValue else { return }
            resetTakeover()
            watchPointer()
        }
    }

    var onUserTakeover: (() -> Void)?
    var onUserIdle: (() -> Void)?
    var onEscape: (() -> Void)?
    var onDoubleEscape: (() -> Void)?

    /// Somebody uses the Mac, in any window, also one of Hyperglide's. Only while `watchesRealInput`, and apart from the takeover
    /// above, which depends on the user's setting and leaves Hyperglide's windows out.
    var onRealInput: (() -> Void)?
    /// During remote access.
    var watchesRealInput = false {
        didSet {
            guard watchesRealInput != oldValue else { return }
            watchRealInput()
        }
    }

    private enum Tuning {
        /// Accumulated real pointer travel (points) that counts as taking over.
        static let movementThreshold: CGFloat = 6
        /// Pointer travel older than this is forgotten, so slow drift never adds up to a takeover.
        static let movementMemory: TimeInterval = 0.5
        /// Quiet time after a takeover before `onUserIdle`.
        static let idleDelay: TimeInterval = 1.2
        static let doubleEscapeWindow: TimeInterval = 1.0
        static let escapeKeyCode: UInt16 = 53
    }

    /// Source process id the window server stamps on events Glide posts (hardware events carry 0).
    private static let ownProcessID = Int64(getpid())

    private static let pointerEvents: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .scrollWheel,
    ]

    /// Whatever a person does with the mouse or the keyboard. A modifier is a key too.
    private static let realInput = pointerEvents.union([.otherMouseDragged, .keyDown, .flagsChanged, .systemDefined])

    // nonisolated(unsafe) only so `deinit` can remove the monitors; all other access is on the main actor.
    nonisolated(unsafe) private var keyMonitor: Any?
    /// Only while the agent works: otherwise every move of the mouse anywhere would wake Hyperglide for nothing.
    nonisolated(unsafe) private var pointerMonitor: Any?
    nonisolated(unsafe) private var localMonitor: Any?
    /// Only while `watchesRealInput`: of other apps and of Hyperglide's own windows.
    nonisolated(unsafe) private var realInputMonitors: [Any] = []
    /// Its own count, so that watching never changes when a takeover begins.
    private var travel: CGFloat = 0
    private var lastTravelTimestamp: TimeInterval = 0

    private var isTakenOver = false
    private var movement: CGFloat = 0
    private var lastMovementTimestamp: TimeInterval = 0
    private var lastRealInputUptime: TimeInterval = 0
    private var idleTask: Task<Void, Never>?
    private var lastEscapeTimestamp: TimeInterval?

    private let now: () -> TimeInterval
    private let sleep: @MainActor (TimeInterval) async -> Void

    /// Tests bring their own clock; the app uses the system's.
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.now = now
        self.sleep = sleep
    }

    deinit {
        if let keyMonitor { removeMonitor(keyMonitor) }
        if let pointerMonitor { removeMonitor(pointerMonitor) }
        if let localMonitor { removeMonitor(localMonitor) }
        realInputMonitors.forEach(removeMonitor)
    }

    func start() {
        if keyMonitor == nil {
            keyMonitor = addGlobalMonitor(.keyDown) { [weak self] event in
                self?.handle(event, insideGlide: false)
            }
        }
        watchPointer()
        if localMonitor == nil {
            localMonitor = addLocalMonitor(.keyDown) { [weak self] event in
                self?.handle(event, insideGlide: true)
                return event
            }
        }
    }

    func stop() {
        if let keyMonitor { removeMonitor(keyMonitor) }
        if let localMonitor { removeMonitor(localMonitor) }
        keyMonitor = nil
        localMonitor = nil
        watchPointer()
        watchesRealInput = false
        resetTakeover()
        lastEscapeTimestamp = nil
    }

    /// `keyMonitor` is there from `start` to `stop`.
    private func watchPointer() {
        if keyMonitor != nil, agentActive {
            guard pointerMonitor == nil else { return }
            pointerMonitor = addGlobalMonitor(Self.pointerEvents) { [weak self] event in
                self?.handle(event, insideGlide: false)
            }
        } else if let monitor = pointerMonitor {
            removeMonitor(monitor)
            pointerMonitor = nil
        }
    }

    private func watchRealInput() {
        realInputMonitors.forEach(removeMonitor)
        realInputMonitors = []
        counts = SystemInput.Counts()
        travel = 0
        guard watchesRealInput else { return }
        let others = addGlobalMonitor(Self.realInput) { [weak self] event in self?.noteRealInput(event) }
        let own = addLocalMonitor(Self.realInput) { [weak self] event in
            self?.noteRealInput(event)
            return event
        }
        realInputMonitors = [others, own].compactMap { $0 }
    }

    private var counts = SystemInput.Counts()

    /// During menu, list or window tracking AppKit takes the events for itself.
    var secondsSinceInput: TimeInterval { RunLoop.main.currentMode == .eventTracking ? 0 : systemInput?() ?? counts.secondsSinceLast() }

    var isWatchingPointerForTesting: Bool { pointerMonitor != nil }
    /// macOS put in both.
    var isWatchingRealInput: Bool { realInputMonitors.count == 2 }

    // Seams for tests.
    var systemInput: (@MainActor () -> TimeInterval)?
    nonisolated(unsafe) var removeMonitor: (Any) -> Void = { NSEvent.removeMonitor($0) }
    var addGlobalMonitor: (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any? = { NSEvent.addGlobalMonitorForEvents(matching: $0, handler: $1) }
    var addLocalMonitor: (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any? = { NSEvent.addLocalMonitorForEvents(matching: $0, handler: $1) }

    // MARK: - Event handling

    /// Not private only so tests can hand in made-up events without posting any.
    func handle(_ event: NSEvent, insideGlide: Bool) {
        guard !isSynthetic(event) else { return }

        if event.type == .keyDown, event.keyCode == Tuning.escapeKeyCode, !event.isARepeat {
            onEscape?()
            registerEscape(at: event.timestamp)
        }
        // Typing into Glide's own panel (e.g. a steering instruction) is never a takeover.
        guard !insideGlide, agentActive else { return }
        registerRealInput(event)
    }

    /// Not private only for tests, as `handle`.
    func noteRealInput(_ event: NSEvent) {
        guard watchesRealInput, !isSynthetic(event) else { return }
        switch event.type {
        case .systemDefined:
            // NX_SUBTYPE_AUX_CONTROL_BUTTONS. Only the down transition, irrespective of which media key it was.
            guard event.subtype.rawValue == 8, event.data1 & 0xFF00 == 0x0A00 else { return }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if event.timestamp - lastTravelTimestamp > Tuning.movementMemory { travel = 0 }
            lastTravelTimestamp = event.timestamp
            travel += hypot(event.deltaX, event.deltaY)
            guard travel > Tuning.movementThreshold else { return }
            travel = 0
        default: break
        }
        onRealInput?()
    }

    private func registerEscape(at timestamp: TimeInterval) {
        if let last = lastEscapeTimestamp, timestamp - last <= Tuning.doubleEscapeWindow {
            lastEscapeTimestamp = nil
            onDoubleEscape?()
        } else {
            lastEscapeTimestamp = timestamp
        }
    }

    private func registerRealInput(_ event: NSEvent) {
        let now = now()

        if isTakenOver {
            // Any real input keeps the takeover alive; the idle task watches this timestamp.
            lastRealInputUptime = now
            return
        }

        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            if event.timestamp - lastMovementTimestamp > Tuning.movementMemory { movement = 0 }
            lastMovementTimestamp = event.timestamp
            movement += hypot(event.deltaX, event.deltaY)
            guard movement > Tuning.movementThreshold else { return }
        default:
            break // Clicks, scrolls and key presses count immediately.
        }

        isTakenOver = true
        movement = 0
        lastRealInputUptime = now
        scheduleIdleCheck()
        onUserTakeover?()
    }

    /// One task per takeover: it sleeps until `idleDelay` after the latest real input and
    /// re-arms itself while input keeps arriving, instead of restarting a timer per event.
    private func scheduleIdleCheck() {
        guard idleTask == nil else { return }
        idleTask = Task { [weak self, sleep] in
            while !Task.isCancelled {
                guard let remaining = self?.idleTimeRemaining else { return }
                if remaining <= 0 {
                    self?.endTakeover()
                    return
                }
                await sleep(remaining)
            }
        }
    }

    private var idleTimeRemaining: TimeInterval {
        lastRealInputUptime + Tuning.idleDelay - now()
    }

    private func endTakeover() {
        idleTask = nil
        guard isTakenOver else { return }
        isTakenOver = false
        movement = 0
        onUserIdle?()
    }

    private func resetTakeover() {
        idleTask?.cancel()
        idleTask = nil
        isTakenOver = false
        movement = 0
    }

    /// True only for events Glide itself posted. Identification is by the event's own
    /// fields, never by timing, so real input that arrives mid-batch is always seen.
    private func isSynthetic(_ event: NSEvent) -> Bool {
        guard let cgEvent = event.cgEvent else { return false }
        return cgEvent.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
            || cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == Self.ownProcessID
    }
}
