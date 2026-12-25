import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// End-to-end acceptance tests for K7 ("Nowy wątek"): clears bar history in Hybrid & Classic views,
/// starts a fresh model context on the underlying session without sending prior turns, routes the 4
/// Polish voice commands locally with PerfTrace `route=local`, keeps control sentences on the model,
/// refuses to interrupt a running task, and preserves draft, model, effort, notes, and saved commands.
@MainActor
final class NewThreadAcceptanceTests: XCTestCase {
    private var suite = ""
    private var folder: URL!
    private var settings: AppSettings!
    private var stubProtocolID = ""

    override func setUp() async throws {
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.newthread.\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        settings.activateAI(model: "openrouter/openai/gpt-5.4-mini")
        settings.effort = "high"
        stubProtocolID = UUID().uuidString
    }

    override func tearDown() async throws {
        AcceptanceURLProtocol.unregister(id: stubProtocolID)
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        settings = nil
    }

    // MARK: - Acceptance: History & Fresh Model Context

    func testNewThreadClearsBothViewsStartsFreshModelContextAndPreservesState() async throws {
        let server = AcceptanceStubServer()
        server.enqueueSSE(#"data: {"choices":[{"delta":{"content":"say \"Pierwsza odpowiedz\"\ndone"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n")
        server.enqueueSSE(#"data: {"choices":[{"delta":{"content":"say \"Swiezy kontekst\"\ndone"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n")
        let urlSession = AcceptanceURLProtocol.makeSession(id: stubProtocolID, server: server)

        let config = ModelPreset.openai.makeConfig(
            model: "gpt-5.4-mini",
            apiKey: "test-key",
            systemPrompt: "You are a test agent."
        )
        let httpSession = HTTPModelSession(configProvider: { config }, urlSession: urlSession, effortStore: .inMemoryOnly)

        let noteArchive = NoteArchive(root: folder.appendingPathComponent("notes"))
        try await noteArchive.save(ClipNote(kind: .text, source: "T3 Code", caption: "Wazna notatka"))
        let savedAlias = CommandAlias(phrase: "moj skrot", targetID: "effort")
        settings.saveAlias(savedAlias)
        XCTAssertEqual(settings.commandAliases, [savedAlias])

        let perfFile = folder.appendingPathComponent("perf.jsonl")
        let perf = PerfTrace(file: perfFile, isEnabled: { true })

        let panel = CommandPanelController(settings: settings, offscreen: true)
        defer { panel.hide() }
        let perception = StubPerception()
        let executor = StubExecutor()
        let agent = AgentController(
            session: httpSession,
            perception: perception,
            executor: executor,
            ui: panel,
            settings: { [settings] in settings!.agentSettings }
        )

        var router: LocalCommandRouter!
        let performNewThread: @MainActor () -> Void = {
            guard !agent.phase.isBusy else {
                panel.showLocalFeedback(LocalCommandRouter.Messages.busyNewConversation, error: true)
                return
            }
            agent.newConversation()
            panel.clearConversation()
            panel.setLiveTranscript(nil)
        }
        router = LocalCommandRouter(
            settings: settings,
            confirm: { _ in false },
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            newConversation: performNewThread,
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { text, error in panel.showLocalFeedback(text, error: error) },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" }),
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        )

        let delegate = AcceptanceDelegate(
            submit: { text in
                perf.submitted(voice: false, characters: text.count)
                let expanded = self.settings.expandedCommand(text)
                if router.handle(expanded, agentBusy: agent.phase.isBusy) {
                    return
                }
                agent.submit(expanded, source: .typed)
            },
            newConversation: performNewThread
        )
        panel.delegate = delegate

        // 1. Run a first turn so both bar history and HTTPModelSession history contain it.
        settings.hybridBar = true
        panel.show()
        panel.focusInput()
        delegate.panelSubmitted("Zapamietaj haslo: Krokus-42")
        try await waitUntil("first turn idle") {
            !agent.phase.isBusy && server.chatBodies.count == 1 && panel.model.latestReply != nil
        }

        XCTAssertTrue(panel.model.usesHybridCard)
        XCTAssertEqual(panel.model.messages.count, 2)
        XCTAssertEqual(panel.model.latestReply?.text, "Pierwsza odpowiedz")

        // Verify Classic view sees the same history before reset when focused.
        settings.hybridBar = false
        panel.focusInput()
        XCTAssertTrue(panel.model.showsHistory)
        let classicHistoryInfo = panel.debugSnapshot(to: folder.appendingPathComponent("classic-history.png"))
        XCTAssertTrue(classicHistoryInfo.contains("sheet true"), classicHistoryInfo)
        settings.hybridBar = true
        panel.model.historyExpanded = true
        XCTAssertTrue(panel.model.showsHistory)
        let hybridHistoryInfo = panel.debugSnapshot(to: folder.appendingPathComponent("hybrid-history.png"))
        XCTAssertTrue(hybridHistoryInfo.contains("sheet true"), hybridHistoryInfo)

        // Keep an unsent draft in the text field.
        panel.debugSetInput("Niewyslany szkic pytania")

        // 2. Trigger "Nowy wątek" via the panel action (button / ⌘K path).
        panel.model.onNewConversation()

        XCTAssertTrue(panel.model.messages.isEmpty, "history must be empty in Hybrid view")
        XCTAssertTrue(panel.model.shownMessages.isEmpty)
        XCTAssertNil(panel.model.latestReply)
        XCTAssertFalse(panel.model.historyExpanded)
        XCTAssertFalse(panel.model.showsHistory)
        XCTAssertFalse(panel.model.sheetIsVisible)
        XCTAssertTrue(panel.model.newThreadNotice, "bar should show brief 'Nowy wątek' confirmation")
        _ = panel.debugSnapshot(to: folder.appendingPathComponent("hybrid-cleared.png"))

        // Switch to Classic view and verify history is empty there too.
        settings.hybridBar = false
        XCTAssertTrue(panel.model.messages.isEmpty, "history must be empty in Classic view")
        XCTAssertFalse(panel.model.showsHistory)
        XCTAssertFalse(panel.model.sheetIsVisible)
        _ = panel.debugSnapshot(to: folder.appendingPathComponent("classic-cleared.png"))

        // Draft, model, effort, notes, and saved commands are untouched.
        XCTAssertEqual(panel.model.input, "Niewyslany szkic pytania")
        XCTAssertEqual(settings.model, "openrouter/openai/gpt-5.4-mini")
        XCTAssertEqual(settings.effort, "high")
        let notesAfter = try await noteArchive.list()
        XCTAssertEqual(notesAfter.map(\.caption), ["Wazna notatka"])
        XCTAssertEqual(settings.commandAliases, [savedAlias])

        // 3. Send next question and inspect the actual HTTP messages sent to the model.
        panel.debugSetInput("")
        delegate.panelSubmitted("Jakie bylo haslo?")
        try await waitUntil("second turn idle") {
            !agent.phase.isBusy && server.chatBodies.count == 2 && panel.model.latestReply != nil
        }

        XCTAssertFalse(panel.model.newThreadNotice, "confirmation clears when next task starts")
        let secondRequestMessages = server.chatMessages(at: 1)
        let joinedPayload = secondRequestMessages.joined(separator: "\n")
        XCTAssertFalse(joinedPayload.contains("Krokus-42"), "previous turn must NOT be sent to model: \(joinedPayload)")
        XCTAssertFalse(joinedPayload.contains("Pierwsza odpowiedz"), "previous reply must NOT be sent to model")
        XCTAssertTrue(joinedPayload.contains("Jakie bylo haslo?"))
    }

    // MARK: - Acceptance: Shortcut ⌘K & Busy Task Protection

    func testCommandKWorksWhenIdleAndDoesNotInterruptBusyTask() async throws {
        let panel = CommandPanelController(settings: settings, offscreen: true)
        defer { panel.hide() }
        var newConversationCount = 0
        let delegate = AcceptanceDelegate(submit: { _ in }, newConversation: { newConversationCount += 1 })
        panel.delegate = delegate

        panel.focusInput()
        panel.debugSetInput("zachowaj ten szkic")

        let cmdK = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40
        ))
        let cmdKRepeat = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: true, keyCode: 40
        ))

        XCTAssertTrue(panel.debugKeyEquivalent(cmdK))
        XCTAssertTrue(panel.debugKeyEquivalent(cmdKRepeat), "repeats are consumed but ignored")
        XCTAssertEqual(newConversationCount, 1)
        XCTAssertEqual(panel.model.input, "zachowaj ten szkic")

        // While a task is running, ⌘K and button must NOT interrupt the agent or clear history.
        panel.agentTaskStarted("Pracuj nad plikiem")
        panel.agentPhaseChanged(.acting)
        XCTAssertTrue(panel.debugKeyEquivalent(cmdK))
        panel.model.onNewConversation()
        XCTAssertEqual(newConversationCount, 1, "busy task must not trigger newConversation")
        XCTAssertEqual(panel.model.phase, .acting)
        XCTAssertEqual(panel.model.messages.count, 1)
    }

    // MARK: - Acceptance: 4 Voice Commands (route=local) & 6 Control Sentences (to model)

    func testVoicePhrasesWritePerfTraceLocalAndControlSentencesGoToModel() async throws {
        let perfFile = folder.appendingPathComponent("perf-voice.jsonl")
        let perf = PerfTrace(file: perfFile, isEnabled: { true })
        var newCalls = 0
        let router = LocalCommandRouter(
            settings: settings,
            confirm: { _ in false },
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            newConversation: { newCalls += 1 },
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { _, _ in },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" }),
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        )

        let voiceCommands = ["nowy wątek", "nowa rozmowa", "wyczyść historię", "zacznij od nowa"]
        for phrase in voiceCommands {
            perf.submitted(voice: true, characters: phrase.count)
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
        }
        XCTAssertEqual(newCalls, 4)

        let controlSentences = [
            "wyczyść historię przeglądarki",
            "zacznij od nowa ten dokument",
            "otwórz nowy wątek na Slacku",
            "nowa rozmowa z klientem o wycenie",
            "nie zaczynaj od nowa",
            "nie czyść historii w tym oknie",
        ]
        for sentence in controlSentences {
            perf.submitted(voice: true, characters: sentence.count)
            XCTAssertFalse(router.handle(sentence, agentBusy: false), sentence)
            _ = perf.takeSubmitted(.llm)
        }

        perf.flush()
        let text = try String(contentsOf: perfFile, encoding: .utf8)
        let rows = try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            XCTAssertEqual(row["route"] as? String, "local")
            XCTAssertEqual(row["outcome"] as? String, "done")
        }
    }
}

// MARK: - Test Support

@MainActor
private final class AcceptanceDelegate: PanelDelegate {
    let submit: (String) -> Void
    let newConversation: () -> Void
    init(submit: @escaping (String) -> Void, newConversation: @escaping () -> Void) {
        self.submit = submit
        self.newConversation = newConversation
    }
    func panelSubmitted(_ text: String) { submit(text) }
    func panelRequestedStop() {}
    func panelToggledVoice() {}
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() { newConversation() }
    func panelRequestedSettings() {}
    func panelSelectedModel(_ modelID: String) {}
}

@MainActor
private final class StubPerception: Perceiving {
    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        ScreenObservation(appName: "Notes", windowTitle: "Notatka", canvas: .unknown)
    }
}

@MainActor
private final class StubExecutor: ActionExecuting {
    func modelHandedOver() {}
    weak var delegate: ActionExecutorDelegate?
    var isPaused = false
    var isIdle: Bool { true }
    func enqueue(_ action: Action) {
        if case .say(let text) = action { delegate?.executorDidSay(text) }
    }
    func drain() async {}
    func cancelAll() {}
    func takeFeedback() -> [String] { [] }
}

private final class AcceptanceStubServer: @unchecked Sendable {
    private let lock = NSLock()
    private var sseQueue: [String] = []
    private var recordedBodies: [[String: Any]] = []

    func enqueueSSE(_ payload: String) {
        lock.withLock { sseQueue.append(payload) }
    }

    var chatBodies: [[String: Any]] {
        lock.withLock { recordedBodies }
    }

    func chatMessages(at index: Int) -> [String] {
        let body = lock.withLock { recordedBodies[index] }
        let msgs = body["messages"] as? [[String: Any]] ?? []
        return msgs.compactMap { msg in
            let role = msg["role"] as? String ?? ""
            if let text = msg["content"] as? String { return "\(role): \(text)" }
            if let parts = msg["content"] as? [[String: Any]] {
                return "\(role): " + parts.compactMap { $0["text"] as? String }.joined(separator: " ")
            }
            return nil
        }
    }

    func nextResponse(for request: URLRequest) -> String? {
        guard request.httpMethod == "POST", request.url?.path.hasSuffix("/chat/completions") == true else { return nil }
        let data = requestBody(of: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return lock.withLock {
            recordedBodies.append(json)
            return sseQueue.isEmpty ? nil : sseQueue.removeFirst()
        }
    }

    private func requestBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class AcceptanceURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var servers: [String: AcceptanceStubServer] = [:]

    static func makeSession(id: String, server: AcceptanceStubServer) -> URLSession {
        lock.withLock { servers[id] = server }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AcceptanceURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Acceptance-Server": id]
        return URLSession(configuration: config)
    }

    static func unregister(id: String) {
        lock.withLock { _ = servers.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Acceptance-Server") ?? ""
        let server = Self.lock.withLock { Self.servers[id] }
        guard let server else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if request.httpMethod == "HEAD" {
            let response = HTTPURLResponse(url: request.url!, statusCode: 405, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let payload = server.nextResponse(for: request) ?? ""
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private func waitUntil(_ label: String, timeout: Duration = .seconds(20), condition: @escaping @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            XCTFail("Timed out waiting for: \(label)")
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}
