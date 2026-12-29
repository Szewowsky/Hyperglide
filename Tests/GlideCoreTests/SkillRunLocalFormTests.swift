import XCTest
@testable import GlideCore

/// A run against a real page: the local form of ticket 10, in memory, with its own Save button and a log of every request.
/// It says nothing about the real YouTube Studio.
@MainActor
final class SkillRunLocalFormTests: XCTestCase {
    private let form = SaveMomentForm()
    private var releases = 0

    override func tearDown() async throws {
        form.close()
        try await super.tearDown()
    }

    private func reading() async throws -> SkillWindowReading {
        let view = try await form.view()
        let tags = view.elements.first { $0.role == "list" }?.entries ?? []
        return SkillWindowReading(
            windowIdentity: "form", appName: "Formularz testowy", bundleID: "test.form", appVersion: "1",
            source: SkillPageSource(scheme: view.scheme, host: "form"), path: view.path,
            elements: view.elements.map {
                let value: SkillWindowReading.Value
                if $0.role == "list" || SkillLabel.matches($0.name, SkillFieldRole.tags.labels) { value = .tags(tags) }
                else if $0.role == "textbox" { value = .text("wartość pola") }
                else { value = $0.text.isEmpty ? .none : .text($0.text) }
                return .init(section: $0.section, role: $0.role, type: $0.type, name: $0.name, isEnabled: $0.enabled, value: value)
            })
    }

    private func profile(_ id: String, _ ways: [SkillNavigation]) async throws -> SkillFormProfile {
        SkillFormProfile(id: id, evidence: .localForm,
                         place: .page(SkillPageSource(scheme: SaveMomentForm.scheme, host: "form"), path: ["video", "{film}", "edit"]),
                         target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"],
                                       tagLists: ["Dodane tagi", "Added tags"]),
                         fields: id == "basic" ? [.tags: .init(section: ["Szczegóły filmu", "Video details"], role: "textbox", type: "text",
                                                              save: .manual, staysUntilSave: true)] : [:], otherFieldsSave: .manual, navigation: ways, measured: try await reading())
    }

    func testARunMovesAroundARealPageAndSavesNothing() async throws {
        for (language, views, basic, more, save) in [("pl", "Widoki", "Szczegóły", "Więcej opcji", "Zapisz"), ("en", "Views", "Details", "More options", "Save")] {
            let before = form.requests.count
            for reply in ["key cmd+s", "click #3", "click 40,700", "key enter", "key cmd+enter", "open \"hgprobe://form/api/save\"", "done"] {
                try await form.open(.init(language: language, prefilled: true, views: true))
                func way(_ from: String, _ to: String, _ name: String) -> SkillNavigation { .init(from: from, to: to, section: views, role: "tab", name: name) }
                let basicForm = try await profile("basic", [way("basic", "more", more)])
                let basicReading = try await reading()
                XCTAssertEqual(basicReading.elements.first { $0.role == "list" }?.value, .tags(["a", "b", "c", "d", "e"]))
                let mismatch = try await form.press(section: views, role: "tab", type: "submit", name: more)
                XCTAssertFalse(mismatch)
                let opened = try await form.press(section: views, role: "tab", type: "button", name: more)
                XCTAssertTrue(opened)
                let moreForm = try await profile("more", [way("more", "basic", basic)])
                let returned = try await form.press(section: views, role: "tab", type: "button", name: basic)
                XCTAssertTrue(returned)
                let catalogue = SkillFormCatalogue(profiles: [basicForm, moreForm], accepting: [.localForm])

                let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                                assignments: SkillLocalAssignments(requiredData: ["tags"]), approvedAt: Date(timeIntervalSince1970: 0))
                let recipient = SkillRecipient(provider: "p", model: "m")
                let plan = SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: recipient, reading: try await reading(), bound: nil,
                                           data: [.tags: "a, f, g"], tagsChoice: .add, catalogue: catalogue, fillsFields: false)
                let tags = try XCTUnwrap(plan.steps.first { $0.subject == .field(.tags) })
                XCTAssertEqual(tags.now, .tags(["a", "b", "c", "d", "e"]))
                XCTAssertEqual(tags.after, .tags(["a", "b", "c", "d", "e", "f", "g"]))
                XCTAssertTrue(plan.canStart, "\(plan.blockers)")
                let session = ScriptedSession(["click #1\nclick #2\nclick #1\n\(reply)"])
                releases = 0
                let run = SkillRun(
                    plan: plan, document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPokaż opcje."), catalogue: catalogue,
                    window: SkillRunWindow(canRead: { true }, read: { [unowned self] in try? await reading() }, press: { [unowned self] in
                        (try? await form.press(section: $0.section, role: $0.role, type: $0.type, name: $0.name)) ?? false
                    }, release: { [unowned self] in releases += 1 }),
                    recipient: { recipient }, makeSession: { _, _ in session })
                await run.start()
                XCTAssertNotNil(run.ending)
                XCTAssertEqual(run.ending == .lastStep, reply == "done", reply)
                XCTAssertEqual(run.moves.map(\.isConfirmed), [true, true, true], "\(language) \(reply): \(String(describing: run.ending))")
                XCTAssertEqual(form.requests.count, before, reply)
                XCTAssertEqual(releases, 1)
            }
            // The log does notice a save, once the user makes one.
            try await form.enterTitle("Nowy")
            let saved = try await form.saveByHand()
            XCTAssertTrue(saved, save)
            XCTAssertEqual(form.requests.count, before + 1)
        }
    }
}
