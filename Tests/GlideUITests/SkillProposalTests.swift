import AppKit
import GlideTestSupport
import os
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

/// `skills_propose` from two controlled clients through the real server to the library window and back: the review, the last
/// question and everything that must stop it. Synthetic skills in a temporary folder, a fake Keychain, a clock moved by hand,
/// windows off the screen. No model, no other app, no real connection.
@MainActor
final class SkillProposalTests: XCTestCase {
    /// Counts what a start would need. Nothing here may ever ask for it.
    private final class UnusedWindows: SkillWindowSource {
        private(set) var uses = 0
        func pointToWindow() async -> SkillWindowHandle? { uses += 1; return nil }
        func canRead(_ window: SkillWindowHandle) -> Bool { uses += 1; return false }
        func read(_ window: SkillWindowHandle) async -> SkillWindowReading? { uses += 1; return nil }
    }

    private struct Client {
        let pipe: PipeClient
        let session: String
        let id: MCPConnection.ID
    }

    private var temp: URL!
    private var root: URL { temp.appending(path: "s", directoryHint: .isDirectory) }
    private var keychain: FakeSkillIntegrityKeychain!
    private var store: SkillLibraryStore!
    private var library: SkillLibrary!
    private var access: MCPAccess!
    private var server: MCPServer!
    private var windows: UnusedWindows!
    private var studio: GlideStudioMode!
    private let card = OSAllocatedUnfairLock<MCPPairingCard?>(initialState: nil)
    /// Runs inside the library at a step of a change.
    private let atStep = OSAllocatedUnfairLock<(@Sendable (SkillChangeStep) -> Void)?>(initialState: nil)
    private let beforeCommit = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private var clients: [PipeClient] = []
    private var now: TimeInterval = 1000
    private var input: DeliberateDecisionInput?
    private var sleeps: [(Duration, CheckedContinuation<Void, Never>)] = []
    private var announced: [String] = []

    private static func markdown(_ name: String, _ body: String) -> String {
        "---\nname: \"\(name)\"\ndescription: \"Synthetic.\"\n---\n\n\(body)\n"
    }

    private let first = markdown("alpha", "Step one."), second = markdown("alpha", "Step two.")
    private let attachments = ["references/guide.md": Data("Guide\n".utf8), "assets/icon.bin": Data([0, 1, 2, 0xFF])]
    private let assignments = SkillLocalAssignments(requiredData: ["title", "SECRET-ROLE"], apps: ["Safari"])

    override func setUp() async throws {
        try await super.setUp()
        temp = FileManager.default.temporaryDirectory.appending(path: "hg26-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        AppLocalization.shared.setSelection(.polish)
        keychain = FakeSkillIntegrityKeychain()
        store = SkillLibraryStore(root: root, keychain: keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) },
                                  beforeCommitHook: { [beforeCommit] _ in beforeCommit.withLock { $0 }?() },
                                  changeStep: { [atStep] step in atStep.withLock { $0 }?(step) })
        studio = GlideStudioMode(defaults: InMemoryDefaults())
        windows = UnusedWindows()
        library = SkillLibrary(store: store, studioMode: studio, offscreen: true,
                               reviewSetup: SkillReviewSetup(windows: windows, recipient: { SkillRecipient(provider: "Test", model: "Test") }),
                               announce: { [unowned self] in announced.append($0) }, yieldToPreviousApp: {})
        library.uptime = { [unowned self] in now }
        library.currentInput = { [unowned self] in input }
        library.isVoiceOverRunning = { false }
        library.sleep = { [unowned self] time in await withCheckedContinuation { sleeps.append((time, $0)) } }
        access = MCPAccess(storage: ShelfMCPMemoryStorage())
        server = MCPServer(directory: temp.appending(path: "m"), access: access, trust: .controlled(requirement: nil),
                           shelf: NoteArchive(root: temp.appending(path: "p")), skills: store) { [card] new in card.withLock { $0 = new } }
        try server.start()
    }

    override func tearDown() async throws {
        XCTAssertEqual(windows.uses, 0, "nothing may look at a window")
        XCTAssertNil(library.review?.model, "nothing may open the way to a start")
        clients.forEach { $0.close() }
        clients = []
        server.stop()
        library.closeWindowForTesting()
        sleeps.forEach { $0.1.resume() }
        sleeps = []
        (server, access, library, store) = (nil, nil, nil, nil)
        for name in ["items", "revisions", "staging", "pending"] { chmod(root.appending(path: name).path, 0o700) }
        try? FileManager.default.removeItem(at: temp)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    // MARK: Helpers

    private func until(_ line: UInt = #line, _ what: String = "", _ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never happened: \(what)", line: line)
    }

    private func connect(_ name: String, grants: Set<MCPGrant> = [.skills], secret: (UUID, String)? = nil) async throws -> Client {
        let before = Set(access.connections.map(\.id))
        let pipe = PipeClient(temp.appending(path: "m"), name: name, connection: secret?.0.uuidString ?? "id-\(name)", secret: secret?.1, asProcess: true)
        clients.append(pipe)
        let answer = await pipe.call("pair_status")
        let status = try XCTUnwrap(answer)
        let session = try XCTUnwrap(status["session"]?.string)
        if status["state"] == .string("waiting") {
            await until { card.withLock { $0 }?.code == status["code"]?.string }
            XCTAssertTrue(server.answer(try XCTUnwrap(card.withLock { $0 }).id, approve: true, grants: grants))
        }
        let id = secret.map { MCPConnection.ID.permanent($0.0) } ?? access.connections.first { !before.contains($0.id) }?.id
        return Client(pipe: pipe, session: session, id: try XCTUnwrap(id))
    }

    private func read(_ client: Client, _ name: String = "alpha") async -> MCPJSON {
        await client.pipe.call("skills_get", json(["name": .string(name)])) ?? .null
    }

    /// Without `version`, with the one the client can read right now.
    private func propose(_ client: Client, _ operation: String, _ name: String, key: String = UUID().uuidString, revision: Int? = nil,
                         version: String? = nil, _ text: String? = nil) async -> (code: String?, state: String?, id: String) {
        var arguments: [String: MCPJSON] = ["session": .string(client.session), "request_key": .string(key),
                                            "operation": .string(operation), "name": .string(name)]
        if let revision {
            arguments["revision"] = .int(Int64(revision))
            var id = version
            if id == nil { id = await read(client, name)["version_id"]?.string }
            arguments["version_id"] = .string(id ?? "nothing to read")
        }
        arguments["instructions"] = text.map(MCPJSON.string)
        let answer = await client.pipe.call("skills_propose", json(arguments))
        return (answer?["code"]?.string, answer?["state"]?.string, answer?["request_id"]?.string ?? "")
    }

    private func json(_ arguments: [String: MCPJSON]) -> String { String(decoding: MCPJSON.line(MCPJSON.object(arguments)), as: UTF8.self) }

    private func state(_ client: Client, _ id: String) async -> MCPJSON {
        await client.pipe.call("request_status", json(["request_id": .string(id)])) ?? .null
    }

    @discardableResult
    private func cancel(_ client: Client, _ id: String) async -> MCPJSON? {
        await client.pipe.call("request_cancel", json(["session": .string(client.session), "request_id": .string(id), "request_key": .string("c")]))
    }

    private func expect(_ client: Client, _ id: String, _ state: String, code: String? = nil, line: UInt = #line) async {
        await until(line, "\(state) \(code ?? "")") {
            let body = await self.state(client, id)
            return body["state"]?.string == state && body["code"]?.string == code
        }
        // Only the state and a code: no name, revision, path, text or result.
        let body = await self.state(client, id)
        guard case .object(let object) = body else { return XCTFail("no object", line: line) }
        XCTAssertTrue(Set(object.keys).isSubset(of: ["request_id", "state", "code", "message"]), "\(object.keys)", line: line)
    }

    private func seed(_ name: String = "alpha") async throws -> VerifiedSkillSnapshot {
        try await store.approve(markdown: Self.markdown(name, "Step one."), attachments: attachments, assignments: assignments)
    }

    private func contents() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
            if let data = try? Data(contentsOf: root.appending(path: path)) { result[path] = data }
        }
        return result
    }

    private func open(_ index: Int = 0, line: UInt = #line) async throws {
        let proposal = try XCTUnwrap(library.proposals.indices.contains(index) ? library.proposals[index] : nil, line: line)
        await library.openProposal(proposal.id)
        XCTAssertEqual(library.draft?.proposal, proposal, library.problem ?? "", line: line)
        XCTAssertEqual(library.draft?.step, .review, line: line)
    }

    /// A deliberate click, half a second after the question.
    private func click() {
        now += 0.5
        input = DeliberateDecisionInput(kind: .click, timestamp: now)
    }

    private func ask(line: UInt = #line) {
        library.draft?.confirmsAssignments = true
        library.askAboutProposal()
        XCTAssertNotNil(library.draft?.question, line: line)
    }

    private func saveWithClick(line: UInt = #line) async {
        ask(line: line)
        click()
        let saving = library.confirmProposal()
        XCTAssertNotNil(saving, line: line)
        await saving?.value
    }

    // MARK: From two clients to the window

    func testSidebarSearchIncludesProposalsButNeverSearchesTheirPrivateInstructions() async throws {
        let client = try await connect("Agent testowy")
        _ = await propose(client, "add", "film", Self.markdown("film", "PRIVATE-BODY"))
        _ = await propose(client, "add", "podcast", Self.markdown("podcast", "Other."))
        library.query = " /FILM "
        XCTAssertEqual(library.visibleProposals.map(\.name), ["film"])
        library.query = "agent TESTOWY"
        XCTAssertEqual(library.visibleProposals.count, 2)
        library.query = "PRIVATE-BODY"
        XCTAssertTrue(library.visibleProposals.isEmpty)
        // What waits for the user stays in sight, with the way back to it.
        library.show()
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let window = try XCTUnwrap(library.windowForTesting)
        _ = AccessibleTexts.all(in: window)
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let shown = AccessibleTexts.all(in: window)
        XCTAssertTrue(shown.contains("Do przejrzenia (0 z 2)"), "\(shown)")
        XCTAssertTrue(shown.contains("Pokaż wszystkie propozycje"), "\(shown)")
        library.query = ""
        XCTAssertEqual(library.visibleProposals.count, 2)
        XCTAssertNil(library.draft)
    }

    func testComparisonKeepsBlankLinesAndNeverPairsEditsAcrossUnchangedText() {
        let rows: [SkillTextDiff.Row] = [
            .init(kind: .removed, text: "One"), .init(kind: .removed, text: ""),
            .init(kind: .added, text: "Two"), .init(kind: .same, text: "Middle"),
            .init(kind: .added, text: "Only new"), .init(kind: .skipped(8), text: ""),
            .init(kind: .removed, text: "Three"), .init(kind: .added, text: "Four"),
            .init(kind: .added, text: "Five")
        ]
        let pairs = SkillDiffPair.align(rows)
        XCTAssertEqual(pairs.map(\.before), [rows[0], rows[1], nil, nil, nil, rows[6], nil])
        XCTAssertEqual(pairs.map(\.after), [rows[2], nil, nil, rows[4], nil, rows[7], rows[8]])
        XCTAssertEqual(pairs.compactMap(\.context), [rows[3], rows[5]])
        XCTAssertEqual(Set(pairs.map(\.id)).count, pairs.count)
    }

    func testTwoClientsReachTheWindowAndNothingOpensSavesOrStarts() async throws {
        let saved = try await seed()
        let before = try contents()
        let a = try await connect("Agent A"), b = try await connect("Agent B")
        let denied = try await connect("Bez zgody", grants: [.shelf])
        // With the window closed the proposal only waits.
        let one = await propose(a, "update", "alpha", revision: 1, second)
        XCTAssertEqual(one.state, "waiting")
        XCTAssertNil(library.windowForTesting)
        XCTAssertEqual(announced, [])
        library.show()
        let window = try XCTUnwrap(library.windowForTesting)
        await until { self.library.loadState == .ready }
        let two = await propose(b, "add", "nowy", Self.markdown("nowy", "PRIVATE-BODY"))
        XCTAssertEqual(two.state, "waiting")
        let refused = await propose(denied, "remove", "alpha", revision: 1)
        XCTAssertEqual(refused.code, "permission_required")

        XCTAssertEqual(library.proposals.map(\.name), ["alpha", "nowy"])
        XCTAssertEqual(library.proposals.map(\.author), ["Agent A", "Agent B"])
        XCTAssertEqual(library.proposals.map(\.isAuthorConfirmed), [false, false])
        XCTAssertEqual(announced, [L10n.tr("skills.proposal.arrived")])
        XCTAssertNil(library.draft)
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(window.sharingType, .none)
        XCTAssertEqual(library.items.map(\.name), ["alpha"], "a proposal isn't in the library")

        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let expected = [L10n.format("skills.proposal.row.a11y", L10n.tr("skills.proposal.kind.update"), "alpha", "Agent A"),
                        L10n.format("skills.proposal.row.a11y", L10n.tr("skills.proposal.kind.add"), "nowy", "Agent B"),
                        "\(L10n.tr("skills.proposal.section")) (2)"]
        await until(#line, "rows") {
            window.contentView?.layoutSubtreeIfNeeded()
            let texts = AccessibleTexts.all(in: window)
            return expected.allSatisfy { wanted in texts.contains { $0.contains(wanted) } }
        }
        XCTAssertFalse(AccessibleTexts.all(in: window).contains { $0.contains("PRIVATE-BODY") })
        XCTAssertEqual(try contents(), before)
        let kept = try await store.readVerified(name: "alpha")
        XCTAssertEqual(kept, saved)
        await expect(a, one.id, "waiting")
        await expect(b, two.id, "waiting")
        // Each hears only of its own.
        let foreign = await state(b, one.id)
        XCTAssertEqual(foreign["code"], .string("request_not_found"))
    }

    func testAddingSavesExactlyTheReviewedTextAfterTheQuestion() async throws {
        let a = try await connect("Agent A")
        let text = Self.markdown("nowy", "Step.\u{200B} <!-- hidden -->")
        let sent = await propose(a, "add", "nowy", text)
        try await open()
        await expect(a, sent.id, "in_review")
        let draft = try XCTUnwrap(library.draft)
        XCTAssertEqual(draft.comparison?.source, .new)
        XCTAssertEqual(draft.comparison?.files.map(\.path), ["SKILL.md"])
        XCTAssertEqual(draft.reviewedMarkdown, text)
        XCTAssertFalse(draft.needsAssignmentConfirmation)
        XCTAssertEqual(try contents(), [:])

        // The ordinary approval isn't a way around the question.
        let bypassed = await library.approveDraft()
        XCTAssertFalse(bypassed)
        XCTAssertNil(library.confirmProposal())
        XCTAssertEqual(try contents(), [:])

        await saveWithClick()
        await expect(a, sent.id, "done")
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.proposals, [])
        let saved = try await store.readVerified(name: "nowy")
        XCTAssertEqual(saved.revision.revision, 1)
        XCTAssertEqual(saved.filesByPath, ["SKILL.md": Data(text.utf8)])
        XCTAssertEqual(saved.revision.assignments, .empty)
        XCTAssertEqual(library.selectedName, "nowy")
    }

    func testUpdateKeepsAttachmentsAndNeedsTheOldAssignmentsConfirmedAgain() async throws {
        _ = try await seed()
        let a = try await connect("Agent A")
        let key = "same", version = await read(a)["version_id"]?.string
        let sent = await propose(a, "update", "alpha", key: key, revision: 1, version: version, second)
        try await open()
        let draft = try XCTUnwrap(library.draft)
        XCTAssertEqual(draft.comparison?.source, .approved(1))
        XCTAssertEqual(draft.comparison?.instructionRows.filter { $0.kind != .same }.map(\.text).filter { $0.hasPrefix("Step") }, ["Step one.", "Step two."])
        XCTAssertEqual(draft.comparison?.files.map(\.kind), [.changed, .unchanged, .unchanged])
        XCTAssertEqual(draft.comparison?.oldAssignments, assignments)
        XCTAssertEqual(draft.reviewedAssignments, assignments)

        // Without the user's word there is no question.
        library.askAboutProposal()
        XCTAssertNil(library.draft?.question)
        // An edit needs another look and another word.
        library.draft?.confirmsAssignments = true
        library.returnDraftToEdit()
        library.draft?.appsText = "Safari, Finder"
        XCTAssertTrue(library.advanceDraftToReview())
        XCTAssertEqual(library.draft?.confirmsAssignments, false)
        library.askAboutProposal()
        XCTAssertNil(library.draft?.question)
        library.returnDraftToEdit()
        library.draft?.appsText = "Safari"
        XCTAssertTrue(library.advanceDraftToReview())

        await saveWithClick()
        await expect(a, sent.id, "done")
        let saved = try await store.readVerified(name: "alpha")
        XCTAssertEqual(saved.revision.revision, 2)
        XCTAssertEqual(saved.revision.assignments, assignments)
        XCTAssertEqual(saved.filesByPath, attachments.merging(["SKILL.md": Data(second.utf8)]) { $1 })
        // A repetition after the end proposes nothing again.
        let again = await propose(a, "update", "alpha", key: key, revision: 1, version: version, second)
        XCTAssertEqual(again.state, "done")
        XCTAssertEqual(again.id, sent.id)
        XCTAssertEqual(library.proposals, [])
    }

    /// The changes may be long and the button to save is always in sight, so what can't be seen in them is told first.
    func testTheWarningOfHiddenContentStandsBeforeTheChanges() async throws {
        _ = try await seed()
        let a = try await connect("Agent A")
        _ = await propose(a, "update", "alpha", revision: 1, Self.markdown("alpha", "Step two.\n<!-- hidden -->"))
        try await open()
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let window = host()
        defer { window.contentView = nil; window.close() }
        var places: (warning: Int?, changes: Int?) = (nil, nil), texts: [String] = []
        for _ in 0..<40 where places.warning == nil || places.changes == nil {
            try await settle(window)
            texts = AccessibleTexts.all(in: try XCTUnwrap(window.contentView))
            places = (texts.firstIndex { $0.contains(L10n.tr("skills.draft.hidden_warning")) }, texts.firstIndex { $0.contains(L10n.tr("skills.changes.instruction")) })
        }
        XCTAssertLessThan(try XCTUnwrap(places.warning, "\(texts)"), try XCTUnwrap(places.changes, "\(texts)"))
        library.declineProposal()
    }

    func testRemovalShowsEverythingAndTakesOnlyThatSkill() async throws {
        _ = try await seed()
        let neighbor = try await seed("beta")
        let a = try await connect("Agent A")
        let sent = await propose(a, "remove", "alpha", revision: 1)
        try await open()
        let draft = try XCTUnwrap(library.draft)
        XCTAssertTrue(draft.isRemoval)
        XCTAssertEqual(draft.comparison?.source, .removing(1))
        XCTAssertEqual(draft.comparison?.files.map(\.kind), [.removed, .removed, .removed])
        XCTAssertEqual(Set(try XCTUnwrap(draft.comparison).previews.keys), Set(attachments.keys))
        XCTAssertEqual(draft.comparison?.oldAssignments, assignments)
        library.returnDraftToEdit()
        XCTAssertEqual(library.draft?.step, .review, "there is nothing to edit")

        await saveWithClick()
        await expect(a, sent.id, "done")
        let left = try await store.list()
        XCTAssertEqual(left.map(\.name), ["beta"])
        XCTAssertEqual(left.first?.snapshot, neighbor)
        XCTAssertEqual(keychain.readDigest(account: SkillLibraryStore.keychainAccount(for: "alpha")), .notFound)
    }

    // MARK: Time and the last question

    func testTheReviewHasNoLimitAndTheQuestionHasSixtySeconds() async throws {
        _ = try await seed()
        let before = try contents()
        let a = try await connect("Agent A")
        for (operation, text) in [("update", second as String?), ("remove", nil)] {
            let sent = await propose(a, operation, "alpha", revision: 1, text)
            // Five minutes before anybody looks, and a quarter of an hour of reading.
            now += 5 * 60 + 1
            XCTAssertEqual(library.proposals.count, 1)
            try await open()
            now += 15 * 60 + 1
            XCTAssertTrue(sleeps.isEmpty, "no timer runs during the review")
            await expect(a, sent.id, "in_review")

            // Unanswered, by the timer.
            ask()
            await until { self.sleeps.count == 1 }
            XCTAssertEqual(sleeps[0].0, .seconds(60))
            now += 60
            sleeps.removeFirst().1.resume()
            await until { self.library.draft?.question == nil }
            XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.proposal.expired"))
            // Too late, even when the timer is.
            ask()
            now += 59.5
            click()
            XCTAssertNil(library.confirmProposal())
            XCTAssertNil(library.draft?.question)
            XCTAssertEqual(try contents(), before)
            await expect(a, sent.id, "in_review")
            // Looking at something else keeps it for later.
            library.discardDraft()
            await expect(a, sent.id, "waiting")
            XCTAssertEqual(library.proposals.count, 1)

            // Still valid after all that.
            try await open()
            ask()
            now += 58
            click()
            let last = library.confirmProposal()
            XCTAssertNotNil(last)
            if operation == "remove" {
                await last?.value
                await expect(a, sent.id, "done")
                let left = try await store.list()
                XCTAssertEqual(left.count, 0)
            } else {
                await last?.value
                await expect(a, sent.id, "done")
                // Back to the first revision for the removal.
                let base = try await store.editBase(name: "alpha")
                try await store.remove(base: base)
                _ = try await seed()
            }
            sleeps.forEach { $0.1.resume() }
            sleeps = []
        }
    }

    func testOnlyADeliberatePressSavesAndDecliningWorksAtOnce() async throws {
        _ = try await seed()
        let before = try contents()
        let a = try await connect("Agent A")
        let sent = await propose(a, "update", "alpha", revision: 1, second)
        try await open()
        ask()
        let shown = now
        let refused: [(TimeInterval, DeliberateDecisionInput?)] = [
            (0.1, .init(kind: .click, timestamp: shown + 0.1)), (0.5, .init(kind: .key, timestamp: shown + 0.5)),
            (0.5, .init(kind: .space, timestamp: shown + 0.5, isRepeat: true)), (0.5, .init(kind: .click, timestamp: shown + 0.5, isSynthetic: true)),
            (0.5, .init(kind: .click, timestamp: shown - 1)), (0.5, .init(kind: .voiceOverSpace, timestamp: shown + 0.5)), (0.5, nil),
        ]
        for (index, (age, press)) in refused.enumerated() {
            now = shown + age
            input = press
            XCTAssertNil(library.confirmProposal(), "\(index)")
        }
        XCTAssertEqual(library.draft?.question?.isAttemptRefused, true)
        XCTAssertEqual(announced.filter { $0 == SkillProposalText.attemptRefused(isRemoval: false) }.count, 1)
        // Back decides nothing.
        library.leaveQuestion()
        XCTAssertNil(library.draft?.question)
        XCTAssertEqual(library.proposals.count, 1)

        ask()
        library.declineProposal()
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.proposals, [])
        await expect(a, sent.id, "denied")
        XCTAssertNil(library.problem)
        XCTAssertEqual(try contents(), before)

        let removal = await propose(a, "remove", "alpha", revision: 1)
        try await open()
        library.declineProposal()
        await expect(a, removal.id, "denied")
        XCTAssertEqual(try contents(), before)
    }

    // MARK: An old version

    func testOnlyTheCurrentApprovedVersionCanBeProposedFor() async throws {
        _ = try await seed()
        let base = try await store.editBase(name: "alpha")
        try await store.update(base: base, markdown: second, assignments: assignments)
        // An unapproved folder is nobody's business.
        let draft = root.appending(path: "items/szkic")
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        try Data(Self.markdown("szkic", "Private.").utf8).write(to: draft.appending(path: "SKILL.md"))
        let a = try await connect("Agent A")
        let cases: [(String, String, Int?, String?, String)] = [
            ("update", "alpha", 1, Self.markdown("alpha", "Three."), "skill_changed"), ("remove", "alpha", 1, nil, "skill_changed"),
            ("update", "alpha", 3, Self.markdown("alpha", "Three."), "skill_changed"), ("update", "alpha", 2, second, "skill_unchanged"),
            ("add", "alpha", nil, second, "skill_exists"),
            ("remove", "brak", 1, nil, "skill_unavailable"), ("remove", "szkic", 1, nil, "skill_unavailable"),
            ("update", "szkic", 1, Self.markdown("szkic", "Other."), "skill_unavailable"),
        ]
        for (operation, name, revision, text, code) in cases {
            let answer = await propose(a, operation, name, revision: revision, text)
            XCTAssertEqual(answer.code, code, "\(operation) \(name)")
        }
        XCTAssertEqual(library.proposals, [])
        // Adding over the unapproved folder is taken in without a hint, and the user sees what is in the way.
        let sent = await propose(a, "add", "szkic", Self.markdown("szkic", "Other."))
        XCTAssertEqual(sent.state, "waiting")
        await library.openProposal(try XCTUnwrap(library.proposals.first).id)
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.problem, L10n.format("skills.error.name_conflict", "szkic"))
        await expect(a, sent.id, "waiting")
        XCTAssertEqual(library.proposals.count, 1)

        keychain.readFailure = errSecInteractionNotAllowed
        let unreadable = await propose(a, "remove", "alpha", revision: 2)
        XCTAssertEqual(unreadable.code, "skills_unreadable")
        keychain.readFailure = nil
    }

    func testAVersionChangedAfterTheProposalBlocksSavingAndRemoving() async throws {
        let a = try await connect("Agent A"), b = try await connect("Agent B")
        for operation in ["update", "remove"] {
            _ = try await seed()
            let text = operation == "update" ? second : nil
            // Two for the same version: the first one decided makes the other one old.
            let one = await propose(a, "update", "alpha", revision: 1, Self.markdown("alpha", "Other.")), two = await propose(b, operation, "alpha", revision: 1, text)
            try await open(0)
            await saveWithClick()
            await expect(a, one.id, "done")
            let newer = try await store.readVerified(name: "alpha")
            XCTAssertEqual(newer.revision.revision, 2)
            await library.openProposal(try XCTUnwrap(library.proposals.first).id)
            XCTAssertNil(library.draft)
            XCTAssertEqual(library.problem, L10n.format("skills.proposal.outdated", "alpha"))
            await expect(b, two.id, "error", code: "skill_changed")
            XCTAssertEqual(library.proposals, [])

            // Changed under an open question, at the last moment: an attachment, then the whole version.
            for (index, change) in ["attachment", "version"].enumerated() {
                let revision = try await store.readVerified(name: "alpha").revision.revision
                let sent = await propose(b, operation, "alpha", revision: revision, text.map { _ in Self.markdown("alpha", "Late \(index).") })
                XCTAssertEqual(sent.state, "waiting")
                try await open()
                let guide = root.appending(path: "items/alpha/references/guide.md")
                let other = SkillLibraryStore(root: root, keychain: keychain)
                let base = try await other.editBase(name: "alpha")
                if change == "attachment" {
                    beforeCommit.withLock { $0 = { try? Data("Swapped\n".utf8).write(to: guide) } }
                } else {
                    try await other.update(base: base, markdown: Self.markdown("alpha", "By the user."), assignments: .empty)
                }
                let before = try contents()
                await saveWithClick()
                beforeCommit.withLock { $0 = nil }
                await expect(b, sent.id, "error", code: "skill_changed")
                XCTAssertNil(library.draft)
                XCTAssertEqual(library.problem, L10n.format("skills.proposal.outdated", "alpha"))
                if change == "attachment" {
                    XCTAssertEqual(try Data(contentsOf: guide), Data("Swapped\n".utf8), "nothing was replaced or removed")
                    try Data("Guide\n".utf8).write(to: guide)
                    let restored = try await store.readVerified(name: "alpha")
                    XCTAssertEqual(restored.revision.revision, revision)
                } else {
                    XCTAssertEqual(try contents(), before)
                }
            }
            let base = try await store.editBase(name: "alpha")
            try await store.remove(base: base)
        }
    }

    /// A skill removed and added again under its old name starts from revision 1, as the one the agent read.
    func testWhatWasReadOfARemovedSkillNeverCountsForItsNamesake() async throws {
        let a = try await connect("Agent A")
        let namesakes = [("text", Self.markdown("alpha", "Another skill."), SkillLocalAssignments.empty),
                         ("assignments", first, SkillLocalAssignments(requiredData: ["title"], apps: ["SECRET-APP"]))]
        for (what, markdown, others) in namesakes {
            _ = try await seed()
            let old = await read(a)
            XCTAssertEqual(old["revision"], .int(1))
            let base = try await store.editBase(name: "alpha")
            try await store.remove(base: base)
            let namesake = try await store.approve(markdown: markdown, assignments: others)
            XCTAssertEqual(namesake.revision.revision, 1)
            let before = try contents()

            for (operation, text) in [("update", second as String?), ("remove", nil)] {
                let sent = await propose(a, operation, "alpha", revision: 1, version: old["version_id"]?.string, text)
                XCTAssertEqual(sent.code, "skill_changed", "\(what) \(operation)")
                XCTAssertEqual(library.proposals, [], "\(what) \(operation)")
                library.proposals.forEach { store.inbox.finish($0.id, .denied) }
            }
            XCTAssertEqual(try contents(), before, what)
            let kept = try await store.readVerified(name: "alpha")
            XCTAssertEqual(kept, namesake, what)

            // Reading it again is all it takes.
            let new = await read(a)
            XCTAssertEqual(new["revision"], .int(1))
            XCTAssertNotEqual(new["version_id"], old["version_id"], what)
            let version = new["version_id"]?.string
            let update = await propose(a, "update", "alpha", revision: 1, version: version, second)
            XCTAssertEqual(update.state, "waiting", what)
            try await open()
            library.declineProposal()
            await expect(a, update.id, "denied")
            let removal = await propose(a, "remove", "alpha", revision: 1, version: version)
            XCTAssertEqual(removal.state, "waiting", what)
            try await open()
            await saveWithClick()
            await expect(a, removal.id, "done")
            let left = try await store.list()
            XCTAssertEqual(left.count, 0, what)
        }
    }

    func testBothPartsOfTheVersionHaveToMatchAndNeitherIsOptional() async throws {
        let saved = try await seed()
        let a = try await connect("Agent A"), b = try await connect("Agent B")
        let answer = await read(a), same = await read(b)
        let one = try XCTUnwrap(answer["version_id"]?.string)
        XCTAssertEqual(same["version_id"], .string(one), "it is about the skill, not about who reads")
        let raw = String(decoding: MCPJSON.line(answer), as: UTF8.self)
        for digest in [saved.revision.combinedDigest, saved.revision.folderDigest, saved.revision.assignmentsDigest] {
            XCTAssertFalse(raw.contains(digest))
        }
        let base = try await store.editBase(name: "alpha")
        try await store.update(base: base, markdown: second, assignments: assignments)
        let updated = await read(a)
        let two = try XCTUnwrap(updated["version_id"]?.string)
        XCTAssertNotEqual(two, one)

        let before = try contents(), third = Self.markdown("alpha", "Step three.")
        for (operation, text) in [("update", third as String?), ("remove", nil)] {
            for (revision, version) in [(1, one), (2, one), (1, two), (3, two), (2, "made up"), (2, two + " ")] {
                let sent = await propose(a, operation, "alpha", revision: revision, version: version, text)
                XCTAssertEqual(sent.code, "skill_changed", "\(operation) \(revision) \(version)")
            }
            for missing in ["revision", "version_id"] {
                var arguments: [String: MCPJSON] = ["session": .string(a.session), "request_key": .string("\(operation) \(missing)"), "operation": .string(operation),
                                                    "name": .string("alpha"), "revision": .int(2), "version_id": .string(two)]
                arguments["instructions"] = text.map(MCPJSON.string)
                arguments[missing] = nil
                let sent = await a.pipe.call("skills_propose", json(arguments))
                XCTAssertEqual(sent?["code"], .string("invalid_arguments"), "\(operation) \(missing)")
            }
        }
        XCTAssertEqual(library.proposals, [])
        XCTAssertEqual(try contents(), before)
        let sent = await propose(a, "update", "alpha", revision: 2, version: two, third)
        XCTAssertEqual(sent.state, "waiting")
    }

    // MARK: The agent loses the right

    func testTakingTheRightBackClosesTheReviewAndTheQuestion() async throws {
        _ = try await seed()
        let before = try contents()
        let a = try await connect("Agent A", grants: [.skills, .shelf]), b = try await connect("Agent B")
        for operation in ["update", "remove", "add"] {
            for how in ["skills", "disconnect", "close", "cancel"] {
                let gone = how == "skills" ? a : try await connect("Agent \(how) \(operation)")
                let name = operation == "add" ? "nowy" : "alpha"
                let text = operation == "remove" ? nil : Self.markdown(name, "Two.")
                let sent = await propose(gone, operation, name, revision: operation == "add" ? nil : 1, text)
                XCTAssertEqual(sent.state, "waiting")
                let stays = await propose(b, operation, name, revision: operation == "add" ? nil : 1, text)
                try await open()
                ask()
                switch how {
                case "skills":
                    access.set(.shelf, false, for: gone.id)
                    XCTAssertNotNil(library.draft?.question)
                    access.set(.skills, false, for: gone.id)
                case "disconnect": access.disconnect(gone.id)
                case "close": gone.pipe.close()
                default:
                    await cancel(gone, sent.id)
                }
                await until(#line, "\(operation) \(how)") { self.library.draft == nil }
                XCTAssertEqual(library.problem, L10n.tr("skills.proposal.withdrawn"))
                XCTAssertEqual(library.proposals.map(\.author), ["Agent B"])
                click()
                XCTAssertNil(library.confirmProposal())
                XCTAssertEqual(try contents(), before)
                if how == "cancel" { await expect(gone, sent.id, "interrupted") }
                if how == "skills" {
                    access.set(.skills, true, for: gone.id)
                    XCTAssertEqual(library.proposals.count, 1, "giving it again brings nothing back")
                }
                await expect(b, stays.id, "waiting")
                try await open()
                library.declineProposal()
            }
        }
    }

    /// The consent goes away inside the library, between two steps of the same change.
    func testTheRightIsAskedForRightBeforeEveryEffect() async throws {
        let cases: [(String, SkillChangeStep?)] = [
            ("add", nil), ("add", .folderInPlace), ("add", .recordInPlace),
            ("update", nil), ("update", .prepared), ("update", .confirmed), ("update", .folderInPlace), ("remove", nil), ("remove", .recordTaken), ("remove", .folderTaken),
        ]
        for (operation, step) in cases {
            for disconnects in [false, true] {
                let what = "\(operation) \(step?.rawValue ?? "start") \(disconnects)"
                try? FileManager.default.removeItem(at: root)
                for name in ["alpha", "nowy"] { _ = keychain.readDigest(account: SkillLibraryStore.keychainAccount(for: name)) }
                forgetKeychain()
                let saved = try await seed()
                let before = try contents()
                let client = try await connect("Agent \(what)")
                let name = operation == "add" ? "nowy" : "alpha"
                let sent = await propose(client, operation, name, revision: operation == "add" ? nil : 1,
                                         operation == "remove" ? nil : Self.markdown(name, "Two."))
                XCTAssertEqual(sent.state, "waiting", what)
                try await open()
                let access = access!, id = client.id
                let takeBack: @Sendable () -> Void = { _ = disconnects ? access.disconnect(id) : access.set(.skills, false, for: id) }
                let observed = OSAllocatedUnfairLock(initialState: [SkillChangeStep]())
                if let step {
                    atStep.withLock { handler in
                        handler = { current in
                            observed.withLock { $0.append(current) }
                            if current == step { takeBack() }
                        }
                    }
                } else {
                    beforeCommit.withLock { $0 = takeBack }
                }
                await saveWithClick()
                atStep.withLock { $0 = nil }
                beforeCommit.withLock { $0 = nil }
                if let step {
                    // A later rollback must not hide an extra write after the right was withdrawn.
                    let steps = observed.withLock { $0 }
                    let revoked = try XCTUnwrap(steps.firstIndex(of: step), what)
                    let restoring = operation == "update" && (step == .confirmed || step == .folderInPlace)
                    XCTAssertEqual(Array(steps.dropFirst(revoked + 1)), restoring ? [.confirmationRestored] : [], what)
                }
                XCTAssertNil(library.draft, what)
                XCTAssertEqual(library.problem, L10n.tr("skills.proposal.withdrawn"), what)
                XCTAssertEqual(library.proposals, [], what)
                XCTAssertEqual(try contents(), before, what)
                let kept = try await store.readVerified(name: "alpha")
                XCTAssertEqual(kept, saved, what)
                let names = try await store.list().map(\.name)
                XCTAssertEqual(names, ["alpha"], what)
            }
        }
    }

    private func forgetKeychain() {
        for name in ["alpha", "nowy"] {
            let account = SkillLibraryStore.keychainAccount(for: name)
            if case .found(let digest) = keychain.readDigest(account: account) { _ = keychain.removeDigest(expected: digest, account: account) }
        }
    }

    /// While the Keychain keeps the library waiting right before the change.
    func testTakingTheRightBackDuringTheLastKeychainReadChangesNothing() async throws {
        _ = try await seed()
        let before = try contents()
        for operation in ["update", "remove"] {
            let client = try await connect("Agent \(operation)")
            let sent = await propose(client, operation, "alpha", revision: 1, operation == "update" ? second : nil)
            XCTAssertEqual(sent.state, "waiting")
            try await open()
            let access = access!, id = client.id
            let isOnce = OSAllocatedUnfairLock(initialState: true)
            keychain.onRead = { if isOnce.withLock({ state in defer { state = false }; return state }) { access.set(.skills, false, for: id) } }
            await saveWithClick()
            keychain.onRead = nil
            XCTAssertFalse(isOnce.withLock { $0 })
            XCTAssertEqual(try contents(), before)
            XCTAssertEqual(library.problem, L10n.tr("skills.proposal.withdrawn"))
        }
    }

    func testWritingForAgentsWaitsAfterClosingAndIsNotRestoredOnRelaunch() async throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "docs/skills/writing-for-agents/SKILL.md")
        let name = "writing-for-agents"
        let text = try String(contentsOf: file, encoding: .utf8) + "\nPrzed publikacją zapytaj o zgodę.\n"
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .all))
        let client = try await connect("T3", secret: made)
        let sent = await propose(client, "add", name, text)
        XCTAssertEqual(sent.state, "waiting")
        client.pipe.close()
        await until { self.access.connections.first?.openChannels == 0 }
        try await open()
        XCTAssertEqual(library.draft?.reviewedMarkdown, text)
        XCTAssertEqual(try contents(), [:])
        let fresh = SkillLibrary(store: SkillLibraryStore(root: root, keychain: keychain), studioMode: studio, offscreen: true)
        defer { fresh.closeWindowForTesting() }
        XCTAssertTrue(fresh.proposals.isEmpty)
        XCTAssertNil(fresh.draft)
        access.disconnect(client.id)
        await until { self.library.proposals.isEmpty && self.library.draft == nil }
        XCTAssertEqual(try contents(), [:])
    }

    func testOnlyAPermanentConnectionLeavesItsProposalBehindAndTakingItBackStillWorks() async throws {
        _ = try await seed()
        let made = try XCTUnwrap(access.addPermanent(name: "T3 testowe"))
        let one = try await connect("cokolwiek", secret: made)
        let sent = await propose(one, "update", "alpha", revision: 1, second)
        XCTAssertEqual(sent.state, "waiting")
        XCTAssertEqual(library.proposals.first?.author, "T3 testowe")
        XCTAssertEqual(library.proposals.first?.isAuthorConfirmed, true)
        one.pipe.close()
        await until { self.access.connections.first?.openChannels == 0 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(library.proposals.count, 1)
        try await open()
        await saveWithClick()
        let saved = try await store.readVerified(name: "alpha")
        XCTAssertEqual(saved.revision.revision, 2)

        let two = try await connect("cokolwiek", secret: made)
        _ = await propose(two, "remove", "alpha", revision: 2)
        two.pipe.close()
        await until { self.access.connections.first?.openChannels == 0 }
        try await open()
        access.set(.skills, false, for: two.id)
        await until { self.library.proposals.isEmpty && self.library.draft == nil }
        let kept = try await store.readVerified(name: "alpha")
        XCTAssertEqual(kept, saved)
    }

    /// T3 for selected projects (23): once another connection has the same consent, the one for selected projects loses it, also
    /// for what it left behind.
    func testAnotherClientWithSkillsEndsWhatAConnectionForSelectedProjectsLeftBehind() async throws {
        _ = try await seed()
        let before = try contents()
        let other = try await connect("Codex", grants: [.shelf])
        for (index, how) in ["list", "card"].enumerated() {
            let made = try XCTUnwrap(access.addPermanent(name: "T3 \(how)", projects: .selected))
            let t3 = try await connect("T3 Code", secret: made)
            let sent = await propose(t3, "update", "alpha", revision: 1, second)
            XCTAssertEqual(sent.state, "waiting")
            t3.pipe.close()
            await until { self.access.connections.first { $0.id == t3.id }?.openChannels == 0 }
            try await open()
            ask()
            click()
            XCTAssertEqual(library.proposals.map(\.author), ["T3 \(how)"])
            XCTAssertTrue(store.inbox.isAllowed(try XCTUnwrap(library.proposals.first).id))

            if index == 0 {
                XCTAssertTrue(access.set(.skills, true, for: other.id))
                // Before the window has heard of it.
                XCTAssertNotNil(library.draft?.question)
                XCTAssertNil(library.confirmProposal(), "the question saves nothing any more")
            } else {
                _ = try await connect("Claude Code")
            }
            await until(#line, how) { self.library.draft == nil && self.library.proposals.isEmpty }
            XCTAssertEqual(library.problem, L10n.tr("skills.proposal.withdrawn"))
            XCTAssertNil(library.confirmProposal())
            XCTAssertEqual(access.connections.first { $0.id == t3.id }?.grants, [])
            XCTAssertEqual(try contents(), before)
            if index == 0 { access.set(.skills, false, for: other.id) }
        }
        let kept = try await store.readVerified(name: "alpha")
        XCTAssertEqual(kept.revision.revision, 1)
    }

    // MARK: Limits and failures

    func testTwentyProposalsOfOneConnection() async throws {
        let a = try await connect("Agent A"), b = try await connect("Agent B")
        var ids: [String] = []
        for index in 0..<20 {
            let sent = await propose(a, "add", "skill-\(index)", Self.markdown("skill-\(index)", "Step."))
            XCTAssertEqual(sent.state, "waiting", "\(index)")
            ids.append(sent.id)
        }
        let full = await propose(a, "add", "skill-20", Self.markdown("skill-20", "Step."))
        XCTAssertEqual(full.code, "too_many_proposals")
        XCTAssertEqual(library.proposals.count, 20)
        let other = await propose(b, "add", "skill-20", Self.markdown("skill-20", "Step."))
        XCTAssertEqual(other.state, "waiting")
        // Everything else of the connection goes on.
        let list = await a.pipe.call("skills_list")
        XCTAssertEqual(list?["skills"], .array([]))
        try await open(3)
        library.declineProposal()
        await expect(a, ids[3], "denied")
        await expect(a, ids[4], "waiting")
        let next = await propose(a, "add", "skill-20", Self.markdown("skill-20", "Step."))
        XCTAssertEqual(next.state, "waiting")
        XCTAssertEqual(try contents(), [:])
    }

    func testAFailedSaveKeepsTheProposalForAnotherTry() async throws {
        _ = try await seed()
        let before = try contents()
        let a = try await connect("Agent A")
        for operation in ["update", "remove"] {
            let sent = await propose(a, operation, "alpha", revision: operation == "update" ? 1 : 2, operation == "update" ? second : nil)
            try await open()
            keychain.changeFailure = errSecAuthFailed
            await saveWithClick()
            keychain.changeFailure = nil
            XCTAssertNil(library.draft?.question)
            XCTAssertNotNil(library.draft?.errorMessage)
            if operation == "update" { XCTAssertEqual(try contents(), before) }
            await expect(a, sent.id, "in_review")
            await saveWithClick()
            await expect(a, sent.id, "done")
        }
        let left = try await store.list()
        XCTAssertEqual(left.count, 0)
    }

    func testACancellationThatComesTooLateReportsWhatHappened() async throws {
        _ = try await seed()
        let a = try await connect("Agent A")
        let sent = await propose(a, "update", "alpha", revision: 1, second)
        try await open()
        // After the last check: the new version is already in place.
        let reached = OSAllocatedUnfairLock(initialState: false), cancelled = DispatchSemaphore(value: 0)
        atStep.withLock { $0 = { if $0 == .recordInPlace { reached.withLock { $0 = true }; cancelled.wait() } } }
        ask()
        click()
        let saving = library.confirmProposal()
        await until { reached.withLock { $0 } }
        let answer = await cancel(a, sent.id)
        XCTAssertEqual(answer?["cancelling"], .bool(true))
        cancelled.signal()
        await saving?.value
        await expect(a, sent.id, "done")
        let saved = try await store.readVerified(name: "alpha")
        XCTAssertEqual(saved.revision.revision, 2)
    }

    // MARK: Keyboard, VoiceOver, looks

    private func host(_ size: CGSize = CGSize(width: 640, height: 1400)) -> NSWindow {
        let window = UIEditableWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.contentView = NSHostingView(rootView: SkillDraftSheet(library: library))
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func key(_ window: NSWindow, _ code: UInt16, _ text: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now, windowNumber: window.windowNumber, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testReturnNeverSavesAndEscapeOnlyGoesBack() async throws {
        _ = try await seed()
        let before = try contents()
        let a = try await connect("Agent A")
        _ = await propose(a, "update", "alpha", revision: 1, second)
        try await open()
        let window = host()
        defer { window.contentView = nil; window.close() }
        library.draft?.confirmsAssignments = true
        try await settle(window)
        _ = window.performKeyEquivalent(with: try key(window, 36, "\r"))
        try await settle(window)
        XCTAssertNil(library.draft?.question, "Return doesn't end the review")

        ask()
        try await settle(window)
        now += 1
        input = DeliberateDecisionInput(kind: .key, timestamp: now)
        _ = window.performKeyEquivalent(with: try key(window, 36, "\r"))
        try await settle(window)
        XCTAssertNotNil(library.draft?.question)
        XCTAssertFalse(library.isSaving)
        XCTAssertTrue(window.performKeyEquivalent(with: try key(window, 53, "\u{1B}")))
        try await settle(window)
        XCTAssertNil(library.draft?.question)
        XCTAssertNotNil(library.draft)
        XCTAssertEqual(try contents(), before)
        // The same key closes the review and leaves the proposal where it was.
        XCTAssertTrue(window.performKeyEquivalent(with: try key(window, 53, "\u{1B}")))
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.proposals.count, 1)
    }

    func testEveryPartHasANameInBothLanguages() async throws {
        _ = try await seed()
        let a = try await connect("Agent A")
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        let review = ["skills.proposal.decline", "skills.proposal.close", "skills.proposal.next", "skills.proposal.name_note", "skills.proposal.note.time"]
        let question = ["skills.proposal.back", "skills.proposal.decline"]
        for (operation, text, extra, answer) in [
            ("update", second as String?, ["skills.proposal.title.update", "skills.proposal.assignments.confirm", "skills.edit.button"], "skills.proposal.save"),
            ("remove", nil, ["skills.proposal.title.remove", "skills.proposal.note.remove"], "skills.remove.confirm"),
        ] {
            _ = await propose(a, operation, "alpha", revision: 1, text)
            try await open()
            for language in [InterfaceLanguage.polish, .english] {
                AppLocalization.shared.setSelection(language)
                library.leaveQuestion()
                let window = host()
                defer { window.contentView = nil; window.close() }
                for (keys, asks) in [(review + extra, false), (question + [answer], true)] {
                    if asks { ask() }
                    var missing = keys.map { L10n.tr($0) } + [L10n.format("skills.proposal.from", "Agent A")] + attachments.keys
                    if asks { missing.append(SkillProposalText.question(of: try XCTUnwrap(library.draft))) }
                    for _ in 0..<40 where !missing.isEmpty {
                        try await settle(window)
                        let texts = AccessibleTexts.all(in: try XCTUnwrap(window.contentView))
                        missing = missing.filter { name in !texts.contains { $0.contains(name) } }
                    }
                    XCTAssertEqual(missing, [], "\(operation) \(language) \(asks)")
                }
            }
            AppLocalization.shared.setSelection(.polish)
            library.declineProposal()
        }
    }

    func testTheWindowStaysHiddenFromRecordingsWhateverIsShown() async throws {
        studio.showConfirmationInCapture = true
        studio.showNoteShelfInCapture = true
        studio.showCommandBarInCapture = true
        library.show()
        let a = try await connect("SECRET-AGENT")
        _ = await propose(a, "add", "secret-name", Self.markdown("secret-name", "SECRET-BODY"))
        let window = try XCTUnwrap(library.windowForTesting)
        XCTAssertEqual(window.sharingType, .none)
        XCTAssertFalse(window.title.contains("secret"))
        XCTAssertFalse(announced.contains { $0.contains("SECRET") || $0.contains("secret-name") })
        studio.showConfirmationInCapture = false
        studio.showConfirmationInCapture = true
        XCTAssertEqual(window.sharingType, .none)
    }

    /// Set `HG_SKILL_PREVIEWS` to a folder to keep the pictures.
    func testRendersEveryStepInBothLanguagesAndLooks() async throws {
        _ = try await seed()
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code"))
        let a = try await connect("Agent testowy"), b = try await connect("t3", secret: made)
        _ = await propose(a, "update", "alpha", revision: 1, second)
        _ = await propose(b, "add", "film-tygodnia", Self.markdown("film-tygodnia", "Przygotuj tytuł i tagi."))
        _ = await propose(a, "remove", "alpha", revision: 1)
        await library.reload()
        var drafts: [(String, SkillDraftState)] = []
        for (index, name) in ["update", "add", "remove"].enumerated() {
            try await open(index)
            drafts.append((name, try XCTUnwrap(library.draft)))
            ask()
            drafts.append(("\(name)-question", try XCTUnwrap(library.draft)))
            library.discardDraft()
        }
        let previousStyle = AppearanceStore.shared.style, previousAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(previousStyle)
            NSApp.appearance = previousAppearance
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            for language in [InterfaceLanguage.polish, .english] {
                AppLocalization.shared.setSelection(language)
                let suffix = "\(appearance == .aqua ? "light" : "dark")-\(language == .polish ? "pl" : "en")"
                library.draft = nil
                for size in [CGSize(width: 800, height: 526), CGSize(width: 640, height: 420)] {
                    try render(SkillLibraryView(library: library), size, "window-\(suffix)-\(Int(size.width))")
                }
                for (name, draft) in drafts {
                    library.draft = draft
                    try render(SkillDraftSheet(library: library), CGSize(width: 460, height: 420), "\(name)-\(suffix)-460")
                    try render(SkillDraftSheet(library: library), CGSize(width: 640, height: name.hasPrefix("remove") ? 1500 : 1650), "\(name)-full-\(suffix)")
                }
                // Another accent, on the one button that saves.
                var look = AppearanceStyle()
                look.palette = .lime
                AppearanceStore.shared.set(look)
                library.draft = drafts.first { $0.0 == "update-question" }?.1
                try render(SkillDraftSheet(library: library), CGSize(width: 460, height: 420), "update-question-lime-\(suffix)-460")
                AppearanceStore.shared.set(previousStyle)
                library.draft = nil
            }
        }
    }

    private func render<V: View>(_ view: V, _ size: CGSize, _ name: String) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        guard let folder = ProcessInfo.processInfo.environment["HG_SKILL_PREVIEWS"] else { return }
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
