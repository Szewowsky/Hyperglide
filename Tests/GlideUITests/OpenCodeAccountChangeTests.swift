import CoreGraphics
import XCTest
@testable import Glide
@testable import GlideCore

/// Another OpenCode sign-in between tasks, through the real agent loop, router and session, against the scripted
/// server `Fixtures/fake-opencode.py` with made-up sign-ins in a temporary folder.
@MainActor
final class OpenCodeAccountChangeTests: XCTestCase {
    private static let fakeCLI = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("GlideCoreTests/Fixtures/fake-opencode.py").path

    /// Always the same window, so a later screen in one conversation may go out as a change list.
    private final class Screen: Perceiving {
        var holds = false
        private(set) var looks = 0

        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            looks += 1
            while holds { try? await Task.sleep(for: .milliseconds(2)) }
            let elements = (1...20).map {
                UIElementInfo(id: $0, role: "AXButton", label: "Button \($0)",
                              frame: CGRect(x: 20, y: CGFloat(30 * $0), width: 40, height: 20))
            }
            return ScreenObservation(appName: "TestApp", windowTitle: "Window", canvas: .unknown, elements: elements,
                                     screenshotJPEG: nil, accessibilityAvailable: true, screenRecordingAvailable: false)
        }
    }

    private final class Executor: ActionExecuting {
        func modelHandedOver() {}
        weak var delegate: ActionExecutorDelegate?
        var isPaused = false
        private(set) var enqueued: [Action] = []
        func enqueue(_ action: Action) { enqueued.append(action) }
        func drain() async {}
        func cancelAll() {}
        func takeFeedback() -> [String] { [] }
    }

    private final class UI: AgentUI {
        private(set) var errors: [String] = []
        private(set) var notSent: [String] = []
        private(set) var connectionChanges = 0
        func agentInstructionNotSent(_ instruction: String) { notSent.append(instruction) }
        func agentConnectionChanged(unsent: String?) { connectionChanges += 1 }
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) { errors.append(text) }
        func agentConfirm(_ question: String) async -> Bool { false }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    private struct Sent: Decodable {
        let pid: Int32
        let account: String
        let session: String
        let conversation: String
    }

    private var support: URL!
    private var router: ModelSessionRouter!
    private var screen: Screen!
    private var executor: Executor!
    private var ui: UI!
    private var controller: AgentController!

    private var signInFile: URL { support.appendingPathComponent("auth.json") }

    override func setUp() async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.fakeCLI)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("glide-opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.support = support
        let config = ModelPreset.opencode.makeConfig(model: "some/model", systemPrompt: "S")
        let cli = Self.fakeCLI
        let signInFile = self.signInFile
        router = ModelSessionRouter(
            wantsAPI: { true },
            makeClaude: { fatalError("Claude Code is not selected") },
            makeHTTP: { fatalError("no HTTP provider is selected") },
            wantsOpenCode: { true },
            makeOpenCode: {
                OpenCodeSession(configProvider: { config }, locate: { cli }, supportDirectory: support, signInFile: signInFile)
            })
        screen = Screen()
        executor = Executor()
        ui = UI()
        controller = AgentController(session: router, perception: screen, executor: executor, ui: ui, settings: {
            AgentSettings(model: "opencode/some/model", screenshotPolicy: .never, settleDelayMs: 0,
                          sparseElementThreshold: 5, instantCommands: false,
                          connection: ConnectionIdentity(provider: "opencode"))
        })
        try signIn("account-A")
    }

    override func tearDown() async throws {
        screen.holds = false
        controller.stop()
        router.shutdown()
        controller = nil
        router = nil
        try? FileManager.default.removeItem(at: support)
    }

    private func signIn(_ account: String) throws {
        try Data(account.utf8).write(to: signInFile, options: .atomic)
    }

    private func sent() throws -> [Sent] {
        guard let log = try? String(contentsOf: support.appendingPathComponent("requests.jsonl"), encoding: .utf8) else { return [] }
        return try log.split(separator: "\n").map { try JSONDecoder().decode(Sent.self, from: Data($0.utf8)) }
    }

    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out: \(what)", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Runs one task to its end and returns the one request it made.
    private func runTask(_ instruction: String) async throws -> Sent {
        let before = try sent().count
        let errors = ui.errors
        controller.submit(instruction, source: .typed)
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors, errors)
        let all = try sent()
        XCTAssertEqual(all.count, before + 1)
        return try XCTUnwrap(all.last)
    }

    func testAnotherSignInBetweenTasksCutsOffTheHistory() async throws {
        let first = try await runTask("SECRET-A")
        XCTAssertEqual(first.account, "account-A")
        try signIn("account-B")

        let second = try await runTask("hello B")
        XCTAssertEqual(second.account, "account-B")
        XCTAssertNotEqual(second.session, first.session)
        XCTAssertTrue(second.conversation.contains("hello B"))
        XCTAssertFalse(second.conversation.contains("SECRET-A"))
        XCTAssertTrue(second.conversation.contains("Button 7"), "a new conversation starts with the whole screen")

        let third = try await runTask("more B")
        XCTAssertEqual(third.session, second.session, "B's own conversation goes on")
        XCTAssertTrue(third.conversation.contains("hello B"))
        XCTAssertFalse(third.conversation.contains("SECRET-A"))
    }

    func testUnchangedSignInsKeepTheHistoryBetweenTasks() async throws {
        let first = try await runTask("first task")
        controller.prewarm()
        router.warmUp()
        let second = try await runTask("second task")
        XCTAssertEqual(second.session, first.session)
        XCTAssertTrue(second.conversation.contains("first task"))
    }

    /// Submits a task and holds it while it looks at the screen for its first message.
    private func startHeld(_ instruction: String) async {
        screen.holds = true
        let looks = screen.looks
        controller.submit(instruction, source: .typed)
        await until("the task's look") { screen.looks > looks }
    }

    private func release() throws { try Data().write(to: support.appendingPathComponent("release")) }

    /// Holding the push-to-talk key prewarms, also while a task runs: that must not drop the task's conversation.
    func testPrewarmingDuringATaskNeverDropsItsConversation() async throws {
        let first = try await runTask("first task")
        await startHeld("second task")
        XCTAssertFalse(router.accountMayHaveChanged)
        controller.prewarm()
        router.warmUp()
        XCTAssertTrue(controller.phase.isBusy)
        screen.holds = false
        await until("the second task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors, [])
        let second = try XCTUnwrap(try sent().last)
        XCTAssertEqual(second.session, first.session)
        XCTAssertTrue(second.conversation.contains("first task") && second.conversation.contains("second task"))
        XCTAssertEqual(ui.connectionChanges, 0)
    }

    /// Nor may prewarming hide another sign-in from the task.
    func testAnotherSignInWhileATaskLooksAtTheScreenStopsItUnsent() async throws {
        _ = try await runTask("SECRET-A")
        await startHeld("second task")
        try signIn("account-B")
        XCTAssertTrue(router.accountHasChanged)
        controller.prewarm()
        router.warmUp()
        screen.holds = false
        await until("the second task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertEqual(ui.notSent, ["second task"])
        XCTAssertEqual(ui.connectionChanges, 1)
        XCTAssertEqual(try sent().count, 1)

        let again = try await runTask("second task")
        XCTAssertEqual(again.account, "account-B")
        XCTAssertTrue(again.conversation.contains("second task"))
        XCTAssertFalse(again.conversation.contains("SECRET-A"))
    }

    func testAnotherSignInWhileTheReplyIsOnItsWayDropsIt() async throws {
        controller.submit("HOLD SECRET-A", source: .typed)
        await until("the message") { (try? sent().count) == 1 }
        try signIn("account-B")
        try release()
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertTrue(ui.notSent.isEmpty, "it was sent to A")
        XCTAssertFalse(router.isRunning)

        let next = try await runTask("hello B")
        XCTAssertEqual(next.account, "account-B")
        XCTAssertFalse(next.conversation.contains("SECRET-A"))
    }

    func testAnotherSignInBetweenTwoStepsStopsTheSecond() async throws {
        controller.submit("HOLD LOOK SECRET-A", source: .typed)
        await until("the first step") { (try? sent().count) == 1 }
        let looks = screen.looks
        screen.holds = true
        try release()
        await until("the look for the second step") { screen.looks > looks }
        try signIn("account-B")
        screen.holds = false
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertEqual(try sent().count, 1)
    }

    func testAServerThatDiesBetweenTasksLeavesNothingToTheNextAccount() async throws {
        for warms in [false, true] {
            let first = try await runTask("SECRET-A")
            let changes = ui.connectionChanges
            kill(first.pid, SIGKILL)
            await until("the exit") { !router.isRunning }
            try signIn(warms ? "account-C" : "account-B")
            if warms { router.warmUp() }
            let next = try await runTask("hello")
            XCTAssertEqual(next.account, warms ? "account-C" : "account-B")
            XCTAssertFalse(next.conversation.contains("SECRET-A"))
            XCTAssertEqual(ui.connectionChanges, changes + 1, "what was on show is gone too")
            controller.newConversation()
        }
        XCTAssertEqual(ui.errors, [])
    }

    func testAServerThatDiesDuringATaskEndsItAndTheNextOneWorks() async throws {
        controller.submit("HOLD SECRET-A", source: .typed)
        await until("the message") { (try? sent().count) == 1 }
        kill(try XCTUnwrap(sent().first).pid, SIGKILL)
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertFalse(ui.errors[0].contains("PRIVATE-STDERR"), ui.errors[0])
        XCTAssertTrue(ui.notSent.isEmpty)
        XCTAssertEqual(ui.connectionChanges, 1)

        let next = try await runTask("next")
        XCTAssertFalse(next.conversation.contains("SECRET-A"))
    }

    func testATaskWhoseServerDoesNotStartGivesItsWordsBack() async throws {
        let fails = support.appendingPathComponent("fails")
        try Data("launch".utf8).write(to: fails)
        controller.submit("my words", source: .typed)
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertFalse(ui.errors[0].contains("PRIVATE-STDERR"), ui.errors[0])
        XCTAssertEqual(ui.notSent, ["my words"])
        XCTAssertFalse(controller.mayRepeatWhatIsShown(), "nothing would tell whether the account is still the same")

        try FileManager.default.removeItem(at: fails)
        let sent = try await runTask("my words")
        XCTAssertTrue(sent.conversation.contains("my words"))
    }

    /// A version that keeps its sign-ins where Hyperglide doesn't look: the old file is there and never changes.
    func testAVersionThatProvesNothingNeverContinuesAConversation() async throws {
        try Data("2.0.0".utf8).write(to: support.appendingPathComponent("version"))
        let first = try await runTask("SECRET-A")
        let second = try await runTask("second task")
        XCTAssertNotEqual(second.session, first.session)
        XCTAssertFalse(second.conversation.contains("SECRET-A"))
        XCTAssertEqual(ui.connectionChanges, 1)

        controller.submit("LOOK around", source: .typed)
        await until("the task to end") { !controller.phase.isBusy }
        XCTAssertEqual(ui.errors.count, 1)
        XCTAssertEqual(try sent().count, 3, "its second step isn't sent")
    }
}
