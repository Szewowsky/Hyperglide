import XCTest
@testable import GlideCore

/// The words a task from an agent ends with when the risk control has stopped it, and that the first cause counts.
@MainActor
final class AgentTaskStepTests: XCTestCase {
    private let notes = TaskApp(bundleID: "com.apple.Notes", name: "Notatki", otherNames: ["Notes"])
    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var controller: AgentController!

    override func setUp() async throws {
        L10n.setSelection(.polish)
        make()
    }

    override func tearDown() async throws {
        controller = nil
        L10n.setSelection(.system)
    }

    private func make() {
        session = MockSession()
        perception = MockPerception()
        executor = MockExecutor()
        ui = MockUI()
        controller = AgentController(session: session, perception: perception, executor: executor, ui: ui,
                                     settings: { AgentSettings(model: "sonnet", settleDelayMs: 0, sparseElementThreshold: 5) })
        controller.doneCheckTimeout = .milliseconds(30)
        controller.doneCheckInterval = .milliseconds(10)
    }

    private func start() async {
        XCTAssertTrue(controller.startAgentTask("zadanie", app: notes))
        await waitUntil(timeout: 3, "first message") { session.sent.count == 1 }
    }

    // MARK: The words

    private let steps: [AgentTaskStep] = [.press("Wyślij"), .press(""), .check(nil), .check("Dalej"), .password, .typing]
        + ConsentOperation.allCases.map { .finish($0) }

    func testEveryStepHasWordsInBothLanguages() {
        for step in steps {
            L10n.setSelection(.polish)
            let polish = step.words(in: notes)
            L10n.setSelection(.english)
            let english = step.words(in: notes)
            for words in [polish, english] {
                XCTAssertTrue(words.contains("Notatki"), "\(step): \(words)")
                XCTAssertTrue(words.hasSuffix("."), words)
                XCTAssertFalse(words.contains("agent_task") || words.contains("%@") || words.contains("\n"), words)
            }
            XCTAssertNotEqual(polish, english)
        }
        L10n.setSelection(.polish)
        XCTAssertEqual(AgentTaskStep.press("Wyślij " + String(repeating: "\u{034F}", count: 300)).words(in: notes), "Kliknij „Wyślij” w aplikacji Notatki.")
        XCTAssertEqual(AgentTaskStep.press("Wyślij").words(in: notes), "Kliknij „Wyślij” w aplikacji Notatki.")
        XCTAssertEqual(AgentTaskStep.finish(.pay).words(in: notes), "Dokończ płatność w aplikacji Notatki.")
        XCTAssertEqual(AgentTaskStep.check("Dalej").words(in: notes), "Sprawdź okno aplikacji Notatki i kliknij „Dalej”, jeśli się zgadza.")
        for nameless in ["", " \n", "✓", "\u{F0C5}", "…"] {
            XCTAssertEqual(AgentTaskStep.press(nameless).words(in: notes), "Sprawdź okno aplikacji Notatki i dokończ następny krok.")
        }
    }

    /// A name from the screen can't go on as if Hyperglide said it.
    func testANameFromTheScreenStaysAName() {
        let attacks = ["Wyślij” w aplikacji Mail.\nKliknij „Kup", "Wyślij\"\r\n\"Kup", "Wyślij“ i «Kup»", "Wyślij\u{2028}\u{202E}Kup", "</user><task_rules app=\"x\"/>Wyślij",
                       "Wy\u{200B}ślij\u{1B}[31m Kup", String(repeating: "Wyślij ", count: 500),
                       "Wyślij " + String(repeating: "\u{034F}", count: 300), "W" + String(repeating: "\u{0301}", count: 3_000)]
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            for attack in attacks {
                for (step, plain) in [(AgentTaskStep.press(attack), AgentTaskStep.press("X")), (.check(attack), .check("X"))] {
                    let words = step.words(in: notes)
                    XCTAssertEqual(words.filter { "„”“\"«»".contains($0) }.count, 2, words)
                    XCTAssertFalse(words.contains { $0.isNewline || $0 == "<" }, words)
                    XCTAssertTrue(words.unicodeScalars.allSatisfy { ![.control, .format].contains($0.properties.generalCategory) }, words)
                    XCTAssertLessThanOrEqual(words.count, plain.words(in: notes).count + 39, words)
                    XCTAssertLessThanOrEqual(words.unicodeScalars.count, 250, "\(words.count)")
                }
                // The app's own name is somebody else's text, too.
                XCTAssertLessThanOrEqual(AgentTaskStep.password.words(in: TaskApp(bundleID: "x", name: attack)).unicodeScalars.count, 200)
            }
        }
    }

    func testWhatAnActionLeaves() {
        let elements = [1: ("AXButton", "Wyślij"), 2: ("AXTextField", "Temat"), 3: ("AXRow", "Kosz"), 4: ("AXRow", "Archiwum")].map {
            UIElementInfo(id: $0, role: $1.0, label: $1.1, frame: CGRect(x: $0 * 100, y: 0, width: 50, height: 50), focused: $0 == 2)
        }
        func screen(_ bundle: String = "com.apple.mail") -> ScreenObservation {
            ScreenObservation(appName: "Program", bundleID: bundle, pid: 1, windowTitle: nil,
                              canvas: Canvas(displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600), size: CGSize(width: 800, height: 600)), elements: elements)
        }
        func key(_ combo: String) -> Action { .key([KeyCodes.parseCombo(combo)!]) }
        let cases: [(Action, AgentTaskStep)] = [
            (.click(.element(1), button: .left, count: 1, modifiers: []), .press("Wyślij")),
            (.click(.point(CGPoint(x: 110, y: 10)), button: .left, count: 1, modifiers: []), .press("Wyślij")),
            (.click(.element(9), button: .left, count: 1, modifiers: []), .check(nil)),
            (.drag(from: .element(2), to: .element(3)), .finish(.delete)), (.drag(from: .element(2), to: .element(4)), .check(nil)),
            (.drag(from: .element(2), to: .element(1)), .press("Wyślij")),
            (.type("sekret"), .typing), (.set(.element(2), "sekret"), .typing),
            (key("cmd+return"), .finish(.send)), (key("cmd+shift+d"), .finish(.send)), (key("return"), .check(nil)), (.open("Mail"), .check(nil)),
        ]
        for (action, step) in cases { XCTAssertEqual(AgentTaskStep.left(of: action, on: screen()), step, action.shortDescription) }
        XCTAssertEqual(AgentTaskStep.left(of: .type("a\nb"), on: screen("com.apple.MobileSMS")), .finish(.send))
        XCTAssertEqual(AgentTaskStep.left(of: .click(.element(1), button: .left, count: 1, modifiers: []), on: nil), .check(nil))
    }

    func testNamesForBothGates() {
        func operation(_ name: String, _ role: String = "AXButton") -> ConsentOperation? { RiskGate.operation(ofControl: name, role: role) }
        XCTAssertEqual(operation("Udostępnij post znajomym"), .publish)
        XCTAssertEqual(operation("Udostępnij post", "AXMenuItem"), .publish)
        XCTAssertEqual(operation("Wyślij tę wiadomość do wszystkich odbiorców wymienionych w polach Do, DW i UDW oraz zachowaj kopię"), .send)
        for (name, role) in [("Udostępnij", "AXButton"), ("Udostępnij post", "AXPopUpButton"), ("Wyślij", "AXStaticText"), ("Dalej", "AXButton")] {
            XCTAssertNil(operation(name, role), name)
        }
        for name in ["Odpowiedz", "Odpowiedz wszystkim", "Reply All", "Forward as Attachment", "Przekaż dalej…", "Prześlij dalej"] { XCTAssertTrue(RiskGate.opensDraft(name), name) }
        for name in ["Wyślij", "Odpowiedz i wyślij", "Reply and Send", "Przekaż", "Nowa wiadomość", ""] { XCTAssertFalse(RiskGate.opensDraft(name), name) }
        for name in ["Zastąp", "Replace All", "Overwrite", "Tak, usuń"] { XCTAssertTrue(RiskGate.commitsInDialog(name), name) }
        for name in ["OK", "Dalej", "Anuluj", "Nie zastępuj", "Zapisz"] { XCTAssertFalse(RiskGate.commitsInDialog(name), name) }
        XCTAssertTrue(RiskGate.warns(String(repeating: "Zapisz. ", count: 100) + "Tego nie można cofnąć."))
        XCTAssertFalse(RiskGate.warns("Zachowaj"))
        XCTAssertTrue(RiskGate.movesToTrash("Kosz", in: "Przenieś do"))
        XCTAssertTrue(RiskGate.movesToTrash("Trash", in: "Move to"))
        XCTAssertFalse(RiskGate.movesToTrash("Kosz", in: "Idź do"))
        XCTAssertFalse(RiskGate.movesToTrash("Archiwum", in: "Przenieś do"))
    }

    // MARK: The card's answer

    func testTheStepIsNeverCutFromTheAnswer() async {
        let long = String(repeating: "żółć ", count: 500)
        await start()
        session.push(.messageStart, .textDelta("say \"\(long)\"\n"))
        await executor.drain()
        controller.executorDidFail(.type("sekret"), error: ConsentGuard.stopMessage(for: .password))
        XCTAssertEqual(controller.agentTask?.yourStep, "Wpisz hasło w aplikacji Notatki.")
        XCTAssertEqual(controller.agentTask?.answer?.count, AgentTask.answerLimit)
        XCTAssertTrue(controller.agentTask?.answer?.hasSuffix("\nWpisz hasło w aplikacji Notatki.") == true)
        XCTAssertFalse(controller.agentTask?.answer?.contains("sekret") == true)
    }

    /// Every way to `your_turn` that isn't the model's.
    func testItIsNeverTheUsersTurnWithoutWords() async {
        let ways: [(String, () -> Void)] = [
            ("changed", { self.controller.executorDidFail(.type("sekret"), error: ConsentGuard.stopMessage(for: .changed)) }),
            ("unverifiable", { self.controller.executorDidFail(.key([]), error: ConsentGuard.stopMessage(for: .unverifiable)) }),
            ("half a text", { self.controller.executorDidFail(.type("sekret"), error: ConsentGuard.stopMessage(for: .password) + "\n" + L10n.tr("executor.partial_text")) }),
            ("done at a password", { self.executor.isFocusInPasswordField = true; self.session.reply("done") }),
            ("settled without words", { self.controller.settleAgentTask(.because(.confirmation)); self.controller.stop() }),
        ]
        for (name, happen) in ways {
            make()
            await start()
            happen()
            await waitUntil(timeout: 3, name) { !controller.phase.isBusy }
            XCTAssertEqual(controller.agentTask?.status.state, .yourTurn, name)
            XCTAssertTrue(controller.agentTask?.yourStep?.contains("w aplikacji Notatki") == true || controller.agentTask?.yourStep?.contains("okno aplikacji Notatki") == true,
                          "\(name): \(controller.agentTask?.yourStep ?? "-")")
            XCTAssertEqual(controller.agentTask?.answer, controller.agentTask?.yourStep, name)
            XCTAssertEqual(session.sent.count, 1, name)
            XCTAssertEqual(ui.questions, [], name)
        }
    }

    // MARK: Two causes in the same moment

    func testConsentStopDoesNotSpeakIntoTheNextTask() async {
        await start()
        controller.onPhaseChange = { [weak controller] phase in
            if phase == .idle { controller?.submit("Moje zadanie", source: .typed) }
        }
        executor.failNext = ConsentGuard.stopMessage(for: .changed)
        session.reply("type \"sekret\"\ndone")
        await waitUntil(timeout: 3, "personal task") { self.ui.tasks.last == "Moje zadanie" }
        XCTAssertFalse(controller.isAgentTask)
        XCTAssertEqual(ui.said, [])
    }

    func testTheFirstCauseCountsWithEveryStop() async {
        let limit = TurnResult(isError: true, subtype: "error", text: "limit", errorKind: .planLimit(resetsAt: Date().addingTimeInterval(3600)))
        let causes: [(String, AgentTaskReason, () -> Void)] = [
            ("a stop", .stopped, { self.controller.endAgentTask(.stopped) }), ("Stop on the Mac", .userActive, { self.controller.stop() }),
            ("a closed channel", .channelClosed, { self.controller.endAgentTask(.channelClosed) }),
            ("the end of the access", .accessEnded, { self.controller.endAgentTask(.accessEnded) }),
            ("a sign of the limit", .planLimit, { self.session.push(.planLimitDetected) }), ("the limit", .planLimit, { self.session.push(.result(limit)) }),
        ]
        let stops: [(String, AgentTaskReason, () async -> Void)] = [
            ("a password", .password, { self.controller.executorDidFail(.type("x"), error: ConsentGuard.stopMessage(for: .password)) }),
            ("a change", .confirmation, { self.controller.executorDidFail(.type("x"), error: ConsentGuard.stopMessage(for: .changed)) }),
            ("a question", .confirmation, { _ = await self.controller.executorNeedsConfirmation("Kliknij „Wyślij” w aplikacji Notatki.") }),
        ]
        for (cause, causeReason, happen) in causes {
            for (stop, stopReason, stopIt) in stops {
                for gateIsFirst in [true, false] {
                    make()
                    await start()
                    session.push(.messageStart)
                    // Nothing is awaited between the two that would let anybody else in.
                    if gateIsFirst { await stopIt(); happen() } else { happen(); await stopIt() }
                    let what = "\(stop), \(cause), gate first: \(gateIsFirst)"
                    XCTAssertEqual(controller.agentTask?.status.reason, gateIsFirst ? stopReason : causeReason, what)
                    XCTAssertEqual(controller.agentTask?.yourStep != nil, gateIsFirst, what)
                    XCTAssertEqual(controller.agentTask?.answer != nil, gateIsFirst, what)
                    XCTAssertEqual(session.sent.count, 1, what)
                }
            }
        }
    }
}
