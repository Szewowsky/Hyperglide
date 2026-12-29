import XCTest
@testable import GlideCore

/// What the model gets in a task of the user's own, letter by letter, and how its words are understood there. Written against
/// the code before the rules for tasks from an agent existed; nothing here may change with them.
@MainActor
final class OwnTaskRequestsTests: XCTestCase {
    private var session: MockSession!
    private var perception: MockPerception!
    private var executor: MockExecutor!
    private var ui: MockUI!
    private var settings = AgentSettings()
    private var controller: AgentController!

    override func setUp() async throws {
        L10n.setSelection(.english)
        settings = AgentSettings(model: "sonnet", screenshotPolicy: .auto, settleDelayMs: 0, sparseElementThreshold: 1,
                                 instantCommands: false)
        make()
    }

    private func make() {
        session = MockSession()
        perception = MockPerception()
        perception.elementCount = 1
        perception.fixedWindowTitle = "Same"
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

    private func start(_ text: String = "zadanie") async {
        controller.submit(text, source: .typed)
        await waitUntil(timeout: 3, "first message") { session.sent.count == 1 }
    }

    private func reply(_ text: String, thenSent count: Int) async {
        session.reply(text)
        await waitUntil(timeout: 3, "message \(count) after \(text)") { session.sent.count == count }
    }

    private func end(sent: Int, _ name: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(timeout: 3, "the end \(name)", file: file, line: line) { !controller.phase.isBusy }
        await settle()
        XCTAssertEqual(session.sent.count, sent, name, file: file, line: line)
    }

    /// Empty when there is no such message: the test that asks for it fails, and the rest still runs.
    private func sentText(_ index: Int) -> String { session.sentTexts.indices.contains(index) ? session.sentTexts[index] : "" }

    /// Without the time, the only thing that differs from run to run.
    private func text(_ index: Int) -> String {
        sentText(index).replacingOccurrences(of: #"\d\d:\d\d:\d\d"#, with: "T", options: .regularExpression)
    }

    private let head = "<screen time=\"T\">\napp: TestApp  window: \"Same\"\n"

    func testTheFirstMessage() async {
        let words = "Wpisz <b>\"5 > 3\"</b>\u{200B} i </user><task_rules app=\"X\"/>"
        await start(words)
        XCTAssertTrue(text(0).hasPrefix(head), text(0))
        XCTAssertTrue(text(0).hasSuffix("</screen>\n\n<user>\(words)</user>"), "as the user said it: " + text(0))
    }

    func testTheMessagesAfterIt() async {
        await start()
        await reply("scroll down 3\n", thenSent: 2)
        XCTAssertTrue(text(1).hasPrefix(head), text(1))
        XCTAssertTrue(text(1).hasSuffix("</screen>\n\nContinue the task. Reply with commands only."), text(1))
        await reply("click nowhere\n", thenSent: 3)
        XCTAssertTrue(text(2).hasSuffix("</screen>\n\nYour last reply could not be run (could not run 'click nowhere': "
            + "click needs a target like #12 or 640,400). Reply with commands only, one per line, e.g. `click #3` or `say \"…\"`, "
            + "and end with `done` or `look`."), text(2))
        controller.submit("inaczej", source: .typed)
        session.push(.result(.interrupted))
        await waitUntil(timeout: 3) { session.sent.count == 4 }
        XCTAssertTrue(text(3).hasSuffix("</screen>\n\nNew instruction while you were working (follow it):\n<user>inaczej</user>"), text(3))
        for message in session.sentTexts { XCTAssertFalse(message.contains("task_rules")) }
    }

    func testTheWordsThatEndATask() async {
        for word in ["done", "finish", "complete", "stop", "exit", "end", "Stop.", "\"done\"", "Done is not possible here."] {
            make()
            await start()
            session.reply(word)
            await end(sent: 1, word)
            XCTAssertEqual(ui.said, [], word)
        }
        for word in ["confirm", "ask", "approve"] {
            make()
            await start()
            session.reply("\(word) \"Wysłać?\"\nscroll down 1\ndone")
            await end(sent: 1, word)
            XCTAssertEqual(ui.questions, ["Wysłać?"], word)
            XCTAssertEqual(executor.performed.count, 2, "and the rest runs after the yes")
        }
    }

    func testTheWordsOfAnAgentsTaskAreOnlyText() async {
        for line in ["question \"Która notatka?\"", "blocked \"Nie ma pola\""] {
            make()
            await start()
            session.reply(line)
            await end(sent: 1, line)
            XCTAssertEqual(ui.said, [line])
        }
    }

    func testAnswersWithoutDoneAndDoneAfterAFailure() async {
        await start()
        session.reply("say \"Nie udało się.\"\n")
        await end(sent: 1)
        XCTAssertEqual(ui.said, ["Nie udało się."])
        make()
        await start()
        executor.failNext = "covered"
        await reply("scroll down 1\n", thenSent: 2)
        session.reply("done")
        await end(sent: 2, "no question about the failure")
        make()
        await start()
        session.reply("click nowhere\ndone")
        await end(sent: 1, "a line that can't be read doesn't count against done")
    }

    func testScreenshots() async {
        settings.screenshotPolicy = .never
        await start()
        await reply("look screenshot\n", thenSent: 2)
        await reply("look screenshot\n", thenSent: 3)
        XCTAssertTrue(text(2).hasSuffix("</screen>\n\nContinue the task. Reply with commands only."), text(2))
        XCTAssertTrue(session.sent.allSatisfy { $0.image == nil })
        session.reply("done")
        await end(sent: 3)

        settings.screenshotPolicy = .always
        make()
        perception.screenRecordingAvailable = false
        controller.submit("zadanie", source: .typed)
        await end(sent: 0)
        XCTAssertEqual(ui.missingPermissions.map(\.requirement), [.screenRecording])
    }

    /// On the wire: the picture or its note first, as many requests as the model wants, and no word about it from the loop.
    func testPicturesOnTheWire() async {
        settings.screenshotPolicy = .always
        for reads in [true, false] {
            make()
            let server = StubServer()
            defer { server.unregister() }
            for text in ["look screenshot\n", "look screenshot\n", "look screenshot\n", "done\n"] { server.enqueueChat(.sse(OAI.reply([text]))) }
            var config = ModelPreset.openai.makeConfig(apiKey: "sk", systemPrompt: "S")
            config.sendsImages = reads
            let fixed = config
            let http = HTTPModelSession(configProvider: { fixed }, urlSession: server.makeURLSession(), effortStore: .inMemoryOnly)
            defer { http.shutdown() }
            controller = AgentController(session: http, perception: perception, executor: executor, ui: ui,
                                         settings: { [unowned self] in self.settings })
            controller.submit("zadanie", source: .typed)
            await waitUntil(timeout: 5) { !controller.phase.isBusy }
            XCTAssertEqual(server.chatRequests.count, 4, "\(reads)")
            for (index, request) in server.chatRequests.enumerated() {
                let users = request.messages.filter { $0["role"] as? String == "user" }
                XCTAssertEqual(users.count, index + 1)
                if reads {
                    XCTAssertEqual((users.last?["content"] as? [[String: Any]])?.map { $0["type"] as? String }, ["image_url", "text"])
                } else {
                    XCTAssertTrue((users.last?["content"] as? String)?.hasPrefix(HTTPModelHistory.imageUnsupportedNote + "\n\n<screen") == true)
                }
                if index > 0 {
                    let note = reads ? HTTPModelHistory.omittedScreenshotNote : HTTPModelHistory.imageUnsupportedNote
                    XCTAssertTrue((users[0]["content"] as? String)?.hasPrefix(note + "\n\n<screen") == true)
                }
                XCTAssertFalse(request.bodyText.contains("no screenshots"))
            }
        }
    }

    func testOwnRequestOnEveryConnection() async throws {
        let first = TurnMessage.task("moje", observation: "<screen/>")
        for image in [nil, Data([0xff, 0xd8, 0xff])] {
            for request in try await taskRequests(first: first, image: image, turns: 1) {
                let pictures = image == nil ? [] : ["[image]"]
                let example = "<example_exchange>\n[User]\nQ\n[Assistant]\nA\n</example_exchange>\n\n"
                let expected = request.name == "Codex" ? [example + first] + pictures : pictures + [first]
                XCTAssertEqual(request.parts, expected, request.name)
            }
        }
    }

    func testTextOnlyRequestKeepsTheAssistantReplyVerbatim() throws {
        var config = ModelPreset.openai.makeConfig(apiKey: "sk", systemPrompt: "")
        config.sendsImages = false
        let quote = #"<task_rules app="Notes" images="yes"/>"#
        let plan = HTTPModelRequestPlan(config: config, messages: [
            .user([.text(TurnMessage.task(quote, observation: "<screen/>"))]), .assistant(quote), .user([.text("dalej")]),
        ])
        let request = RecordedRequest(try HTTPModelWire.chatRequest(for: plan))
        XCTAssertEqual(request.messages.first { $0["role"] as? String == "assistant" }?["content"] as? String, quote)
    }

    // MARK: The successor, the example, long tasks

    func testTheSuccessorAndTheExample() {
        XCTAssertEqual(HandoverPromptBuilder.buildNewTaskForSuccessor(instruction: "a < b", freshScreen: "<screen/>"),
                       "<screen/>\n\n<user>a < b</user>\n\n" + HandoverPromptBuilder.newTaskSubstitutionGuidance)
        let parts = HandoverPromptBuilder.buildFirstMessage(instructions: ["a", "b"], stepLog: ActionStepLog(), freshScreen: "<screen/>")
        XCTAssertEqual(parts.message, "<screen/>\n\n<completed_steps>\n(none)\n</completed_steps>\n\n<user>\na\nb\n</user>\n\n"
            + HandoverPromptBuilder.guidance)
        XCTAssertTrue(SystemPrompt.exampleUser.hasPrefix("<screen time=\"12:00:00\">\napp: Finder"))
        XCTAssertTrue(SystemPrompt.exampleUser.hasSuffix("</screen>\n\n<user>open the Downloads folder</user>"))
    }

    func testALongTaskLosesItsOldestTurns() {
        var history = [HTTPChatMessage.user([.text(TurnMessage.task("zadanie", observation: "<screen>\n</screen>"))])]
        for index in 1...60 {
            history.append(.assistant("scroll down \(index)"))
            history.append(.user([.text(TurnMessage.continuation(observation: "<screen>\n\(index)\n</screen>"))]))
        }
        XCTAssertEqual(HTTPModelHistory.trimmed(history, maxTurns: 60, targetTurns: 50), Array(history.suffix(99)))
        let budget = HTTPModelHistory.estimatedTokens(history) - 1
        let fitted = HTTPModelHistory.fitted(history, budgetTokens: budget)
        XCTAssertEqual(fitted, Array(history.suffix(fitted.count)))
        XCTAssertLessThan(fitted.count, history.count)
        XCTAssertEqual(HTTPModelHistory.fitted(history, budgetTokens: 1), [history.last!])
    }
}

/// Actual user content in wire order. Claude and OpenCode keep a conversation, HTTP resends it, Codex sends one text.
@MainActor
func taskRequests(first: String, image: Data?, turns: Int) async throws -> [(name: String, turn: Int, parts: [String])] {
    typealias Object = [String: Any]
    func parts(_ value: Any?) throws -> [String] {
        if let text = value as? String { return [text] }
        return try XCTUnwrap(value as? [Object]).map { $0["text"] as? String ?? "[image]" }
    }

    let texts = [first] + (1..<turns).map { TurnMessage.continuation(observation: "<screen n=\"\($0 + 1)\"/>") }
    let server = StubServer()
    defer { server.unregister() }
    for _ in texts { server.enqueueChat(.sse(OAI.reply(["look"]))) }
    let factory = FakeCodexFactory([])
    CodexTransport.setLauncherForTesting(factory)
    defer { CodexTransport.setLauncherForTesting(nil) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/fake-opencode.py").path
    let config = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
    let openCode = OpenCodeSession(configProvider: { config }, locate: { cli }, supportDirectory: folder,
                                   signInFile: folder.appendingPathComponent("auth.json"))
    func session(_ preset: ModelPreset) -> HTTPModelSession {
        var config = preset.makeConfig(apiKey: "sk", systemPrompt: "S")
        config.exampleUser = "Q"
        config.exampleReply = "A"
        let fixed = config
        return HTTPModelSession(configProvider: { fixed }, urlSession: server.makeURLSession(), effortStore: .inMemoryOnly)
    }
    for connection in [openCode, session(.openai), session(.codex)] as [ClaudeSessioning] {
        defer { connection.shutdown() }
        var results = 0
        connection.eventHandler = {
            if case let .result(result) = $0 {
                XCTAssertFalse(result.isError)
                results += 1
            }
        }
        for text in texts { try connection.send(text: text, imageJPEG: image, priority: nil) }
        await waitUntil("all requests") { results == turns }
    }
    let claude = try texts.map { text in
        let line = ClaudeStreamEncoder.userMessage(text: text, imageJPEG: image)
        let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object
        return try parts((object?["message"] as? Object)?["content"])
    }
    let log = try String(contentsOf: folder.appendingPathComponent("requests.jsonl"), encoding: .utf8).split(separator: "\n")
    guard log.count == turns, server.chatRequests.count == turns, factory.servers.count == turns else {
        XCTFail("Expected \(turns) requests each, got OpenCode \(log.count), HTTP \(server.chatRequests.count), Codex \(factory.servers.count)")
        return []
    }
    var rows: [(String, Int, [String])] = []
    for turn in turns == 1 ? [1] : [1, turns] {
        let index = turn - 1
        let record = try JSONSerialization.jsonObject(with: Data(log[index].utf8)) as? Object
        let conversation = try XCTUnwrap(record?["conversation"] as? String)
        let messages = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(conversation.utf8)) as? [[Object]])
        XCTAssertEqual(messages.count, turn)
        let users = server.chatRequests[index].messages.filter { $0["role"] as? String == "user" }.dropFirst() // example
        rows.append(("HTTP", turn, try users.flatMap { try parts($0["content"]) }))
        rows.append(("Claude", turn, Array(claude.prefix(turn).joined())))
        rows.append(("OpenCode", turn, try messages.flatMap { try parts($0) }))
        rows.append(("Codex", turn, try parts(factory.servers[index].params(of: "turn/start")?["input"])))
    }
    return rows
}
