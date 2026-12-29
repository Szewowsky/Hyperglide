import AppKit
import Combine
import GlideCore

/// Pictures of the task's app for its card: about one a second, only while the card asks, and only the newest is kept.
///
/// What a picture may show is decided where the model's are: `PerceptionEngine.taskPicture`, the same before and after every read.
/// Reads go on beside the task. Nothing waits for them, neither an answer to the card nor a stop.
@MainActor
final class TaskFrames {
    struct Screen {
        var id: CGDirectDisplayID
        /// In Quartz points.
        var frame: CGRect
        var pixelsPerPoint: CGFloat

        @MainActor static func all() -> [Screen] {
            NSScreen.screens.compactMap { screen in
                ScreenGeometry.displayID(of: screen).map {
                    Screen(id: $0, frame: ScreenGeometry.quartzFrame(of: screen), pixelsPerPoint: screen.backingScaleFactor)
                }
            }
        }
    }

    struct Shot: Equatable {
        var displayID: CGDirectDisplayID
        var canvas: Canvas
        /// In pixels of `canvas`.
        var crop: CGRect
    }

    private struct Frame {
        let jpeg: Data
        let picture: TaskPicture
        /// Before the read began, so that it is never taken for younger than it is.
        let at: UInt64
    }

    static let longEdge = 960
    private static let interval = NSEC_PER_SEC
    /// The card asked within this time, and shows no picture older than it.
    private static let patience = 5 * NSEC_PER_SEC

    private weak var engine: PerceptionEngine?
    private let windows: @MainActor () -> [ScreenWindow]
    private let screens: @MainActor () -> [Screen]
    private let now: @MainActor () -> UInt64
    private let sleep: @MainActor (Duration) async -> Void
    private lazy var encoder = TaskFrameEncoder()
    private var subscriptions: Set<AnyCancellable> = []

    private var task: UUID?
    private var askedAt: UInt64 = 0
    /// Also across `drop`: however often the view is lost and found, there is one read a second.
    private var nextRead: UInt64 = 0
    private var frame: Frame?
    private var reading: Task<Void, Never>?
    /// Of the rules `reading` works under.
    private var version: UInt64?

    init(_ engine: PerceptionEngine, settings: AppSettings, windows: @escaping @MainActor () -> [ScreenWindow] = { ScreenWindow.all() },
         screens: @escaping @MainActor () -> [Screen] = { Screen.all() }, now: @escaping @MainActor () -> UInt64 = { MCPClock.now() },
         sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.engine = engine
        self.windows = windows
        self.screens = screens
        self.now = now
        self.sleep = sleep
        // At once, not only with the next question. The new value comes along, before the settings have it.
        settings.$screenshotPolicy.sink { [weak self] in if $0 == .never { self?.drop() } }.store(in: &subscriptions)
        engine.capture.rules?.changes.sink { [weak self] in self?.dropIfOutdated() }.store(in: &subscriptions)
    }

    /// The card's question, for the running task: this alone keeps the pictures coming.
    func answer(_ id: UUID) -> MCPTaskPicture {
        // Asked first: that can end the task or its view, and then calls `drop`.
        let picture = engine?.taskPicture ?? .off
        if id != task {
            drop()
            task = id
        }
        switch picture {
        case .protectedApp: drop(); return .none(.protectedApp)
        case .notInFront: drop(); return .none(.notInFront)
        case .off: drop(); return .none(.off)
        case .visible: break
        }
        let time = now()
        askedAt = time
        if let frame, frame.picture != picture || time - frame.at >= Self.patience { self.frame = nil }
        if reading == nil { read() }
        return frame.map { .frame($0.jpeg, age: Int64((time - $0.at) / NSEC_PER_MSEC)) } ?? .waiting
    }

    /// Whatever was seen or is still being read doesn't count any more.
    func drop() {
        reading?.cancel()
        reading = nil
        frame = nil
    }

    /// Not when an app merely started or quit: that is reported too.
    private func dropIfOutdated() {
        if version != engine?.capture.rules?.taskVersion { drop() }
    }

    private var cardIsWatching: Bool { now() - askedAt < Self.patience }

    private func read() {
        reading = Task { [weak self] in
            while !Task.isCancelled, let self, cardIsWatching {
                let time = now()
                guard time >= nextRead else {
                    await sleep(.nanoseconds(Int64(nextRead - time)))
                    continue
                }
                nextRead = time + Self.interval
                await take()
            }
            // Nobody asks any more. Another read may have begun after a cancelled one.
            if !Task.isCancelled { self?.drop() }
        }
    }

    private func take() async {
        guard let engine else { return }
        let picture = engine.taskPicture
        guard !Task.isCancelled else { return }
        guard case let .visible(pid, _, newVersion) = picture else { return frame = nil }
        version = newVersion
        guard let shot = Self.shot(of: pid, windows: windows(), screens: screens()) else { return }
        let time = now()
        let jpeg = await engine.capture.jpeg(displayID: shot.displayID, canvas: shot.canvas, crop: shot.crop, notBefore: 0,
                                             startStreamIfNeeded: false, perfSlot: .local, taskPicture: picture, encoder: encoder,
                                             isStillAllowed: { engine.taskPicture == picture && cardIsWatching })
        // `drop` cancels this, also when the same view is allowed again by now.
        guard !Task.isCancelled else { return }
        let isSame = engine.taskPicture == picture
        guard !Task.isCancelled else { return }
        guard isSame else { return frame = nil }
        // Without one the last picture stays, and gets older.
        if let jpeg { frame = Frame(jpeg: jpeg, picture: picture, at: time) }
    }

    /// The part of the display with the app's active window that all its windows there cover. nil: it has none on a display.
    ///
    /// The scale follows from that part: cut out of the display's picture, it is as large as the card may have it, and never larger
    /// than on the screen. So the small text of one window stays readable, and nothing is scaled twice.
    static func shot(of pid: pid_t, windows: [ScreenWindow], screens: [Screen]) -> Shot? {
        let beside = [CGWindowLevelForKey(.mainMenuWindow), CGWindowLevelForKey(.statusWindow)].map(Int.init)
        let own = windows.filter { $0.pid == pid && $0.alpha > 0 && $0.layer >= 0 && !beside.contains($0.layer) }
        // From front to back. Palettes float above the window one works in.
        let working = [CGWindowLevelForKey(.normalWindow), CGWindowLevelForKey(.modalPanelWindow)].map(Int.init)
        func area(_ frame: CGRect, on screen: Screen) -> CGFloat {
            let part = frame.intersection(screen.frame)
            return part.isNull ? 0 : part.width * part.height
        }
        let shown = own.filter { window in screens.contains { area(window.frame, on: $0) >= 1 } }
        guard let active = shown.first(where: { working.contains($0.layer) }) ?? shown.first,
              let screen = screens.max(by: { area(active.frame, on: $0) < area(active.frame, on: $1) }) else { return nil }
        let parts = shown.map { $0.frame.intersection(screen.frame) }.filter { !$0.isNull && $0.width >= 1 && $0.height >= 1 }
        guard let first = parts.first else { return nil }
        let part = parts.dropFirst().reduce(first) { $0.union($1) }
        // Whole pixels: less than two more in all. The width is rounded down, because it alone makes the scale of the canvas, and the
        // height follows it.
        let scale = min(screen.pixelsPerPoint, CGFloat(longEdge - 2) / max(part.width, part.height))
        let width = max(1, (screen.frame.width * scale).rounded(.down)), height = max(1, (screen.frame.height * width / screen.frame.width).rounded())
        let canvas = Canvas(displayFrame: screen.frame, size: CGSize(width: width, height: height))
        return WindowCrop.pixelRect(of: part, in: canvas).map { Shot(displayID: screen.id, canvas: canvas, crop: $0) }
    }
}

/// Of weaker quality until it fits. A picture that never does is none.
final class TaskFrameEncoder: PerceptionJPEGEncoder, @unchecked Sendable {
    static let limit = 120_000
    private static let qualities: [CGFloat] = [0.6, 0.45, 0.3, 0.2]

    override func jpeg(from image: CGImage) -> Data? {
        for quality in Self.qualities {
            guard let data = jpeg(from: image, quality: quality) else { return nil }
            if data.count <= Self.limit { return data }
        }
        return nil
    }
}
