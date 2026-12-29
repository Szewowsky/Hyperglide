import AppKit
import ApplicationServices
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// “Wklej tekst 1” in the app where the user worked, from the command to ⌘V. The other app, the keyboard, the clipboard
/// and T3 Code are stand-ins.
@MainActor
final class FieldPasteTests: XCTestCase {
    private static let notes: pid_t = 71
    private static let users = "schowek użytkownika"

    private var suite = ""
    private var root: URL!
    private var archive: NoteArchive!
    private var settings: AppSettings!
    private var shelf: NoteShelf!
    private var app: FakeApp!
    private var t3: MockT3VoiceEnvironment!
    private var router: LocalCommandRouter!
    private var feedbacks: [(text: String, isError: Bool)] = []
    private var prompts: [String] = []
    /// How each of `prompts` could be approved.
    private var answers: [ConsentAnswer] = []
    private var onPrompt: () -> Bool = { true }

    /// Texts: 1 “Nowszy tekst”, 2 of two lines. Images: 1.
    override func setUp() async throws {
        suite = "app.glide.tests.field-paste.\(UUID().uuidString)"
        settings = AppSettings(defaults: InMemoryDefaults(suiteName: suite)!, preferredLanguages: ["pl-PL"])
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        archive = NoteArchive(root: root)
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 100), kind: .text, source: "", caption: "Dwa\nwiersze"))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 200), kind: .text, source: "", caption: "Nowszy tekst"))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 300), kind: .screen, source: "",
                                        caption: "Opis", hasImage: true), image: Data([1]))
        shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        feedbacks = []
        prompts = []
        onPrompt = { true }
        reset()
    }

    override func tearDown() async throws {
        app.board.releaseGlobally()
        L10n.setSelection(.system)
        InMemoryDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        router = nil
        shelf = nil
        settings = nil
    }

    // MARK: Stand-ins

    /// The app in front with the caret in its text field.
    @MainActor
    private final class FakeApp {
        let board = NSPasteboard.withUniqueName()
        let element = AXUIElementCreateApplication(FieldPasteTests.notes) // Only a handle.
        var look: FieldLook
        var looks = 0
        /// Runs before each look, with its number from 1.
        var onLook: (Int) -> Void = { _ in }
        var onPaste: () -> Void = {}
        /// Runs when the focus is asked for right before ⌘V, after the last look.
        var onFocus: () -> Void = {}
        /// Runs right after Hyperglide wrote to the clipboard.
        var onWrite: () -> Void = {}
        /// How much of the text the app takes, and what the user types meanwhile, in UTF-16 units.
        var takes: (String) -> Int = { $0.utf16.count }
        var typedAfter = 0
        var inputs: UInt32 = 7
        var canGiveBack = true
        var canWrite = true
        /// How often the user's clipboard was put back.
        private(set) var returns = 0
        /// Added to the real clock.
        var delay: Duration = .zero
        var placeLimit: Duration = .seconds(10)
        var imageRestoreDelay: Duration = .milliseconds(50)
        private(set) var lastPasteAt: ContinuousClock.Instant?
        private(set) var lastGiveBackAt: ContinuousClock.Instant?
        /// What ⌘V found on the clipboard, and the process that got it.
        private(set) var pasted: [String?] = []
        private(set) var pastedImages: [Data?] = []
        private(set) var pastedTextDuringImage: [String?] = []
        private(set) var pids: [pid_t] = []

        init() {
            look = FieldLook(frontPID: FieldPasteTests.notes, windowNumber: 5,
                             field: .init(element: element, role: "AXTextArea", security: .notSecure),
                             isEditable: true, state: ActuationAX.TextState(length: 10, selectionLocation: 3, selectionLength: 0),
                             isTerminalField: false)
            board.clearContents()
            board.setString(FieldPasteTests.users, forType: .string)
        }

        var environment: FieldPasteEnvironment {
            FieldPasteEnvironment(
                look: {
                    self.looks += 1
                    self.onLook(self.looks)
                    return self.look
                },
                focus: {
                    self.onFocus()
                    return FieldFocus(pid: self.look.frontPID, windowNumber: self.look.windowNumber,
                                      element: self.look.field.element)
                },
                userInputs: { _ in self.inputs },
                textState: { _ in self.look.state },
                preparePaste: { pid in
                    return {
                        let text = self.board.string(forType: .string)
                        let image = self.board.data(forType: .png)
                        self.lastPasteAt = ContinuousClock.now
                        if image != nil {
                            self.pastedImages.append(image)
                            self.pastedTextDuringImage.append(text)
                        } else {
                            self.pasted.append(text)
                        }
                        self.pids.append(pid)
                        let added = self.takes(text ?? "") + self.typedAfter
                        if self.typedAfter > 0 { self.inputs += 1 }
                        if let state = self.look.state, let length = state.length, let caret = state.selectionLocation {
                            self.look.state = ActuationAX.TextState(length: length + added, selectionLocation: caret + added,
                                                                    selectionLength: 0)
                        }
                        self.onPaste()
                    }
                },
                write: { item, board in
                    let cleared = board.clearContents()
                    let isWritten = self.canWrite && board.writeObjects([item])
                    self.onWrite()
                    return (cleared, isWritten)
                },
                giveBack: { items, board, count in
                    self.returns += 1
                    self.lastGiveBackAt = ContinuousClock.now
                    guard self.canGiveBack else {
                        board.clearContents()
                        return .failed
                    }
                    return T3DraftClipboard.giveBack(items, to: board, ifChangeCount: count)
                },
                pasteboard: board,
                placeLimit: placeLimit,
                landWait: .milliseconds(200),
                imageRestoreDelay: imageRestoreDelay,
                now: { ContinuousClock.now + self.delay })
        }
    }

    /// A new app in front, T3 Code behind it, and a router over both.
    private func reset() {
        app?.board.releaseGlobally()
        app = FakeApp()
        t3 = MockT3VoiceEnvironment()
        t3.activeT3Available = false
        t3.focusedField = T3FocusedFieldMetadata(role: "AXTextArea", placeholder: "Ask anything",
                                                 isValueSettable: true, characterCount: 0)
        let shelf = self.shelf!, t3 = self.t3!, app = self.app!
        router = LocalCommandRouter(
            settings: settings,
            confirmAnswer: { [unowned self] question, answer in
                self.prompts.append(question)
                self.answers.append(answer)
                return self.onPrompt()
            },
            hideBar: {}, openSettings: {}, clearDrawings: {}, setRecording: { _ in }, setConversation: { _ in },
            feedback: { [unowned self] text, isError in self.feedbacks.append((text, isError)) },
            actions: LocalCommandActions(
                openT3: { _, _ in XCTFail("T3 opened"); return "" },
                screenStudio: { _, _ in XCTFail("Screen Studio"); return "" },
                note: { try await shelf.perform($0, t3: t3, approve: $1) },
                bindActiveT3: { shelf.bindActiveT3(t3: t3) },
                bindPaste: { shelf.bindPaste(target: $0, t3: t3, field: app.environment) }),
            perf: PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false }),
            keys: APIKeyStore(storage: InMemoryAPIKeyStorage(), allowsEnvironment: false, environment: { [:] }))
    }

    private var place: CommandTarget {
        CommandTarget(pid: Self.notes, bundleID: "com.apple.Notes", windowNumber: 5, element: app.element,
                      selection: NSRange(location: 3, length: 0))
    }

    /// Text 1 of the Shelf from now on.
    private func saveText(_ text: String, at second: TimeInterval) async throws {
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: second), kind: .text, source: "", caption: text))
    }

    /// Synthetic 4×4 JPEG saved to the archive, plus the exact PNG bytes `FieldPaste.pngData(from:)` produces from it.
    private func makeSyntheticImage(red: CGFloat = 0.2, green: CGFloat = 0.5, blue: CGFloat = 0.8) throws -> (jpeg: Data, png: Data) {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let color = NSColor(deviceRed: red, green: green, blue: blue, alpha: 1)
        for y in 0..<4 {
            for x in 0..<4 {
                bitmap.setColor(color, atX: x, y: y)
            }
        }
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
        let png = try XCTUnwrap(FieldPaste.pngData(from: jpeg))
        return (jpeg, png)
    }

    /// Screen 1 of the Shelf from now on.
    @discardableResult
    private func saveScreen(caption: String = "", at second: TimeInterval, kind: ClipNote.Kind = .screen,
                            red: CGFloat = 0.2, green: CGFloat = 0.5, blue: CGFloat = 0.8) async throws -> Data {
        let image = try makeSyntheticImage(red: red, green: green, blue: blue)
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: second), kind: kind, source: "",
                                        caption: caption, hasImage: true), image: image.jpeg)
        return image.png
    }

    private func finished(_ target: CommandTarget?) -> CommandTargetReading { CommandTargetReading { target } }

    private func run(_ phrase: String, target: CommandTargetReading?, _ label: String = "",
                     file: StaticString = #filePath, line: UInt = #line) async {
        feedbacks = []
        XCTAssertTrue(router.handle(phrase, agentBusy: false, target: target), label, file: file, line: line)
        await router.currentTask?.value
    }

    private func assertPasted(_ text: String, _ label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(feedbacks.last?.text, L10n.tr("notes.field.ready"), label, file: file, line: line)
        XCTAssertEqual(feedbacks.last?.isError, false, label, file: file, line: line)
        XCTAssertEqual(app.pasted, [text], label, file: file, line: line)
        XCTAssertEqual(app.pids, [Self.notes], label, file: file, line: line)
        assertClipboardAndT3Untouched(label, file: file, line: line)
    }

    private func assertRefused(_ error: FieldPasteError, _ label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(feedbacks.last?.text, error.errorDescription, label, file: file, line: line)
        XCTAssertEqual(feedbacks.last?.isError, true, label, file: file, line: line)
        XCTAssertEqual(app.pasted, [], label, file: file, line: line)
        XCTAssertEqual(app.pastedImages, [], label, file: file, line: line)
        assertClipboardAndT3Untouched(label, file: file, line: line)
    }

    private func assertImagePasted(_ png: Data, captionSkipped: Bool, _ label: String = "",
                                   file: StaticString = #filePath, line: UInt = #line) {
        let expected: FieldPasteError = captionSkipped ? .imageUnconfirmedCaptionSkipped : .imageUnconfirmed
        XCTAssertEqual(feedbacks.last?.text, expected.errorDescription, label, file: file, line: line)
        XCTAssertEqual(feedbacks.last?.isError, true, label, file: file, line: line)
        XCTAssertEqual(app.pasted, [], label, file: file, line: line)
        XCTAssertEqual(app.pastedImages, [png], label, file: file, line: line)
        XCTAssertEqual(app.pastedTextDuringImage, [nil], label, file: file, line: line)
        XCTAssertEqual(app.pids, [Self.notes], label, file: file, line: line)
        assertClipboardAndT3Untouched(label, file: file, line: line)
    }

    private func assertClipboardAndT3Untouched(_ label: String, file: StaticString, line: UInt) {
        XCTAssertEqual(app.board.string(forType: .string), Self.users, label, file: file, line: line)
        XCTAssertTrue(t3.shelfWrites.isEmpty && t3.imageWrites.isEmpty && t3.copiedToClipboard.isEmpty, label, file: file, line: line)
        XCTAssertEqual(t3.openCalls, 0, label, file: file, line: line)
    }

    // MARK: Another app in front

    /// The shortcut, the conversation and the bar, whose keyboard comes back only a moment after the submit.
    func testTextGoesIntoTheUsersFieldFromEveryWayToGiveACommand() async {
        for way in ["shortcut", "conversation", "bar"] {
            for phrase in ["Wklej tekst 1", "Wklej tekst 1 z półki"] {
                reset()
                var barHasKeyboard = false
                var now: CommandTarget? = place
                let tracker = CommandTargetTracker(barHasKeyboard: { barHasKeyboard }, read: { [unowned self] in
                    now.map { self.finished($0) }
                })
                let target: CommandTargetReading?
                switch way {
                case "shortcut":
                    tracker.holdBegan(session: 1)
                    now = nil // Whatever is read later is not the place of this command.
                    target = tracker.takeHold(session: 1)
                case "bar":
                    tracker.barWillTakeKeyboard()
                    barHasKeyboard = true
                    now = nil
                    target = tracker.target()
                    let settled = app.look
                    app.look.field = .init(element: nil, role: nil, security: .notSecure)
                    app.onLook = { [unowned self] in if $0 == 3 { self.app.look = settled } }
                default:
                    target = tracker.target()
                }
                await run(phrase, target: target, "\(way): \(phrase)")
                assertPasted("Nowszy tekst", "\(way): \(phrase)")
            }
        }
    }

    func testAnotherPlaceThanTheRememberedOneIsRefused() async {
        let other = AXUIElementCreateApplication(1)
        let changes: [(String, (FakeApp) -> Void)] = [
            ("process", { $0.look.frontPID = 72 }), ("window", { $0.look.windowNumber = 6 }),
            ("field", { $0.look.field.element = other }),
        ]
        for (label, change) in changes {
            reset()
            change(app)
            await run("Wklej tekst 1", target: finished(place), label)
            assertRefused(.changedPlace, label)
            // Changed at the last look, when the text is already on the clipboard.
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { change(self.app) } }
            await run("Wklej tekst 1", target: finished(place), label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(.changedPlace, "\(label), last look")
            // Changed while that look still asked about the field: the look itself found nothing wrong.
            reset()
            app.onFocus = { [unowned self] in change(self.app) }
            await run("Wklej tekst 1", target: finished(place), label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(.changedPlace, "\(label), after the last look")
        }
    }

    // MARK: An app without a process number

    /// Discord in front, reported with the process -1. Its place is read, and the front app looked up again at each look
    /// and right before ⌘V, as the app does.
    private func openDiscord() -> (desktop: FakeDesktop, target: CommandTargetReading?) {
        reset()
        let desktop = FakeDesktop()
        desktop.show(desktop.launch("com.hnc.Discord", process: Self.notes), window: Self.notes)
        app.onLook = { [unowned self] _ in self.app.look.frontPID = FrontApp.pid(desktop.probe) }
        app.onFocus = { [unowned self] in self.app.look.frontPID = FrontApp.pid(desktop.probe) }
        let target = CommandTargetReader.read(front: desktop.probe, probe: CommandTargetProbe(
            focusedElement: { AXUIElementCreateApplication($0) }, windowNumber: { _ in 5 },
            selection: { _ in NSRange(location: 3, length: 0) }))
        return (desktop, target)
    }

    func testAppWithoutAProcessNumberTakesTheTextInItsRealProcess() async {
        let (_, target) = openDiscord()
        await run("Wklej tekst 1", target: target)
        assertPasted("Nowszy tekst")
    }

    func testSwitchBetweenAppsWithoutAProcessNumberIsRefused() async {
        // The window number stays the same, so that only the process can tell.
        let steamWindow: pid_t = 72
        for (label, window, atLook) in [("Steam", steamWindow, FieldPasteError.changedPlace),
                                        ("Steam, Discord's window still in front", Self.notes, FieldPasteError.unreadable)] {
            let (desktop, target) = openDiscord()
            let steam = desktop.launch("com.valvesoftware.steam", process: steamWindow)
            app.onLook = { [unowned self] in
                if $0 == 2 { desktop.show(steam, window: window) }
                self.app.look.frontPID = FrontApp.pid(desktop.probe)
            }
            await run("Wklej tekst 1", target: target, label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(atLook, "\(label), last look")

            let (later, laterTarget) = openDiscord()
            let laterSteam = later.launch("com.valvesoftware.steam", process: steamWindow)
            app.onFocus = { [unowned self] in
                later.show(laterSteam, window: window)
                self.app.look.frontPID = FrontApp.pid(later.probe)
            }
            await run("Wklej tekst 1", target: laterTarget, label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(.changedPlace, "\(label), after the last look")
        }
    }

    /// Never -1 == -1: such a place is refused before anything is looked at, and ⌘V can't even be prepared.
    func testPlaceWithoutARealProcessIsRefused() async {
        for pid in [-1, 0] as [pid_t] {
            reset()
            var unknown = place
            unknown.pid = pid
            app.look.frontPID = pid
            await run("Wklej tekst 1", target: finished(unknown))
            assertRefused(.unknownPlace)
            XCTAssertEqual(app.looks, 0)
            XCTAssertThrowsError(try FieldPaste.checkPlace(unknown, for: .image(Data())))
            XCTAssertNil(FieldPaste.preparePaste(pid: pid, post: { _, _ in XCTFail("sent") }))
        }
    }

    /// A key, a click or a scroll since the last look began, although the focus looks the same.
    func testUserInputSinceTheLastLookIsRefused() async {
        app.onLook = { [unowned self] in if $0 == 2 { self.app.inputs += 1 } }
        await run("Wklej tekst 1", target: finished(place))
        assertRefused(.changedPlace, "during the look")
        reset()
        app.onFocus = { [unowned self] in self.app.inputs += 1 }
        await run("Wklej tekst 1", target: finished(place))
        assertRefused(.changedPlace, "after the look")
        reset()
        app.onLook = { [unowned self] in if $0 == 1 { self.app.inputs += 1 } }
        await run("Wklej tekst 1", target: finished(place))
        assertPasted("Nowszy tekst", "before it")
    }

    /// The last look itself was quick, but what came after it used up the time its answer is good for.
    func testLookThatIsTooOldRightBeforeThePasteIsRefused() async {
        app.onFocus = { [unowned self] in self.app.delay = .milliseconds(500) }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(app.looks, 2)
        assertRefused(.unreadable)
    }

    func testFieldThatTurnsIntoAPasswordFieldInTheLastLookIsRefused() async {
        for change in [{ $0.field.security = .secure }, { $0.field.labels = ["Hasło"] }] as [(inout FieldLook) -> Void] {
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { change(&self.app.look) } }
            await run("Wklej tekst 1", target: finished(place))
            XCTAssertEqual(app.looks, 2)
            assertRefused(.protectedField)
        }
    }

    func testFieldThatCannotTakeTheTextIsRefusedWithItsReason() async {
        let cases: [(String, FieldPasteError, (inout FieldLook) -> Void)] = [
            ("button", .notTextField, { $0.field.role = "AXButton" }),
            ("page", .notTextField, { $0.field.role = "AXWebArea" }),
            ("read-only text", .notTextField, { $0.isEditable = false }),
            ("fixed combo box", .notTextField, { $0.field.role = "AXComboBox"; $0.isEditable = false }),
            ("secure", .protectedField, { $0.field.security = .secure }),
            ("password by label", .protectedField, { $0.field.labels = ["Hasło"] }),
            ("password by label, half read", .protectedField, { $0.field.labels = ["Password"]; $0.field.security = .unknown }),
            ("selection", .selection, { $0.state?.selectionLength = 4 }),
            ("nothing focused", .unreadable, { $0.field.element = nil }),
            ("no window", .unreadable, { $0.windowNumber = nil }),
            ("no role", .unreadable, { $0.field.role = nil }),
            ("unknown kind", .unreadable, { $0.field.security = .unknown }),
            ("unknown editing", .unreadable, { $0.isEditable = nil }),
            ("unknown selection", .unreadable, { $0.state?.selectionLength = nil }),
            ("unknown caret", .unreadable, { $0.state = nil }),
        ]
        for (label, reason, change) in cases {
            reset()
            change(&app.look)
            await run("Wklej tekst 1", target: finished(place), label)
            assertRefused(reason, label)
        }
        for role in ["AXTextField", "AXComboBox"] {
            reset()
            app.look.field.role = role
            await run("Wklej tekst 1", target: finished(place), role)
            assertPasted("Nowszy tekst", role)
        }
    }

    func testTerminalTakesOneLineOnly() async {
        for bundle in FieldPaste.terminalBundleIDs {
            var terminal = place
            terminal.bundleID = bundle
            reset()
            terminal.element = app.element
            await run("Wklej tekst 2", target: finished(terminal), bundle)
            assertRefused(.multilineInTerminal, bundle)
            app.look.isEditable = false // Its screen is not an editable text.
            await run("Wklej tekst 1", target: finished(terminal), bundle)
            assertPasted("Nowszy tekst", bundle)
        }
        reset()
        await run("Wklej tekst 2", target: finished(place))
        assertPasted("Dwa\nwiersze", "elsewhere")
    }

    func testRexAndHerdrMatchTerminalShelfRulesAndDifferFromEditor() async throws {
        let png = try await saveScreen(at: 400)
        for bundle in ["com.apple.Terminal", "com.superlogical.rex", "dev.herdr.app"] {
            XCTAssertTrue(FieldPaste.terminalBundleIDs.contains(bundle), bundle)
            var terminal = place
            terminal.bundleID = bundle
            terminal.element = app.element
            // Multi-line text refused.
            reset()
            await run("Wklej tekst 2", target: finished(terminal), bundle)
            assertRefused(.multilineInTerminal, bundle)
            // Image refused without even looking at the field.
            reset()
            app.look.isEditable = false
            await run("Wklej screen 1", target: finished(terminal), bundle)
            assertRefused(.imageInTerminal, bundle)
            XCTAssertEqual(app.looks, 0, bundle)
            // Single-line text still allowed even when isEditable == false.
            reset()
            app.look.isEditable = false
            await run("Wklej tekst 1", target: finished(terminal), bundle)
            assertPasted("Nowszy tekst", bundle)
        }
        // Ordinary editor keeps multi-line text and image paste unchanged.
        reset()
        await run("Wklej tekst 2", target: finished(place))
        assertPasted("Dwa\nwiersze", "editor multiline")
        reset()
        await run("Wklej screen 1", target: finished(place))
        assertImagePasted(png, captionSkipped: false, "editor image")
    }

    /// A terminal inside a code editor has the editor's identifier.
    func testTerminalIsAlsoToldByItsField() async {
        for (label, known, reason) in [("terminal", true, .multilineInTerminal), ("unknown", nil, .unreadable)]
            as [(String, Bool?, FieldPasteError)] {
            reset()
            app.look.isTerminalField = known
            await run("Wklej tekst 2", target: finished(place), label)
            assertRefused(reason, label)
            await run("Wklej tekst 1", target: finished(place), label)
            assertPasted("Nowszy tekst", label)
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { self.app.look.isTerminalField = known } }
            await run("Wklej tekst 2", target: finished(place), label)
            assertRefused(reason, "\(label), last look")
        }
        for metadata in [T3FocusedFieldMetadata(description: "Terminal 1, zsh"),
                         T3FocusedFieldMetadata(domClasses: ["xterm-helper-textarea"])] {
            XCTAssertTrue(T3PromptFieldClassifier.isTerminal(metadata))
        }
        XCTAssertFalse(T3PromptFieldClassifier.isTerminal(T3FocusedFieldMetadata(description: "Treść wiadomości", domIdentifier: "editor")))
    }

    func testNamesOfAnotherKindLeaveTheTerminalUnknown() {
        struct Failure: Error {}
        let list = "AXDOMClassList", identifier = "AXDOMIdentifier"
        let cases: [(String, [String: CFTypeRef], Bool?)] = [
            ("no names", [:], false), ("no classes", [list: [String]() as CFArray], false),
            ("terminal", [list: ["xterm-helper-textarea"] as CFArray], true),
            ("terminal by its identifier", [identifier: "terminal" as CFString], true),
            ("classes as a number", [list: 1 as CFNumber], nil), ("classes as a text", [list: "editor" as CFString], nil),
            ("list of numbers", [list: [1, 2] as CFArray], nil), ("identifier as a number", [identifier: 1 as CFNumber], nil),
        ]
        for (label, answers, isTerminal) in cases {
            XCTAssertEqual(FieldPaste.isTerminalField(labels: ["Treść"]) { answers[$0] }, isTerminal, label)
        }
        XCTAssertNil(FieldPaste.isTerminalField(labels: []) { _ in throw Failure() })
    }

    func testControlCharactersAreRefusedEverywhere() async throws {
        var terminal = place
        terminal.bundleID = "com.apple.Terminal"
        for (index, control) in ["\u{0}", "\u{3}", "\u{8}", "\u{1B}", "\u{7F}", "\u{85}", "\u{9B}"].enumerated() {
            try await saveText("a\(control)b", at: 210 + Double(index))
            await run("Wklej tekst 1", target: finished(place), "\(index)")
            assertRefused(.controlCharacters, "\(index)")
            await run("Wklej tekst 1", target: finished(terminal), "terminal \(index)")
            XCTAssertEqual(feedbacks.last?.isError, true)
            XCTAssertEqual(app.pasted, [])
        }
        try await saveText("kolumna\twartość", at: 250)
        await run("Wklej tekst 1", target: finished(terminal))
        assertPasted("kolumna\twartość", "a tab")
    }

    func testLineBreaksAtTheEndAreNeverPasted() async throws {
        try await saveText("ls\r\n\n", at: 250)
        for bundle in ["com.apple.Notes", "com.apple.Terminal"] {
            reset()
            var target = place
            target.bundleID = bundle
            await run("Wklej tekst 1", target: finished(target), bundle)
            assertPasted("ls", bundle)
        }
        XCTAssertEqual(FieldPaste.pasteable("a\nb\n"), "a\nb")
        XCTAssertEqual(FieldPaste.pasteable("a "), "a ")
    }

    /// The function the app uses, with its events caught instead of posted.
    func testOnlyCommandVIsSent() throws {
        var events: [(event: CGEvent, pid: pid_t)] = []
        let send = try XCTUnwrap(FieldPaste.preparePaste(pid: Self.notes, post: { events.append(($0, $1)) }))
        XCTAssertTrue(events.isEmpty, "prepared, not sent")
        send()
        let layout = ActuationKeyboardLayout.shared
        layout.refreshIfNeeded()
        let key = try XCTUnwrap(layout.keyCode(for: KeyCombo(modifiers: [.command], key: "v")))
        XCTAssertEqual(events.map { $0.event.type }, [.keyDown, .keyUp])
        XCTAssertEqual(events.map { $0.event.getIntegerValueField(.keyboardEventKeycode) }, [Int64(key.code), Int64(key.code)])
        XCTAssertFalse([36, 76].contains(Int(key.code)), "neither Return nor Enter")
        for (event, pid) in events {
            XCTAssertEqual(pid, Self.notes)
            XCTAssertEqual(event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]), .maskCommand)
        }
    }

    func testUnknownPlaceIsRefused() async {
        var noElement = place, noWindow = place
        noElement.element = nil
        noWindow.windowNumber = nil
        for (label, target) in [("none", nil), ("no answer", finished(nil)), ("no element", finished(noElement)),
                                ("no window", finished(noWindow))] as [(String, CommandTargetReading?)] {
            await run("Wklej tekst 1", target: target, label)
            assertRefused(.unknownPlace, label)
        }
        // The app hangs: the command doesn't wait for it longer than its limit.
        app.placeLimit = .milliseconds(20)
        await run("Wklej tekst 1", target: CommandTargetReading {
            try? await Task.sleep(for: .seconds(60))
            return nil
        }, "too late")
        assertRefused(.unknownPlace, "too late")
        XCTAssertEqual(app.looks, 0)
    }

    /// D3 / ticket 39: outside T3 Code, an image with a caption sends the image only and says the caption was skipped.
    func testImageOutsideT3IsPastedAloneAndNeverConfirmed() async throws {
        let png = try await saveScreen(caption: "Opis", at: 350)
        for phrase in ["Wklej screen 1", "Wklej screen 1 z półki", "Wklej screen 1 z opisem", "Wklej wpis 1"] {
            reset()
            await run(phrase, target: finished(place), phrase)
            assertImagePasted(png, captionSkipped: true, phrase)
        }
        XCTAssertEqual(LocalCommand.recognize("Skopiuj screen 1 z półki"),
                       .glide(.note(.copyEntry(1, content: .image, scope: .images))), "what the hint says to say")
    }

    // MARK: The clipboard

    func testProtectedClipboardIsRefusedAndKept() async {
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        app.board.clearContents()
        app.board.setString(Self.users, forType: .string)
        app.board.setData(Data(), forType: concealed)
        let version = app.board.changeCount
        await run("Wklej tekst 1", target: finished(place))
        assertRefused(.clipboard)
        XCTAssertEqual(app.board.changeCount, version)
    }

    func testUnconfirmedPasteSaysSoAndGivesTheClipboardBack() async {
        app.takes = { _ in 0 }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.unconfirmed.errorDescription)
        XCTAssertEqual(feedbacks.last?.isError, true)
        XCTAssertEqual(app.pasted, ["Nowszy tekst"], "sent once, never repeated")
        XCTAssertEqual(app.board.string(forType: .string), Self.users)
    }

    /// Two characters, one typed by the user, ⌘V ignored: that is not a landed paste. Nor are two typed ones.
    func testTypingIsNeverTakenForALandedPaste() async throws {
        try await saveText("ab", at: 250)
        for typed in [1, 2] {
            reset()
            app.takes = { _ in 0 }
            app.typedAfter = typed
            await run("Wklej tekst 1", target: finished(place), "\(typed)")
            XCTAssertEqual(feedbacks.last?.text, FieldPasteError.unconfirmed.errorDescription, "\(typed)")
            XCTAssertEqual(app.board.string(forType: .string), Self.users, "\(typed)")
        }
        // Half of the text, without any typing.
        reset()
        app.takes = { _ in 1 }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.unconfirmed.errorDescription)
    }

    func testLandedPasteIsToldByTheCaretAndTheLength() {
        func state(_ length: Int?, _ caret: Int?) -> ActuationAX.TextState {
            .init(length: length, selectionLocation: caret, selectionLength: 0)
        }
        let cases: [(String, ActuationAX.TextState, ActuationAX.TextState, Bool)] = [
            ("both", state(10, 3), state(14, 7), true), ("no length", state(nil, 3), state(nil, 7), false),
            ("one character replaced", state(1, 0), state(4, 4), false), ("length only", state(10, 3), state(14, 3), false),
            ("caret only", state(10, 3), state(10, 7), false), ("too much", state(10, 3), state(15, 8), false),
            ("length gone", state(10, 3), state(nil, 7), false), ("nothing", state(10, 3), state(10, 3), false),
        ]
        for (label, before, now, isLanded) in cases {
            XCTAssertEqual(FieldPaste.shows(4, in: now, since: before), isLanded, label)
        }
        // One character was there, one was to be pasted, and only the caret moved.
        XCTAssertFalse(FieldPaste.shows(1, in: state(1, 1), since: state(1, 0)))
    }

    func testFailedWriteGivesBackOnlyOverItsOwnClearing() async {
        app.canWrite = false
        await run("Wklej tekst 1", target: finished(place))
        assertRefused(.clipboard, "nobody else wrote")
        XCTAssertEqual(app.returns, 1)
        // The user emptied the clipboard right after it: the newer state stays, although it is empty too.
        reset()
        app.canWrite = false
        app.onWrite = { [unowned self] in self.app.board.clearContents() }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pasted, [])
        XCTAssertEqual(app.returns, 0)
        XCTAssertNil(app.board.string(forType: .string))
    }

    /// Someone copies between Hyperglide's write and the moment it notes the clipboard's count.
    func testCopyRightAfterTheWriteIsKept() async {
        app.onWrite = { [unowned self] in
            self.app.board.clearContents()
            self.app.board.setString("nowsze", forType: .string)
        }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pasted, [])
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
    }

    func testLostClipboardIsSaidWithWhatHappenedToThePaste() async {
        app.canGiveBack = false
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(app.pasted, ["Nowszy tekst"])
        XCTAssertEqual(feedbacks.last?.text, L10n.format("notes.field.clipboard_lost", L10n.tr("notes.field.ready")))
        XCTAssertEqual(feedbacks.last?.isError, false, "the text is there: nothing to repeat")
        reset()
        app.canGiveBack = false
        app.takes = { _ in 0 }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, L10n.format("notes.field.clipboard_lost", L10n.tr("notes.field.unconfirmed")))
        XCTAssertEqual(feedbacks.last?.isError, true)
        reset()
        app.canGiveBack = false
        app.onFocus = { [unowned self] in self.app.look.windowNumber = 6 }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(app.pasted, [])
        XCTAssertEqual(feedbacks.last?.text, L10n.format("notes.field.clipboard_lost", L10n.tr("notes.field.changed_place")))
    }

    func testClipboardChangedByTheUserIsNeverOverwritten() async {
        func userCopies() {
            app.board.clearContents()
            app.board.setString("nowsze", forType: .string)
        }
        app.onLook = { if $0 == 2 { userCopies() } }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pasted, [])
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
        reset()
        app.onPaste = { userCopies() }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.isError, false)
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
    }

    // MARK: Stop and the confirmation card

    func testStopBeforeThePasteSendsNothing() async {
        // While the place is still being read.
        let started = expectation(description: "the reading started")
        XCTAssertTrue(router.handle("Wklej tekst 1", agentBusy: false, target: CommandTargetReading {
            started.fulfill()
            try? await Task.sleep(for: .seconds(60))
            return nil
        }))
        await fulfillment(of: [started], timeout: 10)
        router.cancel()
        await router.currentTask?.value
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])
        XCTAssertEqual(app.looks, 0)
        // During the first and during the last look.
        for look in [1, 2] {
            reset()
            app.onLook = { [unowned self] in if $0 == look { self.router.cancel() } }
            await run("Wklej tekst 1", target: finished(place))
            XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped], "look \(look)")
            XCTAssertEqual(app.pasted, [], "look \(look)")
            XCTAssertEqual(app.board.string(forType: .string), Self.users, "look \(look)")
        }
    }

    func testStopAfterThePasteStillGivesTheClipboardBack() async {
        app.onPaste = { [unowned self] in self.router.cancel() }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(app.pasted, ["Nowszy tekst"])
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])
        XCTAssertEqual(app.board.string(forType: .string), Self.users)
    }

    func testThePasteButtonAndWhatReturnMayNotPaste() async throws {
        settings.confirmEveryChange = true
        onPrompt = { false }
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(answers, [ConsentAnswer(button: .paste)])
        try await saveText("sudo reboot", at: 9_000)
        reset()
        answers = []
        await run("Wklej tekst 1", target: finished(place))
        XCTAssertEqual(answers, [ConsentAnswer(button: .paste, allowsReturn: false)])
    }

    func testConfirmationAsksOnceAndThePlaceIsCheckedAgainAfterIt() async {
        settings.confirmEveryChange = true
        await run("Wklej tekst 1", target: finished(place))
        assertPasted("Nowszy tekst", "approved")
        XCTAssertEqual(prompts, [L10n.format("local_change.shelf.here", L10n.format("local_change.shelf.position_text", "2", "1"),
                                             "Nowszy tekst")])
        for approved in [true, false] {
            reset()
            prompts = []
            onPrompt = { [unowned self] in
                if approved { self.app.look.windowNumber = 6 }
                return approved
            }
            await run("Wklej tekst 1", target: finished(place))
            XCTAssertEqual(prompts.count, 1)
            XCTAssertEqual(app.pasted, [])
            XCTAssertEqual(feedbacks.last?.text, approved ? FieldPasteError.changedPlace.errorDescription
                                                         : L10n.tr("local_change.cancelled"))
            XCTAssertEqual(app.board.string(forType: .string), Self.users)
        }
        // What can't work is refused without a question.
        reset()
        prompts = []
        app.look.field.role = "AXButton"
        await run("Wklej tekst 1", target: finished(place))
        assertRefused(.notTextField)
        XCTAssertEqual(prompts, [])
    }

    // MARK: T3 Code

    private func t3Place(document: String? = "app://t3/#/thread/existing", window: Int? = 1) -> CommandTargetReading {
        finished(CommandTarget(pid: 4242, bundleID: T3VoiceAction.bundleID, windowNumber: window,
                               t3: T3ShelfRecipient(pid: 4242, isFrontmost: true, documentID: document)))
    }

    func testT3InFrontTakesATextOnlyInItsEmptyMessageField() async {
        for phrase in ["Wklej tekst 1", "Wklej tekst 1 z półki"] {
            for (state, change) in [
                ("empty", { _ in }), ("answer field", { $0.focusedField?.placeholder = "Type your answer" }),
                ("draft in progress", { $0.focusedField?.characterCount = 12 }),
            ] as [(String, (MockT3VoiceEnvironment) -> Void)] {
                reset()
                t3.activeT3Available = true
                change(t3)
                await run(phrase, target: t3Place(), state)
                XCTAssertEqual(t3.shelfWrites.map(\.text), state == "empty" ? ["Nowszy tekst"] : [], state)
                XCTAssertEqual(feedbacks.last?.text,
                               L10n.tr(state == "empty" ? "t3.shelf.ready" : "t3.shelf.unavailable"), state)
                XCTAssertEqual(t3.openCalls, 0, state)
                XCTAssertEqual(app.looks, 0, state)
                XCTAssertEqual(app.pasted, [], state)
            }
        }
    }

    func testRememberedT3ConversationMustStillBeTheOneInFront() async {
        let hint = L10n.format("notes.field.unknown_t3", "Wklej tekst 1 do T3 Code")
        let onlyProcess = finished(CommandTarget(pid: 4242, bundleID: T3VoiceAction.bundleID))
        let otherProcess = finished(CommandTarget(pid: 1, bundleID: T3VoiceAction.bundleID, windowNumber: 1,
                                                  t3: T3ShelfRecipient(pid: 1, isFrontmost: true,
                                                                       documentID: "app://t3/#/thread/existing")))
        let cases: [(String, CommandTargetReading?, String)] = [
            ("same", t3Place(), L10n.tr("t3.shelf.ready")),
            ("document not read then", t3Place(document: nil), hint), ("window not read then", t3Place(window: nil), hint),
            ("only the process known", onlyProcess, hint), ("no place", nil, hint),
            ("another document", t3Place(document: "app://t3/#/thread/other"), hint),
            ("another window", t3Place(window: 2), hint), ("another process", otherProcess, hint),
        ]
        for (label, target, answer) in cases {
            reset()
            t3.activeT3Available = true
            await run("Wklej tekst 1", target: target, label)
            XCTAssertEqual(t3.shelfWrites.map(\.text), label == "same" ? ["Nowszy tekst"] : [], label)
            XCTAssertEqual(feedbacks.last?.text, answer, label)
            XCTAssertEqual(app.pasted, [], label)
        }
        // The window of the T3 in front can't be read now.
        reset()
        t3.activeT3Available = true
        t3.currentWindowNumber = nil
        await run("Wklej tekst 1", target: t3Place())
        XCTAssertTrue(t3.shelfWrites.isEmpty)
        XCTAssertEqual(feedbacks.last?.text, hint)
        // Named, T3 takes the text whatever was remembered.
        for target in [t3Place(document: nil, window: nil), t3Place(document: "app://t3/#/thread/other"), nil] {
            reset()
            t3.activeT3Available = true
            await run("Wklej tekst 1 do T3 Code", target: target)
            XCTAssertEqual(t3.shelfWrites.map(\.text), ["Nowszy tekst"])
        }
    }

    /// The hint names the same entry, and what it says to say goes to the T3 in front.
    func testT3HintSaysTheSamePasteForT3() async {
        for (phrase, said) in [
            ("Wklej tekst 1", "Wklej tekst 1 do T3 Code"), ("Wklej tekst 2 z półki", "Wklej tekst 2 do T3 Code"),
            ("Wklej screen 1", "Wklej screen 1 do T3 Code"), ("Wklej wpis 1 z opisem", "Wklej wpis 1 z opisem do T3 Code"),
        ] {
            reset()
            t3.activeT3Available = true
            await run(phrase, target: t3Place(document: nil), phrase)
            XCTAssertEqual(feedbacks.last?.text, L10n.format("notes.field.unknown_t3", said), phrase)
            XCTAssertTrue(t3.shelfWrites.isEmpty && t3.imageWrites.isEmpty, phrase)
            XCTAssertEqual(LocalCommand.recognize(phrase)?.withDestination, LocalCommand.recognize(said), phrase)
            guard case .glide(.note(.draftT3(_, _, _, _, true)))? = LocalCommand.recognize(said) else {
                XCTFail("not the short form: \(said)")
                continue
            }
        }
        // Another app in front: nothing about T3.
        reset()
        await run("Wklej tekst 1", target: nil)
        assertRefused(.unknownPlace)
        for (language, start, said) in [(InterfaceLanguage.polish, "Nie mogę potwierdzić", "Wklej tekst 1 do T3 Code"),
                                        (.english, "I can’t confirm", "Paste text 1 into T3 Code")] {
            L10n.setSelection(language)
            let text = FieldPasteError.t3Hint(for: .paste(1, content: .text, scope: .texts)).errorDescription ?? ""
            XCTAssertTrue(text.hasPrefix(start) && text.contains(said), text)
        }
    }

    func testBusyAgentRefusesAPasteWithoutSpeakingOfT3() {
        for (phrase, key) in [("Wklej tekst 1", "local_cmd.refusal.paste"), ("Wklej tekst 1 do T3 Code", "local_cmd.refusal.t3")] {
            XCTAssertTrue(router.handle(phrase, agentBusy: true, target: finished(place)), phrase)
            XCTAssertEqual(feedbacks.last?.text, L10n.tr(key), phrase)
            XCTAssertNil(router.currentTask, phrase)
        }
    }

    func testNamedT3NeverMeansTheOtherAppInFront() async {
        for phrase in ["Wklej tekst 1 do T3 Code", "Wklej tekst 1 z półki do obecnego wątku w T3", "Wklej screen 1 do T3 Code"] {
            await run(phrase, target: finished(place), phrase)
            XCTAssertEqual(feedbacks.last?.text, L10n.tr("t3.shelf.unavailable"), phrase)
            XCTAssertEqual(feedbacks.last?.isError, true, phrase)
            XCTAssertEqual(app.looks, 0, phrase)
            XCTAssertEqual(app.pasted, [], phrase)
            assertClipboardAndT3Untouched(phrase, file: #filePath, line: #line)
        }
        // The full form brings T3 to the front itself.
        await run("Wklej tekst 1 z półki do T3", target: finished(place))
        XCTAssertEqual(t3.openCalls, 1)
        XCTAssertEqual(t3.shelfWrites.map(\.text), ["Nowszy tekst"])
        XCTAssertEqual(app.pasted, [])
    }

    // MARK: Images outside T3 Code (ticket 39)

    func testImageGoesIntoTheUsersFieldFromEveryWayToGiveACommand() async throws {
        let png = try await saveScreen(caption: "", at: 400)
        for way in ["shortcut", "conversation", "bar"] {
            for phrase in ["Wklej screen 1", "Wklej screen 1 z półki"] {
                reset()
                var barHasKeyboard = false
                var now: CommandTarget? = place
                let tracker = CommandTargetTracker(barHasKeyboard: { barHasKeyboard }, read: { [unowned self] in
                    now.map { self.finished($0) }
                })
                let target: CommandTargetReading?
                switch way {
                case "shortcut":
                    tracker.holdBegan(session: 1)
                    now = nil
                    target = tracker.takeHold(session: 1)
                case "bar":
                    tracker.barWillTakeKeyboard()
                    barHasKeyboard = true
                    now = nil
                    target = tracker.target()
                    let settled = app.look
                    app.look.field = .init(element: nil, role: nil, security: .notSecure)
                    app.onLook = { [unowned self] in if $0 == 3 { self.app.look = settled } }
                default:
                    target = tracker.target()
                }
                await run(phrase, target: target, "\(way): \(phrase)")
                assertImagePasted(png, captionSkipped: false, "\(way): \(phrase)")
            }
        }
    }

    func testImageWithCaptionPastesImageOnlyAndSaysCaptionWasSkipped() async throws {
        let png = try await saveScreen(caption: "Tajny opis z półki", at: 410)
        for phrase in ["Wklej screen 1", "Wklej screen 1 z półki", "Wklej screen 1 z opisem", "Wklej wpis 1"] {
            reset()
            await run(phrase, target: finished(place), phrase)
            assertImagePasted(png, captionSkipped: true, phrase)
            let message = feedbacks.last?.text ?? ""
            XCTAssertTrue(message.contains("Wysłano wklejenie, nie mogę go potwierdzić"), phrase)
            XCTAssertTrue(message.contains("Opis pominięto"), phrase)
            XCTAssertFalse(message.localizedCaseInsensitiveContains("wklejono"), phrase)
            XCTAssertFalse(message.contains("Tajny opis"), phrase)
        }
        // A screen without a caption asked with "z opisem" is refused before touching the clipboard.
        _ = try await saveScreen(caption: "   ", at: 420)
        reset()
        await run("Wklej screen 1 z opisem", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, NoteError.missingCaption.errorDescription)
        XCTAssertEqual(feedbacks.last?.isError, true)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("missing caption", file: #filePath, line: #line)
    }

    func testImageIntoAnotherPlaceThanTheRememberedOneIsRefused() async throws {
        _ = try await saveScreen(at: 400)
        let other = AXUIElementCreateApplication(1)
        let changes: [(String, (FakeApp) -> Void)] = [
            ("process", { $0.look.frontPID = 72 }), ("window", { $0.look.windowNumber = 6 }),
            ("field", { $0.look.field.element = other }),
        ]
        for (label, change) in changes {
            reset()
            change(app)
            await run("Wklej screen 1", target: finished(place), label)
            assertRefused(.changedPlace, label)
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { change(self.app) } }
            await run("Wklej screen 1", target: finished(place), label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(.changedPlace, "\(label), last look")
            reset()
            app.onFocus = { [unowned self] in change(self.app) }
            await run("Wklej screen 1", target: finished(place), label)
            XCTAssertEqual(app.looks, 2, label)
            assertRefused(.changedPlace, "\(label), after the last look")
        }
    }

    func testImageUserInputAndStaleLookAreRefused() async throws {
        let png = try await saveScreen(at: 400)
        app.onLook = { [unowned self] in if $0 == 2 { self.app.inputs += 1 } }
        await run("Wklej screen 1", target: finished(place))
        assertRefused(.changedPlace, "during the look")
        reset()
        app.onFocus = { [unowned self] in self.app.inputs += 1 }
        await run("Wklej screen 1", target: finished(place))
        assertRefused(.changedPlace, "after the look")
        reset()
        app.onFocus = { [unowned self] in self.app.delay = .milliseconds(500) }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(app.looks, 2)
        assertRefused(.unreadable, "stale look")
        reset()
        app.onLook = { [unowned self] in if $0 == 1 { self.app.inputs += 1 } }
        await run("Wklej screen 1", target: finished(place))
        assertImagePasted(png, captionSkipped: false, "input before look 1")
    }

    func testImageFieldRefusalsMatchTextRefusals() async throws {
        let png = try await saveScreen(at: 400)
        let cases: [(String, FieldPasteError, (inout FieldLook) -> Void)] = [
            ("button", .notTextField, { $0.field.role = "AXButton" }),
            ("page", .notTextField, { $0.field.role = "AXWebArea" }),
            ("read-only text", .notTextField, { $0.isEditable = false }),
            ("fixed combo box", .notTextField, { $0.field.role = "AXComboBox"; $0.isEditable = false }),
            ("secure", .protectedField, { $0.field.security = .secure }),
            ("password by label", .protectedField, { $0.field.labels = ["Hasło"] }),
            ("password by label, half read", .protectedField, { $0.field.labels = ["Password"]; $0.field.security = .unknown }),
            ("selection", .selection, { $0.state?.selectionLength = 4 }),
            ("nothing focused", .unreadable, { $0.field.element = nil }),
            ("no window", .unreadable, { $0.windowNumber = nil }),
            ("no role", .unreadable, { $0.field.role = nil }),
            ("unknown kind", .unreadable, { $0.field.security = .unknown }),
            ("unknown editing", .unreadable, { $0.isEditable = nil }),
            ("unknown selection", .unreadable, { $0.state?.selectionLength = nil }),
            ("unknown caret", .unreadable, { $0.state = nil }),
            ("unknown terminal field", .unreadable, { $0.isTerminalField = nil }),
        ]
        for (label, reason, change) in cases {
            reset()
            change(&app.look)
            await run("Wklej screen 1", target: finished(place), label)
            assertRefused(reason, label)
        }
        // Field turning into a password field during the last look.
        for change in [{ $0.field.security = .secure }, { $0.field.labels = ["Hasło"] }] as [(inout FieldLook) -> Void] {
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { change(&self.app.look) } }
            await run("Wklej screen 1", target: finished(place))
            XCTAssertEqual(app.looks, 2)
            assertRefused(.protectedField)
        }
        // Unknown and hanging target readings.
        var noElement = place, noWindow = place
        noElement.element = nil
        noWindow.windowNumber = nil
        for (label, target) in [("none", nil), ("no answer", finished(nil)), ("no element", finished(noElement)),
                                ("no window", finished(noWindow))] as [(String, CommandTargetReading?)] {
            reset()
            await run("Wklej screen 1", target: target, label)
            assertRefused(.unknownPlace, label)
        }
        reset()
        app.placeLimit = .milliseconds(20)
        await run("Wklej screen 1", target: CommandTargetReading {
            try? await Task.sleep(for: .seconds(60))
            return nil
        }, "too late")
        assertRefused(.unknownPlace, "too late")
        XCTAssertEqual(app.looks, 0)
        // Allowed text roles paste the image.
        for role in ["AXTextField", "AXComboBox"] {
            reset()
            app.look.field.role = role
            await run("Wklej screen 1", target: finished(place), role)
            assertImagePasted(png, captionSkipped: false, role)
        }
        // Corrupt image bytes on disk are refused without touching the clipboard.
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 500), kind: .screen, source: "",
                                        caption: "", hasImage: true), image: Data([1, 2, 3]))
        reset()
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, NoteError.missingImage.errorDescription)
        XCTAssertEqual(feedbacks.last?.isError, true)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("corrupt image", file: #filePath, line: #line)
    }

    func testImageInTerminalIsRefused() async throws {
        _ = try await saveScreen(at: 400)
        for bundle in FieldPaste.terminalBundleIDs {
            var terminal = place
            terminal.bundleID = bundle
            reset()
            terminal.element = app.element
            app.look.isEditable = false
            await run("Wklej screen 1", target: finished(terminal), bundle)
            assertRefused(.imageInTerminal, bundle)
            XCTAssertEqual(app.looks, 0, bundle)
        }
        for (label, known, reason) in [("terminal", true, .imageInTerminal), ("unknown", nil, .unreadable)]
            as [(String, Bool?, FieldPasteError)] {
            reset()
            app.look.isTerminalField = known
            await run("Wklej screen 1", target: finished(place), label)
            assertRefused(reason, label)
            reset()
            app.onLook = { [unowned self] in if $0 == 2 { self.app.look.isTerminalField = known } }
            await run("Wklej screen 1", target: finished(place), label)
            assertRefused(reason, "\(label), last look")
        }
    }

    func testImageClipboardProtectionsAndRestore() async throws {
        let png = try await saveScreen(at: 400)
        XCTAssertEqual(FieldPasteEnvironment().imageRestoreDelay, FieldPaste.imageRestoreDelay)
        XCTAssertGreaterThanOrEqual(FieldPaste.imageRestoreDelay, .seconds(1))

        // Protected clipboard types are refused without touching the clipboard.
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                     "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"] {
            reset()
            app.board.clearContents()
            app.board.setString(Self.users, forType: .string)
            app.board.setData(Data(), forType: .init(type))
            let version = app.board.changeCount
            await run("Wklej screen 1", target: finished(place), type)
            assertRefused(.clipboard, type)
            XCTAssertEqual(app.board.changeCount, version, type)
        }

        // Wait before restore and preserve a previous binary image item on the user's clipboard.
        let userImage = try makeSyntheticImage(red: 0.9, green: 0.1, blue: 0.1).png
        reset()
        app.imageRestoreDelay = .milliseconds(80)
        app.board.clearContents()
        app.board.setData(userImage, forType: .png)
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.imageUnconfirmed.errorDescription)
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(app.pastedTextDuringImage, [nil])
        XCTAssertEqual(app.board.data(forType: .png), userImage)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(app.lastGiveBackAt) - XCTUnwrap(app.lastPasteAt), .milliseconds(70))

        // Failed restore reports a separate message together with what happened to the paste.
        reset()
        app.canGiveBack = false
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(feedbacks.last?.text,
                       L10n.format("notes.field.clipboard_lost", FieldPasteError.imageUnconfirmed.errorDescription ?? ""))
        XCTAssertEqual(feedbacks.last?.isError, true)
        reset()
        app.canGiveBack = false
        app.onFocus = { [unowned self] in self.app.look.windowNumber = 6 }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(app.pastedImages, [])
        XCTAssertEqual(feedbacks.last?.text,
                       L10n.format("notes.field.clipboard_lost", FieldPasteError.changedPlace.errorDescription ?? ""))

        // Newer user clipboard always wins.
        func userCopies() {
            app.board.clearContents()
            app.board.setString("nowsze", forType: .string)
        }
        reset()
        app.onLook = { if $0 == 2 { userCopies() } }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
        reset()
        app.onWrite = { userCopies() }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
        reset()
        app.onPaste = { userCopies() }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.imageUnconfirmed.errorDescription)
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")

        // Failed write restores only over our own clearing.
        reset()
        app.canWrite = false
        await run("Wklej screen 1", target: finished(place))
        assertRefused(.clipboard, "nobody else wrote")
        XCTAssertEqual(app.returns, 1)
        reset()
        app.canWrite = false
        app.onWrite = { [unowned self] in self.app.board.clearContents() }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.clipboard.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        XCTAssertEqual(app.returns, 0)
        XCTAssertNil(app.board.string(forType: .string))
    }

    func testImageStopBeforeAndAfterPaste() async throws {
        let png = try await saveScreen(at: 400)
        // Stop while reading the target.
        let started = expectation(description: "the reading started")
        XCTAssertTrue(router.handle("Wklej screen 1", agentBusy: false, target: CommandTargetReading {
            started.fulfill()
            try? await Task.sleep(for: .seconds(60))
            return nil
        }))
        await fulfillment(of: [started], timeout: 10)
        router.cancel()
        await router.currentTask?.value
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])
        XCTAssertEqual(app.looks, 0)
        // Stop during look 1 and look 2.
        for look in [1, 2] {
            reset()
            app.onLook = { [unowned self] in if $0 == look { self.router.cancel() } }
            await run("Wklej screen 1", target: finished(place))
            XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped], "look \(look)")
            XCTAssertEqual(app.pastedImages, [], "look \(look)")
            XCTAssertEqual(app.board.string(forType: .string), Self.users, "look \(look)")
        }
        // Stop right after ⌘V still waits `imageRestoreDelay` and restores the clipboard.
        reset()
        app.imageRestoreDelay = .milliseconds(80)
        app.onPaste = { [unowned self] in self.router.cancel() }
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(feedbacks.map(\.text), [LocalCommandRouter.Messages.stopped])
        XCTAssertEqual(app.board.string(forType: .string), Self.users)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(app.lastGiveBackAt) - XCTUnwrap(app.lastPasteAt), .milliseconds(70))
    }

    func testImageConfirmationCardShowsImageAndSkipsCaption() async throws {
        let plainPNG = try await saveScreen(caption: "", at: 400)
        settings.confirmEveryChange = true
        await run("Wklej screen 1", target: finished(place))
        assertImagePasted(plainPNG, captionSkipped: false, "plain approved")
        XCTAssertEqual(prompts, [L10n.format("local_change.shelf.here",
                                             L10n.format("local_change.shelf.position_image", "1", "1"),
                                             L10n.tr("local_change.image"))])

        let captionedPNG = try await saveScreen(caption: "Nie wysyłaj opisu", at: 410)
        reset()
        prompts = []
        await run("Wklej screen 1 z opisem", target: finished(place))
        assertImagePasted(captionedPNG, captionSkipped: true, "captioned approved")
        XCTAssertEqual(prompts, [L10n.format("local_change.shelf.here",
                                             L10n.format("local_change.shelf.position_image", "1", "1"),
                                             L10n.tr("local_change.image_caption_skipped"))])
        XCTAssertFalse(prompts.first?.contains("Nie wysyłaj opisu") == true)

        for approved in [true, false] {
            reset()
            prompts = []
            onPrompt = { [unowned self] in
                if approved { self.app.look.windowNumber = 6 }
                return approved
            }
            await run("Wklej screen 1", target: finished(place))
            XCTAssertEqual(prompts.count, 1)
            XCTAssertEqual(app.pastedImages, [])
            XCTAssertEqual(feedbacks.last?.text, approved ? FieldPasteError.changedPlace.errorDescription
                                                         : L10n.tr("local_change.cancelled"))
            XCTAssertEqual(app.board.string(forType: .string), Self.users)
        }
        reset()
        prompts = []
        app.look.field.role = "AXButton"
        await run("Wklej screen 1", target: finished(place))
        assertRefused(.notTextField)
        XCTAssertEqual(prompts, [])
    }

    private func pngCRC32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = (crc & 1) == 0 ? UInt32(0) : UInt32(0xEDB8_8320)
                crc = (crc >> 1) ^ mask
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private func pngChunk(type: String, data: [UInt8]) -> Data {
        var chunk = Data()
        var length = UInt32(data.count).bigEndian
        chunk.append(Data(bytes: &length, count: 4))
        let typeBytes = Array(type.utf8)
        chunk.append(contentsOf: typeBytes)
        chunk.append(contentsOf: data)
        var crc = pngCRC32(typeBytes + data).bigEndian
        chunk.append(Data(bytes: &crc, count: 4))
        return chunk
    }

    private func makePNGHeader(width: UInt32, height: UInt32) -> Data {
        var w = width.bigEndian
        var h = height.bigEndian
        var ihdr = [UInt8]()
        withUnsafeBytes(of: &w) { ihdr.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { ihdr.append(contentsOf: $0) }
        ihdr.append(contentsOf: [8, 6, 0, 0, 0]) // 8-bit RGBA, non-interlaced
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(pngChunk(type: "IHDR", data: ihdr))
        data.append(pngChunk(type: "IEND", data: []))
        return data
    }

    func testImageQuitRestoresPendingClipboardImmediatelyAndKeepsNewerContent() async throws {
        let png = try await saveScreen(at: 400)

        // Normal quit during `imageRestoreDelay` returns the user's clipboard immediately and only once.
        app.imageRestoreDelay = .milliseconds(500)
        var quitCheck: Task<Void, Never>?
        var restoredDuringQuit = false
        app.onPaste = { [unowned self] in
            quitCheck = Task { @MainActor in
                // Given back by this very call, not by the delayed task before or after it.
                let returnsBefore = self.app.returns
                FieldPaste.restorePendingClipboards()
                restoredDuringQuit = self.app.board.string(forType: .string) == Self.users
                    && returnsBefore == 0 && self.app.returns == 1
                // Anything the user copies after the quit restore stays untouched when the delayed task wakes up.
                self.app.board.clearContents()
                self.app.board.setString("po-zamknieciu", forType: .string)
            }
        }
        await run("Wklej screen 1", target: finished(place))
        await quitCheck?.value
        XCTAssertTrue(restoredDuringQuit)
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(app.returns, 1)
        XCTAssertEqual(app.board.string(forType: .string), "po-zamknieciu")
        XCTAssertEqual(feedbacks.last?.text, FieldPasteError.imageUnconfirmed.errorDescription)

        // Newer user clipboard already present at quit time wins and is never overwritten.
        reset()
        app.imageRestoreDelay = .milliseconds(300)
        var newerCheck: Task<Void, Never>?
        app.onPaste = { [unowned self] in
            newerCheck = Task { @MainActor in
                self.app.board.clearContents()
                self.app.board.setString("nowsze", forType: .string)
                FieldPaste.restorePendingClipboards()
            }
        }
        await run("Wklej screen 1", target: finished(place))
        await newerCheck?.value
        XCTAssertEqual(app.pastedImages, [png])
        XCTAssertEqual(app.returns, 0)
        XCTAssertEqual(app.board.string(forType: .string), "nowsze")
    }

    func testImageSizeAndDimensionLimitsRefuseOversizedOrCorruptImages() async throws {
        let valid = try makeSyntheticImage()
        let size = try XCTUnwrap(FieldPaste.imageSize(from: valid.jpeg))
        XCTAssertEqual(size.width, 4)
        XCTAssertEqual(size.height, 4)
        XCTAssertNotNil(FieldPaste.pngData(from: valid.jpeg))
        XCTAssertNil(FieldPaste.pngData(from: valid.jpeg, maxOutputBytes: 1))

        // Corrupt bytes are refused before decoding.
        let corrupt = Data([1, 2, 3])
        XCTAssertNil(FieldPaste.imageSize(from: corrupt))
        XCTAssertNil(FieldPaste.pngData(from: corrupt))

        // File 1 byte over the limit is refused before reading it into memory.
        let oversized = Data(repeating: 0, count: FieldPaste.maxImageBytes + 1)
        XCTAssertNil(FieldPaste.imageSize(from: oversized))
        XCTAssertNil(FieldPaste.pngData(from: oversized))
        let oversizedNote = ClipNote(created: Date(timeIntervalSince1970: 500), kind: .screen, source: "",
                                     caption: "", hasImage: true)
        try await archive.save(oversizedNote, image: valid.jpeg)
        try oversized.write(to: archive.directory(for: oversizedNote.id).appendingPathComponent("image.jpg"))
        do {
            _ = try await archive.image(for: oversizedNote.id, maxBytes: FieldPaste.maxImageBytes)
            XCTFail("expected NoteError.missingImage")
        } catch let error as NoteError {
            XCTAssertEqual(error, .missingImage)
        }
        reset()
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, NoteError.missingImage.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("oversized file", file: #filePath, line: #line)

        // Dimension 8193 (real PNG, small memory footprint) is refused by ImageIO before decoding.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: FieldPaste.maxImageDimension + 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.setColor(NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1), atX: 0, y: 0)
        let widePNG = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertNil(FieldPaste.imageSize(from: widePNG))
        XCTAssertNil(FieldPaste.pngData(from: widePNG))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 510), kind: .screen, source: "",
                                        caption: "", hasImage: true), image: widePNG)
        reset()
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, NoteError.missingImage.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("8193 width", file: #filePath, line: #line)

        // Pixel count just over 16,000,000 (4001 x 4000 = 16,004,000) is refused by ImageIO header check.
        let tooManyPixels = makePNGHeader(width: 4001, height: 4000)
        XCTAssertNil(FieldPaste.imageSize(from: tooManyPixels))
        XCTAssertNil(FieldPaste.pngData(from: tooManyPixels))
        try await archive.save(ClipNote(created: Date(timeIntervalSince1970: 520), kind: .screen, source: "",
                                        caption: "", hasImage: true), image: tooManyPixels)
        reset()
        await run("Wklej screen 1", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, NoteError.missingImage.errorDescription)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("pixel limit", file: #filePath, line: #line)
    }

    func testImageUnconfirmedMessageNeverClaimsPasted() {
        for (language, expectedPrefix, expectedTail) in [
            (InterfaceLanguage.polish, "Wysłano wklejenie, nie mogę go potwierdzić", "Nie wysłano wiadomości."),
            (.english, "Paste sent, I can’t confirm it", "No message was sent."),
        ] {
            L10n.setSelection(language)
            for error in [FieldPasteError.imageUnconfirmed, .imageUnconfirmedCaptionSkipped] {
                let text = error.errorDescription ?? ""
                XCTAssertTrue(text.contains(expectedPrefix), "\(language) \(error): \(text)")
                XCTAssertTrue(text.contains(expectedTail), "\(language) \(error): \(text)")
                XCTAssertFalse(text.contains("—"), "\(language) \(error): \(text)")
                XCTAssertFalse(text.contains("notes.field") || text.contains("%@"), "\(language) \(error): \(text)")
            }
            let plain = FieldPasteError.imageUnconfirmed.errorDescription ?? ""
            let skipped = FieldPasteError.imageUnconfirmedCaptionSkipped.errorDescription ?? ""
            if language == .polish {
                XCTAssertFalse(plain.localizedCaseInsensitiveContains("wklejono"), plain)
                XCTAssertFalse(skipped.localizedCaseInsensitiveContains("wklejono"), skipped)
                XCTAssertTrue(skipped.contains("Opis pominięto - wklejam sam obraz."), skipped)
                XCTAssertFalse(plain.contains("Niczego nie wysłano"), plain)
                XCTAssertFalse(skipped.contains("Niczego nie wysłano"), skipped)
            } else {
                XCTAssertFalse(plain.localizedCaseInsensitiveContains("pasted"), plain)
                XCTAssertFalse(skipped.localizedCaseInsensitiveContains("pasted"), skipped)
                XCTAssertTrue(skipped.contains("Caption skipped - the paste carries the image alone."), skipped)
                XCTAssertFalse(plain.contains("Nothing was sent"), plain)
                XCTAssertFalse(skipped.contains("Nothing was sent"), skipped)
            }
            let terminal = FieldPasteError.imageInTerminal.errorDescription ?? ""
            XCTAssertFalse(terminal.isEmpty || terminal.contains("notes.field") || terminal.contains("%@"))
            let card = L10n.tr("local_change.image_caption_skipped")
            XCTAssertFalse(card.isEmpty || card.contains("local_change.") || card.contains("%@"))
        }
    }

    func testImageDoesNotAffectT3CodeBehavior() async throws {
        let png = try await saveScreen(caption: "", at: 400)
        // Named T3 with another app in front refuses without touching the other app.
        await run("Wklej screen 1 do T3 Code", target: finished(place))
        XCTAssertEqual(feedbacks.last?.text, L10n.tr("t3.shelf.unavailable"))
        XCTAssertEqual(app.looks, 0)
        XCTAssertEqual(app.pastedImages, [])
        assertClipboardAndT3Untouched("named T3", file: #filePath, line: #line)

        // Full form activates T3.
        reset()
        await run("Wklej screen 1 z półki do T3", target: finished(place))
        XCTAssertEqual(t3.openCalls, 1)
        XCTAssertEqual(t3.imageWrites.map(\.png), [png])
        XCTAssertEqual(app.pastedImages, [])

        // T3 in front without a named destination uses the protected T3 path.
        reset()
        t3.activeT3Available = true
        await run("Wklej screen 1", target: t3Place())
        XCTAssertEqual(t3.openCalls, 0)
        XCTAssertEqual(t3.imageWrites.map(\.png), [png])
        XCTAssertEqual(app.looks, 0)
        XCTAssertEqual(app.pastedImages, [])
    }

    // MARK: Texts

    func testEveryRefusalIsTranslated() {
        let errors: [FieldPasteError] = [.unknownPlace, .unknownT3("x"), .changedPlace, .unreadable, .notTextField, .protectedField, .selection,
                                         .multilineInTerminal, .controlCharacters, .clipboard, .unconfirmed,
                                         .clipboardLost("x")]
        var seen: Set<String> = []
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            for error in errors {
                let text = error.errorDescription ?? ""
                XCTAssertFalse(text.isEmpty || text.contains("notes.field") || text.contains("%@"), "\(error)")
                XCTAssertTrue(seen.insert(text).inserted, "\(error)")
            }
        }
    }
}
