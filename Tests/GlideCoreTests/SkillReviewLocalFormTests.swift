import XCTest
@testable import GlideCore

/// The rules of the review on the local form of ticket 10, read from a page in memory. It says nothing about the real
/// YouTube Studio: no result of this form may enter the production catalogue.
@MainActor
final class SkillReviewLocalFormTests: XCTestCase {
    private static let target = SkillFormProfile.Target(
        section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"],
        account: ["Konto: ", "Account: "], disclosure: ["Rozwiń panel", "Expand panel"], counters: ["Licznik znaków", "Character count"],
        tagLists: ["Dodane tagi", "Added tags"])

    private func reading(_ options: SaveMomentForm.Options) async throws -> SkillWindowReading {
        let form = SaveMomentForm()
        defer { form.close() }
        try await form.open(options)
        let view = try await form.view()
        let tags = try XCTUnwrap(view.elements.first { $0.role == "list" && Self.target.tagLists.contains($0.name) }?.entries)
        XCTAssertEqual(form.requests.count, 0)
        return SkillWindowReading(
            windowIdentity: "form", appName: "Formularz testowy", bundleID: "test.form", appVersion: "1",
            source: SkillPageSource(scheme: view.scheme, host: "form"), path: view.path,
            elements: view.elements.map { element in
                // The page gives no values of its fields. These are the ones it starts with.
                let value: SkillWindowReading.Value
                if element.role == "list", let entries = element.entries {
                    value = .tags(entries)
                } else if element.role == "textbox" {
                    value = SkillLabel.matches(element.name, SkillFieldRole.tags.labels) ? .tags(tags) : .text("Poprzedni tytuł")
                } else {
                    value = element.text.isEmpty ? .none : .text(element.text)
                }
                return .init(section: element.section, role: element.role, type: element.type, name: element.name,
                             isEnabled: element.enabled, value: value)
            })
    }

    /// The save modes are the ones measured in evidence/10.
    private func profile(_ variant: String, _ language: String) async throws -> SkillFormProfile {
        let mode: SkillFormProfile.SaveMode = ["existing", "existingEager", "twinManual"].contains(variant) ? .manual : .automatic
        let heading = ["existing": ["Szczegóły filmu", "Video details"], "existingEager": ["Szczegóły filmu", "Video details"],
                       "draft": ["Szkic filmu", "Video draft"]][variant] ?? ["Edycja", "Editing"]
        func field(_ role: String, _ type: String, stays: Bool) -> SkillFormProfile.Field {
            .init(section: heading, role: role, type: type, save: mode, staysUntilSave: stays && mode == .manual)
        }
        let isEager = variant == "existingEager"
        return SkillFormProfile(
            id: "\(variant)-\(language)", evidence: .localForm,
            place: .page(SkillPageSource(scheme: SaveMomentForm.scheme, host: "form"), path: ["video", "{film}", "edit"]),
            target: Self.target,
            fields: [.title: field("textbox", "text", stays: !isEager), .tags: field("textbox", "text", stays: true),
                     .thumbnail: field("button", "", stays: !isEager)],
            otherFieldsSave: .manual, measured: try await reading(.init(variant: variant, language: language)))
    }

    private func plan(_ reading: SkillWindowReading, _ catalogue: SkillFormCatalogue, choice: SkillTagsChoice? = nil) throws -> SkillReviewPlan {
        let skill = SkillRevisionRecord(
            skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
            assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi", "miniatura"]), approvedAt: Date(timeIntervalSince1970: 0))
        return SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: SkillRecipient(provider: "p", model: "m"),
                               reading: reading, bound: nil, data: [.title: "Nowy", .tags: "a, f, g"], tagsChoice: choice, catalogue: catalogue)
    }

    func testFiveExistingTagsMustAgreeWithTheMeasuredList() async throws {
        for language in ["pl", "en"] {
            let profile = try await profile("existing", language)
            let catalogue = SkillFormCatalogue(profiles: [profile], accepting: [.localForm])
            var view = try await reading(.init(language: language, prefilled: true))
            let list = try XCTUnwrap(view.elements.firstIndex { $0.role == "list" && Self.target.tagLists.contains($0.name) })
            let old = ["a", "b", "c", "d", "e"]
            XCTAssertEqual(view.elements[list].value, .tags(old))
            XCTAssertTrue(try plan(view, catalogue).needsTagsChoice)
            let added = try plan(view, catalogue, choice: .add)
            XCTAssertEqual(added.blockers, [])
            XCTAssertEqual(added.steps[1].now, .tags(old))
            XCTAssertEqual(added.steps[1].after, .tags(old + ["f", "g"]))
            XCTAssertEqual(try plan(view, catalogue, choice: .replace).steps[1].after, .tags(["a", "f", "g"]))
            view.elements[list].value = .tags(["other"])
            XCTAssertTrue(try plan(view, catalogue, choice: .replace).changedByHyperglide.isEmpty)
            view.elements[list].value = .tags(old)
            view.elements[list].name = "Autozapis"
            XCTAssertTrue(try plan(view, catalogue, choice: .add).changedByHyperglide.isEmpty)
        }
    }

    func testOnlyTheMeasuredManualFormLetsHyperglideEdit() async throws {
        var profiles: [SkillFormProfile] = []
        for variant in ["existing", "existingEager", "draft", "twinManual", "twinSilent", "twinSignal"] {
            for language in ["pl", "en"] { profiles.append(try await profile(variant, language)) }
        }
        let local = SkillFormCatalogue(profiles: profiles, accepting: [.localForm])
        let production = SkillFormCatalogue(profiles: profiles, accepting: SkillFormCatalogue.production.accepting)
        let expected: [String: [SkillReviewBlocker]] = [
            "existing": [], "existingEager": [.sendsBeforeSave(.title)],
            "draft": [.sendsBeforeSave(.title), .sendsBeforeSave(.tags), .savesItself(.title), .savesItself(.tags), .savesItself(.thumbnail)],
            "twinManual": [.unknownForm], "twinSilent": [.unknownForm], "twinSignal": [.unknownForm],
        ]
        for (variant, blockers) in expected {
            for language in ["pl", "en"] {
                let view = try await reading(.init(variant: variant, language: language))
                let result = try plan(view, local)
                XCTAssertEqual(result.blockers, blockers, "\(variant) \(language)")
                XCTAssertEqual(result.changedByHyperglide.count, variant == "existing" ? 2 : 0, "\(variant) \(language)")
                if variant == "existingEager" { XCTAssertEqual(result.steps[2].reason, .sendsFile) }
                XCTAssertEqual(try plan(view, production).changedByHyperglide.count, 0)
            }
        }
        for language in ["pl", "en"] {
            var longer = try await reading(.init(language: language))
            let counter = try XCTUnwrap(longer.elements.firstIndex { Self.target.counters.contains($0.name) })
            let title = try XCTUnwrap(longer.elements.firstIndex { SkillFieldRole.title.labels.contains($0.name) })
            longer.elements[title].value = .text(String(repeating: "a", count: 40))
            longer.elements[counter].value = .text("40/100")
            XCTAssertEqual(try plan(longer, local).changedByHyperglide.count, 2)
            for value in ["40/200", "40/100 Autosave"] {
                longer.elements[counter].value = .text(value)
                XCTAssertEqual(try plan(longer, local).changedByHyperglide.count, 0)
            }
            let two = try plan(try await reading(.init(language: language, duplicate: true)), local)
            XCTAssertTrue(two.blockers.contains(.ambiguousField(.title)))
            XCTAssertEqual(two.changedByHyperglide.count, 0)
            let folded = try plan(try await reading(.init(language: language, panel: "collapsed")), local)
            XCTAssertEqual(folded.blockers, [.missingChannel])
            let account = try plan(try await reading(.init(language: language, panel: "account")), local)
            XCTAssertEqual(account.blockers, [])
            XCTAssertEqual(account.target.channel, "Kanał testowy A")
            let conflict = try plan(try await reading(.init(language: language, panelFilm: "FILM_B")), local)
            XCTAssertEqual(conflict.blockers, [.targetConflict])
        }
    }
}
