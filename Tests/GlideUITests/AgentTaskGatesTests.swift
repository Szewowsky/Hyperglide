import AppKit
@testable import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The app's executor in a task from an agent: the three gates, what counts as sent, and that nothing goes out without them.
/// No real event, Accessibility call or app launch: input and environment are made up.
@MainActor
final class AgentTaskGatesTests: XCTestCase {
    private let mail = TaskApp(bundleID: "com.apple.mail", name: "Mail")
    private let pid: Int32 = 4242

    private final class Screen: ElementResolving {
        let currentCanvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))
        var elements: [Int: UIElementInfo] = [
            1: UIElementInfo(id: 1, role: "AXButton", label: "Dalej", frame: CGRect(x: 300, y: 240, width: 100, height: 32)),
            2: UIElementInfo(id: 2, role: "AXTextField", label: "Temat", frame: CGRect(x: 300, y: 300, width: 100, height: 32)),
            3: UIElementInfo(id: 3, role: "AXImage", label: "Obraz", frame: CGRect(x: 100, y: 100, width: 64, height: 64)),
            4: UIElementInfo(id: 4, role: "AXMenuItem", label: "Zaznacz", frame: CGRect(x: 100, y: 400, width: 64, height: 20)),
            5: UIElementInfo(id: 5, role: "AXButton", label: "Wyślij", frame: CGRect(x: 500, y: 240, width: 100, height: 32)),
        ]
        var observedPID: pid_t = 4242
        var app = TaskApp(bundleID: "com.apple.mail", name: "Mail")
        /// Instead of the ones that carry the element's number.
        var handles: [Int: AXUIElement] = [:]
        var lastObservation: ScreenObservation? {
            ScreenObservation(appName: app.name, bundleID: app.bundleID, pid: observedPID, windowTitle: "Wiadomość", canvas: currentCanvas,
                              elements: elements.values.sorted { $0.id < $1.id })
        }
        func resolve(elementID: Int) -> ResolvedElement? {
            elements[elementID].map { ResolvedElement(info: $0, axElement: handles[elementID] ?? AXUIElementCreateApplication(pid_t(elementID)), pid: 4242) }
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
        var said: [String] = []
        /// It says yes, though no agent's task may ever get one.
        func executorNeedsConfirmation(_ message: String) async -> Bool { questions.append(message); return true }
        func executorWillPerform(_ action: Action, description: String) {}
        func executorDidFail(_ action: Action, error: String) { failures.append(error) }
        func executorDidSay(_ text: String) { said.append(text) }
    }

    private struct Rig {
        let executor: ActionExecutor
        let screen: Screen
        let overlay: Overlay
        let delegate: Delegate
        let log: Log
        let defaults: InMemoryDefaults
        let settings: AppSettings
    }

    /// What reached the made-up system, and which gate was asked when, in one order.
    private final class Log {
        var lines: [String] = []
        var sent: [String] { lines.filter { !$0.hasPrefix("?") } }
        var asked: [String] { lines.filter { $0.hasPrefix("?") } }
    }

    private func makeRig(gates: Bool = true, input: InputController = InputController(), agent: Bool = true, app: TaskApp? = nil) throws -> Rig {
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: "app.glide.tests.gates-\(UUID())"))
        let language = L10n.currentSelection
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        L10n.setSelection(language)
        settings.confirmEveryChange = false
        let screen = Screen(), overlay = Overlay(), delegate = Delegate(), log = Log()
        let executor = ActionExecutor(resolver: screen, overlay: overlay, settings: settings, input: input, prewarmLauncher: false)
        executor.delegate = delegate
        let field = AXUIElementCreateApplication(2)
        var uptime: TimeInterval = 1_000
        var env = ActuationConsentEnvironment(
            frontmostApp: { (4242, "Mail", "com.apple.mail") }, ownPID: { 1 }, uptime: { uptime },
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
            hitElement: { _ in nil },
            focusedField: { .init(element: field, role: "AXTextField", security: .notSecure, labels: ["Temat"]) },
            keyTarget: { _ in
                LiveKeyCheck.Target(focused: UIElementInfo(id: 0, role: "AXTextField", label: "Temat", frame: .zero, focused: true),
                                    defaultButton: nil, containerText: nil).toldByName
            },
            elementIdentity: { element in // The handles of `Screen` carry the element's number.
                var id: pid_t = 0
                AXUIElementGetPid(element, &id)
                return screen.elements[Int(id)].map { .init(role: $0.role, title: $0.label, description: nil, enabled: true) }
            }, dialogText: { _ in nil }, coverage: { _, _, _ in .clear },
            waitForSettle: { uptime += Double($0.components.seconds) + 0.001 })
        env.describeField = { _ in .init(element: field, role: "AXTextField", security: .notSecure, labels: ["Temat"]) }
        env.currentFrame = { _ in .unavailable }
        env.textState = { _ in nil }
        env.focusElement = { _ in log.lines.append("focus"); return true }
        env.focusRelation = { _, _ in .same }
        env.hits = { _, _ in true }
        env.isInsideWebArea = { _ in nil }
        env.keyFocus = { _ in .init(window: field, element: field, page: nil, isRead: true) }
        env.clipboard = { ActuationClipboard(changeCount: 1) { nil } }
        env.clipboardChangeCount = { 1 }
        env.menuItemPastes = { _ in false }
        env.pressMenuItem = { _ in log.lines.append("press"); return .performed }
        env.windowOwners = { _ in [4242] }
        env.menuOwners = { [] }
        env.bundleID = { $0 == 4242 ? "com.apple.mail" : nil }
        env.isTerminalField = { _ in false }
        env.returnField = { _, _ in nil }
        executor.consentEnvironmentForTesting = env
        var hooks = ActuationInputHooks()
        hooks.mouseLocation = { .zero }
        hooks.moveMouse = { _, _ in log.lines.append("move") }
        hooks.click = { _, _, count, _ in log.lines.append("click \(count)") }
        hooks.drag = { start, _, _, release in
            log.lines.append("down")
            log.lines.append(await release() == start ? "up at the start" : "up at the end")
        }
        hooks.scroll = { _, _, _ in log.lines.append("scroll") }
        hooks.type = { log.lines.append("type \($0)") }
        hooks.press = { log.lines.append("key " + $0.map(\.displayName).joined(separator: " ")) }
        hooks.willPaste = { _ in false }
        hooks.unknownKeys = { _ in [] }
        hooks.openTarget = { target, _ in
            if target == "app.nieznana" { throw AppLauncherError.notFound(target, suggestions: []) }
            log.lines.append("open \(target)")
            return .init(message: "opened \(target)", notFrontmost: nil, pid: 4242)
        }
        hooks.openWebPage = { url, _ in
            log.lines.append("page \(url)")
            return .init(message: "opened", notFrontmost: nil, pid: 4242)
        }
        hooks.openWebPageInCurrentTab = { url, _ in log.lines.append("page \(url)"); return true }
        hooks.frontmostBrowser = { .init(name: "Browser", pid: 4242, bundleURL: nil) }
        executor.inputHooksForTesting = hooks
        if gates {
            executor.taskGates = TaskGates(
                place: { log.lines.append("?place \(Self.name($0.moment))"); return nil },
                command: { log.lines.append("?command \(Self.name($0.moment))"); return nil },
                risk: { log.lines.append("?risk \(Self.name($0.moment))"); return nil })
        }
        XCTAssertTrue(executor.begin(agent ? .fromAgent(app: app ?? mail) : .own))
        return Rig(executor: executor, screen: screen, overlay: overlay, delegate: delegate, log: log, defaults: defaults, settings: settings)
    }

    private static func name(_ moment: TaskGateRequest.Moment) -> String {
        switch moment {
        case .start: return "start"
        case .move: return "move"
        case .click: return "click"
        case .dragStart: return "dragStart"
        case .drop: return "drop"
        case .scroll: return "scroll"
        case .text: return "text"
        case .keys: return "keys"
        case .press: return "press"
        case .focus: return "focus"
        case .open: return "open"
        }
    }

    private func click(_ id: Int, count: Int = 1) -> Action { .click(.element(id), button: .left, count: count, modifiers: []) }
    private func key(_ key: String, _ modifiers: [KeyModifier] = [], times: Int = 1) -> Action {
        .key([KeyCombo(modifiers: modifiers, key: key, repeatCount: times)])
    }

    /// Every command that acts, and what it counts as.
    private var acting: [(action: Action, change: TaskChange)] {
        [(.move(.element(1)), .no), (.scroll(.element(1), dx: 0, dy: 3), .no), (.scroll(nil, dx: 0, dy: 3), .no), (.open("Mail"), .no),
         (click(1), .unknown), (click(1, count: 2), .unknown), (click(4), .unknown), (key("down"), .unknown), (key("a", [.command]), .unknown),
         (.click(.point(CGPoint(x: 5, y: 5)), button: .right, count: 1, modifiers: []), .unknown),
         (.type("tekst"), .yes), (.set(.element(2), "tekst"), .yes), (.set(.element(2), ""), .yes),
         (.drag(from: .element(3), to: .point(CGPoint(x: 700, y: 500))), .yes)]
    }

    private func run(_ rig: Rig, _ actions: Action...) async {
        for action in actions { rig.executor.enqueue(action) }
        await rig.executor.drain()
    }

    // MARK: Closed by default

    func testWithoutGatesEveryCommandIsRefused() async throws {
        for action in acting.map(\.action) + [.open("https://example.com"), .open("Terminal")] {
            let rig = try makeRig(gates: false)
            await run(rig, action)
            XCTAssertEqual(rig.log.lines, [], action.shortDescription)
            XCTAssertEqual(rig.overlay.drawn, 0, action.shortDescription)
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.notConnected.feedback], action.shortDescription)
            XCTAssertEqual(rig.executor.taskChange, .no, action.shortDescription)
            XCTAssertEqual(rig.executor.stepLog.entries.map(\.outcome), [.failed], action.shortDescription)
        }
    }

    func testOneMissingGateKeepsAllClosed() async throws {
        for missing in 0..<3 {
            let rig = try makeRig()
            if missing == 0 { rig.executor.taskGates.place = nil }
            if missing == 1 { rig.executor.taskGates.command = nil }
            if missing == 2 { rig.executor.taskGates.risk = nil }
            await run(rig, click(1))
            XCTAssertEqual(rig.log.lines, [])
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.notConnected.feedback])
        }
    }

    // MARK: The order

    func testTheGatesAreAskedInTheSameOrderBeforeEveryEvent() async throws {
        for action in acting.map(\.action) {
            let rig = try makeRig()
            await run(rig, action)
            XCTAssertEqual(rig.delegate.failures, [], action.shortDescription)
            XCTAssertFalse(rig.log.sent.isEmpty, action.shortDescription)
            XCTAssertEqual(Array(rig.log.lines.prefix(3)), ["?place start", "?command start", "?risk start"], action.shortDescription)
            for (index, line) in rig.log.lines.enumerated() {
                if line.hasPrefix("?command") {
                    let moment = line.dropFirst("?command ".count)
                    // The place comes first, and again last: the other two may take a while.
                    XCTAssertEqual(Array(rig.log.lines[max(index - 1, 0)..<min(index + 3, rig.log.lines.count)]),
                                   ["?place \(moment)", "?command \(moment)", "?risk \(moment)", "?place \(moment)"], action.shortDescription)
                } else if !line.hasPrefix("?") {
                    guard index > 3 else { XCTFail("\(line) before any gate"); continue }
                    XCTAssertTrue(rig.log.lines[index - 1].hasPrefix("?place"), "\(action.shortDescription): \(line) after \(rig.log.lines[index - 1])")
                    XCTAssertNotEqual(rig.log.lines[index - 1], "?place start", "each event has its own check")
                }
            }
        }
    }

    func testAnEarlierGateDecides() async throws {
        var rig = try makeRig()
        rig.executor.taskGates.place = { _ in .outsideApp }
        rig.executor.taskGates.command = { _ in XCTFail("not asked any more"); return nil }
        rig.executor.taskGates.risk = { _ in XCTFail("not asked any more"); return nil }
        await run(rig, click(1), .type("x"))
        XCTAssertEqual(rig.delegate.failures, ["refused: outside the task's app"])
        XCTAssertEqual(rig.log.lines, [])
        XCTAssertTrue(rig.executor.takeFeedback().contains { $0.contains("skipped 1 later command") }, "a failed step like any other")

        // The risk control has a question about both: they are refused, and nobody asks it.
        for action in [key("q", [.command]), click(5)] {
            rig = try makeRig()
            rig.executor.taskGates.command = { _ in .systemShortcut }
            rig.executor.taskGates.risk = { _ in XCTFail("not asked any more"); return nil }
            rig.executor.enqueue(action, askingFirst: "Na pewno?")
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.failures, ["refused: system shortcut"])
            XCTAssertEqual(rig.delegate.questions, [])
            XCTAssertEqual(rig.log.sent, [])
        }
    }

    // MARK: The third gate ends the task

    func testAQuestionNeverGetsAYes() async throws {
        // From the loop, from the live check of the button, from the model and from the gate itself.
        var rig = try makeRig()
        rig.executor.enqueue(click(1), askingFirst: "Na pewno?")
        await rig.executor.drain()
        XCTAssertEqual(rig.delegate.questions, ["Na pewno?"])
        XCTAssertEqual(rig.log.sent, [])

        rig = try makeRig()
        await run(rig, click(5))
        XCTAssertEqual(rig.delegate.questions.count, 1)
        XCTAssertEqual(rig.log.sent, [])

        rig = try makeRig()
        await run(rig, .confirm("Wysłać?"), click(5))
        XCTAssertEqual(rig.delegate.questions, ["Wysłać?"], "it isn't left to the click after it")
        XCTAssertEqual(rig.log.lines, [], "the click isn't even judged")

        rig = try makeRig()
        rig.executor.taskGates.risk = { _ in .confirmation("Usunąć?") }
        await run(rig, key("delete"), click(1))
        XCTAssertEqual(rig.delegate.questions, ["Usunąć?"])
        XCTAssertEqual(rig.log.sent, [])

        rig = try makeRig()
        rig.executor.taskGates.risk = { _ in .password }
        await run(rig, .type("x"), click(1))
        XCTAssertEqual(rig.delegate.failures, [ConsentGuard.stopMessage(for: .password)])
        XCTAssertEqual(rig.log.sent, [])
        XCTAssertEqual(rig.executor.taskChange, .no)
    }

    func testAConfirmWithTheCursorInAPasswordField() async throws {
        let rig = try makeRig()
        rig.executor.consentEnvironmentForTesting?.focusedField = { .init(element: nil, role: "AXTextField", security: .secure) }
        let isThere = await rig.executor.focusIsInPasswordField()
        XCTAssertTrue(isThere)
        await run(rig, .confirm("Zalogować?"))
        XCTAssertEqual(rig.delegate.questions, [])
        XCTAssertEqual(rig.delegate.failures, [ConsentGuard.stopMessage(for: .password)])
    }

    // MARK: What counts as a change

    func testWhatWasSentCounts() async throws {
        for (action, change) in acting {
            let rig = try makeRig()
            await run(rig, action)
            XCTAssertEqual(rig.executor.taskChange, change, action.shortDescription)
        }
        let rig = try makeRig()
        await run(rig, .type("x"), click(1), .scroll(nil, dx: 0, dy: 1))
        XCTAssertEqual(rig.executor.taskChange, .yes, "the strongest wins")
        XCTAssertTrue(rig.executor.begin(.fromAgent(app: mail)))
        XCTAssertEqual(rig.executor.taskChange, .no, "a new task starts afresh")
    }

    func testARefusedCommandDoesNotCount() async throws {
        // Let through at the start, refused right before the event: the app was left in between.
        let moments: [(Action, String)] = [(click(1), "click"), (click(4), "press"), (key("down"), "keys"), (.type("x"), "text"),
                                           (.set(.element(2), "x"), "focus"), (.drag(from: .element(3), to: .element(1)), "dragStart"),
                                           (.scroll(nil, dx: 0, dy: 1), "scroll"), (.move(.element(1)), "move"), (.open("Mail"), "open")]
        for (action, moment) in moments {
            let rig = try makeRig()
            rig.executor.taskGates.place = { Self.name($0.moment) == moment ? .outsideApp : nil }
            await run(rig, action)
            XCTAssertEqual(rig.delegate.failures, ["refused: outside the task's app"], moment)
            XCTAssertEqual(rig.executor.taskChange, .no, moment)
            XCTAssertEqual(rig.log.sent.filter { $0 != "move" }, [], moment)
            XCTAssertEqual(rig.executor.stepLog.entries.map(\.outcome), [.failed], moment)
        }
    }

    func testAnAppThatIsNotThereAndAPressThatDidNothing() async throws {
        var rig = try makeRig()
        XCTAssertTrue(rig.executor.begin(.fromAgent(app: TaskApp(bundleID: "app.nieznana", name: "Nieznana"))))
        await run(rig, .open("Nieznana"))
        XCTAssertEqual(rig.delegate.failures.count, 1)
        XCTAssertEqual(rig.executor.taskChange, .no, "nothing was opened")

        rig = try makeRig()
        rig.executor.consentEnvironmentForTesting?.pressMenuItem = { _ in .unsupported }
        rig.executor.taskGates.place = { Self.name($0.moment) == "click" ? .outsideApp : nil }
        await run(rig, click(4))
        XCTAssertEqual(rig.executor.taskChange, .no, "the app can't press it, and the click instead was refused")
    }

    func testARefusedSecondClickAndARefusedDrop() async throws {
        var rig = try makeRig()
        var clicks = 0
        rig.executor.taskGates.place = { request in
            guard case .click = request.moment else { return nil }
            clicks += 1
            return clicks > 2 ? .outsideApp : nil // asked twice before each click
        }
        await run(rig, click(1, count: 2))
        XCTAssertEqual(clicks, 3)
        XCTAssertEqual(rig.delegate.failures, ["refused: outside the task's app"])
        XCTAssertEqual(rig.executor.taskChange, .unknown, "the first one went out")

        rig = try makeRig()
        rig.executor.taskGates.place = { Self.name($0.moment) == "drop" ? .outsideApp : nil }
        rig.executor.consentEnvironmentForTesting?.hitElement = { _ in nil }
        await run(rig, .drag(from: .element(3), to: .element(1)))
        XCTAssertFalse(rig.log.sent.contains("up at the end"), "nothing is dropped at the target")
        XCTAssertTrue(rig.log.sent.contains("up at the start"))
        XCTAssertEqual(rig.executor.taskChange, .yes)
    }

    /// The app's own typing, with the events caught: what went out before a stop counts, and the rest stays in.
    func testTextStoppedHalfwayCounts() async throws {
        for how in ["the place", "a stop"] {
            let input = InputController()
            var chunks = 0
            let rig = try makeRig(input: input)
            rig.executor.inputHooksForTesting?.type = nil
            rig.executor.inputHooksForTesting?.willPaste = nil
            input.postForTesting = { event in
                guard event.type == .keyDown else { return }
                chunks += 1
                if how == "a stop" { rig.executor.cancelAll(); rig.executor.taskEnded() }
            }
            if how == "the place" { rig.executor.taskGates.place = { _ in chunks > 0 ? .outsideApp : nil } }
            await run(rig, .type(String(repeating: "abcd", count: 20)))
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(chunks, 1, how)
            XCTAssertEqual(rig.executor.taskChange, .yes, how)
        }
    }

    // MARK: Where a drag lets go

    private func hit(_ point: CGPoint, pid: pid_t = 4242, role: String = "AXImage") -> ActuationAX.HitElement {
        .init(element: AXUIElementCreateApplication(pid), pid: pid, info: UIElementInfo(id: 8, role: role, label: "Obraz", frame: .zero))
    }

    /// The end is refused, or a Stop comes while the button is down. Whatever is around, the button comes up at the start, and
    /// unless the start is certainly harmless and the task's own, Escape comes before it.
    func testADragLetsGoOnlyAtItsStart() async throws {
        let middle = CGPoint(x: 132, y: 132), corner = CGPoint(x: 1, y: 1)
        for start in [middle, corner] {
            // Beside the start is where the search used to look; a target there, one far away, and one off the screen's edge.
            for end in [CGPoint(x: start.x, y: start.y + 60), CGPoint(x: start.x + 120, y: start.y), CGPoint(x: 900, y: 700)] {
                for (name, owner, role) in [("its own", 4242, "AXImage"), ("another app's", 5555, "AXImage"),
                                            ("a button", 4242, "AXButton"), ("unreadable", 0, "")] as [(String, pid_t, String)] {
                    for stops in [false, true] {
                        let what = "\(start) → \(end), \(name), \(stops ? "a stop" : "refused")"
                        let rig = try makeRig()
                        rig.executor.consentEnvironmentForTesting?.bundleID = { $0 == 4242 ? "com.apple.mail" : $0 == 5555 ? "app.foreign" : nil }
                        var isDown = false
                        var looked: [CGPoint] = []
                        rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                            guard isDown else { return nil }
                            looked.append(point)
                            return owner == 0 ? nil : self.hit(point, pid: point == start ? owner : 4242, role: point == start ? role : "AXImage")
                        }
                        rig.executor.taskGates.place = { request in
                            if case let .drop(point) = request.moment, point == end { return .outsideApp }
                            return nil
                        }
                        var released: CGPoint?
                        rig.executor.inputHooksForTesting?.drag = { _, _, _, release in
                            isDown = true
                            if stops { rig.executor.cancelAll(); rig.executor.taskEnded() }
                            released = await release()
                            rig.log.lines.append("up")
                        }
                        await run(rig, .drag(from: .point(start), to: .point(end)))
                        for _ in 0..<200 where released == nil { try await Task.sleep(for: .milliseconds(2)) }
                        XCTAssertEqual(released, start, what)
                        XCTAssertEqual(rig.log.sent.filter { $0 != "move" }, name == "its own" ? ["up"] : ["key escape", "up"], what)
                        XCTAssertFalse(looked.contains { $0 != start && $0 != end }, what)
                        XCTAssertEqual(rig.executor.taskChange, .yes, what)
                    }
                }
            }
        }
    }

    /// With the app's own events: a Stop halfway through a drag, over a start that isn't safe.
    func testAStoppedDragSendsEscapeBeforeTheButtonComesUp() async throws {
        let input = InputController()
        let rig = try makeRig(input: input)
        rig.executor.inputHooksForTesting?.drag = nil
        rig.executor.inputHooksForTesting?.press = nil
        var events: [(type: CGEventType, code: Int64, point: CGPoint)] = []
        input.postForTesting = { event in
            events.append((event.type, event.getIntegerValueField(.keyboardEventKeycode), event.location))
            if event.type == .leftMouseDragged, events.filter({ $0.type == .leftMouseDragged }).count == 3 {
                rig.executor.cancelAll()
                rig.executor.taskEnded()
            }
        }
        let start = CGPoint(x: 132, y: 132)
        await run(rig, .drag(from: .point(start), to: .point(CGPoint(x: 900, y: 700))))
        for _ in 0..<500 where events.last?.type != .leftMouseUp { try await Task.sleep(for: .milliseconds(2)) }
        let after = Array(events.drop { $0.type != .keyDown })
        XCTAssertEqual(after.map(\.type), [.keyDown, .keyUp, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(after.prefix(2).map(\.code), [53, 53], "Escape")
        XCTAssertEqual(after.suffix(2).map(\.point), [start, start])
        XCTAssertEqual(events.filter { $0.type == .leftMouseDown }.count, 1)
        XCTAssertEqual(rig.executor.taskChange, .yes)
    }

    // MARK: A press and a focus through Accessibility

    /// Stands in for the Accessibility calls on their background thread, and can hold one of them there.
    private final class App: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        private let gate = DispatchSemaphore(value: 0)
        var calls: [String] { lock.withLock { _calls } }
        func note(_ call: String) { lock.withLock { _calls.append(call) } }
        func open() { gate.signal() }
        func hold() { _ = gate.wait(timeout: .now() + 5) }

        func wait(for call: String) async {
            for _ in 0..<2000 where !calls.contains(call) { try? await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(calls.contains(call), call)
        }
    }

    private func makeRig(app: App, lookup: @escaping @Sendable () -> Bool = { true }, call: @escaping @Sendable () -> Void = {}) throws -> Rig {
        let rig = try makeRig()
        rig.executor.consentEnvironmentForTesting?.pressMenuItem = nil
        rig.executor.consentEnvironmentForTesting?.focusElement = nil
        rig.executor.consentEnvironmentForTesting?.acting = .init(
            supportsPress: { _ in app.note("lookup"); return lookup() },
            press: { _ in app.note("press"); call(); app.note("pressed"); return .performed },
            focus: { _ in app.note("focus"); call(); app.note("focused"); return true })
        return rig
    }

    func testAStopWhileTheAppIsAskedWhatItCanDo() async throws {
        let app = App()
        let rig = try makeRig(app: app, lookup: { app.hold(); return true })
        rig.executor.enqueue(click(4))
        await app.wait(for: "lookup")
        rig.executor.cancelAll()
        XCTAssertEqual(rig.executor.taskChange, .no, "asking changes nothing")
        rig.executor.taskEnded()
        app.open()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(app.calls, ["lookup"])
        XCTAssertEqual(rig.executor.taskChange, .no)
        XCTAssertEqual(rig.executor.stepLog.entries, [])
    }

    func testTheGatesAreAskedAgainAfterTheLookup() async throws {
        let app = App()
        let rig = try makeRig(app: app)
        rig.executor.taskGates.place = { _ in app.calls.contains("lookup") ? .outsideApp : nil }
        await run(rig, click(4))
        XCTAssertEqual(app.calls, ["lookup"])
        XCTAssertEqual(rig.delegate.failures, ["refused: outside the task's app"])
        XCTAssertEqual(rig.executor.taskChange, .no)
        XCTAssertEqual(rig.executor.stepLog.entries.map(\.outcome), [.failed])

        let other = App()
        let unable = try makeRig(app: other, lookup: { false })
        await run(unable, click(4))
        XCTAssertEqual(other.calls, ["lookup"])
        XCTAssertEqual(unable.log.sent, ["move", "click 1"], "an item that can't be pressed is clicked")
        XCTAssertEqual(unable.executor.taskChange, .unknown)
    }

    func testAStopDuringTheCallWaitsForItAndCountsIt() async throws {
        for (action, name, change) in [(click(4), "press", TaskChange.unknown), (.set(.element(2), "x"), "focus", .yes)] {
            let app = App()
            let rig = try makeRig(app: app, call: { usleep(40_000) })
            rig.executor.enqueue(action)
            await app.wait(for: name)
            rig.executor.cancelAll()
            XCTAssertTrue(app.calls.contains(name + "ed"), "the call was over when the stop returned")
            XCTAssertEqual(rig.executor.taskChange, change, name)
            rig.executor.taskEnded()
            let calls = app.calls
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(app.calls, calls)
            XCTAssertEqual(rig.log.sent.filter { $0 != "move" }, [], name)
        }
    }

    /// At any moment: what the stop reports as unchanged stays unsent.
    func testAStopAtAnyMomentAgreesWithWhatWasSent() async throws {
        var sent = 0
        for round in 0..<80 {
            let isPress = round % 2 == 0
            let app = App()
            let rig = try makeRig(app: app, lookup: { usleep(useconds_t.random(in: 0...400)); return true })
            rig.executor.enqueue(isPress ? click(4) : .set(.element(2), "x"))
            try await Task.sleep(for: .microseconds(Int.random(in: 0...1_500)))
            rig.executor.cancelAll()
            let change = rig.executor.taskChange
            rig.executor.taskEnded()
            let calls = app.calls, typed = rig.log.sent.contains { $0 != "move" }
            try await Task.sleep(for: .milliseconds(3))
            XCTAssertEqual(app.calls.filter { $0 != "lookup" }, calls.filter { $0 != "lookup" }, "nothing starts after the stop")
            let wentOut = calls.contains(isPress ? "press" : "focus") || typed
            XCTAssertEqual(change, wentOut ? (isPress ? .unknown : .yes) : .no, "\(round)")
            if wentOut { sent += 1 }
        }
        print("stop at any moment: \(sent) of 80 were sent")
    }

    /// The same calls in the user's own task: a Stop during the question sends nothing there, either.
    func testAStopInTheUsersOwnTask() async throws {
        let app = App()
        let rig = try makeRig(app: app, lookup: { app.hold(); return true })
        XCTAssertTrue(rig.executor.begin(.own))
        rig.executor.enqueue(click(4))
        await app.wait(for: "lookup")
        rig.executor.cancelAll()
        app.open()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(app.calls, ["lookup"])
    }

    // MARK: Keys held down

    /// A Stop at every event of a repeated shortcut: the press under way is finished with all its releases, and no other starts.
    func testAStopInTheMiddleOfARepeatedShortcutLeavesNothingHeld() async throws {
        let modifiers: [(code: Int64, flag: CGEventFlags)] = [(55, .maskCommand), (56, .maskShift), (58, .maskAlternate), (59, .maskControl)]
        for stopAt in 1...8 {
            let input = InputController()
            let rig = try makeRig(input: input)
            rig.executor.inputHooksForTesting?.press = nil
            var events: [(code: Int64, isDown: Bool, flags: CGEventFlags)] = []
            input.postForTesting = { event in
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                // A modifier is down when the event says so in its flags, whatever its type.
                let isDown = modifiers.first { $0.code == code }.map { event.flags.contains($0.flag) } ?? (event.type == .keyDown)
                events.append((code, isDown, event.flags))
                if events.count == stopAt { rig.executor.cancelAll(); rig.executor.taskEnded() }
            }
            await run(rig, .key([KeyCombo(modifiers: [.command, .shift, .option], key: "down", repeatCount: 3)]), click(1))
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(events.map(\.code), [58, 56, 55, 125, 125, 55, 56, 58], "stop at \(stopAt)")
            XCTAssertEqual(events.map(\.isDown), [true, true, true, true, false, false, false, false], "stop at \(stopAt)")
            var held: Set<Int64> = []
            for event in events { if event.isDown { held.insert(event.code) } else { held.remove(event.code) } }
            XCTAssertEqual(held, [], "stop at \(stopAt)")
            for modifier in modifiers { XCTAssertFalse(events.last?.flags.contains(modifier.flag) ?? true, "stop at \(stopAt)") }
            XCTAssertEqual(rig.executor.taskChange, .unknown)
            XCTAssertEqual(rig.log.sent, [], "and the click after it never happens")
        }
    }

    func testEveryRepeatOfAKeyIsChecked() async throws {
        let rig = try makeRig()
        rig.executor.taskGates.place = { _ in rig.log.sent.count == 2 ? .outsideApp : nil }
        await run(rig, key("down", times: 5))
        XCTAssertEqual(rig.log.sent.count, 2)
        XCTAssertEqual(rig.delegate.failures, ["refused: outside the task's app"])
    }

    // MARK: After the end

    func testNothingGoesOutAfterTheEnd() async throws {
        // The end comes while a gate is still looking.
        for moment in ["start", "click"] {
            let rig = try makeRig()
            rig.executor.taskGates.risk = { request in
                if Self.name(request.moment) == moment { rig.executor.taskEnded() }
                return nil
            }
            await run(rig, click(1))
            XCTAssertFalse(rig.log.sent.contains("click 1"), moment)
            XCTAssertEqual(rig.delegate.failures, [], moment)
            XCTAssertEqual(rig.executor.taskChange, .no, moment)
        }
        let rig = try makeRig()
        rig.executor.taskEnded()
        await run(rig, click(1), .say("późno"), .open("Mail"))
        XCTAssertEqual(rig.log.lines, [])
        XCTAssertEqual(rig.delegate.said, [])
    }

    func testAStaleCommandNeverRunsAsTheUsersOwn() async throws {
        let rig = try makeRig()
        rig.executor.taskGates.risk = { request in
            if Self.name(request.moment) == "click" {
                rig.executor.cancelAll()
                rig.executor.taskEnded()
                XCTAssertTrue(rig.executor.begin(.own)) // The user's own task is already there.
            }
            return nil
        }
        await run(rig, click(1))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(rig.log.sent.contains("click 1"))
        rig.log.lines = []
        await run(rig, click(1))
        XCTAssertEqual(rig.log.lines, ["move", "click 1"], "and the user's own click needs no gate")
    }

    // MARK: The user's own tasks

    func testTheUsersOwnTaskHasNoGates() async throws {
        for action in acting.map(\.action) {
            let rig = try makeRig(agent: false)
            rig.executor.taskGates.place = { _ in XCTFail("not for the user's own task"); return .outsideApp }
            await run(rig, action)
            XCTAssertFalse(rig.log.sent.isEmpty, action.shortDescription)
            XCTAssertEqual(rig.delegate.failures, [], action.shortDescription)
        }
        let rig = try makeRig(agent: false)
        await run(rig, .confirm("Wysłać?"), click(5))
        XCTAssertEqual(rig.delegate.questions.count, 1, "one question for both, as always")
        XCTAssertEqual(rig.log.sent, ["move", "click 1"])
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
        /// The bar.
        var shown: [String] = []
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) { shown += [text].compactMap { $0 } }
        func agentSaid(_ text: String) { shown.append(text) }
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { questions += 1; return true }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    private func finish(_ rig: Rig, replies: [String], app: TaskApp? = nil) async -> (status: AgentTaskStatus?, sent: [String], questions: Int) {
        let session = Session(), panel = Panel()
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: panel,
                                    settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
        XCTAssertTrue(agent.startAgentTask("zadanie", app: app ?? mail))
        for (index, reply) in replies.enumerated() {
            let deadline = Date().addingTimeInterval(10)
            while session.sent.count == index, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
            session.reply(reply)
        }
        let deadline = Date().addingTimeInterval(10)
        while agent.phase.isBusy, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        return (agent.agentTask?.status, session.sent, panel.questions)
    }

    func testATaskWithTheAppsExecutor() async throws {
        var rig = try makeRig(gates: false)
        var end = await finish(rig, replies: Array(repeating: "click #1\ndone", count: 3))
        XCTAssertEqual(end.status?.reason, .notCompleted, "every command refused")
        XCTAssertEqual(end.status?.changed, .no)
        XCTAssertEqual(rig.log.lines, [])
        XCTAssertTrue(end.sent.last?.contains("refused: this task can") == true, "the model hears why")

        rig = try makeRig()
        end = await finish(rig, replies: ["type \"tekst\"\ndone"])
        XCTAssertEqual(end.status?.state, .done)
        XCTAssertEqual(end.status?.changed, .yes)

        rig = try makeRig()
        end = await finish(rig, replies: ["click #1\nclick #5\ndone"])
        XCTAssertEqual(end.status?.reason, .confirmation)
        XCTAssertEqual(end.status?.changed, .unknown)
        XCTAssertEqual(end.questions, 0, "nothing waits on the Mac")
        XCTAssertEqual(rig.log.sent, ["move", "click 1"])

        // The question about sending comes after the gates: a refused click is only a failed step.
        rig = try makeRig()
        rig.executor.taskGates.command = { $0.action == .click(.element(5), button: .left, count: 1, modifiers: []) ? .systemShortcut : nil }
        end = await finish(rig, replies: ["click #5\n", "say \"x\"\ndone", "done"])
        XCTAssertEqual(end.status?.state, .done)
        XCTAssertEqual(end.sent.count, 3, "a done after a refused step is asked about once")
    }

    /// With the app's executor and its own log: what was refused, said or drawn is no step, and what was typed is in none.
    func testTheStepsForTheCardWithTheAppsExecutor() async throws {
        let rig = try makeRig(), session = Session()
        rig.executor.taskGates.command = { $0.action == .open("Terminal") ? .systemShortcut : nil }
        rig.screen.elements[6] = UIElementInfo(id: 6, role: "AXRow", label: "TAJNE, dziś", frame: CGRect(x: 100, y: 500, width: 200, height: 30))
        rig.screen.elements[7] = UIElementInfo(id: 7, role: "AXRow", label: "Marta Lis", frame: CGRect(x: 100, y: 540, width: 200, height: 30))
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                    settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
        var ended: AgentTask?
        agent.onAgentTaskEnd = { ended = $0 }
        XCTAssertTrue(agent.startAgentTask("zadanie", app: mail))
        let replies = ["click #1\ntype \"TAJNE\"\nclick #6\nclick #7\nsay \"SŁOWA\"\nopen \"Terminal\"\nclick #1", "key down\nblocked \"KONIEC\""]
        for (index, reply) in replies.enumerated() {
            let deadline = Date().addingTimeInterval(5)
            while session.sent.count == index, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            session.reply(reply)
        }
        let deadline = Date().addingTimeInterval(5)
        while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(ended?.steps.map { $0.text(in: .polish) },
                       ["Klikam „Dalej”", "Wpisuję tekst", "Klikam pozycję listy", "Klikam „Marta Lis”", "Naciskam Down"])
        XCTAssertEqual(ended?.answer, "SŁOWA\nKONIEC")
    }

    /// Two keys of five, and one click of two: the card doesn't tell what was only planned.
    func testAStepRefusedHalfwayWithTheAppsExecutor() async throws {
        for (line, expected) in [("key down*5", "Próbuję nacisnąć klawisze"), ("doubleclick #1", "Próbuję kliknąć")] {
            let rig = try makeRig(), session = Session()
            var clicks = 0
            rig.executor.taskGates.place = { request in
                if case .click = request.moment { clicks += 1 } // Asked twice before each click.
                return clicks > 2 || (line.hasPrefix("key") && rig.log.sent.count == 2) ? .outsideApp : nil
            }
            let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                        settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
            var ended: AgentTask?
            agent.onAgentTaskEnd = { ended = $0 }
            XCTAssertTrue(agent.startAgentTask("zadanie", app: mail))
            for (index, reply) in [line, "blocked \"x\""].enumerated() {
                let deadline = Date().addingTimeInterval(5)
                while session.sent.count == index, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
                session.reply(reply)
            }
            let deadline = Date().addingTimeInterval(5)
            while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertEqual(ended?.status.changed, .unknown, "\(line): some of it went out")
            XCTAssertEqual(ended?.steps.map { $0.text(in: .polish) }, [expected], line)
        }
    }

    func testTheModelsOwnEndsWithTheAppsExecutor() async throws {
        for (line, reason) in [("question \"Która?\"", AgentTaskReason.question), ("blocked \"Nie da się\"", .notCompleted),
                               ("confirm \"Wyślij\"", .confirmation)] {
            var rig = try makeRig()
            var end = await finish(rig, replies: ["type \"tekst\"\n\(line)\nclick #1"])
            XCTAssertEqual(end.status?.reason, reason, line)
            XCTAssertEqual(end.status?.changed, .yes, "what is before it was sent")
            XCTAssertEqual(end.questions, 0)
            XCTAssertFalse(rig.log.sent.contains("click 1"), "and nothing after it: \(rig.log.sent)")

            rig = try makeRig()
            rig.executor.taskGates.place = { _ in .outsideApp }
            end = await finish(rig, replies: ["click #1\n\(line)", "blocked \"Poza aplikacją\""])
            XCTAssertEqual(end.sent.count, 2, "a refused step takes it back")
            XCTAssertEqual(end.status?.reason, .notCompleted)
            XCTAssertEqual(rig.log.sent, [])
        }
    }
}

extension AgentTaskGatesTests {
    func testStoppedDragKeepsNextMoveWaitingForRelease() async throws {
        try await stopDrag(holding: .start)
    }

    func testStuckStartCheckTimesOutWithoutLateEscape() async throws {
        try await stopDrag(holding: .startUntilTimeout)
    }

    func testStopDuringStuckDropCheckStillReleases() async throws {
        try await stopDrag(holding: .dropUntilTimeout)
    }

    private enum Hold { case start, startUntilTimeout, dropUntilTimeout }

    private func stopDrag(holding check: Hold) async throws {
        let input = InputController()
        let rig = try makeRig(input: input)
        rig.executor.inputHooksForTesting?.drag = nil
        rig.executor.inputHooksForTesting?.press = nil
        let start = CGPoint(x: 132, y: 132), end = CGPoint(x: 900, y: 700), next = CGPoint(x: 650, y: 350)
        var waiting: CheckedContinuation<Void, Never>?
        var events: [String] = []
        var stopped = false
        func stop() {
            stopped = true
            rig.executor.cancelAll()
            rig.executor.taskEnded()
        }
        rig.executor.consentEnvironmentForTesting?.hitElement = { p in
            if stopped && p == start && check != .dropUntilTimeout {
                await withCheckedContinuation { waiting = $0 }
            }
            return nil
        }
        rig.executor.taskGates.place = { request in
            if check == .dropUntilTimeout, case .drop(end) = request.moment, !stopped {
                stop()
                await withCheckedContinuation { waiting = $0 }
            }
            return nil
        }
        input.postForTesting = { event in
            if event.type == .leftMouseDragged && !stopped && check != .dropUntilTimeout { stop() }
            if event.type == .leftMouseDragged && event.location == next { events.append("drag") }
            if event.type == .mouseMoved && event.location == next { events.append("move") }
            if event.type == .keyDown { events.append("escape") }
            if event.type == .leftMouseUp {
                XCTAssertEqual(event.location, start)
                XCTAssertFalse(rig.executor.isIdle)
                events.append("up")
            }
        }
        rig.executor.enqueue(.drag(from: .point(start), to: .point(end)))
        for _ in 0..<1000 where waiting == nil { try await Task.sleep(for: .milliseconds(2)) }
        let resume = try XCTUnwrap(waiting)
        rig.executor.cancelAll()
        XCTAssertFalse(rig.executor.isIdle)
        XCTAssertFalse(rig.executor.begin(.fromAgent(app: mail)))
        let session = Session()
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                    settings: { AgentSettings(sparseElementThreshold: 1, instantCommands: false) })
        rig.executor.inputHooksForTesting?.moveMouse = { p, _ in await input.moveMouse(to: p, duration: 0) }
        if check == .start {
            agent.submit("moje", source: .typed)
        } else {
            XCTAssertTrue(rig.executor.begin(.own))
            rig.executor.enqueue(.move(.point(next)))
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(events, [])
        XCTAssertTrue(session.sent.isEmpty)
        if check != .start {
            for _ in 0..<450 where !events.contains("move") { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertEqual(events, ["escape", "up", "move"])
        }
        resume.resume()
        await rig.executor.drain()
        if check == .start {
            for _ in 0..<500 where session.sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertEqual(session.sent.count, 1)
            session.reply("move 650,350\ndone")
            for _ in 0..<500 where agent.phase.isBusy { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertFalse(agent.phase.isBusy)
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(events, ["escape", "up", "move"])
        XCTAssertTrue(rig.executor.isIdle)
    }

    func testCancelledAXTraversalDoesNotEvenSeedRoots() async {
        var state = PerceptionAXAppState(pid: 4242)
        state.menuBar = AXUIElementCreateApplication(state.pid)
        let cancel = PerceptionCancelFlag()
        cancel.cancel()
        let result = await PerceptionAXWorker().traverse(state, display: .zero, screens: [],
                                                        deadline: .max, cancel: cancel)
        XCTAssertFalse(result.truncated, "a queued cancellation must skip the walk, not truncate it after seeding")
    }

    func testStopWaitsForSlowAXCall() async throws {
        for own in [false, true] {
            let app = App()
            let rig = try makeRig(app: app, call: { usleep(450_000) })
            if own { XCTAssertTrue(rig.executor.begin(.own)) }
            rig.executor.enqueue(click(4))
            await app.wait(for: "press")
            let start = ContinuousClock.now
            rig.executor.cancelAll()
            rig.executor.cancelAll()
            print("simulated slow AX, own:", own, "elapsed:", ContinuousClock.now - start)
            XCTAssertEqual(app.calls, ["lookup", "press", "pressed"])
            if !own { XCTAssertEqual(rig.executor.taskChange, .unknown) }
        }
    }

    func testConsentStopPrecedesChannelClosureDuringRelease() async throws {
        for stopDuringRelease in [false, true] {
            let rig = try makeRig()
            let session = Session(), panel = Panel()
            let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: panel,
                                        settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
            var down = false, cleaned = false
            let start = CGPoint(x: 132, y: 132)
            rig.executor.consentEnvironmentForTesting?.hitElement = { p in
                guard down else { return nil }
                if p == start {
                    cleaned = true
                    XCTAssertEqual(agent.agentTask?.status.reason, .confirmation)
                    if stopDuringRelease { agent.endAgentTask(.channelClosed) }
                    return nil
                }
                return .init(element: AXUIElementCreateApplication(4242), pid: 4242,
                             info: UIElementInfo(id: 8, role: "AXButton", label: "Send", frame: .zero))
            }
            rig.executor.inputHooksForTesting?.drag = { _, _, _, release in
                down = true
                let up = await release()
                XCTAssertEqual(up, start)
            }
            XCTAssertTrue(agent.startAgentTask("test", app: mail))
            for _ in 0..<500 where session.sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            session.reply("drag #3 #1\ndone")
            for _ in 0..<500 where agent.phase.isBusy { try await Task.sleep(for: .milliseconds(2)) }
            await rig.executor.drain()
            XCTAssertTrue(cleaned)
            XCTAssertEqual(agent.agentTask?.status.changed, .yes)
            XCTAssertEqual(agent.agentTask?.status.reason, .confirmation, "channel closed during cleanup: \(stopDuringRelease)")
        }
    }
}

extension AgentTaskGatesTests {
    func testOwnDragFromAButtonReleasesBesideItAfterStopOrRefusal() async throws {
        let start = CGPoint(x: 132, y: 132), end = CGPoint(x: 900, y: 700)
        let beside = CGPoint(x: 132, y: 72)
        for stops in [false, true] {
            for hasSafePlace in [true, false] {
                let input = InputController()
                let rig = try makeRig(input: input, agent: false)
                rig.executor.inputHooksForTesting?.drag = nil
                rig.executor.inputHooksForTesting?.press = nil
                var down = false, stopped = false
                var events: [CGEventType] = [], ups: [CGPoint] = []
                rig.executor.consentEnvironmentForTesting?.hitElement = { p in
                    if p == end { return self.hit(p, role: down ? "AXMenuItem" : "AXImage") }
                    return self.hit(p, role: hasSafePlace && p == beside ? "AXImage" : "AXButton")
                }
                input.postForTesting = { event in
                    if event.type == .leftMouseDown { down = true }
                    if event.type == .leftMouseDragged, stops, !stopped {
                        stopped = true
                        rig.executor.cancelAll()
                    }
                    if event.type == .keyDown || event.type == .keyUp {
                        XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), 53)
                        events.append(event.type)
                    }
                    if event.type == .leftMouseUp {
                        ups.append(event.location)
                        events.append(event.type)
                    }
                }
                rig.executor.enqueue(.drag(from: .point(start), to: .point(end)))
                for _ in 0..<1000 where !rig.executor.isIdle { try await Task.sleep(for: .milliseconds(2)) }
                let context = "stop: \(stops), safe place: \(hasSafePlace)"
                XCTAssertTrue(rig.executor.isIdle, context)
                XCTAssertEqual(stopped, stops, context)
                XCTAssertEqual(ups, [hasSafePlace ? beside : start], context)
                XCTAssertEqual(events, hasSafePlace ? [.leftMouseUp] : [.keyDown, .keyUp, .leftMouseUp], context)
            }
        }
    }

    func testStopAfterChoosingTheDropDiscardsTheTarget() async throws {
        let rig = try makeRig()
        let start = CGPoint(x: 132, y: 132), end = CGPoint(x: 900, y: 700)
        var events: [String] = []
        rig.executor.taskGates.risk = { request in
            if case .drop(end) = request.moment {
                // Queue Stop before the continuation that returns the chosen target to the worker.
                Task { @MainActor in
                    events.append("stop")
                    rig.executor.cancelAll()
                }
            }
            return nil
        }
        rig.executor.inputHooksForTesting?.press = { events += $0.map(\.key) }
        rig.executor.inputHooksForTesting?.drag = { _, _, _, release in
            let point = await release()
            XCTAssertEqual(point, start)
            events.append("up")
        }
        rig.executor.enqueue(.drag(from: .point(start), to: .point(end)))
        for _ in 0..<500 where !rig.executor.isIdle { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(events, ["stop", "escape", "up"])
    }
}

// MARK: Place changes during delivery
extension AgentTaskGatesTests {
    func testScrollStopsAtTheFirstCoveredChunk() async throws {
        for target: Target? in [nil, .element(1)] {
            let input = InputController()
            let rig = try makeRig(input: input)
            rig.executor.inputHooksForTesting?.scroll = nil
            var chunks = 0
            input.postForTesting = { if $0.type == .scrollWheel { chunks += 1 } }
            rig.executor.taskGates.place = { _ in chunks > 0 ? .outsideApp : nil }
            await run(rig, .scroll(target, dx: 4, dy: 17))
            XCTAssertEqual(chunks, 1)
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
        }
    }

    func testDragStopsMovingWhenThePathIsCovered() async throws {
        let input = InputController()
        let rig = try makeRig(input: input)
        rig.executor.inputHooksForTesting?.drag = nil
        let start = CGPoint(x: 132, y: 132)
        var moved = 0, releases: [CGPoint] = []
        input.postForTesting = { event in
            if event.type == .leftMouseDragged, event.location != start { moved += 1 }
            if event.type == .leftMouseUp { releases.append(event.location) }
        }
        rig.executor.taskGates.place = { _ in moved > 0 ? .outsideApp : nil }
        await run(rig, .drag(from: .point(start), to: .point(CGPoint(x: 700, y: 400))))
        XCTAssertEqual(moved, 1)
        XCTAssertEqual(releases, [start])
        XCTAssertTrue(rig.log.sent.contains("key escape"))
    }
}

extension AgentTaskGatesTests {
    func testCoverageFeedbackNeverNamesTheCoveringAppOrWindow() async throws {
        for cover in [ActuationAX.Coverage.coveredByApp("FOREIGN"), .coveredByWindow("SECRET")] {
            let rig = try makeRig()
            rig.executor.consentEnvironmentForTesting?.coverage = { _, _, _ in cover }
            await run(rig, click(1))
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
            let feedback = rig.executor.takeFeedback().joined()
            XCTAssertFalse(feedback.contains("FOREIGN") || feedback.contains("SECRET"))
            XCTAssertTrue(rig.log.sent.isEmpty)
        }
    }

    func testCoverAfterDestinationWasChosenStillCancelsDrop() async throws {
        let rig = try makeRig()
        let start = CGPoint(x: 132, y: 132), end = CGPoint(x: 700, y: 300)
        var covered = false
        rig.executor.taskGates.place = { request in
            if case .drop(end) = request.moment { Task { @MainActor in covered = true } }
            return covered ? .outsideApp : nil
        }
        await run(rig, .drag(from: .point(start), to: .point(end)))
        XCTAssertTrue(covered)
        XCTAssertEqual(rig.log.sent.suffix(2), ["key escape", "up at the start"])
        XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
    }

    func testLosingFrontDuringTypingIsARefusalBeforeNextFieldRead() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        var front = pid, returns = 0
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in returns += 1 }, front: { front })
        let place = TaskPlace(app: mail, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        defer { place.close() }
        let input = InputController()
        let rig = try makeRig(input: input)
        rig.executor.taskPlace = place
        rig.executor.inputHooksForTesting?.type = nil
        var downs = 0, ups = 0
        input.postForTesting = {
            if $0.type == .keyDown { downs += 1 }
            if $0.type == .keyUp { ups += 1; front = 5555 }
        }
        let previous = try XCTUnwrap(rig.executor.consentEnvironmentForTesting?.focusedField)
        rig.executor.consentEnvironmentForTesting?.focusedField = {
            XCTAssertEqual(front, self.pid)
            return await previous()
        }
        await run(rig, .type(String(repeating: "t", count: 60)))
        XCTAssertEqual(downs, 1)
        XCTAssertEqual(ups, 1)
        XCTAssertEqual(returns, 1)
        XCTAssertTrue(rig.delegate.failures.first?.hasPrefix(TaskGateRefusal.outsideApp.feedback) == true)
    }
}

extension AgentTaskGatesTests {
    func testCoverOfHarmlessStartBeforeReleaseNeedsEscape() async throws {
        let rig = try makeRig()
        let start = CGPoint(x: 132, y: 132), end = CGPoint(x: 700, y: 300)
        var down = false, checks = 0
        rig.executor.consentEnvironmentForTesting?.hitElement = { p in down ? self.hit(p) : nil }
        rig.executor.inputHooksForTesting?.drag = { _, _, _, release in
            down = true
            let point = await release()
            XCTAssertEqual(point, start)
            rig.log.lines.append("up")
        }
        rig.executor.taskGates.place = { request in
            guard case .drop(let p) = request.moment else { return nil }
            if p == end { return .outsideApp }
            checks += 1
            return checks > 2 ? .outsideApp : nil // The worker has just resumed with the choice of start.
        }
        await run(rig, .drag(from: .point(start), to: .point(end)))
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(rig.log.sent.suffix(2), ["key escape", "up"])
    }
}

extension AgentTaskGatesTests {
    private final class Front {
        var pid: pid_t = 4242
        var returns = 0
    }

    private func withPlace(_ rig: Rig, _ test: (Front, TaskPlace) async throws -> Void) async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let front = Front()
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in front.returns += 1 }, front: { front.pid })
        let place = TaskPlace(app: mail, copy: copy, host: host, remote: mac.remote, end: { _ in XCTFail() })
        rig.executor.taskPlace = place
        defer { place.close() }
        try await test(front, place)
    }

    func testForeignPasswordDoesNotChangeConfirmOrDone() async throws {
        for line in ["confirm \"Send\"", "done"] {
            let rig = try makeRig()
            try await withPlace(rig) { front, _ in
                var reads = 0
                rig.executor.consentEnvironmentForTesting?.focusedField = {
                    reads += 1
                    return .init(element: nil, role: "AXTextField", security: .secure)
                }
                let session = Session()
                let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                            settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
                XCTAssertTrue(agent.startAgentTask("task", app: mail))
                let until = ContinuousClock.now + .seconds(4)
                while session.sent.isEmpty && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
                guard !session.sent.isEmpty else { return XCTFail("no first request") }
                front.pid = 5555
                session.reply(line)
                while agent.phase.isBusy && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(agent.agentTask?.status.state, line == "done" ? .done : .yourTurn)
                XCTAssertEqual(agent.agentTask?.status.reason, line == "done" ? nil : .confirmation)
                XCTAssertEqual(reads, 0)
                XCTAssertEqual(front.returns, 1)
            }
        }
    }

    func testLatePasswordAfterLeavingAndReturningIsDiscarded() async throws {
        for typing in [true, false] {
            let rig = try makeRig()
            try await withPlace(rig) { front, place in
                rig.executor.consentEnvironmentForTesting?.focusedField = {
                    front.pid = 5555
                    XCTAssertFalse(place.inFront)
                    front.pid = 4242
                    return .init(element: nil, role: "AXTextField", security: .secure)
                }
                if typing {
                    await run(rig, .type("x"))
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
                    XCTAssertTrue(rig.log.sent.isEmpty)
                } else {
                    let password = await rig.executor.focusIsInPasswordField()
                    XCTAssertFalse(password)
                }
                XCTAssertEqual(front.returns, 1)
            }
        }
    }

    func testRiskStopAfterCoverNeverDeliversForeignWords() async throws {
        for stop in [TaskGateStop.confirmation("FOREIGN"), .password] {
            let rig = try makeRig()
            var covered = false
            rig.executor.taskGates.place = { _ in covered ? .outsideApp : nil }
            rig.executor.taskGates.risk = { _ in covered = true; return stop }
            await run(rig, click(1))
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
            XCTAssertTrue(rig.delegate.questions.isEmpty)
            XCTAssertTrue(rig.log.sent.isEmpty)
            XCTAssertFalse(rig.executor.takeFeedback().joined().contains("FOREIGN"))
        }
    }

    // MARK: A cover that comes after the gates have looked

    private static let covered = CGPoint(x: 700, y: 300)
    /// Another app's button, which has not taken the front. The service that draws the task's own file panel is 777.
    private static let stranger: pid_t = 5555, panel: pid_t = 777

    /// A drop on "Usuń" would count as one on the Trash, which is never named.
    private func words(_ process: pid_t, under action: Action) -> String {
        var isDrop = false
        if case .drag = action { isDrop = true }
        return (isDrop ? "Wyślij " : "Usuń ") + (process == Self.stranger ? "dokument XYZ" : "szkic")
    }

    private func button(_ label: String, of process: pid_t) -> ActuationAX.HitElement {
        .init(element: AXUIElementCreateApplication(process), pid: process, info: UIElementInfo(id: 9, role: "AXButton", label: label, frame: .zero))
    }

    /// All three gates as the app wires them, on a made-up Mac. The place is asked for real: by the windows of `stack` and by who owns an element.
    private func wire(_ rig: Rig, stack: @escaping () -> [ScreenWindow],
                      controlsAt: @escaping @MainActor (CGPoint, pid_t?) async -> ControlChain? = { _, _ in ControlChain() }) {
        rig.executor.placeProbesForTesting = { gate in
            gate.windows = stack
            gate.screens = { [rig.screen.currentCanvas.displayFrame] }
            gate.read = { _, probe in
                guard case .element(let element) = probe else { return .window }
                let process = ActuationAX.pid(of: element)
                return process == Self.stranger ? nil : process == Self.panel ? .panel(Self.panel) : .window
            }
        }
        rig.executor.commandSystemForTesting = .init(
            menu: { _ in AppMenu(isWhole: true) }, controls: { _, _ in ControlChain() }, controlsAt: controlsAt, shortcuts: { [] },
            keyCode: { KeyCodes.keyCode(for: $0.key).map { ($0, false) } }, menuWindows: { [] })
        rig.executor.consentEnvironmentForTesting?.textsAround = { _ in [] }
    }

    private func window(_ process: pid_t, _ rig: Rig) -> ScreenWindow { .init(pid: process, layer: 0, frame: rig.screen.currentCanvas.displayFrame) }

    /// Everything the executor passes on: the question that becomes the card, the bar and `your_step`, what the model reads next, and the log
    /// a model that takes over gets.
    private func told(_ rig: Rig) -> String {
        (rig.delegate.questions + rig.delegate.failures + rig.executor.takeFeedback() + [rig.executor.stepLog.formattedForSuccessor()]).joined(separator: "\n")
    }

    /// Only one look finds the other app's button, whichever look that is. By the time anybody asks again, the point is the app's own.
    func testAButtonSeenOnceUnderAnotherAppIsNeverNamed() async throws {
        let click = Action.click(.point(Self.covered), button: .left, count: 1, modifiers: [])
        let drag = Action.drag(from: .point(CGPoint(x: 132, y: 132)), to: .point(Self.covered))
        for action in [click, drag] {
            var most = 0
            for look in 1...8 {
                let rig = try makeRig(gates: false), what = "\(action.shortDescription), look \(look)"
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    var looks = 0
                    rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                        guard point == Self.covered else { return self.hit(point) }
                        looks += 1
                        return looks == look ? self.button(self.words(Self.stranger, under: action), of: Self.stranger) : self.hit(point)
                    }
                    await run(rig, action)
                    most = max(most, looks)
                    guard looks >= look else { return }
                    XCTAssertFalse(told(rig).contains("XYZ"), what)
                    XCTAssertEqual(rig.delegate.questions, [], what)
                    XCTAssertEqual(rig.delegate.failures.count, 1, what)
                    if look == 1 { XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], what) }
                    XCTAssertFalse(rig.log.sent.contains { $0 == "click 1" || $0 == "up at the end" }, what)
                }
            }
            XCTAssertGreaterThanOrEqual(most, action == click ? 2 : 6, "every look of the step was tried")
        }
    }

    /// The cover stays. Through the app's loop: nothing of it is on the card, in the bar, in the answer or in the model's next screen, and the
    /// step is a refused one, as with any other cover.
    func testACoverAfterTheGatesReachesNeitherCardNorBarNorAnswer() async throws {
        let drag = Action.drag(from: .point(CGPoint(x: 132, y: 132)), to: .point(Self.covered))
        for (line, words) in [("click 700,300", words(Self.stranger, under: .done)), ("drag 132,132 700,300", words(Self.stranger, under: drag)),
                              ("key return", words(Self.stranger, under: .done))] {
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { _, _ in
                var stack = [window(pid, rig)], targets = 0
                wire(rig, stack: { stack })
                rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                    guard point == Self.covered else { return self.hit(point) }
                    stack = [self.window(Self.stranger, rig), self.window(self.pid, rig)]
                    return self.button(words, of: Self.stranger)
                }
                rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in
                    targets += 1
                    return targets == 1 ? self.keyTarget("AXTextField", "Temat", of: self.pid) : self.keyTarget("AXButton", words, of: Self.stranger)
                }
                let session = Session(), panel = Panel()
                let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: panel,
                                            settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
                var ended: AgentTask?
                agent.onAgentTaskEnd = { ended = $0 }
                XCTAssertTrue(agent.startAgentTask("zadanie", app: mail))
                for (index, reply) in [line, "blocked \"koniec\""].enumerated() {
                    let deadline = Date().addingTimeInterval(5)
                    while session.sent.count == index, ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
                    if ended == nil { session.reply(reply) }
                }
                let deadline = Date().addingTimeInterval(5)
                while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
                guard let ended else { return XCTFail("\(line): no end") }
                XCTAssertEqual(ended.status.reason, .notCompleted, "\(line): the refused step is not the user's")
                XCTAssertNil(ended.yourStep, line)
                let told = [ended.yourStep, ended.answer].compactMap { $0 } + ended.steps.map { $0.text(in: .polish) } + session.sent + panel.shown
                XCTAssertFalse(told.joined(separator: "\n").contains("XYZ"), line)
                XCTAssertTrue(session.sent.last?.contains(TaskGateRefusal.outsideApp.rawValue) == true, "\(line): the model hears the category")
                XCTAssertFalse(rig.log.sent.contains { $0.hasPrefix("click") || $0.hasPrefix("key") || $0 == "up at the end" }, line)
            }
        }
    }

    private func keyTarget(_ role: String, _ label: String, of process: pid_t) -> LiveKeyCheck.Target {
        .init(focused: UIElementInfo(id: 0, role: role, label: label, frame: .zero, focused: true), defaultButton: nil,
              focusedHandle: .init(AXUIElementCreateApplication(process)))
    }

    /// The same for Return and Space, which press what has the keyboard: a panel can take it without its app coming to the front.
    func testAButtonThatTookTheKeyboardOnceIsNeverNamed() async throws {
        for name in ["return", "space"] {
            var most = 0
            for read in 1...6 {
                let rig = try makeRig(gates: false), what = "\(name), read \(read)"
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    var reads = 0
                    rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in
                        reads += 1
                        return reads == read ? self.keyTarget("AXButton", self.words(Self.stranger, under: .done), of: Self.stranger) : self.keyTarget("AXTextField", "Temat", of: self.pid)
                    }
                    await run(rig, key(name))
                    most = max(most, reads)
                    guard reads >= read else { return }
                    XCTAssertFalse(told(rig).contains("XYZ"), what)
                    XCTAssertEqual(rig.delegate.questions, [], what)
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], what)
                    XCTAssertEqual(rig.log.sent, [], what)
                }
            }
            XCTAssertGreaterThan(most, 2, "every read of the step was tried")
        }
    }

    private func chain(_ label: String, of process: pid_t?) -> ControlChain {
        .init(controls: [.init(role: "AXButton", names: [label])], hit: process.map { .init(AXUIElementCreateApplication($0)) })
    }

    /// The gates' own look finds the other app's button, and the place is the app's again when they ask about it once more. A button without
    /// its element may be anybody's.
    func testAButtonSeenOnlyByTheGatesIsNeverNamed() async throws {
        for (read, process) in [(1, Self.stranger), (2, Self.stranger), (1, nil), (2, nil)] { // At the start and right before the click.
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { _, _ in
                var reads = 0
                wire(rig, stack: { [self.window(self.pid, rig)] }, controlsAt: { _, _ in
                    reads += 1
                    return reads == read ? self.chain(self.words(Self.stranger, under: .done), of: process) : ControlChain()
                })
                await run(rig, .click(.point(Self.covered), button: .left, count: 1, modifiers: []))
                guard reads >= read else { return XCTFail("only \(reads) reads") }
                XCTAssertFalse(told(rig).contains("XYZ"), "read \(read)")
                XCTAssertEqual(rig.delegate.questions, [], "read \(read)")
                XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], "read \(read)")
                XCTAssertFalse(rig.log.sent.contains("click 1"), "read \(read)")
            }
        }
    }

    /// What the task's app says itself, or its file panel, is still named, and the user's own tasks ask as they did.
    func testTheAppsOwnButtonIsStillNamed() async throws {
        let click = Action.click(.point(Self.covered), button: .left, count: 1, modifiers: [])
        for action in [click, .drag(from: .point(CGPoint(x: 132, y: 132)), to: .point(Self.covered)), key("return")] {
            for process in [pid, Self.panel] {
                let rig = try makeRig(gates: false), what = "\(action.shortDescription), \(process)", words = words(process, under: action)
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    rig.executor.consentEnvironmentForTesting?.hitElement = { $0 == Self.covered ? self.button(words, of: process) : self.hit($0) }
                    rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in self.keyTarget("AXButton", words, of: process) }
                    await run(rig, action)
                    XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.press(words).words(in: mail)], what)
                    XCTAssertEqual(rig.delegate.failures, [], what)
                    XCTAssertEqual(rig.log.sent, [], what)
                }
            }
        }
        for process in [pid, Self.panel] {
            let rig = try makeRig(gates: false), words = words(process, under: click)
            try await withPlace(rig) { _, _ in
                wire(rig, stack: { [self.window(self.pid, rig)] }, controlsAt: { _, _ in self.chain(words, of: process) })
                await run(rig, click)
                XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.press(words).words(in: mail)], "gate 3, \(process)")
            }
        }
        let rig = try makeRig(agent: false)
        rig.executor.consentEnvironmentForTesting?.hitElement = { $0 == Self.covered ? self.button("Usuń dokument XYZ", of: Self.stranger) : self.hit($0) }
        await run(rig, click)
        XCTAssertEqual(rig.delegate.questions.count, 1)
        XCTAssertEqual(rig.delegate.failures, [])
        XCTAssertEqual(rig.log.sent, ["move", "click 1"])
    }

    /// A Stop while the other app's button is being read: no words, no failure and no event after it.
    func testAStopDuringThatLookLeavesNothing() async throws {
        for action in [Action.click(.point(Self.covered), button: .left, count: 1, modifiers: []),
                       .drag(from: .point(CGPoint(x: 132, y: 132)), to: .point(Self.covered)), key("return")] {
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { _, _ in
                wire(rig, stack: { [self.window(self.pid, rig)] })
                @MainActor func stop() { rig.executor.cancelAll(); rig.executor.taskEnded() }
                rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                    guard point == Self.covered else { return self.hit(point) }
                    stop()
                    return self.button(self.words(Self.stranger, under: action), of: Self.stranger)
                }
                rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in stop(); return self.keyTarget("AXButton", self.words(Self.stranger, under: action), of: Self.stranger) }
                await run(rig, action)
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertFalse(told(rig).contains("XYZ"), action.shortDescription)
                XCTAssertEqual(rig.delegate.questions + rig.delegate.failures, [], action.shortDescription)
                XCTAssertEqual(rig.log.sent, [], action.shortDescription)
            }
        }
    }
}

// MARK: Whose words they are, and whose step

extension AgentTaskGatesTests {
    private static let click = Action.click(.point(covered), button: .left, count: 1, modifiers: [])
    private static let drag = Action.drag(from: .point(CGPoint(x: 132, y: 132)), to: .point(covered))

    /// The app's own icon inside another app's button: the name is the button's.
    func testAnOwnIconInAnotherAppsButtonDoesNotNameIt() async throws {
        for action in [Self.click, Self.drag] {
            for look in [1, 2, 4] where look == 1 || action == Self.drag {
                let rig = try makeRig(gates: false), what = "\(action.shortDescription), look \(look)"
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    var looks = 0
                    rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                        var hit = self.hit(point)
                        guard point == Self.covered else { return hit }
                        looks += 1
                        let button = self.button(self.words(Self.stranger, under: action), of: Self.stranger)
                        if looks == look { hit.controls = [.init(element: button.element, info: button.info)] }
                        return hit
                    }
                    await run(rig, action)
                    XCTAssertFalse(told(rig).contains("XYZ"), what)
                    XCTAssertEqual(rig.delegate.questions, [], what)
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], what)
                    XCTAssertEqual(rig.log.sent, [], what)
                }
            }
        }
    }

    /// A button of the task's file panel is still named, whether the panel's service or the app itself says so, also from the icon in it.
    func testAnIconInTheAppsOwnButtonStillNamesIt() async throws {
        for (icon, around) in [(pid, pid), (Self.panel, Self.panel), (Self.panel, pid)] {
            // Made-up elements of one process are equal, so a click can't tell the icon from the button then.
            for action in icon == around ? [Self.drag] : [Self.click, Self.drag] {
                let rig = try makeRig(gates: false), what = "\(action.shortDescription), \(icon) in \(around)", words = words(around, under: action)
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                        guard point == Self.covered else { return self.hit(point) }
                        var hit = self.hit(point, pid: icon)
                        let button = self.button(words, of: around)
                        hit.controls = [.init(element: button.element, info: button.info)]
                        return hit
                    }
                    await run(rig, action)
                    XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.press(words).words(in: mail)], what)
                    XCTAssertEqual(rig.delegate.failures + rig.log.sent, [], what)
                }
            }
        }
    }

    /// An accessibility tree in which every element belongs to the process it is numbered by.
    private func reader(_ nodes: [pid_t: [String: AnyObject]]) -> ActuationAX.FieldReader {
        func node(_ element: AXUIElement) -> [String: AnyObject]? { ActuationAX.pid(of: element).flatMap { nodes[$0] } }
        return .init(values: { element, names in node(element).map { node in (.success, names.map { node[$0] ?? kCFNull }) } ?? (.cannotComplete, []) },
                     value: { element, name in node(element).map { ($0[name] == nil ? .noValue : .success, $0[name]) } ?? (.cannotComplete, nil) })
    }

    /// Another copy comes to the front only during gate 2, between the two checks of the task's place.
    func testTheGatesReadNoWordsOfAnotherAppAroundOrInAnOwnElement() async throws {
        let ours = AXUIElementCreateApplication(pid), theirs = AXUIElementCreateApplication(Self.stranger)
        let foreign = "Usuń dokument XYZ" as NSString
        let trees: [(String, [pid_t: [String: AnyObject]])] = [
            ("around", [pid: [kAXRoleAttribute: "AXImage" as NSString, kAXParentAttribute: theirs],
                        Self.stranger: [kAXRoleAttribute: "AXButton" as NSString, kAXTitleAttribute: foreign]]),
            ("in it", [pid: [kAXRoleAttribute: "AXButton" as NSString, kAXChildrenAttribute: [theirs] as NSArray],
                       Self.stranger: [kAXRoleAttribute: "AXStaticText" as NSString, kAXValueAttribute: foreign]]),
        ]
        for (name, tree) in trees {
            for action in [Self.click, click(3), key("return"), Action.type("a b")] {
                let rig = try makeRig(gates: false), what = "\(name), \(action.shortDescription)"
                try await withPlace(rig) { front, place in
                    var reads = 0
                    @MainActor func read(_ app: pid_t?) -> ControlChain {
                        reads += 1
                        XCTAssertEqual(front.pid, Self.stranger, what)
                        XCTAssertEqual(app, self.pid, what)
                        var chain = ActuationAX.readControls(from: ours, app: app, using: self.reader(tree), isSpent: { false })
                        chain.hit = .init(ours)
                        return chain
                    }
                    wire(rig, stack: { [self.window(self.pid, rig)] }, controlsAt: { _, app in
                        XCTAssertTrue(action == Self.click || action == .type("a b"), what)
                        return read(app)
                    })
                    if case .type = action { rig.executor.commandSystemForTesting?.menuWindows = { [rig.screen.currentCanvas.displayFrame] } }
                    rig.executor.commandSystemForTesting?.menu = { app in
                        XCTAssertEqual(app, self.pid, what)
                        return AppMenu(isWhole: true)
                    }
                    rig.executor.commandSystemForTesting?.controls = { _, app in read(app) }
                    rig.executor.consentEnvironmentForTesting?.keyTarget = { _ in
                        .init(focused: nil, defaultButton: self.button("", of: self.pid).info, defaultButtonHandle: .init(ours))
                    }
                    rig.executor.consentEnvironmentForTesting?.frontmostApp = { (front.pid, "Mail", "com.apple.mail") }
                    let command = try XCTUnwrap(rig.executor.taskGates.command)
                    rig.executor.taskGates.command = { request in
                        front.pid = Self.stranger
                        defer { front.pid = self.pid }
                        return await command(request)
                    }
                    await run(rig, action)
                    XCTAssertEqual(reads, 1, what)
                    XCTAssertEqual(place.revision, 0, what)
                    XCTAssertFalse(told(rig).contains("XYZ"), what)
                    XCTAssertEqual(rig.delegate.questions, [], what)
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.unreadableItem.feedback], what)
                    XCTAssertEqual(rig.log.sent, [], what)
                }
            }
        }
    }

    /// With no cached chain, gate 3 must still see the task's own label around its confirmed file panel.
    func testTheRiskGateReadsTheTasksOwnLabelAroundItsPanelDuringAFrontChange() async throws {
        let rig = try makeRig(gates: false)
        try await withPlace(rig) { front, place in
            let icon = AXUIElementCreateApplication(Self.panel)
            let tree = reader([
                Self.panel: [kAXRoleAttribute: "AXImage" as NSString, kAXParentAttribute: AXUIElementCreateApplication(pid)],
                pid: [kAXRoleAttribute: "AXButton" as NSString, kAXTitleAttribute: "Usuń szkic" as NSString],
            ])
            rig.executor.consentEnvironmentForTesting?.frontmostApp = { (front.pid, "Mail", "com.apple.mail") }
            rig.executor.taskGates.command = { _ in front.pid = Self.stranger; return nil }
            wire(rig, stack: { [self.window(self.pid, rig)] }, controlsAt: { _, app in
                defer { front.pid = self.pid }
                XCTAssertEqual(front.pid, Self.stranger)
                XCTAssertEqual(app, self.pid)
                var chain = ActuationAX.readControls(from: icon, app: app, using: tree, isSpent: { false })
                chain.hit = .init(icon)
                return chain
            })
            await run(rig, Self.click)
            XCTAssertEqual(place.revision, 0)
            XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.press("Usuń szkic").words(in: mail)])
            XCTAssertEqual(rig.delegate.failures + rig.log.sent, [])
        }
    }

    /// The read of a stopped step comes back when its place is gone and the next step, the user's own, is under way. It leaves nothing there.
    func testAReadThatComesBackAfterAStopLeavesTheNextStepAlone() async throws {
        for (name, action) in [("click", Self.click), ("drag", Self.drag), ("listed button", click(1))] {
            let rig = try makeRig(gates: false)
            rig.screen.elements[1]?.label = "OK"
            try await withPlace(rig) { _, _ in
                wire(rig, stack: { [self.window(self.pid, rig)] })
                var held: CheckedContinuation<Void, Never>?, reads = 0
                @MainActor func hold() async {
                    reads += 1
                    if reads == 1 { await withCheckedContinuation { held = $0 } }
                }
                rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in .none }
                rig.executor.consentEnvironmentForTesting?.dialogText = { _ in await hold(); return "Dokument XYZ zostanie usunięty." }
                rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                    guard point == Self.covered else { return self.hit(point) }
                    await hold()
                    return self.button(self.words(Self.stranger, under: action), of: Self.stranger)
                }
                rig.executor.enqueue(action)
                for _ in 0..<500 where held == nil { try await Task.sleep(for: .milliseconds(2)) }
                guard let old = held else { return XCTFail("\(name): nothing was read") }
                rig.executor.cancelAll()
                rig.executor.taskEnded()
                rig.executor.taskPlace = nil
                XCTAssertTrue(rig.executor.begin(.own))
                rig.executor.enqueue(.wait(milliseconds: 200))
                try await Task.sleep(for: .milliseconds(40))
                old.resume()
                await rig.executor.drain()
                XCTAssertEqual(rig.executor.stepLog.entries, [ActionStepRecord(kind: .wait, targetIsGeneric: true, outcome: .succeeded)], name)
                XCTAssertFalse(told(rig).contains("XYZ"), name)
                XCTAssertEqual(rig.delegate.questions + rig.delegate.failures + rig.log.sent, [], name)
            }
        }
    }

    /// The focus is the app's own, and Return would press another app's default button. Or Space, in the middle of a text.
    func testAnotherAppsDefaultButtonAndASpaceInTextAreRefused() async throws {
        for action in [key("return"), .type("a b")] {
            for read in 1...2 {
                let rig = try makeRig(gates: false), what = "\(action.shortDescription), read \(read)"
                try await withPlace(rig) { _, _ in
                    wire(rig, stack: { [self.window(self.pid, rig)] })
                    var reads = 0
                    let theirs = self.keyTarget("AXButton", "Usuń dokument XYZ", of: Self.stranger)
                    rig.executor.consentEnvironmentForTesting?.keyTarget = { key in
                        XCTAssertEqual(key, action == .type("a b") ? "space" : "return", what)
                        reads += 1
                        var target = self.keyTarget("AXTextField", "Temat", of: self.pid)
                        guard reads >= read else { return target }
                        if key == "space" { return theirs }
                        target.defaultButton = theirs.focused
                        target.defaultButtonHandle = theirs.focusedHandle
                        return target
                    }
                    await run(rig, action)
                    XCTAssertGreaterThanOrEqual(reads, read, what)
                    XCTAssertFalse(told(rig).contains("XYZ"), what)
                    XCTAssertEqual(rig.delegate.questions, [], what)
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback], what)
                    XCTAssertEqual(rig.log.sent, [], what)
                }
            }
        }
    }

    /// Gate 3 looks for the dialog around its own button and finds another app there: nothing of that is read or told.
    func testTheRiskGatesOwnLookTellsNothingOfAnotherApp() async throws {
        let rig = try makeRig(gates: false)
        try await withPlace(rig) { _, _ in
            wire(rig, stack: { [self.window(self.pid, rig)] }, controlsAt: { _, _ in self.chain("OK", of: self.pid) })
            rig.executor.consentEnvironmentForTesting?.hitElement = { _ in self.button("Usuń dokument XYZ", of: Self.stranger) }
            rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in XCTFail("another app's dialog was read"); return .none }
            await run(rig, Self.click)
            XCTAssertFalse(told(rig).contains("XYZ"))
            XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.check("OK").words(in: mail)])
            XCTAssertEqual(rig.log.sent, [])
        }
    }
}

extension AgentTaskGatesTests {
    func testWiredPlaceKeepsDockClickWindowForOneStepOnly() async throws {
        let rig = try makeRig(gates: false)
        try await withPlace(rig) { _, _ in
            let screen = rig.screen.currentCanvas.displayFrame
            let dock = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: screen, number: 10)
            var target = ScreenWindow(pid: pid, layer: 0, frame: screen, number: 11)
            var checks = 0
            useOwnPlaceGate(rig, windows: { [dock, target] }, screens: { [screen] })
            let configure = try XCTUnwrap(rig.executor.placeProbesForTesting)
            rig.executor.placeProbesForTesting = { gate in
                configure(&gate)
                gate.recipient = { _ in target.number }
                gate.verifyOwners = { _, _, _ in checks += 1; return { true } }
            }

            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move", "click 1"])
            XCTAssertEqual(checks, 1)
            XCTAssertTrue(rig.delegate.failures.isEmpty)

            let move = try XCTUnwrap(rig.executor.inputHooksForTesting?.moveMouse)
            rig.executor.inputHooksForTesting?.moveMouse = { point, duration in
                await move(point, duration)
                target.number += 1
            }
            rig.log.lines.removeAll()
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move"])
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])

            _ = rig.executor.takeFeedback() // End the refused batch as the agent loop does.
            rig.executor.inputHooksForTesting?.moveMouse = move
            rig.log.lines.removeAll()
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move", "click 1"])
            XCTAssertEqual(checks, 3)
            XCTAssertEqual(rig.delegate.failures.count, 1)
        }
    }

    /// Real executor wiring, with only the OS probes and the two other gates substituted.
    func testWiredPlaceBindsObservedPIDAndCommandRevision() async throws {
        for scenario in ["same", "copy", "away", "risk", "password"] {
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { front, place in
                let screen = rig.screen.currentCanvas.displayFrame
                var stack = [ScreenWindow(pid: pid, layer: 0, frame: screen)]
                var probes = 0, risks = 0
                rig.executor.placeProbesForTesting = { gate in
                    gate.windows = { stack }
                    gate.screens = { [screen] }
                    gate.read = { _, _ in probes += 1; return .window }
                }
                rig.executor.taskGates.command = { _ in nil }
                rig.executor.taskGates.keysNow = nil
                rig.executor.taskGates.risk = { _ in
                    risks += 1
                    if scenario == "away" {
                        front.pid = 5555
                        XCTAssertFalse(place.inFront)
                        front.pid = 4242
                    }
                    if scenario == "risk" || scenario == "password" {
                        stack.insert(.init(pid: 5555, layer: 0, frame: screen), at: 0)
                        return scenario == "risk" ? .confirmation("FOREIGN") : .password
                    }
                    return nil
                }
                if scenario == "copy" { rig.screen.observedPID = 5555 }
                await run(rig, click(1))
                XCTAssertEqual(rig.delegate.failures, scenario == "same" ? [] : [TaskGateRefusal.outsideApp.feedback], scenario)
                XCTAssertEqual(rig.log.sent, scenario == "same" ? ["move", "click 1"] : [], scenario)
                XCTAssertEqual(risks > 0, scenario != "copy", scenario)
                XCTAssertEqual(probes > 0, scenario != "copy", scenario)
                XCTAssertTrue(rig.delegate.questions.isEmpty, scenario)
                XCTAssertFalse(rig.executor.takeFeedback().joined().contains("FOREIGN"))
            }
        }
    }
}

extension AgentTaskGatesTests {
    func testPasswordAfterFocusTimeoutWinsOverDoneAndConfirm() async throws {
        for line in ["done", "confirm \"Send\""] {
            let rig = try makeRig()
            try await withPlace(rig) { _, _ in
                var limits: [Float] = []
                rig.executor.consentEnvironmentForTesting?.taskFocusedField = { pid, timeout in
                    XCTAssertEqual(pid, self.pid)
                    limits.append(timeout)
                    return try await Task.detached { () throws -> ActuationAX.FocusedField? in
                        let focused = AXUIElementCreateApplication(pid), field = AXUIElementCreateApplication(81)
                        let window = AXUIElementCreateApplication(82)
                        var fieldReads = 0
                        let reader = ActuationAX.FieldReader(values: { _, names in
                            if names.count == 5 {
                                return (.success, ["AXTextField" as NSString, "AXSecureTextField" as NSString, NSNull(), NSNull(), NSNull()])
                            }
                            return (.success, ["AXTextField" as NSString, window, window])
                        }, value: { node, key in
                            guard CFEqual(node, focused) else { return (.failure, nil) }
                            if key == kAXWindowsAttribute { return (.success, [window] as NSArray) }
                            guard key == kAXFocusedUIElementAttribute else { return (.attributeUnsupported, nil) }
                            fieldReads += 1
                            if fieldReads == 1 {
                                Thread.sleep(forTimeInterval: min(0.35, Double(timeout)))
                                if timeout < 0.35 { return (.cannotComplete, nil) }
                            }
                            return (.success, field)
                        })
                        var ax = TaskAX(pid, reader: reader)
                        ax.owner = { _ in pid }
                        defer { XCTAssertEqual(fieldReads, timeout < 0.35 ? 1 : 2) }
                        let element = try ax.fieldForDescription(timeout: timeout) { _, key in
                            if key == kAXFocusedApplicationAttribute { return (.success, focused) }
                            return (.cannotComplete, nil) // The system-wide 0.1 s never suffices for the field.
                        }
                        return element.flatMap { ActuationAX.describe($0, using: reader) }
                    }.value
                }
                let session = Session()
                let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                            settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
                XCTAssertTrue(agent.startAgentTask("task", app: mail))
                let until = ContinuousClock.now + .seconds(4)
                while session.sent.isEmpty && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
                guard !session.sent.isEmpty else { return XCTFail("no first request") }
                session.reply(line)
                while agent.phase.isBusy && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(agent.agentTask?.status.state, .yourTurn)
                XCTAssertEqual(agent.agentTask?.status.reason, .password)
                XCTAssertEqual(limits, [0.3, 1])
            }
        }
    }
}

extension AgentTaskGatesTests {
    func testPasswordRetryRequiresTheSameLivePlace() async throws {
        for scenario in ["owner", "revision", "stop", "typed"] {
            let rig = try makeRig()
            try await withPlace(rig) { front, place in
                var limits: [Float] = []
                rig.executor.consentEnvironmentForTesting?.taskFocusedField = { [weak executor = rig.executor] _, timeout in
                    limits.append(timeout)
                    switch scenario {
                    case "owner": return nil
                    case "revision":
                        front.pid = 5555
                        XCTAssertFalse(place.inFront)
                        front.pid = 4242
                    case "stop": executor?.cancelAll()
                    default: break
                    }
                    throw TaskAX.FocusTimeout()
                }
                if scenario == "typed" {
                    await run(rig, .type("test"))
                    XCTAssertEqual(rig.delegate.failures, [TaskGateRefusal.outsideApp.feedback])
                    XCTAssertTrue(rig.log.sent.isEmpty)
                } else {
                    let password = await rig.executor.focusIsInPasswordField()
                    XCTAssertFalse(password)
                }
                XCTAssertEqual(limits, scenario == "typed" ? [0.1] : [0.3], scenario)
            }
        }
    }

    func testStopIsAcceptedWhilePasswordRetryIsWaiting() async throws {
        let rig = try makeRig()
        try await withPlace(rig) { _, _ in
            let session = Session()
            let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                        settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
            let until = ContinuousClock.now + .seconds(4)
            var waiting = false, release = false, returned = false
            defer { release = true }
            rig.executor.consentEnvironmentForTesting?.taskFocusedField = { _, timeout in
                if timeout == 0.3 { throw TaskAX.FocusTimeout() }
                waiting = true
                while !release && ContinuousClock.now < until { await Task.yield() }
                returned = true
                return .init(element: nil, role: "AXTextField", security: .secure)
            }
            XCTAssertTrue(agent.startAgentTask("task", app: mail))
            while session.sent.isEmpty && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
            guard !session.sent.isEmpty else { return XCTFail("no first request") }
            session.reply("confirm \"Send\"")
            while !waiting && ContinuousClock.now < until { await Task.yield() }
            guard waiting else { return XCTFail("no retry") }
            agent.endAgentTask(.stopped)
            XCTAssertFalse(returned)
            XCTAssertEqual(agent.agentTask?.status.reason, .stopped)
            release = true
            while !returned && ContinuousClock.now < until { await Task.yield() }
            XCTAssertTrue(returned)
            XCTAssertEqual(agent.agentTask?.status.reason, .stopped)
        }
    }
}

extension AgentTaskGatesTests {
    /// All three production gates run. Only their reads and system events are substituted.
    func testThreeGatesRecheckPlaceAfterRiskAndKeepTheVerifiedFocus() async throws {
        for scenario in ["safe", "clipboard", "uncertain", "covered", "stop", "password", "editable", "shortcut"] {
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { _, _ in
                let screen = rig.screen.currentCanvas.displayFrame
                var stack = [ScreenWindow(pid: pid, layer: 0, frame: screen)]
                var edited = false, shortcuts: Set<KeyStroke> = []
                let deletion = try XCTUnwrap(KeyCodes.keyCode(for: "delete"))
                rig.executor.placeProbesForTesting = { gate in
                    gate.windows = { stack }
                    gate.screens = { [screen] }
                    gate.read = { _, _ in
                        if edited, scenario == "shortcut" { shortcuts.insert(KeyStroke(code: deletion, modifiers: [])) }
                        return .window
                    }
                }
                rig.executor.commandSystemForTesting = .init(
                    menu: { _ in AppMenu(isWhole: true) }, controls: { _, _ in ControlChain() },
                    controlsAt: { _, _ in ControlChain() }, shortcuts: { shortcuts },
                    keyCode: { KeyCodes.keyCode(for: $0.key).map { ($0, false) } }, menuWindows: { [] })
                var dialogs = 0, fields = 0
                rig.executor.consentEnvironmentForTesting?.dialogAround = { [weak executor = rig.executor] _ in
                    dialogs += 1
                    if scenario == "covered" { stack.insert(.init(pid: 5555, layer: 0, frame: screen), at: 0) }
                    if scenario == "stop" { executor?.cancelAll(); executor?.taskEnded() }
                    return scenario == "safe" ? .none : .unreadable
                }
                rig.executor.consentEnvironmentForTesting?.isEditableText = { _ in edited = true; return true }
                rig.executor.consentEnvironmentForTesting?.focusedField = {
                    XCTFail("unscoped focus")
                    return .init(element: nil, role: nil, security: .unknown)
                }
                rig.executor.consentEnvironmentForTesting?.taskFocusedField = { process, _ in
                    XCTAssertEqual(process, self.pid)
                    fields += 1
                    return .init(element: AXUIElementCreateApplication(2), role: "AXTextField",
                                 security: scenario == "password" ? .secure : .notSecure)
                }
                let deleting = ["password", "editable", "shortcut"].contains(scenario)
                rig.screen.elements[1]?.label = scenario == "clipboard" ? "Paste" : "OK"
                await run(rig, deleting ? key("delete") : click(1))
                XCTAssertEqual(fields > 0, deleting, scenario)
                XCTAssertEqual(dialogs > 0, !deleting && scenario != "clipboard", scenario)
                XCTAssertEqual(rig.delegate.questions.count, scenario == "uncertain" ? 1 : 0, scenario)
                let failure: String? = switch scenario {
                case "covered": TaskGateRefusal.outsideApp.feedback
                case "shortcut": TaskGateRefusal.systemShortcut.feedback
                case "clipboard": TaskGateRefusal.clipboard.feedback
                case "password": ConsentGuard.stopMessage(for: .password)
                default: nil
                }
                XCTAssertEqual(rig.delegate.failures, [failure].compactMap { $0 }, scenario)
                if scenario == "safe" { XCTAssertEqual(rig.log.sent, ["move", "click 1"]) }
                else if scenario == "editable" { XCTAssertEqual(rig.log.sent.count, 1) }
                else { XCTAssertTrue(rig.log.sent.isEmpty, scenario) }
            }
        }
    }
}

extension AgentTaskGatesTests {
    /// The app's own first gate on a made-up screen. The other two let everything through.
    private func useOwnPlaceGate(_ rig: Rig, windows: @escaping () -> [ScreenWindow], screens: @escaping () -> [CGRect], surface: TaskSurface? = .window) {
        rig.executor.placeProbesForTesting = { gate in
            gate.windows = windows
            gate.screens = screens
            gate.read = { _, _ in surface }
        }
        rig.executor.taskGates.command = { _ in nil }
        rig.executor.taskGates.risk = { _ in nil }
        rig.executor.taskGates.keysNow = nil
    }

    /// The whole way from the command to the event, with a window as large as the screen.
    func testThePointerNeverGoesToACornerTheDockOrTheMenuBar() async throws {
        let full = CGRect(x: 0, y: 0, width: 1280, height: 800), middle = CGPoint(x: 640, y: 400), top = CGPoint(x: 640, y: 10)
        let own = ScreenWindow(pid: pid, layer: 0, frame: full)
        let dock = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: full)
        let bar = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.mainMenuWindow)), frame: CGRect(x: 0, y: 0, width: 1280, height: 24))
        func play(_ action: Action, _ windows: [ScreenWindow], _ surface: TaskSurface? = .window, screens: @escaping () -> [CGRect]) async throws -> [String] {
            let rig = try makeRig(gates: false)
            try await withPlace(rig) { _, _ in
                useOwnPlaceGate(rig, windows: { windows }, screens: screens, surface: surface)
                await run(rig, action)
            }
            XCTAssertEqual(rig.delegate.failures, rig.log.sent.isEmpty ? [TaskGateRefusal.outsideApp.feedback] : [], action.shortDescription)
            return rig.log.sent
        }
        func press(_ point: CGPoint) -> Action { .click(.point(point), button: .right, count: 1, modifiers: []) }
        for corner in [CGPoint(x: 0, y: 0), CGPoint(x: 1279, y: 0), CGPoint(x: 0, y: 799), CGPoint(x: 1279, y: 799)] {
            for action in [.move(.point(corner)), press(corner), .drag(from: .element(3), to: .point(corner))] as [Action] {
                let sent = try await play(action, [own]) { [full] }
                XCTAssertEqual(sent, [], "\(action.shortDescription) \(corner)")
            }
        }
        let scrolled = try await play(.scroll(nil, dx: 0, dy: 3), [own]) { [full] }
        XCTAssertEqual(scrolled, [], "the pointer already stands in a corner")
        for (windows, surface, point) in [([dock, own], .window, middle), ([bar, own], nil, top)] as [([ScreenWindow], TaskSurface?, CGPoint)] {
            for action in [.move(.point(point)), press(point)] as [Action] {
                let sent = try await play(action, windows, surface) { [full] }
                XCTAssertEqual(sent, [], action.shortDescription)
            }
        }
        // The same points are refused for what is there, not for what they are.
        for (windows, surface, point) in [([own], .window, middle), ([bar, own], .menuBar, top)] as [([ScreenWindow], TaskSurface?, CGPoint)] {
            let sent = try await play(.move(.point(point)), windows, surface) { [full] }
            XCTAssertEqual(sent, ["move"])
        }
        // The screens change after the first look, and the point is now in a corner.
        var looks = 0
        let late = try await play(.move(.point(middle)), [own]) {
            looks += 1
            return [looks == 1 ? full : CGRect(x: 0, y: 0, width: 642, height: 402)]
        }
        XCTAssertEqual(late, [])
        XCTAssertGreaterThan(looks, 1)
    }

    /// The first time the app comes back and the model looks again. The second time is the end, between two pieces of a text.
    func testLeavingTheFrontAgainWhileTypingEndsTheTask() async throws {
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let input = InputController(), rig = try makeRig(gates: false, input: input), session = Session(), front = Front(), pid = pid
        let agent = AgentController(session: session, perception: Eyes(rig.screen), executor: rig.executor, ui: Panel(),
                                    settings: { AgentSettings(settleDelayMs: 0, sparseElementThreshold: 1) })
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in front.returns += 1; front.pid = pid }, front: { front.pid })
        let place = TaskPlace(app: mail, copy: copy, host: host, remote: mac.remote, end: { [weak agent] in agent?.endAgentTask($0) })
        defer { place.close() }
        rig.executor.taskPlace = place
        agent.agentTaskView = { [weak place] in await place?.ready() }
        let screen = rig.screen.currentCanvas.displayFrame
        useOwnPlaceGate(rig, windows: { [ScreenWindow(pid: pid, layer: 0, frame: screen)] }, screens: { [screen] })
        rig.executor.inputHooksForTesting?.type = nil
        var pieces = 0
        input.postForTesting = { event in
            guard event.type == .keyUp else { return }
            pieces += 1
            front.pid = 5555
        }
        func until(_ what: String, _ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(5)
            while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(2)) }
            guard condition() else { XCTFail(what); throw CancellationError() }
        }
        XCTAssertTrue(agent.startAgentTask("zadanie", app: mail))
        try await until("the first message") { session.sent.count == 1 }
        let line = "type \"\(String(repeating: "t", count: 60))\"\n"
        session.reply(line)
        try await until("a new look") { session.sent.count == 2 }
        XCTAssertEqual([pieces, front.returns], [1, 1])
        XCTAssertEqual(agent.agentTask?.status.state, .running)
        session.reply(line)
        try await until("the end") { !agent.phase.isBusy }
        XCTAssertEqual(agent.agentTask?.status.reason, .appLeft)
        XCTAssertEqual(agent.agentTask?.status.changed, .yes)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual([pieces, front.returns, session.sent.count], [2, 1, 2])
    }

    func testAButtonThatIsOffNeverMakesTheTaskDone() async throws {
        func play(_ replies: [String]) async throws -> (status: AgentTaskStatus?, sent: [String]) {
            let rig = try makeRig()
            rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in .init(role: "AXButton", title: "Dalej", description: nil, enabled: false) }
            let end = await finish(rig, replies: replies)
            XCTAssertFalse(rig.log.sent.contains { $0.hasPrefix("click") || $0 == "press" }, "\(rig.log.sent)")
            XCTAssertEqual(end.status?.changed, .no)
            let heard = try XCTUnwrap(end.sent.dropFirst().first, "the model never heard why")
            XCTAssertTrue(heard.contains("is disabled"), heard)
            return (end.status, end.sent)
        }
        let stubborn = try await play(Array(repeating: "click #1\ndone", count: 3))
        XCTAssertEqual(stubborn.status?.reason, .notCompleted, "a done after the refused click counts for nothing")
        let asked = try await play(["click #1\n", "done", "blocked \"Przycisk jest wyłączony.\""])
        XCTAssertEqual(asked.sent.count, 3)
        XCTAssertTrue(asked.sent.last?.contains("Did the task succeed?") == true, asked.sent.last ?? "-")
        XCTAssertEqual(asked.status?.reason, .notCompleted)
    }
}

// MARK: - AC of the Calculator

extension AgentTaskGatesTests {
    /// The Calculator of macOS 27.0.1 as it was measured on 29.12.2026 (ticket 19, 3D): AC is an AXButton without a title, with the identifier
    /// AllClear and the description "Wymaż wszystko", in AXGroup/AXGroup/AXSplitGroup/AXGroup/AXWindow. Its hint is empty, and two of the
    /// groups have a subrole that opens no layer. Nothing covers it here.
    private final class Calculator {
        var app = TaskApp(bundleID: "com.apple.calculator", name: "Kalkulator", otherNames: ["Calculator"])
        var bundle: URL? = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        var button: [String: AnyObject] = [
            kAXRoleAttribute: "AXButton" as NSString, "AXIdentifier": "AllClear" as NSString, kAXDescriptionAttribute: "Wymaż wszystko" as NSString,
            kAXHelpAttribute: "" as NSString, kAXParentAttribute: AXUIElementCreateApplication(101),
        ]
        var around: [pid_t: [String: AnyObject]] = [
            101: [kAXRoleAttribute: "AXGroup" as NSString, kAXParentAttribute: AXUIElementCreateApplication(102)],
            102: [kAXRoleAttribute: "AXGroup" as NSString, kAXSubroleAttribute: "AXUnknown" as NSString, kAXParentAttribute: AXUIElementCreateApplication(103)],
            103: [kAXRoleAttribute: "AXSplitGroup" as NSString, kAXParentAttribute: AXUIElementCreateApplication(104)],
            104: [kAXRoleAttribute: "AXGroup" as NSString, kAXSubroleAttribute: "AXUnknown" as NSString, kAXParentAttribute: AXUIElementCreateApplication(105)],
            105: [kAXRoleAttribute: "AXWindow" as NSString, kAXSubroleAttribute: "AXStandardWindow" as NSString, kAXTitleAttribute: "Kalkulator" as NSString,
                  kAXMainAttribute: kCFBooleanTrue, kAXModalAttribute: kCFBooleanFalse, kAXChildrenAttribute: [AXUIElementCreateApplication(104)] as NSArray],
        ]
        var dialog = ActuationAX.DialogReading.none
        var menus: [CGRect] = []
        /// What the point says instead of the button itself.
        var hit: ControlChain??
        let element = AXUIElementCreateApplication(4242)

        var label: String { button[kAXDescriptionAttribute] as? String ?? "" }

        /// The same made-up tree for every gate. The handle of the button stands for the app as well.
        var reader: ActuationAX.FieldReader {
            let nodes = around.merging([4242: button]) { $1 }
            func node(_ element: AXUIElement) -> [String: AnyObject]? { ActuationAX.pid(of: element).flatMap { nodes[$0] } }
            return ActuationAX.FieldReader(
                values: { element, names in node(element).map { node in (.success, names.map { node[$0] ?? kCFNull }) } ?? (.cannotComplete, []) },
                value: { element, name in node(element).map { ($0[name] == nil ? .noValue : .success, $0[name]) } ?? (.cannotComplete, nil) },
                process: { _ in 4242 })
        }

        func chain(from start: AXUIElement? = nil) -> ControlChain {
            ActuationAX.readControls(from: start ?? element, app: 4242, using: reader, isSpent: { false })
        }
    }

    /// Everything the app has: the place, the three gates and the executor's own control. Only what the Mac would say is made up.
    private func withCalculator(_ calculator: Calculator = Calculator(), agent: Bool = true, _ test: (Rig) async throws -> Void) async throws {
        let rig = try makeRig(gates: false, agent: agent, app: calculator.app)
        let mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { mac.close() }
        mac.turnOn()
        let copy = InstalledApps.Copy(process: pid, bundle: calculator.bundle)
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in XCTFail("the front was never lost") }, front: { self.pid })
        let place = TaskPlace(app: calculator.app, copy: copy, host: host, remote: mac.remote, end: { XCTFail("\($0)") })
        defer { place.close() }
        if agent { rig.executor.taskPlace = place }
        rig.screen.app = calculator.app
        rig.screen.handles[1] = calculator.element
        rig.screen.elements = [1: UIElementInfo(id: 1, role: calculator.button[kAXRoleAttribute] as? String ?? "", label: calculator.label,
                                                frame: CGRect(x: 620, y: 478, width: 48, height: 48))]
        let window = ScreenWindow(pid: pid, layer: 0, frame: rig.screen.currentCanvas.displayFrame, number: 11)
        wire(rig, stack: { [window] }, controlsAt: { point, _ in
            if calculator.menus.contains(where: { $0.contains(point) }) {
                return ControlChain(controls: [.init(role: "AXMenuItem", names: ["Podstawowy"]), .init(role: "AXMenu")], hit: .init(calculator.element))
            }
            if let hit = calculator.hit { return hit }
            var chain = calculator.chain()
            chain.hit = .init(calculator.element)
            return chain
        })
        let probes = try XCTUnwrap(rig.executor.placeProbesForTesting)
        rig.executor.placeProbesForTesting = { gate in
            probes(&gate)
            gate.recipient = { _ in window.number }
        }
        rig.executor.commandSystemForTesting?.controls = { _, _ in calculator.chain() }
        rig.executor.commandSystemForTesting?.menuWindows = { calculator.menus }
        func env(_ change: (inout ActuationConsentEnvironment) -> Void) { change(&rig.executor.consentEnvironmentForTesting!) }
        env {
            $0.frontmostApp = { (4242, calculator.app.name, calculator.app.bundleID) }
            $0.bundleID = { $0 == 4242 ? calculator.app.bundleID : nil }
            $0.elementIdentity = { _ in .init(role: calculator.button[kAXRoleAttribute] as? String, title: nil, description: calculator.label, enabled: true) }
            $0.dialogAround = { _ in calculator.dialog }
            $0.hitElement = { _ in
                .init(element: calculator.element, pid: 4242, info: UIElementInfo(id: 0, role: calculator.button[kAXRoleAttribute] as? String ?? "",
                                                                               label: calculator.label, frame: .zero))
            }
            $0.clipboard = { XCTFail("the clipboard was read"); return ActuationClipboard(changeCount: 1) { nil } }
        }
        try await test(rig)
    }

    /// AC clears the sum on the display and nothing else. The label begins like a deletion, so each of the three looks at the risk has to know
    /// this one button: gate 3, the question the loop sends along, and the executor's own control before the click.
    func testTheCalculatorsAllClearIsClickedPastEveryLookAtTheRisk() async throws {
        for way in ["gate 3", "the executor's own control", "the loop's question", "everything, from the model's line"] {
            let calculator = Calculator()
            try await withCalculator(calculator) { rig in
                if way.hasPrefix("the") { rig.executor.taskGates.risk = { _ in nil } }
                switch way {
                case "the loop's question":
                    rig.executor.enqueue(click(1), askingFirst: AgentTaskStep.press("Wymaż wszystko").words(in: calculator.app))
                    await rig.executor.drain()
                case "everything, from the model's line":
                    let end = await finish(rig, replies: ["click #1\nblocked \"Koniec\""], app: calculator.app)
                    XCTAssertEqual(end.status?.reason, .notCompleted, "\(way): the model's own end, not the risk control's")
                    XCTAssertEqual(end.status?.changed, .unknown, way)
                default:
                    await run(rig, click(1))
                }
                XCTAssertEqual(rig.delegate.questions, [], way)
                XCTAssertEqual(rig.delegate.failures, [], way)
                XCTAssertEqual(rig.log.sent, ["move", "click 1"], way)
            }
        }
    }

    /// Everything that makes the button uncertain, one thing at a time. The rest stays as in the test above, which clicks.
    private static let doubts: [(name: String, change: (Calculator) -> Void)] = {
        func set(_ key: String, _ value: String?, in node: pid_t? = nil) -> (Calculator) -> Void {
            { if let node { $0.around[node]?[key] = value as NSString? } else { $0.button[key] = value as NSString? } }
        }
        return [
            ("no identifier", set("AXIdentifier", nil)), ("the identifier of C", set("AXIdentifier", "Clear")),
            ("the identifier in other letters", set("AXIdentifier", "allclear")), ("the identifier of the history", set("AXIdentifier", "ClearHistory")),
            ("the history", set(kAXDescriptionAttribute, "Wymaż historię")), ("all of the history", set(kAXDescriptionAttribute, "Wymaż wszystko z historii")),
            ("another deletion", set(kAXDescriptionAttribute, "Usuń wszystko")), ("almost the label", set(kAXDescriptionAttribute, "Wymaż wszystko…")),
            ("sending", set(kAXDescriptionAttribute, "Wyślij")), ("a title that sends", set(kAXTitleAttribute, "Wyślij")),
            ("a title that deletes", set(kAXTitleAttribute, "Usuń")), ("the label in two languages", set(kAXTitleAttribute, "Clear All")),
            ("a hint about the history", set(kAXHelpAttribute, "Czyści także historię")), ("a hint that deletes", set(kAXHelpAttribute, "Usuń notatkę")),
            ("a link", set(kAXRoleAttribute, "AXLink")), ("a button with a menu", set(kAXRoleAttribute, "AXMenuButton")),
            ("in a toolbar", set(kAXRoleAttribute, "AXToolbar", in: 104)), ("in a popover", set(kAXRoleAttribute, "AXPopover", in: 102)),
            ("in a sheet", set(kAXRoleAttribute, "AXSheet", in: 104)), ("in another button", set(kAXRoleAttribute, "AXButton", in: 101)),
            ("in a page's dialog", set(kAXSubroleAttribute, "AXApplicationDialog", in: 101)), ("in the history", set(kAXTitleAttribute, "Historia", in: 103)),
            ("in a page", set(kAXRoleAttribute, "AXWebArea", in: 105)), ("in no window", { $0.around[104]?[kAXParentAttribute] = nil }),
            ("in a dialog window", set(kAXSubroleAttribute, "AXDialog", in: 105)), ("in a panel", set(kAXSubroleAttribute, "AXFloatingWindow", in: 105)),
            ("in a window of an unknown kind", set(kAXSubroleAttribute, nil, in: 105)),
            ("in another window than the main one", { $0.around[105]?[kAXMainAttribute] = kCFBooleanFalse }),
            ("in a window that doesn't say if it is the main one", { $0.around[105]?[kAXMainAttribute] = nil }),
            ("in a modal window", { $0.around[105]?[kAXModalAttribute] = kCFBooleanTrue }),
            ("no modal flag", { $0.around[105]?[kAXModalAttribute] = nil }),
            ("a number instead of the modal flag", { $0.around[105]?[kAXModalAttribute] = NSNumber(value: 0) }),
            ("no window children attribute", { $0.around[105]?[kAXChildrenAttribute] = nil }),
            ("no window children", { $0.around[105]?[kAXChildrenAttribute] = [] as NSArray }),
            ("window children unavailable", {
                var error = AXError.attributeUnsupported
                $0.around[105]?[kAXChildrenAttribute] = AXValueCreate(.axError, &error)
            }),
            ("incomplete window children", { $0.around[105]?[kAXChildrenAttribute] = [AXUIElementCreateApplication(104), kCFNull!] as NSArray }),
            ("under a sheet", {
                $0.around[106] = [kAXRoleAttribute: "AXSheet" as NSString]
                $0.around[105]?[kAXChildrenAttribute] = [AXUIElementCreateApplication(104), AXUIElementCreateApplication(106)] as NSArray
            }),
            ("beside something unread", {
                $0.around[105]?[kAXChildrenAttribute] = [AXUIElementCreateApplication(104), AXUIElementCreateApplication(107)] as NSArray
            }),
            ("a dialog around it", { $0.dialog = .found(texts: ["Wymazać?"], isModal: true) }), ("an unreadable dialog", { $0.dialog = .unreadable }),
            ("an open menu", { $0.menus = [CGRect(x: 100, y: 100, width: 80, height: 60)] }),
            ("nothing at the point", { $0.hit = .some(nil) }), ("something unread at the point", { $0.hit = ControlChain(end: .unread) }),
            ("another button at the point", {
                var chain = $0.chain()
                chain.controls[0].action = "Clear"
                chain.hit = .init($0.element)
                $0.hit = chain
            }),
            ("another element at the point", {
                var chain = $0.chain()
                chain.hit = .init(AXUIElementCreateApplication(4243))
                $0.hit = chain
            }),
            ("a point that doesn't say whose it is", { $0.hit = $0.chain() }),
        ]
    }()

    private static let elsewhere: [(name: String, change: (Calculator) -> Void)] = [
        ("a copy in Applications", { $0.bundle = URL(fileURLWithPath: "/Applications/Calculator.app") }),
        ("a copy of the user's", { $0.bundle = URL(fileURLWithPath: "/Users/x/System/Applications/Calculator.app") }),
        ("another app of the system", { $0.bundle = URL(fileURLWithPath: "/System/Applications/Notes.app") }),
        ("a copy from nowhere", { $0.bundle = nil }),
        ("another identifier", { $0.app = TaskApp(bundleID: "com.example.calculator", name: "Kalkulator", otherNames: ["Calculator"]) }),
        ("another app", { $0.app = TaskApp(bundleID: "com.apple.Notes", name: "Notatki") }),
    ]

    /// The step is the user's, or refused, as before. In each of the three places: gate 3, the loop's question, the control before the click.
    func testAnyDoubtAboutAllClearLeavesTheClickToTheUser() async throws {
        for (name, change) in Self.doubts + Self.elsewhere {
            for way in ["gate 3", "control", "question"] {
                let calculator = Calculator(), what = "\(name), \(way)"
                change(calculator)
                try await withCalculator(calculator) { rig in
                    if way != "gate 3" { rig.executor.taskGates.risk = { _ in nil } }
                    if way == "question" {
                        rig.executor.enqueue(click(1), askingFirst: AgentTaskStep.press(calculator.label).words(in: calculator.app))
                        await rig.executor.drain()
                    } else { await run(rig, click(1)) }
                    XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, what)
                    XCTAssertEqual(rig.log.sent, [], what)
                    XCTAssertEqual(rig.executor.taskChange, .no, what)
                }
            }
        }
    }

    /// Certain when the command starts and no longer when the pointer has arrived: the look right before the event decides.
    func testAllClearIsLookedAtAgainRightBeforeTheClick() async throws {
        for (name, change) in Self.doubts {
            let calculator = Calculator()
            try await withCalculator(calculator) { rig in
                rig.executor.inputHooksForTesting?.moveMouse = { _, _ in rig.log.lines.append("move"); change(calculator) }
                await run(rig, click(1))
                XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, name)
                XCTAssertEqual(rig.log.sent, ["move"], name)
            }
        }
    }

    /// Only one plain click on the numbered button. The loop's question counts as answered only when it is about this very button.
    func testOnlyOnePlainClickOnTheNumberedAllClear() async throws {
        let point = CGPoint(x: 644, y: 502)
        for action in [click(1, count: 2), click(1, count: 3), .click(.element(1), button: .left, count: 1, modifiers: [.option]),
                       .click(.point(point), button: .left, count: 1, modifiers: []), .drag(from: .element(1), to: .element(1))] as [Action] {
            try await withCalculator { rig in
                await run(rig, action)
                XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, action.shortDescription)
                XCTAssertEqual(rig.log.sent, [], action.shortDescription)
            }
        }
        try await withCalculator { rig in
            rig.executor.enqueue(click(1), askingFirst: "Inne pytanie")
            await rig.executor.drain()
            XCTAssertEqual(rig.delegate.questions, ["Inne pytanie"])
            XCTAssertEqual(rig.log.sent, [])
        }
        try await withCalculator { rig in // the user wants to be asked about every change
            rig.settings.confirmEveryChange = true
            await run(rig, click(1))
            XCTAssertEqual(rig.delegate.questions.count, 1)
            XCTAssertEqual(rig.log.sent, [])
        }
    }

    func testAStopWhileAllClearIsLookedAtClicksNothing() async throws {
        for look in 1...4 { // the last one is after everything else
            try await withCalculator { rig in
                var looks = 0
                rig.executor.consentEnvironmentForTesting?.dialogAround = { [weak executor = rig.executor] _ in
                    looks += 1
                    if looks == look { executor?.cancelAll(); executor?.taskEnded() }
                    return .none
                }
                await run(rig, click(1))
                XCTAssertEqual(looks, look)
                XCTAssertFalse(rig.log.sent.contains("click 1"), "look \(look)")
                XCTAssertEqual(rig.delegate.questions, [], "look \(look)")
            }
        }
    }

    /// In English, and what needs no exception. The user's own task asks about it as before and reads nothing more.
    func testAllClearInEnglishAndInTheUsersOwnTask() async throws {
        for (label, identifier) in [("Clear All", "AllClear"), ("All Clear", "AllClear"), ("All Clear", "other")] {
            let calculator = Calculator()
            calculator.button[kAXDescriptionAttribute] = label as NSString
            calculator.button["AXIdentifier"] = identifier as NSString
            try await withCalculator(calculator) { rig in
                await run(rig, click(1))
                XCTAssertEqual(rig.delegate.questions + rig.delegate.failures, [], label)
                XCTAssertEqual(rig.log.sent, ["move", "click 1"], label)
            }
        }
        try await withCalculator(agent: false) { rig in
            rig.executor.commandSystemForTesting?.controls = { _, _ in XCTFail("read for the gates"); return ControlChain() }
            await run(rig, click(1))
            XCTAssertEqual(rig.delegate.questions.count, 1)
        }
    }

    // MARK: AC that turns into something else on the way

    nonisolated private static func turnsIntoHistory(_ calculator: Calculator) {
        calculator.button[kAXDescriptionAttribute] = "Wymaż historię" as NSString
        calculator.button["AXIdentifier"] = "ClearHistory" as NSString
    }

    /// A name in letters: `ElementCheck.labelChangeMatters` compares nothing else.
    nonisolated private static func turnsIntoPlus(_ calculator: Calculator) {
        calculator.button[kAXDescriptionAttribute] = "Dodaj" as NSString
        calculator.button["AXIdentifier"] = "Add" as NSString
    }

    nonisolated private static func turnsIntoSeven(_ calculator: Calculator) {
        calculator.button[kAXDescriptionAttribute] = "7" as NSString
        calculator.button["AXIdentifier"] = "Seven" as NSString
    }

    /// Everything has been read, and then the button becomes the one that clears the history while the dialog around it is looked for.
    func testAHistoryButtonThatComesDuringTheLastLookIsNotClicked() async throws {
        let calculator = Calculator()
        try await withCalculator(calculator) { rig in
            var looks = 0
            rig.executor.consentEnvironmentForTesting?.dialogAround = { _ in
                looks += 1
                if looks == 3 { Self.turnsIntoHistory(calculator) }
                return .none
            }
            await run(rig, click(1))
            XCTAssertGreaterThanOrEqual(looks, 3)
            XCTAssertEqual(rig.log.sent, ["move"])
            XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1)
        }
    }

    /// It was let through as AC. A harmless button in its place is not what the command was about, and gets no click either.
    func testAnotherButtonInThePlaceOfAllClearGetsNoClick() async throws {
        for (name, change) in [("Dodaj", Self.turnsIntoPlus), ("7", Self.turnsIntoSeven)] {
            let calculator = Calculator()
            try await withCalculator(calculator) { rig in
                let hitElement = try XCTUnwrap(rig.executor.consentEnvironmentForTesting?.hitElement)
                rig.executor.consentEnvironmentForTesting?.hitElement = { point in
                    if rig.log.sent == ["move"] { change(calculator) }
                    return await hitElement(point)
                }
                await run(rig, click(1))
                XCTAssertEqual(calculator.label, name)
                XCTAssertEqual(rig.log.sent, ["move"], name)
                XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, name)
            }
        }
    }

    /// The name has to come from the description, and what a group around it says in any of its names counts.
    func testTheNameOfAllClearIsItsDescriptionAndHintsAroundItCount() async throws {
        let failed = { () -> AnyObject in
            var error = AXError.cannotComplete
            return AXValueCreate(.axError, &error)!
        }()
        let changes: [(name: String, change: (Calculator) -> Void)] = [
            ("only the hint says it", { $0.button[kAXDescriptionAttribute] = nil; $0.button[kAXHelpAttribute] = "Wymaż wszystko" as NSString }),
            ("only the placeholder says it", { $0.button[kAXDescriptionAttribute] = nil; $0.button[kAXPlaceholderValueAttribute] = "Wymaż wszystko" as NSString }),
            ("only the title says it", { $0.button[kAXDescriptionAttribute] = nil; $0.button[kAXTitleAttribute] = "Wymaż wszystko" as NSString }),
            ("only a text in it says it", {
                $0.button[kAXDescriptionAttribute] = nil
                $0.button[kAXChildrenAttribute] = [AXUIElementCreateApplication(120)] as NSArray
                $0.around[120] = [kAXRoleAttribute: "AXStaticText" as NSString, kAXValueAttribute: "Wymaż wszystko" as NSString]
            }),
            ("the hint of a group sends", { $0.around[101]?[kAXHelpAttribute] = "Wyślij" as NSString }),
            ("the hint of a group speaks of the history", { $0.around[104]?[kAXHelpAttribute] = "Historia obliczeń" as NSString }),
            ("the placeholder of a group deletes", { $0.around[103]?[kAXPlaceholderValueAttribute] = "Usuń" as NSString }),
            ("the name of a group can't be read", { $0.around[102]?[kAXTitleAttribute] = failed }),
            ("the hint of a group can't be read", { $0.around[102]?[kAXHelpAttribute] = failed }),
        ]
        for (name, change) in changes {
            for late in [false, true] {
                let calculator = Calculator(), what = "\(name), \(late ? "after the move" : "from the start")"
                try await withCalculator(calculator) { rig in
                    // The screen the model saw still has the label.
                    rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in .init(role: "AXButton", title: nil, description: "Wymaż wszystko", enabled: true) }
                    if late {
                        rig.executor.inputHooksForTesting?.moveMouse = { _, _ in rig.log.lines.append("move"); change(calculator) }
                    } else { change(calculator) }
                    await run(rig, click(1))
                    XCTAssertEqual(rig.log.sent, late ? ["move"] : [], what)
                    XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, what)
                }
            }
        }
    }

    /// The same button at the same place, in another main window that looks the same.
    func testAllClearInAnotherWindowGetsNoClick() async throws {
        let calculator = Calculator()
        try await withCalculator(calculator) { rig in
            rig.executor.inputHooksForTesting?.moveMouse = { _, _ in
                rig.log.lines.append("move")
                calculator.around[106] = calculator.around[105]
                calculator.around[104]?[kAXParentAttribute] = AXUIElementCreateApplication(106)
            }
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move"])
            XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1)
        }
    }

    /// Change the button through the last answer from the app. In the remaining window check, cover it instead.
    func testAChangeDuringAnyReadStopsTheClick() async throws {
        for (name, change) in [("history", Self.turnsIntoHistory), ("Dodaj", Self.turnsIntoPlus), ("7", Self.turnsIntoSeven)] {
            var read = 0, lastIdentity = 0, wasClicked = false
            while !wasClicked, read < 200 {
                let calculator = Calculator(), what = "\(name), read \(read)"
                var reads = 0
                try await withCalculator(calculator) { rig in
                    func count() {
                        reads += 1
                        if reads == read, reads <= lastIdentity { change(calculator) }
                    }
                    let probes = try XCTUnwrap(rig.executor.placeProbesForTesting)
                    rig.executor.placeProbesForTesting = { gate in
                        probes(&gate)
                        let windows = gate.windows, surface = gate.read
                        gate.windows = {
                            count()
                            let stack = windows()
                            guard reads == read, reads > lastIdentity else { return stack }
                            return [ScreenWindow(pid: 71, layer: 0, frame: Desk.display, number: 13)] + stack
                        }
                        gate.read = { count(); return await surface($0, $1) }
                    }
                    let system = try XCTUnwrap(rig.executor.commandSystemForTesting)
                    rig.executor.commandSystemForTesting?.controls = { count(); return await system.controls($0, $1) }
                    rig.executor.commandSystemForTesting?.controlsAt = { count(); return await system.controlsAt($0, $1) }
                    rig.executor.commandSystemForTesting?.menuWindows = { count(); return system.menuWindows() }
                    let env = try XCTUnwrap(rig.executor.consentEnvironmentForTesting)
                    rig.executor.consentEnvironmentForTesting?.dialogAround = { count(); return await env.dialogAround($0) }
                    rig.executor.consentEnvironmentForTesting?.hitElement = { count(); return await env.hitElement($0) }
                    rig.executor.consentEnvironmentForTesting?.elementIdentity = {
                        count()
                        if read == 0 { lastIdentity = reads }
                        return env.elementIdentity($0)
                    }
                    rig.executor.consentEnvironmentForTesting?.coverage = { count(); return env.coverage($0, $1, $2) }
                    rig.executor.consentEnvironmentForTesting?.hits = { count(); return env.hits($0, $1) }
                    await run(rig, click(1))
                    if read == 0 {
                        XCTAssertEqual(rig.log.sent, ["move", "click 1"], name)
                        XCTAssertGreaterThan(lastIdentity, 0, name)
                        return
                    }
                    wasClicked = rig.log.sent.contains("click 1")
                    if wasClicked { XCTAssertLessThan(reads, read, "\(what): clicked after the change") }
                    else { XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, what) }
                }
                read += 1
            }
            XCTAssertGreaterThan(read, 20, name)
            XCTAssertTrue(wasClicked, name)
        }
    }

    /// A dialog, a menu or a sheet that opens while the place is checked for the last time. The gates looked for them before that.
    func testWhatOpensDuringTheLastCheckOfThePlaceStopsTheClick() async throws {
        let changes: [(name: String, change: (Calculator) -> Void)] = [
            ("a dialog", { $0.dialog = .found(texts: ["Wymazać?"], isModal: true) }), ("a menu", { $0.menus = [CGRect(x: 100, y: 100, width: 80, height: 60)] }),
            ("a sheet", { $0.around[106] = [kAXRoleAttribute: "AXSheet" as NSString]; $0.around[105]?[kAXChildrenAttribute] = [AXUIElementCreateApplication(106)] as NSArray }),
            ("the history", Self.turnsIntoHistory), ("another button", Self.turnsIntoPlus),
        ]
        for (name, change) in changes {
            var checks = 0, last = Int.max
            for isMeasuring in [true, false] {
                let calculator = Calculator()
                checks = 0
                try await withCalculator(calculator) { rig in
                    let place = try XCTUnwrap(rig.executor.taskGates.place)
                    rig.executor.taskGates.place = { request in
                        let answer = await place(request)
                        checks += 1
                        if checks == last { change(calculator) }
                        return answer
                    }
                    await run(rig, click(1))
                    XCTAssertEqual(rig.log.sent, isMeasuring ? ["move", "click 1"] : ["move"], name)
                    XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, isMeasuring ? 0 : 1, name)
                }
                last = checks
            }
        }
    }

    /// The exception is for the name alone. Another risk the executor sees itself, in what is there now or on the screen the model saw, stays.
    func testAnotherRiskBesideAllClearStays() async throws {
        for way in ["gate 3", "control"] {
            try await withCalculator { rig in
                if way == "control" { rig.executor.taskGates.risk = { _ in nil } }
                rig.executor.consentEnvironmentForTesting?.elementIdentity = { _ in .init(role: "AXButton", title: "Wyślij", description: "Wymaż wszystko", enabled: true) }
                await run(rig, click(1))
                XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, way)
                XCTAssertEqual(rig.log.sent, [], way)
            }
            try await withCalculator { rig in
                if way == "control" { rig.executor.taskGates.risk = { _ in nil } }
                rig.screen.elements[1]?.dialog = "Wymazać dokument?"
                await run(rig, click(1))
                XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1, way)
                XCTAssertEqual(rig.log.sent, [], way)
            }
        }
    }

    /// The step after it is judged for itself, and the user hears that something changed, not that AC is left to be clicked.
    func testTheExceptionEndsWithItsCommand() async throws {
        let calculator = Calculator()
        try await withCalculator(calculator) { rig in
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move", "click 1"])
            Self.turnsIntoPlus(calculator)
            rig.screen.elements[1]?.label = "Dodaj"
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move", "click 1", "move", "click 1"], "an ordinary button")
            rig.screen.elements[1]?.label = "Wymaż historię"
            Self.turnsIntoHistory(calculator)
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent.count, 4)
            XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.press("Wymaż historię").words(in: calculator.app)])
        }
        try await withCalculator(calculator) { rig in
            calculator.button = Calculator().button
            rig.screen.elements[1]?.label = calculator.label
            rig.executor.inputHooksForTesting?.moveMouse = { _, _ in rig.log.lines.append("move"); calculator.menus = [CGRect(x: 100, y: 100, width: 80, height: 60)] }
            await run(rig, click(1))
            XCTAssertEqual(rig.delegate.questions, [AgentTaskStep.check("Wymaż wszystko").words(in: calculator.app)])
        }
    }

    // MARK: The whole of the click measured in 3D

    /// AC as it was on 29.12.2026: the Dock's layer over the whole display, right under it the ordinary main window of the system's Calculator,
    /// which is the one that gets the click. The place reads the same made-up tree as the two other gates.
    private final class Desk {
        static let point = CGPoint(x: 644, y: 502), display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        var dock: ScreenWindow? = ScreenWindow(pid: 70, layer: Int(CGWindowLevelForKey(.dockWindow)), frame: display, number: 10)
        var window = ScreenWindow(pid: 4242, layer: 0, frame: CGRect(x: 550, y: 360, width: 230, height: 408), number: 11)
        var cover: ScreenWindow?
        /// The number of the window that gets a click there, as AppKit says.
        var recipient = 11
        var owners = 0, surfaces = 0, points = 0, buttons = 0
        /// Called when the point, or the button itself, has been read for the gates about the command and the risk.
        var pointRead: (Int) -> Void = { _ in }, buttonRead: (Int) -> Void = { _ in }
    }

    private func withDesk(_ change: (Desk, Calculator) -> Void = { _, _ in }, moved: @escaping (Desk, Calculator) -> Void = { _, _ in },
                          _ test: (Rig, Desk, Calculator) async throws -> Void) async throws {
        let desk = Desk(), calculator = Calculator(), window = AXUIElementCreateApplication(105)
        for key in [kAXWindowAttribute, kAXTopLevelUIElementAttribute] { calculator.button[key] = window }
        calculator.button[kAXWindowsAttribute] = [window] as NSArray
        change(desk, calculator)
        try await withCalculator(calculator) { rig in
            rig.executor.placeProbesForTesting = { gate in
                gate.windows = { [desk.cover, desk.dock, desk.window].compactMap { $0 } }
                gate.screens = { [Desk.display] }
                gate.recipient = { XCTAssertEqual($0, Desk.point); return desk.recipient }
                gate.verifyOwners = { process, copy, identifier in
                    desk.owners += 1
                    XCTAssertEqual([process, copy.process], [70, 4242])
                    XCTAssertEqual(copy.bundle, URL(fileURLWithPath: "/System/Applications/Calculator.app"))
                    XCTAssertEqual(identifier, "com.apple.calculator")
                    return { true }
                }
                gate.read = { process, probe in
                    desk.surfaces += 1
                    if case .point(let asked) = probe { XCTAssertEqual(asked, Desk.point) }
                    var ax = TaskAX(process, reader: calculator.reader)
                    ax.owner = { _ in 4242 }
                    return ax.surface(of: calculator.element)
                }
            }
            let controls = try XCTUnwrap(rig.executor.commandSystemForTesting?.controls)
            rig.executor.commandSystemForTesting?.controls = {
                let chain = await controls($0, $1)
                desk.buttons += 1
                desk.buttonRead(desk.buttons)
                return chain
            }
            let controlsAt = try XCTUnwrap(rig.executor.commandSystemForTesting?.controlsAt)
            rig.executor.commandSystemForTesting?.controlsAt = {
                let chain = await controlsAt($0, $1)
                desk.points += 1
                desk.pointRead(desk.points)
                return chain
            }
            rig.executor.inputHooksForTesting?.moveMouse = { target, _ in
                XCTAssertEqual(target, Desk.point)
                rig.log.lines.append("move")
                moved(desk, calculator)
            }
            rig.executor.consentEnvironmentForTesting?.clipboardChangeCount = { XCTFail("the clipboard was looked at"); return 1 }
            try await test(rig, desk, calculator)
        }
    }

    /// From the model's line to the event, with the loop's own question. Neither repair is enough alone: without the first the place refuses,
    /// without the second the click is the user's. What changes after the move gets no click.
    func testAllClearUnderTheLayerOfTheDockIsClickedOnce() async throws {
        try await withDesk { rig, desk, calculator in
            let end = await finish(rig, replies: ["click #1\nblocked \"Koniec\""], app: calculator.app)
            XCTAssertEqual(rig.log.sent, ["move", "click 1"])
            XCTAssertEqual(end.questions, 0)
            XCTAssertEqual(end.status?.reason, .notCompleted, "the model's own end")
            XCTAssertEqual(end.status?.changed, .unknown)
            XCTAssertEqual(end.sent.count, 1)
            XCTAssertFalse((end.sent + [told(rig)]).joined().contains("Dock"))
            XCTAssertEqual(desk.owners, 1)
            XCTAssertGreaterThan(desk.surfaces, 4)
            XCTAssertGreaterThan(desk.points, 3)
        }

        func newWindow(_ desk: Desk, _ calculator: Calculator) { // the same button, at the same place
            let window = AXUIElementCreateApplication(106)
            calculator.around[106] = calculator.around[105]
            calculator.around[104]?[kAXParentAttribute] = window
            for key in [kAXWindowAttribute, kAXTopLevelUIElementAttribute] { calculator.button[key] = window }
            calculator.button[kAXWindowsAttribute] = [window] as NSArray
        }
        let refused = TaskGateRefusal.outsideApp.feedback
        let cases: [(name: String, isLate: Bool, failure: String?, change: (Desk, Calculator) -> Void)] = [
            ("the Dock gets the click", false, refused, { desk, _ in desk.recipient = 10 }),
            ("another window under it", false, refused, { desk, _ in desk.window.pid = 71 }),
            ("no AC", false, nil, { _, calculator in calculator.button["AXIdentifier"] = nil }),
            ("the Dock gets the click after the move", true, refused, { desk, _ in desk.recipient = 10 }),
            ("another number after the move", true, refused, { desk, _ in desk.window.number = 12; desk.recipient = 12 }),
            ("another window for Accessibility after the move", true, nil, newWindow),
            ("the history after the move", true, nil, { Self.turnsIntoHistory($1) }),
        ]
        for (name, isLate, failure, change) in cases {
            try await withDesk(isLate ? { _, _ in } : change, moved: isLate ? change : { _, _ in }) { rig, _, calculator in
                rig.executor.enqueue(click(1), askingFirst: AgentTaskStep.press("Wymaż wszystko").words(in: calculator.app))
                await rig.executor.drain()
                XCTAssertEqual(rig.log.sent, isLate ? ["move"] : [], name)
                XCTAssertEqual(rig.delegate.failures, [failure].compactMap { $0 }, name)
                XCTAssertEqual(rig.delegate.questions.count, failure == nil ? 1 : 0, name)
            }
        }
        try await withDesk(moved: { Self.turnsIntoPlus($1) }) { rig, _, _ in // stopped by whichever look comes first
            await run(rig, click(1))
            XCTAssertEqual(rig.log.sent, ["move"])
            XCTAssertEqual(rig.delegate.questions.count + rig.delegate.failures.count, 1)
        }
    }

    /// The windows change while the last look reads the point. An ordinary button is the control.
    func testAWindowThatChangesDuringTheLastLookGetsNoClick() async throws {
        let foreign = ScreenWindow(pid: 71, layer: 0, frame: Desk.display, number: 13)
        for isOrdinary in [true, false] {
            for hasDock in [true, false] {
                var changes: [(String, (Desk) -> Void)] = [("a foreign window on top", { $0.cover = foreign; $0.recipient = 13 })]
                if hasDock || !isOrdinary {
                    changes.append(("another number", { $0.window.number = 12; $0.recipient = 12 }))
                    changes.append(("only another recipient", { $0.recipient = 13 }))
                }
                for (name, change) in changes {
                    let what = "\(isOrdinary ? "Dodaj" : "AC"), \(hasDock ? "under the Dock" : "ordinary windows"), \(name)"
                    var last = Int.max
                    for isMeasuring in [true, false] {
                        try await withDesk({ desk, calculator in
                            if !hasDock { desk.dock = nil }
                            if isOrdinary { Self.turnsIntoPlus(calculator) }
                            desk.pointRead = { if $0 == last { change(desk) } }
                        }) { rig, desk, _ in
                            await run(rig, click(1))
                            XCTAssertEqual(rig.log.sent, isMeasuring ? ["move", "click 1"] : ["move"], what)
                            if isMeasuring { last = desk.points } else { XCTAssertGreaterThanOrEqual(desk.points, last, what) }
                        }
                    }
                }
            }
        }
    }

    func testAllClearStopsWhenWindowsChangeDuringTheFinalIdentityRead() async throws {
        let menu = ScreenWindow(pid: 4242, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)),
                                frame: CGRect(x: 1200, y: 200, width: 180, height: 240), number: 14)
        let changes: [(String, (Desk) -> Void)] = [
            ("recipient", { $0.recipient = 13 }),
            ("number", { $0.window.number = 12; $0.recipient = 12 }),
            ("cover", { $0.cover = ScreenWindow(pid: 71, layer: 0, frame: Desk.display, number: 13) }),
            ("menu beside AC", { $0.cover = menu }),
        ]
        for hasDock in [true, false] {
            for (name, change) in changes {
                let what = "\(name), Dock: \(hasDock)"
                var last = Int.max
                for isMeasuring in [true, false] {
                    try await withDesk({ desk, _ in if !hasDock { desk.dock = nil } }) { rig, desk, _ in
                        let identity = try XCTUnwrap(rig.executor.consentEnvironmentForTesting?.elementIdentity)
                        var reads = 0
                        rig.executor.consentEnvironmentForTesting?.elementIdentity = {
                            reads += 1
                            if reads == last { change(desk) }
                            return identity($0)
                        }
                        await run(rig, click(1))
                        XCTAssertEqual(rig.log.sent, isMeasuring ? ["move", "click 1"] : ["move"], what)
                        if isMeasuring { last = reads; XCTAssertGreaterThan(last, 0, what) }
                        else { XCTAssertEqual(reads, last, what) }
                    }
                }
            }
        }
    }

    func testAllClearNeedsTheOriginalWindowAndRecipientEvenWithoutTheDock() async throws {
        for (number, recipient) in [(12, 12), (11, 0), (11, 13), (0, 0)] {
            try await withDesk({ desk, _ in desk.dock = nil }, moved: { desk, _ in
                desk.window.number = number
                desk.recipient = recipient
            }) { rig, _, _ in
                await run(rig, click(1))
                XCTAssertEqual(rig.log.sent, ["move"], "window \(number), recipient \(recipient)")
                XCTAssertEqual(rig.executor.taskChange, .no)
            }
        }
    }

    /// The same moment, one read earlier: the last look has found no menu, and one opens beside AC while the button is read. Nothing about the
    /// button changes.
    func testAMenuThatOpensDuringTheLastLookGetsNoClick() async throws {
        let place = CGRect(x: 1200, y: 200, width: 180, height: 240)
        for hasDock in [true, false] {
            let what = hasDock ? "under the Dock" : "ordinary windows"
            var last = Int.max
            for isMeasuring in [true, false] {
                try await withDesk({ desk, calculator in
                    if !hasDock { desk.dock = nil }
                    desk.buttonRead = {
                        guard $0 == last else { return }
                        calculator.menus = [place]
                        desk.cover = ScreenWindow(pid: 4242, layer: Int(CGWindowLevelForKey(.popUpMenuWindow)), frame: place, number: 14)
                    }
                }) { rig, desk, _ in
                    await run(rig, click(1))
                    XCTAssertEqual(rig.log.sent, isMeasuring ? ["move", "click 1"] : ["move"], what)
                    if isMeasuring { last = desk.buttons } else { XCTAssertGreaterThanOrEqual(desk.buttons, last, what) }
                }
            }
        }
    }
}
