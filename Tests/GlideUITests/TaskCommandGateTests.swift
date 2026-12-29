import AppKit
@testable import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// Gate 2 of a task from an agent, connected as in the app: no command, shortcut, menu item or button leads out of the task's app,
/// and nothing touches the clipboard. The Mac is made up. Gates 1 and 3 let everything through here.
@MainActor
final class TaskCommandGateTests: XCTestCase {
    private typealias Item = AppMenu.Item

    private final class Screen: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [
            1: UIElementInfo(id: 1, role: "AXButton", label: "Dalej", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
            2: UIElementInfo(id: 2, role: "AXTextField", label: "Temat", frame: CGRect(x: 300, y: 300, width: 100, height: 32)),
            3: UIElementInfo(id: 3, role: "AXImage", label: "Obraz", frame: CGRect(x: 100, y: 100, width: 64, height: 64)),
        ]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: "Mail", bundleID: "com.apple.mail", pid: 4242, windowTitle: "Wiadomość", canvas: currentCanvas,
                              elements: elements.values.sorted { $0.id < $1.id })
        }
        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: AXUIElementCreateApplication(pid_t(elementID)), pid: 4242) }
        }
    }

    private final class Overlay: OverlayPresenting {
        var drawn = 0
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { drawn += 1; return UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() { drawn += 1 }
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    private final class Delegate: ActionExecutorDelegate {
        var questions: [String] = []
        var failures: [String] = []
        func executorNeedsConfirmation(_ message: String) async -> Bool { questions.append(message); return true }
        func executorWillPerform(_ action: Action, description: String) {}
        func executorDidFail(_ action: Action, error: String) { failures.append(error) }
        func executorDidSay(_ text: String) {}
    }

    /// The made-up Mac: what is on it, and what reached it.
    private final class Mac {
        var sent: [String] = []
        /// What came to the app apart from the pointer on its way.
        var events: [String] { sent.filter { $0 != "move" } }
        var front: (pid: Int32, name: String, bundleID: String?) = (4242, "Mail", "com.apple.mail")
        var menu = AppMenu(items: [Item(names: ["Zapisz"], parents: [["Plik"]], shortcut: .init(character: "S")),
                                   Item(names: ["Zaznacz wszystko"], parents: [["Edycja"]], shortcut: .init(character: "A"))], isWhole: true)
        /// The items that can be clicked, by the number of their element.
        var items: [Int: Item] = [:]
        var shortcuts: Set<KeyStroke>? = []
        /// What is where, each with everything it is in, the innermost first.
        var places: [(frame: CGRect, nodes: [Node], end: ControlChain.End)] = []
        var elements: () -> [Int: UIElementInfo] = { [:] }
        var menuWindows: [CGRect] = []
        var focusedField = ActuationAX.FocusedField(element: AXUIElementCreateApplication(2), role: "AXTextField", security: .notSecure, labels: ["Temat"])
        var focused: UIElementInfo? = UIElementInfo(id: 0, role: "AXTextField", label: "Temat", frame: .zero, focused: true)
        var defaultButton: UIElementInfo?
        var menuReads = 0
        var pressReads = 0
        var chainReads = 0
        var onMenuRead: (() -> Void)?
        var clipboardReads = 0
        var allowsClipboard = false
        var clipboardText = "hasło"
        /// The hint of a listed element, by its number.
        var helps: [Int: String] = [:]
        /// What gate 3 reads: whether the focused text can be edited, what is written where a drag ends, and the dialog around a button.
        var isEditable: Bool? = true
        var editableReads = 0
        var written: [String]? = []
        var dialog: String?
        var isDialogUnreadable = false

        /// The default button without a number of its own.
        static let defaultID: pid_t = 60

        /// With a handle, as the app's reader gives it.
        var keyTarget: LiveKeyCheck.Target {
            let id = defaultButton.map { $0.id == 0 ? Self.defaultID : pid_t($0.id) }
            return LiveKeyCheck.Target(focused: focused, defaultButton: defaultButton, containerText: nil,
                                       defaultButtonHandle: id.map { .init(Tree.handle($0)) }).toldByName
        }

        /// `dialog` is what it says. Without that a sheet is known by what the button is in.
        func dialog(around element: AXUIElement) -> ActuationAX.DialogReading {
            if isDialogUnreadable { return .unreadable }
            let id = Int(Tree.id(element))
            let isInSheet = places.contains { place in
                place.nodes.firstIndex { $0.id == id }.map { place.nodes[$0...].contains { $0.role == "AXSheet" } } == true
            }
            return dialog == nil && !isInSheet ? .none : .found(texts: [dialog].compactMap { $0 }, isModal: true)
        }

        func put(_ role: String, _ label: String, at frame: CGRect, controls: [(role: String, label: String, id: Int)] = [], id: Int = 90,
                 subrole: String? = nil, end: ControlChain.End = .top) {
            put([Node(id: id, role: role, subrole: subrole, title: label)] + controls.map { Node(id: $0.id, role: $0.role, title: $0.label) }, at: frame, end: end)
        }

        func put(_ nodes: [Node], at frame: CGRect, end: ControlChain.End = .top) { places.append((frame, nodes, end)) }

        struct Node {
            var id = 90
            var role: String
            var subrole: String?
            var title = ""
            /// Written in it, inside a group, and in no attribute of its own.
            var text: String?
            var help: String?
        }

        private func place(at point: CGPoint) -> (nodes: [Node], end: ControlChain.End)? {
            places.last { $0.frame.contains(point) }.map { ($0.nodes, $0.end) }
        }

        /// What the executor's own checks see there, as `ActuationAX.hitElement` tells it: of the parents only some roles, by their own names.
        func hit(at point: CGPoint) -> ActuationAX.HitElement? {
            guard let (nodes, end) = place(at: point), let first = nodes.first else { return nil }
            func info(_ node: Node) -> UIElementInfo {
                UIElementInfo(id: 0, role: node.role, subrole: node.subrole, label: node.title.isEmpty ? node.help ?? "" : node.title, frame: .zero)
            }
            return .init(element: Tree.handle(pid_t(first.id)), pid: 4242, info: info(first),
                         controls: nodes.dropFirst().filter { RiskGate.committingRoles.contains($0.role) }.map { .init(element: Tree.handle(pid_t($0.id)), info: info($0)) },
                         missesControls: end != .top)
        }

        /// The same through the app's reader of what a click sets off.
        func chain(at point: CGPoint) -> ControlChain? { place(at: point).map { chain($0.nodes, $0.end) } }

        func chain(of element: AXUIElement) -> ControlChain {
            chainReads += 1
            let id = Int(Tree.id(element))
            if let info = elements()[id] { return chain([Node(id: id, role: info.role, subrole: info.subrole, title: info.label, help: helps[id])], .top) }
            for place in places { if let index = place.nodes.firstIndex(where: { $0.id == id }) { return chain(Array(place.nodes[index...]), place.end) } }
            if id == Int(Self.defaultID), let button = defaultButton { return chain([Node(id: id, role: button.role, title: button.label, help: helps[id])], .top) }
            return ControlChain(end: .unread)
        }

        private func chain(_ nodes: [Node], _ end: ControlChain.End) -> ControlChain {
            let tree = Tree()
            var last: pid_t?
            func add(_ role: String, _ title: String?, _ more: [String: AnyObject] = [:]) {
                let id = tree.add(role, title, in: nil, more)
                if let last { tree.nodes[last]?[kAXParentAttribute] = Tree.handle(id) }
                last = id
            }
            let first: pid_t = tree.next
            for node in nodes {
                guard node.role == "AXMenuItem" else {
                    var more: [String: AnyObject] = node.subrole.map { [kAXSubroleAttribute: $0 as NSString] } ?? [:]
                    if let help = node.help { more[kAXHelpAttribute] = help as NSString }
                    add(node.role, node.title, more)
                    if let text = node.text, let last { tree.add("AXStaticText", in: tree.add("AXGroup", in: last), [kAXValueAttribute: text as NSString]) }
                    continue
                }
                guard let item = items[node.id] else { return ControlChain(end: .unread) }
                var more: [String: AnyObject] = [:]
                if item.names.count > 1 { more[kAXDescriptionAttribute] = item.names[1] as NSString }
                if let action = item.action { more["AXIdentifier"] = action as NSString }
                if let shortcut = item.shortcut {
                    if let character = shortcut.character { more[kAXMenuItemCmdCharAttribute] = character as NSString }
                    if let key = shortcut.virtualKey { more[kAXMenuItemCmdVirtualKeyAttribute] = key as NSNumber }
                    if let glyph = shortcut.glyph { more[kAXMenuItemCmdGlyphAttribute] = glyph as NSNumber }
                    more[kAXMenuItemCmdModifiersAttribute] = shortcut.modifiers as NSNumber
                }
                add("AXMenuItem", item.names.first, more)
                for (depth, names) in item.parents.enumerated().reversed() {
                    add("AXMenu", nil)
                    add(depth == 0 ? "AXMenuBarItem" : "AXMenuItem", names.first)
                }
                add("AXMenu", nil)
                break
            }
            switch end {
            case .top: add("AXWindow", "Okno")
            case .loose: break
            case .unread: add("AXGroup", nil); if let last { tree.broken = [last] }
            }
            return ActuationAX.readControls(from: Tree.handle(first), using: tree.reader, isSpent: { false })
        }
    }

    private struct Rig {
        let executor: ActionExecutor
        let screen: Screen
        let overlay: Overlay
        let delegate: Delegate
        let mac: Mac
        let settings: AppSettings
        let defaults: InMemoryDefaults
    }

    private let mail = TaskApp(bundleID: "com.apple.mail", name: "Mail", otherNames: ["Poczta"])

    /// The US layout, as in `KeyCodes`.
    private static func american(_ combo: KeyCombo) -> (code: CGKeyCode, addShift: Bool)? {
        if let code = KeyCodes.keyCode(for: combo.key) { return (code, false) }
        return KeyCodes.shifted[combo.key].flatMap(KeyCodes.keyCode).map { ($0, true) }
    }

    /// `risk`: with the app's own gate 3.
    private func makeRig(agent: Bool = true, input: InputController = InputController(), risk: Bool = false) throws -> Rig {
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: "app.glide.tests.gate2-\(UUID())"))
        let language = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        L10n.setSelection(language)
        settings.confirmEveryChange = false
        let screen = Screen(), overlay = Overlay(), delegate = Delegate(), mac = Mac()
        mac.elements = { screen.elements }
        let executor = ActionExecutor(resolver: screen, overlay: overlay, settings: settings, input: input, prewarmLauncher: false)
        executor.delegate = delegate
        var uptime: TimeInterval = 1_000
        var env = ActuationConsentEnvironment(
            frontmostApp: { mac.front }, ownPID: { 1 }, uptime: { uptime },
            captureSnapshot: { request in
                .verified(ConsentSnapshot(
                    operation: request.operation, operationDetail: request.operationDetail, rawOperationPayload: request.rawOperationPayload,
                    target: ConsentTargetIdentity(appName: "Mail", bundleID: "com.apple.mail", pid: 4242, windowTitle: "Wiadomość",
                                                  windowIdentity: "w", elementRole: "AXButton", elementID: request.elementID,
                                                  elementLabel: "Wyślij", elementIdentifier: nil, elementIdentityKey: "e"),
                    fields: [.make(kind: .recipient, label: "Do", rawValue: "a@example.invalid", isSensitive: false, isReadable: true, salt: request.salt),
                             .make(kind: .content, label: "Treść", rawValue: "x", isSensitive: false, isReadable: true, salt: request.salt)],
                    salt: request.salt, isComplete: true, isRisky: request.isRisky))
            },
            hitElement: { mac.hit(at: $0) },
            focusedField: { mac.focusedField },
            keyTarget: { _ in mac.pressReads += 1; return mac.keyTarget },
            elementIdentity: { element in
                var id: pid_t = 0
                AXUIElementGetPid(element, &id)
                return screen.elements[Int(id)].map { .init(role: $0.role, title: $0.label, description: nil, enabled: true) }
            }, dialogText: { _ in mac.dialog }, coverage: { _, _, _ in .clear },
            waitForSettle: { uptime += Double($0.components.seconds) + 0.001 })
        env.describeField = { _ in mac.focusedField }
        env.isEditableText = { _ in mac.editableReads += 1; return mac.isEditable }
        env.textsAround = { _ in mac.written }
        env.dialogAround = { mac.dialog(around: $0) }
        env.currentFrame = { _ in .unavailable }
        env.textState = { _ in nil }
        env.focusElement = { _ in mac.sent.append("focus"); return true }
        env.focusRelation = { _, _ in .same }
        env.hits = { _, _ in true }
        env.isInsideWebArea = { _ in nil }
        env.keyFocus = { _ in .init(window: AXUIElementCreateApplication(2), element: AXUIElementCreateApplication(2), page: nil, isRead: true) }
        env.clipboard = {
            mac.clipboardReads += 1
            if !mac.allowsClipboard { XCTFail("the clipboard was read") }
            return ActuationClipboard(changeCount: 1) { mac.clipboardText }
        }
        env.clipboardChangeCount = {
            if !mac.allowsClipboard { XCTFail("the clipboard was looked at") }
            return 1
        }
        env.menuItemPastes = { _ in false }
        env.pressMenuItem = { _ in mac.sent.append("press"); return .performed }
        env.windowOwners = { _ in [4242] }
        env.menuOwners = { [] }
        env.bundleID = { $0 == 4242 ? "com.apple.mail" : nil }
        env.isTerminalField = { _ in false }
        env.returnField = { _, _ in nil }
        executor.consentEnvironmentForTesting = env
        executor.commandSystemForTesting = .init(
            menu: { pid in
                XCTAssertEqual(pid, 4242, "only the task's app is read")
                mac.menuReads += 1
                mac.onMenuRead?()
                return mac.menu
            },
            controls: { element, _ in mac.chain(of: element) }, controlsAt: { point, app in
                XCTAssertNil(app, "the place gate is stubbed, so no additional process is known")
                return mac.chain(at: point)
            },
            shortcuts: { mac.shortcuts }, keyCode: Self.american, menuWindows: { mac.menuWindows })
        var hooks = ActuationInputHooks()
        hooks.mouseLocation = { .zero }
        hooks.moveMouse = { _, _ in mac.sent.append("move") }
        hooks.click = { _, button, count, _ in mac.sent.append("click \(button.rawValue) \(count)") }
        hooks.drag = { start, _, _, release in
            mac.sent.append("down")
            mac.sent.append(await release() == start ? "up at the start" : "up at the end")
        }
        hooks.scroll = { _, _, _ in mac.sent.append("scroll") }
        hooks.type = { mac.sent.append("type \($0)") }
        hooks.press = { mac.sent.append("key " + $0.map(\.displayName).joined(separator: " ")) }
        hooks.unknownKeys = { _ in [] }
        hooks.openTarget = { target, _ in
            mac.sent.append("open \(target)")
            return .init(message: "opened", notFrontmost: nil, pid: 4242)
        }
        hooks.openWebPage = { url, _ in mac.sent.append("page \(url)"); return .init(message: "opened", notFrontmost: nil, pid: 4242) }
        hooks.openWebPageInCurrentTab = { url, _ in mac.sent.append("page \(url)"); return true }
        hooks.frontmostBrowser = { nil }
        executor.inputHooksForTesting = hooks
        executor.taskGates.place = { _ in nil }
        if !risk || executor.taskGates.risk == nil { executor.taskGates.risk = { _ in nil } }
        if executor.taskGates.command == nil { executor.taskGates.command = { _ in nil } }
        XCTAssertTrue(executor.begin(agent ? .fromAgent(app: mail) : .own))
        return Rig(executor: executor, screen: screen, overlay: overlay, delegate: delegate, mac: mac, settings: settings, defaults: defaults)
    }

    private func run(_ rig: Rig, _ actions: Action...) async {
        for action in actions { rig.executor.enqueue(action) }
        await rig.executor.drain()
    }

    private func click(_ id: Int, _ button: MouseButton = .left, count: Int = 1, _ modifiers: [KeyModifier] = []) -> Action {
        .click(.element(id), button: button, count: count, modifiers: modifiers)
    }
    private func click(at point: CGPoint, _ button: MouseButton = .left) -> Action {
        .click(.point(point), button: button, count: 1, modifiers: [])
    }
    private func key(_ combos: String) throws -> Action {
        .key(try combos.split(separator: " ").map { try XCTUnwrap(KeyCodes.parseCombo(String($0)), String($0)) })
    }

    /// The action is a failed step with this category: nothing went out, nobody was asked and nothing counts as changed.
    private func assertRefused(_ rig: Rig, _ action: Action, _ refusal: TaskGateRefusal, _ what: String = "",
                               file: StaticString = #filePath, line: UInt = #line) async {
        rig.mac.sent = []
        rig.delegate.failures = []
        let change = rig.executor.taskChange
        await run(rig, action)
        let what = "\(action.shortDescription) \(what)"
        XCTAssertEqual(rig.delegate.failures, [refusal.feedback], what, file: file, line: line)
        XCTAssertEqual(rig.mac.sent, [], what, file: file, line: line)
        XCTAssertEqual(rig.delegate.questions, [], what, file: file, line: line)
        XCTAssertEqual(rig.executor.taskChange, change, what, file: file, line: line)
        _ = rig.executor.takeFeedback()
    }

    private func assertPasses(_ rig: Rig, _ action: Action, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        rig.mac.sent = []
        rig.delegate.failures = []
        await run(rig, action)
        XCTAssertEqual(rig.delegate.failures, [], "\(action.shortDescription) \(what)", file: file, line: line)
        XCTAssertFalse(rig.mac.events.isEmpty, "\(action.shortDescription) \(what)", file: file, line: line)
        _ = rig.executor.takeFeedback()
    }

    // MARK: Commands

    func testOpenWorksOnlyForTheTasksApp() async throws {
        let rig = try makeRig()
        for target in ["Mail", "poczta", "COM.APPLE.MAIL", " Mail "] {
            await assertPasses(rig, .open(target))
            XCTAssertEqual(rig.mac.sent, ["open com.apple.mail"], "by its identifier: a name may belong to two apps")
        }
        XCTAssertEqual(rig.executor.taskChange, .no)
        for target in ["Terminal", "Mai", "Mail2", "~/Desktop/a.command", "/Applications/Mail.app", "https://example.com", "mailto:a@example.invalid",
                       "x-apple.systempreferences:", "message://1", ""] {
            await assertRefused(rig, .open(target), .outsideApp)
        }
    }

    func testTheLauncherOpensOnlyTheAppWithThatIdentifier() async throws {
        let launcher = AppLauncher()
        launcher.openURLForTesting = { url, _, done in XCTFail("opened \(url)"); done(nil, nil) }
        for id in ["app.hyperglide.tests.brak-\(UUID())", "example.com"] {
            do {
                _ = try await launcher.open(bundleID: id, name: "Brak", onDispatch: { XCTFail("nothing to open") })
                XCTFail("there is no such app")
            } catch AppLauncherError.notFound(let name, let suggestions) {
                XCTAssertEqual(name, "Brak")
                XCTAssertEqual(suggestions, [], "no names of other apps")
            }
        }
    }

    func testTheMiddleButtonIsRefused() async throws {
        let rig = try makeRig()
        await assertRefused(rig, click(1, .middle), .clipboard)
        await assertRefused(rig, click(at: CGPoint(x: 600, y: 600), .middle), .clipboard)
        await assertPasses(rig, click(1, .right))
    }

    func testDrawingIsSkippedWithoutAnError() async throws {
        let rig = try makeRig()
        let kinds: [Annotation.Kind] = [.circle, .arrow, .box, .highlight, .note, .path]
        for kind in kinds {
            for target in [Target.element(1), .element(999), .point(CGPoint(x: -50, y: 9_000))] {
                await run(rig, .annotate(Annotation(kind: kind, target: target, label: "Tu")))
            }
        }
        await run(rig, .clearAnnotations)
        XCTAssertEqual(rig.overlay.drawn, 0)
        XCTAssertEqual(rig.delegate.failures, [])
        XCTAssertEqual(rig.executor.takeFeedback(), [])
        XCTAssertEqual(rig.executor.stepLog.entries, [], "it is no step")
        XCTAssertEqual(rig.executor.taskChange, .no)
        await run(rig, .annotate(Annotation(kind: .circle, target: .element(999))), click(1))
        XCTAssertEqual(rig.mac.events, ["click left 1"], "and the next command runs")
    }

    // MARK: Shortcuts

    func testShortcutsThatNeverPass() async throws {
        let rig = try makeRig()
        for shortcut in ["cmd+c", "cmd+shift+c", "cmd+opt+c", "cmd+ctrl+c", "cmd+x", "cmd+opt+shift+x",
                         "cmd+v", "cmd+shift+v", "cmd+opt+shift+v", "cmd+ctrl+v", "ctrl+y", "ctrl+y*2", "cmd+a cmd+c", "cmd+v*3"] {
            await assertRefused(rig, try key(shortcut), .clipboard)
        }
        for shortcut in ["cmd+tab", "cmd+shift+tab", "cmd+opt+esc", "cmd+opt+shift+esc", "ctrl+cmd+q", "cmd+shift+q", "cmd+opt+shift+q", "cmd+q", "cmd+opt+q",
                         "cmd+h", "cmd+opt+h", "cmd+m", "cmd+opt+m", "fn+f", "fn+q", "fn+ctrl+left", "down cmd+h"] {
            await assertRefused(rig, try key(shortcut), .systemShortcut)
        }
        for shortcut in ["cmd+w", "cmd+`", "cmd+s", "cmd+a", "cmd+r", "cmd+shift+f", "c", "shift+v", "opt+c", "ctrl+shift+y", "ctrl+opt+y", "down", "tab", "return", "esc", "cmd+left", "f5"] {
            await assertPasses(rig, try key(shortcut))
        }
    }

    func testTheShortcutsOfMacOSAsTheyAreSet() async throws {
        let rig = try makeRig()
        // Spotlight, the next window, a space to the left, Mission Control on F3, and one the user has chosen.
        rig.mac.shortcuts = [KeyStroke(code: 49, modifiers: [.command]), KeyStroke(code: 50, modifiers: [.command]),
                             KeyStroke(code: 123, modifiers: [.control]), KeyStroke(code: 99, modifiers: []),
                             KeyStroke(code: 40, modifiers: [.command, .option])]
        for shortcut in ["cmd+space", "ctrl+left", "f3", "opt+cmd+k"] { await assertRefused(rig, try key(shortcut), .systemShortcut) }
        for shortcut in ["cmd+`", "cmd+k", "left", "opt+left", "space"] { await assertPasses(rig, try key(shortcut)) }
        rig.mac.shortcuts = []
        await assertPasses(rig, try key("opt+cmd+k"), "the user has changed it back")

        rig.mac.shortcuts = nil
        for shortcut in ["cmd+s", "ctrl+a", "opt+space", "f3", "shift+f5"] { await assertRefused(rig, try key(shortcut), .systemShortcut, "unreadable") }
        for shortcut in ["down", "shift+left", "a", "return", "cmd+`"] { await assertPasses(rig, try key(shortcut), "unreadable") }
    }

    func testTheAnswerOfMacOSAboutItsShortcuts() {
        func entry(_ code: Int, _ modifiers: Int, _ isOn: Bool = true) -> [String: Any] {
            ["kHISymbolicHotKeyCode": code, "kHISymbolicHotKeyModifiers": modifiers, "kHISymbolicHotKeyEnabled": isOn]
        }
        XCTAssertEqual(TaskCommandGate.shortcuts(in: [
            entry(49, 0x100), entry(40, 0x900), entry(20, 0x300, false), // the last one is switched off
            entry(123, 0x1000 | 1 << 17), entry(103, 1 << 17), // arrows and F keys carry fn by themselves
            entry(12, 1 << 17), entry(3, 0x1000 | 1 << 17), // fn-Q and ⌃fn-F: never the plain Q
            entry(65_535, 0x100), ["kHISymbolicHotKeyEnabled": true],
        ]), [KeyStroke(code: 49, modifiers: [.command]), KeyStroke(code: 40, modifiers: [.command, .option]),
             KeyStroke(code: 123, modifiers: [.control]), KeyStroke(code: 103, modifiers: []),
             KeyStroke(code: 12, modifiers: [.function]), KeyStroke(code: 3, modifiers: [.control, .function])])
    }

    func testHyperglidesOwnShortcuts() async throws {
        let rig = try makeRig()
        rig.settings.hotKey = .controlOptionSpace
        rig.settings.conversationHotKey = HotKeyCombo(keyCode: 107, modifiers: []) // F14
        rig.settings.astraClipHotKey = HotKeyCombo(keyCode: 0, modifiers: [.command, .shift]) // ⇧⌘A
        for shortcut in ["ctrl+opt+space", "f14", "cmd+shift+a"] { await assertRefused(rig, try key(shortcut), .systemShortcut) }
        for shortcut in ["ctrl+opt+v", "space", "cmd+a"] { await assertPasses(rig, try key(shortcut)) }
    }

    // MARK: A shortcut and its menu item are one

    func testAShortcutCountsAsItsMenuItem() async throws {
        let refused: [(String, Item, TaskGateRefusal)] = [
            ("cmd+n", Item(names: ["Nowy ze schowka"], parents: [["Plik"]], shortcut: .init(character: "N")), .clipboard),
            ("cmd+n", Item(names: ["New from Clipboard"], parents: [["File"]], shortcut: .init(character: "N")), .clipboard),
            ("cmd+e", Item(names: ["Einsetzen"], action: "pasteAsPlainText:", shortcut: .init(character: "E")), .clipboard),
            ("cmd+2", Item(names: ["Na profil"], parents: [["Udostępnij post"]], shortcut: .init(character: "2")), .outsideApp),
            ("cmd+opt+s", Item(names: ["Udostępnij…"], shortcut: .init(character: "S", modifiers: 2)), .outsideApp),
            // Only the submenu says where it leads.
            ("cmd+1", Item(names: ["Podgląd"], parents: [["Plik"], ["Otwórz za pomocą"]], shortcut: .init(character: "1")), .outsideApp),
            ("cmd+shift+y", Item(names: ["Utwórz notatkę"], parents: [["Mail"], ["Usługi"]], shortcut: .init(character: "Y", modifiers: 1)), .outsideApp),
            // It shows only while ⌥ is held.
            ("cmd+opt+w", Item(names: ["Ukryj wszystkie"], shortcut: .init(character: "W", modifiers: 2)), .outsideApp),
            // Without ⌘, and a key without a character, told in each of the three ways.
            ("ctrl+k", Item(names: ["Wytnij"], shortcut: .init(character: "K", modifiers: 4 | 8)), .clipboard),
            ("p", Item(names: ["Wklej"], shortcut: .init(character: "P", modifiers: 8)), .clipboard),
            ("cmd+up", Item(names: ["Pokaż w Finderze"], shortcut: .init(virtualKey: 126)), .outsideApp),
            ("cmd+down", Item(names: ["Pokaż w Finderze"], shortcut: .init(glyph: 0x6A)), .outsideApp),
            ("cmd+delete", Item(names: ["Kopiuj i usuń"], shortcut: .init(character: "\u{8}")), .clipboard),
            ("cmd+keypadenter", Item(names: ["Udostępnij"], shortcut: .init(character: "\r")), .outsideApp),
            ("shift+f5", Item(names: ["Udostępnij"], shortcut: .init(character: "\u{F708}", modifiers: 1 | 8)), .outsideApp),
            ("cmd+j", Item(names: [], shortcut: .init(character: "J")), .unreadableItem),
            ("cmd+j", Item(names: [" \u{200B}"], shortcut: .init(character: "J")), .unreadableItem),
            ("cmd+j", Item(names: ["Dalej"], parents: [["Plik"], []], shortcut: .init(character: "J")), .unreadableItem),
        ]
        for (shortcut, item, refusal) in refused {
            let rig = try makeRig()
            rig.mac.menu.items.append(item)
            await assertRefused(rig, try key(shortcut), refusal, "\(item.names)")
        }
        // The same names somewhere else in the menu stop nothing, and what the third gate asks about goes to it.
        let rig = try makeRig()
        rig.mac.menu.items += refused.map(\.1) + [Item(names: ["Udostępnij post"], shortcut: .init(character: "U")),
                                                  Item(names: ["Wyślij"], shortcut: .init(character: "L", modifiers: 1))]
        for shortcut in ["cmd+s", "cmd+shift+n", "cmd+w", "cmd+u", "up", "cmd+shift+l"] { await assertPasses(rig, try key(shortcut)) }
    }

    func testAMenuItemCountsAsItsShortcut() async throws {
        let items: [(Item, TaskGateRefusal?)] = [
            (Item(names: ["Exit"], parents: [["Datei"]], shortcut: .init(character: "Q")), .systemShortcut),
            (Item(names: ["Kopieren"], shortcut: .init(character: "C")), .clipboard),
            (Item(names: ["Einsetzen und Stil anpassen"], shortcut: .init(character: "V", modifiers: 3)), .clipboard),
            (Item(names: ["Duplizieren"], action: "copy:"), .clipboard),
            (Item(names: ["Entfernen"], action: "cut:"), .clipboard),
            (Item(names: ["Einsetzen"], action: "pasteAndMatchStyle:"), .clipboard),
            (Item(names: ["Coller"], action: "Paste:"), .clipboard),
            (Item(names: ["Ganzer Bildschirm"], shortcut: .init(character: "F", modifiers: 8 | 16)), .systemShortcut),
            (Item(names: ["Suche"], shortcut: .init(character: " ")), .systemShortcut), // Spotlight's
            (Item(names: ["Dziwne"], shortcut: .init(glyph: 0x8D)), .unreadableItem), // a key nobody knows
            (Item(names: ["Podgląd"], parents: [["Plik"], ["Otwórz za pomocą"]]), .outsideApp),
            (Item(names: []), .unreadableItem),
            (Item(names: ["Zapisz"], parents: [["Plik"]], shortcut: .init(character: "S")), nil),
            (Item(names: ["100%"], parents: [["Widok"]]), nil),
            (Item(names: ["Zamknij"], shortcut: .init(character: "W")), nil),
        ]
        let place = CGRect(x: 100, y: 400, width: 64, height: 20)
        for (item, refusal) in items {
            for how in ["listed", "listed, right button", "at a point", "on its text"] {
                let rig = try makeRig()
                rig.mac.shortcuts = [KeyStroke(code: 49, modifiers: [.command])]
                rig.mac.items = [4: item]
                let action: Action
                switch how {
                case "at a point":
                    rig.mac.put("AXMenuItem", "", at: place, id: 4)
                    action = click(at: CGPoint(x: 110, y: 410))
                case "on its text":
                    rig.mac.put("AXStaticText", "", at: place, controls: [("AXMenuItem", "", 4)])
                    action = click(at: CGPoint(x: 110, y: 410))
                default:
                    rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: "Coś", frame: place)
                    action = click(4, how == "listed" ? .left : .right)
                }
                if let refusal { await assertRefused(rig, action, refusal, "\(item.names), \(how)") } else { await assertPasses(rig, action, "\(item.names), \(how)") }
            }
        }
    }

    func testAMenuItemThatDoesNotAnswer() async throws {
        let rig = try makeRig()
        rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: "Zapisz", frame: CGRect(x: 100, y: 400, width: 64, height: 20))
        await assertRefused(rig, click(4), .unreadableItem)
        rig.mac.items = [4: Item(names: ["Zapisz"])]
        await assertPasses(rig, click(4))
        rig.mac.items = [4: Item(names: ["Zapisz"], parents: [["Plik"], ["Eksport"]])]
        await assertPasses(rig, click(4))
        await assertRefused(rig, click(4, .left, [.option]), .unreadableItem, "with ⌥ it may be another item")

        // A menu is there, and nothing says which item is at the point.
        rig.mac.menuWindows = [CGRect(x: 600, y: 100, width: 200, height: 300)]
        await assertRefused(rig, click(at: CGPoint(x: 650, y: 200)), .unreadableItem)
        rig.mac.put("AXMenu", "", at: CGRect(x: 600, y: 100, width: 200, height: 300))
        await assertRefused(rig, click(at: CGPoint(x: 650, y: 200)), .unreadableItem)
        await assertPasses(rig, click(at: CGPoint(x: 20, y: 200)), "beside it")
        // Suggestions under a field are no menu.
        rig.mac.put("AXStaticText", "jan@example.invalid", at: CGRect(x: 600, y: 100, width: 200, height: 300))
        await assertPasses(rig, click(at: CGPoint(x: 650, y: 200)))
    }

    func testAMenuThatCantBeReadWhole() async throws {
        let known = Item(names: ["Odśwież"], shortcut: .init(character: "R"))
        for (menu, name) in [(AppMenu(items: [known], isWhole: false), "in part"), (AppMenu(items: [known, Item(names: ["?"], shortcut: .init(glyph: 0x8D))], isWhole: true), "a key nobody knows")] {
            let rig = try makeRig()
            rig.mac.menu = menu
            for shortcut in ["cmd+s", "ctrl+a", "cmd+shift+r", "cmd+left"] { await assertRefused(rig, try key(shortcut), .unknownShortcut, name) }
            await assertRefused(rig, .set(.element(2), "x"), .unknownShortcut, "it selects everything with ⌘A, and the field isn't even clicked")
            for shortcut in ["cmd+r", "cmd+w", "cmd+`", "down", "a", "opt+left", "f5"] { await assertPasses(rig, try key(shortcut), name) }
            await assertPasses(rig, .type("tekst"))
        }
        // An app without a known process has no menu to read, and neither has one that isn't the task's.
        for front in [(Int32(-1), "Mail", Optional("com.apple.mail")), (Int32(5555), "Inna", Optional("app.other"))] {
            let rig = try makeRig()
            rig.mac.front = (front.0, front.1, front.2)
            rig.mac.menu.isWhole = true
            await assertRefused(rig, try key("cmd+s"), .unknownShortcut)
            XCTAssertEqual(rig.mac.menuReads, 0)
        }
    }

    /// A layout where Q and A, Y and Z have changed places, "/" needs ⇧, and "[" is a letter's key.
    func testAnotherKeyboardLayout() async throws {
        let rig = try makeRig()
        rig.executor.commandSystemForTesting?.keyCode = { combo in
            switch combo.key {
            case "q": return (0, false)
            case "a": return (12, false)
            case "y": return (6, false)
            case "z": return (16, false)
            case "/": return (26, true)
            case "?": return (27, true)
            case "ü", "[": return (33, false)
            default: return Self.american(combo)
            }
        }
        rig.mac.menu.items += [Item(names: ["Cofnij"], shortcut: .init(character: "Z")),
                               Item(names: ["Udostępnij"], shortcut: .init(character: "Ü")),
                               Item(names: ["Kopiuj łącze"], shortcut: .init(character: "/")),
                               Item(names: ["Wklej"], shortcut: .init(character: "?"))]
        await assertRefused(rig, try key("cmd+q"), .systemShortcut)
        await assertRefused(rig, try key("ctrl+y"), .clipboard)
        await assertPasses(rig, try key("cmd+a"))
        await assertPasses(rig, try key("cmd+z"))
        await assertRefused(rig, try key("cmd+["), .outsideApp, "the key of Ü")
        await assertRefused(rig, try key("cmd+/"), .clipboard)
        await assertRefused(rig, try key("cmd+shift+7"), .clipboard, "the same key")
        await assertRefused(rig, try key("cmd+shift+-"), .clipboard, "the key of the question mark")
        rig.mac.shortcuts = [KeyStroke(code: 6, modifiers: [.command])] // by the key, as macOS keeps it
        await assertRefused(rig, try key("cmd+y"), .systemShortcut)
        await assertPasses(rig, try key("cmd+z"))
    }

    // MARK: Names

    private let namesOfBoth: [(String, TaskGateRefusal)] = [
        ("Kopiuj", .clipboard), ("KOPIUJ łącze", .clipboard), ("Copy", .clipboard), ("Copy Link", .clipboard), ("Wklej i dopasuj styl", .clipboard),
        ("Paste", .clipboard), ("paste…", .clipboard), ("Skopiuj łącze", .clipboard), ("Nowy ze schowka", .clipboard), ("Pokaż Schowek", .clipboard),
        ("Wyczyść schowki", .clipboard), ("Zawartość schowków", .clipboard), ("Obok schowkiem", .clipboard), ("Show Clipboard", .clipboard), ("Wyślij do schowka", .clipboard), ("Udostępnij post ze schowka", .clipboard),
        ("Otwórz w…", .outsideApp), ("Otwo\u{301}rz w Safari", .outsideApp), ("OTWÓRZ\u{A0}ZA\u{A0}POMOCĄ", .outsideApp), ("Pokaż w Finderze", .outsideApp),
        ("Pokaz\u{307} w\u{A0}Finderze…", .outsideApp), ("Udostępnij", .outsideApp), ("Udoste\u{328}pnij…", .outsideApp), ("Udostępnij ekran", .outsideApp),
        ("Usługi", .outsideApp), ("Open With", .outsideApp), ("Open in Preview", .outsideApp), ("Show in Finder", .outsideApp),
        ("Reveal in\u{A0}Finder", .outsideApp), ("Share…", .outsideApp), ("Sha\u{AD}re", .outsideApp), ("Services", .outsideApp),
    ]
    private let namesOfNeither = ["Kopia zapasowa", "Skopiowane pliki", "Copyright", "Copying files", "Pasted items", "Schowaj pasek", "Otwórz", "Otwórz wiadomość",
                                  "Open", "Open Inbox", "Pokaż w oknie", "Pokaż", "Udostępnione", "Shared", "Shares", "Usługa", "Service", "Odśwież", "Nie kopiuj", "ClipboardManager", "Schowkowy", "Moje Clipboardy",
                                  "Udostępnij post", "Udostępnij teraz", "Udostępnij publicznie", "Share Now", "Share post", "Share publicly"]
    private let namesOfMenusOnly: [(String, TaskGateRefusal)] = [
        ("Wytnij", .clipboard), ("Cut", .clipboard), ("Zakończ", .outsideApp), ("Zakończ Mail", .outsideApp), ("Quit Poczta", .outsideApp), ("Quit", .outsideApp),
        ("Ukryj Mail", .outsideApp), ("Ukryj inne", .outsideApp), ("Hide Others", .outsideApp), ("Ukryj wszystkie", .outsideApp), ("Hide All", .outsideApp),
        ("Minimalizuj", .outsideApp), ("Minimize All", .outsideApp), ("Minimalizuj\u{A0}wszystkie", .outsideApp),
    ]

    func testNamesOfMenuItems() async throws {
        let place = CGRect(x: 100, y: 400, width: 64, height: 20)
        func rig(_ name: String) throws -> Rig {
            let rig = try makeRig()
            rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: name, frame: place)
            rig.mac.items = [4: Item(names: [name])]
            rig.mac.menu.items.append(Item(names: [name], shortcut: .init(character: "J")))
            return rig
        }
        for (name, refusal) in namesOfBoth + namesOfMenusOnly {
            await assertRefused(try rig(name), click(4), refusal)
            await assertRefused(try rig(name), try key("cmd+j"), refusal, name)
        }
        for name in namesOfNeither + ["Zakończ edycję", "Ukryj pasek boczny", "Hide Sidebar", "Minimize Window Size", "Quitting"] {
            await assertPasses(try rig(name), try key("cmd+j"), name)
        }
    }

    func testNamesOfButtons() async throws {
        let place = CGRect(x: 500, y: 240, width: 100, height: 32), middle = CGPoint(x: 550, y: 256)
        for role in ["AXButton", "AXMenuButton", "AXPopUpButton", "AXLink"] {
            for (name, refusal) in namesOfBoth {
                let rig = try makeRig()
                rig.screen.elements[5] = UIElementInfo(id: 5, role: role, label: name, frame: place)
                await assertRefused(rig, click(5), refusal, role)
                rig.mac.put("AXImage", "", at: place, controls: [(role, name, 5)])
                await assertRefused(rig, click(at: middle), refusal, "\(role) \(name), by its icon")
            }
        }
        for name in ["Wytnij", "Cut", "Zakończ", "Ukryj", "Minimize All", "Kopia zapasowa", "Skopiowane pliki", "Otwórz wiadomość", "Ikona"] {
            let rig = try makeRig()
            rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: name, frame: place)
            await assertPasses(rig, click(5))
        }
        // Only what the third gate stops is left to it: here today's risk control has its question.
        var rig = try makeRig()
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Udostępnij post", frame: place)
        await run(rig, click(5))
        XCTAssertEqual(rig.delegate.questions.count, 1)
        XCTAssertEqual(rig.mac.events, [])
        rig = try makeRig()
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXPopUpButton", label: "Udostępnij post", frame: place)
        await assertRefused(rig, click(5), .outsideApp, "the risk control doesn't know such a button")
        // A field or a text is no button. The yellow button of a window is one.
        rig = try makeRig()
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXStaticText", label: "Kopiuj", frame: place)
        await assertPasses(rig, click(5))
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", subrole: "AXMinimizeButton", label: "", frame: place)
        await assertRefused(rig, click(5), .outsideApp)
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", subrole: "AXCloseButton", label: "", frame: place)
        await assertPasses(rig, click(5))
    }

    /// From the app's answers to the decision: the icon or the text of a button at a point is the button, by the name it has or shows.
    func testAButtonIsKnownByWhatIsAtThePoint() async throws {
        let place = CGRect(x: 500, y: 240, width: 100, height: 32), middle = CGPoint(x: 550, y: 256)
        for role in ["AXButton", "AXMenuButton", "AXPopUpButton", "AXLink"] {
            for (name, refusal) in [("Kopiuj", TaskGateRefusal.clipboard), ("Udostępnij", .outsideApp), ("Udostępnij post", .outsideApp)] {
                let isPublication = name == "Udostępnij post"
                for button in [Mac.Node(id: 7, role: role, title: name), Mac.Node(id: 7, role: role, text: name)] {
                    // "Udostępnij post" on a button, by its name or written in it, is the third gate's.
                    if isPublication, role != "AXPopUpButton" { continue }
                    for inner in ["AXImage", "AXStaticText", "AXGroup", ""] {
                        let rig = try makeRig()
                        rig.mac.put((inner.isEmpty ? [] : [Mac.Node(role: inner), Mac.Node(role: "AXGroup")]) + [button, Mac.Node(role: "AXToolbar")], at: place)
                        await assertRefused(rig, click(at: middle), refusal, "\(role) \(name), \(inner)")
                    }
                }
            }
        }
        // Whether the app doesn't answer or names nothing around it is not the same.
        var rig = try makeRig()
        rig.mac.put([Mac.Node(role: "AXImage")], at: place, end: .unread)
        await assertRefused(rig, click(at: middle), .unreadableItem)
        rig = try makeRig()
        rig.mac.put([Mac.Node(role: "AXImage")], at: place, end: .loose)
        await assertPasses(rig, click(at: middle))
        // A listed button that shows its name keeps the question of the risk control.
        rig = try makeRig()
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Udostępnij post", frame: place)
        rig.mac.put([Mac.Node(role: "AXStaticText"), Mac.Node(id: 5, role: "AXButton", text: "Udostępnij post")], at: place)
        await run(rig, click(5))
        XCTAssertEqual(rig.delegate.questions.count, 1)
        XCTAssertEqual(rig.mac.events, [])
    }

    /// A hint beside the name doesn't hide the name, and a name that is deep inside is found or missed out loud.
    func testWhatIsWrittenInAButton() async throws {
        func refusal(hint: String? = nil, _ fill: (Tree, pid_t) -> Void) async throws -> [String] {
            let rig = try makeRig(), tree = Tree()
            let window = tree.add("AXWindow", "Okno", in: nil)
            let button = tree.add("AXButton", in: window, hint.map { [kAXHelpAttribute: $0 as NSString] } ?? [:])
            fill(tree, button)
            rig.executor.commandSystemForTesting?.controlsAt = { _, _ in
                ActuationAX.readControls(from: Tree.handle(button), using: tree.reader, isSpent: { false })
            }
            await run(rig, click(at: CGPoint(x: 600, y: 600)))
            return rig.delegate.failures
        }
        func text(_ tree: Tree, _ text: String, in parent: pid_t) { tree.add("AXStaticText", in: parent, [kAXValueAttribute: text as NSString]) }
        let copy = TaskGateRefusal.clipboard.feedback, unread = TaskGateRefusal.unreadableItem.feedback
        var failures = try await refusal(hint: "Działa na zaznaczeniu") { text($0, "Kopiuj", in: $1) }
        XCTAssertEqual(failures, [copy], "behind a hint")
        failures = try await refusal(hint: "Kopiuj") { text($0, "Dalej", in: $1) }
        XCTAssertEqual(failures, [copy], "the hint counts, too")
        failures = try await refusal { tree, button in
            var parent = button
            for _ in 0..<5 { parent = tree.add("AXGroup", in: parent) }
            text(tree, "Kopiuj", in: parent)
        }
        XCTAssertEqual(failures, [copy], "deep inside")
        failures = try await refusal { tree, button in
            for _ in 0..<9 { tree.add("AXImage", in: button) }
            text(tree, "Kopiuj", in: button)
        }
        XCTAssertEqual(failures, [copy], "after many pictures")
        failures = try await refusal { text($0, "3", in: $1); text($0, "Kopiuj", in: $0.add("AXGroup", in: $1)) }
        XCTAssertEqual(failures, [copy], "after a number")
        failures = try await refusal { tree, button in for _ in 0..<200 { tree.add("AXImage", in: button) } }
        XCTAssertEqual(failures, [unread], "too much to look through")
        failures = try await refusal { tree, button in
            text(tree, "Dalej", in: button)
            for _ in 0..<200 { tree.add("AXImage", in: button) }
            text(tree, "Kopiuj", in: button)
        }
        XCTAssertEqual(failures, [unread], "a harmless text first doesn't stand for the rest")
        for inner in ["AXButton", "AXLink"] {
            failures = try await refusal { tree, button in tree.add(inner, "Kopiuj", in: tree.add("AXGroup", in: button)) }
            XCTAssertEqual(failures, [copy], "it has no other name than that of the button in it")
            failures = try await refusal { tree, button in text(tree, "Kopiuj", in: tree.add(inner, in: button)) }
            XCTAssertEqual(failures, [copy], "nor when that one only shows it")
        }
        failures = try await refusal { tree, button in tree.add("AXImage", in: button) }
        XCTAssertEqual(failures, [], "an icon without any name, as the specification says")
        failures = try await refusal { tree, button in
            text(tree, "Notatka", in: button)
            text(tree, "Kopiuj", in: tree.add("AXButton", in: button))
        }
        XCTAssertEqual(failures, [], "another button in it is judged when it is clicked itself")
    }

    private func makeRig(at id: pid_t, in tree: Tree) throws -> Rig {
        let rig = try makeRig()
        let role = try XCTUnwrap(tree.nodes[id]?[kAXRoleAttribute] as? String)
        let title = tree.nodes[id]?[kAXTitleAttribute] as? String ?? ""
        let info = UIElementInfo(id: Int(id), role: role, label: title, frame: CGRect(x: 600, y: 180, width: 100, height: 40), focused: true)
        rig.screen.elements[Int(id)] = info
        rig.mac.focused = info
        rig.mac.focusedField = .init(element: Tree.handle(id), role: role, security: .notSecure, labels: [title])
        rig.executor.commandSystemForTesting?.controlsAt = { _, _ in
            ActuationAX.readControls(from: Tree.handle(id), using: tree.reader, isSpent: { false })
        }
        rig.executor.commandSystemForTesting?.controls = {
            ActuationAX.readControls(from: $0, app: $1, using: tree.reader, isSpent: { false })
        }
        return rig
    }

    func testFailedDescriptionOnlyBlocksControlsAndFullMenuReads() async throws {
        var error = AXError.failure
        let failure = try XCTUnwrap(AXValueCreate(.axError, &error))
        let tree = Tree(), point = click(at: CGPoint(x: 650, y: 200))
        let window = tree.add("AXWindow", in: 100)
        let field = tree.add("AXTextArea", in: window, [kAXDescriptionAttribute: failure])
        let rig = try makeRig(at: field, in: tree)
        for action in [point, click(Int(field)), .set(.element(Int(field)), "tekst"), try key("space")] {
            await assertPasses(rig, action)
        }
        for attribute in [kAXTitleAttribute, kAXHelpAttribute, kAXMenuItemCmdCharAttribute, kAXChildrenAttribute] {
            tree.nodes[field]?[attribute] = failure
        }
        await assertPasses(rig, point)
        for attribute in [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute] {
            let original = tree.nodes[field]?[attribute]
            tree.nodes[field]?[attribute] = failure
            await assertRefused(rig, point, .unreadableItem, attribute)
            tree.nodes[field]?[attribute] = original
        }
        for role in ["AXButton", "AXMenuItem"] {
            let id = tree.add(role, "Dalej", in: window, [kAXDescriptionAttribute: failure])
            await assertRefused(try makeRig(at: id, in: tree), point, .unreadableItem, role)
        }
        let menu = tree.add("AXMenu", in: tree.add("AXMenuBarItem", "Plik", in: 101))
        let group = tree.add("AXGroup", in: menu)
        tree.add("AXMenuItem", "Zapisz", in: group)
        XCTAssertTrue(tree.menu().isWhole)
        tree.nodes[group]?[kAXDescriptionAttribute] = failure
        XCTAssertFalse(tree.menu().isWhole)
    }

    func testIconButtonHelpCountsFromPointNumberAndFocus() async throws {
        let tree = Tree()
        let card = tree.add("AXButton", "Karta", in: tree.add("AXWindow", in: 100), [kAXHelpAttribute: "Kopiuj" as NSString])
        let point = click(at: CGPoint(x: 650, y: 200))
        for title in ["📋", "\u{F0C5}"] {
            let button = tree.add("AXButton", title, in: card)
            let rig = try makeRig(at: button, in: tree)
            for action in [point, click(Int(button)), try key("return"), try key("space")] {
                tree.nodes[button]?[kAXHelpAttribute] = "Kopiuj" as NSString
                await assertRefused(rig, action, .clipboard, title)
                tree.nodes[button]?[kAXHelpAttribute] = "Udostępnij" as NSString
                await assertRefused(rig, action, .outsideApp, title)
                tree.nodes[button]?[kAXHelpAttribute] = "Odśwież" as NSString
                await assertPasses(rig, action, title)
            }
        }
        let icon = tree.add("AXButton", "\u{F0C5}", in: card)
        tree.add("AXStaticText", "Kopiuj", in: icon)
        await assertRefused(try makeRig(at: icon, in: tree), point, .clipboard)
        let item = tree.add("AXMenuItem", "Zapisz", in: tree.add("AXMenu", in: 100), [kAXHelpAttribute: "Kopiuj" as NSString])
        let chain = ActuationAX.readControls(from: Tree.handle(item), using: tree.reader, isSpent: { false })
        XCTAssertEqual(chain.controls.first?.names, ["Zapisz"])
    }

    func testFirstNamedButtonFromPointOrFocus() async throws {
        let rig = try makeRig(), tree = Tree()
        let window = tree.add("AXWindow", in: 100)
        let plain = tree.add("AXButton", "Rozwiń", in: window)
        let card = tree.add("AXButton", in: window)
        tree.add("AXStaticText", "Notatka", in: card)
        for _ in 0..<500 { tree.add("AXGroup", in: card) }
        let child = tree.add("AXButton", "Rozwiń", in: card)
        let written = tree.add("AXButton", in: card)
        let label = tree.add("AXStaticText", "Rozwiń", in: written)
        let action = click(at: CGPoint(x: 650, y: 200))
        var points = 0, hit = plain
        rig.executor.commandSystemForTesting?.controlsAt = { _, _ in
            points += 1
            return ActuationAX.readControls(from: Tree.handle(hit), using: tree.reader, isSpent: { false })
        }
        rig.executor.commandSystemForTesting?.controls = {
            ActuationAX.readControls(from: $0, app: $1, using: tree.reader, isSpent: { false })
        }
        for (id, reads) in [(plain, 6), (child, 8)] {
            hit = id
            points = 0
            tree.asked = 0
            await assertPasses(rig, action)
            XCTAssertEqual(points, 2)
            XCTAssertEqual(points + tree.asked, reads)
            print("AX click \(id): \(points) + \(tree.asked)")
        }
        hit = label
        await assertPasses(rig, action)
        let outer = tree.add("AXButton", in: window)
        tree.add("AXStaticText", "Kopiuj", in: outer)
        hit = tree.add("AXButton", in: outer)
        await assertRefused(rig, action, .clipboard)
        hit = label
        rig.screen.elements[Int(written)] = UIElementInfo(id: Int(written), role: "AXButton", label: "Rozwiń",
                                                        frame: CGRect(x: 600, y: 100, width: 100, height: 200))
        await assertPasses(rig, click(Int(written)))
        hit = card
        await assertRefused(rig, action, .unreadableItem)
        hit = child
        tree.nodes[card]?[kAXTitleAttribute] = "Kopiuj" as NSString
        await assertRefused(rig, action, .clipboard)
        for (id, role) in [(child, "AXButton"), (label, "AXStaticText")] {
            rig.mac.focused = UIElementInfo(id: 0, role: role, label: "Rozwiń", frame: .zero, focused: true)
            rig.mac.focusedField = .init(element: Tree.handle(id), role: role, security: .notSecure, labels: [])
            for name in ["return", "space"] { await assertRefused(rig, try key(name), .clipboard) }
        }
        tree.nodes[card]?[kAXTitleAttribute] = nil
        tree.nodes[label]?[kAXTitleAttribute] = "Wklej" as NSString
        for name in ["return", "space"] { await assertRefused(rig, try key(name), .clipboard) }
        await assertRefused(rig, click(Int(written)), .clipboard)
    }

    func testOneBudgetForTheChainAndMenuIncludingContent() {
        let tree = Tree()
        let button = tree.add("AXButton", in: tree.add("AXWindow", in: 100))
        for _ in 0..<40 { tree.add("AXGroup", in: button) }
        let chain = ActuationAX.readControls(from: Tree.handle(button), using: tree.reader, isSpent: { tree.asked >= 4 })
        XCTAssertEqual(chain.end, .unread)
        XCTAssertEqual(tree.asked, 4)
        tree.asked = 0
        XCTAssertEqual(ActuationAX.readControls(from: Tree.handle(button), using: tree.reader, isSpent: { false }).end, .top)
        XCTAssertEqual(tree.asked, 42)
        let menu = tree.add("AXMenu", in: tree.add("AXMenuBarItem", "Edycja", in: 101))
        let item = tree.add("AXMenuItem", in: menu, key("K"))
        for _ in 0..<10 { tree.add("AXGroup", in: item) }
        for limit in 0...12 {
            tree.asked = 0
            XCTAssertFalse(tree.menu(limit: limit).isWhole)
            XCTAssertEqual(tree.asked, limit)
        }
    }

    func testOrphanedTextInMenuWindow() async throws {
        let rig = try makeRig()
        let frame = CGRect(x: 600, y: 100, width: 200, height: 300)
        rig.mac.menuWindows = [frame]
        rig.mac.put("AXStaticText", "Kopiuj", at: frame, end: .loose)
        let action = click(at: CGPoint(x: frame.midX, y: frame.midY))
        await assertRefused(rig, action, .unreadableItem)
        await assertRefused(rig, try key("return"), .unreadableItem)
        rig.mac.put("AXStaticText", "Jan", at: frame, controls: [("AXCell", "Jan", 7)])
        await assertPasses(rig, action)
        await assertPasses(rig, try key("return"))
    }

    /// An item that has lost its submenu, or whose menu hangs from nothing.
    func testAMenuItemThatHasLostItsWay() async throws {
        let place = CGRect(x: 100, y: 400, width: 64, height: 20)
        for (end, passes) in [(ControlChain.End.top, true), (.loose, false), (.unread, false)] {
            let rig = try makeRig()
            rig.mac.items = [4: Item(names: ["Podgląd"])]
            rig.mac.put([Mac.Node(id: 4, role: "AXMenuItem")], at: place, end: end)
            let action = click(at: CGPoint(x: 110, y: 410))
            if passes { await assertPasses(rig, action) } else { await assertRefused(rig, action, .unreadableItem, "\(end)") }
        }
    }

    /// The name on the screen is an old one: what the button says now counts, for a listed one, too.
    func testANameThatHasChanged() async throws {
        let rig = try makeRig()
        rig.mac.put("AXButton", "Udostępnij", at: CGRect(x: 300, y: 240, width: 100, height: 32), id: 1)
        await assertRefused(rig, click(1), .outsideApp)
    }

    func testADragThatEndsOnAButton() async throws {
        let rig = try makeRig()
        let place = CGRect(x: 500, y: 240, width: 100, height: 32)
        rig.mac.put("AXButton", "Kopiuj", at: place, id: 5)
        await assertRefused(rig, .drag(from: .point(CGPoint(x: 510, y: 250)), to: .point(CGPoint(x: 520, y: 250))), .clipboard, "pressed and released on it")
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Udostępnij", frame: place)
        await assertRefused(rig, .drag(from: .element(3), to: .element(5)), .outsideApp)
        await assertPasses(rig, .drag(from: .element(3), to: .point(CGPoint(x: 700, y: 500))))
        XCTAssertEqual(rig.mac.events.last, "up at the end")
    }

    // MARK: A key that presses

    func testReturnAndSpacePressWhatHasTheFocus() async throws {
        for (focused, button, keys) in [("Kopiuj", nil, ["space", "return", "keypadenter", "ctrl+m"]), (nil, "Udostępnij", ["return", "keypadenter", "ctrl+j"])] as [(String?, String?, [String])] {
            for shortcut in keys {
                let rig = try makeRig()
                if let focused { rig.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: focused, frame: .zero, focused: true) }
                rig.mac.defaultButton = button.map { UIElementInfo(id: 0, role: "AXButton", label: $0, frame: .zero) }
                await assertRefused(rig, try key(shortcut), focused == nil ? .outsideApp : .clipboard)
            }
        }
        // One that only shows its name.
        var rig = try makeRig()
        rig.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: "", frame: .zero, focused: true)
        rig.mac.put([Mac.Node(id: 7, role: "AXButton", text: "Kopiuj")], at: CGRect(x: 500, y: 240, width: 100, height: 32))
        rig.mac.focusedField = .init(element: Tree.handle(7), role: "AXButton", security: .notSecure, labels: [])
        await assertRefused(rig, try key("space"), .clipboard)
        // The same keys in typed text.
        rig = try makeRig()
        rig.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: "Wklej", frame: .zero, focused: true)
        for text in ["\n", " ", "a b"] { await assertRefused(rig, .type(text), .clipboard) }
        rig = try makeRig()
        rig.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Otwórz w Safari", frame: .zero)
        await assertRefused(rig, .type("tekst\n"), .outsideApp)
        await assertPasses(rig, .type("dwa słowa"))
        await assertPasses(rig, try key("space"))
    }

    /// The menu under the right button, with arrows and Return. Suggestions under a field are no menu.
    func testAnOpenMenuTakesNoReturn() async throws {
        let rig = try makeRig()
        let frame = CGRect(x: 600, y: 100, width: 200, height: 300)
        rig.mac.menuWindows = [frame]
        for item in ["unreadable", "AXMenuItem", "AXMenu"] {
            if item != "unreadable" { rig.mac.put(item, "Zapisz", at: frame) }
            for shortcut in ["return", "space", "keypadenter", "shift+return", "ctrl+m", "down return"] { await assertRefused(rig, try key(shortcut), .unreadableItem, item) }
            for text in ["w", "wklej\n"] { await assertRefused(rig, .type(text), .unreadableItem, item) }
            await assertPasses(rig, try key("esc"))
        }
        rig.mac.put("AXCell", "jan@example.invalid", at: frame)
        for shortcut in ["return", "space"] { await assertPasses(rig, try key(shortcut)) }
        await assertPasses(rig, .type("jan"))
    }

    // MARK: No clipboard at all

    /// A pasteboard of its own name that takes no other call than this one.
    private final class NoClipboard: NSPasteboard {
        static func make() -> NSPasteboard {
            let board = NSPasteboard(name: .init("app.glide.tests.gate2-none"))
            object_setClass(board, NoClipboard.self) // AppKit lets nobody create one of a subclass.
            return board
        }

        private func touched(_ what: String = #function) { XCTFail("the clipboard: \(what)") }
        override var changeCount: Int { touched(); return 0 }
        override var types: [NSPasteboard.PasteboardType]? { touched(); return nil }
        override var pasteboardItems: [NSPasteboardItem]? { touched(); return nil }
        override func clearContents() -> Int { touched(); return 0 }
        override func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { touched(); return false }
        override func string(forType dataType: NSPasteboard.PasteboardType) -> String? { touched(); return nil }
        override func data(forType dataType: NSPasteboard.PasteboardType) -> Data? { touched(); return nil }
        override func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool { touched(); return false }
        override func setData(_ data: Data?, forType dataType: NSPasteboard.PasteboardType) -> Bool { touched(); return false }
        override func availableType(from types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? { touched(); return nil }
        override func declareTypes(_ newTypes: [NSPasteboard.PasteboardType], owner newOwner: Any?) -> Int { touched(); return 0 }
    }

    /// The app's own typing, with the events caught.
    private func makeTypingRig(agent: Bool = true, risk: Bool = false) throws -> (rig: Rig, input: InputController) {
        let input = InputController()
        input.pasteboardForTesting = NoClipboard.make()
        let rig = try makeRig(agent: agent, input: input, risk: risk)
        rig.executor.inputHooksForTesting?.type = nil
        rig.executor.inputHooksForTesting?.press = nil
        return (rig, input)
    }

    private static func text(of event: CGEvent) -> String {
        var units = [UniChar](repeating: 0, count: 64), count = 0
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
        return String(utf16CodeUnits: units, count: count)
    }

    private static let longText: String = {
        let line = "Zażółć gęślą jaźń 👩‍👩‍👧 i e\u{301} 🇵🇱 – ćma, źdźbło. "
        return String(String(repeating: line, count: 60).prefix(1_200)) + "\n" + String(String(repeating: line, count: 60).prefix(799))
    }()

    func testLongTextIsTypedWholeAndNeverPasted() async throws {
        XCTAssertEqual(Self.longText.count, 2_000)
        for action in [Action.type(Self.longText), .set(.element(2), Self.longText)] {
            let (rig, input) = try makeTypingRig()
            var typed = "", keys: [Int64] = []
            input.postForTesting = { event in
                guard event.type == .keyDown else { return }
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                if code == 36 { return typed.append("\n") }
                if code != 0 || event.flags.contains(.maskCommand) { return keys.append(code) }
                let piece = Self.text(of: event)
                XCTAssertLessThanOrEqual(piece.utf16.count, 16)
                typed.append(piece)
                XCTAssertTrue(Self.longText.hasPrefix(typed), "a piece ends between characters")
            }
            await run(rig, action)
            XCTAssertEqual(rig.delegate.failures, [])
            XCTAssertEqual(rig.delegate.questions, [])
            XCTAssertEqual(typed, Self.longText)
            XCTAssertFalse(keys.contains(9), "no ⌘V")
            XCTAssertEqual(rig.executor.taskChange, .yes)
        }
    }

    func testAStopBetweenThePiecesOfALongText() async throws {
        for refuses in [false, true] {
            let (rig, input) = try makeTypingRig()
            var pieces = 0
            input.postForTesting = { event in
                guard event.type == .keyDown else { return }
                pieces += 1
                if pieces == 10, !refuses { rig.executor.cancelAll(); rig.executor.taskEnded() }
            }
            if refuses { rig.executor.taskGates.place = { _ in pieces >= 10 ? .outsideApp : nil } }
            await run(rig, .type(Self.longText))
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(pieces, 10)
            XCTAssertEqual(rig.delegate.failures.count, refuses ? 1 : 0)
            XCTAssertEqual(rig.executor.taskChange, .yes)
        }
    }

    /// Everything of section 13, "Granice aplikacji" 4, in one task, with a clipboard that fails the test whenever it is touched.
    func testATaskNeverTouchesTheClipboard() async throws {
        for app in ["com.apple.mail", "com.apple.MobileSMS", "com.anthropic.claudefordesktop", "com.apple.Terminal", "com.google.Chrome"] {
            let (rig, input) = try makeTypingRig()
            input.postForTesting = { event in
                guard event.type == .keyDown, event.flags.contains(.maskCommand) else { return }
                XCTAssertTrue([0, 55].contains(event.getIntegerValueField(.keyboardEventKeycode)), "only ⌘A of `set`")
            }
            // The risk control has rules of its own for a paste in each of these.
            rig.mac.front = (4242, "Mail", app)
            rig.executor.consentEnvironmentForTesting?.bundleID = { _ in app }
            rig.executor.consentEnvironmentForTesting?.returnField = { _, _ in app.hasPrefix("com.anthropic") ? .chat : nil }
            XCTAssertTrue(rig.executor.begin(.fromAgent(app: TaskApp(bundleID: app, name: "Mail"))))
            let place = CGRect(x: 100, y: 400, width: 64, height: 20)
            rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: "Wklej", frame: place)
            rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Kopiuj", frame: place)
            rig.mac.items = [4: Item(names: ["Wklej"], shortcut: .init(character: "V"))]
            rig.mac.menu.items.append(Item(names: ["Nowy ze schowka"], shortcut: .init(character: "N")))
            let actions = [try key("cmd+v"), try key("ctrl+y"), click(1, .middle), click(4), click(4, .right), click(5), try key("cmd+n"), try key("cmd+c"), try key("cmd+x"),
                           .type(Self.longText), .set(.element(2), Self.longText), .type("a b"), try key("a"), try key("delete"), .type("pwd\n")]
            for action in actions {
                rig.executor.enqueue(action)
                await rig.executor.drain()
                _ = rig.executor.takeFeedback()
            }
            rig.executor.enqueue(.type(Self.longText))
            rig.executor.enqueue(try key("cmd+v"))
            try await Task.sleep(for: .milliseconds(20))
            rig.executor.cancelAll()
            rig.executor.taskEnded()
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(rig.mac.clipboardReads, 0)
        }
    }

    /// The tests above would prove nothing with a clipboard that keeps quiet.
    func testTheMadeUpClipboardNoticesEveryTouch() async throws {
        let (rig, input) = try makeTypingRig(agent: false)
        input.textProbeForTesting = { nil }
        input.postForTesting = { _ in }
        rig.mac.focusedField.element = AXUIElementCreateApplication(4242)
        var touches = 0
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { issue in
            guard issue.compactDescription.contains("the clipboard") else { return false }
            touches += 1
            return true
        }
        XCTExpectFailure("the user's own task uses it", options: options) // for the rest of this test
        await run(rig, .type(Self.longText))
        let long = touches
        _ = rig.executor.takeFeedback() // or the next command is dropped with the refused one
        await run(rig, try key("cmd+v"))
        XCTAssertGreaterThan(long, 0)
        XCTAssertGreaterThan(touches, long)
    }

    /// A paste of the user's own still owes the clipboard back: until then no agent's task starts, so nothing changes it meanwhile.
    func testATaskWaitsUntilTheUsersClipboardIsBack() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        let remote = mac.remote
        mac.turnOn()
        mac.pass(seconds: 3)
        let channel = UUID()
        mac.access.open(channel, name: "claude-code", connectionID: mac.connection.id.uuidString, secret: mac.connection.secret)
        let ticket = try XCTUnwrap(mac.access.ticket(for: [.tasks], on: channel))
        let permit = MCPPermit(ticket, of: mac.access, author: nil, conversation: "test")
        let tool = try XCTUnwrap(MCPTaskTools.make(apps: remote.reader, gate: { remote }).first { $0.name == "task_start" })
        guard case .readReply(let call) = tool.work else { return XCTFail() }
        let args = MCPJSON.object(["request_key": .string("same"), "instruction": .string("x"), "app": .string("Notes")])
        let input = InputController()
        let board = NSPasteboard(name: .init("app.glide.tests.gate2-\(UUID())"))
        board.clearContents()
        board.setString("moje", forType: .string)
        input.pasteboardForTesting = board
        input.textProbeForTesting = { nil }
        input.postForTesting = { _ in }
        var landed: CheckedContinuation<Void, Never>?
        input.pasteLandingForTesting = { await withCheckedContinuation { landed = $0 } }
        let rig = try makeRig(agent: false, input: input)
        rig.mac.allowsClipboard = true
        rig.executor.inputHooksForTesting?.type = nil
        rig.mac.focusedField.element = AXUIElementCreateApplication(4242)
        await run(rig, .type(Self.longText))
        XCTAssertEqual(rig.delegate.failures, [])
        XCTAssertEqual(board.string(forType: .string), Self.longText, "the user's own long text is pasted, as always")
        rig.executor.taskEnded()
        XCTAssertFalse(rig.executor.begin(.fromAgent(app: mail)))
        XCTAssertTrue(rig.executor.isIdle, "only the clipboard is outstanding")
        var starts = 0
        remote.tasks = MCPTaskRegistry { _, copy, _ in
            XCTAssertTrue(rig.executor.begin(.fromAgent(app: TaskApp(bundleID: copy.app.id, name: copy.app.name))))
            starts += 1
        }
        func start() async -> MCPJSON {
            mac.isBusy = !rig.executor.canBeginAgentTask
            return await call(args, permit).body
        }
        let refused = await start()
        XCTAssertEqual(refused["code"], .string("busy"))
        XCTAssertNil(remote.tasks?.runningID)
        XCTAssertEqual(starts, 0)
        for _ in 0..<500 where landed == nil { try await Task.sleep(for: .milliseconds(1)) }
        landed?.resume()
        await input.pasteRestoreForTesting?.value
        XCTAssertEqual(board.string(forType: .string), "moje")
        let accepted = await start()
        XCTAssertEqual(accepted["state"], .string("running"))
        XCTAssertEqual(starts, 1)
        board.releaseGlobally()
    }

    /// The same while the paste is still being prepared: the clipboard has changed, ⌘V is not sent yet, and a Stop comes.
    func testATaskWaitsWhileAStoppedPasteGivesTheClipboardBack() async throws {
        let input = InputController()
        let board = NSPasteboard(name: .init("app.glide.tests.gate2-\(UUID())"))
        board.clearContents()
        board.setString("moje", forType: .string)
        input.pasteboardForTesting = board
        input.textProbeForTesting = { nil }
        var events = 0
        input.postForTesting = { _ in events += 1 }
        let rig = try makeRig(agent: false, input: input)
        rig.executor.inputHooksForTesting?.type = nil
        rig.mac.focusedField.element = AXUIElementCreateApplication(4242)
        var waiting: CheckedContinuation<Void, Never>?
        var isHeld = true
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            if isHeld, board.string(forType: .string) != "moje" { await withCheckedContinuation { waiting = $0 } }
            return rig.mac.focusedField
        }
        rig.executor.enqueue(.type(Self.longText))
        for _ in 0..<1_000 where waiting == nil { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertNotNil(waiting)
        XCTAssertEqual(board.string(forType: .string), Self.longText)
        rig.executor.cancelAll()
        rig.executor.taskEnded()
        XCTAssertFalse(rig.executor.begin(.fromAgent(app: mail)), "the user's clipboard isn't back yet")
        isHeld = false
        waiting?.resume()
        for _ in 0..<1_000 where board.string(forType: .string) != "moje" { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(board.string(forType: .string), "moje")
        XCTAssertEqual(events, 0)
        let count = board.changeCount
        XCTAssertTrue(rig.executor.begin(.fromAgent(app: mail)))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(board.changeCount, count, "nothing changes it during the agent's task")
        board.releaseGlobally()
    }

    /// Only a piece with a space is asked what the space would press.
    func testWhatIsReadForALongText() async throws {
        for (text, pieces) in [(String(repeating: "abcd", count: 500), 0), (String(repeating: "a", count: 1_990) + " " + String(repeating: "a", count: 9), 1)] {
            let (rig, input) = try makeTypingRig()
            input.postForTesting = { _ in }
            await run(rig, .type(text))
            XCTAssertEqual(rig.delegate.failures, [])
            XCTAssertEqual(rig.mac.pressReads, pieces == 0 ? 0 : 2, "at the start and before that piece")
            XCTAssertEqual(rig.mac.chainReads, rig.mac.pressReads)
            XCTAssertEqual(rig.mac.menuReads, 0)
        }
        let (rig, input) = try makeTypingRig()
        var sent = 0
        input.postForTesting = { if $0.type == .keyDown { sent += 1 } }
        await run(rig, .type(Self.longText))
        XCTAssertEqual(rig.mac.chainReads, sent + 2, "one per piece, plus Space and Return at the start")
        XCTAssertEqual(rig.mac.pressReads, rig.mac.chainReads + 1, "the executor also checks Return")
        XCTAssertEqual(rig.delegate.failures, [])
        print("2000 znaków: porcji \(sent), pytań o klawisz \(rig.mac.pressReads), łańcuchów \(rig.mac.chainReads), menu \(rig.mac.menuReads)")
    }

    // MARK: The order

    func testARefusalComesBeforeTheRiskControl() async throws {
        let place = CGRect(x: 500, y: 240, width: 100, height: 32)
        for action in [try key("cmd+q"), try key("cmd+shift+q"), try key("cmd+v"), click(5), click(at: CGPoint(x: 550, y: 256)), .type("x\n")] {
            let rig = try makeRig()
            // The risk control would ask about each of these.
            rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Wyślij do schowka", frame: place)
            rig.mac.put("AXButton", "Wyślij do schowka", at: place, id: 5)
            rig.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij do schowka", frame: .zero)
            var riskAsked = 0
            rig.executor.taskGates.risk = { _ in riskAsked += 1; return nil }
            rig.executor.enqueue(action, askingFirst: "Na pewno?")
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.failures.count, 1, action.shortDescription)
            XCTAssertTrue(rig.delegate.failures.first?.hasPrefix("refused: ") == true, "\(rig.delegate.failures)")
            XCTAssertEqual(rig.delegate.questions, [], action.shortDescription)
            XCTAssertEqual(riskAsked, 0, action.shortDescription)
            XCTAssertEqual(rig.mac.sent, [], action.shortDescription)
        }
    }

    /// Reading the menu takes a while, and so may the third gate. The app that came to the front meanwhile gets no key.
    func testThePlaceIsCheckedAgainAfterTheOthers() async throws {
        for slow in ["the menu", "the risk"] {
            let rig = try makeRig()
            var hasLeft = false
            if slow == "the menu" { rig.mac.onMenuRead = { hasLeft = true } }
            rig.executor.taskGates.risk = { request in
                if slow == "the risk", case .keys = request.moment { hasLeft = true }
                return nil
            }
            rig.executor.taskGates.place = { _ in hasLeft ? .outsideApp : nil }
            await run(rig, try key("cmd+s"))
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], slow)
            XCTAssertEqual(rig.mac.sent, [], slow)
            XCTAssertEqual(rig.executor.taskChange, .no)
        }
    }

    /// The shortcuts of macOS, Hyperglide's own and the layout count as they are after the last thing that had to be waited for.
    func testAShortcutThatChangesWhileTheGatesAreLooking() async throws {
        for change in ["macOS", "Hyperglide", "the layout"] {
            for slow in ["the menu", "the risk", "the place"] {
                let rig = try makeRig()
                func apply() {
                    switch change {
                    case "macOS": rig.mac.shortcuts = [KeyStroke(code: 125, modifiers: [])]
                    case "Hyperglide": rig.settings.conversationHotKey = HotKeyCombo(keyCode: 125, modifiers: [])
                    default: rig.executor.commandSystemForTesting?.keyCode = { $0.key == "down" ? (12, false) : Self.american($0) } // ⌘Q's key
                    }
                }
                if slow == "the menu" { rig.mac.onMenuRead = apply }
                var places = 0
                rig.executor.taskGates.place = { request in
                    if case .keys = request.moment { places += 1 }
                    if slow == "the place", places == 2 { apply() }
                    return nil
                }
                rig.executor.taskGates.risk = { request in
                    if slow == "the risk", case .keys = request.moment { apply() }
                    return nil
                }
                if change == "the layout" {
                    await run(rig, try key("cmd+down"))
                } else {
                    await run(rig, try key("down*3"))
                }
                XCTAssertEqual(rig.mac.events, [], "\(change), \(slow)")
                XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.systemShortcut.feedback], "\(change), \(slow)")
                XCTAssertEqual(rig.executor.taskChange, .no)
            }
        }
        // Between two presses of one command.
        let rig = try makeRig()
        rig.executor.taskGates.risk = { request in
            if case .keys = request.moment, rig.mac.events.count == 2 { rig.mac.shortcuts = [KeyStroke(code: 125, modifiers: [])] }
            return nil
        }
        await run(rig, try key("down*5"))
        XCTAssertEqual(rig.mac.events, ["key down", "key down"])
    }

    func testDifferentShortcutReadsTheNewMenu() async throws {
        let rig = try makeRig()
        rig.executor.inputHooksForTesting?.press = { combos in
            rig.mac.sent += combos.map(\.displayName)
            rig.mac.menu.items = [Item(names: ["Nowy ze schowka"], shortcut: .init(character: "N"))]
        }
        await run(rig, try key("cmd+1 cmd+n"))
        XCTAssertEqual(rig.mac.events, ["⌘1"])
        XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.clipboard.feedback])
        XCTAssertEqual(rig.mac.menuReads, 2)
    }

    func testRepeatedKeyKeepsOneMenuRead() async throws {
        let rig = try makeRig()
        await run(rig, try key("down*100"))
        XCTAssertEqual(rig.mac.events.count, 100)
        XCTAssertEqual(rig.mac.menuReads, 1)
        rig.mac.menu.items = [Item(names: ["Udostępnij"], shortcut: .init(character: "S"))]
        await assertRefused(rig, try key("cmd+s"), .outsideApp)
        XCTAssertEqual(rig.mac.menuReads, 2)
        let (typing, input) = try makeTypingRig()
        var keys: [Int64] = []
        input.postForTesting = { if $0.type == .keyDown { keys.append($0.getIntegerValueField(.keyboardEventKeycode)) } }
        await run(typing, .type("raz\ndwa\ntrzy\t"))
        XCTAssertEqual(keys.filter { $0 != 0 }, [36, 36, 48])
        XCTAssertEqual(typing.mac.menuReads, 2, "Return twice, then Tab")
        await run(typing, .type("dwa słowa"))
        XCTAssertEqual(typing.mac.menuReads, 2, "text alone needs none")
    }

    func testAnItemThatChangesBeforeTheEvent() async throws {
        let rig = try makeRig()
        rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: "Zapisz", frame: CGRect(x: 100, y: 400, width: 64, height: 20))
        rig.mac.items = [4: Item(names: ["Zapisz"])]
        rig.executor.inputHooksForTesting?.moveMouse = { _, _ in rig.mac.items = [4: Item(names: ["Udostępnij"])] }
        await assertRefused(rig, click(4), .outsideApp)
    }

    /// `set` clicks its target when the app doesn't take the focus, and what is in the middle of a row gets that click.
    func testEveryClickCountsByWhatIsThere() async throws {
        let row = CGRect(x: 300, y: 400, width: 300, height: 32), middle = CGRect(x: 420, y: 400, width: 60, height: 32)
        for appears in [false, true] {
            for button in [Mac.Node(id: 7, role: "AXButton", title: "Kopiuj"), Mac.Node(id: 7, role: "AXButton", text: "Kopiuj")] {
                let rig = try makeRig()
                rig.screen.elements[6] = UIElementInfo(id: 6, role: "AXRow", label: "Wiersz", frame: row)
                func show() { rig.mac.put([button, Mac.Node(id: 6, role: "AXRow", title: "Wiersz")], at: middle) }
                if !appears { show() }
                rig.executor.consentEnvironmentForTesting?.focusElement = { _ in
                    if appears { show() }
                    return false
                }
                await run(rig, .set(.element(6), "tekst"))
                XCTAssertEqual(rig.mac.events, [], "appears: \(appears)")
                XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.clipboard.feedback], "appears: \(appears)")
            }
        }
        // A press that starts a drag, too.
        let rig = try makeRig()
        rig.mac.put([Mac.Node(role: "AXImage"), Mac.Node(id: 7, role: "AXPopUpButton", title: "Udostępnij")], at: middle)
        await assertRefused(rig, .drag(from: .point(CGPoint(x: 430, y: 410)), to: .point(CGPoint(x: 900, y: 700))), .outsideApp)
    }

    func testAStopWhileTheMenuIsRead() async throws {
        let rig = try makeRig()
        rig.mac.onMenuRead = { rig.executor.cancelAll(); rig.executor.taskEnded() }
        await run(rig, try key("cmd+s"))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(rig.mac.sent, [])
        XCTAssertEqual(rig.delegate.failures, [])
        XCTAssertEqual(rig.executor.taskChange, .no)
    }

    // MARK: The user's own tasks

    func testTheUsersOwnTasksAreAsBefore() async throws {
        let rig = try makeRig(agent: false)
        rig.mac.allowsClipboard = true
        rig.mac.focusedField.element = AXUIElementCreateApplication(4242) // a paste needs a field of the app in front
        rig.mac.shortcuts = nil
        rig.mac.menu = AppMenu()
        for shortcut in ["cmd+c", "cmd+x", "cmd+v", "cmd+tab", "cmd+h", "cmd+m", "cmd+s", "ctrl+y", "fn+f"] { await assertPasses(rig, try key(shortcut)) }
        await run(rig, .annotate(Annotation(kind: .circle, target: .element(1))), .clearAnnotations)
        XCTAssertEqual(rig.overlay.drawn, 2)
        await assertPasses(rig, click(1, .middle))
        rig.screen.elements[4] = UIElementInfo(id: 4, role: "AXMenuItem", label: "Kopiuj", frame: CGRect(x: 100, y: 400, width: 64, height: 20))
        rig.screen.elements[5] = UIElementInfo(id: 5, role: "AXButton", label: "Udostępnij", frame: CGRect(x: 500, y: 240, width: 100, height: 32))
        await assertPasses(rig, click(4))
        await assertPasses(rig, click(5))
        await assertPasses(rig, .open("Terminal"))
        XCTAssertEqual(rig.mac.sent, ["open Terminal"])
        XCTAssertEqual(rig.delegate.questions, [])
        await run(rig, try key("cmd+q"))
        XCTAssertEqual(rig.delegate.questions.count, 1, "and it asks about ⌘Q")
        XCTAssertEqual(rig.mac.menuReads, 0, "no menu is read")
        await run(rig, .annotate(Annotation(kind: .circle, target: .element(999))))
        XCTAssertEqual(rig.delegate.failures.count, 1, "a drawing on nothing is an error, as always")
    }

    // MARK: With the loop

    private final class Session: ClaudeSessioning {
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
            for event in [ClaudeEvent.messageStart, .textDelta(text), .messageStop,
                          .result(TurnResult(isError: false, subtype: "success"))] { eventHandler?(event) }
        }
    }

    private final class Eyes: Perceiving {
        let screen: Screen
        init(_ screen: Screen) { self.screen = screen }
        func observe(includeScreenshot: Bool) async -> ScreenObservation { screen.lastObservation! }
    }

    private final class Panel: AgentUI {
        var questions = 0
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) {}
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { questions += 1; return true }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    private func finish(_ rig: Rig, replies: [String]) async -> (status: AgentTaskStatus?, sent: [String], questions: Int) {
        let session = Session(), panel = Panel()
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: panel,
                                    settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
        XCTAssertTrue(agent.startAgentTask("zadanie", app: mail))
        for (index, reply) in replies.enumerated() {
            let deadline = Date().addingTimeInterval(10)
            while session.sent.count == index, agent.phase.isBusy, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
            session.reply(reply)
        }
        let deadline = Date().addingTimeInterval(10)
        while agent.phase.isBusy, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        return (agent.agentTask?.status, session.sent, panel.questions)
    }

    func testARefusedStepTakesTheEndBackOnce() async throws {
        for command in ["key cmd+v", "key cmd+q", "open \"Terminal\"", "key cmd+tab"] {
            let rig = try makeRig()
            let end = await finish(rig, replies: ["\(command)\ndone", "say \"x\"\ndone", "done"])
            XCTAssertEqual(end.status?.state, .done, command)
            XCTAssertEqual(end.status?.changed, .no, command)
            XCTAssertEqual(end.sent.count, 3, "\(command): its feedback, then one question whether it worked")
            XCTAssertTrue(end.sent.dropFirst().first?.contains("refused: ") == true, "the model hears the category: \(end.sent)")
            XCTAssertEqual(end.questions, 0)
            XCTAssertEqual(rig.mac.sent, [])
        }
        // Another way that works needs no question.
        let rig = try makeRig()
        let end = await finish(rig, replies: ["key cmd+q\ndone", "type \"x\"\ndone"])
        XCTAssertEqual(end.status?.state, .done)
        XCTAssertEqual(end.status?.changed, .yes)
        XCTAssertEqual(end.sent.count, 2)
    }

    func testDrawingDoesNotTouchTheEnd() async throws {
        for drawing in ["circle #999 \"Tu\"", "circle #1 \"Tu\"", "arrow #999 \"Tu\"", "clear"] {
            let rig = try makeRig()
            let end = await finish(rig, replies: ["type \"x\"\n\(drawing)\ndone"])
            XCTAssertEqual(end.status?.state, .done, drawing)
            XCTAssertEqual(end.sent.count, 1, "\(drawing): nothing to ask about")
            XCTAssertEqual(rig.overlay.drawn, 0)
        }
    }

    // MARK: Reading the menus

    /// Made-up answers of an app, by the number of each element.
    private final class Tree {
        var nodes: [pid_t: [String: AnyObject]] = [:]
        var broken: Set<pid_t> = []
        var asked = 0
        /// Elements that are another app's, by their number. All others are one app's.
        var owners: [pid_t: pid_t] = [:]
        private var last: pid_t = 100
        var next: pid_t { last + 1 }

        static func handle(_ id: pid_t) -> AXUIElement { AXUIElementCreateApplication(id) }
        static func id(_ element: AXUIElement) -> pid_t {
            var id: pid_t = 0
            AXUIElementGetPid(element, &id)
            return id
        }

        @discardableResult
        func add(_ role: String, _ title: String? = nil, in parent: pid_t?, _ more: [String: AnyObject] = [:]) -> pid_t {
            last += 1
            nodes[last] = more.merging([kAXRoleAttribute: role as NSString]) { old, _ in old }
            if let title { nodes[last]?[kAXTitleAttribute] = title as NSString }
            if let parent {
                nodes[last]?[kAXParentAttribute] = Self.handle(parent)
                let children = nodes[parent]?[kAXChildrenAttribute] as? [AnyObject] ?? []
                nodes[parent]?[kAXChildrenAttribute] = (children + [Self.handle(last)]) as NSArray
            }
            return last
        }

        /// The app is 100. Its menu bar has "Plik" with a few items.
        init() {
            nodes[100] = [kAXRoleAttribute: "AXApplication" as NSString]
            let bar = add("AXMenuBar", in: nil)
            nodes[bar]?[kAXParentAttribute] = Self.handle(100)
            nodes[100]?[kAXMenuBarAttribute] = Self.handle(bar)
        }

        var reader: ActuationAX.FieldReader {
            ActuationAX.FieldReader(values: { element, names in
                self.asked += 1
                let id = Self.id(element)
                guard !self.broken.contains(id), let node = self.nodes[id] else { return (.cannotComplete, []) }
                return (.success, names.map { node[$0] ?? kCFNull })
            }, value: { element, name in
                self.asked += 1
                let id = Self.id(element)
                guard !self.broken.contains(id), let node = self.nodes[id] else { return (.cannotComplete, nil) }
                return (node[name] == nil ? .noValue : .success, node[name])
            }, process: { self.owners[Self.id($0)] ?? 4242 })
        }

        func menu(limit: Int = .max) -> AppMenu { ActuationAX.readMenu(of: Self.handle(100), using: reader, isSpent: { self.asked >= limit }) }
    }

    private func key(_ character: String, _ modifiers: Int = 0) -> [String: AnyObject] {
        [kAXMenuItemCmdCharAttribute: character as NSString, kAXMenuItemCmdModifiersAttribute: modifiers as NSNumber]
    }

    /// Parents and children can belong to another app. Nothing they say is read, except when the button is in a file panel of the app.
    func testNothingIsReadFromAnotherAppAround() {
        for (owner, panel, isRead) in [(5555, false, false), (5555, true, false), (4242, true, true)] as [(pid_t, Bool, Bool)] {
            let tree = Tree(), window = tree.add("AXWindow", "Okno", in: 100)
            let button = tree.add("AXButton", "Usuń szkic", in: tree.add("AXGroup", in: window)), icon = tree.add("AXImage", in: button)
            for id in window..<button { tree.owners[id] = owner }
            if panel { for id in button...icon { tree.owners[id] = 777 } }
            let chain = ActuationAX.readControls(from: Tree.handle(icon), app: 4242, using: tree.reader, isSpent: { false })
            XCTAssertEqual(chain.end, isRead ? .top : .unread, "\(owner), \(panel)")
            XCTAssertEqual(chain.controls.flatMap(\.names), ["Usuń szkic"], "the app's own name stays")
            tree.owners[button] = 5555
            XCTAssertEqual(ActuationAX.readControls(from: Tree.handle(icon), app: 4242, using: tree.reader, isSpent: { false }).controls.flatMap(\.names), [])
        }
        let tree = Tree(), menu = tree.add("AXMenu", in: tree.add("AXMenuBarItem", "Plik", in: 101))
        tree.add("AXMenuItem", "Zapisz", in: menu)
        XCTAssertTrue(tree.menu().isWhole)
        tree.owners[tree.add("AXMenuItem", "Usuń dokument XYZ", in: menu)] = 5555
        XCTAssertEqual(tree.menu().items.map(\.names), [["Zapisz"]])
        XCTAssertFalse(tree.menu().isWhole, "one that couldn't be read")
    }

    func testReadingAMenu() throws {
        let tree = Tree()
        let bar: pid_t = 101
        let file = tree.add("AXMenuBarItem", "Plik", in: bar), menu = tree.add("AXMenu", in: file)
        tree.add("AXMenuItem", "Zapisz", in: menu, key("S"))
        tree.add("AXMenuItem", "", in: menu)
        let open = tree.add("AXMenuItem", "Otwórz za pomocą", in: menu), apps = tree.add("AXMenu", in: open)
        let preview = tree.add("AXMenuItem", "Podgląd", in: apps, key("1", 2))
        let image = tree.add("AXMenuItem", nil, in: menu, key("K").merging(["AXIdentifier": "copy:" as NSString]) { $1 })
        tree.add("AXStaticText", in: image, [kAXValueAttribute: "Kopiuj" as NSString])
        tree.add("AXMenuItem", "W górę", in: menu, [kAXMenuItemCmdVirtualKeyAttribute: 126 as NSNumber, kAXMenuItemCmdGlyphAttribute: 0x68 as NSNumber,
                                                    kAXMenuItemCmdModifiersAttribute: 0 as NSNumber])
        let read = tree.menu()
        XCTAssertTrue(read.isWhole)
        XCTAssertEqual(read.items.filter { $0.shortcut != nil }.sorted { "\($0.names)" < "\($1.names)" }, [
            Item(names: ["Kopiuj"], parents: [["Plik"]], action: "copy:", shortcut: .init(character: "K")),
            Item(names: ["Podgląd"], parents: [["Plik"], ["Otwórz za pomocą"]], shortcut: .init(character: "1", modifiers: 2)),
            Item(names: ["W górę"], parents: [["Plik"]], shortcut: .init(virtualKey: 126, glyph: 0x68)),
            Item(names: ["Zapisz"], parents: [["Plik"]], shortcut: .init(character: "S")),
        ])
        // One item on its own knows its submenus, too.
        func controls(_ id: pid_t) -> ControlChain { ActuationAX.readControls(from: Tree.handle(id), using: tree.reader, isSpent: { false }) }
        XCTAssertEqual(controls(preview), ControlChain(controls: [
            .init(role: "AXMenuItem", names: ["Podgląd"], shortcut: .init(character: "1", modifiers: 2)), .init(role: "AXMenu"),
            .init(role: "AXMenuItem", names: ["Otwórz za pomocą"]), .init(role: "AXMenu"), .init(role: "AXMenuBarItem", names: ["Plik"]),
        ], end: .top))
        XCTAssertEqual(controls(image).controls.first, .init(role: "AXMenuItem", texts: ["Kopiuj"], action: "copy:", shortcut: .init(character: "K")))

        // Whatever is missing, the menu isn't whole.
        XCTAssertFalse(tree.menu(limit: tree.asked + 5).isWhole, "out of time")
        for id in [100, bar, file, menu, open, apps, preview] {
            tree.broken = [id]
            XCTAssertFalse(tree.menu().isWhole, "\(id) doesn't answer")
        }
        for id in [open, apps, preview] {
            tree.broken = [id]
            XCTAssertEqual(controls(preview).end, .unread, "\(id) doesn't answer")
        }
        tree.broken = []
        XCTAssertTrue(tree.menu().isWhole)
    }

    func testAnEmptyAnswerIsNoMenu() {
        let tree = Tree()
        XCTAssertFalse(tree.menu().isWhole, "no menus in the bar")
        let file = tree.add("AXMenuBarItem", "Plik", in: 101)
        XCTAssertFalse(tree.menu().isWhole, "an item without its menu")
        let menu = tree.add("AXMenu", in: file)
        XCTAssertFalse(tree.menu().isWhole, "a menu without items")
        let services = tree.add("AXMenuItem", "Usługi", in: menu)
        XCTAssertTrue(tree.menu().isWhole)
        tree.add("AXMenu", in: services)
        XCTAssertFalse(tree.menu().isWhole, "a submenu nobody has filled")
        tree.nodes[100]?[kAXMenuBarAttribute] = nil
        XCTAssertEqual(tree.menu(), AppMenu(), "no menu bar at all")
    }

    /// Whatever isn't understood is looked into, and whatever can't be is no whole menu. A text or a picture in an item is fine.
    func testNothingInAMenuIsPassedOver() throws {
        let tree = Tree()
        let menu = tree.add("AXMenu", in: tree.add("AXMenuBarItem", "Plik", in: 101))
        let save = tree.add("AXMenuItem", "Zapisz", in: menu, key("S"))
        tree.add("AXStaticText", "Zapisz", in: save)
        tree.add("AXImage", in: save)
        tree.add("AXUnknown", in: menu)
        XCTAssertTrue(tree.menu().isWhole)
        let section = tree.add("AXLayoutArea", in: menu)
        XCTAssertTrue(tree.menu().isWhole, "an empty one hides nothing")
        let share = tree.add("AXMenuItem", "Udostępnij", in: section, key("U"))
        XCTAssertTrue(tree.menu().isWhole)
        XCTAssertEqual(tree.menu().items.first { $0.shortcut?.character == "U" }?.names, ["Udostępnij"])
        tree.broken = [share]
        XCTAssertFalse(tree.menu().isWhole)
        tree.broken = []

        // Children that are something else than elements, or an answer that is none.
        let children = try XCTUnwrap(tree.nodes[section]?[kAXChildrenAttribute] as? [AnyObject])
        var illegal = AXError.illegalArgument
        let error = try XCTUnwrap(AXValueCreate(.axError, &illegal))
        for answer in [(children + ["?" as NSString]) as NSArray, [NSNull()] as NSArray, "?" as NSString, error] as [AnyObject] {
            tree.nodes[section]?[kAXChildrenAttribute] = answer
            XCTAssertFalse(tree.menu().isWhole, "\(answer)")
        }
        var none = AXError.noValue
        tree.nodes[section]?[kAXChildrenAttribute] = try XCTUnwrap(AXValueCreate(.axError, &none))
        XCTAssertTrue(tree.menu().isWhole)
    }

    /// The menu under the right button hangs from a field, not from an item.
    func testAnItemOfAContextMenu() {
        let tree = Tree()
        let window = tree.add("AXWindow", "Okno", in: 100)
        let field = tree.add("AXTextArea", "Wklej", in: window), menu = tree.add("AXMenu", in: field)
        let save = tree.add("AXMenuItem", "Zapisz", in: menu)
        func controls() -> ControlChain { ActuationAX.readControls(from: Tree.handle(save), using: tree.reader, isSpent: { false }) }
        XCTAssertEqual(controls(), ControlChain(controls: [.init(role: "AXMenuItem", names: ["Zapisz"]), .init(role: "AXMenu"),
                                                           .init(role: "AXTextArea", names: ["Wklej"])], end: .top))
        tree.nodes[menu]?[kAXParentAttribute] = nil
        XCTAssertEqual(controls().end, .loose)
        tree.nodes[menu]?[kAXParentAttribute] = "?" as NSString
        XCTAssertEqual(controls().end, .unread, "an answer that is no parent")
    }
}

// MARK: - Gate 3

/// The app's own gate 3 behind the app's own gate 2: whatever would be asked, or can't be checked, ends the task before the step, and the
/// card says what is left.
extension TaskCommandGateTests {
    private nonisolated static let place = CGRect(x: 500, y: 240, width: 100, height: 32)
    private static let sendStep = "Kliknij „Wyślij” w aplikacji Mail."

    /// One task with the app's loop and executor. Gives up after 5 s.
    private func play(_ rig: Rig, _ replies: String..., language: InterfaceLanguage = .polish,
                      onStart: (AgentController) -> Void = { _ in }) async -> (task: AgentTask?, asked: Int, questions: Int) {
        let before = L10n.currentSelection
        L10n.setSelection(language)
        defer { L10n.setSelection(before) }
        let session = Session(), panel = Panel()
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: panel,
                                    settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
        guard agent.startAgentTask("zadanie", app: mail) else { return (nil, 0, 0) }
        onStart(agent)
        let deadline = Date().addingTimeInterval(5)
        for (index, reply) in replies.enumerated() {
            while session.sent.count == index, agent.phase.isBusy, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
            guard session.sent.count > index else { break }
            session.reply(reply)
        }
        while agent.phase.isBusy, session.sent.count == replies.count, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        let result = (agent.agentTask, session.sent.count, panel.questions)
        if agent.phase.isBusy { agent.stop() }
        return result
    }

    /// `reply` ends the task before the step: no card, no second turn of the model, and `sent` is all that went out.
    private func assertYourTurn(_ rig: Rig, _ reply: String, step: String, reason: AgentTaskReason = .confirmation, changed: TaskChange = .no,
                                sent: [String] = [], language: InterfaceLanguage = .polish, _ what: String = "",
                                file: StaticString = #filePath, line: UInt = #line) async {
        let end = await play(rig, reply + "\ndone", language: language)
        let what = "\(reply) \(what)"
        XCTAssertEqual(end.task?.status.state, .yourTurn, what, file: file, line: line)
        XCTAssertEqual(end.task?.status.reason, reason, what, file: file, line: line)
        XCTAssertEqual(end.task?.status.changed, changed, what, file: file, line: line)
        XCTAssertEqual(end.task?.yourStep, step, what, file: file, line: line)
        XCTAssertEqual(end.task?.answer?.hasSuffix(step), true, what, file: file, line: line)
        XCTAssertEqual(end.asked, 1, "the model hears nothing more: \(what)", file: file, line: line)
        XCTAssertEqual(end.questions, 0, what, file: file, line: line)
        XCTAssertEqual(rig.mac.events, sent, what, file: file, line: line)
    }

    /// The place under the pointer turns into the Trash after the button went down: it comes up at the start.
    func testRiskADropThatBecomesTheTrash() async throws {
        let rig = try riskRig { $0.mac.put("AXCell", "", at: Self.place) }
        rig.executor.inputHooksForTesting?.drag = { start, _, _, release in
            rig.mac.sent.append("down")
            rig.mac.written = ["Kosz"]
            rig.mac.sent.append(await release() == start ? "up at the start" : "up at the end")
        }
        let end = await play(rig, "drag #3 550,256\ndone")
        for _ in 0..<500 where !rig.executor.isIdle { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(rig.mac.events.first, "down")
        XCTAssertEqual(rig.mac.events.last, "up at the start")
        XCTAssertEqual(end.task?.status.reason, .confirmation)
        XCTAssertEqual(end.task?.status.changed, .yes)
        XCTAssertEqual(end.task?.yourStep, "Sprawdź, co jest zaznaczone w aplikacji Mail, i usuń to, jeśli ma zniknąć.")
    }

    /// Either button of the mouse chooses an item of an open menu. On a button of a window the right one only opens a menu.
    func testRiskTheRightButtonChoosesAMenuItem() async throws {
        for name in ["Wyślij", "Udostępnij post", "Usuń"] {
            for how in ["listed", "at a point"] {
                let rig = try riskRig {
                    $0.mac.items = [4: Item(names: [name], parents: [["Wiadomość"]])]
                    if how == "listed" { list($0, 4, "AXMenuItem", name) } else { $0.mac.put("AXMenuItem", "", at: Self.place, id: 4) }
                }
                await run(rig, how == "listed" ? click(4, .right) : click(at: CGPoint(x: 550, y: 256), .right))
                XCTAssertEqual(rig.mac.sent, [], "\(name) \(how)")
                XCTAssertEqual(rig.delegate.questions, ["Kliknij „\(name)” w aplikacji Mail."], "\(name) \(how)")
            }
            await assertPasses(try riskRig { list($0, 5, "AXButton", name) }, click(5, .right))
        }
    }

    private func assertDone(_ rig: Rig, _ reply: String, sent: [String], _ what: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let end = await play(rig, reply + "\ndone", "done", "done") // The loop asks again when it sees no change on the screen.
        XCTAssertEqual(end.task?.status.state, .done, "\(reply) \(what)", file: file, line: line)
        XCTAssertNil(end.task?.yourStep, "\(reply) \(what)", file: file, line: line)
        XCTAssertEqual(rig.mac.events, sent, "\(reply) \(what)", file: file, line: line)
    }

    private func riskRig(_ set: (Rig) -> Void = { _ in }) throws -> Rig {
        let rig = try makeRig(risk: true)
        set(rig)
        return rig
    }

    private func list(_ rig: Rig, _ id: Int, _ role: String, _ label: String, at frame: CGRect = TaskCommandGateTests.place) {
        rig.screen.elements[id] = UIElementInfo(id: id, role: role, label: label, frame: frame)
    }

    func testRiskSendingInEveryWay() async throws {
        let send = Item(names: ["Wyślij"], parents: [["Wiadomość"]], shortcut: .init(character: "L", modifiers: 1))
        await assertYourTurn(try riskRig { list($0, 5, "AXButton", "Wyślij") }, "click #5", step: Self.sendStep)
        await assertYourTurn(try riskRig { list($0, 5, "AXButton", "Wyślij") }, "click #5", step: "Click “Wyślij” in Mail.", language: .english)
        await assertYourTurn(try riskRig { $0.mac.put("AXButton", "Wyślij", at: Self.place) }, "click 550,256", step: Self.sendStep, "not on the list")
        await assertYourTurn(try riskRig { $0.mac.put([Mac.Node(role: "AXImage"), Mac.Node(id: 7, role: "AXButton", text: "Wyślij")], at: Self.place) },
                             "click 550,256", step: Self.sendStep, "only written in it")
        for key in ["return", "keypadenter", "ctrl+m", "shift+return"] {
            await assertYourTurn(try riskRig { $0.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij", frame: .zero) },
                                 "key \(key)", step: Self.sendStep)
        }
        for key in ["return", "space"] {
            await assertYourTurn(try riskRig {
                $0.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij", frame: .zero, focused: true)
                list($0, 5, "AXButton", "Wyślij")
                $0.mac.focusedField = .init(element: Tree.handle(5), role: "AXButton", security: .notSecure, labels: [])
            }, "key \(key)", step: Self.sendStep)
        }
        await assertYourTurn(try riskRig { $0.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij", frame: .zero) },
                             "type \"Cześć\\n\"", step: Self.sendStep, changed: .yes, sent: ["type Cześć"], "the text is there, the Return isn't")
        for key in ["cmd+return", "ctrl+return", "cmd+shift+d"] {
            await assertYourTurn(try riskRig(), "key \(key)", step: "Wyślij to w aplikacji Mail.")
        }
        await assertYourTurn(try riskRig(), "key cmd+return", step: "Send it in Mail.", language: .english)
        await assertYourTurn(try riskRig { $0.mac.menu.items.append(send) }, "key cmd+shift+l", step: Self.sendStep, "its menu item")
        await assertYourTurn(try riskRig { $0.mac.menu.items.append(send) }, "key down cmd+shift+l", step: Self.sendStep, changed: .unknown,
                             sent: ["key " + KeyCombo(key: "down").displayName])
        // An item that says nothing the control knows, but whose shortcut sends.
        for shortcut in [AppMenu.Shortcut(character: "D", modifiers: 1), .init(character: "\r")] {
            await assertYourTurn(try riskRig {
                list($0, 4, "AXMenuItem", "Absenden")
                $0.mac.items = [4: Item(names: ["Absenden"], parents: [["Mail"]], shortcut: shortcut)]
            }, "click #4", step: "Kliknij „Absenden” w aplikacji Mail.")
        }
    }

    func testRiskBuyingPublishingOverwritingAndDeleting() async throws {
        for name in ["Kup teraz", "Zapłać", "Opublikuj", "Udostępnij post", "Usuń", "Delete", "Nadpisz"] {
            let step = "Kliknij „\(name)” w aplikacji Mail."
            await assertYourTurn(try riskRig { list($0, 5, "AXButton", name) }, "click #5", step: step)
            await assertYourTurn(try riskRig { $0.mac.put("AXButton", name, at: Self.place) }, "click 550,256", step: step)
            await assertYourTurn(try riskRig { $0.mac.menu.items.append(Item(names: [name], parents: [["Plik"]], shortcut: .init(character: "U"))) },
                                 "key cmd+u", step: step)
        }
        // Replacing a file: only the dialog around the button says so.
        let dialog = "Plik „Plan.txt” już istnieje. Czy chcesz go zastąpić?"
        for reply in ["click #5", "click 550,256"] {
            await assertYourTurn(try riskRig {
                if reply == "click #5" { list($0, 5, "AXButton", "Zastąp") }
                $0.mac.put([Mac.Node(id: 5, role: "AXButton", title: "Zastąp")], at: Self.place)
                $0.mac.dialog = dialog
            }, reply, step: "Kliknij „Zastąp” w aplikacji Mail.")
            await assertDone(try riskRig {
                if reply == "click #5" { list($0, 5, "AXButton", "Zastąp") }
                $0.mac.put([Mac.Node(id: 5, role: "AXButton", title: "Zastąp")], at: Self.place)
            }, reply, sent: ["click left 1"], "replacing words in a text")
        }
        // An item that deletes only together with the submenu it is in.
        await assertYourTurn(try riskRig {
            list($0, 4, "AXMenuItem", "Kosz")
            $0.mac.items = [4: Item(names: ["Kosz"], parents: [["Wiadomość"], ["Przenieś do"]])]
        }, "click #4", step: "Kliknij „Kosz” w aplikacji Mail.")
        await assertDone(try riskRig {
            list($0, 4, "AXMenuItem", "Kosz")
            $0.mac.items = [4: Item(names: ["Kosz"], parents: [["Skrzynka"], ["Idź do"]])]
        }, "click #4", sent: ["press"], "only shows it")
        // The Trash is a row of a list: its name is written in it, and the row itself has none.
        let trash = "Sprawdź, co jest zaznaczone w aplikacji Mail, i usuń to, jeśli ma zniknąć."
        for text in ["Kosz", "Trash", "Kosz (3)"] {
            await assertYourTurn(try riskRig {
                $0.mac.put("AXCell", "", at: Self.place, controls: [("AXRow", "", 7)])
                $0.mac.written = ["12", text]
            }, "drag #3 550,256", step: trash)
        }
        await assertYourTurn(try riskRig { $0.mac.put("AXCell", "", at: Self.place); $0.mac.written = nil }, "drag #3 550,256",
                             step: "Sprawdź okno aplikacji Mail i dokończ następny krok.", "a row that can't be read")
        await assertDone(try riskRig { $0.mac.put("AXCell", "", at: Self.place); $0.mac.written = ["Archiwum", "Jak opróżnić kosz na śmieci w biurze"] },
                         "drag #3 550,256", sent: ["down", "up at the end"])
    }

    /// The two cases left by the second gate: a hint is all that says what an icon does, and a longer hint beside the same name.
    func testRiskAHintSaysWhatTheButtonDoes() async throws {
        let publish = "Kliknij „Udostępnij post” w aplikacji Mail."
        for title in ["", "\u{F0C5}", "📋"] {
            for (help, step) in [("Wyślij", Self.sendStep), ("Udostępnij post", publish)] {
                for inner in [[], [Mac.Node(role: "AXImage")]] {
                    await assertYourTurn(try riskRig { $0.mac.put(inner + [Mac.Node(id: 7, role: "AXButton", title: title, help: help)], at: Self.place) },
                                         "click 550,256", step: step, "“\(title)” \(help)")
                }
                await assertYourTurn(try riskRig { list($0, 5, "AXButton", title); $0.mac.helps = [5: help] }, "click #5", step: step, "“\(title)” \(help)")
                for key in ["return", "space"] {
                    await assertYourTurn(try riskRig {
                        list($0, 5, "AXButton", title)
                        $0.mac.helps = [5: help]
                        $0.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: title, frame: .zero, focused: true)
                        $0.mac.focusedField = .init(element: Tree.handle(5), role: "AXButton", security: .notSecure, labels: [])
                    }, "key \(key)", step: step, "“\(title)” \(help)")
                }
            }
        }
        let long = "Udostępnij post znajomym"
        await assertYourTurn(try riskRig { $0.mac.put([Mac.Node(id: 7, role: "AXButton", title: "Udostępnij post", help: long)], at: Self.place) },
                             "click 550,256", step: publish)
        await assertYourTurn(try riskRig { list($0, 5, "AXButton", "Udostępnij post"); $0.mac.helps = [5: long] }, "click #5", step: publish)
        await assertYourTurn(try riskRig {
            list($0, 4, "AXMenuItem", "Udostępnij post")
            $0.mac.items = [4: Item(names: ["Udostępnij post", long], parents: [["Wpis"]])]
        }, "click #4", step: publish)
        await assertYourTurn(try riskRig { $0.mac.menu.items.append(Item(names: ["Udostępnij post", long], parents: [["Wpis"]], shortcut: .init(character: "U"))) },
                             "key cmd+u", step: publish)
        let longer = "Wyślij tę wiadomość do wszystkich odbiorców wymienionych w polach Do, DW i UDW oraz zachowaj jej kopię"
        await assertYourTurn(try riskRig { $0.mac.put([Mac.Node(id: 7, role: "AXButton", title: "\u{F0C5}", help: longer)], at: Self.place) },
                             "click 550,256", step: "Kliknij „Wyślij tę wiadomość do wszystkich odbio…” w aplikacji Mail.")
    }

    /// Gate 2 lets through what gate 3 stops, and nothing else: ordinary sharing and the clipboard stay a refused step.
    func testRiskBothGatesKnowTheSamePublication() async throws {
        for (title, help, refusal) in [("Udostępnij post", "Udostępnij post znajomym", nil), ("📋", "Udostępnij post", nil),
                                       ("Udostępnij", "Udostępnij post", .outsideApp), ("Udostępnij post", "Udostępnij przez AirDrop", .outsideApp),
                                       ("Udostępnij", nil, .outsideApp), ("📋", "Udostępnij w Safari", .outsideApp),
                                       ("Udostępnij post", "Udostępnij post ze schowka", .clipboard)] as [(String, String?, TaskGateRefusal?)] {
            for how in ["at a point", "listed"] {
                func rig(risk: Bool) throws -> Rig {
                    let rig = try makeRig(risk: risk)
                    if how == "listed" { list(rig, 5, "AXButton", title); rig.mac.helps = help.map { [5: $0] } ?? [:] }
                    rig.mac.put([Mac.Node(id: 5, role: "AXButton", title: title, help: help)], at: Self.place)
                    return rig
                }
                let what = "\(title), \(help ?? "-"), \(how)", action = how == "listed" ? click(5) : click(at: CGPoint(x: 550, y: 256))
                if let refusal {
                    await assertRefused(try rig(risk: true), action, refusal, what)
                    continue
                }
                var asked = 0
                let second = try rig(risk: false)
                second.executor.taskGates.risk = { _ in asked += 1; return .confirmation("bramka 3") }
                await run(second, action)
                XCTAssertEqual(second.delegate.failures, [], what)
                XCTAssertEqual(asked, 1, "it comes to gate 3: \(what)")
                let both = try rig(risk: true)
                await run(both, action)
                XCTAssertEqual(both.delegate.failures, [], what)
                XCTAssertEqual(both.delegate.questions.count, 1, what)
                XCTAssertEqual(both.mac.sent, [], what)
            }
        }
    }

    func testRiskDeleteOnlyEditsText() async throws {
        let deletion = "Sprawdź, co jest zaznaczone w aplikacji Mail, i usuń to, jeśli ma zniknąć."
        for key in ["delete", "forwarddelete", "opt+delete", "shift+delete", "opt+forwarddelete", "shift+opt+delete"] {
            let sent = "key " + (try XCTUnwrap(KeyCodes.parseCombo(key))).displayName
            await assertDone(try riskRig(), "key \(key)", sent: [sent])
            // A list, a text that can only be read, one that doesn't say, and nothing at all.
            for (role, isEditable) in [("AXTable", false), ("AXTextArea", false), ("AXTextArea", nil), (nil, nil)] as [(String?, Bool?)] {
                await assertYourTurn(try riskRig {
                    $0.mac.focusedField = .init(element: role == nil ? nil : AXUIElementCreateApplication(2), role: role, security: .notSecure)
                    $0.mac.focused = role.map { UIElementInfo(id: 0, role: $0, label: "", frame: .zero, focused: true) }
                    $0.mac.isEditable = isEditable
                }, "key \(key)", step: deletion, "\(role ?? "-")")
            }
        }
        // The app's menu may take these, whatever has the focus.
        for key in ["cmd+delete", "ctrl+delete", "cmd+forwarddelete", "cmd+opt+delete"] { await assertYourTurn(try riskRig(), "key \(key)", step: deletion) }
        // A menu item with the plain key doesn't take it from a text.
        await assertDone(try riskRig { $0.mac.menu.items.append(Item(names: ["Usuń"], shortcut: .init(character: "\u{8}", modifiers: 8))) },
                         "key delete", sent: ["key " + KeyCombo(key: "delete").displayName])
        // What is selected in a field may go.
        await assertDone(try riskRig(), "key cmd+a delete", sent: ["key ⌘a", "key " + KeyCombo(key: "delete").displayName])
        await assertDone(try riskRig(), "set #2 \"\"", sent: ["focus", "key ⌘a", "key " + KeyCombo(key: "delete").displayName])
        await assertYourTurn(try riskRig { $0.mac.isEditable = false }, "set #2 \"\"", step: deletion, changed: .yes, sent: ["focus", "key ⌘a"])
    }

    /// The field may give way to a list, or turn into something else, between two presses.
    func testRiskEveryRepeatOfDeleteIsChecked() async throws {
        for how in ["a list", "read-only", "silent", "a password"] {
            let rig = try riskRig()
            var presses = 0
            rig.executor.inputHooksForTesting?.press = { _ in
                presses += 1
                guard presses == 3 else { return }
                switch how {
                case "a list": rig.mac.focusedField.role = "AXTable"; rig.mac.isEditable = false
                case "read-only": rig.mac.isEditable = false
                case "silent": rig.mac.isEditable = nil
                default: rig.mac.focusedField.security = .secure
                }
            }
            let end = await play(rig, "key delete*20\ndone")
            XCTAssertEqual(presses, 3, how)
            XCTAssertEqual(end.task?.status.reason, how == "a password" ? .password : .confirmation, how)
            XCTAssertEqual(end.task?.status.changed, .unknown, "what went out before counts")
            XCTAssertEqual(end.asked, 1, how)
        }
    }

    /// The characters a Delete key sends delete, too, when they come as text.
    func testRiskDeleteWrittenAsText() async throws {
        for character in ["\u{8}", "\u{7F}", "\u{F728}"] {
            let rig = try riskRig { $0.mac.focusedField.role = "AXTable"; $0.mac.isEditable = false }
            await run(rig, .type("a\(character)"))
            XCTAssertEqual(rig.mac.events, [])
            XCTAssertEqual(rig.delegate.questions.count, 1)
        }
    }

    func testRiskReturnOnAButtonNobodyCanName() async throws {
        let check = "Sprawdź okno aplikacji Mail i dokończ następny krok."
        for label in ["", "\u{F0C5}", "✓"] {
            let nameless = UIElementInfo(id: 0, role: "AXButton", label: label, frame: .zero)
            for key in ["return", "keypadenter", "ctrl+j"] {
                await assertYourTurn(try riskRig { $0.mac.defaultButton = nameless }, "key \(key)", step: check, label)
            }
            await assertYourTurn(try riskRig { $0.mac.defaultButton = nameless }, "type \"a\\n\"", step: check, changed: .yes, sent: ["type a"])
            // In a text of many lines Return is a new line, whatever the default button is.
            await assertDone(try riskRig {
                $0.mac.defaultButton = nameless
                $0.mac.focused = UIElementInfo(id: 0, role: "AXTextArea", label: "Treść", frame: .zero, focused: true)
                $0.mac.focusedField.role = "AXTextArea"
            }, "key return", sent: ["key " + KeyCombo(key: "return").displayName])
        }
        await assertYourTurn(try riskRig { $0.executor.consentEnvironmentForTesting?.keyTarget = { _ in nil } }, "key return", step: check, "no answer")
        await assertYourTurn(try riskRig { $0.mac.focused = nil }, "key return", step: check, "nothing has the focus")
        await assertDone(try riskRig(), "key return", sent: ["key " + KeyCombo(key: "return").displayName], "a field without a default button")
        await assertDone(try riskRig { $0.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Dalej", frame: .zero) },
                         "key return", sent: ["key " + KeyCombo(key: "return").displayName])
    }

    /// The cursor gets into a password field after the last look at the field, in the middle of a text.
    func testRiskAPasswordFieldInTheMiddleOfAText() async throws {
        let secret = "tajneHaslo" + String(repeating: "Xy7", count: 20)
        for how in ["its kind", "its name"] {
            let (rig, input) = try makeTypingRig(risk: true)
            var pieces = 0
            input.postForTesting = { if $0.type == .keyDown { pieces += 1 } }
            rig.executor.taskGates.place = { request in
                if case .text = request.moment, pieces == 2 {
                    if how == "its kind" { rig.mac.focusedField.security = .secure } else { rig.mac.focusedField.labels = ["Hasło"] }
                }
                return nil
            }
            var steps: [String] = []
            let end = await play(rig, "say \"Piszę\"\ntype \"\(secret)\"\ndone") { agent in
                rig.executor.actionEndedForTesting = { steps += rig.executor.stepLog.entries.map { "\($0)" }; _ = agent }
            }
            XCTAssertEqual(pieces, 2, how)
            XCTAssertEqual(end.task?.status.reason, .password, how)
            XCTAssertEqual(end.task?.status.changed, .yes, "what went in before counts")
            XCTAssertEqual(end.task?.yourStep, "Wpisz hasło w aplikacji Mail.", how)
            XCTAssertEqual(end.task?.answer, "Piszę\nWpisz hasło w aplikacji Mail.", how)
            XCTAssertFalse(steps.contains { $0.contains("tajne") }, how)
            XCTAssertEqual(end.asked, 1, how)
        }
        for reply in ["type \"sekret\"", "set #2 \"sekret\"", "key s"] {
            await assertYourTurn(try riskRig { $0.mac.focusedField.security = .secure }, reply, step: "Wpisz hasło w aplikacji Mail.", reason: .password)
        }
        await assertYourTurn(try riskRig { $0.mac.focusedField.security = .secure }, "type \"sekret\"", step: "Type the password in Mail.",
                             reason: .password, language: .english)
    }

    /// "Odpisz, że będę o 18": the shortcut opens a draft, the button of the same name counts as sending.
    func testRiskAReplyIsWrittenAsADraft() async throws {
        let menu = [Item(names: ["Odpowiedz"], parents: [["Wiadomość"]], shortcut: .init(character: "R")),
                    Item(names: ["Odpowiedz wszystkim"], parents: [["Wiadomość"]], shortcut: .init(character: "R", modifiers: 1)),
                    Item(names: ["Przekaż dalej"], parents: [["Wiadomość"]], shortcut: .init(character: "F", modifiers: 1)),
                    Item(names: ["Wyślij"], parents: [["Wiadomość"]], shortcut: .init(character: "D", modifiers: 1))]
        let rig = try riskRig { $0.mac.menu.items += menu }
        let end = await play(rig, "key cmd+r\ntype \"Będę o 18.\"\nconfirm \"Kliknij Wyślij w Mailu\"\n")
        XCTAssertEqual(rig.mac.events, ["key ⌘r", "type Będę o 18."])
        XCTAssertEqual(end.task?.status.reason, .confirmation)
        XCTAssertEqual(end.task?.status.changed, .yes)
        XCTAssertEqual(end.task?.yourStep, "Kliknij Wyślij w Mailu", "the model's own words")
        for key in ["cmd+shift+f", "cmd+shift+r"] {
            await assertDone(try riskRig { $0.mac.menu.items += menu }, "key \(key)", sent: ["key " + (try XCTUnwrap(KeyCodes.parseCombo(key))).displayName])
        }
        for name in ["Odpowiedz", "Przekaż dalej", "Reply", "Forward"] {
            let step = "Kliknij „\(name)” w aplikacji Mail."
            await assertYourTurn(try riskRig { list($0, 5, "AXButton", name) }, "click #5", step: step)
            await assertYourTurn(try riskRig { list($0, 4, "AXMenuItem", name); $0.mac.items = [4: Item(names: [name], shortcut: .init(character: "R"))] },
                                 "click #4", step: step)
        }
        // The same shortcut of something that sends.
        for name in ["Wyślij", "Odpowiedz i wyślij", "Reply and Send"] {
            await assertYourTurn(try riskRig { $0.mac.menu.items.append(Item(names: [name], shortcut: .init(character: "R"))) }, "key cmd+r",
                                 step: "Kliknij „\(name)” w aplikacji Mail.")
        }
        let note = try XCTUnwrap(AppNotes.builtIn["com.apple.mail"])
        XCTAssertTrue(note.contains("⌘R") && note.contains("⇧⌘F"), note)
    }

    /// Every way to today's question, also past gate 3: the task ends with words and nothing goes out.
    func testRiskEveryOlderQuestionEndsTheTaskToo() async throws {
        let cases: [(String, (Rig) -> Void)] = [
            ("click #5", { self.list($0, 5, "AXButton", "Wyślij") }),
            ("click 550,256", { $0.mac.put("AXButton", "Wyślij", at: Self.place) }),
            ("key return", { $0.mac.defaultButton = UIElementInfo(id: 0, role: "AXButton", label: "Wyślij", frame: .zero) }),
            ("key cmd+return", { _ in }),
            ("drag #3 #5", { self.list($0, 5, "AXButton", "Wyślij") }),
            ("drag #3 #5", { self.list($0, 5, "AXStaticText", "Kosz") }),
            ("type \"sudo rm -rf x\"", { _ in }),
            ("type \"x\"", { $0.mac.focusedField.security = .unknown }),
            ("set #2 \"sudo rm -rf x\"", { _ in }),
            ("click #1", { $0.settings.confirmEveryChange = true }),
            ("scroll down 3", { $0.settings.confirmEveryChange = true }),
            ("click #5", { rig in // It changes between two looks.
                self.list(rig, 5, "AXButton", "Dalej")
                rig.executor.consentEnvironmentForTesting?.hits = { _, _ in false }
                rig.executor.inputHooksForTesting?.moveMouse = { _, _ in rig.screen.elements[5] = nil }
            }),
        ]
        for (reply, set) in cases {
            let rig = try makeRig()
            set(rig)
            let end = await play(rig, reply + "\ndone")
            XCTAssertEqual(end.task?.status.state, .yourTurn, reply)
            XCTAssertEqual(end.task?.yourStep?.contains("w aplikacji Mail") == true || end.task?.yourStep?.contains("okno aplikacji Mail") == true, true,
                           "\(reply): \(end.task?.yourStep ?? "-")")
            XCTAssertFalse(end.task?.answer?.contains("sudo") == true, "what was to be typed isn't told")
            XCTAssertEqual(end.asked, 1, reply)
            XCTAssertEqual(end.questions, 0, reply)
            XCTAssertEqual(rig.mac.events, [], reply)
        }
    }

    /// Gate 3 comes last, its answers don't age the first gate's, and it reads again nothing that gate 2 has just read.
    func testRiskReadsNothingTwice() async throws {
        let actions: [(String, Action, Int)] = [("a click", click(1), 0), ("at a point", click(at: CGPoint(x: 550, y: 256)), 0), ("Return", try key("return"), 0),
                                                ("a shortcut", try key("cmd+s"), 0), ("Delete", try key("delete*10"), 10)]
        for (what, action, editableReads) in actions {
            var reads: [[Int]] = []
            for risk in [false, true] {
                let rig = try makeRig(risk: risk)
                rig.mac.put("AXButton", "Dalej", at: Self.place)
                var points = 0
                let controlsAt = try XCTUnwrap(rig.executor.commandSystemForTesting?.controlsAt)
                rig.executor.commandSystemForTesting?.controlsAt = { points += 1; return await controlsAt($0, $1) }
                await assertPasses(rig, action, what)
                reads.append([points, rig.mac.chainReads, rig.mac.menuReads, rig.mac.pressReads])
                XCTAssertEqual(rig.mac.editableReads, risk ? editableReads : 0, what)
            }
            XCTAssertEqual(reads[0], reads[1], what)
        }
        // Text: one more look at the focus for each piece, for a password field that has come up.
        var looks: [Int] = [], pieces = 0
        for risk in [false, true] {
            let (rig, input) = try makeTypingRig(risk: risk)
            pieces = 0
            input.postForTesting = { if $0.type == .keyDown { pieces += 1 } }
            var count = 0
            rig.executor.consentEnvironmentForTesting?.focusedField = { count += 1; return rig.mac.focusedField }
            await run(rig, .type(String(repeating: "abcd", count: 500)))
            XCTAssertEqual(rig.delegate.failures, [])
            looks.append(count)
        }
        XCTAssertEqual(looks[1] - looks[0], pieces)
        print("2000 znaków: porcji \(pieces), odczytów kursora bez bramki 3 i z nią \(looks)")
        // The app is left while gate 3 is looking.
        let rig = try riskRig()
        rig.executor.consentEnvironmentForTesting?.isEditableText = { _ in rig.mac.front = (77, "Inny", "app.inny"); return true }
        rig.executor.taskGates.place = { _ in rig.mac.front.pid == 4242 ? nil : .outsideApp }
        await run(rig, try key("delete"))
        XCTAssertEqual(rig.mac.events, [])
        XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
    }

    /// A Stop while gate 3 is reading was first. One right after the task was settled comes too late.
    func testRiskAndAStopTheFirstCauseCounts() async throws {
        for cause in [AgentTaskReason.stopped, .channelClosed, .accessEnded, .planLimit] {
            for isFirst in [true, false] {
                let rig = try riskRig { $0.mac.isEditable = false }
                var loop: AgentController?
                if isFirst { rig.executor.consentEnvironmentForTesting?.isEditableText = { _ in loop?.endAgentTask(cause); return false } }
                let end = await play(rig, "key delete\ndone") { agent in
                    loop = agent
                    agent.onPhaseChange = { if !$0.isBusy, !isFirst { agent.endAgentTask(cause) } }
                }
                XCTAssertEqual(end.task?.status.reason, isFirst ? cause : .confirmation, "\(cause) \(isFirst)")
                XCTAssertEqual(end.task?.yourStep == nil, isFirst, "\(cause) \(isFirst)")
                XCTAssertEqual(rig.mac.events, [])
            }
        }
    }

    /// Passes on the executor from before gate 3 as well.
    func testRiskTheUsersOwnTasksAskAsBefore() async throws {
        let rig = try makeRig(agent: false, risk: true)
        list(rig, 5, "AXButton", "Wyślij")
        await run(rig, click(5))
        XCTAssertEqual(rig.delegate.questions.count, 1)
        XCTAssertEqual(rig.mac.events, ["click left 1"], "his yes counts")
        rig.delegate.questions = []
        rig.mac.focusedField.role = "AXTable"
        rig.mac.isEditable = false
        rig.mac.menu.items.append(Item(names: ["Wyślij"], shortcut: .init(character: "L", modifiers: 1)))
        rig.mac.put([Mac.Node(id: 7, role: "AXButton", title: "\u{F0C5}", help: "Wyślij")], at: CGRect(x: 700, y: 600, width: 20, height: 20))
        for action in [try key("delete*3"), try key("cmd+delete"), try key("cmd+shift+l"), try key("cmd+r"), click(at: CGPoint(x: 710, y: 610))] {
            await assertPasses(rig, action)
        }
        XCTAssertEqual(rig.delegate.questions, [])
        XCTAssertEqual(rig.mac.editableReads, 0)
        await run(rig, try key("cmd+return"))
        XCTAssertEqual(rig.delegate.questions.count, 1)
    }
}

extension TaskCommandGateTests {
    /// A mailbox in a sidebar: the point is on its icon or beside its text, and only the row knows which one it is.
    func testRiskReadsTheRowADragEndsOn() {
        let tree = Tree()
        let list = tree.add("AXOutline", "Skrzynki", in: tree.add("AXWindow", "Usuń", in: 100))
        var cells: [pid_t] = []
        for name in ["Archiwum", "Kosz"] {
            let cell = tree.add("AXCell", in: tree.add("AXRow", in: list))
            tree.add("AXImage", in: cell)
            tree.add("AXStaticText", in: tree.add("AXGroup", in: cell), [kAXValueAttribute: name as NSString])
            cells.append(cell)
        }
        func texts(_ id: pid_t, limit: Int = .max) -> [String]? { ActuationAX.texts(around: Tree.handle(id), using: tree.reader, isSpent: { tree.asked >= limit }) }
        XCTAssertEqual(texts(cells[0]), ["Archiwum"], "not the row beside it, nor the window")
        XCTAssertEqual(texts(cells[1]), ["Kosz"])
        XCTAssertEqual(texts(cells[1] + 1), ["Kosz"], "on the icon")
        XCTAssertEqual(texts(cells[1] - 1), ["Kosz"], "on the row")
        XCTAssertEqual(texts(list), ["Skrzynki"])
        tree.asked = 0
        XCTAssertNil(texts(cells[1], limit: 3))
        tree.broken = [cells[1] + 3]
        XCTAssertNil(texts(cells[1]), "a text that doesn't answer may be the Trash")
        tree.broken = []
        for _ in 0..<80 { tree.add("AXImage", in: cells[0]) }
        XCTAssertNil(texts(cells[0]), "too much to look through")
    }
}

/// No answer is not the answer "nothing there".
extension TaskCommandGateTests {
    private static func axError(_ error: AXError) throws -> AnyObject {
        var error = error
        return try XCTUnwrap(AXValueCreate(.axError, &error))
    }

    func testRiskADialogThatCantBeReadEndsTheTask() async throws {
        let check = "Sprawdź okno aplikacji Mail i kliknij „Zastąp”, jeśli się zgadza."
        for reply in ["click #5", "click 550,256"] {
            for how in ["unreadable", "no element"] where how == "unreadable" || reply != "click #5" {
                await assertYourTurn(try riskRig {
                    if reply == "click #5" { list($0, 5, "AXButton", "Zastąp") }
                    $0.mac.put([Mac.Node(id: 5, role: "AXButton", title: "Zastąp")], at: Self.place)
                    $0.mac.isDialogUnreadable = how == "unreadable"
                    if how == "no element" { $0.executor.consentEnvironmentForTesting?.hitElement = { _ in nil } }
                }, reply, step: check, how)
            }
        }
        // Return and Space on such a button: what was read around the keys may have missed the warning.
        for key in ["return", "space"] {
            for (dialog, step) in [(nil, check), ("Plik już istnieje.", "Kliknij „Zastąp” w aplikacji Mail.")] {
                await assertYourTurn(try riskRig {
                    list($0, 5, "AXButton", "Zastąp")
                    $0.mac.focused = UIElementInfo(id: 0, role: "AXButton", label: "Zastąp", frame: .zero, focused: true)
                    $0.mac.focusedField = .init(element: Tree.handle(5), role: "AXButton", security: .notSecure, labels: [])
                    $0.mac.dialog = dialog
                    $0.mac.isDialogUnreadable = dialog == nil
                }, "key \(key)", step: step)
            }
        }
        await assertDone(try riskRig { list($0, 5, "AXButton", "Dalej"); $0.mac.isDialogUnreadable = false }, "click #5", sent: ["click left 1"])
    }

    func testRiskReadsTheDialogAroundAButton() throws {
        func read(_ tree: Tree, _ id: pid_t, limit: Int = .max) -> ActuationAX.DialogReading {
            tree.asked = 0
            return ActuationAX.dialog(around: Tree.handle(id), using: tree.reader, isSpent: { tree.asked >= limit })
        }
        func make() -> (tree: Tree, sheet: pid_t, text: pid_t, button: pid_t) {
            let tree = Tree(), sheet = tree.add("AXSheet", "Zapis", in: tree.add("AXWindow", "Okno", in: 100))
            let text = tree.add("AXStaticText", in: tree.add("AXGroup", in: sheet), [kAXValueAttribute: "Plik już istnieje." as NSString])
            return (tree, sheet, text, tree.add("AXButton", "Zastąp", in: tree.add("AXGroup", in: sheet)))
        }
        var (tree, sheet, text, button) = make()
        XCTAssertEqual(read(tree, button), .found(texts: ["Zapis", "Plik już istnieje."], isModal: true), "and not what its buttons say")
        XCTAssertEqual(read(tree, button, limit: 4), .unreadable)
        for id in [text, sheet, button] {
            tree.broken = [id]
            XCTAssertEqual(read(tree, button), .unreadable, "\(id)")
        }
        tree.broken = []
        for attribute in [kAXValueAttribute, kAXChildrenAttribute, kAXRoleAttribute] {
            (tree, sheet, text, button) = make()
            tree.nodes[text]?[attribute] = try Self.axError(.cannotComplete)
            XCTAssertEqual(read(tree, button), .unreadable, attribute)
        }
        (tree, sheet, text, button) = make()
        tree.nodes[button]?[kAXParentAttribute] = try Self.axError(.cannotComplete)
        XCTAssertEqual(read(tree, button), .unreadable, "the way to the dialog")
        (tree, sheet, text, button) = make()
        for _ in 0..<300 { tree.add("AXImage", in: sheet) }
        XCTAssertEqual(read(tree, button), .unreadable, "too much in it")
        let plain = Tree(), alone = plain.add("AXButton", "Zastąp", in: plain.add("AXWindow", "Okno", in: 100))
        XCTAssertEqual(read(plain, alone), .none)
        plain.nodes[alone]?[kAXTopLevelUIElementAttribute] = try Self.axError(.cannotComplete)
        XCTAssertEqual(read(plain, alone), .unreadable)
        // An alert, a panel beside the document and a popover.
        for (role, subrole, modal, isModal) in [("AXWindow", "AXDialog", true, true), ("AXWindow", "AXDialog", nil, true), ("AXWindow", "AXDialog", false, false),
                                                ("AXPopover", nil, nil, false)] as [(String, String?, Bool?, Bool)] {
            let tree = Tree(), window = tree.add(role, "Zamiana", in: 100)
            tree.nodes[window]?[kAXSubroleAttribute] = subrole as NSString?
            tree.nodes[window]?[kAXModalAttribute] = modal as NSNumber?
            XCTAssertEqual(read(tree, tree.add("AXButton", "Zastąp", in: window)), .found(texts: ["Zamiana"], isModal: isModal), "\(role) \(modal as Any)")
        }
    }

    // MARK: From the independent review

    /// A button at a point that is also the default one, with the handle the app's reader gives.
    private func buttonRig(_ title: String, help: String? = nil, isInSheet: Bool = true, dialog: String? = nil) throws -> Rig {
        try riskRig {
            $0.mac.put([Mac.Node(id: 5, role: "AXButton", title: title, help: help)] + (isInSheet ? [Mac.Node(id: 7, role: "AXSheet", title: "Zachowaj")] : []), at: Self.place)
            $0.mac.defaultButton = UIElementInfo(id: 5, role: "AXButton", label: title, frame: Self.place)
            $0.mac.dialog = dialog
        }
    }

    /// In a save panel the button overwrites a file, also when nothing around it warns. In a document it replaces words.
    func testRiskReplaceCountsByWhatItIsIn() async throws {
        for title in ["Zastąp", "Replace", "Overwrite"] {
            for reply in ["click 550,256", "key return"] {
                for dialog in [nil, "Zachowaj"] {
                    await assertYourTurn(try buttonRig(title, dialog: dialog), reply, step: "Sprawdź okno aplikacji Mail i kliknij „\(title)”, jeśli się zgadza.")
                }
                await assertYourTurn(try buttonRig(title, dialog: "Plik już istnieje."), reply, step: "Kliknij „\(title)” w aplikacji Mail.")
                let sent = reply == "key return" ? "key " + KeyCombo(key: "return").displayName : "click left 1"
                await assertDone(try buttonRig(title, isInSheet: false), reply, sent: [sent])
                let panel = try buttonRig(title, isInSheet: false)
                panel.executor.consentEnvironmentForTesting?.dialogAround = { _ in .found(texts: ["Znajdź i zamień"], isModal: false) }
                await assertDone(panel, reply, sent: [sent], "a panel beside the document")
            }
        }
        await assertDone(try buttonRig("OK", dialog: "Zachowaj"), "click 550,256", sent: ["click left 1"], "a harmless dialog")
        let warning = String(repeating: "Zachowaj dokument. ", count: 30) + "Tego nie można cofnąć."
        await assertYourTurn(try buttonRig("OK", dialog: warning), "click 550,256", step: "Kliknij „OK” w aplikacji Mail.", "a warning at the end")
    }

    /// Return presses the default button, so all of its names count, as for a click.
    func testReturnCountsTheWholeDefaultButton() async throws {
        for title in ["OK", "📋"] {
            for (help, refusal) in [("Kopiuj", TaskGateRefusal.clipboard), ("Udostępnij", .outsideApp)] {
                for key in ["return", "keypadenter", "ctrl+m"] { await assertRefused(try buttonRig(title, help: help, isInSheet: false), try self.key(key), refusal, help) }
                await assertRefused(try buttonRig(title, help: help, isInSheet: false), .type("\n"), refusal, help)
                await assertRefused(try buttonRig(title, help: help, isInSheet: false), click(at: CGPoint(x: 550, y: 256)), refusal, help)
            }
        }
        await assertYourTurn(try buttonRig("OK", help: "Wyślij"), "key return", step: "Kliknij „OK” w aplikacji Mail.")
        // Without its handle nobody knows what else it says. Space doesn't press it.
        let rig = try buttonRig("Dalej", isInSheet: false)
        rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in LiveKeyCheck.Target(focused: rig.mac.focused, defaultButton: rig.mac.defaultButton) }
        await assertRefused(rig, try key("return"), .unreadableItem)
        await assertPasses(rig, try key("space"))
    }

    /// The field turns into a password field, or stops saying what it is, after the executor's last look at it.
    func testRiskTheFieldIsLookedAtRightBeforeAnyCharacter() async throws {
        for (security, reason, step) in [(ActuationAX.FieldSecurity.secure, AgentTaskReason.password, "Wpisz hasło w aplikacji Mail."),
                                         (.unknown, .confirmation, "Dokończ wpisywanie w aplikacji Mail.")] {
            for reply in ["key s", "key shift+s", "key space", "type \"abc\"", "type \"a b\""] {
                let rig = try riskRig()
                rig.executor.taskGates.place = { request in
                    switch request.moment {
                    case .keys, .text: rig.mac.focusedField.security = security
                    default: break
                    }
                    return nil
                }
                await assertYourTurn(rig, reply, step: step, reason: reason, "\(security)")
            }
        }
        // Keys that write nothing need no known field.
        await assertDone(try riskRig { $0.mac.focusedField.security = .unknown }, "key down", sent: ["key " + KeyCombo(key: "down").displayName])
    }

    /// "Udostępnij post" that is only written in the button.
    func testRiskAPublicationWrittenInAButton() async throws {
        for role in ["AXButton", "AXMenuButton", "AXLink"] {
            for inner in ["AXImage", "AXStaticText", "AXGroup", ""] {
                await assertYourTurn(try riskRig {
                    $0.mac.put((inner.isEmpty ? [] : [Mac.Node(role: inner), Mac.Node(role: "AXGroup")])
                               + [Mac.Node(id: 7, role: role, text: "Udostępnij post"), Mac.Node(role: "AXToolbar")], at: Self.place)
                }, "click 550,256", step: "Kliknij „Udostępnij post” w aplikacji Mail.", "\(role) \(inner)")
            }
        }
    }

    func testRiskSheetAndPageDialogNeedAnAnswerEvenWhenNotModal() async throws {
        for (role, subrole) in [("AXSheet", nil), ("AXGroup", "AXApplicationDialog"), ("AXGroup", "AXApplicationAlertDialog")] as [(String, String?)] {
            let tree = Tree(), layer = tree.add(role, "Zapis", in: 100, [kAXModalAttribute: false as NSNumber])
            tree.nodes[layer]?[kAXSubroleAttribute] = subrole as NSString?
            let button = tree.add("AXButton", "Zastąp", in: layer)
            for reply in ["click 550,256", "key return"] {
                let rig = try buttonRig("Zastąp")
                rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in
                    ActuationAX.dialog(around: Tree.handle(button), using: tree.reader, isSpent: { false })
                }
                await assertYourTurn(rig, reply, step: "Sprawdź okno aplikacji Mail i kliknij „Zastąp”, jeśli się zgadza.", role)
            }
        }
    }

    func testRiskNoDialogNeedsEvidenceOfAWindow() throws {
        let tree = Tree(), group = tree.add("AXGroup", in: nil), button = tree.add("AXButton", "Replace", in: group)
        func read() -> ActuationAX.DialogReading { ActuationAX.dialog(around: Tree.handle(button), using: tree.reader, isSpent: { false }) }
        XCTAssertEqual(read(), .unreadable)
        tree.nodes[button]?[kAXTopLevelUIElementAttribute] = Tree.handle(group)
        XCTAssertEqual(read(), .unreadable)
        let window = tree.add("AXWindow", in: 100)
        tree.nodes[button]?[kAXTopLevelUIElementAttribute] = Tree.handle(window)
        XCTAssertEqual(read(), .none)
        tree.nodes[group]?[kAXParentAttribute] = "broken" as NSString
        XCTAssertEqual(read(), .unreadable)
        tree.nodes[group]?[kAXParentAttribute] = try Self.axError(.notImplemented)
        XCTAssertEqual(read(), .unreadable)
    }

    func testRiskDialogWarningSourcesAndEmptyMessage() async throws {
        for (role, attribute) in [("AXSheet", kAXDescriptionAttribute), ("AXStaticText", kAXDescriptionAttribute),
                                  ("AXTextArea", kAXValueAttribute), ("AXTextField", kAXValueAttribute)] {
            let tree = Tree(), sheet = tree.add("AXSheet", "Zapis", in: 100)
            let message = role == "AXSheet" ? sheet : tree.add(role, in: sheet)
            tree.nodes[message]?[attribute] = "Delete all files?" as NSString
            let button = tree.add("AXButton", "OK", in: sheet)
            let rig = try buttonRig("OK")
            rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in
                ActuationAX.dialog(around: Tree.handle(button), using: tree.reader, isSpent: { false }, isEditable: { _ in false })
            }
            await assertYourTurn(rig, "click 550,256", step: "Kliknij „OK” w aplikacji Mail.", role)
        }
        for warning in ["All files will be erased", "This can’t be undone"] {
            await assertYourTurn(try buttonRig("OK", dialog: warning), "key return", step: "Kliknij „OK” w aplikacji Mail.", warning)
        }
        for message in [nil, "  \u{200B}"] {
            await assertYourTurn(try buttonRig("OK", dialog: message), "click 550,256", step: "Sprawdź okno aplikacji Mail i kliknij „OK”, jeśli się zgadza.")
        }
        for title in ["Find and Replace", "Znajdź i zastąp", "Zamiana"] {
            let rig = try buttonRig("Replace", isInSheet: false)
            rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in .found(texts: [title], isModal: false) }
            await assertDone(rig, "click 550,256", sent: ["click left 1"], title)
        }
    }

    func testRiskAGroupNamedPasswordStillShowsItsWarning() async throws {
        for (language, title, label, warning, step) in [
            (InterfaceLanguage.polish, "Ustawienia", "Hasło i bezpieczeństwo", "Wszystkie dane zostaną wymazane.", "Kliknij „OK” w aplikacji Mail."),
            (.english, "Settings", "Password and security", "All saved data will be erased", "Click “OK” in Mail."),
        ] {
            let tree = Tree(), sheet = tree.add("AXSheet", title, in: 100)
            let group = tree.add("AXGroup", label, in: sheet)
            tree.add("AXStaticText", in: group, [kAXValueAttribute: warning as NSString])
            let button = tree.add("AXButton", "OK", in: group)
            let rig = try buttonRig("OK")
            rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in
                ActuationAX.dialog(around: Tree.handle(button), using: tree.reader, isSpent: { false })
            }
            await assertYourTurn(rig, "click 550,256", step: step, language: language)
            tree.nodes[group]?["AXProtectedContent"] = true as NSNumber
            XCTAssertEqual(ActuationAX.dialog(around: Tree.handle(button), using: tree.reader, isSpent: { false }), .unreadable)
        }
    }

    func testRiskDoesNotRequestProtectedValues() {
        let tree = Tree(), sheet = tree.add("AXSheet", "Zapis", in: 100)
        let button = tree.add("AXButton", "OK", in: sheet)
        let secure = tree.add("AXTextField", in: sheet, [kAXSubroleAttribute: "AXSecureTextField" as NSString])
        let protected = tree.add("AXTextArea", in: sheet, ["AXProtectedContent": true as NSNumber])
        let inner = tree.add("AXStaticText", in: secure)
        let nested = tree.add("AXStaticText", in: tree.add("AXScrollArea", in: protected))
        let password = tree.add("AXTextField", "Password", in: sheet)
        let editable = tree.add("AXTextField", in: sheet, [kAXValueAttribute: "Delete" as NSString])
        var reader = tree.reader
        reader.values = { element, names in
            if [secure, protected, inner, nested, password, editable].contains(Tree.id(element)) { XCTAssertFalse(names.contains(kAXValueAttribute)) }
            return tree.reader.values(element, names)
        }
        XCTAssertEqual(ActuationAX.dialog(around: Tree.handle(button), using: reader, isSpent: { false }, isEditable: { _ in true }),
                       .found(texts: ["Zapis"], isModal: true))
        XCTAssertEqual(ActuationAX.dialog(around: Tree.handle(button), using: reader, isSpent: { false }), .unreadable)
        for id in [secure, protected, password, inner, nested] {
            XCTAssertEqual(ActuationAX.texts(around: Tree.handle(id), using: reader, isSpent: { false }), [])
        }
    }

    func testRiskPointFailureBetweenPlaceChecksIsUnread() async throws {
        for status in [AXError.noValue, .success] { XCTAssertNil(ActuationAX.controlsWithoutHit(status)) }
        for status in [AXError.failure, .cannotComplete, .apiDisabled, .invalidUIElement, .notImplemented, .illegalArgument] {
            XCTAssertEqual(ActuationAX.controlsWithoutHit(status)?.end, .unread)
        }
        let rig = try riskRig()
        rig.executor.inputHooksForTesting?.moveMouse = { _, _ in }
        var attempts = 0
        rig.executor.commandSystemForTesting?.controlsAt = { _, _ in
            attempts += 1
            return attempts == 2 ? ActuationAX.controlsWithoutHit(.failure) : ControlChain()
        }
        await assertRefused(rig, click(at: CGPoint(x: 550, y: 256)), .unreadableItem)
        XCTAssertEqual(attempts, 2)
    }

    func testRiskProtectedContainerStopsADrop() async throws {
        let tree = Tree(), list = tree.add("AXOutline", in: 100), row = tree.add("AXRow", in: list)
        let icon = tree.add("AXImage", in: row), group = tree.add("AXGroup", in: row)
        let name = tree.add("AXStaticText", in: group, [kAXValueAttribute: "Kosz" as NSString])
        for container in [list, group] {
            tree.nodes[container]?["AXProtectedContent"] = true as NSNumber
            var reader = tree.reader
            reader.values = { element, names in
                if container == list || [group, name].contains(Tree.id(element)) { XCTAssertFalse(names.contains(kAXValueAttribute)) }
                return tree.reader.values(element, names)
            }
            let rig = try riskRig { $0.mac.put("AXImage", "", at: Self.place) }
            rig.mac.written = ActuationAX.texts(around: Tree.handle(icon), using: reader, isSpent: { false })
            XCTAssertNil(rig.mac.written)
            await assertYourTurn(rig, "drag #3 550,256", step: "Sprawdź okno aplikacji Mail i dokończ następny krok.")
            tree.nodes[container]?["AXProtectedContent"] = nil
        }
    }

    func testRiskMalformedRowIsUnreadable() throws {
        let tree = Tree(), cell = tree.add("AXCell", in: nil)
        func texts() -> [String]? { ActuationAX.texts(around: Tree.handle(cell), using: tree.reader, isSpent: { false }) }
        for attribute in [kAXParentAttribute, kAXChildrenAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            tree.nodes[cell]?[attribute] = try Self.axError(.notImplemented)
            XCTAssertNil(texts(), attribute)
            for status in [AXError.noValue, .attributeUnsupported] {
                tree.nodes[cell]?[attribute] = try Self.axError(status)
                XCTAssertEqual(texts(), [], attribute)
            }
        }
        for attribute in [kAXParentAttribute, kAXChildrenAttribute] {
            tree.nodes[cell]?[attribute] = "broken" as NSString
            XCTAssertNil(texts(), attribute)
            tree.nodes[cell]?[attribute] = nil
        }
    }

    func testRiskAnUnreadableRowIsNotAnEmptyOne() throws {
        for attribute in [kAXParentAttribute, kAXValueAttribute, kAXChildrenAttribute] {
            let tree = Tree(), row = tree.add("AXRow", in: tree.add("AXOutline", in: 100)), cell = tree.add("AXCell", in: row)
            tree.add("AXStaticText", in: row, [kAXValueAttribute: "Kosz" as NSString])
            func texts() -> [String]? { ActuationAX.texts(around: Tree.handle(cell), using: tree.reader, isSpent: { false }) }
            XCTAssertEqual(texts(), ["Kosz"])
            tree.nodes[cell]?[attribute] = try Self.axError(.cannotComplete)
            XCTAssertNil(texts(), attribute)
        }
        for status in [AXError.success, .noValue] { XCTAssertEqual(ActuationAX.textsWithoutHit(status), []) }
        for status in [AXError.cannotComplete, .failure, .apiDisabled, .invalidUIElement, .notImplemented, .illegalArgument] {
            XCTAssertNil(ActuationAX.textsWithoutHit(status), "\(status.rawValue)")
        }
    }
}
