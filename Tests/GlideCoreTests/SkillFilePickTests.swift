import XCTest
@testable import GlideCore

/// A made-up form with a thumbnail button, its file sheet and one private copy. Everything is counted, and nothing is on a disk.
@MainActor
private final class FileStage {
    static let source = SkillPageSource(scheme: "https", host: "form.example")
    static let bytes = Data("SEKRET-BAJTY".utf8)

    var polish = true
    var isMore = false
    var film = "FILM_A"
    var isChosen = false
    var status = ""
    var allowed = true
    var stays = true
    /// A form that isn't there, to see what the plan does without it.
    var hasSheetProfile = true
    let record = SkillImageRecord(format: .png, width: 1280, height: 720, data: FileStage.bytes)

    var sheet = SkillFileSheet.Look.none
    var opens: SkillFileSheet.Look = .open(FileStage.good)
    /// What choosing does. By default the sheet closes and the form shows a file.
    var onChoose: (FileStage) -> Bool = { $0.sheet = .none; $0.isChosen = true; return true }
    var onSheet: (Int) -> Void = { _ in }
    var onCheck: (Int) -> Void = { _ in }
    /// While the Shelf is read.
    var onMaterials: () -> Void = {}
    var hasCopy = true
    var mayGive = true
    /// The copy is held back at the last moment, so the sheet never sees it.
    var withholds = false
    var isIntact = true
    var passed: [SkillWindowReading.Element]? = []
    /// The step that waits for the test.
    var holds = ""
    private var held: CheckedContinuation<Void, Never>?
    var isHeld: Bool { held != nil }

    private(set) var log: [String] = []
    private(set) var presses: [String] = []
    private(set) var reads = 0
    private(set) var readsWithSheet = 0
    private(set) var looks = 0
    private(set) var checks = 0
    private(set) var discards = 0
    private(set) var given: [String] = []
    private(set) var releases = 0

    static let good = SkillFileSheet(id: "sheet-1", owner: .verifiedSystemService, parentWindow: "window-1", source: source,
                                     path: "/video/FILM_A/edit", picksOneFile: true, followsPress: true, isOnlyOne: true, isInFront: true)

    func word(_ pl: String, _ en: String) -> String { polish ? pl : en }
    var button: String { word("Miniatura", "Thumbnail") }

    func reading() -> SkillWindowReading {
        let around = word("Film i kanał", "Video and channel"), views = word("Widoki", "Views"), data = word("Dane", "Data")
        var elements: [SkillWindowReading.Element] = [
            .init(section: around, role: "note", name: word("Identyfikator filmu", "Video ID"), value: .text(film)),
            .init(section: around, role: "note", name: word("Kanał", "Channel"), value: .text("Kanał A")),
            .init(section: views, role: "tab", name: word("Szczegóły", "Details")),
            .init(section: views, role: "tab", name: word("Więcej opcji", "More options")),
            .init(section: word("Zapis", "Saving"), role: "button", name: word("Zapisz", "Save"), isEnabled: isChosen),
            .init(section: word("Zapis", "Saving"), role: "status", name: word("Stan", "Status"), value: .text(status)),
        ]
        if isMore {
            elements.append(.init(section: word("Opcje", "Options"), role: "heading", name: word("Opcje", "Options")))
        } else {
            elements.append(.init(section: data, role: "button", name: button))
            if isChosen { elements.append(.init(section: data, role: "img", name: word("Podgląd miniatury", "Thumbnail preview"))) }
        }
        return SkillWindowReading(windowIdentity: "window-1", appName: "Przeglądarka", bundleID: "test.browser", appVersion: "1", source: Self.source,
                                  path: "/video/\(film)/edit", elements: elements, passed: passed)
    }

    private func wait(_ step: String) async {
        log.append(step)
        if holds == step { await withCheckedContinuation { held = $0 } }
    }

    func letGo() {
        holds = ""
        held?.resume()
        held = nil
    }

    var window: SkillRunWindow {
        SkillRunWindow(canRead: { [unowned self] in allowed }, read: { [unowned self] in
            reads += 1
            if sheet != .none { readsWithSheet += 1 }
            return reading()
        }, press: { [unowned self] control in
            presses.append(control.name)
            if control.name == button { sheet = opens } else { isMore = control.name == word("Więcej opcji", "More options") }
            await wait("press")
            return true
        }, release: { [unowned self] in releases += 1 }, materialsStand: { [unowned self] in
            onMaterials()
            return true
        })
    }

    var files: SkillFileGiver {
        SkillFileGiver(prepare: { [unowned self] in
            XCTAssertEqual($0, record)
            await wait("prepare")
            return hasCopy
        }, isIntact: { [unowned self] in
            checks += 1
            onCheck(checks)
            return isIntact
        }, discard: { [unowned self] in discards += 1 }, sheet: { [unowned self] in
            looks += 1
            onSheet(looks)
            let look = sheet
            await wait("sheet \(looks)")
            return look
        }, mayGive: { [unowned self] in
            log.append("may give")
            return mayGive
        }, choose: { [unowned self] in
            if withholds { return .withheld }
            given.append($0)
            let isGiven = onChoose(self)
            await wait("choose")
            return isGiven ? .given : .unknown
        })
    }

    // MARK: What was measured

    private func profile(_ id: String, more: Bool = false, chosen: Bool = false, _ ways: [SkillNavigation] = [], withFile: String? = nil,
                         save: SkillFormProfile.SaveMode = .manual) -> SkillFormProfile {
        let before = (isMore, isChosen)
        defer { (isMore, isChosen) = before }
        (isMore, isChosen) = (more, chosen)
        return SkillFormProfile(
            id: id, evidence: .localForm, place: .page(Self.source, path: ["video", "{film}", "edit"]),
            target: .init(section: ["Film i kanał", "Video and channel"], film: ["Identyfikator filmu", "Video ID"], channel: ["Kanał", "Channel"]),
            fields: more ? [:] : [.thumbnail: .init(section: ["Dane", "Data"], role: "button", save: save, staysUntilSave: stays, withFile: withFile)],
            otherFieldsSave: .manual, navigation: ways, holdsFile: chosen, measured: reading())
    }

    func catalogue(save: SkillFormProfile.SaveMode = .manual, after: SkillFormProfile.SaveMode = .manual) -> SkillFormCatalogue {
        func way(_ from: String, _ to: String, _ name: String) -> SkillNavigation {
            .init(from: from, to: to, section: word("Widoki", "Views"), role: "tab", name: name)
        }
        var profiles = [profile("details", [way("details", "more", word("Więcej opcji", "More options"))], withFile: "with-file", save: save),
                        profile("more", more: true, [way("more", "details", word("Szczegóły", "Details"))])]
        if hasSheetProfile { profiles.append(profile("with-file", chosen: true, save: after)) }
        return SkillFormCatalogue(profiles: profiles, accepting: [.localForm])
    }
}

/// Ticket 16: only the approved picture, only to the sheet of the approved form, and any doubt leaves the file to the user.
@MainActor
final class SkillFilePickTests: XCTestCase {
    private var stage = FileStage()
    private var sessions: [ScriptedSession] = []
    private var systems: [String] = []
    private var recipient = SkillRecipient(provider: "p", model: "m")
    private var waits = 0

    override func setUp() async throws {
        try await super.setUp()
        reset()
    }

    private func reset() {
        stage = FileStage()
        (sessions, systems, waits) = ([], [], 0)
        recipient = SkillRecipient(provider: "p", model: "m")
    }

    private func plan(_ catalogue: SkillFormCatalogue? = nil, image: SkillImageRecord?? = .none, givesFiles: Bool = true) throws -> SkillReviewPlan {
        let skill = SkillRevisionRecord(skillName: "film-test", revision: 1, manifest: try .compute(files: [("SKILL.md", Data("x".utf8))]),
                                        assignments: SkillLocalAssignments(requiredData: ["miniatura"]), approvedAt: Date(timeIntervalSince1970: 0))
        return SkillReviewPlan(skill: skill, request: SkillReviewRequest(), recipient: recipient, reading: stage.reading(), bound: nil, data: [:],
                               tagsChoice: nil, catalogue: catalogue ?? stage.catalogue(), fillsFields: false, image: image ?? stage.record, givesFiles: givesFiles)
    }

    private var attach: String { "attach thumbnail \(stage.record.id.uuidString.lowercased())" }

    private func makeRun(_ replies: [String]? = nil) throws -> SkillRun {
        let plan = try plan()
        XCTAssertTrue(plan.canStart)
        return SkillRun(plan: plan, document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nDodaj miniaturę."),
                        catalogue: stage.catalogue(), window: stage.window, files: stage.files, recipient: { [unowned self] in recipient },
                        makeSession: { [unowned self] _, system in
            let session = ScriptedSession(sessions.isEmpty ? replies ?? [attach] : [attach])
            sessions.append(session)
            systems.append(system)
            return session
        }, sleep: { [unowned self] _ in waits += 1 })
    }

    /// Nothing reached the form, and no copy is left behind.
    private func assertNothingGiven(_ run: SkillRun, _ ending: SkillRun.Ending, _ name: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.ending, ending, name, file: file, line: line)
        XCTAssertEqual(stage.given, [], name, file: file, line: line)
        XCTAssertFalse(run.file?.needsCopy == true, name, file: file, line: line)
        XCTAssertGreaterThan(stage.discards, 0, name, file: file, line: line)
        XCTAssertEqual(stage.releases, 1, name, file: file, line: line)
        XCTAssertTrue(sessions.allSatisfy { !$0.isRunning }, name, file: file, line: line)
    }

    /// The form got it once, and the copy stays whatever came next.
    private func assertKept(_ run: SkillRun, _ ending: SkillRun.Ending, _ name: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.ending, ending, name, file: file, line: line)
        XCTAssertEqual(stage.given, ["sheet-1"], name, file: file, line: line)
        XCTAssertTrue(run.file?.needsCopy == true, name, file: file, line: line)
        XCTAssertEqual(stage.discards, 0, name, file: file, line: line)
        XCTAssertEqual(sessions.last?.sent.count, 1, "\(name): the model hears nothing of it", file: file, line: line)
    }

    // MARK: The plan

    func testOnlyAPictureForAMeasuredManualFormIsHyperglidesStep() throws {
        let plan = try plan()
        XCTAssertEqual(plan.steps[plan.steps.count - 2].reason, .givesFile)
        XCTAssertEqual(plan.attachment, stage.record)
        XCTAssertEqual(plan.changedByHyperglide.count, 1)
        XCTAssertEqual(plan.publicSummary.materials, 1)

        func reason(_ plan: SkillReviewPlan) -> SkillReviewPlan.Reason? {
            XCTAssertNil(plan.attachment)
            return plan.steps.first { $0.subject == .field(.thumbnail) }?.reason
        }
        XCTAssertEqual(reason(try self.plan(image: .some(nil))), .pickFile)
        XCTAssertEqual(reason(try self.plan(givesFiles: false)), .pickFile)
        XCTAssertEqual(reason(try self.plan(stage.catalogue(after: .automatic))), .pickFile, "the form with a file saves itself")
        XCTAssertEqual(reason(try self.plan(stage.catalogue(save: .unknown))), .blocked(.unknownSave(.thumbnail)))
        XCTAssertEqual(reason(try self.plan(stage.catalogue(save: .automatic))), .blocked(.savesItself(.thumbnail)))
        XCTAssertEqual(reason(try self.plan(.production)), .blocked(.unknownForm))
        stage.hasSheetProfile = false
        XCTAssertEqual(reason(try self.plan()), .pickFile, "nobody measured what the form does with a file")
        stage.hasSheetProfile = true
        stage.stays = false
        XCTAssertEqual(reason(try self.plan()), .sendsFile, "the page would send it before Save")
        stage.stays = true

        // The OK is about these bytes and this choice of them.
        let again = SkillImageRecord(format: .png, width: 1280, height: 720, data: FileStage.bytes)
        XCTAssertNotEqual(try self.plan(image: again).digest, plan.digest)
        XCTAssertEqual(try self.plan().digest, plan.digest)
    }

    // MARK: The way it should go

    func testTheApprovedPictureGoesToTheConfirmedSheetAndTheRunEndsThere() async throws {
        for polish in [true, false] {
            reset()
            stage.polish = polish
            let run = try makeRun(["click #1\nclick #2\n\(attach)\nclick #1\nkey cmd+s"])
            await run.start()
            assertKept(run, .fileChosen)
            XCTAssertEqual(run.file, .chosen)
            XCTAssertEqual(stage.presses, polish ? ["Więcej opcji", "Szczegóły", "Miniatura"] : ["More options", "Details", "Thumbnail"])
            XCTAssertEqual(stage.readsWithSheet, 0, "the form isn't read while the sheet is open")
            XCTAssertEqual(stage.releases, 1)
            let sent = sessions[0].sent.joined()
            XCTAssertTrue(sent.contains("picture now: thumbnail \(stage.record.id.uuidString.lowercased())"), sent)
            for secret in ["SEKRET", stage.record.digest, "FILM_A", "Kanał A", "form.example", "sheet", "window-1", "1280"] {
                XCTAssertFalse(sent.contains(secret), secret)
            }
            XCTAssertEqual(sessions[0].images, 0)
            XCTAssertEqual(systems, [SkillRunPrompt.systemWithFile])
            // Nothing brings it back.
            sessions[0].reply(attach)
            await run.start()
            XCTAssertEqual(stage.given.count, 1)
        }
        XCTAssertFalse(SkillRunPrompt.system.contains("attach"), "a run without a picture knows no such command")
    }

    func testOnlyTheExactReferenceWorks() async throws {
        let id = stage.record.id.uuidString.lowercased()
        let cases: [(String, SkillRunRefusal)] = [
            ("attach thumbnail \(UUID().uuidString.lowercased())", .unknownMaterial), ("attach thumbnail \(id.uppercased())", .unknownMaterial),
            ("attach thumbnail /Users/ktos/SEKRET.png", .unknownMaterial), ("attach thumbnail SEKRET.png", .unknownMaterial), ("attach thumbnail #1", .unknownMaterial),
            ("attach title \(id)", .unreadable), ("attach \(id)", .unreadable), ("attach thumbnail", .unreadable), ("attach thumbnail \(id) /tmp/x.png", .unreadable),
            ("Attach thumbnail \(id)", .unreadable), ("set #1 \"\(id)\"", .typing), ("open \"~/SEKRET.png\"", .address), ("key cmd+v", .clipboard),
        ]
        for (reply, refusal) in cases {
            let record = stage.record
            let run = try makeRun([reply])
            await run.start()
            XCTAssertEqual(run.ending, .refused(refusal), reply)
            XCTAssertEqual(stage.presses.count + stage.given.count + stage.log.count, 0, "\(reply): not even a copy was made")
            XCTAssertEqual(record, stage.record)
            sessions = []
        }
        // It stands in another view.
        let run = try makeRun(["click #1\n\(attach)"])
        await run.start()
        XCTAssertEqual(run.ending, .refused(.unknownControl))
        XCTAssertEqual(stage.given + stage.log.filter { $0 == "prepare" }, [])
    }

    // MARK: The sheet

    func testASheetWithAnyWrongOrUnknownFactGetsNothing() async throws {
        let changes: [(String, (inout SkillFileSheet) -> Void)] = [
            ("only named like the service", { $0.owner = .unverified }), ("no identity", { $0.id = "" }),
            ("another window", { $0.parentWindow = "window-2" }), ("no known window", { $0.parentWindow = nil }),
            ("another host", { $0.source = SkillPageSource(scheme: "https", host: "evil.example") }), ("no source", { $0.source = nil }),
            ("another film", { $0.path = "/video/FILM_B/edit" }), ("no page", { $0.path = nil }),
            ("saves a file", { $0.picksOneFile = false }), ("unknown kind", { $0.picksOneFile = nil }),
            ("an older request", { $0.followsPress = false }), ("unknown request", { $0.followsPress = nil }),
            ("another choice waits", { $0.isOnlyOne = false }), ("unknown choices", { $0.isOnlyOne = nil }),
            ("another tab in front", { $0.isInFront = false }), ("unknown front", { $0.isInFront = nil }),
        ]
        for owner in [SkillFileSheet.Owner.sameProcess, .verifiedSystemService] {
            for (name, change) in changes {
                reset()
                var sheet = FileStage.good
                sheet.owner = owner
                change(&sheet)
                stage.opens = .open(sheet)
                let run = try makeRun()
                await run.start()
                assertNothingGiven(run, .sheetUnknown, name)
                XCTAssertEqual(stage.presses.count, 1, "\(name): never pressed again")
                XCTAssertEqual(stage.readsWithSheet, 0, name)
            }
        }
        reset()
        stage.opens = .unreadable
        var run = try makeRun()
        await run.start()
        assertNothingGiven(run, .sheetUnknown)

        reset()
        stage.opens = .none
        run = try self.makeRun()
        await run.start()
        assertNothingGiven(run, .sheetUnknown, "no sheet came")
        XCTAssertEqual(waits, 0)
        reset()
        stage.opens = .opening
        run = try self.makeRun()
        await run.start()
        assertNothingGiven(run, .sheetUnknown, "the sheet never finished opening")
        XCTAssertEqual(waits, SkillRun.rechecks)
    }

    func testASheetThatWasAlreadyOpenOrTurnsIntoAnotherGetsNothing() async throws {
        for look in [SkillFileSheet.Look.open(FileStage.good), .unreadable, .opening] {
            reset()
            stage.sheet = look
            let run = try makeRun()
            await run.start()
            assertNothingGiven(run, .sheetUnknown)
            XCTAssertEqual(stage.presses, [])
        }
        // Between the first look at it and the last moment before the choice.
        var other = FileStage.good
        other.id = "sheet-2"
        for look in [SkillFileSheet.Look.open(other), .none, .unreadable] {
            reset()
            stage.onSheet = { [stage] in if $0 == 3 { stage.sheet = look } }
            let run = try makeRun()
            await run.start()
            assertNothingGiven(run, .sheetUnknown)
            XCTAssertEqual(stage.looks, 3)
        }
        // A slow sheet is waited for.
        reset()
        stage.opens = .opening
        stage.onSheet = { [stage] in if $0 == 4 { stage.sheet = .open(FileStage.good) } }
        let run = try makeRun()
        await run.start()
        assertKept(run, .fileChosen)
        XCTAssertEqual(waits, 2)
    }

    // MARK: The copy and the form

    func testTheCopyIsCheckedBeforeThePressBeforeTheChoiceAndAfterIt() async throws {
        stage.hasCopy = false
        var run = try makeRun()
        await run.start()
        assertNothingGiven(run, .fileUnavailable)
        XCTAssertEqual(stage.presses, [])

        for check in [1, 2, 3] {
            reset()
            stage.onCheck = { [stage] in if $0 == check { stage.isIntact = false } }
            run = try self.makeRun()
            await run.start()
            if check < 3 {
                assertNothingGiven(run, .fileChanged, "check \(check)")
                XCTAssertEqual(stage.presses.count, check - 1)
            } else {
                assertKept(run, .fileChanged, "the form may still show it, so the user is warned")
            }
        }
    }

    func testAnyOtherChangeBeforeThePressOrTheChoiceStops() async throws {
        let changes: [(String, SkillRun.Ending, (FileStage) -> Void)] = [
            ("another film", .windowChanged, { $0.film = "FILM_B" }), ("a sign of saving", .windowChanged, { $0.status = "Zapisano" }),
            ("somebody chose a file", .windowChanged, { $0.isChosen = true }), ("lost focus or permission", .windowLost, { $0.allowed = false }),
        ]
        for (name, ending, change) in changes {
            reset()
            stage.onSheet = { [stage] in if $0 == 1 { change(stage) } }
            let run = try makeRun()
            await run.start()
            assertNothingGiven(run, ending, name)
            XCTAssertEqual(stage.presses, [], name)
        }
        for look in [1, 3] {
            reset()
            stage.onSheet = { [unowned self] in if $0 == look { recipient = SkillRecipient(provider: "inny", model: "m") } }
            let run = try makeRun()
            await run.start()
            assertNothingGiven(run, .recipientChanged)
        }
    }

    func testAnUnconfirmedChoiceKeepsTheCopyAndIsNeverRepeated() async throws {
        let results: [(String, SkillRun.Ending, (FileStage) -> Bool)] = [
            ("the sheet stays open", .notConfirmed, { _ in true }),
            ("nobody can see the sheet", .notConfirmed, { $0.sheet = .unreadable; return true }),
            ("the form shows no file", .notConfirmed, { $0.sheet = .none; return true }),
            ("another window came to the front", .windowLost, { $0.sheet = .none; $0.isChosen = true; $0.allowed = false; return true }),
            ("the page saved", .windowChanged, { $0.sheet = .none; $0.isChosen = true; $0.status = "Zapisano"; return true }),
            ("the page shows an error", .windowChanged, { $0.sheet = .none; $0.status = "Zły plik"; return true }),
            ("another film", .windowChanged, { $0.sheet = .none; $0.isChosen = true; $0.film = "FILM_B"; return true }),
        ]
        for (name, ending, choose) in results {
            reset()
            stage.onChoose = choose
            let run = try makeRun()
            await run.start()
            assertKept(run, ending, name)
            XCTAssertEqual(run.file, .given, name)
            XCTAssertEqual(stage.presses.count, 1, name)
            XCTAssertEqual(stage.readsWithSheet, 0, name)
        }
        // Nobody knows whether the sheet took it, whatever the form shows, so nothing says that it was given.
        for isClosed in [false, true] {
            reset()
            stage.onChoose = { if isClosed { $0.sheet = .none; $0.isChosen = true }; return false }
            let run = try makeRun()
            await run.start()
            assertKept(run, .notConfirmed)
            XCTAssertEqual(run.file, .tried)
            XCTAssertEqual(stage.presses.count, 1)
        }
        // The focus may need a moment to come back from the sheet.
        reset()
        stage.onChoose = { $0.sheet = .none; $0.isChosen = true; $0.allowed = false; return true }
        stage.onSheet = { [stage] in if $0 == 6 { stage.allowed = true } }
        let run = try makeRun()
        await run.start()
        assertKept(run, .fileChosen)
    }

    func testThePermissionIsAskedForAgainWithoutReadingTheFormBehindTheSheet() async throws {
        stage.mayGive = false
        var run = try makeRun()
        await run.start()
        assertNothingGiven(run, .windowLost)
        XCTAssertEqual(stage.presses.count, 1)
        XCTAssertEqual(stage.readsWithSheet, 0)
        XCTAssertEqual(stage.log.last, "may give", "nothing comes after the refusal")

        // Held back at the very last moment: the form needs no copy.
        reset()
        stage.withholds = true
        run = try makeRun()
        await run.start()
        assertNothingGiven(run, .fileChanged)
        XCTAssertEqual(run.file, .opening)
        XCTAssertEqual(stage.log.suffix(1), ["may give"])
    }

    func testTheConversationIsOverBeforeAnythingOfTheFileBegins() async throws {
        for step in ["prepare", "sheet 1", "press", "sheet 2", "sheet 3", "choose", "sheet 4"] {
            reset()
            stage.holds = step
            let stage = stage
            let run = try makeRun()
            let task = Task { await run.start() }
            try await until { stage.isHeld }
            XCTAssertFalse(sessions[0].isRunning, step)
            XCTAssertNil(sessions[0].eventHandler, step)
            XCTAssertEqual(run.queue.count, 0, step)
            stage.letGo()
            await task.value
            XCTAssertEqual(run.ending, .fileChosen, step)
            XCTAssertEqual(sessions.count, 1, step)
        }
    }

    // MARK: Stop and pause

    private func until(_ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testStopAndPauseAtEveryStep() async throws {
        for step in ["prepare", "sheet 1", "press", "sheet 2", "sheet 3", "choose", "sheet 4"] {
            for pauses in [false, true] {
                reset()
                stage.holds = step
                let name = "\(step), \(pauses ? "pause" : "Stop")"
                let stage = stage
                let run = try makeRun()
                let task = Task { await run.start() }
                try await until { stage.isHeld }
                XCTAssertEqual(run.state, .givingFile, name)
                if pauses { run.pause() } else { run.stop() }
                let before = (stage.presses.count, stage.given.count, stage.reads, stage.looks)
                stage.letGo()
                await task.value
                XCTAssertTrue(before == (stage.presses.count, stage.given.count, stage.reads, stage.looks), "\(name): nothing more happens")
                let isGiven = ["choose", "sheet 4"].contains(step)
                XCTAssertEqual(stage.given.count, isGiven ? 1 : 0, name)
                XCTAssertEqual(stage.discards == 0, isGiven, name)
                guard pauses else {
                    XCTAssertEqual(run.ending, .stopped, name)
                    continue
                }
                XCTAssertTrue(run.canResume, name)
                await run.resume(isInFront: true)
                switch step {
                case "prepare", "sheet 1":
                    // Nothing was pressed, so the new conversation may ask for it again.
                    XCTAssertEqual(run.ending, .fileChosen, name)
                    XCTAssertEqual(sessions.count, 2, name)
                case "choose", "sheet 4":
                    XCTAssertEqual(run.ending, .notConfirmed, "\(name): the form was the user's meanwhile")
                    XCTAssertEqual(run.file, .given, name)
                    XCTAssertEqual(sessions.count, 1, name)
                default:
                    XCTAssertEqual(run.ending, .sheetUnknown, "\(name): the open sheet is the user's")
                    XCTAssertEqual(stage.given, [], name)
                }
                XCTAssertLessThanOrEqual(stage.given.count, 1, name)
                XCTAssertLessThanOrEqual(stage.presses.count, 1, name)
            }
        }
    }

    /// During the pause the form is the user's. Whatever it shows afterwards may be another picture, and it looks the same.
    func testAfterAPauseNothingIsCalledChosenEvenWhenTheUserPickedAnotherPicture() async throws {
        for (isTaken, progress) in [(false, SkillFileProgress.tried), (true, .given)] {
            for picksAnother in [false, true] {
                reset()
                stage.holds = "choose"
                stage.onChoose = { if isTaken { $0.sheet = .none; $0.isChosen = true }; return isTaken }
                let stage = stage
                let run = try makeRun()
                let task = Task { await run.start() }
                try await until { stage.isHeld }
                run.pause()
                stage.letGo()
                await task.value
                XCTAssertEqual(run.file, progress)
                if picksAnother { (stage.sheet, stage.isChosen) = (.none, true) }
                let reads = stage.reads
                await run.resume(isInFront: true)
                XCTAssertEqual(run.ending, .notConfirmed, "\(progress), \(picksAnother)")
                XCTAssertEqual(run.file, progress, "never called chosen")
                XCTAssertEqual(stage.reads, reads, "there is nothing to find out")
                XCTAssertEqual(stage.given.count, 1)
                XCTAssertEqual(stage.presses.count, 1)
                XCTAssertEqual(stage.discards, 0, "the form may need the copy")
                XCTAssertEqual(sessions.count, 1)
            }
        }
    }

    func testAShortSignOfSavingOrAGapInTheWatchAroundTheSheetIsNotMissed() async throws {
        let sign = SkillWindowReading.Element(section: "Zapis", role: "status", name: "Stan", value: .text("Zapisano"))
        for passed in [[sign], nil] {
            reset()
            stage.onChoose = { $0.sheet = .none; $0.isChosen = true; $0.passed = passed; return true }
            let run = try makeRun()
            await run.start()
            assertKept(run, .windowChanged, "\(passed == nil ? "gap" : "sign")")
            XCTAssertEqual(run.file, .given)
        }
        // The page saves while the Shelf is read, before the button.
        reset()
        stage.onMaterials = { [stage] in stage.passed = [sign] }
        let saved = try makeRun()
        await saved.start()
        assertNothingGiven(saved, .windowChanged)
        XCTAssertEqual(stage.presses, [])
        // Nobody watches from the start.
        reset()
        stage.passed = nil
        let run = try makeRun()
        await run.start()
        assertNothingGiven(run, .windowLost)
        XCTAssertEqual(stage.presses, [])
    }

    func testAPlanWithAPictureNeedsAWayToGiveIt() async throws {
        let run = SkillRun(plan: try plan(), document: try .parse(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nx"), catalogue: stage.catalogue(),
                           window: stage.window, recipient: { [unowned self] in recipient }, makeSession: { _, _ in XCTFail("nobody is asked"); return nil })
        await run.start()
        XCTAssertEqual(run.ending, .fileUnavailable)
    }
}
