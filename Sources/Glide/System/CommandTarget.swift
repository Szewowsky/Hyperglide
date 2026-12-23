import AppKit
import ApplicationServices

/// Where the user worked when they gave a command: the app in front, its window, the focused element and the selection.
/// Identity only, never the text of another app. It belongs to one command, not to the bar.
///
/// `@unchecked` for `element`: the handle is made by the one task that reads it, which also sets its timeout, and is
/// passed on only when that task has finished. Whoever holds the target uses it from one thread at a time.
struct CommandTarget: Equatable, @unchecked Sendable {
    var pid: pid_t
    var bundleID: String?
    /// The front window from the window server. Nil when it couldn't be read, as everything below.
    var windowNumber: Int?
    var element: AXUIElement?
    /// The selection in `element`, in UTF-16 units; empty at a caret.
    var selection: NSRange?
    /// Only for T3 Code: its window, document and message field, as far as T3 told them then.
    var t3: T3ShelfRecipient?
    /// The answers are proven to describe the moment of the command. Nothing sets it yet: they come after that moment, and
    /// the user may have moved on meanwhile. Whoever wants to write into the place has to confirm it first.
    var isCertain = false

    /// T3 Code was in front: a paste goes only into its empty message field.
    @MainActor var isT3: Bool { t3 != nil || bundleID == T3VoiceAction.bundleID }

    /// Whether `recipient` is the process, window and document of T3 Code of this place. Nil when either side doesn't
    /// know one of them: then nothing may be written.
    func isSameT3(as recipient: T3ShelfRecipient) -> Bool? {
        guard pid == recipient.pid else { return false }
        guard let windowNumber, let window = recipient.windowNumber,
              let document = t3?.documentID, !document.isEmpty,
              let current = recipient.documentID, !current.isEmpty else { return nil }
        return windowNumber == window && document == current
    }

    static func == (lhs: CommandTarget, rhs: CommandTarget) -> Bool {
        let sameElement: Bool
        switch (lhs.element, rhs.element) {
        case (nil, nil): sameElement = true
        case (let left?, let right?): sameElement = CFEqual(left, right)
        default: sameElement = false
        }
        return sameElement && lhs.pid == rhs.pid && lhs.bundleID == rhs.bundleID
            && lhs.windowNumber == rhs.windowNumber && lhs.selection == rhs.selection && lhs.t3 == rhs.t3
            && lhs.isCertain == rhs.isCertain
    }
}

/// One reading of the target, finished off the main thread. It starts close to the command, not at the same moment: in the
/// task of the hold timer, at the first recognized words of a conversation, or just before the bar takes the keyboard.
/// The app in front is noted then; what that app answers comes later still. Whoever took the command holds the reading,
/// so a late answer reaches that command and no other. Nobody is kept waiting: a command starts at once, and the step that
/// needs the target awaits `value`. The bar and a command may hold the same reading: when the last of them lets go, it
/// stops asking.
final class CommandTargetReading: Equatable, Sendable {
    private let task: Task<CommandTarget?, Never>

    init(_ read: @escaping @Sendable () async -> CommandTarget?) {
        task = Task.detached(priority: .userInitiated, operation: read)
    }

    deinit { task.cancel() }

    var value: CommandTarget? { get async { await task.value } }

    /// `value`, or nil when it isn't there within `limit`. Throws when the waiting command was stopped.
    func value(within limit: Duration) async throws -> CommandTarget? {
        let (answers, answer) = AsyncStream.makeStream(of: CommandTarget?.self)
        // Neither holds the reading itself: it still stops asking when its last holder lets go.
        let reading = Task { [task] in
            answer.yield(await task.value)
            answer.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            answer.finish()
        }
        defer {
            reading.cancel()
            timer.cancel()
        }
        var found: CommandTarget?
        for await target in answers {
            found = target
            break
        }
        try Task.checkCancellation()
        return found
    }

    static func == (lhs: CommandTargetReading, rhs: CommandTargetReading) -> Bool { lhs === rhs }
}

/// Hands out the readings, and keeps one only while a command may still need it: the bar's while it has the keyboard,
/// the hold's until it listens. An older reading is never used instead of a newer one that found nothing.
@MainActor
final class CommandTargetTracker {
    private let barHasKeyboard: @MainActor () -> Bool
    private let read: @MainActor () -> CommandTargetReading?
    /// Started just before the bar took the keyboard, or by the tap that opened it.
    private var bar: CommandTargetReading?
    /// Started by the hold timer's task after the main shortcut was pressed, for that press alone.
    private var hold: (session: UInt64, reading: CommandTargetReading?)?
    /// The press turned out to be a tap that is about to open the bar.
    private var tap: CommandTargetReading?

    init(barHasKeyboard: @escaping @MainActor () -> Bool,
         read: @escaping @MainActor () -> CommandTargetReading? = { CommandTargetReader.read() }) {
        self.barHasKeyboard = barHasKeyboard
        self.read = read
    }

    /// The bar is about to take the keyboard: afterwards the app in front may no longer say where the user was. A tap of
    /// the shortcut already started its reading while the key was down. Waits for nothing, so the answers may still come
    /// after the bar has the keyboard.
    func barWillTakeKeyboard() {
        bar = tap ?? read()
        tap = nil
    }
    /// The keyboard went back, or never came.
    func barLostKeyboard() {
        bar = nil
    }

    /// The target of a command given now. While the bar has the keyboard it is the one read before that.
    func target() -> CommandTargetReading? { barHasKeyboard() ? bar : read() }

    func holdBegan(session: UInt64) { hold = (session, target()) }
    /// The hold `session` listens: its utterance takes the reading over. Nothing for any other session.
    func takeHold(session: UInt64) -> CommandTargetReading? {
        guard let hold, hold.session == session else { return nil }
        self.hold = nil
        return hold.reading
    }
    /// A tap (`opensBar`, followed by `tapEnded`), a cancelled hold or one that failed to listen.
    func holdEnded(opensBar: Bool = false) {
        tap = opensBar ? hold?.reading : nil
        hold = nil
    }
    func tapEnded() { tap = nil }
}

/// The questions a reading asks. Tests answer them; `live` asks macOS. All but `frontmostApp` run off the main thread.
struct CommandTargetProbe: Sendable {
    var focusedElement: @Sendable (pid_t) -> AXUIElement? = { CommandTargetReader.focusedElement(pid: $0) }
    var windowNumber: @Sendable (pid_t) -> Int? = { CommandTargetReader.frontWindowNumber(pid: $0) }
    var selection: @Sendable (AXUIElement) -> NSRange? = { CommandTargetReader.selection(in: $0) }
    /// Asks many questions, so it checks before each whether it may.
    var t3: @Sendable (pid_t, AXUIElement?, _ mayAsk: @escaping () -> Bool) -> T3ShelfRecipient = {
        T3VoiceAction.identifyRecipient(pid: $0, field: $1, mayAsk: $2)
    }
    var frontmostApp: @Sendable () async -> pid_t? = {
        await MainActor.run { FrontApp.pid() }
    }
    /// Seconds on a clock that only goes forward.
    var now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    static let live = CommandTargetProbe()
}

/// Reads the target from macOS. It activates nothing, switches nothing on in the other app and reads no text there,
/// except whether T3 Code's message field is empty.
enum CommandTargetReader {
    struct App: Sendable {
        var pid: pid_t
        var bundleID: String?
        var isT3 = false
    }

    /// Per question.
    private static let queryTimeout: Float = 0.3
    /// For all questions together: after it no further one is asked, and what is known by then has to do.
    static let totalTimeout: TimeInterval = 1

    /// Notes the app in front and reads the rest in the background: the caller waits for no other process. Nil when Glide
    /// itself, or nothing, is in front. When the process of the app in front isn't known, the reading finds nothing.
    @MainActor
    static func read(front: FrontAppProbe = FrontAppProbe(), probe: CommandTargetProbe = .live) -> CommandTargetReading? {
        guard front.frontmost() != nil else { return nil }
        guard let app = FrontApp.current(front) else { return CommandTargetReading { nil } }
        guard !app.isTerminated, app.pid != front.ownPID else { return nil }
        return read(App(pid: app.pid, bundleID: app.bundleID, isT3: app.bundleID == T3VoiceAction.bundleID), probe: probe)
    }

    @MainActor
    static func read(_ app: App, probe: CommandTargetProbe) -> CommandTargetReading {
        CommandTargetReading { await complete(app, probe: probe) }
    }

    /// What the app says now, the focused element first: the bar may be about to take the keyboard. Nil when nobody waits
    /// for it any more.
    static func complete(_ app: App, probe: CommandTargetProbe) async -> CommandTarget? {
        let end = probe.now() + totalTimeout
        let mayAsk = { !Task.isCancelled && probe.now() < end }
        var target = CommandTarget(pid: app.pid, bundleID: app.bundleID)
        if mayAsk() { target.element = probe.focusedElement(app.pid) }
        if mayAsk() { target.windowNumber = probe.windowNumber(app.pid) }
        if mayAsk(), let element = target.element { target.selection = probe.selection(element) }
        if app.isT3, mayAsk() {
            target.t3 = probe.t3(app.pid, target.element, mayAsk)
            target.t3?.windowNumber = target.windowNumber
        }
        guard !Task.isCancelled else { return nil }
        if target.t3 != nil {
            var isFrontmost = false // Unknown counts as no.
            if mayAsk() { isFrontmost = await probe.frontmostApp() == app.pid }
            target.t3?.isFrontmost = isFrontmost
        }
        return target
    }

    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func selection(in element: AXUIElement) -> NSRange? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    /// The front window of `pid` from the window server: readable while the app doesn't have the keyboard and before its
    /// accessibility tree exists. Reads the number only, which needs no screen recording permission.
    static func frontWindowNumber(pid: pid_t) -> Int? { frontWindow(ownedBy: pid)?.number }

    /// The front ordinary window on screen, of `pid` or of any app.
    static func frontWindow(ownedBy pid: pid_t? = nil) -> (owner: pid_t, number: Int)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let front = windows.first { window in
            (pid == nil || (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid)
                && (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
        }
        guard let owner = (front?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let number = (front?[kCGWindowNumber as String] as? NSNumber)?.intValue else { return nil }
        return (owner, number)
    }
}
