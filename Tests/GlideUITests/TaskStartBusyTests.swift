import AppKit
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// Every kind of work of section 2 holds a task from an agent back, each on its own. The bar, the library and the condition are the
/// app's; the microphone, the clip and the task are played.
@MainActor
final class TaskStartBusyTests: XCTestCase {
    private var root: URL!
    private var panel: CommandPanelController!
    private var library: SkillLibrary!
    private var store: SkillLibraryStore!
    private var form: ValuesWindow!
    private var isWorking = false, isVoiceActive = false, isShortcutHeld = false, isRecognizing = false, isStandbyListening = false
    private var isClipUnderWay = false, isReadingAloud = false, isTryingMicrophone = false

    private var gate: SkillAgentStartGate {
        SkillAgentStartGate(panel: panel, library: library, isBusyElsewhere: { [unowned self] in isWorking }, isVoiceCaptureActive: { [unowned self] in isVoiceActive },
                            isShortcutSessionActive: { [unowned self] in isShortcutHeld }, isRecognizingWords: { [unowned self] in isRecognizing },
                            isStandbyListeningForCommand: { [unowned self] in isStandbyListening })
    }
    private var connections: MCPConnections!
    private var access: MCPAccess!
    private var client: PipeClient?
    private var isBusy: Bool {
        TaskStartBusy(gate: gate, connections: connections, isClipUnderWay: { [unowned self] in isClipUnderWay }, isReadingAloud: { [unowned self] in isReadingAloud },
                      isTryingMicrophone: { [unowned self] in isTryingMicrophone }).isBusy
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "tb-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        let defaults = InMemoryDefaults(), studio = GlideStudioMode(defaults: defaults)
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: AppSettings(defaults: defaults), offscreen: true, keys: keys, studioMode: studio, defaults: defaults)
        usePolishInterface()
        store = SkillLibraryStore(root: root.appending(path: "skills"), keychain: FakeSkillIntegrityKeychain())
        _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWpisz tytuł.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł"]))
        form = ValuesWindow(polish: true)
        let run = SkillRunSetup(fillsFields: true, hands: form, makeSession: { _, _ in DemoSession([]) }, isBusyElsewhere: { false })
        library = SkillLibrary(store: store, studioMode: studio, offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: form, catalogue: form.catalogue, recipient: { SkillRecipient(provider: "Dostawca", model: "Model") }, run: run),
                               announce: { _ in }, yieldToPreviousApp: {})
        library.review?.noticeEvents = { _ in {} }
        let access = MCPAccess(storage: MemoryStorage()), root = root!, store = store!
        self.access = access
        connections = MCPConnections(access: access) {
            MCPServer(directory: root.appending(path: "m"), access: access, trust: .controlled(requirement: nil), shelf: NoteArchive(root: root.appending(path: "polka")), skills: store, onCard: $0)
        }
        XCTAssertTrue(connections.start())
        XCTAssertFalse(isBusy)
    }

    override func tearDown() async throws {
        client?.close()
        connections.stop()
        library.review?.closeNow()
        library.closeWindowForTesting()
        panel.hide()
        try? FileManager.default.removeItem(at: root)
    }

    private func check(_ begin: () -> Void, _ end: () -> Void, file: StaticString = #filePath, line: UInt = #line) {
        begin()
        XCTAssertTrue(isBusy, file: file, line: line)
        end()
        XCTAssertFalse(isBusy, "over", file: file, line: line)
    }

    func testATaskOrACommand() { check({ isWorking = true }, { isWorking = false }) }
    func testTheMicrophone() { check({ isVoiceActive = true }, { isVoiceActive = false }) }
    func testTheShortcutForTalking() { check({ isShortcutHeld = true }, { isShortcutHeld = false }) }
    func testTheBarListening() { check({ panel.setListening(true) }, { panel.setListening(false) }) }
    func testWordsThatSettle() { check({ panel.model.settlingTranscript = "słowa" }, { panel.model.settlingTranscript = nil }) }
    func testWordsBeingRecognized() { check({ isRecognizing = true }, { isRecognizing = false }) }
    func testStandbyWaitingForTheCommand() { check({ isStandbyListening = true }, { isStandbyListening = false }) }
    func testAnAnswerReadAloud() { check({ isReadingAloud = true }, { isReadingAloud = false }) }
    func testATrialOfTheMicrophone() { check({ isTryingMicrophone = true }, { isTryingMicrophone = false }) }
    func testAClipOfAstraToTheEndOfItsAnalysis() { check({ isClipUnderWay = true }, { isClipUnderWay = false }) }
    func testAQuestionInTheBar() { check({ _ = panel.requestAppleSpeechConsent() }, { panel.cancelAppleSpeechConsent() }) }

    func testAReviewOfASkill() async throws {
        let skill = try await store.readVerified(name: "film-test")
        check({ XCTAssertTrue(library.review!.open(skill)) }, { library.review?.closeNow() })
    }

    func testAnEditOfASkill() async throws {
        await library.reload()
        library.beginNewDraft()
        XCTAssertNotNil(library.draft)
        check({}, { library.discardDraft() })
    }

    /// The card with the code, and nothing else: neither the gate nor `isWorking` knows of it here.
    private func pairingCard() async throws -> UUID {
        let directory = root.appending(path: "m"), client = await Task.detached { PipeClient(directory, name: "Klient testowy") }.value
        self.client = client
        _ = await client.call("pair_status")
        for _ in 0..<500 where connections.card == nil { try await Task.sleep(for: .milliseconds(5)) }
        return try XCTUnwrap(connections.card).id
    }

    func testACardOfAConnection() async throws {
        let card = try await pairingCard()
        XCTAssertFalse(gate.isBusyForTask)
        XCTAssertTrue(isBusy)
        XCTAssertEqual(connections.answer(card, approve: false), .accepted)
        for _ in 0..<500 where connections.card != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(isBusy)
    }

    func testAQuestionAboutAFolder() async throws {
        let card = try await pairingCard(), folder = root.appending(path: "obrazy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(connections.answer(card, approve: true, grants: [.shelf]), .accepted)
        for _ in 0..<500 where connections.card != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(isBusy)
        connections.propose(folder, for: try XCTUnwrap(connections.connections.first?.id), now: 100)
        XCTAssertNotNil(connections.folderQuestion)
        XCTAssertFalse(gate.isBusyForTask)
        XCTAssertTrue(isBusy)
        connections.declineProposedFolder()
        XCTAssertFalse(isBusy)
    }

    /// The user went away and left words in the bar and windows open.
    func testWordsNotSentAndOpenWindowsAreNotWork() {
        panel.model.input = "niewysłany tekst"
        panel.focusInput()
        XCTAssertTrue(panel.hasKeyboard)
        library.show()
        XCTAssertFalse(isBusy)
        XCTAssertTrue(gate.isBusy, "an agent's skill still doesn't come over them")
        XCTAssertEqual(panel.model.input, "niewysłany tekst")
    }

    /// `AppDelegate` can't be built in a test: what it gives the condition is checked in its source.
    func testTheAppGivesTheConditionWhatIsReal() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Glide/App/AppDelegate.swift")
        let app = try String(contentsOf: file, encoding: .utf8)
        for text in ["TaskStartBusy(gate: agentStarts.gate, connections: connections,", "isClipUnderWay: { [weak self] in (self?.astraClip?.status ?? .idle) != .idle }",
                     "isReadingAloud: { [weak self] in self?.speaker.isSpeaking ?? true }", "isTryingMicrophone: { MicrophoneCheck.shared.phase != .idle }",
                     "agent.phase.isBusy || localCommands.isBusy || panel.hasPendingConfirmation || isAstraClipCapturing",
                     "TaskModel.obstacle(agent: self.agent, configured: self.settings.model, mayStart: self.modelMayStartNow)",
                     "sinceInput: { [weak self] in self?.activity.secondsSinceInput ?? 0 }", "return self?.activity.isWatchingRealInput ?? false",
                     "activity.onRealInput = { [weak remote] in remote?.noteInput() }"] {
            XCTAssertEqual(app.components(separatedBy: text).count - 1, 1, text)
        }
    }
}
