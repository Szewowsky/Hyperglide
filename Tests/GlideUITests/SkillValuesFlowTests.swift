import AppKit
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// A made-up window with a title, its counter and tags, saved only by hand. It makes each edit it is given and notes it.
@MainActor
final class ValuesWindow: SkillWindowSource, SkillWindowHands {
    static let source = SkillPageSource(scheme: "https", host: "form.example")
    typealias Element = SkillWindowReading.Element

    let polish: Bool
    var film = "FILM_A"
    var channel = "SEKRET-KANAL"
    var title = "SEKRET-TERAZ"
    var tags = ["a", "b", "c", "d", "e"]
    var isUnsaved = false
    var status = ""
    var passed: [Element] = []
    var allowed = true
    var onActivate: () -> Void = {}
    /// After an edit was made.
    var afterEdit: (Int) -> Void = { _ in }
    var holdsEdit = false
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }
    private(set) var reads = 0
    private(set) var releases = 0
    private(set) var edits: [SkillFieldEdit] = []
    private(set) var presses = 0

    init(polish: Bool) { self.polish = polish }

    func word(_ pl: String, _ en: String) -> String { polish ? pl : en }

    func reading(_ identity: String = "window-1") -> SkillWindowReading {
        let around = word("Film i kanał", "Video and channel"), data = word("Dane", "Data"), saving = word("Zapis", "Saving")
        return SkillWindowReading(windowIdentity: identity, appName: word("Przeglądarka testowa", "Test Browser"), bundleID: "test.browser", appVersion: "1.0",
                                  source: Self.source, path: "/video/\(film)/edit", elements: [
            .init(section: around, role: "note", name: word("Identyfikator filmu", "Video ID"), value: .text(film)),
            .init(section: around, role: "note", name: word("Kanał", "Channel"), value: .text(channel)),
            .init(section: data, role: "textbox", name: word("Tytuł", "Title"), value: .text(title)),
            .init(section: data, role: "note", name: word("Licznik znaków", "Character count"), value: .text("\(title.count)/100")),
            .init(section: data, role: "tagfield", name: word("Tagi", "Tags"), value: .tags(tags)),
            .init(section: saving, role: "button", name: word("Zapisz", "Save"), isEnabled: isUnsaved),
            .init(section: saving, role: "status", name: word("Stan", "Status"), value: .text(status)),
        ], passed: passed)
    }

    var catalogue: SkillFormCatalogue {
        let section = ["Dane", "Data"], counter = ["Licznik znaków", "Character count"]
        return SkillFormCatalogue(profiles: [SkillFormProfile(
            id: "form", evidence: .localForm, place: .page(Self.source, path: ["video", "{film}", "edit"]),
            target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"], counters: counter),
            fields: [.title: .init(section: section, role: "textbox", save: .manual, staysUntilSave: true, counter: .init(name: counter, unit: .characters)),
                     .tags: .init(section: section, role: "tagfield", save: .manual, staysUntilSave: true)],
            otherFieldsSave: .manual, unsaved: [.init(section: ["Zapis", "Saving"], name: ["Zapisz", "Save"])], measured: reading())], accepting: [.localForm])
    }

    func pointToWindow() async -> SkillWindowHandle? { SkillWindowHandle(identity: "window-1") }
    func canRead(_ window: SkillWindowHandle) -> Bool { allowed }
    func read(_ window: SkillWindowHandle) async -> SkillWindowReading? {
        reads += 1
        return reading(window.identity)
    }
    func activate(_ window: SkillWindowHandle) async -> Bool {
        onActivate()
        return true
    }
    func press(_ control: SkillControl, in window: SkillWindowHandle) async -> Bool {
        presses += 1
        return false
    }
    func change(_ edit: SkillFieldEdit, in window: SkillWindowHandle) async -> Bool {
        edits.append(edit)
        if holdsEdit {
            holdsEdit = false // Only this one, so a run that wrongly goes on doesn't hang the test.
            await withCheckedContinuation { held = $0 }
        }
        let same = reading(window.identity).elements.filter {
            $0.section == edit.section && $0.role == edit.role && $0.type == edit.type && $0.name == edit.name && $0.value.isSame(as: edit.now)
        }
        guard same.count == 1, film == edit.target.film, channel == edit.target.channel else { return false }
        switch edit.change {
        case .setText(let text): title = text
        case .addTag(let tag): tags.append(tag)
        case .removeTag(_, let index): tags.remove(at: index)
        }
        isUnsaved = true
        afterEdit(edits.count)
        return true
    }
    func release() { releases += 1 }

    func letGo() {
        held?.resume()
        held = nil
    }
}

/// From the list to fields that hold the approved values, and to every way it stops before that.
@MainActor
final class SkillValuesFlowTests: XCTestCase {
    private var root: URL!
    private var store: SkillLibraryStore!
    private var window: ValuesWindow!
    private var library: SkillLibrary!
    private var sessions: [DemoSession] = []
    private var replies: [[String]] = []
    /// After its replies a model ends its work, unless a test wants it to go on thinking.
    private var staysSilent = false
    private var announced: [String] = []
    private var time: TimeInterval = 100

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-values-\(UUID().uuidString)")
        store = SkillLibraryStore(root: root, keychain: FakeSkillIntegrityKeychain(), now: { Date(timeIntervalSince1970: 1_700_000_000) })
        AppLocalization.shared.setSelection(.polish)
        _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWypełnij tytuł i tagi.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi"]))
        makeLibrary()
    }

    override func tearDown() async throws {
        library.review?.closeNow()
        library.closeWindowForTesting()
        try? FileManager.default.removeItem(at: root)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func makeLibrary(polish: Bool = true, fills: Bool = true) {
        let form = ValuesWindow(polish: polish)
        window = form
        (sessions, announced) = ([], [])
        var run = SkillRunSetup(hands: form, makeSession: { [unowned self] _, _ in
            let session = DemoSession((replies.isEmpty ? [] : replies.removeFirst()) + (staysSilent && sessions.isEmpty ? [] : Array(repeating: "done", count: 3)))
            sessions.append(session)
            return session
        }, isBusyElsewhere: { false })
        run.fillsFields = fills
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: form, catalogue: form.catalogue, recipient: { SkillRecipient(provider: "Dostawca testowy", model: "Model A") }, run: run),
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
    }

    private func reviewed(_ choice: SkillTagsChoice? = .add) async throws -> SkillReviewModel {
        await library.reload()
        library.show()
        await library.reload(select: "film-test")
        await library.openReview()
        let model = try XCTUnwrap(library.review?.model)
        model.uptime = { [unowned self] in time }
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
        model.isVoiceOverRunning = { false }
        // The question waits as long as the test does, a recheck not at all.
        model.sleep = { if $0 > .seconds(1) { try? await Task.sleep(for: .seconds(3600)) } }
        model.setData("SEKRET-PO", for: .title)
        model.setData("a, SEKRET-F\nSEKRET-G", for: .tags)
        await model.pointToWindow()
        if let choice { await model.chooseTags(choice) }
        return model
    }

    private func approve(_ model: SkillReviewModel) throws -> Task<Void, Never> {
        model.askToStart()
        time += 1
        // Whatever goes wrong, the test fails after a few seconds. It never keeps the queue of the Mac.
        Task { [weak model, weak window] in
            try? await Task.sleep(for: .seconds(15))
            model?.stopRun()
            window?.letGo()
        }
        return try XCTUnwrap(model.approveStart())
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

    private func assertPrivate(_ own: NSWindow?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(own?.sharingType, NSWindow.SharingType.none, file: file, line: line)
        for other in NSApp.windows where other !== own && other.sharingType != .none {
            XCTAssertFalse(AccessibleTexts.all(in: other).joined().contains("SEKRET"), file: file, line: line)
        }
        XCTAssertFalse(announced.contains { $0.contains("SEKRET") }, file: file, line: line)
        XCTAssertFalse(sessions.flatMap(\.sent).joined().contains("SEKRET"), "the model never gets a value", file: file, line: line)
    }

    func testFromTheListToFilledFieldsAndTheUsersTurn() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for polish in [true, false] {
            for (choice, result) in [(SkillTagsChoice.add, ["a", "b", "c", "d", "e", "SEKRET-F", "SEKRET-G"]), (.replace, ["a", "SEKRET-F", "SEKRET-G"])] {
                AppLocalization.shared.setSelection(polish ? .polish : .english)
                makeLibrary(polish: polish)
                replies = [["put title #1", "put tags #2", "done"]]
                var model = try await reviewed(nil)
                XCTAssertFalse(model.canStart, "the choice about the old tags is the user's")
                await model.chooseTags(choice)
                model = try XCTUnwrap(library.review?.model)
                XCTAssertTrue(model.canStart)
                XCTAssertEqual(model.plan?.changedByHyperglide.count, 2)
                model.askToStart()
                let own = library.review?.window
                let question = try await texts(own)
                for text in polish ? ["Wpisze tylko wartości z przeglądu w pola: Tytuł, Tagi.", "Model nie dostanie wartości pól."]
                    : ["It puts only the reviewed values into these fields: Title, Tags.", "The model doesn't get the values of the fields."] {
                    XCTAssertTrue(question.contains(text), text)
                }
                XCTAssertFalse(question.contains(polish ? "Naciśnie w tym oknie" : "In this window it presses"), "there is nothing to press")
                XCTAssertEqual(window.edits.count + sessions.count, 0)
                time += 1
                await model.approveStart()?.value

                XCTAssertEqual(model.run?.ending, .lastStep)
                XCTAssertEqual(window.title, "SEKRET-PO")
                XCTAssertEqual(window.tags, result)
                XCTAssertEqual(window.presses, 0)
                XCTAssertEqual(window.releases, 1)
                let end = try await texts(own)
                for text in polish ? ["Twoja kolej", "Pola mają zatwierdzone wartości. Sprawdź je i zapisz.", "Wpisano i sprawdzono: Tytuł", "Wpisano i sprawdzono: Tagi",
                                      "Ostatnio odczytane: SEKRET-PO", "Zapis lub publikacja", "nie nacisnął zapisu"]
                    : ["Your turn", "The fields hold the approved values. Check them and save.", "Filled in and checked: Title", "Filled in and checked: Tags",
                       "Last read: SEKRET-PO", "Save or publish", "pressed no save"] {
                    XCTAssertTrue(end.contains(text), text)
                }
                XCTAssertFalse(end.contains(polish ? "nie dokończył" : "didn't finish"))
                assertPrivate(own)
                library.review?.closeNow()
                library.closeWindowForTesting()
            }
        }
    }

    func testAnyChangeAfterTheReviewNeedsANewOne() async throws {
        let changes: [(String, (ValuesWindow, SkillReviewModel) -> Void)] = [
            ("the title in the form", { form, _ in form.title = "Inny" }), ("the tags in the form", { form, _ in form.tags.append("obcy") }),
            ("the film", { form, _ in form.film = "FILM_B" }), ("the channel", { form, _ in form.channel = "Inny" }), ("saved", { form, _ in form.status = "Zapisano" }),
            ("the approved title", { _, model in model.setData("Podmieniony", for: .title) }),
            ("the approved tags", { _, model in model.setData("podmieniony", for: .tags) }),
        ]
        for (name, change) in changes {
            makeLibrary()
            let model = try await reviewed(), form = try XCTUnwrap(window)
            XCTAssertTrue(model.canStart, name)
            form.onActivate = { change(form, model) }
            await (try approve(model)).value
            XCTAssertNil(model.run, name)
            XCTAssertEqual(form.edits, [], name)
            XCTAssertEqual(sessions.count, 0, name)
            library.review?.closeNow()
            library.closeWindowForTesting()
        }
        // Once it runs, nothing typed in the review reaches it.
        makeLibrary()
        replies = [["look"]]
        staysSilent = true
        let model = try await reviewed()
        let task = try approve(model)
        try await eventually { self.sessions.first?.sent.count == 2 }
        model.setData("Podmieniony", for: .title)
        XCTAssertEqual(model.data[.title], "SEKRET-PO")
        sessions[0].replies = ["done"]
        sessions[0].eventHandler?(.textDelta("put title #1"))
        sessions[0].eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
        await task.value
        XCTAssertEqual(window.title, "SEKRET-PO")
    }

    func testABriefSignOfSavingNamesTheFieldAndLeavesTheOther() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        replies = [["put title #1\nput tags #2\ndone"]]
        let model = try await reviewed(), form = try XCTUnwrap(window)
        form.afterEdit = { _ in form.passed = [.init(section: "Zapis", role: "status", name: "Stan", value: .text("Zapisano"))] }
        await (try approve(model)).value
        XCTAssertEqual(model.run?.ending, .windowChanged)
        XCTAssertEqual(form.edits.count, 1)
        XCTAssertEqual(form.tags.count, 5)
        let own = library.review?.window
        let end = try await texts(own)
        for text in ["Twoja kolej", "Strona mogła już sama zapisać: Tytuł.", "Niepotwierdzone: Tytuł. Sprawdź to w oknie.", "Przed zmianą: SEKRET-TERAZ",
                     "Zostało dla Ciebie", "SEKRET-G", "Hyperglide tego nie dokończył."] { XCTAssertTrue(end.contains(text), text) }
        assertPrivate(own)
        // Back in the review the doubt stays in sight.
        model.reviewAgain()
        XCTAssertEqual(model.doubtfulField, .title)
        let again = try await texts(own)
        XCTAssertTrue(again.contains("Ostatnio nie potwierdziłem: Tytuł."))
    }

    func testARevertedTitleLosesItsCheckmarkAndReturnsToTheReview() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        replies = [["put title #1"]]
        staysSilent = true
        let model = try await reviewed()
        let task = try approve(model)
        try await eventually { self.sessions.first?.sent.count == 2 }
        window.title = "SEKRET-ZMIANA"
        sessions[0].eventHandler?(.textDelta("done"))
        sessions[0].eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
        await task.value
        XCTAssertEqual(model.run?.ending, .windowChanged)
        let own = library.review?.window
        let end = try await texts(own)
        XCTAssertFalse(end.contains("Wpisano i sprawdzono: Tytuł"))
        XCTAssertTrue(end.contains("Ostatnio odczytane: SEKRET-ZMIANA"))
        XCTAssertTrue(end.contains("Niepotwierdzone: Tytuł"))
        assertPrivate(own)
        model.reviewAgain()
        XCTAssertEqual(model.doubtfulField, .title)
    }

    func testTakingOverBetweenTwoTagsWaitsAndGoesOnWithoutRepeating() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        replies = [["put tags #2"], ["put tags #2\nput title #1\ndone"]]
        let model = try await reviewed(.replace), form = try XCTUnwrap(window)
        form.afterEdit = { if $0 == 2 { form.holdsEdit = true } }
        let task = try approve(model)
        try await eventually { form.isHeld }
        XCTAssertEqual(form.tags, ["a", "d", "e"])
        model.userTookOver()
        form.letGo()
        await task.value
        XCTAssertEqual(model.run?.state, .paused)
        XCTAssertEqual(form.releases, 1)
        let own = library.review?.window
        let paused = try await texts(own)
        XCTAssertTrue(paused.contains("Niepotwierdzone: Tagi."), "nobody has looked yet")
        let reads = form.reads, edits = form.edits.count
        time += 600
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual([form.reads, form.edits.count], [reads, edits])

        await model.continueUnchanged()?.value
        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertEqual(form.tags, ["a", "SEKRET-F", "SEKRET-G"])
        XCTAssertEqual(form.title, "SEKRET-PO")
        XCTAssertEqual(form.edits.count, 7)
        XCTAssertEqual(sessions.count, 2)
        assertPrivate(own)
    }

    func testStopBetweenTwoTagsShowsWhatTheFieldHolds() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        replies = [["put tags #2\nput title #1"]]
        let model = try await reviewed(.replace), form = try XCTUnwrap(window)
        form.afterEdit = { if $0 == 2 { form.holdsEdit = true } }
        let task = try approve(model)
        try await eventually { form.isHeld }
        let own = library.review?.window
        let working = try await texts(own)
        XCTAssertTrue(working.contains("Wypełniam: Tagi"))
        model.stopRun()
        XCTAssertEqual(model.run?.ending, .stopped)
        let reads = form.reads
        form.letGo()
        await task.value
        XCTAssertEqual(form.edits.count, 3)
        XCTAssertEqual(form.reads, reads)
        XCTAssertEqual(form.title, "SEKRET-TERAZ")
        let end = try await texts(own)
        for text in ["Zatrzymano", "Ostatnio odczytane: a, d, e", "Przed zmianą: a, b, c, d, e", "Hyperglide tego nie dokończył."] { XCTAssertTrue(end.contains(text), text) }
        // The rest can be reviewed again from what stands there now.
        model.reviewAgain()
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [])
        XCTAssertFalse(model.canStart, "the old choice was about another list")
    }

    func testWithoutTheSwitchTheFieldsStayWithTheUser() async throws {
        makeLibrary(fills: false)
        let model = try await reviewed()
        XCTAssertEqual(model.plan?.changedByHyperglide, [])
        XCTAssertFalse(model.canStart, "no way around either, so there is nothing to run")
        XCTAssertFalse(SkillRunSetup(hands: window, makeSession: { _, _ in nil }, isBusyElsewhere: { false }).fillsFields)
        let plain = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true, announce: { _ in })
        XCTAssertNil(plain.review, "the app has no review at all yet")
    }

    // MARK: Pictures

    /// HG_VALUES_RENDERS=<folder> keeps them.
    func testRendersInBothLanguagesSizesAndLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_VALUES_RENDERS"].map { URL(fileURLWithPath: $0) }
        let oldAppearance = NSApp.appearance
        defer { NSApp.appearance = oldAppearance }
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            for state in ["review", "question", "filling", "turn", "saved", "partly"] {
                makeLibrary(polish: language == .polish)
                replies = [["put title #1", "put tags #2", "done"]]
                let model = try await reviewed(.replace), form = try XCTUnwrap(window)
                switch state {
                case "filling": form.holdsEdit = true
                case "saved": form.afterEdit = { _ in form.status = form.word("Zapisano", "Saved") }
                case "partly": form.afterEdit = { if $0 == 4 { form.holdsEdit = true } }
                default: break
                }
                var task: Task<Void, Never>?
                if state == "question" { model.askToStart() }
                if !["review", "question"].contains(state) {
                    task = try approve(model)
                    try await eventually { form.isHeld || model.run?.ending != nil }
                    if state == "partly" { model.stopRun() }
                }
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
                model.stopRun()
                form.letGo()
                await task?.value
                controller.closeNow()
                library.closeWindowForTesting()
            }
        }
    }
}
