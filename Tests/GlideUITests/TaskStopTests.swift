import AppKit
import Combine
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// Every source of a stop against everything a task can be in the middle of: from the signal to the last event, with the app's own
/// loop, executor, input and server. The system is made up: events are caught before they go out, and nothing real is watched.
@MainActor
final class TaskStopTests: XCTestCase {
    // MARK: What a task is in the middle of

    private enum Activity: String, CaseIterable {
        case reply = "odpowiedź modelu", typing = "wpisywanie", scrolling = "przewijanie", dragging = "przeciąganie"

        /// Enough work for the slowest source.
        var words: String {
            switch self {
            case .reply: "click #1\n"
            case .typing: String(repeating: "type \"\(String(repeating: "abcdefgh", count: 48))\"\n", count: 30)
            case .scrolling: String(repeating: "scroll #3 down 100\n", count: 12)
            case .dragging: String(repeating: "drag 132,132 900,700\n", count: 12)
            }
        }

        /// The middle: the button or a press is under way.
        func isInTheMiddle(_ events: [Event]) -> Bool {
            switch self {
            case .reply: events.contains { $0.type == .leftMouseUp }
            case .typing: events.filter { $0.type == .keyDown }.count == 5
            case .scrolling: events.filter { $0.type == .scrollWheel }.count == 5
            case .dragging: events.filter { $0.type == .leftMouseDragged }.count == 5
            }
        }
    }

    private struct Event {
        let type: CGEventType
        let code: Int64
        let point: CGPoint
    }

    // MARK: The table of sources

    private struct Source {
        let name: String
        let reason: AgentTaskReason
        /// The agent is in a `task_wait` at that moment.
        var waits = true
        /// The task is over before the signal returns. The others arrive first: over the channel, with a notification or at the next look.
        var isDirect = true
        let signal: @MainActor (Rig) -> Void
    }

    private static let ownWords = "polecenie użytkownika"
    private static let sources: [Source] = [
        // The agent and T3.
        Source(name: "anulowane task_wait", reason: .stopped, isDirect: false) { $0.wire.send(["kind": .string("cancel"), "id": .int(3)]) },
        Source(name: "task_stop", reason: .stopped, isDirect: false) { $0.wire.call(4, "task_stop", ["task_id": .string($0.id)]) },
        Source(name: "zamknięty kanał w oczekiwaniu", reason: .channelClosed, isDirect: false) { $0.wire.close() },
        Source(name: "zamknięty kanał między oczekiwaniami", reason: .channelClosed, waits: false, isDirect: false) { $0.wire.close() },
        Source(name: "3 minuty ciszy", reason: .agentGone, waits: false, isDirect: false) { rig in
            rig.mac.pass(seconds: 180)
            Task { await rig.mac.wake() }
        },
        // The person at the Mac.
        Source(name: "mysz lub klawisz", reason: .userActive) { $0.mac.remote.noteInput() },
        Source(name: "klawisz, który zna tylko macOS", reason: .userActive, isDirect: false) { $0.mac.sinceInput = 0.01 },
        Source(name: "Stop na Macu", reason: .userActive) { $0.agent.stop() },
        Source(name: ownWords, reason: .userActive) { $0.agent.submit("Moje słowa", source: .typed) },
        Source(name: "mikrofon", reason: .userActive) { $0.listening.send(true) },
        // The Mac.
        Source(name: "blokada", reason: .macLocked, isDirect: false) { $0.mac.lockScreen() },
        Source(name: "uśpienie", reason: .macLocked) { $0.mac.events.post(name: NSWorkspace.willSleepNotification, object: nil) },
        Source(name: "wygaszone ekrany", reason: .macLocked) { $0.mac.events.post(name: NSWorkspace.screensDidSleepNotification, object: nil) },
        Source(name: "inny użytkownik", reason: .macLocked) { $0.mac.events.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil) },
        Source(name: "stan Maca nieczytelny", reason: .macLocked, isDirect: false) { $0.mac.presence.screenLocked = nil },
        // The access.
        Source(name: "Wyłącz", reason: .accessEnded) { $0.mac.remote.turnOff() },
        Source(name: "cofnięta zgoda „Zadania”", reason: .accessEnded) { rig in
            rig.mac.connections.set(.tasks, false, for: rig.mac.known, input: nil, now: 101, voiceOver: false)
        },
        Source(name: "odłączone T3", reason: .accessEnded) { $0.mac.connections.disconnect($0.mac.known) },
        Source(name: "utracona zgoda macOS", reason: .accessEnded, isDirect: false) { $0.mac.mayControl = false },
        Source(name: "„Pytaj przed każdą zmianą”", reason: .accessEnded) { $0.mac.settings.confirmEveryChange = true },
        Source(name: "aplikacja zdjęta z listy", reason: .accessEnded) { $0.mac.taskApps.remove(RemoteMac.notes.id) },
    ]

    // MARK: The rig

    /// What doesn't come within five seconds ends the test.
    private struct Missed: Error {}

    /// The helper's end of the channel, by hand.
    private final class Wire: @unchecked Sendable {
        private let socket: Int32
        private let lock = NSLock()
        private var answers: [Int: MCPJSON] = [:]
        private var isClosed = false

        init(_ directory: URL, _ connection: (id: UUID, secret: String)) throws {
            socket = try XCTUnwrap(MCPSocket.connect(in: directory))
            MCPSocket.setTimeout(0, SO_RCVTIMEO, on: socket)
            Thread.detachNewThread { [self] in read() }
            send(["kind": .string("hello"), "version": .int(Int64(MCPBridge.version)), "client": .string("claude-code"),
                  "connection": .string(connection.id.uuidString), "secret": .string(connection.secret)])
        }

        private func read() {
            var buffer = MCPLineBuffer(limit: 1 << 20)
            while case .data(let data) = MCPSocket.receive(from: socket) {
                for line in (try? buffer.append(data)) ?? [] {
                    guard let frame = try? JSONDecoder().decode(MCPJSON.self, from: line) else { continue }
                    var id = 0 // The welcome.
                    if case .int(let number)? = frame["id"] { id = Int(number) }
                    lock.withLock { answers[id] = frame }
                }
            }
            lock.withLock {
                isClosed = true
                Darwin.close(socket)
            }
        }

        func send(_ frame: [String: MCPJSON]) {
            lock.withLock { if !isClosed { _ = MCPSocket.send(MCPJSON.line(MCPJSON.object(frame)), to: socket) } }
        }

        func call(_ id: Int, _ tool: String, _ arguments: [String: MCPJSON]) {
            send(["kind": .string("call"), "id": .int(Int64(id)), "tool": .string(tool), "arguments": .object(arguments),
                  "caller": .object(["name": .string("claude-code"), "version": .string("2.1.358"), "showsCards": .bool(true), "conversation": .string("one")])])
        }

        func close() { lock.withLock { if !isClosed { _ = shutdown(socket, SHUT_RDWR) } } }
        func answer(_ id: Int) -> MCPJSON? { lock.withLock { answers[id] } }
    }

    private final class Session: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        var sent: [String] = []
        /// A new one after every restart, as with the real ones: what the old process still says goes nowhere.
        private var process = 0
        private var turn = 0
        /// Which process got which message.
        private(set) var receivers: [Int] = []
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
            sent.append(text)
            receivers.append(process)
        }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws {
            isRunning = true
            process += 1
        }
        func shutdown() { isRunning = false }
        /// Without the end of the turn.
        func begin(_ text: String) {
            turn = process
            for event in [ClaudeEvent.messageStart, .textDelta(text)] { eventHandler?(event) }
        }
        /// The rest of that turn, from the process that began it.
        func end(_ text: String) { if turn == process { say(text) } }
        /// Whatever process it was.
        func say(_ text: String) {
            for event in [ClaudeEvent.textDelta(text), .messageStop, .result(TurnResult(isError: false, subtype: "success"))] { eventHandler?(event) }
        }
    }

    private final class Screen: ElementResolving, Perceiving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        let elements = [UIElementInfo(id: 1, role: "AXButton", label: "Dalej", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
                        UIElementInfo(id: 3, role: "AXImage", label: "Obraz", frame: CGRect(x: 100, y: 100, width: 64, height: 64))]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: "Notatki", bundleID: "com.apple.Notes", pid: 4242, windowTitle: "Notatka", canvas: currentCanvas, elements: elements)
        }
        func observe(includeScreenshot: Bool) async -> ScreenObservation { lastObservation! }
        func resolve(elementID: Int) -> ResolvedElement? {
            elements.first { $0.id == elementID }.map { ResolvedElement(info: $0, axElement: AXUIElementCreateApplication(pid_t(elementID)), pid: 4242) }
        }
    }

    private final class Overlay: OverlayPresenting {
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() {}
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class Panel: AgentUI {
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { XCTFail("a question"); return false }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    /// The first operation in settleAgentTask is cancelAll. Record the boundary before the real executor sees it.
    private final class StopProbe: ActionExecuting {
        let executor: ActionExecutor
        var onCancel: (() -> Void)?
        private(set) var enqueued = 0

        init(_ executor: ActionExecutor) { self.executor = executor }

        func cancelAll() {
            onCancel?()
            onCancel = nil
            executor.cancelAll()
        }

        func enqueue(_ action: Action) { enqueued += 1; executor.enqueue(action) }
        func enqueue(_ action: Action, askingFirst question: String) { enqueued += 1; executor.enqueue(action, askingFirst: question) }
        func enqueueInstant(_ action: Action) { enqueued += 1; executor.enqueueInstant(action) }
        var delegate: ActionExecutorDelegate? {
            get { executor.delegate }
            set { executor.delegate = newValue }
        }
        var isPaused: Bool {
            get { executor.isPaused }
            set { executor.isPaused = newValue }
        }
        var isIdle: Bool { executor.isIdle }
        var taskChange: TaskChange { executor.taskChange }
        func begin(_ kind: TaskKind) -> Bool { executor.begin(kind) }
        func drain() async { await executor.drain() }
        func takeFeedback() -> [String] { executor.takeFeedback() }
        func taskEnded() { executor.taskEnded() }
        func resetStepLog() { executor.resetStepLog() }
        func modelHandedOver() { executor.modelHandedOver() }
        func focusIsInPasswordField() async -> Bool { await executor.focusIsInPasswordField() }
    }

    @MainActor
    private final class Rig {
        let mac: RemoteMac
        let agent: AgentController
        let executor: ActionExecutor
        let probe: StopProbe
        let session = Session(), screen = Screen(), overlay = Overlay(), panel = Panel()
        let listening = PassthroughSubject<Bool, Never>()
        var wire: Wire!
        var id = ""
        var events: [Event] = []
        var onEvent: (() -> Void)?
        var ends: [AgentTaskStatus] = []

        init(_ root: URL) throws {
            mac = try RemoteMac(root)
            mac.realWaits = .seconds(1)
            let settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl-PL"])
            settings.confirmEveryChange = false
            let input = InputController()
            executor = ActionExecutor(resolver: screen, overlay: overlay, settings: settings, input: input, prewarmLauncher: false)
            executor.consentEnvironmentForTesting = Self.environment
            var hooks = ActuationInputHooks()
            hooks.mouseLocation = { .zero }
            hooks.moveMouse = { _, _ in }
            executor.inputHooksForTesting = hooks
            executor.taskGates = TaskGates(place: { _ in nil }, command: { _ in nil }, risk: { _ in nil })
            probe = StopProbe(executor)
            agent = AgentController(session: session, perception: screen, executor: probe, ui: panel,
                                    settings: { AgentSettings(screenshotPolicy: .never, settleDelayMs: 0, sparseElementThreshold: 1, instantCommands: false) })
            input.postForTesting = { [unowned self] event in
                events.append(Event(type: event.type, code: event.getIntegerValueField(.keyboardEventKeycode), point: event.location))
                onEvent?()
            }
            let copy = InstalledApps.Copy(process: 4242, bundle: URL(fileURLWithPath: "/Programy testowe/Notes.app"))
            mac.connections.addTasks(agent: agent, host: .init(running: { _ in [copy] }, open: { _, _ in copy }, activate: { _ in }, front: { 4242 },
                                                               control: { _ in .allowed }, watchExit: { _, _ in AnyCancellable {} }),
                                     listening: listening.eraseToAnyPublisher()) { [unowned self] in ends.append($0) }
            XCTAssertTrue(mac.connections.start())
            wire = try Wire(root.appending(path: "m"), mac.connection)
        }

        private static var environment: ActuationConsentEnvironment {
            var uptime: TimeInterval = 1_000
            let field = AXUIElementCreateApplication(2)
            var env = ActuationConsentEnvironment(
                frontmostApp: { (4242, "Notatki", "com.apple.Notes") }, ownPID: { 1 }, uptime: { uptime },
                captureSnapshot: { _ in .unverifiable(.changed) },
                hitElement: { _ in nil },
                focusedField: { .init(element: field, role: "AXTextArea", security: .notSecure, labels: ["Treść"]) },
                keyTarget: { _ in
                    LiveKeyCheck.Target(focused: UIElementInfo(id: 0, role: "AXTextArea", label: "Treść", frame: .zero, focused: true),
                                        defaultButton: nil, containerText: nil).toldByName
                },
                elementIdentity: { element in
                    var id: pid_t = 0
                    AXUIElementGetPid(element, &id)
                    return Screen().elements.first { $0.id == Int(id) }.map { .init(role: $0.role, title: $0.label, description: nil, enabled: true) }
                }, dialogText: { _ in nil }, coverage: { _, _, _ in .clear },
                waitForSettle: { uptime += Double($0.components.seconds) + 0.001 })
            env.describeField = { _ in .init(element: field, role: "AXTextArea", security: .notSecure, labels: ["Treść"]) }
            env.currentFrame = { _ in .unavailable }
            env.textState = { _ in nil }
            env.focusElement = { _ in true }
            env.focusRelation = { _, _ in .same }
            env.hits = { _, _ in true }
            env.isInsideWebArea = { _ in nil }
            env.keyFocus = { _ in .init(window: field, element: field, page: nil, isRead: true) }
            env.clipboard = { ActuationClipboard(changeCount: 1) { nil } }
            env.clipboardChangeCount = { 1 }
            env.menuItemPastes = { _ in false }
            env.windowOwners = { _ in [4242] }
            env.menuOwners = { [] }
            env.bundleID = { $0 == 4242 ? "com.apple.Notes" : nil }
            env.isTerminalField = { _ in false }
            env.returnField = { _, _ in nil }
            return env
        }

        func close() {
            onEvent = nil
            if agent.phase.isBusy { agent.stop() }
            wire.close()
            mac.close()
        }

        func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
            let end = Date(timeIntervalSinceNow: 5)
            while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(2)) }
            guard condition() else {
                XCTFail(what, file: file, line: line)
                throw Missed()
            }
        }

        /// To the middle of `activity`, with the model's turn still open.
        func work(_ activity: Activity, waits: Bool) async throws {
            try await until("welcome") { wire.answer(0) != nil }
            mac.turnOn()
            mac.pass(seconds: 3)
            wire.call(2, "task_start", ["app": .string("Notatki"), "instruction": .string("Praca"), "request_key": .string("1")])
            try await until("started") { wire.answer(2) != nil }
            id = try XCTUnwrap(wire.answer(2)?["reply"]?["body"]?["task_id"]?.string, "\(String(describing: wire.answer(2)))")
            if waits {
                wire.call(3, "task_wait", ["task_id": .string(id)])
                try await until("waits") { mac.remote.tasks?.waiterCount == 1 }
            }
            try await until("asked the model") { !session.sent.isEmpty }
        }
    }

    private var root: URL!
    /// To the end of the test: what a rig still winds down never outlives it.
    private var rigs: [Rig] = []

    private func rig(_ root: URL) throws -> Rig {
        let rig = try Rig(root)
        rigs.append(rig)
        return rig
    }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appending(path: "ts-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: root) }

    // MARK: The measurement

    /// Events between the last signal and its acceptance.
    private var extra = 0

    /// From the signal until both the terminal status and an idle executor have been observed.
    private func measure(_ source: Source, _ activity: Activity, isStuck: Bool = false) async throws -> Duration? {
        let what = "\(source.name), \(activity.rawValue)"
        let place = root.appending(path: UUID().uuidString.prefix(4).lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let rig = try rig(place)
        defer { rig.close() }
        var stuck: [CheckedContinuation<Void, Never>] = []
        defer { stuck.forEach { $0.resume() } }
        if isStuck {
            rig.executor.consentEnvironmentForTesting?.hitElement = { [unowned rig] _ in
                if rig.events.contains(where: { $0.type == .leftMouseDown }) { await withCheckedContinuation { stuck.append($0) } }
                return nil
            }
        }
        try await rig.work(activity, waits: source.waits)

        var signalled: ContinuousClock.Instant?, before = 0
        var boundary: (events: Int, actions: Int)?
        rig.onEvent = { [unowned rig] in
            guard signalled == nil, activity.isInTheMiddle(rig.events) else { return }
            rig.onEvent = nil
            // A signal comes between two events.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    before = rig.events.count
                    rig.probe.onCancel = { [unowned rig] in
                        boundary = (rig.events.count, rig.probe.enqueued)
                    }
                    signalled = .now
                    source.signal(rig)
                    XCTAssertEqual(rig.ends.count, source.isDirect ? 1 : 0, "\(what): direct")
                }
            }
        }
        rig.session.begin(activity.words)
        try await rig.until("\(what): the middle") { signalled != nil }
        let start = try XCTUnwrap(signalled)
        let limit = ContinuousClock.now + .seconds(2)
        while rig.ends.isEmpty || !rig.executor.isIdle, .now < limit { try await Task.sleep(for: .milliseconds(2)) }
        let silence = ContinuousClock.now
        guard let end = rig.ends.first else {
            XCTFail("\(what): it went on")
            return nil
        }
        XCTAssertEqual(end.reason, source.reason, what)
        XCTAssertEqual(end.state, .interrupted, what)
        XCTAssertTrue(rig.executor.isIdle, "\(what): the executor isn't done")
        let count = rig.events.count
        let stop = try XCTUnwrap(boundary, what)

        // Before the stop was accepted: whole presses only. A direct one is accepted at once.
        if source.isDirect { XCTAssertEqual(stop.events, before, "\(what): something went out before the end") }
        let accepted = rig.events[..<stop.events], after = Array(rig.events[stop.events...])
        func number(_ type: CGEventType) -> Int { accepted.filter { $0.type == type }.count }
        XCTAssertEqual(number(.keyDown), number(.keyUp), what)
        // After it nothing but the end of a drag under way: Escape, then the button comes up where it went down.
        if number(.leftMouseDown) > number(.leftMouseUp) {
            XCTAssertEqual(activity, .dragging, what)
            let start = CGPoint(x: 132, y: 132)
            XCTAssertEqual(after.map(\.type), [.keyDown, .keyUp, .leftMouseDragged, .leftMouseUp], what)
            XCTAssertEqual(after.prefix(2).map(\.code), [53, 53], "\(what): Escape")
            XCTAssertEqual(after.suffix(2).map(\.point), [start, start], what)
        } else {
            XCTAssertEqual(after.map(\.type), [], "\(what): something went out after the stop")
            XCTAssertFalse(source.isDirect && activity == .dragging, "\(what): the drag was under way")
        }
        extra = stop.events - before

        // What comes late: the rest of the model's words and the end of its turn, first from its own process. Then even if a session let
        // it through; not once the user's own task is at work, whose turn that would be.
        let late = "click #1\ntype \"później\"\ndone\n"
        rig.session.end(late)
        if source.name == Self.ownWords {
            try await rig.until("\(what): the user's task") { rig.session.sent.count == 2 }
            XCTAssertTrue(rig.session.sent.last?.contains("Moje słowa") == true, what)
            XCTAssertGreaterThan(rig.session.receivers.last ?? 0, rig.session.receivers.first ?? 0, "\(what): another process")
            rig.session.end(late)
            XCTAssertTrue(rig.agent.phase.isBusy, "\(what): the late end isn't the end of the user's task")
        } else {
            XCTAssertFalse(rig.agent.phase.isBusy, what)
            rig.session.say(late)
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(rig.events.count, count, "\(what): something went out later")
        XCTAssertEqual(rig.probe.enqueued, stop.actions, "\(what): new action after the stop")
        XCTAssertTrue(rig.executor.isIdle, what)
        XCTAssertEqual(rig.ends.count, 1, what)
        return start.duration(to: silence)
    }

    /// In milliseconds, for the report.
    private func check(_ activity: Activity) async throws {
        for source in Self.sources {
            guard let time = try await measure(source, activity) else { continue }
            let ms = Double(time.components.seconds) * 1000 + Double(time.components.attoseconds) / 1e15
            print("HG09 | \(source.name) | \(activity.rawValue) | \(String(format: "%.0f", ms)) ms | \(extra)")
            XCTAssertLessThan(time, .seconds(1), "\(source.name), \(activity.rawValue)")
        }
    }

    func testEverySourceDuringTheModelsReply() async throws { try await check(.reply) }
    func testEverySourceDuringTyping() async throws { try await check(.typing) }
    func testEverySourceDuringScrolling() async throws { try await check(.scrolling) }
    func testEverySourceDuringADrag() async throws { try await check(.dragging) }

    func testStopAfterScrollTimerFiresBeforeTheNextChunkResumes() async {
        let input = InputController()
        var chunks = 0
        let scrolling = Task { await input.scroll(at: nil, dx: 0, dy: 6) }
        input.postForTesting = { event in
            XCTAssertEqual(event.type, .scrollWheel)
            chunks += 1
            guard chunks == 1 else { return }
            DispatchQueue.main.async {
                // Keep the main actor occupied past the 8 ms timer, then stop before the waiting scroll can resume.
                Thread.sleep(forTimeInterval: 0.05)
                scrolling.cancel()
            }
        }
        await scrolling.value
        XCTAssertTrue(scrolling.isCancelled)
        XCTAssertEqual(chunks, 1)
    }

    /// The app under the pointer doesn't say what is there, so the button waits for its limit. Together with the slowest way to hear of a
    /// stop it is still within the second.
    func testADragOverAnAppThatHangsIsReleasedWithinASecond() async throws {
        for name in ["mysz lub klawisz", "zamknięty kanał w oczekiwaniu", "klawisz, który zna tylko macOS"] {
            let source = try XCTUnwrap(Self.sources.first { $0.name == name })
            let time = try await measure(source, .dragging, isStuck: true)
            print("HG09 | \(name) | przeciąganie nad zawieszoną aplikacją | \(time.map { "\($0)" } ?? "-")")
            XCTAssertLessThan(try XCTUnwrap(time), .seconds(1), name)
        }
    }

    /// A number nobody uses, and one of a call that is over, end neither the task nor the channel.
    func testACancelWithAnotherNumberDoesNothing() async throws {
        let rig = try rig(root)
        defer { rig.close() }
        try await rig.work(.reply, waits: true)
        for id: Int64 in [2, 77] { rig.wire.send(["kind": .string("cancel"), "id": .int(id)]) }
        rig.wire.call(5, "task_view", ["task_id": .string(rig.id)])
        try await rig.until("answered") { rig.wire.answer(5) != nil }
        XCTAssertEqual(rig.wire.answer(5)?["reply"]?["body"]?["state"], .string("running"))
        XCTAssertTrue(rig.ends.isEmpty)
    }
}
