import AppKit
import GlideTestSupport
import Security
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// The whole way from another command, a hand on the mouse or a limit to what the user sees and decides. Real are the bar, the
/// listener, the activity monitor, the gate, the review and the run. The form, the models, the microphone, the recognizer and
/// the mouse events are made up, and the wiring of `AppDelegate` is repeated in `setUp`.
@MainActor
final class SkillInterruptionTests: XCTestCase {
    private final class Bar: PanelDelegate {
        var submit: (String) -> Void = { _ in }
        var stop: () -> Void = {}
        func panelSubmitted(_ text: String) { submit(text) }
        func panelRequestedStop() { stop() }
        func panelToggledVoice() {}
        func panelCancelledVoice() {}
        func panelRequestedNewConversation() {}
        func panelRequestedSettings() {}
        func panelSelectedModel(_ modelID: String) {}
    }

    /// What went on to local commands and the bar's model.
    private struct Submitted: Equatable { let words: String; let source: InputSource }

    private var root: URL!
    private var keychain: FakeSkillIntegrityKeychain!
    private var store: SkillLibraryStore!
    private var window: DemoWindow!
    private var library: SkillLibrary!
    private var settings: AppSettings!
    private var panel: CommandPanelController!
    private var delegate: Bar!
    private var gate: SkillCommandGate!
    private var monitor: UserActivityMonitor!
    private let clock = ConversationClock()
    private var sessions: [DemoSession] = []
    private var asked: [SkillRecipient] = []
    /// Of each conversation, in order. Without one left the model stays silent.
    private var replies: [[String]] = []
    private var recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model A", account: "konto-1")
    private var others = [SkillRecipient(provider: "Drugi dostawca", model: "Model B")]
    private var isBusy = false
    private var tasks: [Submitted] = []
    private var announced: [String] = []
    private var time: TimeInterval = 100
    private var acting: [Bool] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-pause-\(UUID().uuidString)")
        keychain = FakeSkillIntegrityKeychain()
        store = SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        AppLocalization.shared.setSelection(.polish)
        let defaults = InMemoryDefaults()
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: GlideStudioMode(defaults: defaults))
        monitor = UserActivityMonitor(now: { [clock] in clock.now }, sleep: { [clock] in await clock.sleep($0) })
        delegate = Bar()
        delegate.submit = { [unowned self] in submit($0, .typed) }
        delegate.stop = { [unowned self] in library.review?.model?.stopRun() }
        panel.delegate = delegate
        makeLibrary()
    }

    override func tearDown() async throws {
        library.review?.closeNow()
        library.closeWindowForTesting()
        clock.finish()
        panel.debugReset()
        try? FileManager.default.removeItem(at: root)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func makeLibrary(polish: Bool = true) {
        let demo = DemoWindow()
        demo.polish = polish
        window = demo
        (sessions, asked, tasks, announced, acting) = ([], [], [], [], [])
        var run = SkillRunSetup(hands: demo, makeSession: { [unowned self] recipient, _ in
            asked.append(recipient)
            let session = DemoSession(replies.isEmpty ? [] : replies.removeFirst())
            sessions.append(session)
            return session
        }, isBusyElsewhere: { [unowned self] in isBusy })
        run.successor = { [unowned self] limited in others.first { !limited.contains($0) } }
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: demo, catalogue: demo.catalogue, recipient: { [unowned self] in recipient }, run: run),
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        // As `AppDelegate`.
        library.review?.onActing = { [unowned self] in
            acting.append($0)
            monitor.agentActive = $0
        }
        library.review?.onNewTask = { [unowned self] in
            XCTAssertNil(library.review?.model, "nothing of the skill is left by then")
            submit($0, $1)
        }
        gate = SkillCommandGate(skill: { [unowned self] in library.review?.model }, expand: { [unowned self] in settings.commandRequest(for: $0) })
        monitor.onUserTakeover = { [unowned self] in gate.userTookOver() }
    }

    /// As `AppDelegate.submitToAgent` begins.
    private func submit(_ words: String, _ source: InputSource) {
        let answer = gate.takes(words, source: source)
        if answer == .held { panel.showLocalFeedback(L10n.tr("skills.run.bar_paused"), error: false) }
        if answer == .pass { tasks.append(Submitted(words: words, source: source)) }
    }

    private func type(_ words: String) {
        panel.model.input = words
        panel.model.onReturn()
    }

    private func reviewed() async throws -> SkillReviewModel {
        if try await store.list().isEmpty {
            _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPokaż więcej opcji.",
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł"]))
        }
        await library.reload()
        library.show()
        await library.reload(select: "film-test")
        await library.openReview()
        let model = try XCTUnwrap(library.review?.model)
        model.uptime = { [unowned self] in time }
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
        model.isVoiceOverRunning = { false }
        model.sleep = { _ in try? await Task.sleep(for: .seconds(3600)) }
        model.setData("SEKRET-PO", for: .title)
        await model.pointToWindow()
        XCTAssertTrue(model.canStart)
        return model
    }

    private func approve(_ model: SkillReviewModel) throws -> Task<Void, Never> {
        model.askToStart()
        time += 1
        return try XCTUnwrap(model.approveStart())
    }

    /// One confirmed move, and the model is thinking about the next.
    private func working(then next: [String] = ["done"]) async throws -> SkillReviewModel {
        replies = [["click #1"], next]
        let model = try await reviewed()
        _ = try approve(model)
        try await eventually { self.sessions.first?.sent.count == 2 }
        XCTAssertEqual(acting.last, true)
        return model
    }

    /// The hand moves in another app.
    private func moveMouse(_ steps: Int = 5) throws {
        for _ in 0..<steps {
            let made = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
            made.setIntegerValueField(.mouseEventDeltaX, value: 3)
            made.setIntegerValueField(.eventSourceUnixProcessID, value: 0) // As hardware events carry.
            made.timestamp = CGEventTimestamp(clock.now * 1_000_000_000)
            monitor.handle(try XCTUnwrap(NSEvent(cgEvent: made)), insideGlide: false)
        }
    }

    private func texts(_ window: NSWindow?) async throws -> String {
        let window = try XCTUnwrap(window)
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(60))
        }
        return AccessibleTexts.all(in: window).joined(separator: "\n")
    }

    /// Paused, given back, and nothing read, sent or pressed however long it lasts.
    private func assertStandsStill(_ model: SkillReviewModel, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await eventually { model.isSettled }
        XCTAssertNotNil(model.interruption, file: file, line: line)
        XCTAssertEqual(acting.last, false, file: file, line: line)
        XCTAssertEqual(window.activations, window.releases, file: file, line: line)
        XCTAssertTrue(sessions.allSatisfy { !$0.isRunning }, file: file, line: line)
        let before = [window.reads, window.presses.count, window.activations, sessions.count]
        clock.move(to: clock.now + 600)
        time += 600
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual([window.reads, window.presses.count, window.activations, sessions.count], before, file: file, line: line)
        XCTAssertNotNil(model.interruption, file: file, line: line)
    }

    // MARK: Another command

    func testATypedCommandWaitsInThePrivateWindowAndGoingOnDropsIt() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working()
        panel.show()
        type("SEKRET-DOPISEK zmień tytuł")
        XCTAssertEqual(tasks, [])
        XCTAssertEqual(model.run?.state, .paused)
        try await assertStandsStill(model)
        let own = try XCTUnwrap(library.review?.window)
        let shown = try await texts(own)
        for text in ["Wstrzymano", "Masz inne polecenie, więc czekam.", "SEKRET-DOPISEK zmień tytuł", "Zmień dane", "Kontynuuj bez zmian",
                     "Zakończ skill i zacznij nowe zadanie", "Naciśnięto: Więcej opcji"] { XCTAssertTrue(shown.contains(text), text) }
        XCTAssertEqual(own.sharingType, .none)
        XCTAssertEqual(own.level, .floating)
        for other in NSApp.windows where other !== own && other.sharingType != .none {
            XCTAssertFalse(AccessibleTexts.all(in: other).joined().contains("SEKRET"))
        }
        XCTAssertFalse(panel.model.messages.contains { $0.text.contains("SEKRET") }, "the bar says only that the skill waits")
        XCTAssertTrue(panel.model.messages.contains { $0.text == "Skill czeka. Wybierz w jego oknie, co dalej." })
        XCTAssertFalse(announced.contains { $0.contains("SEKRET") })
        XCTAssertTrue(announced.last?.hasPrefix("Wstrzymano. ") == true)

        await model.continueUnchanged()?.value
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertNil(model.interruption)
        XCTAssertNil(model.note)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertFalse(sessions.flatMap(\.sent).joined().contains("SEKRET"), "neither the words nor a value")
        XCTAssertEqual(window.presses, ["Więcej opcji"])
        XCTAssertEqual(window.activations, 2)
        XCTAssertEqual(window.releases, 2)
        XCTAssertEqual(tasks, [])
    }

    func testASpokenCommandWaitsToo() async throws {
        let rig = try ConversationRig()
        let model = try await working()
        XCTAssertNil(gate.transcript("SEKRET", begun: gate.utterance))
        panel.beginVoiceTranscribing(preview: gate.transcript("SEKRET", begun: gate.utterance) ?? "")
        XCTAssertEqual(panel.model.settlingTranscript, "")
        panel.clearVoiceTranscribing()
        let deliver = rig.speech.onUtterance
        rig.speech.onUtterance = { [unowned self] in
            deliver?($0)
            submit($0, .voice)
        }
        try await rig.start()
        try await rig.say("otwórz notatki")
        try await rig.listen(3)
        XCTAssertEqual(rig.texts, ["otwórz notatki"])
        XCTAssertEqual(model.interruption?.cause, .command("otwórz notatki", .voice))
        XCTAssertEqual(tasks, [])
        // More words replace the first ones. "Yes" and "go on" are only words.
        try await rig.say("tak kontynuuj")
        try await rig.listen(3)
        XCTAssertEqual(model.interruption?.cause, .command("tak kontynuuj", .voice))
        try await assertStandsStill(model)
        try await rig.say("zatrzymaj")
        try await rig.listen(3)
        XCTAssertEqual(model.run?.ending, .stopped)
        XCTAssertNil(model.interruption)
        XCTAssertEqual(tasks, [])
        // After the end speech is ordinary again.
        XCTAssertEqual(gate.transcript("Tekst", begun: gate.utterance), "Tekst")
        try await rig.say("sprawdź pocztę")
        try await rig.listen(3)
        XCTAssertEqual(tasks, [Submitted(words: "sprawdź pocztę", source: .voice)])
        await rig.cleanUp()
    }

    func testStopWordsStopAtOnce() async throws {
        for words in ["stop", "Zatrzymaj!", "przerwij zadanie", "Stop task"] {
            let model = try await working()
            type(words)
            XCTAssertEqual(model.run?.ending, .stopped, words)
            XCTAssertEqual(tasks, [], words)
            try await eventually { model.isSettled }
            library.review?.closeNow()
            library.closeWindowForTesting()
            makeLibrary()
        }
    }

    func testTheNewTaskGetsOnlyItsOwnWordsOnceTheSkillIsGone() async throws {
        let model = try await working()
        let run = try XCTUnwrap(model.run)
        type("Otwórz notatki")
        try await eventually { model.isSettled }
        isBusy = true
        time += 1
        model.startNewTask()
        XCTAssertEqual(model.startNotice, .busy)
        XCTAssertNotNil(model.interruption, "still to decide")
        XCTAssertEqual(tasks, [])
        isBusy = false
        model.startNewTask()
        XCTAssertEqual(tasks, [Submitted(words: "Otwórz notatki", source: .typed)])
        XCTAssertEqual(run.ending, .stopped)
        XCTAssertNil(library.review?.window)
        XCTAssertTrue(model.data.isEmpty)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(acting.last, false)
        // The dead skill can't be woken from here.
        await model.continueUnchanged()?.value
        XCTAssertEqual(sessions.count, 1)
        type("Następne")
        XCTAssertEqual(tasks.count, 2)
    }

    func testChangingTheDataNeedsANewReviewAndANewOK() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working()
        type("Tytuł ma być krótszy")
        model.changeData()
        XCTAssertNil(model.run)
        XCTAssertNil(model.interruption)
        XCTAssertEqual(model.stage, .edited)
        XCTAssertEqual(model.data[.title], "SEKRET-PO", "to be changed, not typed again")
        XCTAssertEqual(model.note, "Tytuł ma być krótszy")
        try await eventually { model.isSettled }
        let shown = try await texts(library.review?.window)
        XCTAssertTrue(shown.contains("Twój dopisek") && shown.contains("Tytuł ma być krótszy"))
        XCTAssertFalse(model.canStart)
        await model.approveStart()?.value
        await model.continueUnchanged()?.value
        XCTAssertEqual(sessions.count, 1)

        model.setData("SEKRET-KRÓTSZY", for: .title)
        window.isMore = false
        await model.check()
        XCTAssertTrue(model.canStart)
        replies = [["done"]]
        await (try approve(model)).value
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertNil(model.note)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertFalse(sessions[1].sent.joined().contains("krótszy"))
        XCTAssertFalse(sessions[1].sent.joined().contains("already pressed"), "a new run knows nothing of the old one")
        XCTAssertEqual(tasks, [])
    }

    func testHidingTheBarAndClearingTheDrawingsInterruptNothing() async throws {
        let model = try await working()
        let run = try XCTUnwrap(model.run)
        for words in ["Ukryj pasek", "Wyczyść rysunki", "Hide the bar", "Clear drawings"] {
            XCTAssertNotNil(LocalCommand.recognize(words), words)
            type(words)
            XCTAssertTrue(run.state == .thinking, words)
        }
        XCTAssertEqual(tasks.map(\.words), ["Ukryj pasek", "Wyczyść rysunki", "Hide the bar", "Clear drawings"], "they run as always")
        panel.show()
        panel.hide()
        XCTAssertEqual(run.state, .thinking)
        XCTAssertNil(model.interruption)
        XCTAssertTrue(sessions[0].isRunning)
        XCTAssertEqual(window.releases, 0)
        // Any other local command is another command.
        type("Pokaż półkę")
        XCTAssertEqual(run.state, .paused)
        XCTAssertEqual(tasks.count, 4)
    }

    func testWithoutASkillAtWorkEveryCommandGoesItsUsualWay() async throws {
        type("stop")
        type("Otwórz notatki")
        XCTAssertEqual(tasks.map(\.words), ["stop", "Otwórz notatki"])
        let model = try await reviewed()
        type("W czasie przeglądu")
        XCTAssertEqual(tasks.count, 3)
        XCTAssertNil(model.interruption)
        try moveMouse()
        XCTAssertNil(model.interruption)
        model.askToStart()
        type("stop")
        XCTAssertNil(model.question, "Stop also takes the question away")
        replies = [["done"]]
        await (try approve(model)).value
        XCTAssertEqual(model.run?.ending, .lastStep)
        type("Po końcu")
        gate.userTookOver()
        XCTAssertEqual(tasks.last?.words, "Po końcu")
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertNil(model.interruption)
    }

    // MARK: The user's hands

    func testTheMousePausesAndLettingGoResumesNothing() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working()
        var idles = 0
        monitor.onUserIdle = { idles += 1 }
        try moveMouse(2)
        XCTAssertNil(model.interruption, "a tremble of 6 points")
        try moveMouse()
        XCTAssertEqual(model.interruption?.cause, .takeover)
        XCTAssertEqual(model.run?.state, .paused)
        try await assertStandsStill(model)
        XCTAssertFalse(monitor.agentActive)
        XCTAssertEqual(idles, 0)
        let shown = try await texts(library.review?.window)
        XCTAssertTrue(shown.contains("Wstrzymano") && shown.contains("Kontynuuj bez zmian") && shown.contains("Zmień dane"))
        XCTAssertFalse(shown.contains("nowe zadanie"), "there is no other command")
        // Words said meanwhile join the decision. The mouse on its way to a button doesn't take them back.
        type("Otwórz notatki")
        gate.userTookOver()
        XCTAssertEqual(model.interruption?.cause, .command("Otwórz notatki", .typed))

        time += 1
        await model.continueUnchanged()?.value
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertFalse(monitor.isWatchingPointerForTesting, "no real mouse is watched")
    }

    func testWhatTheUserDidMeanwhileEndsInANewReview() async throws {
        let changes: [(String, SkillRun.Ending?, () throws -> Void)] = [
            ("another view", .windowChanged, { self.window.isMore = false }), ("another film", .windowChanged, { self.window.film = "FILM_B" }),
            ("the permission", .windowLost, { self.window.allowed = false }), ("the window", .windowLost, { self.window.comesForward = false }),
            ("the AI", .recipientChanged, { self.recipient = SkillRecipient(provider: "Inny", model: "C") }),
            ("only the account of the same AI", .recipientChanged, {
                self.recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model A", account: "konto-2")
            }),
            ("the skill", .skillChanged, {
                let file = self.root.appendingPathComponent("items/film-test/SKILL.md")
                try (Data(contentsOf: file) + Data("\nZapisz film.".utf8)).write(to: file)
            }),
        ]
        for (name, ending, change) in changes {
            let old = recipient
            let model = try await working(then: ["click #2"])
            try moveMouse()
            try await eventually { model.isSettled }
            try change()
            time += 1
            await model.continueUnchanged()?.value
            XCTAssertEqual(model.run?.ending, ending, name)
            if ending == .skillChanged { XCTAssertEqual(model.stage, .failed(.skillChanged), name) }
            XCTAssertEqual(window.presses.count, 1, name)
            XCTAssertTrue(sessions.dropFirst().allSatisfy(\.sent.isEmpty), name)
            XCTAssertEqual(window.activations, window.releases, name)
            library.review?.closeNow()
            library.closeWindowForTesting()
            recipient = old
            makeLibrary()
        }
    }

    /// Nobody can tell whether it is still the approved skill, so the run ends as if it weren't, and what it did stays in sight.
    func testASkillThatCannotBeVerifiedAfterAPauseDoesNotGoOn() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working(then: ["click #2"])
        try moveMouse()
        try await eventually { model.isSettled }
        keychain.readFailure = errSecAuthFailed
        time += 1
        await model.continueUnchanged()?.value
        XCTAssertEqual(model.stage, .failed(.verificationUnavailable))
        XCTAssertEqual(model.run?.ending, .skillChanged)
        XCTAssertEqual(model.run?.moves.count, 1)
        XCTAssertEqual(window.presses.count, 1)
        XCTAssertTrue(sessions.dropFirst().allSatisfy(\.sent.isEmpty))
        XCTAssertEqual(window.activations, window.releases)
        let shown = try await texts(library.review?.window)
        XCTAssertTrue(shown.contains("albo nie da się go teraz sprawdzić"), shown)
        XCTAssertFalse(shown.contains("Okno wyboru pliku"), "no sheet was opened: \(shown)")
    }

    func testOnlyADeliberatePressGoesOn() async throws {
        let model = try await working()
        type("Otwórz notatki")
        try await eventually { model.isSettled }
        let shownAt = time
        for (name, wait, input) in [("too early", 0.39, DeliberateDecisionInput(kind: .click, timestamp: 0.39)), ("Return", 1, .init(kind: .key, timestamp: 1)),
                                    ("a repeat", 1, .init(kind: .space, timestamp: 1, isRepeat: true)),
                                    ("Hyperglide itself", 1, .init(kind: .click, timestamp: 1, isSynthetic: true)), ("voice", 1, nil)] as [(String, TimeInterval, DeliberateDecisionInput?)] {
            time = shownAt + wait
            model.currentInput = { input.map { .init(kind: $0.kind, timestamp: shownAt + $0.timestamp, isRepeat: $0.isRepeat, isSynthetic: $0.isSynthetic) } }
            XCTAssertNil(model.continueUnchanged(), name)
            model.startNewTask()
            XCTAssertTrue(model.isAttemptRefused, name)
            XCTAssertNotNil(model.interruption, name)
        }
        XCTAssertEqual(tasks, [])
        XCTAssertEqual(sessions.count, 1)
        // Leaving needs no such care.
        model.stopRun()
        XCTAssertEqual(model.run?.ending, .stopped)
        XCTAssertFalse(model.isWorking)
    }

    func testAnInterruptionBetweenTheOKAndTheRunAsksToo() async throws {
        for goesOn in [true, false] {
            replies = [["done"]]
            let model = try await reviewed()
            var hits = 0
            window.onActivate = { [unowned self] in
                hits += 1
                if hits == 1 { submit("Otwórz notatki", .typed) }
            }
            await (try approve(model)).value
            XCTAssertNil(model.run)
            XCTAssertEqual(sessions.count, 0)
            XCTAssertEqual(tasks, [])
            try await assertStandsStill(model)
            XCTAssertTrue(model.isWorking)
            if goesOn {
                await model.continueUnchanged()?.value
                XCTAssertEqual(model.run?.ending, .lastStep)
            } else {
                window.title = "Ktoś zmienił"
                await model.continueUnchanged()?.value
                XCTAssertNil(model.run)
                XCTAssertEqual(model.startNotice, .changed)
                XCTAssertEqual(sessions.count, 0)
            }
            XCTAssertEqual(window.activations, window.releases)
            library.review?.closeNow()
            library.closeWindowForTesting()
            makeLibrary()
        }
    }

    func testAnInterruptionOrStopWhileGoingOnCounts() async throws {
        for isStop in [false, true] {
            let model = try await working()
            try moveMouse()
            try await eventually { model.isSettled }
            window.onActivate = { [unowned self] in if isStop { model.stopRun() } else { submit("Czekaj", .typed) } }
            time += 1
            await model.continueUnchanged()?.value
            XCTAssertEqual(sessions.count, 1)
            XCTAssertEqual(window.activations, window.releases)
            if isStop {
                XCTAssertEqual(model.run?.ending, .stopped)
            } else {
                XCTAssertEqual(model.run?.state, .paused)
                XCTAssertEqual(model.interruption?.cause, .command("Czekaj", .typed))
                XCTAssertEqual(tasks, [])
            }
            library.review?.closeNow()
            library.closeWindowForTesting()
            makeLibrary()
        }
    }

    func testEditingDuringAnInterruptedStartInvalidatesEvenRestoredData() async throws {
        let model = try await reviewed()
        window.onActivate = { [unowned self] in submit("Zmień dane", .typed) }
        await (try approve(model)).value
        XCTAssertNotNil(model.interruption)
        model.setData("Nowa", for: .title)
        model.setData("SEKRET-PO", for: .title)
        time += 1
        XCTAssertNil(model.interruption)
        XCTAssertNil(model.continueUnchanged())
        XCTAssertFalse(model.canStart)
        XCTAssertTrue(sessions.isEmpty)
    }

    /// Neither a second press of Stop, which finds "Finish" in its place, nor Esc held down takes the result away.
    func testADoubleStopKeepsTheResult() async throws {
        for state in ["starting", "working", "paused", "over by itself"] {
            let model: SkillReviewModel
            if state == "starting" {
                model = try await reviewed()
                _ = try approve(model)
            } else {
                model = try await working()
            }
            if state == "paused" {
                try moveMouse()
                try await eventually { model.isSettled }
            }
            let controller = try XCTUnwrap(library.review)
            if state == "over by itself" {
                sessions[0].eventHandler?(.textDelta("done"))
                sessions[0].eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
                try await eventually { model.run?.ending == .lastStep }
            } else {
                controller.requestClose()
            }
            XCTAssertFalse(model.isWorking, state)
            for _ in 0..<2 {
                time += 0.3
                controller.requestClose()
                model.stopRun()
            }
            XCTAssertNotNil(controller.window, state)
            XCTAssertFalse(controller.confirmsDiscard, state)
            XCTAssertEqual(model.run?.ending, state == "starting" ? nil : state == "over by itself" ? .lastStep : .stopped, state)
            // Esc still down since then.
            time += 1
            model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .key, timestamp: time, isRepeat: true) }
            controller.requestClose()
            XCTAssertNotNil(controller.window, state)
            XCTAssertFalse(controller.confirmsDiscard, state)
            model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
            controller.requestClose()
            if state == "starting" {
                XCTAssertTrue(controller.confirmsDiscard, "the typed data is still there")
            } else {
                XCTAssertNil(controller.window, state)
            }
            controller.closeNow()
            library.closeWindowForTesting()
            makeLibrary()
        }
    }

    /// The skill has already started, so the note says only to wait.
    func testAPausedSkillSaysThatAnotherTaskIsRunning() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for (language, busy, other) in [(InterfaceLanguage.polish, "Trwa inne zadanie. Poczekaj, aż się skończy.", "Uruchomisz skill"),
                                        (.english, "Another task is running. Wait until it ends.", "You can run the skill")] {
            AppLocalization.shared.setSelection(language)
            for isNewTask in [false, true] {
                makeLibrary(polish: language == .polish)
                let model = try await working()
                type("Otwórz notatki")
                try await eventually { model.isSettled }
                time += 1
                let before = try await texts(library.review?.window)
                XCTAssertFalse(before.contains(busy))
                isBusy = true
                if isNewTask { model.startNewTask() } else { XCTAssertNil(model.continueUnchanged()) }
                let shown = try await texts(library.review?.window)
                XCTAssertTrue(shown.contains(busy), shown)
                XCTAssertFalse(shown.contains(other), shown)
                XCTAssertEqual(announced.last, busy)
                XCTAssertNotNil(model.interruption)
                XCTAssertEqual(tasks, [])
                XCTAssertEqual(sessions.count, 1)
                isBusy = false
                library.review?.closeNow()
                library.closeWindowForTesting()
            }
        }
    }

    func testStopBeforeResumeCannotActivateTheWindowAgain() async throws {
        let model = try await working()
        try moveMouse()
        try await eventually { model.isSettled }
        time += 1
        let activations = window.activations
        let task = try XCTUnwrap(model.continueUnchanged())
        model.stopRun()
        await task.value
        XCTAssertEqual(window.activations, activations)
        XCTAssertEqual(model.run?.ending, .stopped)
        XCTAssertEqual(sessions.count, 1)
    }

    func testAnotherTaskStartingDuringReactivationPreventsResume() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working(then: ["click #2\ndone"])
        try moveMouse()
        try await eventually { model.isSettled }
        window.onActivate = { [unowned self] in isBusy = true }
        time += 1
        await model.continueUnchanged()?.value
        XCTAssertEqual(window.presses.count, 1)
        XCTAssertEqual(window.releases, window.activations)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(model.startNotice, .busy)
        let result = try await texts(library.review?.window)
        XCTAssertTrue(result.contains(L10n.tr("skills.run.not_started.busy")))
        model.stopRun()
        XCTAssertNil(model.startNotice)
    }

    func testStopAndAnImmediateNewCommandCannotReviveAnUnstartedSkill() async throws {
        let model = try await reviewed()
        let task = try approve(model)
        model.stopRun()
        submit("Nowe polecenie", .typed)
        await task.value
        XCTAssertNil(model.interruption)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(tasks, [Submitted(words: "Nowe polecenie", source: .typed)])
        XCTAssertEqual(window.activations, 0)
    }

    // MARK: A limit

    func testAfterALimitTheNextAINeedsAReviewAndAnOKOfItsOwn() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let model = try await working()
        sessions[0].eventHandler?(.result(TurnResult(isError: true, subtype: "error", errorKind: .planLimit(resetsAt: nil))))
        try await eventually { model.isSettled }
        XCTAssertEqual(model.run?.ending, .modelLimit)
        XCTAssertEqual(asked.map(\.model), ["Model A"], "nobody else is asked by itself")
        let shown = try await texts(library.review?.window)
        for text in ["Model osiągnął limit.", "Może to przejąć: Drugi dostawca, Model B.", "Przejrzyj z nowym odbiorcą", "Naciśnięto: Więcej opcji"] {
            XCTAssertTrue(shown.contains(text), text)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sessions.count, 1)

        model.reviewWithSuccessor()
        XCTAssertNil(model.run)
        XCTAssertEqual(model.recipient.model, "Model B")
        XCTAssertFalse(model.canStart, "the old OK doesn't count")
        await model.approveStart()?.value
        window.isMore = false
        await model.check()
        XCTAssertTrue(model.recipientChanged)
        XCTAssertEqual(model.plan?.recipient.model, "Model B")
        model.askToStart()
        let question = try await texts(library.review?.window)
        XCTAssertTrue(question.contains("dostanie: Drugi dostawca, Model B."))
        XCTAssertEqual(sessions.count, 1)
        model.declineStart()
        XCTAssertEqual(sessions.count, 1, "a no gives it nothing")

        replies = [["click #1\ndone"]]
        await (try approve(model)).value
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertEqual(asked.map(\.model), ["Model A", "Model B"])
        for secret in ["SEKRET", "FILM_A", "form.example", "already pressed"] { XCTAssertFalse(sessions[1].sent.joined().contains(secret), secret) }
        XCTAssertEqual(sessions[1].sent.count, 1)
    }

    func testTheSuccessorCanChangeOrReachItsOwnLimit() async throws {
        func limit(_ model: SkillReviewModel) async throws {
            sessions.last?.eventHandler?(.result(TurnResult(isError: true, subtype: "error", errorKind: .planLimit(resetsAt: nil))))
            try await eventually { model.isSettled }
            XCTAssertEqual(model.run?.ending, .modelLimit)
        }
        let model = try await working()
        try await limit(model)
        model.reviewWithSuccessor()
        window.isMore = false
        await model.check()
        // The user picks another AI in the bar between the review and the OK.
        let old = recipient
        window.onActivate = { [unowned self] in recipient = SkillRecipient(provider: "Inny", model: "C") }
        await (try approve(model)).value
        XCTAssertNil(model.run)
        XCTAssertEqual(model.startNotice, .changed)
        XCTAssertEqual(sessions.count, 1)
        recipient = old
        window.onActivate = {}

        await model.check()
        XCTAssertEqual(model.plan?.recipient.model, "Model B")
        replies = []
        _ = try approve(model)
        try await eventually { self.sessions.count == 2 && self.sessions[1].sent.count == 1 }
        try await limit(model)
        XCTAssertNil(model.successor, "both are at their limit")
        model.reviewWithSuccessor()
        XCTAssertNotNil(model.run, "nothing to review with")
        XCTAssertEqual(sessions.count, 2)
    }

    func testStopStaysUnderThePointerWhenTheSkillPauses() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            for size in [SkillReviewWindow.defaultContentSize, SkillReviewWindow.minimumContentSize] {
                makeLibrary(polish: language == .polish)
                replies = [["click #1"]]
                let model = try await reviewed()
                let own = try XCTUnwrap(library.review?.window)
                own.setContentSize(size)
                func stopFrame() async throws -> NSRect {
                    _ = try await texts(own)
                    let frame = try XCTUnwrap(CommandBarComposerSnapshotTests.accessibleElements(in: own).first {
                        $0.label == L10n.tr("bar.stop.a11y") && !$0.frame.isEmpty
                    }?.frame)
                    XCTAssertGreaterThan(frame.width, 20)
                    return frame
                }
                window.holdRead = true
                let start = try approve(model)
                try await eventually { self.window.pending != nil }
                defer { window.pending?.resume(); window.pending = nil }
                let starting = try await stopFrame()
                model.userTookOver()
                window.pending?.resume()
                window.pending = nil
                await start.value
                let beforeStart = try await stopFrame()
                XCTAssertTrue(beforeStart.contains(starting))
                time += 1
                _ = try XCTUnwrap(model.continueUnchanged())
                try await eventually { self.sessions.first?.sent.count == 2 }
                let before = try await stopFrame()
                XCTAssertEqual(before, starting)
                model.userTookOver()
                try await eventually { model.isSettled }
                let mouse = try await stopFrame()
                XCTAssertTrue(mouse.contains(before), "mouse: \(before) -> \(mouse)")
                submit(String(repeating: "A long command. ", count: 40) + "END", .typed)
                let command = try await stopFrame()
                XCTAssertTrue(command.contains(before), "command: \(before) -> \(command)")
                model.stopRun()
                library.review?.closeNow()
                library.closeWindowForTesting()
            }
        }
    }

    // MARK: Pictures

    /// HG_PAUSE_RENDERS=<folder> keeps them.
    func testRendersInBothLanguagesSizesAndLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_PAUSE_RENDERS"].map { URL(fileURLWithPath: $0) }
        let oldAppearance = NSApp.appearance
        defer { NSApp.appearance = oldAppearance }
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            for state in ["mouse", "command", "note", "limit"] {
                makeLibrary(polish: language == .polish)
                let model = try await working()
                switch state {
                case "mouse": try moveMouse()
                case "limit":
                    sessions[0].eventHandler?(.result(TurnResult(isError: true, subtype: "error", errorKind: .planLimit(resetsAt: nil))))
                default: type(language == .polish ? "Skróć tytuł i dodaj na końcu numer odcinka" : "Make the title shorter and add the episode number")
                }
                try await eventually { model.isSettled }
                if state == "note" { model.changeData() }
                let controller = try XCTUnwrap(library.review)
                for (system, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    NSApp.appearance = NSAppearance(named: appearance)
                    for size in [NSSize(width: 640, height: 600), NSSize(width: 480, height: 420)] {
                        let host = NSHostingView(rootView: SkillReviewView(model: model, controller: controller).frame(width: size.width, height: size.height))
                        host.appearance = NSAppearance(named: .darkAqua)
                        host.frame = NSRect(origin: .zero, size: size)
                        host.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(20))
                        host.layoutSubtreeIfNeeded()
                        let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: picture)
                        XCTAssertGreaterThan(picture.pixelsWide, 0)
                        guard let folder else { continue }
                        let file = "\(state)-\(language == .polish ? "pl" : "en")-\(system)-\(Int(size.width))x\(Int(size.height)).png"
                        try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(file))
                    }
                }
                controller.closeNow()
                library.closeWindowForTesting()
            }
        }
    }
}
