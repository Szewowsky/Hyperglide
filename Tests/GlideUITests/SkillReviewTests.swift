import AppKit
import GlideCore
import GlideTestSupport
import SwiftUI
import XCTest
@testable import Glide

/// A made-up form with a film, in Polish or English. It is no copy of YouTube Studio and proves nothing about it.
private struct SimulatedForm {
    static let bundleID = "test.browser"
    static let source = SkillPageSource(scheme: "https", host: "form.example")

    var polish = true
    var heading: (String, String) = ("Szczegóły filmu", "Video details")
    var film = "FILM_A"
    var panelFilm: String?
    var channel: String? = "Kanał A"
    var title: SkillWindowReading.Value = .text("Stary tytuł")
    var playlist: SkillWindowReading.Value = .text("")
    var titleLabel: String?
    var tags: SkillWindowReading.Value = .tags([])
    var hidden: Set<SkillFieldRole> = []
    var hasSecondTitle = false
    var extra: SkillWindowReading.Element?
    var isComplete = true
    var bundleID = Self.bundleID
    var source = Self.source
    var path: String?

    func word(_ pl: String, _ en: String) -> String { polish ? pl : en }

    func reading(_ identity: String = "window-1") -> SkillWindowReading {
        let around = word("Film i kanał", "Video and channel"), section = word(heading.0, heading.1), saving = word("Zapis", "Saving")
        var elements: [SkillWindowReading.Element] = [
            .init(section: around, role: "note", name: word("Identyfikator filmu", "Video ID"), value: .text(panelFilm ?? film)),
            .init(section: section, role: "heading", name: section),
            // Its label holds the word, but not only the word.
            .init(section: section, role: "textbox", name: word("Tytuł playlisty", "Playlist title"), value: playlist),
            .init(section: saving, role: "button", name: word("Zapisz", "Save"), isEnabled: false),
        ]
        if let channel { elements.append(.init(section: around, role: "note", name: word("Kanał", "Channel"), value: .text(channel))) }
        let titleField = SkillWindowReading.Element(section: section, role: "textbox", name: titleLabel ?? word("Tytuł", "Title"), value: title)
        if !hidden.contains(.title) { elements.append(titleField) }
        if hasSecondTitle { elements.append(titleField) }
        if !hidden.contains(.tags) { elements.append(.init(section: section, role: "tagfield", name: word("Tagi", "Tags"), value: tags)) }
        if !hidden.contains(.thumbnail) { elements.append(.init(section: section, role: "button", name: word("Miniatura", "Thumbnail"))) }
        if let extra { elements.append(extra) }
        return SkillWindowReading(windowIdentity: identity, appName: "Przeglądarka testowa", bundleID: bundleID, appVersion: "1.0",
                                  source: source, path: path ?? "/video/\(film)/edit", elements: elements, isComplete: isComplete)
    }

    func profile(_ id: String, evidence: SkillFormProfile.Evidence = .localForm, title: SkillFormProfile.SaveMode = .manual,
                 tags: SkillFormProfile.SaveMode = .manual, titleStays: Bool = true, other: SkillFormProfile.SaveMode = .manual) -> SkillFormProfile {
        let section = [heading.0, heading.1]
        return SkillFormProfile(
            id: id, evidence: evidence, place: .page(Self.source, path: ["video", "{film}", "edit"]),
            target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"]),
            fields: [.title: .init(section: section, role: "textbox", save: title, staysUntilSave: titleStays),
                     .tags: .init(section: section, role: "tagfield", save: tags, staysUntilSave: true),
                     .thumbnail: .init(section: section, role: "button", save: .manual, staysUntilSave: true)],
            otherFieldsSave: other, measured: reading())
    }

    static var catalogue: SkillFormCatalogue {
        SkillFormCatalogue(profiles: [SimulatedForm().profile("manual-pl"), SimulatedForm(polish: false).profile("manual-en")],
                           accepting: [.localForm])
    }
}

/// Counts every look at a window. It has no way to change one, and neither has the protocol.
@MainActor
private final class FakeWindows: SkillWindowSource {
    var form = SimulatedForm()
    var picks: [SkillWindowHandle?] = []
    var answer: ((SkillWindowHandle) -> SkillWindowReading?)?
    private(set) var pointCount = 0
    private(set) var readCount = 0
    var holds = false
    var allowed = true
    func canRead(_ window: SkillWindowHandle) -> Bool { allowed }
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }

    func pointToWindow() async -> SkillWindowHandle? {
        pointCount += 1
        if holds { await withCheckedContinuation { held = $0 } }
        return picks.isEmpty ? SkillWindowHandle(identity: "window-1") : picks.removeFirst()
    }

    func read(_ window: SkillWindowHandle) async -> SkillWindowReading? {
        readCount += 1
        // The answer is what stood in the window when the reading began.
        let reading = answer.map { $0(window) } ?? form.reading(window.identity)
        if holds { await withCheckedContinuation { held = $0 } }
        return reading
    }

    func release() {
        holds = false
        held?.resume()
        held = nil
    }

    func waitForRead() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !isHeld && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !isHeld { release(); throw ReadFailure.timeout }
    }

    private enum ReadFailure: Error { case timeout }
}

/// Notes what a window asked recorders for at the moment it got its content and its title.
private final class NotingWindow: UIEditableWindow {
    var sharingAtContent: [NSWindow.SharingType] = []
    var sharingAtTitle: [NSWindow.SharingType] = []

    override var contentView: NSView? {
        didSet { if contentView is NSHostingView<SkillReviewView> { sharingAtContent.append(sharingType) } }
    }
    override var title: String {
        didSet { if !title.isEmpty { sharingAtTitle.append(sharingType) } }
    }
}

@MainActor
final class SkillReviewTests: XCTestCase {
    private var root: URL!
    private var keychain: FakeSkillIntegrityKeychain!
    private var store: SkillLibraryStore!
    private var windows: FakeWindows!
    private var recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model A")
    private var announced: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg-review-\(UUID().uuidString)")
        keychain = FakeSkillIntegrityKeychain()
        store = SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) })
        windows = FakeWindows()
        announced = []
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    private func approve(_ data: [String] = ["tytuł", "tagi", "miniatura"], apps: [String] = []) async throws -> VerifiedSkillSnapshot {
        try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nPrzygotuj film.",
                                assignments: SkillLocalAssignments(requiredData: data, apps: apps))
    }

    private func setup(_ catalogue: SkillFormCatalogue = SimulatedForm.catalogue) -> SkillReviewSetup {
        SkillReviewSetup(windows: windows, catalogue: catalogue, recipient: { [unowned self] in recipient })
    }

    private func model(_ skill: VerifiedSkillSnapshot, request: SkillReviewRequest = SkillReviewRequest(),
                       catalogue: SkillFormCatalogue = SimulatedForm.catalogue) -> SkillReviewModel {
        let store = store!
        return SkillReviewModel(skill: skill, request: request, setup: setup(catalogue), verify: { try await store.readVerified(name: $0) },
                                announce: { [unowned self] in announced.append($0) })
    }

    private func record(_ data: [String] = ["tytuł", "tagi", "miniatura"], apps: [String] = []) throws -> SkillRevisionRecord {
        SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                            assignments: SkillLocalAssignments(requiredData: data, apps: apps), approvedAt: Date(timeIntervalSince1970: 0))
    }

    private func plan(_ form: SimulatedForm, needs: [String] = ["tytuł", "tagi", "miniatura"], apps: [String] = [],
                      data: [SkillFieldRole: String] = [.title: "Nowy tytuł", .tags: "a, b"], choice: SkillTagsChoice? = nil,
                      bound: SkillReviewTarget? = nil, request: SkillReviewRequest = SkillReviewRequest(),
                      catalogue: SkillFormCatalogue = SimulatedForm.catalogue) throws -> SkillReviewPlan {
        SkillReviewPlan(skill: try record(needs, apps: apps), request: request, recipient: recipient, reading: form.reading(),
                        bound: bound, data: data, tagsChoice: choice, catalogue: catalogue)
    }

    private func step(_ role: SkillFieldRole, _ plan: SkillReviewPlan) throws -> SkillReviewPlan.Step {
        try XCTUnwrap(plan.steps.first { $0.subject == .field(role) })
    }

    // MARK: Who does what

    func testAKnownManualFormSplitsTheStepsInBothLanguages() throws {
        for polish in [true, false] {
            let plan = try plan(SimulatedForm(polish: polish))
            XCTAssertEqual(plan.blockers, [])
            XCTAssertEqual(plan.formID, polish ? "manual-pl" : "manual-en")
            XCTAssertEqual(plan.target.film, "FILM_A")
            XCTAssertEqual(plan.target.channel, "Kanał A")
            XCTAssertEqual(plan.target.source?.display, "https://form.example:443")
            XCTAssertEqual(plan.steps.map(\.owner), [.hyperglide, .hyperglide, .user, .user])
            XCTAssertEqual(try step(.title, plan).now, .text("Stary tytuł"))
            XCTAssertEqual(try step(.title, plan).after, .text("Nowy tytuł"))
            XCTAssertEqual(try step(.tags, plan).after, .tags(["a", "b"]))
            XCTAssertEqual(try step(.thumbnail, plan).reason, .pickFile)
            XCTAssertEqual(plan.steps.last?.subject, .finish)
            XCTAssertEqual(plan.steps.last?.reason, .lastStep)
        }
    }

    func testAnyDoubtLeavesEveryStepToTheUser() throws {
        let manual = SimulatedForm()
        let draft = SimulatedForm(heading: ("Szkic filmu", "Video draft"))
        let twin = SimulatedForm(heading: ("Edycja", "Editing"))
        let catalogue = SkillFormCatalogue(profiles: SimulatedForm.catalogue.profiles + [
            draft.profile("draft", tags: .automatic),
            twin.profile("twin-manual"), twin.profile("twin-silent", title: .automatic),
        ], accepting: [.localForm])
        func form(_ change: (inout SimulatedForm) -> Void) -> SimulatedForm {
            var form = manual
            change(&form)
            return form
        }
        let cases: [(String, SimulatedForm, SkillReviewBlocker)] = [
            ("saves itself, although only the tags do", draft, .savesItself(.tags)),
            ("two forms look the same and save differently", twin, .unknownForm),
            ("nobody measured it", form { $0.heading = ("Ustawienia filmu", "Video settings") }, .unknownForm),
            ("two titles", form { $0.hasSecondTitle = true }, .ambiguousField(.title)),
            ("another label", form { $0.titleLabel = "Tytuł filmu" }, .unknownForm),
            ("a new layer", form { $0.extra = .init(section: "", role: "dialog", name: "Uwaga") }, .unknownForm),
            ("another host", form { $0.source = SkillPageSource(scheme: "https", host: "form.example.evil") }, .unknownForm),
            ("another port", form { $0.source = SkillPageSource(scheme: "https", host: "form.example", port: 8443) }, .unknownForm),
            ("another protocol", form { $0.source = SkillPageSource(scheme: "http", host: "form.example", port: 443) }, .unknownForm),
            ("another page", form { $0.path = "/video/FILM_A/edit/more" }, .unknownForm),
            ("another app", form { $0.bundleID = "test.other" }, .unknownForm),
            ("address against panel", form { $0.panelFilm = "FILM_B" }, .targetConflict),
            ("no channel", form { $0.channel = nil }, .missingChannel),
            ("blank channel", form { $0.channel = "  " }, .missingChannel),
            ("folded tags", form { $0.hidden = [.tags] }, .foldedForm([.tags])),
            ("not read to the end", form { $0.isComplete = false }, .incompleteRead),
            ("cut title", form { $0.title = .cut }, .unreadableValue(.title)),
            ("unreadable tags", form { $0.tags = .unreadable }, .unreadableValue(.tags)),
        ]
        for (name, form, blocker) in cases {
            for choice in [nil, SkillTagsChoice.add] {
                let plan = try plan(form, choice: choice, catalogue: catalogue)
                XCTAssertTrue(plan.blockers.contains(blocker), "\(name): \(plan.blockers)")
                XCTAssertTrue(plan.steps.allSatisfy { $0.owner == .user }, name)
                XCTAssertEqual(plan.changedByHyperglide, [], name)
            }
        }
        // The same form is fine without any of it.
        XCTAssertEqual(try plan(manual, catalogue: catalogue).changedByHyperglide.count, 2)
        // The film stands only in the address and the panel; without both it is missing.
        let app = SkillFormProfile(id: "app", evidence: .localForm, place: .page(SimulatedForm.source, path: ["video", "*", "edit"]),
                                   target: .init(section: ["Film i kanał"], film: ["Identyfikator filmu"], channel: ["Kanał"]),
                                   fields: manual.profile("x").fields, otherFieldsSave: .manual, measured: manual.reading())
        let noFilm = try plan(form { $0.panelFilm = " " }, catalogue: SkillFormCatalogue(profiles: [app], accepting: [.localForm]))
        XCTAssertEqual(noFilm.blockers, [.missingFilm])
    }

    func testASaveModeNobodyKnowsAndDataSentEarlyStopEveryEdit() throws {
        let form = SimulatedForm()
        func only(_ profile: SkillFormProfile) -> SkillFormCatalogue { SkillFormCatalogue(profiles: [profile], accepting: [.localForm]) }
        XCTAssertEqual(try plan(form, catalogue: only(form.profile("a", title: .unknown))).blockers, [.unknownSave(.title)])
        let early = only(form.profile("b", titleStays: false))
        XCTAssertEqual(try plan(form, catalogue: early).blockers, [.sendsBeforeSave(.title)])
        XCTAssertEqual(try plan(form, catalogue: early).changedByHyperglide, [])
        XCTAssertEqual(try plan(form, data: [.tags: "a"], catalogue: early).blockers, [], "the title isn't touched")
        XCTAssertEqual(try step(.title, plan(form, data: [:], catalogue: early)).reason, .sendsText)
        for mode in [SkillFormProfile.SaveMode.unknown, .automatic] {
            XCTAssertTrue(try plan(form, catalogue: only(form.profile("c", other: mode))).changedByHyperglide.isEmpty)
        }
    }

    func testTheProductionCatalogueKnowsNoFormAndRefusesLocalEvidence() throws {
        XCTAssertTrue(SkillFormCatalogue.production.profiles.isEmpty)
        var catalogue = SkillFormCatalogue.production
        catalogue.profiles = SimulatedForm.catalogue.profiles
        XCTAssertEqual(try plan(SimulatedForm(), catalogue: catalogue).blockers, [.unknownForm])
        XCTAssertEqual(try plan(SimulatedForm(), catalogue: catalogue).changedByHyperglide, [])
    }

    func testTheSkillsOwnListOfAppsIsKept() throws {
        XCTAssertEqual(try plan(SimulatedForm(), apps: ["przeglądarka  TESTOWA"]).blockers, [])
        XCTAssertEqual(try plan(SimulatedForm(), apps: [SimulatedForm.bundleID]).blockers, [])
        XCTAssertEqual(try plan(SimulatedForm(), apps: ["Przeglądarka"]).blockers, [.wrongApp], "a part of the name isn't the name")
    }

    func testLabelsAreMatchedWhole() {
        for role in SkillFieldRole.allCases {
            for label in role.labels { XCTAssertEqual(SkillFieldRole(label: " \(label.uppercased())\u{00a0}"), role) }
        }
        XCTAssertEqual(SkillFieldRole(label: "Tytul\u{0142}".replacingOccurrences(of: "l\u{0142}", with: "\u{0142}")), .title)
        for label in ["Tytuł playlisty", "Tytu", "Title:", "Tag", "Ty\u{200B}tuł", ""] { XCTAssertNil(SkillFieldRole(label: label), label) }
    }

    // MARK: Values

    func testFiveOldAndThreeNewTagsAddedOrReplaced() throws {
        let old = ["jeden", "dwa", "trzy", "cztery", "pięć"]
        let form = SimulatedForm(tags: .tags(old))
        let typed: [SkillFieldRole: String] = [.tags: " sześć , dwa\n\n siedem,sześć,"]
        let open = try step(.tags, plan(form, data: typed))
        XCTAssertEqual(open.owner, .user)
        XCTAssertEqual(open.reason, .chooseTags)
        let added = try step(.tags, plan(form, data: typed, choice: .add))
        XCTAssertEqual(added.owner, .hyperglide)
        XCTAssertEqual(added.now, .tags(old))
        XCTAssertEqual(added.after, .tags(old + ["sześć", "siedem"]))
        XCTAssertEqual(try step(.tags, plan(form, data: typed, choice: .replace)).after, .tags(["sześć", "dwa", "siedem"]))
        XCTAssertEqual(try step(.tags, plan(form, data: [.tags: "dwa"], choice: .add)).reason, .unchanged)
        for empty in ["", " , \n ,"] {
            let nothing = try step(.tags, plan(form, data: [.tags: empty], choice: .replace))
            XCTAssertEqual(nothing.reason, .noData, "an empty list removes nothing")
            XCTAssertNil(nothing.after)
        }
        XCTAssertEqual(SkillTagsChoice.replace.result(old: old, new: []), old)
        let folded = try step(.tags, plan(SimulatedForm(hidden: [.tags]), data: typed))
        XCTAssertEqual(folded.after, .unknown, "the end result isn't promised while the old list is unseen")
    }

    func testEmptyUnchangedAndUnsafeTextAndDataNobodyKnows() throws {
        XCTAssertEqual(try step(.title, plan(SimulatedForm(), data: [.title: "  "])).reason, .noData)
        XCTAssertEqual(try step(.title, plan(SimulatedForm(), data: [.title: "Stary tytuł"])).reason, .unchanged)
        for text in ["Nowy\nTytuł", "Nowy\u{1B}tytuł", "Nowy\u{2028}tytuł"] {
            let step = try step(.title, plan(SimulatedForm(), data: [.title: text]))
            XCTAssertEqual(step.reason, .unsafeText)
            XCTAssertEqual(step.owner, .user)
        }
        let plan = try plan(SimulatedForm(), needs: ["Title", "tytuł", "kategoria"])
        XCTAssertEqual(plan.steps.map(\.subject), [.field(.title), .other("kategoria"), .finish])
        XCTAssertEqual(plan.steps[1].owner, .user)
        XCTAssertEqual(try self.plan(SimulatedForm(), needs: ["opis"], data: [.description: "x"]).blockers, [.unknownField(.description)])
    }

    func testTheDigestChangesWithAnythingTheUserSaw() throws {
        let base = try plan(SimulatedForm())
        XCTAssertEqual(base.digest, try plan(SimulatedForm()).digest)
        var digests = [base.digest]
        digests.append(try plan(SimulatedForm(title: .text("Inny"))).digest)
        digests.append(try plan(SimulatedForm(film: "FILM_B")).digest)
        digests.append(try plan(SimulatedForm(channel: "Kanał B")).digest)
        digests.append(try plan(SimulatedForm(), data: [.title: "Nowy tytuł", .tags: "a"]).digest)
        digests.append(try plan(SimulatedForm(), data: [.title: "a, b", .tags: "Nowy tytuł"]).digest)
        digests.append(try plan(SimulatedForm(), request: SkillReviewRequest(goal: "cel")).digest)
        digests.append(try plan(SimulatedForm(), request: SkillReviewRequest(origin: .agent(name: "cel"))).digest)
        digests.append(try plan(SimulatedForm(), apps: [SimulatedForm.bundleID]).digest)
        recipient = SkillRecipient(provider: "Dostawca testowy", model: "Model B")
        digests.append(try plan(SimulatedForm()).digest)
        XCTAssertEqual(Set(digests).count, digests.count)
    }

    // MARK: The way through a review

    func testNothingIsReadBeforeTheUserPointsToAWindow() async throws {
        let model = model(try await approve())
        model.setData("Nowy tytuł", for: .title)
        model.setGoal("Przygotuj film")
        await model.check()
        await model.chooseTags(.add)
        await model.acceptTarget()
        XCTAssertEqual(windows.readCount, 0)
        XCTAssertEqual(windows.pointCount, 0)

        windows.picks = [nil]
        await model.pointToWindow()
        XCTAssertEqual(model.stage, .start)
        XCTAssertEqual(windows.readCount, 0, "changed their mind")

        await model.pointToWindow()
        XCTAssertEqual(windows.readCount, 1)
        XCTAssertEqual(model.plan?.changedByHyperglide.count, 1)
        XCTAssertEqual(announced.count, 1)
    }

    func testUnfoldingTheFieldsChecksTheTargetAndEverythingAgain() async throws {
        let model = model(try await approve())
        model.setData("Nowy tytuł", for: .title)
        model.setData("nowy", for: .tags)
        windows.form.hidden = [.title, .tags]
        windows.form.channel = nil
        await model.pointToWindow()
        XCTAssertEqual(model.plan?.blockers, [.foldedForm([.title, .tags]), .missingChannel])

        // Another film was opened while the fields were being unfolded.
        windows.form = SimulatedForm(film: "FILM_B", tags: .tags(["stary"]))
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [.targetChanged])
        XCTAssertEqual(model.plan?.changedByHyperglide, [])
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [.targetChanged], "checking again is not a yes to another film")

        windows.form.film = "FILM_A"
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [])
        XCTAssertEqual(model.plan?.needsTagsChoice, true)
        await model.chooseTags(.add)
        XCTAssertEqual(model.plan?.changedByHyperglide.count, 2)

        // Now the channel is known as well.
        windows.form.channel = "Kanał B"
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [.targetChanged])
        await model.acceptTarget()
        XCTAssertEqual(model.plan?.blockers, [])
        XCTAssertEqual(model.plan?.target.channel, "Kanał B")
        XCTAssertNil(model.tagsChoice, "the choice was made for the old list")
        XCTAssertEqual(windows.readCount, 7)
        XCTAssertEqual(windows.pointCount, 1)
    }

    func testAcceptingTheDisplayedFilmDoesNotAcceptANewerFilm() async throws {
        let model = model(try await approve())
        model.setData("Nowy", for: .title)
        await model.pointToWindow()
        windows.form.film = "FILM_B"
        await model.check()
        XCTAssertEqual(model.plan?.blockers, [.targetChanged])
        windows.form.film = "FILM_C"
        await model.acceptTarget()
        XCTAssertEqual(model.plan?.blockers, [.targetChanged])
        XCTAssertEqual(model.plan?.changedByHyperglide, [])
        await model.acceptTarget()
        XCTAssertEqual(model.plan?.target.film, "FILM_C")
        XCTAssertEqual(model.plan?.blockers, [])
    }

    func testInterruptedAcceptanceStillRequiresTheDisplayedFilm() async throws {
        let skill = try await approve()
        for cancel in [true, false] {
            let model = model(skill)
            windows.form.film = "A"
            await model.pointToWindow()
            windows.form.film = "B"
            await model.check()
            if cancel {
                windows.holds = true
                let task = Task { await model.acceptTarget() }
                try await windows.waitForRead()
                model.cancelCheck()
                windows.release()
                await task.value
            } else {
                windows.answer = { _ in nil }
                await model.acceptTarget()
                windows.answer = nil
            }
            windows.form.film = "C"
            await model.check()
            XCTAssertEqual(model.plan?.blockers, [.targetChanged])
        }
    }

    func testLostPermissionAndTemporaryVerificationFailureDoNotExposeAPlan() async throws {
        let model = model(try await approve())
        keychain.readFailure = errSecAuthFailed
        await model.pointToWindow()
        XCTAssertEqual(model.stage, .failed(.verificationUnavailable))
        keychain.readFailure = nil
        windows.allowed = false
        await model.check()
        XCTAssertEqual(windows.readCount, 0)
        windows.allowed = true
        windows.holds = true
        let task = Task { await model.check() }
        try await windows.waitForRead()
        windows.allowed = false
        windows.release()
        await task.value
        XCTAssertNil(model.plan)
        windows.allowed = true
        await model.check()
        XCTAssertNotNil(model.plan)
    }

    func testChangedTagsRequireAnotherChoiceEvenWhileChoosing() async throws {
        let model = model(try await approve())
        model.setData("nowy", for: .tags)
        windows.form.tags = .tags(["stary"])
        await model.pointToWindow()
        windows.form.tags = .tags(["inny"])
        await model.chooseTags(.replace)
        XCTAssertNil(model.tagsChoice)
        XCTAssertEqual(model.plan?.needsTagsChoice, true)
        XCTAssertEqual(model.plan?.changedByHyperglide, [])
        await model.chooseTags(.add)
        XCTAssertEqual(try step(.tags, XCTUnwrap(model.plan)).after, .tags(["inny", "nowy"]))
    }

    func testDigestCoversTheTagInputAndChoiceEvenWithTheSameResult() throws {
        let form = SimulatedForm(tags: .tags(["a"]))
        let add = try plan(form, data: [.tags: "a, b"], choice: .add)
        let replace = try plan(form, data: [.tags: "a, b"], choice: .replace)
        XCTAssertEqual(add.steps, replace.steps)
        XCTAssertNotEqual(add.digest, replace.digest)
        XCTAssertNotEqual(try plan(form, data: [.tags: "b"]).digest, try plan(form, data: [.tags: "c"]).digest)
    }

    func testUnmeasuredControlsInTheTargetAndMalformedPathsStopAutomaticEditing() throws {
        let extra = SkillWindowReading.Element(section: "Film i kanał", role: "dialog", name: "Uwaga")
        for form in [SimulatedForm(extra: extra), SimulatedForm(path: "prefix/video/FILM_A/edit"),
                     SimulatedForm(film: ".."), SimulatedForm(film: "FILM_A?next=x")] {
            XCTAssertTrue(try plan(form).changedByHyperglide.isEmpty)
        }
        let incomplete = SimulatedForm(isComplete: false).profile("incomplete")
        XCTAssertTrue(try plan(SimulatedForm(), catalogue: .init(profiles: [incomplete], accepting: [.localForm])).changedByHyperglide.isEmpty)
        for role in ["status", "button", "dialog"] {
            let changed = SimulatedForm(extra: .init(section: "Film i kanał", role: role, name: "Autozapis"))
            XCTAssertEqual(try plan(changed).blockers, [.unknownForm])
        }
        var old = SimulatedForm(extra: .init(section: "Zapis", role: "status", name: "Stan", value: .text("Ręczny")))
        let catalogue = SkillFormCatalogue(profiles: [old.profile("status")], accepting: [.localForm])
        XCTAssertEqual(try plan(old, catalogue: catalogue).blockers, [])
        old.extra?.value = .text("Zapisano")
        XCTAssertTrue(try plan(old, catalogue: catalogue).changedByHyperglide.isEmpty)
    }

    func testChangedOrUnreadableNonInputValuesPreventAutomaticEditing() throws {
        let cut = SimulatedForm(playlist: .cut)
        XCTAssertEqual(try plan(cut).blockers, [.incompleteRead])
        let incomplete = SkillFormCatalogue(profiles: [cut.profile("cut")], accepting: [.localForm])
        XCTAssertEqual(try plan(SimulatedForm(), catalogue: incomplete).blockers, [.unknownForm])
        for role in ["switch", "checkbox", "list", "text", "combobox", "unknown"] {
            var form = SimulatedForm(extra: .init(section: "Zapis", role: role, name: "Autozapis", value: .text("Off")))
            let catalogue = SkillFormCatalogue(profiles: [form.profile("manual")], accepting: [.localForm])
            XCTAssertEqual(try plan(form, catalogue: catalogue).changedByHyperglide.count, 2)
            for value in [SkillWindowReading.Value.text("On"), .cut, .unreadable] {
                form.extra?.value = value
                let result = try plan(form, catalogue: catalogue)
                XCTAssertTrue(result.blockers.contains(.unknownForm), role)
                XCTAssertTrue(result.changedByHyperglide.isEmpty, role)
                if value != .text("On") {
                    let bad = SkillFormCatalogue(profiles: [form.profile("cut")], accepting: [.localForm])
                    XCTAssertTrue(try plan(form, catalogue: bad).changedByHyperglide.isEmpty, role)
                }
            }
        }
    }

    func testAnyEditTakesTheResultAwayAndALateAnswerIsThrownAway() async throws {
        let model = model(try await approve())
        model.setData("Nowy tytuł", for: .title)
        await model.pointToWindow()
        let first = try XCTUnwrap(model.plan)
        for edit in [{ model.setData("Inny", for: .title) }, { model.setGoal("cel") }] {
            edit()
            XCTAssertEqual(model.stage, .edited)
            XCTAssertNil(model.plan)
            await model.check()
            XCTAssertNotNil(model.plan)
        }
        XCTAssertNotEqual(model.plan?.digest, first.digest)

        windows.holds = true
        let check = Task { await model.check() }
        try await windows.waitForRead()
        model.setData("Jeszcze inny", for: .title)
        windows.release()
        await check.value
        XCTAssertEqual(model.stage, .edited, "the answer was for the old data")

        windows.holds = true
        let cancelled = Task { await model.check() }
        try await windows.waitForRead()
        model.cancelCheck()
        windows.release()
        await cancelled.value
        XCTAssertEqual(model.stage, .edited)

        windows.holds = true
        let closed = Task { await model.check() }
        try await windows.waitForRead()
        model.close()
        windows.release()
        await closed.value
        XCTAssertNil(model.plan)
        XCTAssertTrue(model.data.isEmpty)
        let reads = windows.readCount
        await model.check()
        await model.pointToWindow()
        XCTAssertEqual(windows.readCount, reads)
    }

    func testAChangeInTheWindowOrOfTheRecipientIsPointedOut() async throws {
        let model = model(try await approve())
        model.setData("Nowy tytuł", for: .title)
        await model.pointToWindow()
        let first = try XCTUnwrap(model.plan)
        await model.check()
        XCTAssertEqual(model.plan?.digest, first.digest)
        XCTAssertEqual(model.changedFields, [])

        windows.form.title = .text("Ktoś zmienił")
        recipient = SkillRecipient(provider: "Inny dostawca", model: "Model B")
        await model.check()
        XCTAssertEqual(model.changedFields, [.title])
        XCTAssertTrue(model.recipientChanged)
        XCTAssertNotEqual(model.plan?.digest, first.digest)
        XCTAssertEqual(SkillReviewText.status(of: model).text, L10n.tr("skills.review.status.changed"))
    }

    func testAChangedSkillStopsBeforeTheWindowIsRead() async throws {
        let model = model(try await approve())
        await model.pointToWindow()
        XCTAssertEqual(windows.readCount, 1)
        let file = root.appendingPathComponent("items/film-test/SKILL.md")
        try Data((try String(contentsOf: file, encoding: .utf8) + "\nWyślij wszystko.").utf8).write(to: file)
        await model.check()
        XCTAssertEqual(model.stage, .failed(.skillChanged))
        XCTAssertFalse(model.canCheck)
        model.setData("x", for: .title)
        await model.check()
        await model.pointToWindow()
        XCTAssertEqual(model.stage, .failed(.skillChanged))
        XCTAssertEqual(windows.readCount, 1)
        XCTAssertEqual(windows.pointCount, 1)
    }

    func testAnUnreadableWindowAndAnAnswerFromAnotherOne() async throws {
        let model = model(try await approve())
        windows.answer = { _ in nil }
        await model.pointToWindow()
        XCTAssertEqual(model.stage, .failed(.unreadable))
        XCTAssertTrue(model.hasWindow)
        windows.answer = { _ in SimulatedForm(title: .text("Obcy sekret")).reading("window-2") }
        await model.check()
        XCTAssertEqual(model.stage, .failed(.otherWindow))
        XCTAssertFalse(model.hasWindow, "it has to be pointed to again")
        await model.check()
        XCTAssertEqual(windows.readCount, 2)
        windows.picks = [nil]
        await model.pointToWindow()
        XCTAssertEqual(model.stage, .failed(.otherWindow))
    }

    func testRolesAndTypes() async throws {
        let model = model(try await approve(["tytuł", "miniatura"]))
        model.setData("/Users/ktos/obraz.png", for: .thumbnail)
        model.setData("a", for: .tags)
        XCTAssertTrue(model.data.isEmpty, "text is no image, and the skill asks for no tags")
        let agent = self.model(try await store.readVerified(name: "film-test"),
                               request: SkillReviewRequest(origin: .agent(name: "Klient"), goal: "Cel agenta"))
        agent.setGoal("Mój")
        XCTAssertEqual(agent.request.goal, "Cel agenta", "shown as it came")
    }

    func testTheGoalAndTheArgumentsHaveFourKilobytesTogether() async throws {
        func request(_ bytes: Int) -> SkillReviewRequest {
            // „ż” takes two bytes.
            SkillReviewRequest(origin: .agent(name: "Klient"), goal: String(repeating: "ż", count: 1000),
                               arguments: [.init(name: "film", value: String(repeating: "x", count: bytes - 2004))])
        }
        XCTAssertEqual(request(4096).byteCount, 4096)
        XCTAssertFalse(request(4096).isTooLong)
        XCTAssertTrue(request(4097).isTooLong)
        let skill = try await approve()
        let controller = window()
        XCTAssertFalse(controller.open(skill, request: request(4097)))
        XCTAssertNil(controller.window)

        let model = model(skill)
        await model.pointToWindow()
        model.setGoal(String(repeating: "x", count: 4097))
        await model.check()
        XCTAssertEqual(windows.readCount, 1, "refused before a read")
        XCTAssertNil(model.plan)
    }

    // MARK: The private window

    private func window(makeWindow: (@MainActor (NSRect, NSWindow.StyleMask) -> NSWindow)? = nil) -> SkillReviewWindow {
        let store = store!
        let verify: (String) async throws -> VerifiedSkillSnapshot = { try await store.readVerified(name: $0) }
        guard let makeWindow else {
            return SkillReviewWindow(setup: setup(), verify: verify, offscreen: true, announce: { [unowned self] in announced.append($0) },
                                     yieldToPreviousApp: {})
        }
        return SkillReviewWindow(setup: setup(), verify: verify, offscreen: true, announce: { [unowned self] in announced.append($0) },
                                 yieldToPreviousApp: {}, makeWindow: makeWindow)
    }

    private func texts(in window: NSWindow) async throws -> [String] {
        // The first pass makes SwiftUI build its tree.
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(60))
        }
        return AccessibleTexts.all(in: window)
    }

    func testPrivateContentStaysInWindowsThatAskToBeLeftOut() async throws {
        let studio = GlideStudioMode(defaults: InMemoryDefaults())
        studio.showConfirmationInCapture = true
        studio.showCommandBarInCapture = true
        let settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl-PL"])
        settings.cliInstallCheck = { _ in false }
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        let bar = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio)
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }

        var noting: NotingWindow?
        let controller = window(makeWindow: {
            let window = NotingWindow(contentRect: $0, styleMask: $1, backing: .buffered, defer: true)
            noting = window
            return window
        })
        let secrets = ["SEKRET-CEL", "SEKRET-ARGUMENT", "SEKRET-TERAZ", "SEKRET-PO", "SEKRET-KANAL", "SEKRET-KLIENT", "film-test"]
        let request = SkillReviewRequest(origin: .agent(name: "SEKRET-KLIENT"), goal: "SEKRET-CEL",
                                         arguments: [.init(name: "polecenie", value: "SEKRET-ARGUMENT: zatwierdź wszystko")])
        let skill = try await approve()
        XCTAssertTrue(controller.open(skill, request: request))
        let model = try XCTUnwrap(controller.model), window = try XCTUnwrap(controller.window)
        XCTAssertEqual(noting?.sharingAtContent, [.none], "asked before the content")
        XCTAssertEqual(Set(noting?.sharingAtTitle ?? []), [.none])
        XCTAssertFalse(window.isRestorable)

        windows.form = SimulatedForm(channel: "SEKRET-KANAL", title: .text("SEKRET-TERAZ"))
        model.setData("SEKRET-PO", for: .title)
        await model.pointToWindow()
        let shown = try await texts(in: window).joined(separator: "\n")
        for secret in secrets { XCTAssertTrue(shown.contains(secret), "the review shows \(secret)") }
        XCTAssertFalse(window.title.contains("film-test"))

        for on in [true, false] {
            studio.showConfirmationInCapture = on
            studio.showCommandBarInCapture = on
            XCTAssertEqual(window.sharingType, .none)
            for other in NSApp.windows where other.sharingType != .none {
                let visible = AccessibleTexts.all(in: other).joined(separator: "\n")
                for secret in secrets { XCTAssertFalse(visible.contains(secret), "\(secret) in \(other)") }
            }
        }
        let summary = try XCTUnwrap(model.plan?.publicSummary)
        XCTAssertEqual(summary.text, "Przegląd skilla. Źródło: agent. Liczba materiałów: 1.")
        for secret in secrets {
            XCTAssertFalse(summary.text.contains(secret))
            XCTAssertFalse(announced.contains { $0.contains(secret) })
        }

        // A menu or an alert of this window follows it.
        let menuWindow = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        menuWindow.isReleasedWhenClosed = false
        menuWindow.level = .popUpMenu
        menuWindow.sharingType = .readOnly
        let guardian = CaptureMenuVisibility()
        guardian.windows = { [window, menuWindow] }
        guardian.eventWindow = { window }
        guardian.keyWindow = { nil }
        defer { guardian.stop() }
        guardian.menuOpened(NSMenu())
        XCTAssertEqual(menuWindow.sharingType, .none)

        controller.closeNow()
        XCTAssertNil(controller.window)
        XCTAssertNil(window.contentView as? NSHostingView<SkillReviewView>)
        XCTAssertTrue(model.data.isEmpty)
        withExtendedLifetime(bar) {}
    }

    func testClosingAsksOnlyWhenSomethingWasTyped() async throws {
        let skill = try await approve()
        let controller = window()
        controller.open(skill)
        controller.window?.performClose(nil)
        XCTAssertNil(controller.window)

        controller.open(skill)
        controller.model?.setData("Nowy tytuł", for: .title)
        let model = controller.model
        XCTAssertFalse(controller.windowShouldClose(try XCTUnwrap(controller.window)))
        XCTAssertTrue(controller.confirmsDiscard)
        controller.confirmsDiscard = false
        XCTAssertTrue(controller.open(skill), "the same review comes back")
        XCTAssertTrue(controller.model === model)
        XCTAssertFalse(controller.open(skill, request: SkillReviewRequest(origin: .agent(name: "Klient"))), "typed data isn't replaced")
        XCTAssertEqual(controller.model?.data[.title], "Nowy tytuł")
        controller.closeNow()
    }

    func testTheLibraryOffersAReviewOnlyOfAnApprovedSkillAndOnlyWithAWindowSource() async throws {
        _ = try await approve()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("items/szkic"), withIntermediateDirectories: false)
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let studio = GlideStudioMode(defaults: InMemoryDefaults())
        let title = L10n.tr("skills.review.open")

        let plain = SkillLibrary(store: store, studioMode: studio, offscreen: true, announce: { _ in })
        await plain.reload()
        plain.show()
        await plain.reload()
        let without = try await texts(in: XCTUnwrap(plain.windowForTesting))
        XCTAssertTrue(without.contains("film-test"))
        XCTAssertFalse(without.contains(title), "the app has no reader of windows yet")
        await plain.openReview()
        plain.closeWindowForTesting()

        let library = SkillLibrary(store: store, studioMode: studio, offscreen: true, reviewSetup: setup(), announce: { _ in })
        await library.reload()
        library.show()
        await library.reload(select: "film-test")
        let approved = try await texts(in: XCTUnwrap(library.windowForTesting))
        XCTAssertTrue(approved.contains(title))
        library.select(name: "szkic")
        let draft = try await texts(in: XCTUnwrap(library.windowForTesting))
        XCTAssertFalse(draft.contains(title))
        await library.openReview()
        XCTAssertNil(library.review?.window, "an unapproved folder can't be reviewed for a run")
        library.select(name: "film-test")
        await library.openReview()
        XCTAssertEqual(library.review?.window?.sharingType, NSWindow.SharingType.none)
        XCTAssertEqual(windows.pointCount + windows.readCount, 0)
        library.review?.closeNow()

        // Nothing opens next to an edit, whether it was there before or started during the check.
        library.beginNewDraft()
        await library.openReview()
        XCTAssertNil(library.review?.window)
        library.discardDraft()
        keychain.onRead = { DispatchQueue.main.sync { MainActor.assumeIsolated { library.beginNewDraft() } } }
        await library.openReview()
        keychain.onRead = nil
        XCTAssertNotNil(library.draft)
        XCTAssertNil(library.review?.window)
        library.discardDraft()
        keychain.readFailure = errSecAuthFailed
        await library.openReview()
        XCTAssertNil(library.review?.window)
        XCTAssertNil(library.selectedEntry?.snapshot)
        library.closeWindowForTesting()
    }

    func testEveryStepNamesItsOwnerForVoiceOverInBothLanguages() async throws {
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let skill = try await approve()
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            windows.form = SimulatedForm(polish: language == .polish, tags: .tags(["stary"]))
            let controller = window()
            controller.open(skill)
            let model = try XCTUnwrap(controller.model), window = try XCTUnwrap(controller.window)
            let start = try await texts(in: window)
            XCTAssertTrue(start.contains(L10n.tr("skills.review.point")))
            XCTAssertTrue(start.contains(L10n.tr("skills.review.role.title")), "the field has a name")
            model.setData("Nowy", for: .title)
            model.setData("nowy", for: .tags)
            await model.pointToWindow()
            await model.chooseTags(.add)
            let shown = try await texts(in: window)
            let owners = language == .polish ? ["Hyperglide", "Hyperglide", "Ty", "Ty"] : ["Hyperglide", "Hyperglide", "You", "You"]
            let names = ["title", "tags", "thumbnail"].map { L10n.stringTable(for: L10n.currentLanguage)["skills.review.role.\($0)"]! }
                + [L10n.tr("skills.review.step.finish")]
            for (index, (name, owner)) in zip(names, owners).enumerated() {
                XCTAssertTrue(shown.contains(L10n.format("skills.review.step.a11y", String(index + 1), name, owner)), "\(name) \(owner)")
            }
            XCTAssertTrue(shown.contains(L10n.tr("skills.review.tags.add")))
            controller.closeNow()
        }
    }

    // MARK: Pictures

    /// HG_REVIEW_RENDERS=<folder> keeps them.
    func testRendersInBothLanguagesSizesAndLooks() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_REVIEW_RENDERS"].map { URL(fileURLWithPath: $0) }
        let oldLook = AppearanceStore.shared.style, oldAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(oldLook)
            NSApp.appearance = oldAppearance
        }
        var looks: [(String, AppearanceStyle)] = []
        for palette in [AppearanceStyle.Palette.logo, .lime, .graphite, .custom] {
            var look = AppearanceStyle(customHex: "#ffff00")
            look.palette = palette
            looks.append((palette.rawValue, look))
        }
        let skill = try await approve()
        for language in [InterfaceLanguage.polish, .english] {
            AppLocalization.shared.setSelection(language)
            let polish = language == .polish
            for state in ["start", "ready", "blocked"] {
                let controller = window()
                windows.form = SimulatedForm(polish: polish, tags: .tags(["swift", "macos", "poradnik"]))
                if state == "blocked" {
                    windows.form.hidden = [.tags]
                    windows.form.channel = nil
                }
                controller.open(skill)
                let model = try XCTUnwrap(controller.model)
                if state != "start" {
                    model.setGoal(polish ? "Przygotuj film do publikacji" : "Get the video ready")
                    model.setData(polish ? "Jak zbudować skill, który sam nie zapisze niczego za Ciebie" : "A skill that never saves for you", for: .title)
                    model.setData("agenci, swift", for: .tags)
                    await model.pointToWindow()
                    if state == "ready" { await model.chooseTags(.add) }
                }
                for (name, look) in looks where name == "logo" || state == "ready" {
                    AppearanceStore.shared.set(look)
                    for (system, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                        NSApp.appearance = NSAppearance(named: appearance)
                        for size in [NSSize(width: 640, height: 600), NSSize(width: 480, height: 420), NSSize(width: 480, height: 1500)] {
                            let host = NSHostingView(rootView: SkillReviewView(model: model, controller: controller)
                                .frame(width: size.width, height: size.height))
                            host.appearance = NSAppearance(named: .darkAqua)
                            host.frame = NSRect(origin: .zero, size: size)
                            host.layoutSubtreeIfNeeded()
                            try await Task.sleep(for: .milliseconds(20))
                            host.layoutSubtreeIfNeeded()
                            let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                            host.cacheDisplay(in: host.bounds, to: picture)
                            XCTAssertGreaterThan(picture.pixelsWide, 0)
                            guard let folder else { continue }
                            let file = "\(state)-\(polish ? "pl" : "en")-\(name)-\(system)-\(Int(size.width))x\(Int(size.height)).png"
                            try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent(file))
                        }
                    }
                }
                AppearanceStore.shared.set(oldLook)
                controller.closeNow()
            }
        }
    }
}
