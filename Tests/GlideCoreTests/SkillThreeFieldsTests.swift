import XCTest
@testable import GlideCore

/// Tickets 15 and 16 together: the title, the tags and then the thumbnail, in one run on a made-up form.
@MainActor
final class SkillThreeFieldsTests: XCTestCase {
    private typealias Element = SkillWindowReading.Element
    private static let bytes = Data("SEKRET-BAJTY".utf8)
    private static let page = SkillPageSource(scheme: "https", host: "form.example")

    private var stage = ValuesStage()
    private var catalogue = ValuesStage.catalogue(picture: true)
    private var record = SkillImageRecord(format: .png, width: 1280, height: 720, data: SkillThreeFieldsTests.bytes)
    private var sessions: [ScriptedSession] = []
    private var systems: [String] = []
    private var sheet = SkillFileSheet.Look.none
    /// What the choice does to the form.
    private var onChoose: () -> SkillFileAnswer = { .given }
    private var holdsChoice = false
    private var held: CheckedContinuation<Void, Never>?
    private var given = 0
    private var copies = 0
    private var discards = 0

    override func setUp() async throws {
        try await super.setUp()
        reset()
    }

    private func reset(polish: Bool = true) {
        stage = ValuesStage()
        stage.polish = polish
        stage.hasThumbnail = true
        (sessions, systems, sheet, holdsChoice, given, copies, discards) = ([], [], .none, false, 0, 0, 0)
        stage.onThumbnail = { [unowned self] in
            sheet = .open(SkillFileSheet(id: "sheet-1", owner: .sameProcess, parentWindow: "window-1", source: Self.page, path: "/video/FILM_A/edit",
                                         picksOneFile: true, followsPress: true, isOnlyOne: true, isInFront: true))
        }
        onChoose = { [unowned self] in
            take()
            return .given
        }
    }

    /// As the page does: the sheet closes, the picture shows, and Save is on.
    private func take() {
        sheet = .none
        (stage.isChosen, stage.isUnsaved) = (true, true)
    }

    private var attach: String { "attach thumbnail \(record.id.uuidString.lowercased())" }

    private func plan(_ data: [SkillFieldRole: String] = [.title: "SEKRET-NOWY", .tags: "a, SEKRET-F"], _ choice: SkillTagsChoice? = .add) throws -> SkillReviewPlan {
        let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["miniatura", "tytuł", "tagi"]), approvedAt: Date(timeIntervalSince1970: 0))
        return SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: SkillRecipient(provider: "p", model: "m"), reading: stage.reading(), bound: nil,
                               data: data, tagsChoice: choice, catalogue: catalogue, image: record, givesFiles: true)
    }

    private func makeRun(_ replies: [[String]], _ plan: SkillReviewPlan? = nil) throws -> SkillRun {
        var replies = replies
        let files = SkillFileGiver(prepare: { [unowned self] _ in copies += 1; return true }, isIntact: { true }, discard: { [unowned self] in discards += 1 },
                                   sheet: { [unowned self] in sheet }, mayGive: { true }, choose: { [unowned self] _ in
            given += 1
            let answer = onChoose()
            if holdsChoice {
                holdsChoice = false
                await withCheckedContinuation { held = $0 }
            }
            return answer
        })
        let run = SkillRun(plan: try plan ?? self.plan(), document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWypełnij pola."),
                           catalogue: catalogue, window: stage.window(), files: files, recipient: { SkillRecipient(provider: "p", model: "m") },
                           makeSession: { [unowned self] _, system in
            let session = ScriptedSession((replies.isEmpty ? [] : replies.removeFirst()) + Array(repeating: "done", count: 3))
            sessions.append(session)
            systems.append(system)
            return session
        }, sleep: { _ in })
        run.stopsIfItHangs { [weak self] in self?.letGo() }
        return run
    }

    private func letGo() {
        held?.resume()
        held = nil
    }

    private func until(_ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    // MARK: The whole way

    func testTheValuesGoInFirstAndThenThePicture() async throws {
        for polish in [true, false] {
            for isOneReply in [true, false] {
                reset(polish: polish)
                let plan = try plan()
                XCTAssertTrue(plan.canStart)
                XCTAssertEqual(plan.materials.map(\.role), [.title, .tags], "a picture is no value")
                XCTAssertEqual(plan.materials.map(\.number), [3, 4], "and takes no number, wherever it stands")
                XCTAssertEqual(plan.attachment, record)
                let run = try makeRun([isOneReply ? ["put title #3\nput tags #4\n\(attach)\nkey cmd+s"] : ["put title #3\nlook", "put tags #4", attach]], plan)
                await run.start()
                XCTAssertEqual(run.ending, .fileChosen)
                XCTAssertEqual(run.file, .chosen)
                XCTAssertEqual(stage.title, "SEKRET-NOWY")
                XCTAssertEqual(stage.tags, ValuesStage.old + ["SEKRET-F"])
                XCTAssertEqual(run.fields.map(\.isDone), [true, true])
                XCTAssertEqual(run.unfilled, [])
                XCTAssertEqual(stage.presses, [polish ? "Miniatura" : "Thumbnail"], "never Save")
                XCTAssertEqual([given, copies, discards, stage.releases], [1, 1, 0, 1])
                let sent = sessions[0].sent
                XCTAssertTrue(sent[0].contains("picture, after the values: thumbnail \(record.id.uuidString.lowercased())"), sent[0])
                if !isOneReply { XCTAssertTrue(sent[2].contains("values to put in: none") && sent[2].contains("picture now: thumbnail "), sent[2]) }
                for secret in ["SEKRET", record.digest, "FILM_A", "Kanał A", "form.example", "sheet"] { XCTAssertFalse(sent.joined().contains(secret), secret) }
                XCTAssertEqual(systems, [SkillRunPrompt.system(fills: true, givesFile: true)])
                XCTAssertTrue(systems[0].contains("\nput title #4 ") && systems[0].contains("\nattach thumbnail ID "))
            }
        }
    }

    /// The model doesn't decide about the order, the role or the number.
    func testAPictureBeforeTheValuesOrInTheirPlaceIsRefused() async throws {
        let id = record.id.uuidString.lowercased()
        let cases: [(String, SkillRunRefusal, Int)] = [
            (attach, .valuesFirst, 0), ("put title #3\n\(attach)\nput tags #4", .valuesFirst, 1), ("put tags #4\n\(attach)", .valuesFirst, 1),
            ("put thumbnail #5", .unknownValue, 0), ("put thumbnail #3", .unknownValue, 0), ("put thumbnail \(id)", .unknownValue, 0),
            ("put title \(id)", .unknownValue, 0), ("put title #4", .unknownValue, 0), ("put title #3 /tmp/SEKRET.png", .unknownValue, 0),
            ("attach title \(id)", .unreadable, 0), ("attach thumbnail #3", .unknownMaterial, 0), ("attach  thumbnail \(id)", .unreadable, 0),
        ]
        for (reply, refusal, edits) in cases {
            reset()
            let run = try makeRun([[reply]])
            await run.start()
            XCTAssertEqual(run.ending, .refused(refusal), reply)
            XCTAssertEqual(stage.edits.count, edits, reply)
            XCTAssertEqual([given, copies, stage.presses.count], [0, 0, 0], reply)
            XCTAssertNil(run.file, reply)
        }
        // A field that already holds its value isn't waited for.
        reset()
        let run = try makeRun([[attach]], try plan([.title: "SEKRET-STARY"], nil))
        await run.start()
        XCTAssertEqual(run.ending, .fileChosen)
        XCTAssertEqual(stage.edits, [])
    }

    // MARK: What the form does meanwhile

    func testAnyOtherChangeAroundTheFileStopsAndTakesNothingBack() async throws {
        let changes: [(String, (ValuesStage) -> Void)] = [
            ("a silent save", { $0.isUnsaved = false }), ("a sign of saving", { $0.status = "Zapisano" }), ("a short sign", { $0.passed = [$0.savingSign] }),
            ("a gap in the watch", { $0.passed = nil }), ("the title went back", { $0.title = "SEKRET-STARY" }), ("a tag is gone", { $0.tags.removeLast() }),
            ("another list", { $0.listed = ["x"] }), ("the counter", { $0.counter = "3/100" }), ("another film", { $0.film = "FILM_B" }),
            ("another channel", { $0.channel = "Kanał B" }), ("a second title", { $0.extra = Element(section: "Dane", role: "textbox", type: "text", name: "Tytuł", value: .text("")) }),
        ]
        for (name, change) in changes {
            reset()
            onChoose = { [unowned self] in
                take()
                change(stage)
                return .given
            }
            let run = try makeRun([["put title #3\nput tags #4\n\(attach)"]])
            await run.start()
            XCTAssertEqual(run.ending, .windowChanged, name)
            XCTAssertEqual(run.file, .given, name)
            XCTAssertEqual(run.fields.map(\.isConfirmed), [false, false], "\(name): nobody knows what was saved")
            XCTAssertEqual([given, stage.edits.count, stage.presses.count, discards], [1, 2, 1, 0], "\(name): nothing is repeated, and the copy stays")

            // The same right before the file.
            reset()
            stage.onRead = { [unowned self] _ in if copies == 1, given == 0 { change(stage) } }
            let early = try makeRun([["put title #3\nput tags #4\n\(attach)"]])
            await early.start()
            XCTAssertEqual(early.ending, .windowChanged, "\(name), before")
            XCTAssertEqual([given, stage.presses.count], [0, 0], name)
            XCTAssertGreaterThan(discards, 0, name)
        }
    }

    func testAnUnclearFileSaysNothingAgainstTheValuesThatWereChecked() async throws {
        let answers: [(SkillFileAnswer, SkillFileProgress)] = [(.unknown, .tried), (.given, .given)]
        for (answer, progress) in answers {
            reset()
            onChoose = { [unowned self] in
                sheet = .none
                return answer
            }
            let run = try makeRun([["put title #3\nput tags #4\n\(attach)"]])
            await run.start()
            XCTAssertEqual(run.ending, .notConfirmed)
            XCTAssertEqual(run.file, progress)
            XCTAssertEqual(run.fields.map(\.isDone), [true, true])
            XCTAssertEqual(run.unfilled, [])
        }
        reset()
        stage.onThumbnail = nil
        let run = try makeRun([["put title #3\nput tags #4\n\(attach)"]])
        await run.start()
        XCTAssertEqual(run.ending, .sheetUnknown)
        XCTAssertEqual(run.fields.map(\.isDone), [true, true])
        XCTAssertEqual(given, 0)
    }

    func testAPauseBeforeTheFileGoesOnAndOneDuringItIsNeverConfirmed() async throws {
        // Between the title and the tags. The title isn't put in again.
        var form = stage
        form.holdsChange = true
        var run = try makeRun([["put title #3\nput tags #4\n\(attach)"], ["put tags #4\n\(attach)"]])
        var task = Task { [run] in await run.start() }
        try await until { form.isHeld }
        run.pause()
        form.letGo()
        await task.value
        await run.resume(isInFront: true)
        XCTAssertEqual(run.ending, .fileChosen)
        XCTAssertEqual(form.edits.count, 2)
        XCTAssertTrue(sessions[1].sent[0].contains("values already in: title #3"), sessions[1].sent[0])

        reset()
        form = stage
        holdsChoice = true
        run = try makeRun([["put title #3\nput tags #4\n\(attach)"]])
        task = Task { [run] in await run.start() }
        try await until { [unowned self] in held != nil }
        run.pause()
        letGo()
        await task.value
        await run.resume(isInFront: true)
        XCTAssertEqual(run.ending, .notConfirmed)
        XCTAssertEqual(run.file, .given)
        XCTAssertEqual([given, form.edits.count, sessions.count], [1, 2, 1])
        XCTAssertEqual(run.fields.map(\.isDone), [true, true])
    }

    // MARK: What was measured

    func testAFormThatShowsNoFileOrWasMeasuredOtherwiseLeavesThePictureToTheUser() throws {
        func reason() throws -> SkillReviewPlan.Reason? { try plan().steps.first { $0.subject == .field(.thumbnail) }?.reason }
        XCTAssertEqual(try reason(), .givesFile)
        // Save goes on after any edit, so by itself it is no sign of a file.
        catalogue = ValuesStage.catalogue(picture: true, showsFile: false)
        XCTAssertEqual(try reason(), .pickFile)
        // Measured with Save on, and nobody said why.
        catalogue = ValuesStage.catalogue(picture: true, isDeclared: false)
        XCTAssertEqual(try reason(), .pickFile)
        XCTAssertEqual(try plan().materials.map(\.role), [.title, .tags], "the values don't depend on it")

        // A form that shows a file and has nothing left to save is a form that saved.
        catalogue = ValuesStage.catalogue(picture: true)
        stage.isChosen = true
        XCTAssertEqual(try plan().blockers, [.unknownForm])
        stage.isUnsaved = true
        XCTAssertEqual(try plan().blockers, [])
        XCTAssertEqual(try reason(), .pickFile, "it already holds one")
    }
}
