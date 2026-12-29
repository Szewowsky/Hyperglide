import XCTest
@testable import GlideCore

@MainActor
final class AgentConversationTests: XCTestCase {
    private let app = TaskApp(bundleID: "notes", name: "Notes")

    func testNothingLooksUntilReadyAndOwnWordsWin() async {
        let session = MockSession(), eyes = MockPerception(), gate = AsyncGate()
        let agent = AgentController(session: session, perception: eyes, executor: MockExecutor(), ui: MockUI(),
                                    settings: { AgentSettings(instantCommands: false) })
        agent.prewarm()
        agent.submit("my private conversation", source: .typed)
        await waitUntil { session.sent.count == 1 }
        session.reply("done")
        await waitUntil { !agent.phase.isBusy }
        let count = eyes.calls.count
        var waiting = false
        XCTAssertTrue(agent.startAgentTask("Włącz rozmowę", app: app) {
            waiting = true
            await gate.wait()
            return nil
        })
        XCTAssertTrue(agent.phase.isBusy)
        await waitUntil { waiting }
        XCTAssertEqual(eyes.calls.count, count)
        agent.submit("my own words", source: .typed)
        gate.open()
        await waitUntil { session.sent.count == 2 }
        XCTAssertTrue(session.sentTexts.last?.contains("my own words") == true)
        XCTAssertEqual(agent.agentTask?.status.reason, .userActive)
        XCTAssertGreaterThan(session.restarts, 0)
        XCTAssertFalse(session.sentTexts.joined().contains("Włącz rozmowę"))
    }

    func testFreshModelAfterErrorOrLaunchFailure() async {
        let session = MockSession()
        let agent = AgentController(session: session, perception: MockPerception(), executor: MockExecutor(), ui: MockUI(),
                                    settings: { AgentSettings() })
        agent.prewarm()
        XCTAssertTrue(agent.startAgentTask("A", app: app) { .appFailed })
        await waitUntil { !agent.phase.isBusy }
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(agent.agentTask?.status.reason, .appFailed)
        XCTAssertEqual(session.sent.count, 0)
        let before = session.restarts
        XCTAssertTrue(agent.startAgentTask("B", app: app))
        await waitUntil { session.sent.count == 1 }
        session.reply("", result: .interrupted)
        await waitUntil { !agent.phase.isBusy }
        XCTAssertEqual(agent.agentTask?.status.reason, .modelFailed)
        XCTAssertTrue(session.isRunning)
        XCTAssertGreaterThan(session.restarts, before)
    }

    func testEveryConnectionStartsEmptyInBothDirections() async throws {
        try await checkConnections(after: nil)
    }

    func testEveryConnectionStartsEmptyAfterModelError() async throws {
        try await checkConnections(after: .modelFailed)
    }

    func testEveryConnectionStartsEmptyAfterPlanLimit() async throws {
        try await checkConnections(after: .planLimit)
    }

    private func checkConnections(after failure: AgentTaskReason?) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let config = ClaudeLaunchConfig(executablePath: fixtures.appendingPathComponent("fake-claude.py").path,
                                        model: "test-conversation-boundaries", effort: "low", systemPrompt: "S", workingDirectory: folder.path)
        let claude = ClaudeSession(configProvider: { config }, readAccount: { .account(Data([1])) }, prewarmStandby: false,
                                   standbyDelayAfterInit: .zero, standbyDelayAfterPromotion: .zero)
        let oc = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
        let openCode = OpenCodeSession(configProvider: { oc }, locate: { fixtures.appendingPathComponent("fake-opencode.py").path },
                                       supportDirectory: folder, signInFile: folder.appendingPathComponent("auth.json"))
        let server = StubServer()
        defer { server.unregister() }
        for _ in 0..<3 { server.enqueueChat(.sse(OAI.reply(["done"]))) }
        let factory = FakeCodexFactory(Array(repeating: FakeCodexServer.replying("done"), count: 3))
        CodexTransport.setLauncherForTesting(factory)
        defer { CodexTransport.setLauncherForTesting(nil) }
        func http(_ preset: ModelPreset) -> HTTPModelSession {
            let config = preset.makeConfig(apiKey: "sk", systemPrompt: "S")
            return HTTPModelSession(configProvider: { config }, urlSession: server.makeURLSession(), effortStore: .inMemoryOnly)
        }
        let own = UUID().uuidString, remote = UUID().uuidString, last = UUID().uuidString
        for connection in [claude, openCode, http(.openai), http(.codex)] as [ClaudeSessioning] {
            defer { connection.shutdown() }
            let agent = AgentController(session: connection, perception: MockPerception(), executor: MockExecutor(), ui: MockUI(),
                                        settings: { AgentSettings(model: "sonnet", screenshotPolicy: .never, settleDelayMs: 0) })
            agent.submit(own, source: .typed)
            await waitUntil { !agent.phase.isBusy }
            // Keep each real request on the wire. Replace only the result of the middle turn.
            let receive = connection.eventHandler
            if let failure {
                connection.eventHandler = { event in
                    if case .result = event {
                        receive?(.result(TurnResult(isError: true, subtype: "error", text: remote,
                                                    errorKind: failure == .planLimit ? .planLimit(resetsAt: nil) : nil)))
                    } else { receive?(event) }
                }
            }
            XCTAssertTrue(agent.startAgentTask(remote, app: app))
            await waitUntil { !agent.phase.isBusy }
            connection.eventHandler = receive
            XCTAssertEqual(agent.agentTask?.status.state, failure == nil ? .done : .error)
            XCTAssertEqual(agent.agentTask?.status.reason, failure)
            if failure == .planLimit { agent.clearPlanLimit(for: .claude) }
            agent.submit(last, source: .typed)
            await waitUntil { !agent.phase.isBusy }
        }
        func lines(_ name: String) throws -> [String] {
            try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8).split(separator: "\n").map(String.init)
        }
        let requests = try lines("claude.jsonl")
        let sessions = try requests.map { try JSONDecoder().decode([String].self, from: Data($0.utf8))[0] }
        XCTAssertEqual(Set(sessions).count, 3)
        for (name, wire) in [
            ("Claude", requests), ("OpenCode", try lines("requests.jsonl")),
            ("HTTP", server.chatRequests.map { String(describing: $0.messages) }),
            ("Codex", factory.servers.map { String(describing: $0.params(of: "turn/start")) })
        ] {
            guard wire.count == 3 else { XCTFail(name); continue }
            for (index, word) in [own, remote, last].enumerated() {
                XCTAssertEqual(wire.map { $0.contains(word) }, (0..<3).map { $0 == index }, name)
            }
        }
    }
}
