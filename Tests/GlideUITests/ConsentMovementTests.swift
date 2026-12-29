import AppKit
import XCTest
@testable import Glide
@testable import GlideCore

/// Ticket 05 of Preview 11: the mouse right after "yes", on made-up events and a made-up clock. "Today" is the app's own
/// `UserActivityMonitor` wired to the real `AgentController` as `AppDelegate` does it; "candidate" is `ConsentMovement`.
/// Nothing is posted to the system and no event monitor is installed.
@MainActor
final class ConsentMovementTests: XCTestCase {

    // MARK: The two runs of the ticket

    /// The hand reaches the card, clicks and draws back.
    func testDrawingTheHandBackLetsTheTaskGoOn() async throws {
        let trace = Trace(moves: [Move(0.8, 1.7), Move(2.15, 2.55)])
        let today = try await run(trace, .today)
        XCTAssertEqual(today.performed, ["approved", "next"])
        XCTAssertNil(today.stoppedAt)
        let candidate = try await run(trace, .candidate)
        XCTAssertEqual(candidate.performed, ["approved", "next"])
        XCTAssertNil(candidate.stoppedAt)
    }

    /// The pointer is already moving during the question and never rests.
    func testAContinuousMoveBegunDuringTheQuestionStopsOnlyTheCandidate() async throws {
        let trace = Trace(moves: [Move(1.0, 4.0)])
        let today = try await run(trace, .today)
        XCTAssertEqual(today.performed, ["approved", "next"], "today's gap: the move is never noticed")
        XCTAssertNil(today.stoppedAt)
        let candidate = try await run(trace, .candidate)
        XCTAssertEqual(candidate.performed, [], "held while undecided, then dropped")
        XCTAssertEqual(try XCTUnwrap(candidate.stoppedAt), 2.6, accuracy: 0.03, "while still moving, without any rest")
    }

    // MARK: What today's 1.2 seconds mean

    func testTodayAMoveIsNoticedOnlyAfterARestOf1200Milliseconds() async throws {
        let short = try await run(Trace(moves: [Move(1.0, 2.5), Move(3.5, 4.5)], next: 4.0), .today)
        XCTAssertNil(short.stoppedAt, "1.0 s of rest isn't enough")
        XCTAssertEqual(short.performed, ["approved", "next"])
        let long = try await run(Trace(moves: [Move(1.0, 2.5), Move(3.9, 4.5)], next: 4.2), .today)
        XCTAssertEqual(try XCTUnwrap(long.stoppedAt), 3.9, accuracy: 0.05, "1.4 s is")
        XCTAssertEqual(long.performed, ["approved"])
    }

    /// The other half of today's gap: a hand that rested before the click is taken for a takeover as it draws back.
    func testTodayDrawingBackAfterARestedHandPausesTheTask() async throws {
        let trace = Trace(moves: [Move(0.0, 0.4), Move(2.15, 2.55)])
        let today = try await run(trace, .today)
        XCTAssertEqual(today.performed, ["approved"])
        XCTAssertEqual(try XCTUnwrap(today.stoppedAt), 2.15, accuracy: 0.05)
        let candidate = try await run(trace, .candidate)
        XCTAssertEqual(candidate.performed, ["approved", "next"])
    }

    // MARK: Refusal and other input

    func testARefusalRunsNothingWhateverTheMouseDoes() async throws {
        for rule in [Rule.today, .candidate] {
            for moves in [[Move(0.8, 1.7), Move(2.15, 2.55)], [Move(1.0, 4.0)], []] {
                let result = try await run(Trace(moves: moves, approves: false), rule)
                XCTAssertEqual(result.performed, [], "\(rule)")
                XCTAssertEqual(result.phase, .idle, "\(rule)")
            }
        }
    }

    func testAStillMouseChangesNothing() async throws {
        for rule in [Rule.today, .candidate] {
            let result = try await run(Trace(moves: []), rule)
            XCTAssertEqual(result.performed, ["approved", "next"], "\(rule)")
        }
    }

    func testAClickInAnotherAppStopsTheCandidateAtOnce() {
        var candidate = ConsentMovement()
        candidate.clickedOrTyped()
        XCTAssertEqual(candidate.verdict(at: 1), .wait, "the question is still up")
        candidate.answered(at: 2)
        XCTAssertEqual(candidate.verdict(at: 2), .go)
        candidate.clickedOrTyped()
        XCTAssertEqual(candidate.verdict(at: 2.1), .stop)
    }

    func testATremorNeitherHoldsNorStopsTheCandidate() {
        var candidate = ConsentMovement()
        candidate.answered(at: 0)
        for step in 1...6 { candidate.moved(1, at: Double(step) * 0.14) }
        XCTAssertEqual(candidate.verdict(at: 0.85), .go, "6 pt, as in today's rule")
    }

    func testTheCandidateForgivesOneMoveSoonAfterTheAnswer() {
        var late = ConsentMovement()
        late.answered(at: 0)
        late.moved(10, at: 1.1)
        XCTAssertEqual(late.verdict(at: 1.1), .stop, "too late to be the hand drawing back")
    }

    // MARK: What can't be told apart

    /// The rule sees only the movement. The names are what the user meant, which it can't know.
    func testTheCandidateIsWrongWhenTheHandMovesUnlikeItsLimits() async throws {
        let shortTakeover = try await run(Trace(moves: [Move(1.0, 2.4)]), .candidate)
        XCTAssertEqual(shortTakeover.performed, ["approved", "next"], "a short deliberate move is missed")
        let slowWithdrawal = try await run(Trace(moves: [Move(2.15, 3.05)]), .candidate)
        XCTAssertNotNil(slowWithdrawal.stoppedAt, "a slow withdrawal stops the task")
        let haltingWithdrawal = try await run(Trace(moves: [Move(2.15, 2.35), Move(2.6, 2.8)]), .candidate)
        XCTAssertNotNil(haltingWithdrawal.stoppedAt, "so does one with a break in it")
    }

    /// Prints the comparison into the test log.
    func testTableOfHowLongTheMouseMovesAfterTheAnswer() async throws {
        print("MYSZ | ruch po zgodzie | dziś: dłoń stała 1,6 s | dziś: ruch trwa od pytania | kandydat: dłoń stała | kandydat: ruch trwa")
        for tenths in [2, 4, 5, 7, 9, 12, 20] {
            let end = 2.0 + Double(tenths) / 10
            let rested = [Move(0.0, 0.4), Move(2.0, end)], moving = [Move(1.0, end)]
            var cells: [String] = []
            for rule in [Rule.today, .candidate] {
                for moves in [rested, moving] {
                    let result = try await run(Trace(moves: moves, next: end + 0.3), rule)
                    let stop = result.stoppedAt.map { String(format: "stop po %.2f s", $0 - 2.0) } ?? "bez zatrzymania"
                    cells.append("\(stop), wykonane \(result.performed.count)/2")
                    if rule == .candidate { XCTAssertEqual(result.stoppedAt != nil, tenths > 6, "\(tenths)") }
                    if rule == .today { XCTAssertEqual(result.stoppedAt != nil, moves.count == 2, "\(tenths)") }
                }
            }
            print("MYSZ | \(Double(tenths) / 10) s | " + cells.joined(separator: " | "))
        }
    }

    // MARK: - The made-up run

    private enum Rule { case today, candidate }

    private struct Move {
        let from, to: TimeInterval
        init(_ from: TimeInterval, _ to: TimeInterval) { self.from = from; self.to = to }
    }

    /// Seconds from the start of the question. The answer comes at 2.0.
    private struct Trace {
        var moves: [Move]
        var approves = true
        var next: TimeInterval = 2.8
        let answer: TimeInterval = 2.0
        let approved: TimeInterval = 2.05
        let end: TimeInterval = 5.0
    }

    private struct Outcome {
        var performed: [String] = []
        /// When the task was stopped, in the time of the trace.
        var stoppedAt: TimeInterval?
        var phase: AgentPhase = .idle
    }

    private func run(_ trace: Trace, _ rule: Rule) async throws -> Outcome {
        let clock = Clock(), session = Session(), executor = Executor(), ui = UI()
        let settings = AgentSettings(screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 5, instantCommands: false)
        let controller = AgentController(session: session, perception: Perception(), executor: executor, ui: ui,
                                         settings: { settings })
        let monitor = UserActivityMonitor(now: { clock.now }, sleep: { await clock.sleep($0) })
        var candidate = ConsentMovement()
        var outcome = Outcome()
        controller.onPhaseChange = { phase in
            monitor.agentActive = phase.isBusy
            if phase == .paused, outcome.stoppedAt == nil { outcome.stoppedAt = clock.now - Clock.start }
        }
        if rule == .today { // As `AppDelegate.wireActivityMonitor`.
            monitor.onUserTakeover = { controller.userTookOver() }
            monitor.onUserIdle = { if controller.phase == .paused { controller.userResumed() } }
        }
        defer {
            controller.stop()
            clock.finish()
        }

        controller.submit("zadanie testowe", source: .typed)
        try await until("the first message") { session.sent == 1 }
        session.eventHandler?(.messageStart)
        session.eventHandler?(.textDelta("confirm \"Zapisać?\"\nclick #9\nclick #3\n"))
        XCTAssertEqual(executor.queue.count, 3)
        guard case let .confirm(question)? = executor.queue.first else { throw Failure.setup("no question") }
        executor.queue.removeFirst()
        let asking = Task { await controller.executorNeedsConfirmation(question) }
        try await until("the question") { ui.isAsking }
        XCTAssertEqual(controller.phase, .confirming)

        var due = [(name: "approved", time: trace.approved), (name: "next", time: trace.next)]
        var answered = false
        let tick = 0.008
        for step in 0...Int(trace.end / tick) {
            let time = Double(step) * tick
            await clock.advance(to: Clock.start + time)
            if !answered, time >= trace.answer {
                answered = true
                ui.answer(trace.approves)
                let approved = await asking.value
                XCTAssertEqual(approved, trace.approves)
                candidate.answered(at: time)
                if !trace.approves { executor.queue = [] } // The real executor drops the rest on a refusal.
            }
            if trace.moves.contains(where: { $0.from <= time && time < $0.to }) {
                switch rule {
                case .today: monitor.handle(try mouseMoved(by: 3, at: clock.now), insideGlide: false)
                case .candidate: candidate.moved(3, at: time)
                }
            }
            if rule == .candidate, candidate.verdict(at: time) == .stop { controller.userTookOver() }
            guard answered, !executor.isPaused, !executor.queue.isEmpty, let action = due.first, time >= action.time,
                  rule == .today || candidate.verdict(at: time) == .go else { continue }
            due.removeFirst()
            executor.queue.removeFirst()
            outcome.performed.append(action.name)
        }
        XCTAssertFalse(monitor.isWatchingPointerForTesting, "no real mouse is watched")
        outcome.phase = controller.phase
        return outcome
    }

    /// An event that exists only here: it is never posted.
    private func mouseMoved(by distance: Int64, at time: TimeInterval) throws -> NSEvent {
        let made = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
        made.setIntegerValueField(.mouseEventDeltaX, value: distance)
        made.setIntegerValueField(.eventSourceUnixProcessID, value: 0) // As hardware events carry.
        made.timestamp = CGEventTimestamp(time * 1_000_000_000)
        let event = try XCTUnwrap(NSEvent(cgEvent: made))
        XCTAssertEqual(event.deltaX, CGFloat(distance))
        XCTAssertEqual(event.timestamp, time, accuracy: 0.001)
        return event
    }

    private enum Failure: Error { case setup(String) }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<5_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw Failure.setup("timed out waiting for \(what)")
    }

    // MARK: Stand-ins

    @MainActor
    private final class Clock {
        nonisolated static let start: TimeInterval = 1_000
        private(set) var now = Clock.start
        private var sleepers: [(due: TimeInterval, wake: CheckedContinuation<Void, Never>)] = []

        func sleep(_ seconds: TimeInterval) async {
            let due = now + seconds
            await withCheckedContinuation { sleepers.append((due, $0)) }
        }

        func advance(to time: TimeInterval) async {
            now = time
            // Work queued by the last tick runs first: a takeover's idle task starts sleeping here.
            await Task.yield()
            let ready = sleepers.filter { $0.due <= time + 0.000_1 }
            sleepers.removeAll { $0.due <= time + 0.000_1 }
            for sleeper in ready { sleeper.wake.resume() }
            if !ready.isEmpty { for _ in 0..<5 { await Task.yield() } }
        }

        func finish() {
            for sleeper in sleepers { sleeper.wake.resume() }
            sleepers = []
        }
    }

    private final class Session: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        private(set) var isRunning = false
        private(set) var sent = 0
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent += 1 }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
    }

    private final class Perception: Perceiving {
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            let elements = (1...15).map {
                UIElementInfo(id: $0, role: "AXButton", label: "Button \($0)",
                              frame: CGRect(x: 10, y: CGFloat($0 * 20), width: 60, height: 20))
            }
            return ScreenObservation(appName: "TestApp", pid: 1, windowTitle: "Test", canvas: .unknown, elements: elements,
                                     screenshotJPEG: nil, accessibilityAvailable: true, screenRecordingAvailable: false)
        }
    }

    private final class Executor: ActionExecuting {
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        var isFrozen = false
        var stepLog = ActionStepLog()
        var queue: [Action] = []
        func modelHandedOver() {}
        func enqueue(_ action: Action) { queue.append(action) }
        func drain() async {}
        func cancelAll() { queue = [] }
        func takeFeedback() -> [String] { [] }
        func freeze() async { isFrozen = true }
        func unfreeze() { isFrozen = false }
        func resetStepLog() { stepLog.reset() }
        func taskEnded() { isFrozen = false; stepLog.reset() }
    }

    private final class UI: AgentUI {
        private var asked: CheckedContinuation<Bool, Never>?
        var isAsking: Bool { asked != nil }
        func answer(_ approved: Bool) {
            asked?.resume(returning: approved)
            asked = nil
        }
        func agentConfirm(_ question: String) async -> Bool { await withCheckedContinuation { asked = $0 } }
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
        func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice { .stop }
        func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {}
    }
}
