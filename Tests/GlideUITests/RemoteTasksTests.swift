import AppKit
import Combine
import XCTest
@testable import Glide
@testable import GlideCore

@MainActor
final class RemoteTasksTests: XCTestCase {
    private final class Session: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        var sent: [String] = []
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent.append(text) }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
        func reply(_ text: String) {
            for event in [ClaudeEvent.messageStart, .textDelta(text), .messageStop,
                          .result(TurnResult(isError: false, subtype: "success"))] { eventHandler?(event) }
        }
    }

    private final class Mac: Perceiving, ActionExecuting, AgentUI {
        var starting: (() -> Void)?
        var place: TaskPlace?
        var duringRead: (() async -> Void)?
        var looked = 0
        var screen = UUID().uuidString
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            looked += 1
            let title = screen
            await duringRead?()
            return ScreenObservation(appName: "Notatki", bundleID: "com.apple.Notes", pid: 12, windowTitle: title,
                                     canvas: Canvas(displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                                    size: CGSize(width: 800, height: 600)),
                                     elements: [.init(id: 1, role: "AXButton", label: "Next", frame: CGRect(x: 40, y: 40, width: 30, height: 20))],
                                     runningApps: ["Notatki", "FOREIGN_PROCESS"])
        }
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        var isIdle: Bool { true }
        var taskChange: TaskChange = .no
        var clicked: (() -> Void)?
        func begin(_ kind: TaskKind) -> Bool { true }
        func enqueue(_ action: Action) {
            if case .click = action { clicked?(); taskChange = .unknown }
            if case .say(let text) = action { delegate?.executorDidSay(text) }
        }
        func drain() async {}
        func cancelAll() {}
        func takeFeedback() -> [String] { [] }
        func modelHandedOver() {}
        func agentPhaseChanged(_ phase: AgentPhase) { if phase == .starting { starting?() } }
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { XCTFail(); return false }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    private var mac: RemoteMac!
    private var agent: AgentController!
    private var permit: MCPPermit!
    private var session = Session()
    private var system = Mac()
    private let path = "/Programy testowe/Notes.app"
    private var right: InstalledApps.Copy { .init(process: 12, bundle: URL(fileURLWithPath: path)) }
    private let other = InstalledApps.Copy(process: 22, bundle: URL(fileURLWithPath: "/Wrong/Notes.app"))
    private var running: [InstalledApps.Copy] = []
    private var opened: [String] = []
    private var activated: [pid_t] = []
    private var front: pid_t?
    private var bringsToFront = true
    private var wrongCopy = false
    private var holdOpen = false
    private var pendingOpen: CheckedContinuation<Void, Never>?
    private var control = InstalledApps.Control.allowed
    private var exited: (() -> Void)?
    private var id: UUID!
    private let instruction = "Włącz rozmowę"
    private var results: [AgentTaskStatus] = []
    private var picture: ((UUID) -> MCPTaskPicture)?
    private let listening = PassthroughSubject<Bool, Never>()

    /// - Parameter released: nil is the ordinary copy.
    private func setup(released: Bool? = true, turnsOn: Bool = true) throws {
        mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                            needsCheck: true, isAvailable: released)
        agent = AgentController(session: session, perception: system, executor: system, ui: system,
                                settings: { AgentSettings(screenshotPolicy: .never, settleDelayMs: 0) })
        let host = RemoteTasks.Host(setPlace: { [unowned self] in system.place = $0 }, running: { [unowned self] _ in running }, open: { [unowned self] url, activates in
            XCTAssertTrue(activates)
            opened.append(url.path)
            if holdOpen { await withCheckedContinuation { pendingOpen = $0 } }
            let copy = wrongCopy ? other : right
            if !running.contains(copy) { running.append(copy) }
            if activates && bringsToFront { front = copy.process }
            return copy
        }, activate: { [unowned self] copy in activated.append(copy.process) },
        front: { [unowned self] in front }, control: { [unowned self] _ in control },
        picture: { [unowned self] in picture?($0) ?? .none(.off) },
        watchExit: { [unowned self] pid, quit in
            XCTAssertEqual(pid, right.process)
            exited = quit
            return AnyCancellable {}
        })
        mac.connections.addTasks(agent: agent, host: host, listening: listening.eraseToAnyPublisher()) { [unowned self] in results.append($0) }
        try renewPermit()
        if turnsOn { mac.turnOn() }
        mac.pass(seconds: 3)
    }

    private func renewPermit() throws {
        let channel = UUID()
        mac.access.open(channel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret)
        let ticket = try XCTUnwrap(mac.access.ticket(for: [.tasks], on: channel))
        permit = MCPPermit(ticket, of: mac.access, author: nil, conversation: "one")
    }

    override func tearDown() async throws { mac?.close() }

    private func call(_ name: String, key: String = "one") async throws -> MCPJSON {
        let remote = mac.remote
        let tools = MCPTaskTools.make(apps: remote.reader, gate: { remote })
        let tool = try XCTUnwrap(tools.first { $0.name == name })
        guard case .readReply(let ask) = tool.work else { XCTFail(); return .null }
        let args: MCPJSON = name == "task_start"
            ? .object(["request_key": .string(key), "instruction": .string(instruction), "app": .string("Notes")])
            : .object(["task_id": .string(id.uuidString)])
        let reply: MCPReply
        if name == "task_wait" {
            // Never waited for longer than the limit: on code without the signal it wouldn't come at all.
            var answer: MCPReply?
            let permit = permit!
            Task { answer = await ask(args, permit) }
            try await until { answer != nil }
            reply = try XCTUnwrap(answer)
        } else {
            reply = await ask(args, permit)
        }
        if name != "task_view" {
            let text = String(decoding: MCPJSON.line(reply.body), as: UTF8.self)
            for word in [instruction, system.screen, "SECRET_REPLY", path] { XCTAssertFalse(text.contains(word)) }
        }
        return reply.body
    }

    private func start() async throws {
        let response = try await call("task_start")
        id = try XCTUnwrap(response["task_id"]?.string.flatMap(UUID.init))
        XCTAssertEqual(response["state"], .string("running"))
        XCTAssertTrue(agent.phase.isBusy)
    }

    private func until(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(3)) }
        guard condition() else {
            XCTFail("it didn't come", file: file, line: line)
            throw Missed()
        }
    }

    private struct Missed: Error {}

    private func assertAccessOff(file: StaticString = #filePath, line: UInt = #line) async throws {
        let answer = try await call("task_start")
        XCTAssertEqual(answer["code"], .string("access_off"), file: file, line: line)
        XCTAssertTrue(activated.isEmpty && opened.isEmpty && session.sent.isEmpty && !agent.phase.isBusy, file: file, line: line)
    }

    func testACopyWithoutItCannotStart() async throws {
        try setup(released: false)
        try await assertAccessOff()
        XCTAssertFalse(session.isRunning)
    }

    /// The consent is there, and the agent still starts nothing before the user turns it on, nor after the end.
    func testAnOrdinaryCopyStartsNothingUntilTheUserTurnsItOn() async throws {
        try setup(released: nil, turnsOn: false)
        try await assertAccessOff()
        XCTAssertFalse(session.isRunning, "the model isn't even prepared")
        mac.turnOn()
        mac.remote.turnOff()
        try await assertAccessOff()
        mac.turnOn()
        mac.pass(seconds: 3)
        try await start()
    }

    func testOnlyCheckedCopyAndOnlyAfterItIsInFront() async throws {
        try setup()
        XCTAssertTrue(session.isRunning)
        running = [other, right]
        bringsToFront = false
        front = other.process
        try await start()
        try await until { !activated.isEmpty }
        XCTAssertEqual(system.looked, 0)
        XCTAssertEqual(activated, [right.process])
        XCTAssertEqual(opened, [path])
        guard opened == [path] else { return }
        front = right.process
        await mac.wake()
        try await until { !session.sent.isEmpty }
        XCTAssertTrue(session.sent.first?.contains(instruction) == true)
        XCTAssertTrue(session.sent.first?.contains(system.screen) == true)
        session.reply("question \"SECRET_REPLY\"\n")
        let answer = try await call("task_wait")
        XCTAssertEqual(answer["reason"], .string("question"))
        let card = try await call("task_view")
        XCTAssertEqual(card["your_step"], .string("SECRET_REPLY"))
        XCTAssertTrue(session.isRunning)
    }

    func testColdStartWithOnlyAnotherCopyRunning() async throws {
        try setup()
        running = [other]
        try await start()
        try await until { !session.sent.isEmpty }
        XCTAssertEqual(opened, [path])
        XCTAssertEqual(activated, [right.process])
    }

    func testCommandScreenAndReplyNeverReachTaskLogOrAgent() async throws {
        try setup()
        let marker = UUID().uuidString
        var logs: [String] = []
        mac.remote.tasks?.log = { logs.append($0) }
        try await start()
        try await until { !session.sent.isEmpty }
        session.reply("say \"SECRET_REPLY \(marker)\"\nquestion \"\(marker)?\"\n")
        let answer = try await call("task_wait")
        let view = try await call("task_view")
        XCTAssertTrue(view["answer"]?.string?.contains(marker) == true)
        XCTAssertEqual(answer["state"], .string("your_turn"))
        XCTAssertEqual(logs.count, 2)
        for word in [marker, instruction, system.screen, "SECRET_REPLY", path, "Notatki"] {
            XCTAssertFalse(logs.joined().contains(word))
            XCTAssertFalse(String(decoding: MCPJSON.line(answer), as: UTF8.self).contains(word))
        }
    }

    /// The steps are the loop's while it works, and the registry's once it is over.
    func testTheCardSeesTheStepsWhileTheTaskRunsAndAfterIt() async throws {
        try setup()
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        holdOpen = true
        try await start()
        try await until { pendingOpen != nil }
        let before = try await call("task_view")
        XCTAssertEqual(before["steps"], .array([]), "the app isn't open yet")
        pendingOpen?.resume()
        pendingOpen = nil
        try await until { session.sent.count == 1 }
        system.delegate?.executorWillPerform(.click(.element(1), button: .left, count: 1, modifiers: []), description: "")
        system.delegate?.executorDidRecordStep(ActionStepRecord(kind: .click, outcome: .succeeded))
        let steps = MCPJSON.array([.string("Otwieram Notatki"), .string("Klikam „Next”")])
        let during = try await call("task_view")
        XCTAssertEqual(during["state"], .string("running"))
        XCTAssertEqual(during["steps"], steps)
        let stop = try await call("task_stop")
        XCTAssertEqual(stop["reason"], .string("stopped"))
        XCTAssertNil(stop["steps"])
        let after = try await call("task_view")
        XCTAssertEqual(after["state"], .string("interrupted"))
        XCTAssertEqual(after["reason"], .string("stopped"))
        XCTAssertEqual(after["steps"], steps)
    }

    /// From the app's window to the card, and nowhere else. The pictures themselves are in `TaskFramesTests`.
    func testThePictureOfTheTasksPlaceReachesOnlyTheCard() async throws {
        try setup()
        var logs: [String] = [], asked: [UUID] = []
        mac.remote.tasks?.log = { logs.append($0) }
        let jpeg = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 5) }), middle = String(jpeg.base64EncodedString().dropFirst(2000).prefix(60))
        picture = { asked.append($0); return .frame(jpeg, age: 40) }
        holdOpen = true
        try await start()
        try await until { pendingOpen != nil }
        var view = try await call("task_view")
        XCTAssertEqual([view["frame"], view["frame_note"]], [.null, .null], "the app isn't open yet")
        XCTAssertEqual(asked, [])
        pendingOpen?.resume()
        pendingOpen = nil
        try await until { session.sent.count == 1 }
        XCTAssertEqual(asked, [], "nobody asks for the card")
        view = try await call("task_view")
        XCTAssertEqual(view["frame"], .object(["jpeg": .string(jpeg.base64EncodedString()), "age_ms": .int(40)]))
        XCTAssertEqual(asked, [id])
        let stop = try await call("task_stop"), status = try await call("task_wait")
        view = try await call("task_view")
        XCTAssertEqual(view["state"], .string("interrupted"))
        XCTAssertEqual(view["frame"], .null)
        XCTAssertEqual(asked, [id])
        for text in [stop, status, view].map({ String(decoding: MCPJSON.line($0), as: UTF8.self) }) + logs + session.sent {
            XCTAssertFalse(text.contains(middle))
        }
    }

    func testTheCardKeepsTheStepsAndTheRiskControlsWords() async throws {
        try setup()
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        try await start()
        try await until { session.sent.count == 1 }
        agent.executorDidFail(.type("TAJNE"), error: ConsentGuard.stopMessage(for: .password))
        let view = try await call("task_view")
        XCTAssertEqual(view["state"], .string("your_turn"))
        XCTAssertEqual(view["reason"], .string("password"))
        XCTAssertEqual(view["steps"], .array([.string("Otwieram Notatki")]))
        XCTAssertEqual(view["your_step"], .string("Wpisz hasło w aplikacji Notatki."))
        XCTAssertEqual(view["answer"], view["your_step"])
        let status = try await call("task_wait")
        XCTAssertNil(status["steps"])
        XCTAssertNil(status["your_step"])
        XCTAssertNil(status["answer"])
    }

    func testEnablingAccessDoesNotEndAnUnfinishedConversation() async throws {
        try setup()
        mac.remote.turnOff()
        agent.submit("Moje słowa", source: .typed)
        try await until { !session.sent.isEmpty }
        mac.isBusy = true
        mac.turnOn()
        mac.pass(seconds: 3)
        let answer = try await call("task_start")
        XCTAssertEqual(answer["code"], .string("busy"))
        XCTAssertTrue(agent.phase.isBusy)
        XCTAssertFalse(agent.isAgentTask)
        XCTAssertEqual(session.sent.count, 1)
        agent.stop()
    }

    func testRunningCopyWithoutAWindowIsOpenedAgain() async throws {
        try setup()
        running = [right]
        try await start()
        try await until { !activated.isEmpty }
        XCTAssertEqual(opened, [path])
        guard opened == [path] else { return }
        try await until { !session.sent.isEmpty }
    }

    func testReturnedCopyMustMatchEvenWhenItIsInFront() async throws {
        try setup()
        wrongCopy = true
        try await start()
        try await until { !results.isEmpty }
        XCTAssertEqual(results.first?.reason, .appFailed)
        XCTAssertTrue(activated.isEmpty)
        XCTAssertEqual(system.looked, 0)
    }

    /// macOS brings an older copy, but the checked one runs too: that one works.
    func testAnotherCopyComesBackButTheCheckedOneRuns() async throws {
        try setup()
        wrongCopy = true
        running = [other, right]
        bringsToFront = false
        front = right.process
        try await start()
        try await until { !session.sent.isEmpty }
        XCTAssertEqual(activated, [right.process])
        XCTAssertNotNil(exited, "the checked copy is watched")
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: Stops

    private func startWorking() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
    }

    /// What nobody reports: a password, an open menu, a lost consent, a Mac that doesn't say how it is.
    func testWhatNobodyReportsIsFoundWhileATaskRuns() async throws {
        let causes: [(String, AgentTaskReason, () -> Void)] = [
            ("only macOS heard a key", .userActive, { [unowned self] in mac.sinceInput = 0.2 }),
            ("consent of macOS", .accessEnded, { [unowned self] in mac.mayControl = false }),
            ("locked without a word", .macLocked, { [unowned self] in mac.presence.screenLocked = true }),
            ("no answer about the session", .macLocked, { [unowned self] in mac.presence.sessionOnConsole = nil }),
        ]
        for (what, reason, cause) in causes {
            mac?.close()
            (session, system, results, running, front) = (Session(), Mac(), [], [], nil)
            try await startWorking()
            await mac.wake()
            XCTAssertTrue(results.isEmpty, what)
            cause()
            await mac.wake()
            XCTAssertEqual(results.map(\.reason), [reason], what)
        }
    }

    /// The monitors hear nothing, and macOS counts the user's key with the agent's own, a few milliseconds before or after it.
    func testAKeyAmongTheAgentsOwnEndsTheTaskWithoutTheMonitors() async throws {
        for (what, keys, ends) in [("after it", "ou", true), ("before it", "uo", true), ("between", "ouo", true), ("many", "ooooouooooo", true),
                                   ("only the agent's", "ooooo", false)] {
            mac?.close()
            (session, system, results, running, front) = (Session(), Mac(), [], [], nil)
            try setup()
            let monitor = UserActivityMonitor()
            var counts = SystemInput.Counts(), now = 1000.0
            var own = (count: 7, at: 900.0), all = (count: 40, at: 900.0)
            monitor.systemInput = {
                counts.secondsSinceLast(now: now, own: { $0 == .keyDown ? (own.count, now - own.at) : (0, .infinity) },
                                        system: { $0 == .keyDown ? (all.count, now - all.at) : (3, 900) })
            }
            mac.monitor = monitor
            try await start()
            try await until { !session.sent.isEmpty }
            await mac.wake()
            XCTAssertTrue(results.isEmpty, what)
            for key in keys {
                now += 0.01
                all = (all.count + 1, now)
                if key == "o" { own = (own.count + 1, now) }
            }
            now += 0.02
            await mac.wake()
            XCTAssertEqual(results.map(\.reason), ends ? [.userActive] : [], what)
        }
    }

    func testMissingInputFromThePreviousTaskCannotHideAKeyInTheNext() async throws {
        try setup()
        let monitor = UserActivityMonitor()
        var counts = SystemInput.Counts(), now = 100.0
        var own = 0, all = 10
        monitor.systemInput = {
            counts.secondsSinceLast(now: now, own: { $0 == .keyDown && own > 0 ? (own, 0.01) : (0, .infinity) },
                                    system: { $0 == .keyDown && all > 10 ? (all, 0.01) : (10, 5000) })
        }
        mac.monitor = monitor
        try await start()
        try await until { !session.sent.isEmpty }
        now += 0.25
        own = 1
        mac.remote.checkDuringTask()
        XCTAssertTrue(results.isEmpty)
        agent.stop()
        now += 0.05
        let next = try await call("task_start", key: "two")
        XCTAssertEqual(next["state"], .string("running"))
        now += 0.25
        own += 1
        all += 2 // The user's key just before ours.
        mac.remote.checkDuringTask()
        XCTAssertEqual(results.map(\.reason), [.userActive, .userActive])
    }

    /// The microphone comes after the end.
    func testTheMicrophoneEndsTheTaskFirst() async throws {
        try await startWorking()
        let place = try XCTUnwrap(system.place)
        XCTAssertTrue(place.inFront)
        listening.send(false)
        XCTAssertTrue(results.isEmpty)
        listening.send(true)
        XCTAssertNil(system.place)
        XCTAssertNil(agent.agentTaskView)
        XCTAssertFalse(place.inFront)
        XCTAssertEqual(results.map(\.reason), [.userActive])
        XCTAssertFalse(agent.phase.isBusy)
    }

    /// The first cause counts, and nothing that comes late starts anything or changes it.
    func testWhatComesLateChangesNothing() async throws {
        try await startWorking()
        var clicks = 0
        system.clicked = { clicks += 1 }
        mac.remote.noteInput()
        XCTAssertEqual(results.map(\.reason), [.userActive])
        let sent = session.sent.count
        session.reply("click #1\ndone")
        mac.events.post(name: NSWorkspace.willSleepNotification, object: nil)
        exited?()
        mac.remote.noteInput()
        mac.mayControl = false
        mac.pass(seconds: 700)
        await mac.wake()
        await mac.wake()
        mac.remote.turnOff()
        XCTAssertEqual(results.map(\.reason), [.userActive])
        XCTAssertEqual(clicks, 0)
        XCTAssertEqual(session.sent.count, sent)
        let read = try await call("task_wait")
        XCTAssertEqual(read["reason"], .string("user_active"))
    }

    // MARK: The user's own task

    /// None of the new causes is about it. The takeover, the pause and Stop work as they did before tasks from agents could stop.
    func testTheUsersOwnTaskGoesOnAndPausesAsBefore() async throws {
        try setup()
        agent.submit("Moje słowa", source: .typed)
        try await until { !session.sent.isEmpty }
        mac.remote.noteInput()
        mac.sinceInput = 0
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            mac.events.post(name: event, object: nil)
        }
        mac.presence.screenLocked = true
        listening.send(true)
        mac.taskApps.remove(RemoteMac.notes.id)
        mac.remote.turnOff()
        mac.pass(seconds: 700)
        await mac.wake()
        XCTAssertTrue(agent.phase.isBusy)
        XCTAssertNotEqual(agent.phase, .paused, "only the takeover pauses it")
        XCTAssertTrue(results.isEmpty)
        agent.userTookOver()
        XCTAssertEqual(agent.phase, .paused)
        agent.userResumed()
        try await until { session.sent.count == 2 }
        XCTAssertTrue(agent.phase.isBusy)
        agent.stop()
        XCTAssertEqual(agent.phase, .idle)
        XCTAssertTrue(results.isEmpty)
    }

    func testOpenAnswerAfterDeadlineCannotResumeTheTask() async throws {
        try setup()
        holdOpen = true
        try await start()
        try await until { pendingOpen != nil }
        mac.pass(seconds: 20)
        await mac.wake()
        XCTAssertEqual(results.first?.reason, .appFailed)
        pendingOpen?.resume()
        await mac.wake()
        XCTAssertTrue(activated.isEmpty)
        XCTAssertEqual(system.looked, 0)
        XCTAssertTrue(session.sent.isEmpty)
    }

    func testColdLaunchFailsAtTwentySeconds() async throws {
        try setup()
        bringsToFront = false
        try await start()
        try await until { !activated.isEmpty }
        XCTAssertEqual(opened, [path])
        mac.pass(seconds: 19)
        await mac.wake()
        XCTAssertTrue(results.isEmpty)
        mac.pass(seconds: 1)
        await mac.wake()
        XCTAssertEqual(results.first?.reason, .appFailed)
        XCTAssertEqual(system.looked, 0)
        XCTAssertTrue(session.isRunning)
    }

    func testTenMinutesAndLateExit() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
        // An agent that waits all the time, as it should: without it three minutes would end the task.
        for _ in 0..<13 {
            let waiting = Task { try await call("task_wait") }
            try await until { mac.remote.tasks?.waiterCount == 1 }
            mac.pass(seconds: 45)
            await mac.wake()
            try await until { mac.remote.tasks?.waiterCount == 0 }
            let answer = try await waiting.value
            XCTAssertEqual(answer["state"], .string("running"))
        }
        mac.pass(seconds: 14)
        await mac.wake()
        XCTAssertTrue(results.isEmpty)
        mac.pass(seconds: 1)
        await mac.wake()
        exited?()
        XCTAssertEqual(results.map(\.reason), [.timeLimit])
    }

    func testQuitBeforeModelReplies() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
        exited?()
        XCTAssertEqual(results.first?.reason, .appFailed)
    }

    func testAppDenialRequiresANewCheck() async throws {
        try setup()
        control = .denied
        try await start()
        try await until { !results.isEmpty }
        XCTAssertEqual(results.first?.reason, .appDenied)
        XCTAssertEqual(mac.taskApps.list.apps.first?.state, .unchecked)
        XCTAssertEqual(system.looked, 0)
    }

    func testGeneralDenialLeavesTheCheckIntact() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
        XCTAssertNotNil(system.place)
        mac.mayControl = false
        agent.executorDidRequirePermission(.accessibility(appName: nil))
        XCTAssertNil(system.place)
        XCTAssertNil(agent.agentTaskView)
        XCTAssertEqual(results.first?.reason, .accessEnded)
        XCTAssertEqual(mac.taskApps.list.apps.first?.state, .ready)
        XCTAssertFalse(mac.remote.isAccessOn)
    }

    func testRemovingOnlyThisAppEndsTheTask() async throws {
        try setup()
        XCTAssertEqual(mac.taskApps.list.add(RemoteMac.mail), .added)
        XCTAssertTrue(mac.taskApps.list.setChecked(true, for: RemoteMac.mail.id, at: "/Programy testowe/Mail.app"))
        mac.taskApps.refresh()
        try await start()
        mac.taskApps.remove(RemoteMac.notes.id)
        XCTAssertEqual(results.first?.reason, .accessEnded)
        XCTAssertTrue(mac.remote.isAccessOn)
    }

    func testAccessEndsButTheResultStaysUntilConsentIsLost() async throws {
        try setup()
        try await start()
        mac.remote.turnOff()
        let ended = try await call("task_wait")
        XCTAssertEqual(ended["reason"], .string("access_ended"))
        mac.connections.set(.tasks, false, for: mac.known, input: nil, now: 101, voiceOver: false)
        XCTAssertTrue(mac.access.set(.tasks, true, for: mac.known))
        try renewPermit()
        let missing = try await call("task_view")
        XCTAssertEqual(missing["code"], .string("task_not_found"))
        let repeated = try await call("task_start")
        XCTAssertEqual(repeated["code"], .string("access_off"))
    }

    func testDisconnectDuringWait() async throws { try await eraseWhileWaiting(disconnect: true) }
    func testQuitDuringWait() async throws { try await eraseWhileWaiting(disconnect: false) }

    private func eraseWhileWaiting(disconnect: Bool) async throws {
        try setup()
        try await start()
        let waiting = Task { try await call("task_wait") }
        try await until { mac.remote.tasks?.waiterCount == 1 }
        if disconnect { mac.connections.disconnect(mac.known) } else { mac.connections.stop() }
        XCTAssertFalse(agent.phase.isBusy)
        XCTAssertFalse(mac.remote.isAccessOn)
        let reply = try await waiting.value
        XCTAssertNil(reply["state"])
        let gone = try await call("task_view")
        XCTAssertEqual(gone["code"], .string("task_not_found"))
    }

    func testChangedListAfterRegistrationPreventsLaunch() async throws {
        try setup()
        system.starting = { [unowned self] in mac.uninstall(RemoteMac.notes) }
        try await start()
        try await until { !results.isEmpty }
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(results.first?.reason, .accessEnded)
    }

    func testWarmTimeToFirstAction() async throws { try await measure(warm: true) }
    func testColdTimeToFirstAction() async throws { try await measure(warm: false) }

    private func measure(warm: Bool) async throws {
        try setup()
        if warm { running = [right] }
        let clock = ContinuousClock(), begin = clock.now
        var elapsed: Duration?
        system.clicked = { elapsed = begin.duration(to: clock.now) }
        try await start()
        try await until { !session.sent.isEmpty }
        session.reply("click #1\ndone")
        try await until { elapsed != nil }
        print("HG08 warm=\(warm) firstAction=\(try XCTUnwrap(elapsed))")
        XCTAssertEqual(opened, [path])
        agent.endAgentTask(.userActive)
    }

    // MARK: Return after time (ticket 14)

    func testFinishedResultSurvivesEndedAccessAndNewChannelButNotRevokeDisconnectOrRestart() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
        session.reply("say \"GOTOWA ODPOWIEDŹ\"\ndone\n")
        let waited = try await call("task_wait")
        XCTAssertEqual(waited["state"], .string("done"))
        // Remote access ends, then a new channel of the same conversation asks.
        mac.remote.turnOff()
        XCTAssertFalse(mac.remote.isAccessOn)
        try renewPermit()
        mac.pass(seconds: 86399)
        let view = try await call("task_view")
        XCTAssertEqual(view["state"], .string("done"))
        XCTAssertEqual(view["answer"], .string("GOTOWA ODPOWIEDŹ"))
        // Another conversation gets task_not_found on the same connection.
        let otherChannel = UUID()
        mac.access.open(otherChannel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret)
        let otherTicket = try XCTUnwrap(mac.access.ticket(for: [.tasks], on: otherChannel))
        let otherPermit = MCPPermit(otherTicket, of: mac.access, author: nil, conversation: "two")
        let foreign = try XCTUnwrap(mac.remote.tasks)
        let foreignReply = await foreign.read(id, tool: "task_view", permit: otherPermit)
        XCTAssertEqual(foreignReply.body["code"], .string("task_not_found"))
        // Past 24 hours, task_view returns task_not_found.
        mac.pass(seconds: 1)
        let expired = try await call("task_view")
        XCTAssertEqual(expired["code"], .string("task_not_found"))

        // Start a second task, finish it, then disconnect T3 and confirm it is gone.
        mac.turnOn()
        mac.pass(seconds: 3)
        try await start()
        try await until { session.sent.count == 2 }
        session.reply("say \"PO ROZŁĄCZENIU\"\ndone\n")
        let secondWait = try await call("task_wait")
        XCTAssertEqual(secondWait["state"], .string("done"))
        let savedID = try XCTUnwrap(id)
        mac.connections.disconnect(mac.known)
        let afterDisconnect = await foreign.read(savedID, tool: "task_view", permit: permit)
        XCTAssertEqual(afterDisconnect.body["code"], .string("task_not_found"))
    }
}

// MARK: One return to the selected process
extension RemoteTasksTests {
    func testForeignFrontBeforeLookAndSecondDeparture() async throws {
        try setup()
        try await start()
        try await until { !session.sent.isEmpty }
        front = other.process
        session.reply("look\n")
        try await until { activated.count == 2 }
        XCTAssertEqual(system.looked, 1)
        XCTAssertEqual(activated, [12, 12])
        front = right.process
        mac.pass(seconds: 4.9)
        await mac.wake()
        try await until { session.sent.count == 2 }
        front = nil
        session.reply("look\n")
        try await until { !results.isEmpty }
        XCTAssertEqual(results.first?.reason, .appLeft)
        XCTAssertEqual(system.looked, 2)
        XCTAssertEqual(activated.count, 2)
    }

    func testOnlyFreshTextAfterDepartureDuringRead() async throws {
        try setup()
        let stale = system.screen
        system.duringRead = { [unowned self] in
            system.duringRead = nil
            system.screen = "FRESH"
            front = other.process
        }
        try await start()
        try await until { activated.count == 2 }
        XCTAssertTrue(session.sent.isEmpty)
        front = right.process
        await mac.wake()
        try await until { !session.sent.isEmpty }
        XCTAssertEqual(system.looked, 2)
        let message = try XCTUnwrap(session.sent.first)
        XCTAssertTrue(message.contains("FRESH"))
        XCTAssertFalse(message.contains(stale))
        XCTAssertFalse(message.contains("FOREIGN_PROCESS"))
        agent.endAgentTask(.stopped)
    }

    func testReturnTimeoutAndStopDuringReturn() async throws {
        for stop in [false, true] {
            try setup()
            try await start()
            try await until { !session.sent.isEmpty }
            front = nil
            session.reply("look\n")
            try await until { activated.count == 2 }
            if stop { agent.endAgentTask(.stopped) }
            mac.pass(seconds: 5.1)
            front = right.process
            await mac.wake()
            XCTAssertEqual(results.map(\.reason), [stop ? .stopped : .appLeft])
            XCTAssertEqual(system.looked, 1)
            mac.close()
            results = []
            activated = []
            session = Session()
            system = Mac()
        }
    }

    func testStopInLongReadDiscardsText() async throws {
        try setup()
        system.duringRead = { try? await Task.sleep(for: .seconds(2)) }
        try await start()
        try await until { system.looked > 0 }
        agent.endAgentTask(.stopped)
        await mac.wake()
        XCTAssertEqual(results.map(\.reason), [.stopped])
        XCTAssertTrue(session.sent.isEmpty)
    }
}
