import XCTest
@testable import GlideCore

/// How a task from an agent ends: one state and one reason from section 5 of the contract, and what it changed (section 6).
@MainActor
final class AgentTaskTests: XCTestCase {
    private let notes = TaskApp(bundleID: "com.apple.Notes", name: "Notatki", otherNames: ["Notes"])
    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var settings = AgentSettings()
    private var controller: AgentController!

    override func setUp() async throws {
        L10n.setSelection(.english)
        settings = AgentSettings(model: "sonnet", screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 5)
        makeController()
    }

    /// In every test: the executor hears of the end exactly once. (The mock itself fails on a second time.)
    private func checkExecutorHeardTheEnd() {
        guard let executor, case .fromAgent? = executor.begun, let task = controller?.agentTask else { return }
        XCTAssertEqual(executor.taskIsOver, !task.isRunning, "the executor knows whether the task is over")
        XCTAssertEqual(executor.taskEndedCount, task.isRunning ? 0 : 1)
    }

    private func makeController() {
        checkExecutorHeardTheEnd()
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
        checkExecutorHeardTheEnd()
        controller = nil
        L10n.setSelection(.system)
    }

    private func start(_ text: String = "zadanie") async {
        XCTAssertTrue(controller.startAgentTask(text, app: notes))
        await waitUntil("first message") { session.sent.count == 1 }
    }

    private func reply(_ text: String, thenSent count: Int) async {
        session.reply(text)
        await waitUntil("message \(count)") { session.sent.count == count }
    }

    /// Waits for the end, and checks that nothing waits on the Mac and the model isn't asked again.
    private func expectEnd(_ state: AgentTaskState, _ reason: AgentTaskReason?, changed: TaskChange, sent: Int,
                           _ name: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil("the end \(name)", file: file, line: line) { !controller.phase.isBusy }
        await settle()
        let status = controller.agentTask?.status
        XCTAssertEqual(status?.state, state, name, file: file, line: line)
        XCTAssertEqual(status?.reason, reason, name, file: file, line: line)
        XCTAssertEqual(status?.changed, changed, name, file: file, line: line)
        XCTAssertEqual(session.sent.count, sent, name, file: file, line: line)
        XCTAssertEqual(ui.questions, [], "no question opens \(name)", file: file, line: line)
        XCTAssertTrue(ui.missingPermissions.isEmpty, "no permission card opens \(name)", file: file, line: line)
        XCTAssertEqual(ui.notSent, [], "the agent's words never land in the user's bar \(name)", file: file, line: line)
    }

    // MARK: The contract's words

    func testEveryReasonHasTheStateOfTheContract() {
        let contract: [String: [String]] = [
            "your_turn": ["confirmation", "password", "question"],
            "interrupted": ["stopped", "channel_closed", "agent_gone", "user_active", "mac_locked", "access_ended", "app_left", "time_limit"],
            "error": ["not_completed", "model_failed", "plan_limit", "step_limit", "app_failed", "app_denied", "screen_unreadable"],
        ]
        XCTAssertEqual(Dictionary(grouping: AgentTaskReason.allCases, by: \.state.rawValue).mapValues { $0.map(\.rawValue) }, contract)
        XCTAssertEqual(AgentTaskState.allCases.map(\.rawValue).sorted(), ["done", "error", "interrupted", "running", "your_turn"])
        XCTAssertEqual(TaskChange.allCases.map(\.rawValue), ["no", "unknown", "yes"])
    }

    func testTheFirstCauseCounts() {
        for first in [AgentTaskEnd.done] + AgentTaskReason.allCases.map(AgentTaskEnd.because) {
            var task = AgentTask(app: notes)
            XCTAssertEqual(task.status, .running)
            XCTAssertNil(task.status.changed, "nothing to report while it runs")
            task.end(first, changed: .unknown)
            let status = task.status
            for later in [AgentTaskEnd.done] + AgentTaskReason.allCases.map(AgentTaskEnd.because) { task.end(later, changed: .yes) }
            XCTAssertEqual(task.status, status)
            XCTAssertNotEqual(status.state, .running)
        }
    }

    func testWhatACommandMayChange() {
        let place = Target.element(1)
        let expected: [(Action, TaskChange)] = [
            (.move(place), .no), (.scroll(place, dx: 0, dy: 5), .no), (.wait(milliseconds: 1), .no), (.look(screenshot: true), .no),
            (.say("x"), .no), (.open("notatki"), .no), (.open("Notes"), .no), (.open("com.apple.notes"), .no),
            (.open("Note"), .unknown), (.open("https://example.com"), .unknown),
            (.click(place, button: .left, count: 1, modifiers: []), .unknown), (.key([KeyCombo(key: "down")]), .unknown),
            (.type("x"), .yes), (.set(place, "x"), .yes), (.drag(from: place, to: place), .yes),
        ]
        for (action, change) in expected { XCTAssertEqual(action.change(in: notes), change, action.shortDescription) }
        XCTAssertEqual([TaskChange.yes, .no, .unknown].sorted(), [.no, .unknown, .yes])
    }

    // MARK: Done, and the five ends that only look like it

    func testDone() async {
        await start()
        XCTAssertEqual(controller.agentTask?.status, .running)
        session.reply("click #3\ndone")
        await expectEnd(.done, nil, changed: .unknown, sent: 1)
    }

    func testThreeFailuresInARowAreNotDone() async {
        perception.fixedWindowTitle = "Same"
        await start()
        for turn in 1...2 {
            executor.failNext = "failure \(turn)"
            await reply("click #1\n", thenSent: turn + 1)
        }
        executor.failNext = "covered"
        session.reply("click #1\n")
        await expectEnd(.error, .notCompleted, changed: .no, sent: 3)
    }

    func testRepeatingWithoutEffectIsNotDone() async {
        perception.fixedWindowTitle = "Same"
        await start()
        await reply("click #3\n", thenSent: 2)
        await reply("click #3\n", thenSent: 3)
        session.reply("click #3\n")
        await expectEnd(.error, .notCompleted, changed: .unknown, sent: 3)
    }

    func testAReplyWithoutAnEndIsNotDone() async {
        await start()
        await reply("say \"Nie udało się.\"\n", thenSent: 2) // one reminder
        session.reply("say \"Nie udało się.\"\n")
        await expectEnd(.error, .notCompleted, changed: .no, sent: 2)
        makeController()
        await start()
        await reply("click nowhere\n", thenSent: 2)
        session.reply("click nowhere\n")
        await expectEnd(.error, .notCompleted, changed: .no, sent: 2)
    }

    func testTheStepLimitIsNotDone() async {
        settings.maxStepsPerTask = 1
        await start()
        await reply("click #1\n", thenSent: 2)
        executor.failNext = "covered"
        session.reply("click #2\n")
        await expectEnd(.error, .stepLimit, changed: .unknown, sent: 2)
        controller.submit("keep going", source: .typed)
        await waitUntil { session.sent.count == 3 }
        XCTAssertFalse(session.sentTexts[2].contains("covered"), "nothing of the agent's task reaches the user's next one")
    }

    func testAnUncertainLastStepIsNotDone() async {
        perception.fixedWindowTitle = "Same"
        await start()
        await reply("click #3\ndone", thenSent: 2)
        session.reply("key return\ndone")
        await expectEnd(.error, .notCompleted, changed: .unknown, sent: 2)
    }

    // MARK: Your turn

    func testAConfirmOfTheModelEndsTheTaskBeforeTheStep() async {
        await start()
        session.reply("type \"Cześć\"\nconfirm \"Wysłać?\"\nclick #1\ndone")
        await expectEnd(.yourTurn, .confirmation, changed: .yes, sent: 1)
        XCTAssertEqual(executor.performed, [.type("Cześć")])
    }

    func testAQuestionOfTheRiskControlEndsTheTaskBeforeTheStep() async {
        perception.labels = [9: "Send"]
        await start()
        session.reply("click #9\ndone")
        await expectEnd(.yourTurn, .confirmation, changed: .no, sent: 1)
        XCTAssertEqual(executor.performed, [])
        XCTAssertEqual(executor.askedFirst, ["Click “Send” in Notatki."], "what is left goes along, for after the gates")
        XCTAssertEqual(controller.agentTask?.yourStep, "Click “Send” in Notatki.")
    }

    func testStopsOfTheRiskControl() async {
        for language in ResolvedInterfaceLanguage.allCases {
            for stop in ConsentStopReason.allCases {
                makeController()
                await start()
                executor.failNext = L10n.tr(stop.localizationKey, language: language) + "\nPart of the text is in."
                session.reply("type \"x\"\ndone")
                await expectEnd(.yourTurn, stop == .password ? .password : .confirmation, changed: .no, sent: 1, "\(stop) \(language)")
            }
        }
    }

    func testDoneWithTheCursorInAPasswordField() async {
        for text in ["click #3\ndone", "scroll down 3\ndone", "done"] {
            makeController()
            await start()
            executor.isFocusInPasswordField = true
            session.reply(text)
            await expectEnd(.yourTurn, .password, changed: text.hasPrefix("click") ? .unknown : .no, sent: 1, text)
        }
    }

    // MARK: Errors

    func testErrorsOfTheModel() async {
        let ends: [(String, () -> Void)] = [
            ("error", { self.session.push(.result(TurnResult(isError: true, subtype: "error", text: "boom"))) }),
            ("the process died", { self.session.isRunning = false; self.session.terminationHandler?("boom") }),
            ("another account", { self.session.accountHasChanged = true; self.session.push(.textDelta("click #1\n")) }),
        ]
        for (name, end) in ends {
            makeController()
            await start()
            end()
            await expectEnd(.error, .modelFailed, changed: .no, sent: 1, name)
        }
        makeController()
        session.startError = ClaudeSessionError.notRunning
        XCTAssertTrue(controller.startAgentTask("zadanie", app: notes))
        await expectEnd(.error, .modelFailed, changed: .no, sent: 0, "launch")
    }

    func testAModelThatStopsBeingReadyBeforeTheFirstMessage() async {
        perception.holdNext = true
        XCTAssertTrue(controller.startAgentTask("zadanie", app: notes))
        await waitUntil { perception.isHolding }
        controller.mayStartAI = { _ in false }
        perception.release()
        await expectEnd(.error, .modelFailed, changed: .no, sent: 0)
    }

    func testDeniedControlAndAnUnreadableScreen() async {
        await start()
        controller.executorDidRequirePermission(.accessibility(appName: "Notatki"))
        await expectEnd(.error, .appDenied, changed: .no, sent: 1)

        makeController()
        perception.screenRecordingAvailable = false
        await start()
        await reply("look screenshot\n", thenSent: 2) // the first request gets an answer
        session.reply("look screenshot\n")
        await expectEnd(.error, .screenUnreadable, changed: .no, sent: 2)
    }

    private let anHour = Date().addingTimeInterval(3600)
    private var planLimit: TurnResult {
        TurnResult(isError: true, subtype: "error", text: "limit", errorKind: .planLimit(resetsAt: anHour))
    }

    /// With a successor chosen, also one that takes over without asking.
    private func configureSuccessor(_ mode: HandoverMode) {
        let successor = HandoverSuccessor(providerID: "codex", modelID: "codex/gpt-6.3-astra", providerName: "Codex",
                                          modelDisplayName: "GPT-6.3 Astra")
        controller.handoverPolicy = { _ in HandoverPolicy(mode: mode, successor: successor) }
        controller.handoverSuccessorIdentity = { _ in
            HandoverIdentity(modelID: successor.modelID, connection: ConnectionIdentity(provider: "codex", accountRevision: 1),
                             accountMark: .codex(revision: 1, signedIn: true, uncertain: false))
        }
    }

    func testAPlanLimitEndsTheTaskAndNoSuccessorTakesOver() async {
        for mode in [HandoverMode.ask, .auto, .stop] {
            for comesWithASign in [false, true] {
                makeController()
                configureSuccessor(mode)
                await start()
                if comesWithASign {
                    session.push(.messageStart, .planLimitDetected)
                    XCTAssertEqual(controller.agentTask?.status.reason, .planLimit, "from the first sign")
                    controller.endAgentTask(.stopped) // almost at once: the first cause counts
                    XCTAssertEqual(controller.agentTask?.status.reason, .planLimit)
                    XCTAssertFalse(controller.phase.isBusy)
                    makeController()
                    configureSuccessor(mode)
                    await start()
                    session.push(.messageStart, .planLimitDetected, .textDelta("click #1\n"))
                }
                session.push(.result(planLimit))
                await expectEnd(.error, .planLimit, changed: .no, sent: 1, "\(mode) \(comesWithASign)")
                XCTAssertEqual(executor.performed, [])
                XCTAssertTrue(ui.handoverOffers.isEmpty)
                XCTAssertEqual(ui.handoverNotices, [])
                XCTAssertEqual(executor.handedOverCount, 0)
                XCTAssertNotNil(controller.activePlanLimit(for: .claude), "the date is kept for the next request")
                XCTAssertFalse(controller.startAgentTask("jeszcze raz", app: notes), "the limit is on")
                XCTAssertEqual(controller.agentTask?.status.reason, .planLimit)
            }
        }
    }

    func testTheExecutorHearsOfEveryEndOnce() async {
        let ends: [(String, () -> Void)] = [
            ("done", { self.session.reply("done") }),
            ("done after a check", { self.session.reply("click #3\ndone") }),
            ("the model's question", { self.session.reply("question \"Która?\"\n") }),
            ("the model gave up", { self.session.reply("blocked \"Nie da się\"\n") }),
            ("stopped", { self.controller.endAgentTask(.stopped) }),
            ("Stop on the Mac", { self.controller.stop() }),
            ("the model failed", { self.session.push(.result(TurnResult(isError: true, subtype: "error", text: "boom"))) }),
            ("the process died", { self.session.terminationHandler?("boom") }),
            ("the plan limit", { self.session.push(.result(self.planLimit)) }),
            ("a sign of the limit", { self.session.push(.planLimitDetected, .result(self.planLimit)) }),
            ("a sign of the limit, then a stop", { self.session.push(.planLimitDetected); self.controller.endAgentTask(.channelClosed) }),
            ("a password, then a stop", {
                self.controller.executorDidFail(.type("x"), error: ConsentGuard.stopMessage(for: .password))
                self.controller.endAgentTask(.channelClosed)
            }),
            ("a question", { self.session.reply("confirm \"Wysłać?\"\n") }),
            ("denied control", { self.controller.executorDidRequirePermission(.accessibility(appName: nil)) }),
        ]
        for (name, end) in ends {
            makeController()
            await start()
            XCTAssertEqual(executor.taskEndedCount, 0, name)
            end()
            await waitUntil(name) { !controller.phase.isBusy }
            controller.stop() // Once more, when it is over.
            XCTAssertEqual(executor.taskEndedCount, 1, name)
        }
    }

    // MARK: The limit's first sign, and the date after it

    private func startOnCodex() async {
        settings.model = "codex/gpt-6.3-astra"
        makeController()
        await start()
    }

    func testAClosedChannelRightAfterTheSignKeepsTheLimit() async {
        await startOnCodex()
        session.push(.messageStart, .planLimitDetected)
        XCTAssertEqual(controller.activePlanLimit(for: .codex)?.resetDateIsTrusted, false, "known at once, the date not yet")
        controller.endAgentTask(.channelClosed)
        await expectEnd(.error, .planLimit, changed: .no, sent: 1)
        XCTAssertFalse(controller.startAgentTask("jeszcze raz", app: notes))
        XCTAssertEqual(session.interrupts, 0, "that turn is over, and an interrupt would lose the date")

        session.push(.result(planLimit))
        let limit = controller.activePlanLimit(for: .codex)
        XCTAssertEqual(limit?.resetDateIsTrusted, true)
        XCTAssertEqual(limit?.resetsAt, anHour)
        XCTAssertFalse(controller.startAgentTask("jeszcze raz", app: notes))
        XCTAssertEqual(session.sent.count, 1)
    }

    func testTheUsersOwnTaskDoesNotWaitForTheDate() async {
        settings.instantCommands = false
        await startOnCodex()
        session.push(.messageStart, .planLimitDetected)
        controller.submit("moje", source: .typed)
        XCTAssertEqual(session.interrupts, 1)
        await waitUntil { session.sent.count == 2 }
        XCTAssertEqual(session.restarts, 1, "the old process cannot send a result to the new conversation")
        session.reply("done")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(ui.errors, [])
        XCTAssertNotNil(controller.activePlanLimit(for: .codex))
    }

    func testALimitOfAnUncertainAccountIsNotKept() async {
        await startOnCodex()
        controller.handoverPrimaryAccountMark = { _ in .codex(revision: 1, signedIn: true, uncertain: true) }
        session.push(.messageStart, .planLimitDetected)
        controller.endAgentTask(.channelClosed)
        session.push(.result(planLimit))
        XCTAssertEqual(controller.agentTask?.status.reason, .planLimit)
        XCTAssertNil(controller.activePlanLimit(for: .codex))
    }

    func testNothingIsShownAfterTheEnd() async {
        for before in ["", "say \"Zaczę"] {
            await startOnCodex()
            session.push(.messageStart)
            if !before.isEmpty { session.push(.textDelta(before)) }
            XCTAssertEqual(ui.preview, before.isEmpty ? nil : "Zaczę")
            session.push(.planLimitDetected)
            XCTAssertNil(ui.preview, "a half-written answer goes")
            session.push(.textDelta("te słowa\"\nsay \"późne\"\n"), .messageStop, .assistant(text: "say \"późne\"", synthetic: false))
            XCTAssertNil(ui.preview)
            session.push(.result(planLimit))
            await expectEnd(.error, .planLimit, changed: .no, sent: 1)
            XCTAssertEqual(ui.said, [])
            XCTAssertEqual(controller.activePlanLimit(for: .codex)?.resetsAt, anHour, "the date still counts")
        }
    }

    func testADoneThatWasOnlyWrittenDoesNotOutrunAStop() async {
        await start()
        session.push(.messageStart, .textDelta("done\n"))
        controller.endAgentTask(.stopped)
        session.push(.messageStop, .result(.ok))
        await expectEnd(.interrupted, .stopped, changed: .no, sent: 1)
    }

    func testAnEarlySignOfTheLimitIsTheEndWhateverComesNext() async {
        await start()
        session.push(.messageStart, .planLimitDetected)
        session.reply("click #1\nlook\n")
        await expectEnd(.error, .planLimit, changed: .no, sent: 1)
        XCTAssertEqual(executor.performed, [])
    }

    // MARK: Ends from outside

    func testEndsFromOutsideTheLoop() async {
        let outside: [AgentTaskReason] = [.stopped, .channelClosed, .agentGone, .userActive, .macLocked, .accessEnded, .appLeft,
                                          .timeLimit, .appFailed, .appDenied]
        for reason in outside {
            makeController()
            await start()
            session.push(.messageStart, .textDelta("click #1\n"))
            await executor.drain()
            controller.endAgentTask(reason)
            XCTAssertFalse(controller.phase.isBusy, "at once")
            session.push(.textDelta("click #2\n"), .messageStop, .result(.ok)) // a late reply runs nothing
            await expectEnd(reason.state, reason, changed: .unknown, sent: 1, reason.rawValue)
            XCTAssertEqual(executor.performed.count, 1, reason.rawValue)
            for later in outside { controller.endAgentTask(later) }
            XCTAssertEqual(controller.agentTask?.status.reason, reason, "the end doesn't change any more")
        }
    }

    func testTheUserAtTheMacEndsTheTask() async {
        await start()
        controller.stop()
        await expectEnd(.interrupted, .userActive, changed: .no, sent: 1, "Stop")

        makeController()
        await start()
        controller.userTookOver()
        await expectEnd(.interrupted, .userActive, changed: .no, sent: 1, "the mouse")
        XCTAssertFalse(executor.isPaused)
        controller.userResumed()
        await settle()
        XCTAssertEqual(session.sent.count, 1, "and it doesn't go on")

        makeController()
        await start()
        controller.newConversation()
        await expectEnd(.interrupted, .userActive, changed: .no, sent: 1, "a new conversation")
    }

    func testTheUsersOwnWordsEndItAndStartTheirOwnTask() async {
        settings.instantCommands = false
        await start("polecenie agenta")
        controller.submit("moje zadanie", source: .voice)
        XCTAssertEqual(controller.agentTask?.status.reason, .userActive)
        XCTAssertFalse(controller.isAgentTask)
        XCTAssertEqual(executor.begun, .own)
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts[1].hasSuffix("<user>moje zadanie</user>"), "a task of its own, not a steer")
        XCTAssertEqual(session.restarts, 1, "the old process cannot send a result to the new conversation")
        ui.confirmAnswer = true
        session.reply("confirm \"Wysłać?\"\ndone")
        await waitUntil { controller.phase == .idle }
        XCTAssertEqual(ui.questions, ["Wysłać?"], "the user's own task asks as always")
        XCTAssertEqual(controller.agentTask?.status.reason, .userActive)
    }

    // MARK: Two causes at almost the same time

    func testAStopWhileTheDoneIsStillChecked() async {
        await start()
        perception.holdNext = true
        session.reply("click #3\ndone")
        await waitUntil { perception.isHolding }
        controller.endAgentTask(.stopped)
        perception.release()
        await expectEnd(.interrupted, .stopped, changed: .unknown, sent: 1)
    }

    func testAStopBeforeTheLastCommandsRan() async {
        await start()
        session.reply("done") // The loop drains the queue first.
        controller.endAgentTask(.channelClosed)
        await expectEnd(.interrupted, .channelClosed, changed: .no, sent: 1)
    }

    func testAStopRightAfterTheEnd() async {
        await start()
        controller.onPhaseChange = { [unowned self] phase in
            if phase == .idle { self.controller.endAgentTask(.stopped); self.controller.stop() }
        }
        session.reply("done")
        await expectEnd(.done, nil, changed: .no, sent: 1)
    }

    func testAStopWhileTheQuestionComesUp() async {
        await start()
        controller.endAgentTask(.stopped)
        let approved = await controller.executorNeedsConfirmation("Wysłać?")
        XCTAssertFalse(approved)
        await expectEnd(.interrupted, .stopped, changed: .no, sent: 1)
    }

    // MARK: Starting

    func testTheWordsGoToTheModelOnly() async {
        await start("open Safari") // An instant command, in the user's own task.
        XCTAssertEqual(executor.enqueued, [])
        XCTAssertTrue(session.sentTexts[0].hasSuffix("<user>open Safari</user>"))
        XCTAssertEqual(executor.begun, .fromAgent(app: notes))
    }

    func testARefusedStartChangesNothing() async {
        XCTAssertFalse(controller.startAgentTask("  ", app: notes))
        executor.canRunAgentTasks = false
        XCTAssertFalse(controller.startAgentTask("zadanie", app: notes), "an executor without gates")
        executor.canRunAgentTasks = true
        controller.mayStartAI = { _ in false }
        XCTAssertFalse(controller.startAgentTask("zadanie", app: notes), "no model may start")
        controller.mayStartAI = { _ in true }
        XCTAssertNil(controller.agentTask)
        XCTAssertNil(executor.begun)

        settings.instantCommands = false
        controller.submit("moje", source: .typed)
        await waitUntil { session.sent.count == 1 }
        XCTAssertFalse(controller.startAgentTask("zadanie", app: notes), "busy")
        controller.endAgentTask(.stopped)
        XCTAssertTrue(controller.phase.isBusy, "only an agent's task ends that way")
        XCTAssertFalse(controller.isAgentTask)
        controller.stop()
        XCTAssertNil(controller.agentTask)
    }
}

extension AgentTaskTests {
    func testStopBeforeFirstLookNeverObserves() async {
        XCTAssertTrue(controller.startAgentTask("read", app: notes))
        controller.endAgentTask(.stopped)
        await expectEnd(.interrupted, .stopped, changed: .no, sent: 0)
        XCTAssertEqual(perception.calls, [])
    }

    func testStaleOrCancelledLookNeverObserves() async {
        let gen = controller.generation
        _ = await controller.observeOnce(settings, modelAsked: true, generation: gen - 1)
        let look = Task { await controller.observeOnce(settings, modelAsked: false, generation: gen) }
        look.cancel()
        let result = await look.value
        XCTAssertNil(result)
        XCTAssertEqual(perception.calls, [])
    }
}
