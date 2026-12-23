import AppKit
import Combine
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// What both bars do while a model picked from them is still being checked: nothing is sent, Try Again and the level
/// wait, Escape gives the check up without losing the text, and a pending confirmation still comes first. The real
/// controller offscreen (never on the desktop, never takes the keyboard) on real, isolated `AppSettings`: a pick goes
/// through `requestModelSelection`, whose readiness check answers only when the test says so. No process, no
/// Keychain, no environment.
@MainActor
final class ModelSelectionPanelTests: XCTestCase {
    private let astra = "codex/gpt-6.3-astra"
    private var suite = ""
    private var settings: AppSettings!
    private var keys: APIKeyStore!
    private var readiness: HeldReadiness!
    /// The bar's own Codex account state: never the app's, never a request.
    private var accounts: CodexAccountTracker!
    private var panel: CommandPanelController?
    /// The controller holds its delegate weakly: the test keeps it alive.
    private var delegate: Delegate?

    /// Like the app: a pick asks for the quick choice, and its answer is recorded.
    private final class Delegate: PanelDelegate {
        let settings: AppSettings
        let keys: APIKeyStore
        var submitted: [String] = []
        var answers: [String?] = []
        var voiceCancels = 0
        /// What the app does with a refusal (shows how to repair it), in the tests that need it.
        var onRefusal: @MainActor (String) -> Void = { _ in }
        init(settings: AppSettings, keys: APIKeyStore) {
            self.settings = settings
            self.keys = keys
        }
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() {}
        func panelToggledVoice() {}
        func panelCancelledVoice() { voiceCancels += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {
            settings.requestModelSelection(modelID, keys: keys) { [weak self] problem in
                self?.answers.append(problem)
                if let problem { self?.onRefusal(problem) }
            }
        }
    }

    /// A readiness check that waits until the test answers it.
    @MainActor
    private final class HeldReadiness {
        private var pending: [CheckedContinuation<String?, Never>] = []
        var waiting: Int { pending.count }

        func check() async -> String? {
            await withCheckedContinuation { pending.append($0) }
        }

        func answer(_ problem: String?) {
            guard !pending.isEmpty else { return }
            pending.removeFirst().resume(returning: problem)
        }

        func answerAll() {
            while !pending.isEmpty { answer(nil) }
        }
    }

    override func tearDown() async throws {
        panel?.hide()
        panel = nil
        delegate = nil
        // A check still waiting is answered (late, so ignored by the settings): no continuation is left behind.
        readiness?.answerAll()
        readiness = nil
        accounts = nil
        settings = nil
        keys = nil
        if !suite.isEmpty { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suite = ""
    }

    private func makePanel(hybridBar: Bool = false) -> (CommandPanelController, Delegate) {
        suite = "app.glide.tests.model-selection-panel-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.cliInstallCheck = { _ in false }
        settings.hybridBar = hybridBar
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        settings.effort = "medium"
        let readiness = HeldReadiness()
        self.readiness = readiness
        settings.modelReadinessCheck = { _, _ in await readiness.check() }
        keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                           address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        accounts = CodexAccountTracker()
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, codexAccounts: accounts)
        let delegate = Delegate(settings: settings, keys: keys)
        panel.delegate = delegate
        self.panel = panel
        self.delegate = delegate
        return (panel, delegate)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<2000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// A few turns of the main queue: long enough for a late answer to arrive if it would.
    private func settle() async {
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(2)) }
    }

    // MARK: Return, Send and Try Again

    func testAPickAndAReturnInTheSameTurnSendNothingUntilTheCheckConfirms() async {
        let (panel, delegate) = makePanel()
        let model = panel.model
        panel.focusInput()
        panel.debugSetInput("summarize this page")
        model.onSelectModel(astra)
        model.onReturn() // In the same turn as the pick; the Send button calls the same.
        XCTAssertEqual(settings.checkingModelID, astra)
        XCTAssertEqual(model.checkingModelID, astra, "the bar learns of the check before the pick returns")
        XCTAssertTrue(delegate.submitted.isEmpty, "nothing goes out to either model while one is checked")
        XCTAssertEqual(model.input, "summarize this page")
        XCTAssertEqual(model.modelID, "sonnet", "no new label before the check confirms it")

        await waitUntil { self.readiness.waiting == 1 }
        readiness.answer(nil)
        await waitUntil { delegate.answers.count == 1 }
        XCTAssertEqual(delegate.answers, [nil])
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(settings.model, astra)
        XCTAssertEqual(model.modelID, astra)
        XCTAssertEqual(model.input, "summarize this page", "the draft survives the switch")
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["summarize this page"])
    }

    func testReturnWaitsForTheCheckInTheHybridBar() {
        let (panel, delegate) = makePanel(hybridBar: true)
        let model = panel.model
        panel.focusInput()
        panel.debugSetInput("rename the file to final.pdf")
        model.onSelectModel(astra)
        XCTAssertTrue(panel.isCheckingModel)
        model.onReturn()
        XCTAssertTrue(delegate.submitted.isEmpty)
        XCTAssertEqual(model.input, "rename the file to final.pdf")
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testTryAgainWaitsForTheCheckAndKeepsTheInstruction() {
        let (panel, delegate) = makePanel()
        let model = panel.model
        panel.agentTaskStarted("open Safari")
        panel.agentPhaseChanged(.thinking)
        panel.agentError("down")
        panel.agentPhaseChanged(.error("down"))
        XCTAssertEqual(model.retryInstruction, "open Safari")
        model.input = "newer draft"
        model.onSelectModel(astra)
        model.onRetry()
        XCTAssertTrue(delegate.submitted.isEmpty)
        XCTAssertEqual(model.retryInstruction, "open Safari", "Try Again stays on offer")
        XCTAssertFalse(model.errorDismissed)
        XCTAssertEqual(model.input, "newer draft")

        model.onCancelModelSelection()
        model.onRetry()
        XCTAssertEqual(delegate.submitted, ["open Safari"])
        XCTAssertEqual(model.input, "newer draft")
    }

    // MARK: Escape and Cancel

    func testEscapeGivesUpTheCheckAndKeepsTheTextInTheClassicBar() async {
        await escapeGivesUpTheCheck(hybridBar: false)
    }

    func testEscapeGivesUpTheCheckAndKeepsTheTextInTheHybridBar() async {
        await escapeGivesUpTheCheck(hybridBar: true)
    }

    private func escapeGivesUpTheCheck(hybridBar: Bool) async {
        let (panel, delegate) = makePanel(hybridBar: hybridBar)
        let model = panel.model
        panel.focusInput()
        panel.debugSetInput("my words")
        model.onSelectModel(astra)
        XCTAssertEqual(model.checkingModelID, astra)
        model.onEscape()
        XCTAssertNil(settings.checkingModelID)
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(model.input, "my words", "Escape gives up the check, not the text")
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(model.modelID, "sonnet")
        XCTAssertEqual(delegate.voiceCancels, 0)

        // The check that was given up answers late: it changes nothing.
        readiness.answerAll()
        await settle()
        XCTAssertTrue(delegate.answers.isEmpty)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(model.modelID, "sonnet")
        XCTAssertTrue(delegate.submitted.isEmpty)

        // Without a check Escape is what it always was: it clears the field, then hides the idle bar.
        model.onEscape()
        XCTAssertEqual(model.input, "")
        XCTAssertTrue(panel.isVisible)
        model.onEscape()
        XCTAssertFalse(panel.isVisible)
    }

    /// The check may have started by itself after launch: the microphone goes off with the first Escape.
    func testEscapeEndsListeningBeforeTheCheck() {
        let (panel, delegate) = makePanel()
        let model = panel.model
        panel.show()
        panel.setListening(true)
        model.onSelectModel(astra)
        model.onEscape()
        XCTAssertEqual(delegate.voiceCancels, 1, "the first Escape ends listening")
        XCTAssertEqual(model.checkingModelID, astra, "the check goes on")
        panel.setListening(false)
        model.onEscape()
        XCTAssertNil(model.checkingModelID, "then Escape gives up the check")
        XCTAssertEqual(delegate.voiceCancels, 1)

        model.onSelectModel(astra)
        model.onCancelModelSelection() // The Cancel button next to "Checking…".
        XCTAssertNil(settings.checkingModelID)
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(delegate.voiceCancels, 1)
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testAConfirmationIsAnsweredBeforeTheCheckIsGivenUp() async {
        let (panel, _) = makePanel()
        let model = panel.model
        // Picked before the task: the task itself then can't start a check.
        model.onSelectModel(astra)
        panel.agentTaskStarted("delete the old draft")
        panel.agentPhaseChanged(.acting)
        let asked = expectation(description: "the question is on show")
        let shown = model.$confirmation.compactMap { $0 }.first().sink { _ in asked.fulfill() }
        defer { shown.cancel() }
        let answer = Task { await panel.agentConfirm("Delete it?") }
        await fulfillment(of: [asked], timeout: 20)
        guard model.confirmation == "Delete it?" else {
            // Never asked: nothing would answer it, so don't wait for the answer.
            XCTFail("the confirmation never showed")
            return
        }
        model.onEscape()
        let approved = await answer.value
        XCTAssertFalse(approved, "the first Escape declines the question")
        XCTAssertNil(model.confirmation)
        XCTAssertEqual(model.checkingModelID, astra)
        model.onEscape()
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(settings.model, "sonnet")
    }

    // MARK: Level

    func testTheLevelWaitsForTheCheckATaskAndAClip() {
        let (panel, _) = makePanel()
        let model = panel.model
        model.onSelectModel(astra)
        model.onSelectEffort("high")
        XCTAssertEqual(settings.effort, "medium", "no level is written for a model that isn't confirmed")
        XCTAssertEqual(model.effort, "medium")
        model.onCancelModelSelection()

        panel.agentTaskStarted("open Safari")
        panel.agentPhaseChanged(.acting)
        model.onSelectEffort("high")
        XCTAssertEqual(settings.effort, "medium", "the running task keeps its level")
        panel.agentPhaseChanged(.idle)

        panel.setClipStatus(CommandBarClipStatus(stage: .analyzing, title: "Astra", detail: ""))
        model.onSelectEffort("high")
        XCTAssertEqual(settings.effort, "medium", "a clip being analyzed keeps its level")
        panel.setClipStatus(nil)

        model.onSelectEffort("high")
        XCTAssertEqual(settings.effort, "high")
        XCTAssertEqual(model.effort, "high")
    }

    // MARK: Conversation, repair and words that arrive meanwhile

    func testARefusalInAConversationKeepsItAndShowsTheRepair() async {
        let (panel, delegate) = makePanel()
        let model = panel.model
        delegate.onRefusal = { [unowned panel] problem in
            // As the app does with a refusal: a repair hint (the field keeps its words).
            panel.setSetupHint(problem, actionTitle: "Choose AI", action: {})
        }
        panel.agentTaskStarted("Jak zacząć?")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("Otwórz ustawienia.")
        panel.agentPhaseChanged(.idle)
        panel.focusInput()
        panel.debugSetInput("drugie pytanie")
        XCTAssertEqual(model.surface, .conversation)
        let messages = model.messages
        model.onSelectModel(astra)
        XCTAssertEqual(model.surface, .conversation)
        XCTAssertTrue(model.showsComposerToolbar, "Checking… and Cancel stay reachable in the conversation")
        model.onReturn()

        await waitUntil { self.readiness.waiting == 1 }
        readiness.answer("Sign in to ChatGPT")
        await waitUntil { delegate.answers.count == 1 }
        XCTAssertNil(model.checkingModelID)
        XCTAssertEqual(model.surface, .conversation)
        XCTAssertTrue(model.sheetIsVisible)
        XCTAssertEqual(model.setupHint, "Sign in to ChatGPT")
        XCTAssertEqual(model.setupHintActionTitle, "Choose AI")
        XCTAssertEqual(model.messages, messages)
        XCTAssertEqual(model.input, "drugie pytanie")
        XCTAssertTrue(delegate.submitted.isEmpty)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(model.modelID, "sonnet")
    }

    // MARK: Codex's account

    /// A sign-in, a sign-out and an account that is no longer known change no setting: the visible bar's menu follows
    /// them anyway, without a change of model.
    func testTheMenuFollowsCodexsAccountWithoutAChangeOfModel() async throws {
        let (panel, _) = makePanel()
        let model = panel.model
        settings.cliInstallCheck = { _ in true } // Codex is installed (files only).
        panel.show()
        let codex = try XCTUnwrap(ModelChoice.apiPreset(for: astra)?.id)
        func choices() -> [String]? { model.modelSections.first { $0.id == codex }?.choices.map(\.id) }

        accounts.confirmed(nil, refreshed: false)
        await waitUntil { choices()?.isEmpty == false }
        XCTAssertEqual(choices()?.isEmpty, false, "a confirmed ChatGPT session offers Codex's models")

        accounts.record(.notSignedIn, sessionConfirmed: false)
        await waitUntil { choices()?.isEmpty == true }
        XCTAssertEqual(choices(), [], "signed out: the section stays, with nothing to pick")

        accounts.confirmed(nil, refreshed: false)
        await waitUntil { choices()?.isEmpty == false }

        accounts.endAccount()
        await waitUntil { choices()?.isEmpty == true }
        XCTAssertEqual(choices(), [], "an account no longer known offers nothing until it is checked again")

        accounts.confirmed(nil, refreshed: false)
        await waitUntil { choices()?.isEmpty == false }
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(model.modelID, "sonnet")
    }

    /// Words put back for the user go nowhere with a plain Return once the account they were put back under changed,
    /// before the agent could tell. Edited words and words kept for setup are the user's to send.
    func testReturnNeverSendsPutBackWordsToAnotherAccount() {
        let (panel, delegate) = makePanel()
        let model = panel.model
        XCTAssertTrue(settings.activateAI(model: astra))
        accounts.confirmed(nil, refreshed: false)

        // The same account: Return sends them.
        panel.instructionNotSent("my words")
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["my words"])

        // The account changed since they were put back: not sent, taken away, and the bar says why.
        panel.instructionNotSent("my words")
        accounts.endAccount()
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["my words"])
        XCTAssertEqual(model.input, "")
        XCTAssertEqual(model.messages.last?.role, .error)

        // Edited, even to the same words: the user's own draft, sent to the account there is now.
        accounts.confirmed(nil, refreshed: false)
        panel.instructionNotSent("my words")
        accounts.endAccount()
        panel.debugSetInput("my words")
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["my words", "my words"])

        // Kept because setup was missing: still there to send once it is set up.
        accounts.confirmed(nil, refreshed: false)
        panel.preserveDraftIfEmpty("for setup")
        accounts.endAccount()
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["my words", "my words", "for setup"])
    }

    func testWordsArrivingDuringACheckWaitInTheFieldWithoutReplacingANewerDraft() {
        let (panel, _) = makePanel()
        let model = panel.model
        XCTAssertFalse(panel.holdDraftWhileCheckingModel("open Notes"), "without a check the caller sends as before")
        XCTAssertEqual(model.input, "")
        model.onSelectModel(astra)
        XCTAssertTrue(panel.holdDraftWhileCheckingModel("  open Notes  "))
        XCTAssertEqual(model.input, "open Notes")
        model.input = "newer edit"
        XCTAssertTrue(panel.holdDraftWhileCheckingModel("open Mail"))
        XCTAssertEqual(model.input, "newer edit", "a newer edit is never replaced")
    }
}
