import AppKit
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

/// The composer: field over a toolbar with model and level pills, microphone and send. Driven through the
/// real controller offscreen (never on the desktop, never takes the keyboard).
@MainActor
final class CommandBarComposerTests: XCTestCase {
    private var suite = ""
    private var settings: AppSettings!
    /// The controller holds its delegate weakly: the test keeps it alive.
    private var delegate: Delegate?
    /// `makePanel` switches the shared store's Keychain off: put back after every test.
    private var previousUsesKeychain = true

    override func setUp() {
        super.setUp()
        previousUsesKeychain = APIKeyStore.shared.usesKeychain
    }

    /// Like AppDelegate: a picked model goes into the settings.
    private final class Delegate: PanelDelegate {
        let settings: AppSettings
        var submitted: [String] = []
        var settingsRequests = 0
        var voiceToggles = 0
        var voiceCancels = 0
        /// The Codex config the app would build at the moment of sending.
        var configAtSend: [HTTPModelConfig?] = []
        init(settings: AppSettings) { self.settings = settings }
        func panelSubmitted(_ text: String) {
            submitted.append(text)
            let keys = APIKeyStore()
            keys.usesKeychain = false
            configAtSend.append(settings.selectedAPIConfig(keys: keys))
        }
        func panelRequestedStop() {}
        func panelToggledVoice() { voiceToggles += 1 }
        func panelCancelledVoice() { voiceCancels += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() { settingsRequests += 1 }
        func panelSelectedModel(_ modelID: String) { settings.activateAI(model: modelID) }
    }

    func testHybridSwitchRestoresClassicWithoutTouchingConversationDraftOrVoice() {
        let (panel, delegate) = makePanel(model: "sonnet")
        let model = panel.model
        panel.show()
        defer { panel.hide() }
        panel.agentTaskStarted("Jak zacząć?")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("Otwórz ustawienia.")
        panel.agentPhaseChanged(.idle)
        panel.focusInput()
        panel.debugSetInput("Nie wysyłaj tego szkicu")
        let messages = model.messages
        XCTAssertFalse(model.hybridBar)
        XCTAssertTrue(model.showsHistory)
        settings.hybridBar = true
        XCTAssertTrue(model.usesHybridCard)
        XCTAssertFalse(model.showsHistory)
        XCTAssertEqual(model.latestQuestion?.text, "Jak zacząć?")
        model.historyExpanded = true
        XCTAssertTrue(model.showsHistory)
        model.onEscape()
        XCTAssertFalse(model.showsHistory)
        XCTAssertEqual(model.input, "Nie wysyłaj tego szkicu")
        model.historyExpanded = true
        model.showsEffortDial = true
        settings.hybridBar = false
        XCTAssertFalse(model.historyExpanded)
        XCTAssertFalse(model.showsEffortDial)
        XCTAssertTrue(model.showsHistory)
        XCTAssertEqual(model.width, CommandBarSurface.expandedWidth)
        panel.setListening(true)
        panel.setLiveTranscript("Drugie pytanie")
        settings.hybridBar = true
        XCTAssertEqual(model.width, 474)
        XCTAssertEqual(model.voiceReply?.id, messages.last?.id)
        XCTAssertEqual(model.liveTranscript, "Drugie pytanie")
        XCTAssertEqual(model.messages, messages)
        XCTAssertEqual(model.input, "Nie wysyłaj tego szkicu")
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.effort, "medium")
        XCTAssertTrue(delegate.submitted.isEmpty)
        XCTAssertEqual(delegate.voiceToggles + delegate.voiceCancels, 0)
        panel.setListening(false)
    }

    func testHybridHoldIsAlwaysSmallAndSafetyControlsTakePriority() {
        let (panel, delegate) = makePanel(model: "sonnet")
        settings.hybridBar = true
        panel.show()
        defer { panel.hide() }
        panel.showLocalFeedback("Zapisano.", error: false)
        let model = panel.model
        panel.setListening(true, pushToTalk: true)
        XCTAssertEqual(model.voiceSize, VoicePill.size)
        XCTAssertFalse(model.sheetIsVisible)
        XCTAssertFalse(model.usesHybridCard)
        model.confirmation = "Zgoda?"
        XCTAssertEqual(model.surface, .confirming)
        XCTAssertTrue(model.sheetIsVisible)
        XCTAssertFalse(model.usesHybridCard)
        model.confirmation = nil
        panel.setListening(true)
        XCTAssertEqual(model.voiceReply?.text, "Zapisano.")
        model.historyExpanded = true
        model.onEscape()
        XCTAssertEqual(delegate.voiceCancels, 1)
        panel.setListening(false)
        panel.beginVoiceTranscribing(preview: "Nowe zadanie")
        XCTAssertTrue(model.usesHybridCard)
        XCTAssertTrue(model.sheetIsVisible)
        panel.agentTaskStarted("Nowe zadanie")
        panel.agentPhaseChanged(.acting)
        XCTAssertNil(model.latestReply)
        XCTAssertFalse(model.historyExpanded)
        XCTAssertFalse(model.usesHybridCard)
        panel.agentError("Brak dostępu")
        panel.agentPhaseChanged(.error("Brak dostępu"))
        XCTAssertFalse(model.usesHybridCard)
        XCTAssertEqual(model.retryInstruction, "Nowe zadanie")
    }

    func testHybridHistoryDoesNotAttachAClipToAnUnansweredInstruction() {
        let (panel, _) = makePanel(model: "sonnet")
        settings.hybridBar = true
        panel.show()
        defer { panel.hide() }
        let model = panel.model
        model.append(.user, "Pytanie")
        model.append(.agent, "Odpowiedź")
        model.append(.user, "Otwórz aplikację")
        panel.showClipResult("Astra: Klip", autoShown: false)
        model.outcome = nil
        XCTAssertNil(model.latestQuestion)
        XCTAssertEqual(model.latestReply?.sourceTitle, "Astra · clip description")
        XCTAssertEqual(model.latestReply?.displayText, "Klip")
        XCTAssertEqual(model.latestReply?.text, "Astra: Klip")
        model.append(.user, "Nowe pytanie")
        model.append(.user, "Doprecyzowanie", isSteer: true)
        model.append(.agent, "Wynik")
        panel.showLocalFeedback("Zapisano notatkę.", error: false)
        let turns = HybridTurn.group(model.messages)
        XCTAssertEqual(turns.map(\.question?.text), ["Pytanie", nil, nil, nil, "Doprecyzowanie", nil])
        XCTAssertEqual(turns.flatMap { [$0.question, $0.message].compactMap { $0 } }, model.messages)
        XCTAssertNil(model.latestQuestion)
        model.historyExpanded = true
        panel.clearConversation()
        XCTAssertFalse(model.historyExpanded)
        XCTAssertTrue(model.messages.isEmpty)
    }

    func testHybridTaskStaysCompactOnlyWhileNothingNeedsToBeRead() {
        let (panel, _) = makePanel(model: "sonnet")
        settings.hybridBar = true
        let model = panel.model
        panel.show()
        defer { panel.hide() }
        panel.debugSetAnchor(.leading)
        panel.agentTaskStarted("Sprawdź nagranie")
        panel.agentPhaseChanged(.thinking)
        XCTAssertTrue(model.compactTask)
        XCTAssertEqual(model.anchor, .leading)
        XCTAssertEqual(model.displayAnchor, .trailing)
        XCTAssertLessThan(model.width, 300)
        XCTAssertEqual(model.taskLabel, "Thinking…")
        panel.agentPhaseChanged(.acting)
        panel.agentActivity("Sprawdzam nagranie")
        XCTAssertEqual(model.taskLabel, "Sprawdzam nagranie")
        model.escapeArmed = true
        XCTAssertTrue(model.taskLabel.contains("Esc"))
        model.escapeArmed = false
        model.confirmation = "Włączyć nagrywanie?"
        XCTAssertFalse(model.compactTask)
        XCTAssertEqual(model.displayAnchor, .leading)
        XCTAssertTrue(model.sheetIsVisible)
        model.confirmation = nil
        panel.focusInput()
        XCTAssertFalse(model.compactTask)
        XCTAssertEqual(model.displayAnchor, .leading)
        panel.resignKeyFocus()
        XCTAssertTrue(model.compactTask)
        XCTAssertEqual(model.displayAnchor, .trailing)
        settings.hybridBar = false
        XCTAssertFalse(model.compactTask)
        XCTAssertEqual(model.displayAnchor, .leading)
        settings.hybridBar = true
        model.taskDragged = true
        XCTAssertEqual(model.displayAnchor, .leading)
        panel.agentSaid("Nagranie trwa.")
        XCTAssertFalse(model.compactTask)
        panel.agentPhaseChanged(.idle)
        XCTAssertTrue(model.usesHybridCard)
        XCTAssertEqual(model.displayAnchor, .leading)
    }

    func testHybridOnlyStylesRealStepLists() {
        XCTAssertEqual(HybridAnswer.steps("1. Jeden\n2. Dwa"), ["Jeden", "Dwa"])
        XCTAssertEqual(HybridAnswer.steps("1) Raz\n\n2) Dwa"), ["Raz", "Dwa"])
        for text in ["1. Tylko jeden", "3. Nie\n4. Od początku", "1. A\n3. B", "1. A\n2. ", "1.2.3\n2.3.4", "A\nB"] {
            XCTAssertNil(HybridAnswer.steps(text))
        }
    }

    func testCompactHoldAndDictationRespectConfirmationAndDraft() {
        let (panel, delegate) = makePanel(model: "sonnet")
        panel.debugSetInput("zachowaj szkic")
        panel.setListening(true, pushToTalk: true)
        XCTAssertEqual(panel.model.width, VoicePill.size.width)
        panel.model.confirmation = "Zgoda?"
        XCTAssertNil(panel.model.voiceSize)
        XCTAssertEqual(panel.model.surface, .confirming)
        panel.model.confirmation = nil
        panel.setListening(true)
        XCTAssertEqual(panel.model.voiceSize, GlyphDictationView.size)
        panel.setListening(false)
        XCTAssertFalse(panel.model.isPushToTalkSession)
        XCTAssertEqual(panel.model.input, "zachowaj szkic")
        XCTAssertTrue(delegate.submitted.isEmpty)
    }

    func testLocalFeedbackAppearsBetweenUtterancesWithoutBecomingDictatedText() {
        let (panel, delegate) = makePanel(model: "sonnet")
        panel.show()
        panel.setListening(true)
        panel.showLocalFeedback("Zapisano.", error: false)
        XCTAssertEqual(panel.model.surface, .listening)
        XCTAssertEqual(panel.model.voiceReply?.text, "Zapisano.")
        XCTAssertTrue(panel.model.sheetIsVisible)
        XCTAssertNil(panel.model.liveTranscript)
        panel.setLiveTranscript("Kolejna komenda")
        XCTAssertEqual(panel.model.voiceReply?.text, "Zapisano.")
        XCTAssertEqual(panel.model.liveTranscript, "Kolejna komenda")
        panel.setLiveTranscript(nil)
        panel.showLocalFeedback("Nowa notatka", error: false)
        panel.setListening(true, pushToTalk: true)
        XCTAssertEqual(panel.model.voiceReply?.text, "Nowa notatka")
        panel.setListening(false)
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.hide()
    }

    func testSettingsAndVoiceShortcutsKeepTheDraftAndIgnoreRepeat() throws {
        let (panel, delegate) = makePanel(model: "sonnet")
        panel.focusInput()
        panel.debugSetInput("To jest szkic")
        func press(_ key: String, _ repeated: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: repeated, keyCode: key == "," ? 43 : 2))
            XCTAssertTrue(panel.debugKeyEquivalent(event))
        }
        panel.model.onSettings()
        try press(",")
        try press(",", true)
        XCTAssertEqual(delegate.settingsRequests, 2)
        try press("d")
        try press("d", true)
        XCTAssertEqual(delegate.voiceToggles, 1)
        panel.setListening(true)
        panel.model.onEscape()
        XCTAssertEqual(delegate.voiceCancels, 1)
        XCTAssertEqual(panel.model.input, "To jest szkic")
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.hide()
    }

    func testVoiceResponseSurvivesFollowupWithoutBecomingNewAnswer() {
        let (panel, delegate) = makePanel(model: "sonnet")
        settings.voiceCommitPause = 1.5
        XCTAssertEqual(panel.model.pauseText, "1.5 s")
        settings.voiceCommitPause = 0.65
        XCTAssertEqual(panel.model.pauseText, "0.65 s")
        panel.show()
        panel.setListening(true)
        panel.agentTaskStarted("Gdzie jest wybór modelu?")
        panel.agentPhaseChanged(.acting)
        panel.agentTaskStarted("Gdzie jest wybór modelu?")
        XCTAssertEqual(panel.model.messages.count, 1)
        XCTAssertEqual(panel.model.surface, .steering)
        panel.agentSaid("Pod polem tekstowym.")
        panel.agentSaid("Kliknij nazwę modelu.")
        panel.agentPhaseChanged(.idle)
        panel.setLiveTranscript("A jak zmienię effort?")
        XCTAssertEqual(panel.model.surface, .listening)
        XCTAssertTrue(panel.model.sheetIsVisible)
        XCTAssertEqual(panel.model.voiceReply?.text, "Pod polem tekstowym.\n\nKliknij nazwę modelu.")
        panel.setListening(true, pushToTalk: true)
        XCTAssertTrue(panel.model.sheetIsVisible)
        XCTAssertGreaterThan(panel.model.width, VoicePill.size.width)
        panel.setListening(false)
        panel.beginVoiceTranscribing(preview: "A jak zmienię effort?")
        XCTAssertTrue(panel.model.sheetIsVisible)
        panel.agentTaskStarted("A jak zmienię effort?")
        panel.agentPhaseChanged(.acting)
        XCTAssertNil(panel.model.latestReply)
        XCTAssertFalse(panel.model.sheetIsVisible)
        panel.agentSaid("Kliknij obok modelu.")
        panel.agentPhaseChanged(.idle)
        XCTAssertEqual(panel.model.latestReply?.text, "Kliknij obok modelu.")
        panel.focusInput()
        XCTAssertTrue(panel.model.showsHistory)
        XCTAssertEqual(panel.model.messages.map(\.role), [.user, .agent, .user, .agent])
        panel.clearConversation()
        XCTAssertTrue(panel.model.messages.isEmpty)
        XCTAssertNil(panel.model.outcome)
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.hide()
    }

    func testResumingAfterTheReadingTimerKeepsContextButAnIdleHoldStaysSmall() {
        let (panel, _) = makePanel(model: "sonnet")
        panel.show()
        panel.showClipResult("Astra: Film ma dwa ujęcia.", autoShown: false)
        panel.model.outcome = nil  // The reading timer has fired.
        XCTAssertEqual(panel.model.surface, .resting)
        panel.setListening(true, pushToTalk: true)
        XCTAssertFalse(panel.model.sheetIsVisible)
        XCTAssertEqual(panel.model.width, VoicePill.size.width)
        panel.setListening(false)
        panel.focusInput()
        XCTAssertTrue(panel.model.showsHistory)
        panel.setListening(true)
        XCTAssertEqual(panel.model.voiceReply?.text, "Astra: Film ma dwa ujęcia.")
        panel.setLiveTranscript("Które pokazać?")
        XCTAssertTrue(panel.model.sheetIsVisible)
        panel.clearConversation()
        XCTAssertFalse(panel.model.sheetIsVisible)
        panel.hide()
    }

    func testErrorStaysReadableDuringConversationAndNeverRetriesPreviousTurn() {
        let (panel, _) = makePanel(model: "sonnet")
        panel.show()
        panel.setListening(true)
        panel.agentTaskStarted("Poprzednie")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("OK")
        panel.agentPhaseChanged(.idle)
        panel.agentTaskStarted("Teraz")
        panel.agentPhaseChanged(.acting)
        panel.agentError("Brak dostępu")
        panel.agentPhaseChanged(.error("Brak dostępu"))
        XCTAssertTrue(panel.model.sheetIsVisible)
        XCTAssertEqual(panel.model.voiceReply?.text, "Brak dostępu")
        XCTAssertNil(panel.model.latestReply)
        XCTAssertEqual(panel.model.retryInstruction, "Teraz")
        panel.setListening(false)
        XCTAssertEqual(panel.model.surface, .error)
        panel.hide()
    }

    func testLocalResultSettlesVoiceAndHiddenBarStaysHidden() {
        let (panel, delegate) = makePanel(model: "sonnet")
        panel.showLocalFeedback("Pasek schowany.", error: false)
        XCTAssertFalse(panel.isVisible)
        panel.show()
        panel.beginVoiceTranscribing(preview: "Ustaw effort")
        panel.showLocalFeedback("Zmieniono poziom.", error: false)
        XCTAssertNil(panel.model.settlingTranscript)
        XCTAssertEqual(panel.model.surface, .finished)
        XCTAssertEqual(panel.model.headline.text, "Hyperglide")
        XCTAssertNil(panel.model.retryInstruction)
        panel.focusInput()
        XCTAssertEqual(panel.model.surface, .conversation)
        panel.hide()
        panel.showLocalFeedback("Sprawdź połączenie", error: true)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.model.surface, .error)
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.hide()
    }

    private func makePanel(model: String, hybridBar: Bool = false) -> (CommandPanelController, Delegate) {
        APIKeyStore.shared.usesKeychain = false
        suite = "app.glide.tests.composer-\(UUID().uuidString)"
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["en-US"])
        settings.hybridBar = hybridBar
        settings.activateAI(model: model)
        settings.effort = "medium"
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let delegate = Delegate(settings: settings)
        panel.delegate = delegate
        self.delegate = delegate
        return (panel, delegate)
    }

    override func tearDown() {
        InMemoryDefaults().removePersistentDomain(forName: suite)
        settings = nil
        delegate = nil
        L10n.setSelection(.system)
        APIKeyStore.shared.usesKeychain = previousUsesKeychain
        super.tearDown()
    }

    // MARK: When the toolbar shows

    func testToolbarOnlyWhileTypingIdle() {
        func shows(_ surface: CommandBarSurface, key: Bool = true, listening: Bool = false, busy: Bool = false) -> Bool {
            CommandBarComposer.showsToolbar(surface: surface, panelIsKey: key, listening: listening, busy: busy)
        }
        XCTAssertTrue(shows(.typing))
        XCTAssertTrue(shows(.conversation), "typing inside a conversation too")
        XCTAssertTrue(shows(.error, key: true), "answering an error can switch the model")
        XCTAssertFalse(shows(.error, key: false))
        XCTAssertFalse(shows(.typing, listening: true), "recording keeps the bar one row")
        for surface: CommandBarSurface in [.resting, .listening, .transcribing, .working, .steering, .confirming, .finished, .clip] {
            XCTAssertFalse(shows(surface), "\(surface)")
        }
        XCTAssertFalse(shows(.conversation, busy: true))
    }

    func testRealControllerShowsToolbarWhenFocusedAndHidesItForVoice() {
        let (panel, _) = makePanel(model: "sonnet")
        panel.focusInput()
        XCTAssertEqual(panel.model.surface, .typing)
        XCTAssertTrue(panel.model.showsComposerToolbar)
        panel.setListening(true)
        XCTAssertFalse(panel.model.showsComposerToolbar, "while the microphone listens the toolbar steps aside")
        panel.setListening(false)
        panel.agentTaskStarted("open Safari")
        panel.agentPhaseChanged(.acting)
        XCTAssertFalse(panel.model.showsComposerToolbar, "nothing to pick while a task runs")
        panel.hide()
    }

    // MARK: Model and level

    func testPillsShowRealNamesAndLevels() {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let (panel, _) = makePanel(model: "sonnet")
        XCTAssertEqual(CommandBarComposer.modelLabel(for: panel.model.modelID), "Sonnet 5.6")
        XCTAssertEqual(panel.model.effortOptions, ["low", "medium", "high"])
        XCTAssertEqual(panel.model.effort, "medium", "Claude Code's existing level")

        XCTAssertEqual(CommandBarComposer.modelLabel(for: "codex/gpt-6.3-astra"), "GPT-6.3 Astra")
        XCTAssertEqual(CommandBarComposer.modelLabel(for: "opencode/deepseek-v4.1-flash-free"), "deepseek-v4.1-flash")
        XCTAssertEqual(CommandBarComposer.menuTitle(for: ModelChoice.named("haiku")), "Haiku 5.5 · Fastest")
        XCTAssertEqual(CommandBarComposer.menuTitle(for: ModelChoice.named("codex/gpt-6.2-sol")), "GPT-6.2 Sol")
        XCTAssertEqual(CommandBarComposer.menuTitle(for: ModelChoice.named("openrouter/openai/gpt-5.4-mini")), "openai/gpt-5.4-mini")
    }

    func testSwitchingModelKeepsTheDraftAndUpdatesTheLevelPill() {
        let (panel, _) = makePanel(model: "sonnet")
        panel.focusInput()
        panel.debugSetInput("rename the file to final.pdf")
        panel.model.onSelectModel("codex/gpt-6.3-astra")
        XCTAssertEqual(settings.model, "codex/gpt-6.3-astra")
        XCTAssertEqual(panel.model.input, "rename the file to final.pdf", "the draft survives the switch")
        XCTAssertEqual(panel.model.surface, .typing)
        XCTAssertEqual(panel.model.effortOptions, ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
        XCTAssertEqual(panel.model.effort, "low", "Codex's own default, not Claude's medium")

        panel.model.onSelectModel("openai/gpt-5.4-mini")
        XCTAssertEqual(panel.model.effortOptions, [], "no level pill where Glide can't set one")
        panel.model.onSelectModel("sonnet")
        XCTAssertEqual(panel.model.effort, "medium")
        XCTAssertEqual(panel.model.input, "rename the file to final.pdf")
        panel.hide()
    }

    func testPickingALevelAndSendingAtOnceUsesThatLevel() throws {
        let (panel, delegate) = makePanel(model: "codex/gpt-6.3-astra")
        panel.focusInput()
        panel.debugSetInput("summarize this page")
        panel.model.onSelectEffort("xhigh")
        XCTAssertEqual(panel.model.effort, "xhigh")
        XCTAssertEqual(panel.model.input, "summarize this page", "the draft survives the pick")
        // Return right away (the send button calls the same thing).
        panel.model.onReturn()
        XCTAssertEqual(delegate.submitted, ["summarize this page"])
        let config = try XCTUnwrap(delegate.configAtSend.last ?? nil)
        XCTAssertEqual(config.backend, .codex)
        XCTAssertEqual(config.reasoningEffort, "xhigh")
        XCTAssertEqual(settings.effort, "medium", "Claude Code's level is untouched")
        panel.hide()
    }

    func testPickingClaudeLevelWritesTheSharedSetting() {
        let (panel, _) = makePanel(model: "sonnet")
        panel.model.onSelectEffort("high")
        XCTAssertEqual(settings.effort, "high")
        XCTAssertEqual(settings.agentSettings.effort, "high", "what the next task launches Claude Code with")
        panel.model.onSelectEffort("persistent")
        XCTAssertEqual(settings.effort, "high", "not a Claude Code level")
        XCTAssertEqual(panel.model.effort, "high")
    }

    func testLevelChangedInSettingsReachesThePill() async throws {
        let (panel, _) = makePanel(model: "codex/gpt-6.2-sol")
        settings.selectedEffort = "max"
        try await eventually { panel.model.effort == "max" }
        XCTAssertEqual(panel.model.effort, "max")
        settings.model = "codex/gpt-6.3-astra"
        try await eventually { panel.model.effort == "low" && panel.model.modelID == "codex/gpt-6.3-astra" }
        XCTAssertEqual(panel.model.effort, "low")
        XCTAssertEqual(panel.model.modelID, "codex/gpt-6.3-astra")
    }

    // MARK: Send

    func testSendIsOnlyActiveWithText() {
        let (panel, delegate) = makePanel(model: "sonnet")
        panel.focusInput()
        XCTAssertFalse(panel.model.canSend)
        panel.debugSetInput("   ")
        XCTAssertFalse(panel.model.canSend, "whitespace sends nothing")
        panel.model.onReturn()
        XCTAssertTrue(delegate.submitted.isEmpty)
        panel.debugSetInput("open Notes")
        XCTAssertTrue(panel.model.canSend)
        panel.model.onReturn()
        XCTAssertEqual(delegate.submitted, ["open Notes"])
        XCTAssertEqual(panel.model.input, "")
        panel.hide()
    }
}
