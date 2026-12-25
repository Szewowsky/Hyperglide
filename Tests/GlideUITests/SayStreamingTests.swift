import CoreGraphics
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// A reply streaming into the real command bar (offscreen) through the real agent loop: what is on show while
/// the model is still writing, and what the conversation holds afterwards.
@MainActor
final class SayStreamingTests: XCTestCase {
    private final class Session: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        private(set) var sent = 0
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent += 1 }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
        func push(_ events: ClaudeEvent...) { for event in events { eventHandler?(event) } }
    }

    private final class Screen: Perceiving {
        private var looks = 0
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            looks += 1
            let elements = (1...20).map {
                UIElementInfo(id: $0, role: "AXButton", label: "Button \($0)",
                              frame: CGRect(x: 20, y: CGFloat(30 * $0), width: 40, height: 20))
            }
            return ScreenObservation(appName: "TestApp", windowTitle: looks == 1 ? "Before" : "After", canvas: .unknown,
                                     elements: elements, screenshotJPEG: nil, accessibilityAvailable: true,
                                     screenRecordingAvailable: false)
        }
    }

    /// Like the app's executor: a worker task runs the queue in order. Commands that touch the UI can be held back.
    private final class Executor: ActionExecuting {
        func modelHandedOver() {}
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        var holdsUI = false
        private var queue: [Action] = []
        private var worker: Task<Void, Never>?
        var isIdle: Bool { worker == nil && queue.isEmpty }

        func enqueue(_ action: Action) {
            queue.append(action)
            guard worker == nil else { return }
            worker = Task { [weak self] in
                while let self, !Task.isCancelled, let action = self.queue.first {
                    if action.touchesUI, self.holdsUI {
                        try? await Task.sleep(for: .milliseconds(2))
                        continue
                    }
                    self.queue.removeFirst()
                    self.delegate?.executorWillPerform(action, description: action.shortDescription)
                    if case let .say(text) = action { self.delegate?.executorDidSay(text) }
                }
                if !Task.isCancelled { self?.worker = nil }
            }
        }

        func drain() async {
            while !isIdle { try? await Task.sleep(for: .milliseconds(1)) }
        }

        func cancelAll() {
            queue.removeAll()
            worker?.cancel()
            worker = nil
        }

        func takeFeedback() -> [String] { [] }
    }

    private var suite = ""
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var session: Session!
    private var executor: Executor!
    private var controller: AgentController!
    private var model: CommandPanelModel { panel.model }

    override func setUp() async throws {
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.say-\(UUID().uuidString)"
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        build()
    }

    private func build() {
        panel = CommandPanelController(settings: settings, offscreen: true)
        session = Session()
        executor = Executor()
        let ui = AgentUIFanout(panel: panel, speaker: ReplySpeaker(settings: settings), isVoiceCaptureActive: { false })
        controller = AgentController(session: session, perception: Screen(), executor: executor, ui: ui, settings: {
            AgentSettings(settleDelayMs: 0, sparseElementThreshold: 5, instantCommands: false)
        })
        retainedUI = ui
    }
    private var retainedUI: AgentUIFanout?

    override func tearDown() async throws {
        panel.hide()
        controller = nil
        panel = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
    }

    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out: \(what)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func start(_ request: String = "Pytanie") async {
        panel.show()
        let before = session.sent
        controller.submit(request, source: .typed)
        await until("sent") { session.sent == before + 1 }
        session.push(.messageStart)
    }

    private static let ok = TurnResult(isError: false, subtype: "success", text: "", durationMs: 10)

    /// How a stream ends, when it isn't an ordinary end of the turn.
    private enum End { case ok, error, outputLimit, stop }

    /// Plays one task (a list of turns, each a list of text deltas) and returns the conversation it leaves.
    private func history(_ turns: [[String]], end: End = .ok) async -> [String] {
        build()
        await start()
        for (index, chunks) in turns.enumerated() {
            if index > 0 {
                await until("turn \(index + 1)") { session.sent == index + 1 }
                session.push(.messageStart)
            }
            for chunk in chunks {
                session.push(.textDelta(chunk))
                try? await Task.sleep(for: .milliseconds(1))
            }
            switch index == turns.count - 1 ? end : .ok {
            case .ok:
                session.push(.messageStop, .assistant(text: chunks.joined(), synthetic: false), .result(Self.ok))
            case .error:
                session.push(.result(TurnResult(isError: true, subtype: "error", text: "Brak połączenia")))
            case .outputLimit:
                session.push(.result(TurnResult(isError: false, subtype: "success",
                                                terminalReason: TurnResult.outputLimitReason)))
            case .stop:
                controller.stop()
            }
        }
        await until("idle") { !controller.phase.isBusy }
        panel.hide()
        return model.messages.map { message in
            switch message.role {
            case .user: return "user: " + message.text
            case .agent: return "agent: " + message.text
            case .error: return "error: " + message.text
            case .handover: return "handover: " + message.text
            }
        }
    }

    private func assertHistory(_ turns: [[String]], end: End = .ok, _ expected: [String],
                               file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await history(turns, end: end)
        // Bytes, not Swift's canonical equality: a recomposed "ś" would differ.
        XCTAssertEqual(actual.map { Array($0.utf8) }, expected.map { Array($0.utf8) }, "\(actual)", file: file, line: line)
    }

    // MARK: The conversation afterwards

    /// The expected conversations were produced by the build before streaming (every `say` shown as a whole line).
    func testTheConversationIsByteForByteWhatWholeLinesGave() async {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            await assertHistory([["say \"Pew", "nie", "! Otwórz ", "Ustaw", "ienia, zak", "ładka Głos.", "\"\n", "done"]],
                                ["user: Pytanie", "agent: Pewnie! Otwórz Ustawienia, zakładka Głos."])
            await assertHistory([["say", " \"Plik \\", "\"raport.txt\\\" jest w C:\\", "\\Temp.\\", "nDruga li", "nia.  \"\n",
                                  "highlight #2 \"Tu\"\ndone\n"]],
                                ["user: Pytanie", "agent: Plik \"raport.txt\" jest w C:\\Temp.\nDruga linia."])
            await assertHistory([["say \"Raz.\"\nsay \"Dw", "a.\"\nGotowe, wszystko", " działa.\n", "done"]],
                                ["user: Pytanie", "agent: Raz.\n\nDwa.\n\nGotowe, wszystko działa."])
            await assertHistory([["click #3\nsay \"Klik", "nąłem „Wyślij”.\""], ["say \"Zro", "bione: e\u{301} i é.\"\ndone"]],
                                ["user: Pytanie", "agent: Kliknąłem „Wyślij”.\n\nZrobione: e\u{301} i é."])
            await assertHistory([["say \"Bez zamknię", "cia cudzysłowu  "]],
                                ["user: Pytanie", "agent: Bez zamknięcia cudzysłowu"])
        }
    }

    func testAnInterruptedReplyLeavesWhatItLeftBefore() async {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            let cut = ["say \"Pierwsza.\"\n", "say \"Druga, ale uci"]
            await assertHistory([cut], end: .error, ["user: Pytanie", "agent: Pierwsza.", "error: Brak połączenia"])
            await assertHistory([cut], end: .stop, ["user: Pytanie", "agent: Pierwsza."])
            await assertHistory([cut], end: .outputLimit, ["user: Pytanie", "agent: Pierwsza."])
            await assertHistory([["say \"Tylko uci"]], end: .stop, ["user: Pytanie"])
        }
    }

    // MARK: While the model writes

    func testTheFirstWordsShowBeforeTheLineEnds() async {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            build()
            await start()
            session.push(.textDelta("say \""))
            XCTAssertNil(model.latestReply, "nothing to read yet")
            XCTAssertEqual(model.compactTask, hybrid)
            session.push(.textDelta("A"))
            XCTAssertEqual(model.latestReply?.text, "A")
            XCTAssertEqual(model.surface, .working)
            XCTAssertTrue(model.sheetIsVisible)
            XCTAssertFalse(model.compactTask, "there is something to read")
            session.push(.textDelta("la ma"))
            XCTAssertEqual(model.latestReply?.text, "Ala ma")
            panel.hide()
        }
    }

    func testTheCompleteReplyTakesOverFromTheOneBeingWritten() async {
        await start()
        session.push(.textDelta("say \"Raz.\"\n"))
        await until("said") { model.messages.count == 2 }
        session.push(.textDelta("say \"Dw"))
        XCTAssertEqual(model.latestReply?.text, "Raz.\n\nDw", "joined as the complete reply will be")
        XCTAssertEqual(model.messages.map(\.text), ["Pytanie", "Raz."], "the conversation holds complete replies only")
        XCTAssertEqual(model.shownMessages.map(\.text), ["Pytanie", "Raz.\n\nDw"])
        let id = model.latestReply?.id
        session.push(.textDelta("a.\"\n"))
        await until("said") { model.messages.last?.text == "Raz.\n\nDwa." }
        XCTAssertEqual(model.latestReply?.id, id, "the same reply to SwiftUI: no flicker")
        XCTAssertEqual(model.shownMessages, model.messages)
    }

    func testAFirstReplyKeepsItsIdentityWhenComplete() async {
        await start()
        session.push(.textDelta("say \"Al"))
        let id = model.latestReply?.id
        XCTAssertNotNil(id)
        session.push(.textDelta("a\"\n"))
        XCTAssertEqual(model.latestReply?.id, id)
        await until("said") { model.messages.count == 2 }
        XCTAssertEqual(model.messages.last?.id, id)
        XCTAssertEqual(model.messages.last?.text, "Ala")
    }

    func testAReplyAfterAClickWaitsForTheClick() async {
        await start()
        executor.holdsUI = true
        session.push(.textDelta("click #3\nsay \"Klik"))
        try? await Task.sleep(for: .milliseconds(20))
        session.push(.textDelta("nąłem"))
        XCTAssertNil(model.latestReply, "nothing claims a click that hasn't happened")
        executor.holdsUI = false
        await until("clicked") { executor.isIdle }
        session.push(.textDelta(" Wyślij"))
        XCTAssertEqual(model.latestReply?.text, "Kliknąłem Wyślij")
    }

    func testStoppingLeavesNoHalfReplyOnShow() async {
        for hybrid in [false, true] {
            settings.hybridBar = hybrid
            build()
            await start()
            session.push(.textDelta("say \"Pół zda"))
            XCTAssertNotNil(model.latestReply)
            controller.stop()
            XCTAssertNil(model.latestReply)
            XCTAssertEqual(model.shownMessages.map(\.text), ["Pytanie"])
            XCTAssertFalse(model.sheetIsVisible)
            panel.hide()
        }
    }
}
