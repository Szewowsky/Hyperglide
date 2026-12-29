import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// A made-up window with a form in two views. It answers looks and presses, and counts them.
@MainActor
final class DemoWindow: SkillWindowSource, SkillWindowHands {
    static let source = SkillPageSource(scheme: "https", host: "form.example")

    var polish = true
    var isMore = false
    var film = "FILM_A"
    var channel = "SEKRET-KANAL"
    var title = "SEKRET-TERAZ"
    var allowed = true
    var comesForward = true
    var onActivate: () -> Void = {}
    var holdRead = false
    var pending: CheckedContinuation<Void, Never>?
    private(set) var reads = 0
    private(set) var activations = 0
    private(set) var releases = 0
    private(set) var presses: [String] = []

    func word(_ pl: String, _ en: String) -> String { polish ? pl : en }
    var moreName: String { word("Więcej opcji", "More options") }
    var basicName: String { word("Szczegóły", "Details") }

    func reading(_ identity: String = "window-1") -> SkillWindowReading {
        let around = word("Film i kanał", "Video and channel"), views = word("Widoki", "Views")
        var elements: [SkillWindowReading.Element] = [
            .init(section: around, role: "note", name: word("Identyfikator filmu", "Video ID"), value: .text(film)),
            .init(section: around, role: "note", name: word("Kanał", "Channel"), value: .text(channel)),
            .init(section: views, role: "tab", name: basicName), .init(section: views, role: "tab", name: moreName),
            .init(section: word("Zapis", "Saving"), role: "button", name: word("Zapisz", "Save")),
        ]
        if isMore {
            elements.append(.init(section: word("Opcje", "Options"), role: "textbox", name: word("Kategoria", "Category"), value: .text("SEKRET-KATEGORIA")))
        } else {
            elements.append(.init(section: word("Dane", "Data"), role: "textbox", name: word("Tytuł", "Title"), value: .text(title)))
        }
        return SkillWindowReading(windowIdentity: identity, appName: word("Przeglądarka testowa", "Test Browser"), bundleID: "test.browser",
                                  appVersion: "1.0", source: Self.source, path: "/video/\(film)/edit", elements: elements)
    }

    var catalogue: SkillFormCatalogue {
        let wasMore = isMore
        defer { isMore = wasMore }
        func profile(_ more: Bool) -> SkillFormProfile {
            isMore = more
            let id = more ? "more" : "basic"
            return SkillFormProfile(
                id: id, evidence: .localForm, place: .page(Self.source, path: ["video", "{film}", "edit"]),
                target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"]),
                fields: more ? [:] : [.title: .init(section: ["Dane", "Data"], role: "textbox", save: .manual, staysUntilSave: true)],
                otherFieldsSave: .manual,
                navigation: [.init(from: id, to: more ? "basic" : "more", section: word("Widoki", "Views"), role: "tab", name: more ? basicName : moreName)],
                measured: reading())
        }
        return SkillFormCatalogue(profiles: [profile(false), profile(true)], accepting: [.localForm])
    }

    func pointToWindow() async -> SkillWindowHandle? { SkillWindowHandle(identity: "window-1") }
    func canRead(_ window: SkillWindowHandle) -> Bool { allowed }
    func read(_ window: SkillWindowHandle) async -> SkillWindowReading? {
        reads += 1
        if holdRead {
            holdRead = false
            await withCheckedContinuation { pending = $0 }
        }
        return reading(window.identity)
    }
    func activate(_ window: SkillWindowHandle) async -> Bool {
        activations += 1
        onActivate()
        return comesForward
    }
    func press(_ control: SkillControl, in window: SkillWindowHandle) async -> Bool {
        guard reading(window.identity).elements.contains(where: {
            $0.section == control.section && $0.role == control.role && $0.name == control.name
                && $0.type == control.type && $0.address == control.address && $0.isEnabled
        }) else { return false }
        presses.append(control.name)
        guard [basicName, moreName].contains(control.name) else { return false }
        isMore = control.name == moreName
        return true
    }
    /// Its runs only move around, so nobody may ever ask for this.
    func change(_ edit: SkillFieldEdit, in window: SkillWindowHandle) async -> Bool {
        XCTFail("a field was changed")
        return false
    }
    func release() { releases += 1 }
}

/// Answers with the replies it was given, then stays silent.
@MainActor
final class DemoSession: ClaudeSessioning {
    var eventHandler: ((ClaudeEvent) -> Void)?
    var terminationHandler: ((String?) -> Void)?
    var isRunning = false
    var sent: [String] = []
    var replies: [String]

    init(_ replies: [String]) { self.replies = replies }
    func start() throws { isRunning = true }
    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        sent.append(text)
        guard !replies.isEmpty else { return }
        eventHandler?(.textDelta(replies.removeFirst()))
        eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
    }
    func interrupt() {}
    func restart(config: ClaudeLaunchConfig?) throws { XCTFail("a run never reuses a conversation") }
    func shutdown() { isRunning = false }
}

@MainActor
final class SkillRunFlowTests: XCTestCase {
    private var root: URL!
    private var keychain: FakeSkillIntegrityKeychain!
    private var store: SkillLibraryStore!
    private var window: DemoWindow!
    private var library: SkillLibrary!
    private var sessions: [DemoSession] = []
    private var replies = ["click #1\nlook", "click #2\ndone"]
    private var recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model A")
    private var isBusy = false
    private var announced: [String] = []
    private var time: TimeInterval = 100
    private var timers: [CheckedContinuation<Void, Never>] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-run-\(UUID().uuidString)")
        keychain = FakeSkillIntegrityKeychain()
        store = SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        AppLocalization.shared.setSelection(.polish)
        makeLibrary()
    }

    override func tearDown() async throws {
        library.review?.closeNow()
        library.closeWindowForTesting()
        timers.forEach { $0.resume() }
        timers = []
        try? FileManager.default.removeItem(at: root)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func makeLibrary(polish: Bool = true) {
        let demo = DemoWindow()
        demo.polish = polish
        window = demo
        sessions = []
        announced = []
        let run = SkillRunSetup(hands: demo, makeSession: { [unowned self] _, _ in
            let session = DemoSession(replies)
            sessions.append(session)
            return session
        }, isBusyElsewhere: { [unowned self] in isBusy })
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: demo, catalogue: demo.catalogue, recipient: { [unowned self] in recipient }, run: run),
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
    }

    /// The controlled clock, and a press on the button that is happening now.
    private func prepare(_ model: SkillReviewModel) {
        model.uptime = { [unowned self] in time }
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
        model.isVoiceOverRunning = { false }
        model.sleep = { [unowned self] _ in await withCheckedContinuation { timers.append($0) } }
    }

    private func approve() async throws -> VerifiedSkillSnapshot {
        try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPokaż więcej opcji.",
                                assignments: SkillLocalAssignments(requiredData: ["tytuł"]))
    }

    /// From the list to a finished review.
    private func reviewed() async throws -> SkillReviewModel {
        // `show` reloads by itself; the list is there before it does.
        await library.reload()
        library.show()
        await library.reload(select: "film-test")
        await library.openReview()
        return try await checked()
    }

    private func checked() async throws -> SkillReviewModel {
        let model = try XCTUnwrap(library.review?.model)
        prepare(model)
        model.setData("SEKRET-PO", for: .title)
        await model.pointToWindow()
        return model
    }

    private func start(_ model: SkillReviewModel) async {
        model.askToStart()
        time += 1
        await model.approveStart()?.value
    }

    private func files() -> [String: Data] {
        var result: [String: Data] = [:]
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            result[url.path] = (try? Data(contentsOf: url)) ?? Data()
        }
        return result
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

    // MARK: The first demonstration

    func testFromTheListThroughTheReviewAndTheOKToTheUsersTurn() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        _ = try await approve()
        let before = files()
        let model = try await reviewed()
        let shown = try XCTUnwrap(library.review?.window)
        XCTAssertTrue(model.canStart)
        XCTAssertEqual(model.plan?.changedByHyperglide, [], "nothing is typed in this version, and the review says so")
        XCTAssertEqual(sessions.count, 0)
        XCTAssertEqual(window.activations, 0)
        XCTAssertEqual(shown.level, .normal)

        model.askToStart()
        let question = try await texts(shown)
        for text in ["Uruchomić ten skill?", "Naciśnie w tym oknie tylko: „Więcej opcji”, „Szczegóły”.", "Dostawca testowy, Model A", "Uruchom", "Anuluj"] {
            XCTAssertTrue(question.contains(text), text)
        }
        XCTAssertEqual(sessions.count + window.activations + window.presses.count, 0, "asking starts nothing")
        time += 1
        await model.approveStart()?.value

        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertEqual(window.presses, ["Więcej opcji", "Szczegóły"])
        XCTAssertEqual(window.activations, 1)
        XCTAssertEqual(window.releases, 1)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertFalse(sessions[0].isRunning)
        XCTAssertFalse(sessions[0].sent.joined().contains("SEKRET"))
        XCTAssertEqual(window.title, "SEKRET-TERAZ")
        let end = try await texts(shown)
        for text in ["Twoja kolej", "Naciśnięto: Więcej opcji", "Naciśnięto: Szczegóły", "Zostało dla Ciebie", "SEKRET-PO", "Zapis lub publikacja", "Zakończ"] {
            XCTAssertTrue(end.contains(text), text)
        }
        XCTAssertFalse(end.contains("Stop"))
        XCTAssertEqual(announced.last, "Twoja kolej. Moja część jest gotowa. Uzupełnij pola, sprawdź wynik i zapisz.")
        XCTAssertFalse(announced.contains { $0.contains("SEKRET") })
        XCTAssertEqual(files(), before, "a run writes nothing to the library")

        // Nobody touches it: it stays ended.
        let reads = window.reads
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(window.reads, reads)
        XCTAssertEqual(model.run?.ending, .lastStep)
        time += 1
        library.review?.requestClose()
        XCTAssertNil(library.review?.window, "a finished run closes without a question")
    }

    func testADraftIsTriedWithoutBeingSaved() async throws {
        library.show()
        library.beginNewDraft()
        library.draft?.name = "film-test"
        library.draft?.description = "Opis."
        library.draft?.instructions = "Pokaż więcej opcji."
        library.draft?.requiredDataText = "tytuł"
        XCTAssertFalse(library.tryDraft(), "only what was looked at can be tried")
        XCTAssertTrue(library.advanceDraftToReview())
        XCTAssertTrue(library.tryDraft())
        let model = try await checked()
        XCTAssertEqual(model.request.origin, .draft)
        XCTAssertEqual(model.plan?.publicSummary.text, "Przegląd skilla. Źródło: szkic. Liczba materiałów: 1.")
        await start(model)
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertTrue(sessions[0].sent[0].contains("Pokaż więcej opcji."))
        library.review?.closeNow()
        XCTAssertNotNil(library.draft, "still there to edit or save")
        XCTAssertEqual(files(), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "the library doesn't even exist")
        let items = try await store.list()
        XCTAssertEqual(items, [])

        // An edit after the review opened: neither a check nor a start works with the old text.
        XCTAssertTrue(library.tryDraft())
        let second = try await checked()
        second.askToStart()
        library.draft?.instructions = "Zapisz film."
        time += 1
        await second.approveStart()?.value
        XCTAssertNil(second.run)
        XCTAssertEqual(second.stage, .failed(.skillChanged))
        XCTAssertEqual(sessions.count, 1)
        library.review?.closeNow()
        XCTAssertEqual(files(), [:])
    }

    func testImportedTrialUsesIncomingFilesInsteadOfTheOldAttachments() async throws {
        let saved = try await approve()
        let base = try await store.editBase(name: "film-test")
        var incoming = saved.filesByPath
        incoming["references/new.md"] = Data("new".utf8)
        let source = SkillImport(name: base.name, files: incoming, emptyFolders: [], existing: base)
        library.draft = try SkillDraftState(importing: source)
        XCTAssertTrue(library.advanceDraftToReview())
        let before = files()
        XCTAssertTrue(library.tryDraft())
        let model = try XCTUnwrap(library.review?.model)
        XCTAssertEqual(model.skill.filesByPath, incoming)
        XCTAssertEqual(files(), before)
    }

    func testEditedDraftUsesReviewedAttachmentsAndRefusesAChangedBase() async throws {
        _ = try await approve()
        let folder = root.appendingPathComponent("items/film-test/references")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let guide = folder.appendingPathComponent("guide.md")
        let bytes = Data("Original".utf8)
        try bytes.write(to: guide)
        let base = try await store.editBase(name: "film-test")
        library.draft = try SkillDraftState(editing: base)
        XCTAssertTrue(library.advanceDraftToReview())
        let before = files()
        XCTAssertTrue(library.tryDraft())
        let model = try await checked()
        XCTAssertEqual(model.skill.filesByPath["references/guide.md"], bytes)
        XCTAssertEqual(model.skill.revision.files.count, 2)
        XCTAssertTrue(model.canStart)
        XCTAssertEqual(files(), before)
        try Data("Modified".utf8).write(to: guide)
        await start(model)
        XCTAssertEqual(model.stage, .failed(.skillChanged))
        XCTAssertTrue(sessions.isEmpty)
    }

    // MARK: The OK

    func testOnlyAFreshPressOnTheButtonStarts() async throws {
        _ = try await approve()
        let model = try await reviewed()
        await model.approveStart()?.value
        XCTAssertEqual(window.activations, 0, "there was no question")
        let inputs: [(String, TimeInterval, DeliberateDecisionInput?)] = [
            ("too early", 0.39, .init(kind: .click, timestamp: 0.39)), ("Return", 1, .init(kind: .key, timestamp: 1)),
            ("held Space", 1, .init(kind: .space, timestamp: 1, isRepeat: true)), ("Hyperglide itself", 1, .init(kind: .click, timestamp: 1, isSynthetic: true)),
            ("no event, as from voice", 1, nil), ("an old click", 5, .init(kind: .click, timestamp: 1)),
        ]
        for (name, wait, input) in inputs {
            model.askToStart()
            let asked = time
            time += wait
            model.currentInput = { input.map { .init(kind: $0.kind, timestamp: asked + $0.timestamp, isRepeat: $0.isRepeat, isSynthetic: $0.isSynthetic) } }
            await model.approveStart()?.value
            XCTAssertTrue(model.isAttemptRefused, name)
            XCTAssertNotNil(model.question, name)
            model.declineStart()
            XCTAssertNil(model.question)
            XCTAssertNotNil(model.plan, "declining keeps the review")
        }
        XCTAssertEqual(window.activations + sessions.count, 0)

        // No answer for a minute is a no.
        model.askToStart()
        try await eventually {
            // Also the clocks of the questions above, which must not end this one early.
            let waiting = self.timers
            self.timers = []
            waiting.forEach { $0.resume() }
            return model.question == nil
        }
        XCTAssertNil(model.question)
        XCTAssertEqual(model.startNotice, .expired)
        await model.approveStart()?.value

        isBusy = true
        model.askToStart()
        XCTAssertNil(model.question)
        XCTAssertEqual(model.startNotice, .busy)
        isBusy = false

        // An edit takes the question away with the plan.
        model.askToStart()
        model.setData("Inny", for: .title)
        XCTAssertNil(model.question)
        XCTAssertFalse(model.canStart)
        XCTAssertEqual(window.activations + sessions.count + window.presses.count, 0)

        await model.check()
        model.currentInput = { [unowned self] in .init(kind: .space, timestamp: time) }
        await start(model)
        XCTAssertEqual(model.run?.ending, .lastStep)
    }

    func testLateClickCannotBeatTheTimeoutAndStopWithdrawsTheQuestion() async throws {
        _ = try await approve()
        let model = try await reviewed()
        model.askToStart()
        time += 60
        await model.approveStart()?.value
        XCTAssertEqual(model.startNotice, .expired)
        XCTAssertNil(model.question)
        XCTAssertNil(model.run)
        model.askToStart()
        XCTAssertNotNil(model.question)
        model.stopRun()
        time += 1
        await model.approveStart()?.value
        XCTAssertNil(model.question)
        XCTAssertEqual(window.activations, 0)
        XCTAssertTrue(sessions.isEmpty)
    }

    func testActivationIsReleasedWhenTheFinalCheckFails() async throws {
        _ = try await approve()
        let model = try await reviewed()
        window.onActivate = { [unowned self] in window.allowed = false }
        await start(model)
        XCTAssertEqual(window.activations, 1)
        XCTAssertEqual(window.releases, 1)
        XCTAssertNil(model.run)
    }

    func testEscDeclinesAndStopsAndReturnNeverStarts() async throws {
        _ = try await approve()
        replies = []
        let model = try await reviewed()
        let own = try XCTUnwrap(library.review?.window)
        // Made in this process and given to this one hidden window only.
        func press(_ code: UInt16, _ text: String) async throws {
            own.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: own.windowNumber,
                                                       context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            _ = own.performKeyEquivalent(with: event)
            try await Task.sleep(for: .milliseconds(30))
        }
        model.askToStart()
        time += 1
        try await press(36, "\r")
        XCTAssertNotNil(model.question)
        XCTAssertNil(model.run)
        try await press(53, "\u{1B}")
        XCTAssertNil(model.question)
        XCTAssertNotNil(library.review?.window, "Esc only answers the question")
        XCTAssertEqual(window.activations, 0)

        model.askToStart()
        time += 1
        let task = try XCTUnwrap(model.approveStart())
        try await eventually { model.isRunning }
        try await press(36, "\r")
        XCTAssertTrue(model.isRunning)
        try await press(53, "\u{1B}")
        await task.value
        XCTAssertEqual(model.run?.ending, .stopped)
    }

    func testAnyChangeRightBeforeTheStartNeedsANewReview() async throws {
        _ = try await approve()
        let file = root.appendingPathComponent("items/film-test/SKILL.md")
        let original = try Data(contentsOf: file)
        let changes: [(String, () throws -> Void)] = [
            ("the value", { self.window.title = "Ktoś zmienił" }), ("the film", { self.window.film = "FILM_B" }),
            ("the channel", { self.window.channel = "Kanał B" }), ("the view", { self.window.isMore = true }),
            ("the AI", { self.recipient = SkillRecipient(provider: "Inny", model: "B") }), ("the permission", { self.window.allowed = false }),
            ("the window", { self.window.comesForward = false }), ("another task", { self.isBusy = true }),
            ("the skill", { try (original + Data("\nZapisz film.".utf8)).write(to: file) }),
        ]
        for (name, change) in changes {
            let old = recipient
            makeLibrary()
            let model = try await reviewed()
            XCTAssertTrue(model.canStart, name)
            window.onActivate = { try? change() }
            await start(model)
            XCTAssertNil(model.run, name)
            XCTAssertEqual(sessions.count, 0, "\(name): the AI heard nothing")
            XCTAssertEqual(window.presses, [], name)
            XCTAssertNil(model.question, "\(name): the old OK is gone")
            if ["the value", "the AI", "the film"].contains(name) { XCTAssertEqual(model.startNotice, .changed, name) }
            library.review?.closeNow()
            library.closeWindowForTesting()
            recipient = old
            isBusy = false
        }
        try original.write(to: file)
    }

    // MARK: Stop

    func testClosingStopsARunFirstAndANewRunNeedsANewReview() async throws {
        _ = try await approve()
        replies = ["click #1"]
        let model = try await reviewed()
        model.askToStart()
        time += 1
        let task = try XCTUnwrap(model.approveStart())
        try await eventually { self.sessions.first?.sent.count == 2 }
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(library.review?.window?.level, .floating)
        XCTAssertEqual(library.review?.window?.sharingType, NSWindow.SharingType.none)
        XCTAssertFalse(model.canCheck || model.canStart)
        model.setData("x", for: .title)
        XCTAssertEqual(model.data[.title], "SEKRET-PO", "nothing changes under a run")
        XCTAssertFalse(library.review!.open(model.skill, request: SkillReviewRequest(origin: .agent(name: "Klient"))))
        XCTAssertTrue(model.isRunning)

        library.review?.window?.performClose(nil)
        await task.value
        XCTAssertNotNil(library.review?.window, "the result can still be read")
        XCTAssertEqual(model.run?.ending, .stopped)
        XCTAssertFalse(sessions[0].isRunning)
        XCTAssertEqual(window.releases, 1)
        XCTAssertEqual(announced.last, "Zatrzymano. Praca przerwana. Kolejnych kroków nie będzie.")

        model.reviewAgain()
        XCTAssertNil(model.run)
        XCTAssertEqual(model.stage, .edited)
        XCTAssertEqual(library.review?.window?.level, .normal)
        model.askToStart()
        XCTAssertNil(model.question, "the old review is no longer good")
        await model.pointToWindow()
        XCTAssertFalse(model.canStart, "the form was left in the view without the title")
        window.isMore = false
        await model.check()
        replies = ["done"]
        await start(model)
        XCTAssertEqual(sessions.count, 2, "a new conversation")
        XCTAssertEqual(sessions.last?.sent.count, 1)
        XCTAssertEqual(model.run?.ending, .lastStep)
        library.review?.closeNow()
        XCTAssertTrue(model.data.isEmpty)
        XCTAssertNil(model.run)
    }

    func testStoppedFinalReadCannotStartFromALaterCheck() async throws {
        _ = try await approve()
        for stop in [true, false] {
            let model = try await reviewed()
            window.holdRead = true
            model.askToStart()
            time += 1
            let task = try XCTUnwrap(model.approveStart())
            XCTAssertNil(model.question)
            XCTAssertTrue(model.isStarting)
            try await eventually { self.window.pending != nil }
            if stop { model.stopRun() } else { model.cancelCheck() }
            XCTAssertFalse(model.canCheck)
            let reads = window.reads
            await model.check()
            await model.pointToWindow()
            XCTAssertEqual(window.reads, reads)
            window.pending?.resume()
            window.pending = nil
            await task.value
            XCTAssertNil(model.run)
            XCTAssertTrue(sessions.isEmpty && window.presses.isEmpty)
            XCTAssertEqual(window.activations, window.releases)
            await model.check()
            XCTAssertTrue(model.canStart)
            library.review?.closeNow()
            library.closeWindowForTesting()
        }
    }

    func testStopBeforeActivationCancelsTheConsumedDecision() async throws {
        _ = try await approve()
        let model = try await reviewed()
        model.askToStart()
        time += 1
        let task = try XCTUnwrap(model.approveStart())
        model.stopRun()
        await task.value
        XCTAssertNil(model.run)
        XCTAssertEqual(window.activations, 0)
    }

    func testStopBetweenTheOKAndTheRunKeepsItFromStarting() async throws {
        _ = try await approve()
        for isClose in [false, true] {
            let model = try await reviewed()
            window.onActivate = { [unowned self] in
                XCTAssertTrue(model.isWorking)
                XCTAssertEqual(library.review?.window?.level, .floating)
                if isClose { library.review?.requestClose() } else { model.stopRun() }
            }
            let reads = window.reads
            await start(model)
            XCTAssertNil(model.run)
            XCTAssertFalse(model.isWorking)
            XCTAssertEqual(model.stage, .edited)
            XCTAssertEqual(window.reads, reads)
            XCTAssertEqual(sessions.count + window.presses.count, 0)
            XCTAssertEqual(library.review?.window?.level, .normal)
            library.review?.closeNow()
            library.closeWindowForTesting()
        }
    }

    func testClosingForGoodEndsARunToo() async throws {
        _ = try await approve()
        replies = []
        let model = try await reviewed()
        model.askToStart()
        time += 1
        let task = try XCTUnwrap(model.approveStart())
        try await eventually { self.sessions.first?.sent.count == 1 }
        let run = try XCTUnwrap(model.run)
        library.review?.closeNow()
        await task.value
        XCTAssertEqual(run.ending, .stopped)
        XCTAssertFalse(sessions[0].isRunning)
        XCTAssertEqual(window.releases, 1)
    }

    // MARK: What a recorder may see

    func testNoOtherWindowEverShowsTheRun() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        _ = try await approve()
        replies = []
        let model = try await reviewed()
        let own = try XCTUnwrap(library.review?.window)
        func check(_ moment: String) {
            XCTAssertEqual(own.sharingType, .none, moment)
            XCTAssertFalse(own.title.contains("film-test"))
            for other in NSApp.windows where other.sharingType != .none {
                let visible = AccessibleTexts.all(in: other).joined(separator: "\n")
                for secret in ["SEKRET", "film-test", "FILM_A"] { XCTAssertFalse(visible.contains(secret), "\(moment): \(secret) in \(other)") }
            }
        }
        check("review")
        model.askToStart()
        check("question")
        time += 1
        let task = try XCTUnwrap(model.approveStart())
        try await eventually { model.isRunning }
        let working = try await texts(own)
        XCTAssertTrue(working.contains("Pracuję"))
        XCTAssertTrue(working.contains("Zatrzymaj zadanie"), "Stop has a name")
        check("run")
        model.stopRun()
        XCTAssertFalse(model.isWorking, "the result can close before the pending reply returns")
        await task.value
        check("end")
    }

    func testTheProductionLibraryStillOffersNoRun() async throws {
        _ = try await approve()
        let plain = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true, announce: { _ in })
        XCTAssertNil(plain.review)
        plain.beginNewDraft()
        plain.draft?.name = "inny"
        plain.draft?.description = "Opis."
        plain.draft?.instructions = "Tekst."
        XCTAssertTrue(plain.advanceDraftToReview())
        XCTAssertFalse(plain.tryDraft())
        // A review without a way to run says nothing about one.
        let setup = SkillReviewSetup(windows: window, catalogue: window.catalogue, recipient: { [unowned self] in recipient })
        let skill = try await store.readVerified(name: "film-test")
        let store = store!
        let model = SkillReviewModel(skill: skill, request: SkillReviewRequest(), setup: setup, verify: { try await store.readVerified(name: $0) }, announce: { _ in })
        await model.pointToWindow()
        XCTAssertNotNil(model.plan)
        XCTAssertFalse(model.offersRuns || model.canStart)
        model.askToStart()
        XCTAssertNil(model.question)
    }

    // MARK: Pictures

    /// HG_RUN_RENDERS=<folder> keeps them.
    func testRendersInBothLanguagesSizesAndLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_RUN_RENDERS"].map { URL(fileURLWithPath: $0) }
        let oldLook = AppearanceStore.shared.style, oldAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(oldLook)
            NSApp.appearance = oldAppearance
        }
        _ = try await approve()
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            for state in ["review", "question", "running", "turn", "refused"] {
                library.closeWindowForTesting()
                replies = ["running": ["click #1"], "refused": ["click #1\nkey cmd+s"]][state] ?? ["click #1\nlook", "click #2\ndone"]
                makeLibrary(polish: language == .polish)
                let model = try await reviewed()
                model.setData(language == .polish ? "Skill, który niczego sam nie zapisze" : "A skill that never saves for you", for: .title)
                await model.check()
                var task: Task<Void, Never>?
                if state != "review" { model.askToStart() }
                if !["review", "question"].contains(state) {
                    time += 1
                    task = model.approveStart()
                    try await eventually { state == "running" ? self.sessions.first?.sent.count == 2 : model.run?.ending != nil }
                }
                let controller = try XCTUnwrap(library.review)
                for palette in [AppearanceStyle.Palette.logo, .lime, .graphite, .custom] where palette == .logo || state == "turn" {
                    var look = AppearanceStyle(customHex: "#ffff00")
                    look.palette = palette
                    AppearanceStore.shared.set(look)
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
                            let file = "\(state)-\(language == .polish ? "pl" : "en")-\(palette.rawValue)-\(system)-\(Int(size.width))x\(Int(size.height)).png"
                            try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(file))
                        }
                    }
                }
                AppearanceStore.shared.set(oldLook)
                model.stopRun()
                await task?.value
                controller.closeNow()
            }
            // The draft's own sheet, with "Try it".
            library.beginNewDraft()
            library.draft?.name = "film-test"
            library.draft?.description = "Opis."
            library.draft?.instructions = "Tekst."
            library.advanceDraftToReview()
            let size = NSSize(width: 460, height: 420)
            let host = NSHostingView(rootView: SkillDraftSheet(library: library).frame(width: size.width, height: size.height))
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: picture)
            if let folder {
                try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    .write(to: folder.appendingPathComponent("draft-\(language == .polish ? "pl" : "en").png"))
            }
            library.discardDraft()
        }
    }
}
