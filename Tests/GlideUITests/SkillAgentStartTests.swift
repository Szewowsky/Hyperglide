import AppKit
import GlideTestSupport
import os
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// Ticket 27: a start asked for over MCP, from two controlled clients (the helper as its own process) through the app's one
/// server to the card on the bar, the private review, the OK and the result. The form, the AI, the clock and every store are
/// made up, and no window appears on the desktop.
@MainActor
final class SkillAgentStartTests: XCTestCase {
    private struct Agent {
        let client: PipeClient
        let session: String
        let connection: MCPConnection.ID
    }

    private var root: URL!
    private var studio: GlideStudioMode!
    private var panel: CommandPanelController!
    private var store: SkillLibraryStore!
    private var shelf: NoteArchive!
    private var form: ValuesWindow!
    private var library: SkillLibrary!
    private var starts: SkillAgentStarts!
    private var access: MCPAccess!
    private var server: MCPServer!
    private let shown = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
    private var agents: [Agent] = []
    private var sessions: [DemoSession] = []
    private var replies = ["put title #1\nput tags #2\ndone"]
    private var isBusy = false
    private var isVoiceActive = false
    private var isStandbyListening = false
    private var isRecognizing = false
    private var ptt = PushToTalkStateMachine()
    private var sheets: ControlledSheets!
    /// The form with a thumbnail, instead of `form`.
    private var desk: LocalFormDesk?
    /// What the review listens with, so no test listens to real events.
    private var onEvent: (@MainActor (NSEvent) -> Void)?
    /// What the user picks in the system's own window.
    private var picked: URL?
    private var announced: [String] = []
    /// Everything the clients got.
    private var received: [String] = []
    private var time: TimeInterval = 1000
    private var event: NSEvent?
    private var cardTimers: [CheckedContinuation<Void, Error>] = []
    private var clock: TimeInterval = 0
    private var sleepers: [(until: TimeInterval, wake: CheckedContinuation<Void, Never>)] = []

    override func setUp() async throws {
        try await begin()
    }

    override func tearDown() async throws {
        await end()
        AccessibleTexts.enable(false)
        AppLocalization.shared.resetToSystem()
    }

    private func begin(polish: Bool = true, desk: LocalFormDesk? = nil) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg27-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("kosz"), withIntermediateDirectories: true)
        let defaults = InMemoryDefaults()
        let settings = AppSettings(defaults: defaults)
        studio = GlideStudioMode(defaults: defaults)
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] }, address: { _ in nil })
        keys.usesKeychain = false
        panel = CommandPanelController(settings: settings, offscreen: true, keys: keys, studioMode: studio, defaults: defaults)
        panel.uptime = { [unowned self] in time }
        panel.currentInputEvent = { [unowned self] in event }
        panel.isVoiceOverRunning = { false }
        panel.scheduleCaptureReveal = { _, action in
            let task = Task { @MainActor in action() }
            return { task.cancel() }
        }
        panel.sleepForConfirmationTimeout = { [weak self] _ in
            try await withCheckedThrowingContinuation { self?.cardTimers.append($0) }
        }
        // The settings of the bar bring a language of their own.
        AppLocalization.shared.setSelection(polish ? .polish : .english)

        store = SkillLibraryStore(root: root.appendingPathComponent("skills"), keychain: FakeSkillIntegrityKeychain(), now: { Date(timeIntervalSince1970: 1_700_000_000) })
        _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nWpisz tytuł i tagi.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi", "SEKRET-ETYKIETA"]))
        _ = try await store.approve(markdown: "---\nname: \"film-obraz\"\ndescription: \"Opis.\"\n---\nDodaj miniaturę.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł", "miniatura"]))
        _ = try await store.approve(markdown: "---\nname: \"film-trzy\"\ndescription: \"Opis.\"\n---\nWpisz tytuł i tagi, a potem dodaj miniaturę.",
                                    assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi", "miniatura"]))
        let trash = root.appendingPathComponent("kosz")
        shelf = NoteArchive(root: root.appendingPathComponent("polka"), trashItem: { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
        })
        form = ValuesWindow(polish: polish)
        self.desk = desk
        sheets = ControlledSheets()
        let hands: any SkillWindowSource & SkillWindowHands = desk ?? form!
        var run = SkillRunSetup(fillsFields: true, hands: hands, makeSession: { [unowned self] _, _ in
            let session = DemoSession(replies)
            sessions.append(session)
            return session
        }, isBusyElsewhere: { [unowned self] in isBusy })
        run.files = SkillFileSetup(hands: desk ?? sheets!, copies: SkillHandoverStore(root: root.appendingPathComponent("kopie")), chooseOriginal: { [unowned self] _ in picked })
        let setup = SkillCommandLauncher.wiringBarStartCard(into: SkillReviewSetup(
            windows: hands, catalogue: desk?.catalogue ?? form.catalogue, recipient: { SkillRecipient(provider: "Dostawca testowy", model: "Model A") }, run: run), panel: panel)
        library = SkillLibrary(store: store, studioMode: studio, offscreen: true, reviewSetup: setup,
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        library.review?.noticeEvents = { [unowned self] handler in
            onEvent = handler
            return { [weak self] in self?.onEvent = nil }
        }
        // The very condition of the app, with only the microphone, the shortcut, Standby and the tasks played here.
        starts = SkillAgentStarts(gate: SkillAgentStartGate(
            panel: panel, library: library, isBusyElsewhere: { [unowned self] in isBusy }, isVoiceCaptureActive: { [unowned self] in isVoiceActive },
            isShortcutSessionActive: { [unowned self] in ptt.isSessionActive }, isRecognizingWords: { [unowned self] in isRecognizing },
            isStandbyListeningForCommand: { [unowned self] in isStandbyListening }), shelf: shelf)
        starts.now = { [unowned self] in clock }
        starts.sleep = { [unowned self] duration in
            let until = clock + TimeInterval(duration.components.seconds)
            await withCheckedContinuation { sleepers.append((until, $0)) }
        }
        access = MCPAccess(storage: ShelfMCPMemoryStorage())
        server = MCPServer(directory: root.appendingPathComponent("m"), access: access, trust: .controlled(requirement: nil), shelf: shelf, skills: store,
                           starter: starts) { [shown] card in shown.withLock { $0 = card } }
        try server.start()
    }

    private func end() async {
        form.letGo()
        desk?.letGo()
        library.review?.closeNow()
        XCTAssertNil(onEvent, "closing the review ends the listening")
        desk?.form.close()
        panel.cancelSkillStartConsent()
        agents.forEach { $0.client.close() }
        server.stop()
        cardTimers.forEach { $0.resume(throwing: CancellationError()) }
        sleepers.forEach { $0.wake.resume() }
        (agents, cardTimers, sleepers, sessions, announced, received, clock, isBusy) = ([], [], [], [], [], [], 0, false)
        (isVoiceActive, isStandbyListening, ptt, desk, picked) = (false, false, PushToTalkStateMachine(), nil, nil)
        for _ in 0..<20 { await Task.yield() }
        library.closeWindowForTesting()
        panel.hide()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: The clients

    private func agent(_ grants: Set<MCPGrant> = [.skills, .shelf], name: String = "Klient testowy") async throws -> Agent {
        let directory = root.appendingPathComponent("m"), known = access.connections.map(\.id)
        let client = await Task.detached { PipeClient(directory, name: name, asProcess: true) }.value
        let status = await client.call("pair_status")
        let code = try XCTUnwrap(status?["code"]?.string)
        try await eventually { self.shown.withLock { $0?.code } == code }
        XCTAssertTrue(server.answer(try XCTUnwrap(shown.withLock { $0?.id }), approve: true, grants: grants))
        let session = await client.call("pair_status")?["session"]?.string
        let agent = Agent(client: client, session: try XCTUnwrap(session), connection: try XCTUnwrap(access.connections.first { !known.contains($0.id) }?.id))
        agents.append(agent)
        return agent
    }

    @discardableResult
    private func call(_ agent: Agent, _ tool: String, _ arguments: [String: MCPJSON]) async -> MCPJSON {
        let answer = await agent.client.call(tool, String(decoding: MCPJSON.line(arguments), as: UTF8.self)) ?? .null
        received.append(String(decoding: MCPJSON.line(answer), as: UTF8.self))
        return answer
    }

    private func add(_ text: String, _ agent: Agent) async throws -> String {
        let answer = await call(agent, "shelf_add", ["session": .string(agent.session), "request_key": .string(UUID().uuidString), "text": .string(text)])
        guard case .array(let ids)? = answer["result_ids"] else { throw CancellationError() }
        return try XCTUnwrap(ids.first?.string)
    }

    /// The revision and the mark, as `skills_get` gives them now.
    private func version(_ agent: Agent, of skill: String = "film-test") async -> MCPSkillVersion {
        let answer = await call(agent, "skills_get", ["name": .string(skill)])
        guard case .int(let revision)? = answer["revision"], let id = answer["version_id"]?.string else { return MCPSkillVersion(revision: 1, id: "brak") }
        return MCPSkillVersion(revision: Int(revision), id: id)
    }

    /// `read`: what the agent says it read. The current version by default.
    private func run(_ agent: Agent, _ materials: [(key: String, type: String, id: String)] = [], skill: String = "film-test", read: MCPSkillVersion? = nil,
                     film: String = "SEKRET-ARGUMENT", key: String = UUID().uuidString) async -> MCPJSON {
        let version = if let read { read } else { await version(agent, of: skill) }
        return await call(agent, "skills_run", [
            "session": .string(agent.session), "request_key": .string(key), "name": .string(skill), "revision": .int(Int64(version.revision)), "version_id": .string(version.id),
            "goal": .string("SEKRET-CEL"), "arguments": .object(["film": .string(film)]),
            "materials": .array(materials.map { .object(["key": .string($0.key), "type": .string($0.type), "id": .string($0.id)]) }),
        ])
    }

    private func status(_ agent: Agent, _ request: MCPJSON) async -> MCPJSON {
        await call(agent, "request_status", ["request_id": request["request_id"] ?? .null])
    }

    /// Waits for this state, and gives the code that came with it.
    @discardableResult
    private func expect(_ state: String, _ agent: Agent, _ request: MCPJSON, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws -> String? {
        var last = MCPJSON.null
        for _ in 0..<300 {
            last = await status(agent, request)
            if last["state"]?.string == state { return last["code"]?.string }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("\(message): \(last), expected \(state)", file: file, line: line)
        return nil
    }

    // MARK: The user

    private func click(at timestamp: TimeInterval) -> NSEvent {
        NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: 0, context: nil,
                           eventNumber: 1, clickCount: 1, pressure: 1)!
    }

    private func card(file: StaticString = #filePath, line: UInt = #line) async throws -> SkillStartConsentCard {
        try await eventually { self.panel.model.skillStartCard != nil }
        return try XCTUnwrap(panel.model.skillStartCard, "no card", file: file, line: line)
    }

    private func answerCard(_ approve: Bool) async throws {
        let card = try await card()
        time += 1
        event = click(at: time)
        panel.model.onSkillStartAnswer(card.id, approve)
        event = nil
    }

    /// Also the timers of cards that are long gone, which must do nothing.
    private func minuteOfSilence() async {
        for _ in 0..<20 { await Task.yield() }
        let timers = cardTimers
        cardTimers = []
        XCTAssertFalse(timers.isEmpty)
        timers.forEach { $0.resume() }
    }

    /// The user opens the review of the start that waits on the bar.
    private func openReview() async throws -> SkillReviewModel {
        let waiting = try await card()
        XCTAssertTrue(waiting.opensReview)
        // An ended review stays in its window until this one replaces it.
        let earlier = library.review?.model
        try await answerCard(true)
        try await eventually {
            guard let model = self.library.review?.model, model !== earlier, let agent = model.agent else { return false }
            return !model.isTakingMaterials && (model.isOver || agent.start.materials.isEmpty || !model.data.isEmpty || !model.missingMaterials.isEmpty)
        }
        let model = try XCTUnwrap(library.review?.model)
        XCTAssertFalse(model === earlier)
        model.uptime = { [unowned self] in time }
        return model
    }

    private func check(_ model: SkillReviewModel) async {
        await model.pointToWindow()
        if model.plan?.needsTagsChoice == true { await model.chooseTags(.replace) }
    }

    private func approveStart(_ model: SkillReviewModel) async throws {
        XCTAssertTrue(model.canStart, "\(model.plan?.blockers ?? []) \(model.stage)")
        model.askToStart()
        let question = try await card()
        XCTAssertFalse(question.opensReview)
        try await answerCard(true)
    }

    private func pass(_ seconds: TimeInterval) async {
        clock += seconds
        let due = sleepers.filter { $0.until <= clock }
        sleepers.removeAll { $0.until <= clock }
        due.forEach { $0.wake.resume() }
        for _ in 0..<20 { await Task.yield() }
    }

    private func assertNothingLeaked(_ others: [String] = [], file: StaticString = #filePath, line: UInt = #line) {
        for secret in ["SEKRET-CEL", "SEKRET-ARGUMENT", "SEKRET-TYTUL", "SEKRET-TAG", "SEKRET-TERAZ", "SEKRET-KANAL", "SEKRET-ETYKIETA", "FILM_A", "form.example",
                       "Dostawca testowy", root.lastPathComponent] + others {
            for text in received { XCTAssertFalse(text.contains(secret), "\(secret) in \(text)", file: file, line: line) }
            for text in announced { XCTAssertFalse(text.contains(secret), "\(secret) announced", file: file, line: line) }
        }
    }

    private func texts(_ window: NSWindow?) async throws -> String {
        let window = try XCTUnwrap(window)
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(50))
        }
        return AccessibleTexts.all(in: window).joined(separator: "\n")
    }

    /// Only with HG_OUT.
    private func picture(_ window: NSWindow?, _ name: String) async throws {
        guard let out = ProcessInfo.processInfo.environment["HG_OUT"], !out.isEmpty else { return }
        let folder = URL(fileURLWithPath: out).appendingPathComponent("obrazy27", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(name).png")
        XCTAssertTrue(try XCTUnwrap(window).uiDebugSnapshot(to: url).hasPrefix("window "))
    }

    // MARK: The whole way

    func testTwoClientsFromTheRequestToTheUsersTurnInBothLanguagesAndLooks() async throws {
        await end()
        AccessibleTexts.enable(true)
        for isPolish in [true, false] {
            for (look, appearance) in [("ciemny", NSAppearance.Name.darkAqua), ("jasny", .aqua)] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                defer { NSApplication.shared.appearance = nil }
                try await begin(polish: isPolish)
                try await wholeWay(isPolish, "\(isPolish ? "pl" : "en")-\(look)")
                await end()
            }
        }
        try await begin()
    }

    private func wholeWay(_ isPolish: Bool, _ name: String) async throws {
        // A recorder may see questions. Nothing private may be in them.
        studio.isManual = true
        studio.showCommandBarInCapture = true
        studio.showConfirmationInCapture = true
        let a = try await agent(name: "Klient A"), b = try await agent(name: "Klient B")
        let skill = await call(a, "skills_get", ["name": .string("film-test")])
        XCTAssertEqual(skill["roles"], .array(["title", "tags"].map { .object(["key": .string($0), "type": .string("text"), "required": .bool(true)]) }))
        let title = try await add("SEKRET-TYTUL", a)

        let request = await run(a, [("title", "text", title)], key: "raz")
        XCTAssertEqual(request["state"], .string("waiting"), "answered before the user did anything")
        let waiting = try await card()
        XCTAssertEqual(waiting.summary, SkillPublicSummary(source: .agent, materials: 1))
        XCTAssertNil(library.review?.model, "no private window yet")
        XCTAssertEqual(form.reads, 0)
        let public1 = try await texts(panel.panelWindowForTesting)
        for text in isPolish ? ["Agent prosi o start skilla", "Źródło: agent. Liczba materiałów: 1.", "Otwórz przegląd", "Odmów", "Na razie nie czytam Półki ani formularza. Otwarcie przeglądu niczego nie uruchamia. Bez odpowiedzi przez 60 s prośba wygaśnie."]
            : ["An agent asks to start a skill", "Source: agent. Materials: 1.", "Open the review", "Deny", "I haven't read the Shelf or the form yet. Opening the review starts nothing. Without an answer in 60 s the request expires."] {
            XCTAssertTrue(public1.contains(text), "\(text) in \(public1)")
        }
        XCTAssertEqual(panel.panelSharingTypeForTesting, .readOnly)
        try await picture(panel.panelWindowForTesting, "karta-\(name)")

        // Return, an early click and the second client change nothing.
        time += 1
        panel.model.onReturn()
        XCTAssertEqual(panel.model.skillStartCard?.id, waiting.id)
        XCTAssertEqual(panel.model.skillStartCard?.attemptRefused, true)
        let second = await run(b)
        let busy = try await expect("error", b, second)
        XCTAssertEqual(busy, "busy")
        XCTAssertEqual(panel.model.skillStartCard?.id, waiting.id, "the first question stays")
        let foreign = await status(b, request)
        XCTAssertEqual(foreign["code"], .string("request_not_found"))

        let model = try await openReview()
        let window = try XCTUnwrap(library.review?.window)
        try await expect("in_review", a, request)
        XCTAssertEqual(window.sharingType, .none)
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL"], "what the identifier stands for, and only that")
        XCTAssertEqual(form.reads, 0, "opening the review reads no window")
        let review = try await texts(window)
        for text in ["Klient A", "SEKRET-CEL", "SEKRET-ARGUMENT", "SEKRET-TYTUL"] { XCTAssertTrue(review.contains(text), text) }
        // The agent gave no tags, so the user does.
        model.setData("SEKRET-TAG", for: .tags)
        await check(model)
        let again = await run(b)
        let busyAgain = try await expect("error", b, again)
        XCTAssertEqual(busyAgain, "busy")
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL", .tags: "SEKRET-TAG"])
        XCTAssertTrue(library.review?.model === model)
        XCTAssertEqual(library.review?.confirmsDiscard, false)
        try await picture(window, "przeglad-\(name)")

        XCTAssertEqual(sessions.count + form.edits.count, 0, "nothing starts without the OK")
        model.askToStart()
        _ = try await card()
        let public2 = try await texts(panel.panelWindowForTesting)
        XCTAssertTrue(public2.contains(isPolish ? "Źródło: agent. Liczba materiałów: 2." : "Source: agent. Materials: 2."), public2)
        for other in NSApp.windows where other.sharingType != .none {
            let text = AccessibleTexts.all(in: other).joined()
            for secret in ["SEKRET", "film-test", "Klient A", "FILM_A"] { XCTAssertFalse(text.contains(secret), "\(secret) may be recorded") }
        }
        for text in [public1, public2] { XCTAssertFalse(text.contains("SEKRET") || text.contains("film-test") || text.contains("Klient")) }
        try await answerCard(true)
        try await expect("your_turn", a, request)

        XCTAssertEqual(model.run?.ending, .lastStep)
        XCTAssertEqual(form.title, "SEKRET-TYTUL")
        XCTAssertEqual(form.tags, ["SEKRET-TAG"])
        XCTAssertEqual(sessions.count, 1)
        let sent = sessions[0].sent.joined()
        XCTAssertTrue(sent.contains("<data>\nSEKRET-CEL\nfilm: SEKRET-ARGUMENT\n</data>"), "marked as data, not as an order")
        for secret in ["SEKRET-TYTUL", "SEKRET-TAG", "SEKRET-TERAZ", "FILM_A", title] { XCTAssertFalse(sent.contains(secret), secret) }
        try await picture(window, "wynik-\(name)")

        // The end is final: the lost answer asked for again, time and the client's end change nothing.
        let edits = form.edits.count
        let repeated = await run(a, [("title", "text", title)], key: "raz")
        XCTAssertEqual(repeated["request_id"], request["request_id"])
        XCTAssertEqual(repeated["state"], .string("your_turn"))
        await call(a, "request_cancel", ["session": .string(a.session), "request_id": request["request_id"]!, "request_key": .string("po")])
        try await expect("your_turn", a, request)
        await pass(3600)
        XCTAssertNil(panel.model.skillStartCard)
        XCTAssertEqual(form.edits.count, edits)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertTrue(library.review?.model === model, "the summary stays until the user closes it")
        let whileSummary = await run(b)
        let busySummary = try await expect("error", b, whileSummary)
        XCTAssertEqual(busySummary, "busy")
        library.review?.closeNow()
        let free = await run(b)
        let next = try await card()
        XCTAssertNotEqual(next.id, waiting.id)
        try await answerCard(false)
        try await expect("denied", b, free)
        assertNothingLeaked()
    }

    // MARK: Refusal and time

    func testRefusalAndSilenceAtEachQuestionEndTheRequestAndStartNothing() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent)
        func ask() async -> MCPJSON { await run(agent, [("title", "text", title)]) }

        // On the first card.
        var request = await ask()
        try await answerCard(false)
        try await expect("denied", agent, request)
        request = await ask()
        _ = try await card()
        await minuteOfSilence()
        try await expect("expired", agent, request)
        XCTAssertNil(library.review?.model)
        XCTAssertEqual(form.reads, 0)

        // On the question about the start itself, which has its own 60 s, and by Stop.
        for (name, state) in [("refused", "denied"), ("silence", "expired"), ("stop", "denied")] {
            request = await ask()
            let model = try await openReview()
            model.setData("SEKRET-TAG", for: .tags)
            await check(model)
            model.askToStart()
            _ = try await card()
            switch name {
            case "refused": try await answerCard(false)
            case "silence": await minuteOfSilence()
            default: model.stopRun()
            }
            let code = try await expect(state, agent, request, name)
            XCTAssertNil(code)
            XCTAssertNil(panel.model.skillStartCard, name)
            XCTAssertEqual(model.stage, .failed(.requestOver), name)
            XCTAssertEqual(model.data, [:], "\(name): nothing of the agent stays")
            XCTAssertEqual(model.request.goal, "", name)
            XCTAssertFalse(model.canCheck || model.canStart || model.hasInput, name)
            model.setData("nowe", for: .title)
            XCTAssertEqual(model.data, [:], name)
        }

        // Closing the review refuses too, and at once: only the agent's own data is in it.
        request = await ask()
        _ = try await openReview()
        library.review?.requestClose()
        XCTAssertNil(library.review?.window)
        try await expect("denied", agent, request)
        XCTAssertEqual(sessions.count + form.edits.count, 0)
        assertNothingLeaked()
    }

    func testChoosingMaterialsMayTakeLongButFifteenIdleMinutesEndIt() async throws {
        let first = try await agent(), second = try await agent()
        let title = try await add("SEKRET-TYTUL", first)
        var request = await run(first, [("title", "text", title)])
        var model = try await openReview()

        await pass(5 * 60)
        try await expect("in_review", first, request)
        model.setData("SEKRET-TAG", for: .tags)
        await pass(15 * 60 - 1)
        try await expect("in_review", first, request, "counted from the last thing the user did")
        await check(model)
        await pass(14 * 60)
        XCTAssertTrue(model.canStart)
        // The question has its own time, and so has the run.
        model.askToStart()
        _ = try await card()
        await pass(3600)
        XCTAssertNotNil(panel.model.skillStartCard)
        form.holdsEdit = true
        try await answerCard(true)
        try await eventually { self.form.isHeld }
        await pass(3600)
        try await expect("running", first, request)
        form.letGo()
        try await expect("your_turn", first, request)
        library.review?.closeNow()

        request = await run(first, [("title", "text", title)])
        model = try await openReview()
        await check(model)
        let window = library.review?.window
        await pass(15 * 60 - 1)
        XCTAssertNotNil(library.review?.window)
        await pass(1)
        try await expect("expired", first, request)
        XCTAssertNil(library.review?.window, "the preview is closed")
        XCTAssertNil(window?.contentView)
        XCTAssertEqual(model.data, [:])
        XCTAssertEqual(announced.last, "Prośba agenta się zakończyła. Niczego więcej nie uruchomię. Możesz zamknąć to okno.")
        // Free for the next one.
        request = await run(second)
        try await answerCard(false)
        try await expect("denied", second, request)
        assertNothingLeaked()
    }

    /// A question or the choice of a picture lies in a sheet of its own, and working there is working on the review.
    func testWorkInASheetOverTheReviewCountsToo() async throws {
        let agent = try await agent()
        let request = await run(agent)
        _ = try await openReview()
        let window = try XCTUnwrap(library.review?.window)
        let listener = try XCTUnwrap(onEvent, "a stand-in, so nothing listens to real events")
        // Never on screen: they only say over which window they lie.
        let sheet = SheetStandIn(over: window), inner = SheetStandIn(over: sheet), foreign = SheetStandIn(over: nil)
        func use(_ touched: NSWindow, key: Bool) throws {
            let event = key ? NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: touched.windowNumber, context: nil,
                                               characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
                : NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: touched.windowNumber, context: nil,
                                     eventNumber: 1, clickCount: 1, pressure: 1)
            XCTAssertTrue(try XCTUnwrap(event).window === touched)
            listener(try XCTUnwrap(event))
        }
        for (touched, key) in [(window, true), (sheet, false), (sheet, true), (inner, false), (inner, true)] {
            await pass(14 * 60)
            try use(touched, key: key)
        }
        await pass(15 * 60 - 1)
        try await expect("in_review", agent, request, "counted from the last key in the sheet")
        // Another window of Hyperglide is no work on this review.
        try use(foreign, key: true)
        await pass(1)
        try await expect("expired", agent, request)
        XCTAssertNil(library.review?.window)
        XCTAssertNil(onEvent)
    }

    // MARK: The keyboard

    func testTabAndSpaceAnswerTheCardAndReturnNever() async throws {
        let agent = try await agent()
        func press(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
            let text = [48: "\t", 49: " ", 36: "\r"][code] ?? ""
            event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: 0, context: nil,
                                                   characters: text, charactersIgnoringModifiers: text, isARepeat: isRepeat, keyCode: code))
            panel.debugSendEvent(event!)
            event = nil
        }

        var request = await run(agent)
        var shown = try await card()
        XCTAssertFalse(panel.hasKeyboard, "the card takes no keyboard by itself")
        panel.focusInput()
        time += 1
        try press(49)
        XCTAssertEqual(panel.model.skillStartCard?.id, shown.id, "Space alone answers nothing")
        try press(48)
        XCTAssertEqual(panel.model.skillStartFocus, .cancel, "the safe button comes first")
        try press(49)
        try await expect("denied", agent, request)
        XCTAssertFalse(panel.hasKeyboard)

        request = await run(agent)
        shown = try await card()
        panel.focusInput()
        try press(48)
        try press(48)
        XCTAssertEqual(panel.model.skillStartFocus, .start)
        try press(49)
        XCTAssertEqual(panel.model.skillStartCard?.attemptRefused, true, "within 0.4 s it was meant for something else")
        time += 1
        try press(36)
        try press(49, isRepeat: true)
        try press(48, .shift)
        XCTAssertEqual(panel.model.skillStartFocus, .cancel)
        try press(48)
        XCTAssertEqual(panel.model.skillStartCard?.id, shown.id)
        XCTAssertNil(library.review?.model)
        try await picture(panel.panelWindowForTesting, "karta-tab")
        try press(49)
        try await eventually { self.library.review?.model != nil }
        try await expect("in_review", agent, request, "the keyboard of the answered card isn't typing")
        XCTAssertFalse(panel.hasKeyboard)
        XCTAssertEqual(form.reads, 0)
    }

    // MARK: Busy

    func testABusyAppRefusesWithoutTouchingWhatIsThere() async throws {
        let agent = try await agent()
        func refused(_ name: String, line: UInt = #line) async throws {
            let request = await run(agent)
            let code = try await expect("error", agent, request, name, line: line)
            XCTAssertEqual(code, "busy", name, line: line)
        }

        isBusy = true
        try await refused("another task")
        isBusy = false
        XCTAssertNil(panel.model.skillStartCard)

        let speech = panel.requestAppleSpeechConsent()
        try await refused("another question")
        XCTAssertEqual(panel.model.appleSpeechRequestID, speech)
        panel.cancelAppleSpeechConsent()

        // The user's own review, and then the user's own run.
        let skill = try await store.readVerified(name: "film-test")
        XCTAssertTrue(library.review!.open(skill))
        let own = try XCTUnwrap(library.review?.model)
        own.uptime = { [unowned self] in time }
        try await refused("an empty review of the user's")
        own.setData("własny", for: .title)
        own.setData("tag", for: .tags)
        try await refused("a review with data")
        XCTAssertTrue(library.review?.model === own)
        XCTAssertEqual(own.data, [.title: "własny", .tags: "tag"])
        XCTAssertEqual(library.review?.confirmsDiscard, false, "not even a question appears")
        await check(own)
        form.holdsEdit = true
        try await approveStart(own)
        try await eventually { self.form.isHeld }
        try await refused("a run of the user's")
        XCTAssertNil(own.interruption, "it isn't even paused")
        XCTAssertNil(own.run?.ending)
        XCTAssertEqual(own.run?.plan.request.goal, "")
        form.letGo()
        try await eventually { own.run?.ending != nil }
        XCTAssertEqual(own.run?.ending, .lastStep)
        XCTAssertEqual(form.title, "własny")
        XCTAssertFalse(sessions[0].sent.joined().contains("SEKRET-CEL"))
        try await refused("the summary of the user's run")

        // Reading and adding still work meanwhile.
        _ = try await add("wpis", agent)
        library.review?.closeNow()
        let request = await run(agent)
        try await answerCard(false)
        try await expect("denied", agent, request, "nothing was queued")
        XCTAssertNil(panel.model.skillStartCard)
        assertNothingLeaked()
    }

    /// The user speaks, types or decides about something else. An agent's card mustn't come over that, before or after it was shown.
    func testAnAgentNeverComesOverWordsOrAnotherDecision() async throws {
        let agent = try await agent()
        func refused(_ name: String, line: UInt = #line) async throws {
            let request = await run(agent)
            let code = try await expect("error", agent, request, name, line: line)
            XCTAssertEqual(code, "busy", name, line: line)
            XCTAssertNil(panel.model.skillStartCard, name, line: line)
            XCTAssertNil(library.review?.model, name, line: line)
        }

        isVoiceActive = true
        try await refused("the microphone is only starting")
        panel.setListening(true)
        panel.setLiveTranscript("SEKRET-SŁOWA")
        try await refused("the user speaks")
        isVoiceActive = false
        try await refused("the bar still listens")
        XCTAssertTrue(panel.model.isListening)
        XCTAssertEqual(panel.model.liveTranscript, "SEKRET-SŁOWA")
        panel.setLiveTranscript(nil)
        panel.setListening(false)

        _ = ptt.hotkeyPressed(pttEnabled: true)
        let held = ptt.state
        try await refused("the shortcut is held")
        XCTAssertEqual(ptt.state, held)
        _ = ptt.resetAll()

        panel.model.settlingTranscript = "SEKRET-SŁOWA"
        try await refused("the words are being recognized")
        XCTAssertEqual(panel.model.settlingTranscript, "SEKRET-SŁOWA")
        // The bar gives up after a few seconds, the model doesn't.
        isRecognizing = true
        panel.model.settlingTranscript = nil
        try await refused("the words take long to recognize")
        isRecognizing = false

        isStandbyListening = true
        try await refused("Standby waits for the command")
        isStandbyListening = false

        panel.model.input = "SEKRET-SŁOWA"
        try await refused("words in the field")
        XCTAssertEqual(panel.model.input, "SEKRET-SŁOWA")
        panel.focusInput()
        try await refused("typing")
        XCTAssertEqual(panel.model.input, "SEKRET-SŁOWA")
        XCTAssertTrue(panel.hasKeyboard)
        panel.model.input = ""
        try await refused("the field was only just opened")
        XCTAssertTrue(panel.hasKeyboard, "the keyboard stays with the user")
        panel.resignKeyFocus()

        // The review of a proposal (26), and its last question.
        let text = "---\nname: \"nowy\"\ndescription: \"Opis.\"\n---\nSEKRET-SŁOWA"
        let proposed = await call(agent, "skills_propose", ["session": .string(agent.session), "request_key": .string("p"), "operation": .string("add"),
                                                           "name": .string("nowy"), "instructions": .string(text)])
        XCTAssertEqual(proposed["state"], .string("waiting"))
        try await eventually { self.library.proposals.count == 1 }
        let proposal = try XCTUnwrap(library.proposals.first).id
        func review() async throws {
            await library.openProposal(proposal)
            XCTAssertEqual(library.draft?.rawMarkdown, text)
        }
        try await review()
        try await refused("the review of a proposal")
        library.askAboutProposal()
        let question = try XCTUnwrap(library.draft?.question)
        try await refused("the question about a proposal")
        XCTAssertEqual(library.draft?.question, question)
        XCTAssertEqual(library.draft?.rawMarkdown, text)
        library.discardDraft()
        XCTAssertEqual(library.proposals.count, 1, "it goes on waiting")

        // The same begins while the card waits. The words are safe, and no window is read.
        for (name, begins, ends) in [
            ("voice", { self.isVoiceActive = true }, { self.isVoiceActive = false }),
            ("shortcut", { _ = self.ptt.hotkeyPressed(pttEnabled: true) }, { _ = self.ptt.resetAll() }),
            ("standby", { self.isStandbyListening = true }, { self.isStandbyListening = false }),
            ("proposal", { try await review() }, { self.library.discardDraft() }),
        ] as [(String, () async throws -> Void, () -> Void)] {
            let request = await run(agent)
            _ = try await card()
            try await begins()
            try await answerCard(true)
            let code = try await expect("error", agent, request, name)
            XCTAssertEqual(code, "busy", name)
            XCTAssertNil(library.review?.model, name)
            if name == "proposal" { XCTAssertEqual(library.draft?.rawMarkdown, text) }
            ends()
        }
        XCTAssertEqual(form.reads + sheets.looks, 0)

        // Only for agents: the user's own start isn't held back by any of it.
        isVoiceActive = true
        isStandbyListening = true
        let skill = try await store.readVerified(name: "film-test")
        XCTAssertTrue(library.review!.open(skill))
        let own = try XCTUnwrap(library.review?.model)
        own.uptime = { [unowned self] in time }
        own.setData("własny", for: .title)
        own.setData("tag", for: .tags)
        await check(own)
        try await approveStart(own)
        try await eventually { own.run?.ending != nil }
        XCTAssertEqual(own.run?.ending, .lastStep)
        library.review?.closeNow()
        (isVoiceActive, isStandbyListening) = (false, false)

        // Quiet again.
        let request = await run(agent)
        try await answerCard(false)
        try await expect("denied", agent, request, "nothing was queued")
        assertNothingLeaked(["SEKRET-SŁOWA"])
    }

    /// The tests above ask the same condition with their own microphone. This is what the app gives it.
    func testTheAppGivesTheConditionItsOwnMicrophoneShortcutAndStandby() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Glide/App/AppDelegate.swift")
        let app = try String(contentsOf: file, encoding: .utf8)
        for text in ["SkillAgentStarts(gate: SkillAgentStartGate(", "isVoiceCaptureActive: { [weak self] in self?.isVoiceCaptureActive ?? true },",
                     "isShortcutSessionActive: { [weak self] in self?.ptt.isSessionActive ?? true },",
                     "isRecognizingWords: { [weak self] in self?.speech?.isWaitingForModel ?? false },",
                     "isStandbyListeningForCommand: { [weak self] in self?.microphoneCoordinator?.isStandbyListeningForCommand ?? false }",
                     "return self.isBusyBesidesSkills || self.agents?.connections.card != nil",
                     "isBusyElsewhere: { [weak self] in self?.isBusyBesidesSkills ?? false },"] {
            XCTAssertEqual(app.components(separatedBy: text).count - 1, 1, text)
        }
    }

    // MARK: A file sheet left by an earlier run

    /// Nobody looks at another window before the user opens the review, and a sheet that is long gone holds back nothing.
    func testALeftFileSheetIsLookedAtOnlyAfterTheCardWasAnswered() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent)
        let guardian = try XCTUnwrap(library.review?.sheets)
        let note = L10n.tr("skills.file.sheet_open")
        func notes() -> Int { panel.model.messages.filter { $0.text == note }.count }
        let open = SkillFileSheet(id: "s", owner: .unverified, parentWindow: nil, source: nil, path: nil, picksOneFile: nil, followsPress: nil,
                                  isOnlyOne: nil, isInFront: nil)
        guardian.opened(over: SkillWindowHandle(identity: "window-1"))

        // A no needs no look.
        let declined = await run(agent)
        try await answerCard(false)
        try await expect("denied", agent, declined)
        XCTAssertEqual(sheets.looks, 0)

        // Still there, or nobody can tell: no review, and the user hears why nothing opens.
        for (number, look) in [SkillFileSheet.Look.open(open), .opening, .unreadable].enumerated() {
            sheets.look = look
            let request = await run(agent, [("title", "text", title)])
            _ = try await card()
            XCTAssertEqual(sheets.looks, number, "not while the card waits")
            try await answerCard(true)
            let code = try await expect("error", agent, request)
            XCTAssertEqual(code, "busy")
            XCTAssertEqual(sheets.looks, number + 1)
            XCTAssertEqual(notes(), number + 1)
            XCTAssertNil(library.review?.model)
            XCTAssertTrue(guardian.mayBeOpen)
        }

        // What changes during the look counts right after it. Not a word over the user's own.
        sheets.look = .open(open)
        sheets.onLook = { [unowned self] in isVoiceActive = true }
        let spoken = await run(agent)
        try await answerCard(true)
        let busy = try await expect("error", agent, spoken)
        XCTAssertEqual(busy, "busy")
        XCTAssertEqual(notes(), 3)
        isVoiceActive = false
        sheets.look = .none
        let gone = await run(agent)
        try await answerCard(true)
        let busyToo = try await expect("error", agent, gone, "the sheet is gone, but the user speaks")
        XCTAssertEqual(busyToo, "busy")
        XCTAssertNil(library.review?.model)
        isVoiceActive = false
        guardian.opened(over: SkillWindowHandle(identity: "window-1"))
        sheets.onLook = { [unowned self] in _ = access.set(.shelf, false, for: agent.connection) }
        let looks = sheets.looks
        let lost = await run(agent, [("title", "text", title)])
        try await answerCard(true)
        try await eventually { self.sheets.looks == looks + 1 }
        for _ in 0..<20 { await Task.yield() }
        let refused = await status(agent, lost)
        XCTAssertEqual(refused["code"], .string("permission_required"))
        XCTAssertNil(library.review?.model, "the consent is gone")
        sheets.onLook = {}
        access.set(.shelf, true, for: agent.connection)

        // Closed meanwhile: one look, and the review opens.
        guardian.opened(over: SkillWindowHandle(identity: "window-1"))
        let before = sheets.looks
        let request = await run(agent, [("title", "text", title)])
        _ = try await card()
        XCTAssertEqual(sheets.looks, before)
        XCTAssertTrue(guardian.mayBeOpen)
        let model = try await openReview()
        XCTAssertEqual(sheets.looks, before + 1)
        XCTAssertFalse(guardian.mayBeOpen)
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL"])
        try await expect("in_review", agent, request)
        XCTAssertEqual(form.reads, 0)
        library.review?.closeNow()
        assertNothingLeaked()
    }

    // MARK: Rights, cancelling and leaving

    func testLosingAccessCancellingAndLeavingStopItAtEveryMoment() async throws {
        for way in ["shelf", "skills", "disconnect", "cancel", "leave"] {
            for moment in ["card", "review", "run"] {
                let name = "\(way) during \(moment)"
                let agent = try await agent()
                let title = try await add("SEKRET-TYTUL", agent)
                let request = await run(agent, [("title", "text", title)])
                var model: SkillReviewModel?
                let reads = form.reads, edits = form.edits.count
                if moment == "card" {
                    _ = try await card()
                } else {
                    model = try await openReview()
                    model?.setData("SEKRET-TAG \(name)", for: .tags)
                    await check(model!)
                }
                if moment == "run" {
                    form.title = "SEKRET-TERAZ"
                    await model!.check()
                    form.holdsEdit = true
                    try await approveStart(model!)
                    try await eventually { self.form.isHeld }
                    XCTAssertEqual(form.edits.count, edits + 1, name)
                }
                let sent = sessions.map(\.sent.count).reduce(0, +)

                switch way {
                case "shelf": access.set(.shelf, false, for: agent.connection)
                case "skills": access.set(.skills, false, for: agent.connection)
                case "disconnect": access.disconnect(agent.connection)
                case "cancel": await call(agent, "request_cancel", ["session": .string(agent.session), "request_id": request["request_id"]!, "request_key": .string("stop")])
                default: agent.client.close()
                }

                switch moment {
                case "card":
                    try await eventually { self.panel.model.skillStartCard == nil }
                    XCTAssertNil(panel.model.skillStartCard, name)
                    XCTAssertNil(library.review?.model, name)
                    XCTAssertEqual(form.reads, reads, name)
                case "review":
                    try await eventually { model?.isOver == true }
                    XCTAssertEqual(model?.stage, .failed(.requestOver), name)
                    XCTAssertEqual(model?.data, [:], name)
                    XCTAssertEqual(form.edits.count, edits, name)
                default:
                    try await eventually { model?.run?.ending != nil }
                    form.letGo()
                    try await eventually { model?.isStarting == false }
                    XCTAssertEqual(model?.run?.ending, .stopped, name)
                    XCTAssertEqual(form.edits.count, edits + 1, "\(name): the edit under way was the last one")
                    XCTAssertEqual(model?.run?.fields.first?.isDone, false, "\(name): the user sees what is in doubt")
                    // The user can't go on with the agent's data either, unless the agent only cancelled.
                    model?.reviewAgain()
                    if way != "cancel" { XCTAssertEqual(model?.stage, .failed(.requestOver), "\(name): known before the user types") }
                    let before = form.reads
                    await model?.pointToWindow()
                    if way != "cancel" {
                        XCTAssertEqual(model?.stage, .failed(.requestOver), name)
                        XCTAssertEqual(form.reads, before, name)
                    }
                }
                XCTAssertEqual(sessions.map(\.sent.count).reduce(0, +), sent, "\(name): the model hears nothing more")
                if way == "cancel" {
                    let code = try await expect("interrupted", agent, request, name)
                    XCTAssertNil(code)
                }
                library.review?.closeNow()
                if way != "leave" { agent.client.close() }
                try await eventually { !self.access.connections.contains { $0.id == agent.connection && $0.openChannels > 0 } }
                form.isUnsaved = false
                form.title = "SEKRET-TERAZ"
                form.tags = ["a", "b"]
            }
        }
        assertNothingLeaked()
    }

    /// The consent is asked for right where something is about to happen, without waiting for the news to come round.
    func testAConsentTakenBackCountsAtOnceBeforeTheNextStep() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent)
        _ = await run(agent, [("title", "text", title)])
        var model = try await openReview()
        model.setData("SEKRET-TAG", for: .tags)
        await check(model)
        XCTAssertTrue(model.canStart)
        access.set(.shelf, false, for: agent.connection)
        model.askToStart()
        XCTAssertNil(model.question)
        XCTAssertEqual(model.stage, .failed(.requestOver))

        // With the OK already given, before the first edit.
        access.set(.shelf, true, for: agent.connection)
        _ = await run(agent, [("title", "text", title)])
        model = try await openReview()
        model.setData("SEKRET-TAG", for: .tags)
        await check(model)
        form.onActivate = { [unowned self] in _ = access.set(.shelf, false, for: agent.connection) }
        try await approveStart(model)
        try await eventually { !model.isStarting && model.isOver }
        form.onActivate = {}
        XCTAssertNil(model.run)
        XCTAssertEqual(sessions.count + form.edits.count, 0)

        // Materials the user chose alone don't depend on the Shelf.
        let request = await run(agent)
        model = try await openReview()
        model.setData("własny", for: .title)
        model.setData("tag", for: .tags)
        access.set(.shelf, true, for: agent.connection)
        await check(model)
        access.set(.shelf, false, for: agent.connection)
        try await approveStart(model)
        try await expect("your_turn", agent, request)
        XCTAssertEqual(form.title, "własny")
    }

    /// The Shelf is taken back with the title already in the form: right before the picture is given, and while it is.
    func testLosingTheShelfAroundTheHandoverOfThePictureStopsRightThere() async throws {
        await end()
        AccessibleTexts.enable(true)
        let png = try picture()
        let measured = FileManager.default.temporaryDirectory.appendingPathComponent("hg27-\(UUID().uuidString.prefix(6)).png")
        try png.write(to: measured)
        defer { try? FileManager.default.removeItem(at: measured) }
        for moment in ["the sheet has just opened", "the last look at the sheet", "the sheet is taking the file"] {
            let isGiving = moment == "the sheet is taking the file"
            let desk = LocalFormDesk()
            try await desk.open("pl", prefilled: true, picture: measured)
            try await begin(desk: desk)
            let agent = try await agent()
            let title = try await add("SEKRET-TYTUL", agent)
            let saved = await shelf.addAgentImageForMCP(png, author: "Klient") { true }
            let image = try saved.get().id
            let request = await run(agent, [("title", "text", title), ("thumbnail", "image", image.uuidString)], skill: "film-obraz")
            let model = try await openReview()
            // WebKit works in processes of its own, so the short waits are real and longer here.
            model.sleep = { try? await Task.sleep(for: $0 < .seconds(1) ? $0 * 5 : $0) }
            await model.pointToWindow()
            let plan = try XCTUnwrap(model.plan, moment)
            XCTAssertEqual(plan.materials.map(\.number), [3], moment)
            replies = ["put title #3\nattach thumbnail \(try XCTUnwrap(plan.attachment).reference)\ndone"]
            var openLooks = 0
            desk.holdsChoice = isGiving
            desk.onSheet = { [unowned self] _ in
                guard desk.form.openSheet != nil, !isGiving else { return }
                openLooks += 1
                if openLooks == (moment == "the sheet has just opened" ? 1 : 2) { _ = access.set(.shelf, false, for: agent.connection) }
            }
            try await approveStart(model)
            if isGiving {
                try await eventually(within: .seconds(60)) { desk.isHeld }
                XCTAssertTrue(desk.isHeld)
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(desk.given.first)), png, "the untouched original")
                access.set(.shelf, false, for: agent.connection)
            }
            try await eventually(within: .seconds(60)) { model.run?.ending != nil }
            XCTAssertEqual(model.run?.ending, .stopped, "\(moment): also before the sheet answers")
            let looks = desk.looks, sent = sessions.map(\.sent.count)
            desk.letGo()
            try await eventually(within: .seconds(60)) { model.isSettled }

            // What was done stays and is told, and nothing follows it.
            let run = try XCTUnwrap(model.run)
            XCTAssertEqual(run.fields.map(\.role), [.title], moment)
            XCTAssertEqual(run.fields.map(\.isDone), [true], moment)
            XCTAssertEqual(run.file, isGiving ? .given : .opening, moment)
            XCTAssertEqual(desk.given.count, isGiving ? 1 : 0, moment)
            XCTAssertEqual(copiesOnDisk().count, isGiving ? 1 : 0, "\(moment): a copy stays only for a form that got it")
            XCTAssertEqual(model.keptForms.flatMap(\.copies).map(\.isChosen), isGiving ? [false] : [], "\(moment): not called chosen")
            XCTAssertEqual(library.review?.sheets?.mayBeOpen, true, "\(moment): nobody saw it close")
            let shown = try await texts(library.review?.window)
            XCTAssertTrue(shown.contains("Praca przerwana. Kolejnych kroków nie będzie."), shown)
            XCTAssertEqual(shown.contains("Sprawdź podgląd miniatury. Zamknij dopiero po zapisaniu."), isGiving, shown)
            XCTAssertTrue(shown.contains("Wpisano i sprawdzono: Tytuł"), shown)
            let refused = await status(agent, request)
            XCTAssertEqual(refused["code"], .string("permission_required"), moment)

            // The Shelf given back later is another consent.
            access.set(.shelf, true, for: agent.connection)
            try await expect("interrupted", agent, request, moment)
            await pass(3600)
            XCTAssertEqual(desk.looks, looks, moment)
            XCTAssertEqual(sessions.map(\.sent.count), sent, moment)
            XCTAssertEqual(desk.edits.count, 1, moment)
            XCTAssertEqual(desk.presses, ["Miniatura"], moment)
            XCTAssertEqual(desk.form.requests.count, 0, "\(moment): nothing was saved")
            model.reviewAgain()
            await model.pointToWindow()
            XCTAssertEqual(model.stage, .failed(.requestOver), moment)
            XCTAssertNil(model.image, moment)
            XCTAssertEqual(copiesOnDisk().count, isGiving ? 1 : 0, "\(moment): until the user closes the window")
            library.review?.closeNow()
            XCTAssertEqual(copiesOnDisk().count, 0, moment)
            let original = try await shelf.original(for: image).data
            XCTAssertEqual(original, png, "\(moment): the Shelf keeps its own")
            assertNothingLeaked()
            replies = ["put title #1\nput tags #2\ndone"]
            await end()
        }
        try await begin()
    }

    private func copiesOnDisk() -> [URL] {
        (FileManager.default.enumerator(at: root.appendingPathComponent("kopie"), includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { !$0.hasDirectoryPath }
    }

    // MARK: The skill and its materials

    func testTheVersionAndTheRolesMustFitAndAreCheckedAgain() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent)
        let now = await version(agent), other = await version(agent, of: "film-obraz")
        XCTAssertNotEqual(now.id, other.id)
        for (name, skill, read, materials, code) in [
            ("missing", "nie-ma", now, [], "skill_unavailable"),
            ("another revision", "film-test", MCPSkillVersion(revision: 2, id: now.id), [], "skill_changed"),
            ("the mark of another skill", "film-test", other, [], "skill_changed"),
            ("a made up mark", "film-test", MCPSkillVersion(revision: 1, id: "x"), [], "skill_changed"),
            ("a role of another skill", "film-test", now, [("thumbnail", "image", title)], "role_refused"),
            ("a role of no such field", "film-test", now, [("description", "text", title)], "role_refused"),
        ] as [(String, String, MCPSkillVersion, [(key: String, type: String, id: String)], String)] {
            let request = await run(agent, materials, skill: skill, read: read)
            let found = try await expect("error", agent, request, name)
            XCTAssertEqual(found, code, name)
            XCTAssertNil(panel.model.skillStartCard, name)
        }

        // Changed while the card waits, and after the review opened.
        for isOpen in [false, true] {
            let request = await run(agent, [("title", "text", title)])
            let model = isOpen ? try await openReview() : nil
            if !isOpen { _ = try await card() }
            let base = try await store.editBase(name: "film-test")
            _ = try await store.update(base: base, markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nInna treść \(isOpen).",
                                       assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi"]))
            if let model { await model.pointToWindow() } else { try await answerCard(true) }
            let code = try await expect("error", agent, request)
            XCTAssertEqual(code, "skill_changed")
            XCTAssertEqual(form.reads, 0, "no window was read for it")
            if let model {
                XCTAssertEqual(model.stage, .failed(.skillChanged))
                XCTAssertTrue(model.data.isEmpty && model.request.goal.isEmpty && model.request.arguments.isEmpty, "nothing of the agent stays")
            } else {
                XCTAssertNil(library.review?.model)
                XCTAssertEqual(panel.model.messages.filter { $0.text == L10n.tr("skills.agent.changed") }.count, 1, "the user hears why nothing opened")
            }
        }
        XCTAssertEqual(sessions.count, 0)
        assertNothingLeaked()
    }

    /// Removed and added again: the same name and the same number, but not what the agent read.
    func testAnotherSkillOfTheSameNameAndRevisionNeedsAFreshReading() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent)
        func replace(_ text: String) async throws {
            _ = try await store.remove(base: store.editBase(name: "film-test"))
            _ = try await store.approve(markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\n\(text)",
                                        assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi"]))
        }

        // Before the request.
        let old = await version(agent)
        try await replace("Zupełnie inny skill.")
        let fresh = await version(agent)
        XCTAssertEqual(old.revision, fresh.revision)
        XCTAssertNotEqual(old.id, fresh.id)
        let refused = await run(agent, [("title", "text", title)], read: old, key: "stary")
        let code = try await expect("error", agent, refused)
        XCTAssertEqual(code, "skill_changed")
        XCTAssertNil(panel.model.skillStartCard, "no card for something the agent didn't read")

        // While the card waits.
        let waiting = await run(agent, [("title", "text", title)], read: fresh)
        _ = try await card()
        try await replace("Jeszcze inny skill.")
        try await answerCard(true)
        let later = try await expect("error", agent, waiting)
        XCTAssertEqual(later, "skill_changed")
        XCTAssertNil(library.review?.model)
        XCTAssertEqual(form.reads + sessions.count + form.edits.count, 0)

        // The old request stays refused, and a fresh reading works.
        let repeated = await run(agent, [("title", "text", title)], read: old, key: "stary")
        XCTAssertEqual(repeated["request_id"], refused["request_id"])
        XCTAssertEqual(repeated["code"], .string("skill_changed"))
        let request = await run(agent, [("title", "text", title)])
        let model = try await openReview()
        XCTAssertTrue(model.skill.document.rawMarkdown.contains("Jeszcze inny skill."))
        model.setData("SEKRET-TAG", for: .tags)
        await check(model)
        try await approveStart(model)
        try await expect("your_turn", agent, request)
        assertNothingLeaked()
    }

    func testMaterialsAreReadOnlyAfterTheReviewOpensAndMissingOnesAreTheUsers() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent), gone = try await add("SEKRET-TAG", agent)
        // Taken off the Shelf while the card waits. So nothing had been read before.
        let request = await run(agent, [("title", "text", title), ("tags", "text", gone)])
        _ = try await card()
        try await shelf.trash(XCTUnwrap(UUID(uuidString: gone)))
        var model = try await openReview()
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL"])
        XCTAssertEqual(model.missingMaterials, [.tags])
        AccessibleTexts.enable(true)
        let shown = try await texts(library.review?.window)
        XCTAssertTrue(shown.contains("Agent wskazał wpis z Półki, którego nie da się odczytać albo który się zmienił. Podaj ten materiał tutaj."))
        let waiting = await status(agent, request)
        XCTAssertEqual(waiting["state"], .string("in_review"), "the client isn't told")
        XCTAssertNil(waiting["code"])
        model.setData("tag", for: .tags)
        XCTAssertEqual(model.missingMaterials, [])
        await check(model)
        try await approveStart(model)
        try await expect("your_turn", agent, request)
        XCTAssertEqual(form.tags, ["tag"])
        library.review?.closeNow()

        // The untouched original of an agent's picture.
        let png = try picture()
        let saved = await shelf.addAgentImageForMCP(png, author: "Klient") { true }
        let image = try XCTUnwrap(try? saved.get().id.uuidString)
        _ = await run(agent, [("title", "text", title), ("thumbnail", "image", image)], skill: "film-obraz")
        model = try await openReview()
        XCTAssertEqual(model.image?.data, png)
        XCTAssertEqual(model.missingMaterials, [])
        XCTAssertFalse(model.hasInput, "nothing the user would lose")
        library.review?.closeNow()

        // An entry of the other type ends the request, and nothing of it stays.
        for materials in [[("title", "text", title), ("thumbnail", "image", title)], [("title", "text", image)]] as [[(key: String, type: String, id: String)]] {
            let wrong = await run(agent, materials, skill: "film-obraz")
            model = try await openReview()
            let code = try await expect("error", agent, wrong)
            XCTAssertEqual(code, "role_refused")
            XCTAssertEqual(model.stage, .failed(.wrongMaterial))
            XCTAssertEqual(model.data, [:])
            XCTAssertNil(model.image)
        }
        XCTAssertEqual(announced.last, "Wpis z Półki ma inny typ, niż przyjmuje ten skill. Odrzuciłem prośbę agenta i niczego nie uruchomiłem.")
        assertNothingLeaked()
    }

    private func picture(shade: UInt8 = 0) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 36, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 256, bitsPerPixel: 32))
        for index in 0..<(256 * 36) { bitmap.bitmapData?[index] = index % 4 == 3 ? 255 : UInt8(index % 251) &+ shade }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    // MARK: Ticket 28, a film with materials from T3 Code

    /// Two sessions of one connection of T3 Code, approved once, with one shared folder for pictures.
    private func t3Sessions() async throws -> (first: Agent, second: Agent, folder: URL) {
        let folder = root.appendingPathComponent("obrazy", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code")), directory = root.appendingPathComponent("m")
        func open() async -> PipeClient {
            await Task.detached { PipeClient(directory, name: "T3 Code", connection: made.id.uuidString, secret: made.secret, asProcess: true) }.value
        }
        let first = await open()
        let status = await first.call("pair_status")
        let code = try XCTUnwrap(status?["code"]?.string)
        try await eventually { self.shown.withLock { $0?.code } == code }
        XCTAssertTrue(server.answer(try XCTUnwrap(shown.withLock { $0?.id }), approve: true, grants: [.skills, .shelf]))
        XCTAssertTrue(access.share(try MCPFolder.choose(folder, home: root.appendingPathComponent("dom"), data: root.appendingPathComponent("dane")),
                                   with: .permanent(made.id)))
        let second = await open()
        for client in [first, second] {
            let session = await client.call("pair_status")?["session"]?.string
            agents.append(Agent(client: client, session: try XCTUnwrap(session, "the second session needs no other card"), connection: .permanent(made.id)))
        }
        XCTAssertNotEqual(agents[0].session, agents[1].session)
        return (agents[0], agents[1], folder)
    }

    /// The agent saves the file in the folder and adds it by its name.
    private func addPicture(_ png: Data, _ agent: Agent, in folder: URL) async throws -> String {
        try png.write(to: folder.appendingPathComponent("miniatura.png"))
        let answer = await call(agent, "shelf_add", ["session": .string(agent.session), "request_key": .string(UUID().uuidString), "file": .string("miniatura.png")])
        guard case .array(let ids)? = answer["result_ids"] else { throw CancellationError() }
        return try XCTUnwrap(ids.first?.string)
    }

    /// At once, as the Shelf's window or another program would do it between two steps.
    private func alterEntry(_ id: String, _ way: String) {
        let folder = shelf.directory(for: UUID(uuidString: id)!), json = folder.appendingPathComponent("note.json")
        do {
            if way == "removed" {
                try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("kosz/\(UUID().uuidString)"))
            } else {
                var note = try JSONDecoder().decode(ClipNote.self, from: Data(contentsOf: json))
                note.quote = way == "respelled" ? note.quote.decomposedStringWithCanonicalMapping : "SEKRET-PODMIANA"
                try JSONEncoder().encode(note).write(to: json)
            }
        } catch { XCTFail("\(way): \(error)") }
    }

    private func openDesk(_ language: String = "pl") async throws -> LocalFormDesk {
        let measured = FileManager.default.temporaryDirectory.appendingPathComponent("hg28-\(UUID().uuidString.prefix(6)).png")
        try picture(shade: 90).write(to: measured)
        defer { try? FileManager.default.removeItem(at: measured) }
        let desk = LocalFormDesk()
        try await desk.open(language, prefilled: true, picture: measured)
        try await begin(polish: language == "pl", desk: desk)
        return desk
    }

    /// What a model writes that puts in everything it may.
    private func replyWithEverything(_ model: SkillReviewModel) throws {
        let plan = try XCTUnwrap(model.plan)
        replies = [(plan.materials.map { "put \($0.role.rawValue) #\($0.number)" } + (plan.attachment.map { ["attach thumbnail \($0.reference)"] } ?? []) + ["done"]).joined(separator: "\n")]
    }

    func testASessionOfT3PreparesItsFilmFromItsOwnThreeEntriesAndTheUserSaves() async throws {
        await end()
        AccessibleTexts.enable(true)
        for language in ["pl", "en"] {
            let desk = try await openDesk(language)
            let (a, b, folder) = try await t3Sessions()
            let png = try picture(), foreign = try picture(shade: 40)
            let title = try await add("SEKRET-TYTUL A", a), tags = try await add("SEKRET-TAG A, drugi", a), image = try await addPicture(png, a, in: folder)
            // The other session works on another film, in the same folder and under the same file name.
            _ = try await add("SEKRET-TYTUL B", b)
            _ = try await add("SEKRET-TAG B", b)
            let foreignImage = try await addPicture(foreign, b, in: folder)
            XCTAssertNotEqual(image, foreignImage)

            let request = await run(a, [("title", "text", title), ("tags", "text", tags), ("thumbnail", "image", image)], skill: "film-trzy", film: "FILM_A")
            let model = try await openReview()
            model.sleep = { try? await Task.sleep(for: $0 < .seconds(1) ? $0 * 5 : $0) }
            await check(model)
            // Later entries of the other session, and its own request, change nothing here.
            _ = try await add("SEKRET-TYTUL B2", b)
            _ = try await addPicture(foreign, b, in: folder)
            let second = await run(b, skill: "film-trzy")
            let busy = try await expect("error", b, second)
            XCTAssertEqual(busy, "busy")
            let hidden = await status(b, request)
            XCTAssertEqual(hidden["code"], .string("request_not_found"))
            await model.check()

            XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL A", .tags: "SEKRET-TAG A, drugi"])
            XCTAssertEqual(model.image?.data, png, "the original, not its preview")
            let plan = try XCTUnwrap(model.plan)
            XCTAssertEqual(plan.target.film, "FILM_A")
            XCTAssertEqual(plan.target.channel, "Kanał testowy A")
            XCTAssertEqual(plan.changedByHyperglide.count, 3)
            let review = try await texts(library.review?.window)
            for text in ["T3 Code", "FILM_A", "Kanał testowy A", "SEKRET-TYTUL A"] { XCTAssertTrue(review.contains(text), "\(text) in \(review)") }
            XCTAssertFalse(review.contains("TYTUL B") || review.contains("TAG B"))
            XCTAssertEqual(desk.edits.count + desk.presses.count + sessions.count, 0)

            try replyWithEverything(model)
            try await approveStart(model)
            try await eventually(within: .seconds(60)) { model.run?.ending != nil }
            XCTAssertEqual(model.run?.ending, .fileChosen)
            try await expect("your_turn", a, request)
            XCTAssertTrue(desk.edits.allSatisfy { $0.target.film == "FILM_A" && $0.target.channel == "Kanał testowy A" })
            XCTAssertEqual(desk.given.count, 1)
            XCTAssertEqual(desk.form.requests.count, 0, "nothing was saved or sent")
            for secret in ["SEKRET-TYTUL", "SEKRET-TAG", folder.lastPathComponent, "miniatura.png", title, image] {
                XCTAssertFalse(sessions[0].sent.joined().contains(secret), secret)
            }

            // Only now the user saves, and the page sends exactly what the first session gave.
            let isSaved = try await desk.form.saveByHand()
            XCTAssertTrue(isSaved)
            XCTAssertEqual(desk.form.requests.map(\.path), ["/api/file", "/api/save"])
            XCTAssertEqual(desk.form.requests.first?.body, png)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(desk.form.requests.last).body) as? [String: Any])
            let fields = try XCTUnwrap(body["fields"] as? [String: Any])
            XCTAssertEqual(fields["title"] as? String, "SEKRET-TYTUL A")
            XCTAssertEqual(fields["tags"] as? [String], ["SEKRET-TAG A", "drugi"])
            assertNothingLeaked(["miniatura.png"])
            await end()
        }
        try await begin()
    }

    /// The consent covers the whole Shelf (spec v6 §4), so a session may name an entry of another one. It never comes by itself,
    /// and the user sees it before anything starts.
    func testAnEntryOfAnotherSessionComesOnlyWhenNamedAndTheUserSeesIt() async throws {
        AccessibleTexts.enable(true)
        let (a, b, _) = try await t3Sessions()
        let title = try await add("SEKRET-TYTUL A", a), foreign = try await add("SEKRET-TAG B", b)
        _ = try await add("SEKRET-TYTUL B", b)
        let alone = await run(a, [("title", "text", title)])
        var model = try await openReview()
        await check(model)
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL A"], "missing tags aren't looked for")
        XCTAssertEqual(form.edits.count, 0)
        library.review?.closeNow()
        try await expect("denied", a, alone)

        _ = await run(a, [("title", "text", title), ("tags", "text", foreign)])
        model = try await openReview()
        await check(model)
        XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL A", .tags: "SEKRET-TAG B"])
        let review = try await texts(library.review?.window)
        XCTAssertTrue(review.contains("SEKRET-TAG B"))
        XCTAssertEqual(sessions.count + form.edits.count, 0)
        assertNothingLeaked()
    }

    /// The entry of the tags changes at each moment. The title was approved with it, and what is already in the form stays.
    func testAnEntryThatChangedOrIsGoneIsNeverUsed() async throws {
        AccessibleTexts.enable(true)
        let agent = try await agent()
        for way in ["removed", "changed", "respelled"] {
            for moment in ["review", "ok", "run"] {
                let name = "\(way) during \(moment)"
                let title = try await add("SEKRET-TYTUL", agent), tags = try await add("SEKRET-TAG \u{E9}", agent)
                let request = await run(agent, [("title", "text", title), ("tags", "text", tags)])
                let model = try await openReview()
                XCTAssertEqual(model.data[.tags], "SEKRET-TAG \u{E9}", name)
                let edits = form.edits.count, talks = sessions.count
                if moment == "review" { alterEntry(tags, way) }
                await check(model)
                if moment == "ok" { form.onActivate = { [unowned self] in form.onActivate = {}; alterEntry(tags, way) } }
                if moment == "run" { form.afterEdit = { [unowned self] _ in form.afterEdit = { _ in }; alterEntry(tags, way) } }
                if moment != "review" { try await approveStart(model) }

                if moment == "run" {
                    try await eventually { model.run?.ending != nil && model.isSettled }
                    XCTAssertEqual(model.run?.ending, .materialChanged, name)
                    XCTAssertEqual(form.edits.count, edits + 1, name)
                    XCTAssertEqual(form.title, "SEKRET-TYTUL", name)
                    XCTAssertEqual(form.tags, ["a", "b", "c", "d", "e"], name)
                    XCTAssertEqual(model.run?.fields.map(\.role), [.title], name)
                    XCTAssertEqual(model.run?.fields.map(\.isDone), [true], "\(name): it was put in and seen there")
                    let shown = try await texts(library.review?.window)
                    XCTAssertTrue(shown.contains("Wpis z Półki zmienił się albo zniknął po Twojej zgodzie, więc nie idę dalej."), shown)
                    XCTAssertTrue(shown.contains("Wpisano i sprawdzono: Tytuł"), shown)
                    let code = try await expect("error", agent, request, name)
                    XCTAssertEqual(code, "skill_incomplete", name)
                } else {
                    try await eventually { model.isSettled && model.question == nil && !model.missingMaterials.isEmpty }
                    XCTAssertNil(model.run, name)
                    XCTAssertEqual(model.startNotice, moment == "ok" ? .changed : nil, name)
                    XCTAssertEqual(model.data, [.title: "SEKRET-TYTUL"], name)
                    XCTAssertEqual(model.missingMaterials, [.tags], name)
                    XCTAssertEqual(form.edits.count, edits, name)
                    XCTAssertEqual(sessions.count, talks, name)
                    try await expect("in_review", agent, request, name)
                    // The user gives their own instead, after a new check and a new OK.
                    model.setData("własny", for: .tags)
                    await model.check()
                    if model.plan?.needsTagsChoice == true { await model.chooseTags(.replace) }
                    try await approveStart(model)
                    try await expect("your_turn", agent, request, name)
                    XCTAssertEqual(form.tags, ["własny"], name)
                }
                library.review?.closeNow()
                form.isUnsaved = false
                form.title = "SEKRET-TERAZ"
                form.tags = ["a", "b", "c", "d", "e"]
            }
        }
        assertNothingLeaked(["SEKRET-PODMIANA"])
    }

    func testAPictureTakenOffTheShelfAfterTheOKIsNotGiven() async throws {
        await end()
        AccessibleTexts.enable(true)
        for isOpen in [false, true] {
            let name = isOpen ? "the sheet is open" : "before the button"
            let desk = try await openDesk()
            let (agent, _, folder) = try await t3Sessions()
            let title = try await add("SEKRET-TYTUL", agent), tags = try await add("SEKRET-TAG", agent)
            let image = try await addPicture(picture(), agent, in: folder)
            let request = await run(agent, [("title", "text", title), ("tags", "text", tags), ("thumbnail", "image", image)], skill: "film-trzy")
            let model = try await openReview()
            model.sleep = { try? await Task.sleep(for: $0 < .seconds(1) ? $0 * 5 : $0) }
            await check(model)
            try replyWithEverything(model)
            var isAltered = false
            desk.onSheet = { [unowned self] _ in
                guard !isAltered, (desk.form.openSheet != nil) == isOpen else { return }
                isAltered = true
                XCTAssertEqual(copiesOnDisk().count, 1, "\(name): the private copy is already made")
                alterEntry(image, "removed")
            }
            try await approveStart(model)
            try await eventually(within: .seconds(60)) { model.run?.ending != nil && model.isSettled }
            XCTAssertTrue(isAltered, name)
            XCTAssertEqual(model.run?.ending, .materialChanged, name)
            XCTAssertEqual(desk.given.count, 0, name)
            XCTAssertEqual(desk.presses, isOpen ? ["Miniatura"] : [], name)
            XCTAssertEqual(copiesOnDisk().count, 0, name)
            XCTAssertEqual(model.run?.fields.map(\.isDone), [true, true], name)
            XCTAssertEqual(desk.form.requests.count, 0, name)
            let shown = try await texts(library.review?.window)
            XCTAssertEqual(shown.contains("Okno wyboru pliku może być jeszcze otwarte."), isOpen, "\(name): \(shown)")
            let code = try await expect("error", agent, request, name)
            XCTAssertEqual(code, "skill_incomplete", name)
            await end()
        }
        try await begin()
    }

    /// The film or the channel in the chosen window is another one by the time of the OK.
    func testAnotherFilmOrChannelBetweenTheReviewAndTheFirstStepStopsTheStart() async throws {
        let agent = try await agent()
        let title = try await add("SEKRET-TYTUL", agent), tags = try await add("SEKRET-TAG", agent)
        for what in ["film", "channel"] {
            let request = await run(agent, [("title", "text", title), ("tags", "text", tags)])
            let model = try await openReview()
            await check(model)
            form.onActivate = { [unowned self] in if what == "film" { form.film = "FILM_B" } else { form.channel = "SEKRET-KANAL B" } }
            try await approveStart(model)
            try await eventually { model.isSettled && model.startNotice != nil }
            form.onActivate = {}
            XCTAssertEqual(model.startNotice, .changed, what)
            XCTAssertNil(model.run, what)
            XCTAssertEqual(model.plan?.blockers, [.targetChanged], what)
            await model.check()
            XCTAssertFalse(model.canStart, "\(what): checking again is no yes to it")
            XCTAssertEqual(sessions.count + form.edits.count, 0, what)
            try await expect("in_review", agent, request, what)
            library.review?.closeNow()
            (form.film, form.channel) = ("FILM_A", "SEKRET-KANAL")
        }
        assertNothingLeaked(["FILM_B"])
    }

    /// What the user typed or picked instead of the agent's entries doesn't depend on those any more.
    func testTheUsersOwnTitleAndPictureReplaceTheAgentsAndOutliveItsEntries() async throws {
        await end()
        let desk = try await openDesk()
        let (agent, _, folder) = try await t3Sessions()
        let title = try await add("SEKRET-TYTUL", agent), image = try await addPicture(picture(), agent, in: folder)
        let request = await run(agent, [("title", "text", title), ("thumbnail", "image", image)], skill: "film-obraz")
        let model = try await openReview()
        model.sleep = { try? await Task.sleep(for: $0 < .seconds(1) ? $0 * 5 : $0) }
        let own = try picture(shade: 70), file = root.appendingPathComponent("wlasna.png")
        try own.write(to: file)
        picked = file
        model.setData("własny tytuł", for: .title)
        await model.chooseImage(over: library.review?.window)
        await check(model)
        XCTAssertEqual(model.image?.data, own)
        alterEntry(title, "removed")
        alterEntry(image, "removed")
        try replyWithEverything(model)
        try await approveStart(model)
        try await eventually(within: .seconds(60)) { model.run?.ending != nil }
        XCTAssertEqual(model.run?.ending, .fileChosen)
        try await expect("your_turn", agent, request)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(desk.given.first)), own)
        XCTAssertEqual(model.run?.fields.map(\.seen), [.text("własny tytuł")])
        XCTAssertEqual(desk.form.requests.count, 0)
        assertNothingLeaked(["wlasna.png"])
    }

    // MARK: What the run did

    func testAnUnclearEndIsAnErrorWithoutDetailsAndNeverARefusal() async throws {
        let agent = try await agent()
        // The film changes after the first edit.
        form.afterEdit = { [unowned self] _ in form.film = "FILM_B" }
        let request = await run(agent)
        var model = try await openReview()
        model.setData("własny", for: .title)
        model.setData("tag", for: .tags)
        await check(model)
        try await approveStart(model)
        let code = try await expect("error", agent, request)
        XCTAssertEqual(code, "skill_incomplete")
        XCTAssertEqual(model.run?.ending, .windowChanged)
        library.review?.closeNow()
        form.afterEdit = { _ in }
        form.film = "FILM_A"
        form.isUnsaved = false

        // Paused by the user and taken back to the data: the same request goes on, but closing it now is no plain refusal.
        let paused = await run(agent)
        model = try await openReview()
        model.setData("drugi", for: .title)
        model.setData("tag", for: .tags)
        await check(model)
        form.holdsEdit = true
        try await approveStart(model)
        try await eventually { self.form.isHeld }
        model.userTookOver()
        form.letGo()
        try await eventually { !model.isStarting }
        try await expect("running", agent, paused)
        model.changeData()
        try await expect("in_review", agent, paused)
        library.review?.closeNow()
        let left = try await expect("error", agent, paused)
        XCTAssertEqual(left, "skill_incomplete")
        assertNothingLeaked(["FILM_B"])
    }

    /// The skill changes while its run waits for the user. Going on ends the run too, not only the request.
    func testASkillChangedDuringAPauseLeavesNoRunBehind() async throws {
        let agent = try await agent()
        let request = await run(agent)
        let model = try await openReview()
        model.setData("własny", for: .title)
        model.setData("tag", for: .tags)
        await check(model)
        form.holdsEdit = true
        try await approveStart(model)
        try await eventually { self.form.isHeld }
        model.userTookOver()
        form.letGo()
        try await eventually { model.isSettled && !model.isStarting }
        let run = try XCTUnwrap(model.run), edits = form.edits.count, sent = sessions.map(\.sent.count).reduce(0, +)
        XCTAssertTrue(run.isPaused)

        _ = try await store.update(base: store.editBase(name: "film-test"), markdown: "---\nname: \"film-test\"\ndescription: \"Opis.\"\n---\nInna treść.",
                                   assignments: SkillLocalAssignments(requiredData: ["tytuł", "tagi"]))
        time += 1
        model.currentInput = { [unowned self] in DeliberateDecisionInput(kind: .click, timestamp: time - 0.1) }
        let going = try XCTUnwrap(model.continueUnchanged())
        await going.value
        XCTAssertEqual(model.stage, .failed(.skillChanged))
        XCTAssertFalse(run.isPaused || run.isRunning, "nothing waits behind the message")
        // The user still sees what is in the form already.
        XCTAssertTrue(model.run === run)
        XCTAssertEqual(run.ending, .skillChanged)
        XCTAssertFalse(run.fields.isEmpty)
        AccessibleTexts.enable(true)
        let shown = try await texts(library.review?.window)
        XCTAssertTrue(shown.contains("Skill zmienił się w czasie przerwy"), shown)
        XCTAssertTrue(shown.contains("Tytuł"), shown)
        XCTAssertFalse(shown.contains("Zamknij okno i otwórz go z biblioteki"), shown)
        XCTAssertFalse(model.isWorking)
        XCTAssertTrue(model.data.isEmpty)
        XCTAssertEqual(form.edits.count, edits)
        XCTAssertEqual(sessions.map(\.sent.count).reduce(0, +), sent)
        let code = try await expect("error", agent, request)
        XCTAssertEqual(code, "skill_incomplete", "the form may already be different")
        assertNothingLeaked()
    }

    func testThisCopyOfTheAppCannotStartSkillsWithoutAReader() async throws {
        let plain = SkillLibrary(store: store, studioMode: studio, offscreen: true, announce: { _ in }, yieldToPreviousApp: {})
        let starts = SkillAgentStarts(gate: SkillAgentStartGate(panel: panel, library: plain, isBusyElsewhere: { false }, isVoiceCaptureActive: { false },
                                                                isShortcutSessionActive: { false }, isRecognizingWords: { false }, isStandbyListeningForCommand: { false }), shelf: shelf)
        let end = await starts.startSkillForMCP(MCPSkillStart(client: nil, name: "film-test", version: MCPSkillVersion(revision: 1, id: "x"), goal: "cel"), checkPermit: { true }, report: { _ in })
        XCTAssertEqual(end, .failed(.unsupported))
        XCTAssertNil(panel.model.skillStartCard)
    }
}

/// A window that says it is a sheet, without being shown as one.
@MainActor
private final class SheetStandIn: NSWindow {
    private weak var below: NSWindow?
    override var sheetParent: NSWindow? { below }

    init(over window: NSWindow?) {
        below = window
        super.init(contentRect: NSRect(x: -30_000, y: -30_000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
    }
}

/// No file sheet ever opens here. It only says what a look at one would.
@MainActor
private final class ControlledSheets: SkillFileHands {
    var look = SkillFileSheet.Look.none
    var onLook: () -> Void = {}
    private(set) var looks = 0

    func sheet(over window: SkillWindowHandle) async -> SkillFileSheet.Look {
        looks += 1
        onLook()
        return look
    }
    func mayGive(over window: SkillWindowHandle) -> Bool { false }
    func choose(_ file: URL, in sheet: String, over window: SkillWindowHandle) async -> Bool { false }
}
