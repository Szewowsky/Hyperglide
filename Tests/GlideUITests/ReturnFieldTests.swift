import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Preview 11, ticket 03: Return and line breaks in T3 Code, Claude and VS Code, from the command to its result, with "ask before every
/// change" off. The windows, the clock and the input are made up: no event is posted, no app is started, nothing is read from the screen.
@MainActor
final class ReturnFieldTests: XCTestCase {
    private final class FakeResolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        var axElement: AXUIElement?
        var info = UIElementInfo(id: 1, role: "AXTextArea", label: "Message", frame: CGRect(x: 100, y: 600, width: 600, height: 60))
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: "App", bundleID: "app", pid: 4242, canvas: currentCanvas, elements: [info])
        }
        func resolve(elementID: Int) -> ResolvedElement? { ResolvedElement(info: info, axElement: axElement, pid: 4242) }
    }

    private final class FakeOverlay: OverlayPresenting {
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() {}
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class FakeDelegate: ActionExecutorDelegate {
        var prompts: [String] = []
        var answers: [ConsentAnswer] = []
        var failures: [String] = []
        var onPrompt: (Int) -> Bool = { _ in true }
        func executorWillPerform(_ action: Action, description: String) {}
        func executorDidFail(_ action: Action, error: String) { failures.append(error.components(separatedBy: "\n")[0]) }
        func executorDidSay(_ text: String) {}
        func executorNeedsConfirmation(_ message: String) async -> Bool {
            prompts.append(message)
            return onPrompt(prompts.count)
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
            answers.append(answer)
            return await executorNeedsConfirmation(message)
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer)
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer)
        }
    }

    private enum Kind { case chat, terminal, editor, search, unnamed }

    /// One made-up window, read by the app's own `ReturnField.classify` and `SectionRead`.
    private final class Window {
        var bundleID: String
        var pid: Int32 = 4242
        var kind: Kind
        /// The process of the element handle, too: a paste goes only into a field of the app in front.
        var fieldID: pid_t = 4242
        var name = "Plan wydania"
        var nameIdentity = "thread-1"
        /// What stands in the field, or on the line of the terminal.
        var text: String
        var textIsCut = false
        var attachments = ["raport.pdf", "zrzut.png"]
        var attachmentsAreKnown = true
        var layerIn: String?
        var modal = false
        var frame: CGRect? = CGRect(x: 100, y: 600, width: 600, height: 60)
        var isCovered = false
        var warning: String?
        var extraInSection = 0
        var variants: Set<SectionRead.Variant>
        /// Nil for a copied image, or a secret nobody may read.
        var clipboard: String? = "synthetic"
        var clipboardTypes: [String] = []
        /// Has the keyboard instead of the field, for every read.
        var focusedControl: UIElementInfo?
        var controlID: pid_t = 7000
        var afterSnapshot: (Int) -> Void = { _ in }
        var defaultButton: UIElementInfo?
        /// Which button that is: two may have the same name.
        var defaultButtonID = 1
        var tellsHandles = true
        /// How many elements one look at the field, and one at what the key would press, really asks, and the time of the second.
        var fieldVisits = 1
        var targetVisits = 1
        var targetCost: UInt64 = 0
        /// The elements really asked in each attempt, counted here and not by the budget.
        var asked: [Int] = []
        /// An attempt goes from its budget to the question, or to the key. What is asked between two of them is no part of either.
        var isInAttempt = false
        var askedOutside = 0
        var budgets: [SectionRead.Budget] = []
        /// Runs before the window and the focus in it are read, also after the last read of the whole window.
        var onKeyFocus: () -> Void = {}
        var role = "AXTextArea"
        /// Runs before each read of the focus or of what a key would press, with the number of that read: the read sees the change.
        var onFocusRead: (Int) -> Void = { _ in }
        var focusReads = 0
        /// The reads of what a key would press that get no answer.
        var silentTargets: Set<Int> = []
        var targetReads = 0
        /// The button that had the keyboard when a key or text went out.
        var activated: [String] = []
        /// The window names who gets the message and what it says, which the question about Send needs.
        var showsForm = false
        var clipboardCount = 1
        /// What a click lands on, and whether the app calls it its Paste.
        var item: UIElementInfo?
        var itemPastes: Bool? = false
        var clicks = 0
        var menuOwners: [pid_t] = []
        /// False when the names of the web element can't be read.
        var tellsTerminal = true
        /// The clock of the bounded read, and what each look at the kind of the field takes of it.
        var nanoseconds: UInt64 = 5_000_000_000
        var classifyCost: UInt64 = 0
        var looks = 0
        /// Runs while the pointer travels.
        var onMove: () -> Void = {}
        /// Runs after the kind of the field was read, with the number of that look.
        var onLook: (Int) -> Void = { _ in }
        var usesOwnBudget = false
        var clock: TimeInterval = 1_000
        var typed: [String] = []
        var keys: [KeyCombo] = []
        var sectionReads = 0
        /// Runs while a section is being read, with the number of that read.
        var onRead: (Int) -> Void = { _ in }
        /// Runs after the field was judged.
        var onJudged: () -> Void = {}
        var afterPress: () -> Void = {}
        var windowReads = 0

        init(_ bundleID: String, _ kind: Kind, text: String = "Pierwsza linia\nDruga linia") {
            self.bundleID = bundleID
            self.kind = kind
            self.text = text
            variants = Set(ReturnField.apps.flatMap { [.init(bundleID: $0, surface: .chat), .init(bundleID: $0, surface: .terminal)] })
        }

        func readFocus() {
            focusReads += 1
            onFocusRead(focusReads)
        }

        func noteActivated() { if let focusedControl, !focusedControl.isTextInput { activated.append(focusedControl.label) } }

        var field: ActuationAX.FocusedField {
            if let focusedControl {
                return .init(element: AXUIElementCreateApplication(controlID), role: focusedControl.role, security: .notSecure,
                             labels: [focusedControl.label])
            }
            let label = switch kind {
            case .chat: "Message composer"
            case .terminal: "Terminal 1, zsh"
            case .editor: "main.swift, Editor Group 1"
            case .search: "Search files"
            case .unnamed: "Tytuł zadania"
            }
            return .init(element: AXUIElementCreateApplication(fieldID), role: role, security: .notSecure, labels: [label])
        }

        /// How many times a message was sent, a line run or a line broken.
        var returns: Int { keys.filter { $0.key == "return" }.count + typed.filter { $0.contains("\n") }.count }

        func type(_ new: String) {
            typed.append(new)
            if !new.contains("\n") { text += new }
        }

        func budget() -> SectionRead.Budget { .init(now: { [unowned self] in self.nanoseconds }) }

        func newAttempt() -> SectionRead.Budget {
            isInAttempt = true
            asked.append(0)
            budgets.append(budget())
            return budgets[budgets.count - 1]
        }

        /// False when the budget ends first.
        private func ask(_ count: Int, _ budget: SectionRead.Budget?) -> Bool {
            for _ in 0..<count {
                if let budget, (try? budget.countVisit()) == nil { return false }
                if isInAttempt { asked[asked.count - 1] += 1 } else { askedOutside += 1 }
            }
            return true
        }

        func returnKind(of field: ActuationAX.FocusedField, in bundleID: String?) -> ReturnField? {
            guard let bundleID, ReturnField.apps.contains(bundleID) else { return nil }
            looks += 1
            nanoseconds += classifyCost
            defer { onLook(looks) }
            return ReturnField.classify(.init(role: field.role, description: field.labels.joined(separator: " ")), security: field.security,
                                        bundleID: bundleID)
        }

        func look(in bundleID: String, within budget: SectionRead.Budget) -> (field: ActuationAX.FocusedField, kind: ReturnField?)? {
            readFocus()
            let field = field
            return ask(fieldVisits, budget) ? (field, returnKind(of: field, in: bundleID)) : nil
        }

        func target(of key: String, within budget: SectionRead.Budget? = nil) -> LiveKeyCheck.Target? {
            onJudged()
            readFocus()
            targetReads += 1
            guard !silentTargets.contains(targetReads), ask(targetVisits, budget) else { return nil }
            nanoseconds += targetCost
            let focused = focusedControl ?? UIElementInfo(id: 0, role: role, label: "", frame: .zero, focused: true)
            // Like the app's own read: a default button counts only for a key that may press it.
            let button = LiveKeyCheck.defaultButtonCounts(key: key, focused: focused) ? defaultButton : nil
            return .init(focused: focused, defaultButton: button, focusedHandle: tellsHandles ? field.element.map { .init($0) } : nil,
                         defaultButtonHandle: tellsHandles && button != nil ? .init(defaultButtonID) : nil)
        }

        func read(_ surface: SectionRead.Surface, within budget: SectionRead.Budget) -> Result<SectionRead.Contents, SectionRead.Stop> {
            sectionReads += 1
            defer { onRead(sectionReads) }
            var elements: [String: SectionRead.Element<String>] = [:]
            func add(_ id: String, _ role: String, in parent: String?, _ change: (inout SectionRead.Element<String>) -> Void = { _ in }) {
                var element = SectionRead.Element<String>(identity: "\(pid)-\(id)", role: role, parent: parent)
                change(&element)
                elements[id] = element
                if let parent { elements[parent]?.children.append(id) }
            }
            add("window", "AXWindow", in: nil) {
                $0.isModal = false
                $0.label = "Okno"
                $0.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
            }
            add("page", "AXWebArea", in: "window")
            add("history", "AXList", in: "page") {
                $0.isHistory = true
                $0.historyHasLayers = false
            }
            for index in 0..<500 { add("old-\(index)", "AXGroup", in: "history") }
            add("section", "AXGroup", in: "page") { $0.isSection = true }
            let value: SectionRead.Value = textIsCut ? .cut : .text(text)
            add("name", "AXHeading", in: surface == .chat ? "page" : "section") {
                $0.part = (surface == .chat ? .conversation : .session, .text(self.name, identity: self.nameIdentity))
            }
            add("field", "AXTextArea", in: "section") {
                $0.identity = "field-\(self.fieldID)"
                $0.frame = self.frame
                if surface == .chat { $0.part = (.message, value) }
            }
            if surface == .chat {
                let files = attachments.enumerated().map { SectionRead.Attachment(name: $0.element, identity: "id-\($0.offset)") }
                add("files", "AXList", in: "section") { $0.part = self.attachmentsAreKnown ? (.attachments, .list(files)) : nil }
            } else {
                add("line", "AXStaticText", in: "section") { $0.part = (.line, value) }
            }
            if let warning { add("warning", "AXStaticText", in: "section") { $0.label = warning } }
            for index in 0..<extraInSection { add("extra-\(index)", "AXButton", in: "section") }
            if let layerIn { add("layer", "AXGroup", in: layerIn) { $0.subrole = "AXApplicationDialog" } }
            if modal { add("other", "AXWindow", in: nil) { $0.isModal = true } }
            return SectionRead.run(surface: surface, field: "field", screens: [CGRect(x: 0, y: 0, width: 1280, height: 800)],
                                   within: usesOwnBudget ? self.budget() : budget,
                                   read: {
                                       _ = self.ask(1, nil)
                                       return elements[$0]
                                   }, otherTops: { self.modal ? ["other"] : [] },
                                   topmost: { _ in self.isCovered ? "page" : "field" })
        }

        /// The window as Preview 10 reads it.
        func snapshot(_ request: ConsentCaptureRequest) -> ConsentReadResult {
            windowReads += 1
            defer { afterSnapshot(windowReads) }
            return .verified(ConsentSnapshot(
                operation: request.operation, operationDetail: request.operationDetail, rawOperationPayload: request.rawOperationPayload,
                target: .init(appName: "App", bundleID: bundleID, pid: pid, windowTitle: "Okno", windowIdentity: "w",
                              elementRole: "AXTextArea", elementIdentityKey: "field-\(fieldID)"),
                fields: request.typedText.map {
                    [.make(kind: .content, label: "", rawValue: $0, isSensitive: request.typedTextIsSensitive, isReadable: true, salt: request.salt)]
                } ?? (showsForm ? [.make(kind: .recipient, label: "Do", rawValue: "Anna", isSensitive: false, isReadable: true, salt: request.salt),
                                   .make(kind: .content, label: "Treść", rawValue: text, isSensitive: false, isReadable: true, salt: request.salt)] : []),
                salt: request.salt, isRisky: request.isRisky, leavesWindowUnread: request.leavesWindowUnread, notes: request.notes
            ))
        }
    }

    private let enter = KeyCombo(key: "return")
    private let fnEnter = KeyCombo(modifiers: [.function], key: "return")
    private var longText: String { "echo " + String(repeating: "x", count: 220) + " środek " + String(repeating: "y", count: 220) }

    /// `onPrompt` gets the number of the question and answers it; the window may change meanwhile.
    @discardableResult
    private func run(_ actions: [Action], in window: Window, confirmEveryChange: Bool = false, byUser: Bool = false,
                     controller: InputController? = nil, onPrompt: @escaping (Int) -> Bool = { _ in true }) async throws -> FakeDelegate {
        let suite = "app.glide.tests.return-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        if language != .system { L10n.setSelection(language) }
        settings.confirmEveryChange = confirmEveryChange
        let resolver = FakeResolver(), delegate = FakeDelegate()
        resolver.axElement = window.field.element
        if let item = window.item {
            resolver.axElement = AXUIElementCreateApplication(6001)
            resolver.info.role = item.role
            resolver.info.label = item.label
        }
        delegate.onPrompt = {
            window.isInAttempt = false
            return onPrompt($0)
        }
        let executor = ActionExecutor(resolver: resolver, overlay: FakeOverlay(), settings: settings,
                                      input: controller ?? InputController(), prewarmLauncher: false)
        executor.delegate = delegate
        var environment = ActuationConsentEnvironment(
            frontmostApp: { (pid: window.pid, name: "App", bundleID: window.bundleID) },
            ownPID: { 1 },
            uptime: { window.clock },
            captureSnapshot: { window.snapshot($0) },
            hitElement: { _ in window.item.map { .init(element: AXUIElementCreateApplication(6001), pid: window.pid, info: $0, dialog: nil) } },
            focusedField: {
                window.readFocus()
                return window.field
            },
            keyTarget: { window.target(of: $0) },
            elementIdentity: { _ in .init(role: window.item?.role ?? "AXTextArea", title: window.item?.label ?? "Message", description: nil, enabled: true) },
            dialogText: { _ in nil },
            coverage: { _, _, _ in .clear },
            waitForSettle: { window.clock += Double($0.components.attoseconds) / 1e18 },
            describeField: { _ in window.field },
            currentFrame: { _ in .unavailable },
            textState: { _ in nil },
            focusElement: { _ in true },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true },
            isInsideWebArea: { _ in true },
            keyFocus: { _ in
                window.onKeyFocus()
                return .init(window: nil, element: window.field.element, page: nil, isRead: true)
            },
            clipboard: { ActuationClipboard(changeCount: window.clipboardCount, types: window.clipboardTypes) { window.clipboard } },
            menuItemPastes: { _ in window.itemPastes },
            pressMenuItem: { _ in .unsupported },
            windowOwners: { _ in [] },
            menuOwners: { window.menuOwners },
            bundleID: { $0 == window.pid ? window.bundleID : nil },
            clipboardChangeCount: { window.clipboardCount }
        )
        let names = environment.isTerminalField
        environment.isTerminalField = { field in window.tellsTerminal ? await names(field) : nil }
        environment.returnField = { window.returnKind(of: $0, in: $1) }
        environment.sectionField = { window.look(in: $0, within: $1) }
        environment.sectionKeyTarget = { window.target(of: $0, within: $1) }
        environment.sectionVariants = window.variants
        environment.readSection = { surface, _, _, budget in window.read(surface, within: budget) }
        environment.sectionBudget = { window.newAttempt() }
        executor.consentEnvironmentForTesting = environment
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { .zero }, moveMouse: { _, _ in window.onMove() }, click: { _, _, _, _ in
                if window.item == nil { XCTFail("no click") }
                window.clicks += 1
            }, drag: { _, _, _, _ in },
            scroll: { _, _, _ in }, type: controller == nil ? { window.noteActivated(); window.type($0) } : nil,
            press: { window.noteActivated(); window.keys += $0; window.afterPress() },
            willPaste: { $0.count > 400 }, unknownKeys: { _ in [] }
        )
        for action in actions { if byUser { executor.enqueueInstant(action) } else { executor.enqueue(action) } }
        await executor.drain()
        return delegate
    }

    private func assertStopped(_ window: Window, _ delegate: FakeDelegate, _ reason: ConsentStopReason, prompts: Int, _ name: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(window.returns, 0, "\(name): Return went out", file: file, line: line)
        XCTAssertEqual(delegate.prompts.count, prompts, name, file: file, line: line)
        XCTAssertEqual(delegate.failures, [ConsentGuard.stopMessage(for: reason)], name, file: file, line: line)
    }

    private let chats = ["com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.microsoft.VSCode"]
    private let vsCode = "com.microsoft.VSCode"

    override func setUp() async throws { L10n.setSelection(.polish) }
    override func tearDown() async throws { L10n.setSelection(.system) }

    func testAReturnInAChatShowsTheConversationTheWholeMessageAndItsAttachments() async throws {
        for app in chats {
            for (name, action) in [("key", Action.key([enter])), ("fn", .key([fnEnter])), ("line break", .type("\n")), ("text with a line break", .type(" i koniec\n"))] {
                for asksAlways in [false, true] {
                    let typesText = name.hasPrefix("text") && asksAlways // the text itself is asked about, too
                    let refused = Window(app, .chat)
                    let no = try await run([action], in: refused, confirmEveryChange: asksAlways, onPrompt: { $0 < (typesText ? 2 : 1) })
                    XCTAssertEqual(no.prompts.count, typesText ? 2 : 1, "\(app) \(name)")
                    XCTAssertEqual(refused.returns, 0, "\(app) \(name): a no sends nothing")
                    let question = try XCTUnwrap(no.prompts.last)
                    for part in ["Wysłać wiadomość?", "Plan wydania", refused.text, "raport.pdf", "zrzut.png",
                                 "Sprawdzono tylko wskazany fragment okna."] {
                        XCTAssertTrue(question.contains(part), "\(app) \(name): \(part) in \(question)")
                    }
                    XCTAssertEqual(no.answers.last?.button, .send)

                    let sent = Window(app, .chat)
                    let yes = try await run([action], in: sent, confirmEveryChange: asksAlways)
                    XCTAssertEqual(yes.failures, [], "\(app) \(name)")
                    XCTAssertEqual(sent.returns, 1, "\(app) \(name)")
                    XCTAssertGreaterThanOrEqual(sent.sectionReads, 2, "read again after the yes")
                }
            }
        }
    }

    func testAPasteWithALineBreakAndASetAskInAChat() async throws {
        let text = longText + "\nkoniec"
        for action in [Action.type(text), .set(.element(1), text)] {
            let window = Window(chats[0], .chat, text: "szkic")
            let delegate = try await run([action], in: window, onPrompt: { _ in false })
            XCTAssertEqual(delegate.prompts.count, 1)
            XCTAssertTrue(window.typed.isEmpty)
            for part in ["Plan wydania", text, "raport.pdf"] { XCTAssertTrue(delegate.prompts[0].contains(part), part) }
            if case .type = action { XCTAssertTrue(delegate.prompts[0].contains("szkic")) }

            let other = Window(chats[0], .chat, text: "szkic")
            assertStopped(other, try await run([action], in: other, onPrompt: { _ in other.nameIdentity = "thread-2"; return true }),
                          .changed, prompts: 1, "another conversation")
        }
    }

    func testAnIncompleteOrUncertainWindowStopsWithoutAQuestion() async throws {
        let cases: [(String, (Window) -> Void)] = [
            ("cut text", { $0.textIsCut = true }), ("nothing to show", { $0.text = "" }), ("no name", { $0.name = "" }),
            ("no identity", { $0.nameIdentity = "" }), ("a warning", { $0.warning = "Tej operacji nie można cofnąć" }),
            ("a dialog in the section", { $0.layerIn = "section" }), ("a dialog beside it", { $0.layerIn = "page" }),
            ("another modal window", { $0.modal = true }),
            ("a sheet of the window", { $0.layerIn = "window" }), ("covered", { $0.isCovered = true }),
            ("no frame", { $0.frame = nil }), ("a frame outside the window", { $0.frame = CGRect(x: 100, y: 900, width: 10, height: 10) }),
            ("over the limit", { $0.extraInSection = 120 }),
        ]
        let chatOnly: [(String, (Window) -> Void)] = [
            ("unknown attachments", { $0.attachmentsAreKnown = false }),
        ]
        for (app, kind) in chats.map({ ($0, Kind.chat) }) + [(vsCode, .terminal)] {
            for (name, change) in cases + (kind == .chat ? chatOnly : []) {
                for action in [Action.key([enter]), .type("\n")] {
                    let window = Window(app, kind)
                    change(window)
                    assertStopped(window, try await run([action], in: window), .unverifiable, prompts: 0, "\(app) \(name)")
                }
            }
        }
    }

    func testAYesHoldsOnlyForWhatWasShown() async throws {
        let cases: [(String, ConsentStopReason, (Window) -> Void)] = [
            ("another field", .changed, { $0.fieldID = 502 }), ("another kind of field", .changed, { $0.kind = .unnamed }),
            ("another app", .changed, { $0.pid = 77 }),
            ("another conversation of the same name", .changed, { $0.nameIdentity = "thread-2" }),
            ("another text", .changed, { $0.text += "!" }), ("a dialog", .unverifiable, { $0.layerIn = "page" }),
            ("another modal window", .unverifiable, { $0.modal = true }),
            ("something over the field", .unverifiable, { $0.isCovered = true }), ("a lost frame", .unverifiable, { $0.frame = nil }),
            ("a cut text", .unverifiable, { $0.textIsCut = true }),
        ]
        for (app, kind) in chats.map({ ($0, Kind.chat) }) + [(vsCode, .terminal)] {
            for (name, reason, change) in cases + (kind == .chat ? [("another attachment", .changed, { $0.attachments.append("c.png") })] : []) {
                for action in [Action.key([enter]), .type("\n")] {
                    let window = Window(app, kind)
                    let delegate = try await run([action, .key([enter])], in: window, onPrompt: { _ in
                        change(window)
                        return true
                    })
                    assertStopped(window, delegate, reason, prompts: 1, "\(app) \(name)")
                }
            }
        }
    }

    /// The time of a yes runs until the key, and what moves the focus during a read counts as well.
    func testAYesExpiresAndAFocusThatMovesDuringAReadStops() async throws {
        for (app, kind) in chats.map({ ($0, Kind.chat) }) + [(vsCode, .terminal)] {
            for action in [Action.key([enter]), .type("\n")] {
                let late = Window(app, kind)
                late.onRead = { if $0 == 2 { late.clock += 16 } }
                assertStopped(late, try await run([action], in: late), .expired, prompts: 1, app)
                for read in [1, 2] {
                    let moved = Window(app, kind)
                    moved.onRead = { if $0 == read { moved.fieldID = 502 } }
                    assertStopped(moved, try await run([action], in: moved), .changed, prompts: read - 1, "\(app) \(read)")
                }
            }
        }
    }

    func testTheTerminalOfVSCodeShowsItsSessionAndWholeLine() async throws {
        let existing = Window(vsCode, .terminal, text: "git push ")
        let denied = try await run([.set(.element(1), longText + "\n")], in: existing, onPrompt: { _ in false })
        let question = try XCTUnwrap(denied.prompts.first)
        XCTAssertTrue(question.contains("git push") && question.contains(longText))
        XCTAssertTrue(existing.typed.isEmpty)
        XCTAssertEqual(denied.answers.map(\.allowsReturn), [false])
        let secret = "export DB_PASSWORD=hidden-test-value"
        let line = Window(vsCode, .terminal, text: secret)
        assertStopped(line, try await run([.key([enter])], in: line), .unverifiable, prompts: 0, "sensitive line")
        let paste = Window(vsCode, .terminal, text: "echo ok")
        assertStopped(paste, try await run([.type(longText + secret + "\n")], in: paste), .unverifiable, prompts: 0, "sensitive paste")
        for action in [Action.key([enter]), .type("\n"), .type(" --force\n")] {
            let refused = Window(vsCode, .terminal, text: "git push")
            let no = try await run([action], in: refused, onPrompt: { _ in false })
            XCTAssertEqual(no.prompts.count, 1)
            XCTAssertEqual(refused.returns, 0)
            for part in ["Plan wydania", refused.text, "Sprawdzono tylko wskazany fragment okna."] {
                XCTAssertEqual(no.prompts.first?.contains(part), true, part)
            }
            XCTAssertEqual(no.answers.map(\.allowsReturn), [false])

            let approved = Window(vsCode, .terminal, text: "git push")
            let yes = try await run([action], in: approved)
            XCTAssertEqual(yes.failures, [])
            XCTAssertEqual(approved.returns, 1)
        }
    }

    func testCodeASearchFieldAndOtherAppsKeepTheirReturn() async throws {
        for (app, kind) in [(vsCode, Kind.editor), (vsCode, .search), (chats[0], .search), ("com.apple.Notes", .chat), ("com.apple.Notes", .unnamed),
                            ("com.microsoft.VSCodeInsiders", .unnamed)] {
            for action in [Action.key([enter]), .type("let a = 1\n"), .type("\n")] {
                let window = Window(app, kind)
                window.layerIn = "page"
                let delegate = try await run([action], in: window)
                XCTAssertEqual(delegate.prompts, [], "\(app) \(kind)")
                XCTAssertEqual(delegate.failures, [], "\(app) \(kind)")
                XCTAssertEqual(window.returns, 1, "\(app) \(kind)")
                XCTAssertEqual(window.sectionReads, 0)
            }
        }
        // The user's own spoken "enter" is not the assistant's.
        let own = Window(chats[0], .chat)
        let delegate = try await run([.key([enter])], in: own, byUser: true)
        XCTAssertEqual(delegate.prompts, [])
        XCTAssertEqual(own.returns, 1)
    }

    func testAReturnThatNeededNoQuestionDoesNotFollowTheFocusIntoAChat() async throws {
        for (app, kind) in [(vsCode, Kind.editor), (vsCode, .search), (chats[0], .search), (chats[1], .search)] {
            for action in [Action.key([enter]), .type("\n")] {
                let window = Window(app, kind)
                window.onJudged = { window.kind = .chat }
                assertStopped(window, try await run([action], in: window), .changed, prompts: 0, "\(app) \(kind)")
                let moved = Window(app, kind)
                moved.onJudged = { moved.fieldID = 777 }
                assertStopped(moved, try await run([action], in: moved), .changed, prompts: 0, "different field, same kind")
            }
        }
    }

    func testRepeatedFnReturnDoesNotFollowSearchIntoAnUnverifiedChat() async throws {
        for app in ReturnField.liveApps {
            let window = Window(app, .search)
            window.variants = []
            window.afterPress = { [weak window] in window?.kind = .chat }
            let repeated = KeyCombo(modifiers: [.function], key: "return", repeatCount: 2)
            let result = try await run([.key([repeated])], in: window)
            XCTAssertEqual(window.keys, [fnEnter])
            XCTAssertTrue(result.prompts.isEmpty)
            XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .unverifiable)])
        }
    }

    func testEmbeddedSetDoesNotAssumeSelectAllReplacedTheLine() async throws {
        for app in ReturnField.liveApps {
            let prefix = "echo prefix "
            for value in ["", "suffix", longText] {
                let window = Window(app, .terminal, text: "")
                window.variants = []
                let result = try await run([.type(prefix), .set(.element(1), value), .type("x"), .key([enter])], in: window)
                let question = try XCTUnwrap(result.prompts.last)
                XCTAssertTrue(result.failures.isEmpty)
                XCTAssertTrue(question.contains(value == "suffix" ? prefix + value + "x" : L10n.tr("risk.consent.note.terminal_unknown")))
            }
            let window = Window(app, .terminal, text: "")
            window.variants = []
            let result = try await run([.set(.element(1), longText + "\n")], in: window, confirmEveryChange: true,
                                       onPrompt: { $0 == 1 })
            XCTAssertEqual(result.prompts.count, 2)
            XCTAssertEqual(result.answers.last?.allowsReturn, false)
            XCTAssertEqual(result.prompts.last?.contains(L10n.tr("risk.consent.note.clipboard_lines")), true)
            XCTAssertTrue(window.typed.isEmpty)
        }
    }

    // MARK: - ⌘V, ⇧Return and Paste in a menu

    private let lines = "druga linia\ntrzecia linia"
    private var pasteKeys: [KeyCombo] { [.init(modifiers: [.command], key: "v"), .init(modifiers: [.command, .shift], key: "v")] }

    func testCopiedLinesAreJudgedByTheFieldLikeTypedOnes() async throws {
        for app in chats {
            for key in pasteKeys {
                func window(_ kind: Kind, _ clipboard: String?, isConfirmed: Bool = true) -> Window {
                    let window = Window(app, kind, text: kind == .terminal ? "" : "szkic")
                    window.clipboard = clipboard
                    if !isConfirmed { window.variants = [] }
                    return window
                }
                let refused = window(.chat, lines)
                let no = try await run([.key([key])], in: refused, onPrompt: { _ in false })
                XCTAssertEqual(no.prompts.count, 1, app)
                let question = try XCTUnwrap(no.prompts.first)
                for part in ["Wysłać wiadomość?", "Plan wydania", "szkic", lines, "raport.pdf", "zrzut.png", "Sprawdzono tylko wskazany fragment okna."] {
                    XCTAssertTrue(question.contains(part), "\(part) in \(question)")
                }
                XCTAssertTrue(refused.keys.isEmpty)

                let typed = window(.chat, nil)
                let same = try await run([.type(longText + "\n" + lines)], in: typed, onPrompt: { _ in false })
                XCTAssertEqual(no.answers, same.answers, "the same card as for typed text")

                let sent = window(.chat, lines)
                let yes = try await run([.key([key])], in: sent)
                XCTAssertEqual(yes.failures, [])
                XCTAssertEqual(sent.keys, [key])
                XCTAssertEqual(sent.sectionReads, 2, "read again after the yes")

                let changes: [(String, ConsentStopReason, (Window) -> Void)] = [
                    ("another conversation", .changed, { $0.nameIdentity = "thread-2" }), ("another draft", .changed, { $0.text += "!" }),
                    ("another kind of field", .changed, { $0.kind = .unnamed }), ("another field", .changed, { $0.fieldID = 502 }),
                    ("another clipboard", .changed, { $0.clipboard = "x\ny z"; $0.clipboardCount = 2 }),
                    ("a dialog", .unverifiable, { $0.layerIn = "page" }), ("a warning", .unverifiable, { $0.warning = "Stracisz zmiany" }),
                ]
                for (name, reason, change) in changes {
                    let changed = window(.chat, lines)
                    let result = try await run([.key([key])], in: changed, onPrompt: { _ in change(changed); return true })
                    XCTAssertTrue(changed.keys.isEmpty, name)
                    assertStopped(changed, result, reason, prompts: 1, name)
                }

                for (name, kind, clipboard, isConfirmed) in [
                    ("lines into an unknown field", .unnamed, lines, true), ("an unreadable clipboard there", .unnamed, nil, true),
                    ("an unreadable clipboard in a chat", .chat, nil, true), ("a copied password with a line break", .chat, "tajne-haslo-1\n", true),
                    ("a chat nobody can read", .chat, lines, false),
                ] as [(String, Kind, String?, Bool)] {
                    let stopped = window(kind, clipboard, isConfirmed: isConfirmed)
                    let result = try await run([.key([key])], in: stopped)
                    XCTAssertTrue(stopped.keys.isEmpty, name)
                    assertStopped(stopped, result, .unverifiable, prompts: 0, "\(app) \(name)")
                }

                for clipboard in [lines, nil, "ls"] {
                    let terminal = window(.terminal, clipboard, isConfirmed: false)
                    let result = try await run([.key([key])], in: terminal, onPrompt: { _ in false })
                    XCTAssertEqual(result.prompts.count, 1, app)
                    XCTAssertEqual(result.answers.map(\.allowsReturn), [false])
                    XCTAssertTrue(terminal.keys.isEmpty)
                }

                for (kind, clipboard) in [(.unnamed, "jedna linia"), (.chat, "jedna linia"), (.search, lines), (.search, nil)] as [(Kind, String?)] {
                    let free = window(kind, clipboard, isConfirmed: false)
                    let result = try await run([.key([key])], in: free)
                    XCTAssertEqual(result.failures + result.prompts, [], "\(app) \(kind)")
                    XCTAssertEqual(free.keys, [key])
                }
            }
        }
        let code = Window(vsCode, .editor)
        code.clipboard = lines
        let result = try await run([.key([pasteKeys[0]])], in: code)
        XCTAssertEqual(result.failures + result.prompts, [])
        XCTAssertEqual(code.keys.count, 1)
        // ⌃Y inserts what the field itself has cut, and nobody knows what that is.
        let yank = Window(chats[0], .unnamed)
        assertStopped(yank, try await run([.key([KeyCombo(modifiers: [.control], key: "y")])], in: yank), .unverifiable, prompts: 0, "yank")
        XCTAssertTrue(yank.keys.isEmpty)
        // The user's own spoken "paste" is not the assistant's.
        let own = Window(chats[0], .unnamed)
        own.clipboard = lines
        let spoken = try await run([.key([pasteKeys[0]])], in: own, byUser: true)
        XCTAssertEqual(spoken.failures + spoken.prompts, [])
        XCTAssertEqual(own.keys.count, 1)
    }

    func testAClipboardJudgedSafeCannotChangeDuringAnOrdinaryApproval() async throws {
        for kind in [Kind.unnamed, .chat] {
            let window = Window(chats[0], kind)
            window.clipboard = "one line"
            let result = try await run([.key([pasteKeys[0]])], in: window, confirmEveryChange: true) { _ in
                window.clipboard = "two\nlines"
                window.clipboardCount += 1
                return true
            }
            assertStopped(window, result, .changed, prompts: 1, "clipboard changed")
            XCTAssertTrue(window.keys.isEmpty)
        }
    }

    func testAFileOrImageIsNotItsPlainTextFallback() async throws {
        for type in ["public.file-url", "public.png", "public.jpeg", "public.tiff"] {
            let window = Window(chats[0], .chat)
            window.clipboard = "photo.png"
            window.clipboardTypes = [type, "public.utf8-plain-text"]
            let result = try await run([.key([pasteKeys[0]])], in: window)
            assertStopped(window, result, .unverifiable, prompts: 0, type)
            XCTAssertTrue(window.keys.isEmpty)
        }
    }

    func testControlLineBreaksNeedAKnownField() async throws {
        for key in ["j", "m", "o"] {
            let combo = KeyCombo(modifiers: [.control], key: key)
            let window = Window(chats[0], .unnamed)
            let result = try await run([.key([combo])], in: window)
            assertStopped(window, result, .unverifiable, prompts: 0, key)
            XCTAssertTrue(window.keys.isEmpty)
            let chat = Window(chats[0], .chat)
            let refused = try await run([.key([combo])], in: chat, onPrompt: { _ in false })
            XCTAssertEqual(refused.prompts.count, 1)
            XCTAssertTrue(chat.keys.isEmpty)
        }
    }

    func testFocusedPagePasteControlCannotBeActivatedWithAKey() async throws {
        let dialog = Window(chats[0], .search)
        dialog.focusedControl = UIElementInfo(id: 1, role: "AXTextField", label: "Search", frame: .zero, focused: true)
        dialog.defaultButton = UIElementInfo(id: 2, role: "AXButton", label: "Paste", frame: .zero)
        let result = try await run([.key([enter])], in: dialog)
        XCTAssertTrue(dialog.keys.isEmpty)
        XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .unverifiable)])
        for key in [enter, KeyCombo(key: "space")] {
            for role in ["AXMenuItem", "AXButton"] {
                let window = Window(chats[0], .search)
                window.focusedControl = UIElementInfo(id: 1, role: role, label: "Wklej", frame: .zero, focused: true)
                let result = try await run([.key([key])], in: window)
                XCTAssertTrue(window.keys.isEmpty)
                XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .unverifiable)])
            }
        }
    }

    func testTextWithAnImageOrFileIsJudgedAndTheOtherContentStillCounts() async throws {
        let types = ["public.png", "public.file-url"]
        for app in ReturnField.liveApps {
            for type in types {
                func window(_ kind: Kind, _ text: String) -> Window {
                    let window = Window(app, kind, text: "")
                    window.clipboard = text
                    window.clipboardTypes = [type, "public.utf8-plain-text"]
                    return window
                }
                for kind in [Kind.chat, .unnamed] {
                    for text in ["photo.png", "jedna linia", lines] {
                        let stopped = window(kind, text)
                        assertStopped(stopped, try await run([.key([pasteKeys[0]])], in: stopped), .unverifiable, prompts: 0, "\(app) \(kind)")
                        XCTAssertTrue(stopped.keys.isEmpty)
                    }
                    let menu = window(kind, "jedna linia")
                    menu.item = UIElementInfo(id: 0, role: "AXMenuItem", label: "Wklej", frame: .zero)
                    let result = try await run([.click(.point(CGPoint(x: 300, y: 300)), button: .left, count: 1, modifiers: [])], in: menu)
                    XCTAssertEqual(menu.clicks, 0, "\(app) \(kind)")
                    XCTAssertEqual(result.failures.count, 1)
                }
                let terminal = window(.terminal, "echo jeden\necho dwa")
                terminal.variants = []
                let asked = try await run([.key([pasteKeys[0]])], in: terminal, onPrompt: { _ in false })
                XCTAssertEqual(asked.prompts.count, 1)
                XCTAssertTrue(terminal.keys.isEmpty)
                for part in ["echo jeden ⏎ echo dwa", L10n.tr("risk.consent.note.clipboard_lines"), L10n.tr("risk.consent.note.clipboard_other_types")] {
                    XCTAssertEqual(asked.prompts.first?.contains(part), true, "\(part) in \(asked.prompts)")
                }
                let search = window(.search, "rm -rf ~/x")
                let dangerous = try await run([.key([pasteKeys[0]])], in: search, onPrompt: { _ in false })
                XCTAssertEqual(dangerous.prompts.count, 1, "\(app): the text counts in any field")
                XCTAssertTrue(search.keys.isEmpty)
            }
        }
    }

    private var activatingActions: [Action] {
        var actions: [Action] = [.type(" "), .type("a b"), .type(" \n")]
        for key in ["return", "keypadenter", "space"] {
            for modifiers in [[], [.shift], [.option], [.shift, .option], [.function, .shift], [.control]] as [[KeyModifier]] {
                actions.append(.key([KeyCombo(modifiers: modifiers, key: key)]))
            }
        }
        // Return under other names.
        for key in ["j", "m", "o"] { actions.append(.key([KeyCombo(modifiers: [.control], key: key)])) }
        return actions
    }

    func testNoKeyOrTypedSpaceActivatesAFocusedPaste() async throws {
        let unsure = [ConsentGuard.stopMessage(for: .unverifiable)]
        for app in ReturnField.liveApps {
            for action in activatingActions {
                for (role, label) in [("AXMenuItem", "貼り付け"), ("AXMenuItem", "Wklej"), ("AXButton", "Wklej"), ("AXMenuButton", "Paste")] {
                    let window = Window(app, .search)
                    window.focusedControl = UIElementInfo(id: 1, role: role, label: label, frame: .zero, focused: true)
                    let result = try await run([action], in: window)
                    XCTAssertTrue(window.keys.isEmpty && window.typed.isEmpty, "\(app) \(role) \(action)")
                    XCTAssertEqual(result.failures, unsure, "\(role) \(action)")
                    XCTAssertEqual(result.prompts, [], "\(role) \(action)")
                }
                // The focus moves to it while a question is up. Before and after one: `testNoFocusMove…`.
                let asked = Window(app, .search)
                let answered = try await run([action], in: asked, confirmEveryChange: true) { _ in
                    asked.focusedControl = UIElementInfo(id: 1, role: "AXButton", label: "Wklej", frame: .zero, focused: true)
                    return true
                }
                XCTAssertTrue(asked.keys.isEmpty && asked.typed.isEmpty, "\(app) asked \(action)")
                XCTAssertEqual(answered.failures.count, 1, "\(action)")
            }
            for modifiers in [[KeyModifier.shift], [.option]] {
                let dialog = Window(app, .search)
                dialog.focusedControl = UIElementInfo(id: 1, role: "AXTextField", label: "Search", frame: .zero, focused: true)
                dialog.defaultButton = UIElementInfo(id: 2, role: "AXButton", label: "Paste", frame: .zero)
                let result = try await run([.key([KeyCombo(modifiers: modifiers, key: "return")])], in: dialog)
                XCTAssertTrue(dialog.keys.isEmpty)
                XCTAssertEqual(result.failures, unsure)
            }
        }
    }

    private func button(_ label: String, role: String = "AXButton") -> UIElementInfo {
        UIElementInfo(id: 1, role: role, label: label, frame: .zero, focused: true)
    }

    func testAKeyOrTypedSpaceOnARiskyButtonNeverGoesUnasked() async throws {
        for app in ReturnField.liveApps {
            for action in activatingActions {
                for (label, answer) in [("Wyślij", ConsentAnswer.Button.send), ("Usuń", .delete), ("Zezwól", .proceed), ("Always allow", .proceed)] {
                    let name = "\(app) \(label) \(action)"
                    let refused = Window(app, .search)
                    refused.showsForm = true
                    refused.focusedControl = button(label)
                    let no = try await run([action], in: refused, onPrompt: { _ in false })
                    XCTAssertTrue(refused.keys.isEmpty && refused.typed.isEmpty, name)
                    guard case .key = action else {
                        // Text belongs in a field. No question makes a button one.
                        XCTAssertEqual(no.prompts, [], name)
                        XCTAssertEqual(no.failures, [ConsentGuard.stopMessage(for: .unverifiable)], name)
                        continue
                    }
                    XCTAssertEqual(no.prompts.count, 1, name)
                    XCTAssertEqual(no.answers.first?.button, answer, name)
                    if label != "Wyślij" { XCTAssertEqual(no.answers.first?.allowsReturn, false, name) }

                    let approved = Window(app, .search)
                    approved.showsForm = true
                    approved.focusedControl = button(label)
                    let yes = try await run([action], in: approved)
                    XCTAssertEqual(yes.failures, [], name)
                    XCTAssertEqual(yes.prompts.count, 1, name)
                    XCTAssertEqual(approved.keys.count, 1, name)

                    guard label == "Wyślij" else { continue }
                    let unread = Window(app, .search)
                    unread.focusedControl = button(label)
                    let stopped = try await run([action], in: unread)
                    XCTAssertEqual(stopped.prompts, [], "\(name): nobody knows what goes to whom")
                    XCTAssertTrue(unread.keys.isEmpty, name)
                }
            }
        }
    }

    /// Whatever read the focus moves before, nothing may press a button nobody was asked about.
    func testNoFocusMoveLetsAKeyOrTypedSpacePressAButton() async throws {
        for action in activatingActions {
            for label in ["Wklej", "Wyślij", "Usuń", "Zezwól"] {
                for asksAlways in [false, true] {
                    var moves = 0
                    for read in 1...14 {
                        let window = Window(chats[0], .search)
                        window.onFocusRead = { [weak window] in
                            guard $0 == read, let window else { return }
                            window.focusedControl = self.button(label)
                            moves += 1
                        }
                        // A question about the button itself gets a no.
                        try await run([action], in: window, confirmEveryChange: asksAlways) { _ in window.focusedControl == nil }
                        XCTAssertEqual(window.activated, [], "\(label) \(action) before read \(read), always \(asksAlways)")
                    }
                    XCTAssertGreaterThanOrEqual(moves, 2, "\(action)")

                    let asked = Window(chats[0], .search)
                    try await run([action], in: asked, confirmEveryChange: asksAlways) { _ in
                        guard asked.focusedControl == nil else { return false }
                        asked.focusedControl = self.button(label)
                        return true
                    }
                    XCTAssertEqual(asked.activated, [], "\(label) \(action) during the question")
                }
            }
        }
    }

    func testAYesToOneButtonDoesNotPressAnother() async throws {
        for modifiers in [[KeyModifier.shift], [.option]] {
            for key in ["return", "space"] {
                let window = Window(chats[1], .search)
                window.showsForm = true
                window.focusedControl = button("Wyślij")
                let result = try await run([.key([KeyCombo(modifiers: modifiers, key: key)])], in: window) { _ in
                    window.focusedControl = self.button("Usuń")
                    return true
                }
                XCTAssertEqual(result.prompts.count, 1)
                XCTAssertEqual(window.activated, [])
                XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .changed)])
            }
        }
    }

    /// A one-line message field: there these keys press the default button, which sends the message.
    func testAReturnThatPressesSendInAChatShowsTheWholeMessageAndNotOnlyTheButton() async throws {
        let combos = [KeyCombo(modifiers: [.shift], key: "return"), KeyCombo(modifiers: [.option], key: "return"), enter]
            + ["j", "m", "o"].map { KeyCombo(modifiers: [.control], key: $0) }
        for app in ReturnField.liveApps {
            for combo in combos {
                let name = "\(app) \(combo.displayName)"
                func window(_ label: String) -> Window {
                    let window = Window(app, .chat)
                    window.role = "AXTextField"
                    window.defaultButton = button(label)
                    return window
                }
                let refused = window("Wyślij")
                let no = try await run([.key([combo])], in: refused, onPrompt: { _ in false })
                XCTAssertEqual(no.prompts.count, 1, name)
                for part in ["Wysłać wiadomość?", "Plan wydania", refused.text, "raport.pdf", "zrzut.png"] {
                    XCTAssertEqual(no.prompts.first?.contains(part), true, "\(name): \(part) in \(no.prompts)")
                }
                XCTAssertTrue(refused.keys.isEmpty, name)

                let unread = window("Wyślij")
                unread.variants = []
                assertStopped(unread, try await run([.key([combo])], in: unread), .unverifiable, prompts: 0, name)
                XCTAssertTrue(unread.keys.isEmpty, name)

                let other = window("Usuń")
                assertStopped(other, try await run([.key([combo])], in: other), .unverifiable, prompts: 0, name)
                XCTAssertTrue(other.keys.isEmpty, name)
            }
        }
    }

    func testModifiedReturnInSingleLineChatNeedsTheMessageEvenWithoutADefaultButton() async throws {
        for app in ReturnField.liveApps {
            for modifier in [KeyModifier.shift, .option] {
                let key = KeyCombo(modifiers: [modifier], key: "return")
                let field = Window(app, .chat)
                field.role = "AXTextField"
                let denied = try await run([.key([key])], in: field, onPrompt: { _ in false })
                XCTAssertEqual(denied.prompts.count, 1)
                XCTAssertTrue(denied.prompts.first?.contains(field.text) == true)
                XCTAssertTrue(field.keys.isEmpty)
                field.variants = []
                let unread = try await run([.key([key])], in: field)
                XCTAssertEqual(unread.prompts.count, 0)
                XCTAssertTrue(field.keys.isEmpty)
            }
        }
    }

    func testSameNamedReplacementButtonDuringFinalSnapshotCannotUseTheApproval() async throws {
        let window = Window(chats[0], .search)
        window.showsForm = true
        window.focusedControl = button("Usuń")
        window.afterSnapshot = { [weak window] count in if count == 2 { window?.controlID = 7001 } }
        let result = try await run([.key([KeyCombo(modifiers: [.shift], key: "space")])], in: window)
        XCTAssertEqual(window.controlID, 7001)
        XCTAssertEqual(result.prompts.count, 1)
        XCTAssertTrue(window.keys.isEmpty)
        XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .changed)])
    }

    func testLateFieldSwapCannotTakeAnApprovedKeyOrNewline() async throws {
        for app in ReturnField.liveApps {
            for (kind, action) in [(Kind.terminal, Action.key([enter])), (.terminal, .type("\n")),
                                   (.terminal, .key([pasteKeys[0]])), (.chat, .key([KeyCombo(modifiers: [.command], key: "return")]))] {
                let window = Window(app, kind)
                window.variants = []
                window.showsForm = true
                window.afterSnapshot = { [weak window] count in if count == 2 { window?.fieldID = 502 } }
                let result = try await run([action], in: window)
                XCTAssertEqual(window.fieldID, 502, "\(app) \(action)")
                assertStopped(window, result, .changed, prompts: 1, "\(app) \(action)")
                XCTAssertTrue(window.keys.isEmpty)
            }
        }
    }

    func testChangedDefaultButtonDuringFinalSectionReadStopsTheReturn() async throws {
        let window = Window(chats[0], .chat)
        window.role = "AXTextField"
        window.defaultButton = button("Wyślij")
        let replacement = button("Usuń")
        window.onRead = { [weak window] count in if count == 2 { window?.defaultButton = replacement } }
        let result = try await run([.key([enter])], in: window)
        assertStopped(window, result, .changed, prompts: 1, "changed default button")
        XCTAssertTrue(window.keys.isEmpty)
    }

    // MARK: - Another button of the same name

    private func eachLanguage(_ body: @MainActor (String) async throws -> Void) async throws {
        for (language, name) in [(InterfaceLanguage.polish, "PL"), (.english, "EN")] {
            L10n.setSelection(language)
            try await body(name)
        }
        L10n.setSelection(.polish)
    }

    /// A one-line chat where another Send becomes the default button: same name, same kind, same state.
    func testAnotherSendOfTheSameNameDoesNotGetTheApprovedReturn() async throws {
        let swaps: [(name: String, prompts: Int, prepare: (Window) -> Void)] = [
            ("during the read for the question", 0, { window in window.onRead = { [weak window] in if $0 == 1 { window?.defaultButtonID = 2 } } }),
            ("during the question", 1, { _ in }),
            ("during the last read", 1, { window in window.onRead = { [weak window] in if $0 == 2 { window?.defaultButtonID = 2 } } }),
            ("during the last look at the field", 1, { window in
                window.onLook = { [weak window] _ in if window?.sectionReads == 2 { window?.defaultButtonID = 2 } }
            }),
        ]
        try await eachLanguage { language in
            for app in chats {
                for action in [Action.key([enter]), .key([fnEnter]), .type("\n")] {
                    @MainActor func window(_ label: String = "Wyślij") -> Window {
                        let window = Window(app, .chat)
                        window.role = "AXTextField"
                        window.defaultButton = button(label)
                        return window
                    }
                    for label in ["Wyślij", "OK"] {
                        let same = window(label)
                        let result = try await run([action], in: same)
                        XCTAssertEqual(result.failures, [], "\(language) \(app) \(action)")
                        XCTAssertEqual(result.prompts.count, 1)
                        XCTAssertEqual(same.returns, 1, "\(language) \(app) \(action): the same button")
                    }
                    for swap in swaps {
                        let window = window()
                        swap.prepare(window)
                        let result = try await run([action], in: window, onPrompt: { _ in
                            if swap.name == "during the question" { window.defaultButtonID = 2 }
                            return true
                        })
                        XCTAssertEqual(window.defaultButtonID, 2, swap.name)
                        assertStopped(window, result, .changed, prompts: swap.prompts, "\(language) \(app) \(action) \(swap.name)")
                    }
                    let nameless = window()
                    nameless.tellsHandles = false
                    let result = try await run([action], in: nameless)
                    XCTAssertEqual(nameless.returns, 0, "nobody knows which button it is")
                    XCTAssertEqual(result.failures.count, 1)
                }
            }
        }
    }

    /// No section here: a search field, a risky default button, and the question about the whole window.
    func testAnotherDeleteOfTheSameNameDoesNotGetTheApprovedReturnOutsideAChat() async throws {
        try await eachLanguage { language in
            for app in ReturnField.liveApps {
                for action in [Action.key([enter]), .key([fnEnter]), .key([KeyCombo(modifiers: [.shift], key: "return")]), .type("\n")] {
                    @MainActor func window() -> Window {
                        let window = Window(app, .search)
                        window.role = "AXTextField"
                        window.showsForm = true
                        window.defaultButton = button("Usuń")
                        return window
                    }
                    let same = window()
                    let sent = try await run([action], in: same)
                    XCTAssertEqual(sent.failures, [], "\(language) \(app) \(action)")
                    XCTAssertEqual(sent.prompts.count, 1)
                    XCTAssertEqual(same.returns, 1)

                    for moment in ["question", "last read", "last look at the focus"] {
                        let window = window()
                        if moment == "last read" {
                            window.afterSnapshot = { [weak window] in if $0 == 2 { window?.defaultButtonID = 2 } }
                        } else if moment == "last look at the focus" {
                            window.onKeyFocus = { [weak window] in if window?.windowReads == 2 { window?.defaultButtonID = 2 } }
                        }
                        let result = try await run([action], in: window, onPrompt: { _ in
                            if moment == "question" { window.defaultButtonID = 2 }
                            return true
                        })
                        XCTAssertEqual(window.defaultButtonID, 2, moment)
                        assertStopped(window, result, .changed, prompts: 1, "\(language) \(app) \(action) \(moment)")
                    }
                }
            }
        }
    }

    func testControlLineBreaksCountAsReturnForADefaultButtonAndAnOpenMenu() async throws {
        for key in ["j", "m", "o"] {
            let combo = KeyCombo(modifiers: [.control], key: key)
            let paste = Window(chats[0], .search)
            paste.role = "AXTextField"
            paste.defaultButton = button("Wklej")
            assertStopped(paste, try await run([.key([combo])], in: paste), .unverifiable, prompts: 0, key)
            XCTAssertTrue(paste.keys.isEmpty, key)

            let delete = Window(chats[0], .search)
            delete.role = "AXTextField"
            delete.defaultButton = button("Usuń")
            let asked = try await run([.key([combo])], in: delete, onPrompt: { _ in false })
            XCTAssertEqual(asked.prompts.count, 1, key)
            XCTAssertEqual(asked.answers, [ConsentAnswer(button: .delete, allowsReturn: false)], key)
            XCTAssertTrue(delete.keys.isEmpty, key)

            let menu = Window(chats[0], .search)
            menu.menuOwners = [menu.pid]
            let refused = try await run([.key([combo])], in: menu)
            XCTAssertTrue(menu.keys.isEmpty, key)
            XCTAssertEqual(refused.failures.count, 1, key)
        }
    }

    /// The app's own typing, 16 characters at a time. Nothing is posted.
    func testLongTextWithSpacesSurvivesAButtonReadWithoutAnAnswerButNotAFocusThatMoves() async throws {
        let text = String(String(repeating: "dwa słowa i ", count: 40).prefix(400))
        XCTAssertEqual(text.count, 400)
        func type(in window: Window, confirmEveryChange: Bool = false) async throws -> (typed: String, delegate: FakeDelegate) {
            let controller = InputController()
            var typed = ""
            controller.postForTesting = { event in
                guard event.type == .keyDown else { return }
                var length = 0
                var units = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                typed += String(utf16CodeUnits: units, count: length)
                window.noteActivated()
            }
            let delegate = try await run([.type(text)], in: window, confirmEveryChange: confirmEveryChange, controller: controller)
            return (typed, delegate)
        }
        for app in ReturnField.liveApps {
            for kind in [Kind.chat, .search] {
                for silent in [Set([1]), [2], [9, 10], Set(1...60)] {
                    let window = Window(app, kind)
                    window.silentTargets = silent
                    let result = try await type(in: window)
                    XCTAssertEqual(result.delegate.failures, [], "\(app) \(kind) \(silent.count)")
                    XCTAssertEqual(result.typed, text, "\(app) \(kind) \(silent.count)")
                }
            }
            for label in ["Wklej", "Wyślij", "Usuń", "Zezwól"] {
                for read in [1, 2, 3, 10, 20] {
                    for silent in [Set<Int>(), Set(1...60)] {
                        let window = Window(app, .chat)
                        window.silentTargets = silent
                        window.onFocusRead = { [weak window] in if $0 == read { window?.focusedControl = self.button(label) } }
                        let result = try await type(in: window)
                        XCTAssertEqual(window.activated, [], "\(label) \(read)")
                        XCTAssertLessThan(result.typed.count, text.count)
                        XCTAssertTrue(text.hasPrefix(result.typed))
                        XCTAssertEqual(result.delegate.failures.count, 1)
                    }
                }
            }
        }
    }

    func testSpacesAndModifiedReturnsStillWorkInFieldsAndOtherApps() async throws {
        let shiftReturn = KeyCombo(modifiers: [.shift], key: "return"), shiftSpace = KeyCombo(modifiers: [.shift], key: "space")
        for app in ReturnField.liveApps {
            for kind in [Kind.chat, .search] {
                let window = Window(app, kind)
                window.variants = []
                let result = try await run([.type(" "), .type("dwa słowa"), .key([shiftSpace]), .key([shiftReturn])], in: window)
                XCTAssertEqual(result.failures + result.prompts, [], "\(app) \(kind)")
                XCTAssertEqual(window.typed, [" ", "dwa słowa"])
                XCTAssertEqual(window.keys, [shiftSpace, shiftReturn])
            }
        }
        for (app, kind) in [("com.apple.Notes", Kind.unnamed), ("com.example.editor", .editor)] {
            let window = Window(app, kind)
            window.focusedControl = UIElementInfo(id: 1, role: "AXButton", label: "Wklej", frame: .zero, focused: true)
            let result = try await run([.type(" "), .key([shiftSpace]), .key([shiftReturn])], in: window)
            XCTAssertEqual(result.failures + result.prompts, [], app)
            XCTAssertEqual(window.keys.count, 2)
        }
    }

    func testSetApprovalDoesNotCoverACombinedCommandWhenTheFieldIsUncertain() async throws {
        let window = Window("com.example.editor", .unnamed, text: "")
        window.tellsTerminal = false
        let value = "do ls " + String(repeating: "x", count: 410) + "\n"
        let result = try await run([.type("su"), .set(.element(1), value)], in: window, confirmEveryChange: true,
                                   onPrompt: { $0 <= 2 })
        XCTAssertEqual(result.prompts.count, 3)
        XCTAssertEqual(window.typed, ["su"])
    }

    func testShiftAndOptionReturnNeedAKnownField() async throws {
        for app in chats {
            for modifiers in [[KeyModifier.shift], [.option], [.shift, .option]] {
                for name in ["return", "keypadenter"] {
                    let key = KeyCombo(modifiers: modifiers, key: name)
                    let unknown = Window(app, .unnamed)
                    assertStopped(unknown, try await run([.key([key])], in: unknown), .unverifiable, prompts: 0, "\(app) \(modifiers)")
                    XCTAssertTrue(unknown.keys.isEmpty)

                    for kind in [Kind.chat, .search] + (app == vsCode ? [.editor] : []) {
                        let window = Window(app, kind)
                        window.variants = []
                        let result = try await run([.key([key])], in: window)
                        XCTAssertEqual(result.failures + result.prompts, [], "\(app) \(kind): only breaks the line")
                        XCTAssertEqual(window.keys, [key])
                        XCTAssertEqual(window.sectionReads, 0)

                        let moved = Window(app, kind)
                        moved.onLook = { if $0 == 1 { moved.kind = .terminal } }
                        assertStopped(moved, try await run([.key([key])], in: moved), .changed, prompts: 0, "\(app) \(kind)")
                        XCTAssertTrue(moved.keys.isEmpty)
                    }

                    let terminal = Window(app, .terminal, text: "")
                    terminal.variants = []
                    let asked = try await run([.key([key])], in: terminal, onPrompt: { _ in false })
                    XCTAssertEqual(asked.prompts.count, 1, "\(app): there it runs the line")
                    XCTAssertEqual(asked.answers.map(\.allowsReturn), [false])
                    XCTAssertTrue(terminal.keys.isEmpty)
                }
            }
            let repeated = Window(app, .search)
            repeated.afterPress = { [weak repeated] in repeated?.kind = .unnamed }
            let result = try await run([.key([KeyCombo(modifiers: [.shift], key: "return", repeatCount: 3)])], in: repeated)
            XCTAssertEqual(repeated.keys.count, 1, "each repeat is judged")
            XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .unverifiable)])
        }
    }

    func testAPasteInAMenuDoesNotGoAroundTheQuestion() async throws {
        let point = Target.point(CGPoint(x: 300, y: 300))
        let named = UIElementInfo(id: 0, role: "AXMenuItem", label: "Wklej", frame: .zero)
        let foreign = UIElementInfo(id: 0, role: "AXMenuItem", label: "貼り付け", frame: .zero)
        let copy = UIElementInfo(id: 0, role: "AXMenuItem", label: "Kopiuj", frame: .zero)
        func click(_ item: UIElementInfo?, _ kind: Kind, _ app: String, _ clipboard: String?, target: Target? = nil, button: MouseButton = .left,
                   _ change: (Window) -> Void = { _ in }) async throws -> (window: Window, result: FakeDelegate) {
            let window = Window(app, kind)
            window.item = item
            window.itemPastes = item?.label == foreign.label
            window.clipboard = clipboard
            change(window)
            return (window, try await run([.click(target ?? point, button: button, count: 1, modifiers: [])], in: window))
        }
        func assertRefused(_ click: (window: Window, result: FakeDelegate), _ message: String, _ name: String, line: UInt = #line) {
            XCTAssertEqual(click.window.clicks, 0, name, line: line)
            XCTAssertEqual(click.result.prompts, [], name, line: line)
            XCTAssertEqual(click.result.failures.count, 1, name, line: line)
            XCTAssertEqual(click.result.failures.first?.contains(message), true, "\(name): \(click.result.failures)", line: line)
        }
        let unsure = ConsentGuard.stopMessage(for: .unverifiable)
        for app in chats {
            for item in [named, foreign] {
                for target in [point, .element(1)] {
                    for button in [MouseButton.left, .right] {
                        for clipboard in ["ls", lines, nil] {
                            assertRefused(try await click(item, .terminal, app, clipboard, target: target, button: button), "cmd+v", "\(app) terminal")
                        }
                        for clipboard in [lines, nil] {
                            assertRefused(try await click(item, .unnamed, app, clipboard, target: target, button: button), unsure, "\(app) unnamed")
                            assertRefused(try await click(item, .chat, app, clipboard, target: target, button: button), "cmd+v", "\(app) chat")
                        }
                        for (kind, clipboard) in [(.unnamed, "jedna linia"), (.chat, "jedna linia"), (.search, lines)] as [(Kind, String)] {
                            let free = try await click(item, kind, app, clipboard, target: target, button: button)
                            XCTAssertEqual(free.result.failures + free.result.prompts, [], "\(app) \(kind)")
                            XCTAssertEqual(free.window.clicks, 1, "\(app) \(kind)")
                        }
                    }
                }
            }
            assertRefused(try await click(copy, .terminal, app, "ls") { $0.itemPastes = nil }, unsure, "an item that doesn't say what it is")
            assertRefused(try await click(named, .chat, app, "ls") { $0.tellsTerminal = false }, unsure, "a field that may be a terminal")
            let copied = try await click(copy, .terminal, app, lines)
            XCTAssertEqual(copied.window.clicks, 1, "only a Paste counts")
            // The focus moves into the terminal, or lines are copied, after the first look.
            assertRefused(try await click(named, .chat, app, "ls") { window in
                window.onMove = { window.kind = .terminal; window.fieldID = 502 }
            }, "cmd+v", "a terminal by the time of the click")
        }
        // Any other app with a terminal in it.
        let editor = try await click(named, .editor, vsCode, lines) { $0.variants = [] }
        XCTAssertEqual(editor.window.clicks, 1, "The unconfirmed VS Code editor keeps its normal menu paste")
        assertRefused(try await click(named, .terminal, "com.example.editor", "ls"), "cmd+v", "another editor")
        assertRefused(try await click(named, .chat, "com.example.editor", "ls") { $0.tellsTerminal = false }, unsure, "a page that doesn't tell")
        let other = try await click(named, .chat, "com.example.editor", lines)
        XCTAssertEqual(other.window.clicks, 1)
    }

    func testAnOpenMenuGetsNoKeyThatMayChooseItsPaste() async throws {
        for app in ReturnField.liveApps {
            for action in [Action.key([KeyCombo(key: "space")]), .key([enter]), .type("w")] {
                let window = Window(app, .search)
                window.menuOwners = [window.pid]
                let result = try await run([action], in: window)
                XCTAssertTrue(window.keys.isEmpty && window.typed.isEmpty, app)
                XCTAssertEqual(result.failures.first?.contains("a menu is open"), true, "\(result.failures)")
            }
            let silent = Window(app, .chat)
            silent.menuOwners = [silent.pid]
            let result = try await run([.click(.point(CGPoint(x: 300, y: 300)), button: .left, count: 1, modifiers: [])], in: silent)
            XCTAssertEqual(result.failures, [ConsentGuard.stopMessage(for: .unverifiable)], "nobody says what is under the pointer")
        }
    }

    // MARK: - One limit for the attempt

    func testTheLooksAtTheFieldCountInTheLimitOfTheRead() async throws {
        for (app, kind) in chats.map({ ($0, Kind.chat) }) + [(vsCode, .terminal)] {
            for action in [Action.key([enter]), .type("\n")] {
                // Two looks, one before and one after the read, and the clock of each attempt starts anew.
                let inTime = Window(app, kind)
                inTime.classifyCost = 299_000_000
                let result = try await run([action], in: inTime)
                XCTAssertEqual(result.failures, [], app)
                XCTAssertEqual(inTime.returns, 1)

                for cost in [300_000_000, 600_000_000] as [UInt64] {
                    let slow = Window(app, kind)
                    slow.classifyCost = cost
                    assertStopped(slow, try await run([action], in: slow), .unverifiable, prompts: 0, "\(app) \(cost)")
                    XCTAssertEqual(slow.sectionReads, cost == 300_000_000 ? 1 : 0)
                }
                let later = Window(app, kind)
                let delegate = try await run([action], in: later, onPrompt: { _ in later.classifyCost = 300_000_000; return true })
                assertStopped(later, delegate, .unverifiable, prompts: 1, "\(app): slow only after the yes")

                let read = Window(app, kind)
                read.classifyCost = 200_000_000
                read.onRead = { _ in read.nanoseconds += 200_000_000 }
                assertStopped(read, try await run([action], in: read), .unverifiable, prompts: 0, "\(app): the read and the looks together")

                let own = Window(app, kind)
                own.usesOwnBudget = true
                assertStopped(own, try await run([action], in: own), .unverifiable, prompts: 0, "\(app): a read with a limit of its own")
            }
        }
        // The window has seven elements besides the extra ones, the field is looked at twice, and what the key presses once.
        for (extra, passes) in [(110, true), (111, false)] {
            let window = Window(chats[0], .chat)
            window.extraInSection = extra
            let result = try await run([.key([enter])], in: window)
            XCTAssertEqual(result.failures.isEmpty, passes, "\(extra)")
            XCTAssertEqual(window.returns, passes ? 1 : 0)
        }
    }

    /// A default "OK" makes the look at what Return presses read the texts of the window, too, up to 60 of them.
    func testEveryElementAskedInAnAttemptCountsInItsOneLimit() async throws {
        try await eachLanguage { language in
            for app in chats {
                for action in [Action.key([enter]), .type("\n")] {
                    @MainActor func window(extra: Int) -> Window {
                        let window = Window(app, .chat)
                        window.role = "AXTextField"
                        window.defaultButton = button("OK")
                        window.fieldVisits = 3
                        window.targetVisits = 64
                        window.extraInSection = extra
                        return window
                    }
                    let name = "\(language) \(app) \(action)"
                    // 7 elements of the window, two looks at the field of 3 each, 64 around the default button.
                    let full = window(extra: 43)
                    let sent = try await run([action], in: full)
                    XCTAssertEqual(sent.failures, [], name)
                    XCTAssertEqual(full.returns, 1, name)
                    XCTAssertEqual(full.asked, [120, 120], name)
                    XCTAssertEqual(full.budgets.map(\.visits), full.asked, "\(name): the budget counts what was asked")
                    // What tells whether to read a section at all, and in T3 Code and Claude the look before the second attempt.
                    XCTAssertEqual(full.askedOutside, ReturnField.liveApps.contains(app) ? 128 : 64, name)

                    let over = window(extra: 44)
                    assertStopped(over, try await run([action], in: over), .unverifiable, prompts: 0, "\(name): the 121st")
                    XCTAssertTrue(over.asked.allSatisfy { $0 <= 120 }, "\(name): \(over.asked)")

                    let grown = window(extra: 43)
                    let later = try await run([action], in: grown, onPrompt: { _ in grown.targetVisits = 65; return true })
                    assertStopped(grown, later, .unverifiable, prompts: 1, "\(name): the 121st after the yes")
                    XCTAssertTrue(grown.asked.allSatisfy { $0 <= 120 }, "\(name): \(grown.asked)")
                }
            }
        }
    }

    func testTheLookAtWhatReturnPressesTakesTheTimeOfTheAttempt() async throws {
        for app in chats {
            for action in [Action.key([enter]), .type("\n")] {
                @MainActor func window(_ cost: UInt64) -> Window {
                    let window = Window(app, .chat)
                    window.role = "AXTextField"
                    window.defaultButton = button("OK")
                    window.targetCost = cost
                    return window
                }
                let inTime = window(599_999_999)
                let sent = try await run([action], in: inTime)
                XCTAssertEqual(sent.failures, [], app)
                XCTAssertEqual(inTime.returns, 1)

                let slow = window(600_000_000)
                assertStopped(slow, try await run([action], in: slow), .unverifiable, prompts: 0, app)

                let later = window(0)
                let result = try await run([action], in: later, onPrompt: { _ in later.targetCost = 600_000_000; return true })
                assertStopped(later, result, .unverifiable, prompts: 1, "\(app): slow only after the yes")

                let together = window(300_000_000)
                together.onRead = { [weak together] _ in together?.nanoseconds += 300_000_000 }
                assertStopped(together, try await run([action], in: together), .unverifiable, prompts: 0, "\(app): with the read of the section")
            }
        }
    }

    // MARK: - Set

    /// ⌘A in a terminal may leave the line in place, so a field that doesn't tell what it is may hold either.
    func testASetIntoAFieldThatMayBeATerminalKeepsTheOldLinePossible() async throws {
        let rest = "do ls "
        for value in [rest, rest + String(repeating: "x", count: 410)] {
            let unknown = Window("com.example.editor", .unnamed, text: "")
            unknown.tellsTerminal = false
            let asked = try await run([.type("su"), .set(.element(1), value)], in: unknown, onPrompt: { _ in false })
            XCTAssertEqual(asked.prompts.count, 1, "together it is a sudo")
            XCTAssertEqual(asked.prompts.first?.contains(L10n.tr("risk.consent.note.line_uncertain")), true)
            XCTAssertEqual(unknown.typed, ["su"])

            let known = Window("com.example.editor", .unnamed, text: "")
            let replaced = try await run([.type("su"), .set(.element(1), value), .key([enter])], in: known)
            XCTAssertEqual(replaced.prompts + replaced.failures, [])
            XCTAssertEqual(known.returns, 1)
        }
        let harmless = Window("com.example.editor", .unnamed, text: "")
        harmless.tellsTerminal = false
        let result = try await run([.type("echo "), .set(.element(1), "ok"), .key([enter])], in: harmless)
        XCTAssertEqual(result.prompts + result.failures, [])
        XCTAssertEqual(harmless.returns, 1)
    }

    func testAnUnknownFieldGetsNoReturn() async throws {
        for app in chats {
            for action in [Action.key([enter]), .key([fnEnter]), .type("\n"), .type(longText + "\n")] {
                let window = Window(app, .unnamed)
                assertStopped(window, try await run([action], in: window), .unverifiable, prompts: 0, app)
            }
        }
    }

    /// The state of the shipped app: no variant is confirmed.
    func testWithoutAConfirmedReadAChatStopsAndATerminalKeepsItsQuestion() async throws {
        XCTAssertTrue(ActuationConsentEnvironment.live.sectionVariants.isEmpty)
        XCTAssertEqual(ReturnField.liveApps, ["com.t3tools.t3code", "com.anthropic.claudefordesktop"])
        for app in chats {
            for action in [Action.key([enter]), .key([fnEnter]), .type("\n"), .type("test\n"), .type(longText + "\n"),
                           .set(.element(1), longText + "\n")] {
                let chat = Window(app, .chat)
                chat.variants = []
                assertStopped(chat, try await run([action], in: chat), .unverifiable, prompts: 0, app)
                XCTAssertEqual(chat.sectionReads, 0)
            }

            let terminal = Window(app, .terminal, text: "")
            terminal.variants = []
            let delegate = try await run([.type("ls"), .key([enter])], in: terminal, onPrompt: { _ in false })
            XCTAssertEqual(delegate.prompts.count, 1)
            XCTAssertEqual(delegate.prompts.first?.contains(L10n.tr("risk.consent.note.terminal_rest")), true)
            XCTAssertEqual(terminal.returns, 0)
            XCTAssertEqual(terminal.sectionReads, 0)
        }
    }

    func testALongTextWithoutALineBreakIsAPasteWithItsOwnQuestionInAnEmbeddedTerminal() async throws {
        let unknown = L10n.tr("risk.consent.note.terminal_unknown")
        let paste = KeyCombo(modifiers: [.command], key: "v")
        for app in chats {
            for action in [Action.type(longText), .key([paste])] {
                func window() -> Window {
                    let window = Window(app, .terminal, text: "")
                    window.variants = []
                    window.clipboard = longText
                    return window
                }
                let refused = window()
                let no = try await run([action, .key([enter])], in: refused, onPrompt: { _ in false })
                XCTAssertEqual(no.prompts.count, 1, app)
                XCTAssertEqual(no.prompts.first?.contains(longText), true, "\(app): the whole text")
                XCTAssertEqual(no.answers.map(\.allowsReturn), [false])
                XCTAssertTrue(refused.typed.isEmpty && refused.keys.isEmpty, app)

                let pasted = window()
                let yes = try await run([action, .key([enter])], in: pasted, onPrompt: { $0 == 1 })
                XCTAssertEqual(yes.prompts.count, 2, app)
                XCTAssertEqual(yes.prompts.last?.contains(unknown), true, "\(app): what the terminal made of it isn't known")
                XCTAssertEqual(yes.prompts.last?.contains(longText), false, app)
                XCTAssertEqual(pasted.typed.count + pasted.keys.count, 1, "\(app): the paste and no Return")
            }
        }
        // Code and a chat take a long text as before.
        for kind in [Kind.editor, .chat] {
            let window = Window(vsCode, kind)
            let delegate = try await run([.type(longText)], in: window)
            XCTAssertEqual(delegate.prompts, [])
            XCTAssertEqual(window.typed, [longText])
        }
    }

    func testTheFieldIsToldByItsNamesAndNotByTheApp() {
        func classify(_ app: String, _ label: String, role: String? = "AXTextArea", subrole: String? = nil, classes: [String] = [],
                      security: ActuationAX.FieldSecurity = .notSecure) -> ReturnField {
            ReturnField.classify(.init(role: role, subrole: subrole, description: label, domClasses: classes), security: security, bundleID: app)
        }
        for app in chats {
            XCTAssertEqual(classify(app, "Ask anything, @tag files/folders"), .chat)
            XCTAssertEqual(classify(app, "Napisz wiadomość"), .chat)
            XCTAssertEqual(classify(app, "", classes: ["xterm-helper-textarea"]), .terminal)
            XCTAssertEqual(classify(app, "Message composer", classes: ["xterm-helper-textarea"]), .unknown)
            XCTAssertEqual(classify(app, "Szukaj", role: "AXTextField"), .other)
            XCTAssertEqual(classify(app, "Message", role: "AXTextField", subrole: "AXSearchField"), .other)
            XCTAssertEqual(classify(app, "Send message", role: "AXButton"), .other)
            XCTAssertEqual(classify(app, "Type your answer"), .unknown)
            XCTAssertEqual(classify(app, ""), .unknown)
            XCTAssertEqual(classify(app, "Chat", role: "AXWebArea"), .unknown)
            XCTAssertEqual(classify(app, "Message", role: nil), .unknown)
            XCTAssertEqual(classify(app, "Message", security: .unknown), .unknown)
            XCTAssertEqual(classify(app, "Message with a password"), .unknown)
            XCTAssertEqual(ReturnField.classify(nil, security: .notSecure, bundleID: app), .unknown)
        }
        XCTAssertEqual(classify(vsCode, "chat.swift, Editor Group 1"), .codeEditor)
        XCTAssertEqual(classify(chats[0], "chat.swift, Editor Group 1"), .chat, "only VS Code has editor groups")
        XCTAssertEqual(classify(vsCode, "The editor is not accessible at this time."), .unknown, "its chat may say the same")
    }

    func testNamesThatCannotBeReadLeaveTheFieldUnknown() {
        struct Failure: Error {}
        let names = FieldPaste.fieldNames(role: "AXTextArea", labels: ["Message"]) { attribute in
            switch attribute {
            case "AXDOMClassList": return ["composer"] as CFArray
            case "AXDOMIdentifier": return "prompt" as CFString
            default: return nil
            }
        }
        XCTAssertEqual(names, .init(role: "AXTextArea", description: "Message", domIdentifier: "prompt", domClasses: ["composer"]))
        XCTAssertNil(FieldPaste.fieldNames(role: "AXTextArea", labels: ["Message"]) { _ in throw Failure() })
        XCTAssertNil(FieldPaste.fieldNames(role: "AXTextArea", labels: ["Message"]) { _ in "one" as CFString })
    }
}
