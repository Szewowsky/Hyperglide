import XCTest
@testable import GlideCore

/// Approved values in a real page: the local form of ticket 10, in memory, with its own Save button, counter and tag list, a
/// log of every request and a note of every change, however short. It says nothing about the real YouTube Studio.
@MainActor
final class SkillValuesLocalFormTests: XCTestCase {
    private let form = SaveMomentForm()
    private var edits: [SkillFieldEdit] = []
    private let title = "Nowy tytuł, zażółć 👨‍👩‍👧"

    override func tearDown() async throws {
        form.close()
        try await super.tearDown()
    }

    /// `watched`: also what came and went since the last such reading.
    private func reading(watched: Bool = true) async throws -> SkillWindowReading {
        let view: ProbeView, texts: [String], passed: [ProbeElement]?
        if watched {
            let seen = try await form.observe()
            (view, texts, passed) = (seen.view, seen.texts, seen.passed)
        } else {
            (view, texts, passed) = (try await form.view(), try await form.texts(), nil)
        }
        let tags = view.elements.first { $0.role == "list" }?.entries ?? []
        var rest = texts[...]
        let elements = view.elements.map { element in
            let text = element.role == "textbox" ? rest.removeFirst() : element.text
            let value: SkillWindowReading.Value = element.role == "list" || SkillLabel.matches(element.name, SkillFieldRole.tags.labels) ? .tags(tags)
                : element.role == "textbox" || !text.isEmpty ? .text(text) : .none
            return SkillWindowReading.Element(section: element.section, role: element.role, type: element.type, name: element.name, isEnabled: element.enabled, value: value)
        }
        return SkillWindowReading(windowIdentity: "form", appName: "Formularz testowy", bundleID: "test.form", appVersion: "1",
                                  source: SkillPageSource(scheme: view.scheme, host: "form"), path: view.path, elements: elements,
                                  passed: passed?.map { .init(section: $0.section, role: $0.role, type: $0.type, name: $0.name, isEnabled: $0.enabled, value: .text($0.text)) })
    }

    private func profile(_ id: String, _ way: SkillNavigation) async throws -> SkillFormProfile {
        let section = ["Szczegóły filmu", "Video details"], counter = ["Licznik znaków", "Character count"]
        let fields: [SkillFieldRole: SkillFormProfile.Field] = [
            .title: .init(section: section, role: "textbox", type: "text", save: .manual, staysUntilSave: true, counter: .init(name: counter, unit: .scalars)),
            .tags: .init(section: section, role: "textbox", type: "text", save: .manual, staysUntilSave: true),
        ]
        return SkillFormProfile(
            id: id, evidence: .localForm, place: .page(SkillPageSource(scheme: SaveMomentForm.scheme, host: "form"), path: ["video", "{film}", "edit"]),
            target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"],
                          counters: counter, tagLists: ["Dodane tagi", "Added tags"]),
            fields: id == "basic" ? fields : [:], otherFieldsSave: .manual, navigation: [way],
            unsaved: [.init(section: ["Zapis", "Saving"], name: ["Zapisz", "Save"]), .init(section: ["Zapis", "Saving"], name: ["Cofnij zmiany", "Undo changes"])],
            measured: try await reading())
    }

    /// The hands of this test: the field is found again by everything the edit says, and still holds what it held.
    private func make(_ edit: SkillFieldEdit) async -> Bool {
        edits.append(edit)
        guard let now = try? await reading(watched: false), now.path == edit.target.path else { return false }
        let around = now.elements.compactMap { element -> String? in if case .text(let text) = element.value, element.role == "note" { return text } else { return nil } }
        let found = now.elements.filter { $0.section == edit.section && $0.role == edit.role && $0.type == edit.type && $0.name == edit.name }
        guard let film = edit.target.film, let channel = edit.target.channel, around.contains(film), around.contains(channel),
              found.count == 1, found[0].isEnabled, found[0].value.isSame(as: edit.now) else { return false }
        do {
            switch edit.change {
            case .setText(let text): try await form.enterTitle(text)
            case .addTag(let tag): try await form.enterTag(tag)
            case .removeTag(_, let index): try await form.removeTag(at: index)
            }
            return true
        } catch { return false }
    }

    private func run(_ language: String, _ choice: SkillTagsChoice, _ replies: [String], brief: Bool = false) async throws -> SkillRun {
        let (views, basic, more) = language == "pl" ? ("Widoki", "Szczegóły", "Więcej opcji") : ("Views", "Details", "More options")
        edits = []
        try await form.open(.init(language: language, prefilled: true, views: true))
        let basicForm = try await profile("basic", .init(from: "basic", to: "more", section: views, role: "tab", name: more))
        let opened = try await form.press(section: views, role: "tab", type: "button", name: more)
        XCTAssertTrue(opened)
        let moreForm = try await profile("more", .init(from: "more", to: "basic", section: views, role: "tab", name: basic))
        let catalogue = SkillFormCatalogue(profiles: [basicForm, moreForm], accepting: [.localForm])
        // A new page, so nothing of the measurement is left in it.
        try await form.open(.init(language: language, prefilled: true, views: true, brief: brief))
        let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi"]), approvedAt: Date(timeIntervalSince1970: 0))
        let recipient = SkillRecipient(provider: "p", model: "m")
        let plan = SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: recipient, reading: try await reading(), bound: nil,
                                   data: [.title: title, .tags: "a, f\r\ng, f"], tagsChoice: choice, catalogue: catalogue)
        XCTAssertEqual(plan.blockers, [])
        XCTAssertEqual(plan.materials.map(\.number), [3, 4])
        let session = ScriptedSession(replies + Array(repeating: "done", count: 3))
        let run = SkillRun(
            plan: plan, document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWypełnij pola."), catalogue: catalogue,
            window: SkillRunWindow(canRead: { true }, read: { [unowned self] in try? await reading() }, press: { [unowned self] in
                (try? await form.press(section: $0.section, role: $0.role, type: $0.type, name: $0.name)) ?? false
            }, change: { [unowned self] in await make($0) }, release: {}),
            recipient: { recipient }, makeSession: { _, _ in session })
        run.stopsIfItHangs()
        return run
    }

    func testTheApprovedValuesStandInThePageAndNothingWasSent() async throws {
        for language in ["pl", "en"] {
            for (choice, result) in [(SkillTagsChoice.add, ["a", "b", "c", "d", "e", "f", "g"]), (.replace, ["a", "f", "g"])] {
                let before = form.requests.count
                let run = try await run(language, choice, ["click #1\nclick #2\nput title #3", "put tags #4", "done"])
                await run.start()
                XCTAssertEqual(run.ending, .lastStep, "\(language) \(choice)")
                XCTAssertEqual(run.unfilled, [])
                XCTAssertEqual(edits.count, choice == .add ? 3 : 7)
                let page = try await reading()
                XCTAssertEqual(page.elements.first { SkillLabel.matches($0.name, SkillFieldRole.title.labels) }?.value, .text(title))
                XCTAssertEqual(page.elements.first { $0.role == "list" }?.value, .tags(result))
                XCTAssertEqual(page.elements.first { SkillLabel.matches($0.name, ["Licznik znaków", "Character count"]) }?.value, .text("\(title.unicodeScalars.count)/100"))
                XCTAssertEqual(page.elements.first { SkillLabel.matches($0.name, ["Zapisz", "Save"]) }?.isEnabled, true, "saving is left for the user")
                try await form.advance(seconds: 180)
                XCTAssertEqual(form.requests.count, before, "no request to save, not even three minutes later")

                // The user's own click saves exactly what was approved. The log does see it.
                let saved = try await form.saveByHand()
                XCTAssertTrue(saved)
                XCTAssertEqual(form.requests.count, before + 1)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(form.requests.last).body) as? [String: Any])
                let fields = try XCTUnwrap(body["fields"] as? [String: Any])
                XCTAssertEqual((fields["title"] as? String).map { Array($0.utf8) }, Array(title.utf8))
                XCTAssertEqual(fields["tags"] as? [String], result)
            }
        }
    }

    func testRefusedCommandsLeaveThePageAsItWas() async throws {
        for reply in ["put tags #3", "put title #4", "put title #3 \"x\"", "set #3 \"x\"", "type \"x\\n\"", "key cmd+s", "key enter", "key cmd+v",
                      "open \"hgprobe://form/api/save\"", "click #3"] {
            let before = form.requests.count
            let run = try await run("pl", .replace, [reply])
            await run.start()
            XCTAssertNotEqual(run.ending, .lastStep, reply)
            XCTAssertEqual(edits, [], reply)
            let page = try await reading()
            XCTAssertEqual(page.elements.first { $0.name == "Tytuł" }?.value, .text("Poprzedni tytuł"))
            XCTAssertEqual(page.elements.first { $0.role == "list" }?.value, .tags(["a", "b", "c", "d", "e"]))
            XCTAssertEqual(form.requests.count, before, reply)
        }
    }

    /// The page saves by itself against its measurement, and the word for it is gone before anybody looks.
    func testASaveSignThatIsGoneAgainStopsBeforeTheNextField() async throws {
        for language in ["pl", "en"] {
            for (reply, wasTitle) in [("put title #3\nput tags #4\ndone", true), ("put tags #4\nput title #3\ndone", false)] {
                let before = form.requests.count
                let run = try await run(language, .add, [reply], brief: true)
                await run.start()
                XCTAssertEqual(run.ending, .windowChanged)
                XCTAssertEqual(edits.count, 1, "not even the next tag")
                XCTAssertEqual(form.requests.count, before + 1, "the page's own save of the one field, and none after it")
                let page = try await reading()
                XCTAssertEqual(page.elements.first { $0.role == "status" }?.value, SkillWindowReading.Value.none, "no sign is left to see")
                XCTAssertEqual(page.elements.first { SkillLabel.matches($0.name, SkillFieldRole.title.labels) }?.value, .text(wasTitle ? title : "Poprzedni tytuł"))
            }
        }
    }
}
