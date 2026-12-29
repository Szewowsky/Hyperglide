import os
import XCTest
@testable import GlideCore

/// Runs `OpenCodeSession` against `Fixtures/fake-opencode.py` with made-up sign-ins in a temporary folder.
@MainActor
final class OpenCodeSessionTests: XCTestCase {
    private static let fakeCLI = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/fake-opencode.py").path

    private let image = Data([0xFF, 0xD8, 0xFF, 0x01])
    private var support: URL!
    private var session: OpenCodeSession!
    private var results: [TurnResult] = []

    private struct Sent: Decodable {
        let pid: Int32
        let dir: String
        let account: String
        let session: String
        let conversation: String
    }

    /// One start of the fixture: `serve` or `models`, and the support folder it ran in.
    private struct Launch: Decodable {
        let pid: Int32
        let mode: String
        let dir: String
    }

    private var signInFile: URL { support.appendingPathComponent("auth.json") }

    override func setUp() async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.fakeCLI)
        support = FileManager.default.temporaryDirectory.appendingPathComponent("glide-opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        results = []
        let config = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
        XCTAssertTrue(config.sendsImages, "the image assertions need a model that gets images")
        let cli = Self.fakeCLI
        session = OpenCodeSession(configProvider: { config }, locate: { cli }, supportDirectory: support, signInFile: signInFile)
        session.eventHandler = { [unowned self] in if case let .result(result) = $0 { results.append(result) } }
    }

    override func tearDown() async throws {
        session.shutdown()
        session = nil
        try? FileManager.default.removeItem(at: support)
    }

    private func signIn(_ account: String) throws {
        try Data(account.utf8).write(to: signInFile, options: .atomic)
    }

    private func allSent() throws -> [Sent] {
        guard let log = try? String(contentsOf: support.appendingPathComponent("requests.jsonl"), encoding: .utf8) else { return [] }
        return try log.split(separator: "\n").map { try JSONDecoder().decode(Sent.self, from: Data($0.utf8)) }
    }

    private func turn(_ text: String, image: Data? = nil) async throws -> Sent {
        let count = results.count
        try session.send(text: text, imageJPEG: image, priority: nil)
        await waitUntil(timeout: 15, "a result") { results.count > count }
        XCTAssertEqual(results.last?.isError, false, results.last?.text ?? "")
        let sent = try allSent()
        XCTAssertEqual(sent.count, results.filter { !$0.isError }.count)
        return try XCTUnwrap(sent.last)
    }

    /// Sends a message that must not go out.
    private func refusedTurn(_ text: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let (count, sent) = (results.count, try allSent().count)
        try session.send(text: text, imageJPEG: image, priority: nil)
        await waitUntil(timeout: 15, "a result", file: file, line: line) { results.count > count }
        XCTAssertEqual(results.last?.terminalReason, TurnResult.connectionChangedReason, file: file, line: line)
        XCTAssertEqual(try allSent().count, sent, file: file, line: line)
    }

    // MARK: The server fails

    /// Sends a message that is answered, whatever failed before it.
    private func answered(_ text: String) async throws -> Sent {
        let (count, sent) = (results.count, try allSent().count)
        try session.send(text: text, imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "an answer") { results.count > count }
        XCTAssertEqual(results.last?.isError, false, results.last?.text ?? "")
        XCTAssertEqual(try allSent().count, sent + 1, "this message and no earlier one")
        return try XCTUnwrap(allSent().last)
    }

    private func assertNoStderr(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(results.contains { $0.text?.contains("PRIVATE-STDERR") ?? false }, "\(results)", file: file, line: line)
    }

    private func failServer(at step: String) throws {
        try Data(step.utf8).write(to: support.appendingPathComponent("fails"))
    }

    func testAServerThatDiesFailsEveryPendingMessageOnce() async throws {
        try signIn("account-A")
        try session.send(text: "HOLD SECRET-A", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "the first message") { (try? allSent().count) == 1 }
        try session.send(text: "SECRET-A2", imageJPEG: image, priority: nil)
        let pid = try XCTUnwrap(allSent().first).pid
        kill(pid, SIGKILL)
        await waitUntil(timeout: 15, "a result for each message") { results.count == 2 }
        XCTAssertEqual(results.map(\.terminalReason), [TurnResult.connectionLostReason, TurnResult.connectionUnavailableReason])
        XCTAssertFalse(session.isRunning)
        assertNoStderr()

        try signIn("account-B")
        try session.start()
        let next = try await answered("hello B")
        XCTAssertEqual(next.account, "account-B")
        XCTAssertFalse(next.conversation.contains("SECRET-A"))
        XCTAssertEqual(results.count, 3, "each message has its one result")
    }

    func testWarmingUpAfterTheServerDiedContinuesNoConversation() async throws {
        let first = try await turn("SECRET-A")
        kill(first.pid, SIGKILL)
        await waitUntil(timeout: 15, "the exit") { !session.isRunning }
        XCTAssertTrue(session.accountMayHaveChanged)
        for warms in [false, true] {
            if warms { session.warmUp() }
            let count = results.count
            try session.send(text: "SECRET-A2", imageJPEG: nil, priority: nil)
            await waitUntil(timeout: 15, "a result") { results.count == count + 1 }
            XCTAssertEqual(results.last?.terminalReason, TurnResult.connectionUnavailableReason)
            XCTAssertTrue(session.accountMayHaveChanged)
        }
        assertNoStderr()
        XCTAssertEqual(try allSent().count, 1)

        try session.restart(config: nil)
        let next = try await answered("next")
        XCTAssertNotEqual(next.pid, first.pid)
        XCTAssertFalse(next.conversation.contains("SECRET-A"))
    }

    func testAServerThatDoesNotStartLeavesNothingBehind() async throws { try await assertFailedStart(at: "launch") }

    func testASessionThatIsNotCreatedLeavesNothingBehind() async throws { try await assertFailedStart(at: "session") }

    private func assertFailedStart(at step: String) async throws {
        try failServer(at: step)
        try session.send(text: "SECRET-1", imageJPEG: nil, priority: nil)
        try session.send(text: "SECRET-2", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "a result for each message") { results.count == 2 }
        let unavailable = TurnResult.connectionUnavailableReason
        XCTAssertEqual(results.map(\.terminalReason), [unavailable, unavailable])
        assertNoStderr()

        try session.start() // Still failing: a clear error again, not a wait without end.
        try session.send(text: "SECRET-3", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "another result") { results.count == 3 }
        XCTAssertEqual(results.last?.terminalReason, unavailable)

        try FileManager.default.removeItem(at: support.appendingPathComponent("fails"))
        try session.start()
        let next = try await answered("next")
        XCTAssertFalse(next.conversation.contains("SECRET"))
        XCTAssertEqual(results.count, 4)
    }

    // MARK: Connection tests, starts and model lists stop only their own process

    private static let config = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
    private var probes: URL { support.appendingPathComponent("probes") }
    private var pidFile: URL { support.appendingPathComponent("server.pid") }

    private func launches(_ mode: String) -> [Launch] {
        guard let log = try? String(contentsOf: support.appendingPathComponent("launched.jsonl"), encoding: .utf8) else { return [] }
        return log.split(separator: "\n").compactMap { try? JSONDecoder().decode(Launch.self, from: Data($0.utf8)) }
            .filter { $0.mode == mode }
    }

    private func probeFolders() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: probes.path)) ?? [] }

    private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private func probe(timeout: Duration = .seconds(15)) async -> ModelConnectionTest {
        let cli = Self.fakeCLI
        return await OpenCodeSession.testConnection(Self.config, locate: { cli }, supportDirectory: support,
                                                    signInFile: signInFile, timeout: timeout)
    }

    /// Another process of the user's, which nothing here may stop.
    private func bystander() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    func testAConnectionTestRunsInAFolderOfItsOwnAndLeavesTheConversationAlone() async throws {
        try signIn("account-A")
        let first = try await turn("first")
        let record = try String(contentsOf: pidFile, encoding: .utf8)
        XCTAssertEqual(OpenCodeProcessRecord(line: record)?.pid, first.pid)

        let test = await probe()
        XCTAssertTrue(test.ok, test.message)
        let sent = try XCTUnwrap(allSent().last)
        XCTAssertNotEqual(sent.pid, first.pid)
        let folder = URL(fileURLWithPath: sent.dir)
        XCTAssertEqual(folder.deletingLastPathComponent().lastPathComponent, "probes")
        XCTAssertEqual(folder.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, support.lastPathComponent)
        XCTAssertEqual(sent.account, "account-A", "the sign-ins where OpenCode keeps them, not a copy")
        XCTAssertFalse(sent.conversation.contains("first"))
        XCTAssertFalse(alive(sent.pid))
        XCTAssertEqual(probeFolders(), [])
        XCTAssertEqual(try String(contentsOf: pidFile, encoding: .utf8), record, "the conversation's pid file is untouched")
        XCTAssertFalse(session.accountMayHaveChanged)

        let next = try await answered("second")
        XCTAssertEqual(next.pid, first.pid)
        XCTAssertEqual(next.session, first.session)
        XCTAssertTrue(next.conversation.contains("first"))
    }

    func testTwoConnectionTestsAtOnceKeepToThemselves() async throws {
        try signIn("account-A")
        async let one = probe()
        async let two = probe()
        let results = await [one, two]
        XCTAssertTrue(results.allSatisfy(\.ok), "\(results)")
        let sent = try allSent()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.map(\.pid)).count, 2)
        XCTAssertEqual(Set(sent.map(\.dir)).count, 2)
        XCTAssertEqual(Set(sent.map(\.account)), ["account-A"])
        XCTAssertFalse(sent.contains { alive($0.pid) })
        XCTAssertEqual(probeFolders(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path), "nothing is written for the conversation")
    }

    func testACancelledOrTimedOutConnectionTestStopsOnlyItsOwnServerAndCanBeRetried() async throws {
        try signIn("account-A")
        let first = try await turn("first")
        try failServer(at: "silent") // Servers started from here on take messages and never answer.

        let timedOut = await probe(timeout: .seconds(2))
        XCTAssertFalse(timedOut.ok)
        XCTAssertEqual(timedOut.message, L10n.format("opencode.test.no_answer_within", "2"))

        let count = try allSent().count
        let running = Task { await self.probe() }
        await waitUntil(timeout: 15, "the test's message") { (try? allSent().count) == count + 1 }
        let probeSent = try XCTUnwrap(allSent().last)
        XCTAssertEqual(URL(fileURLWithPath: probeSent.dir).deletingLastPathComponent().lastPathComponent, "probes")
        XCTAssertNotEqual(probeSent.pid, first.pid, "never the conversation's server")
        let probePID = probeSent.pid
        running.cancel()
        let cancelled = await running.value
        XCTAssertFalse(cancelled.ok)
        XCTAssertNil(cancelled.totalMs, "a cancel, not a time-out")
        XCTAssertFalse(alive(probePID))

        let startsBefore = launches("serve").count
        let early = Task { await self.probe() }
        early.cancel() // Before it began: the task runs on this actor only once the test waits.
        let skipped = await early.value
        XCTAssertFalse(skipped.ok)
        XCTAssertEqual(launches("serve").count, startsBefore, "nothing was started")

        for launch in launches("serve") where launch.pid != first.pid { XCTAssertFalse(alive(launch.pid), "\(launch)") }
        XCTAssertEqual(probeFolders(), [])
        XCTAssertTrue(alive(first.pid), "the conversation's server runs on")

        try FileManager.default.removeItem(at: support.appendingPathComponent("fails"))
        let retried = await probe()
        XCTAssertTrue(retried.ok, retried.message)
        let next = try await answered("second")
        XCTAssertEqual(next.pid, first.pid)
        XCTAssertEqual(next.session, first.session)
        XCTAssertTrue(next.conversation.contains("first"))
        assertNoStderr()
    }

    func testAStartCancelledOrTimedOutBeforeItsPortStopsOnlyItsOwnProcess() async throws {
        try failServer(at: "noport")
        let cli = Self.fakeCLI
        let support: URL = self.support
        let other = try bystander()
        defer { other.terminate() }

        let starting = Task { try await OpenCodeServerProcess.launch(executable: cli, agentPrompt: "", supportDirectory: support, onExit: {}) }
        await waitUntil(timeout: 15, "the start") { launches("serve").count == 1 && FileManager.default.fileExists(atPath: pidFile.path) }
        let pid = try XCTUnwrap(launches("serve").first).pid
        starting.cancel()
        do {
            _ = try await starting.value
            XCTFail("a cancelled start returns no server")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(alive(pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))

        do {
            _ = try await OpenCodeServerProcess.launch(executable: cli, agentPrompt: "", supportDirectory: support, portTimeout: 3, onExit: {})
            XCTFail("no port, no server")
        } catch {
            XCTAssertEqual(error as? OpenCodeError, .launchFailed(""), "a start that never said its port is not a cancel")
        }
        XCTAssertFalse(launches("serve").contains { alive($0.pid) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))

        let startsBefore = launches("serve").count
        let early = Task { try await OpenCodeServerProcess.launch(executable: cli, agentPrompt: "", supportDirectory: support, onExit: {}) }
        early.cancel()
        do {
            _ = try await early.value
            XCTFail("a start cancelled before it began returns no server")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(launches("serve").count, startsBefore, "nothing was started")
        XCTAssertTrue(other.isRunning, "another process is left alone")

        try FileManager.default.removeItem(at: support.appendingPathComponent("fails"))
        // A connection test a crashed Hyperglide left behind goes with the next ordinary start; this one's stays.
        let abandoned = probes.appendingPathComponent("4242-1-2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        let ours = try XCTUnwrap(OpenCodeServerProcess.makeProbeFolder(in: probes))
        let server = try await OpenCodeServerProcess.launch(executable: cli, agentPrompt: "", supportDirectory: support, onExit: {})
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ours.path))
        let started = try XCTUnwrap(launches("serve").last).pid
        XCTAssertEqual(try String(contentsOf: pidFile, encoding: .utf8), OpenCodeProcessRecord.running(pid: started)?.record.line)
        server.stop()
        await server.stopped()
        XCTAssertFalse(alive(started))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
    }

    /// An npm or bun wrapper starts the real server as its child: stopping the wrapper alone would leave it running.
    func testAWrappersServerIsStoppedWithItAndNothingElseIs() async throws {
        try signIn("account-A")
        try failServer(at: "wrapper")
        let other = try bystander()
        defer { other.terminate() }
        let test = await probe()
        XCTAssertTrue(test.ok, test.message)
        let wrapper = try XCTUnwrap(launches("serve").last).pid
        let server = try XCTUnwrap(allSent().last).pid
        XCTAssertEqual(launches("serve-child").last?.pid, server, "the wrapper's child answered")
        await waitUntil(timeout: 5, "the wrapper and its server to end") { !alive(wrapper) && !alive(server) }
        XCTAssertEqual(probeFolders(), [])

        // Cancelled before it said its port.
        try failServer(at: "wrapper-noport")
        let cli = Self.fakeCLI
        let support: URL = self.support
        let children = launches("serve-child").count
        let starting = Task { try await OpenCodeServerProcess.launch(executable: cli, agentPrompt: "", supportDirectory: support, onExit: {}) }
        await waitUntil(timeout: 15, "the wrapper's child") { launches("serve-child").count == children + 1 }
        let shim = try XCTUnwrap(launches("serve").last).pid
        let child = try XCTUnwrap(launches("serve-child").last).pid
        starting.cancel()
        do {
            _ = try await starting.value
            XCTFail("a cancelled start returns no server")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await waitUntil(timeout: 5, "the wrapper and its child to end") { !alive(shim) && !alive(child) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
        XCTAssertTrue(other.isRunning, "another process is left alone")
    }

    /// The wait for a server that ignores SIGTERM gives up; its folder and pid file stay until the SIGKILL ended it.
    func testAConnectionTestThatStopsWaitingKeepsItsFolderUntilItsServerIsGone() async throws {
        try failServer(at: "stubborn-silent")
        let cli = Self.fakeCLI
        let test = await OpenCodeSession.testConnection(Self.config, locate: { cli }, supportDirectory: support,
                                                        signInFile: signInFile, timeout: .seconds(3), stopLimit: .milliseconds(200))
        XCTAssertFalse(test.ok)
        let pid = try XCTUnwrap(launches("serve").last).pid
        XCTAssertTrue(alive(pid), "the SIGKILL comes 2 s after the SIGTERM")
        let folder = try XCTUnwrap(probeFolders().first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: probes.appendingPathComponent(folder).appendingPathComponent("server.pid").path))
        await waitUntil(timeout: 15, "the server and its folder to go") { !alive(pid) && probeFolders().isEmpty }
    }

    func testAShutdownDoesNotWaitForALookupThatHangsAndALateLookupStartsNothing() async throws {
        let gate = AsyncGate()
        let cli = Self.fakeCLI
        let returned = OSAllocatedUnfairLock(initialState: false)
        session = OpenCodeSession(configProvider: { Self.config }, locate: {
            await gate.wait()
            returned.withLock { $0 = true }
            return cli
        }, supportDirectory: support, signInFile: signInFile)
        session.warmUp()
        let began = ContinuousClock.now
        await session.shutdownAndWait(limit: .milliseconds(200))
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))

        gate.open() // The lookup comes back after the session moved on.
        await waitUntil(timeout: 5, "the lookup") { returned.withLock { $0 } }
        await settle(300)
        XCTAssertEqual(launches("serve").count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
    }

    func testListingModelsTellsTheStatesApartAndStopsOnlyItsOwnCommand() async throws {
        let cli = Self.fakeCLI
        let support: URL = self.support
        func list(timeout: TimeInterval = 15, installed: Bool = true) async throws -> [String] {
            try await OpenCodeCLI.listModels(supportDirectory: support, locate: { installed ? cli : nil }, timeout: timeout)
        }
        let listFailed = OpenCodeError.failed(L10n.tr("opencode.error.list_failed"))

        let models = try await list()
        XCTAssertEqual(models, ["free-model-free", "paid-model", "other/some-model"])
        do { _ = try await list(installed: false); XCTFail("no CLI") } catch { XCTAssertEqual(error as? OpenCodeError, .notInstalled) }
        try failServer(at: "models-empty")
        let none = try await list()
        XCTAssertEqual(none, [], "no models is not a failure")
        try failServer(at: "models-error")
        do { _ = try await list(); XCTFail("a failing CLI") } catch { XCTAssertEqual(error as? OpenCodeError, listFailed) }

        try failServer(at: "models-hang")
        let other = try bystander()
        defer { other.terminate() }
        let before = launches("models").count
        let listing = Task { try await list() }
        await waitUntil(timeout: 15, "the command") { launches("models").count == before + 1 }
        let pid = try XCTUnwrap(launches("models").last).pid
        listing.cancel()
        do {
            _ = try await listing.value
            XCTFail("a cancelled list")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(alive(pid))

        do { _ = try await list(timeout: 1); XCTFail("a list past its time") } catch {
            XCTAssertEqual(error as? OpenCodeError, listFailed, "a time-out is not a cancel")
        }
        XCTAssertFalse(launches("models").contains { alive($0.pid) })

        let startsBefore = launches("models").count
        let early = Task { try await list() }
        early.cancel()
        do {
            _ = try await early.value
            XCTFail("a list cancelled before it began")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(launches("models").count, startsBefore, "nothing was started")
        XCTAssertTrue(other.isRunning, "another process is left alone")

        // Through a wrapper, the program it started goes too: at a cancel and at the time limit.
        try failServer(at: "wrapper-models-hang")
        for cancels in [true, false] {
            let children = launches("models-child").count
            let wrapped = Task { try await list(timeout: cancels ? 15 : 2) }
            await waitUntil(timeout: 15, "the wrapper's child") { launches("models-child").count == children + 1 }
            let shim = try XCTUnwrap(launches("models").last).pid
            let child = try XCTUnwrap(launches("models-child").last).pid
            if cancels { wrapped.cancel() }
            do {
                _ = try await wrapped.value
                XCTFail("a stopped list")
            } catch {
                XCTAssertTrue(cancels ? error is CancellationError : (error as? OpenCodeError) == listFailed, "\(error)")
            }
            await waitUntil(timeout: 5, "the wrapper and its child to end") { !alive(shim) && !alive(child) }
            XCTAssertTrue(other.isRunning, "another process is left alone")
        }

        try FileManager.default.removeItem(at: support.appendingPathComponent("fails"))
        let again = try await list()
        XCTAssertEqual(again.count, 3)
    }

    /// A server's reply body and its error event quote synthetic secrets; neither reaches a result.
    func testWhatTheServerQuotesInAnErrorNeverReachesAResult() async throws {
        let quoted = ["SYNTH", "sk-synthetic", "example.invalid", "code="]
        func assertNothingQuoted(file: StaticString = #filePath, line: UInt = #line) {
            for result in results { for part in quoted { XCTAssertFalse(result.text?.contains(part) ?? false, file: file, line: line) } }
        }
        try failServer(at: "session-secret")
        try session.send(text: "one", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "a result") { results.count == 1 }
        XCTAssertEqual(results.last?.text, L10n.format("opencode.error.prefix", "HTTP 500"), "the code stays")
        assertNothingQuoted()

        try failServer(at: "error-secret")
        try session.start()
        try session.send(text: "two", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "another result") { results.count == 2 }
        XCTAssertEqual(results.last?.text, L10n.format("http.error.reported", "OpenCode", ""))
        XCTAssertEqual(results.last?.isError, true)
        assertNothingQuoted()
    }

    // MARK: Tasks from an agent, and pictures

    /// The parts of every message of the last session, in order: a text, or "[picture]".
    private func parts() throws -> [[String]] {
        guard let sent = try allSent().last else { return [] }
        let messages = try JSONSerialization.jsonObject(with: Data(sent.conversation.utf8)) as? [[[String: Any]]] ?? []
        return messages.map { $0.map { $0["type"] as? String == "file" ? "[picture]" : $0["text"] as? String ?? "?" } }
    }

    private func use(sendsImages: Bool, answers: [String]) throws {
        session.shutdown()
        try JSONEncoder().encode(answers).write(to: support.appendingPathComponent("answers.json"))
        var config = Self.config
        config.sendsImages = sendsImages
        let (cli, fixed) = (Self.fakeCLI, config)
        session = OpenCodeSession(configProvider: { fixed }, locate: { cli }, supportDirectory: support, signInFile: signInFile)
    }

    private func controller(_ policy: ScreenshotPolicy) -> (AgentController, MockExecutor) {
        let executor = MockExecutor()
        let settings = AgentSettings(screenshotPolicy: policy, settleDelayMs: 0, sparseElementThreshold: 1, instantCommands: false)
        return (AgentController(session: session, perception: MockPerception(), executor: executor, ui: MockUI(), settings: { settings }), executor)
    }

    private let notes = TaskApp(bundleID: "com.apple.Notes", name: "Notatki")

    func testTheBlockOfAnAgentsTaskComesBeforeThePicture() async throws {
        try use(sendsImages: true, answers: ["look screenshot\n", "done\n"])
        let (agent, _) = controller(.always)
        XCTAssertTrue(agent.startAgentTask("zadanie", app: notes))
        await waitUntil(timeout: 15) { !agent.phase.isBusy }
        XCTAssertEqual(agent.agentTask?.status.state, .done)
        let parts = try parts()
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.count, 2)
        XCTAssertTrue(parts.first?.first?.hasPrefix("<task_rules app=\"Notatki\" images=\"yes\"/>\n\n<screen") == true, "\(parts)")
        XCTAssertEqual(parts.first?.last, "[picture]")
        XCTAssertEqual(parts.last?.first, "[picture]", "the messages after it are as they were")
    }

    func testAnAgentsTaskOnAModelWithoutPicturesEndsAtTheSecondRequest() async throws {
        for policy in [ScreenshotPolicy.auto, .always] {
            try use(sendsImages: false, answers: ["say \"Patrzę.\"\nlook screenshot\n", "look\n", "look screenshot\n", "type \"za późno\"\ndone\n"])
            let before = try allSent().count
            let (agent, executor) = controller(policy)
            XCTAssertTrue(agent.startAgentTask("zadanie", app: notes))
            await waitUntil(timeout: 15) { !agent.phase.isBusy }
            await settle()
            XCTAssertEqual(agent.agentTask?.status.reason, .screenUnreadable, "\(policy)")
            XCTAssertEqual(agent.agentTask?.answer, "Patrzę.")
            XCTAssertFalse(executor.performed.contains(.type("za późno")))
            XCTAssertEqual(try allSent().count - before, 3, "\(policy)")
            let parts = try parts()
            XCTAssertFalse(parts.joined().contains("[picture]"))
            XCTAssertTrue(parts.first?.first?.hasPrefix("<task_rules app=\"Notatki\" images=\"no\"/>\n\n<screen") == true, "\(policy): \(parts)")
            XCTAssertTrue(parts.dropFirst().first?.joined().contains("screenshot") == true, "the first request gets an answer")
        }
    }

    func testTheUsersOwnTasksSendTheSameParts() async throws {
        for policy in [ScreenshotPolicy.auto, .always] {
            for sendsImages in [true, false] { try await assertOwnTask(policy, sendsImages: sendsImages) }
        }
    }

    /// The same session, one conversation after the other.
    func testWhatAnAgentsTaskNeedsEndsWithIt() async throws {
        try use(sendsImages: false, answers: [])
        var unread = 0
        session.eventHandler = { [unowned self] in
            if case let .result(result) = $0 { results.append(result) }
            if $0 == .pictureNotRead { unread += 1 }
        }
        let note = HTTPModelHistory.imageUnsupportedNote
        _ = try await turn(TurnMessage.agentTask("a", app: "N", images: true, observation: "<screen/>"), image: image)
        _ = try await turn("dalej", image: image)
        _ = try await turn("bez zrzutu")
        XCTAssertEqual(try parts(), [["<task_rules app=\"N\" images=\"no\"/>\n\n<screen/>\n\n<user>a</user>", note], ["dalej", note], ["bez zrzutu"]])
        XCTAssertEqual(unread, 2)
        for restarts in [false, true] { // The user's own words also end it without a new conversation.
            if restarts { try session.restart(config: nil) }
            _ = try await turn(restarts ? "następca" : TurnMessage.task("moje", observation: "<screen/>"), image: image)
            _ = try await turn("dalej", image: image)
            XCTAssertEqual(try parts().suffix(2).map(\.count), [1, 1], "\(restarts)")
            XCTAssertEqual(unread, 2, "\(restarts)")
            if !restarts { _ = try await turn(TurnMessage.agentTask("b", app: "N", images: true, observation: "<screen/>")) }
        }
    }

    private func assertOwnTask(_ policy: ScreenshotPolicy, sendsImages: Bool) async throws {
        try use(sendsImages: sendsImages, answers: Array(repeating: "look screenshot\n", count: 3) + ["done\n"])
        var events: [ClaudeEvent] = []
        let (agent, _) = controller(policy)
        let handler = session.eventHandler
        session.eventHandler = { events.append($0); handler?($0) }
        agent.submit("moje zadanie", source: .typed)
        await waitUntil(timeout: 15) { !agent.phase.isBusy }
        XCTAssertFalse(events.contains(.pictureNotRead))
        let parts = try parts()
        XCTAssertEqual(parts.count, 4, "\(policy) \(sendsImages)")
        for (index, message) in parts.enumerated() {
            let hasPicture = sendsImages && (policy == .always || index > 0)
            XCTAssertEqual(message.count, hasPicture ? 2 : 1, "\(policy) \(sendsImages) \(index)")
            if hasPicture { XCTAssertEqual(message.first, "[picture]") }
            XCTAssertTrue(message.last?.hasPrefix("<screen time=") == true)
            XCTAssertTrue(message.last?.hasSuffix(index == 0 ? "<user>moje zadanie</user>" : "Continue the task. Reply with commands only.") == true)
        }
    }

    // MARK: Accounts

    func testANewConversationAfterAnotherSignInUsesThatAccountWithoutTheHistory() async throws {
        try signIn("account-A")
        let first = try await turn("SECRET-A", image: image)
        XCTAssertEqual(first.account, "account-A")
        XCTAssertTrue(first.conversation.contains(image.base64EncodedString()))

        try signIn("account-B")
        XCTAssertTrue(session.accountMayHaveChanged)
        try session.restart(config: nil)
        for text in ["hello B", "more B"] {
            let sent = try await turn(text)
            XCTAssertEqual(sent.account, "account-B", "not the account the old server had read")
            XCTAssertNotEqual(sent.pid, first.pid)
            XCTAssertFalse(sent.conversation.contains("SECRET-A"))
            XCTAssertFalse(sent.conversation.contains(image.base64EncodedString()))
            XCTAssertTrue(sent.conversation.contains("hello B"), "B's own conversation goes on")
        }
        XCTAssertFalse(session.accountMayHaveChanged)
    }

    func testSigningInForTheFirstTimeAndSigningOutCountAsChanges() async throws {
        let signedOut = try await turn("one")
        XCTAssertEqual(signedOut.account, "")
        XCTAssertFalse(session.accountMayHaveChanged, "no sign-ins is a known state")

        try signIn("account-A")
        try session.restart(config: nil)
        let signedIn = try await turn("two")
        XCTAssertEqual(signedIn.account, "account-A")

        try FileManager.default.removeItem(at: signInFile)
        try session.restart(config: nil)
        let signedOutAgain = try await turn("three")
        XCTAssertEqual(signedOutAgain.account, "")
    }

    func testSteadySignInsKeepTheHistoryBetweenTurnsAndTheServerBetweenConversations() async throws {
        try signIn("account-A")
        let first = try await turn("first")
        let second = try await turn("second")
        XCTAssertEqual(second.session, first.session)
        XCTAssertTrue(second.conversation.contains("first"))

        try session.restart(config: nil)
        let third = try await turn("third")
        XCTAssertEqual(third.pid, first.pid, "the warm server is kept")
        XCTAssertNotEqual(third.session, first.session)
        XCTAssertFalse(third.conversation.contains("first"))
    }

    /// OpenCode rewrites the file when it renews a token, which looks like another sign-in: nothing tells them apart
    /// without reading the file, so the conversation ends there, and nothing more is added to it.
    func testARewrittenSignInFileEndsTheConversation() async throws {
        try signIn("account-A")
        let first = try await turn("first")
        try signIn("account-A")
        XCTAssertTrue(session.accountHasChanged)
        try await refusedTurn("second")
        try await refusedTurn("third")

        try session.restart(config: nil)
        let fresh = try await turn("second")
        XCTAssertNotEqual(fresh.pid, first.pid)
        XCTAssertFalse(fresh.conversation.contains("first"))
    }

    /// OpenCode 2 imports the file once and never writes it again: that it stays the same proves nothing.
    func testAServerThatKeepsSignInsElsewhereGetsOneMessagePerConversation() async throws {
        try await assertOneMessagePerConversation(version: "2.0.1")
    }

    func testAServerThatDoesNotSayItsVersionGetsOneMessagePerConversation() async throws {
        try await assertOneMessagePerConversation(version: "")
    }

    private func assertOneMessagePerConversation(version: String) async throws {
        try Data(version.utf8).write(to: support.appendingPathComponent("version"))
        try signIn("account-A")
        try session.start()
        XCTAssertFalse(session.accountMayHaveChanged, "warming up says nothing to anyone")
        let first = try await turn("first")
        XCTAssertTrue(session.accountMayHaveChanged)
        XCTAssertFalse(session.accountHasChanged, "its reply still counts")
        try await refusedTurn("second")

        try session.restart(config: nil)
        XCTAssertFalse(session.accountMayHaveChanged)
        let fresh = try await turn("second")
        XCTAssertNotEqual(fresh.pid, first.pid, "a server that reads the sign-ins anew")
        XCTAssertFalse(fresh.conversation.contains("first"))
    }

    func testASignInWhileTheServerStartsSendsNothing() async throws {
        let gate = AsyncGate()
        let cli = Self.fakeCLI
        let config = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
        session = OpenCodeSession(configProvider: { config }, locate: { await gate.wait(); return cli },
                                  supportDirectory: support, signInFile: signInFile)
        session.eventHandler = { [unowned self] in if case let .result(result) = $0 { results.append(result) } }
        try signIn("account-A")
        try session.send(text: "SECRET-A", imageJPEG: image, priority: nil)
        try signIn("account-B")
        gate.open()
        await waitUntil(timeout: 15, "a result") { results.count == 1 }
        XCTAssertEqual(results[0].terminalReason, TurnResult.connectionChangedReason)
        XCTAssertTrue(try allSent().isEmpty)

        try session.restart(config: nil)
        let next = try await turn("hello B")
        XCTAssertEqual(next.account, "account-B")
    }

    func testAQueuedMessageIsNotSentAfterAnotherSignIn() async throws {
        try signIn("account-A")
        try session.send(text: "HOLD first", imageJPEG: nil, priority: nil)
        await waitUntil(timeout: 15, "the first message") { (try? allSent().count) == 1 }
        try session.send(text: "SECRET-A", imageJPEG: image, priority: nil)
        try signIn("account-B")
        try Data().write(to: support.appendingPathComponent("release"))
        await waitUntil(timeout: 15, "a result for each message") { results.count == 2 }
        XCTAssertEqual(results[0].isError, false)
        XCTAssertEqual(results[1].terminalReason, TurnResult.connectionChangedReason)
        XCTAssertEqual(try allSent().count, 1)
    }

    // MARK: The mark

    func testTheMarkNeedsNoAccessToTheContent() throws {
        XCTAssertEqual(OpenCodeSignInMark(file: signInFile), .absent)
        try signIn("account-A")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: signInFile.path)
        let mark = OpenCodeSignInMark(file: signInFile)
        XCTAssertNotEqual(mark, .unknown)
        XCTAssertTrue(mark.isSame(as: OpenCodeSignInMark(file: signInFile)))
        XCTAssertFalse("\(mark)".contains("account-A"))
        try signIn("account-B")
        XCTAssertFalse(mark.isSame(as: OpenCodeSignInMark(file: signInFile)), "same size, another file")
    }

    func testAnUnknownMarkNeverCountsAsTheSameAccount() {
        XCTAssertFalse(OpenCodeSignInMark.unknown.isSame(as: .unknown))
        XCTAssertTrue(OpenCodeSignInMark.absent.isSame(as: .absent))
    }

    func testOnlyVersionsKnownToKeepTheirSignInsInTheFileCount() {
        for version in ["1.18.3", "1.0.0"] { XCTAssertTrue(OpenCodeCLI.keepsSignInsInFile(version: version), version) }
        for version in ["2.0.0", "10.1.0", "0.0.0-beta-18743", "0.15.2", "1.18.3-beta-2", "1.18", "1..3", "1.18.3.4", "v1.18.3", "dev", "", nil] {
            XCTAssertFalse(OpenCodeCLI.keepsSignInsInFile(version: version), version ?? "none")
        }
    }

    func testTheSignInFileFollowsOpenCodesDataFolder() {
        XCTAssertEqual(OpenCodeCLI.signInFile(environment: ["HOME": "/Users/x"]).path, "/Users/x/.local/share/opencode/auth.json")
        XCTAssertEqual(OpenCodeCLI.signInFile(environment: ["HOME": "/Users/x", "XDG_DATA_HOME": "/data"]).path, "/data/opencode/auth.json")
    }
}
