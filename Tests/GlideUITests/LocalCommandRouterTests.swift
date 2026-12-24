import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// LocalCommandRouter with every side effect mocked: no window, app or recording is touched.
@MainActor
final class LocalCommandRouterTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var events: [String] = []
    private var feedbacks: [(text: String, isError: Bool)] = []
    private var prompts: [String] = []
    /// How each of `prompts` could be approved.
    private var answers: [ConsentAnswer] = []
    private var pendingAnswer: CheckedContinuation<Bool, Never>?
    private var t3Drafts: [String?] = []
    private var t3Result: Result<String, Error> = .success("Otwarto T3 Code (Beta).")
    private var ssResults: [ScreenStudioCommand: Result<String, Error>] = [:]
    /// The one activation rule's readiness check (`RouterReadiness`).
    private var readiness: RouterReadiness!
    private var setupTargets: [SettingsAITarget] = []
    /// The reasons that came with `setupTargets`, in the same order.
    private var setupProblems: [String] = []
    private var activationBusy = false
    /// Screen Studio calls that wait, after they went out, until the test releases them (`release`).
    private var heldSS: Set<ScreenStudioCommand> = []
    private var ssGates: [ScreenStudioCommand: CheckedContinuation<Void, Never>] = [:]
    /// T3 Code waits, after it was opened, until the test resumes `t3Gate`.
    private var holdsT3 = false
    private var t3Gate: CheckedContinuation<Void, Never>?
    private var router: LocalCommandRouter!

    override func setUp() async throws {
        suite = "app.glide.tests.localcommand.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.activateAI(model: "sonnet")
        events = []
        feedbacks = []
        prompts = []
        t3Drafts = []
        ssResults = [:]
        setupTargets = []
        setupProblems = []
        activationBusy = false
        heldSS = []
        ssGates = [:]
        holdsT3 = false
        t3Gate = nil
        readiness = RouterReadiness()
        let readiness = self.readiness!
        settings.modelReadinessCheck = { id, _ in try await readiness.check(id) }
        settings.isActivationBusy = { [unowned self] in self.activationBusy }
        router = makeRouter()
    }

    override func tearDown() async throws {
        pendingAnswer?.resume(returning: false)
        pendingAnswer = nil
        for gate in ssGates.values { gate.resume() }
        ssGates = [:]
        t3Gate?.resume()
        t3Gate = nil
        readiness.resumeAll()
        L10n.setSelection(.system)
        defaults.removePersistentDomain(forName: suite)
        router = nil
        settings = nil
    }

    private func makeRouter(
        openT3: (@MainActor (String?) async throws -> String)? = nil,
        note: (@MainActor (NoteCommand) async throws -> String)? = nil,
        bindActiveT3: (@MainActor () -> LocalCommandActions.NoteAction)? = nil,
        bindPaste: (@MainActor (CommandTargetReading?) -> LocalCommandActions.NoteAction)? = nil,
        shelf: NoteShelf? = nil,
        shouldHideBarOnRecordingStart: (@MainActor () -> Bool)? = nil
    ) -> LocalCommandRouter {
        let actions = LocalCommandActions(
            openT3: { [unowned self] draft, approve in
                try await approve?()
                if let openT3 { return try await openT3(draft) }
                self.t3Drafts.append(draft)
                self.events.append("t3")
                if self.holdsT3 { await withCheckedContinuation { self.t3Gate = $0 } }
                return try self.t3Result.get()
            },
            screenStudio: { [unowned self] command, approve in
                try await approve?()
                self.events.append("ss:\(command)")
                // Already sent: the stand-in ignores cancellation, as a call in flight can.
                if self.heldSS.contains(command) { await withCheckedContinuation { self.ssGates[command] = $0 } }
                return try (self.ssResults[command] ?? .success("ok \(command)")).get()
            },
            note: { [unowned self] command, approve in
                if let shelf { return try await shelf.perform(command, approve: approve) }
                if let note { return try await note(command) }
                self.events.append("note")
                if command == .save(.selection, "") { throw NoteError.noSelection }
                return "zapisano"
            },
            bindActiveT3: bindActiveT3,
            bindPaste: bindPaste
        )
        let perf = PerfTrace(file: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-perf.jsonl"),
                             isEnabled: { false })
        let router = LocalCommandRouter(
            settings: settings,
            confirmAnswer: { [unowned self] prompt, answer in
                self.prompts.append(prompt)
                self.answers.append(answer)
                self.events.append("confirm")
                return await withCheckedContinuation { self.pendingAnswer = $0 }
            },
            hideBar: { [unowned self] in self.events.append("hideBar") },
            openSettings: { [unowned self] in self.events.append("settings") },
            clearDrawings: { [unowned self] in self.events.append("clearDrawings") },
            newConversation: { [unowned self] in self.events.append("newConversation") },
            setRecording: { [unowned self] on in self.events.append("recording(\(on))") },
            setConversation: { [unowned self] on in self.events.append("conversation(\(on))") },
            feedback: { [unowned self] text, isError in self.feedbacks.append((text, isError)) },
            actions: actions,
            perf: perf,
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] }),
            openAISetup: { [unowned self] target, problem in
                self.setupTargets.append(target)
                self.setupProblems.append(problem)
            },
            shouldHideBarOnRecordingStart: shouldHideBarOnRecordingStart
        )
        return router
    }

    /// Lets a held Screen Studio call reach its gate (it went out).
    private func waitForSS(_ command: ScreenStudioCommand, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where ssGates[command] == nil { await Task.yield() }
        XCTAssertNotNil(ssGates[command], "\(command) not sent", file: file, line: line)
    }

    private func release(_ command: ScreenStudioCommand) { ssGates.removeValue(forKey: command)?.resume() }

    /// Lets T3 Code reach its gate (it was opened).
    private func waitForT3(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where t3Gate == nil { await Task.yield() }
        XCTAssertNotNil(t3Gate, "T3 Code not opened", file: file, line: line)
    }

    private func releaseT3() {
        t3Gate?.resume()
        t3Gate = nil
    }

    /// Lets the quick choice reach its readiness check.
    private func waitForCheck(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where readiness.waiting < count { await Task.yield() }
        XCTAssertEqual(readiness.waiting, count, "no readiness check waiting", file: file, line: line)
    }

    private func answer(_ approved: Bool) {
        pendingAnswer?.resume(returning: approved)
        pendingAnswer = nil
    }

    /// Lets the router's task reach the confirmation prompt.
    private func waitForPrompt(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where pendingAnswer == nil { await Task.yield() }
        XCTAssertNotNil(pendingAnswer, "no confirmation asked", file: file, line: line)
    }

    private func finish() async { await router.currentTask?.value }

    private var lastFeedback: (text: String, isError: Bool)? { feedbacks.last }

    // MARK: The button of the question (Preview 9, part D)

    func testTheQuestionsButtonSaysWhatTheCommandDoes() async {
        settings.confirmEveryChange = true
        let cases: [(LocalCommand, [ConsentAnswer])] = [
            (.screenStudio(.start), [ConsentAnswer(button: .record)]),
            (.screenStudio(.finish), [.plain]),
            (.glide(.openT3), [.open]),
            (.glide(.draftT3("Sprawdź testy")), [.open, .plain]),
            (.glide(.draftT3("sudo reboot")), [.open, ConsentAnswer(allowsReturn: false)]),
        ]
        for (command, expected) in cases {
            answers = []
            let phrase: String
            switch command {
            case .screenStudio(.start): phrase = "Rozpocznij nagrywanie"
            case .screenStudio: phrase = "zakończ nagrywanie"
            case .glide(.draftT3(let text)): phrase = "Wpisz w T3 Code: \(text)"
            default: phrase = "Otwórz T3 Code"
            }
            XCTAssertEqual(LocalCommand.recognize(phrase), command, phrase)
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            for _ in expected {
                await waitForPrompt()
                answer(true)
                await Task.yield()
            }
            await finish()
            XCTAssertEqual(answers, expected, phrase)
        }
    }

    // MARK: Routing

    func testConversationIsStartedAndEndedByVoice() {
        for phrase in ["Włącz rozmowę.", "Rozpocznij rozmowę", "włącz rozmowę z Glide"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            XCTAssertEqual(events.popLast(), "conversation(true)", phrase)
        }
        XCTAssertTrue(feedbacks.isEmpty, "the bar shows that it listens")
        for phrase in ["Zakończ rozmowę.", "Wyłącz rozmowę", "zakończ rozmowę z Glide"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: true), "\(phrase), also while the agent works")
            XCTAssertEqual(events.popLast(), "conversation(false)", phrase)
            XCTAssertEqual(feedbacks.popLast()?.text, "Rozmowa zakończona.")
        }
        for phrase in ["nie włączaj rozmowy", "nie, zakończ rozmowę", "zakończ rozmowę z klientem",
                       "włącz rozmowę na Zoomie", "zakończ nagrywanie rozmowy"] {
            XCTAssertNil(LocalCommand.recognize(phrase), phrase)
        }
        XCTAssertTrue(events.isEmpty)
    }

    func testPolishTranscriptsFromLocalCohereRegressionSet() {
        let cases: [(String, LocalCommand)] = [
            ("Zapisz to.", .glide(.note(.save(.screen, "")))),
            ("Zapisz to z notatku. Podoba mi się animacja na dole.",
             .glide(.note(.save(.screen, "Podoba mi się animacja na dole.")))),
            ("Zapisz na półce. Wrócić do tego pomysłu jutro.", .glide(.note(.save(.text, "Wrócić do tego pomysłu jutro.")))),
            ("Pokaż półkę.", .glide(.note(.show))),
            ("Zapisz zaznaczenie.", .glide(.note(.save(.selection, "")))),
            ("Zapisz schowek.", .glide(.note(.save(.clipboard, "")))),
            ("Przyłącz na astre.", .glide(.selectModel(AppSettings.astraClipModelID))),
            ("Wpisz w te trzy kod, przygotuj testy.", .glide(.draftT3("przygotuj testy."))),
            ("Wróć do Sonneta.", .glide(.selectModel("sonnet"))),
            ("Dodaj marter.", .screenStudio(.marker)),
            ("Rozpocznij nagrywanie.", .screenStudio(.start)),
            ("Ustaw effort na wysoki.", .glide(.effort("high")))
        ]
        for (transcript, expected) in cases { XCTAssertEqual(LocalCommand.recognize(transcript), expected, transcript) }
        XCTAssertNil(LocalCommand.recognize("Nie dodaj marter."))
        XCTAssertNil(LocalCommand.recognize("Nie przyłącz na astre."))
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3 Code: .gitignore"), .glide(.draftT3(".gitignore")))
    }

    func testFreeTextGoesToAgent() {
        XCTAssertFalse(router.handle("otwórz Safari i znajdź pogodę na jutro", agentBusy: false))
        XCTAssertFalse(router.handle("otwórz Safari", agentBusy: true))
        XCTAssertTrue(feedbacks.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testOpeningGlideSettingsIsLocalAndDoesNotCatchSystemSettings() {
        for phrase in ["Otwórz ustawienia Glide.", "Ustawienia Glajd", "pokaż ustawienia Glide"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false))
        }
        XCTAssertEqual(events, ["settings", "settings", "settings"])
        XCTAssertFalse(router.handle("Otwórz ustawienia systemowe", agentBusy: false))
        XCTAssertFalse(router.handle("Nie otwieraj ustawień Glide", agentBusy: false))
        XCTAssertTrue(router.handle("Ustawienia Glide", agentBusy: true))
        XCTAssertEqual(events.count, 3)
    }

    func testScreenshotCommandsStayLocalAndTargetOnlyTheRequestedDraft() async {
        var received: [NoteCommand] = []
        router = makeRouter(note: { command in received.append(command); return "" })
        for phrase in ["Wklej screen z półki do nowego wątku w t3 code",
                       "Załącz zrzut ekranu z półki do nowego wątku w te trzy",
                       "Wklej obraz z półki do nowego wątku w T3 jako załącznik"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertEqual(received, Array(repeating: NoteCommand.draftT3(newThread: true, content: .image), count: 3))
        for phrase in ["Wklej drugi screen z półki do T3", "Wklej drugi zrzut ekranu z półki do T3 Code",
                       "Wklej screenshot numer 2 z pułki do te trzy"] {
            XCTAssertEqual(LocalCommand.recognize(phrase),
                           .glide(.note(.draftT3(newThread: false, position: 2, content: .image, scope: .images))), phrase)
        }
        XCTAssertEqual(LocalCommand.recognize("Wklej screen z półki do T3 i wyślij"), .glide(.clarifyShelfTransfer))
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3 Code: wklej screen z półki"), .glide(.draftT3("wklej screen z półki")))
        XCTAssertTrue(t3Drafts.isEmpty)
    }

    func testImageCaptionRequiresAnExplicitRequestAndStaysInTheSameDraft() async {
        var received: [NoteCommand] = []
        router = makeRouter(note: { command in received.append(command); return "" })
        for phrase in ["Wklej screen z opisem z półki do nowego wątku w T3 Code",
                       "Wklej screen z półki z opisem do T3", "Wklej screen i opis z półki do T3",
                       "Wklej drugi screen z opisem z pułki do te trzy bez wysyłania"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertEqual(received, [.draftT3(newThread: true, content: .imageWithCaption),
                                  .draftT3(newThread: false, content: .imageWithCaption),
                                  .draftT3(newThread: false, content: .imageWithCaption),
                                  .draftT3(newThread: false, position: 2, content: .imageWithCaption, scope: .images)])
        XCTAssertEqual(LocalCommand.recognize("Wklej screen z opisem z półki do T3 i wyślij"), .glide(.clarifyShelfTransfer))
        XCTAssertTrue(t3Drafts.isEmpty)
    }

    func testShelfTransfersUseTheExactImageAndCaptionWithClosedOpenAndFilteredShelf() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        let captions = ["Błękitny ekran", "Pomarańczowy ekran", "Zielony ekran"]
        var images: [Data] = []
        for (index, color) in [NSColor.blue, .orange, .green].enumerated() {
            let image = NSImage(size: .init(width: 32, height: 24), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
            let note = ClipNote(created: Date(timeIntervalSince1970: Double(30 - index)), kind: .screen,
                                source: "", caption: captions[index], hasImage: true)
            try await archive.save(note, image: jpeg)
            images.append(try XCTUnwrap(NSBitmapImageRep(data: jpeg)?.representation(using: .png, properties: [:])))
        }
        for index in 0...2 {
            if index == 1 { _ = try await shelf.perform(.select(2)) }
            if index == 2 { shelf.query = "Zielony" }
            for (phrase, expected, withCaption, newThread) in [
                ("Wklej drugi wpis z półki do T3", 1, false, false),
                ("Wklej screen z półki do nowego wątku w T3 Code", index, false, true),
                ("Wklej screen z opisem z półki do nowego wątku w T3 Code", index, true, true)
            ] {
                let env = MockT3VoiceEnvironment()
                env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
                router = makeRouter(note: { try await shelf.perform($0, t3: env) })
                XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
                await finish()
                XCTAssertEqual(lastFeedback?.isError, false, phrase)
                XCTAssertEqual(env.newDraftCalls, newThread ? 1 : 0)
                XCTAssertEqual(env.imageWrites.map(\.png), [images[expected]], phrase)
                XCTAssertEqual(env.captionWrites.map(\.caption), withCaption ? [captions[expected]] : [], phrase)
                XCTAssertTrue(env.shelfWrites.isEmpty && env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty)
                XCTAssertEqual(shelf.isWindowOpenForTesting, index != 0)
            }
        }
    }

    func testSpokenNumbersRouteTheRequestedEntryNotTheDigitInT3() async {
        var received: [NoteCommand] = []
        router = makeRouter(note: { command in received.append(command); return "" })
        for phrase in ["Wklej drugi wpis z półki do T3", "Wklej 2. wpis z półki do te trzy",
                       "Wklej wpis numer 2 z pułki do T3 Code", "Wklej mi drugi wpis z półki do T3"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertEqual(received, Array(repeating: NoteCommand.draftT3(newThread: false, position: 2), count: 4))
        XCTAssertEqual(LocalCommand.recognize("Wklej trzeci wpis z półki do nowego wątku w T3"),
                       .glide(.note(.draftT3(newThread: true, position: 3))))
        XCTAssertEqual(LocalCommand.recognize("Pokaż drugi wpis z półki"), .glide(.note(.select(2))))
        XCTAssertEqual(LocalCommand.recognize("Wybierz drugi wpis na półce"), .glide(.note(.select(2))))
        XCTAssertEqual(LocalCommand.recognize("Skopiuj drugi wpis z półki"), .glide(.note(.copyEntry(2))))
        for phrase in ["Wklej wpis numer -2 z półki do T3", "Wklej zerowy wpis z półki do T3", "Wklej 0 wpis z półki do T3",
                       "Wklej drugi wpis z półki do T3 i wyślij", "Wklej drugi i trzeci wpis z półki do T3"] {
            XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.clarifyShelfTransfer), phrase)
        }
    }

    func testSpokenShelfAddsAndSelectsTheSameNumberInAnOpenWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true) { kind in
            XCTAssertEqual(kind, .text)
            return .init()
        }
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        router = makeRouter(note: { try await shelf.perform($0) })
        for phrase in ["Dodaj do półki: Próba pierwsza.", "Dodaj na półkę: Druga. Nie wysyłaj!",
                       "Zapisz mi na półce. Trzecia.", "Pokaż mi półkę", "Wybierz drugi wpis z półki"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertTrue(shelf.isWindowOpenForTesting)
        XCTAssertEqual(shelf.notes.map(\.caption), ["Trzecia.", "Druga. Nie wysyłaj!", "Próba pierwsza."])
        XCTAssertEqual(shelf.selected?.caption, "Druga. Nie wysyłaj!")
        XCTAssertEqual(try shelf.draftPosition(nil), 2)
        XCTAssertEqual(try shelf.draftPosition(1), 1)
        XCTAssertThrowsError(try shelf.draftPosition(4))
        shelf.query = "Próba"
        XCTAssertEqual(try shelf.draftPosition(nil), 3)
        XCTAssertEqual(try shelf.draftPosition(2), 2)
        shelf.selectedID = nil
        XCTAssertThrowsError(try shelf.draftPosition(nil))
        shelf.query = "żaden wynik"
        XCTAssertThrowsError(try shelf.draftPosition(nil))
        shelf.closeWindowForTesting()
        XCTAssertEqual(try shelf.draftPosition(nil), 1)
        XCTAssertEqual(try shelf.draftPosition(2), 2)
    }

    func testShowShelfVariantsReachTheLocalWindowAfterClosingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in
            XCTFail("Opening must not capture anything")
            return .init()
        }
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Próba Półki"))
        router = makeRouter(note: { command in
            guard command == .show else { XCTFail("Only show is allowed"); return "" }
            return try await shelf.perform(command)
        })
        for phrase in ["Pokaż półkę", "Pokaż mi półkę.", "Otwórz moją półkę", "Pokaż półkę w Hyperglide",
                       "Hyper Glide, otwórz mi proszę półkę!", "Otwórz okno Półki", "Pokaż zawartość półki",
                       "Pokaż mi pułkę", "Wyświetl półkę Hyperglide", "Możesz mi pokazać półkę?",
                       "Pokaż mi co jest na półce", "Pokaz mi moja polke", "Otwórz Półkę Hyper Glajd"] {
            shelf.closeWindowForTesting()
            XCTAssertFalse(shelf.isWindowOpenForTesting)
            XCTAssertTrue(router.handle(settings.expandedCommand(phrase), agentBusy: false), phrase)
            await finish()
            XCTAssertTrue(shelf.isWindowOpenForTesting, phrase)
            XCTAssertEqual(shelf.selected?.caption, "Próba Półki", phrase)
        }
        XCTAssertTrue(events.isEmpty)
    }

    func testShelfSendSuffixWithAnotherNounIsRefusedLocally() {
        for phrase in ["Wklej drugi screen z opisem i prześlij tekst Annie",
                       "Wklej pierwszy tekst i wyślij screen",
                       "Wklej drugi wpis z opisem i prześlij tekst dalej",
                       "Wklej drugi screen i opublikuj tekst"] {
            var held: String?
            XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.clarifyShelfTransfer), phrase)
            XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }), phrase)
            XCTAssertEqual(held, phrase)
            XCTAssertNil(router.currentTask)
        }
        XCTAssertTrue(events.isEmpty && t3Drafts.isEmpty && prompts.isEmpty)
    }

    func testShelfInstructionsDoNotGuessOrPassOnCompoundActions() {
        for phrase in ["Nie otwieraj półki", "Pokaż mi półkę i wyślij zawartość", "Otwórz proszę moją półkę i skasuj pierwszy wpis",
                       "Otwórz półkę i wklej do T3, a potem wyślij", "Wklej ostatni wpis z mojej półki do innej aplikacji"] {
            var held: String?
            XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }), phrase)
            XCTAssertEqual(held, phrase)
            XCTAssertNil(router.currentTask)
        }
        XCTAssertTrue(events.isEmpty)
        for text in ["„Pokaż półkę”", "Jak zbudować półkę na książki?", "Otwórz Notatki Apple"] {
            XCTAssertNil(LocalCommand.recognize(text), text)
        }
        XCTAssertEqual(LocalCommand.recognize("Zapisz na półce: Pokaż mi półkę"), .glide(.note(.save(.text, "Pokaż mi półkę"))))
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3 Code: Otwórz moją półkę"), .glide(.draftT3("Otwórz moją półkę")))
    }

    func testShortSpokenShelfToT3TargetsOnlyAnExistingPrompt() async {
        let variants = ["Wklej z półki do T3", "Wklej z półki do te trzy.", "Wklej z pułki do te 3",
                        "Wklej z polki do T trzy", "Wklej z półki do t 3", "Wklej z półki do te3",
                        "Wklej z półki do te trzy kod", "Półka do T3", "Półka do te trzy"]
        for phrase in variants {
            XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.note(.draftT3(newThread: false))), phrase)
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertEqual(events, Array(repeating: "note", count: variants.count))
        XCTAssertTrue(t3Drafts.isEmpty)
        for ambiguous in ["Wklej spółki do te trzy", "Wklej z półki do te trzy pola", "Wklej z półki do T3 i wyślij"] {
            XCTAssertEqual(LocalCommand.recognize(ambiguous), .glide(.clarifyShelfTransfer))
        }
        XCTAssertNil(LocalCommand.recognize("Pokaż te trzy pliki"))
        XCTAssertEqual(LocalCommand.recognize("Zapisz na półce: te trzy"), .glide(.note(.save(.text, "te trzy"))))
    }

    func testShelfTransferWithSpokenVariantsStaysLocal() {
        for phrase in ["Wklej z półki do nowego wątku w T3", "Wklej z pułki do nowego wątku w te trzy",
                       "Proszę, wklej mi ostatni wpis z półki do nowego wątku w T3 Code.",
                       "Weź ostatni wpis z Półki Hyperglide i wklej go w nowy wątek w T3 bez wysyłania",
                       "Otwórz nowy wątek w T3 i wklej tam tekst z półki", "Wklej ostatni wpis z półki do T3 w nowym wątku, nic nie wysyłaj"] {
            let position = phrase.localizedCaseInsensitiveContains("ostatni") ? 1 : nil
            let kind: NoteCommand.Content = phrase.contains("tekst") ? .text : .entry
            XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.note(.draftT3(newThread: true, position: position, content: kind))), phrase)
        }
    }

    func testCompoundShelfTransferStaysLocalWithoutOpeningTheShelfOrSubmitting() async {
        let phrase = "Skopiuj ostatni wpis z półki i wklej go do nowego wątku w T3 bez wysyłania"
        for input in [phrase, "Wklej z półki do nowego wątku w T3",
                      "Otwórz nowy wątek w T3 Code i wklej tam ostatni wpis z mojej półki", "Weź ostatnią notatkę z półki i wklej ją do nowego wątku w T3 Code, ale nie wysyłaj.",
                      "Wklej ostatni wpis z polki do nowego watku w te trzy kod"] {
            let position = input.localizedCaseInsensitiveContains("ostatni") ? 1 : nil
            XCTAssertEqual(LocalCommand.recognize(input), .glide(.note(.draftT3(newThread: true, position: position))), input)
        }
        for input in ["Wklej z półki do T3", "Wklej w T3 Code ostatni wpis z półki"] {
            let position = input.localizedCaseInsensitiveContains("ostatni") ? 1 : nil
            XCTAssertEqual(LocalCommand.recognize(input), .glide(.note(.draftT3(newThread: false, position: position))), input)
        }
        XCTAssertTrue(router.handle(phrase, agentBusy: true))
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(router.handle(phrase, agentBusy: false))
        await finish()
        XCTAssertEqual(events, ["note"])
        XCTAssertTrue(t3Drafts.isEmpty)
    }

    func testShelfTransferRejectsConflictingSourcesAndKeepsDictationLiteral() {
        for input in ["Skopiuj ostatni wpis z półki i wyślij go", "Weź ostatni wpis z półki i wklej do Safari",
                      "Nie wklejaj z półki do T3", "Wklej z półki do T3 i wyślij", "Skopiuj ostatni wpis z półki lub z bloga"] {
            var draft: String?
            XCTAssertTrue(router.handle(input, agentBusy: false, preserveDraft: { draft = $0 }), input)
            XCTAssertEqual(draft, input)
            XCTAssertTrue(lastFeedback?.isError == true)
            XCTAssertNil(router.currentTask)
        }
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(LocalCommand.recognize("Zapisz na półce: Wklej z półki do T3"), .glide(.note(.save(.text, "Wklej z półki do T3"))))
        XCTAssertEqual(LocalCommand.recognize("Wpisz w T3: Wklej z półki do T3"), .glide(.draftT3("Wklej z półki do T3")))
        XCTAssertEqual(LocalCommand.recognize("Skopiuj ostatni wpis z półki"), .glide(.note(.copyLatest)))
    }

    func testStopBeforeShelfDraftCancelsPendingRead() async {
        XCTAssertTrue(router.handle("Wklej z półki do nowego wątku w T3", agentBusy: false))
        XCTAssertTrue(router.isBusy)
        let pending = router.currentTask
        router.cancel()
        await pending?.value
        XCTAssertFalse(router.isBusy)
        XCTAssertTrue(events.isEmpty)
    }

    func testNotesAreLocalEvenWhenCaptureFailsAndCannotTakeFocusFromAgent() async {
        XCTAssertTrue(router.handle("Zapisz na półce: nie pomiń testów", agentBusy: true))
        await finish()
        XCTAssertEqual(lastFeedback?.text, "zapisano")
        XCTAssertTrue(router.handle("Zapisz zaznaczenie", agentBusy: false))
        await finish()
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: true))
        XCTAssertEqual(events, ["note", "note"])
        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: false))
        await finish()
        XCTAssertEqual(events, ["note", "note", "note"])
    }

    func testRefusedOrFailedLocalTransferKeepsDraft() async {
        var kept: [String] = []
        let save = "Zapisz na półce: opis do zachowania"
        let draft = "Wpisz w T3 Code: instrukcja"
        let capture = "Zapisz zaznaczenie na półce"
        router = makeRouter(note: { _ in throw NoteError.unreadable })
        XCTAssertTrue(router.handle(save, agentBusy: false, preserveDraft: { kept.append($0) }))
        await finish()
        router = makeRouter()
        XCTAssertTrue(router.handle(draft, agentBusy: true, preserveDraft: { kept.append($0) }))
        XCTAssertTrue(router.handle(capture, agentBusy: false, preserveDraft: { kept.append($0) }))
        XCTAssertTrue(router.handle(save, agentBusy: false, preserveDraft: { kept.append($0) }))
        await finish()
        XCTAssertEqual(kept, [save, draft, save, capture])
        XCTAssertEqual(events, ["note"])
    }

    func testAmbiguousNotesStayLocalWithTheDraftAndNoWrite() {
        for text in ["Zapisz notatkę: nie wysyłaj tego", "Dodaj notatkę. Spotkanie", "Notatka — Zapłać",
                     "Pokaż notatki", "Otwórz notatki", "Skopiuj ostatnią notatkę", "Zapisz w notatkach: lista",
                     "Zapisz na półce.", "Nie zapisuj na półce", "Zapisz notatkę: otwórz Notatki Apple"] {
            var draft: String?
            XCTAssertTrue(router.handle(text, agentBusy: false, preserveDraft: { draft = $0 }), text)
            XCTAssertEqual(draft, text)
            XCTAssertEqual(lastFeedback?.text, L10n.tr("notes.clarify"))
            XCTAssertEqual(lastFeedback?.isError, true)
            XCTAssertNil(router.currentTask)
        }
        XCTAssertTrue(events.isEmpty)
        for text in ["Otwórz Notatki Apple", "Zapisz w Notatkach Apple: test", "Dodaj do Notatek Apple: test"] {
            XCTAssertFalse(router.handle(text, agentBusy: false), text)
        }
        XCTAssertTrue(events.isEmpty)
    }

    func testSavedShelfAliasesUseExplicitCommandsAndKeepLiteralText() {
        settings.saveAlias(CommandAlias(phrase: "Pokaż inspiracje", targetID: "show"))
        settings.saveAlias(CommandAlias(phrase: "Mój tekst", targetID: "note"))
        XCTAssertEqual(LocalCommand.recognize(settings.expandedCommand("Pokaż inspiracje")), .glide(.note(.show)))
        XCTAssertEqual(LocalCommand.recognize(settings.expandedCommand("Mój tekst. Otwórz Notatki Apple")),
                       .glide(.note(.save(.text, "Otwórz Notatki Apple"))))
        XCTAssertEqual(settings.commandPreview(for: "Pokaż notatki"), L10n.tr("notes.clarify"))
        XCTAssertTrue(events.isEmpty)
    }

    func testShelfAliasCanSwitchCaptionAndDestinationWithoutRunningTheCommand() {
        var alias = CommandAlias(phrase: "Materiał do kodu", targetID: "shelfT3ImageWithCaption")
        settings.saveAlias(alias)
        XCTAssertEqual(settings.commandPreview(for: "Materiał do kodu"), "Wklej screen z opisem z półki do nowego wątku w T3 Code")
        alias.phrase = "Tylko obrazek"
        alias.targetID = "shelfT3ImageHere"
        settings.saveAlias(alias)
        let reopened = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reopened.commandAliases, [alias])
        XCTAssertEqual(reopened.expandedCommand("Materiał do kodu"), "Materiał do kodu")
        XCTAssertEqual(reopened.expandedCommand("Tylko obrazek"), "Wklej screen z półki do T3")
        reopened.commandAliases.removeAll { $0.id == alias.id }
        XCTAssertEqual(AppSettings(defaults: defaults).expandedCommand("Tylko obrazek"), "Tylko obrazek")
        XCTAssertTrue(events.isEmpty)
    }

    func testPayloadAliasesCannotRedirectAppleNotesOrClipboardCommandsToT3() {
        for phrase in ["Zapisz", "Wklej", "Otwórz", "Wpisz w T3 Code"] {
            let alias = CommandAlias(phrase: phrase, targetID: "draftT3")
            XCTAssertNotNil(alias.problem(among: []), phrase)
            settings.saveAlias(alias)
        }
        let text = "Zapisz w Notatkach Apple: prywatny tekst"
        XCTAssertEqual(settings.expandedCommand(text), text)
        XCTAssertTrue(settings.commandAliases.isEmpty)
        XCTAssertEqual(AppLauncher.aliases["notatki apple"], "Notes")
    }

    func testHelpReturnsShortCheatSheet() {
        for phrase in ["Pokaż komendy", "pomoc głosowa.", "pomoc glosowa"] {
            feedbacks = []
            XCTAssertTrue(router.handle(phrase, agentBusy: true), phrase)
            XCTAssertEqual(lastFeedback?.isError, false)
            XCTAssertTrue(lastFeedback?.text.hasPrefix("Komendy głosowe:") == true, phrase)
        }
        XCTAssertTrue(LocalCommandRouter.Messages.help.contains("ustaw effort na wysoki"))
        XCTAssertTrue(LocalCommandRouter.Messages.help.contains("rozpocznij / wstrzymaj / wznów / zakończ nagrywanie"))
        XCTAssertTrue(LocalCommandRouter.Messages.help.contains("nowy wątek"))
        XCTAssertTrue(LocalCommandRouter.Messages.help.contains("zapisz na półce"))
        XCTAssertTrue(LocalCommandRouter.Messages.help.contains("pokaż półkę"))
        XCTAssertLessThan(LocalCommandRouter.Messages.help.count, 400)
        XCTAssertTrue(events.isEmpty)
    }

    func testNewConversationVoicePhrasesAndBusyRefusal() {
        for phrase in ["nowy wątek", "nowa rozmowa", "wyczyść historię", "zacznij od nowa"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            XCTAssertEqual(events.popLast(), "newConversation", phrase)
        }
        XCTAssertTrue(feedbacks.isEmpty, "newConversation handler shows the bar's own brief notice")

        for control in [
            "wyczyść historię przeglądarki",
            "zacznij od nowa ten dokument",
            "otwórz nowy wątek na Slacku",
            "nowa rozmowa z klientem",
            "nie zaczynaj od nowa",
            "nie czyść historii",
        ] {
            XCTAssertFalse(router.handle(control, agentBusy: false), control)
        }
        XCTAssertTrue(events.isEmpty)

        XCTAssertTrue(router.handle("nowy wątek", agentBusy: true))
        XCTAssertTrue(events.isEmpty, "must not interrupt running agent")
        XCTAssertEqual(lastFeedback?.isError, true)
    }

    func testHideBarAndClearDrawingsRunLocally() {
        XCTAssertTrue(router.handle("Ukryj pasek", agentBusy: false))
        XCTAssertTrue(router.handle("wyczyść adnotacje", agentBusy: true))
        XCTAssertEqual(events, ["hideBar", "clearDrawings"])
        XCTAssertEqual(feedbacks.map(\.text), ["Pasek schowany.", "Adnotacje wyczyszczone."])
        XCTAssertFalse(router.isBusy)
    }

    // MARK: Model and effort

    func testModelChangeToAstraKeepsClipConsentOffAndPointsToSettings() async {
        settings.astraClipConsent = false
        XCTAssertTrue(router.handle("Zmień model na Astrę", agentBusy: false))
        await finish()
        XCTAssertEqual(settings.model, AppSettings.astraClipModelID)
        XCTAssertFalse(settings.astraClipConsent, "the router must never grant clip consent")
        XCTAssertEqual(lastFeedback?.isError, false)
        XCTAssertEqual(lastFeedback?.text,
                       "Model: \(ModelChoice.displayName(for: AppSettings.astraClipModelID)). Klipy Astry są wyłączone — włączysz je w Ustawienia → Klipy Astry.")
    }

    func testModelChangeToAstraWithConsentHasNoHint() async {
        settings.astraClipConsent = true
        XCTAssertTrue(router.handle("przełącz na astra", agentBusy: false))
        await finish()
        XCTAssertEqual(settings.model, AppSettings.astraClipModelID)
        XCTAssertTrue(settings.astraClipConsent)
        XCTAssertFalse(lastFeedback?.text.contains("Astra Clips") ?? true)
    }

    func testModelChangeToClaudeAndSameModel() async {
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await finish()
        XCTAssertEqual(settings.model, "opus")
        XCTAssertEqual(lastFeedback?.text, "Model: \(ModelChoice.displayName(for: "opus")).")
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await finish()
        XCTAssertEqual(readiness.calls, ["opus", "opus"], "the same rule also for the model in use")
        XCTAssertEqual(lastFeedback?.text, "Model \(ModelChoice.displayName(for: "opus")) już jest wybrany.")
        XCTAssertEqual(lastFeedback?.isError, false)
    }

    func testModelAndEffortRefusedWhileAgentWorks() {
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: true))
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: true))
        XCTAssertEqual(settings.effort, "low")
        XCTAssertEqual(lastFeedback?.text, "Agent teraz pracuje — model i effort zmienisz po zakończeniu zadania.")
        XCTAssertTrue(readiness.calls.isEmpty)
        XCTAssertFalse(router.isBusy)
    }

    // MARK: One activation rule

    func testModelChoiceWaitsForItsCheckAndSaysSelectedOnlyAfterActivation() async {
        readiness.holds = true
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        XCTAssertTrue(router.isBusy)
        XCTAssertEqual(settings.checkingModelID, "opus")
        XCTAssertEqual(settings.model, "sonnet", "nothing changes before the check confirms it")
        XCTAssertTrue(feedbacks.isEmpty, "no success before the activation")
        // Meanwhile: no level for the model being left, no free text slipping to the model.
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertTrue(router.handle("otwórz Safari", agentBusy: false), "held back, not sent to the model")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.busy, LocalCommandRouter.Messages.busyFreeText])
        readiness.answer(0, nil)
        await finish()
        XCTAssertFalse(router.isBusy)
        XCTAssertNil(settings.checkingModelID)
        XCTAssertEqual(settings.model, "opus")
        XCTAssertEqual(lastFeedback?.text, "Model: \(ModelChoice.displayName(for: "opus")).")
        XCTAssertEqual(lastFeedback?.isError, false)
        XCTAssertTrue(setupTargets.isEmpty)
        // The level now changes for the chosen model.
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high")
        XCTAssertEqual(readiness.calls, ["opus"])
    }

    func testModelNotReadyIsSaidLeadsToItsServiceAndChangesNothing() async {
        readiness.holds = true
        settings.astraClipConsent = false
        XCTAssertTrue(router.handle("Zmień model na Astrę", agentBusy: false))
        await waitForCheck()
        readiness.answer(0, "Codex: brak sesji ChatGPT")
        await finish()
        XCTAssertEqual(feedbacks.map(\.text), ["Codex: brak sesji ChatGPT"], "no Astra hint, no success")
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(setupTargets, [LocalCommandRouter.setupTarget(for: AppSettings.astraClipModelID)])
        XCTAssertEqual(setupTargets, [.provider(ModelPreset.codex.id)])
        XCTAssertEqual(setupProblems, ["Codex: brak sesji ChatGPT"], "the reason travels with its service")
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(settings.isAIActivated)
        XCTAssertFalse(settings.astraClipConsent)
        XCTAssertFalse(router.isBusy)

        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        readiness.answer(1, "Claude Code: brak sesji")
        await finish()
        XCTAssertEqual(setupTargets.last, .provider(AppSettings.claudeProviderID))
        XCTAssertEqual(setupProblems.last, "Claude Code: brak sesji")
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testModelChoiceRefusedDuringTaskPauseOrClipAlsoAfterTheWait() async {
        readiness.holds = true
        activationBusy = true
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        XCTAssertEqual(lastFeedback?.text, L10n.tr("local_cmd.busy_task"))
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertTrue(readiness.calls.isEmpty, "refused before any check")
        XCTAssertFalse(router.isBusy)

        activationBusy = false
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        activationBusy = true // A clip analysis started meanwhile.
        readiness.answer(0, nil)
        await finish()
        XCTAssertEqual(lastFeedback?.text, L10n.tr("local_cmd.busy_task"))
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(setupTargets.isEmpty, "nothing to set up, only to wait")
        XCTAssertFalse(router.isBusy)
    }

    func testCancelFromTheBarEndsTheWaitAtOnceWithoutActivating() async {
        readiness.holds = true
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        settings.cancelModelSelection() // The bar's Cancel.
        XCTAssertFalse(router.isBusy, "ended at once, not left busy")
        XCTAssertNil(router.currentTask, "nothing left to await")
        XCTAssertTrue(feedbacks.isEmpty)
        readiness.answer(0, nil) // A late answer.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertTrue(feedbacks.isEmpty)
        XCTAssertTrue(setupTargets.isEmpty)
        XCTAssertFalse(router.handle("otwórz Safari", agentBusy: false), "free text goes to the agent again")
    }

    func testStopCancelsTheCheckButNotANewerBarChoice() async {
        readiness.holds = true
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        router.cancel() // Stop.
        XCTAssertFalse(router.isBusy)
        XCTAssertNil(settings.checkingModelID)
        XCTAssertNil(router.currentTask)
        readiness.answer(0, nil) // Ignores the cancel: answered late, dropped.

        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await waitForCheck()
        let barAnswers = BarAnswers()
        settings.requestModelSelection("haiku", keys: APIKeyStore(storage: InMemoryAPIKeyStorage(),
                                                                  allowsEnvironment: false, environment: { [:] })) {
            barAnswers.values.append($0)
        }
        XCTAssertFalse(router.isBusy, "the newer choice ended the router's at once")
        router.cancel() // Stop now concerns no choice of the router's.
        XCTAssertEqual(settings.checkingModelID, "haiku", "the bar's choice goes on")
        readiness.answer(1, nil) // The voice choice's late answer: dropped.
        await waitForCheck(1)
        readiness.answer(2, nil)
        for _ in 0..<200 where barAnswers.values.isEmpty { await Task.yield() }
        XCTAssertEqual(barAnswers.values, [nil])
        XCTAssertEqual(settings.model, "haiku")
        XCTAssertTrue(feedbacks.isEmpty, "the router said nothing for a choice it did not finish")
    }

    func testEffortRefusedDuringAClipAndWhileABarChecksAModel() async {
        activationBusy = true // A clip is analyzed.
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(lastFeedback?.text, L10n.tr("local_cmd.busy_task"))
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(settings.selectedEffort, "low")
        activationBusy = false

        readiness.holds = true
        let barAnswers = BarAnswers()
        settings.requestModelSelection("opus", keys: APIKeyStore(storage: InMemoryAPIKeyStorage(),
                                                                 allowsEnvironment: false, environment: { [:] })) {
            barAnswers.values.append($0)
        }
        await waitForCheck()
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(lastFeedback?.text, LocalCommandRouter.Messages.busy)
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertEqual(settings.checkingModelID, "opus", "the bar's check is not touched")
        XCTAssertFalse(router.isBusy)
        readiness.answer(0, nil)
        for _ in 0..<200 where barAnswers.values.isEmpty { await Task.yield() }
        XCTAssertEqual(barAnswers.values, [nil])
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high", "for the model the bar chose")
        XCTAssertEqual(settings.model, "opus")
    }

    func testModelOrEffortChangeIsRecognizedOnTheExpandedText() {
        settings.saveAlias(CommandAlias(phrase: "Myśl mocniej", targetID: "effort"))
        XCTAssertTrue(LocalCommand.changesModelOrEffort(settings.expandedCommand("Myśl mocniej.")))
        for phrase in ["Zmień model na Astrę", "Wróć do Sonneta.", "Ustaw effort na wysoki."] {
            XCTAssertTrue(LocalCommand.changesModelOrEffort(phrase), phrase)
        }
        for phrase in ["Pokaż komendy", "dodaj marker", "Opisz ten ekran", "nowy wątek"] {
            XCTAssertFalse(LocalCommand.changesModelOrEffort(phrase), phrase)
        }
        XCTAssertTrue(readiness.calls.isEmpty && events.isEmpty)
    }

    func testEffortSetForSelectedModel() {
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high")
        XCTAssertEqual(lastFeedback?.text, "Effort: High dla \(ModelChoice.displayName(for: "sonnet")).")
        XCTAssertEqual(lastFeedback?.isError, false)
    }

    func testAliasPersistsEditsDeletesAndRespectsBusyPolicy() {
        var shortcut = CommandAlias(phrase: "Myśl mocniej", targetID: "effort")
        settings.saveAlias(shortcut)
        XCTAssertEqual(AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"]).commandAliases, [shortcut])
        XCTAssertTrue(settings.commandPreview(for: "myśl mocniej").contains("High"))
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertTrue(router.handle(settings.expandedCommand("MYSL mocniej!"), agentBusy: true))
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertTrue(router.handle(settings.expandedCommand("Myśl mocniej."), agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high")
        shortcut.phrase = "Pracuj szybciej"
        shortcut.targetID = "effort-medium"
        settings.saveAlias(shortcut)
        XCTAssertEqual(settings.commandAliases, [shortcut])
        XCTAssertEqual(settings.expandedCommand("Myśl mocniej"), "Myśl mocniej")
        XCTAssertTrue(router.handle(settings.expandedCommand("Pracuj szybciej"), agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "medium")
        settings.commandAliases.removeAll()
        XCTAssertTrue(AppSettings(defaults: defaults).commandAliases.isEmpty)
    }

    func testAliasToRecordingStillRequiresConfirmationAndPreviewDoesNothing() async {
        settings.saveAlias(CommandAlias(phrase: "Zaczynamy ujęcie", targetID: "start"))
        XCTAssertTrue(settings.commandPreview(for: "Zaczynamy ujęcie").contains("potwierdzenia"))
        XCTAssertTrue(events.isEmpty && prompts.isEmpty)
        XCTAssertTrue(router.handle(settings.expandedCommand("zaczynamy ujecie"), agentBusy: false))
        await waitForPrompt()
        answer(false)
        await finish()
        XCTAssertFalse(events.contains(where: { $0.contains("start") }))
    }

    /// The phrase of a command that is off, given to starting a recording: it still asks first.
    func testShortcutOnAFreedPhraseKeepsTheConfirmationOfItsNewCommand() async {
        settings.disableCommand(.marker)
        XCTAssertNotNil(settings.localRefusal(for: "Dodaj marker"))
        settings.saveAlias(CommandAlias(phrase: "Dodaj marker", targetID: "start"))
        XCTAssertNil(settings.localRefusal(for: "Dodaj marker"))
        XCTAssertTrue(settings.commandPreview(for: "Dodaj marker").contains("potwierdzenia"))
        XCTAssertTrue(events.isEmpty && prompts.isEmpty)

        XCTAssertTrue(router.handle(settings.expandedCommand("Dodaj marker."), agentBusy: false))
        await waitForPrompt()
        XCTAssertEqual(prompts, [LocalCommandRouter.Messages.startConfirmation])
        router.cancel()
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm"], "stopped: neither a recording nor a marker")
    }

    /// Written as it sounds, a command asks the same question as spelled right, and a no runs nothing.
    func testCommandWrittenAsItSoundsAsksTheSameQuestion() async {
        settings.confirmEveryChange = true
        for (proper, heard) in [("Rozpocznij nagrywanie", "Rospocznij nagrywanie"), ("Otwórz T3 Code", "Otfusz T3 Code"),
                                ("Wstrzymaj nagrywanie", "Fstszymaj nagrywanie"),
                                ("Wznów nagrywanie", "Wznuf nagrywanie")] {
            prompts = []
            for text in [proper, heard] {
                XCTAssertTrue(router.handle(text, agentBusy: false), text)
                await waitForPrompt()
                answer(false)
                await finish()
            }
            XCTAssertEqual(prompts.count, 2, heard)
            XCTAssertEqual(prompts.first, prompts.last, heard)
        }
        XCTAssertTrue(events.allSatisfy { $0 == "confirm" })
        XCTAssertTrue(t3Drafts.isEmpty)
    }

    /// The phrase of a command that is off, given to T3 Code: “ask before every change” holds for the new command.
    func testShortcutOnAFreedPhraseAsksBeforeEveryChange() async {
        settings.confirmEveryChange = true
        settings.disableCommand(.hideBar)
        settings.saveAlias(CommandAlias(phrase: "Ukryj pasek", targetID: "openT3"))
        XCTAssertTrue(router.handle(settings.expandedCommand("Ukryj pasek"), agentBusy: false))
        await waitForPrompt()
        XCTAssertEqual(events, ["confirm"])
        answer(false)
        await finish()
        XCTAssertEqual(events, ["confirm"])
        XCTAssertTrue(t3Drafts.isEmpty)
    }

    /// An own shortcut to a command that is off runs it under the same rules, and the app's buttons don't use phrases.
    func testDisabledCommandStillRunsFromAnOwnShortcutAndAButton() async {
        settings.saveAlias(CommandAlias(phrase: "Myśl mocniej", targetID: "effort"))
        settings.disableCommand(.effort)
        XCTAssertNotNil(settings.localRefusal(for: "Ustaw effort na wysoki"))
        XCTAssertNil(settings.localRefusal(for: "Myśl mocniej"))
        XCTAssertTrue(router.handle(settings.expandedCommand("Myśl mocniej"), agentBusy: true))
        XCTAssertEqual(settings.selectedEffort, "low", "refused while the agent works")
        XCTAssertTrue(router.handle(settings.expandedCommand("Myśl mocniej"), agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high")

        settings.disableCommand(.show)
        XCTAssertNotNil(settings.localRefusal(for: "Pokaż półkę"))
        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: false), "as the bar's Shelf button asks")
        await finish()
        XCTAssertEqual(events, ["note"])
    }

    func testAliasesRejectConflictsAndUnrelatedSentences() {
        let valid = CommandAlias(phrase: "Daj gazu", targetID: "effort")
        settings.saveAlias(valid)
        for invalid in ["", " ... ", "Tak", "Nie rób tego", "daj gazu!", "Zmień model na Astrę", "otwórz ustawienia glide"] {
            let alias = CommandAlias(phrase: invalid, targetID: "start")
            XCTAssertNotNil(alias.problem(among: settings.commandAliases), invalid)
            settings.saveAlias(alias)
        }
        XCTAssertEqual(settings.commandAliases, [valid])
        for unrelated in ["Nie daj gazu", "powiedz daj gazu", "Daj gazu i wyślij to", "„Daj gazu”", "Zapisz notatkę. Daj gazu"] {
            XCTAssertEqual(settings.expandedCommand(unrelated), unrelated)
        }
    }

    func testAliasesPreservePayloadAndExpandAssistantInstructionsOnlyOnce() {
        settings.saveAlias(CommandAlias(phrase: "Mój pomysł", targetID: "note"))
        XCTAssertEqual(LocalCommand.recognize(settings.expandedCommand("Moj pomysl. Nie usuwać końcówki!")),
                       .glide(.note(.save(.text, "Nie usuwać końcówki!"))))
        XCTAssertNotNil(CommandAlias(phrase: "Mój pomysł na jutro").problem(among: settings.commandAliases))
        settings.saveAlias(CommandAlias(phrase: "Projekt roboczy", targetID: "draftT3"))
        XCTAssertEqual(LocalCommand.recognize(settings.expandedCommand("Projekt roboczy: Nie wysyłaj zmian.")),
                       .glide(.draftT3("Nie wysyłaj zmian.")))
        settings.saveAlias(CommandAlias(phrase: "Krótkie podsumowanie", targetID: CommandAlias.agent,
                                        instruction: "Opisz ekran w dwóch zdaniach"))
        XCTAssertEqual(settings.expandedCommand("Krotkie podsumowanie"), "Opisz ekran w dwóch zdaniach")
        XCTAssertNotNil(CommandAlias(phrase: "Ukryta akcja", targetID: CommandAlias.agent,
                                      instruction: "Rozpocznij nagrywanie").problem(among: []))
        XCTAssertTrue(events.isEmpty)
    }

    func testEffortLevelTheModelLacksIsRefusedLocally() {
        XCTAssertTrue(router.handle("ustaw effort na max", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "low")
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(lastFeedback?.text,
                       "Model \(ModelChoice.displayName(for: "sonnet")) nie ma poziomu Max. Dostępne: Low, Medium, High.")
    }

    func testEffortForModelWithoutLevels() {
        settings.activateAI(model: "minimax/MiniMax-M3")
        XCTAssertTrue(settings.effortOptions.isEmpty)
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertTrue(lastFeedback?.text.hasSuffix("nie ma ustawienia effort.") == true)
    }

    // MARK: T3 Code

    func testOpenT3() async {
        XCTAssertTrue(router.handle("otwórz T3 Code", agentBusy: false))
        XCTAssertTrue(router.isBusy)
        await finish()
        XCTAssertEqual(t3Drafts, [nil])
        XCTAssertEqual(lastFeedback?.text, "Otwarto T3 Code (Beta).")
        XCTAssertFalse(router.isBusy)
    }

    func testT3DraftIsPreparedNotSent() async {
        let environment = DraftOnlyT3Environment()
        router = makeRouter(openT3: { draft in try await T3VoiceAction.open(draft: draft, environment: environment) })
        XCTAssertTrue(router.handle("Wpisz w T3 Code: popraw testy routera, proszę", agentBusy: false))
        await finish()
        XCTAssertEqual(environment.pasted, ["popraw testy routera, proszę"])
        XCTAssertEqual(lastFeedback?.text, "Przygotowano szkic w polu promptu T3 Code (bez wysyłania).")
        XCTAssertEqual(lastFeedback?.isError, false)
    }

    func testT3RefusedWhileAgentWorks() {
        XCTAssertTrue(router.handle("otwórz T3 Code", agentBusy: true))
        XCTAssertTrue(router.handle("wpisz w T3 Code: coś", agentBusy: true))
        XCTAssertTrue(t3Drafts.isEmpty)
        XCTAssertEqual(feedbacks.map(\.isError), [true, true])
    }

    func testT3FailureStaysLocal() async {
        t3Result = .failure(T3VoiceActionError.launchFailed("brak"))
        XCTAssertTrue(router.handle("otwórz T3 Code", agentBusy: false))
        await finish()
        XCTAssertEqual(lastFeedback?.text, "Nie udało się otworzyć T3 Code (Beta): brak")
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertFalse(router.isBusy)
    }

    // MARK: Screen Studio start

    func testConfirmEveryChangeBindsEachLocalActionAndIgnoresLateYes() async {
        settings.confirmEveryChange = true
        for approved in [true, false] {
            XCTAssertTrue(router.handle("Wpisz w T3 Code: Treść próby", agentBusy: false))
            await waitForPrompt()
            XCTAssertTrue(prompts.last?.contains("T3 Code") == true)
            answer(true)
            await waitForPrompt()
            XCTAssertTrue(prompts.last?.contains("Treść próby") == true)
            XCTAssertTrue(prompts.last?.contains("T3 Code") == true)
            answer(approved)
            await finish()
        }
        XCTAssertEqual(t3Drafts, ["Treść próby"])
        XCTAssertTrue(router.handle("Dodaj marker", agentBusy: false))
        await waitForPrompt()
        router.cancel()
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm", "confirm", "t3", "confirm", "confirm", "confirm"])
        XCTAssertFalse(router.isBusy)
    }

    func testConfirmEveryChangeLeavesStatusReadOnlyAndAsksOnceForRecording() async {
        settings.confirmEveryChange = true
        XCTAssertTrue(router.handle("Status nagrywania", agentBusy: false))
        await finish()
        XCTAssertEqual(events, ["ss:status"])
        XCTAssertTrue(router.handle("Rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(false)
        await finish()
        XCTAssertEqual(prompts, [LocalCommandRouter.Messages.startConfirmation])
        XCTAssertEqual(events, ["ss:status", "confirm"])
    }

    func testShelfConsentDoesNotFollowSelectionOrOverwriteANewerCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail(); return .init() }
        defer {
            shelf.closeWindowForTesting()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        try await archive.save(ClipNote(created: .distantPast, kind: .text, source: "", caption: "Pierwotna treść"))
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Inna treść"))
        _ = try await shelf.perform(.select(2))
        let target = MockT3VoiceEnvironment()
        target.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", characterCount: 0)
        do {
            _ = try await shelf.perform(.draftT3(newThread: true), t3: target) { question in
                XCTAssertTrue(question.contains("T3 Code"))
                guard question.contains("Pierwotna treść") else { return }
                shelf.selectedID = shelf.notes.first?.id
            }
            XCTFail("Selection changed")
        } catch NoteError.unreadable {}
        XCTAssertEqual(target.openCalls, 1)
        XCTAssertTrue(target.shelfWrites.isEmpty)
        settings.confirmEveryChange = true
        router = makeRouter(shelf: shelf)
        XCTAssertTrue(router.handle("Skopiuj drugi wpis z półki", agentBusy: false))
        await waitForPrompt()
        XCTAssertTrue(prompts.last?.contains("Pierwotna treść") == true)
        board.clearContents()
        board.setString("Nowsza zawartość", forType: .string)
        answer(true)
        await finish()
        XCTAssertEqual(board.string(forType: .string), "Nowsza zawartość")
        XCTAssertTrue(lastFeedback?.isError == true)
        XCTAssertNil(shelf.copiedID)
    }

    func testStartAsksThenHidesBarAndMarksRecordingBeforeStarting() async {
        ssResults[.start] = .success("Nagrywanie Screen Studio rozpoczęte (ekran pod kursorem).")
        XCTAssertTrue(router.handle("Rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        XCTAssertEqual(prompts, [LocalCommandRouter.Messages.startConfirmation])
        XCTAssertTrue(prompts[0].contains("ekran pod kursorem"))
        XCTAssertTrue(prompts[0].contains("mikrofonem, kamerą i dźwiękiem"))
        XCTAssertEqual(events, ["confirm"], "nothing happens before the answer")
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm", "hideBar", "recording(true)", "ss:start"])
        XCTAssertEqual(lastFeedback?.text, "Nagrywanie Screen Studio rozpoczęte (ekran pod kursorem).")
        XCTAssertFalse(router.isBusy)
    }

    func testStartKeepsBarVisibleWhenCaptureConsentEnabledAndManualHideStillRuns() async {
        let mode = GlideStudioMode(defaults: defaults)
        router = makeRouter(shouldHideBarOnRecordingStart: { !mode.showCommandBarInCapture })
        ssResults[.start] = .success("Nagrywanie Screen Studio rozpoczęte (ekran pod kursorem).")

        mode.showCommandBarInCapture = true
        XCTAssertTrue(router.handle("Rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm", "recording(true)", "ss:start"])
        XCTAssertFalse(events.contains("hideBar"))

        XCTAssertTrue(router.handle("Ukryj pasek", agentBusy: false))
        XCTAssertEqual(events.last, "hideBar")
        XCTAssertEqual(lastFeedback?.text, "Pasek schowany.")

        events.removeAll()
        mode.showCommandBarInCapture = false
        XCTAssertTrue(router.handle("Rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm", "hideBar", "recording(true)", "ss:start"])
    }

    func testStartDeclinedDoesNothing() async {
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(false)
        await finish()
        XCTAssertEqual(events, ["confirm"])
        XCTAssertEqual(lastFeedback?.text, "Nie rozpoczynam nagrywania.")
        XCTAssertFalse(router.isBusy)
    }

    /// A confirmed failure takes the recording mark back; an unknown outcome (no answer, a broken connection) keeps it,
    /// with the screen protection it brings. Never retried either way.
    func testStartFailureRollsBackRecordingAndNeverRetries() async {
        let refused = ScreenStudioError.toolFailed(action: "rozpocznij nagrywanie", message: "brak uprawnień")
        ssResults[.start] = .failure(refused)
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(true)
        await finish()
        XCTAssertEqual(events, ["confirm", "hideBar", "recording(true)", "ss:start", "recording(false)"])
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(lastFeedback?.text, refused.errorDescription)

        // Unknown, or a recording that may already go on: already recording or paused, an earlier call still running.
        let unknownOutcomes: [ScreenStudioError] = [.noResponse(action: "rozpocznij nagrywanie", seconds: 45),
                                                    .interrupted(action: "rozpocznij nagrywanie"),
                                                    .invalidState("Nagrywanie już trwa."), .busy]
        for unknown in unknownOutcomes {
            events.removeAll()
            ssResults[.start] = .failure(unknown)
            XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
            await waitForPrompt()
            answer(true)
            await finish()
            XCTAssertEqual(events, ["confirm", "hideBar", "recording(true)", "ss:start"], "\(unknown): the mark stays")
            XCTAssertEqual(lastFeedback?.isError, true)
            XCTAssertEqual(lastFeedback?.text, unknown.errorDescription)
            XCTAssertFalse(router.isBusy)
        }
        XCTAssertFalse(LocalCommandRouter.isConfirmedFailure(CancellationError()), "cancelled in flight: unknown")
    }

    func testCancelWhileConfirmingStopsAndIgnoresLateYes() async {
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        router.cancel()
        XCTAssertFalse(router.isBusy)
        XCTAssertEqual(lastFeedback?.text, "Anulowane — nie rozpoczynam nagrywania.")
        answer(true) // a late "yes" must not start anything
        await finish()
        XCTAssertEqual(events, ["confirm"])
        XCTAssertEqual(feedbacks.count, 1)
    }

    func testCancelWhenIdleSaysNothing() {
        router.cancel()
        XCTAssertTrue(feedbacks.isEmpty)
    }

    func testStartRefusedWhileAgentWorksWithoutAsking() async {
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: true))
        await finish()
        XCTAssertTrue(prompts.isEmpty, "no confirmation may pop up during an agent task")
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(lastFeedback?.isError, true)
    }

    // MARK: Overlap

    func testBusyHoldsBackOtherCommandsAndFreeText() async {
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        XCTAssertTrue(router.isBusy)
        XCTAssertTrue(router.handle("dodaj marker", agentBusy: false))
        XCTAssertTrue(router.handle("tak", agentBusy: false), "free text must not slip to the agent mid-command")
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(Array(feedbacks.map(\.text)),
                       Array(repeating: LocalCommandRouter.Messages.busyConfirming, count: 3))
        XCTAssertEqual(events, ["confirm"])
        answer(false)
        await finish()
        XCTAssertFalse(router.handle("otwórz Safari", agentBusy: false), "free text goes to the agent again")
    }

    /// Stop while Screen Studio already has the command: the attempt ends at once, the marker that went out is neither
    /// repeated nor undone, and its late answer changes no state, says nothing and leaves a newer command alone.
    func testRunningCommandIsNotCancelledHalfway() async {
        heldSS = [.marker]
        XCTAssertTrue(router.handle("dodaj marker", agentBusy: false))
        await waitForSS(.marker)
        let stale = router.currentTask
        XCTAssertTrue(router.isBusy)
        router.cancel() // Stop.
        XCTAssertFalse(router.isBusy, "ended at once, not after the answer")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])
        XCTAssertTrue(router.handle("status nagrywania", agentBusy: false), "a newer command is not held back")
        await finish()
        XCTAssertEqual(lastFeedback?.text, "ok status")
        release(.marker) // The marker's late answer.
        await stale?.value
        XCTAssertEqual(events, ["ss:marker", "ss:status"], "no recording mark, no retry, no undo")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped, "ok status"])
        XCTAssertFalse(router.isBusy)
    }

    /// Stop right after the command, before its task starts: nothing goes out, no question is asked.
    func testStopBeforeTheCommandStartsRunsNothing() async {
        for phrase in ["dodaj marker", "otwórz T3 Code", "Zapisz na półce: test", "rozpocznij nagrywanie"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            router.cancel() // Stop in the same turn.
            XCTAssertFalse(router.isBusy, phrase)
            await finish()
        }
        XCTAssertTrue(events.isEmpty, "nothing went out")
        XCTAssertTrue(prompts.isEmpty, "no stale question")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped, LocalCommandRouter.Messages.stopped,
                                               LocalCommandRouter.Messages.stopped, LocalCommandRouter.Messages.cancelled])
    }

    /// Stopped while Screen Studio starts: a late start stays (no automatic stop, no status poll); a late confirmed
    /// failure takes back only this attempt's own mark; an unknown outcome keeps it; a newer mark is never overwritten.
    func testStopWhileRecordingStartsLeavesALateAnswerAndANewerMarkAlone() async {
        heldSS = [.start]
        func startAndStop() async -> Task<Void, Never>? {
            XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
            await waitForPrompt()
            answer(true)
            await waitForSS(.start)
            let task = router.currentTask
            router.cancel() // Stop.
            XCTAssertFalse(router.isBusy)
            return task
        }
        let started = ["confirm", "hideBar", "recording(true)", "ss:start"]

        var task = await startAndStop() // Late success.
        release(.start)
        await task?.value
        XCTAssertEqual(events, started)
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])

        let lateFailures: [(ScreenStudioError, [String])] = [
            (.toolFailed(action: "rozpocznij nagrywanie", message: "odmowa"), started + ["recording(false)"]),
            (.noResponse(action: "rozpocznij nagrywanie", seconds: 45), started),
            (.invalidState("Nagrywanie już trwa."), started),
            (.busy, started),
        ]
        for (error, expected) in lateFailures {
            events.removeAll()
            feedbacks.removeAll()
            ssResults[.start] = .failure(error)
            task = await startAndStop()
            release(.start)
            await task?.value
            XCTAssertEqual(events, expected, "\(error)")
            XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped], "late answers say nothing")
        }

        events.removeAll()
        feedbacks.removeAll()
        ssResults[.start] = .failure(ScreenStudioError.toolFailed(action: "rozpocznij nagrywanie", message: "odmowa"))
        task = await startAndStop()
        XCTAssertTrue(router.handle("wstrzymaj nagrywanie", agentBusy: false)) // A newer command marks recording.
        await finish()
        release(.start)
        await task?.value
        XCTAssertEqual(events, started + ["ss:pause", "recording(true)"], "the newer mark stays")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped, "ok pause"])
    }

    /// After a stopped start, a newer status answer sets the recording flag itself (`onRecordingStatus`): it owns the
    /// state, so the older start's late confirmed failure leaves it alone. No poll, stop or retry follows.
    func testANewerStatusAnswerKeepsItsStateAgainstALateStartFailure() async {
        heldSS = [.start]
        ssResults[.start] = .failure(ScreenStudioError.toolFailed(action: "rozpocznij nagrywanie", message: "odmowa"))
        XCTAssertTrue(router.handle("rozpocznij nagrywanie", agentBusy: false))
        await waitForPrompt()
        answer(true)
        await waitForSS(.start)
        let stale = router.currentTask
        router.cancel() // Stop.
        XCTAssertTrue(router.handle("status nagrywania", agentBusy: false), "the user asks by hand")
        await finish()
        release(.start) // The older start's late confirmed failure.
        await stale?.value
        XCTAssertEqual(events, ["confirm", "hideBar", "recording(true)", "ss:start", "ss:status"],
                       "the status answer's state stays, nothing else is called")
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped, "ok status"])
        XCTAssertFalse(router.isBusy)
    }

    func testHelpWindowDrawingsConversationModelAndNotesRemainAvailable() async {
        for (phrase, event) in [("Ukryj pasek", "hideBar"), ("wyczyść adnotacje", "clearDrawings"),
                                ("Włącz rozmowę", "conversation(true)"), ("Zakończ rozmowę", "conversation(false)"),
                                ("nowy wątek", "newConversation"), ("Ustawienia Glide", "settings")] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            XCTAssertEqual(events.popLast(), event, phrase)
        }
        XCTAssertTrue(router.handle("Pokaż komendy", agentBusy: true))
        XCTAssertEqual(lastFeedback?.text, LocalCommandRouter.Messages.help)
        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: false), "the user's own list")
        await finish()
        XCTAssertEqual(events, ["note"])
        XCTAssertTrue(router.handle("ustaw effort na wysoki", agentBusy: false))
        XCTAssertEqual(settings.selectedEffort, "high")
        XCTAssertTrue(router.handle("zmień model na opus", agentBusy: false))
        await finish()
        XCTAssertEqual(settings.model, "opus")
        router.cancel() // Cancel stays available; idle, it says nothing.
    }

    // MARK: Screen Studio during and after recording

    func testPauseMarkerResumeKeepRecordingAndFinishEndsIt() async {
        for phrase in ["wstrzymaj nagrywanie", "dodaj marker", "wznów nagrywanie", "zakończ nagrywanie"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            await finish()
        }
        XCTAssertEqual(events, ["ss:pause", "recording(true)", "ss:marker", "recording(true)",
                                "ss:resume", "recording(true)", "ss:finish", "recording(false)"])
        XCTAssertFalse(events.contains("hideBar"))
    }

    func testFailedFinishKeepsRecordingFlag() async {
        ssResults[.finish] = .failure(ScreenStudioError.interrupted(action: "zakończ nagrywanie"))
        XCTAssertTrue(router.handle("zakończ nagrywanie", agentBusy: false))
        await finish()
        XCTAssertEqual(events, ["ss:finish"])
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertFalse(router.isBusy)
    }

    func testDuringAgentOnlyNonWindowRecordingCommandsRun() async {
        for phrase in ["wstrzymaj nagrywanie", "status nagrywania"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: true), phrase)
            await finish()
        }
        XCTAssertTrue(router.handle("zakończ nagrywanie", agentBusy: true))
        XCTAssertTrue(router.handle("pokaż panel Screen Studio", agentBusy: true))
        XCTAssertEqual(events, ["ss:pause", "recording(true)", "ss:status"])
        XCTAssertEqual(feedbacks.suffix(2).map(\.isError), [true, true])
    }

    func testRecognizerKeepsDictationOut() {
        XCTAssertNil(LocalCommand.recognize("nie rozpoczynaj nagrywania"))
        XCTAssertNil(LocalCommand.recognize("napisz maila o tym, jak dodaj marker działa"))
        XCTAssertEqual(LocalCommand.recognize("pomoc głosowa"), .help)
        XCTAssertEqual(LocalCommand.recognize("status nagrywania"), .screenStudio(.status))
        XCTAssertEqual(LocalCommand.recognize("wpisz w T3 Code: zakończ nagrywanie"), .glide(.draftT3("zakończ nagrywanie")))
    }

    // MARK: - Preview 5: Mixed Archive, Shortened Active-T3 Commands & Approvals

    func testScreenFourToT3CodeUsesFourthImageFromArchiveWithoutSeeingShelf() async throws {
        let phrase = "wklej screen 4 do t3 code"
        let target = NoteCommand.draftT3(newThread: false, position: 4, content: .image,
                                         scope: .images, activeT3Only: true)
        XCTAssertEqual(LocalCommand.recognize(phrase), .glide(.note(target)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No screen capture"); return .init() }
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 35), kind: .text, source: "", caption: "Text 1"))
        var images: [Data] = []
        for (index, color) in [NSColor.red, .green, .blue, .orange].enumerated() {
            let image = NSImage(size: .init(width: 32, height: 24), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
            let note = ClipNote(created: Date(timeIntervalSince1970: Double(40 - 10 * index)), kind: .screen,
                                source: "", caption: "Screen \(index + 1)", hasImage: true)
            try await archive.save(note, image: jpeg)
            images.append(try XCTUnwrap(NSBitmapImageRep(data: jpeg)?.representation(using: .png, properties: [:])))
        }
        for state in ["closed", "offscreen", "filtered"] {
            if state == "offscreen" { _ = try await shelf.perform(.select(1)) }
            if state == "filtered" { shelf.filter = .texts }
            let env = MockT3VoiceEnvironment()
            env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            XCTAssertTrue(router.handle(phrase, agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(env.imageWrites.map(\.png), [images[3]], state)
            XCTAssertTrue(env.captionWrites.isEmpty && env.shelfWrites.isEmpty && env.copiedToClipboard.isEmpty, state)
            XCTAssertEqual(env.openCalls, 0, state)
            XCTAssertEqual(env.newDraftCalls, 0, state)
            XCTAssertEqual(shelf.isWindowOpenForTesting, state != "closed", state)
        }
    }

    func testMixedShelfTransfersClosedOpenFilteredAndShortenedForms() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }

        func pngPair(_ color: NSColor, width: Int, height: Int) throws -> (jpeg: Data, png: Data) {
            let image = NSImage(size: .init(width: width, height: height), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
            let png = try XCTUnwrap(NSBitmapImageRep(data: jpeg)?.representation(using: .png, properties: [:]))
            return (jpeg, png)
        }

        let imgA = try pngPair(.blue, width: 32, height: 24)
        let imgC = try pngPair(.green, width: 48, height: 28)
        let imgD = try pngPair(.red, width: 64, height: 32)
        let noteA = ClipNote(created: Date(timeIntervalSince1970: 400), kind: .screen, source: "Safari", caption: "Opis A", hasImage: true)
        let noteB = ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "Notes", caption: "Tekst B")
        let noteC = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .screen, source: "Xcode", caption: "Opis C", hasImage: true)
        let noteD = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .screen, source: "Finder", caption: "", hasImage: true)
        try await archive.save(noteD, image: imgD.jpeg)
        try await archive.save(noteC, image: imgC.jpeg)
        try await archive.save(noteB)
        try await archive.save(noteA, image: imgA.jpeg)

        func makeEnv(active: Bool = true) -> MockT3VoiceEnvironment {
            let env = MockT3VoiceEnvironment()
            env.activeT3Available = active
            env.focusedField = .init(role: "AXTextArea", placeholder: "Ask anything", isValueSettable: true, characterCount: 0)
            env.currentDocumentID = "app://t3/#/draft/A"
            env.currentDraftIDOverride = "A"
            return env
        }

        // Closed, open, and filtered shelf states must resolve identical explicit numbers.
        for state in ["closed", "open", "filtered"] {
            if state == "open" {
                _ = try await shelf.perform(.show)
                shelf.selectedID = noteD.id
            } else if state == "filtered" {
                shelf.filter = .images
                shelf.query = "Opis A"
            }

            // Shortened "Wklej drugi wpis" -> global #2 = Tekst B (no openOrActivateT3)
            let envEntry = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: envEntry) })
            XCTAssertTrue(router.handle("Wklej drugi wpis", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(envEntry.openCalls, 0, state)
            XCTAssertEqual(envEntry.shelfWrites.map(\.text), ["Tekst B"], state)

            // Shortened "Wklej drugi screen" -> image #2 = screen C (exact PNG, no caption, no open)
            let envImg = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: envImg) })
            XCTAssertTrue(router.handle("Wklej drugi screen", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(envImg.openCalls, 0, state)
            XCTAssertEqual(envImg.imageWrites.map(\.png), [imgC.png], state)
            XCTAssertTrue(envImg.captionWrites.isEmpty, state)

            // Shortened "Wklej drugi screen z opisem" -> image #2 = screen C (exact PNG + exact caption)
            let envImgCap = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: envImgCap) })
            XCTAssertTrue(router.handle("Wklej drugi screen z opisem", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(envImgCap.openCalls, 0, state)
            XCTAssertEqual(envImgCap.imageWrites.map(\.png), [imgC.png], state)
            XCTAssertEqual(envImgCap.captionWrites.map(\.caption), ["Opis C"], state)

            // Shortened "Wklej pierwszy tekst" -> text #1 = Tekst B (no open)
            let envTxt = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: envTxt) })
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(envTxt.openCalls, 0, state)
            XCTAssertEqual(envTxt.shelfWrites.map(\.text), ["Tekst B"], state)

            // Shortened "Wklej drugi wpis z opisem" -> global #2 is Tekst B (no image) -> refusal, no write
            let envBad = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: envBad) })
            XCTAssertTrue(router.handle("Wklej drugi wpis z opisem", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(envBad.openCalls, 0, state)
            XCTAssertTrue(envBad.imageWrites.isEmpty && envBad.captionWrites.isEmpty && envBad.shelfWrites.isEmpty, state)
        }

        for phrase in ["Wklej drugi wpis", "Wklej drugi screen z półki do obecnego wątku w T3",
                       "Wklej drugi screen z opisem z półki w bieżącym wątku w T3 Code"] {
            let switched = makeEnv()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: switched) })
            XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
            XCTAssertEqual(switched.activeRecipientCalls, 1, phrase)
            switched.currentDocumentID = "app://t3/#/draft/B"
            switched.currentDraftIDOverride = "B"
            await finish()
            XCTAssertTrue(switched.shelfWrites.isEmpty && switched.imageWrites.isEmpty && switched.captionWrites.isEmpty, phrase)
            XCTAssertEqual(switched.openCalls, 0)
            XCTAssertEqual(lastFeedback?.isError, true)
        }

        // Plain "wklej" never routes to shelf commands.
        XCTAssertFalse(router.handle("wklej", agentBusy: false))

        let blockedEnv = makeEnv()
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: blockedEnv) })
        for phrase in ["Wklej drugi wpis", "Wklej drugi screen", "Wklej drugi screen z opisem", "Wklej pierwszy tekst", "Wklej drugi wpis z opisem"] {
            feedbacks.removeAll()
            XCTAssertTrue(router.handle(phrase, agentBusy: true), phrase)
            XCTAssertTrue(lastFeedback?.isError == true, phrase)
            XCTAssertNil(router.currentTask, phrase)
        }
        XCTAssertEqual(blockedEnv.openCalls, 0)
        XCTAssertEqual(blockedEnv.activeRecipientCalls, 0)

        // ConfirmEveryChange (#11) shows both global and type position when they differ.
        settings.confirmEveryChange = true
        let approveEnv = makeEnv()
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: approveEnv) })
        XCTAssertTrue(router.handle("Wklej drugi screen z opisem", agentBusy: false))
        await waitForPrompt()
        XCTAssertEqual(prompts.count, 1, "activeT3Only asks once without 'open T3'")
        let question = try XCTUnwrap(prompts.first)
        XCTAssertTrue(question.contains("3 (screen nr 2)"))
        XCTAssertTrue(question.contains("Opis C"))
        answer(false)
        await finish()
        XCTAssertEqual(approveEnv.openCalls, 0)
        XCTAssertTrue(approveEnv.imageWrites.isEmpty && approveEnv.captionWrites.isEmpty)

        // Inactive T3 rejects locally without opening or asking approval.
        let inactiveEnv = makeEnv(active: false)
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: inactiveEnv) })
        prompts.removeAll()
        XCTAssertTrue(router.handle("Wklej drugi screen", agentBusy: false))
        inactiveEnv.activeT3Available = true
        await finish()
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(inactiveEnv.openCalls, 0)
        XCTAssertTrue(inactiveEnv.imageWrites.isEmpty && inactiveEnv.copiedToClipboard.isEmpty)
    }

    // MARK: - Where the user worked when they gave the command

    private func target(_ pid: pid_t) -> CommandTarget {
        CommandTarget(pid: pid, bundleID: "test.app", windowNumber: Int(pid), selection: NSRange(location: 3, length: 0))
    }

    private func finished(_ target: CommandTarget) -> CommandTargetReading { CommandTargetReading { target } }

    /// The router keeps the target of the running command through the confirmation card, whatever is read meanwhile.
    func testCommandKeepsItsTargetThroughTheConfirmation() async {
        settings.confirmEveryChange = true
        let first = finished(target(1)), later = finished(target(2))
        var next = first
        let tracker = CommandTargetTracker(barHasKeyboard: { false }, read: { next })
        var seen: [CommandTargetReading?] = []
        router = makeRouter(openT3: { [unowned self] _ in
            seen.append(self.router.target)
            return "ok"
        })
        XCTAssertTrue(router.handle("Otwórz T3 Code", agentBusy: false, target: tracker.target()))
        await waitForPrompt()
        XCTAssertEqual(router.target, first)
        next = later
        // Refused while the first one waits: it leaves the first one's target alone.
        XCTAssertTrue(router.handle("Pokaż półkę", agentBusy: false, target: tracker.target()))
        XCTAssertEqual(router.target, first)
        answer(true)
        await finish()
        XCTAssertEqual(seen, [first])
        let found = await seen.first??.value
        XCTAssertEqual(found, target(1))
        XCTAssertNil(router.target, "it ends with its command")
    }

    func testEveryAcceptedCommandHasItsOwnTargetAndNoneOutlivesIt() async {
        var seen: [CommandTargetReading?] = []
        router = makeRouter(note: { [unowned self] _ in
            seen.append(self.router.target)
            return ""
        }, bindActiveT3: { [unowned self] in
            seen.append(self.router.target)
            return { _, _ in "" }
        })
        for (index, phrase) in ["Pokaż półkę", "Skopiuj ostatni wpis z półki", "Wklej pierwszy tekst", "Wklej screen 4 do T3 Code",
                                "Wklej drugi wpis z półki do T3", "Pokaż półkę"].enumerated() {
            let given = index == 5 ? nil : finished(target(pid_t(index + 1)))
            seen = []
            XCTAssertTrue(router.handle(phrase, agentBusy: false, target: given), phrase)
            await finish()
            XCTAssertEqual(seen, [given], phrase)
            XCTAssertNil(router.target, phrase)
        }
        // A command that ends at once, a hint and a Stop leave nothing behind either.
        for phrase in ["Ukryj pasek", "Wklej pierwszy"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: false, target: finished(target(6))), phrase)
            XCTAssertNil(router.target, phrase)
        }
        let recording = finished(target(7))
        XCTAssertTrue(router.handle("Rozpocznij nagrywanie", agentBusy: false, target: recording))
        XCTAssertEqual(router.target, recording)
        router.cancel()
        XCTAssertNil(router.target)
    }

    /// The app in front doesn't answer: the command runs and ends as before, without waiting for its target.
    func testCommandDoesNotWaitForItsTarget() async {
        let gate = TargetGate()
        let slow = CommandTargetReading { await gate.wait() }
        XCTAssertTrue(router.handle("Otwórz T3 Code", agentBusy: false, target: slow))
        XCTAssertEqual(router.target, slow)
        let ended = expectation(description: "the command ended")
        Task {
            await finish()
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 20)
        gate.open() // Whatever happened, so that a command that does wait ends too.
        XCTAssertEqual(t3Drafts.count, 1)
        XCTAssertEqual(lastFeedback?.isError, false)
        XCTAssertNil(router.target)
        _ = await slow.value
        XCTAssertNil(router.target, "the late answer reaches nobody")
    }

    /// A short form that names T3 goes to the T3 in front whatever the target is. Without a name, another app, another T3
    /// thread or no known place as the target refuses. The user's input is counted from the submit.
    func testTargetDecidesOnlyWhereAPasteWithoutADestinationGoes() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        var otherThread = target(4242)
        otherThread.t3 = T3ShelfRecipient(pid: 4242, isFrontmost: true, documentID: "app://t3/#/thread/other", windowNumber: 9)
        // Never the real keyboard, clipboard or focus: here T3 is in front, not the target's app.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let field = FieldPasteEnvironment(look: { FieldLook(frontPID: 4242) }, focus: { FieldFocus(pid: 4242) },
                                          userInputs: { _ in 0 }, textState: { _ in nil },
                                          preparePaste: { _ in XCTFail("No paste elsewhere"); return nil }, pasteboard: board)
        for given in [finished(target(1)), finished(otherThread), nil] {
            for phrase in ["Wklej pierwszy tekst", "Wklej tekst 1 do T3 Code"] {
                let isPasted = phrase == "Wklej tekst 1 do T3 Code"
                let env = makeEmptyPromptT3()
                env.userInputs = 5 // The letters typed in the bar after the target was read.
                router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) },
                                    bindPaste: { shelf.bindPaste(target: $0, t3: env, field: field) })
                XCTAssertTrue(router.handle(phrase, agentBusy: false, target: given), phrase)
                await finish()
                XCTAssertEqual(lastFeedback?.isError, !isPasted, phrase)
                XCTAssertEqual(env.activeRecipientCalls, 1, phrase)
                assertT3Writes(env, texts: isPasted ? ["Nowszy tekst"] : [], phrase)
            }
        }
    }

    // MARK: - First text of the Shelf: misheard, without a source, before T3 has its focus back

    /// A synthetic archive whose newest entry is an image, followed by two texts: text 1 is “Nowszy tekst”.
    private func makeFirstTextShelf() async throws -> (shelf: NoteShelf, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let archive = NoteArchive(root: root)
        let image = NSImage(size: .init(width: 32, height: 24), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 100), kind: .text, source: "", caption: "Starszy tekst"))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 200), kind: .text, source: "", caption: "Nowszy tekst"))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .screen, source: "",
                                        caption: "Opis obrazu", hasImage: true), image: jpeg)
        let shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        return (shelf, root)
    }

    private func makeEmptyPromptT3() -> MockT3VoiceEnvironment {
        let env = MockT3VoiceEnvironment()
        env.focusedField = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything",
                                                  isValueSettable: true, characterCount: 0)
        return env
    }

    /// T3 was neither opened nor activated, got no new thread, and nothing but `texts` was written anywhere.
    private func assertT3Writes(_ env: MockT3VoiceEnvironment, texts: [String], _ label: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(env.shelfWrites.map(\.text), texts, label, file: file, line: line)
        XCTAssertTrue(env.imageWrites.isEmpty && env.captionWrites.isEmpty, label, file: file, line: line)
        XCTAssertTrue(env.pastedDrafts.isEmpty && env.copiedToClipboard.isEmpty, label, file: file, line: line)
        XCTAssertEqual(env.openCalls, 0, label, file: file, line: line)
        XCTAssertEqual(env.newDraftCalls, 0, label, file: file, line: line)
    }

    func testMisheardFirstTextPastesTheNewestTextOnceInEveryShelfState() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer {
            shelf.closeWindowForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        for state in ["closed", "open", "hidden", "filtered"] {
            if state == "open" { _ = try await shelf.perform(.show) }
            if state == "hidden" { shelf.orderOutWindowForTesting() }
            if state == "filtered" {
                _ = try await shelf.perform(.show)
                shelf.filter = .texts
            }
            let env = makeEmptyPromptT3()
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            XCTAssertTrue(router.handle("Wklei pierwszy tekst", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            assertT3Writes(env, texts: ["Nowszy tekst"], state)
            XCTAssertEqual(shelf.isWindowOpenForTesting, state != "closed", state)
        }
        XCTAssertTrue(events.isEmpty && t3Drafts.isEmpty)
    }

    func testMisheardFirstTextIsRefusedLocallyWhenT3CannotTakeIt() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "Wklei pierwszy tekst"
        for state in ["inactive", "answer field", "draft in progress"] {
            let env = makeEmptyPromptT3()
            if state == "inactive" { env.activeT3Available = false }
            if state == "answer field" { env.focusedField?.placeholder = "Type your answer" }
            if state == "draft in progress" { env.focusedField?.characterCount = 12 }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            var held: String?
            XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(held, phrase, state)
            assertT3Writes(env, texts: [], state)
        }
        XCTAssertTrue(events.isEmpty && t3Drafts.isEmpty)
    }

    func testIncompleteShelfPasteKeepsTheDraftAndSaysTheRightPhraseWithoutATask() {
        router = makeRouter(bindActiveT3: { [unowned self] in
            self.events.append("t3 read")
            return { _, _ in "" }
        })
        for (phrase, scope, position) in [
            ("Wklej drugi", nil, 2), ("Wklej trzeci teks", .texts, 3), ("Wkleję drugi screen", .images, 2),
            ("Wklej pierwszą notatkę", .all, 1),
        ] as [(String, NoteCommand.PositionScope?, Int)] {
            for agentBusy in [false, true] {
                feedbacks.removeAll()
                var held: String?
                XCTAssertTrue(router.handle(phrase, agentBusy: agentBusy, preserveDraft: { held = $0 }), phrase)
                XCTAssertEqual(held, phrase)
                XCTAssertNil(router.currentTask, phrase)
                XCTAssertEqual(lastFeedback?.isError, true, phrase)
                XCTAssertEqual(lastFeedback?.text,
                               LocalCommandRouter.Messages.shelfPasteHelp(scope: scope, position: position), phrase)
            }
        }
        XCTAssertTrue(events.isEmpty && t3Drafts.isEmpty && prompts.isEmpty)
    }

    /// The Shelf, the clipboard or literal words: the source is unknown, so nothing is read, guessed or written.
    func testTextToT3WithoutASourceIsRefusedLocallyWithoutTouchingT3() async {
        router = makeRouter(bindActiveT3: { [unowned self] in
            self.events.append("t3 read")
            return { [unowned self] _, _ in
                self.events.append("t3 write")
                return ""
            }
        })
        for phrase in ["wklej tekst do t3 code", "wklej tekst do T3", "wklej tekst do t3code",
                       "wklej wpis do T3 Code", "wklej tekst do T3 i wyślij"] {
            feedbacks.removeAll()
            var held: String?
            XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }), phrase)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, phrase)
            XCTAssertEqual(held, phrase)
        }
        XCTAssertEqual(events, [])
        XCTAssertTrue(t3Drafts.isEmpty && prompts.isEmpty)
    }

    /// Guard: the user's own shortcut gives the sourceless phrase a meaning, and it still pastes text 1.
    func testOwnShortcutForTextToT3StillPastesTheFirstText() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "wklej tekst do t3 code"
        settings.saveAlias(CommandAlias(phrase: phrase, targetID: "shelfFirstText"))
        let env = makeEmptyPromptT3()
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        XCTAssertTrue(router.handle(settings.expandedCommand(phrase), agentBusy: false))
        await finish()
        XCTAssertEqual(lastFeedback?.isError, false)
        assertT3Writes(env, texts: ["Nowszy tekst"], phrase)
    }

    /// T3 is in front, but when the command is submitted the bar still has the keyboard and T3's focused element can't be
    /// read. A moment later it is the empty message field: the short command must still paste, once.
    func testFirstTextIsPastedWhenT3FocusBecomesReadableJustAfterSubmit() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let env = makeEmptyPromptT3()
        let emptyPrompt = env.focusedField
        env.focusedField = nil
        env.currentFieldID = nil
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false))
        env.focusedField = emptyPrompt // The bar gave the keyboard back.
        env.currentFieldID = "field-1"
        await finish()
        XCTAssertEqual(lastFeedback?.isError, false)
        assertT3Writes(env, texts: ["Nowszy tekst"], "focus readable after submit")
    }

    /// Guard: a known obstacle at submit refuses at once. It is not waited out, even if the field is free a moment later.
    func testFirstTextIsRefusedAtOnceForAKnownObstacleInT3() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "Wklej pierwszy tekst"
        for state in ["draft in progress", "answer field", "attachment", "not in front"] {
            let env = makeEmptyPromptT3()
            let emptyPrompt = env.focusedField
            if state == "draft in progress" { env.focusedField?.characterCount = 12 }
            if state == "answer field" { env.focusedField?.placeholder = "Type your answer" }
            if state == "attachment" { env.initialAttachmentCount = 1 }
            if state == "not in front" { env.isFrontmost = false }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            var held: String?
            XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }), state)
            env.focusedField = emptyPrompt
            env.initialAttachmentCount = 0
            env.setAttachmentCount(0)
            env.isFrontmost = true
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(held, phrase, state)
            assertT3Writes(env, texts: [], state)
        }
    }

    /// T3 in front whose focus can't be read, until `change` runs at the look number `call`.
    private func makeUnreadableT3(untilLook call: Int = .max,
                                  _ change: @escaping (MockT3VoiceEnvironment) -> Void = { _ in }) -> MockT3VoiceEnvironment {
        let env = makeEmptyPromptT3()
        let emptyPrompt = env.focusedField
        env.focusedField = nil
        env.currentFieldID = nil
        env.onActiveRead = { [unowned env] look in
            guard look == call else { return }
            env.focusedField = emptyPrompt
            env.currentFieldID = "field-1"
            change(env)
        }
        return env
    }

    func testFirstTextIsPastedOnceWhenT3FocusBecomesReadableWithinTheWait() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        for (state, field) in [
            ("no element", nil), ("no metadata", T3FocusedFieldMetadata()),
            ("page", T3FocusedFieldMetadata(role: "AXWebArea", title: "Pytanie o branch")),
        ] as [(String, T3FocusedFieldMetadata?)] {
            let env = makeUnreadableT3(untilLook: 4)
            env.focusedField = field
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), state)
            XCTAssertEqual(env.activeRecipientCalls, 1, state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, state)
            XCTAssertEqual(env.activeRecipientCalls, 4, state)
            assertT3Writes(env, texts: ["Nowszy tekst"], state)
        }
    }

    func testFirstTextIsRefusedWhenT3FocusStaysUnreadable() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "Wklej pierwszy tekst"
        let env = makeUnreadableT3()
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        var held: String?
        XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }))
        await finish()
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(lastFeedback?.text, L10n.tr("t3.shelf.unavailable"))
        XCTAssertEqual(held, phrase)
        XCTAssertGreaterThan(env.activeRecipientCalls, 2)
        assertT3Writes(env, texts: [], "unreadable for the whole wait")
    }

    /// The first readable answer decides, and only for the T3 the command was submitted over.
    func testWaitForT3FocusEndsAtOnceOnAnObstacleOrAnotherTarget() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let changes: [(String, (MockT3VoiceEnvironment) -> Void)] = [
            ("process", { $0.pid = 5151 }),
            ("window", { $0.currentWindowNumber = 2 }),
            ("document", { $0.currentDocumentID = "app://t3/#/thread/other" }),
            ("not in front", { $0.isFrontmost = false }),
            ("draft in progress", { $0.focusedField?.characterCount = 12 }),
            ("answer field", { $0.focusedField?.placeholder = "Type your answer" }),
            ("attachment", { $0.initialAttachmentCount = 1 }),
        ]
        for (state, change) in changes {
            let env = makeUnreadableT3(untilLook: 3, change)
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(env.activeRecipientCalls, 3, state)
            assertT3Writes(env, texts: [], state)
        }
    }

    /// Any input since the submit refuses, also over the same document.
    func testUserInputDuringTheWaitForT3FocusRefuses() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        for state in ["another conversation", "same document", "still unreadable"] {
            let env: MockT3VoiceEnvironment
            if state == "still unreadable" {
                env = makeUnreadableT3()
                env.onActiveRead = { [unowned env] look in if look == 2 { env.userInputs += 1 } }
            } else {
                env = makeUnreadableT3(untilLook: 2) { env in
                    if state == "another conversation" { env.currentDocumentID = "app://t3/#/thread/other" }
                    env.userInputs += 1
                }
            }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(lastFeedback?.text, L10n.tr("t3.shelf.unavailable"), state)
            XCTAssertEqual(env.activeRecipientCalls, 2, state)
            assertT3Writes(env, texts: [], state)
        }
    }

    /// T3 may switch the conversation on its own, so a document first seen after the submit proves nothing.
    func testDocumentUnknownAtSubmitIsRefusedWithoutLookingAgain() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let phrase = "Wklej pierwszy tekst"
        let env = makeUnreadableT3(untilLook: 2) { $0.documentIsUnreadable = false }
        env.documentIsUnreadable = true
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        var held: String?
        XCTAssertTrue(router.handle(phrase, agentBusy: false, preserveDraft: { held = $0 }))
        await finish()
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(lastFeedback?.text, L10n.tr("t3.shelf.unavailable"))
        XCTAssertEqual(held, phrase)
        XCTAssertEqual(env.activeRecipientCalls, 1)
        assertT3Writes(env, texts: [], "document unknown at submit")
    }

    /// The document is known at submit although the focus is not. A look without it in between only waits on.
    func testKnownDocumentWithUnreadableFocusPastesOnceIntoTheSameDocument() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        for gap in [false, true] {
            let label = "document missing in the second look: \(gap)"
            let env = makeUnreadableT3(untilLook: 3)
            env.currentDocumentID = "app://t3/#/thread/one"
            env.userInputs = 7 // Before the submit: the Return and everything typed.
            let reveal = env.onActiveRead
            env.onActiveRead = { [unowned env] look in
                env.documentIsUnreadable = gap && look == 2
                reveal?(look)
            }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), label)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, false, label)
            XCTAssertEqual(env.activeRecipientCalls, 3, label)
            assertT3Writes(env, texts: ["Nowszy tekst"], label)
        }
    }

    /// The conversation changed without any input of the user: the empty field of another one is not the target.
    func testAnotherDocumentWithoutUserInputIsRefused() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        for focusReadable in [true, false] {
            let label = "focus readable in the other document: \(focusReadable)"
            let env = makeUnreadableT3(untilLook: focusReadable ? 3 : .max)
            env.currentDocumentID = "app://t3/#/thread/one"
            let reveal = env.onActiveRead
            env.onActiveRead = { [unowned env] look in
                if look == 3 { env.currentDocumentID = "app://t3/#/thread/other" }
                reveal?(look)
            }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), label)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, label)
            XCTAssertEqual(env.userInputs, 0, label)
            XCTAssertEqual(env.activeRecipientCalls, 3, label)
            assertT3Writes(env, texts: [], label)
        }
    }

    func testWaitForT3FocusNeedsTheWindowNumberInEveryLook() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        // Unknown at submit: not looked at again, even though the next look would find everything.
        let unknown = makeUnreadableT3(untilLook: 2) { $0.currentWindowNumber = 1 }
        unknown.currentWindowNumber = nil
        let vanished = makeUnreadableT3(untilLook: 3) { $0.currentWindowNumber = nil }
        for (state, env, looks) in [("unknown at submit", unknown, 1), ("vanished later", vanished, 3)] {
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), state)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, true, state)
            XCTAssertEqual(env.activeRecipientCalls, looks, state)
            assertT3Writes(env, texts: [], state)
        }
    }

    /// The field is known, but not yet whether it is empty or has an attachment: looked at again, never taken as empty.
    func testFirstTextWaitsForAnUnknownAttachmentCountAndAnUnknownValue() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        for (state, becomesKnown) in [("attachments", true), ("attachments", false), ("value", true), ("value", false)] {
            let label = "\(state), known later: \(becomesKnown)"
            let env = makeEmptyPromptT3()
            if state == "attachments" { env.initialAttachmentCount = nil } else { env.focusedField?.characterCount = nil }
            env.onActiveRead = { [unowned env] look in
                guard becomesKnown, look == 3 else { return }
                env.initialAttachmentCount = 0
                env.focusedField?.characterCount = 0
            }
            router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
            feedbacks.removeAll()
            XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false), label)
            await finish()
            XCTAssertEqual(lastFeedback?.isError, !becomesKnown, label)
            if becomesKnown { XCTAssertEqual(env.activeRecipientCalls, 3, label) }
            assertT3Writes(env, texts: becomesKnown ? ["Nowszy tekst"] : [], label)
        }
    }

    /// An answer field named by its label only is refused at once, not waited out.
    func testFirstTextIsRefusedAtOnceForAnAnswerFieldWithoutARole() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let env = makeEmptyPromptT3()
        let emptyPrompt = env.focusedField
        env.focusedField = T3FocusedFieldMetadata(placeholder: "Type your answer")
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false))
        env.focusedField = emptyPrompt
        await finish()
        XCTAssertEqual(lastFeedback?.isError, true)
        XCTAssertEqual(env.activeRecipientCalls, 1)
        assertT3Writes(env, texts: [], "answer field without a role")
    }

    /// Stop arrives while the command really sleeps between two looks, not before its task started.
    func testStopWhileSleepingBetweenTwoLooksWritesNothing() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        let env = makeUnreadableT3(untilLook: 3)
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false))
        // The second look and the sleep after it run without a gap on the main actor: once it is seen, the task sleeps.
        for _ in 0..<200 where env.activeRecipientCalls < 2 { await Task.yield() }
        XCTAssertEqual(env.activeRecipientCalls, 2)
        router.cancel()
        await finish()
        XCTAssertFalse(router.isBusy)
        XCTAssertEqual(env.activeRecipientCalls, 2)
        XCTAssertEqual(lastFeedback?.text, LocalCommandRouter.Messages.stopped)
        assertT3Writes(env, texts: [], "stopped while sleeping")
    }

    func testStopDuringTheWaitForT3FocusWritesNothing() async throws {
        let (shelf, root) = try await makeFirstTextShelf()
        defer { try? FileManager.default.removeItem(at: root) }
        // The field becomes readable at the very look during which Stop arrives.
        let env = makeUnreadableT3(untilLook: 3) { [unowned self] _ in self.router.cancel() }
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: env) })
        XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false))
        await finish()
        XCTAssertFalse(router.isBusy)
        XCTAssertEqual(lastFeedback?.text, LocalCommandRouter.Messages.stopped)
        XCTAssertEqual(env.activeRecipientCalls, 3)
        assertT3Writes(env, texts: [], "stopped")

        // Stop between two looks: T3 isn't looked at again.
        let paused = makeUnreadableT3(untilLook: 3)
        router = makeRouter(bindActiveT3: { shelf.bindActiveT3(t3: paused) })
        XCTAssertTrue(router.handle("Wklej pierwszy tekst", agentBusy: false))
        router.cancel()
        await finish()
        XCTAssertEqual(paused.activeRecipientCalls, 1)
        XCTAssertEqual(lastFeedback?.text, LocalCommandRouter.Messages.stopped)
        assertT3Writes(paused, texts: [], "stopped before the second look")
    }
}

/// T3 Code stand-in: confirms an empty prompt field and records what was pasted. It has no way to press
/// Enter or send, so a pasted draft can only stay a draft.
@MainActor
private final class DraftOnlyT3Environment: T3VoiceEnvironment {
    private(set) var pasted: [String] = []

    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool) { (pid: 4242, isFrontmost: true) }
    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool { true }
    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata? {
        T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything", isEnabled: true,
                               isValueSettable: true, characterCount: 0)
    }
    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool {
        pasted.append(draft)
        return true
    }
    func copyToClipboard(_ text: String) -> Bool { false }
}

/// The readiness check of the one activation rule: ready at once, or, with `holds`, waiting until the test answers.
@MainActor
private final class RouterReadiness {
    var holds = false
    private(set) var calls: [String] = []
    private var pending: [CheckedContinuation<String?, Error>?] = []

    /// Checks started and not answered.
    var waiting: Int { pending.compactMap { $0 }.count }

    func check(_ id: String) async throws -> String? {
        calls.append(id)
        guard holds else { return nil }
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }

    func answer(_ index: Int, _ value: String?) {
        guard index < pending.count, let continuation = pending[index] else { return XCTFail("no check \(index)") }
        pending[index] = nil
        continuation.resume(returning: value)
    }

    func resumeAll() {
        for index in pending.indices {
            pending[index]?.resume(returning: nil)
            pending[index] = nil
        }
    }
}

@MainActor
private final class BarAnswers {
    var values: [String?] = []
}

/// Holds a target reading until the test lets it end.
@MainActor
private final class TargetGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async -> CommandTarget? {
        if !isOpen { await withCheckedContinuation { waiting = $0 } }
        return nil
    }

    func open() {
        isOpen = true
        waiting?.resume()
        waiting = nil
    }
}
