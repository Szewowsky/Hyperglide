import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// The points where `AppDelegate` joins the one activation rule (#09): what holds the active connection
/// (`ModelStartGate.isInUse`, `isActivationBusy`), what keeps a model from starting (`ModelStartGate.refusal`, the
/// agent's `mayStartAI`) and the bar's fan-out. Real settings, router, clip controller and offscreen bar; no app
/// delegate, account, keyboard, process or network.
@MainActor
final class ModelSelectionIntegrationTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var keys: APIKeyStore!
    private var readiness: HeldReadiness!

    override func setUp() async throws {
        suite = "app.glide.tests.model-selection-integration.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        keys = APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] })
        readiness = HeldReadiness()
        let readiness = self.readiness!
        settings.modelReadinessCheck = { id, _ in try await readiness.check(id) }
    }

    override func tearDown() async throws {
        readiness.resumeAll()
        settings.cancelModelSelection()
        L10n.setSelection(.system)
        defaults.removePersistentDomain(forName: suite)
        settings = nil
        keys = nil
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private var current: AgentSettings { settings.agentSettings(keys: keys) }

    // MARK: What holds the connection

    func testATaskOrPauseHoldsTheActiveServiceAlsoBeforeAnythingWasLaunched() {
        // Looking for the CLI or paused without launch settings: no pinned connection yet, the active one counts.
        XCTAssertTrue(ModelStartGate.isInUse("claude", agentBusy: true, taskProvider: nil, activeProvider: "claude",
                                             clipHoldsConnection: false))
        XCTAssertTrue(ModelStartGate.isInUse("openrouter", agentBusy: true, taskProvider: "openrouter",
                                             activeProvider: "openrouter", clipHoldsConnection: false))
        XCTAssertFalse(ModelStartGate.isInUse("openrouter", agentBusy: true, taskProvider: nil, activeProvider: "claude",
                                              clipHoldsConnection: false), "another service may be saved")
        XCTAssertFalse(ModelStartGate.isInUse("claude", agentBusy: false, taskProvider: nil, activeProvider: "claude",
                                              clipHoldsConnection: false))
        XCTAssertTrue(ModelStartGate.isInUse(ModelPreset.codex.id, agentBusy: false, taskProvider: nil,
                                             activeProvider: "claude", clipHoldsConnection: true))
        XCTAssertFalse(ModelStartGate.isInUse("claude", agentBusy: false, taskProvider: nil, activeProvider: "claude",
                                              clipHoldsConnection: true), "a clip holds Codex only")
    }

    /// A clip cancelled while its analysis is out still holds Codex; a model command from an alias, which the app
    /// no longer lets end the clip (`LocalCommand.changesModelOrEffort`), meets it and is refused without a check or
    /// a settings window. Once the analysis is back, the same words go through the rule.
    func testAModelCommandFromAnAliasIsRefusedUntilACancelledClipsAnalysisIsBack() async throws {
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        var pending: CheckedContinuation<String, Error>?
        let clip = AstraClipController(
            isEnabled: true,
            startCapture: {},
            finishCapture: { ([Data([1])], Data([2])) },
            cancelCapture: {},
            analyze: { _, _, _ in try await withCheckedThrowingContinuation { pending = $0 } })
        // As the app joins them: a task (none here) or a clip that holds the connection.
        settings.isActivationBusy = { clip.isConnectionInUse }
        settings.isConnectionInUse = { id in
            ModelStartGate.isInUse(id, agentBusy: false, taskProvider: nil, activeProvider: AppSettings.claudeProviderID,
                                   clipHoldsConnection: clip.isConnectionInUse)
        }
        var feedback: [(String, Bool)] = []
        var opened: [SettingsAITarget] = []
        let router = makeRouter(feedback: { feedback.append(($0, $1)) }, openAISetup: { target, _ in opened.append(target) })
        settings.saveAlias(CommandAlias(phrase: "Daj Opusa", targetID: "opus"))

        clip.shortcutPressed()
        await settle()
        clip.shortcutReleased()
        await settle()
        XCTAssertNotNil(pending, "the analysis is out")
        XCTAssertTrue(clip.cancel())
        XCTAssertEqual(clip.status, .idle)
        XCTAssertTrue(settings.isConnectionInUse(ModelPreset.codex.id))
        XCTAssertFalse(settings.isConnectionInUse("openrouter"), "another service may be saved meanwhile")

        let words = settings.expandedCommand("Daj Opusa")
        XCTAssertTrue(LocalCommand.changesModelOrEffort(words), "the app keeps the clip for such words")
        XCTAssertTrue(router.handle(words, agentBusy: false))
        XCTAssertEqual(feedback.last?.0, L10n.tr("local_cmd.busy_task"))
        XCTAssertEqual(feedback.last?.1, true)
        XCTAssertTrue(readiness.calls.isEmpty, "nothing is checked while the clip holds the connection")
        XCTAssertTrue(opened.isEmpty, "a refusal for work opens no settings")
        XCTAssertNil(settings.checkingModelID)
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertFalse(router.isBusy)

        pending?.resume(returning: "late description")
        await settle()
        XCTAssertFalse(clip.isConnectionInUse)
        XCTAssertTrue(router.handle(settings.expandedCommand("Daj Opusa"), agentBusy: false))
        await settle()
        XCTAssertEqual(readiness.calls, ["opus"])
        XCTAssertEqual(settings.model, "opus")
        XCTAssertEqual(feedback.last?.1, false)
    }

    // MARK: What keeps a model from starting

    func testAPickedModelBeingCheckedHoldsEveryStartAlsoWithoutAI() async {
        let gate = ModelStartGate()
        XCTAssertTrue(settings.skipAI())
        XCTAssertFalse(current.aiActivated)
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys), "asking for an AI is the agent's own")
        readiness.holds = true
        var answers: [String?] = []
        settings.requestModelSelection("sonnet", keys: keys) { answers.append($0) }
        await settle()
        XCTAssertEqual(settings.checkingModelID, "sonnet")
        XCTAssertEqual(gate.refusal(current, settings: settings, keys: keys)?.repair, .waitForCheck)
        settings.cancelModelSelection()
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys))
        XCTAssertTrue(answers.isEmpty, "a cancelled check answers nothing")
        XCTAssertFalse(current.aiActivated, "the earlier state stays")
    }

    func testCodexStartsOnlyWithAnAccountConfirmedNow() throws {
        XCTAssertTrue(settings.activateAI(model: "codex/gpt-6.2-sol"))
        let tracker = CodexAccountTracker()
        let gate = ModelStartGate()
        gate.codexAccount = { tracker.snapshot }
        // After a restart nothing was read: nothing goes out before "Check account".
        let refusal = try XCTUnwrap(gate.refusal(current, settings: settings, keys: keys))
        XCTAssertEqual(refusal.repair, .codexAccount)
        XCTAssertEqual(refusal.message, AstraClipPolicy.accountRefusal(tracker.snapshot))
        let account: [String: Any] = ["account": ["type": "chatgpt", "email": "a@example.com", "planType": "plus"]]
        _ = tracker.confirmed(CodexAccountIdentity(accountRead: account), refreshed: false)
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys))
    }

    func testAKeyMissingForTheServiceLeadsToEnteringIt() throws {
        XCTAssertTrue(settings.activateAI(model: "openrouter/deepseek/deepseek-v4.1-flash"))
        let refusal = try XCTUnwrap(ModelStartGate().refusal(current, settings: settings, keys: keys))
        XCTAssertEqual(refusal.repair, .key(.enterKey, provider: settings.providerID))
        XCTAssertEqual(refusal.message, settings.apiSetupProblem(keys: keys, menubarHint: true))
    }

    /// A status check that said no stands for that very connection until a check says yes: not for another path,
    /// and never for good.
    func testANegativeCheckStandsOnlyForItsConnectionUntilAPositiveOne() {
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        let gate = ModelStartGate()
        gate.recordCheck("Claude Code isn't signed in", for: current)
        XCTAssertEqual(gate.refusal(current, settings: settings, keys: keys),
                       ModelStartGate.Refusal(message: "Claude Code isn't signed in", repair: .recheck("claude")))
        settings.claudePath = "/opt/other/claude"
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys), "said of another path")
        settings.claudePath = ""
        XCTAssertNotNil(gate.refusal(current, settings: settings, keys: keys))
        gate.recordCheck(nil, for: current) // E.g. the panel opened after a sign-in in Terminal.
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys))
    }

    /// A model checked ready again (here the one already active), from anywhere, takes back an older "not ready"
    /// answer about it: `AppSettings.onModelActivated`, as the app joins it.
    func testTheSameModelCheckedReadyAgainClearsAnOlderNotReadyAnswer() async {
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        let gate = ModelStartGate()
        settings.onModelActivated = { [unowned self] in gate.recordCheck(nil, for: self.current) }
        gate.recordCheck("Claude Code isn't signed in", for: current)
        XCTAssertNotNil(gate.refusal(current, settings: settings, keys: keys))
        var answers: [String?] = []
        settings.requestModelSelection("sonnet", keys: keys) { answers.append($0) }
        await settle()
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(readiness.calls, ["sonnet"])
        XCTAssertNil(gate.refusal(current, settings: settings, keys: keys))
        XCTAssertEqual(settings.model, "sonnet")
    }

    /// A command's refusal brings its service and reason together, and the step is the one for that service:
    /// Codex's account, or the key of a service that isn't the active one.
    func testACommandsRefusalLeadsToTheStepForItsOwnService() async throws {
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        let readiness = self.readiness!
        var opened: [(SettingsAITarget, String)] = []
        let router = makeRouter(feedback: { _, _ in }, openAISetup: { opened.append(($0, $1)) })
        settings.modelReadinessCheck = { id, _ in
            _ = try await readiness.check(id)
            return "not ready: \(id)"
        }

        XCTAssertTrue(router.handle("Zmień model na Astrę", agentBusy: false))
        // The choice's own task: its answer has come once it ends, however long the check took.
        let choice = try XCTUnwrap(router.currentTask, "the command waits for its check")
        await choice.value
        XCTAssertEqual(opened.map { $0.0 }, [.provider(ModelPreset.codex.id)])
        XCTAssertEqual(opened.map { $0.1 }, ["not ready: \(AppSettings.astraClipModelID)"])
        let (target, problem) = try XCTUnwrap(opened.first)
        XCTAssertEqual(ModelStartGate.choiceRefusal(problem, target: target, settings: settings, keys: keys),
                       ModelStartGate.Refusal(message: problem, repair: .codexAccount))

        let openAI = ModelStartGate.choiceRefusal("no key", target: .provider("openai"), settings: settings, keys: keys)
        XCTAssertEqual(openAI.repair, .key(.enterKey, provider: "openai"), "the inactive service's own key")
        XCTAssertEqual(ModelStartGate.choiceRefusal("signed out", target: .provider(AppSettings.claudeProviderID),
                                                    settings: settings, keys: keys).repair,
                       .provider(AppSettings.claudeProviderID))
        XCTAssertEqual(settings.model, "sonnet", "nothing activated")
    }

    /// After a restart, only the Codex model the user activated earlier, with no account read yet, gets one quick
    /// check of that same model; never twice, nor for another service, skipped AI or an account already read.
    func testARestoredCodexIsCheckedOnceAndOnlyBeforeAnyAccountWasRead() async throws {
        let tracker = CodexAccountTracker()
        func gate() -> ModelStartGate {
            let gate = ModelStartGate()
            gate.codexAccount = { tracker.snapshot }
            return gate
        }
        XCTAssertTrue(settings.activateAI(model: "sonnet"))
        XCTAssertFalse(gate().takesRestoredCodexCheck(settings: settings), "another service")
        XCTAssertTrue(settings.activateAI(model: "codex/gpt-6.2-sol"))
        let restored = gate()
        XCTAssertTrue(restored.takesRestoredCodexCheck(settings: settings))
        XCTAssertFalse(restored.takesRestoredCodexCheck(settings: settings), "once, also after a cancel")

        // The check itself: the same model through the one rule, nothing else activated.
        var answers: [String?] = []
        settings.requestModelSelection(settings.model, keys: keys) { answers.append($0) }
        await settle()
        XCTAssertEqual(readiness.calls, ["codex/gpt-6.2-sol"])
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(settings.model, "codex/gpt-6.2-sol")

        let account: [String: Any] = ["account": ["type": "chatgpt", "email": "a@example.com", "planType": "plus"]]
        _ = tracker.confirmed(CodexAccountIdentity(accountRead: account), refreshed: false)
        XCTAssertFalse(gate().takesRestoredCodexCheck(settings: settings), "an account was read")
        XCTAssertTrue(settings.skipAI())
        XCTAssertFalse(gate().takesRestoredCodexCheck(settings: settings), "AI skipped")
    }

    // MARK: The bar's fan-out

    func testTryAgainNeitherAsksNorSendsWhileAPickedModelIsChecked() async {
        let (panel, ui) = makeBar()
        defer { panel.hide() }
        let delegate = SubmitRecorder()
        panel.delegate = delegate
        var asked = 0
        ui.guardRetry {
            asked += 1
            return true
        }
        ui.agentTaskStarted("my words")
        ui.agentPhaseChanged(.thinking)
        ui.agentError("down")
        ui.agentPhaseChanged(.error("down"))
        XCTAssertEqual(panel.model.retryInstruction, "my words")

        readiness.holds = true
        settings.requestModelSelection("opus", keys: keys) { _ in }
        await settle()
        XCTAssertTrue(panel.isCheckingModel)
        panel.model.onRetry()
        XCTAssertEqual(asked, 0, "the agent isn't asked: it could clear what the card offers")
        XCTAssertTrue(delegate.submitted.isEmpty)
        XCTAssertEqual(panel.model.retryInstruction, "my words")

        settings.cancelModelSelection()
        panel.model.onRetry()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(delegate.submitted, ["my words"])
    }

    func testWordsPutBackThroughTheFanOutLeaveWithTheNextChange() {
        let (panel, ui) = makeBar()
        defer { panel.hide() }
        var changes = 0
        ui.onConnectionChanged = { changes += 1 }
        ui.agentTaskStarted("my words")
        ui.agentPhaseChanged(.thinking)
        // As `AgentController.endTaskAfterConnectionChange` calls them.
        ui.agentConnectionChanged(unsent: "my words")
        ui.agentError("changed")
        ui.agentPhaseChanged(.error("changed"))
        ui.agentInstructionNotSent("my words")
        XCTAssertEqual(panel.model.input, "my words")
        XCTAssertEqual(panel.model.retryInstruction, "my words")
        ui.agentConnectionChanged(unsent: nil)
        XCTAssertEqual(panel.model.input, "", "never offered to yet another account")
        XCTAssertNil(panel.model.retryInstruction)
        XCTAssertTrue(panel.model.shownMessages.isEmpty)
        XCTAssertEqual(changes, 2)

        panel.debugSetInput("newer draft")
        ui.agentInstructionNotSent("my words")
        ui.agentConnectionChanged(unsent: nil)
        XCTAssertEqual(panel.model.input, "newer draft")
    }

    // MARK: Helpers

    private func makeBar() -> (CommandPanelController, AgentUIFanout) {
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        let ui = AgentUIFanout(panel: panel, speaker: ReplySpeaker(settings: settings), isVoiceCaptureActive: { false })
        return (panel, ui)
    }

    private func makeRouter(feedback: @escaping @MainActor (String, Bool) -> Void,
                            openAISetup: @escaping @MainActor (SettingsAITarget, String) -> Void) -> LocalCommandRouter {
        let actions = LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" })
        let perf = PerfTrace(file: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-perf.jsonl"),
                             isEnabled: { false })
        return LocalCommandRouter(settings: settings, confirm: { _ in false }, hideBar: {}, openSettings: {},
                                  clearDrawings: {}, setRecording: { _ in }, setConversation: { _ in },
                                  feedback: feedback, actions: actions, perf: perf, keys: keys,
                                  openAISetup: openAISetup)
    }
}

/// A readiness check that answers "ready" at once, or (`holds`) waits until it is answered.
@MainActor
private final class HeldReadiness {
    var holds = false
    private(set) var calls: [String] = []
    private var pending: [CheckedContinuation<String?, Error>] = []

    func check(_ id: String) async throws -> String? {
        calls.append(id)
        guard holds else { return nil }
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }

    func resumeAll() {
        let waiting = pending
        pending = []
        for continuation in waiting { continuation.resume(returning: nil) }
    }
}

@MainActor
private final class SubmitRecorder: PanelDelegate {
    var submitted: [String] = []
    func panelSubmitted(_ text: String) { submitted.append(text) }
    func panelRequestedStop() {}
    func panelToggledVoice() {}
    func panelCancelledVoice() {}
    func panelRequestedNewConversation() {}
    func panelRequestedSettings() {}
    func panelSelectedModel(_ modelID: String) {}
}
