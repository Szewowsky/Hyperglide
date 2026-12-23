import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Stop, cancellation and Apple Speech integration (`SpeechAndStopCoordinator`), plus legacy `workMode` →
/// `confirmEveryChange` safety behavior with the real settings, offscreen bar and local command router.
/// The agent, the microphone, T3 Code, Screen Studio and the notes are stand-ins. Nothing leaves the test.
@MainActor
final class SpeechAndStopIntegrationTests: XCTestCase {
    private var suite = ""
    private var folder: URL?
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var router: LocalCommandRouter!
    private var coordinator: SpeechAndStopCoordinator!
    private var perf: PerfTrace!
    private var bar: Bar!

    /// Side effects that would leave Hyperglide, in order.
    private var events: [String] = []
    private var feedbacks: [(text: String, isError: Bool)] = []
    /// Words the stand-in agent got.
    private var agentGot: [String] = []
    private var agentBusy = false
    private var agentStops = 0
    /// `dropVoice` calls: listening, a hold's pre-roll, starts and transcripts of that moment dropped.
    private var voiceDrops = 0
    /// T3 Code and the notes wait, once called, until the test releases them.
    private var holdsT3 = false
    private var holdsNote = false
    private var t3Gate: CheckedContinuation<Void, Never>?
    private var noteGate: CheckedContinuation<Void, Never>?

    private final class Bar: PanelDelegate {
        var submitted: (String) -> Void = { _ in }
        var stopped: () -> Void = {}
        func panelSubmitted(_ text: String) { submitted(text) }
        func panelRequestedStop() { stopped() }
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    override func setUp() async throws {
        try await super.setUp()
        try build()
    }

    override func tearDown() async throws {
        await finishPending()
        coordinator = nil
        router = nil
        panel = nil
        settings = nil
        bar = nil
        InMemoryDefaults().removePersistentDomain(forName: suite)
        if let folder { try? FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    /// Releases every held call and question, then waits for the router's task: nothing runs after the test.
    private func finishPending() async {
        holdsT3 = false
        holdsNote = false
        t3Gate?.resume()
        t3Gate = nil
        noteGate?.resume()
        noteGate = nil
        panel?.hide() // Answers a pending question with no.
        await router?.currentTask?.value
    }

    /// A profile on isolated defaults.
    private func build(older: Bool = false, aiSkipped: Bool = false, legacyWorkMode: String? = nil,
                       confirmEveryChange: Bool? = nil) throws {
        panel?.hide()
        if !suite.isEmpty { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suite = "app.glide.tests.speech-stop-integration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        if older { defaults.set(true, forKey: "hasCompletedOnboarding") }
        if aiSkipped { defaults.set(AIActivationState.skipped.rawValue, forKey: "aiActivationState") }
        if let legacyWorkMode { defaults.set(legacyWorkMode, forKey: "workMode") }
        if let confirmEveryChange { defaults.set(confirmEveryChange, forKey: "confirmEveryChange") }
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        self.folder = folder
        perf = PerfTrace(file: folder.appendingPathComponent("perf.jsonl"), isEnabled: { true })
        router = makeRouter()
        coordinator = SpeechAndStopCoordinator(
            settings: settings, panel: panel, localCommands: router,
            agentIsBusy: { [weak self] in self?.agentBusy ?? false },
            stopAgent: { [weak self] in
                self?.agentStops += 1
                self?.agentBusy = false
            },
            dropVoice: { [weak self] in self?.voiceDrops += 1 })
        let bar = Bar()
        bar.submitted = { [weak self] in self?.submit($0) }
        bar.stopped = { [weak self] in self?.coordinator.stop() }
        self.bar = bar
        panel.delegate = bar
    }

    private func makeRouter() -> LocalCommandRouter {
        let actions = LocalCommandActions(
            openT3: { [weak self] draft, approve in
                guard let self else { return "" }
                try await approve?()
                self.events.append(draft.map { "t3:\($0)" } ?? "t3")
                if self.holdsT3 { await withCheckedContinuation { self.t3Gate = $0 } }
                return "Otwarto T3 Code."
            },
            screenStudio: { [weak self] command, approve in
                try await approve?()
                self?.events.append("ss:\(command)")
                return "ok"
            },
            note: { [weak self] _, _ in
                guard let self else { return "" }
                self.events.append("note")
                if self.holdsNote { await withCheckedContinuation { self.noteGate = $0 } }
                return "zapisano"
            })
        return LocalCommandRouter(
            settings: settings,
            // The real question card in the bar.
            confirm: { [weak panel = self.panel] question in await panel?.agentConfirm(question) ?? false },
            hideBar: { [weak self] in self?.events.append("hideBar") },
            openSettings: {}, clearDrawings: {}, newConversation: {},
            setRecording: { [weak self] on in self?.events.append("recording(\(on))") },
            setConversation: { _ in },
            feedback: { [weak self] text, isError in self?.feedbacks.append((text, isError)) },
            actions: actions,
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] }),
            shouldHideBarOnRecordingStart: { false })
    }

    /// As `AppDelegate.submitToAgent` routes a request: aliases, the local router, then the agent.
    private func submit(_ input: String, voice: Bool = false) {
        perf.submitted(voice: voice, characters: input.count)
        let text: String
        switch settings.commandRequest(for: input) {
        case .text(let expanded):
            text = expanded
        case .refused(let refusal):
            panel.preserveDraftIfEmpty(input)
            feedbacks.append((refusal, true))
            perf.finish(perf.takeSubmitted(.local), .refused)
            return
        }
        if router.handle(text, agentBusy: agentBusy, preserveDraft: panel.preserveDraftIfEmpty) { return }
        agentGot.append(text)
        perf.finish(perf.takeSubmitted(.llm), .done) // The stand-in agent answers at once.
    }

    private func waitForGate(_ gate: () -> CheckedContinuation<Void, Never>?, _ name: String,
                             file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where gate() == nil { await Task.yield() }
        XCTAssertNotNil(gate(), "\(name) not called", file: file, line: line)
    }

    private func waitForQuestion(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !panel.hasPendingConfirmation { await Task.yield() }
        XCTAssertTrue(panel.hasPendingConfirmation, "no question", file: file, line: line)
    }

    // MARK: Stop

    /// The agent works and a note is being saved: the bar's Stop (the menu and Esc twice reach the same `stop()`) ends
    /// both; neither is overlooked.
    func testStopEndsTheAgentAndALocalCommandTogether() async throws {
        holdsNote = true
        agentBusy = true
        submit("Zapisz na półce: plan odcinka")
        await waitForGate({ noteGate }, "the notes")

        panel.model.onStop()
        XCTAssertEqual(agentStops, 1)
        XCTAssertFalse(router.isBusy)
        XCTAssertTrue(panel.model.stopRequested)
        await finishPending()
        XCTAssertFalse(feedbacks.contains { $0.text == "zapisano" })
    }

    /// Only a local command asks (Screen Studio): Stop answers its question with no and leaves the idle agent alone.
    func testStopWithOnlyALocalQuestionDeclinesIt() async throws {
        submit("Rozpocznij nagrywanie.")
        await waitForQuestion()

        coordinator.stop()
        XCTAssertFalse(router.isBusy)
        XCTAssertEqual(agentStops, 0)
        XCTAssertFalse(panel.model.stopRequested, "no task to mark")
        await router.currentTask?.value
        XCTAssertFalse(panel.hasPendingConfirmation)
        XCTAssertEqual(events, [], "never started")
    }

    /// Only the Apple Speech card waits (no task, no local command): the menu offers Stop Task for it, and Stop
    /// withdraws it without marking a task that never ran as stopped or stopping the idle agent.
    func testStopWithOnlyAppleSpeechCardWithdrawsItAndMarksNoTask() {
        XCTAssertFalse(coordinator.hasOtherStoppableWork)
        XCTAssertNotNil(panel.requestAppleSpeechConsent())
        XCTAssertTrue(coordinator.hasOtherStoppableWork, "the menu's Stop Task is enabled for it")

        coordinator.stop()
        XCTAssertFalse(panel.hasPendingAppleSpeechConsent)
        XCTAssertFalse(coordinator.hasOtherStoppableWork)
        XCTAssertFalse(panel.model.stopRequested, "no task to mark")
        XCTAssertEqual(agentStops, 0)
        XCTAssertEqual(settings.appleSpeechConsent, .undecided)
    }

    // MARK: The microphone's order (`SpeechAndStopCoordinator.dropCapture`, used by `AppDelegate.dropVoice`)

    /// A ⌘D conversation listens and the main shortcut is pressed but not yet held past its threshold (`.pendingHold`):
    /// the hold ends with only `.cancelHoldTimer`, and the conversation is still stopped, checked on its own after.
    func testDropCaptureStopsAConversationUnderAPendingHold() {
        var machine = PushToTalkStateMachine()
        let pressed = machine.hotkeyPressed(pttEnabled: true)
        guard case .scheduleHoldTimer? = pressed.first else { return XCTFail("no hold started: \(pressed)") }
        var conversationListening = true
        var handled: [[PushToTalkEffect]] = []
        var stops = 0

        SpeechAndStopCoordinator.dropCapture(cancelHold: { machine.cancel() },
                                             handle: { handled.append($0) },
                                             conversationActive: { conversationListening },
                                             stopConversation: { stops += 1; conversationListening = false })
        XCTAssertEqual(handled, [[.cancelHoldTimer]], "the pre-roll and the timer go")
        XCTAssertEqual(stops, 1, "the conversation doesn't stay listening")
        XCTAssertFalse(machine.isSessionActive)
        XCTAssertEqual(machine.hotkeyReleased(), [], "the later release toggles nothing")
    }

    /// A hold already listening is ended by its own effect (which stops the recognizer): the conversation step finds
    /// nothing left and stops nothing a second time. Without a hold, only the conversation (or its start) is stopped.
    func testDropCaptureEndsAListeningHoldOnceAndAConversationAlone() throws {
        var machine = PushToTalkStateMachine()
        let pressed = machine.hotkeyPressed(pttEnabled: true)
        guard case .scheduleHoldTimer(let id)? = pressed.first else { return XCTFail("no hold started: \(pressed)") }
        _ = machine.holdThresholdElapsed(sessionID: id)
        _ = machine.listeningStarted(sessionID: id)
        XCTAssertEqual(machine.state, .recording(sessionID: id))
        var listening = true
        var handled: [[PushToTalkEffect]] = []
        var stops = 0
        SpeechAndStopCoordinator.dropCapture(cancelHold: { machine.cancel() },
                                             handle: { handled.append($0); listening = false }, // As `cancelPTTListening`.
                                             conversationActive: { listening },
                                             stopConversation: { stops += 1 })
        XCTAssertEqual(handled, [[.cancelListening(sessionID: id)]], "ended without sending")
        XCTAssertEqual(stops, 0)

        var idle = PushToTalkStateMachine()
        var starting = true // `manualVoiceStarting`: a ⌘D start still waiting for the recognizer.
        SpeechAndStopCoordinator.dropCapture(cancelHold: { idle.cancel() }, handle: { handled.append($0) },
                                             conversationActive: { starting }, stopConversation: { starting = false })
        XCTAssertFalse(starting)
        XCTAssertEqual(handled.count, 1, "no hold, nothing handled for it")
    }

    func testReplacedBuiltinStaysLocalForTypedAndTranscribedInput() async throws {
        XCTAssertTrue(settings.setBuiltinPhrase("Moje materiały", for: "show"))
        for voice in [false, true] {
            panel.model.input = ""
            events.removeAll()
            submit("Pokaż półkę", voice: voice)
            XCTAssertTrue(events.isEmpty)
            XCTAssertEqual(panel.model.input, "Pokaż półkę")
            submit("Moje materiały", voice: voice)
            await router.currentTask?.value
            XCTAssertEqual(events, ["note"])
            XCTAssertTrue(agentGot.isEmpty)
        }
    }

    /// A built-in command that is off ends here with the words kept, typed or transcribed, in every phrasing.
    func testDisabledCommandNeverReachesTheAgentAndRunsNothing() async {
        for family in [CommandFamily.model, .effort, .marker, .note, .draftT3] {
            XCTAssertTrue(settings.disableCommand(family))
        }
        let model = settings.model
        let effort = settings.selectedEffort
        for voice in [false, true] {
            for phrase in ["Przełącz na Astrę", "Przełącz na haiku", "Ustaw effort na niski", "Postaw znacznik",
                           "Zapisz na półce: kup mikrofon", "Zapisz na półce", "Wpisz w T3 Code: popraw testy", "Wpisz w T3 Code"] {
                let label = "\(phrase) (\(voice ? "voice" : "typed"))"
                panel.model.input = ""
                feedbacks.removeAll()
                submit(phrase, voice: voice)
                await router.currentTask?.value
                XCTAssertEqual(agentGot, [], "the agent got: \(label)")
                XCTAssertEqual(events, [], label)
                XCTAssertEqual(feedbacks.map(\.text), [L10n.tr("alias.disabled.message")], label)
                XCTAssertEqual(feedbacks.last?.isError, true, label)
                XCTAssertEqual(panel.model.input, phrase, label)
            }
        }
        XCTAssertEqual(settings.model, model)
        XCTAssertEqual(settings.selectedEffort, effort)

        // A draft already in the field is not replaced.
        panel.model.input = "Mój szkic"
        submit("Postaw znacznik", voice: true)
        XCTAssertEqual(panel.model.input, "Mój szkic")
        XCTAssertEqual(events, [])

        // Ordinary words, a negation and a question about the command are still the agent's.
        for phrase in ["co jest na ekranie", "Nie dodaj marker", "Jak dodać marker?"] { submit(phrase) }
        XCTAssertEqual(agentGot, ["co jest na ekranie", "Nie dodaj marker", "Jak dodać marker?"])
    }

    /// Given to another action, the phrase runs that one; with the command back on, the command.
    func testFreedPhraseRunsTheOwnShortcutUntilTheCommandReturns() async {
        settings.disableCommand(.marker)
        settings.saveAlias(CommandAlias(phrase: "Dodaj marker", targetID: "show"))
        for voice in [false, true] {
            events.removeAll()
            submit("Dodaj marker", voice: voice)
            await router.currentTask?.value
            XCTAssertEqual(events, ["note"])
        }
        XCTAssertFalse(settings.enableCommand(.marker), "the phrase is taken")
        XCTAssertTrue(settings.enableCommand(.marker, removing: settings.conflicts(enabling: .marker)))
        events.removeAll()
        submit("Dodaj marker", voice: true)
        await router.currentTask?.value
        XCTAssertEqual(events, ["ss:marker", "recording(true)"])
        XCTAssertEqual(agentGot, [])
    }

    /// Submits `phrase` with an empty field and waits for a local command, if it starts one.
    private func submitFresh(_ phrase: String, voice: Bool) async {
        panel.model.input = ""
        events.removeAll()
        feedbacks.removeAll()
        agentGot.removeAll()
        submit(phrase, voice: voice)
        await router.currentTask?.value
    }

    /// A Shelf paste that is off, with an introduction, a question mark or a closing colon. The exact phrase never gets
    /// to the agent. “Okej, …” together with “?” or “:” is no longer the exact phrase and was never corrected: the agent
    /// gets it, as with the command on.
    func testDisabledShelfPasteWithPunctuationNeverRuns() async {
        settings.disableCommand(.shelfT3)
        for voice in [false, true] {
            for phrase in ["Okej, wklej pierwszy tekst", "Wklej pierwszy tekst?", "Wklej pierwszy tekst:",
                           "Wklej screen 4 do T3 Code:", "Wklej z półki do T3?", "Wklej z półki do T3:"] {
                await submitFresh(phrase, voice: voice)
                XCTAssertEqual(agentGot, [], phrase)
                XCTAssertEqual(events, [], phrase)
                XCTAssertEqual(feedbacks.map(\.text), [L10n.tr("alias.disabled.message")], phrase)
                XCTAssertEqual(panel.model.input, phrase)
            }
            for phrase in ["Okej, wklej pierwszy tekst?", "Okej, wklej pierwszy tekst:"] {
                await submitFresh(phrase, voice: voice)
                XCTAssertEqual(agentGot, [phrase])
                XCTAssertEqual(events, [], phrase)
            }
        }
    }

    /// The kept phrase of a marker that is off sounds like a paste: neither runs.
    func testKeptPhraseOfADisabledCommandDoesNotRunAnotherCommand() async {
        XCTAssertTrue(settings.setBuiltinPhrase("Wklei pierwszy tekst", for: "marker"))
        for voice in [false, true] {
            await submitFresh("Wklei pierwszy tekst", voice: voice)
            XCTAssertEqual(events, ["ss:marker", "recording(true)"])
        }
        settings.disableCommand(.marker)
        for voice in [false, true] {
            await submitFresh("Wklei pierwszy tekst", voice: voice)
            XCTAssertEqual(events, [])
            XCTAssertEqual(agentGot, [])
            XCTAssertEqual(feedbacks.map(\.text), [L10n.tr("alias.disabled.message")])
        }
    }

    /// An assistant shortcut saved with a command as its prompt reaches neither the agent nor the command. A shortcut to
    /// the same command still runs it while it is off.
    func testAssistantShortcutCannotCarryACommandPastItsSwitch() async {
        settings.commandAliases = [
            CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: "Wpisz w T3 Code"),
            CommandAlias(phrase: "Druga prośba", targetID: CommandAlias.agent, instruction: "Mój znacznik"),
            CommandAlias(phrase: "Trzecia prośba", targetID: CommandAlias.agent, instruction: "Otwórz Safari"),
            CommandAlias(phrase: "Krótki opis", targetID: CommandAlias.agent, instruction: "Opisz ekran krótko"),
            CommandAlias(phrase: "Mój znacznik", targetID: "marker", replacesBuiltin: true),
            CommandAlias(phrase: "Stary skrót", targetID: "marker"),
        ]
        settings.disableCommand(.draftT3)
        settings.disableCommand(.marker)
        for voice in [false, true] {
            for phrase in ["Moja prośba", "Druga prośba", "Trzecia prośba"] {
                await submitFresh(phrase, voice: voice)
                XCTAssertEqual(agentGot, [], phrase)
                XCTAssertEqual(events, [], phrase)
                XCTAssertEqual(feedbacks.map(\.text), [L10n.tr("alias.local_instruction.message")], phrase)
                XCTAssertEqual(panel.model.input, phrase)
            }
            await submitFresh("Krótki opis", voice: voice)
            XCTAssertEqual(agentGot, ["Opisz ekran krótko"])
            await submitFresh("Stary skrót", voice: voice)
            XCTAssertEqual(events, ["ss:marker", "recording(true)"])
            XCTAssertEqual(agentGot, [])
        }
    }

    /// Hand-edited preferences that replace the phrase ending a recording: it still ends it.
    func testInjectedReplacementCannotBlockEndingARecording() async {
        settings.commandAliases = [CommandAlias(phrase: "Fraza pierwsza", targetID: "finish", replacesBuiltin: true)]
        for voice in [false, true] {
            await submitFresh("Zakończ nagrywanie", voice: voice)
            XCTAssertEqual(events, ["ss:finish", "recording(false)"])
            XCTAssertEqual(agentGot, [])
        }
    }

    /// The hint would name a command that is off: said instead, locally, with the words kept.
    func testUnclearNoteAndTransferSayTheirCommandIsOff() async {
        settings.disableCommand(.note)
        settings.disableCommand(.shelfT3)
        for voice in [false, true] {
            for phrase in ["Zapisz notatkę", "Wklej z półki do T3 i wyślij"] {
                await submitFresh(phrase, voice: voice)
                XCTAssertEqual(agentGot, [], phrase)
                XCTAssertEqual(events, [], phrase)
                XCTAssertEqual(feedbacks.map(\.text), [L10n.tr("alias.disabled.message")], phrase)
                XCTAssertEqual(panel.model.input, phrase)
            }
        }
    }

    /// With everything else off, Stop still ends the task and a local question, and a recording can still be ended.
    func testStopWorksWithEveryOtherCommandOff() async {
        submit("Rozpocznij nagrywanie.")
        await waitForQuestion()
        settings.setDisabledCommands(Set(CommandFamily.allCases))
        agentBusy = true
        coordinator.stop()
        await router.currentTask?.value
        XCTAssertEqual(agentStops, 1)
        XCTAssertFalse(router.isBusy || panel.hasPendingConfirmation)
        XCTAssertEqual(events, [])

        submit("Zakończ nagrywanie", voice: true)
        await router.currentTask?.value
        XCTAssertEqual(events, ["ss:finish", "recording(false)"])
        XCTAssertEqual(agentGot, [])
    }

    func testShelfTextAndSyntheticTranscriptsStayLocal() async throws {
        let phrases = ["Wklej drugi wpis z półki do T3", "Wklej screen z półki do nowego wątku w T3 Code",
                       "Wklej screen z opisem z pułki do nowego wątku w te trzy"]
        for voice in [false, true] {
            events.removeAll()
            for phrase in phrases {
                submit(phrase, voice: voice)
                await router.currentTask?.value
            }
            XCTAssertEqual(events, ["note", "note", "note"])
        }
        panel.model.input = ""
        submit("Zapisz notatkę: szkic", voice: true)
        XCTAssertEqual(panel.model.input, "Zapisz notatkę: szkic")
        submit("Wklej z półki do T3 i wyślij", voice: true)
        XCTAssertEqual(panel.model.input, "Zapisz notatkę: szkic")
        XCTAssertTrue(agentGot.isEmpty)
    }

    /// Each phrase, typed and transcribed, never reaches the agent: it either runs as a Shelf command or is refused with
    /// the words kept in the field.
    private func assertRunsOrIsRefusedLocally(_ phrases: [String], file: StaticString = #filePath,
                                              line: UInt = #line) async {
        for voice in [false, true] {
            for phrase in phrases {
                let label = "\(phrase) (\(voice ? "voice" : "typed"))"
                panel.model.input = ""
                events.removeAll()
                feedbacks.removeAll()
                agentGot.removeAll()
                submit(phrase, voice: voice)
                await router.currentTask?.value
                XCTAssertEqual(agentGot, [], "the agent got: \(label)", file: file, line: line)
                let ran = events == ["note"]
                let refused = events.isEmpty && feedbacks.last?.isError == true && panel.model.input == phrase
                XCTAssertTrue(ran || refused, "neither run nor refused with the draft kept: \(label)",
                              file: file, line: line)
            }
        }
    }

    /// Close transcriptions of “Wklej pierwszy tekst” whose meaning is clear.
    func testClearVariantsOfPasteFirstTextNeverReachTheAgent() async {
        await assertRunsOrIsRefusedLocally([
            "W klej pierwszy tekst", "Wklei pierwszy tekst", "Wkleić pierwszy tekst", "Wklejaj pierwszy tekst",
            "Wklej pierwszy text", "Okej, wklej pierwszy tekst", "Wklej pierwszy tekst tutaj",
            "Wkleić pierwszy tekst z półki do T3",
        ])
    }

    /// Cut off or ambiguous forms of “Wklej pierwszy tekst”.
    func testIncompleteVariantsOfPasteFirstTextNeverReachTheAgent() async {
        await assertRunsOrIsRefusedLocally([
            "Wklej pierwszy teks", "Wklej pierwsze teksty", "Wklej jeden tekst", "Wklej pierwszy",
        ])
    }

    /// A question is answered by the agent and pastes nothing.
    func testQuestionAboutPastingFirstTextReachesTheAgent() async {
        for voice in [false, true] {
            events.removeAll()
            agentGot.removeAll()
            submit("Okej, wkleić pierwszy tekst?", voice: voice)
            await router.currentTask?.value
            XCTAssertEqual(agentGot, ["Okej, wkleić pierwszy tekst?"])
            XCTAssertEqual(events, [])
        }
    }

    /// “Tekst” alone may mean the Shelf, the clipboard or literal words: refused locally, nothing guessed.
    func testTextToT3WithoutASourceNeverReachesTheAgent() async {
        for voice in [false, true] {
            for phrase in ["wklej tekst do t3 code", "wklej tekst do T3", "wklej tekst do t3code",
                           "wklej wpis do T3 Code", "wklej tekst do T3 i wyślij"] {
                let label = "\(phrase) (\(voice ? "voice" : "typed"))"
                panel.model.input = ""
                events.removeAll()
                feedbacks.removeAll()
                agentGot.removeAll()
                submit(phrase, voice: voice)
                await router.currentTask?.value
                XCTAssertEqual(agentGot, [], "the agent got: \(label)")
                XCTAssertEqual(events, [], label)
                XCTAssertEqual(feedbacks.last?.isError, true, label)
                XCTAssertEqual(panel.model.input, phrase, label)
            }
        }
    }

    /// A legacy `showMe` profile enables `confirmEveryChange` once even when previously `false`, so a local external
    /// command waits for explicit confirmation and never runs when stopped.
    func testLegacyShowMeProfileEnablesConfirmEveryChangeAndAsksBeforeLocalChange() async throws {
        try build(older: true, legacyWorkMode: "showMe", confirmEveryChange: false)
        XCTAssertTrue(settings.confirmEveryChange)

        submit("otwórz T3 Code")
        await waitForQuestion()
        XCTAssertEqual(events, [], "must not open T3 Code before approval")

        coordinator.stop()
        await router.currentTask?.value
        XCTAssertFalse(panel.hasPendingConfirmation)
        XCTAssertEqual(events, [], "declined/stopped action never runs")
    }

    // MARK: The phrases these cases use

    /// Each phrase above reaches the command it stands for (or the agent), while retired mode-switching phrases are not
    /// recognized as commands.
    func testPhrasesReachTheirCommands() {
        XCTAssertEqual(LocalCommand.recognize("Zapisz na półce: plan odcinka"), .glide(.note(.save(.text, "plan odcinka"))))
        XCTAssertEqual(LocalCommand.recognize("Rozpocznij nagrywanie."), .screenStudio(.start))
        XCTAssertEqual(LocalCommand.recognize("otwórz T3 Code"), .glide(.openT3))
        XCTAssertEqual(LocalCommand.recognize("pokaż komendy"), .help)
        XCTAssertNil(LocalCommand.recognize("Przełącz na Zrób za mnie"))
        XCTAssertNil(LocalCommand.recognize("Tryb Zrób za mnie"))
        XCTAssertNil(LocalCommand.recognize("tryb pokaż mi"))
        XCTAssertNil(LocalCommand.recognize("zrób za mnie"))
        XCTAssertNil(LocalCommand.recognize("otwórz Safari"))
        XCTAssertNil(LocalCommand.recognize("co jest na ekranie"))
    }
}
