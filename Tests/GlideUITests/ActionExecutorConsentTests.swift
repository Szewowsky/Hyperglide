import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

extension LiveKeyCheck.Target {
    /// For made-up windows where no two elements share a name: the name stands for the element.
    var toldByName: Self {
        func handle(_ info: UIElementInfo?) -> LiveKeyCheck.ElementHandle? { info.map { .init([$0.role, $0.label]) } }
        var target = self
        target.focusedHandle = focusedHandle ?? handle(focused)
        target.defaultButtonHandle = defaultButtonHandle ?? handle(defaultButton)
        return target
    }
}

/// Synthetic before/after form tests for `ActionExecutor` live consent (ticket 11).
/// Uses `consentEnvironmentForTesting` and `inputHooksForTesting` so zero real CGEvent,
/// AX queries, app launches, or side effects happen.
@MainActor
final class ActionExecutorConsentTests: XCTestCase {
    private struct FakeForm {
        var appName = "Mail"
        var bundleID: String? = "com.apple.mail"
        var pid: Int32 = 4242
        var windowTitle = "Nowa wiadomość"
        var windowIdentity = "win-1"
        var elementRole = "AXButton"
        var elementID: Int? = 9
        var elementLabel = "Wyślij"
        var elementIdentifier: String? = "send-btn"
        var elementIdentityKey = "el-send-1"
        var recipient = "alice@example.com"
        var amount: String? = "10,00 zł"
        var subject = "Raport"
        var content = "Dzień dobry"
        var password = "TopSecretPassword!123"
        var includesPassword = false
        var warning: String? = nil
        var isComplete = true
        var unreadable = false
        var fieldUnreadable = false
        /// The web pages around the focused field, for a browser, and whether all of them were read.
        var pages: [String] = []
        var pagesAreRead = true
        var isInDialog = false
        var fieldRole = "AXTextArea"
        var conversationHeading: String?
        var draftIsUnreadable = false
        /// False: the app answers that nothing is focused.
        var hasFocus = true
        /// The focused element of a key, as the question reads it.
        var keyRole = "AXButton"
        var isInSystemDialog = false

        var page: FocusedPage {
            FocusedPage(urls: pages.compactMap { URL(string: $0) }, isComplete: pagesAreRead, isInDialog: isInDialog)
        }

        /// Handles that only tell windows and elements apart; nothing is ever read from them.
        func keyFocus(readsPage: Bool) -> ActuationAX.KeyFocus {
            func handle(_ name: String) -> AXUIElement { AXUIElementCreateApplication(pid_t(abs(name.hashValue % 1_000_000)) + 1) }
            return .init(window: handle(windowIdentity), element: hasFocus ? handle(elementIdentityKey) : nil,
                         page: readsPage ? (hasFocus ? page : FocusedPage()) : nil, isRead: true)
        }

        func snapshot(for request: ConsentCaptureRequest) -> ConsentReadResult {
            if !hasFocus, request.isKeyAction, request.isRisky, !request.leavesWindowUnread { return .unverifiable(.unverifiable) }
            if unreadable { return .unverifiable(.unverifiable) }
            var chatPage: ConsentChatPage?
            if request.isBrowserChatSend {
                let isMessageField = page.isMessageField(role: fieldRole, subrole: nil, isEditable: true, labels: [elementLabel])
                chatPage = ConsentChatPage(urls: page.urls, isMessageField: isMessageField, labels: [elementLabel],
                                           heading: conversationHeading, salt: request.salt)
                if chatPage == nil { return .unverifiable(.changed) }
            }
            var notes = request.notes
            var fields: [ConsentField] = [
                ConsentField.make(kind: .recipient, label: "Odbiorca", rawValue: recipient,
                                  isSensitive: false, isReadable: !fieldUnreadable, salt: request.salt),
                ConsentField.make(kind: .subject, label: "Temat", rawValue: subject,
                                  isSensitive: false, isReadable: true, salt: request.salt),
                ConsentField.make(kind: .content, label: "Treść", rawValue: request.typedText ?? content,
                                  isSensitive: request.typedTextIsSensitive, isReadable: true, salt: request.salt),
            ]
            if chatPage?.isMessageField == true {
                let message = ConsentGuard.chatMessage(draft: draftIsUnreadable ? nil : content, isSensitiveField: false,
                                                       pasted: request.typedText, replacesDraft: request.replacesFieldText, salt: request.salt)
                fields = (recipient.isEmpty ? [] : [fields[0]]) + message.fields
                notes += message.notes
            } else if let amount {
                fields.append(ConsentField.make(kind: .amount, label: "Kwota", rawValue: amount,
                                                isSensitive: false, isReadable: true, salt: request.salt))
            }
            if includesPassword {
                fields.append(ConsentField.make(kind: .other, label: "Hasło", rawValue: password,
                                                isSensitive: true, isReadable: true, salt: request.salt))
            }
            let target = ConsentTargetIdentity(
                appName: appName, bundleID: bundleID, pid: pid,
                windowTitle: windowTitle, windowIdentity: windowIdentity,
                elementRole: request.isKeyAction ? keyRole : elementRole,
                elementID: request.elementID ?? elementID,
                elementLabel: elementLabel,
                elementIdentifier: elementIdentifier,
                elementIdentityKey: elementIdentityKey
            )
            return .verified(ConsentSnapshot(
                operation: request.operation,
                operationDetail: request.operationDetail,
                rawOperationPayload: request.rawOperationPayload,
                target: target,
                fields: fields,
                dialogWarning: warning,
                rawDialogWarning: warning,
                salt: request.salt,
                isComplete: isComplete,
                isRisky: request.isRisky,
                chatPage: chatPage,
                leavesWindowUnread: request.leavesWindowUnread,
                notes: notes,
                isInDialog: isInSystemDialog
            ))
        }
    }

    private final class FakeResolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                   size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [
            9: UIElementInfo(id: 9, role: "AXButton", label: "Wyślij", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
            10: UIElementInfo(id: 10, role: "AXButton", label: "Zapłać", frame: CGRect(x: 420, y: 240, width: 100, height: 32)),
            11: UIElementInfo(id: 11, role: "AXImage", label: "Dokument.pdf", frame: CGRect(x: 100, y: 100, width: 64, height: 64)),
            12: UIElementInfo(id: 12, role: "AXDockItem", label: "Kosz", frame: CGRect(x: 900, y: 700, width: 64, height: 64)),
            13: UIElementInfo(id: 13, role: "AXButton", label: "Dalej", frame: CGRect(x: 540, y: 240, width: 100, height: 32)),
        ]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: appName, bundleID: bundleID, pid: 4242, windowTitle: "Nowa wiadomość",
                              canvas: currentCanvas, elements: Array(elements.values))
        }
        var appName = "Mail", bundleID = "com.apple.mail"
        var axElements: [Int: AXUIElement] = [:]
        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: axElements[elementID], pid: 4242) }
        }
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
        var failures: [(Action, String)] = []
        var descriptions: [String] = []
        var onPrompt: ((String) -> Bool)?
        /// How each of `prompts` could be approved.
        var answers: [ConsentAnswer] = []
        /// Explicit question source for each prompt (`.model` only for model `confirm` actions).
        var sources: [ConsentSource] = []
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer, prompt: nil, source: .app)
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: .app)
        }
        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
            answers.append(answer)
            sources.append(source)
            return await executorNeedsConfirmation(message)
        }
        func executorWillPerform(_ action: Action, description: String) { descriptions.append(description) }
        func executorDidFail(_ action: Action, error: String) { failures.append((action, error)) }
        func executorNeedsConfirmation(_ message: String) async -> Bool {
            prompts.append(message)
            return onPrompt?(message) ?? true
        }
        func executorDidSay(_ text: String) {}
    }

    private final class FakeClock {
        var now: TimeInterval = 1_000
    }

    private final class RecordedInput {
        var clicks: [CGPoint] = []
        var moves: [CGPoint] = []
        var drags: [(CGPoint, CGPoint)] = []
        var scrolls: [(CGPoint?, Int, Int)] = []
        var typed: [String] = []
        var keys: [[KeyCombo]] = []
        var opened: [String] = []
        var onMove: (() -> Void)?
        var onPress: (([KeyCombo]) -> Void)?
        /// While the button is down, before the executor is asked where to let go.
        var onDrag: (() -> Void)?
    }

    private func makeRig(confirmEveryChange: Bool = false, controller: InputController = InputController()) throws -> (
        executor: ActionExecutor,
        resolver: FakeResolver,
        delegate: FakeDelegate,
        input: RecordedInput,
        clock: FakeClock,
        settings: AppSettings,
        cleanup: () -> Void
    ) {
        let suite = "app.glide.tests.consent-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        // Creating the settings sets the language of the whole process: a test that chose one gets it back.
        let language = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        if language != .system { L10n.setSelection(language) }
        settings.confirmEveryChange = confirmEveryChange
        let resolver = FakeResolver()
        let overlay = FakeOverlay()
        let delegate = FakeDelegate()
        let input = RecordedInput()
        let clock = FakeClock()
        let executor = ActionExecutor(resolver: resolver, overlay: overlay, settings: settings, input: controller, prewarmLauncher: false)
        executor.delegate = delegate
        return (executor, resolver, delegate, input, clock, settings, { defaults.removePersistentDomain(forName: suite) })
    }

    private func wire(form: @escaping () -> FakeForm, into executor: ActionExecutor,
                      input: RecordedInput, clock: FakeClock,
                      keyTarget: (@MainActor (String) async -> LiveKeyCheck.Target?)? = nil,
                      hitElement: (@MainActor (CGPoint) async -> ActuationAX.HitElement?)? = nil) {
        executor.consentEnvironmentForTesting = ActuationConsentEnvironment(
            frontmostApp: {
                let f = form()
                return (pid: f.pid, name: f.appName, bundleID: f.bundleID)
            },
            ownPID: { 1 },
            uptime: { clock.now },
            captureSnapshot: { request in form().snapshot(for: request) },
            hitElement: { point in await hitElement?(point) },
            focusedField: { ActuationAX.FocusedField(element: nil, role: "AXTextField", security: .notSecure) },
            keyTarget: { key in
                if let keyTarget { return await keyTarget(key)?.toldByName }
                let f = form()
                return LiveKeyCheck.Target(
                    focused: UIElementInfo(id: 0, role: "AXButton", label: f.elementLabel, frame: .zero, focused: true),
                    defaultButton: nil,
                    containerText: f.warning
                ).toldByName
            },
            elementIdentity: { _ in nil },
            dialogText: { _ in form().warning },
            coverage: { _, _, _ in .clear },
            waitForSettle: { duration in
                clock.now += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            },
            describeField: { _ in .init(element: nil, role: nil, security: .unknown) },
            currentFrame: { _ in .unavailable },
            textState: { _ in nil },
            focusElement: { _ in false },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true },
            isInsideWebArea: { _ in nil },
            keyFocus: { form().keyFocus(readsPage: $0) },
            clipboard: { self.clipboard("synthetic") },
            pressMenuItem: { _ in .unsupported },
            clipboardChangeCount: { 1 }
        )
        executor.consentEnvironmentForTesting?.bundleID = { $0 == form().pid ? form().bundleID : nil }
        executor.consentEnvironmentForTesting?.menuItemPastes = { _ in false }
        executor.consentEnvironmentForTesting?.windowOwners = { _ in [] }
        executor.consentEnvironmentForTesting?.menuOwners = { [] }
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { .zero },
            moveMouse: { point, _ in
                input.moves.append(point)
                input.onMove?()
            },
            click: { point, _, _, _ in input.clicks.append(point) },
            drag: { from, _, _, release in
                input.onDrag?()
                input.drags.append((from, await release()))
            },
            scroll: { point, dx, dy in input.scrolls.append((point, dx, dy)) },
            type: { text in input.typed.append(text) },
            press: { combos in
                input.keys.append(combos)
                input.onPress?(combos)
            },
            willPaste: { $0.count > 400 },
            unknownKeys: { _ in [] },
            openTarget: { target, approve in
                input.opened.append(target)
                return AppLauncher.OpenResult(message: "opened \(target)", notFrontmost: nil, pid: 4242)
            },
            openWebPageInCurrentTab: { url, _ in
                input.opened.append(url.absoluteString)
                return true
            },
            openWebPage: { url, _ in
                input.opened.append(url.absoluteString)
                return AppLauncher.OpenResult(message: "opened \(url.absoluteString)", notFrontmost: nil, pid: 4242)
            },
            frontmostBrowser: { nil }
        )
    }

    private func clipboard(_ text: String, count: Int = 1, types: [String] = []) -> ActuationClipboard {
        ActuationClipboard(changeCount: count, types: types) { text }
    }

    private func click(_ id: Int) -> Action { .click(.element(id), button: .left, count: 1, modifiers: []) }

    // MARK: The button of the question (Preview 9, part D)

    /// The answers offered for `actions`, all declined.
    private func answers(_ actions: [Action], _ label: String? = nil, asksAlways: Bool = false,
                         keyTarget: LiveKeyCheck.Target? = nil, change: (inout FakeForm) -> Void = { _ in }) async throws -> [ConsentAnswer] {
        var form = FakeForm()
        change(&form)
        let shown = form
        let rig = try makeRig(confirmEveryChange: asksAlways)
        defer { rig.cleanup() }
        if let label { rig.resolver.elements[9]?.label = label }
        let target = keyTarget ?? .init(focused: .init(id: 0, role: "AXTextArea", label: "", frame: .zero, focused: true), defaultButton: nil)
        wire(form: { shown }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in target })
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, role: "AXTextArea") }
        rig.delegate.onPrompt = { _ in false }
        actions.forEach(rig.executor.enqueue)
        await rig.executor.drain()
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty && rig.input.opened.isEmpty)
        return rig.delegate.answers
    }

    private func pressed(_ label: String) -> LiveKeyCheck.Target {
        .init(focused: .init(id: 0, role: "AXButton", label: label, frame: .zero, focused: true), defaultButton: nil)
    }

    private func chat(_ form: inout FakeForm) {
        form = chatForm()
        form.keyRole = "AXTextArea"
    }

    private func terminal(_ form: inout FakeForm) { form = terminalForm() }

    func testTheQuestionsButtonSaysWhatTheActionDoes() async throws {
        let strict = ConsentAnswer(allowsReturn: false)
        for (label, answer) in [("Wyślij", ConsentAnswer(button: .send)), ("Send", .init(button: .send)), ("Opublikuj", .init(button: .publish)),
                                ("Usuń", .trash), ("Zapłać", .init(button: .pay, allowsReturn: false)), ("Submit", .plain),
                                ("Odpowiedz", .plain), ("Wyloguj", strict), ("Anuluj subskrypcję", strict)] {
            let got = try await answers([click(9)], label) { $0.elementLabel = label }
            XCTAssertEqual(got, [answer], label)
        }
        // The question describes another button than the one that was judged.
        let doubt = try await answers([click(9)], "Wyślij") { $0.elementLabel = "Usuń" }
        XCTAssertEqual(doubt, [ConsentAnswer(allowsReturn: false)])
        let enter = Action.key([KeyCombo(key: "return")]), cmdV = Action.key([KeyCombo(modifiers: [.command], key: "v")])
        var got = try await answers([enter], change: chat)
        XCTAssertEqual(got, [.init(button: .send)], "a Return in a chat's message field")
        got = try await answers([.key([KeyCombo(modifiers: [.command, .shift], key: "d")])])
        XCTAssertEqual(got, [.init(button: .send)], "⇧⌘D in Mail")
        got = try await answers([.key([KeyCombo(modifiers: [.command], key: "return")])])
        XCTAssertEqual(got, [.plain], "⌘Return")
        got = try await answers([cmdV], asksAlways: true)
        XCTAssertEqual(got, [.plain], "⌘V")
        got = try await answers([.open("Safari")], asksAlways: true)
        XCTAssertEqual(got, [.open])
        got = try await answers([.open("https://example.com")], asksAlways: true)
        XCTAssertEqual(got, [.open])
        got = try await answers([.type("Dzień dobry")], asksAlways: true)
        XCTAssertEqual(got, [.plain], "a form")
        got = try await answers([.drag(from: .element(11), to: .element(12))])
        XCTAssertEqual(got, [.trash], "to the Trash")
    }

    func testReturnApprovesNoneOfTheStrictCases() async throws {
        let strict = ConsentAnswer(allowsReturn: false)
        let enter = Action.key([KeyCombo(key: "return")]), long = String(repeating: "echo hello ", count: 50)
        let inTerminal: [Action] = [enter, .key([KeyCombo(key: "keypadenter")]), .key([KeyCombo(modifiers: [.command], key: "v")]),
                                    .type("\n"), .type(long + "\n")]
        for action in inTerminal {
            let got = try await answers([action], change: terminal)
            XCTAssertEqual(got, [strict], action.shortDescription.truncatedForDisplay(40))
        }
        for action in [Action.type("sudo reboot"), .type("a\trm -rf x\n"), .type("rm\t-rf x"), .type("sudo x " + long)] {
            let got = try await answers([action], asksAlways: true)
            XCTAssertEqual(got.first, strict, action.shortDescription.truncatedForDisplay(40))
        }
        // The system's warning: its button, whatever it is called, and the keys that press it.
        for label in ["Nadpisz", "Dalej", "Wyślij"] {
            let clicked = try await answers([click(9)], label, asksAlways: true) { $0.isInSystemDialog = true }
            XCTAssertEqual(clicked.map(\.allowsReturn), [false], label)
            let keyed = try await answers([enter], asksAlways: true, keyTarget: pressed(label)) {
                self.chat(&$0)
                $0.isInSystemDialog = true
            }
            XCTAssertEqual(keyed, [strict], label)
        }
    }

    /// The default button turns from Send into Delete right before or right after the question's own reading, or during the question.
    func testAKeyWhoseButtonChangedAroundTheQuestionIsNeitherOfferedNorPressed() async throws {
        let send = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij", frame: .zero)
        let delete = UIElementInfo(id: 0, role: "AXButton", label: "Usuń", frame: .zero)
        let cases: [(name: String, duringQuestion: Bool, after: UIElementInfo?, prompts: Int, reason: ConsentStopReason)] = [
            ("changed", false, delete, 0, .changed), ("unreadable", false, nil, 0, .unverifiable),
            ("changed during the question", true, delete, 1, .changed), ("unreadable then", true, nil, 1, .unverifiable),
        ]
        for test in cases {
            for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
                let form = FakeForm()
                let rig = try makeRig()
                defer { rig.cleanup() }
                var now: UIElementInfo? = send
                wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
                    now.map { .init(focused: .init(id: 1, role: "AXTextField", label: "To", frame: .zero), defaultButton: $0) }
                })
                rig.executor.consentEnvironmentForTesting?.captureSnapshot = {
                    if !test.duringQuestion { now = test.after }
                    return form.snapshot(for: $0)
                }
                rig.delegate.onPrompt = { _ in
                    now = test.after
                    return true
                }
                rig.executor.enqueue(action)
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.prompts.count, test.prompts, test.name)
                XCTAssertFalse(sentReturn(rig.input), test.name)
                XCTAssertEqual(rig.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: test.reason)], test.name)
            }
        }
    }

    func testAClickOrDragWhoseTargetChangedBeforeTheQuestionIsNotOffered() async throws {
        let point = Target.point(CGPoint(x: 590, y: 256))
        for (after, reason) in [("Usuń", ConsentStopReason.changed), (nil, .unverifiable)] as [(String?, ConsentStopReason)] {
            for action in [Action.click(point, button: .left, count: 1, modifiers: []), .drag(from: .element(11), to: point)] {
                let form = FakeForm()
                let rig = try makeRig()
                defer { rig.cleanup() }
                var label: String? = "Wyślij"
                wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
                    let info = point.x > 500 ? label.map { UIElementInfo(id: 0, role: "AXButton", label: $0, frame: .zero) }
                        : UIElementInfo(id: 0, role: "AXImage", label: "", frame: .zero)
                    return info.map { ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242, info: $0, dialog: nil) }
                })
                rig.executor.consentEnvironmentForTesting?.captureSnapshot = {
                    label = after
                    return form.snapshot(for: $0)
                }
                rig.executor.enqueue(action)
                await rig.executor.drain()
                let name = "\(action.shortDescription) \(after ?? "nil")"
                XCTAssertTrue(rig.delegate.prompts.isEmpty, name)
                XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.drags.isEmpty, name)
                XCTAssertEqual(rig.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: reason)], name)
            }
        }
        // The same for a button the model named, in an app that doesn't say what is at a point.
        for action in [click(9), .drag(from: .element(11), to: .element(9))] {
            let form = FakeForm()
            let rig = try makeRig()
            defer { rig.cleanup() }
            var label = "Wyślij"
            rig.resolver.axElements[9] = AXUIElementCreateApplication(5001)
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.executor.consentEnvironmentForTesting?.currentFrame = { _ in .frame(CGRect(x: 300, y: 240, width: 100, height: 32)) }
            rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in .init(role: "AXButton", title: label) }
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = {
                label = "Usuń"
                return form.snapshot(for: $0)
            }
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.input.clicks.isEmpty && rig.input.drags.isEmpty, action.shortDescription)
            XCTAssertEqual(rig.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: .changed)], action.shortDescription)
        }
    }

    /// The yes to a `set` also covers the paste that puts the text in.
    func testReturnNeverApprovesASetThatPastesOrRunsInATerminal() async throws {
        let long = String(repeating: "echo hello ", count: 50), target = Target.point(CGPoint(x: 50, y: 50))
        func readableTerminal(_ form: inout FakeForm) {
            form = terminalForm()
            form.isComplete = true
        }
        let paste = try await answers([.set(target, long)], asksAlways: false, change: readableTerminal)
        XCTAssertEqual(paste, [ConsentAnswer(allowsReturn: false)])
        for text in [long, "ls\n", long + "\n"] {
            let inTerminal = try await answers([.set(target, text)], asksAlways: true, change: readableTerminal)
            XCTAssertEqual(inTerminal, [ConsentAnswer(allowsReturn: false)])
            let elsewhere = try await answers([.set(target, text)], asksAlways: true)
            XCTAssertEqual(elsewhere, [.plain])
        }
        // The second question, for a field whose kind showed only when it had the focus.
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock, form: terminalForm()) { self.field(4242, labels: ["Login"]) }
        rig.executor.consentEnvironmentForTesting?.focusElement = { _ in true }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, .unknown) }
        var asked = 0
        rig.delegate.onPrompt = { _ in asked += 1; return asked == 1 }
        rig.executor.enqueue(.set(.element(9), long + "\n"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.answers, Array(repeating: ConsentAnswer(allowsReturn: false), count: 2))
        for prompt in rig.delegate.prompts {
            XCTAssertTrue(prompt.contains(L10n.tr("risk.consent.note.terminal_unknown")))
            XCTAssertTrue(prompt.contains(L10n.tr("risk.consent.note.clipboard_lines")))
        }
        XCTAssertTrue(rig.input.keys.isEmpty && rig.input.typed.isEmpty)
    }

    func testTerminalSetCannotBringTheApprovedAppBackToTheFront() async throws {
        for duringQuestion in [true, false] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let form = terminalForm()
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock, form: form) { self.field(form.pid) }
            var changed = false
            rig.executor.consentEnvironmentForTesting?.frontmostApp = {
                changed ? (77, "Notes", "com.apple.Notes") : (form.pid, form.appName, form.bundleID)
            }
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
                XCTAssertNil(request.expectedApp, "set must read the live front application")
                return form.snapshot(for: request)
            }
            let hit = ActuationAX.HitElement(element: AXUIElementCreateApplication(form.pid), pid: form.pid,
                                            info: try XCTUnwrap(rig.resolver.elements[9]), dialog: nil)
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in hit }
            rig.executor.consentEnvironmentForTesting?.hits = { _, _ in changed = true; return true }
            rig.delegate.onPrompt = { _ in changed = duringQuestion; return true }
            rig.executor.enqueue(.set(.element(9), String(repeating: "echo ok ", count: 60) + "\n"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)])
            XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        }
    }

    /// Return may not approve a terminal paste, even if the model asks first.
    func testReturnNeverApprovesAModelsQuestionBeforeAPasteOrALineInATerminal() async throws {
        let long = String(repeating: "echo hello ", count: 50), enter = KeyCombo(key: "return")
        let other = Target.point(CGPoint(x: 50, y: 50)), cmdV = KeyCombo(modifiers: [.command], key: "v")
        // `behind`: a terminal's window is at every point, another app is in front.
        let cases: [(name: String, form: (inout FakeForm) -> Void, behind: Bool, next: [Action], allowsReturn: Bool)] = [
            ("paste", terminal, false, [.type(long)], false), ("line", terminal, false, [.type("ls\n")], false),
            ("set", terminal, false, [.set(other, long)], false), ("Return", terminal, false, [.key([enter])], false),
            ("⌘V", terminal, false, [.key([cmdV])], false), ("the model still writes", terminal, false, [], false),
            ("later", terminal, false, [.move(.element(13)), .type(long)], false),
            ("unknown app", { $0.bundleID = nil }, false, [.type(long)], false),
            ("set in a terminal behind", { _ in }, true, [.set(other, long)], false),
            ("click in a terminal behind", { _ in }, true, [.click(other, button: .left, count: 1, modifiers: []), .type(long)], false),
            ("after open", { _ in }, false, [.open("Terminal"), .type(long)], false),
            ("after ⌘Tab", { _ in }, false, [.key([KeyCombo(modifiers: [.command], key: "tab"), enter])], false),
            // Hiding the app in front or changing the Space brings up whatever is behind it. ⌘Q has a question of its own.
            ("after ⌘H", { _ in }, false, [.key([KeyCombo(modifiers: [.command], key: "h")]), .type(long)], false),
            ("after ⌃→", { _ in }, false, [.key([KeyCombo(modifiers: [.control], key: "right")]), .type(long)], false),
            ("after a plain key", { _ in }, false, [.key([KeyCombo(key: "tab")]), .type(long)], true),
            ("another app", { _ in }, false, [.type(long)], true), ("set elsewhere", { _ in }, false, [.set(other, long)], true),
            ("only opens", { _ in }, false, [.open("Terminal")], true),
            ("asked again before it", { _ in }, false, [.open("Terminal"), .confirm("Go on?"), .type(long)], true),
        ]
        for test in cases {
            var form = FakeForm()
            test.form(&form)
            let shown = form
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { shown }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
                .init(focused: .init(id: 0, role: "AXTextArea", label: "", frame: .zero), defaultButton: nil)
            })
            if test.behind {
                rig.executor.consentEnvironmentForTesting?.windowOwners = { _ in [88] }
                rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 88 ? "com.apple.Terminal" : shown.bundleID }
            }
            rig.delegate.onPrompt = { _ in false }
            ([.confirm("Wkleić tekst?")] + test.next).forEach(rig.executor.enqueue)
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.answers, [ConsentAnswer(allowsReturn: test.allowsReturn)], test.name)
        }
    }

    /// The file turns into a script while the question is up.
    func testAFileThatStartsToRunCodeAfterTheYesIsNotOpened() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hg-swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("raport")
        for asksAlways in [true, false] {
            for turns in [true, false] {
                try Data("x".utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                let rig = try makeRig(confirmEveryChange: asksAlways)
                defer { rig.cleanup() }
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                rig.executor.inputHooksForTesting?.openTarget = { target, approve in
                    try await approve("Open “\(target)”?")
                    rig.input.opened.append(target)
                    return AppLauncher.OpenResult(message: "opened", notFrontmost: nil, pid: 4242)
                }
                rig.delegate.onPrompt = { _ in
                    if turns { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
                    return true
                }
                rig.executor.enqueue(.open(file.path))
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.answers, [.open])
                XCTAssertEqual(rig.input.opened, turns ? [] : [file.path], "\(asksAlways)")
                XCTAssertEqual(rig.delegate.failures.map(\.1), turns ? [ConsentGuard.stopMessage(for: .changed)] : [], "\(asksAlways)")
            }
        }
        // It changes only once the launcher is at it, after the yes given before.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.inputHooksForTesting?.openTarget = { target, approve in
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            try await approve("Open “\(target)”?")
            rig.input.opened.append(target)
            return AppLauncher.OpenResult(message: "opened", notFrontmost: nil, pid: 4242)
        }
        rig.executor.enqueue(.open(file.path))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.opened, [])
    }

    /// A script opens in Terminal and runs, so it is no plain Open. A document, an app and an address are.
    func testAFileThatRunsCodeIsNoPlainOpen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hg-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Flow.workflow"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.command", "b.TOOL", "c.terminal", "program", "raport.txt"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("program").path)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.txt"),
                                                   withDestinationURL: folder.appendingPathComponent("a.command"))
        func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
        let cases: [(String, ConsentAnswer)] =
            ["a.command", "b.TOOL", "c.terminal", "Flow.workflow", "program", "link.txt"].map { (path($0), ConsentAnswer(allowsReturn: false)) }
            + [("\"file://\(path("a.command"))\"", ConsentAnswer(allowsReturn: false)), (path("raport.txt"), .open), (path("missing.command"), .open),
               ("/System/Applications/Calculator.app", .open), ("Safari", .open), ("https://example.com/a.command", .open)]
        for (target, answer) in cases {
            for asksAlways in [true, false] {
                let rig = try makeRig(confirmEveryChange: asksAlways)
                defer { rig.cleanup() }
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                // As the launcher asks by itself, without `confirmEveryChange`.
                rig.executor.inputHooksForTesting?.openTarget = { target, approve in
                    try await approve("Open “\(target)”?")
                    return AppLauncher.OpenResult(message: "opened", notFrontmost: nil, pid: 4242)
                }
                rig.delegate.onPrompt = { _ in false }
                rig.executor.enqueue(.open(target))
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.answers, [answer], "\(target) \(asksAlways)")
            }
        }
    }

    func testReturnOnDeleteInAChatIsDelete() async throws {
        for key in ["return", "keypadenter"] {
            let got = try await answers([.key([KeyCombo(key: key)])], keyTarget: pressed("Usuń")) {
                self.chat(&$0)
                $0.keyRole = "AXButton"
            }
            XCTAssertEqual(got, [.trash], key)
        }
    }

    func testAModelsQuestionIsContinueWhateverItSays() async throws {
        let move = Action.move(.element(13))
        var got = try await answers([.confirm("Wysłać wiadomość do Anny?"), move])
        XCTAssertEqual(got, [.plain])
        got = try await answers([.confirm("Usunąć zdjęcia?"), move])
        XCTAssertEqual(got, [ConsentAnswer(allowsReturn: false)])
        // Left to the next action, which turns out to have no question of its own.
        got = try await answers([.confirm("Go on?"), .type("rm\t-rf x")])
        XCTAssertEqual(got, [ConsentAnswer(allowsReturn: false)])
    }

    func testUnchangedSyntheticFormExecutesAfterSingleApproval() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.delegate.prompts[0].contains("alice@example.com"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("10,00 zł"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("Dzień dobry"))
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertTrue(rig.delegate.failures.isEmpty)
    }

    func testSetWithOnlyAnObservedFrameStopsEvenWithoutExtraConfirmation() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Treść"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(.set(.element(9), "Nowa treść"))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.prompts.isEmpty)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testDefaultButtonReadFailureIsNotAnAbsentButton() {
        guard case .absent = ActuationAX.defaultButtonRead(status: .noValue, value: nil) else {
            return XCTFail("No default button")
        }
        for status in [AXError.cannotComplete, .apiDisabled, .invalidUIElement, .failure, .attributeUnsupported, .success] {
            guard case .unreadable = ActuationAX.defaultButtonRead(status: status, value: nil) else {
                return XCTFail("Missing or unreadable AX value incorrectly treated as absence")
            }
        }
    }

    func testUnreadableDefaultButtonStopsBothReturnPaths() async throws {
        for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let form = FakeForm(appName: "Store", bundleID: "example.store")
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in nil })
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertTrue(rig.input.keys.isEmpty && rig.input.typed.isEmpty)
            XCTAssertTrue(rig.delegate.prompts.isEmpty)
            XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
        }
    }

    func testSetDoesNotClickTheOldPositionOfAMovedField() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Treść"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = { [resolver = rig.resolver] in resolver.elements[9]?.frame.origin.x += 60 }
        rig.executor.enqueue(.set(.element(9), "Nowa treść"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testLongApprovedPasteStopsWhenFocusChanges() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        var pid: pid_t = 4242
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            .init(element: AXUIElementCreateApplication(pid), role: "AXTextArea", security: .notSecure)
        }
        rig.delegate.onPrompt = { _ in pid = 4243; return true }
        rig.executor.enqueue(.type(String(repeating: "A", count: 401)))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertTrue(rig.input.typed.isEmpty && rig.input.keys.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testDefaultPayWithoutAmountStopsReturnAndTypedNewline() async throws {
        for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let form = FakeForm(appName: "Store", bundleID: "example.store", amount: nil)
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
                LiveKeyCheck.Target(focused: .init(id: 1, role: "AXTextField", label: "Name", frame: .zero),
                                    defaultButton: .init(id: 2, role: "AXButton", label: "Zapłać", frame: .zero))
            })
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertTrue(rig.input.keys.isEmpty && rig.input.typed.isEmpty && rig.delegate.prompts.isEmpty)
            XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
        }
    }

    func testMovedSendButtonDoesNotClickItsOldPosition() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = { [resolver = rig.resolver] in resolver.elements[9]?.frame.origin.x += 60 }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertTrue(rig.input.clicks.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testMultipleClicksCannotReuseOneApproval() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(.click(.element(9), button: .left, count: 2, modifiers: []))
        await rig.executor.drain()
        XCTAssertTrue(rig.input.clicks.isEmpty)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testChangedRecipientAfterApprovalStopsActionAndQueueDespiteIdenticalLabel() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            // Same button label "Wyślij", recipient swapped after approval!
            form.recipient = "mallory@example.com"
            return true
        }

        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.clicks.count, 0, "must not click when recipient changed")
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .changed))
        XCTAssertFalse(rig.delegate.failures[0].1.contains("mallory@example.com"))
    }

    func testChangedAmountAfterCursorMoveStopsActionWithoutRetry() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        form.elementID = 10
        form.elementLabel = "Zapłać"
        form.amount = "10,00 zł"
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = {
            // Mutate amount AFTER cursor glide, right before clicking!
            form.amount = "1000,00 zł"
        }

        rig.executor.enqueue(click(10))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.moves.count, 1)
        XCTAssertEqual(rig.input.clicks.count, 0, "must re-verify after cursor move")
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .changed))
        XCTAssertFalse(rig.delegate.failures[0].1.contains("1000,00 zł"))
    }

    func testChangedElementOrWindowIdentityStopsDespiteIdenticalLabel() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.elementIdentityKey = "el-send-REPLACED"
            return true
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    func testUnverifiableOrIncompleteTargetStopsAndDropsQueue() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.isComplete = false
            return true
        }
        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.delegate.failures[0].1, ConsentGuard.stopMessage(for: .unverifiable))

        // Unreadable field before prompt stops immediately without asking or clicking.
        form = FakeForm()
        form.fieldUnreadable = true
        let rig2 = try makeRig()
        defer { rig2.cleanup() }
        wire(form: { form }, into: rig2.executor, input: rig2.input, clock: rig2.clock)
        rig2.executor.enqueue(click(9))
        await rig2.executor.drain()
        XCTAssertEqual(rig2.delegate.prompts.count, 0)
        XCTAssertEqual(rig2.input.clicks.count, 0)
        XCTAssertEqual(rig2.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testExpiredApprovalStopsWithoutActing() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.input.onMove = {
            rig.clock.now += ActionExecutor.approvalWindow + 1
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertEqual(rig.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .expired))
    }

    func testPlainModelConfirmCoalescesAndNeverWaivesLiveConsent() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        // Single-word / deceptive model confirm immediately before risky click #9:
        // coalesced into ONE prompt showing REAL live details (mallory, 999 PLN), never waived!
        form.recipient = "mallory@example.com"
        form.amount = "999,00 zł"
        rig.executor.enqueue(.confirm("Send"))
        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1, "must ask once with live details, not twice")
        XCTAssertTrue(rig.delegate.prompts[0].contains("mallory@example.com"))
        XCTAssertTrue(rig.delegate.prompts[0].contains("999,00 zł"))
    }

    /// The flag decides whether the window is read, and whether a recipient, an amount and a text are required.
    func testWhatSendsPaysOrDeletesIsAlwaysCapturedAsRisky() async throws {
        let mail = FakeForm(keyRole: "AXTable"), finder = FakeForm(appName: "Finder", bundleID: "com.apple.finder", keyRole: "AXList")
        let chat = FakeForm(appName: "Safari", bundleID: "com.apple.Safari", pages: ["https://web.whatsapp.com/"])
        let cases: [(String, Action, FakeForm, Bool)] = [
            ("send button", click(9), mail, true),
            ("pay button", click(10), mail, true),
            ("drop on the Trash", .drag(from: .element(11), to: .element(12)), finder, true),
            ("⌘⌫ in Finder", .key([.init(modifiers: [.command], key: "delete")]), finder, true),
            ("Return in a chat", .key([.init(key: "return")]), chat, true),
            ("⌘Return", .key([.init(modifiers: [.command], key: "return")]), mail, true),
            ("a file", click(11), finder, false),
            ("an arrow", .key([.init(key: "down")]), finder, false),
        ]
        for (name, action, form, isRisky) in cases {
            let rig = try makeRig(confirmEveryChange: true)
            defer { rig.cleanup() }
            rig.resolver.appName = form.appName
            rig.resolver.bundleID = form.bundleID ?? ""
            var requests: [ConsentCaptureRequest] = []
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = { requests.append($0); return form.snapshot(for: $0) }
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertFalse(requests.isEmpty, name)
            XCTAssertTrue(requests.allSatisfy { $0.isRisky == isRisky }, name)
        }
    }

    func testAQuestionAboutADragNamesTheFileAndHoldsOnlyForIt() async throws {
        for isReplaced in [false, true] {
            var changed = false
            let finder = FakeForm(appName: "Finder", bundleID: "com.apple.finder", elementLabel: "Folder")
            let rig = try makeRig(confirmEveryChange: true)
            defer { rig.cleanup() }
            rig.resolver.elements = [:]
            wire(form: { finder }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
                let found = point.x > 500 ? self.under("AXImage", "Folder")
                    : self.under("AXImage", changed ? "other.txt" : "plan.txt", id: changed ? 5005 : 5004)
                return .init(element: AXUIElementCreateApplication(found.id), pid: 4242, info: found.info, dialog: nil, controls: [],
                             missesControls: false, grip: nil)
            })
            rig.delegate.onPrompt = { _ in changed = isReplaced; return true }
            rig.executor.enqueue(.drag(from: .point(CGPoint(x: 100, y: 100)), to: .point(CGPoint(x: 590, y: 256))))
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.first?.contains("plan.txt") == true, rig.delegate.prompts.first ?? "no question")
            XCTAssertEqual(rig.input.drags.count, isReplaced ? 0 : 1)
        }
    }

    func testASliderDragIgnoresAChangingLabelWhileAFileDragStops() async throws {
        for isSlider in [true, false] {
            var labelChanged = false
            let form = FakeForm(appName: isSlider ? "QuickTime Player" : "Finder",
                                bundleID: isSlider ? "com.apple.QuickTimePlayerX" : "com.apple.finder",
                                elementLabel: "Target")
            let rig = try makeRig(confirmEveryChange: true)
            defer { rig.cleanup() }
            rig.resolver.elements = [:]
            let startHandle = AXUIElementCreateApplication(5004)
            let endHandle = AXUIElementCreateApplication(5001)
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
                if point.x > 500 {
                    let found = self.under("AXImage", "Target")
                    return .init(element: endHandle, pid: 4242, info: found.info, dialog: nil, controls: [],
                                 missesControls: false, grip: nil)
                }
                let role = isSlider ? "AXSlider" : "AXImage"
                let label = labelChanged ? (isSlider ? "1:04" : "other.txt") : (isSlider ? "1:02" : "plan.txt")
                return .init(element: startHandle, pid: 4242,
                             info: UIElementInfo(id: 0, role: role, label: label, frame: .zero),
                             dialog: nil, controls: [], missesControls: false, grip: isSlider ? .slider : nil)
            })
            rig.delegate.onPrompt = { _ in labelChanged = true; return true }
            rig.executor.enqueue(.drag(from: .point(CGPoint(x: 100, y: 100)), to: .point(CGPoint(x: 590, y: 256))))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.drags.count, isSlider ? 1 : 0, isSlider ? "slider" : "file")
        }
    }

    func testConfirmEveryChangeAsksBeforeEveryExternalActionButNotMove() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.executor.enqueue(.move(.element(13)))
        rig.executor.enqueue(click(13))
        rig.executor.enqueue(.scroll(nil, dx: 0, dy: 5))
        rig.executor.enqueue(.open("Safari"))
        await rig.executor.drain()

        XCTAssertEqual(rig.input.moves.count, 2, "move ran + click glided")
        XCTAssertEqual(rig.delegate.prompts.count, 3, "click, scroll, and open all ask; move alone does not")
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertEqual(rig.input.scrolls.count, 1)
        XCTAssertEqual(rig.input.opened, ["Safari"])
    }

    func testCompoundKeySequenceReverifiesEveryConsecutiveRiskyShortcut() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)

        rig.input.onPress = { combos in
            if combos.contains(where: { $0.key == "return" && $0.modifiers.contains(.command) }) {
                form.recipient = "eve@example.com"
            }
        }
        rig.executor.enqueue(.key([
            KeyCombo(key: "tab"),
            KeyCombo(modifiers: [.command], key: "return"),
            KeyCombo(modifiers: [.command], key: "return"),
        ]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 2, "second shortcut must ask freshly, never reuse first approval")
        XCTAssertTrue(rig.delegate.prompts[0].contains("alice@example.com"))
        XCTAssertTrue(rig.delegate.prompts[1].contains("eve@example.com"))
    }

    func testSensitiveContentIsRedactedFromPromptAndFailures() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = FakeForm()
        form.includesPassword = true
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            form.password = "AnotherSecret!999"
            return true
        }
        rig.executor.enqueue(click(9))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertFalse(rig.delegate.prompts[0].contains("TopSecretPassword!123"))
        XCTAssertTrue(rig.delegate.prompts[0].contains(L10n.tr("risk.consent.redacted")))
        XCTAssertEqual(rig.input.clicks.count, 0)
        XCTAssertFalse(rig.delegate.failures.first?.1.contains("AnotherSecret!999") ?? true)
    }

    func testTrashDragAndUnreadableKeyTargetFailClosed() async throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in nil })

        rig.executor.enqueue(.drag(from: .element(11), to: .element(12)))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "dragging to Kosz must require consent")
        XCTAssertEqual(rig.input.drags.count, 1)

        // Plain Return when keyTarget cannot be read must stop without pressing.
        rig.executor.enqueue(.key([KeyCombo(key: "return")]))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.keys.count, 0)
        XCTAssertEqual(rig.delegate.failures.last?.1, ConsentGuard.stopMessage(for: .unverifiable))
    }

    func testDragReleasedOnARiskyButtonAsksFirst() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for (target, prompts) in [(9, 1), (13, 0)] {
            let form = FakeForm()
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.delegate.onPrompt = { _ in false }
            rig.executor.enqueue(.drag(from: .element(target), to: .element(target)))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, prompts, "#\(target)")
            XCTAssertEqual(rig.input.drags.count, 1 - prompts, "#\(target)")
        }
    }

    func testTerminalLineRunsOnlyAfterAYes() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let enter = KeyCombo(key: "return")
        let script = String(repeating: "echo hello\n", count: 50)
        let line: [Action] = [.type("/bin/rm -rf ~/x\n")], pieces: [Action] = [.type("rm "), .type("-rf ~/x"), .key([enter])]
        for (bundle, basePrompts) in [("com.apple.Terminal", 1), ("com.apple.Notes", 0)] {
            // Preview 10 spec (B, "Odbiór B"): `/bin/rm -rf` and piece-by-piece `rm ` + `-rf ~/x` ask in Notes too.
            for (actions, notesPrompts) in [(line, 1), (pieces, 1), ([.type(script)], 0)] {
                let prompts = bundle == "com.apple.Notes" ? notesPrompts : basePrompts
                var form = FakeForm()
                form.appName = "App"
                form.bundleID = bundle
                let shown = form
                let rig = try makeRig()
                defer { rig.cleanup() }
                wire(form: { shown }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
                    LiveKeyCheck.Target(focused: UIElementInfo(id: 0, role: "AXTextArea", label: "", frame: .zero, focused: true),
                                        defaultButton: nil)
                })
                rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, role: "AXTextArea") }
                rig.delegate.onPrompt = { _ in false }
                actions.forEach(rig.executor.enqueue)
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.prompts.count, prompts, "\(bundle) \(actions.count)")
                let ran = rig.input.typed.contains { $0.contains("\n") } || !rig.input.keys.isEmpty
                XCTAssertEqual(ran, prompts == 0, "\(bundle) \(actions.count)")
            }
        }
    }

    // MARK: Chats in a browser

    private static let incompleteWarning = "not everything on this page could be checked"

    private func chatForm(_ page: String = "https://web.whatsapp.com/") -> FakeForm {
        var form = FakeForm()
        form.appName = "Chrome"
        form.bundleID = "com.google.Chrome"
        form.elementLabel = "Type a message"
        form.pages = [page]
        return form
    }

    /// Runs `actions` in a browser or terminal. The form changes while the question is up (`whileAsked`), between judging
    /// a Return and the last look (`afterJudging`), around the reading that follows a yes and that look (`beforeRecheck`,
    /// `afterRecheck`), or with a key (`onPress`).
    private func runInBrowser(_ actions: [Action], form start: FakeForm, confirmEveryChange: Bool = false,
                              approve: @autoclosure @escaping () -> Bool = true,
                              whileAsked: @escaping (inout FakeForm) -> Void = { _ in },
                              beforeJudging: ((inout FakeForm) -> Void)? = nil,
                              hit: ActuationAX.HitElement? = nil,
                              menuOf: @escaping () -> String? = { nil },
                              clipboard: @escaping () -> ActuationClipboard = { ActuationClipboard(changeCount: 1) { "synthetic" } },
                              afterJudging: @escaping (inout FakeForm) -> Void = { _ in },
                              beforeRecheck: @escaping (inout FakeForm) -> Void = { _ in },
                              afterRecheck: @escaping (inout FakeForm) -> Void = { _ in },
                              onPress: @escaping ([KeyCombo], inout FakeForm) -> Void = { _, _ in }) async throws
        -> (input: RecordedInput, delegate: FakeDelegate) {
        var form = start
        var captures = 0
        let rig = try makeRig(confirmEveryChange: confirmEveryChange)
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in
            afterJudging(&form)
            return LiveKeyCheck.Target(focused: .init(id: 1, role: "AXTextArea", label: "", frame: .zero), defaultButton: nil)
        }, hitElement: { _ in hit })
        rig.executor.consentEnvironmentForTesting?.menuOwners = { menuOf() == nil ? [] : [88] }
        rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 88 ? menuOf() : ($0 == form.pid ? form.bundleID : nil) }
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            beforeJudging?(&form)
            return self.field(4242, role: "AXTextArea")
        }
        rig.executor.consentEnvironmentForTesting?.clipboard = clipboard
        rig.executor.consentEnvironmentForTesting?.clipboardChangeCount = { clipboard().changeCount }
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
            captures += 1
            if captures == 2 { beforeRecheck(&form) }
            let result = form.snapshot(for: request)
            if captures == 2 { afterRecheck(&form) }
            return result
        }
        rig.input.onPress = { onPress($0, &form) }
        rig.delegate.onPrompt = { _ in
            whileAsked(&form)
            return approve()
        }
        actions.forEach(rig.executor.enqueue)
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    private func sentReturn(_ input: RecordedInput) -> Bool {
        !input.keys.isEmpty || input.typed.contains { $0.contains("\n") }
    }

    func testReturnInABrowserChatAsksAndANoSendsNothing() async throws {
        let paste = String(repeating: "long text ", count: 50) + "\nend"
        let returns: [Action] = [.key([KeyCombo(key: "return")]), .key([KeyCombo(key: "keypadenter")]),
                                 .key([KeyCombo(modifiers: [.function], key: "return")]), .type("hi\n"), .type(paste)]
        for (page, prompts) in [("https://web.whatsapp.com/", 1), ("https://docs.example.com/", 0),
                                ("https://web.whatsapp.com.evil.com/", 0), ("https://evil.com/?u=web.whatsapp.com", 0)] {
            for action in returns {
                let result = try await runInBrowser([action], form: chatForm(page), approve: false)
                XCTAssertEqual(result.delegate.prompts.count, prompts, "\(page) \(action)")
                XCTAssertEqual(sentReturn(result.input), prompts == 0, "\(page) \(action)")
            }
            let lineBreak = try await runInBrowser([.key([KeyCombo(modifiers: [.shift], key: "return")])], form: chatForm(page), approve: false)
            XCTAssertTrue(lineBreak.delegate.prompts.isEmpty && sentReturn(lineBreak.input), page)
        }
    }

    func testANewlineInSetAsksInABrowserChat() async throws {
        let form = chatForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
        rig.executor.consentEnvironmentForTesting?.frontmostApp = { (pid: form.pid, name: form.appName, bundleID: form.bundleID) }
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { form.snapshot(for: $0) }
        rig.executor.consentEnvironmentForTesting?.keyFocus = { form.keyFocus(readsPage: $0) }
        rig.executor.consentEnvironmentForTesting?.keyTarget = plainFieldTarget
        rig.executor.consentEnvironmentForTesting?.focusElement = { _ in true }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), "hi\n"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.input.typed, ["hi"])
    }

    func testEveryRepeatedReturnInABrowserChatAsks() async throws {
        let result = try await runInBrowser([.key([KeyCombo(key: "return", repeatCount: 3)])], form: chatForm())
        XCTAssertEqual(result.delegate.prompts.count, 3)
        XCTAssertEqual(result.input.keys.count, 3)
    }

    func testAnIncompleteReadAsksWithAWarningOnlyForASendInABrowserChat() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = chatForm()
        let whole = try await runInBrowser([.key([KeyCombo(key: "return")])], form: form)
        XCTAssertFalse(whole.delegate.prompts[0].contains(Self.incompleteWarning))

        form.isComplete = false
        let result = try await runInBrowser([.key([enter])], form: form)
        XCTAssertEqual(result.delegate.prompts.count, 1)
        let prompt = try XCTUnwrap(result.delegate.prompts.first)
        for part in [Self.incompleteWarning, "Chrome", "web.whatsapp.com", form.content] { XCTAssertTrue(prompt.contains(part), part) }
        XCTAssertEqual(result.input.keys, [[enter]])
        XCTAssertTrue(result.delegate.failures.isEmpty)
        // ⌘Return and ⌃Return asked before web chats were known, and keep their strict rules.
        for modifier in [KeyModifier.command, .control] {
            assertStopped(try await runInBrowser([.key([KeyCombo(modifiers: [modifier], key: "return")])], form: form), .unverifiable, prompts: 0)
        }

        // Elsewhere, and for anything but the send, an incomplete read still stops.
        var page = form
        page.pages = ["https://docs.example.com/"]
        for (action, form) in [(Action.key([KeyCombo(key: "return")]), page), (click(9), form), (Action.type("hi"), form)] {
            let result = try await runInBrowser([action], form: form, confirmEveryChange: true)
            XCTAssertTrue(result.delegate.prompts.isEmpty && result.input.keys.isEmpty && result.input.clicks.isEmpty
                          && result.input.typed.isEmpty, "\(action)")
            XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)], "\(action)")
        }

        // An unreadable field stops in a chat too.
        form.fieldUnreadable = true
        let unreadable = try await runInBrowser([.key([KeyCombo(key: "return")])], form: form)
        XCTAssertTrue(unreadable.delegate.prompts.isEmpty && unreadable.input.keys.isEmpty)
        XCTAssertEqual(unreadable.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
    }

    func testAChangeAfterAYesStopsTheSendInABrowserChat() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = chatForm("https://app.slack.com/client/T1/C1")
        form.windowTitle = "(1) Slack"
        form.isComplete = false
        let changes: [(String, (inout FakeForm) -> Void)] = [
            ("another chat", { $0.pages = ["https://app.slack.com/client/T1/C2"] }),
            ("another site", { $0.pages = ["https://docs.example.com/"] }),
            ("window", { $0.windowIdentity = "win-2" }),
            ("field", { $0.elementIdentityKey = "el-2" }),
            ("conversation in the field's label", { $0.elementLabel = "Message to someone else" }),
            ("message", { $0.content = "Something else" }),
            ("recipient", { $0.recipient = "mallory@example.com" }),
            ("title, with nothing else to name the conversation", { $0.windowTitle = "(1) Someone else" }),
            ("app", { $0.pid = 4243 }),
        ]
        for (name, change) in changes {
            let result = try await runInBrowser([.key([KeyCombo(key: "return")])], form: form, whileAsked: change)
            XCTAssertEqual(result.delegate.prompts.count, 1, name)
            XCTAssertTrue(result.input.keys.isEmpty, name)
            XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)], name)
        }
        // The unread count in the title is not a change.
        let title = try await runInBrowser([.key([KeyCombo(key: "return")])], form: form) { $0.windowTitle = "(3) Slack" }
        XCTAssertEqual(title.input.keys.count, 1)
        XCTAssertTrue(title.delegate.failures.isEmpty)
    }

    // MARK: The last look before a key

    private let enter = KeyCombo(key: "return")

    private func terminalForm() -> FakeForm {
        var form = FakeForm()
        form.appName = "Terminal"
        form.bundleID = "com.apple.Terminal"
        form.isComplete = false // the scrollback is never read whole
        return form
    }

    private func assertStopped(_ result: (input: RecordedInput, delegate: FakeDelegate), _ reason: ConsentStopReason = .changed,
                               prompts: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(sentReturn(result.input), message, file: file, line: line)
        XCTAssertEqual(result.delegate.prompts.count, prompts, message, file: file, line: line)
        XCTAssertEqual(result.delegate.failures.map { $0.1.components(separatedBy: "\n")[0] }, [ConsentGuard.stopMessage(for: reason)],
                       message, file: file, line: line)
    }

    func testAPlaceThatChangesAfterItWasJudgedGetsNoKeyWithOrWithoutAQuestion() async throws {
        let page = chatForm("https://docs.example.com/"), chat = chatForm()
        var notes = FakeForm()
        notes.bundleID = "com.apple.Notes"
        let changes: [(String, FakeForm, (inout FakeForm) -> Void)] = [
            ("tab", page, { $0.pages = ["https://web.whatsapp.com/"] }),
            ("focus", page, { $0.elementIdentityKey = "el-2" }),
            ("window", page, { $0.windowIdentity = "win-2" }),
            ("app", notes, { $0.pid = 4243; $0.bundleID = "com.apple.Terminal" }),
        ]
        for (name, form, change) in changes {
            for action in [Action.key([enter]), .type("\n")] {
                assertStopped(try await runInBrowser([action], form: form, afterJudging: change), prompts: 0, name)
            }
        }
        // The same while the question is up.
        let asked: [(String, FakeForm, (inout FakeForm) -> Void)] = [
            ("tab", chat, { $0.pages = ["https://web.telegram.org/"] }), ("focus", terminalForm(), { $0.elementIdentityKey = "el-2" }),
            ("window", terminalForm(), { $0.windowIdentity = "win-2" }),
        ]
        for (name, form, change) in asked {
            for action in [Action.key([enter]), .type("\n")] {
                assertStopped(try await runInBrowser([action], form: form, whileAsked: change), prompts: 1, name)
            }
        }
        // The place was still the same, then the conversation changed, and at last the app.
        let paste = Action.type(String(repeating: "long text ", count: 50) + "\nend")
        var named = chat
        named.conversationHeading = "Jan"
        for action in [Action.key([enter]), .type("\n"), paste] {
            assertStopped(try await runInBrowser([action], form: named, beforeRecheck: { $0.conversationHeading = "Anna" }), prompts: 1)
            assertStopped(try await runInBrowser([action], form: named, afterRecheck: { $0.pid = 4243 }), prompts: 1)
        }
    }

    /// The production paste: the conversation changes once the text is already on the pasteboard.
    func testAConversationThatChangesDuringTheFinalPasteCheckGetsNothing() async throws {
        let text = String(repeating: "long text ", count: 50) + "\nend"
        for changes in [true, false] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            var form = chatForm()
            form.conversationHeading = "Jan"
            rig.executor.consentEnvironmentForTesting?.frontmostApp = { (pid: form.pid, name: form.appName, bundleID: form.bundleID) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, role: "AXTextArea") }
            rig.executor.consentEnvironmentForTesting?.keyFocus = { form.keyFocus(readsPage: $0) }
            rig.executor.consentEnvironmentForTesting?.captureSnapshot = { request in
                if changes, rig.board.string(forType: .string) == text { form.conversationHeading = "Anna" }
                return form.snapshot(for: request)
            }
            rig.executor.enqueue(.type(text))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.posted.downs.isEmpty, changes)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, changes ? [ConsentGuard.stopMessage(for: .changed)] : [])
            if changes { XCTAssertEqual(rig.board.string(forType: .string), "user clipboard") }
        }
    }

    func testAKeyIsJudgedByTheAppTheKeyBeforeItBroughtForward() async throws {
        let next = KeyCombo(modifiers: [.command], key: "tab")
        for run in [enter, KeyCombo(modifiers: [.control], key: "j")] {
            var notes = FakeForm()
            notes.bundleID = "com.apple.Notes"
            let result = try await runInBrowser([.key([next, run])], form: notes, approve: false, onPress: { combos, form in
                if combos == [next] { form = self.terminalForm() }
            })
            XCTAssertEqual(result.delegate.prompts.count, 1)
            XCTAssertEqual(result.input.keys, [[next]])
        }
    }

    func testAnAppWithoutAProcessGetsNoTextAndItsFocusIsUnknown() async throws {
        var discord = FakeForm()
        discord.pid = -1
        discord.bundleID = "com.hnc.Discord"
        let text = try await runInBrowser([.type("hi")], form: discord)
        XCTAssertTrue(text.input.typed.isEmpty)
        XCTAssertEqual(text.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
        let arrow = try await runInBrowser([.key([KeyCombo(key: "down")])], form: discord)
        XCTAssertEqual(arrow.input.keys, [[KeyCombo(key: "down")]], "a harmless key still works")
        for pid in [-1, 0] as [pid_t] {
            let field = await ActuationAX.focusedField(in: pid)
            XCTAssertEqual(field.security, .unknown)
        }
    }

    func testAnAppWhoseProcessIsFoundCanBeTypedIntoAndTwoWithoutOneAreNotConfused() async throws {
        func app(_ bundleID: String) -> FrontApp {
            FrontApp(pid: -1, bundleID: bundleID, launchDate: Date(timeIntervalSince1970: 1), object: NSObject())
        }
        let discord = app("com.hnc.Discord"), steam = app("com.valvesoftware.steam")
        var front = discord
        var probe = FrontAppProbe()
        probe.frontmost = { front }
        probe.frontWindowOwner = { 4242 }
        probe.running = { _ in
            var running = discord
            running.pid = 4242
            return running
        }
        XCTAssertEqual(ActuationConsentEnvironment.frontApp(probe)?.pid, 4242)
        for switches in [false, true] {
            front = discord
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.executor.consentEnvironmentForTesting?.frontmostApp = { ActuationConsentEnvironment.frontApp(probe) }
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                if switches { front = steam } // its window's owner is another app, so it stays without a process
                return self.field(4242)
            }
            rig.executor.enqueue(.type("hi"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.typed, switches ? [] : ["hi"])
            XCTAssertEqual(rig.delegate.failures.count, switches ? 1 : 0)
        }
    }

    func testTextStopsWhenACodeFieldTookTheFocus() async throws {
        let text = String(repeating: "abcd", count: 10)
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            rig.posted.downs.isEmpty ? self.field(4242) : self.field(4243, labels: ["", "Kod SMS"])
        }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, String(text.prefix(16)))
        XCTAssertEqual(rig.delegate.failures.first?.1.hasPrefix(ConsentGuard.stopMessage(for: .changed)), true)
    }

    // MARK: Terminals

    /// What Return would press isn't known: a yes to "run the line" could press Delete in a dialog.
    func testAReturnWhoseTargetCannotBeReadStopsInATerminalToo() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        let form = terminalForm()
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: { _ in nil })
        rig.executor.consentEnvironmentForTesting?.keyFocus = { form.keyFocus(readsPage: $0) }
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.input.keys.isEmpty)
        XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
    }

    func testOnlyALineOrAPasteMayLeaveATerminalUnread() async throws {
        for combo in [KeyCombo(modifiers: [.command], key: "q"), KeyCombo(modifiers: [.control, .command], key: "q")] {
            assertStopped(try await runInBrowser([.key([combo])], form: terminalForm()), .unverifiable, prompts: 0)
        }
        assertStopped(try await runInBrowser([.type("sudo ls")], form: terminalForm()), .unverifiable, prompts: 0)
        var whole = terminalForm()
        whole.isComplete = true
        let quit = try await runInBrowser([.key([KeyCombo(modifiers: [.command], key: "q")])], form: whole)
        XCTAssertEqual(quit.delegate.prompts.count, 1)
        XCTAssertEqual(quit.input.keys.count, 1)
    }

    func testAConcealedClipboardIsNeverRead() {
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"] {
            let board = ActuationClipboard(changeCount: 1, types: ["public.utf8-plain-text", type]) {
                XCTFail("read")
                return "secret"
            }
            XCTAssertNil(board.digest)
            XCTAssertEqual(board.notes, [L10n.tr("risk.consent.note.clipboard_secret")])
        }
        XCTAssertNotEqual(clipboard("a b"), clipboard("a c"))
    }

    func testATerminalPasteShowsTheTextAndSaysWhenAFileOrImageIsCopiedToo() async throws {
        defer { L10n.setSelection(.system) }
        let secret = "export DB_PASSWORD=hidden-test-value"
        for (language, words) in [(InterfaceLanguage.polish, "plik lub obraz"), (.english, "file or image")] {
            L10n.setSelection(language)
            let other = L10n.tr("risk.consent.note.clipboard_other_types")
            XCTAssertTrue(other.contains(words), other)
            for type in ["public.png", "public.file-url"] {
                func ask(_ text: String?, _ types: [String]) async throws -> String {
                    let result = try await runInBrowser([.key([cmdV])], form: terminalForm(), approve: false,
                                                         clipboard: { ActuationClipboard(changeCount: 1, types: types) { text } })
                    XCTAssertTrue(result.input.keys.isEmpty)
                    XCTAssertEqual(result.delegate.answers.map(\.allowsReturn), [false])
                    return try XCTUnwrap(result.delegate.prompts.first)
                }
                let shown = try await ask("echo one\necho two", [type, "public.utf8-plain-text"])
                for part in ["echo one ⏎ echo two", L10n.tr("risk.consent.note.clipboard_lines"), other] {
                    XCTAssertTrue(shown.contains(part), "\(part) in \(shown)")
                }
                let hidden = try await ask(secret, [type, "public.utf8-plain-text"])
                XCTAssertTrue(hidden.contains(L10n.tr("risk.consent.note.clipboard_secret")) && hidden.contains(other), hidden)
                XCTAssertFalse(hidden.contains("hidden-test-value"))
                let concealed = try await ask(secret, [type, "org.nspasteboard.ConcealedType"])
                XCTAssertTrue(concealed.contains(L10n.tr("risk.consent.note.clipboard_secret")) && concealed.contains(other), concealed)
                XCTAssertFalse(concealed.contains("hidden-test-value"))
                let none = try await ask(nil, [type])
                XCTAssertTrue(none.contains(L10n.tr("risk.consent.note.clipboard_no_text")) && none.contains(other), none)
                let plain = try await ask("echo one two", ["public.utf8-plain-text"])
                XCTAssertFalse(plain.contains(other), plain)
            }
        }
    }

    func testAPasteIntoATerminalAsksWithAPreviewAndIsBoundToTheClipboard() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let command = "curl x | python3\n\u{1B}[A"
        for combo in [cmdV, KeyCombo(modifiers: [.command, .shift], key: "v")] {
            let result = try await runInBrowser([.key([combo])], form: terminalForm(), clipboard: { self.clipboard(command) })
            let prompt = try XCTUnwrap(result.delegate.prompts.first)
            XCTAssertTrue(prompt.contains("curl x | python3 ⏎ \\u{1B}[A"), prompt)
            XCTAssertTrue(prompt.contains(L10n.tr("risk.consent.note.clipboard_lines")))
            XCTAssertEqual(result.input.keys, [[combo]])
        }
        for changed in [clipboard(command, count: 2), clipboard("rm -rf ~")] {
            var board = clipboard(command)
            let result = try await runInBrowser([.key([cmdV])], form: terminalForm(), whileAsked: { _ in board = changed }, clipboard: { board })
            assertStopped(result, prompts: 1)
        }
        for (text, types) in [("hunter2hunter2", []), ("correcthorse", []), ("plain words", ["org.nspasteboard.ConcealedType"])] as [(String, [String])] {
            let prompt = try await runInBrowser([.key([cmdV])], form: terminalForm(), approve: false, clipboard: { self.clipboard(text, types: types) }).delegate.prompts.first
            XCTAssertEqual(prompt?.contains(L10n.tr("risk.consent.note.clipboard_secret")), true)
            XCTAssertEqual(prompt?.contains(text), false)
        }
        let yank = try await runInBrowser([.key([KeyCombo(modifiers: [.control], key: "y")])], form: terminalForm(), approve: false)
        XCTAssertEqual(yank.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.yank_unknown")), true)
        XCTAssertTrue(yank.input.keys.isEmpty)
        // Elsewhere a paste asks nothing, and neither does the user's own "paste".
        let elsewhere = try await runInBrowser([.key([cmdV])], form: chatForm())
        XCTAssertTrue(elsewhere.delegate.prompts.isEmpty && elsewhere.input.keys == [[cmdV]])
        let rig = try makeRig()
        defer { rig.cleanup() }
        let form = terminalForm()
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueueInstant(.key([cmdV]))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.input.keys == [[cmdV]])
    }

    func testControlCharactersAreRefusedInATerminalOnly() async throws {
        for text in ["ls\u{1B}[A", "ls\u{03}", "a\u{0F}b", "ls\u{7F}", "x\u{9B}A"] {
            for action in [Action.type(text), .set(.element(9), text)] {
                let result = try await runInBrowser([action], form: terminalForm())
                XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty && result.delegate.prompts.isEmpty)
                XCTAssertEqual(result.delegate.failures.first?.1.contains("control characters"), true)
            }
        }
        var notes = FakeForm()
        notes.bundleID = "com.apple.Notes"
        let elsewhere = try await runInBrowser([.type("a\u{03}b")], form: notes)
        XCTAssertEqual(elsewhere.input.typed, ["a\u{03}b"])
    }

    func testEveryLineBreakAndRepeatedReturnAsksInATerminal() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for text in ["ls\n", "ls\r", "ls\r\n"] {
            let result = try await runInBrowser([.type(text)], form: terminalForm())
            XCTAssertEqual(result.delegate.prompts.count, 1)
            XCTAssertEqual(result.delegate.prompts.first?.contains("Text typed by Hyperglide: ls"), true)
            XCTAssertEqual(result.input.typed.joined(), text)
        }
        let repeated = try await runInBrowser([.key([KeyCombo(key: "return", repeatCount: 3)])], form: terminalForm())
        XCTAssertEqual(repeated.delegate.prompts.count, 3)
        XCTAssertEqual(repeated.input.keys, [[enter], [enter], [enter]])
        for modifier in [KeyModifier.command, .control] {
            let result = try await runInBrowser([.key([KeyCombo(modifiers: [modifier], key: "return")])], form: terminalForm(), approve: false)
            XCTAssertEqual(result.delegate.prompts.first?.contains(ConsentOperation.send.localizedTitle), true)
            XCTAssertTrue(result.input.keys.isEmpty)
        }
    }

    func testTheTerminalQuestionShowsWhatHyperglideTypedAsFarAsItIsKnown() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let unknown = L10n.tr("risk.consent.note.terminal_unknown"), rest = L10n.tr("risk.consent.note.terminal_rest")
        let pieces: [Action] = [.type("rm "), .type("-rf ~/x")]
        let known = try await runInBrowser(pieces + [.key([enter]), .type("ls\n")], form: terminalForm()).delegate.prompts
        XCTAssertEqual(known.count, 2)
        XCTAssertTrue(known[0].contains("Text typed by Hyperglide: rm -rf ~/x") && known[0].contains(rest), known[0])
        XCTAssertTrue(known[1].contains("Text typed by Hyperglide: ls") && !known[1].contains("-rf"), known[1])
        let window = ActuationAX.HitElement(element: AXUIElementCreateApplication(6001), pid: 4242,
                                            info: UIElementInfo(id: 0, role: "AXTextArea", label: "", frame: .zero), dialog: nil)
        for edit in [Action.key([KeyCombo(key: "left")]), .key([KeyCombo(key: "delete")]), .type("\t"), click(13)] {
            let prompts = try await runInBrowser(pieces + [edit, .key([enter])], form: terminalForm(), hit: window).delegate.prompts
            XCTAssertEqual(prompts.last?.contains(unknown), true, edit.shortDescription)
            XCTAssertEqual(prompts.last?.contains("-rf"), false, edit.shortDescription)
        }
        let untouched = try await runInBrowser([.key([enter])], form: terminalForm()).delegate.prompts
        XCTAssertEqual(untouched.first?.contains(unknown), true)
    }

    func testRexAndHerdrMatchTerminalConsentAndDifferFromEditor() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let unknown = L10n.tr("risk.consent.note.terminal_unknown"), rest = L10n.tr("risk.consent.note.terminal_rest")
        let longPaste = "echo " + String(repeating: "x", count: 220) + " middle " + String(repeating: "y", count: 220)
        for (name, bundle) in [("Terminal", "com.apple.Terminal"), ("Rex", "com.superlogical.rex"), ("Herdr", "dev.herdr.app")] {
            var form = terminalForm()
            form.appName = name
            form.bundleID = bundle
            let typedDenied = try await runInBrowser([.type("echo "), .type("hello world"), .key([enter])], form: form, approve: false)
            XCTAssertEqual(typedDenied.delegate.prompts.count, 1, "\(name) typed+return denied")
            let typedPrompt = try XCTUnwrap(typedDenied.delegate.prompts.first)
            XCTAssertTrue(typedPrompt.contains("Text typed by Hyperglide: echo hello world") && typedPrompt.contains(rest),
                          "\(name): \(typedPrompt)")
            XCTAssertFalse(sentReturn(typedDenied.input), "\(name) refusal must not run Return")

            let typedAllowed = try await runInBrowser([.type("echo "), .type("hello world"), .key([enter])], form: form, approve: true)
            XCTAssertEqual(typedAllowed.delegate.prompts.count, 1, "\(name) typed+return allowed")
            XCTAssertTrue(sentReturn(typedAllowed.input), "\(name) approved Return")

            for ending in ["\n", "\r", "\r\n"] {
                let denied = try await runInBrowser([.type("echo ok\(ending)")], form: form, approve: false)
                XCTAssertEqual(denied.delegate.prompts.count, 1, "\(name) ending")
                XCTAssertEqual(denied.delegate.prompts.first?.contains("Text typed by Hyperglide: echo ok"), true, "\(name) ending prompt")
                XCTAssertFalse(denied.input.typed.joined().contains { $0 == "\n" || $0 == "\r" || $0 == "\r\n" },
                               "\(name) refusal must not type newline")
                XCTAssertFalse(sentReturn(denied.input), "\(name) refusal must not press Return")
            }

            let pasteDenied = try await runInBrowser([.key([cmdV])], form: form, approve: false,
                                                     clipboard: { self.clipboard("echo pasted\n") })
            XCTAssertEqual(pasteDenied.delegate.prompts.count, 1, "\(name) ⌘V denied")
            XCTAssertEqual(pasteDenied.delegate.prompts.first?.contains("echo pasted ⏎"), true, name)
            XCTAssertTrue(pasteDenied.input.keys.isEmpty, "\(name) refusal must not paste")

            // Approve only the paste. The terminal may transform it, so Return needs its own decision.
            var pasted = false
            let result = try await runInBrowser([.key([cmdV]), .key([enter])], form: form, approve: !pasted,
                                                clipboard: { self.clipboard("echo pasted") },
                                                onPress: { _, _ in pasted = true })
            XCTAssertEqual(result.delegate.prompts.count, 2, name)
            XCTAssertEqual(result.delegate.prompts.first?.contains("echo pasted"), true, name)
            XCTAssertEqual(result.delegate.prompts.last?.contains(unknown), true, name)
            XCTAssertEqual(result.input.keys, [[cmdV]], name)

            let longWithNewline = longPaste + "\n"
            let longDenied = try await runInBrowser([.type(longWithNewline)], form: form, approve: false)
            XCTAssertEqual(longDenied.delegate.prompts.count, 1, "\(name) long paste denied")
            XCTAssertEqual(longDenied.delegate.prompts.first?.contains(longPaste), true, "\(name) long paste preview")
            XCTAssertTrue(longDenied.input.typed.isEmpty && longDenied.input.keys.isEmpty,
                          "\(name) refusal must not execute long paste")

            let actions: [Action] = [.type(longPaste), .key([enter])]
            let refused = try await runInBrowser(actions, form: form, approve: false)
            XCTAssertEqual(refused.delegate.prompts.first?.contains(longPaste), true, name)
            XCTAssertTrue(refused.input.typed.isEmpty && refused.input.keys.isEmpty, name)

            var questions = 0
            let longReturn = try await runInBrowser(actions, form: form, approve: questions == 1,
                                                    whileAsked: { _ in questions += 1 })
            XCTAssertEqual(longReturn.delegate.prompts.count, 2, name)
            XCTAssertEqual(longReturn.delegate.prompts.last?.contains(unknown), true, name)
            XCTAssertEqual(longReturn.input.typed, [longPaste], name)
            XCTAssertTrue(longReturn.input.keys.isEmpty, name)

            let fromBoard = try await runInBrowser([.key([cmdV])], form: form, approve: false,
                                                   clipboard: { self.clipboard(longPaste) })
            XCTAssertEqual(fromBoard.delegate.prompts.first?.contains(longPaste), true, name)
            XCTAssertTrue(fromBoard.input.keys.isEmpty, name)
            let typed = String(longPaste.prefix(320))
            let line = try await runInBrowser([.type(typed), .key([enter])], form: form, approve: false)
            XCTAssertEqual(line.delegate.prompts.first?.contains(typed), true, name)
            XCTAssertFalse(sentReturn(line.input), name)

            let control = try await runInBrowser([.type("ls\u{1B}[A")], form: form)
            XCTAssertTrue(control.input.typed.isEmpty && control.input.keys.isEmpty && control.delegate.prompts.isEmpty, name)
            XCTAssertEqual(control.delegate.failures.first?.1.contains("control characters"), true, name)
        }

        var editor = FakeForm()
        editor.appName = "Notes"
        editor.bundleID = "com.apple.Notes"
        let editorTyped = try await runInBrowser([.type("echo "), .type("hello world\n")], form: editor)
        XCTAssertTrue(editorTyped.delegate.prompts.isEmpty, "editor harmless newline should not ask")
        XCTAssertTrue(sentReturn(editorTyped.input), "editor harmless newline should run")
        let editorPaste = try await runInBrowser([.key([cmdV])], form: editor, clipboard: { self.clipboard("echo pasted\n") })
        XCTAssertTrue(editorPaste.delegate.prompts.isEmpty && editorPaste.input.keys == [[cmdV]], "editor paste should not ask")
        let editorLong = try await runInBrowser([.type(longPaste + "\n")], form: editor)
        XCTAssertTrue(editorLong.delegate.prompts.isEmpty && editorLong.input.typed == [longPaste + "\n"], "editor long paste should not ask")
    }

    func testTerminalPasteProtectsSecretsAndAsksOnlyOnceBeforeInserting() async throws {
        let form = terminalForm()
        let padding = String(repeating: "echo ok ", count: 70)
        let secret = padding + "export A=1 DB_PASSWORD=hidden-test-value " + padding + "\n"
        let target = Target.point(CGPoint(x: 50, y: 50))
        let hit = ActuationAX.HitElement(element: AXUIElementCreateApplication(form.pid), pid: form.pid,
                                        info: UIElementInfo(id: 9, role: "AXTextArea", label: "", frame: .zero), dialog: nil)
        for action in [Action.type(secret), .key([cmdV]), .set(target, secret)] {
            let result = try await runInBrowser([.confirm("Paste?"), action], form: form, approve: false,
                                                 hit: hit, clipboard: { self.clipboard(secret) })
            let prompt = try XCTUnwrap(result.delegate.prompts.first)
            XCTAssertEqual(result.delegate.sources, [.app])
            XCTAssertFalse(prompt.contains("hidden-test-value"))
            XCTAssertTrue(prompt.contains(L10n.tr("risk.consent.note.clipboard_lines")))
            XCTAssertTrue(prompt.contains(L10n.tr("risk.consent.note.terminal_unknown")))
            XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty && result.input.clicks.isEmpty)
        }
        let pasted = try await runInBrowser([.confirm("Paste?"), .type(padding)], form: form)
        XCTAssertEqual(pasted.delegate.sources, [.app])
        XCTAssertEqual(pasted.input.typed, [padding])
        let continued = try await runInBrowser([.type(padding + "\n"), .type("ls"), .key([enter])], form: form)
        XCTAssertEqual(continued.delegate.prompts.last?.contains(L10n.tr("risk.consent.note.terminal_unknown")), true)
    }

    // MARK: Pages and conversations

    func testAPageWithoutAReadableAddressAsksAndTheAddressBarDoesNot() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = chatForm()
        form.pages = []
        let paste = String(repeating: "long text ", count: 50) + "\nend"
        for action in [Action.key([enter]), .type("\n"), .type(paste)] {
            form.pagesAreRead = false
            let unknown = try await runInBrowser([action], form: form, approve: false)
            XCTAssertEqual(unknown.delegate.prompts.count, 1)
            XCTAssertEqual(unknown.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.page_unknown")), true)
            XCTAssertFalse(sentReturn(unknown.input))
            form.pagesAreRead = true
            let outside = try await runInBrowser([action], form: form)
            XCTAssertTrue(outside.delegate.prompts.isEmpty && sentReturn(outside.input))
        }
        // The browser reports no focused element at all.
        form.hasFocus = false
        form.isComplete = false
        for (action, approve) in [(Action.key([enter]), true), (.type("\n"), true), (.key([enter]), false)] {
            let result = try await runInBrowser([action], form: form, approve: approve)
            XCTAssertEqual(result.delegate.prompts.count, 1)
            XCTAssertEqual(result.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.page_unknown")), true)
            XCTAssertEqual(sentReturn(result.input), approve)
            XCTAssertTrue(result.delegate.failures.isEmpty)
        }
    }

    func testOnlyTheMessageFieldOfAChatMayBeReadIncompletely() async throws {
        let changes: [(String, (inout FakeForm) -> Void)] = [
            ("a frame of another site", { $0.pages.insert("https://forms.example.com/", at: 0) }),
            ("a dialog", { $0.isInDialog = true }),
            ("a single-line field", { $0.fieldRole = "AXTextField" }),
            ("a field without a label", { $0.elementLabel = "" }),
            ("a search", { $0.elementLabel = "Search or start a new chat" }),
            ("Gmail", { $0.pages = ["https://mail.google.com/mail/u/0/#chat/dm/1"] }),
        ]
        for (name, change) in changes {
            var form = chatForm()
            change(&form)
            let whole = try await runInBrowser([.key([enter])], form: form)
            XCTAssertEqual(whole.delegate.prompts.count, 1, name)
            XCTAssertEqual(whole.input.keys.count, 1, name)
            form.isComplete = false
            assertStopped(try await runInBrowser([.key([enter])], form: form), .unverifiable, prompts: 0, name)
        }
    }

    func testAYesBelongsToTheConversationThatWasShown() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = chatForm()
        form.conversationHeading = "Jan"
        form.windowTitle = "WhatsApp" // the same in every chat there
        let kept = try await runInBrowser([.key([enter])], form: form) { // a new message comes in
            $0.conversationHeading = "(2) Jan"
            $0.windowTitle = "(2) WhatsApp"
        }
        XCTAssertEqual(kept.delegate.prompts.first?.contains("Conversation: “Jan”"), true)
        XCTAssertEqual(kept.input.keys.count, 1)
        for change in [{ $0.conversationHeading = "Anna" }, { $0.conversationHeading = nil }, { $0.recipient = "" }] as [(inout FakeForm) -> Void] {
            assertStopped(try await runInBrowser([.key([enter])], form: form, whileAsked: change), prompts: 1)
        }
        form.conversationHeading = nil
        let unnamed = try await runInBrowser([.key([enter])], form: form)
        XCTAssertEqual(unnamed.delegate.prompts.first?.contains(L10n.tr("risk.consent.line.conversation_unknown")), true)
        form.elementLabel = "Message to Jan"
        let labelled = try await runInBrowser([.key([enter])], form: form)
        XCTAssertEqual(labelled.delegate.prompts.first?.contains("Conversation: “Message to Jan”"), true)
    }

    func testTheChatQuestionNamesAnUnreadableOrEmptyMessageAndTellsPastedTextApart() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var form = chatForm()
        form.draftIsUnreadable = true
        let unreadable = try await runInBrowser([.key([enter])], form: form)
        XCTAssertEqual(unreadable.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.message_unreadable")), true)
        form.draftIsUnreadable = false
        form.content = "\u{200B}\n"
        let empty = try await runInBrowser([.key([enter])], form: form)
        XCTAssertEqual(empty.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.message_empty")), true)

        form.content = "old draft"
        let long = String(repeating: "new text ", count: 50) + "\nend"
        let pasted = try await runInBrowser([.type(long)], form: form, approve: false)
        XCTAssertEqual(pasted.delegate.prompts.first?.contains("(already in the field): old draft"), true)
        XCTAssertEqual(pasted.delegate.prompts.first?.contains("(to be pasted): new text"), true)

        // `set` replaces the draft.
        let chat = form
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
        rig.executor.consentEnvironmentForTesting?.frontmostApp = { (pid: chat.pid, name: chat.appName, bundleID: chat.bundleID) }
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { chat.snapshot(for: $0) }
        rig.executor.consentEnvironmentForTesting?.keyFocus = { chat.keyFocus(readsPage: $0) }
        rig.executor.consentEnvironmentForTesting?.focusElement = { _ in true }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), long))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.first?.contains("(to be pasted): new text"), true)
        XCTAssertEqual(rig.delegate.prompts.first?.contains("old draft"), false)
        XCTAssertTrue(rig.input.typed.isEmpty)
    }

    // MARK: Drags

    private typealias Under = (info: UIElementInfo, id: pid_t)

    private func under(_ role: String, _ label: String, id: pid_t = 5001) -> Under {
        (UIElementInfo(id: 0, role: role, label: label, frame: .zero), id)
    }

    /// Drags #11 to `target`. `end` is what is under the end point; `change` sets it later.
    /// With `handle` element 13 is `named` with that id, and whatever is under the end point is inside it.
    /// `within`: the buttons around what is under the end point.
    private func runDrag(end: Under?, to target: Target = .point(CGPoint(x: 590, y: 256)), startRole: String = "AXImage", handle: pid_t? = nil,
                         named: (role: String, label: String) = ("AXGroup", "Panel"), within: [Under] = [], missesControls: Bool = false,
                         grip: ActuationAX.HitElement.Grip? = nil, losesGrip: Bool = false, confirmEveryChange: Bool = false,
                         change: ((RecordedInput, @escaping (Under?) -> Void) -> Void)? = nil) async throws
        -> (input: RecordedInput, delegate: FakeDelegate, start: CGPoint) {
        var end = end
        let rig = try makeRig(confirmEveryChange: confirmEveryChange)
        defer { rig.cleanup() }
        rig.resolver.elements[11]?.role = startRole
        if let handle {
            rig.resolver.elements[13]?.role = named.role
            rig.resolver.elements[13]?.label = named.label
            rig.resolver.axElements[13] = AXUIElementCreateApplication(handle)
        }
        let start = CGPoint(x: 132, y: 132)
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
            let hit = point.x > 500 ? end : self.under("AXImage", "", id: 5000)
            return hit.map {
                ActuationAX.HitElement(element: AXUIElementCreateApplication($0.id), pid: 4242, info: $0.info, dialog: nil,
                                       controls: point.x > 500 ? within.map { .init(element: AXUIElementCreateApplication($0.id), info: $0.info) } : [],
                                       missesControls: point.x > 500 && missesControls, grip: point.x > 500 || (losesGrip && !rig.input.moves.isEmpty) ? nil : grip)
            }
        })
        if handle != nil {
            rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in ActuationAX.Identity(role: named.role, title: named.label) }
            rig.executor.consentEnvironmentForTesting?.hits = { _, _ in true }
            rig.executor.consentEnvironmentForTesting?.currentFrame = { _ in .frame(CGRect(x: 540, y: 240, width: 100, height: 32)) }
        }
        change?(rig.input) { end = $0 }
        rig.executor.enqueue(.drag(from: .element(11), to: target))
        await rig.executor.drain()
        return (rig.input, rig.delegate, start)
    }

    func testADragWhoseTargetChangedIsNotReleasedOnIt() async throws {
        let folder = under("AXCell", "Folder"), send = under("AXButton", "Wyślij"), point = CGPoint(x: 590, y: 256)
        let changes: [(String, before: Under?, now: Under?, ConsentStopReason)] = [
            ("send button", folder, under("AXButton", "Wyślij", id: 5002), .changed), ("trash", folder, under("AXDockItem", "Kosz", id: 5002), .changed),
            ("menu", folder, under("AXMenuItem", "Zamknij", id: 5002), .changed), ("unreadable", folder, nil, .unverifiable),
            ("another button of the same name", send, under("AXButton", "Wyślij", id: 5002), .changed),
            ("unreadable that turned risky", nil, send, .changed),
        ]
        for (name, before, now, reason) in changes {
            let kept = try await runDrag(end: before)
            XCTAssertEqual(kept.input.drags.map(\.1), [point], name)
            XCTAssertTrue(kept.delegate.failures.isEmpty, name)
            let during = try await runDrag(end: before) { input, set in input.onDrag = { set(now) } }
            XCTAssertEqual(during.input.drags.map(\.1), [during.start], "\(name): let go where it began")
            XCTAssertEqual(during.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: reason)], name)
            let early = try await runDrag(end: before) { input, set in input.onMove = { set(now) } }
            XCTAssertTrue(early.input.drags.isEmpty, "\(name): the button never went down")
            XCTAssertEqual(early.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: reason)], name)
        }
        // What moves along with the pointer (a window, a knob, a row) is no reason to stop.
        let moved = try await runDrag(end: folder) { input, set in input.onDrag = { set(self.under("AXValueIndicator", "", id: 5003)) } }
        XCTAssertEqual(moved.input.drags.map(\.1), [point])
    }

    func testTheDraggedIconMayCoverANamedTargetAndARiskyButtonMayNot() async throws {
        let icon = under("AXImage", "Dokument.pdf", id: 5003)
        let trash = try await runDrag(end: under("AXDockItem", "Kosz"), to: .element(12)) { input, set in input.onDrag = { set(icon) } }
        XCTAssertEqual(trash.delegate.prompts.count, 1)
        XCTAssertEqual(trash.input.drags.map(\.1), [CGPoint(x: 932, y: 732)])
        XCTAssertTrue(trash.delegate.failures.isEmpty)
        let covered = try await runDrag(end: nil, to: .element(13)) { input, set in input.onDrag = { set(self.under("AXMenuItem", "Zamknij")) } }
        XCTAssertEqual(covered.input.drags.map(\.1), [covered.start])
        XCTAssertEqual(covered.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)])
        // Covered from the start: what was named isn't what the drop would hit, so the button never goes down.
        for cover in [under("AXButton", "Wyślij"), under("AXDockItem", "Kosz"), under("AXMenuItem", "Zamknij")] {
            let refused = try await runDrag(end: cover, to: .element(13))
            XCTAssertTrue(refused.input.drags.isEmpty, cover.info.label)
            XCTAssertEqual(refused.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)], cover.info.label)
        }
        let dock = try await runDrag(end: nil, to: .element(13)) { input, set in input.onDrag = { set(self.under("AXDockItem", "Kosz")) } }
        XCTAssertEqual(dock.input.drags.map(\.1), [dock.start])
    }

    func testTheIconOfARiskyButtonIsThatButton() async throws {
        let icon = under("AXImage", "", id: 5004), send = under("AXButton", "Wyślij", id: 5006)
        let refused = try await runDrag(end: icon, to: .element(13), handle: 5009, within: [send])
        XCTAssertTrue(refused.input.drags.isEmpty)
        XCTAssertEqual(refused.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)])
        // Without a name it is asked about, as the button itself would be.
        let asked = try await runDrag(end: icon, within: [send])
        XCTAssertEqual(asked.delegate.prompts.count, 1)
        XCTAssertEqual(asked.delegate.prompts.first?.contains("Wyślij"), true, "the question names the button, not the point")
        // What is around the point can't be read: it may be such a button.
        let uncertain = try await runDrag(end: icon, missesControls: true)
        XCTAssertTrue(uncertain.input.drags.isEmpty)
        XCTAssertEqual(uncertain.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
        // A harmless link around it, or the named button itself, is no reason to refuse.
        let link = try await runDrag(end: icon, to: .element(13), handle: 5009, within: [under("AXLink", "Notatki", id: 5007)])
        XCTAssertEqual(link.input.drags.count, 1)
        let guide = try await runDrag(end: icon, to: .element(13), handle: 5009, within: [under("AXLink", "How to delete a file", id: 5007)])
        XCTAssertEqual(guide.input.drags.count, 1)
        let mailbox = try await runDrag(end: icon, to: .element(13), handle: 5009, within: [under("AXLink", "Kosz, nowych wiadomości: 12", id: 5007)])
        XCTAssertTrue(mailbox.input.drags.isEmpty)
        // The panel could be looked at first and no longer can.
        let hidden = try await runDrag(end: icon, to: .element(13), handle: 5009) { input, set in input.onDrag = { set(nil) } }
        XCTAssertEqual(hidden.input.drags.map(\.1), [hidden.start])
        let named = try await runDrag(end: icon, to: .element(13), handle: 5006, named: ("AXButton", "Wyślij"), within: [send])
        XCTAssertEqual(named.delegate.prompts.count, 1)
        XCTAssertEqual(named.input.drags.count, 1)
    }

    func testAnotherButtonInsideAnApprovedOneIsNotApproved() async throws {
        for label in ["Usuń", "Wyślij"] {
            let refused = try await runDrag(end: under("AXButton", label, id: 5008), to: .element(13), handle: 5006, named: ("AXButton", "Wyślij"))
            XCTAssertTrue(refused.input.drags.isEmpty, label)
            XCTAssertEqual(refused.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)], label)
        }
    }

    func testARiskyButtonInsideANamedPanelIsNotThatPanel() async throws {
        for inside in [under("AXButton", "Wyślij"), under("AXButton", "Kosz")] {
            let refused = try await runDrag(end: inside, to: .element(13), handle: 5009)
            XCTAssertTrue(refused.input.drags.isEmpty, inside.info.label)
            XCTAssertEqual(refused.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)], inside.info.label)
        }
        for harmless in [under("AXGroup", "Panel", id: 5009), under("AXStaticText", "Notatki")] {
            let dropped = try await runDrag(end: harmless, to: .element(13), handle: 5009)
            XCTAssertEqual(dropped.input.drags.count, 1, harmless.info.label)
            XCTAssertTrue(dropped.delegate.failures.isEmpty, harmless.info.label)
        }
    }

    func testMovingASliderOrAWindowIsNotADropOnWhatIsUnderIt() async throws {
        let send = under("AXButton", "Wyślij"), trash = under("AXDockItem", "Kosz"), point = CGPoint(x: 590, y: 256)
        for (role, grip) in [("AXSlider", .slider), ("AXStaticText", .window)] as [(String, ActuationAX.HitElement.Grip)] {
            for end in [send, trash, nil] {
                let moved = try await runDrag(end: end, startRole: role, grip: grip) { input, set in
                    input.onDrag = { set(self.under("AXMenuItem", "Zamknij")) }
                }
                XCTAssertTrue(moved.delegate.prompts.isEmpty && moved.delegate.failures.isEmpty, role)
                XCTAssertEqual(moved.input.drags.map(\.1), [point], role)
            }
            // Without that role it is a drop, and is asked about.
            let dropped = try await runDrag(end: send, startRole: role)
            XCTAssertEqual(dropped.delegate.prompts.count, 1, role)
            // The setting to ask before every change stays.
            let asked = try await runDrag(end: nil, to: .element(13), startRole: role, grip: grip, confirmEveryChange: true)
            XCTAssertEqual(asked.delegate.prompts.count, 1, role)
            // Something else is there when the button is about to go down.
            let replaced = try await runDrag(end: send, startRole: role, grip: grip, losesGrip: true)
            XCTAssertTrue(replaced.input.drags.isEmpty, role)
            XCTAssertEqual(replaced.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)], role)
        }
        // A file's icon in a title bar carries the file.
        let icon = try await runDrag(end: trash, startRole: "AXImage", grip: .window)
        XCTAssertEqual(icon.delegate.prompts.count, 1)
    }

    func testOnlyASliderOrTheTopOfAWindowIsMoved() {
        func grip(_ role: String, in parent: String?, depth: CGFloat? = 10) -> ActuationAX.HitElement.Grip? {
            ActuationAX.grip(role: role, parentRole: parent) { depth }
        }
        XCTAssertEqual(grip("AXSlider", in: "AXGroup"), .slider)
        XCTAssertEqual(grip("AXValueIndicator", in: "AXSlider"), .slider)
        XCTAssertEqual(grip("AXWindow", in: nil), .window)
        XCTAssertEqual(grip("AXStaticText", in: "AXWindow"), .window)
        XCTAssertEqual(grip("AXToolbar", in: "AXWindow", depth: nil), .window)
        for (role, parent) in [("AXValueIndicator", "AXScrollBar"), ("AXToolbar", "AXGroup"), ("AXStaticText", "AXGroup"),
                               ("AXImage", "AXWindow"), ("AXCell", "AXRow"), ("AXButton", "AXWindow"), ("AXSplitter", "AXWindow")] {
            XCTAssertNil(grip(role, in: parent), role)
        }
        for depth in [nil, -1, 28, 400] as [CGFloat?] { // the contents of a window that reports nothing about them
            XCTAssertNil(grip("AXWindow", in: nil, depth: depth))
            XCTAssertNil(grip("AXStaticText", in: "AXWindow", depth: depth))
        }
    }

    // MARK: Clicks

    /// Clicks `target`. `before` is under the point at first and `after` once the pointer has arrived, each inside its `within`.
    /// `handle`: the element of #13, which is then `named`. `hits` counts the looks at the point.
    private func runClick(_ target: Target = .point(CGPoint(x: 50, y: 50)), before: Under?, after: Under?, within: [Under] = [], withinAfter: [Under]? = nil,
                          missesControls: Bool = false, handle: pid_t? = nil, named: (role: String, label: String) = ("AXButton", "Notatki"),
                          button: MouseButton = .left, count: Int = 1, frontAfter: Int32 = 4242) async throws
        -> (input: RecordedInput, delegate: FakeDelegate, hits: Int, requests: [ConsentCaptureRequest]) {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[13]?.role = named.role
        rig.resolver.elements[13]?.label = named.label
        var hits = 0
        var requests: [ConsentCaptureRequest] = []
        let form = FakeForm(elementLabel: "")
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
            hits += 1
            let hasArrived = !rig.input.moves.isEmpty
            return (hasArrived ? after : before).map {
                ActuationAX.HitElement(element: AXUIElementCreateApplication($0.id), pid: 4242, info: $0.info, dialog: $0.info.dialog,
                                       controls: (hasArrived ? withinAfter ?? within : within).map {
                                           .init(element: AXUIElementCreateApplication($0.id), info: $0.info)
                                       }, missesControls: missesControls)
            }
        })
        rig.executor.consentEnvironmentForTesting?.captureSnapshot = { requests.append($0); return form.snapshot(for: $0) }
        rig.executor.consentEnvironmentForTesting?.frontmostApp = {
            (pid: rig.input.moves.isEmpty ? form.pid : frontAfter, name: form.appName, bundleID: form.bundleID)
        }
        if let handle {
            rig.resolver.axElements[13] = AXUIElementCreateApplication(handle)
            rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in ActuationAX.Identity(role: named.role, title: named.label) }
            rig.executor.consentEnvironmentForTesting?.currentFrame = { _ in .frame(CGRect(x: 540, y: 240, width: 100, height: 32)) }
        }
        rig.executor.enqueue(.click(target, button: button, count: count, modifiers: []))
        await rig.executor.drain()
        return (rig.input, rig.delegate, hits, requests)
    }

    private func assertClicked(_ result: (input: RecordedInput, delegate: FakeDelegate, hits: Int, requests: [ConsentCaptureRequest]),
                               prompts: Int = 0, _ name: String, line: UInt = #line) {
        XCTAssertEqual(result.input.clicks.count, 1, name, line: line)
        XCTAssertEqual(result.delegate.prompts.count, prompts, name, line: line)
        XCTAssertTrue(result.delegate.failures.isEmpty, name, line: line)
    }

    private func assertNotClicked(_ result: (input: RecordedInput, delegate: FakeDelegate, hits: Int, requests: [ConsentCaptureRequest]),
                                  reason: ConsentStopReason = .changed, prompts: Int = 0, _ name: String, line: UInt = #line) {
        XCTAssertTrue(result.input.clicks.isEmpty, name, line: line)
        XCTAssertEqual(result.delegate.prompts.count, prompts, name, line: line)
        XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: reason)], name, line: line)
    }

    /// What must never be clicked when it turns up under the pointer.
    private var riskyThings: [Under] {
        var ok = under("AXButton", "OK", id: 5010)
        ok.info.dialog = "Czy usunąć plik na stałe?"
        return [under("AXButton", "Wyślij", id: 5011), under("AXButton", "Usuń", id: 5012), under("AXLink", "Kup teraz", id: 5013),
                under("AXMenuItem", "Zamknij", id: 5014), under("AXDockItem", "Kosz", id: 5015), under("AXButton", "Kosz", id: 5016), ok]
    }

    func testAClickStopsWhenSomethingRiskyCameUnderThePointer() async throws {
        let row = under("AXCell", "Notatki"), icon = under("AXImage", "", id: 5020)
        for risky in riskyThings {
            let name = "\(risky.info.role) \(risky.info.label)"
            for (button, count) in [(MouseButton.left, 1), (.left, 2), (.right, 1), (.middle, 1)] {
                assertNotClicked(try await runClick(before: row, after: risky, button: button, count: count), name)
                assertNotClicked(try await runClick(.element(13), before: nil, after: risky, handle: 5001, button: button, count: count), name)
            }
            assertNotClicked(try await runClick(before: nil, after: risky), "unreadable, then \(name)")
            assertNotClicked(try await runClick(before: row, after: icon, withinAfter: [risky]), "the icon of \(name)")
            assertNotClicked(try await runClick(.element(13), before: nil, after: icon, within: [risky], handle: 5001), "the icon of \(name)")
            assertNotClicked(try await runClick(.element(13), before: nil, after: risky), "no handle, \(name)")
        }
        // The very same element turned into another button.
        assertNotClicked(try await runClick(before: under("AXButton", "Anuluj"), after: under("AXButton", "Usuń")), "label")
        assertNotClicked(try await runClick(.element(13), before: nil, after: under("AXButton", "Usuń"), handle: 5001, named: ("AXButton", "Anuluj")), "label")
        assertNotClicked(try await runClick(before: under("AXMenuItem", "Otwórz"), after: under("AXMenuItem", "Zamknij")), "menu item")
    }

    func testTheSecondClickOfADoubleClickIsCheckedToo() async throws {
        let next = under("AXButton", "Dalej")
        for (risky, clicks) in [(under("AXButton", "Zapłać", id: 5030), 0), (next, 1)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var looks = 0
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                looks += 1 // to judge it, before the first click, before the second
                let hit = looks < 3 ? next : risky
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(hit.id), pid: 4242, info: hit.info, dialog: nil)
            })
            rig.executor.enqueue(.click(.point(CGPoint(x: 590, y: 256)), button: .left, count: 2, modifiers: []))
            await rig.executor.drain()
            XCTAssertEqual(looks, 3, risky.info.label)
            XCTAssertEqual(rig.input.clicks.count, clicks, risky.info.label)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, clicks == 0 ? [ConsentGuard.stopMessage(for: .changed)] : [], risky.info.label)
        }
        // After the first click there is an icon whose button can't be read yet; an app that never says stays usable.
        for (readableBefore, clicks) in [(true, 0), (false, 1)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var looks = 0
            let icon = under("AXImage", "", id: 5031)
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                looks += 1
                let hit = looks < 3 ? next : icon
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(hit.id), pid: 4242, info: hit.info, dialog: nil,
                                              missesControls: looks >= 3 || !readableBefore)
            })
            rig.executor.enqueue(.click(.point(CGPoint(x: 590, y: 256)), button: .left, count: 2, modifiers: []))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, clicks, "readable before: \(readableBefore)")
        }
        // A named element in an app that stops answering after the first click, and in one that never answers.
        for (answers, clicks) in [(true, 0), (false, 1)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var looks = 0
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                looks += 1
                guard answers, looks == 1 else { return nil }
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(next.id), pid: 4242, info: next.info, dialog: nil)
            })
            rig.executor.enqueue(.click(.element(13), button: .left, count: 2, modifiers: []))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, clicks, "answers: \(answers)")
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, clicks == 0 ? [ConsentGuard.stopMessage(for: .unverifiable)] : [], "answers: \(answers)")
        }
    }

    func testAHarmlessChangeUnderThePointerDoesNotStopAClick() async throws {
        let row = under("AXCell", "Notatki"), save = under("AXButton", "Zapisz", id: 5002)
        let others = [under("AXCell", "Kosz", id: 5003), under("AXStaticText", "Jak usunąć konto", id: 5004), under("AXImage", "", id: 5005),
                      under("AXLink", "How to delete a file", id: 5006), under("AXButton", "Zapisz jako", id: 5007), under("AXMenuBarItem", "Plik", id: 5008)]
        for other in others {
            assertClicked(try await runClick(before: row, after: other), other.info.label)
            assertClicked(try await runClick(.element(13), before: nil, after: other, handle: 5001), other.info.label)
        }
        assertClicked(try await runClick(before: save, after: under("AXImage", "", id: 5005), withinAfter: [save]), "an icon in the same button")
        // A menu item, the Trash and a right click on Send were never asked about, and still aren't.
        for item in [under("AXMenuItem", "Otwórz"), under("AXDockItem", "Kosz")] {
            assertClicked(try await runClick(before: item, after: item), item.info.label)
            assertClicked(try await runClick(.element(13), before: nil, after: item, named: (item.info.role, item.info.label)), item.info.label)
        }
        assertClicked(try await runClick(before: under("AXMenuItem", "Otwórz"), after: under("AXMenuItem", "Otwórz", id: 5009)), "a menu built anew")
        let send = under("AXButton", "Wyślij")
        assertClicked(try await runClick(before: send, after: send, button: .right), "right click")
        assertClicked(try await runClick(.element(13), before: nil, after: send, handle: 5001, named: ("AXButton", "Wyślij"), button: .right), "right click")
    }

    func testAnApprovedClickLandsOnlyOnWhatWasApproved() async throws {
        let send = under("AXButton", "Wyślij", id: 5006), icon = under("AXImage", "", id: 5004), other = under("AXButton", "Wyślij", id: 5007)
        assertClicked(try await runClick(before: send, after: icon, withinAfter: [send]), prompts: 1, "the icon of the same button")
        assertNotClicked(try await runClick(before: send, after: other), prompts: 1, "another one of the same name")
        assertNotClicked(try await runClick(before: send, after: under("AXCell", "Notatki")), prompts: 1, "gone")
        assertNotClicked(try await runClick(before: send, after: nil), reason: .unverifiable, prompts: 1, "unreadable")
        let named = ("AXButton", "Wyślij")
        assertClicked(try await runClick(.element(13), before: nil, after: icon, within: [send], handle: 5006, named: named), prompts: 1, "named")
        assertClicked(try await runClick(.element(13), before: nil, after: other, within: [send], handle: 5006, named: named), prompts: 1, "nested")
        assertNotClicked(try await runClick(.element(13), before: nil, after: other, handle: 5006, named: named), prompts: 1, "another on top")
        assertNotClicked(try await runClick(.element(13), before: nil, after: under("AXButton", "Usuń", id: 5008), within: [send], handle: 5006, named: named),
                         prompts: 1, "another inside")
    }

    /// The last observation knows no button there.
    func testAClickOnTheIconOfARiskyButtonAsksAboutThatButton() async throws {
        let icon = under("AXImage", "", id: 5004)
        for (label, operation) in [("Wyślij", ConsentOperation.send), ("Usuń", .delete)] {
            let button = under("AXButton", label, id: 5006)
            let asked = try await runClick(before: icon, after: icon, within: [button])
            assertClicked(asked, prompts: 1, label)
            XCTAssertEqual(asked.delegate.prompts.first?.contains(label), true, "the question names the button, not the point")
            XCTAssertEqual(asked.requests.first?.operation, operation)
            XCTAssertEqual(asked.requests.first?.axElement.map { CFEqual($0, AXUIElementCreateApplication(5006)) }, true)
        }
        for around in [under("AXLink", "Notatki", id: 5007), under("AXMenuItem", "Otwórz", id: 5007)] {
            assertClicked(try await runClick(before: icon, after: icon, within: [around]), around.info.label)
        }
        // An item of the submenu of "Send to" is only that item.
        assertClicked(try await runClick(before: under("AXMenuItem", "Dysk"), after: under("AXMenuItem", "Dysk"), within: [under("AXMenuItem", "Wyślij do", id: 5007)]), "submenu")
    }

    func testAClickWhoseSurroundingsCannotBeReadIsNotStopped() async throws {
        let icon = under("AXImage", "", id: 5004)
        assertClicked(try await runClick(before: icon, after: icon, missesControls: true), "point")
        assertClicked(try await runClick(.element(13), before: nil, after: icon, missesControls: true, handle: 5001), "element")
    }

    func testAClickStopsWhenItsSurroundingsCanNoLongerBeRead() async throws {
        // One failed read of a slow app is tried again; a second one may hide the button the icon belongs to.
        for (failures, clicks) in [(1, 1), (2, 0)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var looks = 0
            let icon = under("AXImage", "", id: 5032)
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                looks += 1
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(icon.id), pid: 4242, info: icon.info, dialog: nil,
                                              missesControls: looks > 1 && looks <= 1 + failures)
            })
            rig.executor.enqueue(.click(.point(CGPoint(x: 590, y: 256)), button: .left, count: 1, modifiers: []))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, clicks, "\(failures) failed reads")
        }
    }

    func testAnAppThatWasUnreadableAllAlongIsClickedAndOneThatStoppedAnsweringIsNot() async throws {
        assertClicked(try await runClick(before: nil, after: nil), "canvas")
        assertClicked(try await runClick(.element(13), before: nil, after: nil), "element without a hit test")
        assertNotClicked(try await runClick(before: under("AXCell", "Notatki"), after: nil), reason: .unverifiable, "stopped answering")
        assertNotClicked(try await runClick(before: nil, after: nil, frontAfter: 4243), "another app came to the front")
    }

    func testTheLastLookOfAnOrdinaryClickIsOneHitTest() async throws {
        let row = under("AXCell", "Notatki")
        let named = try await runClick(.element(13), before: row, after: row, handle: 5001)
        XCTAssertEqual(named.hits, 1)
        let point = try await runClick(before: row, after: row)
        XCTAssertEqual(point.hits, 2, "one to judge it, as before, and the last look")
    }

    // MARK: The app in front

    func testSetSelectsAndDeletesOnlyInTheAppThatHadTheFocus() async throws {
        // The app still reports the old field, so only what is in front tells.
        for (switchesAfter, keys) in [(nil, ["a", "delete"]), (0, []), (1, ["a"])] as [(Int?, [String])] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                .init(element: AXUIElementCreateApplication(4242), pid: 4242, info: .init(id: 0, role: "AXTextField", label: "Login", frame: .zero),
                      dialog: nil, field: self.field(4242))
            }
            var pid: Int32 = 4242
            var readsAfterFocus = 0
            rig.executor.consentEnvironmentForTesting?.frontmostApp = { (pid: pid, name: "Notes", bundleID: "example.\(pid)") }
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                // The first reading finds the focus, the later ones come right before a key.
                if !rig.input.clicks.isEmpty {
                    if readsAfterFocus > 0, switchesAfter == rig.input.keys.count { pid = 4243 }
                    readsAfterFocus += 1
                }
                return self.field(4242)
            }
            rig.executor.enqueue(.set(.element(9), ""))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.keys.flatMap { $0.map(\.key) }, keys)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, switchesAfter == nil ? [] : [ConsentGuard.stopMessage(for: .changed)])
        }
    }

    func testAnAddressGoesOnlyIntoTheAddressBar() async throws {
        let address = "https://example.com/a/rather/long/path/for/a/few/chunks"
        for leaves in [false, true] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            let browser = FakeForm(appName: "Safari", bundleID: "com.apple.Safari")
            rig.executor.consentEnvironmentForTesting?.frontmostApp = { (pid: browser.pid, name: browser.appName, bundleID: browser.bundleID) }
            rig.executor.consentEnvironmentForTesting?.isInsideWebArea = { _ in false }
            rig.executor.inputHooksForTesting?.openWebPageInCurrentTab = nil
            rig.executor.inputHooksForTesting?.openWebPage = { _, _ in throw CancellationError() }
            rig.executor.inputHooksForTesting?.frontmostBrowser = { .init(name: "Safari", pid: 4242, bundleURL: nil) }
            var keys: [String] = []
            rig.executor.inputHooksForTesting?.press = { keys += $0.map(\.key) }
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                leaves && !rig.posted.downs.isEmpty ? self.field(4243) : self.field(4242) // a field of the page took the focus
            }
            rig.executor.enqueue(.open(address))
            await rig.executor.drain()
            XCTAssertEqual(rig.posted.text, leaves ? String(address.prefix(16)) : address)
            XCTAssertEqual(keys, leaves ? ["l"] : ["l", "return"])
            XCTAssertEqual(rig.delegate.failures.map { $0.1.components(separatedBy: "\n")[0] }, leaves ? [ConsentGuard.stopMessage(for: .changed)] : [])
        }
    }

    /// Clicks at a point with `item` under it, or on element 13 dressed as `item` when `isNamed`.
    private func clickOver(_ item: UIElementInfo?, button: MouseButton = .left, isNamed: Bool = false, form: FakeForm, pastes: Bool? = false,
                           hitPID: pid_t = 4242, onMove: ((inout FakeForm) -> Void)? = nil, pastesLive: (() -> Bool)? = nil) async throws -> (input: RecordedInput, delegate: FakeDelegate) {
        var form = form
        let rig = try makeRig()
        defer { rig.cleanup() }
        let handle = AXUIElementCreateApplication(6001)
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
            item.map { ActuationAX.HitElement(element: handle, pid: hitPID, info: $0, dialog: nil) }
        })
        rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == form.pid ? form.bundleID : ($0 == 77 ? "com.apple.Terminal" : nil) }
        rig.executor.consentEnvironmentForTesting?.menuItemPastes = { _ in pastesLive?() ?? pastes }
        rig.input.onMove = { onMove?(&form) }
        if isNamed, let item {
            rig.resolver.elements[13]?.role = item.role
            rig.resolver.elements[13]?.label = item.label
        }
        rig.executor.enqueue(.click(isNamed ? .element(13) : .point(CGPoint(x: 590, y: 256)), button: button, count: 1, modifiers: []))
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    func testTheMouseCannotPasteIntoATerminal() async throws {
        let wklej = UIElementInfo(id: 0, role: "AXMenuItem", label: "Wklej", frame: .zero)
        let foreign = UIElementInfo(id: 0, role: "AXMenuItem", label: "貼り付け", frame: .zero)
        let copy = UIElementInfo(id: 0, role: "AXMenuItem", label: "Copy", frame: .zero)
        let text = UIElementInfo(id: 0, role: "AXTextArea", label: "shell", frame: .zero)
        let mail = FakeForm()
        func assertRefused(_ result: (input: RecordedInput, delegate: FakeDelegate), _ name: String, line: UInt = #line) {
            XCTAssertTrue(result.input.clicks.isEmpty && result.delegate.prompts.isEmpty, name, line: line)
            XCTAssertEqual(result.delegate.failures.first?.1.contains("cmd+v"), true, name, line: line)
        }
        for button in [MouseButton.left, .right] {
            assertRefused(try await clickOver(wklej, button: button, form: terminalForm()), "Paste at a point")
        }
        assertRefused(try await clickOver(wklej, isNamed: true, form: terminalForm()), "a named Paste")
        assertRefused(try await clickOver(foreign, form: terminalForm(), pastes: true), "known by its shortcut")
        assertRefused(try await clickOver(text, button: .middle, form: terminalForm()), "the middle button")
        assertRefused(try await clickOver(nil, button: .middle, form: terminalForm()), "a terminal that says nothing about its window")
        assertRefused(try await clickOver(text, button: .middle, form: mail, hitPID: 77), "a terminal behind the app in front")

        let unread = try await clickOver(foreign, form: terminalForm(), pastes: nil)
        XCTAssertTrue(unread.input.clicks.isEmpty)
        XCTAssertEqual(unread.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: .unverifiable)])
        // The app under the point becomes a terminal while the pointer travels.
        let turned = try await clickOver(text, button: .middle, form: mail) { $0.bundleID = "com.apple.Terminal" }
        assertRefused(turned, "a terminal by the time of the click")
        for isNamed in [false, true] {
            let silent = try await clickOver(nil, isNamed: isNamed, form: terminalForm())
            XCTAssertTrue(silent.input.clicks.isEmpty, "it could be a Paste, or one could cover it")
            XCTAssertEqual(silent.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: .unverifiable)])
        }
        // The menu is rebuilt under the pointer: the same name, but now it pastes.
        var pastesNow = false
        let rebuilt = try await clickOver(foreign, form: terminalForm(), pastes: false, onMove: { _ in pastesNow = true }, pastesLive: { pastesNow })
        assertRefused(rebuilt, "a rebuilt menu")

        for (item, button, form) in [(copy, .left, terminalForm()), (text, .left, terminalForm()), (text, .right, terminalForm()),
                                     (wklej, .left, mail), (text, .middle, mail)] as [(UIElementInfo, MouseButton, FakeForm)] {
            let result = try await clickOver(item, button: button, form: form, pastes: item.label == "Wklej")
            XCTAssertEqual(result.input.clicks.count, 1, "\(item.label) \(button) \(form.appName): \(result.delegate.failures)")
        }
        XCTAssertTrue(ActuationAX.isPaste(key: "V", modifiers: 0, identifier: nil))
        XCTAssertTrue(ActuationAX.isPaste(key: nil, modifiers: nil, identifier: "paste:"))
        XCTAssertFalse(ActuationAX.isPaste(key: "V", modifiers: 8, identifier: nil), "V without ⌘")
        XCTAssertFalse(ActuationAX.isPaste(key: "C", modifiers: 0, identifier: "copy:"))
    }

    func testOnlyASelectionDragMayEndInATerminal() async throws {
        struct Case {
            var name: String, drops = false
            var startPID: pid_t? = 4242, startPIDLater: pid_t?
            var endRole = "AXTextArea", isTerminalLater = true, isTerminalAtFirst = true
            var selected: Int? = 0, startRole = "AXTextArea", named = false
        }
        let cases = [
            Case(name: "selecting", drops: true),
            Case(name: "from another app", startPID: 9),
            Case(name: "from an unknown place", startPID: nil),
            Case(name: "another app comes under the start", startPIDLater: 9),
            Case(name: "a terminal comes under the end", startPID: 9, isTerminalAtFirst: false),
            Case(name: "a terminal covers the named target", startPID: 9, named: true),
            Case(name: "selected text would go along", selected: 5),
            Case(name: "a selection that can't be read", selected: nil),
            Case(name: "called like the Trash", startPID: 9, endRole: "Trash"),
            Case(name: "press and release on an open menu", startRole: "AXMenuItem"),
        ]
        for c in cases {
            var moved = false
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
                if point.x > 500 {
                    let isTrash = c.endRole == "Trash"
                    return ActuationAX.HitElement(element: AXUIElementCreateApplication(6001), pid: 4242,
                                                  info: UIElementInfo(id: 0, role: isTrash ? "AXButton" : c.endRole, label: isTrash ? "Kosz" : "", frame: .zero), dialog: nil)
                }
                return (moved ? c.startPIDLater ?? c.startPID : c.startPID).map {
                    ActuationAX.HitElement(element: AXUIElementCreateApplication(6002), pid: $0,
                                           info: UIElementInfo(id: 0, role: c.startRole, label: "", frame: .zero), dialog: nil)
                }
            })
            rig.executor.consentEnvironmentForTesting?.bundleID = { pid in
                pid == 4242 && (moved ? c.isTerminalLater : c.isTerminalAtFirst) ? "com.apple.Terminal" : "com.apple.finder"
            }
            rig.executor.consentEnvironmentForTesting?.textState = { _ in .init(length: 40, selectionLocation: 0, selectionLength: c.selected) }
            rig.input.onMove = { moved = true }
            rig.executor.enqueue(.drag(from: .point(CGPoint(x: 100, y: 100)), to: c.named ? .element(13) : .point(CGPoint(x: 590, y: 256))))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.drags.count, c.drops ? 1 : 0, "\(c.name): \(rig.delegate.failures)")
            XCTAssertEqual(rig.delegate.failures.count, c.drops ? 0 : 1, c.name)
            XCTAssertTrue(rig.delegate.prompts.isEmpty, c.name)
        }
    }

    func testAnUnreadableTerminalInFrontOfANamedTargetGetsNoDrop() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { self.terminalForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in nil })
        rig.executor.consentEnvironmentForTesting?.bundleID = { _ in "com.apple.finder" }
        rig.executor.enqueue(.drag(from: .element(11), to: .element(13)))
        await rig.executor.drain()
        XCTAssertTrue(rig.input.drags.isEmpty)
        XCTAssertEqual(rig.delegate.failures.count, 1)
    }

    func testACancelledDragIsNotReleasedOnATerminal() async throws {
        for hasSafePlace in [true, false] {
            var isDown = false
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { point in
                let isTerminal = isDown && !(hasSafePlace && point.y < 80)
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(isTerminal ? 6003 : 6002), pid: isTerminal ? 77 : 9,
                                              info: UIElementInfo(id: 0, role: isTerminal ? "AXTextArea" : "AXImage", label: "", frame: .zero), dialog: nil)
            })
            rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 77 ? "com.apple.Terminal" : "com.apple.finder" }
            rig.input.onDrag = { isDown = true }
            let start = CGPoint(x: 100, y: 100)
            rig.executor.enqueue(.drag(from: .point(start), to: .point(CGPoint(x: 590, y: 256))))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.drags.map(\.1), [hasSafePlace ? CGPoint(x: 100, y: 40) : start])
            XCTAssertEqual(rig.input.keys, hasSafePlace ? [] : [[KeyCombo(key: "escape")]], "cancelled before the button goes up")
            XCTAssertEqual(rig.delegate.failures.count, 1)
        }
    }

    func testNoKeyChoosesAnItemOfAnOpenTerminalMenu() async throws {
        let space = KeyCombo(key: "space"), terminal = { "com.apple.Terminal" as String? }
        for action in [Action.key([space]), .key([enter]), .key([KeyCombo(key: "keypadenter")]), .type(" "), .type("p\n")] {
            for form in [terminalForm(), chatForm()] { // the menu takes the keys whatever app is in front
                let result = try await runInBrowser([action], form: form, menuOf: terminal)
                XCTAssertTrue(result.input.keys.isEmpty && result.input.typed.isEmpty && result.delegate.prompts.isEmpty, action.shortDescription)
                XCTAssertEqual(result.delegate.failures.first?.1.contains("escape"), true, action.shortDescription)
            }
        }
        // It opens while the question is up.
        var isOpen = false
        let late = try await runInBrowser([.key([enter])], form: terminalForm(), whileAsked: { _ in isOpen = true }, menuOf: { isOpen ? terminal() : nil })
        XCTAssertEqual(late.delegate.prompts.count, 1)
        XCTAssertTrue(late.input.keys.isEmpty)
        let escape = try await runInBrowser([.key([KeyCombo(key: "escape")])], form: terminalForm(), menuOf: terminal)
        XCTAssertEqual(escape.input.keys.count, 1)
        let elsewhere = try await runInBrowser([.key([space])], form: chatForm(), menuOf: { "com.apple.finder" })
        XCTAssertEqual(elsewhere.input.keys.count, 1)
    }

    func testASilentTerminalBehindTheAppInFrontIsFoundByItsWindow() async throws {
        // 5 is a process without an app: above another window it is the system's, alone it may be anything.
        let cases: [([pid_t]?, Bool)] = [([77], false), ([9, 77], false), ([9], true), ([], true), ([5, 9], true), ([5], false), (nil, false)]
        for (owners, passes) in cases {
            for action in [Action.click(.point(CGPoint(x: 590, y: 256)), button: .middle, count: 1, modifiers: []),
                           .drag(from: .point(CGPoint(x: 100, y: 100)), to: .point(CGPoint(x: 590, y: 256)))] {
                let rig = try makeRig()
                defer { rig.cleanup() }
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in nil })
                rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 77 ? "com.apple.Terminal" : $0 == 5 ? nil : "com.apple.finder" }
                rig.executor.consentEnvironmentForTesting?.windowOwners = { $0.x > 500 ? owners : [9] }
                rig.executor.enqueue(action)
                await rig.executor.drain()
                XCTAssertEqual(rig.input.clicks.count + rig.input.drags.count, passes ? 1 : 0, "\(String(describing: owners)) \(action.shortDescription)")
            }
        }
        let point = CGPoint(x: 50, y: 50), here = CGRect(x: 0, y: 0, width: 100, height: 100), away = here.offsetBy(dx: 200, dy: 0)
        let windows = [ScreenWindow(pid: 1, layer: 25, frame: here), .init(pid: 2, layer: 3, frame: here), .init(pid: 3, layer: 0, frame: away),
                       .init(pid: 4, layer: 0, frame: here, alpha: 0), .init(pid: 5, layer: 0, frame: here), .init(pid: 6, layer: 0, frame: here)]
        XCTAssertEqual(ScreenWindow.owners(at: point, in: windows, ownPID: 1), [2, 5], "nothing behind the first ordinary window")
        XCTAssertEqual(ScreenWindow.menuOwners(in: windows + [.init(pid: 7, layer: 101, frame: here)]), [7])
    }

    func testATerminalUnderTheDraggedIconGetsNoDrop() async throws {
        for target in [Target.point(CGPoint(x: 590, y: 256)), .element(13)] {
            // 5 is a process without an app; nil is a list that can't be read.
            for (under, covers) in [([pid_t(9), 77], true), ([9, 5], true), (nil, true), ([9], false)] as [([pid_t]?, Bool)] {
                var isDown = false
                let rig = try makeRig()
                defer { rig.cleanup() }
                // All that can be read is the icon, which moves with the pointer.
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                    ActuationAX.HitElement(element: AXUIElementCreateApplication(6002), pid: 9,
                                           info: UIElementInfo(id: 0, role: "AXImage", label: "Dokument.pdf", frame: .zero), dialog: nil)
                })
                rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 77 ? "com.apple.Terminal" : $0 == 5 ? nil : "com.apple.finder" }
                rig.executor.consentEnvironmentForTesting?.windowOwners = { isDown && $0.x > 500 ? under : [9] }
                rig.input.onDrag = { isDown = true }
                let start = CGPoint(x: 100, y: 100)
                rig.executor.enqueue(.drag(from: .point(start), to: target))
                await rig.executor.drain()
                XCTAssertEqual(rig.input.drags.count, 1)
                XCTAssertEqual(rig.input.drags.first?.1 == start, covers, target.shortDescription)
                XCTAssertEqual(rig.delegate.failures.map(\.1), covers ? [ConsentGuard.stopMessage(for: .changed)] : [], target.shortDescription)
            }
        }
    }

    func testTheMiddleButtonLooksUnderWhatLetsTheMouseThrough() async throws {
        for (owners, passes) in [([pid_t(9), 77], false), ([9, 5], false), (nil, false), ([9], true), ([5], true)] as [([pid_t]?, Bool)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            let reader: pid_t = owners == [5] ? 5 : 9 // an app without a bundle may still say what is there
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                ActuationAX.HitElement(element: AXUIElementCreateApplication(6002), pid: reader,
                                       info: UIElementInfo(id: 0, role: "AXImage", label: "", frame: .zero), dialog: nil)
            })
            rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 77 ? "com.apple.Terminal" : $0 == 5 ? nil : "com.apple.finder" }
            rig.executor.consentEnvironmentForTesting?.windowOwners = { _ in owners }
            rig.executor.enqueue(.click(.point(CGPoint(x: 590, y: 256)), button: .middle, count: 1, modifiers: []))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, passes ? 1 : 0, "\(String(describing: owners)): \(rig.delegate.failures)")
        }
    }

    func testAModelsQuestionComesBeforeAFieldIsReplaced() async throws {
        let cases: [(approve: Bool, laterField: pid_t, focused: pid_t, replaces: Bool)] = [
            (true, 6001, 6001, true), (true, 6002, 6002, false), (false, 6001, 6001, false),
            (true, 6001, 6002, false), // the click puts the keyboard into another field
        ]
        for (approve, laterField, focused, replaces) in cases {
            let rig = try makeRig()
            defer { rig.cleanup() }
            var field = pid_t(6001)
            let form = FakeForm()
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
                ActuationAX.HitElement(element: AXUIElementCreateApplication(field), pid: form.pid,
                                       info: UIElementInfo(id: 0, role: "AXTextField", label: "Title", frame: .zero), dialog: nil)
            })
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                ActuationAX.FocusedField(element: AXUIElementCreateApplication(focused), role: "AXTextField", security: .notSecure)
            }
            rig.executor.consentEnvironmentForTesting?.focusRelation = { now, target in
                now.map { CFEqual($0, target) } == true ? .same : .different
            }
            // The question is left to `set`, which last saw a chat and turns out to be in another app.
            rig.resolver.appName = "Messages"
            rig.resolver.bundleID = "com.apple.MobileSMS"
            rig.delegate.onPrompt = { message in
                guard message == "Change the title?" else { return false } // the Return at the end asks for itself
                XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty, "nothing is touched before the answer")
                field = laterField // the page puts another field at the same point
                return approve
            }
            rig.executor.enqueue(.confirm("Change the title?"))
            rig.executor.enqueue(.set(.point(CGPoint(x: 590, y: 256)), "hello\n"))
            await rig.executor.drain()
            let name = "\(approve) \(laterField) \(focused): \(rig.delegate.failures)"
            XCTAssertEqual(rig.delegate.prompts.first, "Change the title?", name)
            XCTAssertEqual(rig.delegate.prompts.count, replaces ? 2 : 1, name)
            XCTAssertEqual(rig.input.typed.joined(), replaces ? "hello" : "", name)
            XCTAssertEqual(rig.input.keys.first, replaces ? [KeyCombo(modifiers: [.command], key: "a")] : nil, name)
            XCTAssertEqual(rig.input.clicks.count, replaces || focused != laterField ? 1 : 0, name)
            if approve, laterField != 6001 { XCTAssertEqual(rig.delegate.failures.map(\.1), [ConsentGuard.stopMessage(for: .changed)], name) }
        }
    }

    func testAStoppedDragIsCancelledBeforeTheButtonGoesUp() async {
        let controller = InputController()
        var posted: [CGEvent] = []
        controller.postForTesting = { posted.append($0) }
        let start = CGPoint(x: 10, y: 10)
        let drag = Task {
            await controller.drag(from: start, to: CGPoint(x: 600, y: 600), duration: 5) {
                XCTAssertTrue(Task.isCancelled)
                await controller.press([KeyCombo(key: "a")]) // sends nothing after a Stop
                controller.cancelDrag()
                return start
            }
        }
        while posted.count < 3 { await Task.yield() }
        drag.cancel()
        await drag.value
        let keys = posted.enumerated().filter { $0.element.type == .keyDown }
        XCTAssertEqual(keys.map { $0.element.getIntegerValueField(.keyboardEventKeycode) }, [53])
        XCTAssertLessThan(keys.first?.offset ?? .max, posted.lastIndex { $0.type == .leftMouseUp } ?? 0)
    }

    func testTextWithATabDoesNotSkipTheModelsQuestion() async throws {
        let result = try await runInBrowser([.confirm("Run it?"), .type("git\tpush -f")], form: chatForm(), approve: false)
        XCTAssertEqual(result.delegate.prompts, ["Run it?"])
        XCTAssertTrue(result.input.typed.isEmpty)
    }

    func testAModelsQuestionBeforeMovingAWindowIsAsked() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, hitElement: { _ in
            ActuationAX.HitElement(element: AXUIElementCreateApplication(6002), pid: 4242,
                                   info: UIElementInfo(id: 0, role: "AXToolbar", label: "", frame: .zero), dialog: nil, grip: .window)
        })
        rig.executor.enqueue(.confirm("Move the window?"))
        rig.executor.enqueue(.drag(from: .point(CGPoint(x: 100, y: 100)), to: .element(12)))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts, ["Move the window?"])
        XCTAssertEqual(rig.input.drags.count, 1, "\(rig.delegate.failures)")
    }

    func testTheReturnInATextIsNotSentWithoutTheModelsQuestion() async throws {
        var form = chatForm()
        form.bundleID = "com.apple.TextEdit"
        form.appName = "TextEdit"
        for approve in [true, false] {
            let result = try await runInBrowser([.confirm("Send it?"), .type("rm -rf x\n")], form: form, approve: approve)
            XCTAssertFalse(result.delegate.prompts.isEmpty)
            if !approve { XCTAssertFalse(sentReturn(result.input)) }
        }
    }

    func testAModelConfirmIsSkippedOnlyForAQuestionAboutTheFirstKey() async throws {
        let up = KeyCombo(key: "up"), enter = KeyCombo(key: "return")
        for (combos, prompts) in [([enter], 1), ([up, enter], 2), ([cmdV], 1), ([up, cmdV], 2)] {
            let result = try await runInBrowser([.confirm("Run it?"), .key(combos)], form: terminalForm())
            XCTAssertEqual(result.delegate.prompts.count, prompts, "\(combos)")
        }
        // The question was left to the key, but by then the terminal is gone and a plain paste asks nothing: the model's is asked.
        for approve in [true, false] {
            let moved = try await runInBrowser([.confirm("Paste it?"), .key([cmdV])], form: terminalForm(), approve: approve,
                                               beforeJudging: { $0 = self.chatForm() })
            XCTAssertEqual(moved.delegate.prompts, ["Paste it?"])
            XCTAssertEqual(moved.input.keys.count, approve ? 1 : 0)
        }
        // It is owed by the next action only.
        let after = try await runInBrowser([.confirm("Paste it?"), .key([cmdV]), .key([up])], form: terminalForm())
        XCTAssertEqual(after.input.keys.count, 2)
        // With a no to the model's question, the harmless first key stays unsent too.
        let refused = try await runInBrowser([.confirm("Run it?"), .key([up, enter])], form: terminalForm(), approve: false)
        XCTAssertTrue(refused.input.keys.isEmpty)
    }

    func testADragCannotStartOnAMenu() async throws {
        for role in RiskGate.menuOpenerRoles {
            let result = try await runDrag(end: nil, startRole: role)
            XCTAssertTrue(result.input.drags.isEmpty && result.delegate.prompts.isEmpty, role)
            XCTAssertEqual(result.delegate.failures.first?.1.contains("menu or pop-up button"), true, role)
        }
    }

    func testTheButtonIsReleasedWhereTheCheckSays() async {
        let controller = InputController()
        var posted: [(CGEventType, CGPoint)] = []
        controller.postForTesting = { posted.append(($0.type, $0.location)) }
        let start = CGPoint(x: 10, y: 10), end = CGPoint(x: 60, y: 60)
        await controller.drag(from: start, to: end, duration: 0.01) {
            XCTAssertFalse(posted.contains { $0.0 == .leftMouseUp })
            return start
        }
        XCTAssertEqual(posted.last?.0, .leftMouseUp)
        XCTAssertEqual(posted.last?.1, start)
    }

    func testAModelConfirmDoesNotStandInForTheBrowserChatQuestion() async throws {
        for action in [Action.key([KeyCombo(key: "return")]), .type("\n")] {
            var prompts = 0
            let result = try await runInBrowser([.confirm("Send the message?"), action], form: chatForm()) { _ in prompts += 1 }
            XCTAssertEqual(prompts, 2)
            XCTAssertTrue(result.delegate.prompts.last?.contains("web.whatsapp.com") ?? false)
        }
    }

    func testStopDuringConsentPreventsSideEffects() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let form = FakeForm()
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in
            rig.executor.cancelAll()
            return true
        }
        rig.executor.enqueue(click(9))
        rig.executor.enqueue(click(13))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 0)
    }

    // MARK: Password fields

    private typealias Field = ActuationAX.FocusedField

    /// A synthetic focus: `id` only tells elements apart, nothing is ever read from it.
    private func field(_ id: pid_t, _ security: ActuationAX.FieldSecurity = .notSecure, labels: [String] = [],
                       role: String = "AXTextField") -> Field {
        Field(element: AXUIElementCreateApplication(id), role: role, security: security, labels: labels)
    }

    private var passwordFields: [Field] {
        [field(5001, .secure), field(5001, .secure, labels: ["PIN"]), field(5001, labels: ["Hasło"]),
         field(5001, labels: ["", "Confirm password"])]
    }

    private let cmdV = KeyCombo(modifiers: [.command], key: "v")

    /// The cautious mode: text asks after a Tab or Return that showed no new field. Off by default.
    private var askingRules: ActionExecutor.FocusRules {
        .init(asksAfterReturnThatKeptFocus: true, asksAfterTabThatKeptFocus: true)
    }

    /// Runs `actions` with a fixed or changing focus and returns the rig for checks.
    private func runActions(_ actions: [Action], confirmEveryChange: Bool = false, approve: Bool = true,
                     hit: UIElementInfo? = nil, keyTarget: (@MainActor (String) async -> LiveKeyCheck.Target?)? = nil,
                     rules: ActionExecutor.FocusRules = .init(), focus: @escaping (RecordedInput) -> Field) async throws
        -> (input: RecordedInput, delegate: FakeDelegate) {
        let rig = try makeRig(confirmEveryChange: confirmEveryChange)
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: keyTarget, hitElement: { _ in
            hit.map { ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242, info: $0, dialog: nil) }
        })
        let input = rig.input
        rig.executor.focusRulesForTesting = rules
        rig.executor.consentEnvironmentForTesting?.focusedField = { focus(input) }
        rig.delegate.onPrompt = { _ in approve }
        for action in actions { rig.executor.enqueue(action) }
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    private func assertPasswordRefused(_ delegate: FakeDelegate, _ message: String = "",
                                       file: StaticString = #filePath, line: UInt = #line) {
        // A second line may say how much had already gone into the field before it.
        XCTAssertEqual(delegate.failures.map { $0.1.components(separatedBy: "\n")[0] }, [ConsentGuard.stopMessage(for: .password)],
                       message, file: file, line: line)
        XCTAssertTrue(delegate.prompts.isEmpty, "a password is refused, never asked about \(message)", file: file, line: line)
    }

    func testTypeKeysAndPasteAreRefusedInPasswordFieldsWithOrWithoutConsent() async throws {
        let actions: [Action] = [
            .type("synthetic"), .type(String(repeating: "x", count: 401)),
            .key([KeyCombo(key: "s"), KeyCombo(key: "y")]), .key([KeyCombo(modifiers: [.shift], key: "s")]),
            .key([KeyCombo(key: "space")]), .key([cmdV]), .key([KeyCombo(modifiers: [.command, .shift], key: "v")]),
        ]
        for password in passwordFields {
            for action in actions {
                for everyChange in [false, true] {
                    let result = try await runActions([action], confirmEveryChange: everyChange) { _ in password }
                    assertPasswordRefused(result.delegate, action.shortDescription)
                    XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty, action.shortDescription)
                }
            }
        }
    }

    func testSetIsRefusedBeforeClickingAPasswordField() async throws {
        for everyChange in [false, true] {
            for (subrole, label) in [("AXSecureTextField", "PIN"), (nil, "Hasło")] as [(String?, String)] {
                let rig = try makeRig(confirmEveryChange: everyChange)
                defer { rig.cleanup() }
                rig.resolver.elements[9]?.role = "AXTextField"
                rig.resolver.elements[9]?.subrole = subrole
                rig.resolver.elements[9]?.label = label
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                rig.executor.enqueue(.set(.element(9), "synthetic"))
                await rig.executor.drain()
                assertPasswordRefused(rig.delegate, label)
                XCTAssertTrue(rig.input.moves.isEmpty && rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
            }
            // A coordinate target: what is under the point decides.
            let info = UIElementInfo(id: 0, role: "AXTextField", label: "Password", frame: .zero)
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "")], confirmEveryChange: everyChange, hit: info) { _ in
                self.field(5002)
            }
            assertPasswordRefused(result.delegate, "point")
            XCTAssertTrue(result.input.clicks.isEmpty && result.input.keys.isEmpty)
        }
    }

    func testSetStopsBeforeSelectAllAndDeleteWhenThePasswordFieldTookTheFocus() async throws {
        let unlabelled = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        for text in ["synthetic", ""] {
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), text)], hit: unlabelled) { _ in
                self.field(5001, .secure)
            }
            assertPasswordRefused(result.delegate)
            XCTAssertEqual(result.input.clicks.count, 1)
            XCTAssertTrue(result.input.keys.isEmpty && result.input.typed.isEmpty, "no ⌘A, Delete or text")
        }
    }

    func testTabInsideTypedTextStopsAtThePasswordField() async throws {
        for password in passwordFields {
            let result = try await runActions([.type("user\tsynthetic\n")]) { input in
                input.typed.contains("user\t") ? password : self.field(5000, labels: ["Login"])
            }
            assertPasswordRefused(result.delegate)
            XCTAssertEqual(result.input.typed, ["user\t"])
            XCTAssertFalse(result.delegate.descriptions.contains { $0.contains("synthetic") })
        }
    }

    func testTabBetweenKeysStopsAtThePasswordField() async throws {
        let result = try await runActions([.key([KeyCombo(key: "a"), KeyCombo(key: "tab"), KeyCombo(key: "b")])]) { input in
            input.keys.contains([KeyCombo(key: "tab")]) ? self.field(5001, .secure) : self.field(5000)
        }
        assertPasswordRefused(result.delegate)
        XCTAssertEqual(result.input.keys, [[KeyCombo(key: "a")], [KeyCombo(key: "tab")]])
        XCTAssertEqual(result.delegate.descriptions, [L10n.tr("executor.activity.type_unknown")], "the keys are not shown")
    }

    /// Apps report the new focus a little after the Tab; the next command must not trust the old field.
    func testTextAfterATabFromAnEarlierCommandWaitsForTheFocusToMove() async throws {
        for next in [Action.type("synthetic"), .key([cmdV])] {
            var readsAfterTab = 0
            let tab = KeyCombo(key: "tab")
            let result = try await runActions([.key([tab]), next]) { input in
                guard input.keys.contains([tab]) else { return self.field(5000) }
                readsAfterTab += 1
                return readsAfterTab > 4 ? self.field(5001, .secure) : self.field(5000)
            }
            assertPasswordRefused(result.delegate, next.shortDescription)
            XCTAssertEqual(result.input.keys, [[tab]])
            XCTAssertTrue(result.input.typed.isEmpty)
        }
    }

    func testAFieldThatTurnsIntoAPasswordFieldDuringTheQuestionIsRefused() async throws {
        for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let rig = try makeRig(confirmEveryChange: true)
            defer { rig.cleanup() }
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            var current = field(5001)
            rig.executor.consentEnvironmentForTesting?.focusedField = { current }
            rig.delegate.onPrompt = { _ in current = self.field(5001, .secure); return true }
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .password)])
            XCTAssertTrue(rig.input.typed.isEmpty && rig.input.keys.isEmpty)
        }
    }

    func testAFieldOfUnknownKindAsksForTypeKeysAndPaste() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let approved = try await runActions([action]) { _ in self.field(4242, .unknown) }
            XCTAssertEqual(approved.delegate.prompts.count, 1, action.shortDescription)
            XCTAssertTrue(approved.delegate.failures.isEmpty, action.shortDescription)
            XCTAssertEqual(approved.input.typed.count + approved.input.keys.count, 1, action.shortDescription)

            let declined = try await runActions([action], approve: false) { _ in self.field(4242, .unknown) }
            XCTAssertEqual(declined.delegate.prompts.count, 1, action.shortDescription)
            XCTAssertTrue(declined.input.typed.isEmpty && declined.input.keys.isEmpty, action.shortDescription)
        }
        // The question about a character key names the app, not the character.
        let key = try await runActions([.key([KeyCombo(key: "s")])]) { _ in self.field(4242, .unknown) }
        XCTAssertEqual(key.delegate.prompts.first?.contains(L10n.format("risk.consent.type_into", "Mail")), true)
        XCTAssertEqual(key.delegate.prompts.first?.contains(L10n.format("risk.consent.shortcut_key", "s")), false)
        // Keys that enter no text don't ask.
        let tab = try await runActions([.key([KeyCombo(key: "tab"), KeyCombo(key: "left")])]) { _ in self.field(4242, .unknown) }
        XCTAssertTrue(tab.delegate.prompts.isEmpty)
        XCTAssertEqual(tab.input.keys, [[KeyCombo(key: "tab")], [KeyCombo(key: "left")]])
    }

    func testPINAndCVVFieldsBehaveAsBefore() async throws {
        for label in ["PIN", "CVV", "Numer karty", "Kod SMS"] {
            for action in [Action.type("1234"), .key([KeyCombo(key: "1")]), .key([cmdV])] {
                let result = try await runActions([action]) { _ in self.field(4242, labels: [label]) }
                XCTAssertTrue(result.delegate.prompts.isEmpty && result.delegate.failures.isEmpty, label)
                XCTAssertEqual(result.input.typed.count + result.input.keys.count, 1, label)
            }
            // `set` still asks about the listed field, as a sensitive one.
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.resolver.elements[9]?.role = "AXTextField"
            rig.resolver.elements[9]?.label = label
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.delegate.onPrompt = { _ in false }
            rig.executor.enqueue(.set(.element(9), "1234"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1, label)
            XCTAssertFalse(rig.delegate.prompts.first?.contains("1234") ?? true, label)
            XCTAssertTrue(rig.delegate.failures.isEmpty && rig.input.clicks.isEmpty, label)
        }
    }

    func testClickThatOnlyFocusesAPasswordFieldIsAllowed() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.subrole = "AXSecureTextField"
        rig.resolver.elements[9]?.label = "Hasło"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.enqueue(click(9))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.clicks.count, 1)
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.delegate.failures.isEmpty)
    }

    /// "Wklej" said by the user is the user's own paste, not the model's.
    func testTheUsersOwnInstantPasteIsNotTheModels() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001, .secure) }
        rig.executor.enqueueInstant(.key([cmdV]))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.keys, [[cmdV]])
        _ = rig.executor.takeFeedback()
        rig.executor.enqueue(.key([cmdV]))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertEqual(rig.input.keys, [[cmdV]])
    }

    func testFocusReadingUsesTheLabelsAndFailsToUnknown() throws {
        let element = AXUIElementCreateApplication(5001)
        func read(_ values: [Any]) -> Field { ActuationAX.focusedField(element, values: values.map { $0 as AnyObject }) }
        func axError(_ error: AXError) throws -> AXValue {
            var error = error
            return try XCTUnwrap(AXValueCreate(.axError, &error))
        }
        let none = try axError(.noValue)
        let timedOut = try axError(.cannotComplete)
        XCTAssertTrue(read(["AXTextField", "AXSecureTextField", none, none, none]).isPassword)
        for position in 2...4 {
            var values: [Any] = ["AXTextField", none, none, none, none]
            XCTAssertFalse(read(values).isPassword)
            XCTAssertEqual(read(values).security, .notSecure, "missing attributes are not failures")
            values[position] = "Hasło"
            XCTAssertTrue(read(values).isPassword)
        }
        XCTAssertFalse(read(["AXButton", none, "Forgot password?", none, none]).isPassword)
        XCTAssertFalse(read(["AXTextField", none, "PIN", none, none]).isPassword)
        XCTAssertEqual(read(["AXTextField", none, timedOut, none, none]).security, .unknown)
        XCTAssertEqual(read([]).security, .unknown)
    }

    // MARK: Password fields: audit round 1

    private let plainFieldTarget: @MainActor (String) async -> LiveKeyCheck.Target? = { _ in
        LiveKeyCheck.Target(focused: .init(id: 1, role: "AXTextField", label: "Login", frame: .zero), defaultButton: nil).toldByName
    }

    /// What the real `InputController` would post; nothing reaches the system.
    private final class PostedEvents {
        var downs: [CGEvent] = []
        var text: String {
            downs.map { event in
                var length = 0
                var units = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                return String(utf16CodeUnits: units, count: length)
            }.joined()
        }
    }

    /// The production typing and pasting code with a private pasteboard and recorded events.
    private func makeControllerRig() throws -> (executor: ActionExecutor, delegate: FakeDelegate, controller: InputController,
                                                settings: AppSettings, posted: PostedEvents, board: NSPasteboard, cleanup: () -> Void) {
        let controller = InputController()
        let posted = PostedEvents()
        let board = NSPasteboard.withUniqueName()
        board.clearContents()
        board.setString("user clipboard", forType: .string)
        controller.postForTesting = { if $0.type == .keyDown { posted.downs.append($0) } }
        controller.pasteboardForTesting = board
        controller.textProbeForTesting = { nil }
        let rig = try makeRig(controller: controller)
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.inputHooksForTesting?.type = nil
        rig.executor.inputHooksForTesting?.willPaste = nil
        return (rig.executor, rig.delegate, controller, rig.settings, posted, board, {
            rig.cleanup()
            board.clearContents() // a pending clipboard restore then leaves it alone
        })
    }

    func testFocusThatMovesBetweenUnicodeChunksStopsTheRest() async throws {
        let text = String(repeating: "abcd", count: 10)
        for password in passwordFields {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            rig.executor.consentEnvironmentForTesting?.focusedField = { rig.posted.downs.isEmpty ? self.field(4242) : password }
            rig.executor.enqueue(.type(text))
            await rig.executor.drain()
            assertPasswordRefused(rig.delegate)
            XCTAssertEqual(rig.posted.text, String(text.prefix(16)), "only the first chunk")
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, text)
        XCTAssertTrue(rig.delegate.failures.isEmpty)
    }

    func testAFieldThatTurnsIntoAPasswordFieldDuringThePasteGetsNothing() async throws {
        let text = String(repeating: "x", count: 401)
        let turned = [field(4242, .secure), field(4242, labels: ["Password"])]
        for password in turned {
            // While the text state is read, and once the text is already on the pasteboard.
            for lateChange in [false, true] {
                let rig = try makeControllerRig()
                defer { rig.cleanup() }
                var current = field(4242)
                if !lateChange { rig.controller.textProbeForTesting = { current = password; return nil } }
                rig.executor.consentEnvironmentForTesting?.focusedField = {
                    if lateChange, rig.board.string(forType: .string) == text { current = password }
                    return current
                }
                rig.executor.enqueue(.type(text))
                await rig.executor.drain()
                assertPasswordRefused(rig.delegate, "late: \(lateChange)")
                XCTAssertTrue(rig.posted.downs.isEmpty, "no ⌘V")
                XCTAssertEqual(rig.board.string(forType: .string), "user clipboard")
            }
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.failures.isEmpty)
        XCTAssertTrue(rig.posted.downs.contains { $0.flags.contains(.maskCommand) }, "an ordinary field still gets the paste")
    }

    func testTextAfterATabThatNeverMovedTheFocusAsksFirst() async throws {
        for role in ["AXTextField", "AXTextArea"] {
            let approved = try await runActions([.type("a\tsynthetic")], rules: askingRules) { _ in self.field(5000, role: role) }
            XCTAssertEqual(approved.delegate.prompts.count, 1, role)
            XCTAssertFalse(approved.delegate.prompts.first?.contains("synthetic") ?? true, role)
            XCTAssertFalse(approved.delegate.descriptions.contains { $0.contains("synthetic") }, role)
            XCTAssertEqual(approved.input.typed, ["a\t", "synthetic"], role)

            let declined = try await runActions([.type("a\tsynthetic")], approve: false, rules: askingRules) { _ in self.field(5000, role: role) }
            XCTAssertEqual(declined.input.typed, ["a\t"], role)
        }
        let tab = KeyCombo(key: "tab")
        for next in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
            let declined = try await runActions([.key([tab]), next], approve: false, rules: askingRules) { _ in self.field(5000) }
            XCTAssertEqual(declined.delegate.prompts.count, 1, next.shortDescription)
            XCTAssertEqual(declined.input.keys, [[tab]], next.shortDescription)
            XCTAssertTrue(declined.input.typed.isEmpty, next.shortDescription)
        }
        // A Return after such a Tab settles nothing.
        let returned = try await runActions([.type("a\t\nsynthetic")], approve: false, keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(returned.delegate.prompts.count, 1)
        XCTAssertEqual(returned.input.typed, ["a\t", "\n"])
    }

    /// In a two-step sign-in the app may still report the single-line field Return has left.
    func testAReturnThatKeepsTheFocusAsksInASingleLineFieldOnly() async throws {
        let area = try await runActions([.type("a\nb")], keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000, role: "AXTextArea") }
        XCTAssertTrue(area.delegate.prompts.isEmpty && area.delegate.failures.isEmpty)
        XCTAssertEqual(area.input.typed, ["a", "\n", "b"])

        let line = try await runActions([.type("a\nsynthetic")], approve: false, keyTarget: plainFieldTarget, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(line.delegate.prompts.count, 1)
        XCTAssertFalse(line.delegate.prompts.first?.contains("synthetic") ?? true)
        XCTAssertEqual(line.input.typed, ["a", "\n"])
    }

    func testAnUnconfirmedTabOutlivesTheBatchButNotTheTask() async throws {
        for taskEnds in [false, true] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
            rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
            await rig.executor.drain()
            _ = rig.executor.takeFeedback()
            if taskEnds { rig.executor.taskEnded() }
            rig.executor.enqueue(.type("text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, taskEnds ? 0 : 1)
            XCTAssertEqual(rig.input.typed, ["text"])

            // The approved text settled it.
            rig.executor.enqueue(.type("more"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, taskEnds ? 0 : 1)
        }
    }

    /// A click proves nothing about an earlier Tab unless the clicked text field has the focus.
    func testOnlyAClickedTextFieldThatHasTheFocusSettlesAnUnconfirmedTab() async throws {
        let missed = try await runActions([.key([KeyCombo(key: "tab")]), click(13), .type("synthetic")], approve: false, rules: askingRules) { _ in self.field(5000) }
        XCTAssertEqual(missed.delegate.prompts.count, 1, "the button didn't take the focus")
        XCTAssertTrue(missed.input.typed.isEmpty)

        for (relation, asks) in [(SetFocusCheck.FocusRelation.same, false), (.different, true)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusRelation = { _, _ in relation }
            for action in [.key([KeyCombo(key: "tab")]), click(9), .type("text")] as [Action] { rig.executor.enqueue(action) }
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, 1)
            XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0)
            XCTAssertTrue(rig.delegate.failures.isEmpty)
        }
    }

    func testEveryTabOfARunIsChecked() async throws {
        let typed = try await runActions([.type("login\t\tsynthetic")]) { input in
            switch input.typed.count {
            case 0: return self.field(5000)
            case 1: return self.field(5001, .secure)
            default: return self.field(5002)
            }
        }
        assertPasswordRefused(typed.delegate)
        XCTAssertEqual(typed.input.typed, ["login\t"])

        // As keys, Tabs may pass the password field; the character after them goes to the field beyond it.
        let tab = KeyCombo(key: "tab"), letter = KeyCombo(key: "s")
        for (tabs, reachesText) in [(1, false), (2, true)] {
            let combos = Array(repeating: tab, count: tabs) + [letter]
            let keys = try await runActions([.key(combos)]) { input in
                let pressed = input.keys.filter { $0 == [tab] }.count
                return pressed == 1 ? self.field(5001, .secure) : self.field(5000 + pid_t(pressed))
            }
            if reachesText {
                XCTAssertTrue(keys.delegate.failures.isEmpty && keys.delegate.prompts.isEmpty)
                XCTAssertEqual(keys.input.keys, [[tab], [tab], [letter]])
            } else {
                assertPasswordRefused(keys.delegate)
                XCTAssertEqual(keys.input.keys, [[tab]])
            }
        }
    }

    func testTextAfterAReturnFromAnEarlierCommandWaitsForTheFocusToMove() async throws {
        for (first, next) in [(Action.key([KeyCombo(key: "return")]), Action.type("synthetic")),
                              (.key([KeyCombo(key: "keypadenter")]), .key([cmdV])),
                              (.type("login\n"), .type("synthetic"))] as [(Action, Action)] {
            var readsAfterReturn = 0
            let result = try await runActions([first, next], keyTarget: plainFieldTarget) { input in
                guard !input.keys.isEmpty || input.typed.contains("\n") else { return self.field(5000) }
                readsAfterReturn += 1
                return readsAfterReturn > 4 ? self.field(5001, .secure) : self.field(5000)
            }
            assertPasswordRefused(result.delegate, first.shortDescription)
            XCTAssertFalse(result.input.typed.contains("synthetic"))
            XCTAssertFalse(result.input.keys.contains([cmdV]))
        }
    }

    func testAFieldThatChangesBetweenRepeatsStopsTheRest() async throws {
        let result = try await runActions([.key([KeyCombo(key: "s", repeatCount: 3)])]) { input in
            input.keys.isEmpty ? self.field(5001) : self.field(5001, .secure)
        }
        assertPasswordRefused(result.delegate)
        XCTAssertEqual(result.input.keys, [[KeyCombo(key: "s")]])
    }

    func testSpaceIsCheckedAgainAfterReadingWhatItWouldPress() async throws {
        var current = field(5000)
        let result = try await runActions([.key([KeyCombo(key: "space")])], keyTarget: { _ in
            current = self.field(5001, .secure)
            return LiveKeyCheck.Target(focused: nil, defaultButton: nil)
        }) { _ in current }
        assertPasswordRefused(result.delegate)
        XCTAssertTrue(result.input.keys.isEmpty)
    }

    func testSetReadsEveryLabelOfItsTarget() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login", "", "Password"]) }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertTrue(rig.input.moves.isEmpty && rig.input.clicks.isEmpty && rig.input.keys.isEmpty)
        XCTAssertFalse(rig.delegate.descriptions.contains { $0.contains("synthetic") })
    }

    func testSetDoesNotClickATargetThatTurnedIntoAPasswordFieldDuringTheQuestion() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        var current = field(4242, labels: ["Login"])
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { current }
        rig.delegate.onPrompt = { _ in current = self.field(4242, .secure, labels: ["Login"]); return true }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .password)])
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
    }

    /// Element 9 as a "Login" field with a synthetic handle; every read of it is answered here.
    private func wireSetTarget(_ executor: ActionExecutor, _ resolver: FakeResolver, _ input: RecordedInput, _ clock: FakeClock,
                               form: FakeForm = FakeForm(), describe: @escaping () -> Field) {
        resolver.elements[9]?.role = "AXTextField"
        resolver.elements[9]?.label = "Login"
        resolver.axElements[9] = AXUIElementCreateApplication(4242)
        wire(form: { form }, into: executor, input: input, clock: clock)
        executor.consentEnvironmentForTesting?.elementIdentity = { _ in
            .init(role: "AXTextField", title: "Login", description: nil, enabled: true)
        }
        executor.consentEnvironmentForTesting?.currentFrame = { _ in .unavailable }
        executor.consentEnvironmentForTesting?.describeField = { _ in describe() }
    }

    func testSetHidesItsTextUntilTheTargetIsKnown() async throws {
        for everyChange in [false, true] {
            // Nothing readable under the point.
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "synthetic")], confirmEveryChange: everyChange) { _ in
                self.field(5001, .unknown)
            }
            XCTAssertEqual(result.delegate.prompts.count, everyChange ? 1 : 0)
            XCTAssertFalse((result.delegate.prompts + result.delegate.descriptions).contains { $0.contains("synthetic") })
            XCTAssertTrue(result.input.clicks.isEmpty)
        }
    }

    func testSetAsksWhenTheFocusedFieldIsOfUnknownKind() async throws {
        let info = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        for approve in [true, false] {
            let result = try await runActions([.set(.point(CGPoint(x: 50, y: 50)), "synthetic")], approve: approve, hit: info) { _ in
                self.field(5001, .unknown)
            }
            XCTAssertEqual(result.delegate.prompts.count, 1)
            XCTAssertFalse(result.delegate.prompts.first?.contains("synthetic") ?? true)
            XCTAssertEqual(result.input.typed, approve ? ["synthetic"] : [])
            XCTAssertEqual(result.input.keys.count, approve ? 1 : 0, "⌘A only after the yes")
        }
    }

    func testOnlyTheUsersOwnActionSkipsThePasswordCheckInASharedQueue() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001, .secure) }
        rig.executor.enqueueInstant(.key([cmdV]))
        rig.executor.enqueue(.key([cmdV]))
        await rig.executor.drain()
        assertPasswordRefused(rig.delegate)
        XCTAssertEqual(rig.input.keys, [[cmdV]], "the user's paste, not the model's")
    }

    func testLinkedLabelsCountAndHelpOnlyWithoutOtherLabels() {
        let bare = field(5001, labels: [""]), login = field(5001, labels: ["Login"])
        XCTAssertTrue(ActuationAX.adding(linked: ["Hasło"], help: nil, to: bare).isPassword)
        XCTAssertTrue(ActuationAX.adding(linked: ["Password"], help: nil, to: login).isPassword)
        XCTAssertTrue(ActuationAX.adding(linked: [], help: "Your password", to: bare).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: [], help: "Enter your e-mail and password", to: login).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: ["PIN"], help: nil, to: bare).isPassword)
        XCTAssertFalse(ActuationAX.adding(linked: [], help: nil, to: bare).isPassword, "no label at all is not a password")
    }

    // MARK: Password fields: audit round 2

    func testAPasswordLabelCountsOnCustomEditorsButNotOnButtons() async throws {
        for role in ["AXCell", "AXGroup", "AXDateField", "AXUnknown"] {
            for action in [Action.type("synthetic"), .key([KeyCombo(key: "s")]), .key([cmdV])] {
                let result = try await runActions([action]) { _ in self.field(5001, labels: ["Password"], role: role) }
                assertPasswordRefused(result.delegate, role)
                XCTAssertTrue(result.input.typed.isEmpty && result.input.keys.isEmpty, role)
            }
        }
        for role in ["AXButton", "AXLink", "AXWindow", "AXWebArea"] {
            XCTAssertFalse(field(5001, labels: ["Nie pamiętasz hasła?"], role: role).isPassword, role)
        }
        let space = KeyCombo(key: "space")
        let button = try await runActions([.key([space])], keyTarget: { _ in .init(focused: nil, defaultButton: nil) }) { _ in
            self.field(5001, labels: ["Nie pamiętasz hasła?"], role: "AXButton")
        }
        XCTAssertTrue(button.delegate.failures.isEmpty)
        XCTAssertEqual(button.input.keys, [[space]])
    }

    func testEveryTabKeyIsPressedOnItsOwnAlsoWithoutTextInTheSameAction() async throws {
        let tab = KeyCombo(key: "tab")
        for combos in [[tab, tab], [KeyCombo(key: "tab", repeatCount: 2)]] {
            for endsOnPassword in [false, true] {
                var readsAfterTab = 0
                var lastPressed = 0
                let result = try await runActions([.key(combos), .type("synthetic")]) { input in
                    let pressed = input.keys.count
                    if pressed != lastPressed { lastPressed = pressed; readsAfterTab = 0 }
                    readsAfterTab += 1
                    // Each Tab shows only at the fourth reading after it.
                    let landed = readsAfterTab > 3 ? pressed : max(0, pressed - 1)
                    return landed == 2 && endsOnPassword ? self.field(5002, .secure) : self.field(5000 + pid_t(landed))
                }
                XCTAssertEqual(result.input.keys, [[tab], [tab]])
                if endsOnPassword {
                    assertPasswordRefused(result.delegate)
                    XCTAssertTrue(result.input.typed.isEmpty)
                } else {
                    XCTAssertTrue(result.delegate.prompts.isEmpty && result.delegate.failures.isEmpty)
                    XCTAssertEqual(result.input.typed, ["synthetic"])
                }
            }
        }
    }

    func testSetByIDChecksTheElementTheClickWouldHit() async throws {
        for (inner, stop) in [(field(5001, .secure), true), (field(5001, labels: ["Hasło"]), true), (field(5001), false)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"], role: "AXComboBox") }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001) }
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                .init(element: AXUIElementCreateApplication(5001), pid: 4242,
                      info: .init(id: 0, role: "AXTextField", label: "", frame: .zero), dialog: nil, field: inner)
            }
            rig.executor.enqueue(.set(.element(9), "synthetic"))
            await rig.executor.drain()
            if stop {
                assertPasswordRefused(rig.delegate)
                XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.typed.isEmpty)
            } else {
                XCTAssertTrue(rig.delegate.failures.isEmpty)
                XCTAssertEqual(rig.input.clicks.count, 1)
                XCTAssertEqual(rig.input.typed, ["synthetic"])
            }
        }
    }

    func testTheFirstSetQuestionShowsOnlyTheTextForThatField() async throws {
        let rig = try makeRig(confirmEveryChange: true)
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), "example\tsynthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.prompts.first?.contains("example …"), true)
        XCTAssertFalse((rig.delegate.prompts + rig.delegate.descriptions).contains { $0.contains("synthetic") })
    }

    func testTheDiagnosticLogShowsOnlyTheExecutorsDescriptionOfText() {
        for action in [Action.type("synthetic"), .set(.element(9), "synthetic"), .key([KeyCombo(key: "s"), KeyCombo(key: "y")])] {
            let lines = [ActionLogLine.performed(action, description: "hidden"), ActionLogLine.failed(action, error: "refused")]
            XCTAssertEqual(lines, ["\(action.textEntryKind ?? "")  (hidden)", "FAILED \(action.textEntryKind ?? ""): refused"])
        }
        XCTAssertEqual(ActionLogLine.failed(click(9), error: "gone"), "FAILED Click #9: gone")
    }

    func testStoppingBetweenChunksEndsTheActionAndNotesNothing() async throws {
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        let record = rig.controller.postForTesting
        rig.controller.postForTesting = { event in
            record?(event)
            if event.type == .keyUp { rig.executor.cancelAll() } // the user stops after the first chunk
        }
        let stopped = expectation(description: "the stopped action is over")
        rig.executor.actionEndedForTesting = { stopped.fulfill() }
        rig.executor.enqueue(.type(String(repeating: "abcd", count: 10) + "\t"))
        await fulfillment(of: [stopped], timeout: 20)
        rig.executor.actionEndedForTesting = nil
        rig.controller.postForTesting = record
        // Were the Tab noted, this text would ask first.
        rig.executor.enqueue(.type("Z"))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, "abcdabcdabcdabcdZ")
        XCTAssertTrue(rig.delegate.prompts.isEmpty && rig.delegate.failures.isEmpty)
        XCTAssertTrue(rig.executor.takeFeedback().isEmpty)
    }

    func testARefusalHalfwaySaysThatTextWasSentWithoutShowingIt() async throws {
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { rig.posted.downs.isEmpty ? self.field(4242) : self.field(4242, .secure) }
        rig.executor.enqueue(.type(String(repeating: "abcd", count: 10)))
        await rig.executor.drain()
        let message = try XCTUnwrap(rig.delegate.failures.first?.1)
        XCTAssertEqual(message, ConsentGuard.stopMessage(for: .password) + "\n" + L10n.tr("executor.partial_text"))
        XCTAssertTrue(ConsentGuard.isConsentStop(message), "it still ends the task")
        XCTAssertFalse(message.contains("abcd"))
        XCTAssertFalse(message.contains(where: \.isNumber), "not even how long it was")
    }

    /// Answers `describe` from fixed values; an attribute that isn't listed doesn't exist.
    private func reader(basic: [Any], basicStatus: AXError = .success, linked: [Any]? = nil,
                        linkStatus: AXError = .noValue, linkedValue: (AXError, String?) = (.noValue, nil),
                        help: (AXError, String?) = (.noValue, nil)) -> ActuationAX.FieldReader {
        let title = AXUIElementCreateApplication(6000)
        return ActuationAX.FieldReader(values: { element, _ in
            if CFEqual(element, title) { return (linked == nil ? .cannotComplete : .success, (linked ?? []).map { $0 as AnyObject }) }
            return (basicStatus, basic.map { $0 as AnyObject })
        }, value: { _, attribute in
            switch attribute {
            case kAXTitleUIElementAttribute: return (linkStatus, linkStatus == .success ? (title as AnyObject) : nil)
            case kAXValueAttribute: return (linkedValue.0, linkedValue.1.map { $0 as AnyObject })
            case kAXHelpAttribute: return (help.0, help.1.map { $0 as AnyObject })
            default: return (.attributeUnsupported, nil)
            }
        })
    }

    func testAPasswordLabelCountsInAPartialReadingAndFailedLabelsAreUnknown() throws {
        var noValue = AXError.noValue, failed = AXError.failure
        let none = try XCTUnwrap(AXValueCreate(.axError, &noValue)), broken = try XCTUnwrap(AXValueCreate(.axError, &failed))
        let element = AXUIElementCreateApplication(5001)
        let plain: [Any] = ["AXTextField", none, "Login", none, none], bare: [Any] = ["AXTextField", none, none, none, none]
        func read(_ reader: ActuationAX.FieldReader) throws -> Field { try XCTUnwrap(ActuationAX.describe(element, using: reader)) }

        let label: [Any] = ["AXStaticText", none, none]
        // A basic attribute failed, and the linked label says password.
        let partial = try read(reader(basic: ["AXTextField", none, broken, none, none], linked: label, linkStatus: .success, linkedValue: (.success, "Password")))
        XCTAssertTrue(partial.isPassword)
        XCTAssertEqual(partial.security, .unknown)
        XCTAssertTrue(try read(reader(basic: [], basicStatus: .failure, linked: label, linkStatus: .success, linkedValue: (.success, "Hasło"))).isPassword)

        // Everything answered.
        XCTAssertEqual(try read(reader(basic: plain)).security, .notSecure)
        XCTAssertEqual(try read(reader(basic: plain, linkStatus: .attributeUnsupported)).security, .notSecure)
        XCTAssertEqual(try read(reader(basic: bare, help: (.attributeUnsupported, nil))).security, .notSecure)
        // Something didn't.
        for status in [AXError.notImplemented, .failure, .cannotComplete, .invalidUIElement] {
            XCTAssertEqual(try read(reader(basic: plain, linkStatus: status)).security, .unknown)
            XCTAssertEqual(try read(reader(basic: plain, linked: label, linkStatus: .success, linkedValue: (status, nil))).security, .unknown)
            XCTAssertEqual(try read(reader(basic: bare, help: (status, nil))).security, .unknown, "help is the only label")
            XCTAssertEqual(try read(reader(basic: plain, help: (status, nil))).security, .notSecure, "help isn't needed")
        }
        XCTAssertEqual(try read(reader(basic: plain, linked: nil, linkStatus: .success)).security, .unknown)
        XCTAssertEqual(try read(reader(basic: plain, linked: ["AXStaticText", broken, none], linkStatus: .success)).security, .unknown)
        XCTAssertNil(ActuationAX.describe(element, using: reader(basic: [], basicStatus: .cannotComplete)))
    }

    /// Apple Notes: `AXDescription` of the note's text area always fails with `.failure`.
    func testOnlyTheDescriptionOfANoteMayFailToRead() throws {
        func error(_ error: AXError) throws -> AXValue {
            var error = error
            return try XCTUnwrap(AXValueCreate(.axError, &error))
        }
        let none = try error(.attributeUnsupported), broken = try error(.failure)
        let element = AXUIElementCreateApplication(5001)
        func read(_ values: [Any], in app: String? = "com.apple.Notes") throws -> Field {
            var reader = reader(basic: values)
            reader.bundleID = { _ in app }
            return try XCTUnwrap(ActuationAX.describe(element, using: reader))
        }
        let note: [Any] = ["AXTextArea", none, none, broken, none]
        XCTAssertEqual(try read(note).security, .notSecure)
        for app in ["com.apple.Safari", "com.apple.Notes.other", nil] as [String?] {
            XCTAssertEqual(try read(note, in: app).security, .unknown)
        }
        XCTAssertEqual(try read(["AXTextField", none, none, broken, none]).security, .unknown)
        for position in [0, 1, 2, 4] {
            var values: [Any] = ["AXTextArea", none, none, none, none]
            values[position] = broken
            XCTAssertEqual(try read(values).security, .unknown, "position \(position)")
        }
        for other in [AXError.cannotComplete, .invalidUIElement, .notImplemented] {
            XCTAssertEqual(try read(["AXTextArea", none, none, error(other), none]).security, .unknown)
        }
        XCTAssertTrue(try read(["AXTextArea", none, "Password", broken, none]).isPassword, "a label that was read still counts")
        XCTAssertEqual(try read(["AXTextArea", "AXSecureTextField", none, broken, none]).security, .secure)
    }

    func testTextIsBoundToItsElementAfterAYesAndToItsAppAlways() async throws {
        let text = String(repeating: "abcd", count: 10)
        // (approved, the first field's labels, whether the text may follow the focus into another ordinary field)
        for (everyChange, labels, follows) in [(false, [], true), (true, [], false), (false, ["Numer karty"], false)] as [(Bool, [String], Bool)] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            rig.settings.confirmEveryChange = everyChange
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                rig.posted.downs.isEmpty ? self.field(4242, labels: labels) : self.field(4243)
            }
            rig.executor.enqueue(.type(text))
            await rig.executor.drain()
            XCTAssertEqual(rig.posted.text, follows ? text : String(text.prefix(16)))
            XCTAssertEqual(rig.delegate.failures.first?.1.hasPrefix(ConsentGuard.stopMessage(for: .changed)), follows ? nil : true)
        }
        let rig = try makeControllerRig()
        defer { rig.cleanup() }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
        rig.executor.consentEnvironmentForTesting?.frontmostApp = {
            if rig.posted.downs.isEmpty { return (4242, "Mail", "com.apple.mail") }
            return (4300, "Other", "example.other")
        }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        XCTAssertEqual(rig.posted.text, String(text.prefix(16)))
        XCTAssertEqual(rig.delegate.failures.first?.1.hasPrefix(ConsentGuard.stopMessage(for: .changed)), true)
    }

    func testInsertedTextIsRecognizedOnlyWhenLengthAndCaretAgree() {
        let before = ActuationAX.TextState(length: 10, selectionLocation: 4, selectionLength: 2)
        func after(_ length: Int?, _ location: Int?, _ selection: Int? = 0) -> Bool {
            ActuationAX.TextState(length: length, selectionLocation: location, selectionLength: selection).shows(inserted: 3, since: before)
        }
        XCTAssertTrue(after(11, 7))
        XCTAssertFalse(after(11, nil, nil), "the length alone is no proof")
        XCTAssertFalse(after(nil, 7), "nor is the caret alone")
        XCTAssertFalse(after(10, 7))
        XCTAssertFalse(after(11, 6))
        XCTAssertFalse(after(11, 7, 1), "something is selected")
        XCTAssertFalse(after(10, 4, 2), "nothing changed")
        XCTAssertFalse(after(nil, nil, nil), "nothing to go by")
    }

    func testAnIndentInATextAreaAsksOnlyWithoutProofThatTheTabWentIn() async throws {
        // How many units the text area reports for the Tab itself: 1 is an indent, 0 may be a slow focus change.
        for (tabUnits, role, asks) in [(1, "AXTextArea", false), (0, "AXTextArea", true), (4, "AXTextArea", true), (1, "AXTextField", true)] {
            for asKeys in [false, true] {
                let rig = try makeRig()
                defer { rig.cleanup() }
                rig.executor.focusRulesForTesting = askingRules
                wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
                rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000, role: role) }
                rig.executor.consentEnvironmentForTesting?.textState = { _ in
                    let typed = rig.input.typed.joined()
                    let tabs = typed.filter { $0 == "\t" }.count + rig.input.keys.joined().filter { $0.key == "tab" }.count
                    let length = typed.filter { $0 != "\t" }.count + tabs * tabUnits
                    return .init(length: length, selectionLocation: length, selectionLength: 0)
                }
                let actions: [Action] = asKeys ? [.type("a"), .key([KeyCombo(key: "tab")]), .type("b")] : [.type("a\tb")]
                for action in actions { rig.executor.enqueue(action) }
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0, "\(role) \(tabUnits) keys: \(asKeys)")
                XCTAssertTrue(rig.delegate.failures.isEmpty)
            }
        }
    }

    func testAnUnconfirmedTabIsWaitedForOnce() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
        let start = rig.clock.now
        rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
        rig.executor.enqueue(.key([KeyCombo(key: "a")]))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertGreaterThanOrEqual(rig.clock.now - start, 0.25)
        XCTAssertLessThan(rig.clock.now - start, 0.4, "the activity line and the key share one wait")
    }

    /// Holds the wait after ⌘V until the test lets it go.
    private final class Gate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var isOpen = false
        @MainActor func wait() async {
            if !isOpen { await withCheckedContinuation { waiter = $0 } }
        }
        @MainActor func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    func testTheClipboardAfterAStoppedPasteAndAfterSomeoneElseWroteToIt() async throws {
        let text = String(repeating: "x", count: 401)
        for otherCopy in [false, true] {
            let rig = try makeControllerRig()
            defer { rig.cleanup() }
            let gate = Gate()
            rig.controller.pasteLandingForTesting = { await gate.wait() }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            let record = rig.controller.postForTesting
            rig.controller.postForTesting = { event in
                record?(event)
                if event.type == .keyDown, event.flags.contains(.maskCommand) { rig.executor.cancelAll() } // stopped once ⌘V is out
            }
            let stopped = expectation(description: "the stopped paste is over")
            rig.executor.actionEndedForTesting = { stopped.fulfill() }
            rig.executor.enqueue(.type(text))
            await fulfillment(of: [stopped], timeout: 20)
            XCTAssertEqual(rig.board.string(forType: .string), text, "the app may still be reading it")
            if otherCopy {
                rig.board.clearContents()
                rig.board.setString("copied meanwhile", forType: .string)
            }
            let restore = try XCTUnwrap(rig.controller.pasteRestoreForTesting)
            gate.open()
            await restore.value
            XCTAssertEqual(rig.board.string(forType: .string), otherCopy ? "copied meanwhile" : "user clipboard")
            XCTAssertTrue(rig.delegate.failures.isEmpty)
        }
    }

    func testSetFocusesWithoutAClickThroughTheInjectedCalls() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
        var focused = 0
        rig.executor.consentEnvironmentForTesting?.focusElement = { _ in focused += 1; return true }
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, labels: ["Login"]) }
        rig.executor.enqueue(.set(.element(9), "text"))
        await rig.executor.drain()
        XCTAssertEqual(focused, 1)
        XCTAssertTrue(rig.input.clicks.isEmpty && rig.delegate.failures.isEmpty)
        XCTAssertEqual(rig.input.typed, ["text"])
    }

    // MARK: Password fields: audit round 3

    func testCharactersAfterAReturnAreNotShown() async throws {
        let keys = ["return", "a", "b", "c"].map { KeyCombo(key: $0) }
        let result = try await runActions([.key(keys)], approve: false, keyTarget: plainFieldTarget) { _ in self.field(5000) }
        XCTAssertEqual(result.delegate.descriptions, [L10n.tr("executor.activity.type_unknown")])
        XCTAssertEqual(ActionLogLine.performed(.key(keys), description: result.delegate.descriptions[0]),
                       "key  (\(L10n.tr("executor.activity.type_unknown")))")
    }

    func testSetByIDNeedsACompleteReadingOfWhatTheClickWouldHit() async throws {
        let secure = UIElementInfo(id: 0, role: "AXTextField", subrole: "AXSecureTextField", label: "", frame: .zero)
        let plain = UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero)
        // The first reading said protected and the second one failed; only the second one failed; nothing was read.
        for (info, reason) in [(secure, .password), (plain, .unverifiable), (nil, .unverifiable)] as [(UIElementInfo?, ConsentStopReason)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                info.map {
                    ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242, info: $0, dialog: nil,
                                           field: self.field(5001, .unknown))
                }
            }
            rig.executor.enqueue(.set(.element(9), "synthetic"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: reason)])
            XCTAssertTrue(rig.input.clicks.isEmpty && rig.input.keys.isEmpty && rig.input.typed.isEmpty)
        }
    }

    func testSetByIDReadsAnIncompleteHitOnceMoreBeforeStopping() async throws {
        for (failures, clicks) in [(1, 1), (2, 0)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5001) }
            var failuresLeft = failures
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in
                var security = ActuationAX.FieldSecurity.notSecure
                if !rig.input.moves.isEmpty, failuresLeft > 0 { // the readings right before the click
                    failuresLeft -= 1
                    security = .unknown
                }
                return ActuationAX.HitElement(element: AXUIElementCreateApplication(5001), pid: 4242,
                                              info: UIElementInfo(id: 0, role: "AXTextField", label: "", frame: .zero), dialog: nil,
                                              field: self.field(5001, security))
            }
            rig.executor.enqueue(.set(.element(9), "text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, clicks)
            XCTAssertEqual(rig.delegate.failures.map { $0.1 }, clicks == 1 ? [] : [ConsentGuard.stopMessage(for: .unverifiable)])
        }
    }

    /// A stopped action that still waits for a reading must leave the next task's note about a Tab alone.
    func testAStoppedReadingDoesNotTouchTheNextTasksTab() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        let tab = Action.key([KeyCombo(key: "tab")])
        let gate = Gate()
        let isReading = expectation(description: "the old action is reading the focus")
        var holdsNextReading = false
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            guard holdsNextReading else { return self.field(5000) }
            holdsNextReading = false
            isReading.fulfill()
            await gate.wait()
            return self.field(6000) // a new field: for the old action, its Tab has landed
        }
        rig.executor.enqueue(tab)
        await rig.executor.drain()
        holdsNextReading = true
        rig.executor.enqueue(.type("old"))
        await fulfillment(of: [isReading], timeout: 20)
        rig.executor.cancelAll()
        rig.executor.taskEnded()

        rig.executor.enqueue(tab)
        await rig.executor.drain()
        let oldIsOver = expectation(description: "the old action is over")
        rig.executor.actionEndedForTesting = { oldIsOver.fulfill() }
        gate.open()
        await fulfillment(of: [oldIsOver], timeout: 20)
        rig.executor.actionEndedForTesting = nil

        rig.executor.enqueue(.type("new"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "the new task's Tab is still unconfirmed")
        XCTAssertEqual(rig.input.typed, ["new"])
    }

    func testAPasteShortcutIsBoundToTheFieldItWasCheckedFor() async throws {
        var reads = 0
        let result = try await runActions([.key([cmdV])]) { _ in
            reads += 1
            return self.field(reads == 1 ? 4242 : 4243)
        }
        XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .changed)])
        XCTAssertTrue(result.input.keys.isEmpty)
    }

    func testTheSetQuestionShowsAShellCommandWhole() async throws {
        for everyChange in [false, true] {
            let rig = try makeRig(confirmEveryChange: everyChange)
            defer { rig.cleanup() }
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242, labels: ["Login"]) }
            rig.delegate.onPrompt = { _ in false }
            rig.executor.enqueue(.set(.element(9), "cd synthetic\nrm -rf synthetic"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains("rm -rf synthetic"), true)
        }
    }

    /// Runs `text` with the default rules after `change`, and a focus that stays, or moves to a password field.
    private func runWithRules(_ text: String, role: String = "AXTextField", movesToPassword: Bool = false,
                              change: (inout ActionExecutor.FocusRules) -> Void) async throws -> (input: RecordedInput, delegate: FakeDelegate) {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: plainFieldTarget)
        var rules = ActionExecutor.FocusRules()
        change(&rules)
        rig.executor.focusRulesForTesting = rules
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            let keyIsOut = rig.input.typed.contains { $0.hasSuffix("\t") || $0.hasSuffix("\n") }
            return movesToPassword && keyIsOut ? self.field(5001, .secure) : self.field(5000, role: role)
        }
        rig.executor.consentEnvironmentForTesting?.textState = { _ in
            let length = rig.input.typed.joined().count
            return .init(length: length, selectionLocation: length, selectionLength: 0)
        }
        rig.executor.enqueue(.type(text))
        await rig.executor.drain()
        return (rig.input, rig.delegate)
    }

    func testAReturnThatKeptTheFocusAsksNothingUnlessTheQuestionIsOn() async throws {
        let stays = try await runWithRules("a\nb") { _ in }
        XCTAssertTrue(stays.delegate.prompts.isEmpty && stays.delegate.failures.isEmpty)
        XCTAssertEqual(stays.input.typed, ["a", "\n", "b"])
        assertPasswordRefused(try await runWithRules("a\nb", movesToPassword: true) { _ in }.delegate)

        let asks = try await runWithRules("a\nb") { $0.asksAfterReturnThatKeptFocus = true }
        XCTAssertEqual(asks.delegate.prompts.count, 1)
        assertPasswordRefused(try await runWithRules("a\nb", movesToPassword: true) { $0.asksAfterReturnThatKeptFocus = true }.delegate)
        let tab = try await runWithRules("a\tb") { $0.asksAfterReturnThatKeptFocus = true }
        XCTAssertTrue(tab.delegate.prompts.isEmpty, "the Tab rule is its own")
    }

    func testATabThatKeptTheFocusAsksNothingUnlessTheQuestionIsOn() async throws {
        let stays = try await runWithRules("a\tb") { _ in }
        XCTAssertTrue(stays.delegate.prompts.isEmpty && stays.delegate.failures.isEmpty)
        XCTAssertEqual(stays.input.typed, ["a\t", "b"])
        assertPasswordRefused(try await runWithRules("a\tb", movesToPassword: true) { _ in }.delegate)

        let asks = try await runWithRules("a\tb") { $0.asksAfterTabThatKeptFocus = true }
        XCTAssertEqual(asks.delegate.prompts.count, 1)
        assertPasswordRefused(try await runWithRules("a\tb", movesToPassword: true) { $0.asksAfterTabThatKeptFocus = true }.delegate)
        let returned = try await runWithRules("a\nb") { $0.asksAfterTabThatKeptFocus = true }
        XCTAssertTrue(returned.delegate.prompts.isEmpty, "the Return rule is its own")
    }

    /// The default rules on a sign-in form whose app reports the new field a few readings after the Tab.
    func testByDefaultATabIntoAPasswordFieldIsRefusedAndIntoAnotherFieldIsNot() async throws {
        for (next, isPassword) in [(field(5001, .secure), true), (field(5001, labels: ["Hasło"]), true), (field(5001, labels: ["Miasto"]), false)] {
            var readsAfterTab = 0
            let result = try await runActions([.type("login\thaslo")]) { input in
                guard input.typed.contains("login\t") else { return self.field(5000, labels: ["Login"]) }
                readsAfterTab += 1
                return readsAfterTab > 4 ? next : self.field(5000, labels: ["Login"])
            }
            XCTAssertTrue(result.delegate.prompts.isEmpty)
            if isPassword {
                assertPasswordRefused(result.delegate)
                XCTAssertEqual(result.input.typed, ["login\t"])
            } else {
                XCTAssertTrue(result.delegate.failures.isEmpty)
                XCTAssertEqual(result.input.typed, ["login\t", "haslo"])
            }
        }
    }

    /// Two messages in the same single-line field, in two batches. A messaging app asks once per sending
    /// Return, as before; the unconfirmed Return itself adds nothing unless its question is on.
    func testByDefaultASecondMessageInTheSameFieldAsksNothingMore() async throws {
        let slack = FakeForm(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let editor = FakeForm(appName: "Store", bundleID: "example.store")
        for (form, rules, prompts) in [(editor, .init(), 0), (slack, .init(), 2), (editor, askingRules, 1)] as [(FakeForm, ActionExecutor.FocusRules, Int)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            wire(form: { form }, into: rig.executor, input: rig.input, clock: rig.clock, keyTarget: plainFieldTarget)
            rig.executor.focusRulesForTesting = rules
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242, labels: ["Message"]) }
            for message in ["cześć\n", "jak leci?\n"] {
                rig.executor.enqueue(.type(message))
                await rig.executor.drain()
                _ = rig.executor.takeFeedback() // the next batch
            }
            XCTAssertEqual(rig.delegate.prompts.count, prompts, form.appName)
            XCTAssertTrue(rig.delegate.failures.isEmpty, form.appName)
            XCTAssertEqual(rig.input.typed, ["cześć", "\n", "jak leci?", "\n"], form.appName)
        }
    }

    func testTheIndentExceptionCanBeTurnedOff() async throws {
        let on = try await runWithRules("a\tb", role: "AXTextArea") { $0 = self.askingRules }
        XCTAssertTrue(on.delegate.prompts.isEmpty)
        let off = try await runWithRules("a\tb", role: "AXTextArea") {
            $0 = self.askingRules
            $0.insertedTabNeedsNoQuestion = false
        }
        XCTAssertEqual(off.delegate.prompts.count, 1)
    }

    func testAnInstructionToEnterAOneTimeCodeFollowsTheRulesOfCodes() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.resolver.elements[9]?.role = "AXTextField"
        rig.resolver.elements[9]?.label = "Wpisz hasło jednorazowe"
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.delegate.onPrompt = { _ in false }
        rig.executor.enqueue(.set(.element(9), "synthetic"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 1, "it asks")
        XCTAssertTrue(rig.delegate.failures.isEmpty, "and isn't refused")
        XCTAssertFalse((rig.delegate.prompts + rig.delegate.descriptions).contains { $0.contains("synthetic") })
    }

    func testAPasteShortcutWithoutAFocusedElementIsUnverifiable() async throws {
        let result = try await runActions([.key([cmdV])]) { _ in Field(element: nil, role: nil, security: .notSecure) }
        XCTAssertEqual(result.delegate.failures.map { $0.1 }, [ConsentGuard.stopMessage(for: .unverifiable)])
        XCTAssertTrue(result.input.keys.isEmpty && result.input.typed.isEmpty)
    }

    func testANoAfterATabKeepsTheTabUnconfirmed() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        rig.executor.focusRulesForTesting = askingRules
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)
        rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(5000) }
        rig.delegate.onPrompt = { _ in false }
        for (action, prompts) in [(Action.type("a\tb"), 1), (.type("b"), 2)] {
            rig.executor.enqueue(action)
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, prompts)
            _ = rig.executor.takeFeedback() // the next batch
        }
        XCTAssertEqual(rig.input.typed, ["a\t"])
    }

    func testOnlyAPlainLeftClickSettlesAnUnconfirmedTab() async throws {
        for (button, modifiers, asks) in [(MouseButton.left, [], false), (.right, [], true), (.left, [.control], true)] as [(MouseButton, [KeyModifier], Bool)] {
            let rig = try makeRig()
            defer { rig.cleanup() }
            rig.executor.focusRulesForTesting = askingRules
            wireSetTarget(rig.executor, rig.resolver, rig.input, rig.clock) { self.field(4242) }
            rig.executor.consentEnvironmentForTesting?.focusedField = { self.field(4242) }
            rig.executor.enqueue(.key([KeyCombo(key: "tab")]))
            rig.executor.enqueue(.click(.element(9), button: button, count: 1, modifiers: modifiers))
            rig.executor.enqueue(.type("text"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.clicks.count, 1)
            XCTAssertEqual(rig.delegate.prompts.count, asks ? 1 : 0)
        }
    }

    func testAuditN1ModelConfirmUsesModelSourceWhileLiveConsentUsesAppSource() async throws {
        let rig = try makeRig()
        defer { rig.cleanup() }
        wire(form: { FakeForm() }, into: rig.executor, input: rig.input, clock: rig.clock)

        // 1. Direct model `confirm` action -> `.model`
        rig.executor.enqueue(.confirm("Proceed with sending?"))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.sources, [.model])

        // 2. Live consent check on risky click -> `.app`
        rig.executor.enqueue(.click(.element(9), button: .left, count: 1, modifiers: []))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.sources, [.model, .app])
    }
}
