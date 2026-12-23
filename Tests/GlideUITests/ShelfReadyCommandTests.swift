import AppKit
import ApplicationServices
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The router's entry for a typed Shelf command and the entry it was made for. Synthetic archive, private clipboard, mocked T3.
@MainActor
final class ShelfReadyCommandTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var root: URL!
    private var archive: NoteArchive!
    private var board: NSPasteboard!
    private var shelf: NoteShelf!
    private var t3: MockT3VoiceEnvironment!
    private var router: LocalCommandRouter!
    private var prompts: [String] = []
    private var feedbacks: [(text: String, isError: Bool)] = []
    /// Answers a confirmation, after whatever the test does while the card waits.
    private var onConfirm: (@MainActor () async -> Bool)!
    private var question: CheckedContinuation<Bool, Never>?

    private let newer = ClipNote(created: Date(timeIntervalSince1970: 200), kind: .text, source: "", caption: "Nowszy tekst")
    private let older = ClipNote(created: Date(timeIntervalSince1970: 100), kind: .text, source: "", caption: "Starszy tekst")

    override func setUp() async throws {
        suite = "app.glide.tests.shelf-ready.\(UUID().uuidString)"
        defaults = InMemoryDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        archive = NoteArchive(root: root)
        try await archive.save(newer)
        try await archive.save(older)
        board = NSPasteboard.withUniqueName()
        board.clearContents()
        board.setString("Zachowaj", forType: .string)
        shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in XCTFail("No capture"); return .init() }
        t3 = MockT3VoiceEnvironment()
        t3.focusedField = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything",
                                                 isValueSettable: true, characterCount: 0)
        prompts = []
        feedbacks = []
        onConfirm = { true }
        let shelf = self.shelf!, t3 = self.t3!
        router = LocalCommandRouter(
            settings: settings,
            confirm: { [unowned self] question in
                self.prompts.append(question)
                return await self.onConfirm()
            },
            hideBar: {}, openSettings: {}, clearDrawings: {}, setRecording: { _ in }, setConversation: { _ in },
            feedback: { [unowned self] text, isError in self.feedbacks.append((text, isError)) },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" },
                                         note: { _, _ in XCTFail("A typed command has its own action"); return "" },
                                         bindEntry: { shelf.bindEntry($0, t3: t3) }),
            perf: PerfTrace(file: root.appendingPathExtension("jsonl"), isEnabled: { false })
        )
    }

    override func tearDown() async throws {
        answer(false)
        shelf.closeWindowForTesting()
        board.releaseGlobally()
        router = nil
        shelf = nil
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
        settings = nil
    }

    private func finish() async { await router.currentTask?.value }

    private var copied: String? { board.string(forType: .string) }

    private let copyNewer = NoteCommand.copyEntry(1, content: .text, scope: .texts)

    /// The three operations and the group each belongs to.
    private var operations: [(NoteCommand, CommandFamily)] {
        [(copyNewer, .recall), (.select(1), .show), (.show, .show), (.paste(1, content: .text, scope: .texts), .shelfT3),
         (.draftT3(newThread: false, position: 1), .shelfT3)]
    }

    private func assertNothingHappened(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(copied, "Zachowaj", label, file: file, line: line)
        XCTAssertFalse(shelf.isWindowOpenForTesting, label, file: file, line: line)
        XCTAssertTrue(t3.shelfWrites.isEmpty && t3.imageWrites.isEmpty, label, file: file, line: line)
    }

    // MARK: Router

    func testTypedCommandsRunOnTheirEntry() async {
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(copied, "Nowszy tekst")
        XCTAssertTrue(router.runShelf(.paste(2, content: .text, scope: .texts), entry: older, agentBusy: false))
        await finish()
        XCTAssertEqual(t3.shelfWrites.map(\.text), ["Starszy tekst"])
        XCTAssertEqual(t3.openCalls, 0, "without a named destination T3 is never activated")
        XCTAssertTrue(router.runShelf(.draftT3(newThread: false, position: 1), entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(t3.shelfWrites.map(\.text), ["Starszy tekst", "Nowszy tekst"])
        XCTAssertEqual(t3.openCalls, 1)
        XCTAssertTrue(router.runShelf(.select(2), entry: older, agentBusy: false))
        await finish()
        XCTAssertEqual(shelf.selectedID, older.id)
        XCTAssertTrue(prompts.isEmpty && !feedbacks.contains { $0.isError })
        XCTAssertFalse(router.isBusy)
    }

    func testTypedCommandOfADisabledGroupIsRefusedAndOtherGroupsStillRun() async {
        for (command, family) in operations {
            settings.disableCommand(family)
            var restored = 0
            XCTAssertFalse(router.runShelf(command, entry: newer, agentBusy: false, restore: { restored += 1 }), "\(command)")
            XCTAssertEqual(feedbacks.last?.text, L10n.tr("alias.disabled.message"), "\(command)")
            XCTAssertEqual(feedbacks.last?.isError, true, "\(command)")
            XCTAssertEqual(restored, 1, "\(command)")
            XCTAssertFalse(router.isBusy, "\(command)")
            assertNothingHappened("\(command)")
            XCTAssertTrue(settings.enableCommand(family))
        }
        settings.disableCommand(.shelfT3)
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(copied, "Nowszy tekst")
    }

    func testTypedCommandIsRefusedWhileTheAgentOrAnotherCommandWorks() async {
        for (command, family) in operations {
            XCTAssertFalse(router.runShelf(command, entry: newer, agentBusy: true), "\(command)")
            // Since ticket 38 a paste without a named destination has its own refusal: it may go to another app.
            var key = family == .shelfT3 ? "local_cmd.refusal.t3" : "local_cmd.refusal.notes"
            if case .paste = command { key = "local_cmd.refusal.paste" }
            XCTAssertEqual(feedbacks.last?.text, L10n.tr(key), "\(command)")
        }
        assertNothingHappened("agent")
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        XCTAssertFalse(router.runShelf(.show, entry: nil, agentBusy: false))
        XCTAssertEqual(feedbacks.last?.text, LocalCommandRouter.Messages.busy)
        await finish()
        XCTAssertEqual(copied, "Nowszy tekst", "the running command goes on")
        XCTAssertFalse(shelf.isWindowOpenForTesting)
    }

    func testConfirmEveryChangeAsksForEveryTypedOperation() async {
        settings.confirmEveryChange = true
        onConfirm = { false }
        for (command, _) in operations {
            prompts = []
            XCTAssertTrue(router.runShelf(command, entry: newer, agentBusy: false), "\(command)")
            await finish()
            XCTAssertEqual(prompts.count, 1, "\(command)")
            XCTAssertEqual(feedbacks.last?.text, L10n.tr("local_change.cancelled"), "\(command)")
            assertNothingHappened("\(command)")
        }
        onConfirm = { true }
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        await finish()
        XCTAssertTrue(prompts.last?.contains("Nowszy tekst") == true)
        XCTAssertEqual(copied, "Nowszy tekst")
        XCTAssertTrue(router.runShelf(.select(2), entry: older, agentBusy: false))
        await finish()
        XCTAssertEqual(prompts.last, L10n.tr("local_change.shelf.show"))
        XCTAssertEqual(shelf.selectedID, older.id)
    }

    func testTypedCommandKeepsItsTargetUntilItEnds() async {
        settings.confirmEveryChange = true
        let reading = CommandTargetReading { nil }
        var seen: [CommandTargetReading?] = []
        onConfirm = { [unowned self] in
            seen.append(self.router.target)
            return true
        }
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false, target: reading))
        await finish()
        XCTAssertEqual(seen, [reading])
        XCTAssertNil(router.target)
    }

    func testOnlyTheThreeOperationsRunAndOnlyWithTheirEntry() async throws {
        let save = NoteCommand.save(.text, "Nowy wpis")
        var refused: [(NoteCommand, ClipNote?)] = [(save, nil), (save, newer)]
        for command in entryCommands { refused.append((command, nil)) }
        for (command, entry) in refused {
            var restored = 0
            XCTAssertFalse(router.runShelf(command, entry: entry, agentBusy: false, restore: { restored += 1 }), "\(command)")
            XCTAssertEqual(feedbacks.last?.text, L10n.tr("notes.transfer_help"), "\(command)")
            XCTAssertEqual(feedbacks.last?.isError, true, "\(command)")
            XCTAssertEqual(restored, 1, "\(command)")
            XCTAssertFalse(router.isBusy, "\(command)")
        }
        assertNothingHappened("refused")
        let entries = try await archive.list()
        XCTAssertEqual(entries, [newer, older])
        XCTAssertTrue(router.runShelf(.show, entry: nil, agentBusy: false), "it names no entry")
        await finish()
        XCTAssertTrue(shelf.isWindowOpenForTesting)
    }

    /// Lets the running command reach its question, which then waits for `answer`.
    private func waitForQuestion(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await eventually { question != nil }
        XCTAssertNotNil(question, "no confirmation asked", file: file, line: line)
    }

    private func answer(_ approved: Bool) {
        question?.resume(returning: approved)
        question = nil
    }

    private func holdQuestions() {
        settings.confirmEveryChange = true
        onConfirm = { [unowned self] in await withCheckedContinuation { self.question = $0 } }
    }

    func testStopDuringTheQuestionRunsNothingAfterALateYes() async throws {
        holdQuestions()
        for (command, _) in operations {
            XCTAssertTrue(router.runShelf(command, entry: newer, agentBusy: false), "\(command)")
            try await waitForQuestion()
            router.cancel()
            XCTAssertFalse(router.isBusy, "\(command)")
            XCTAssertEqual(feedbacks.last?.text, LocalCommandRouter.Messages.stopped, "\(command)")
            let said = feedbacks.count
            answer(true)
            await finish()
            XCTAssertEqual(feedbacks.count, said, "\(command)")
            assertNothingHappened("\(command)")
        }
    }

    func testLateYesDoesNotTouchTheNextCommand() async throws {
        holdQuestions()
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        try await waitForQuestion()
        let first = router.currentTask
        router.cancel()
        settings.confirmEveryChange = false
        XCTAssertTrue(router.runShelf(.select(2), entry: older, agentBusy: false))
        await finish()
        let said = feedbacks.count
        answer(true)
        await first?.value
        XCTAssertEqual(copied, "Zachowaj")
        XCTAssertEqual(shelf.selectedID, older.id)
        XCTAssertEqual(feedbacks.count, said)
        XCTAssertFalse(router.isBusy)
    }

    // MARK: Expected entry

    private var entryCommands: [NoteCommand] {
        [copyNewer, .copyLatest, .select(1), .paste(1, content: .text, scope: .texts), .draftT3(newThread: false, position: 1)]
    }

    private func assertRefused(_ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        for command in entryCommands {
            XCTAssertTrue(router.runShelf(command, entry: newer, agentBusy: false), "\(label) \(command)", file: file, line: line)
            await finish()
            XCTAssertEqual(feedbacks.last?.text, NoteError.unreadable.errorDescription, "\(label) \(command)",
                           file: file, line: line)
            assertNothingHappened("\(label) \(command)", file: file, line: line)
        }
    }

    func testEntryEditedSinceTheCommandWasMadeIsRefused() async throws {
        var edited = newer
        edited.caption = "Zmieniony tekst"
        try await archive.save(edited)
        await assertRefused("edited")
    }

    func testEntryRemovedOrMovedToAnotherNumberIsRefusedWithoutASubstitute() async throws {
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "", caption: "Najnowszy"))
        await assertRefused("moved")
        try FileManager.default.removeItem(at: archive.directory(for: newer.id))
        await assertRefused("removed")
    }

    func testEntryChangedWhileTheQuestionWaitsIsRefused() async throws {
        settings.confirmEveryChange = true
        for command in entryCommands {
            try await archive.save(newer)
            onConfirm = { [unowned self] in
                var edited = self.newer
                edited.caption = "Zmieniony tekst"
                try? await self.archive.save(edited)
                return true
            }
            XCTAssertTrue(router.runShelf(command, entry: newer, agentBusy: false), "\(command)")
            await finish()
            XCTAssertEqual(feedbacks.last?.isError, true, "\(command)")
            assertNothingHappened("\(command)")
        }
    }

    func testEntryThatBecameAnotherKindIsRefused() async throws {
        try await archive.save(ClipNote(id: newer.id, created: newer.created, kind: .selection, source: newer.source,
                                        caption: newer.caption))
        await assertRefused("another kind")
    }

    /// The archive changes between the last look at the entry and the write to the clipboard.
    #if DEBUG // The hook between the last look and the effect exists only in debug builds.
    func testArchiveChangedAfterTheLastLookNeverReachesTheClipboard() async throws {
        var edited = newer
        edited.caption = "Zmieniony tekst"
        let another = ClipNote(created: Date(timeIntervalSince1970: 50), kind: .text, source: "", caption: "Inny")
        for (label, change) in [("edited", edited), ("another entry saved", another)] {
            for confirms in [false, true] {
                try await archive.save(newer)
                settings.confirmEveryChange = confirms
                shelf.beforeExpectedEffectForTesting = { [unowned self] in try? await self.archive.save(change) }
                XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false), label)
                await finish()
                XCTAssertEqual(feedbacks.last?.text, NoteError.unreadable.errorDescription, label)
                XCTAssertEqual(copied, "Zachowaj", label)
                XCTAssertNil(shelf.copiedID, label)
            }
        }
        try await archive.save(newer)
        var looks = 0
        shelf.beforeExpectedEffectForTesting = { looks += 1 }
        XCTAssertTrue(router.runShelf(copyNewer, entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(copied, "Nowszy tekst")
        XCTAssertEqual(looks, 1)
        _ = try await shelf.perform(copyNewer)
        XCTAssertEqual(looks, 1, "a command without an expected entry takes the path it always took")
    }

    func testRefusedShowLeavesTheOpenShelfAsItWas() async throws {
        _ = try await shelf.perform(.show)
        shelf.filter = .texts
        shelf.query = "tekst"
        shelf.selectedID = older.id
        let shown = shelf.notes
        shelf.beforeExpectedEffectForTesting = { [unowned self] in
            var edited = self.newer
            edited.caption = "Zmieniony tekst"
            try? await self.archive.save(edited)
        }
        XCTAssertTrue(router.runShelf(.select(1), entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(feedbacks.last?.text, NoteError.unreadable.errorDescription)
        XCTAssertEqual(shelf.notes, shown)
        XCTAssertEqual(shelf.selectedID, older.id)
        XCTAssertEqual(shelf.filter, .texts)
        XCTAssertEqual(shelf.query, "tekst")
        XCTAssertTrue(shelf.isWindowOpenForTesting)

        shelf.beforeExpectedEffectForTesting = nil
        try await archive.save(newer)
        XCTAssertTrue(router.runShelf(.select(1), entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(shelf.selectedID, newer.id)
        XCTAssertEqual(shelf.filter, .all)
        XCTAssertEqual(shelf.query, "")
    }

    /// An unreadable entry could shift the numbers, so the new path refuses it as every numbered command does.
    func testUnreadableArchiveAfterTheLastLookRefusesToShowTheEntry() async throws {
        shelf.beforeExpectedEffectForTesting = { [unowned self] in
            let folder = self.archive.directory(for: UUID())
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data("{".utf8).write(to: folder.appendingPathComponent("note.json"))
        }
        XCTAssertTrue(router.runShelf(.select(1), entry: newer, agentBusy: false))
        await finish()
        XCTAssertEqual(feedbacks.last?.text, NoteError.unreadable.errorDescription)
        XCTAssertNil(shelf.selectedID)
        assertNothingHappened("unreadable")
    }
    #endif

    /// With another app in front a typed paste goes the way of “Wklej tekst 1” (`FieldPaste`), but only with its own entry.
    func testTypedPasteIntoTheUsersFieldTakesOnlyItsOwnEntry() async throws {
        let app: pid_t = 71
        let element = AXUIElementCreateApplication(app) // Only a handle.
        let shelf = self.shelf!, t3 = self.t3!, board = self.board!
        t3.activeT3Available = false
        var state = ActuationAX.TextState(length: 10, selectionLocation: 3, selectionLength: 0)
        var pasted: [String?] = []
        /// Runs at each look at the field.
        var onLook: (@MainActor () async -> Void)?
        let field = FieldPasteEnvironment(
            look: {
                await onLook?()
                return FieldLook(frontPID: app, windowNumber: 5,
                                 field: .init(element: element, role: "AXTextArea", security: .notSecure),
                                 isEditable: true, state: state, isTerminalField: false)
            },
            focus: { FieldFocus(pid: app, windowNumber: 5, element: element) },
            userInputs: { _ in 7 },
            textState: { _ in state },
            preparePaste: { _ in
                return {
                    let text = board.string(forType: .string)
                    pasted.append(text)
                    let added = text?.utf16.count ?? 0
                    state = ActuationAX.TextState(length: 10 + added, selectionLocation: 3 + added, selectionLength: 0)
                }
            },
            pasteboard: board,
            placeLimit: .seconds(10),
            landWait: .milliseconds(200))
        router = LocalCommandRouter(
            settings: settings, confirm: { _ in true }, hideBar: {}, openSettings: {}, clearDrawings: {},
            setRecording: { _ in }, setConversation: { _ in },
            feedback: { [unowned self] text, isError in self.feedbacks.append((text, isError)) },
            actions: LocalCommandActions(openT3: { _, _ in "" }, screenStudio: { _, _ in "" }, note: { _, _ in "" },
                                         bindEntry: { shelf.bindEntry($0, t3: t3) },
                                         bindPasteEntry: { shelf.bindPaste(target: $0, t3: t3, field: field, entry: $1) }),
            perf: PerfTrace(file: root.appendingPathExtension("jsonl"), isEnabled: { false }))
        let place = CommandTarget(pid: app, bundleID: "com.apple.Notes", windowNumber: 5, element: element,
                                  selection: NSRange(location: 3, length: 0))
        let paste = NoteCommand.paste(1, content: .text, scope: .texts)
        func run() async {
            XCTAssertTrue(router.runShelf(paste, entry: newer, agentBusy: false, target: CommandTargetReading { place }))
            await finish()
        }

        await run()
        XCTAssertEqual(feedbacks.last?.text, L10n.tr("notes.field.ready"))
        XCTAssertEqual(pasted, ["Nowszy tekst"])
        XCTAssertEqual(copied, "Zachowaj", "the user's clipboard is back")

        func assertEntryRefused(_ label: String) {
            XCTAssertEqual(feedbacks.last?.text, NoteError.unreadable.errorDescription, label)
            XCTAssertEqual(pasted, ["Nowszy tekst"], label)
            XCTAssertEqual(copied, "Zachowaj", label)
        }
        var edited = newer
        edited.caption = "Zmieniony tekst"
        // Changed at the last look, when the text is already on the clipboard.
        var isChanged = false
        onLook = { [unowned self] in
            guard !isChanged, self.copied != "Zachowaj" else { return }
            isChanged = true
            try? await self.archive.save(edited)
        }
        await run()
        XCTAssertTrue(isChanged)
        assertEntryRefused("edited at the last look")
        onLook = { XCTFail("Refused before the field is looked at") }
        await run()
        assertEntryRefused("edited")
        try await archive.save(newer)
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .text, source: "", caption: "Najnowszy"))
        await run()
        assertEntryRefused("moved")
        try FileManager.default.removeItem(at: archive.directory(for: newer.id))
        await run()
        assertEntryRefused("removed")
        XCTAssertTrue(t3.shelfWrites.isEmpty)
        XCTAssertEqual(t3.openCalls, 0)
    }

    func testCommandsWithoutAnExpectedEntryActOnWhateverHasTheNumber() async throws {
        var edited = newer
        edited.caption = "Zmieniony tekst"
        try await archive.save(edited)
        _ = try await shelf.perform(copyNewer)
        XCTAssertEqual(copied, "Zmieniony tekst")
    }

    // MARK: Where the text comes from

    func testRouterTellsTheExpansionOfAnAssistantShortcutFromTheUsersWords() {
        let prompt = "Słuchaj, chciałbym wkleić screen 1 z półki"
        settings.saveAlias(CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: prompt))
        settings.saveAlias(CommandAlias(phrase: "Mój znacznik", targetID: "marker"))
        XCTAssertEqual(settings.commandAliases.count, 2)
        for (input, isShortcut) in [("Moja prośba.", true), (prompt, false), ("Mój znacznik", false), ("Pokaż półkę", false)] {
            XCTAssertEqual(settings.isAssistantShortcut(input), isShortcut, input)
        }
        XCTAssertEqual(settings.commandRequest(for: "Moja prośba"), .text(prompt))
        for (input, qualifies) in [("Moja prośba", false), (prompt, true)] {
            let assessment = router.assessShelfRequest(settings.expandedCommand(input),
                                                       isFromAssistantShortcut: settings.isAssistantShortcut(input))
            XCTAssertEqual(assessment.isQualified, qualifies, input)
            XCTAssertTrue(assessment.hardReasons.isEmpty, input)
        }
        XCTAssertTrue(feedbacks.isEmpty && prompts.isEmpty && !router.isBusy, "it only answers")
    }
}
