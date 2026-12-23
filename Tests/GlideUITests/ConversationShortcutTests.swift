import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The global conversation shortcut (⌃⌥D): the real `ShortcutCenter` and the real bar, offscreen. Nothing is
/// registered with macOS, nothing shows on the desktop, and the microphone is fed from buffers.
@MainActor
final class ConversationShortcutTests: XCTestCase {
    private var suites: [String] = []
    private var rig: ConversationRig?
    /// The controller holds its delegate weakly: the test keeps it alive.
    private var app: App?

    override func tearDown() async throws {
        await rig?.cleanUp()
        rig = nil
        app = nil
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        L10n.setSelection(.system)
    }

    /// What AppDelegate does with the bar's microphone button, ⌘D and the shortcut: one toggle for all three.
    private final class App: PanelDelegate {
        let panel: CommandPanelController
        let speech: SpeechListener?
        var toggles = 0
        var cancels = 0
        init(panel: CommandPanelController, speech: SpeechListener? = nil) {
            self.panel = panel
            self.speech = speech
        }
        func panelToggledVoice() {
            toggles += 1
            let stops = panel.model.isListening
            panel.setListening(!stops)
            if stops { speech?.stopAndCommit() }
        }
        func panelCancelledVoice() {
            cancels += 1
            speech?.cancelPendingDeliveries()
            speech?.stop()
            panel.setListening(false)
        }
        func panelSubmitted(_ text: String) {}
        func panelRequestedStop() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.conversation-shortcut-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func makeBar(_ settings: AppSettings, speech: SpeechListener? = nil)
        -> (CommandPanelController, App, ShortcutCenter, FakeRegistrar) {
        APIKeyStore.shared.usesKeychain = false
        let panel = CommandPanelController(settings: settings, offscreen: true)
        let app = App(panel: panel, speech: speech)
        panel.delegate = app
        self.app = app
        let registrar = FakeRegistrar()
        let center = ShortcutCenter(settings: settings, registrar: registrar)
        center.setHandlers(for: .conversation, press: { panel.toggleConversation() }, release: {})
        return (panel, app, center, registrar)
    }

    // MARK: On and off, from any app

    func testShortcutStartsAndEndsTheConversationWithoutTheKeyboard() {
        let (panel, app, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        XCTAssertEqual(center.refresh(), [])
        XCTAssertFalse(panel.isVisible)

        registrar.press(.controlOptionD)
        XCTAssertTrue(panel.isVisible, "the bar opens")
        XCTAssertTrue(panel.model.isListening)
        XCTAssertEqual(panel.model.surface, .listening, "and shows that it listens")
        XCTAssertFalse(panel.model.isPushToTalkSession, "a conversation, not a hold")
        XCTAssertFalse(panel.model.panelIsKey)

        registrar.press(.controlOptionD)
        XCTAssertFalse(panel.model.isListening)
        XCTAssertNotEqual(panel.model.surface, .listening)
        XCTAssertFalse(panel.model.panelIsKey)
        XCTAssertEqual(app.toggles, 2)
        XCTAssertEqual(app.cancels, 0, "the last words are sent, not thrown away")
        panel.hide()
    }

    func testTheListenerStartsAndTheLastWordsAreSent() async throws {
        let rig = try ConversationRig()
        self.rig = rig
        let (panel, _, center, registrar) = makeBar(rig.settings, speech: rig.speech)
        center.refresh()

        registrar.press(.controlOptionD)
        XCTAssertTrue(panel.model.isListening)
        try await rig.start()
        try await rig.say("pokaż moje notatki")
        try await rig.listen(0.3)
        XCTAssertEqual(rig.texts, [], "still within a pause")
        registrar.press(.controlOptionD)
        XCTAssertFalse(rig.speech.isListening, "the microphone is off")
        try await rig.clockRuns(2)
        XCTAssertEqual(rig.texts, ["pokaż moje notatki"])
        XCTAssertFalse(panel.model.panelIsKey)
        panel.hide()
    }

    /// The window the user types in stays key as long as the bar never becomes key and Glide never becomes the
    /// active app. Offscreen the bar only notes that it would have taken the keyboard (`panelIsKey`): a test can't
    /// hold a real key window without taking the keyboard from whoever is at this Mac.
    func testTheWindowBeingTypedInKeepsTheKeyboard() {
        var tookKeyboard: [String] = []
        let token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                           queue: nil) { note in
            tookKeyboard.append(String(describing: type(of: note.object!)))
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let (panel, _, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        center.refresh()
        let wasActive = NSApp?.isActive ?? false

        registrar.press(.controlOptionD)
        XCTAssertTrue(panel.model.isListening)
        XCTAssertFalse(panel.model.panelIsKey, "the bar never asked for the keyboard")
        // A sentence goes out and its reply comes in: still the user's keyboard.
        panel.agentTaskStarted("Pokaż notatki")
        panel.agentPhaseChanged(.acting)
        panel.agentSaid("Gotowe.")
        panel.agentPhaseChanged(.idle)
        XCTAssertTrue(panel.model.isListening, "the conversation goes on")
        XCTAssertFalse(panel.model.panelIsKey)

        registrar.press(.controlOptionD)
        XCTAssertFalse(panel.model.isListening)
        XCTAssertFalse(panel.model.panelIsKey)
        XCTAssertEqual(tookKeyboard, [], "no window became key")
        XCTAssertEqual(NSApp?.isActive ?? false, wasActive, "Glide didn't become the active app")

        // The same check sees the keyboard move when the bar is opened for typing.
        panel.focusInput()
        XCTAssertTrue(panel.model.panelIsKey)
        panel.hide()
    }

    func testAFocusedBarKeepsItsDraftAndTheKeyboard() {
        let (panel, app, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        center.refresh()
        panel.focusInput()
        panel.debugSetInput("To jest szkic")
        registrar.press(.controlOptionD)
        registrar.press(.controlOptionD)
        XCTAssertEqual(app.toggles, 2)
        XCTAssertTrue(panel.model.panelIsKey, "as with ⌘D")
        XCTAssertEqual(panel.model.input, "To jest szkic")
        panel.hide()
    }

    func testAWaitingQuestionIsNotCoveredByAConversation() async {
        let (panel, app, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        center.refresh()
        let answer = Task { await panel.agentConfirm("Wysłać?") }
        while !panel.hasPendingConfirmation { await Task.yield() }
        registrar.press(.controlOptionD)
        XCTAssertEqual(app.toggles, 0, "the card can't show that the microphone is on")
        XCTAssertTrue(panel.hasPendingConfirmation, "and the question still waits")
        XCTAssertFalse(panel.model.panelIsKey)

        // One that came up during a conversation doesn't keep the microphone on.
        panel.setListening(true)
        registrar.press(.controlOptionD)
        XCTAssertFalse(panel.model.isListening)
        panel.debugDeclineConfirmation()
        let approved = await answer.value
        XCTAssertFalse(approved)
        panel.hide()
    }

    func testEscEndsItAsBefore() {
        let (panel, app, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        center.refresh()
        registrar.press(.controlOptionD)
        panel.model.onEscape()
        XCTAssertEqual(app.cancels, 1)
        XCTAssertFalse(panel.model.isListening)
        registrar.press(.controlOptionD)
        XCTAssertTrue(panel.model.isListening, "the next press starts a new one")
        panel.hide()
        XCTAssertFalse(panel.model.isListening, "hiding the bar ends it")
    }

    // MARK: The setting

    func testDefaultsToControlOptionDAndIsRemembered() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.conversationHotKey, .controlOptionD)
        XCTAssertEqual(settings.conversationHotKey?.displayName, "⌃⌥D")
        XCTAssertNil(HotKeyCombo.controlOptionD.validationProblem)
        XCTAssertNil(defaults.object(forKey: "conversationHotKey"), "nothing is written until it is changed")

        settings.conversationHotKey = HotKeyCombo(keyCode: 105, modifiers: [])
        XCTAssertEqual(AppSettings(defaults: defaults).conversationHotKey?.displayName, "F13")
        settings.conversationHotKey = nil
        XCTAssertNil(AppSettings(defaults: defaults).conversationHotKey)
    }

    func testSwitchedOffRegistersNothing() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        let (panel, app, center, registrar) = makeBar(settings)
        center.refresh()
        XCTAssertEqual(registrar.active, [.controlOptionSpace, .controlOptionD])

        XCTAssertNil(center.change(.conversation, to: nil))
        XCTAssertNil(settings.conversationHotKey)
        XCTAssertEqual(registrar.active, [.controlOptionSpace], "⌃⌥D goes back to other apps")
        registrar.press(.controlOptionD)
        XCTAssertEqual(app.toggles, 0)
        XCTAssertFalse(panel.isVisible)

        // After a restart too.
        let restarted = FakeRegistrar()
        let next = ShortcutCenter(settings: AppSettings(defaults: defaults), registrar: restarted)
        XCTAssertEqual(next.refresh(), [])
        XCTAssertEqual(restarted.log, ["+⌃⌥Space"])
        XCTAssertNil(next.registered[.conversation])
    }

    func testCollidingShortcutsAreRefusedWithAMessage() {
        let settings = AppSettings(defaults: makeDefaults(), preferredLanguages: ["en-US"])
        let (_, _, center, registrar) = makeBar(settings)
        center.refresh()
        registrar.log = []

        let problem = center.change(.conversation, to: .controlOptionSpace)
        XCTAssertEqual(problem, "⌃⌥Space is already the Hyperglide shortcut.")
        XCTAssertEqual(center.problems[.conversation], problem, "shown under the row in Settings")
        XCTAssertNotNil(center.change(.conversation, to: .controlOptionV), "nor the Astra clip's")
        XCTAssertEqual(center.change(.glide, to: .controlOptionD), "⌃⌥D is already the Conversation shortcut.")

        XCTAssertEqual(registrar.log, [], "a duplicate never reaches the system")
        XCTAssertEqual(settings.conversationHotKey, .controlOptionD)
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)
        XCTAssertEqual(registrar.active, [.controlOptionSpace, .controlOptionD])
    }

    func testTheNewDefaultNeverTakesAShortcutTheUserAlreadyHas() {
        for key in ["hotKey", "astraClipHotKey"] {
            let defaults = makeDefaults()
            defaults.set(HotKeyCombo.controlOptionD.storageString, forKey: key)
            let settings = AppSettings(defaults: defaults)
            XCTAssertNil(settings.conversationHotKey, "off, because \(key) is ⌃⌥D")
            let registrar = FakeRegistrar()
            let center = ShortcutCenter(settings: settings, registrar: registrar)
            center.astraClipWanted = { true }
            XCTAssertEqual(center.refresh(), [])
            XCTAssertTrue(registrar.active.contains(.controlOptionD), "\(key) still works")
        }
    }

    func testAShortcutHeldByAnotherAppLeavesTheMainOneWorking() {
        let (_, _, center, registrar) = makeBar(AppSettings(defaults: makeDefaults()))
        registrar.taken = [.controlOptionD]
        XCTAssertEqual(center.refresh(), [.conversation])
        XCTAssertEqual(registrar.active, [.controlOptionSpace])
        XCTAssertTrue(center.problems[.conversation]?.contains("⌃⌥D") == true)
    }

    func testDeleteInTheRecorderSwitchesItOff() {
        let settings = AppSettings(defaults: makeDefaults())
        let (_, _, center, registrar) = makeBar(settings)
        center.refresh()
        center.setRecorder(UIShortcutRecorder(center: center, monitorHooks: .init(add: { _ in NSObject() }, remove: { _ in }),
                                              notificationCenter: NotificationCenter()))
        center.recorder.start(role: .conversation)
        XCTAssertTrue(center.recorder.handle(isKeyDown: true, keyCode: 51, flags: []))
        XCTAssertNil(settings.conversationHotKey)
        XCTAssertEqual(registrar.active, [.controlOptionSpace])
    }
}
