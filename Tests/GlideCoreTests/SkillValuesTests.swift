import XCTest
@testable import GlideCore

/// A made-up form with a title, a description and tags that is saved only by hand. It makes the edits it is given, and
/// can answer them wrongly in any way a test asks for.
@MainActor
final class ValuesStage {
    static let source = SkillPageSource(scheme: "https", host: "form.example")
    static let old = ["a", "b", "c", "d", "e"]
    typealias Element = SkillWindowReading.Element

    var polish = true
    var view = "details"
    var film = "FILM_A"
    var channel = "Kanał A"
    var identity = "window-1"
    var title = "SEKRET-STARY"
    var description = "SEKRET-OPIS"
    var tags = old
    var listed: [String]?
    var category = "SEKRET-KATEGORIA"
    var counter: String?
    var isUnsaved = false
    var status = ""
    var titleSection: String?
    var titleRole = "textbox"
    var titleType = "text"
    var titleName: String?
    var isTitleOn = true
    var extra: Element?
    var isComplete = true
    var allowed = true
    var passed: [Element]? = []
    /// A thumbnail button and what a chosen file adds to the form.
    var hasThumbnail = false
    var isChosen = false
    /// Instead of what a press of that button does.
    var onThumbnail: (() -> Void)?
    /// While the Shelf is read, with its number. False when an entry changed.
    var onMaterials: (Int) -> Bool = { _ in true }
    private(set) var materialChecks = 0
    /// Before the answer to each reading, with its number.
    var onRead: ((Int) -> Void)?
    /// Instead of making the edit. True when the form took it.
    var onChange: ((SkillFieldEdit) -> Bool)?
    /// After the edit was made as asked.
    var afterChange: ((SkillFieldEdit) -> Void)?
    var holdsChange = false
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }

    private(set) var reads = 0
    private(set) var releases = 0
    private(set) var presses: [String] = []
    private(set) var edits: [SkillFieldEdit] = []
    /// The tags as they stood after each edit.
    private(set) var history: [[String]] = []
    /// Readings and edits in their order.
    private(set) var log = ""

    func word(_ pl: String, _ en: String) -> String { polish ? pl : en }
    var savingSign: Element { .init(section: word("Zapis", "Saving"), role: "status", name: word("Stan", "Status"), value: .text(word("Zapisano", "Saved"))) }

    func reading() -> SkillWindowReading {
        let around = word("Film i kanał", "Video and channel"), views = word("Widoki", "Views"), saving = word("Zapis", "Saving")
        let data = word("Dane", "Data")
        var elements: [Element] = [
            .init(section: around, role: "note", name: word("Identyfikator filmu", "Video ID"), value: .text(film)),
            .init(section: around, role: "note", name: word("Kanał", "Channel"), value: .text(channel)),
            .init(section: views, role: "tab", name: word("Szczegóły", "Details")),
            .init(section: views, role: "tab", name: word("Więcej opcji", "More options")),
        ]
        if view == "details" {
            elements += [
                .init(section: titleSection ?? data, role: titleRole, type: titleType, name: titleName ?? word("Tytuł", "Title"), isEnabled: isTitleOn, value: .text(title)),
                .init(section: data, role: "note", name: word("Licznik znaków", "Character count"), value: .text(counter ?? "\(title.unicodeScalars.count)/100")),
                .init(section: data, role: "textbox", type: "text", name: word("Tytuł playlisty", "Playlist title"), value: .text("SEKRET-LISTA")),
                .init(section: data, role: "textbox", type: "text", name: word("Opis", "Description"), value: .text(description)),
                .init(section: data, role: "tagfield", name: word("Tagi", "Tags"), value: .tags(tags)),
                .init(section: data, role: "list", name: word("Dodane tagi", "Added tags"), value: .tags(listed ?? tags)),
            ]
            if hasThumbnail { elements.append(.init(section: data, role: "button", name: word("Miniatura", "Thumbnail"))) }
            if isChosen { elements.append(.init(section: data, role: "img", name: word("Podgląd miniatury", "Thumbnail preview"))) }
        } else {
            elements.append(.init(section: word("Opcje", "Options"), role: "textbox", name: word("Kategoria", "Category"), value: .text(category)))
        }
        elements += [
            .init(section: saving, role: "button", name: word("Cofnij zmiany", "Undo changes"), isEnabled: isUnsaved),
            .init(section: saving, role: "button", name: word("Zapisz", "Save"), isEnabled: isUnsaved),
            .init(section: saving, role: "status", name: word("Stan", "Status"), value: .text(status)),
        ]
        if let extra { elements.append(extra) }
        return SkillWindowReading(windowIdentity: identity, appName: "Przeglądarka testowa", bundleID: "test.browser", appVersion: "1.0",
                                  source: Self.source, path: "/video/\(film)/edit", elements: elements, isComplete: isComplete, passed: passed)
    }

    /// The edit, made the way it asks.
    func make(_ edit: SkillFieldEdit) {
        switch edit.change {
        case .setText(let text): if ["Tytuł", "Title"].contains(edit.name) { title = text } else { description = text }
        case .addTag(let tag): tags.append(tag)
        case .removeTag(let tag, let index):
            XCTAssertEqual(tags[index], tag)
            tags.remove(at: index)
        }
        isUnsaved = true
    }

    func window(changes: Bool = true) -> SkillRunWindow {
        SkillRunWindow(canRead: { [unowned self] in allowed }, read: { [unowned self] in
            reads += 1
            log += "r"
            onRead?(reads)
            return reading()
        }, press: { [unowned self] control in
            presses.append(control.name)
            if ["Miniatura", "Thumbnail"].contains(control.name) {
                onThumbnail?()
                return true
            }
            view = ["Więcej opcji", "More options"].contains(control.name) ? "more" : "details"
            return true
        }, change: changes ? change : nil, release: { [unowned self] in releases += 1 }, materialsStand: { [unowned self] in
            materialChecks += 1
            return onMaterials(materialChecks)
        })
    }

    private func change(_ edit: SkillFieldEdit) async -> Bool {
        edits.append(edit)
        log += "e"
        if holdsChange {
            // Only this one, so a run that wrongly goes on fails its test and doesn't hang in it.
            holdsChange = false
            await withCheckedContinuation { held = $0 }
        }
        defer { history.append(tags) }
        if let onChange { return onChange(edit) }
        make(edit)
        afterChange?(edit)
        return true
    }

    func letGo() {
        held?.resume()
        held = nil
    }

    // MARK: What was measured

    static var catalogue: SkillFormCatalogue { catalogue(picture: false) }

    /// `picture`: with a thumbnail button, and with the same form measured right after a file was chosen. `showsFile`: whether that
    /// form shows it by anything else than Save. `isDeclared`: whether that measurement says that it holds a file.
    static func catalogue(picture: Bool, showsFile: Bool = true, isDeclared: Bool = true) -> SkillFormCatalogue {
        var profiles: [SkillFormProfile] = []
        for polish in [true, false] {
            for view in picture ? ["details", "more", "file"] : ["details", "more"] {
                let form = ValuesStage(), isFile = view == "file"
                (form.polish, form.view, form.title, form.tags) = (polish, isFile ? "details" : view, "", [])
                (form.hasThumbnail, form.isChosen, form.isUnsaved) = (picture, isFile && showsFile, isFile)
                let id = "\(view)-\(polish ? "pl" : "en")", other = "\(view == "more" ? "details" : "more")-\(polish ? "pl" : "en")"
                func field(_ role: String, _ type: String = "text", _ counter: SkillFormProfile.Counter? = nil) -> SkillFormProfile.Field {
                    .init(section: ["Dane", "Data"], role: role, type: type, save: .manual, staysUntilSave: true, counter: counter)
                }
                let counters = ["Licznik znaków", "Character count"]
                var fields: [SkillFieldRole: SkillFormProfile.Field] = view == "more" ? [:]
                    : [.title: field("textbox", "text", .init(name: counters, unit: .scalars)), .description: field("textbox"), .tags: field("tagfield", "")]
                if picture, view != "more" {
                    fields[.thumbnail] = .init(section: ["Dane", "Data"], role: "button", save: .manual, staysUntilSave: true,
                                               withFile: isFile ? nil : "file-\(polish ? "pl" : "en")")
                }
                profiles.append(SkillFormProfile(
                    id: id, evidence: .localForm, place: .page(source, path: ["video", "{film}", "edit"]),
                    target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"],
                                  counters: counters, tagLists: ["Dodane tagi", "Added tags"]),
                    fields: fields,
                    otherFieldsSave: .manual,
                    navigation: isFile ? [] : [.init(from: id, to: other, section: form.word("Widoki", "Views"), role: "tab",
                                       name: view == "more" ? form.word("Szczegóły", "Details") : form.word("Więcej opcji", "More options"))],
                    unsaved: [.init(section: ["Zapis", "Saving"], name: ["Zapisz", "Save"]), .init(section: ["Zapis", "Saving"], name: ["Cofnij zmiany", "Undo changes"])],
                    holdsFile: isFile && isDeclared, measured: form.reading()))
            }
        }
        return SkillFormCatalogue(profiles: profiles, accepting: [.localForm])
    }
}

extension SkillRun {
    /// Whatever goes wrong, a test fails after a few seconds. It never keeps the queue of the Mac.
    func stopsIfItHangs(_ letGo: @escaping @MainActor () -> Void = {}) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.stop()
            letGo()
        }
    }
}

/// Approved values and nothing else reach the fields, one checked edit at a time, and nothing is ever saved.
@MainActor
final class SkillValuesTests: XCTestCase {
    private var stage = ValuesStage()
    private var recipient = SkillRecipient(provider: "Dostawca", model: "Model A")
    private var sessions: [ScriptedSession] = []
    private var systems: [String] = []
    private var waits = 0
    private var catalogue = ValuesStage.catalogue

    private func reset() {
        stage = ValuesStage()
        recipient = SkillRecipient(provider: "Dostawca", model: "Model A")
        (sessions, systems, waits) = ([], [], 0)
    }

    nonisolated private static let both: [SkillFieldRole: String] = [.title: "SEKRET-NOWY", .tags: "a, SEKRET-F\r\nSEKRET-G, a"]

    /// #1 and #2 are the ways around, #3 the first approved value.
    private func plan(_ data: [SkillFieldRole: String] = SkillValuesTests.both, _ choice: SkillTagsChoice? = .add) throws -> SkillReviewPlan {
        let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł", "opis", "tagi"]), approvedAt: Date(timeIntervalSince1970: 0))
        return SkillReviewPlan(skill: skill, request: SkillReviewRequest(goal: "Mój cel"), recipient: recipient, reading: stage.reading(), bound: nil,
                               data: data, tagsChoice: choice, catalogue: catalogue)
    }

    /// `replies`: of each conversation, in order. After them the model ends, so a run that wrongly goes on doesn't wait forever.
    /// `staysSilent`: the first one goes on thinking instead.
    private func run(_ replies: [[String]], _ plan: SkillReviewPlan? = nil, changes: Bool = true, staysSilent: Bool = false) throws -> SkillRun {
        var replies = replies
        let run = SkillRun(plan: try plan ?? self.plan(), document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWypełnij pola."),
                        catalogue: catalogue, window: stage.window(changes: changes), recipient: { [unowned self] in recipient },
                        makeSession: { [unowned self] _, system in
            let session = ScriptedSession((replies.isEmpty ? [] : replies.removeFirst()) + (staysSilent && sessions.isEmpty ? [] : Array(repeating: "done", count: 3)))
            sessions.append(session)
            systems.append(system)
            return session
        }, sleep: { [unowned self] _ in waits += 1 })
        run.stopsIfItHangs { [weak stage] in stage?.letGo() }
        return run
    }

    private func until(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    // MARK: The values

    func testTheTitleIsReplacedAndFiveOldTagsWithThreeNewBecomeSevenOrThree() async throws {
        for polish in [true, false] {
            for (choice, result) in [(SkillTagsChoice.add, ["a", "b", "c", "d", "e", "SEKRET-F", "SEKRET-G"]), (.replace, ["a", "SEKRET-F", "SEKRET-G"])] {
                reset()
                stage.polish = polish
                let plan = try plan(Self.both, choice)
                XCTAssertEqual(plan.materials.map(\.role), [.title, .tags])
                XCTAssertEqual(plan.materials.map(\.number), [3, 4])
                XCTAssertEqual(plan.materials.last?.value, .tags(result))
                let run = try run([["put title #3\nput tags #4", "done"]], plan)
                await run.start()
                XCTAssertEqual(run.ending, .lastStep)
                XCTAssertEqual(stage.title, "SEKRET-NOWY")
                XCTAssertEqual(stage.tags, result)
                XCTAssertEqual(stage.edits.first?.change, .setText("SEKRET-NOWY"), "the whole title in one step")
                XCTAssertEqual(stage.edits.map(\.target.film), Array(repeating: "FILM_A", count: stage.edits.count))
                XCTAssertEqual(stage.edits.first?.now, .text("SEKRET-STARY"))
                let lists: [[String]] = choice == .add ? [ValuesStage.old + ["SEKRET-F"], result]
                    : [["a", "c", "d", "e"], ["a", "d", "e"], ["a", "e"], ["a"], ["a", "SEKRET-F"], result]
                XCTAssertEqual(Array(stage.history.dropFirst()), lists)
                XCTAssertFalse(stage.log.contains("ee"), "the form is read between any two edits")
                XCTAssertTrue(stage.log.hasSuffix("er" + "r" + "r" + "r"), "after the last edit, for the reply, and before the end: \(stage.log)")
                XCTAssertEqual(run.fields, [.init(role: .title, seen: .text("SEKRET-NOWY"), isConfirmed: true, isDone: true),
                                            .init(role: .tags, seen: .tags(result), isConfirmed: true, isDone: true)])
                XCTAssertEqual(run.unfilled, [])
                XCTAssertEqual(stage.presses, [])
                XCTAssertEqual(stage.releases, 1)
                XCTAssertEqual(waits, 0)
            }
        }
    }

    func testEachStepOfAListKeepsWhatStaysInItsPlace() {
        func steps(_ old: [String], _ new: [String]) -> [[String]] {
            var now = SkillWindowReading.Value.tags(old), result: [[String]] = []
            for _ in 0..<50 {
                guard case .change(let change) = SkillFieldEdit.next(from: now, to: .tags(new)), let next = change.result(from: now) else { break }
                now = next
                if case .tags(let tags) = next { result.append(tags) }
            }
            XCTAssertEqual(SkillFieldEdit.next(from: now, to: .tags(new)), .done)
            XCTAssertLessThanOrEqual(result.count, SkillFieldEdit.mostSteps(from: .tags(old), to: .tags(new)))
            return result
        }
        XCTAssertEqual(steps([], ["x", "y"]), [["x"], ["x", "y"]])
        XCTAssertEqual(steps(["a", "b"], ["b", "a"]), [["b"], ["b", "a"]])
        XCTAssertEqual(steps(["a", "a"], ["a"]), [["a"]], "a repeated old tag goes by its place")
        XCTAssertEqual(steps(["é"], ["e\u{301}"]).count, 2, "another spelling is another tag")
        XCTAssertEqual(steps(["a"], ["a"]), [])
        // Nothing leads to an empty list, or from one kind of value to another.
        for now in [SkillWindowReading.Value.tags(["a"]), .tags([]), .text("a"), .none, .cut, .unreadable] {
            XCTAssertEqual(SkillFieldEdit.next(from: now, to: .tags([])), .impossible)
            XCTAssertEqual(SkillFieldEdit.next(from: now, to: .unknown), .impossible)
        }
        XCTAssertEqual(SkillFieldEdit.next(from: .tags(["a"]), to: .text("a")), .impossible)
        XCTAssertEqual(SkillFieldEdit.next(from: .unreadable, to: .text("a")), .impossible)
        XCTAssertNil(SkillFieldEdit.Change.removeTag("b", at: 0).result(from: .tags(["a", "b"])))
        XCTAssertNil(SkillFieldEdit.Change.removeTag("b", at: 5).result(from: .tags(["a", "b"])))
    }

    func testAnEmptyResultRemovesNothing() async throws {
        for text in ["", " , \r\n,\n ", "\u{2028}"] {
            for choice in SkillTagsChoice.allCases {
                reset()
                let plan = try plan([.title: "SEKRET-NOWY", .tags: text], choice)
                XCTAssertEqual(plan.materials.map(\.role), [.title])
                let run = try run([["put title #3\nput tags #4"]], plan)
                await run.start()
                XCTAssertEqual(run.ending, .refused(.unknownValue))
                XCTAssertEqual(stage.tags, ValuesStage.old)
                XCTAssertEqual(stage.edits.count, 1)
            }
        }
        // The same list again needs no edit at all, and an empty title is no value.
        reset()
        let same = try plan([.title: " \n", .tags: "a, b, a"], .add)
        XCTAssertEqual(same.materials, [])
        XCTAssertTrue(same.steps.contains { $0.reason == .unchanged })
    }

    func testLineEndsAndSpellingStayExact() async throws {
        for title in ["Dwie\nlinie", "Dwie\r\nlinie", "Koniec\n", "Dwie\u{2028}linie", "Tab\tw środku"] {
            let plan = try plan([.title: title], nil)
            XCTAssertEqual(plan.materials, [], "a line break could confirm the field")
            XCTAssertTrue(plan.steps.contains { $0.reason == .unsafeText && $0.owner == .user })
        }
        XCTAssertEqual(try plan([.description: "a\r\nb"], nil).materials, [])
        // Kept to the last byte, spaces at the ends and signs of several units included. The counter counts what it was measured to count.
        for title in ["  Nowy tytuł  ", "e\u{301}te\u{301}", "Rodzina 👨‍👩‍👧"] {
            reset()
            let run = try run([["put title #3\ndone"]], try plan([.title: title], nil))
            await run.start()
            XCTAssertEqual(run.ending, .lastStep, title)
            XCTAssertEqual(Array(stage.title.utf8), Array(title.utf8))
        }
        reset()
        var run = try run([["put description #3\ndone"]], try plan([.description: "Pierwsza\n\nTrzecia"], nil))
        await run.start()
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertEqual(stage.description, "Pierwsza\n\nTrzecia")
        // A form that keeps the text in another form than approved.
        let forms: [(SkillFieldRole, String, (String) -> String)] = [
            (.description, "a\nb", { $0.replacingOccurrences(of: "\n", with: "\r\n") }), (.description, "a\nb", { $0.replacingOccurrences(of: "\n", with: " ") }),
            (.title, " a ", { $0.trimmingCharacters(in: .whitespaces) }), (.title, "e\u{301}", { $0.precomposedStringWithCanonicalMapping }),
            (.description, "e\u{301}", { $0.precomposedStringWithCanonicalMapping }), // Without a counter only the bytes tell.
            (.title, "abcdef", { String($0.prefix(3)) }),
        ]
        for (role, value, keeps) in forms {
            reset()
            run = try self.run([["put \(role.rawValue) #3\ndone"]], try plan([role: value], nil))
            stage.onChange = { [stage] edit in
                guard case .setText(let text) = edit.change else { return false }
                if role == .title { stage.title = keeps(text) } else { stage.description = keeps(text) }
                stage.isUnsaved = true
                return true
            }
            await run.start()
            XCTAssertEqual(run.ending, .windowChanged, "\(role) \(value.debugDescription)")
            XCTAssertEqual(stage.edits.count, 1)
            XCTAssertEqual(run.fields.map(\.isConfirmed), [false])
            XCTAssertEqual(run.unfilled.count, 1)
        }
    }

    // MARK: What the model can ask for

    func testTheModelNamesOnlyAFieldAndItsNumber() async throws {
        let refused: [(String, SkillRunRefusal)] = [
            ("put tags #3", .unknownValue), ("put title #4", .unknownValue), ("put description #3", .unknownValue), ("put thumbnail #3", .unknownValue),
            ("put title #1", .unknownValue), ("put title #5", .unknownValue), ("put title #-3", .unknownValue), ("put title #03", .unknownValue),
            ("put title", .unknownValue), ("put title 3", .unknownValue), ("put #3", .unknownValue), ("put tytuł #3", .unknownValue),
            ("put title #3 \"x\"", .unknownValue), ("put title #3 x", .unknownValue), ("put title \"x\" #3", .unknownValue), ("put title  #3", .unknownValue),
            ("put tags #4 x, y", .unknownValue), ("put title #3; put tags #4", .unknownValue), ("Put title #3", .unreadable), ("putt title #3", .unreadable),
            ("set #3 \"x\"", .typing), ("type \"x\"", .typing), ("click #3", .unknownControl), ("click #4", .unknownControl), ("drag #3 #4", .unknownControl),
            ("key cmd+v", .clipboard), ("key cmd+a", .keys), ("key delete", .keys), ("key tab", .keys), ("key enter", .keys), ("click 10,10", .coordinates),
            ("open \"javascript:document.title='x'\"", .address), ("run document.querySelector('input').value = 'x'", .unreadable),
        ]
        for (reply, refusal) in refused {
            reset()
            let run = try run([[reply + "\nput title #3", "put title #3"]])
            await run.start()
            XCTAssertEqual(run.ending, .refused(refusal), reply)
            XCTAssertEqual(stage.edits, [], reply)
            XCTAssertEqual(stage.presses, [], reply)
        }
        // In another view the number stands for nothing. Back in its own it does.
        reset()
        var run = try run([["click #1\nput title #3"]])
        await run.start()
        XCTAssertEqual(run.ending, .refused(.unknownValue))
        XCTAssertEqual(stage.edits, [])
        reset()
        run = try self.run([["click #1\nclick #2\nput title #3\nclick #1\nclick #2\nput tags #4\nput title #3\ndone"]])
        await run.start()
        XCTAssertEqual(run.ending, .lastStep, "an unsaved form is still the same form, in every view")
        XCTAssertEqual(stage.edits.count, 3, "a value that is already in is not put in twice")
        XCTAssertEqual(run.unfilled, [])
    }

    func testNoValueReachesTheModel() async throws {
        let run = try run([["look", "put title #3", "put tags #4", "done"]])
        await run.start()
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertEqual(systems, [SkillRunPrompt.fillingSystem])
        XCTAssertTrue(SkillRunPrompt.fillingSystem.contains("\nput title #4 ") && !SkillRunPrompt.system.contains("put "))
        let sent = sessions[0].sent
        for secret in ["SEKRET", "FILM_A", "Kanał A", "form.example", "/100", "window-1"] { XCTAssertFalse(sent.joined().contains(secret), secret) }
        XCTAssertTrue(sent[1].contains("values to put in: title #3, tags #4\nvalues already in: none\nfields for the user: opis, tytuł playlisty"), sent[1])
        XCTAssertTrue(sent[2].contains("values to put in: tags #4\nvalues already in: title #3"), sent[2])
        XCTAssertTrue(sent[3].contains("values to put in: none\nvalues already in: title #3, tags #4"), sent[3])
    }

    func testAnEndWithoutEveryValueSaysWhichAreMissing() async throws {
        let run = try run([["put title #3\ndone"]])
        await run.start()
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertEqual(run.unfilled.map(\.subject), [.field(.tags)])
        XCTAssertEqual(stage.tags, ValuesStage.old)
    }

    // MARK: Before an edit

    private var changes: [(String, SkillRun.Ending, (ValuesStage) -> Void)] {
        [("focus, tab or permission", .windowLost, { $0.allowed = false }), ("another window", .windowLost, { $0.identity = "window-2" }),
         ("another film", .windowChanged, { $0.film = "FILM_B" }), ("another channel", .windowChanged, { $0.channel = "Kanał B" }),
         ("another title", .windowChanged, { $0.title = "Ktoś inny" }), ("another spelling", .windowChanged, { $0.title = "SEKRET-STARY\u{200B}" }),
         ("another tag", .windowChanged, { $0.tags.append("obcy") }), ("tags in another order", .windowChanged, { $0.tags.reverse() }),
         ("a list that disagrees", .windowChanged, { $0.listed = ["obcy"] }), ("another section", .windowChanged, { $0.titleSection = "Playlista" }),
         ("another kind of control", .windowChanged, { $0.titleRole = "combobox" }), ("another type", .windowChanged, { $0.titleType = "search" }),
         ("a longer label", .windowChanged, { $0.titleName = "Tytuł filmu" }), ("the labels swapped", .windowChanged, { $0.titleName = "Opis" }),
         ("a second title", .windowChanged, { $0.extra = .init(section: "Dane", role: "textbox", type: "text", name: "Tytuł", value: .text("SEKRET-STARY")) }),
         ("the field off", .windowChanged, { $0.isTitleOn = false }), ("a new section", .windowChanged, { $0.extra = .init(section: "Nowa", role: "heading", name: "Nowa") }),
         ("a sign of saving", .windowChanged, { $0.status = "Zapisano" }), ("a sign that is gone again", .windowChanged, { $0.passed = [$0.savingSign] }),
         ("the counter by itself", .windowChanged, { $0.counter = "99/100" }), ("not read to the end", .windowChanged, { $0.isComplete = false }),
         ("another view", .windowChanged, { $0.view = "more" })]
    }

    func testAnyChangeAfterTheOKStopsBeforeTheEdit() async throws {
        for (name, ending, change) in changes {
            reset()
            let run = try run([["put title #3\nput tags #4"]])
            // The first reading is for the model, the second right before the edit.
            stage.onRead = { [stage] in if $0 == 2 { change(stage) } }
            await run.start()
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.edits, [], name)
            XCTAssertEqual(stage.reads, 2, name)
        }
        reset()
        var run = try run([["put title #3"]])
        stage.onRead = { [unowned self] in if $0 == 2 { recipient = SkillRecipient(provider: "Inny", model: "B") } }
        await run.start()
        XCTAssertEqual(run.ending, .recipientChanged)
        XCTAssertEqual(stage.edits, [])
        // Without somebody watching between the readings, or without hands, no field is changed.
        reset()
        stage.passed = nil
        run = try self.run([["put title #3"]])
        await run.start()
        XCTAssertEqual(run.ending, .windowLost)
        XCTAssertEqual(stage.edits, [])
        reset()
        run = try self.run([["put title #3"]], changes: false)
        await run.start()
        XCTAssertEqual(run.ending, .refused(.typing))
    }

    /// Between two fields the first one is checked again with everything else.
    func testAnyChangeBetweenTwoFieldsStopsBeforeTheNext() async throws {
        let more: [(String, SkillRun.Ending, (ValuesStage) -> Void)] = [
            ("saved without a word", .windowChanged, { $0.isUnsaved = false }), ("the title went back", .windowChanged, { $0.title = "SEKRET-STARY" })]
        for (name, ending, change) in changes + more {
            reset()
            let run = try run([["put title #3\nput tags #4"]])
            // 1 for the model, 2 before the title, 3 after it, 4 to see that it is done, 5 before the first tag.
            stage.onRead = { [stage] in if $0 == 5 { change(stage) } }
            await run.start()
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.edits.count, 1, name)
            XCTAssertEqual(stage.reads, 5, name)
            XCTAssertEqual(run.fields.map(\.role), [.title], name)
        }
    }

    // MARK: After an edit

    func testOnlyTheMeasuredResultOfAnEditLetsTheNextFieldGoOn() async throws {
        let results: [(String, SkillRun.Ending, Int, (ValuesStage) -> Void)] = [
            ("it saved", .windowChanged, 0, { $0.status = "Zapisano" }), ("it is saving", .windowChanged, 0, { $0.status = "Zapisywanie…" }),
            ("it saved for a moment", .windowChanged, 0, { $0.passed = [$0.savingSign] }),
            ("it saved while the form loads", .windowChanged, 0, { $0.isComplete = false; $0.status = "Zapisano" }),
            ("another field changed", .windowChanged, 0, { $0.description = "Inny opis" }), ("a tag nobody approved", .windowChanged, 0, { $0.tags.append("obcy") }),
            ("a new section", .windowChanged, 0, { $0.extra = .init(section: "Nowa", role: "heading", name: "Nowa") }),
            ("a message", .windowChanged, 0, { $0.extra = .init(section: "", role: "dialog", name: "Uwaga") }),
            ("a wrong number in the counter", .windowChanged, 0, { $0.counter = "13/100" }), ("another limit", .windowChanged, 0, { $0.counter = "11/70" }),
            ("another film", .windowChanged, 0, { $0.film = "FILM_B" }), ("another view", .windowChanged, 0, { $0.view = "more" }),
            ("another window", .windowLost, 0, { $0.identity = "window-2" }), ("lost focus", .windowLost, 0, { $0.allowed = false }),
            ("Save stays off", .notConfirmed, SkillRun.rechecks, { $0.isUnsaved = false }),
            ("the counter stays", .notConfirmed, SkillRun.rechecks, { $0.counter = "12/100" }),
            ("nothing happened", .notConfirmed, SkillRun.rechecks, { $0.title = "SEKRET-STARY"; $0.isUnsaved = false }),
        ]
        for (name, ending, waited, result) in results {
            reset()
            let run = try run([["put title #3\nput tags #4", "put title #3"]])
            // The old title has 12 signs and the new one 11.
            stage.afterChange = { [stage] _ in result(stage) }
            await run.start()
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.edits.count, 1, "\(name): never made again, and no other field")
            XCTAssertEqual(run.fields.map(\.isConfirmed), [false], name)
            XCTAssertEqual(run.unfilled.count, 2, name)
            XCTAssertEqual(sessions[0].sent.count, 1, "\(name): the model hears nothing of it")
            XCTAssertEqual(waits, waited, name)
            XCTAssertEqual(stage.releases, 1)
        }
        reset()
        let run = try run([["put title #3\nput tags #4"]])
        stage.onChange = { _ in false }
        await run.start()
        XCTAssertEqual(run.ending, .notConfirmed)
        XCTAssertEqual(stage.edits.count, 1)
        XCTAssertEqual(stage.reads, 2, "nobody can tell, so nothing more is read")
    }

    func testEveryStepOfTheTagsIsChecked() async throws {
        let results: [(String, (ValuesStage) -> Void)] = [
            ("another tag on its own", { $0.tags.append("obcy") }), ("the new one twice", { $0.tags.append($0.tags.last!) }),
            ("the new one first", { $0.tags.insert($0.tags.removeLast(), at: 0) }), ("in small letters", { $0.tags[$0.tags.count - 1] = $0.tags.last!.lowercased() }),
            ("an old one is gone", { $0.tags.removeFirst() }), ("the list says something else", { $0.listed = ["obcy"] }), ("it saved", { $0.status = "Zapisano" }),
        ]
        for (name, result) in results {
            reset()
            let run = try run([["put tags #4\nput title #3"]])
            stage.afterChange = { [stage] in if case .addTag("SEKRET-G") = $0.change { result(stage) } }
            await run.start()
            XCTAssertEqual(run.ending, .windowChanged, name)
            XCTAssertEqual(stage.edits.count, 2, name)
            XCTAssertEqual(stage.title, "SEKRET-STARY")
            let seen = stage.listed == nil ? stage.tags : ValuesStage.old + ["SEKRET-F"]
            XCTAssertEqual(run.fields, [.init(role: .tags, seen: .tags(seen), isConfirmed: false, isDone: false)], name)
        }
        // A tag the form didn't take, or didn't let go.
        for choice in SkillTagsChoice.allCases {
            reset()
            let run = try run([["put tags #4"]], try plan(Self.both, choice))
            stage.onChange = { [stage] _ in stage.isUnsaved = true; return true }
            await run.start()
            XCTAssertEqual(run.ending, .notConfirmed)
            XCTAssertEqual(stage.edits.count, 1)
            XCTAssertEqual(stage.tags, ValuesStage.old)
        }
    }

    func testAGapInObservationOrAnExtraCopyOfAFieldStopsTheRun() async throws {
        for gap in [3, 4, 5, 0] {
            reset()
            let run = try run([["put title #3\nput tags #4\ndone"]])
            stage.onRead = { [stage] number in
                stage.passed = number == gap ? nil : []
                if gap == 0 {
                    stage.isComplete = number != 3
                    stage.extra = number == 3 ? .init(section: "Dane", role: "textbox", type: "text", name: "Tytuł", value: .text(stage.title)) : nil
                }
            }
            await run.start()
            XCTAssertEqual(run.ending, .windowChanged, "read \(gap)")
            XCTAssertEqual(stage.edits.count, 1)
            XCTAssertEqual(stage.reads, gap == 0 ? 3 : gap)
        }
    }

    /// Reading the Shelf takes a while, and the page may save by itself in that time.
    func testASaveWhileTheShelfIsReadStopsBeforeTheNextEdit() async throws {
        for (check, edits) in [(1, 0), (2, 1), (3, 1), (4, 2)] {
            reset()
            stage.onMaterials = { [stage] in
                if $0 == check { stage.passed = [stage.savingSign] }
                return true
            }
            let run = try run([["put title #3\nput tags #4\ndone"]])
            await run.start()
            XCTAssertEqual(run.ending, .windowChanged, "check \(check)")
            XCTAssertEqual(stage.edits.count, edits, "check \(check)")
        }
        // An entry that changed stops before the form is even read again.
        reset()
        stage.onMaterials = { $0 != 2 }
        let run = try run([["put title #3\nput tags #4\ndone"]])
        await run.start()
        XCTAssertEqual(run.ending, .materialChanged)
        XCTAssertEqual(stage.edits.count, 1)
    }

    func testAfterEditingDoNotFollowALinkOrFinishOnAnotherTab() async throws {
        let basic = try XCTUnwrap(catalogue.profile("details-pl"))
        let other = try XCTUnwrap(catalogue.profile("more-pl"))
        stage.extra = .init(section: "Widoki", role: "link", name: "Historia", address: "https://form.example/video/FILM_A/history")
        let link = SkillNavigation(from: basic.id, to: "history", section: "Widoki", role: "link", name: "Historia")
        catalogue.profiles = [
            .init(id: basic.id, evidence: .localForm, place: basic.place, target: basic.target, fields: basic.fields,
                  otherFieldsSave: .manual, navigation: [link], unsaved: basic.unsaved, measured: stage.reading()),
            .init(id: link.to, evidence: .localForm, place: .page(ValuesStage.source, path: ["video", "{film}", "history"]),
                  target: basic.target, fields: basic.fields, otherFieldsSave: .manual, unsaved: basic.unsaved, measured: stage.reading())
        ]
        let first = try run([["put title #2\nclick #1\ndone"]])
        await first.start()
        XCTAssertEqual(stage.edits.count, 1)
        XCTAssertEqual(stage.presses, [])
        XCTAssertNotEqual(first.ending, .lastStep)

        reset()
        catalogue.profiles = [basic, other]
        let second = try run([["put title #3\nclick #1\ndone"]])
        await second.start()
        XCTAssertEqual(stage.presses, ["Więcej opcji"])
        XCTAssertNotEqual(second.ending, .lastStep)
        XCTAssertEqual(second.fields.first?.isDone, false)
    }

    func testAFormThatNeedsAMomentIsWaitedFor() async throws {
        let run = try run([["put title #3\ndone"]])
        stage.onChange = { [stage] _ in stage.isComplete = false; return true }
        stage.onRead = { [stage] in
            if $0 == 4 { stage.title = "SEKRET-NOWY"; stage.counter = "12/100" } // The counter and Save come later.
            if $0 == 5 { stage.isComplete = true; stage.counter = nil; stage.isUnsaved = true }
        }
        await run.start()
        XCTAssertEqual(run.ending, .lastStep)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(stage.edits.count, 1)
        XCTAssertEqual(run.unfilled.map(\.subject), [.field(.tags)])
    }

    func testALateSignOfSavingIsSeenBeforeTheUsersTurn() async throws {
        for change: (ValuesStage) -> Void in [{ $0.status = "Zapisano" }, { $0.passed = [$0.savingSign] }, { $0.isUnsaved = false }, { $0.title = "Cofnięte" }, { $0.passed = nil }] {
            for reply in ["put title #3\ndone", "put title #3\nsay \"x\""] {
                reset()
                let run = try run([[reply, ""]])
                let last = reply.hasSuffix("done") ? 5 : 6
                stage.onRead = { [stage] in if $0 == last { change(stage) } }
                await run.start()
                XCTAssertEqual(run.ending, .windowChanged)
                XCTAssertEqual(stage.reads, last)
                XCTAssertEqual(run.fields.map(\.role), [.title])
                XCTAssertEqual(run.fields.first?.isDone, false)
                XCTAssertEqual(run.unfilled.count, 2)
                XCTAssertEqual(run.fields.first?.seen, .text(stage.title))
            }
        }
    }

    // MARK: Stop and pause

    func testStopInTheMiddleOfAnEditEndsEverything() async throws {
        let run = try run([["put title #3\nput tags #4\ndone"]])
        stage.holdsChange = true
        let task = Task { await run.start() }
        let stage = stage
        try await until { stage.isHeld }
        XCTAssertEqual(run.state, .filling(.title))
        run.stop()
        XCTAssertEqual(run.ending, .stopped)
        XCTAssertTrue(run.queue.isEmpty)
        XCTAssertEqual(stage.releases, 1)
        let reads = stage.reads
        stage.letGo()
        await task.value
        XCTAssertEqual(stage.edits.count, 1)
        XCTAssertEqual(stage.reads, reads)
        XCTAssertEqual(run.fields.map(\.isConfirmed), [false])
    }

    func testAPauseBetweenTwoTagsGoesOnWithTheRestAndRepeatsNothing() async throws {
        for choice in SkillTagsChoice.allCases {
            reset()
            let run = try run([["put title #3\nput tags #4"], ["put tags #4\ndone"]], try plan(Self.both, choice))
            let stage = stage
            stage.afterChange = { _ in if stage.edits.count == 1 { stage.holdsChange = true } }
            let task = Task { await run.start() }
            try await until { stage.isHeld }
            run.pause()
            await run.resume(isInFront: true)
            XCTAssertEqual(run.state, .paused, "the edit is still under way")
            stage.holdsChange = false
            stage.letGo()
            await task.value
            XCTAssertEqual(run.fields.map(\.isConfirmed), [true, false])
            XCTAssertEqual(stage.edits.count, 2)
            let reads = stage.reads
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(stage.reads, reads)

            await run.resume(isInFront: true)
            XCTAssertEqual(run.ending, .lastStep)
            XCTAssertEqual(stage.tags, choice == .add ? ValuesStage.old + ["SEKRET-F", "SEKRET-G"] : ["a", "SEKRET-F", "SEKRET-G"])
            XCTAssertEqual(stage.edits.count, choice == .add ? 3 : 7, "each edit was made once")
            XCTAssertEqual(sessions.count, 2)
            XCTAssertTrue(sessions[1].sent[0].contains("values to put in: tags #4\nvalues already in: title #3"))
            XCTAssertFalse(sessions[1].sent.joined().contains("SEKRET"))
            XCTAssertEqual(stage.releases, 2)
        }
    }

    func testAnEditNobodySawEndIsNeverMadeAgain() async throws {
        let results: [(String, SkillRun.Ending, (ValuesStage, SkillFieldEdit) -> Bool)] = [
            ("nothing happened", .notConfirmed, { _, _ in true }), ("refused", .notConfirmed, { _, _ in false }),
            ("it saved", .windowChanged, { $0.make($1); $0.status = "Zapisano"; return true }),
            ("it saved for a moment", .windowChanged, { $0.make($1); $0.passed = [$0.savingSign]; return true }),
            ("it saved without a word", .notConfirmed, { $0.make($1); $0.isUnsaved = false; return true }),
            ("the user typed over it", .windowChanged, { $0.make($1); $0.title = "Moje"; return true }),
        ]
        for (name, ending, change) in results {
            reset()
            let run = try run([["put title #3"], ["put title #3\nput tags #4"]])
            let stage = stage
            stage.holdsChange = true
            stage.onChange = { change(stage, $0) }
            let task = Task { await run.start() }
            try await until { stage.isHeld }
            run.pause()
            stage.letGo()
            await task.value
            await run.resume(isInFront: true)
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.edits.count, 1, name)
            XCTAssertEqual(sessions.count, 1, "\(name): no model hears of it")
            XCTAssertEqual(run.fields.map(\.isConfirmed), [false], name)
        }
    }

    func testAnyChangeDuringThePauseEndsTheRunBeforeAnotherEdit() async throws {
        for (name, ending, change) in changes + [("saved by the user", .windowChanged, { $0.isUnsaved = false }),
                                               ("not watched", .windowChanged, { $0.passed = nil })] {
            reset()
            let run = try run([["put title #3"], ["put tags #4"]], staysSilent: true)
            let task = Task { await run.start() }
            try await until { self.sessions.first?.sent.count == 2 }
            run.pause()
            await task.value
            change(stage)
            await run.resume(isInFront: true)
            XCTAssertEqual(run.ending, ending, name)
            XCTAssertEqual(stage.edits.count, 1, name)
            XCTAssertTrue(sessions.dropFirst().allSatisfy { $0.sent.isEmpty }, name)
        }
    }

    // MARK: The review

    func testAFormWithAnUnsavedChangeIsStillKnownAndAHalfOneIsNot() throws {
        stage.isUnsaved = true
        XCTAssertEqual(try plan().blockers, [], "after a stopped run the rest can be reviewed again")
        XCTAssertEqual(try plan().materials.count, 2)
        // One of the two buttons alone was never measured.
        var half = stage.reading()
        half.elements[half.elements.firstIndex { $0.name == "Zapisz" }!].isEnabled = false
        guard case .known = catalogue.match(stage.reading()) else { return XCTFail("known") }
        if case .known = catalogue.match(half) { XCTFail("half on") }
        // A form measured with Save already on proves nothing about an edit.
        let measured = SkillFormProfile(id: "on", evidence: .localForm, place: .page(ValuesStage.source, path: ["video", "{film}", "edit"]),
                                        target: catalogue.profiles[0].target, fields: catalogue.profiles[0].fields, otherFieldsSave: .manual,
                                        unsaved: catalogue.profiles[0].unsaved, measured: stage.reading())
        if case .known = SkillFormCatalogue(profiles: [measured], accepting: [.localForm]).match(stage.reading()) { XCTFail("measured on") }
        // Without a way around there is still something to do.
        stage.isUnsaved = false
        var alone = catalogue
        alone.profiles = alone.profiles.filter { $0.id == "details-pl" }
        let skill = SkillRevisionRecord(skillName: "x", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł"]), approvedAt: Date(timeIntervalSince1970: 0))
        func review(fills: Bool) -> SkillReviewPlan {
            SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: recipient, reading: stage.reading(), bound: nil,
                            data: [.title: "Nowy"], tagsChoice: nil, catalogue: alone, fillsFields: fills)
        }
        XCTAssertTrue(review(fills: true).canStart)
        XCTAssertEqual(review(fills: true).materials.map(\.number), [1])
        XCTAssertFalse(review(fills: false).canStart)
        XCTAssertEqual(review(fills: false).materials, [])
        XCTAssertEqual(SkillFormCatalogue.production.profiles, [], "nothing of this is in the app")
    }
}
