import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// The local form of ticket 10 as a window with a file sheet. The page is in memory, its sheet is answered here, and no real
/// window, click, sheet or browser takes part. It says nothing about the real YouTube Studio.
@MainActor
final class LocalFormDesk: SkillWindowSource, SkillWindowHands, SkillFileHands {
    let form = SaveMomentForm()
    /// What stands around the real file in a real sheet. There is no way to pass it on.
    let neighbours = ["SEKRET-sasiad.png", "SEKRET-umowa.pdf"]
    var isInFront = true
    /// Changes a fact about the sheet, as another app or another tab would.
    var alter: (inout SkillFileSheet) -> Void = { _ in }
    var onChoose: () -> Void = {}
    var holdsChoice = false
    /// The sheet doesn't answer, as if something else had it.
    var ignoresChoice = false
    /// The same after a wait, with the sheet still open.
    var losesChoice = false
    var mayAct = true
    var isUnreadable = false
    /// Every look at the sheet, from 1.
    var onSheet: (Int) -> Void = { _ in }
    private(set) var looks = 0
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }
    private(set) var catalogue = SkillFormCatalogue(profiles: [], accepting: [.localForm])
    private(set) var presses: [String] = []
    private(set) var given: [URL] = []
    private(set) var edits: [SkillFieldEdit] = []
    private(set) var releases = 0
    private var expected = 0
    private var options = SaveMomentForm.Options()

    /// Measures the form, its second view and the form with a file, and then opens a fresh one.
    func open(_ language: String, variant: String = "existing", channel: String? = nil, prefilled: Bool = false, picture: URL) async throws {
        let options = SaveMomentForm.Options(variant: variant, language: language, channel: channel, prefilled: prefilled, views: true)
        let isPolish = language == "pl"
        let names = isPolish ? ("Widoki", "Szczegóły", "Więcej opcji") : ("Views", "Details", "More options")
        func way(_ from: String, _ to: String, _ name: String) -> SkillNavigation { .init(from: from, to: to, section: names.0, role: "tab", name: name) }
        form.holdsSheets = false
        try await form.open(options)
        let basic = profile("basic", [way("basic", "more", names.2)], withFile: "with-file", isEager: variant == "existingEager", try await reading())
        _ = try await form.press(section: names.0, role: "tab", type: "button", name: names.2)
        let more = profile("more", [way("more", "basic", names.1)], try await reading())
        try await form.open(options)
        form.file = picture
        try await form.pickThumbnail()
        let withFile = profile("with-file", [], holdsFile: true, try await reading())
        catalogue = SkillFormCatalogue(profiles: [basic, more, withFile], accepting: [.localForm])
        form.file = nil
        form.holdsSheets = true
        self.options = options
        try await reload()
    }

    /// The user loads the page again, so it has no file.
    func reload() async throws {
        try await form.open(options)
        expected = form.sheetRequests.count + 1
    }

    private func profile(_ id: String, _ ways: [SkillNavigation], withFile: String? = nil, isEager: Bool = false, holdsFile: Bool = false,
                         _ measured: SkillWindowReading) -> SkillFormProfile {
        let section = ["Szczegóły filmu", "Video details"], counter = ["Licznik znaków", "Character count"], saving = ["Zapis", "Saving"]
        return SkillFormProfile(
            id: id, evidence: .localForm, place: .page(SkillPageSource(scheme: SaveMomentForm.scheme, host: "form"), path: ["video", "{film}", "edit"]),
            target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"],
                          counters: counter, tagLists: ["Dodane tagi", "Added tags"]),
            fields: id == "more" ? [:] : [
                .title: .init(section: section, role: "textbox", type: "text", save: .manual, staysUntilSave: !isEager,
                              counter: .init(name: counter, unit: .scalars)),
                .tags: .init(section: section, role: "textbox", type: "text", save: .manual, staysUntilSave: true),
                .thumbnail: .init(section: section, role: "button", save: .manual, staysUntilSave: !isEager, withFile: withFile),
            ], otherFieldsSave: .manual, navigation: ways,
            unsaved: [.init(section: saving, name: ["Zapisz", "Save"]), .init(section: saving, name: ["Cofnij zmiany", "Undo changes"])],
            holdsFile: holdsFile, measured: measured)
    }

    /// `watched`: also what came and went since the last such reading. The hands look without it, so they hide nothing from the run.
    private func reading(watched: Bool = true) async throws -> SkillWindowReading {
        let view: ProbeView, texts: [String], passed: [ProbeElement]?
        if watched {
            let seen = try await form.observe()
            (view, texts, passed) = (seen.view, seen.texts, seen.passed)
        } else {
            (view, texts, passed) = (try await form.view(), try await form.texts(), nil)
        }
        var rest = texts[...]
        let tags = view.elements.first { $0.role == "list" }?.entries ?? []
        return SkillWindowReading(
            windowIdentity: "form", appName: "Formularz testowy", bundleID: "test.form", appVersion: "1",
            source: SkillPageSource(scheme: view.scheme, host: "form"), path: view.path,
            elements: view.elements.map {
                let value: SkillWindowReading.Value, text = $0.role == "textbox" ? rest.removeFirst() : $0.text
                if $0.role == "list" || SkillLabel.matches($0.name, SkillFieldRole.tags.labels) { value = .tags(tags) }
                else { value = $0.role != "textbox" && text.isEmpty ? .none : .text(text) }
                return .init(section: $0.section, role: $0.role, type: $0.type, name: $0.name, isEnabled: $0.enabled, value: value)
            }, passed: passed?.map { .init(section: $0.section, role: $0.role, type: $0.type, name: $0.name, isEnabled: $0.enabled, value: .text($0.text)) })
    }

    func pointToWindow() async -> SkillWindowHandle? { SkillWindowHandle(identity: "form") }
    func canRead(_ window: SkillWindowHandle) -> Bool { isInFront && form.openSheet == nil }
    func read(_ window: SkillWindowHandle) async -> SkillWindowReading? {
        XCTAssertNil(form.openSheet, "the form isn't read while its sheet is open")
        return try? await reading()
    }
    func activate(_ window: SkillWindowHandle) async -> Bool { true }
    func press(_ control: SkillControl, in window: SkillWindowHandle) async -> Bool {
        presses.append(control.name)
        return (try? await form.press(section: control.section, role: control.role, type: control.type, name: control.name)) ?? false
    }
    /// The field is found again by everything the edit says, and still holds what it held.
    func change(_ edit: SkillFieldEdit, in window: SkillWindowHandle) async -> Bool {
        edits.append(edit)
        guard let now = try? await reading(watched: false), now.path == edit.target.path else { return false }
        let found = now.elements.filter { $0.section == edit.section && $0.role == edit.role && $0.type == edit.type && $0.name == edit.name }
        guard found.count == 1, found[0].isEnabled, found[0].value == edit.now else { return false }
        do {
            switch edit.change {
            case .setText(let text): try await form.enterTitle(text)
            case .addTag(let tag): try await form.enterTag(tag)
            case .removeTag(_, let index): try await form.removeTag(at: index)
            }
            return true
        } catch { return false }
    }
    func release() { releases += 1 }

    func sheet(over window: SkillWindowHandle) async -> SkillFileSheet.Look {
        looks += 1
        onSheet(looks)
        if isUnreadable { return .unreadable }
        guard let open = form.openSheet else { return .none }
        let page = open.page
        var sheet = SkillFileSheet(id: "sheet-\(open.number)", owner: .sameProcess, parentWindow: "form",
                                   source: page.flatMap { page in page.scheme.map { SkillPageSource(scheme: $0, host: page.host ?? "") } }, path: page?.path,
                                   picksOneFile: true, followsPress: open.number == expected, isOnlyOne: true, isInFront: isInFront)
        alter(&sheet)
        return .open(sheet)
    }

    func mayGive(over window: SkillWindowHandle) -> Bool { mayAct }

    func choose(_ file: URL, in sheet: String, over window: SkillWindowHandle) async -> Bool {
        guard let open = form.openSheet, sheet == "sheet-\(open.number)" else { return false }
        given.append(file)
        if ignoresChoice { return false }
        onChoose()
        if holdsChoice { await withCheckedContinuation { held = $0 } }
        if losesChoice { return false }
        form.answerSheet(file)
        return true
    }

    func letGo() {
        held?.resume()
        held = nil
    }
}

/// The sheets over more than one window, each with its own answer.
@MainActor
private final class ManySheets: SkillFileHands {
    static let sheet = SkillFileSheet(id: "s", owner: .unverified, parentWindow: nil, source: nil, path: nil, picksOneFile: nil, followsPress: nil,
                                      isOnlyOne: nil, isInFront: nil)
    var looks: [SkillWindowHandle: SkillFileSheet.Look] = [:]
    var holds: Set<SkillWindowHandle> = []
    var asked: [SkillWindowHandle] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    var isHolding: Bool { !held.isEmpty }

    func sheet(over window: SkillWindowHandle) async -> SkillFileSheet.Look {
        asked.append(window)
        if holds.contains(window) { await withCheckedContinuation { held.append($0) } }
        return looks[window] ?? .unreadable
    }
    func mayGive(over window: SkillWindowHandle) -> Bool { false }
    func choose(_ file: URL, in sheet: String, over window: SkillWindowHandle) async -> Bool { false }

    func letGo() {
        held.forEach { $0.resume() }
        held = []
    }
}

/// Writes what a model would, from what it was given.
@MainActor
private final class ReadingSession: ClaudeSessioning {
    var eventHandler: ((ClaudeEvent) -> Void)?
    var terminationHandler: ((String?) -> Void)?
    private(set) var isRunning = false
    private(set) var sent: [String] = []
    private(set) var images = 0
    private let answer: (String) -> String

    init(_ answer: @escaping (String) -> String) { self.answer = answer }
    func start() throws { isRunning = true }
    func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
        sent.append(text)
        if imageJPEG != nil { images += 1 }
        eventHandler?(.textDelta(answer(text)))
        eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
    }
    func interrupt() {}
    func restart(config: ClaudeLaunchConfig?) throws { XCTFail("a run never reuses a conversation") }
    func shutdown() { isRunning = false }
}

/// Ticket 16: from the user's own file through the review and the OK to the chosen thumbnail, and to the moment the user saves.
@MainActor
final class SkillFileHandoverTests: XCTestCase {
    private var root: URL!
    private var original: URL!
    private var copies: SkillHandoverStore!
    private var store: SkillLibraryStore!
    private var desk: LocalFormDesk!
    private var library: SkillLibrary!
    private var sessions: [ReadingSession] = []
    private var picked: URL?
    private var announced: [String] = []
    private var tasks: [String] = []
    private var time: TimeInterval = 100
    private var moves = "click #1\nclick #2\n"

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-file-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("SEKRET-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        original = folder.appendingPathComponent("SEKRET-oryginal.png")
        try picture(.png).write(to: original)
        picked = original
        copies = SkillHandoverStore(root: root.appendingPathComponent("copies"))
        store = SkillLibraryStore(root: root.appendingPathComponent("skills"), keychain: FakeSkillIntegrityKeychain(), now: { Date(timeIntervalSince1970: 1_700_000_000) })
        _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nDodaj miniaturę.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł", "miniatura"]))
        _ = try await store.approve(markdown: "---\nname: \"film-trzy\"\ndescription: \"Opis.\"\n---\nWpisz tytuł i tagi, a potem dodaj miniaturę.",
                                    assignments: SkillLocalAssignments(requiredData: ["miniatura", "tytuł", "tagi"]))
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        closeAll()
        try? FileManager.default.removeItem(at: root)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func closeAll() {
        library?.review?.closeNow()
        library?.closeWindowForTesting()
        desk?.letGo()
        desk?.form.close()
    }

    private func picture(_ type: NSBitmapImageRep.FileType, shade: UInt8 = 0, width: Int = 64, height: Int = 36) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 3, bitsPerPixel: 24))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        // Stripes, a sun and a few blocks in many colours, so a preview shows at once which picture it is and that all of it is there.
        for y in 0..<height {
            for x in 0..<width {
                let (u, v) = (Double(x) / Double(width), Double(y) / Double(height))
                var color = [40 + 200 * u, 60 + 120 * v, 220 - 160 * u]
                if Int((u * 16 + v * 9).rounded(.down)) % 4 == 0 { color = [250, 190 - 120 * v, 40 + 60 * u] }
                if (u - 0.72) * (u - 0.72) * 3.16 + (v - 0.35) * (v - 0.35) < 0.045 { color = [255, 240, 120] }
                if v > 0.7 { color = [[230, 60, 80], [30, 180, 120], [70, 90, 230], [240, 240, 240]][Int(u * 8) % 4] }
                for part in 0..<3 { pixels[(y * width + x) * 3 + part] = UInt8(max(0, min(255, color[part]))) &+ shade }
            }
        }
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    private func makeLibrary(_ language: String = "pl", variant: String = "existing", channel: String? = nil, fills: Bool = false,
                             bar: CommandPanelController? = nil) async throws {
        closeAll()
        desk = LocalFormDesk()
        try await desk.open(language, variant: variant, channel: channel, prefilled: fills, picture: original)
        (sessions, announced, tasks) = ([], [], [])
        let desk = desk!
        var run = SkillRunSetup(hands: desk, makeSession: { [unowned self] _, _ in
            let session = ReadingSession { [unowned self] text in
                let id = text.range(of: "thumbnail [0-9a-f-]{36}", options: .regularExpression).map { String(text[$0]) } ?? "thumbnail none"
                return moves + "attach " + id
            }
            sessions.append(session)
            return session
        }, isBusyElsewhere: { false })
        run.fillsFields = fills
        run.files = SkillFileSetup(hands: desk, copies: copies, chooseOriginal: { [unowned self] _ in picked })
        var setup = SkillReviewSetup(windows: desk, catalogue: desk.catalogue, recipient: { SkillRecipient(provider: "Dostawca testowy", model: "Model A") }, run: run)
        if let bar { setup = SkillCommandLauncher.wiringBarStartCard(into: setup, panel: bar) }
        library = SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true, reviewSetup: setup,
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        library.review?.onNewTask = { [unowned self] words, _ in tasks.append(words) }
    }

    /// From the list to a finished review with the picture.
    private func reviewed(_ skill: String = "film-test") async throws -> SkillReviewModel {
        await library.reload()
        library.show()
        await library.reload(select: skill)
        // Showing the library loads it as well, and the later one of the two keeps what is selected.
        let library = library!
        try await eventually { library.loadState == .ready }
        library.selectedName = skill
        await library.openReview()
        let model = try XCTUnwrap(library.review?.model)
        XCTAssertEqual(model.skill.document.name, skill)
        model.uptime = { [unowned self] in time }
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time) }
        model.isVoiceOverRunning = { false }
        // WebKit works in processes of its own, so the short waits are real and longer here.
        model.sleep = { try? await Task.sleep(for: $0 < .seconds(1) ? $0 * 5 : $0) }
        await model.chooseImage(over: library.review?.window)
        await model.pointToWindow()
        return model
    }

    private func start(_ model: SkillReviewModel) throws -> Task<Void, Never> {
        model.askToStart()
        time += 1
        return try XCTUnwrap(model.approveStart())
    }

    /// Other bytes in the same file.
    nonisolated private static func damage(_ copy: URL, with data: Data = Data("inne".utf8)) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
        let file = try FileHandle(forWritingTo: copy)
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: data)
        try file.close()
    }

    /// SwiftUI's nodes answer these selectors without adopting the protocol.
    private static func button(_ label: String, in window: NSWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            if (read("accessibilityRole") as? String) == NSAccessibility.Role.button.rawValue,
               [read("accessibilityLabel") as? String, read("accessibilityTitle") as? String].contains(label) { return object }
            for child in (read("accessibilityChildren") as? [Any])?.compactMap({ $0 as? NSObject }) ?? [] { if let found = find(child) { return found } }
            for child in (object as? NSView)?.subviews ?? [] { if let found = find(child) { return found } }
            return nil
        }
        return window.contentView.flatMap(find)
    }

    private func copiesOnDisk() -> [URL] {
        (FileManager.default.enumerator(at: copies.root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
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

    // MARK: The whole way

    func testFromTheOriginalToTheBytesThePageReadsThreeMinutesLater() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for (language, type) in [("pl", NSBitmapImageRep.FileType.png), ("en", .jpeg)] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            let approved = try picture(type)
            original = original.deletingLastPathComponent().appendingPathComponent("SEKRET-oryginal-\(language).\(type == .png ? "png" : "jpg")")
            try approved.write(to: original)
            picked = original
            try await makeLibrary(language)
            let model = try await reviewed()
            let window = try XCTUnwrap(library.review?.window)
            XCTAssertTrue(model.canStart, "\(model.plan?.blockers ?? [])")
            XCTAssertEqual(copiesOnDisk(), [], "a copy is made only for a run")
            model.setData("SEKRET-TYTUL", for: .title)
            await model.check()

            model.askToStart()
            let question = try await texts(window)
            for text in ["FILM_A", "Kanał testowy A", "hgprobe://form", type == .png ? "PNG, 64 × 36 px, \(approved.count) B" : "JPEG, 64 × 36 px, \(approved.count) B",
                         language == "pl" ? "Model nie zobaczy obrazu" : "The model won't see the picture", "Dostawca testowy, Model A"] {
                XCTAssertTrue(question.contains(text), text)
            }
            XCTAssertEqual(desk.presses.count + sessions.count + copiesOnDisk().count, 0, "asking gives nothing")
            time += 1
            await model.approveStart()?.value

            let run = try XCTUnwrap(model.run)
            XCTAssertEqual(run.ending, .fileChosen)
            XCTAssertEqual(desk.presses.count, 3)
            XCTAssertEqual(desk.form.requests.count, 0, "nothing was sent or saved by Hyperglide")
            let reads = try await desk.form.reads()
            XCTAssertEqual(reads.count, 0, "chosen isn't read")
            let copy = try XCTUnwrap(desk.given.first)
            XCTAssertEqual(desk.given.count, 1)
            XCTAssertFalse(copy.path.contains("SEKRET"), "not even the page learns the name")
            XCTAssertEqual(try Data(contentsOf: copy), approved)
            let end = try await texts(window)
            for text in language == "pl" ? ["Twoja kolej", "Sprawdź podgląd miniatury. Zamknij dopiero po zapisaniu.", "nie widzę, czy już to zrobiła"]
                : ["Your turn", "Check the thumbnail preview. Close this only after you save.", "I can't see whether it already has"] {
                XCTAssertTrue(end.contains(text), text)
            }

            // What the model got, and what was said aloud.
            XCTAssertEqual(sessions.count, 1)
            XCTAssertEqual(sessions[0].images, 0)
            for text in sessions[0].sent + announced {
                for secret in ["SEKRET", root.lastPathComponent, "thumbnail.", copy.deletingLastPathComponent().lastPathComponent, "FILM_A", "sheet-"] + desk.neighbours {
                    XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
                }
            }

            // Three minutes later the original is another picture. The page reads the file only now.
            try await desk.form.advance(seconds: 180)
            try picture(type, shade: 200).write(to: original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
            let changed = try Data(contentsOf: original)
            _ = try await desk.form.saveByHand()
            XCTAssertEqual(desk.form.requests.map(\.path), ["/api/file", "/api/save"])
            XCTAssertEqual(desk.form.requests.first?.body, approved)

            // The summary closes only by a decision, and only the copy goes with it.
            time += 1
            library.review?.requestClose()
            XCTAssertEqual(library.review?.confirmsCopyRemoval, true)
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
            library.review?.closeNow()
            XCTAssertNil(library.review?.window)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copies.root.path), [])
            XCTAssertEqual(try Data(contentsOf: original), changed, "the original is never touched")
        }
    }

    /// Tickets 15 and 16 together, on the local page: the title, the tags and the thumbnail, from the question to the user's own save.
    func testThreeFieldsThroughTheOKAndNothingIsSavedByHyperglide() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let title = "SEKRET-TYTUL zażółć 👨‍👩‍👧"
        for (language, onBar) in [("pl", false), ("en", false), ("pl", true), ("en", true)] {
            let isPolish = language == "pl"
            let approved = try picture(isPolish ? .png : .jpeg)
            original = original.deletingLastPathComponent().appendingPathComponent("SEKRET-trzy-\(language).\(isPolish ? "png" : "jpg")")
            try approved.write(to: original)
            picked = original
            let bar = onBar ? makeBar() : nil
            defer { bar?.hide() }
            // The settings of the bar bring a language of their own.
            AppLocalization.shared.setSelection(isPolish ? .polish : .english)
            moves = "click #1\nclick #2\nput title #3\nput tags #4\n"
            try await makeLibrary(language, fills: true, bar: bar)
            let model = try await reviewed("film-trzy")
            model.setData(title, for: .title)
            model.setData("a, SEKRET-F\nSEKRET-G", for: .tags)
            await model.check()
            await model.chooseTags(.add)
            let plan = try XCTUnwrap(model.plan)
            XCTAssertTrue(model.canStart, "\(plan.blockers)")
            XCTAssertEqual(plan.changedByHyperglide.count, 3)
            XCTAssertEqual(plan.materials.map(\.number), [3, 4])

            let window = try XCTUnwrap(library.review?.window)
            if let bar {
                try await approveOnBar(model, bar)
            } else {
                model.askToStart()
                let question = try await texts(window)
                for text in isPolish ? ["„Miniatura”.", "Wpisze tylko wartości z przeglądu w pola: Tytuł, Tagi.", "Miniaturę (PNG", "Model nie dostanie wartości pól."]
                    : ["“Thumbnail”.", "It puts only the reviewed values into these fields: Title, Tags.", "Only this form gets the thumbnail (JPEG", "The model doesn't get the values"] {
                    XCTAssertTrue(question.contains(text), "\(text) in \(question)")
                }
                XCTAssertFalse(question.contains(isPolish ? "Niczego nie wpisze" : "It won't type"), "it does fill in fields")
                XCTAssertEqual(desk.edits.count + desk.presses.count + copiesOnDisk().count, 0)
                time += 1
                await model.approveStart()?.value
            }

            let run = try XCTUnwrap(model.run)
            XCTAssertEqual(run.ending, .fileChosen)
            XCTAssertEqual(run.fields.map(\.isDone), [true, true])
            XCTAssertEqual(run.unfilled, [])
            XCTAssertEqual(desk.edits.count, 3, "the title and two new tags")
            XCTAssertEqual(desk.presses.last, isPolish ? "Miniatura" : "Thumbnail")
            XCTAssertEqual(desk.presses.count, 3)
            let end = try await texts(window)
            for text in isPolish ? ["Pola mają zatwierdzone wartości, a obraz jest wybrany w formularzu.", "Wpisano i sprawdzono: Tytuł", "Wpisano i sprawdzono: Tagi",
                                    "Zamknij dopiero po zapisaniu.", "wpisywał tylko zatwierdzone wartości"]
                : ["The fields hold the approved values and the picture is chosen in the form.", "Filled in and checked: Title", "Filled in and checked: Tags",
                   "Close this only after you save.", "put in only approved values"] {
                XCTAssertTrue(end.contains(text), "\(text) in \(end)")
            }
            for text in isPolish ? ["Uzupełnij", "niczego nie wpisał", "nie dokończył", "Plik wybierzesz", "Nie zapisuj"]
                : ["Fill in the", "typed nothing", "didn't finish", "You pick the file", "Don't save"] {
                XCTAssertFalse(end.contains(text), text)
            }

            // Neither the values nor the file reach the model, a recorder or a voice.
            XCTAssertEqual(sessions.count, 1)
            XCTAssertEqual(sessions[0].images, 0)
            let copy = try XCTUnwrap(desk.given.first)
            XCTAssertEqual(desk.given.count, 1)
            for text in sessions[0].sent + announced {
                for secret in ["SEKRET", "Poprzedni", root.lastPathComponent, copy.lastPathComponent, copy.deletingLastPathComponent().lastPathComponent, "FILM_A", "sheet-"] + desk.neighbours {
                    XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
                }
            }
            XCTAssertEqual(window.sharingType, .none)
            for other in NSApp.windows where other !== window && other.sharingType != .none {
                XCTAssertFalse(AccessibleTexts.all(in: other).joined().contains("SEKRET"))
            }

            // Three minutes on the page's own clock, and the original is another picture by then.
            try await desk.form.advance(seconds: 180)
            try picture(.png, shade: 200).write(to: original)
            XCTAssertEqual(desk.form.requests.count, 0, "no save by Hyperglide or by the page")
            let isSaved = try await desk.form.saveByHand()
            XCTAssertTrue(isSaved)
            XCTAssertEqual(desk.form.requests.map(\.path), ["/api/file", "/api/save"])
            XCTAssertEqual(desk.form.requests.first?.body, approved, "the approved bytes")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(desk.form.requests.last).body) as? [String: Any])
            let fields = try XCTUnwrap(body["fields"] as? [String: Any])
            XCTAssertEqual((fields["title"] as? String).map { Array($0.utf8) }, Array(title.utf8))
            XCTAssertEqual(fields["tags"] as? [String], ["a", "b", "c", "d", "e", "SEKRET-F", "SEKRET-G"])

            time += 1
            library.review?.requestClose()
            XCTAssertEqual(library.review?.confirmsCopyRemoval, true)
            XCTAssertEqual(copiesOnDisk().count, 1)
            library.review?.closeNow()
            XCTAssertEqual(copiesOnDisk(), [])
        }
    }

    /// The page got the values, and the file didn't work out: nothing is repeated, and the texts say what is left.
    func testAForeignSheetOrAnUnclearAnswerAfterTheValuesTellsWhatIsLeft() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in ["pl", "en"] {
            let isPolish = language == "pl"
            AppLocalization.shared.setSelection(isPolish ? .polish : .english)
            for isForeign in [true, false] {
                moves = "put title #3\nput tags #4\n"
                try await makeLibrary(language, fills: true)
                let model = try await reviewed("film-trzy")
                model.setData("SEKRET-TYTUL", for: .title)
                model.setData("SEKRET-F", for: .tags)
                await model.check()
                await model.chooseTags(.add)
                if isForeign { desk.alter = { $0.parentWindow = "obce" } } else { desk.ignoresChoice = true }
                await (try start(model)).value
                XCTAssertEqual(model.run?.ending, isForeign ? .sheetUnknown : .notConfirmed)
                XCTAssertEqual([desk.edits.count, desk.presses.count, desk.given.count], [2, 1, isForeign ? 0 : 1], "once")
                XCTAssertEqual(copiesOnDisk().count, isForeign ? 0 : 1)
                let text = try await texts(library.review?.window)
                XCTAssertTrue(text.contains(isPolish ? "Wpisano i sprawdzono: Tytuł" : "Filled in and checked: Title"), text)
                XCTAssertEqual(text.contains(isPolish ? "Plik wybierzesz w formularzu." : "You pick the file in the form."), isForeign, text)
                for wrong in isPolish ? ["nie dokończył", "Niepotwierdzone", "Nie wpisuję drugi raz", "Obraz jest wybrany"]
                    : ["didn't finish", "Not confirmed", "not putting it in again", "picture is chosen"] { XCTAssertFalse(text.contains(wrong), wrong) }
                try await desk.form.advance(seconds: 180)
                XCTAssertEqual(desk.form.requests.count, 0)
            }
        }
    }

    // MARK: Refusals

    func testAnotherSheetGetsNothingAndLeavesNoCopy() async throws {
        let changes: [(String, (inout SkillFileSheet) -> Void)] = [
            ("another window", { $0.parentWindow = "obce" }), ("only a name", { $0.owner = .unverified }), ("unknown", { $0.isInFront = nil }),
        ]
        for (name, change) in changes {
            try await makeLibrary()
            let model = try await reviewed()
            desk.alter = change
            await (try start(model)).value
            XCTAssertEqual(model.run?.ending, .sheetUnknown, name)
            XCTAssertEqual(desk.given, [], name)
            XCTAssertEqual(copiesOnDisk(), [], name)
            XCTAssertFalse(model.keepsCopies)
            XCTAssertNotNil(desk.form.openSheet, "the sheet is left to the user")
            // The user gives up on it: the page has nothing.
            desk.form.answerSheet(nil)
            try await desk.form.advance(seconds: 180)
            XCTAssertEqual(desk.form.requests.count, 0)
            time += 1
            library.review?.requestClose()
            XCTAssertNil(library.review?.window, "nothing to ask about")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }

    func testAPageThatSendsOrSavesByItselfNeverGetsTheFile() async throws {
        try await makeLibrary(variant: "existingEager")
        let model = try await reviewed()
        let step = try XCTUnwrap(model.plan?.steps.first { $0.subject == .field(.thumbnail) })
        XCTAssertEqual(step.owner, .user)
        XCTAssertEqual(step.reason, .sendsFile)
        XCTAssertNil(model.plan?.attachment)
        XCTAssertEqual(copiesOnDisk(), [])
    }

    func testTheOKIsForOnePictureAndACopyThatDiffersIsNotGiven() async throws {
        try await makeLibrary()
        var model = try await reviewed()
        let first = try XCTUnwrap(model.image)
        model.askToStart()
        // The same file chosen again is another choice.
        model.setImage(try SkillImageMaterial(data: first.data, name: first.name))
        XCTAssertNil(model.question)
        XCTAssertFalse(model.canStart)

        // The original changes or goes after the choice: the approved bytes are the ones in the review.
        try picture(.png, shade: 10).write(to: original)
        await model.check()
        await (try start(model)).value
        XCTAssertEqual(model.run?.ending, .fileChosen)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(desk.given.first)), first.data)

        // Something writes to the copy before it is given.
        copies.beforeCheck = { copy in
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            try Data("inne".utf8).write(to: copy)
        }
        try await makeLibrary()
        model = try await reviewed()
        await (try start(model)).value
        XCTAssertEqual(model.run?.ending, .fileUnavailable)
        XCTAssertEqual(desk.given, [])
        XCTAssertEqual(desk.presses.count, 2, "the button of the sheet wasn't pressed")
        XCTAssertEqual(copiesOnDisk(), [])
    }

    func testOnlyASinglePNGOrJPEGCanBeChosen() async throws {
        try await makeLibrary()
        let model = try await reviewed()
        let chosen = try XCTUnwrap(model.image)
        picked = nil
        await model.chooseImage(over: nil)
        XCTAssertEqual(model.image, chosen, "changing one's mind changes nothing")
        XCTAssertNotNil(model.plan)
        let folder = original.deletingLastPathComponent()
        let link = folder.appendingPathComponent("link.png"), text = folder.appendingPathComponent("tekst.png"), tiff = folder.appendingPathComponent("a.tiff")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        try Data("to nie obraz".utf8).write(to: text)
        try picture(.tiff).write(to: tiff)
        for (file, problem) in [(link, SkillImageMaterial.Problem.unreadable), (folder, .unreadable), (folder.appendingPathComponent("brak.png"), .unreadable),
                                (text, .notPNGOrJPEG), (tiff, .notPNGOrJPEG)] {
            picked = file
            await model.chooseImage(over: nil)
            XCTAssertEqual(model.imageProblem, problem, file.lastPathComponent)
            XCTAssertEqual(model.image, chosen)
        }
        XCTAssertThrowsError(try SkillImageMaterial(data: Data(count: SkillImageMaterial.maxBytes + 1), name: "x")) {
            XCTAssertEqual($0 as? SkillImageMaterial.Problem, .tooLarge)
        }
        XCTAssertFalse(announced.contains { $0.contains("SEKRET") || $0.contains("tekst.png") })
        model.setImage(nil)
        await model.check()
        XCTAssertNil(model.plan?.attachment)
    }

    // MARK: After the form got it

    func testAnErrorAfterTheChoiceKeepsTheCopyUntilTheUserCloses() async throws {
        try await makeLibrary()
        let model = try await reviewed()
        desk.onChoose = { [unowned self] in desk.isInFront = false }
        await (try start(model)).value
        XCTAssertEqual(model.run?.ending, .windowLost, "another window is in front, and nothing is read from it")
        XCTAssertEqual(model.run?.file, .given)
        XCTAssertEqual(copiesOnDisk().count, 1)

        // Back in the review, with another skill or after Stop it still stays.
        model.reviewAgain()
        model.stopRun()
        XCTAssertEqual(model.keptForms.map(\.copies.count), [1])
        XCTAssertEqual(copiesOnDisk().count, 1)
        XCTAssertFalse(library.review!.open(model.skill, request: SkillReviewRequest(origin: .agent(name: "Klient"))))
        XCTAssertEqual(library.review?.confirmsCopyRemoval, true)
        XCTAssertEqual(library.review?.confirmsDiscard, false)
        library.review?.confirmsCopyRemoval = false

        // Quitting asks. A no changes nothing, a yes closes the window with the copy.
        XCTAssertFalse(QuitConfirmationCoordinator.settleCopies(of: library.review, confirm: { false }))
        XCTAssertEqual(copiesOnDisk().count, 1)
        XCTAssertTrue(QuitConfirmationCoordinator.settleCopies(of: library.review, confirm: { true }))
        XCTAssertEqual(copiesOnDisk(), [])
        // Nobody saw the sheet close while another window was in front, so that is looked at again.
        XCTAssertFalse(QuitConfirmationCoordinator.settleCopies(of: library.review, confirm: { false }))
        _ = await library.review?.sheets?.isGone()
        XCTAssertTrue(QuitConfirmationCoordinator.settleCopies(of: library.review, confirm: { XCTFail("nothing to ask about"); return false }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }

    /// Only stand-ins: no permission is asked for, and nothing quits or starts again.
    func testARestartAfterAPermissionAsksLikeQuittingAndARefusalChangesNothing() async throws {
        let bar = makeBar()
        defer { bar.hide() }
        var log: [String] = [], stays = true, fails = false
        let app = root.appendingPathComponent("Atrapa.app")
        let permissions = PermissionsManager(environment: PermissionsManager.Environment(
            screenRecordingGranted: { false }, requestScreenRecording: { false }, accessibilityGranted: { false }, requestAccessibilityPrompt: { false },
            openURL: { _ in log.append("url"); return true }, settingsWindowFrame: { nil },
            isSystemSettingsRunning: { false }, appBundleURL: { app }, expectedBundleIdentifier: { "test.atrapa" }, validateRelaunchBundle: { _, _ in true },
            hasOpenModalOrSheet: { false }, startRelaunch: { _ in
                if fails { throw PermissionRelaunchError.launchFailed }
                log.append("start")
            }, isRelaunchWaiting: { false }, terminateApp: { log.append("quit") }))
        let drafts = PendingBarDraftStore(folder: root.appendingPathComponent("drafts"))
        let card = PermissionCardController(permissions: permissions, offscreen: true, pollInterval: 0)
        let coordinator = MissingPermissionCoordinator(
            permissions: permissions, reminders: PermissionReminderPolicy(settings: AppSettings(defaults: InMemoryDefaults())), panel: bar, card: card, draftStore: drafts,
            mayRelaunch: { [unowned self] in QuitConfirmationCoordinator.mayEndHandover(of: library.review) { log.append("ask"); return !stays } },
            onBeforeRelaunch: { log.append("stop everything") })
        bar.model.input = "Niewysłane"

        for keepsCopy in [true, false] {
            try await makeLibrary()
            let model = try await reviewed()
            if !keepsCopy { desk.alter = { $0.owner = .unverified } }
            await (try start(model)).value
            XCTAssertEqual(model.run?.ending, keepsCopy ? .fileChosen : .sheetUnknown)
            if !keepsCopy { library.review?.closeNow() }
            let kept = copiesOnDisk()
            XCTAssertEqual(kept.count, keepsCopy ? 1 : 0)

            (log, stays, fails) = ([], true, false)
            XCTAssertNil(coordinator.relaunchAppPreservingBarDraft(reportInCard: true, reportInBar: true), "a no is no error")
            XCTAssertEqual(log, ["ask"], "nothing was stopped, saved or started")
            XCTAssertNil(drafts.consume())
            XCTAssertNil(card.model.relaunchError)
            XCTAssertEqual(copiesOnDisk(), kept)

            // A yes, and the restart fails: the page still has its file.
            (log, stays, fails) = ([], false, true)
            XCTAssertNotNil(coordinator.relaunchAppPreservingBarDraft())
            XCTAssertEqual(log, ["ask", "stop everything"])
            XCTAssertEqual(copiesOnDisk(), kept)
            XCTAssertEqual(library.review?.keepsCopies, keepsCopy)

            (log, fails) = ([], false)
            XCTAssertNil(coordinator.relaunchAppPreservingBarDraft())
            XCTAssertEqual(log, ["ask", "stop everything", "start", "quit"])
            XCTAssertEqual(drafts.consume(), "Niewysłane")

            // Quitting asks about the sheet as well.
            log = []
            XCTAssertFalse(QuitConfirmationCoordinator.settleCopies(of: library.review) { log.append("ask"); return false })
            XCTAssertEqual(log, ["ask"])
            XCTAssertEqual(copiesOnDisk(), kept)
        }
        // Setup has the same button. There a no leaves no trace either.
        let settings = AppSettings(defaults: InMemoryDefaults())
        for (error, isShown) in [(PermissionRelaunchError.keptByUser, false), (.launchFailed, true)] {
            let setup = OnboardingWindowController(settings: settings, initialPage: .screen, claudeStatus: { ClaudeStatus() }, permissions: permissions,
                                                   hotKeyName: "⌃⌥Space", onRelaunchApp: { throw error }, permissionCardOffscreen: true, yieldToPreviousApp: {})
            defer { setup.windowForTesting.close() }
            setup.relaunchForScreenPermission()
            XCTAssertEqual(setup.permissionStepsForTesting.screenRelaunchError != nil, isShown)
            XCTAssertFalse(settings.onboardingScreenRelaunchAttempted)
        }

        // The sheet is closed, and there is nothing left to ask about.
        desk.form.answerSheet(nil)
        _ = await library.review?.sheets?.isGone()
        log = []
        XCTAssertNil(coordinator.relaunchAppPreservingBarDraft())
        XCTAssertEqual(log, ["stop everything", "start", "quit"])
    }

    func testQuittingAsksAboutTheCopiesLast() {
        for (unsaved, quitsAnyway, letsGo, expected) in [
            (false, false, true, ["copies", "quit"]), (false, false, false, ["copies"]),
            (true, false, true, ["settings"]), (true, true, false, ["settings", "copies"]), (true, true, true, ["settings", "copies", "quit"]),
        ] {
            var log: [String] = []
            QuitConfirmationCoordinator(shouldAsk: { unsaved }, confirm: { log.append("settings"); return quitsAnyway },
                                        settleCopies: { log.append("copies"); return letsGo }, terminate: { log.append("quit") }).requestUserQuit()
            XCTAssertEqual(log, expected)
        }
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            var titles: Set<String> = []
            for leaving in [QuitConfirmationCoordinator.Leaving.quit, .relaunch] {
                for hasCopies in [true, false] {
                    let alert = QuitConfirmationCoordinator.makeHandoverAlert(leaving, hasCopies: hasCopies)
                    titles.insert(alert.messageText)
                    for text in [alert.messageText, alert.informativeText] + alert.buttons.map(\.title) {
                        XCTAssertFalse(text.contains("skills.") || text.contains("onboarding.") || text.contains("settings_save."), text)
                    }
                    XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\u{1b}", ""], "Return quits nothing")
                }
            }
            XCTAssertEqual(titles.count, 4)
        }
    }

    func testStopInTheMiddleOfTheChoiceAndANewTaskKeepTheCopy() async throws {
        for isNewTask in [false, true] {
            try await makeLibrary()
            let model = try await reviewed()
            desk.holdsChoice = true
            let desk = desk!
            let task = try start(model)
            try await eventually { desk.isHeld }
            if isNewTask {
                XCTAssertTrue(model.hold("Otwórz kalendarz", source: .typed))
                desk.letGo()
                await task.value
                time += 1
                await model.startNewTask()?.value
                XCTAssertEqual(tasks, ["Otwórz kalendarz"], "the sheet is closed")
            } else {
                model.stopRun()
                desk.letGo()
                await task.value
            }
            XCTAssertEqual(model.run?.ending, .stopped)
            XCTAssertNotNil(library.review?.window)
            XCTAssertTrue(model.keepsCopies)
            XCTAssertEqual(copiesOnDisk().count, 1)
            XCTAssertFalse(model.isWorking)
        }
    }

    /// The user may have picked another picture during the pause, and the form looks the same with it.
    func testAPauseDuringTheChoiceIsNeverCalledChosenAndTheCopyStays() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for (language, isTaken) in [("pl", true), ("en", true), ("pl", false), ("en", false)] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            try await makeLibrary(language)
            let model = try await reviewed()
            let desk = desk!
            (desk.holdsChoice, desk.losesChoice) = (true, !isTaken)
            let task = try start(model)
            try await eventually { desk.isHeld }
            model.userTookOver()
            desk.letGo()
            await task.value
            XCTAssertNotNil(model.interruption)
            XCTAssertEqual(model.run?.file, isTaken ? .given : .tried)
            // In the sheet that is still open, or in a new one.
            let other = root.appendingPathComponent("inny-\(language)-\(isTaken).png")
            try picture(.png, shade: 90).write(to: other)
            if desk.form.openSheet == nil {
                (desk.form.holdsSheets, desk.form.file) = (false, other)
                try await desk.form.pickThumbnail()
            } else {
                try await desk.form.answerAndSettle(other)
            }
            time += 1
            await model.continueUnchanged()?.value
            XCTAssertEqual(model.run?.ending, .notConfirmed)
            XCTAssertEqual(model.run?.file, isTaken ? .given : .tried)
            XCTAssertEqual(model.keptForms.first?.copies.map(\.isChosen), [false])
            XCTAssertEqual(desk.given.count, 1)
            XCTAssertEqual(sessions.count, 1, "the model isn't asked again")
            XCTAssertEqual(desk.form.requests.count, 0)
            let text = try await texts(library.review?.window)
            XCTAssertFalse(text.contains(language == "pl" ? "Obraz jest wybrany" : "picture is chosen"), text)
            XCTAssertTrue(text.contains(language == "pl" ? "Sprawdź podgląd miniatury." : "Check the thumbnail preview."), text)
            // Only a deliberate end takes the copy away.
            time += 1
            library.review?.requestClose()
            XCTAssertEqual(library.review?.confirmsCopyRemoval, true)
            XCTAssertEqual(copiesOnDisk().count, 1)
            library.review?.closeNow()
            XCTAssertEqual(copiesOnDisk(), [])
        }
    }

    func testAChangedCopyIsReportedWhileThePageMayStillReadIt() async throws {
        for removes in [false, true] {
            try await makeLibrary()
            let model = try await reviewed()
            await (try start(model)).value
            XCTAssertEqual(model.run?.ending, .fileChosen)
            XCTAssertEqual(model.keptForms.map(\.isDamaged), [false])
            let copy = try XCTUnwrap(desk.given.first)
            if removes { try FileManager.default.removeItem(at: copy) } else { try Self.damage(copy) }
            try await eventually { model.keptForms.first?.isDamaged == true }
            XCTAssertEqual(announced.last, "Kopia miniatury zmieniła się albo zniknęła. Nie zapisuj. Wybierz plik w formularzu jeszcze raz.")
            library.review?.closeNow()
            XCTAssertEqual(copiesOnDisk(), [])
        }
    }

    // MARK: The copies on the disk

    func testACopyIsPrivateAndOnlyItIsRemoved() async throws {
        let material = try await SkillImageMaterial.read(original)
        let copy = try await copies.prepare(material)
        XCTAssertEqual(copy.url.lastPathComponent, "thumbnail.png")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.url.path)[.posixPermissions] as? Int, 0o400)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.url.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)
        XCTAssertTrue(copy.isIntact())
        // Another file under the same name is not the copy.
        let aside = root.appendingPathComponent("aside.png")
        try FileManager.default.moveItem(at: copy.url, to: aside)
        XCTAssertFalse(copy.isIntact())
        try material.data.write(to: copy.url)
        XCTAssertFalse(copy.isIntact(), "the same bytes, but a file nobody here made")
        XCTAssertFalse(copy.remove())
        XCTAssertEqual(try Data(contentsOf: copy.url), material.data, "a stranger's file stays, also under the name of the copy")
        XCTAssertEqual(try Data(contentsOf: aside), material.data)

        // Strangers next to the copy stay, also under the other name a copy may have, and so does the folder. The copy itself goes.
        let second = try await copies.prepare(material)
        let strangers = ["obcy.txt", "thumbnail.jpg"].map { second.url.deletingLastPathComponent().appendingPathComponent($0) }
        for stranger in strangers { try Data("obcy".utf8).write(to: stranger) }
        XCTAssertFalse(second.remove())
        for stranger in strangers { XCTAssertEqual(try Data(contentsOf: stranger), Data("obcy".utf8)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
        XCTAssertEqual(try Data(contentsOf: original), material.data)

        copies.beforeCheck = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let before = try FileManager.default.contentsOfDirectory(atPath: copies.root.path)
        do {
            _ = try await copies.prepare(material)
            XCTFail("the write failed")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copies.root.path), before)
    }

    func testTheNextStartRemovesOnlyWhatACrashLeft() async throws {
        let files = FileManager.default
        let material = try await SkillImageMaterial.read(original)
        let inUse = try await copies.prepare(material)
        // A crash lets go of the lock without removing anything.
        var crashed: SkillHandoverCopy? = try await copies.prepare(material)
        let left = try XCTUnwrap(crashed?.url)
        crashed = nil
        XCTAssertTrue(files.fileExists(atPath: left.path))
        func folder(_ name: String) throws -> URL {
            let folder = copies.root.appendingPathComponent(name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        /// Its folder, after a crash.
        func crashedCopy() async throws -> URL {
            var copy: SkillHandoverCopy? = try await copies.prepare(material)
            defer { copy = nil }
            return try XCTUnwrap(copy).url
        }
        // The crash came while the bytes were written, before the removal of the folder and in the middle of both removals.
        let half = try await crashedCopy(), emptied = try await crashedCopy(), leaving = try await crashedCopy()
        try Self.damage(half, with: Data())
        try files.removeItem(at: emptied)
        try files.moveItem(at: leaving, to: leaving.deletingLastPathComponent().appendingPathComponent(".removing-thumbnail.png"))
        let leavingFolder = copies.root.appendingPathComponent(".removing-" + leaving.deletingLastPathComponent().lastPathComponent)
        try files.moveItem(at: leaving.deletingLastPathComponent(), to: leavingFolder)

        // Nobody here made these. A name, a place and even the mark of another folder prove nothing.
        let swapped = try await crashedCopy(), joined = try await crashedCopy()
        try files.moveItem(at: swapped, to: root.appendingPathComponent("aside-crash.png"))
        try Data("obcy".utf8).write(to: swapped)
        let guest = joined.deletingLastPathComponent().appendingPathComponent("thumbnail.jpg")
        try Data("obcy".utf8).write(to: guest)
        let cloned = copies.root.appendingPathComponent(UUID().uuidString), emptyStranger = try folder(UUID().uuidString)
        let source = try await copies.prepare(material)
        try files.copyItem(at: source.url.deletingLastPathComponent(), to: cloned)
        XCTAssertTrue(source.remove())
        let plain = try folder(UUID().uuidString), other = try folder("Moje"), linked = try folder(UUID().uuidString), hard = try folder(UUID().uuidString)
        for folder in [plain, other] { try material.data.write(to: folder.appendingPathComponent("thumbnail.png")) }
        try files.createSymbolicLink(at: linked.appendingPathComponent("thumbnail.png"), withDestinationURL: original)
        try files.linkItem(at: original, to: hard.appendingPathComponent("thumbnail.png"))

        try await makeLibrary()
        for (name, gone) in [("whole", left), ("half", half), ("without a file", emptied)] {
            XCTAssertFalse(files.fileExists(atPath: gone.deletingLastPathComponent().path), name)
        }
        XCTAssertFalse(files.fileExists(atPath: leavingFolder.path))
        XCTAssertEqual(try Data(contentsOf: swapped), Data("obcy".utf8))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: guest.deletingLastPathComponent().path), ["thumbnail.jpg"], "only the copy next to it went")
        XCTAssertTrue(files.fileExists(atPath: emptyStranger.path))
        XCTAssertTrue(inUse.isIntact(), "a copy that a running Hyperglide holds")
        for kept in [plain, other, linked, hard, cloned] { XCTAssertEqual(try files.contentsOfDirectory(atPath: kept.path), ["thumbnail.png"]) }
        XCTAssertEqual(try Data(contentsOf: original), material.data)
        XCTAssertTrue(inUse.remove())
    }

    /// A damaged or made-up mark can name anything. Only the two fixed names in a folder with its own number are ever touched.
    func testAMarkThatNamesAnythingElseRemovesNothing() async throws {
        let files = FileManager.default
        typealias Mark = SkillHandoverStore.Mark
        func identity(_ url: URL) throws -> SkillHandoverStore.Identity {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            return .init(info)
        }
        let rootFD = try SkillLibraryStore.openRootFD(at: copies.root, allowCreate: true)
        defer { Darwin.close(rootFD) }
        let outside = copies.root.appendingPathComponent("obcy.png")
        try Data("obcy".utf8).write(to: outside)

        /// A folder with this one thing in it and a mark that `change` made out of a right one.
        func folder(_ fileName: String, isFolder: Bool = false, name: String = UUID().uuidString, _ change: (inout Mark) throws -> Void) throws -> URL {
            let folder = copies.root.appendingPathComponent(name), file = folder.appendingPathComponent(fileName)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            if isFolder { try files.createDirectory(at: file, withIntermediateDirectories: false) } else { try Data("obcy".utf8).write(to: file) }
            var mark = Mark(folderName: name, folder: try identity(folder))
            (mark.fileName, mark.file) = (fileName, try identity(file))
            try change(&mark)
            let data = try JSONEncoder().encode(mark)
            XCTAssertEqual(data.withUnsafeBytes { setxattr(folder.path, Mark.attribute, $0.baseAddress, $0.count, 0, 0) }, 0)
            return file
        }
        // The way it should be, so the rest fails for its own reason and not for a wrong test.
        let right = try folder("thumbnail.png") { _ in }, rightJPEG = try folder("thumbnail.jpg") { _ in }
        let kept = [
            "another file": try folder("obcy.txt") { _ in },
            "another case": try folder("Thumbnail.png") { _ in },
            "the format's other name": try folder("thumbnail.jpeg") { _ in },
            "a file outside": try folder("thumbnail.png") { ($0.fileName, $0.file) = ("../obcy.png", try identity(outside)) },
            "a whole path": try folder("thumbnail.png") { ($0.fileName, $0.file) = (outside.path, try identity(outside)) },
            "no name": try folder("thumbnail.png") { $0.fileName = "" },
            "a name without a number": try folder("thumbnail.png") { $0.file = nil },
            "a number without a name": try folder("thumbnail.png") { $0.fileName = nil },
            "the number of another file": try folder("thumbnail.png") { $0.file = try identity(outside) },
            "the number of the folder": try folder("thumbnail.png") { $0.file = $0.folder },
            "a folder under the name": try folder("thumbnail.png", isFolder: true) { _ in },
            "neither": try folder("thumbnail.png") { ($0.fileName, $0.file) = (nil, nil) },
            "a small-letter folder": try folder("thumbnail.png", name: UUID().uuidString.lowercased()) { _ in },
            "another folder's mark": try folder("thumbnail.png") {
                var other = Mark(folderName: UUID().uuidString, folder: $0.folder)
                (other.fileName, other.file) = ($0.fileName, $0.file)
                $0 = other
            },
            "another folder's number": try folder("thumbnail.png") {
                var other = Mark(folderName: $0.folderName, folder: try identity(outside))
                (other.fileName, other.file) = ($0.fileName, $0.file)
                $0 = other
            },
        ]
        let garbage = try folder("thumbnail.png") { _ in }
        XCTAssertEqual(setxattr(garbage.deletingLastPathComponent().path, Mark.attribute, "{", 1, 0, 0), 0)

        for _ in 0..<2 { copies.removeLeftovers() }
        for file in [right, rightJPEG] { XCTAssertFalse(files.fileExists(atPath: file.deletingLastPathComponent().path), "a real leftover goes") }
        for (name, file) in kept.merging(["no mark at all": garbage], uniquingKeysWith: { $1 }) {
            XCTAssertTrue(files.fileExists(atPath: file.path), name)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), [file.lastPathComponent], name)
        }
        XCTAssertEqual(try Data(contentsOf: outside), Data("obcy".utf8))
        XCTAssertTrue(files.fileExists(atPath: original.path))
    }

    func testSomethingPutInThePlaceOfACopyDuringItsRemovalStays() async throws {
        let files = FileManager.default
        let material = try await SkillImageMaterial.read(original)
        let root = root!
        for (name, isCrash, isFolder) in [("closing, file", false, false), ("closing, folder", false, true), ("start, file", true, false), ("start, folder", true, true)] {
            var plain = copies!
            plain.beforeRemoval = nil
            var swapping = plain
            // After the check that says "ours", and before the removal.
            swapping.beforeRemoval = { place in
                let isFile = place.pathExtension == "png"
                guard isFile != isFolder else { return }
                try? files.moveItem(at: place, to: root.appendingPathComponent("aside-\(UUID().uuidString)"))
                if isFile { try? Data("obcy".utf8).write(to: place) } else { try? files.createDirectory(at: place, withIntermediateDirectories: false) }
            }
            var copy: SkillHandoverCopy? = try await (isCrash ? plain : swapping).prepare(material)
            let url = try XCTUnwrap(copy).url
            if isCrash {
                copy = nil
                swapping.removeLeftovers()
            } else {
                XCTAssertEqual(copy?.remove(), false, name)
            }
            if isFolder {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), [], name)
            } else {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["thumbnail.png"], name)
                XCTAssertEqual(try Data(contentsOf: url), Data("obcy".utf8), name)
            }
        }
        XCTAssertEqual(try Data(contentsOf: original), material.data)
    }

    // MARK: Closing, retries and other work

    /// A real Esc and the button's own action. Both belong to this process and this one hidden window, so nothing is clicked on
    /// the Mac.
    func testEscAndTheFinishButtonOnlyAskWhileAFormMayNeedTheCopy() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in ["pl", "en"] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            for keepsCopy in [true, false] {
                for usesKey in [true, false] {
                    try await makeLibrary(language)
                    let model = try await reviewed()
                    if !keepsCopy { desk.alter = { $0.parentWindow = "obce" } }
                    await (try start(model)).value
                    let review = try XCTUnwrap(library.review), window = try XCTUnwrap(review.window)
                    // Far from every screen, with everything that may appear over it.
                    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                    _ = try await texts(window)
                    func press() throws {
                        if usesKey {
                            let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: window.windowNumber,
                                                                     context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
                            XCTAssertTrue(window.performKeyEquivalent(with: esc))
                        } else {
                            let button = try XCTUnwrap(Self.button(language == "pl" ? "Zakończ" : "Finish", in: window))
                            _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
                        }
                    }
                    // Right after the end this was still meant for Stop.
                    try press()
                    try await Task.sleep(for: .milliseconds(100))
                    XCTAssertNotNil(review.window)
                    XCTAssertFalse(review.confirmsCopyRemoval)
                    time += 1
                    try press()
                    guard keepsCopy else {
                        try await eventually { review.window == nil }
                        XCTAssertNil(review.window, "nothing to ask about")
                        continue
                    }
                    try await eventually { review.confirmsCopyRemoval }
                    XCTAssertTrue(review.confirmsCopyRemoval)
                    XCTAssertNotNil(review.window)
                    XCTAssertTrue(model.keepsCopies)
                    XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(desk.given.first)), try Data(contentsOf: original))
                    review.confirmsCopyRemoval = false
                    review.closeNow()
                    XCTAssertEqual(copiesOnDisk(), [])
                }
            }
        }
    }

    func testACopyThatChangesOrCantBeWatchedRightBeforeItIsGivenGoesNowhere() async throws {
        for changes in [true, false] {
            copies.beforeWatch = { copy in
                guard changes else { throw CocoaError(.fileReadUnknown) }
                try Self.damage(copy)
            }
            try await makeLibrary()
            let model = try await reviewed()
            await (try start(model)).value
            XCTAssertEqual(desk.given, [])
            XCTAssertEqual(model.run?.ending, .fileChanged)
            XCTAssertEqual(model.run?.file, .opening)
            XCTAssertFalse(model.keepsCopies)
            XCTAssertEqual(copiesOnDisk(), [])
            XCTAssertNotNil(desk.form.openSheet, "the sheet is the user's")
            XCTAssertEqual(desk.form.requests.count, 0)
        }
        // The permission went while the sheet was open.
        copies.beforeWatch = nil
        try await makeLibrary()
        let model = try await reviewed()
        desk.mayAct = false
        await (try start(model)).value
        XCTAssertEqual(desk.given, [])
        XCTAssertEqual(model.run?.ending, .windowLost)
        XCTAssertEqual(copiesOnDisk(), [])
    }

    func testEveryCopyHasItsOwnStateAndTheFormOneInstruction() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in ["pl", "en"] {
            let isPolish = language == "pl"
            AppLocalization.shared.setSelection(isPolish ? .polish : .english)
            let save = isPolish ? ["Zamknij dopiero po zapisaniu", "sprawdź wynik i zapisz.", "potem zapisz lub opublikuj"]
                : ["Close this only after you save", "check the result and save.", "then save or publish"]
            let dontSave = isPolish ? "Nie zapisuj" : "Don't save"
            func assertSaysOne(_ text: String, damaged: Bool, _ name: String, line: UInt = #line) {
                // The step that belongs to a damaged copy says "first pick it again".
                let first = isPolish ? "Dopiero potem sprawdź wynik i zapisz." : "Only then check the result and save."
                let rest = text.replacingOccurrences(of: first, with: "")
                XCTAssertEqual(rest.contains(dontSave), damaged, name, line: line)
                XCTAssertEqual(save.contains(where: rest.contains), !damaged, name, line: line)
            }
            try await makeLibrary(language)
            let model = try await reviewed()
            let window = try XCTUnwrap(library.review?.window)
            func give() async throws -> URL {
                await (try start(model)).value
                XCTAssertEqual(model.run?.ending, .fileChosen)
                return try XCTUnwrap(desk.given.last)
            }
            let a = try await give()
            assertSaysOne(try await texts(window), damaged: false, "A")
            try Self.damage(a)
            try await eventually { model.keptForms.first?.isDamaged == true }
            assertSaysOne(try await texts(window), damaged: true, "A changed")

            // Tried again with the same picture, after the page was loaded again.
            try await desk.reload()
            model.reviewAgain()
            await model.check()
            assertSaysOne(try await texts(window), damaged: true, "back in the review")
            let b = try await give()
            XCTAssertNotEqual(a, b)
            let form = try XCTUnwrap(model.keptForms.first)
            XCTAssertEqual(model.keptForms.count, 1)
            XCTAssertEqual(form.copies.map(\.isDamaged), [true, false])
            XCTAssertEqual(Set(form.copies.map(\.record.id)).count, 1, "one picture")
            XCTAssertEqual(Set(form.copies.map(\.id)).count, 2, "two copies")
            var text = try await texts(window)
            assertSaysOne(text, damaged: false, "B")
            XCTAssertTrue(text.contains(isPolish ? "Zastąpił ją nowszy obraz." : "A newer picture took its place."))
            XCTAssertTrue(text.contains(isPolish ? "Ta kopia jest bez zmian." : "This copy is unchanged."))

            let before = announced.count
            try Self.damage(b)
            try await eventually { model.keptForms.first?.isDamaged == true }
            XCTAssertEqual(model.keptForms.first?.copies.map(\.isDamaged), [true, true])
            XCTAssertEqual(announced.count, before + 1, "said again, for this copy")
            text = try await texts(window)
            assertSaysOne(text, damaged: true, "B changed")
            XCTAssertTrue(text.contains(isPolish ? "Ta kopia zmieniła się albo zniknęła." : "This copy changed or is gone."))
            XCTAssertEqual(desk.form.requests.count, 0)
        }
    }

    func testAnUnclearAnswerOfTheSheetIsNotCalledGiven() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in ["pl", "en"] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            try await makeLibrary(language)
            let model = try await reviewed()
            desk.ignoresChoice = true
            await (try start(model)).value
            XCTAssertEqual(model.run?.ending, .notConfirmed)
            XCTAssertEqual(desk.given.count, 1, "never tried again")
            XCTAssertEqual(copiesOnDisk().count, 1, "the form may have it")
            let text = try await texts(library.review?.window)
            XCTAssertTrue(text.contains(language == "pl" ? "Próbowałem podać obraz" : "I tried to give the picture"))
            XCTAssertFalse(text.contains(language == "pl" ? "Podałem obraz" : "I gave the picture"))
            XCTAssertEqual(desk.form.requests.count, 0)
        }
    }

    /// The run was paused with the sheet open, and then the skill became another one. The sheet is still there for the user to close.
    func testTheResultTellsOfAnOpenSheetAlsoWhenTheSkillChanged() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let file = root.appendingPathComponent("skills/items/film-test/SKILL.md"), approved = try Data(contentsOf: file)
        for language in ["pl", "en"] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            try await makeLibrary(language)
            let model = try await reviewed()
            desk.onSheet = { [unowned self] _ in
                if desk.form.openSheet != nil, model.interruption == nil { XCTAssertTrue(model.hold("Otwórz kalendarz", source: .typed)) }
            }
            await (try start(model)).value
            desk.onSheet = { _ in }
            XCTAssertEqual(model.run?.file, .opening)
            try (approved + Data("\nZapisz film.".utf8)).write(to: file)
            time += 1
            await model.continueUnchanged()?.value
            XCTAssertEqual(model.run?.ending, .skillChanged)
            XCTAssertEqual(model.stage, .failed(.skillChanged))
            XCTAssertEqual(desk.given, [])
            XCTAssertNotNil(desk.form.openSheet)
            let shown = try await texts(library.review?.window)
            for text in language == "pl" ? ["Skill zmienił się w czasie przerwy", "Okno wyboru pliku może być jeszcze otwarte."]
                : ["The skill changed during the pause", "The file window may still be open."] { XCTAssertTrue(shown.contains(text), "\(text) in \(shown)") }
            try approved.write(to: file)
        }
    }

    func testAnotherTaskWaitsUntilTheSheetIsSurelyGone() async throws {
        try await makeLibrary()
        let model = try await reviewed()
        desk.onSheet = { [unowned self] _ in
            // The button was pressed and its sheet is open.
            if desk.form.openSheet != nil, model.interruption == nil { XCTAssertTrue(model.hold("Otwórz kalendarz", source: .typed)) }
        }
        await (try start(model)).value
        desk.onSheet = { _ in }
        XCTAssertNotNil(desk.form.openSheet)
        XCTAssertEqual(model.run?.file, .opening)
        XCTAssertEqual(desk.given, [])
        time += 1
        await model.startNewTask()?.value
        XCTAssertEqual(tasks, [], "the sheet is open")
        XCTAssertEqual(model.startNotice, .sheetOpen)
        XCTAssertNotNil(model.interruption, "the command goes on waiting")
        XCTAssertEqual(announced.last, "Okno wyboru pliku jest jeszcze otwarte albo nie mogę tego sprawdzić. Zamknij je i spróbuj ponownie.")
        desk.form.answerSheet(nil)
        desk.isUnreadable = true
        await model.startNewTask()?.value
        XCTAssertEqual(tasks, [], "nobody can tell")
        desk.isUnreadable = false
        await model.startNewTask()?.value
        XCTAssertEqual(tasks, ["Otwórz kalendarz"])
        XCTAssertNil(library.review?.window)
        XCTAssertEqual(copiesOnDisk(), [])
    }

    func testACommandAfterStopNeverReachesTheUsualAgentWhileTheSheetMayBeOpen() async throws {
        let bar = makeBar()
        defer { bar.hide() }
        try await makeLibrary(bar: bar)
        let library = library!
        let gate = SkillCommandGate(skill: { library.review?.model }, expand: { .text($0) }, sheets: { library.review?.sheets })
        let launcher = SkillCommandLauncher(library: library, panel: bar, gate: gate)
        let model = try await reviewed()
        desk.alter = { $0.owner = .unverified }
        try await approveOnBar(model, bar)
        XCTAssertEqual(model.run?.ending, .sheetUnknown)
        // The window of the skill is closed, and its sheet still open.
        time += 1
        library.review?.requestClose()
        XCTAssertNil(library.review?.model)
        XCTAssertNotNil(desk.form.openSheet)

        for isUnreadable in [false, true] {
            desk.isUnreadable = isUnreadable
            bar.model.input = ""
            let looks = desk.looks, desk = desk!
            let isTaken = await launcher.handleRawInput("Otwórz kalendarz", source: .typed)
            XCTAssertTrue(isTaken, "nobody else gets it")
            XCTAssertEqual(bar.model.input, "Otwórz kalendarz", "the words stay with the user")
            try await eventually { desk.looks > looks }
            XCTAssertTrue(library.review?.sheets?.mayBeOpen == true)
        }
        desk.isUnreadable = false
        bar.model.input = ""
        // As the app does it: the caller hands over what to do once the sheet is gone.
        var done: [String] = []
        XCTAssertEqual(launcher.interceptPriority("Otwórz kalendarz", source: .typed), .sheetOpen)
        var looks = desk.looks
        XCTAssertTrue(launcher.waitsForSheet(keeping: "Otwórz kalendarz") { done.append("too early") })
        XCTAssertTrue(launcher.hasStoppableWork, "Stop works while it looks")
        try await eventually { !bar.isVerifyingSkill }
        XCTAssertEqual(desk.looks, looks + 1)
        XCTAssertEqual(bar.model.input, "Otwórz kalendarz")

        // The user closes it. The very next command looks again first and then goes on by itself.
        desk.form.answerSheet(nil)
        bar.model.input = ""
        looks = desk.looks
        XCTAssertTrue(launcher.waitsForSheet(keeping: "Otwórz kalendarz") { done.append("task") })
        try await eventually { !done.isEmpty }
        XCTAssertEqual(done, ["task"])
        XCTAssertEqual(desk.looks, looks + 1)
        XCTAssertEqual(bar.model.input, "", "the words went with the task")
        XCTAssertFalse(launcher.waitsForSheet { done.append("nothing to wait for") })
        let next = await launcher.handleRawInput("Otwórz kalendarz", source: .typed)
        XCTAssertFalse(next, "goes its usual way")

        // Stop or another command while it looks: the first one doesn't start any more, and its words stay.
        library.review?.sheets?.opened(over: SkillWindowHandle(identity: "form"))
        XCTAssertTrue(launcher.waitsForSheet(keeping: "Otwórz kalendarz") { done.append("after Stop") })
        bar.cancelSkillLaunch()
        try await eventually { library.review?.sheets?.mayBeOpen == false }
        try await eventually { !bar.model.input.isEmpty }
        XCTAssertEqual(done, ["task"])
        XCTAssertEqual(bar.model.input, "Otwórz kalendarz")
    }

    func testClipCannotStartUntilTheSkillAndItsOpeningSheetAreGone() async throws {
        let hands = ManySheets(), window = SkillWindowHandle(identity: "A")
        let sheets = SkillSheetGuard(hands: hands)
        sheets.opened(over: window)
        var starts = 0
        func attempt(working: Bool) async {
            do {
                try await AstraClipPolicy.checkSkillBeforeCapture(sheets: sheets) { working }
                starts += 1
            } catch { XCTAssertTrue(error is AstraClipPolicy.Blocked) }
        }
        for state in [SkillFileSheet.Look.opening, .open(ManySheets.sheet), .unreadable] {
            hands.looks[window] = state
            await attempt(working: false)
            XCTAssertTrue(sheets.mayBeOpen)
            XCTAssertEqual(starts, 0)
        }
        hands.looks[window] = SkillFileSheet.Look.none
        await attempt(working: true)
        XCTAssertEqual(starts, 0)
        await attempt(working: false)
        XCTAssertEqual(starts, 1)
    }

    /// Two skills one after another, each with its own window, and the review closed in between.
    func testTheGuardForgetsNoSheetAndNoLateAnswerClosesANewerOne() async throws {
        let hands = ManySheets(), a = SkillWindowHandle(identity: "A"), b = SkillWindowHandle(identity: "B")
        let sheets = SkillSheetGuard(hands: hands)
        sheets.patience = .milliseconds(100)
        sheets.opened(over: a)
        sheets.opened(over: b)
        hands.looks = [a: .open(ManySheets.sheet), b: .none]
        var isGone = await sheets.isGone()
        XCTAssertFalse(isGone, "B is gone, A isn't")
        XCTAssertEqual(Set(hands.asked), [a, b])
        hands.asked = []
        isGone = await sheets.isGone()
        XCTAssertFalse(isGone)
        XCTAssertEqual(hands.asked, [a])
        sheets.closed(over: b)
        XCTAssertTrue(sheets.mayBeOpen, "the end of B says nothing about A")

        // An answer that comes after a new sheet was opened over the same window.
        hands.holds = [a]
        let look = Task { await sheets.isGone() }
        try await eventually { hands.isHolding }
        sheets.opened(over: a)
        hands.looks[a] = SkillFileSheet.Look.none
        hands.letGo()
        isGone = await look.value
        XCTAssertFalse(isGone, "it was about the older sheet")
        // A window that doesn't answer blocks nobody for long, and its late answer still counts.
        isGone = await { let task = Task { await sheets.isGone() }; return await task.value }()
        XCTAssertFalse(isGone)
        XCTAssertTrue(hands.isHolding)
        hands.letGo()
        try await eventually { !sheets.mayBeOpen }
        isGone = await sheets.isGone()
        XCTAssertTrue(isGone)
    }

    /// Only stand-ins: nothing is downloaded, replaced or restarted.
    func testAnUpdateWaitsForTheRunAndForTheCopy() async throws {
        try await makeLibrary()
        let model = try await reviewed()
        let library = library!, desk = desk!
        let rig = try UpdateRig(settings: AppSettings(defaults: InMemoryDefaults()))
        rig.blocker = { _ in library.review?.updateBlocker }
        await rig.makeReady()
        desk.holdsChoice = true
        let task = try start(model)
        try await eventually { desk.isHeld }
        XCTAssertEqual(library.review?.updateBlocker, .task)
        desk.letGo()
        await task.value
        XCTAssertEqual(model.run?.ending, .fileChosen)
        rig.clock += 1
        await rig.coordinator.restart()
        XCTAssertEqual(rig.environment.log, [])
        XCTAssertEqual(rig.model.waitingFor, .skillFile)
        XCTAssertEqual(copiesOnDisk().count, 1)
        library.review?.closeNow()
        await rig.coordinator.restart()
        XCTAssertEqual(rig.environment.log, ["stage", "replace"])

        // A sheet that a skill left open holds it up too, without any copy and with the review closed.
        try await makeLibrary()
        let second = try await reviewed(), other = self.library!, form = self.desk!
        form.alter = { $0.owner = .unverified }
        await (try start(second)).value
        XCTAssertEqual(second.run?.ending, .sheetUnknown)
        XCTAssertEqual(copiesOnDisk(), [])
        other.review?.closeNow()
        let waiting = try UpdateRig(settings: AppSettings(defaults: InMemoryDefaults()))
        waiting.blocker = { _ in other.review?.updateBlocker }
        waiting.coordinator.refreshSkillSheet = { _ = await other.review?.sheets?.isGone() }
        await waiting.makeReady()
        for isUnreadable in [false, true] {
            form.isUnreadable = isUnreadable
            waiting.clock += 1
            let looks = form.looks
            await waiting.coordinator.restart()
            XCTAssertGreaterThan(form.looks, looks, "looked at right before the decision")
            XCTAssertEqual(waiting.environment.log, [])
            XCTAssertEqual(waiting.model.waitingFor, .skillSheet)
        }
        form.isUnreadable = false
        form.form.answerSheet(nil)
        waiting.wait(1)
        try await eventually { waiting.model.waitingFor == nil }
        XCTAssertEqual(waiting.announced.last, L10n.tr("update.wait.over"))
        await waiting.coordinator.restart()
        XCTAssertEqual(waiting.environment.log, ["stage", "replace"])

        // Closed right before the click, with nobody having looked since: one click is enough.
        other.review?.sheets?.opened(over: SkillWindowHandle(identity: "form"))
        XCTAssertEqual(other.review?.updateBlocker, .skillSheet)
        let once = try UpdateRig(settings: AppSettings(defaults: InMemoryDefaults()))
        once.blocker = { _ in other.review?.updateBlocker }
        once.coordinator.refreshSkillSheet = { _ = await other.review?.sheets?.isGone() }
        await once.makeReady()
        once.clock += 1
        await once.coordinator.restart()
        XCTAssertEqual(once.environment.log, ["stage", "replace"])

        // It starts between the click and the swap.
        var isKept = false
        let late = try UpdateRig(settings: AppSettings(defaults: InMemoryDefaults()))
        late.blocker = { _ in isKept ? .skillFile : nil }
        await late.makeReady()
        late.environment.duringStage = { isKept = true }
        late.clock += 1
        await late.coordinator.restart()
        XCTAssertEqual(late.environment.log, ["stage", "discard staged"])
    }

    // MARK: From the bar

    private func makeBar() -> CommandPanelController {
        let defaults = InMemoryDefaults()
        let studio = GlideStudioMode(defaults: defaults)
        // Recorders may see the card, so it must hold nothing private.
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = true
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let bar = CommandPanelController(settings: AppSettings(defaults: defaults), offscreen: true, keys: keys, studioMode: studio, defaults: defaults)
        bar.uptime = { [unowned self] in time }
        bar.currentInputEvent = { [unowned self] in
            NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        }
        bar.isVoiceOverRunning = { false }
        bar.sleepForConfirmationTimeout = { _ in try await Task.sleep(for: .seconds(3600)) }
        bar.scheduleCaptureReveal = { _, action in
            let task = Task { @MainActor in action() }
            return { task.cancel() }
        }
        return bar
    }

    private func approveOnBar(_ model: SkillReviewModel, _ bar: CommandPanelController) async throws {
        model.askToStart()
        try await eventually { bar.model.skillStartCard != nil }
        time += 1
        bar.model.onSkillStartAnswer(try XCTUnwrap(bar.model.skillStartCard?.id), true)
        try await eventually(within: .seconds(60)) { model.run?.ending != nil && model.isSettled }
    }

    func testThePictureOfTheOKFromTheBarIsTheOneTheFormGets() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        for language in ["pl", "en"] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            let bar = makeBar()
            defer { bar.hide() }
            try await makeLibrary(language, bar: bar)
            let model = try await reviewed()
            model.setGoal("SEKRET-CEL")
            await model.check()
            let first = try XCTUnwrap(model.image)

            // Another picture while the card is up: the card goes, and its late yes starts nothing.
            model.askToStart()
            try await eventually { bar.model.skillStartCard != nil }
            let old = try XCTUnwrap(bar.model.skillStartCard)
            time += 1
            let second = try SkillImageMaterial(data: try picture(.jpeg, shade: 60), name: "SEKRET-drugi.jpg")
            model.setImage(second)
            XCTAssertNil(model.question)
            bar.model.onSkillStartAnswer(old.id, true)
            try await eventually { bar.model.skillStartCard == nil }
            XCTAssertNil(bar.model.skillStartCard)
            XCTAssertNil(model.run)
            XCTAssertFalse(model.canStart, "the new picture needs a new check")
            XCTAssertEqual(desk.presses.count + sessions.count + copiesOnDisk().count, 0)

            await model.check()
            model.askToStart()
            try await eventually { bar.model.skillStartCard != nil }
            let card = try XCTUnwrap(bar.model.skillStartCard)
            XCTAssertEqual(card.summary, SkillPublicSummary(source: .library, materials: try XCTUnwrap(model.plan).publicSummary.materials))
            let shown = try await texts(NSApp.windows.first { $0.contentView.map { AccessibleTexts.hosts($0, panel: bar) } == true })
            XCTAssertTrue(shown.contains(L10n.tr("skills.start_card.title")), shown)
            for secret in ["SEKRET", "FILM_A", "Kanał testowy", "hgprobe", "64 × 36", "film-test", "Dostawca testowy", root.lastPathComponent, second.record.digest] {
                XCTAssertFalse(shown.contains(secret), secret)
            }
            time += 1
            bar.model.onSkillStartAnswer(card.id, true)
            try await eventually(within: .seconds(60)) { model.run?.ending != nil && model.isSettled }
            XCTAssertEqual(model.run?.ending, .fileChosen)
            let copy = try XCTUnwrap(desk.given.first)
            XCTAssertEqual(copy.lastPathComponent, "thumbnail.jpg")
            XCTAssertEqual(try Data(contentsOf: copy), second.data)
            XCTAssertNotEqual(second.data, first.data)
            XCTAssertEqual(desk.form.requests.count, 0)
            for text in sessions.flatMap(\.sent) + announced {
                for secret in ["SEKRET-drugi", "FILM_A", root.lastPathComponent, "thumbnail.jpg"] { XCTAssertFalse(text.contains(secret), secret) }
            }
            try await desk.form.advance(seconds: 180)
            _ = try await desk.form.saveByHand()
            XCTAssertEqual(desk.form.requests.first?.body, second.data)
        }
    }

    // MARK: What others may see

    func testNoOtherWindowShowsThePictureAndProductionOffersNone() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        try await makeLibrary()
        let model = try await reviewed()
        await (try start(model)).value
        let own = try XCTUnwrap(library.review?.window)
        XCTAssertEqual(own.sharingType, .none)
        for other in NSApp.windows where other.sharingType != .none {
            let visible = AccessibleTexts.all(in: other).joined(separator: "\n")
            for secret in ["SEKRET", "FILM_A", "64 × 36"] { XCTAssertFalse(visible.contains(secret), secret) }
        }
        XCTAssertNil(SkillLibrary(store: store, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true, announce: { _ in }).review)

        // A review that can run, but has no way to give files.
        let desk = desk!
        let skill = try await store.readVerified(name: "film-test")
        let store = store!
        let plain = SkillReviewModel(skill: skill, request: SkillReviewRequest(), setup: SkillReviewSetup(
            windows: desk, catalogue: desk.catalogue, recipient: { SkillRecipient(provider: "p", model: "m") },
            run: SkillRunSetup(hands: desk, makeSession: { _, _ in nil }, isBusyElsewhere: { false })
        ), verify: { try await store.readVerified(name: $0) }, announce: { _ in })
        XCTAssertFalse(plain.offersFiles)
        await plain.chooseImage(over: nil)
        plain.setImage(model.image)
        XCTAssertNil(plain.image)
    }

    // MARK: Pictures

    /// HG_FILE_RENDERS=<folder> keeps them.
    func testRendersInBothLanguagesSizesAndLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_FILE_RENDERS"].map { URL(fileURLWithPath: $0) }
        let oldAppearance = NSApp.appearance
        defer { NSApp.appearance = oldAppearance }
        try picture(.png, width: 1280, height: 720).write(to: original)
        for language in ["pl", "en"] {
            AppLocalization.shared.setSelection(language == "pl" ? .polish : .english)
            for state in ["review", "question", "long", "chosen", "foreign", "back", "tried", "damaged", "retried", "waiting", "three-question", "three-chosen"] {
                let isThree = state.hasPrefix("three")
                moves = isThree ? "put title #3\nput tags #4\n" : "click #1\nclick #2\n"
                try await makeLibrary(language, channel: state == "long" ? String(repeating: "Bardzo długa nazwa kanału ", count: 12) : nil, fills: isThree)
                let model = try await reviewed(isThree ? "film-trzy" : "film-test")
                if isThree {
                    model.setData(language == "pl" ? "Nowy tytuł filmu" : "New video title", for: .title)
                    model.setData("ai, macos", for: .tags)
                    await model.check()
                    await model.chooseTags(.add)
                }
                if ["question", "long", "three-question"].contains(state) { model.askToStart() }
                if ["chosen", "foreign", "back", "three-chosen"].contains(state) {
                    if state == "foreign" { desk.alter = { $0.parentWindow = "obce" } }
                    await (try start(model)).value
                    XCTAssertEqual(model.run?.ending, state == "foreign" ? .sheetUnknown : .fileChosen)
                    if state == "back" { model.reviewAgain() }
                }
                if state == "tried" {
                    desk.ignoresChoice = true
                    await (try start(model)).value
                    XCTAssertEqual(model.run?.file, .tried)
                }
                if ["damaged", "retried"].contains(state) {
                    await (try start(model)).value
                    try Self.damage(try XCTUnwrap(desk.given.last))
                    try await eventually { model.keptForms.first?.isDamaged == true }
                }
                if state == "retried" {
                    try await desk.reload()
                    model.reviewAgain()
                    await model.check()
                    await (try start(model)).value
                    XCTAssertEqual(model.keptForms.first?.copies.count, 2)
                }
                if state == "waiting" {
                    desk.onSheet = { [unowned self] _ in
                        if desk.form.openSheet != nil, model.interruption == nil { _ = model.hold("Otwórz kalendarz", source: .typed) }
                    }
                    await (try start(model)).value
                    time += 1
                    await model.startNewTask()?.value
                    XCTAssertEqual(model.startNotice, .sheetOpen)
                }
                let controller = try XCTUnwrap(library.review)
                for (system, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    NSApp.appearance = NSAppearance(named: appearance)
                    for size in [NSSize(width: 640, height: 600), NSSize(width: 480, height: 420)] {
                        let host = NSHostingView(rootView: SkillReviewView(model: model, controller: controller).frame(width: size.width, height: size.height))
                        host.appearance = NSAppearance(named: .darkAqua)
                        host.frame = NSRect(origin: .zero, size: size)
                        host.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(80))
                        host.layoutSubtreeIfNeeded()
                        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: image)
                        XCTAssertGreaterThan(image.pixelsWide, 0)
                        guard let folder else { continue }
                        try XCTUnwrap(image.representation(using: .png, properties: [:]))
                            .write(to: folder.appendingPathComponent("\(state)-\(language)-\(system)-\(Int(size.width))x\(Int(size.height)).png"))
                    }
                }
            }
        }
    }
}
