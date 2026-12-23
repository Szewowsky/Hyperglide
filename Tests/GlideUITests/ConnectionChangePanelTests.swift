import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// What the command bar keeps when the agent says that the connection behind the conversation is gone: the real bar
/// (offscreen) behind the app's own `AgentUIFanout`.
@MainActor
final class ConnectionChangePanelTests: XCTestCase {
    private var suite = ""
    private var folder: URL!
    private var panel: CommandPanelController!
    private var ui: AgentUIFanout!
    private var model: CommandPanelModel { panel.model }

    override func setUp() async throws {
        suite = "app.glide.tests.connection-\(UUID().uuidString)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!)
        settings.cliInstallCheck = { _ in false }
        // Isolated keys: no environment, no Keychain.
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        ui = AgentUIFanout(panel: panel, speaker: ReplySpeaker(settings: settings), isVoiceCaptureActive: { false })

        ui.agentTaskStarted("SECRET-A question")
        ui.agentPhaseChanged(.thinking)
        ui.agentSaid("SECRET-A answer")
        ui.agentSaying("SECRET-A preview")
    }

    override func tearDown() async throws {
        panel.hide()
        ui = nil
        panel = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// The agent's calls, in its order.
    private func endTask(unsent: String?) {
        ui.agentConnectionChanged(unsent: unsent)
        ui.agentError("changed")
        ui.agentPhaseChanged(.error("changed"))
        if let unsent { ui.agentInstructionNotSent(unsent) }
    }

    func testNothingOfTheEarlierConversationStays() {
        var cleared = 0
        ui.onConnectionChanged = { cleared += 1 }
        endTask(unsent: nil)
        XCTAssertEqual(model.shownMessages.map(\.text), ["changed"])
        XCTAssertNil(model.retryInstruction, "what the earlier account was sent isn't offered to another one")
        XCTAssertNil(model.latestReply)
        XCTAssertEqual(model.input, "")
        XCTAssertEqual(cleared, 1)
    }

    func testWordsThatWereNeverSentCanBeTriedAgain() {
        endTask(unsent: "my words")
        XCTAssertEqual(model.shownMessages.map(\.text), ["my words", "changed"])
        XCTAssertEqual(model.retryInstruction, "my words")
        XCTAssertEqual(model.input, "my words")
    }

    func testANewerDraftAndTheNotesStay() async throws {
        let notes = NoteArchive(root: folder.appendingPathComponent("notes"))
        try await notes.save(ClipNote(kind: .text, source: "Test", caption: "my note"))
        model.input = "newer draft"
        endTask(unsent: "my words")
        XCTAssertEqual(model.input, "newer draft")
        XCTAssertEqual(model.retryInstruction, "my words")
        let kept = try await notes.list()
        XCTAssertEqual(kept.map(\.caption), ["my note"])
    }

    private final class Delegate: PanelDelegate {
        var mayRetry = false
        var submitted: [String] = []
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() {}
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    func testTryAgainAsksBeforeItTakesTheInstruction() {
        let delegate = Delegate()
        panel.delegate = delegate
        ui.guardRetry { [unowned self] in
            if !delegate.mayRetry { self.ui.agentConnectionChanged(unsent: nil) } // As the agent does.
            return delegate.mayRetry
        }
        ui.agentError("down")
        ui.agentPhaseChanged(.error("down"))
        XCTAssertEqual(model.retryInstruction, "SECRET-A question")
        model.input = "newer draft"
        model.onRetry()
        XCTAssertTrue(delegate.submitted.isEmpty, "said to another connection")
        XCTAssertNil(model.retryInstruction)
        XCTAssertTrue(model.shownMessages.isEmpty)
        XCTAssertEqual(model.input, "newer draft")

        delegate.mayRetry = true
        ui.agentTaskStarted("my words")
        ui.agentPhaseChanged(.thinking)
        ui.agentError("down")
        ui.agentPhaseChanged(.error("down"))
        model.onRetry()
        XCTAssertEqual(delegate.submitted, ["my words"])
    }

    /// The bar's own reset, for the app to call instead of reaching into the model.
    func testTheBarsResetKeepsOnlyUnsentWordsAndTheNewerDraft() {
        model.input = "newer draft"
        panel.connectionChanged(unsent: "my words")
        XCTAssertEqual(model.shownMessages.map(\.text), ["my words"])
        XCTAssertNil(model.latestReply)
        XCTAssertEqual(model.input, "newer draft")
        panel.connectionChanged(unsent: nil)
        XCTAssertTrue(model.shownMessages.isEmpty)
        XCTAssertEqual(model.input, "newer draft")
    }

    /// Words put back because a connection that is gone never got them belong to it: the next change takes them away.
    func testWordsPutBackForAGoneConnectionLeaveWithTheNextChange() {
        panel.connectionChanged(unsent: "my words")
        panel.instructionNotSent("my words")
        XCTAssertEqual(model.input, "my words", "offered for the user to send on their own")
        panel.connectionChanged(unsent: nil)
        XCTAssertEqual(model.input, "", "never offered to yet another account")
        XCTAssertTrue(model.shownMessages.isEmpty)
    }

    func testAnEditMakesWordsThatWerePutBackTheUsers() {
        panel.instructionNotSent("my words")
        // The user edits the field, even back to the same words: they are a draft now.
        model.input = "my word"
        model.onTextEdited()
        model.input = "my words"
        model.onTextEdited()
        panel.connectionChanged(unsent: nil)
        XCTAssertEqual(model.input, "my words")
    }

    func testDraftsAndWordsKeptForSetupStayThroughAChange() {
        // Kept because AI was skipped or a key was missing: still there to send once it is set up.
        panel.instructionNotSent("my words")
        model.input = ""
        panel.preserveDraftIfEmpty("for setup")
        panel.connectionChanged(unsent: nil)
        XCTAssertEqual(model.input, "for setup")

        // A newer draft is never replaced, nor taken away by the change after.
        panel.debugSetInput("newer draft")
        panel.instructionNotSent("my words")
        XCTAssertEqual(model.input, "newer draft")
        panel.connectionChanged(unsent: nil)
        XCTAssertEqual(model.input, "newer draft")
    }

    func testATaskOnAnotherConnectionStartsWithItsOwnWords() {
        ui.agentPhaseChanged(.idle)
        ui.agentConnectionChanged(unsent: nil)
        ui.agentTaskStarted("hello B")
        XCTAssertEqual(model.shownMessages.map(\.text), ["hello B"])
    }
}
