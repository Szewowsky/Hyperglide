import AppKit
import ApplicationServices
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Where the user worked when they gave a command. Every reading is a stand-in: no app is looked at, nothing takes the
/// keyboard and the microphone is fed from buffers.
@MainActor
final class CommandTargetTests: XCTestCase {
    private var rig: ConversationRig?
    private var suites: [String] = []
    /// Opened at the end whatever happened, so that nothing is left waiting.
    private var gates: [Gate] = []

    override func tearDown() async throws {
        for gate in gates { gate.open() }
        gates = []
        await rig?.cleanUp()
        rig = nil
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
    }

    private func target(_ pid: pid_t) -> CommandTarget {
        CommandTarget(pid: pid, windowNumber: Int(pid))
    }

    private func makeGate() -> Gate {
        let gate = Gate()
        gates.append(gate)
        return gate
    }

    // MARK: The value

    func testTargetsDifferByProcessWindowElementAndSelection() {
        // Only handles: neither process is asked for anything.
        let own = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let other = AXUIElementCreateApplication(1)
        let base = CommandTarget(pid: 1, bundleID: "a", windowNumber: 1, element: own, selection: NSRange(location: 2, length: 0))
        var same = base
        same.element = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(base, same, "the same element behind another handle")
        let changes: [(String, (inout CommandTarget) -> Void)] = [
            ("process", { $0.pid = 2 }), ("window", { $0.windowNumber = 2 }), ("element", { $0.element = other }),
            ("no element", { $0.element = nil }), ("selection", { $0.selection = NSRange(location: 2, length: 4) }),
            ("T3 document", { $0.t3 = T3ShelfRecipient(pid: 1, isFrontmost: true, documentID: "app://t3/#/thread/one") }),
            ("certainty", { $0.isCertain = true }),
        ]
        for (label, change) in changes {
            var changed = base
            change(&changed)
            XCTAssertNotEqual(base, changed, label)
        }
    }

    // MARK: The bar

    func testNewReadingReplacesTheOldOneAlsoWhenItFindsNothing() async {
        var place: CommandTarget? = target(1)
        var barHasKeyboard = false
        let tracker = CommandTargetTracker(barHasKeyboard: { barHasKeyboard }, read: { place.map { finished($0) } })
        func current() async -> CommandTarget? { await tracker.target()?.value }
        var found = await current()
        XCTAssertEqual(found, target(1))
        place = target(2)
        tracker.barWillTakeKeyboard()
        barHasKeyboard = true
        place = target(3) // What the app in front says while the bar has the keyboard is not used.
        for _ in 0..<2 {
            found = await current()
            XCTAssertEqual(found, target(2))
        }
        place = nil
        tracker.barWillTakeKeyboard()
        XCTAssertNil(tracker.target())
        barHasKeyboard = false
        place = target(4)
        found = await current()
        XCTAssertEqual(found, target(4))
    }

    /// An app that answers late: its answer belongs to the command it was read for, not to the next one.
    func testLateAnswerDoesNotReachTheNextCommand() async {
        let gate = makeGate()
        let late = target(1)
        var next = CommandTargetReading {
            await gate.wait()
            return late
        }
        let tracker = CommandTargetTracker(barHasKeyboard: { false }, read: { next })
        tracker.holdBegan(session: 1)
        let first = tracker.takeHold(session: 1)
        next = finished(target(2))
        tracker.holdBegan(session: 2)
        let second = tracker.takeHold(session: 2)
        let secondFound = await second?.value
        XCTAssertEqual(secondFound, target(2), "it doesn't wait for the first")
        gate.open() // Remembered, should the first not have got as far as waiting.
        let firstFound = await first?.value
        let secondLater = await second?.value
        XCTAssertEqual(firstFound, target(1))
        XCTAssertEqual(secondLater, target(2))
    }

    /// The shortcut pressed again at once: the earlier session gets nothing, least of all the new press's place.
    func testQuickSecondPressKeepsTheSessionsApart() {
        var made: [CommandTargetReading] = []
        let tracker = CommandTargetTracker(barHasKeyboard: { false }, read: { [unowned self] in
            made.append(finished(self.target(pid_t(made.count + 1))))
            return made.last
        })
        tracker.holdBegan(session: 1)
        tracker.holdEnded()
        tracker.holdBegan(session: 2)
        XCTAssertNil(tracker.takeHold(session: 1), "a late start of the first session")
        XCTAssertEqual(tracker.takeHold(session: 2), made[1])
        XCTAssertNil(tracker.takeHold(session: 2))
    }

    /// A tap opens the bar: the place was read when the key went down, before anything could move.
    func testTapGivesTheBarTheReadingOfItsPress() {
        var barHasKeyboard = false
        var made: [CommandTargetReading] = []
        let tracker = CommandTargetTracker(barHasKeyboard: { barHasKeyboard }, read: { [unowned self] in
            made.append(finished(self.target(1)))
            return made.last
        })
        tracker.holdBegan(session: 1)
        tracker.holdEnded(opensBar: true)
        tracker.barWillTakeKeyboard()
        tracker.tapEnded()
        barHasKeyboard = true
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(tracker.target(), made[0])
        // The next time the bar opens another way.
        tracker.barLostKeyboard()
        tracker.barWillTakeKeyboard()
        XCTAssertEqual(made.count, 2)
        XCTAssertEqual(tracker.target(), made[1])
    }

    func testTrackerKeepsNoTargetAfterItsCommand() {
        var barHasKeyboard = false
        let tracker = CommandTargetTracker(barHasKeyboard: { barHasKeyboard }, read: { [unowned self] in finished(self.target(1)) })
        tracker.holdBegan(session: 1)
        XCTAssertNotNil(tracker.takeHold(session: 1))
        XCTAssertNil(tracker.takeHold(session: 1), "the utterance took it over")
        tracker.holdBegan(session: 1)
        tracker.holdEnded()
        XCTAssertNil(tracker.takeHold(session: 1), "a tap or a cancelled hold")
        tracker.barWillTakeKeyboard()
        barHasKeyboard = true
        XCTAssertNotNil(tracker.target())
        tracker.barLostKeyboard()
        XCTAssertNil(tracker.target())
    }

    func testBarAnnouncesTheKeyboardOnceBeforeItTakesIt() {
        let suite = "app.glide.tests.command-target.\(UUID().uuidString)"
        suites.append(suite)
        let panel = CommandPanelController(settings: AppSettings(defaults: InMemoryDefaults(suiteName: suite)!), offscreen: true)
        var keyAtCall: [Bool] = []
        panel.onWillTakeKeyboard = { [unowned panel] in keyAtCall.append(panel.model.panelIsKey) }
        panel.show()
        XCTAssertEqual(keyAtCall, [], "a visible bar has not taken the keyboard")
        panel.focusInput()
        XCTAssertEqual(keyAtCall, [false], "read before the bar has the keyboard")
        panel.focusInput()
        XCTAssertEqual(keyAtCall, [false], "it already has it")
        panel.resignKeyFocus()
        panel.focusInput()
        XCTAssertEqual(keyAtCall, [false, false], "the bar stayed visible: a new reading for the next command")
        panel.hide()
    }

    func testBarSaysWhenItLosesTheKeyboard() {
        let suite = "app.glide.tests.command-target.\(UUID().uuidString)"
        suites.append(suite)
        let panel = CommandPanelController(settings: AppSettings(defaults: InMemoryDefaults(suiteName: suite)!), offscreen: true)
        var losses = 0
        panel.onLostKeyboard = { losses += 1 }
        panel.focusInput()
        XCTAssertEqual(losses, 0)
        panel.resignKeyFocus()
        XCTAssertEqual(losses, 1)
        panel.focusInput()
        panel.hide()
        XCTAssertEqual(losses, 2)
    }

    // MARK: One reading

    /// What a reading asked, and whether it asked on the main thread. `before` runs before the answer.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = []
        private var _askedOnMain: [String] = []
        private var _time: TimeInterval = 100
        private var _isStopped = false
        let element = AXUIElementCreateApplication(1) // Only a handle.
        var front: pid_t = 7
        var before: @Sendable (_ question: String) -> Void = { _ in }

        var asked: [String] { lock.withLock { _asked } }
        var askedOnMain: [String] { lock.withLock { _askedOnMain } }
        var isStopped: Bool { get { lock.withLock { _isStopped } } set { lock.withLock { _isStopped = newValue } } }
        func passes(_ seconds: TimeInterval) { lock.withLock { _time += seconds } }

        private func ask(_ question: String) {
            let isMain = Thread.isMainThread
            lock.withLock {
                _asked.append(question)
                if isMain { _askedOnMain.append(question) }
            }
            before(question)
        }

        var probe: CommandTargetProbe {
            CommandTargetProbe(
                focusedElement: { _ in self.ask("focus"); return self.element },
                windowNumber: { _ in self.ask("window"); return 1 },
                selection: { _ in self.ask("selection"); return NSRange(location: 3, length: 0) },
                t3: { pid, _, mayAsk in
                    self.ask("t3")
                    let document = mayAsk() ? "app://t3/#/thread/one" : nil
                    return T3ShelfRecipient(pid: pid, isFrontmost: true, documentID: document)
                },
                frontmostApp: { self.ask("front"); return self.front },
                now: { self.lock.withLock { self._time } })
        }
    }

    private let t3App = CommandTargetReader.App(pid: 7, bundleID: "t3", isT3: true)

    /// Everything is read, nothing on the main thread (a click may be on Stop or a decision card), and nothing is claimed
    /// to be proven, even when the app answers at once.
    func testReadingIsCompleteOffTheMainThreadAndNeverCertain() async {
        let world = World()
        let reading = CommandTargetReader.read(t3App, probe: world.probe)
        let found = await reading.value
        XCTAssertEqual(world.askedOnMain, [])
        XCTAssertEqual(world.asked, ["focus", "window", "selection", "t3", "front"])
        XCTAssertEqual(found?.element.map { CFEqual($0, world.element) }, true)
        XCTAssertEqual(found?.windowNumber, 1)
        XCTAssertEqual(found?.selection, NSRange(location: 3, length: 0))
        XCTAssertEqual(found?.t3?.documentID, "app://t3/#/thread/one")
        XCTAssertEqual(found?.t3?.windowNumber, 1)
        XCTAssertEqual(found?.t3?.isFrontmost, true)
        XCTAssertEqual(found?.isCertain, false)
    }

    func testReadingSaysThatT3IsNoLongerInFront() async {
        let world = World()
        world.front = 8
        let found = await CommandTargetReader.read(t3App, probe: world.probe).value
        XCTAssertEqual(found?.t3?.isFrontmost, false)
        XCTAssertEqual(found?.isCertain, false)
    }

    /// A slow app: when the time for the whole reading is up, nothing more is asked and the rest stays unknown.
    func testReadingStopsAskingWhenItsTimeIsUp() async {
        let slowAtOnce = World()
        slowAtOnce.before = { [unowned slowAtOnce] in if $0 == "focus" { slowAtOnce.passes(CommandTargetReader.totalTimeout) } }
        let first = await CommandTargetReader.read(t3App, probe: slowAtOnce.probe).value
        XCTAssertEqual(slowAtOnce.asked, ["focus"])
        XCTAssertNotNil(first?.element)
        XCTAssertNil(first?.windowNumber)
        XCTAssertNil(first?.t3)
        XCTAssertEqual(first?.isCertain, false)

        let slowInT3 = World()
        slowInT3.before = { [unowned slowInT3] in if $0 == "t3" { slowInT3.passes(CommandTargetReader.totalTimeout) } }
        let second = await CommandTargetReader.read(t3App, probe: slowInT3.probe).value
        XCTAssertEqual(second?.windowNumber, 1)
        XCTAssertNotNil(second?.t3)
        XCTAssertEqual(slowInT3.asked, ["focus", "window", "selection", "t3"])
        XCTAssertEqual(second?.t3?.isFrontmost, false, "not asked any more")
        XCTAssertEqual(second?.isCertain, false)
    }

    /// The questions about T3's field, as the app asks them. The time is up after the answer to one: the next never starts.
    func testNoQuestionAboutT3sFieldStartsAfterTheTimeIsUp() {
        func scan(_ field: T3FocusedFieldMetadata, value: String,
                  answers: Int) -> (meta: T3FocusedFieldMetadata, asked: [String]) {
            var asked: [String] = []
            let meta = T3FieldScan.metadata(
                mayAsk: { asked.count < answers },
                attributes: { asked.append("attributes"); return field },
                isValueSettable: { asked.append("settable"); return true },
                value: { asked.append("value"); return value })
            return (meta, asked)
        }
        let all = ["attributes", "settable", "value"]
        let uncounted = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", isEnabled: true)
        var emptyLine = uncounted
        emptyLine.characterCount = 1
        for (field, value) in [(uncounted, ""), (emptyLine, "\n")] {
            for answers in 0...3 {
                let found = scan(field, value: value, answers: answers)
                XCTAssertEqual(found.asked, Array(all.prefix(answers)))
                XCTAssertEqual(found.meta.isValueSettable, answers >= 2 ? true : nil)
                // Only the last answer tells that the field is empty.
                XCTAssertEqual(T3PromptFieldClassifier.isConfirmedEmptyWritable(found.meta), answers == 3)
            }
        }
    }

    /// Nobody waits for it any more: after the question under way it asks nothing else.
    func testCancelledReadingStopsAsking() async {
        let world = World()
        let asking = expectation(description: "the app is being asked")
        let answer = DispatchSemaphore(value: 0)
        world.before = { question in
            guard question == "focus" else { return }
            asking.fulfill()
            _ = answer.wait(timeout: .now() + 10)
        }
        let probe = world.probe, app = t3App
        let task = Task.detached { await CommandTargetReader.complete(app, probe: probe) }
        await fulfillment(of: [asking], timeout: 10)
        task.cancel()
        answer.signal()
        let found = await task.value
        XCTAssertNil(found)
        XCTAssertEqual(world.asked, ["focus"])
    }

    /// The bar and a command hold the same reading: it is stopped only when both have let go.
    func testReadingStopsWhenItsLastHolderLetsGo() async {
        let gate = makeGate()
        let stopped = expectation(description: "stopped")
        let world = World()
        var bar: CommandTargetReading? = CommandTargetReading {
            await withTaskCancellationHandler { await gate.wait() } onCancel: {
                world.isStopped = true
                stopped.fulfill()
            }
            return nil
        }
        var command = bar
        bar = nil
        XCTAssertNotNil(command)
        XCTAssertFalse(world.isStopped)
        command = nil
        await fulfillment(of: [stopped], timeout: 10)
        XCTAssertNil(bar)
    }

    // MARK: Voice

    /// The place at each reading, what was asked for, and the readings that came with the sent utterances.
    @MainActor
    private final class Places {
        var now: CommandTarget
        var modes: [SpeechListeningMode] = []
        var delivered: [CommandTargetReading?] = []
        init(_ now: CommandTarget) { self.now = now }

        func found() async -> [CommandTarget?] {
            var targets: [CommandTarget?] = []
            for reading in delivered { targets.append(await reading?.value) }
            return targets
        }
    }

    private func follow(_ rig: ConversationRig, from start: CommandTarget) -> Places {
        let places = Places(start)
        rig.speech.targetForUtterance = { mode in
            places.modes.append(mode)
            return finished(places.now)
        }
        let send = rig.speech.onUtterance
        rig.speech.onUtterance = { [unowned rig] text in
            places.delivered.append(rig.speech.deliveredTarget)
            send?(text)
        }
        return places
    }

    /// Asked once for each utterance, at its first words, and kept until its transcript arrives.
    func testConversationReadsTheTargetAtTheFirstWordsOfEachUtterance() async throws {
        let rig = try ConversationRig(mode: .fixed, pause: 1)
        self.rig = rig
        let places = follow(rig, from: target(1))
        try await rig.start()
        XCTAssertEqual(places.modes, [], "nothing said yet")
        try await rig.say("pokaż półkę")
        try await rig.listen(0.6)
        XCTAssertEqual(places.modes, [.continuous])
        places.now = target(2)
        try await rig.listen(3)
        try await rig.say("ukryj pasek")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts.count, 2)
        let found = await places.found()
        XCTAssertEqual(found, [target(1), target(2)])
        XCTAssertEqual(places.modes, [.continuous, .continuous])
        XCTAssertNil(rig.speech.deliveredTarget)
    }

    /// The first utterance still waits for the local model when the second one ends: each keeps its own place.
    func testQueuedUtterancesKeepTheirOwnTargets() async throws {
        let rig = try ConversationRig(mode: .fixed, pause: 1)
        self.rig = rig
        // The model answers by the simulated clock, and its time limit never comes.
        let limit = makeGate()
        rig.store.waitForTimeout = { _ in await limit.wait() }
        rig.modelLatency = 30
        let places = follow(rig, from: target(1))
        try await rig.start()
        try await rig.say("pokaż półkę")
        try await rig.listen(2)
        places.now = target(2)
        try await rig.say("ukryj pasek")
        try await rig.listen(2)
        // The second one reaches the model off the main thread. Simulated time stands still meanwhile.
        let patience = ContinuousClock.now + .seconds(10)
        while rig.clock.workingModels < 2 || limit.waiters < 2, ContinuousClock.now < patience {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(rig.clock.workingModels, 2, "both utterances are with the model")
        XCTAssertEqual(limit.waiters, 2, "and neither ran out of time")
        XCTAssertEqual(rig.texts, [], "so both wait in line")
        places.now = target(3)
        try await rig.clockRuns(40)
        XCTAssertEqual(rig.texts.count, 2)
        let found = await places.found()
        XCTAssertEqual(found, [target(1), target(2)])
    }

    /// A hold takes the reading of its press as soon as it listens, and keeps it until its transcript arrives.
    func testHoldKeepsTheTargetOfItsPress() async throws {
        let rig = try ConversationRig()
        self.rig = rig
        rig.settings.localPushToTalk = false // The hold the rig's Apple stand-in hears.
        let places = follow(rig, from: target(1))
        try await rig.start(.pushToTalk)
        XCTAssertEqual(places.modes, [.pushToTalk])
        places.now = target(2)
        try await rig.say("pokaż półkę")
        try await rig.listen(0.6)
        rig.speech.stopAndCommit()
        try await rig.clockRuns(5)
        XCTAssertEqual(rig.texts.count, 1)
        let found = await places.found()
        XCTAssertEqual(found, [target(1)])
        XCTAssertEqual(places.modes, [.pushToTalk])
    }
}

/// A finished reading.
@MainActor
private func finished(_ target: CommandTarget?) -> CommandTargetReading { CommandTargetReading { target } }

/// Holds whoever waits until the test opens it. It remembers that it was opened, also before anyone waits.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    var waiters: Int { waiting.count }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        let all = waiting
        waiting = []
        for waiter in all { waiter.resume() }
    }
}
