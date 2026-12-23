import AppKit
import Combine
import GlideTestSupport
import XCTest
@testable import GlideCore
@testable import Glide

/// The card asking whether the voice may go to Apple Speech (R6): only the operator's deliberate press on one of its
/// buttons saves an answer, and no answer listens, repeats an instruction or sends the draft. The real bar, offscreen, on
/// isolated settings and keys; the event, clock and VoiceOver are fakes. Nothing opens the microphone or posts events.
@MainActor
final class SpeechConsentPanelTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var delegate: Delegate!
    private var model: CommandPanelModel { panel.model }
    /// The fake clock (seconds since boot, as `NSEvent.timestamp`).
    private var now: TimeInterval = 1_000
    private var event: NSEvent?
    private var voiceOver = false
    private var usedLocalSpeech = 0

    private let consentKey = "appleSpeechConsent"

    private final class Delegate: PanelDelegate {
        var submitted: [String] = []
        var stops = 0
        var voiceToggles = 0
        var voiceCancels = 0
        func panelSubmitted(_ text: String) { submitted.append(text) }
        func panelRequestedStop() { stops += 1 }
        func panelToggledVoice() { voiceToggles += 1 }
        func panelCancelledVoice() { voiceCancels += 1 }
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    override func setUp() async throws {
        suite = "app.glide.tests.speech-consent-panel-\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        settings.cliInstallCheck = { _ in false }
        panel = makePanel(settings: settings)
        delegate = Delegate()
        panel.delegate = delegate
    }

    override func tearDown() async throws {
        panel.hide()
        panel = nil
        settings = nil
        delegate = nil
        defaults = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
    }

    private func makePanel(settings: AppSettings) -> CommandPanelController {
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        panel.currentInputEvent = { [unowned self] in self.event }
        panel.isVoiceOverRunning = { [unowned self] in self.voiceOver }
        panel.uptime = { [unowned self] in self.now }
        panel.onUseLocalSpeech = { [unowned self] in self.usedLocalSpeech += 1 }
        return panel
    }

    // MARK: Events

    private func click(at time: TimeInterval) -> NSEvent? {
        NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
    }

    private func key(_ code: UInt16, _ characters: String, at time: TimeInterval, repeat isRepeat: Bool = false,
                     modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: isRepeat, keyCode: code)
    }

    /// A click the agent posted (tagged as Hyperglide's own input). Built, never posted.
    private func agentClick() throws -> NSEvent? {
        let cgEvent = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                            mouseCursorPosition: .zero, mouseButton: .left))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        return NSEvent(cgEvent: cgEvent)
    }

    /// Asks and lets the card be up for a second.
    private func requestAndWait(afterDenial: Bool = false) throws -> UUID {
        let id = try XCTUnwrap(panel.requestAppleSpeechConsent(afterDenial: afterDenial))
        now += 1
        return id
    }

    private var allowedHint: String { L10n.tr("speech.consent.allowed_hint") }

    // MARK: Allow

    func testAFreshProfileAsksAndADeliberateClickAllowsWithoutListening() throws {
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        model.append(.user, "earlier question")
        model.input = "my draft"
        let id = try requestAndWait()
        XCTAssertEqual(model.surface, .confirming)
        XCTAssertTrue(panel.hasPendingConfirmation)
        XCTAssertTrue(panel.hasPendingAppleSpeechConsent)
        XCTAssertTrue(panel.isVisible)
        XCTAssertNil(defaults.object(forKey: consentKey), "asking saves nothing")

        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)

        XCTAssertEqual(settings.appleSpeechConsent, .granted)
        XCTAssertEqual(defaults.string(forKey: consentKey), "granted")
        XCTAssertNil(model.appleSpeechRequestID)
        XCTAssertFalse(panel.hasPendingConfirmation)
        XCTAssertEqual(model.input, "my draft", "the draft stays")
        XCTAssertEqual(model.messages.first?.text, "earlier question")
        XCTAssertEqual(model.messages.last?.text, allowedHint, "the user is told to start a new attempt")
        XCTAssertEqual(model.messages.last?.source, .local)
        XCTAssertFalse(model.isListening, "allowing never opens the microphone")
        XCTAssertEqual(delegate.voiceToggles, 0)
        XCTAssertEqual(delegate.submitted, [], "nothing asked earlier runs again")
        XCTAssertEqual(usedLocalSpeech, 0)
    }

    func testSpaceOnTheFocusedButtonAllows() throws {
        let id = try requestAndWait()
        event = key(49, " ", at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .granted)
    }

    func testStrayPressesNeverAnswer() throws {
        let id = try requestAndWait()
        let agent = try agentClick()
        let strays: [(String, NSEvent?)] = [
            ("no event (voice, a call from code)", nil),
            ("Return", key(36, "\r", at: now)),
            ("keypad Enter", key(76, "\u{3}", at: now)),
            ("a held Space", key(49, " ", at: now, repeat: true)),
            ("the push-to-talk chord", key(49, " ", at: now, modifiers: [.control, .option])),
            ("another key", key(0, "a", at: now)),
            ("a click already on its way", click(at: now - 0.9)),
            ("the agent's click", agent),
        ]
        for choice in [AppleSpeechChoice.allow, .type, .localOnly] {
            for (name, stray) in strays {
                event = stray
                model.onAppleSpeechAnswer(id, choice)
                XCTAssertEqual(settings.appleSpeechConsent, .undecided, "\(choice) after \(name)")
                XCTAssertEqual(model.appleSpeechRequestID, id, "the card waits after \(name)")
                XCTAssertTrue(model.appleSpeechAttemptRefused, name)
            }
        }
        XCTAssertNil(defaults.object(forKey: consentKey), "nothing saved")
        XCTAssertEqual(usedLocalSpeech, 0)
        XCTAssertEqual(delegate.submitted, [])
    }

    func testTooSoonAfterTheCardNothingIsSaved() throws {
        let id = try XCTUnwrap(panel.requestAppleSpeechConsent())
        now += 0.1
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(model.appleSpeechRequestID, id)
    }

    func testVoiceOverPressesAButtonButNoKeyOrRepeatDoes() throws {
        voiceOver = true
        let id = try requestAndWait()
        for (name, stray) in [("Return", key(36, "\r", at: now)), ("a held Space", key(49, " ", at: now, repeat: true))] {
            event = stray
            model.onAppleSpeechAnswer(id, .allow)
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, name)
        }
        event = nil // VoiceOver presses through accessibility, with no event of its own.
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .granted)
    }

    // MARK: Decline

    func testStayWithTypingDeclinesAndFocusesTheKeptDraft() throws {
        model.input = "open Notes"
        let id = try requestAndWait()
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .type)
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
        XCTAssertNil(model.appleSpeechRequestID)
        XCTAssertEqual(model.input, "open Notes")
        XCTAssertTrue(model.panelIsKey, "the field takes the keyboard (simulated offscreen)")
        XCTAssertEqual(delegate.submitted, [], "declining never sends the draft")
        XCTAssertEqual(usedLocalSpeech, 0)
        XCTAssertFalse(model.messages.contains { $0.text == allowedHint })
    }

    func testOnMacOnlyDeclinesAndHandsOverToTheLocalModel() throws {
        let id = try requestAndWait()
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .localOnly)
        XCTAssertEqual(settings.appleSpeechConsent, .denied)
        XCTAssertEqual(usedLocalSpeech, 1)
        XCTAssertNil(model.appleSpeechRequestID)
        XCTAssertFalse(model.isListening)
        XCTAssertEqual(delegate.voiceToggles, 0)
        XCTAssertEqual(delegate.submitted, [])
    }

    func testADenialIsFinalUntilTheUserAsksAgain() throws {
        settings.setAppleSpeechConsent(.denied)
        XCTAssertNil(panel.requestAppleSpeechConsent(), "a declined recipient is not asked at every attempt")
        XCTAssertNil(model.appleSpeechRequestID)

        let id = try requestAndWait(afterDenial: true)
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .granted)
        XCTAssertNil(panel.requestAppleSpeechConsent(afterDenial: true), "nothing to ask once allowed")
        XCTAssertNil(model.appleSpeechRequestID)
    }

    // MARK: Closing and late answers

    func testReturnNeverAnswersTheCardNorSendsTheKeptDraft() throws {
        for draft in ["", "open Notes"] {
            model.input = draft
            let id = try requestAndWait()
            for repeated in [false, true, true] {
                event = key(36, "\r", at: now, repeat: repeated)
                model.onReturn()
                XCTAssertEqual(model.appleSpeechRequestID, id, "the card waits (draft “\(draft)”)")
                XCTAssertEqual(model.input, draft, "the kept draft stays as it is")
            }
            XCTAssertEqual(settings.appleSpeechConsent, .undecided)
            XCTAssertEqual(delegate.submitted, [], "nothing reaches the app")
            model.onEscape()
            XCTAssertNil(model.appleSpeechRequestID)
        }
        model.onReturn()
        XCTAssertEqual(delegate.submitted, ["open Notes"], "after the card closes the draft goes out on purpose")
    }

    func testEscapeStopAndHidingCloseWithoutAnAnswer() throws {
        model.append(.user, "earlier question")
        model.input = "my draft"
        for close in ["Escape", "Stop", "hide"] {
            let id = try requestAndWait()
            switch close {
            case "Escape": model.onEscape()
            case "Stop": model.onStop()
            default: panel.hide()
            }
            XCTAssertNil(model.appleSpeechRequestID, close)
            XCTAssertFalse(panel.hasPendingAppleSpeechConsent, close)
            event = click(at: now)
            model.onAppleSpeechAnswer(id, .allow)
            XCTAssertEqual(settings.appleSpeechConsent, .undecided, "a late answer after \(close) saves nothing")
            XCTAssertNil(defaults.object(forKey: consentKey), close)
        }
        XCTAssertEqual(delegate.stops, 1)
        XCTAssertEqual(model.input, "my draft")
        XCTAssertEqual(model.messages.map(\.text), ["earlier question"])
        XCTAssertEqual(delegate.submitted, [])
    }

    func testAnAnswerToAWithdrawnCardDoesNotTouchTheNewOne() throws {
        let first = try requestAndWait()
        model.onEscape()
        let second = try requestAndWait()
        XCTAssertNotEqual(first, second)
        event = click(at: now)
        model.onAppleSpeechAnswer(first, .allow)
        model.onAppleSpeechAnswer(first, .type)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(model.appleSpeechRequestID, second)
        XCTAssertFalse(model.appleSpeechAttemptRefused, "a late answer is ignored, not refused")
    }

    func testARepeatedAttemptKeepsTheSameCard() throws {
        let id = try XCTUnwrap(panel.requestAppleSpeechConsent())
        now += 1
        XCTAssertEqual(panel.requestAppleSpeechConsent(), id, "a repeated shortcut doesn't make the card newer")
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .granted, "the card's timing was not reset")
    }

    func testRevokingOrGrantingElsewhereWithdrawsTheCard() throws {
        let id = try requestAndWait()
        settings.setAppleSpeechConsent(.denied) // Settings, say.
        XCTAssertNil(model.appleSpeechRequestID, "the card asked about the old state")
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .denied, "a late click never grants after a revocation")

        let next = try requestAndWait(afterDenial: true)
        settings.setAppleSpeechConsent(.granted)
        XCTAssertNil(model.appleSpeechRequestID)
        model.onAppleSpeechAnswer(next, .type)
        XCTAssertEqual(settings.appleSpeechConsent, .granted, "a late decline changes nothing either")
    }

    func testTheConversationShortcutDoesNothingUnderTheCard() throws {
        _ = try requestAndWait()
        panel.toggleConversation()
        XCTAssertEqual(delegate.voiceToggles, 0, "nothing listens under the card")
        panel.toggle()
        XCTAssertTrue(panel.isVisible, "the bar shortcut focuses the card instead of hiding it")
        XCTAssertNotNil(model.appleSpeechRequestID)
    }

    // MARK: One card at a time

    func testTheSpeechCardNeverAnswersAConfirmation() async throws {
        let speech = try requestAndWait()
        let asked = expectation(description: "the question is on the bar")
        let watch = model.$confirmation.compactMap { $0 }.first().sink { _ in asked.fulfill() }
        let answer = Task { @MainActor in await self.panel.agentConfirm("Send the message?") }
        // Never left waiting, whatever fails below: a cancelled question is declined.
        defer { answer.cancel() }
        await fulfillment(of: [asked], timeout: 20)
        watch.cancel()
        guard model.confirmation == "Send the message?" else {
            answer.cancel()
            _ = await answer.value
            return XCTFail("the question never came up")
        }
        XCTAssertNil(model.appleSpeechRequestID, "the question replaced the speech card")
        XCTAssertNil(panel.requestAppleSpeechConsent(), "an earlier risky question is never pushed aside")
        XCTAssertEqual(model.confirmation, "Send the message?")

        event = click(at: now)
        model.onAppleSpeechAnswer(speech, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
        XCTAssertEqual(model.confirmation, "Send the message?", "a speech answer doesn't approve the question")

        model.onConfirm(false)
        let approved = await answer.value
        XCTAssertFalse(approved)

        let next = try requestAndWait()
        model.onConfirm(true)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided, "a confirmation's yes doesn't answer the speech card")
        XCTAssertEqual(model.appleSpeechRequestID, next)
    }

    func testTheCardShowsInTheHybridBar() throws {
        settings.hybridBar = true
        XCTAssertTrue(model.hybridBar)
        let id = try requestAndWait()
        XCTAssertEqual(model.surface, .confirming)
        XCTAssertFalse(model.usesHybridCard, "the card uses the confirmation's place")
        XCTAssertTrue(model.sheetIsVisible)
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(settings.appleSpeechConsent, .granted)
    }

    // MARK: Settings → Voice

    /// "Zezwól" in Settings (also after an earlier denial) goes through the same rule as the bar's card, with no card
    /// (`shownAt` nil). Only the wiring is checked here; the full rule is in `CommandPanelDecisionInputTests.testDeliberateDecisionInputRule`.
    func testSettingsAllowsOnlyADeliberatePressAndStartsNoSpeech() {
        func press(_ kind: DeliberateDecisionInput.Kind, at time: TimeInterval, repeat isRepeat: Bool = false,
                   synthetic: Bool = false) -> DeliberateDecisionInput {
            DeliberateDecisionInput(kind: kind, timestamp: time, isRepeat: isRepeat, isSynthetic: synthetic)
        }
        let refused: [(String, DeliberateDecisionInput?, Bool)] = [
            ("the agent's click on a covered point", press(.click, at: now, synthetic: true), false),
            ("the agent's click with VoiceOver on", press(.click, at: now, synthetic: true), true),
            ("a late Space", press(.space, at: now - 0.9), false),
            ("a held Space", press(.space, at: now, repeat: true), false),
            ("Return", press(.key, at: now), false),
            ("no event without VoiceOver (voice, a call from code)", nil, false),
        ]
        for decision in [AppleSpeechConsent.undecided, .denied] {
            if decision == .denied { settings.setAppleSpeechConsent(.denied) }
            for (name, input, voiceOver) in refused {
                _ = SettingsVoiceSectionView.allowAppleSpeech(in: settings, input: input, now: now, voiceOver: voiceOver)
                XCTAssertEqual(settings.appleSpeechConsent, decision, "\(name) while \(decision)")
            }
        }
        XCTAssertEqual(defaults.string(forKey: consentKey), "denied", "only the revocation was saved")

        let granted: [(String, DeliberateDecisionInput?, Bool)] = [
            ("a fresh click", press(.click, at: now), false),
            ("Space on the focused button", press(.space, at: now), false),
            ("VoiceOver's own press, with no event", nil, true),
        ]
        for (name, input, voiceOver) in granted {
            settings.setAppleSpeechConsent(.denied)
            _ = SettingsVoiceSectionView.allowAppleSpeech(in: settings, input: input, now: now, voiceOver: voiceOver)
            XCTAssertEqual(settings.appleSpeechConsent, .granted, name)
            XCTAssertEqual(defaults.string(forKey: consentKey), "granted", name)
        }
        XCTAssertFalse(model.isListening, "allowing in Settings never opens the microphone")
        XCTAssertEqual(delegate.voiceToggles, 0)
        XCTAssertEqual(delegate.submitted, [])
        XCTAssertNil(model.appleSpeechRequestID, "Settings shows no card in the bar")
    }

    // MARK: Settings without preferences

    func testADraftOfTheSettingsSavesNoAnswer() throws {
        panel.hide()
        let draft = AppSettings(defaults: nil, preferredLanguages: ["en-US"])
        draft.cliInstallCheck = { _ in false }
        panel = makePanel(settings: draft)
        panel.delegate = delegate
        let id = try requestAndWait()
        event = click(at: now)
        model.onAppleSpeechAnswer(id, .allow)
        XCTAssertEqual(draft.appleSpeechConsent, .undecided, "a draft never grants")
        XCTAssertFalse(model.messages.contains { $0.text == allowedHint }, "nothing to tell")
        XCTAssertNil(model.appleSpeechRequestID)
    }
}
