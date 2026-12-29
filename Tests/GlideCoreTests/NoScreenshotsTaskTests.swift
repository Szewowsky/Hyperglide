import XCTest
@testable import GlideCore

/// The loop when “No screenshots” keeps the app in front out of pictures, or a switch changes while it looks.
@MainActor
final class NoScreenshotsTaskTests: XCTestCase {
    private let session = MockSession()
    private let perception = MockPerception()
    private let executor = MockExecutor()
    private let ui = MockUI()
    private var settings = AgentSettings(model: "sonnet", screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 1, instantCommands: false)
    private var controller: AgentController!
    private var version: UInt64 = 0

    override func setUp() async throws {
        L10n.setSelection(.english)
        perception.appName = "Messages"
        controller = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                     settings: { [unowned self] in self.settings })
        controller.settleRechecks = [.milliseconds(5)]
        controller.settleQuiet = .milliseconds(5)
        controller.settleCap = .milliseconds(20)
        controller.doneCheckTimeout = .milliseconds(30)
        controller.doneCheckInterval = .milliseconds(10)
        controller.screenshotRulesVersion = { [unowned self] in self.version }
    }

    override func tearDown() async throws {
        controller = nil
        L10n.setSelection(.system)
    }

    /// The app is kept out of pictures: the perception layer gives none.
    private func keepOut(_ isOut: Bool = true) {
        controller.ownTaskAllowsScreenshots = { _ in !isOut }
        perception.givesPictures = !isOut
    }

    private func start() async {
        controller.submit("zadanie", source: .typed)
        await waitUntil(timeout: 3, "first message") { session.sent.count == 1 }
    }

    private func reply(_ text: String, thenSent count: Int) async {
        session.reply(text)
        await waitUntil(timeout: 3, "message \(count) after \(text)") { session.sent.count == count || !controller.phase.isBusy }
        XCTAssertEqual(session.sent.count, count, "after \(text)")
    }

    func testTheUsersOwnTaskEndsAtTheSecondRequest() async {
        for policy in [ScreenshotPolicy.auto, .always, .never] {
            settings.screenshotPolicy = policy
            for recording in [true, false] { // Asking for a permission would not bring the picture either.
                perception.screenRecordingAvailable = recording
                keepOut()
                let before = session.sent.count, said = ui.said.count
                controller.submit("zadanie", source: .typed)
                await waitUntil(timeout: 3) { session.sent.count == before + 1 }
                await reply("click #3\nlook screenshot\n", thenSent: before + 2)
                let answer = session.sentTexts.last ?? ""
                XCTAssertTrue(answer.contains("There is no screenshot of Messages, and there won't be one"), answer)
                XCTAssertTrue(session.sentTexts[before].contains("#3 "), "the elements are there as always")
                await reply("click #3\nlook\n", thenSent: before + 3)
                XCTAssertTrue((session.sentTexts.last ?? "").hasSuffix("</screen>\n\nContinue the task. Reply with commands only."), "told once")
                session.reply("look screenshot\n")
                await waitUntil(timeout: 3, "the end") { !controller.phase.isBusy }
                await settle()
                XCTAssertEqual(session.sent.count, before + 3)
                XCTAssertEqual(ui.said.count, said + 1)
                XCTAssertEqual(ui.said.last, L10n.format("agent.screenshots.kept_out", "Messages"))
                XCTAssertTrue(ui.missingPermissions.isEmpty)
                XCTAssertTrue(session.sent.allSatisfy { $0.image == nil })
                XCTAssertNil(controller.agentTask)
            }
        }
    }

    func testRequestsInOtherAppsAndWithScreenshotsOffDoNotCount() async {
        await start()
        for turn in 2...4 { await reply("look screenshot\n", thenSent: turn) }
        XCTAssertTrue(session.sent.dropFirst().allSatisfy { $0.image != nil })
        settings.screenshotPolicy = .never
        for turn in 5...7 { await reply("look screenshot\n", thenSent: turn) }
        XCTAssertEqual(ui.said, [], "as always with screenshots off")
        controller.stop()
    }

    /// One refusal, then an ordinary app: with screenshots off its missing pictures say nothing about the protected one.
    func testAnOrdinaryAppAfterARefusalDoesNotEndTheTask() async {
        settings.screenshotPolicy = .never
        keepOut()
        await start()
        await reply("look screenshot\n", thenSent: 2)
        XCTAssertTrue((session.sentTexts.last ?? "").contains("There is no screenshot of Messages"))
        keepOut(false)
        perception.appName = "Notes"
        for turn in 3...6 {
            await reply("look screenshot\n", thenSent: turn)
            XCTAssertTrue((session.sentTexts.last ?? "").hasSuffix("</screen>\n\nContinue the task. Reply with commands only."), "\(turn)")
        }
        XCTAssertEqual(ui.said, [])
        keepOut()
        perception.appName = "Messages"
        session.reply("look screenshot\n")
        await waitUntil(timeout: 3, "the end") { !controller.phase.isBusy }
        XCTAssertEqual(session.sent.count, 6)
        XCTAssertEqual(ui.said, [L10n.format("agent.screenshots.kept_out", "Messages")], "the second request for the same app")
    }

    /// An agent's task that first opens its app: what counts is the switch at the first look, not at the start.
    func testAnAgentsTaskThatOpensItsAppFirst() async {
        settings.screenshotPolicy = .always
        var ended: [AgentTask] = []
        controller.onAgentTaskEnd = { ended.append($0) }
        let app = TaskApp(bundleID: "com.apple.MobileSMS", name: "Messages")
        for isProtected in [true, false] {
            let before = session.sent.count, gate = AsyncGate()
            var isOpening = false
            keepOut(!isProtected)
            controller.agentTaskAllowsScreenshots = { _ in !isProtected }
            XCTAssertTrue(controller.startAgentTask("zadanie", app: app) {
                isOpening = true
                await gate.wait()
                return nil
            })
            await waitUntil(timeout: 3) { isOpening }
            version += 1 // The user changes the switch while the app opens.
            keepOut(isProtected)
            let looks = perception.calls.count
            if !isProtected { changeDuringEveryLook() }
            gate.open()
            await waitUntil(timeout: 3) { session.sent.count == before + 1 }
            XCTAssertEqual(perception.calls.count, looks + (isProtected ? 1 : 2), "a change before the first look needs no second one")
            XCTAssertNil(session.sent.last?.image)
            XCTAssertTrue((session.sentTexts.last ?? "").hasPrefix("<task_rules app=\"Messages\" images=\"\(isProtected ? "no" : "yes")\"/>"))
            if isProtected {
                await reply("look screenshot\n", thenSent: before + 2)
                XCTAssertTrue((session.sentTexts.last ?? "").contains("no screenshots in this task"))
                session.reply("look screenshot\n")
                await waitUntil(timeout: 3, "the end") { !controller.phase.isBusy }
                XCTAssertEqual(session.sent.count, before + 2)
                XCTAssertEqual(ended.map(\.status.reason), [.screenUnreadable])
                XCTAssertNil(controller.agentTask)
            } else {
                await reply("look screenshot\n", thenSent: before + 2)
                XCTAssertFalse((session.sentTexts.last ?? "").contains("no screenshots in this task"), "the refusal of the last task is forgotten")
                perception.windowTitleForCall = nil
                await reply("look screenshot\n", thenSent: before + 3)
                XCTAssertNotNil(session.sent.last?.image)
                controller.endAgentTask(.stopped)
                XCTAssertEqual(ended.map(\.status.reason), [.screenUnreadable, .stopped])
            }
        }
        XCTAssertEqual(ui.said, [])
    }

    /// The picture is ready and nothing has gone out yet.
    func testAPictureFromBeforeTheChangeIsNotSent() async {
        settings.screenshotPolicy = .always
        for isAgents in [false, true] {
            keepOut(false)
            controller.agentTaskAllowsScreenshots = { _ in true }
            let before = session.sent.count
            perception.holdNext = true
            if isAgents {
                XCTAssertTrue(controller.startAgentTask("zadanie", app: TaskApp(bundleID: "com.apple.MobileSMS", name: "Messages")))
            } else {
                controller.submit("zadanie", source: .typed)
            }
            await waitUntil(timeout: 3) { perception.isHolding }
            let looks = perception.calls.count
            version += 1
            keepOut()
            controller.agentTaskAllowsScreenshots = { _ in false }
            perception.release()
            await waitUntil(timeout: 3) { session.sent.count == before + 1 }
            XCTAssertEqual(perception.calls.count, looks + 1, "it looked again")
            XCTAssertNil(session.sent.last?.image)
            XCTAssertFalse((session.sentTexts.last ?? "").contains("screenshot: attached"))
            controller.stop()
            await settle()
        }
    }

    /// The same after a step, while the loop waits for its effect.
    func testAChangeWhileTheScreenSettles() async {
        settings.screenshotPolicy = .always
        perception.fixedWindowTitle = "Same"
        perception.singlePassScreenshotIf = true
        controller.settleRechecks = [.milliseconds(250)]
        controller.settleCap = .milliseconds(250) // The look at 250 ms is the last one.
        await start()
        let looks = perception.calls.count
        session.reply("click #3\n")
        await waitUntil(timeout: 3) { perception.calls.count == looks + 1 }
        perception.holdNext = true
        await waitUntil(timeout: 3, "the look at the effect") { perception.isHolding }
        version += 1
        keepOut()
        perception.release()
        await waitUntil(timeout: 3) { session.sent.count == 2 }
        XCTAssertNil(session.sent.last?.image)
        XCTAssertEqual(executor.performed.count, 1, "the step isn't repeated")
        controller.stop()
    }

    /// A switch that changes during every look. It stops at some point, or a loop without a limit would never end the test.
    private func changeDuringEveryLook() {
        let first = perception.calls.count
        perception.windowTitleForCall = { [unowned self] call in
            if call < first + 40 { version += 1 }
            return "Window \(call)"
        }
    }

    func testItLooksAgainOnlyOnce() async {
        settings.screenshotPolicy = .always
        for isAgents in [false, true] {
            let before = session.sent.count, looks = perception.calls.count
            changeDuringEveryLook()
            if isAgents {
                XCTAssertTrue(controller.startAgentTask("zadanie", app: TaskApp(bundleID: "com.apple.MobileSMS", name: "Messages")))
            } else {
                controller.submit("zadanie", source: .typed)
            }
            await waitUntil(timeout: 3) { session.sent.count == before + 1 }
            XCTAssertEqual(perception.calls.count, looks + 2)
            XCTAssertNil(session.sent.last?.image, "neither look counts")
            // Asked for twice, and both times the switches changed: that is no picture that won't come.
            for turn in 2...3 {
                changeDuringEveryLook()
                await reply("look screenshot\n", thenSent: before + turn)
                XCTAssertNil(session.sent.last?.image)
                XCTAssertFalse((session.sentTexts.last ?? "").contains("won't be"), "\(isAgents)")
            }
            perception.windowTitleForCall = nil
            await reply("look screenshot\n", thenSent: before + 4)
            XCTAssertNotNil(session.sent.last?.image)
            controller.stop()
            session.push(.result(.interrupted)) // What the stopped turn still owes.
            await settle()
        }
    }

    func testAStopDuringTheSecondLookSendsNothing() async {
        settings.screenshotPolicy = .always
        perception.holdNext = true
        controller.submit("zadanie", source: .typed)
        await waitUntil(timeout: 3) { perception.isHolding }
        version += 1
        perception.release()
        perception.holdNext = true
        await waitUntil(timeout: 3) { perception.isHolding }
        controller.stop()
        perception.release()
        await settle()
        XCTAssertEqual(session.sent.count, 0)
    }

    func testAnUnrelatedChangeDuringARequestDoesNotCountAgainstIt() async {
        await start()
        for turn in 2...3 {
            perception.holdNext = true
            session.reply("look screenshot\n")
            await waitUntil(timeout: 3) { perception.isHolding }
            version += 1
            perception.release()
            await waitUntil(timeout: 3) { session.sent.count == turn }
            XCTAssertNotNil(session.sent.last?.image, "the picture under the new rules")
        }
        controller.stop()
    }
}
