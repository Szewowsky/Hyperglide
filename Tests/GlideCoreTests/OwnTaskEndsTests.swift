import XCTest
@testable import GlideCore

/// Every way a task of the user's own can end: what the user reads, the phase it ends in and how many messages the model
/// got. Written against the code before tasks from an agent existed; the numbers and texts must stay as they are.
@MainActor
final class OwnTaskEndsTests: XCTestCase {
    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var settings = AgentSettings()
    private var controller: AgentController!

    override func setUp() async throws {
        L10n.setSelection(.english)
        settings = AgentSettings(model: "sonnet", screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 5,
                                 instantCommands: false)
        session = MockSession()
        perception = MockPerception()
        executor = MockExecutor()
        ui = MockUI()
        controller = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                     settings: { [unowned self] in self.settings })
        controller.settleRechecks = [.milliseconds(5)]
        controller.settleQuiet = .milliseconds(5)
        controller.settleCap = .milliseconds(20)
        controller.settleCapAfterOpen = .milliseconds(20)
        controller.doneCheckTimeout = .milliseconds(30)
        controller.doneCheckInterval = .milliseconds(10)
    }

    override func tearDown() async throws {
        controller = nil
        L10n.setSelection(.system)
    }

    private func start() async {
        controller.submit("zadanie", source: .typed)
        await waitUntil("first message") { session.sent.count == 1 }
    }

    private func reply(_ text: String, thenSent count: Int) async {
        session.reply(text)
        await waitUntil("message \(count)") { session.sent.count == count }
    }

    private func expectEnd(said: [String] = [], errors: [String] = [], sent: Int, questions: [String] = [],
                           phase: AgentPhase = .idle, file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("the end", file: file, line: line) { !controller.phase.isBusy }
        await settle()
        XCTAssertEqual(controller.phase, phase, file: file, line: line)
        XCTAssertEqual(ui.said, said, file: file, line: line)
        XCTAssertEqual(ui.errors, errors, file: file, line: line)
        XCTAssertEqual(session.sent.count, sent, file: file, line: line)
        XCTAssertEqual(ui.questions, questions, file: file, line: line)
        XCTAssertEqual(ui.tasks, ["zadanie"], file: file, line: line)
        XCTAssertEqual(ui.notSent, [], file: file, line: line)
    }

    // MARK: The model's own end and the five that look like one

    func testDone() async {
        await start()
        session.reply("click #3\ndone")
        await expectEnd(sent: 1)
    }

    func testThreeFailuresInARow() async {
        perception.fixedWindowTitle = "Same"
        await start()
        for turn in 1...2 {
            executor.failNext = "failure \(turn)"
            await reply("click #1\n", thenSent: turn + 1)
        }
        executor.failNext = "covered"
        session.reply("click #1\n")
        await expectEnd(said: ["I stopped: commands kept failing. The last one, “Click #1”, failed: covered"], sent: 3)
    }

    func testRepeatingWithoutEffect() async {
        perception.fixedWindowTitle = "Same"
        await start()
        await reply("click #3\n", thenSent: 2)
        await reply("click #3\n", thenSent: 3)
        session.reply("click #3\n")
        await expectEnd(said: ["I stopped: the same steps kept repeating without changing anything."], sent: 3)
    }

    func testAnAnswerWithoutDone() async {
        await start()
        session.reply("say \"Nie ma takiej notatki.\"\n")
        await expectEnd(said: ["Nie ma takiej notatki."], sent: 1)
    }

    func testRepliesThatCannotBeRun() async {
        await start()
        await reply("click nowhere\n", thenSent: 2)
        session.reply("click nowhere\n")
        await expectEnd(said: ["I couldn't turn Claude's reply into commands, so I stopped."], sent: 2)
    }

    func testTheStepLimitAndKeepGoing() async {
        settings.maxStepsPerTask = 1
        await start()
        await reply("click #1\n", thenSent: 2)
        executor.failNext = "covered"
        session.reply("click #2\n")
        await expectEnd(said: ["I paused after 1 steps. Say \"keep going\" to continue."], sent: 2)
        controller.submit("keep going", source: .typed)
        await waitUntil { session.sent.count == 3 }
        XCTAssertTrue(session.sentTexts[2].contains("covered"), "the next words still hear what the last batch did")
        XCTAssertEqual(session.restarts, 0)
    }

    func testAnUncertainLastStep() async {
        perception.fixedWindowTitle = "Same"
        await start()
        await reply("click #3\ndone", thenSent: 2)
        session.reply("key return\ndone")
        await expectEnd(said: ["I'm not certain the last step worked."], sent: 2)
    }

    // MARK: Questions and stops of the risk control

    func testADeclinedQuestion() async {
        ui.confirmAnswer = false
        await start()
        session.reply("confirm \"Wysłać?\"\nclick #1\n")
        await expectEnd(said: ["Okay, I stopped there."], sent: 1, questions: ["Wysłać?"])
        XCTAssertEqual(executor.performed, [])
    }

    func testAnApprovedQuestion() async {
        await start()
        session.reply("confirm \"Wysłać?\"\nclick #1\ndone")
        await expectEnd(sent: 1, questions: ["Wysłać?"])
        XCTAssertEqual(executor.performed.count, 2)
    }

    func testARiskyClickAsks() async {
        perception.labels = [9: "Send"]
        await start()
        session.reply("click #9\ndone")
        await expectEnd(sent: 1, questions: ["Click “Send” in TestApp?"])
        XCTAssertEqual(executor.performed.count, 2)
    }

    func testAStepThatCannotBeVerified() async {
        await start()
        executor.failNext = "Stopped before acting: could not verify target details."
        session.reply("click #1\ndone")
        await expectEnd(said: ["Stopped before acting: could not verify target details."], sent: 1)
    }

    func testTextForAPasswordField() async {
        await start()
        executor.failNext = "Stopped: I never enter passwords. Type it yourself, that step is yours."
        session.reply("type \"x\"\ndone")
        await expectEnd(said: ["Stopped: I never enter passwords. Type it yourself, that step is yours."], sent: 1)
    }

    // MARK: Errors and permissions

    func testAModelError() async {
        await start()
        session.push(.result(TurnResult(isError: true, subtype: "error", text: "boom")))
        await expectEnd(errors: ["boom"], sent: 1, phase: .error("boom"))
    }

    func testAPlanLimitWithoutASuccessor() async {
        await start()
        session.push(.result(TurnResult(isError: true, subtype: "error", text: "limit",
                                        errorKind: .planLimit(resetsAt: Date().addingTimeInterval(3600)))))
        await expectEnd(errors: ["limit"], sent: 1, phase: .error("limit"))
        XCTAssertEqual(ui.handoverNotices, [.limitReachedNoSuccessor(limitedProvider: .claude)])
        XCTAssertNotNil(controller.activePlanLimit(for: .claude))
    }

    func testTheProcessDies() async {
        await start()
        session.isRunning = false
        session.terminationHandler?("boom")
        await expectEnd(errors: ["Claude Code stopped unexpectedly."], sent: 1, phase: .error("Claude Code stopped unexpectedly."))
    }

    func testMissingPermissions() async {
        await start()
        controller.executorDidRequirePermission(.accessibility(appName: "Notatki"))
        await expectEnd(sent: 1)
        XCTAssertEqual(ui.missingPermissions.map(\.requirement), [.accessibility(appName: "Notatki")])
        XCTAssertEqual(ui.missingPermissions.map(\.instruction), ["zadanie"])
    }

    func testAScreenshotThatCannotBeTaken() async {
        perception.screenRecordingAvailable = false
        await start()
        session.reply("look screenshot\n")
        await expectEnd(sent: 1)
        XCTAssertEqual(ui.missingPermissions.map(\.requirement), [.screenRecording])
        XCTAssertEqual(ui.missingPermissions.map(\.instruction), ["zadanie"])
    }

    // MARK: The user steps in

    func testStop() async {
        await start()
        session.push(.messageStart, .textDelta("click #1\n"))
        controller.stop()
        await expectEnd(sent: 1)
        XCTAssertEqual(session.interrupts, 1)
    }

    func testATakeoverPausesAndTheTaskGoesOn() async {
        await start()
        controller.userTookOver()
        XCTAssertEqual(controller.phase, .paused)
        session.push(.result(.interrupted))
        controller.userResumed()
        await waitUntil { session.sent.count == 2 }
        session.reply("done")
        await expectEnd(sent: 2)
    }

    func testNewWordsSteerTheSameTask() async {
        await start()
        controller.submit("inaczej", source: .typed)
        session.push(.result(.interrupted))
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].contains("inaczej"))
        session.reply("done")
        await expectEnd(sent: 2)
    }
}
