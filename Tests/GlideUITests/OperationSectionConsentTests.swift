import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// From the command to the result: a click on Send, Delete or Buy in a window too big to be read whole. Windows, clock, answers
/// and input are made up; there is no real click, Accessibility query or app.
@MainActor
final class OperationSectionConsentTests: XCTestCase {
    private let operations: [ConsentOperation] = [.send, .delete, .pay]
    private var note: String { L10n.tr("risk.consent.line.section_only") }

    private final class Resolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [:]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: "Test", bundleID: "app.test", pid: 4242, windowTitle: "Test", canvas: currentCanvas,
                              elements: Array(elements.values))
        }
        func resolve(elementID: Int) -> ResolvedElement? { elements[elementID].map { ResolvedElement(info: $0, axElement: nil, pid: 4242) } }
    }

    private final class Overlay: OverlayPresenting {
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() {}
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class Delegate: ActionExecutorDelegate {
        var prompts: [ConsentPrompt] = []
        var answers: [ConsentAnswer] = []
        var failures: [String] = []
        var onPrompt: () -> Bool = { true }
        func executorNeedsConfirmation(_ message: String) async -> Bool { XCTFail("no structure"); return false }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool { XCTFail("no structure"); return false }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
            guard let prompt else { XCTFail("no structure"); return false }
            XCTAssertEqual(message, prompt.flatText)
            prompts.append(prompt)
            answers.append(answer)
            return onPrompt()
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer, prompt: prompt)
        }
        func executorWillPerform(_ action: Action, description: String) {}
        func executorDidFail(_ action: Action, error: String) { failures.append(error) }
        func executorDidSay(_ text: String) {}
    }

    /// One click in one made-up window.
    private final class Scene {
        let operation: ConsentOperation
        let window: SectionWindow
        var isTooBig = true
        var seesPassword = false
        /// The button is in a sheet, which is always read whole.
        var isInSheet = false
        var isInDialog = false
        var warning: String?
        /// The app in front.
        var pid: Int32 = 4242
        var hasReader = true
        var modifiers: [KeyModifier] = []
        var clicksPoint = false
        var approves = true
        var duringQuestion: (Scene) -> Void = { _ in }
        var whileMoving: (Scene) -> Void = { _ in }
        /// What the reader does to find the button, and what happens before the executor gets the answer.
        var beforeRead: (Scene, OperationSection.Budget) -> Void = { _, _ in }
        var afterRead: (Scene) -> Void = { _ in }
        var readsOnItsOwnBudget = false
        var otherOperation: ConsentOperation?
        var stop: () -> Void = {}
        var now: TimeInterval = 1_000

        /// How often the whole window was read. It has a budget of its own, which the section never uses.
        var windowReads = 0
        var budgets: [OperationSection.Budget] = []
        var sectionPoints: [CGPoint?] = []
        var clicks: [CGPoint] = []
        var prompts: [ConsentPrompt] = []
        var answers: [ConsentAnswer] = []
        var failures: [String] = []

        init(_ operation: ConsentOperation, polish: Bool) {
            self.operation = operation
            window = SectionWindow(operation, polish: polish)
        }

        /// The app's own rule for what is read, so that these tests fail when it changes.
        func capture(_ request: ConsentCaptureRequest) -> ConsentReadResult {
            windowReads += 1
            return ActuationAX.capture(request.scope) { _ in
                let skips = ActuationAX.windowReading(
                    hasContainer: true, hasElement: true, isPlainWindow: !isInSheet, isRisky: request.isRisky, deletesFiles: false,
                    leavesWindowUnread: request.leavesWindowUnread, allowMissingWindow: request.allowMissingWindow) == .identityOnly
                var fields: [ConsentField] = []
                if !skips {
                    for (kind, text) in [(ConsentFieldKind.recipient, "whole@example.test"), (.content, "whole"), (.amount, "1 zł")] {
                        fields.append(.make(kind: kind, label: "", rawValue: text, isSensitive: false, isReadable: true, salt: request.salt))
                    }
                    if seesPassword {
                        fields.append(.make(kind: .other, label: "", rawValue: nil, isSensitive: true, isReadable: false, salt: request.salt))
                    }
                }
                return .verified(ConsentSnapshot(
                    operation: request.operation, operationDetail: request.operationDetail, rawOperationPayload: request.rawOperationPayload,
                    target: ConsentTargetIdentity(appName: "Test", bundleID: "app.test", pid: pid, windowTitle: "Test", windowIdentity: "window",
                                                  elementRole: "AXButton", elementID: request.elementID, elementLabel: "whole", elementIdentityKey: "button"),
                    fields: fields, dialogWarning: warning, salt: request.salt, isComplete: skips || !isTooBig, isRisky: request.isRisky, leavesWindowUnread: skips,
                    isInDialog: (isInDialog || isInSheet) && request.looksForDialog))
            }
        }
    }

    private func run(_ operation: ConsentOperation, polish: Bool = true, _ change: (Scene) -> Void = { _ in }) async throws -> Scene {
        let scene = Scene(operation, polish: polish)
        change(scene)
        let suite = "app.glide.tests.section-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, preferredLanguages: [polish ? "pl-PL" : "en-US"])
        let resolver = Resolver(), delegate = Delegate(), frame = CGRect(x: 300, y: 240, width: 100, height: 32)
        let info = UIElementInfo(id: 9, role: "AXButton", label: SectionWindow.button(operation, polish: polish), frame: frame)
        resolver.elements[9] = info
        let executor = ActionExecutor(resolver: resolver, overlay: Overlay(), settings: settings, prewarmLauncher: false)
        executor.delegate = delegate
        delegate.onPrompt = {
            scene.duringQuestion(scene)
            return scene.approves
        }
        scene.stop = { executor.cancelAll() }
        let button = AXUIElementCreateApplication(4242)
        executor.consentEnvironmentForTesting = ActuationConsentEnvironment(
            frontmostApp: { (pid: scene.pid, name: "Test", bundleID: "app.test") },
            ownPID: { 1 },
            uptime: { scene.now },
            captureSnapshot: { scene.capture($0) },
            hitElement: { _ in
                scene.clicksPoint ? .init(element: button, pid: 4242, info: info, dialog: nil, controls: [], missesControls: false, grip: nil) : nil
            },
            focusedField: { ActuationAX.FocusedField(element: nil, role: "AXTextField", security: .notSecure) },
            keyTarget: { _ in nil },
            elementIdentity: { _ in nil },
            dialogText: { _ in nil },
            coverage: { _, _, _ in .clear },
            waitForSettle: { _ in },
            textState: { _ in nil },
            focusElement: { _ in false },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true },
            keyFocus: { _ in .init() },
            clipboard: { ActuationClipboard(changeCount: 1) { nil } },
            clipboardChangeCount: { 1 }
        )
        if scene.hasReader {
            executor.consentEnvironmentForTesting?.operationBudget = {
                scene.budgets.append(scene.window.budget())
                return scene.budgets[scene.budgets.count - 1]
            }
            executor.consentEnvironmentForTesting?.readOperationSection = { request, budget in
                scene.sectionPoints.append(request.actionPoint)
                scene.beforeRead(scene, budget)
                defer { scene.afterRead(scene) }
                if let other = scene.otherOperation { return SectionWindow(other).read(other, within: budget) }
                return scene.window.read(request.operation, within: scene.readsOnItsOwnBudget ? nil : budget)
            }
        }
        // A click needs none of these. Their defaults would ask a real app.
        executor.consentEnvironmentForTesting?.currentFrame = { _ in XCTFail("a real frame"); return .unavailable }
        executor.consentEnvironmentForTesting?.describeField = { XCTFail("a real field"); return .init(element: $0, role: nil, security: .unknown) }
        executor.consentEnvironmentForTesting?.isInsideWebArea = { _ in XCTFail("a real page"); return nil }
        executor.consentEnvironmentForTesting?.pressMenuItem = { _ in XCTFail("a real press"); return .failed }
        executor.consentEnvironmentForTesting?.bundleID = { _ in "app.test" }
        executor.consentEnvironmentForTesting?.menuItemPastes = { _ in false }
        executor.consentEnvironmentForTesting?.windowOwners = { _ in [] }
        executor.consentEnvironmentForTesting?.menuOwners = { [] }
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { .zero },
            moveMouse: { _, _ in scene.whileMoving(scene) },
            click: { point, _, _, _ in scene.clicks.append(point) },
            drag: { _, _, _, _ in XCTFail("a drag") },
            scroll: { _, _, _ in XCTFail("a scroll") },
            type: { _ in XCTFail("a text") },
            press: { _ in XCTFail("a key") },
            willPaste: { _ in false },
            unknownKeys: { _ in [] }
        )
        let target: Target = scene.clicksPoint ? .point(CGPoint(x: frame.midX, y: frame.midY)) : .element(9)
        executor.enqueue(.click(target, button: .left, count: 1, modifiers: scene.modifiers))
        await executor.drain()
        (scene.prompts, scene.answers, scene.failures) = (delegate.prompts, delegate.answers, delegate.failures)
        return scene
    }

    private func stopped(_ scene: Scene, asked: Int, _ reason: ConsentStopReason, _ message: String, line: UInt = #line) {
        let name = "\(scene.operation) \(message)"
        XCTAssertEqual(scene.prompts.count, asked, name, line: line)
        XCTAssertTrue(scene.clicks.isEmpty, name, line: line)
        XCTAssertEqual(scene.failures, [ConsentGuard.stopMessage(for: reason)], name, line: line)
    }

    override func tearDown() async throws { L10n.setSelection(.system) }

    // MARK: - Asking

    func testTheQuestionShowsTheExactEffectAndAYesClicksOnce() async throws {
        for operation in operations {
            for polish in [true, false] {
                for clicksPoint in [false, true] {
                    let scene = try await run(operation, polish: polish) { $0.clicksPoint = clicksPoint }
                    let name = "\(operation) \(polish) \(clicksPoint)"
                    XCTAssertEqual(scene.clicks, [CGPoint(x: 350, y: 256)], name)
                    XCTAssertEqual(scene.failures, [], name)
                    XCTAssertEqual(scene.sectionPoints, [CGPoint(x: 350, y: 256), CGPoint(x: 350, y: 256)], "\(name): for the question and before the click")
                    let prompt = try XCTUnwrap(scene.prompts.first, name)
                    XCTAssertEqual(scene.prompts.count, 1, name)
                    XCTAssertEqual(note, polish ? "Sprawdzono tylko wskazany fragment okna." : "Only the indicated part of the window was checked.")
                    XCTAssertEqual(prompt.items.filter { $0.role == .incompleteWarning }.map(\.value), [note], name)
                    let values = prompt.items.compactMap { if case .field = $0.role { return $0.value } else { return nil } }
                    XCTAssertEqual(Set(values), Set(SectionWindow.shown(operation, polish: polish)), name)
                    XCTAssertFalse(prompt.flatText.contains("whole"), "\(name): nothing from the window that was read in part")
                    let kinds: [ConsentFieldKind] = operation == .send ? [.recipient, .recipient, .subject, .content, .attachment]
                        : operation == .delete ? [.object, .extent] : [.recipient, .amount]
                    XCTAssertEqual(prompt.items.compactMap { if case let .field(kind) = $0.role { return kind } else { return nil } }, kinds, name)
                    XCTAssertEqual(scene.answers.map(\.allowsReturn), [operation == .send], name)
                    XCTAssertEqual(scene.answers.map(\.button), [operation == .send ? .send : operation == .delete ? .delete : .pay], name)
                }
            }
        }
    }

    func testAMessageWithoutAttachmentsSaysSo() async throws {
        for polish in [true, false] {
            let scene = try await run(.send, polish: polish) { $0.window.remove("file-0") }
            XCTAssertEqual(scene.prompts.first?.items.filter { $0.role == .note }.map(\.value), [polish ? "Wiadomość nie ma załączników." : "The message has no attachments."])
            XCTAssertEqual(scene.clicks.count, 1)
        }
    }

    func testANoAndAnExpiredYesClickNothing() async throws {
        for operation in operations {
            let refused = try await run(operation) { $0.approves = false }
            XCTAssertEqual(refused.prompts.count, 1, "\(operation)")
            XCTAssertTrue(refused.clicks.isEmpty, "\(operation)")
            XCTAssertEqual(refused.sectionPoints.count, 1, "\(operation): nothing is read after a no")
            let expired = try await run(operation) { $0.whileMoving = { $0.now += ActionExecutor.approvalWindow + 1 } }
            stopped(expired, asked: 1, .expired, "expired")
        }
    }

    // MARK: - No question

    func testWithoutACompleteSectionThereIsNoQuestion() async throws {
        let changes: [(String, (SectionWindow) -> Void)] = [
            ("time", { $0.costs = ["button": 600] }), ("time for the layers", { $0.topsCost = 600 }),
            ("elements", { window in for index in 0..<120 { window.add("x-\(index)", "AXGroup", in: "form") } }),
            ("a dialog beside the form", { $0.add("x", "AXDialog", in: "page") }), ("a dialog deep in the history", { $0.add("x", "AXDialog", in: "old-3") }),
            ("a search for layers over the limit", { $0.elements["history"]?.historyHasLayers = nil }),
            ("a warning", { $0.add("x", "AXStaticText", in: "form", value: .text("Na stałe")) }), ("+3", { $0.add("x", "AXButton", in: "form", label: "+3 odbiorców") }),
            ("a price beside the form", { $0.add("x", "AXStaticText", in: "page", value: .text("49 zł")) }),
            ("unknown layers", { $0.tops = nil }), ("covered", { $0.add("x", "AXGroup", in: "page"); $0.top = "x" }),
            ("unknown top", { $0.top = nil }), ("cut", { $0.elements["form"]?.listsAllChildren = false }),
            ("silent", { $0.silent = ["page"] }), ("no section", { $0.elements["form"]?.isSection = false }),
        ]
        for operation in operations {
            for (name, change) in changes { stopped(try await run(operation) { change($0.window) }, asked: 0, .unverifiable, name) }
            for id in SectionWindow.required(operation) {
                stopped(try await run(operation) { $0.window.remove(id) }, asked: 0, .unverifiable, "no \(id)")
            }
        }
    }

    /// "Anna and two more" or "3 files" is all there, but it doesn't say who or what. There is no question, and after a yes no click.
    func testASummaryInPlaceOfNamesIsNeverAskedAboutAndNeverClicked() async throws {
        let cases: [(ConsentOperation, String, [String])] = [
            (.send, "to", SectionWindow.recipientSummaries), (.pay, "payee", SectionWindow.recipientSummaries),
            (.send, "file-0", SectionWindow.itemSummaries), (.delete, "object", SectionWindow.itemSummaries),
        ]
        for (operation, id, texts) in cases {
            for text in texts {
                stopped(try await run(operation) { $0.window.set(id, text) }, asked: 0, .unverifiable, text)
            }
            stopped(try await run(operation) { $0.duringQuestion = { $0.window.set(id, texts[0]) } }, asked: 1, .unverifiable, "after the yes")
        }
        for parent in ["form", "page"] {
            for text in ["3 zdjęcia", "Photos (3)", "trzy dokumenty", "3 documents"] {
                stopped(try await run(.send) {
                    $0.window.remove("file-0")
                    $0.window.add("x", "AXStaticText", in: parent, label: text)
                }, asked: 0, .unverifiable, "\(text) in \(parent)")
            }
        }
        let names: [(ConsentOperation, String, String)] = [(.send, "to", "Zespół 12"), (.send, "file-0", "3 photos.zip"), (.delete, "object", "Zdjęcia 2024")]
        for (operation, id, text) in names {
            let scene = try await run(operation) {
                $0.window.set(id, text)
                if operation == .delete { $0.window.set("extent", "Na stałe") }
                $0.window.add("inbox", "AXStaticText", in: "page", label: "Odebrane (3)")
            }
            XCTAssertEqual(scene.clicks.count, 1, text)
            XCTAssertEqual(scene.prompts.first?.items.contains { $0.value == text }, true, text)
        }
    }

    func testNamesNeedIndependentConfirmationEvenWithoutARecognizedCount() async throws {
        for (operation, id) in [(ConsentOperation.send, "to"), (.send, "files"), (.send, "file-0"), (.delete, "object"), (.pay, "payee")] {
            stopped(try await run(operation) { $0.window.elements[id]?.namesAreComplete = false }, asked: 0, .unverifiable, id)
            stopped(try await run(operation) {
                $0.duringQuestion = { $0.window.elements[id]?.namesAreComplete = false }
            }, asked: 1, .unverifiable, id)
        }
    }

    /// The name is complete, the list or the scope isn't: no question, and after a yes no click.
    func testMoreTargetsBesideACompleteNameAreNeverAskedAboutAndNeverClicked() async throws {
        let cases: [(ConsentOperation, String, String, [String], [String])] = [
            (.send, "to", "Anna", SectionWindow.looseRecipients, SectionWindow.widerRecipientButtons),
            (.pay, "payee", "Anna", SectionWindow.looseRecipients, SectionWindow.widerRecipientButtons),
            (.delete, "object", "raport.pdf", SectionWindow.looseItems, SectionWindow.widerItemButtons),
        ]
        for (operation, id, name, texts, buttons) in cases {
            func named(_ scene: Scene) {
                scene.window.set(id, name)
                if operation == .delete { scene.window.set("extent", "Ten plik, na stałe") }
            }
            let alone = try await run(operation, named)
            XCTAssertEqual(alone.prompts.count, 1, "\(operation)")
            XCTAssertEqual(alone.clicks.count, 1, "\(operation)")
            for (role, text) in texts.map({ ("AXStaticText", $0) }) + buttons.map({ ("AXButton", $0) }) {
                for parent in ["form", "page"] {
                    stopped(try await run(operation) { named($0); $0.window.add("x", role, in: parent, label: text) },
                            asked: 0, .unverifiable, "\(text) in \(parent)")
                    stopped(try await run(operation) { named($0); $0.duringQuestion = { $0.window.add("x", role, in: parent, label: text) } },
                            asked: 1, .unverifiable, "\(text) in \(parent), after the yes")
                }
            }
        }
        for text in SectionWindow.widerExtents {
            stopped(try await run(.delete) { $0.window.set("extent", text) }, asked: 0, .unverifiable, text)
            stopped(try await run(.delete) { $0.duringQuestion = { $0.window.set("extent", text) } }, asked: 1, .unverifiable, "\(text), after the yes")
        }
    }

    /// The scope and the button say no more than the object: one question and one click. Anything else: no question, no click.
    func testTheScopeAndTheButtonAreBoundToTheObject() async throws {
        func file(_ scene: Scene) { scene.window.set("object", "raport.pdf"); scene.window.set("extent", "Ten plik") }
        for text in SectionWindow.widerExtents + SectionWindow.widerFileExtents {
            stopped(try await run(.delete) { file($0); $0.window.set("extent", text) }, asked: 0, .unverifiable, text)
            stopped(try await run(.delete) { file($0); $0.duringQuestion = { $0.window.set("extent", text) } }, asked: 1, .unverifiable, "\(text), after the yes")
        }
        for (object, extents) in SectionWindow.exactExtents {
            for text in extents {
                let scene = try await run(.delete) { $0.window.set("object", object); $0.window.set("extent", text) }
                XCTAssertEqual(scene.prompts.count, 1, "\(object): \(text)")
                XCTAssertEqual(scene.prompts.first?.items.contains { $0.value == text }, true, "\(object): \(text)")
                XCTAssertEqual(scene.clicks.count, 1, "\(object): \(text)")
            }
        }
        for (object, extent, fits, others) in SectionWindow.deleteButtons {
            func made(_ scene: Scene) { scene.window.set("object", object); scene.window.set("extent", extent) }
            for text in fits {
                let scene = try await run(.delete) { made($0); $0.window.elements["button"]?.label = text }
                XCTAssertEqual(scene.prompts.count, 1, "\(object): \(text)")
                XCTAssertEqual(scene.clicks.count, 1, "\(object): \(text)")
            }
            for text in others {
                stopped(try await run(.delete) { made($0); $0.window.elements["button"]?.label = text }, asked: 0, .unverifiable, "\(object): \(text)")
                stopped(try await run(.delete) { made($0); $0.duringQuestion = { $0.window.elements["button"]?.label = text } },
                        asked: 1, .unverifiable, "\(object): \(text), after the yes")
            }
        }
    }

    func testARecipientOrObjectThatIsNotToldIsNeverClicked() async throws {
        func never(_ operation: ConsentOperation, _ name: String, _ change: @escaping (SectionWindow) -> Void) async throws {
            stopped(try await run(operation) { change($0.window) }, asked: 0, .unverifiable, name)
            stopped(try await run(operation) { $0.duringQuestion = { change($0.window) } }, asked: 1, .unverifiable, "\(name), after the yes")
            stopped(try await run(operation) { $0.whileMoving = { change($0.window) } }, asked: 1, .unverifiable, "\(name), on the way")
        }
        for role in ["AXImage", "AXGroup", "AXStaticText"] {
            for operation in [ConsentOperation.send, .pay] {
                try await never(operation, "an empty \(role)") { $0.remove("x"); $0.add("x", role, in: "form", part: .recipient) }
            }
        }
        let empty = try await run(.send) { $0.window.set("cc", "") }
        XCTAssertEqual(empty.prompts.first?.items.filter { $0.role == .field(.recipient) }.map(\.value), ["anna@example.test"])
        XCTAssertEqual(empty.clicks.count, 1)
        for operation in [ConsentOperation.send, .pay] {
            for texts in SectionWindow.unknownRecipients {
                try await never(operation, "\(texts)") { window in
                    for (index, text) in texts.enumerated() { window.remove("x-\(index)"); window.add("x-\(index)", "AXStaticText", in: "form", label: text) }
                }
            }
            for text in SectionWindow.recipientsWithoutName { try await never(operation, text) { $0.set(operation == .send ? "to" : "payee", text) } }
        }
        for text in SectionWindow.objectsWithoutName { try await never(.delete, text) { $0.set("object", text); $0.set("extent", "Na stałe") } }
        for operation in operations {
            for (text, more) in [("Nowy opis", " i więcej"), ("New note", " and more")] {
                let add: (Scene) -> Void = { $0.window.add("x", "AXStaticText", in: "form", value: .text(text)) }
                let same = try await run(operation, add)
                XCTAssertEqual(same.clicks.count, 1, "\(operation) \(text)")
                stopped(try await run(operation) { add($0); $0.duringQuestion = { $0.window.set("x", text + more) } }, asked: 1, .unverifiable, text + more)
            }
        }
    }

    func testContradictoryScopeOrRecipientStopsBeforeAndAfterApproval() async throws {
        func refusals(_ operation: ConsentOperation, _ name: String, _ change: @escaping (SectionWindow) -> Void) async throws {
            func prepare(_ scene: Scene) {
                if operation == .delete {
                    scene.window.set("object", "raport.pdf")
                    scene.window.set("extent", "Ten plik")
                } else {
                    scene.window.set(operation == .pay ? "payee" : "to", "Anna")
                    scene.window.set("cc", "")
                }
            }
            stopped(try await run(operation) { prepare($0); change($0.window) }, asked: 0, .unverifiable, name)
            stopped(try await run(operation) { prepare($0); $0.duringQuestion = { change($0.window) } }, asked: 1, .unverifiable, name)
        }
        for parent in ["form", "page"] {
            for scope in ["Cały folder", "The whole folder", "Folder i jego zawartość", "Entire account"] {
                try await refusals(.delete, scope) { $0.add("x", "AXStaticText", in: parent, label: scope) }
                try await refusals(.delete, scope) { $0.add("x", "AXCheckBox", in: parent, label: scope, value: .text("1")) }
                try await refusals(.delete, scope) { $0.add("x", "AXComboBox", in: parent, label: "Opcja", value: .text(scope)) }
            }
        }
        for (operation, buttons) in [(ConsentOperation.send, ["Wyślij do Jana", "Send to John"]), (.pay, ["Kup dla Jana", "Pay to John"])] {
            for button in buttons {
                try await refusals(operation, button) { $0.elements["button"]?.label = button }
            }
        }
        for (operation, id) in [(ConsentOperation.send, "cc"), (.send, "message"), (.delete, "object")] {
            try await refusals(operation, id) { $0.set(id, "\u{fffc}") }
        }
        let project = try await run(.delete) { $0.window.add("x", "AXStaticText", in: "form", label: "Cały projekt") }
        XCTAssertEqual(project.clicks.count, 1)
        let send = try await run(.send) { $0.window.set("to", "Anna"); $0.window.elements["button"]?.label = "Send to Anna" }
        XCTAssertEqual(send.clicks.count, 1)
    }

    private func neverClicked(_ operation: ConsentOperation, _ name: String, _ change: @escaping (SectionWindow) -> Void) async throws {
        stopped(try await run(operation) { $0.window.nameAnna(operation); change($0.window) }, asked: 0, .unverifiable, name)
        stopped(try await run(operation) { $0.window.nameAnna(operation); $0.duringQuestion = { change($0.window) } }, asked: 1, .unverifiable, "\(name), after the yes")
        stopped(try await run(operation) { $0.window.nameAnna(operation); $0.whileMoving = { change($0.window) } }, asked: 1, .unverifiable, "\(name), on the way")
    }

    /// "Forward to John" beside the recipient Anna: no question, and after a yes no click.
    func testAButtonThatNamesAnotherRecipientOrAmountIsNeverClicked() async throws {
        for (operation, buttons) in [(ConsentOperation.send, SectionWindow.sendButtons), (.pay, SectionWindow.payButtons)] {
            for text in buttons.others { try await neverClicked(operation, text) { $0.elements["button"]?.label = text } }
            for text in buttons.fits {
                let scene = try await run(operation) { $0.window.nameAnna(operation); $0.window.elements["button"]?.label = text }
                XCTAssertEqual(scene.prompts.count, 1, "\(operation) \(text)")
                XCTAssertEqual(scene.clicks.count, 1, "\(operation) \(text)")
            }
        }
    }

    func testATitleThatNamesAnotherTargetIsNeverClicked() async throws {
        for (operation, others, own) in SectionWindow.titles {
            for text in others {
                for (place, change) in SectionWindow.titlePlaces(text) { try await neverClicked(operation, "\(text), \(place)", change) }
            }
            for text in own {
                let scene = try await run(operation) {
                    $0.window.nameAnna(operation); $0.window.elements["window"]?.label = text; $0.window.elements["heading"]?.label = text
                }
                XCTAssertEqual(scene.clicks.count, 1, "\(operation) \(text)")
            }
        }
    }

    func testAStateIsInTheQuestionInWordsAndBoundToTheAnswer() async throws {
        for operation in operations {
            for role in SectionWindow.stateRoles {
                for parent in ["form", "page"] {
                    try await neverClicked(operation, "\(role) without a state in \(parent)") { $0.remove("x"); $0.add("x", role, in: parent, label: "Kopia") }
                }
            }
            for polish in [true, false] {
                let box: (Scene) -> Void = { $0.window.add("x", "AXCheckBox", in: "form", label: "Kopia", value: .text("1")) }
                let scene = try await run(operation, polish: polish, box)
                XCTAssertEqual(scene.prompts.first?.items.first { $0.sublabel == "Kopia" }?.value, polish ? "zaznaczone" : "selected", "\(operation)")
                XCTAssertEqual(scene.clicks.count, 1, "\(operation)")
                stopped(try await run(operation, polish: polish) { box($0); $0.duringQuestion = { $0.window.set("x", "0") } }, asked: 1, .changed, "unticked")
                let tab: (Scene) -> Void = { $0.window.add("x", "AXRadioButton", in: "page", subrole: "AXTabButton", label: "Ogólne", value: .text("1")) }
                let beside = try await run(operation, polish: polish, tab)
                XCTAssertEqual(beside.prompts.first?.items.contains { $0.value == (polish ? "Ogólne: zaznaczone" : "Ogólne: selected") }, true, "\(operation)")
                XCTAssertEqual(beside.clicks.count, 1, "\(operation)")
                stopped(try await run(operation, polish: polish) { tab($0); $0.duringQuestion = { $0.window.set("x", "0") } }, asked: 1, .changed, "another tab")
            }
        }
    }

    func testTheWholeListNeedsItsOwnConfirmation() async throws {
        for operation in operations {
            stopped(try await run(operation) { $0.window.elements["form"]?.listsEveryTarget = false }, asked: 0, .unverifiable, "nobody vouches")
            stopped(try await run(operation) { $0.duringQuestion = { $0.window.elements["form"]?.listsEveryTarget = false } },
                    asked: 1, .unverifiable, "nobody vouches after the yes")
            stopped(try await run(operation) { $0.whileMoving = { $0.window.elements["form"]?.listsEveryTarget = false } },
                    asked: 1, .unverifiable, "nobody vouches on the way")
        }
    }

    func testDetachedCountDoesNotContradictTheAttachmentList() async throws {
        for label in ["Załączniki", "Attachments"] {
            for number in ["3", "(3)", "trzy", "three"] {
                stopped(try await run(.send) {
                    $0.window.remove("file-0")
                    $0.window.add("heading-files", "AXHeading", in: "form", label: label)
                    $0.window.add("count", "AXStaticText", in: "form", label: number)
                }, asked: 0, .unverifiable, number)
            }
        }
        let exact = try await run(.send) { $0.window.add("count", "AXStaticText", in: "form", label: "1") }
        XCTAssertEqual(exact.clicks.count, 1)
    }

    func testACurrencyWithoutAPaymentAndALongTitleAreInTheQuestionAndBoundToIt() async throws {
        let title = String(repeating: "Projekt Brzoza ", count: 6)
        for polish in [true, false] {
            for operation in [ConsentOperation.send, .delete] {
                let add: (Scene) -> Void = { $0.window.add("x", "AXStaticText", in: "form", value: .text("EUR"), part: .currency) }
                let scene = try await run(operation, polish: polish, add)
                XCTAssertEqual(scene.prompts.first?.flatText.contains(polish ? "Inne: EUR" : "Other: EUR"), true, "\(operation) \(polish)")
                XCTAssertEqual(scene.clicks.count, 1, "\(operation)")
                stopped(try await run(operation, polish: polish) { add($0); $0.duringQuestion = { $0.window.set("x", "PLN") } },
                        asked: 1, .changed, "currency")
            }
            for operation in operations {
                let long = try await run(operation, polish: polish) { $0.window.elements["window"]?.label = title + "A" }
                XCTAssertEqual(long.prompts.first?.items.contains { $0.value == title + "A" }, true, "\(operation)")
                XCTAssertEqual(long.clicks.count, 1, "\(operation)")
                stopped(try await run(operation, polish: polish) {
                    $0.window.elements["window"]?.label = title + "A"
                    $0.duringQuestion = { $0.window.elements["window"]?.label = title + "B" }
                }, asked: 1, .changed, "the end of a long title")
            }
        }
    }

    /// What Preview 10 does stays: a window that can be read whole is asked about as before, and the section never stands in for a
    /// sheet, a dialog, a password field or a click that does something else.
    func testTheSectionIsReadOnlyWhenThePlainWindowIsTooBig() async throws {
        for operation in operations {
            let small = try await run(operation) { $0.isTooBig = false }
            XCTAssertEqual(small.clicks.count, 1, "\(operation)")
            XCTAssertEqual(small.prompts.first?.flatText.contains("whole@example.test"), true, "\(operation)")
            XCTAssertEqual(small.prompts.first?.flatText.contains(note), false, "\(operation)")
            XCTAssertTrue(small.sectionPoints.isEmpty, "\(operation)")
            for (name, change) in [("a sheet", { $0.isInSheet = true }), ("a dialog in the page", { $0.isInDialog = true }),
                                   ("a warning on the initial read", { $0.warning = "Cannot be undone" }),
                                   ("a password", { $0.seesPassword = true }), ("⌥", { $0.modifiers = [.option] }),
                                   ("no reader", { $0.hasReader = false })] as [(String, (Scene) -> Void)] {
                let scene = try await run(operation, change)
                stopped(scene, asked: 0, .unverifiable, name)
                XCTAssertTrue(scene.sectionPoints.isEmpty, "\(operation) \(name)")
            }
            let grown = try await run(operation) {
                $0.isTooBig = false
                $0.duringQuestion = { $0.isTooBig = true }
            }
            stopped(grown, asked: 1, .unverifiable, "asked about the whole window, which then can't be read")
            XCTAssertTrue(grown.sectionPoints.isEmpty, "\(operation)")
        }
    }

    func testReadingAnotherOperationCannotAuthorizeTheClick() async throws {
        for operation in operations {
            let other: ConsentOperation = operation == .send ? .delete : .send
            stopped(try await run(operation) { $0.otherOperation = other }, asked: 0, .unverifiable, "wrong operation")
            stopped(try await run(operation) { $0.duringQuestion = { $0.otherOperation = other } },
                    asked: 1, .unverifiable, "wrong operation after approval")
        }
    }

    func testTheAppHasNoReaderOfRealWindows() {
        XCTAssertNil(ActuationConsentEnvironment.live.readOperationSection)
        XCTAssertNil(ActuationConsentEnvironment.live(permissions: nil).readOperationSection)
        guard case .unverifiable(.unverifiable) = ActuationAX.capture(.section, read: { _ in XCTFail("read"); return .unverifiable(.changed) })
        else { return XCTFail("a section is never read as a window") }
    }

    // MARK: - After the yes

    func testAnyChangeAfterTheYesClicksNothing() async throws {
        let values: [ConsentOperation: [(String, (SectionWindow) -> Void)]] = [
            .send: [("recipient", { $0.set("to", "ewa@example.test") }), ("copy", { $0.set("cc", "") }), ("subject", { $0.set("subject", "Inny") }),
                    ("last line", { $0.set("message", SectionWindow.message + "!") }), ("attachment", { $0.set("file-0", "inny.pdf") }),
                    ("another attachment of the same name", { $0.elements["file-0"]?.identity = "file-9" }),
                    ("one more attachment", { $0.add("file-1", "AXStaticText", in: "files", value: .text("b.pdf"), part: .attachment) }),
                    ("no attachment", { $0.remove("file-0") }),
                    ("one more recipient", { $0.add("bcc", "AXTextField", in: "form", label: "UDW", value: .text("x@example.test"), part: .recipient) })],
            .delete: [("object", { $0.set("object", "Projekt Dąb") }), ("extent", { $0.set("extent", "Projekt i 13 plików, na stałe") })],
            .pay: [("payee", { $0.set("payee", "Studio Dąb") }), ("amount", { $0.set("amount", "9 249,00") }), ("currency", { $0.set("currency", "EUR") })],
        ]
        let both: [(String, (Scene) -> Void)] = [
            ("another text in the section", { $0.window.add("x", "AXStaticText", in: "form", value: .text("Nowy opis")) }),
            ("window", { $0.window.elements["window"]?.identity = "w2" }), ("title", { $0.window.elements["window"]?.label = "Inne" }),
            ("button", { $0.window.elements["button"]?.identity = "b2" }), ("section", { $0.window.elements["form"]?.identity = "f2" }),
            ("app", { $0.pid = 4243 }), ("the button's app", { $0.window.pid = 4243 }), ("both", { $0.pid = 4243; $0.window.pid = 4243 }),
            ("the button's name", { $0.window.elements["button"]?.label += [.send: " wiadomość", .delete: " teraz"][$0.operation] ?? " zamówienie" }),
        ]
        for operation in operations {
            for (name, change) in both + (values[operation] ?? []).map({ item in (item.0, { item.1($0.window) }) }) {
                stopped(try await run(operation) { $0.duringQuestion = change }, asked: 1, .changed, name)
                stopped(try await run(operation) { $0.whileMoving = change }, asked: 1, .changed, "\(name) on the way")
            }
        }
    }

    func testWhatCannotBeReadAgainAfterTheYesClicksNothing() async throws {
        let changes: [(String, (Scene) -> Void)] = [
            ("covered", { $0.window.add("x", "AXGroup", in: "page"); $0.window.top = "x" }), ("unknown top", { $0.window.top = nil }),
            ("a dialog", { $0.window.add("x", "AXDialog", in: "old-3") }), ("unknown layers", { $0.window.tops = nil }),
            ("modal window", { $0.window.add("x", "AXWindow", in: nil); $0.window.elements["x"]?.isModal = true; $0.window.tops = ["x"] }),
            ("a warning", { $0.window.add("x", "AXStaticText", in: "page", label: "Utracisz wszystkie dane") }),
            ("a second total", { $0.window.add("x", "AXStaticText", in: "page", label: "Total 1,249.00") }),
            ("a collapsed group", { $0.window.elements["form"]?.expansion = .collapsed }),
            ("an open menu", { $0.window.add("x", "AXMenu", in: nil); $0.window.tops = ["x"] }),
            ("a search for layers over the limit", { $0.window.elements["history"]?.historyHasLayers = nil }),
            ("time", { $0.window.costs = ["form": 600] }), ("silent", { $0.window.silent = ["button"] }),
            ("elements", { scene in for index in 0..<120 { scene.window.add("x-\(index)", "AXGroup", in: "page") } }),
            ("cut", { $0.window.elements["form"]?.listsAllChildren = false }), ("disabled", { $0.window.elements["button"]?.isEnabled = false }),
            ("another button", { $0.window.elements["button"]?.label = "Dalej" }), ("a sheet", { $0.window.add("x", "AXSheet", in: "window") }),
        ]
        for operation in operations {
            let missing = SectionWindow.required(operation).map { id in ("no \(id)", { (scene: Scene) in scene.window.remove(id) }) }
            for (name, change) in changes + missing {
                stopped(try await run(operation) { $0.duringQuestion = change }, asked: 1, .unverifiable, name)
                stopped(try await run(operation) { $0.whileMoving = change }, asked: 1, .unverifiable, "\(name) on the way")
            }
            // The yes was about the section. A window that shrank since doesn't change what is compared.
            let shrunk = try await run(operation) { $0.duringQuestion = { $0.isTooBig = false } }
            XCTAssertEqual(shrunk.clicks.count, 1, "\(operation)")
            XCTAssertEqual(shrunk.sectionPoints.count, 2, "\(operation)")
        }
    }

    /// The window, the button, the section, the layers and the top share one budget, for the question and again after the yes.
    func testOneBudgetCoversTheWholeAttemptAndIsFreshOnlyForTheCheck() async throws {
        for operation in operations {
            let asked = try await run(operation)
            XCTAssertEqual(asked.clicks.count, 1, "\(operation)")
            XCTAssertEqual(asked.windowReads, 1, "\(operation): the window is not read again to know which one it is")
            XCTAssertEqual(asked.budgets.count, 2, "\(operation)")
            XCTAssertEqual(asked.budgets.map(\.visits), [asked.window.visits, asked.window.visits], "\(operation)")

            let spends: [(String, (Scene, OperationSection.Budget) -> Void)] = [
                ("time to find the button", { scene, _ in scene.window.time += 590_000_000 }),
                ("elements to find the button", { _, budget in for _ in 0..<115 { try? budget.countVisit() } }),
                ("a budget of its own", { scene, _ in scene.readsOnItsOwnBudget = true }),
                ("late after the read", { scene, _ in scene.afterRead = { $0.window.time += 600_000_000 } }),
            ]
            for (name, spend) in spends {
                let first = try await run(operation) { $0.beforeRead = spend }
                stopped(first, asked: 0, .unverifiable, name)
                let second = try await run(operation) {
                    $0.beforeRead = { scene, budget in if scene.budgets.count == 2 { spend(scene, budget) } }
                }
                stopped(second, asked: 1, .unverifiable, "\(name), after the yes")
                XCTAssertEqual(second.budgets.count, 2, "\(operation) \(name)")
            }
            stopped(try await run(operation) { $0.afterRead = { $0.pid = 7 } }, asked: 0, .changed, "another app in front by the end of the read")
        }
    }

    /// A Stop while the pointer is on its way, and while the section is read for the last time.
    func testAStopOnTheWayClicksNothing() async throws {
        for operation in operations {
            for clicksPoint in [false, true] {
                let moving = try await run(operation) { $0.clicksPoint = clicksPoint; $0.whileMoving = { $0.stop() } }
                XCTAssertEqual(moving.prompts.count, 1, "\(operation)")
                XCTAssertEqual(moving.clicks, [], "\(operation)")
                XCTAssertEqual(moving.sectionPoints.count, 1, "\(operation): nothing is read after a Stop")
                let reading = try await run(operation) {
                    $0.clicksPoint = clicksPoint
                    $0.afterRead = { if $0.budgets.count == 2 { $0.stop() } }
                }
                XCTAssertEqual(reading.prompts.count, 1, "\(operation)")
                XCTAssertEqual(reading.sectionPoints.count, 2, "\(operation)")
                XCTAssertEqual(reading.clicks, [], "\(operation)")
            }
        }
    }

    /// The question tells a text that nobody knows, and the yes covers it, too.
    func testUnclassifiedNeighbourIsVisibleAndBoundToTheAnswer() async throws {
        for polish in [true, false] {
            let scene = try await run(.delete, polish: polish) {
                $0.window.add("notice", "AXStaticText", in: "page", label: "Extra scope")
                $0.window.elements["history"]?.label = "Usunięte wątki"
                $0.duringQuestion = { $0.window.elements["notice"]?.label = "Different scope" }
            }
            stopped(scene, asked: 1, .changed, "neighbour changed")
            let shown = try XCTUnwrap(scene.prompts.first?.items.first { $0.value == "Extra scope" })
            XCTAssertEqual(shown.sublabel, polish ? "Obok" : "Nearby")
            XCTAssertFalse(scene.prompts[0].flatText.contains("Usunięte wątki"))
        }
    }

    func testAnUnknownTextIsInTheQuestion() async throws {
        for (operation, text) in [(ConsentOperation.pay, "miesięcznie"), (.delete, "oraz wszystkie kopie"), (.send, "kopia do archiwum")] {
            let add: (Scene) -> Void = { $0.window.add("x", "AXStaticText", in: "form", value: .text(text)) }
            let scene = try await run(operation, add)
            XCTAssertEqual(scene.prompts.first?.items.filter { $0.role == .field(.other) }.map(\.value), [text])
            XCTAssertEqual(scene.prompts.first?.flatText.contains("Inne: \(text)"), true)
            XCTAssertEqual(scene.clicks.count, 1)
            stopped(try await run(operation) { add($0); $0.duringQuestion = { $0.window.set("x", text + " od dziś") } }, asked: 1, .changed, text)
        }
    }
}
