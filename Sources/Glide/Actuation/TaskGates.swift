import ApplicationServices
import GlideCore

/// The three gates every command of an agent's task passes, always in this order: the place, the command itself, the risk.
/// The other two may read from the app for a while, so the place is asked once more after them.
///
/// Closed by default: until all three are connected, every command is refused. `ActionExecutor.passGates` is the only caller.
@MainActor
struct TaskGates {
    /// Gate 1: only the task's app gets the event.
    var place: ((TaskGateRequest) async -> TaskGateRefusal?)?
    /// Gate 2: commands, shortcuts and names that lead out of the app or to the clipboard.
    var command: ((TaskGateRequest) async -> TaskGateRefusal?)?
    /// Gate 2 once more, last of all and without any waiting: the shortcuts may have changed while the others were looking.
    var keysNow: ((TaskGateRequest) -> TaskGateRefusal?)?
    /// Gate 3: what only the user may do. It ends the task.
    var risk: ((TaskGateRequest) async -> TaskGateStop?)?
    /// Gate 3 once more, after everything else: what it let pass by an exception still has to be that (`CalculatorReset`).
    var lastLook: ((TaskGateRequest) async -> TaskGateStop?)?

    enum Verdict: Equatable {
        case pass
        /// A failed step: the model hears the category and may try another way.
        case refused(TaskGateRefusal)
        /// The task ends; the step is the user's.
        case yourTurn(TaskGateStop)
    }

    func check(_ request: TaskGateRequest) async -> Verdict {
        guard let place, let command, let risk else { return .refused(.notConnected) }
        if let refusal = await place(request) { return .refused(refusal) }
        if let refusal = await command(request) { return .refused(refusal) }
        let stop = await risk(request)
        // Even a stop can carry a label read while another window was coming to the front.
        if let refusal = await place(request) { return .refused(refusal) }
        if let stop { return .yourTurn(stop) }
        if let refusal = keysNow?(request) { return .refused(refusal) }
        if let stop = await lastLook?(request) { return .yourTurn(stop) }
        return .pass
    }
}

/// What a gate is asked about: a command, and what of it is about to happen.
struct TaskGateRequest {
    enum Moment {
        /// Before the command does anything, today's risk control included.
        case start
        // Right before the event itself. A gate that waits here for long answers about a screen that may have changed since.
        case move(CGPoint)
        case click(CGPoint)
        case dragStart(CGPoint)
        case drop(CGPoint)
        /// nil: wherever the pointer is.
        case scroll(CGPoint?)
        /// The next piece of typed text. A Return or Tab in it is pressed, so it comes as `keys`.
        case text(String)
        case keys([KeyCombo])
        /// A menu item pressed, or a field given the focus, through Accessibility.
        case press(AXUIElement)
        case focus(AXUIElement)
        case open(String)
    }

    let app: TaskApp
    let action: Action
    let moment: Moment
}

/// Why gates 1 and 2 refuse. The model hears the category, never the name of another app.
enum TaskGateRefusal: String, Equatable {
    case outsideApp = "outside the task's app"
    case systemShortcut = "system shortcut"
    case clipboard = "clipboard"
    case unknownShortcut = "shortcut of unknown effect"
    case unreadableItem = "menu item or button that can't be read"
    case notConnected = "this task can't act on the Mac yet"

    var feedback: String { "refused: \(rawValue)" }
}

/// Why gate 3 ends the task.
enum TaskGateStop: Equatable {
    /// Hyperglide would have asked, or can't check it. What is left for the user (`AgentTaskStep`).
    case confirmation(String)
    case password
}

/// An agent's task as the executor sees it. The queue's worker keeps it for as long as it lives (`current`), so a command that is
/// still unwinding after the end stays the command of a task that is over, and none of it goes out.
@MainActor
final class AgentRun {
    let app: TaskApp
    /// What was sent so far may have changed this much. A call under way on another thread counts from the moment it is made.
    var change: TaskChange {
        guard let action, sending?.wasSent == true else { return changeSoFar }
        return max(changeSoFar, action.change(in: app))
    }
    private var changeSoFar = TaskChange.no
    /// An Accessibility call that is about to be made or under way.
    private var sending: ActuationAX.Sending?
    var isOver = false
    /// Only the task's selected copy may supply names around a file panel, even if the front changes during a read.
    var placePID: pid_t?
    var placeRevision = 0
    /// The command being performed, and whether anything of it was sent. The pointer on its way to a target doesn't count.
    private(set) var action: Action?
    private(set) var hasSent = false
    /// Only consecutive repetitions in the same command share a menu.
    var menu: (key: KeyStroke?, value: AppMenu)?
    /// Only for the check under way.
    var looks = TaskGateLooks()
    /// The drag under way moves a slider or a window.
    var dropsNothing = false
    /// The command was let past the risk control for this button only.
    var clearing: CalculatorReset.Confirmed?

    /// nil outside the worker of an agent's task.
    nonisolated static var current: AgentRun? { $bound.get() }
    @TaskLocal nonisolated private static var bound: AgentRun?

    init(app: TaskApp) {
        self.app = app
    }

    func begin(_ action: Action) {
        self.action = action
        hasSent = false
        menu = nil
        looks = TaskGateLooks()
        dropsNothing = false
        clearing = nil
    }

    func noteSent() {
        guard let action else { return }
        hasSent = true
        changeSoFar = max(changeSoFar, action.change(in: app))
    }

    func willSend(_ sending: ActuationAX.Sending) {
        self.sending = sending
    }

    func didSend() {
        if sending?.wasSent == true { noteSent() }
        sending = nil
    }

    /// There was no such app after all, so nothing was opened.
    func takeBack(to earlier: TaskChange) {
        changeSoFar = earlier
        hasSent = false
    }

    nonisolated static func work(on run: AgentRun?, _ body: @MainActor () async -> Void) async {
        await $bound.withValue(run) { await body() }
    }
}

/// What gate 2 has read about the step under way. Gate 3 comes right after it and asks the app only for what isn't here.
struct TaskGateLooks {
    var elements: [(element: AXUIElement, chain: ControlChain)] = []
    var points: [(point: CGPoint, chain: ControlChain?)] = []
    var keys: [(key: String, target: LiveKeyCheck.Target?)] = []
    var field: ActuationAX.FocusedField?
    /// Something at the point or with the keyboard was another app's, so it was not judged by what it says.
    var foundAnotherApp = false
}

extension AgentRun {
    /// The same reads, noted for gate 3.
    func noting(_ env: ActuationConsentEnvironment) -> ActuationConsentEnvironment {
        var noting = env
        noting.keyTarget = { key in
            let target = await env.keyTarget(key)
            self.looks.keys.append((key, target))
            return target
        }
        noting.focusedField = {
            let field = await env.focusedField()
            self.looks.field = field
            return field
        }
        return noting
    }

    func noting(_ system: TaskCommandGate.System) -> TaskCommandGate.System {
        var noting = system
        noting.controls = { element, app in
            let chain = await system.controls(element, app)
            self.looks.elements.append((element, chain))
            return chain
        }
        noting.controlsAt = { point, app in
            let chain = await system.controlsAt(point, app)
            self.looks.points.append((point, chain))
            return chain
        }
        return noting
    }
}

extension LiveKeyCheck.Target {
    /// Whether `key` presses the default button of the window.
    func pressesDefault(_ key: String) -> Bool {
        LiveKeyCheck.defaultButtonCounts(key: key, focused: focused) && defaultButton?.enabled == true
    }

    /// The default button itself, to look at all of its names.
    var defaultElement: AXUIElement? { defaultButtonHandle.flatMap { ActuationAX.axElement($0.base as CFTypeRef) } }
}

/// Gate 3 of a task from an agent: what sends, buys, publishes, deletes, overwrites or needs a password is the user's step, and so is
/// what can't be checked. It ends the task before the step.
///
/// One rule for every way: find what gets the click or the key, and judge it by all the names gate 2 judges it by. The questions of the
/// user's own tasks (`ActionExecutor.requestLiveConsent`) stay behind it and end the task as well.
@MainActor
struct TaskRiskGate {
    let run: AgentRun
    let env: ActuationConsentEnvironment
    let system: TaskCommandGate.System
    let locate: @MainActor (Target) -> (point: CGPoint, element: ResolvedElement?)?
    let placeGate: TaskPlaceGate?

    func stop(of request: TaskGateRequest) async -> TaskGateStop? {
        guard let step = await step(of: request) else { return nil }
        return step == .password ? .password : .confirmation(step.words(in: run.app))
    }

    private func step(of request: TaskGateRequest) async -> AgentTaskStep? {
        switch request.moment {
        case .start: if await clearsCalculator(request.action) != nil { return nil }
        case .click: if run.clearing != nil { return await lostAllClear(request) }
        default: break
        }
        switch (request.moment, request.action) {
        case (.start, .click(let target, let button, count: _, modifiers: _)):
            guard let place = locate(target) else { return nil } // The executor says that it is gone.
            return await step(ofClickAt: place.point, named: place.element, button)
        case (.click(let point), .click(let target, let button, count: _, modifiers: _)):
            return await step(ofClickAt: point, named: locate(target)?.element, button)
        case (.click(let point), .set(let target, _)):
            return await step(ofClickAt: point, named: locate(target)?.element)
        case (.start, .drag(let from, let to)):
            guard let start = locate(from), let end = locate(to) else { return nil }
            // As the executor sees it: a slider or a window moves along and is dropped on nothing.
            let mayBeGrip = start.element.map { ["AXSlider", "AXValueIndicator", "AXStaticText"].contains($0.info.role) } ?? true
            if mayBeGrip { run.dropsNothing = await env.hitElement(start.point)?.grip != nil }
            return await step(ofDropAt: end.point, named: end.element)
        case (.drop(let point), .drag(_, let to)):
            let end = locate(to)
            return await step(ofDropAt: point, named: end?.point == point ? end?.element : nil)
        case (.press(let element), _):
            return step(of: await controls(element))
        case (.start, .key(let combos)):
            // What a key does to the focus is judged right before it, when the key before it has landed.
            return combos.first.flatMap(step(ofShortcut:))
        case (.keys(let combos), _):
            for combo in combos { if let step = await step(of: combo) { return step } }
            return nil
        case (.text(let piece), _):
            return await step(ofTyping: piece)
        default:
            return nil
        }
    }

    /// The name of the Calculator's AC, when that button and nothing else gets this one plain click (`CalculatorReset`). Nil for any doubt, and
    /// for any other button than the one the command was let through for. Even the synchronous identity read can wait for the app,
    /// so check the window and recipient after its last answer.
    func clearsCalculator(_ action: Action, at point: CGPoint? = nil) async -> String? {
        guard case .click(.element(let id), button: .left, count: 1, modifiers: []) = action, let placeGate else { return nil }
        let place = placeGate.place
        guard run.placePID == place.pid,
              CalculatorReset.isSystemCalculator(run.app, at: place), let found = locate(.element(id)), let named = found.element,
              named.pid == place.pid, CalculatorReset.isName(named.info.label),
              let element = named.axElement, ActuationAX.pid(of: element) == place.pid,
              await env.dialogAround(element) == .none, !(await system.isMenuOpen(in: place.pid)) else { return nil }
        let own = await system.controls(element, place.pid), under = await system.controlsAt(found.point, place.pid)
        guard let clear = own.allClear, let under, under.allClear == clear, under.controls == own.controls,
              let hit = under.hit, CFEqual(hit.base as CFTypeRef, element),
              let now = locate(.element(id)), now.point == found.point, point == nil || point == now.point,
              let current = now.element, current.pid == place.pid, let ax = current.axElement, CFEqual(ax, element),
              current.info.role == kAXButtonRole, current.info.label == clear.name, current.info.dialog == nil,
              let live = env.elementIdentity(element), live.role == kAXButtonRole, live.label == clear.name, live.description == clear.name,
              point == nil || placeGate.stillReceivesAllClear(at: now.point),
              place.inFront, place.revision == run.placeRevision
        else { return nil }
        let confirmed = CalculatorReset.Confirmed(id: id, point: now.point, element: .init(element), chain: own, name: clear.name)
        guard run.clearing == nil || run.clearing == confirmed else { return nil }
        run.clearing = confirmed
        return clear.name
    }

    /// The step left for the user when the button the command was let through for is no longer certain. Nothing else in its place is clicked.
    private func lostAllClear(_ request: TaskGateRequest) async -> AgentTaskStep? {
        guard let clearing = run.clearing, case .click(let point) = request.moment,
              await clearsCalculator(request.action, at: point) == nil else { return nil }
        return .check(clearing.name)
    }

    func lastLook(at request: TaskGateRequest) async -> TaskGateStop? {
        await lostAllClear(request).map { .confirmation($0.words(in: run.app)) }
    }

    // MARK: What gate 2 has read

    private func controls(_ element: AXUIElement) async -> ControlChain {
        if let known = run.looks.elements.last(where: { CFEqual($0.element, element) }) { return known.chain }
        return await system.controls(element, run.placePID)
    }

    private func controls(at point: CGPoint) async -> ControlChain? {
        if let known = run.looks.points.last(where: { $0.point == point }) { return known.chain }
        return await system.controlsAt(point, run.placePID)
    }

    private func keyTarget(_ key: String) async -> LiveKeyCheck.Target? {
        if let known = run.looks.keys.last(where: { $0.key == key }) { return known.target }
        return await env.keyTarget(key)
    }

    private func focusedField() async -> ActuationAX.FocusedField {
        if let known = run.looks.field { return known }
        return await env.focusedField()
    }

    // MARK: Buttons and menu items

    private func names(_ control: ControlChain.Control) -> [String] { control.names + control.texts }

    /// All a click on it would choose, the innermost first.
    private func step(of chain: ControlChain) -> AgentTaskStep? {
        if let step = step(ofItemIn: chain) { return step }
        for control in chain.controls where ControlChain.buttonRoles.contains(control.role) {
            if names(control).contains(where: { RiskGate.operation(ofControl: $0, role: control.role) != nil }) { return press(names(control)) }
        }
        return nil
    }

    private func step(ofItemIn chain: ControlChain) -> AgentTaskStep? {
        let items = chain.controls.filter { $0.role == kAXMenuItemRole }
        guard let item = items.first, isRisky(names(item), in: items.dropFirst().map(names)) || sends(item.shortcut) else { return nil }
        return press(names(item))
    }

    private func press(_ names: [String]) -> AgentTaskStep { .press(names.first(where: AgentTaskStep.isName) ?? names.first ?? "") }

    /// `submenus`: the items it hangs from. The titles in the menu bar are only places.
    private func isRisky(_ names: [String], in submenus: [[String]], byShortcut: Bool = false) -> Bool {
        func isRisky(_ name: String) -> Bool { RiskGate.operation(ofControl: name, role: kAXMenuItemRole) != nil }
        return names.contains { isRisky($0) && !(byShortcut && RiskGate.opensDraft($0)) }
            || submenus.joined().contains { submenu in isRisky(submenu) || names.contains { RiskGate.movesToTrash($0, in: submenu) } }
    }

    /// A menu item counts as its shortcut.
    private func sends(_ shortcut: AppMenu.Shortcut?) -> Bool {
        shortcut?.strokes(system.keyCode)?.contains { stroke in
            ["return", "delete", "forwarddelete", "d"].contains { key in
                let combo = KeyCombo(modifiers: Array(stroke.modifiers), key: key)
                return system.keyCode(combo)?.code == stroke.code && (Self.deletes(combo) || operation(of: combo) != nil)
            }
        } == true
    }

    /// Any button of the mouse chooses an item of a menu. Everything else needs the left one.
    private func step(ofClickAt point: CGPoint, named: ResolvedElement?, _ button: MouseButton = .left) async -> AgentTaskStep? {
        if let info = named?.info, button == .left || info.role == kAXMenuItemRole,
           RiskGate.operation(ofControl: info.label, role: info.role) != nil { return .press(info.label) }
        var chains: [ControlChain] = []
        if let element = named?.axElement { chains.append(await controls(element)) }
        if let chain = await controls(at: point) { chains.append(chain) }
        for chain in chains { if let step = button == .left ? step(of: chain) : step(ofItemIn: chain) { return step } }
        guard button == .left else { return nil }
        let buttons = chains.flatMap(\.controls).filter { ControlChain.buttonRoles.contains($0.role) }
        let known = [named?.info.label].compactMap { $0 } + buttons.flatMap(names)
        guard known.contains(where: RiskGate.acceptsDialogWarning) else { return nil }
        var element = named?.axElement
        if element == nil { element = await env.hitElement(point)?.element }
        return await step(ofAnswering: known, element)
    }

    /// "Replace" is harmless in a text and overwrites a file in a save panel. In a dialog that waits for an answer such a button counts by
    /// itself, whatever else could be read there; "OK" counts by the dialog's text. Without an answer it may be that dialog.
    private func step(ofAnswering names: [String], _ element: AXUIElement?) async -> AgentTaskStep? {
        guard let name = names.first(where: RiskGate.acceptsDialogWarning) else { return nil }
        guard let element else { return .check(name) }
        switch await env.dialogAround(element) {
        case .none: return nil
        case .unreadable: return .check(name)
        case .found(let texts, let isModal):
            for text in texts where RiskGate.warns(text) {
                // A modeless editor labels the panel and its fields with the action itself.
                if !isModal, ["find and replace", "find replace", "replace", "replace with", "znajdz i zastap", "zastap", "zastap przez"]
                    .contains(RiskGate.words(text).joined(separator: " ")) { continue }
                return .press(name)
            }
            if names.contains(where: RiskGate.commitsInDialog) { return isModal ? .check(name) : nil }
            return texts.contains(where: AgentTaskStep.isName) ? nil : .check(name)
        }
    }

    private func step(ofDropAt point: CGPoint, named: ResolvedElement?) async -> AgentTaskStep? {
        guard !run.dropsNothing else { return nil }
        if let step = await step(ofClickAt: point, named: named) { return step } // let go on a button, it presses it
        guard let texts = await env.textsAround(point) else { return .check(nil) }
        // A message about a trash can is none.
        let isTrash = (texts + [named?.info.label].compactMap { $0 }).contains { RiskGate.isTrash($0) && RiskGate.words($0).count <= 3 }
        return isTrash ? .finish(.delete) : nil
    }

    // MARK: Keys

    private func step(of combo: KeyCombo) async -> AgentTaskStep? {
        if let step = step(ofShortcut: combo) { return step }
        if Self.deletes(combo) || Self.deletesAsControlKey(combo) && items(of: combo).isEmpty { return await stepOfDeleting() }
        if combo.entersText, let step = await stepOfEntering() { return step }
        guard let key = LiveKeyCheck.activatingKey(of: combo) else { return nil }
        guard let target = await keyTarget(key) else { return .check(nil) }
        return await step(ofPressing: key, target)
    }

    /// Delete and Forward Delete alone, with ⌥ or with ⇧: in a text they edit it.
    private static func deletes(_ combo: KeyCombo) -> Bool {
        ["delete", "forwarddelete"].contains(combo.key) && Set(combo.modifiers).isSubset(of: [.option, .shift])
    }

    /// The same two in every text of macOS.
    private static func deletesAsControlKey(_ combo: KeyCombo) -> Bool { combo.modifiers == [.control] && ["h", "d"].contains(combo.key) }

    private func operation(of combo: KeyCombo) -> ConsentOperation? {
        if ["delete", "forwarddelete"].contains(combo.key), !Self.deletes(combo) { return .delete } // The menu may take it from the text.
        return RiskGate.riskyShortcutOperation(combo, bundleID: run.app.bundleID, appName: run.app.name)
    }

    /// The menu items a shortcut belongs to, in the menu gate 2 has read.
    private func items(of combo: KeyCombo) -> [AppMenu.Item] {
        guard let key = system.keyCode(combo) else { return [] }
        let stroke = KeyStroke(code: key.code, modifiers: Set(combo.modifiers).union(key.addShift ? [.shift] : []))
        return run.menu?.value.items.filter { $0.shortcut?.strokes(system.keyCode)?.contains(stroke) == true } ?? []
    }

    /// A shortcut counts as its menu item, except that the one of "Reply" opens a draft. Nothing is read here.
    private func step(ofShortcut combo: KeyCombo) -> AgentTaskStep? {
        if !Self.deletes(combo), let item = items(of: combo).first(where: { isRisky($0.names, in: Array($0.parents.dropFirst()), byShortcut: true) }) {
            return press(item.names)
        }
        return operation(of: combo).map { .finish($0) }
    }

    /// Anywhere but in a text that can be edited it deletes what is selected: a message, a note.
    private func stepOfDeleting() async -> AgentTaskStep? {
        let field = await focusedField()
        if field.isPassword { return .password }
        guard field.security == .notSecure, let element = field.element, let role = field.role, Self.textRoles.contains(role), await env.isEditableText(element) == true else { return .finish(.delete) }
        return nil
    }

    /// A page that is written in, such as a message in Mail, is a text as well.
    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXWebArea"]

    /// The button with the focus and, for Return, the default one. Without a name it may be anything, so Return stops there.
    private func step(ofPressing key: String, _ target: LiveKeyCheck.Target) async -> AgentTaskStep? {
        let isReturn = key != "space"
        var buttons: [(info: UIElementInfo, element: AXUIElement?)] = []
        if let focused = target.focused {
            if !focused.isTextInput { buttons.append((focused, await focusedField().element)) }
        } else if isReturn, target.defaultButton == nil {
            return .check(nil)
        }
        if target.pressesDefault(key), let button = target.defaultButton { buttons.append((button, target.defaultElement)) }
        for (info, element) in buttons {
            var chain: ControlChain?
            if let element { chain = await controls(element) }
            if let step = chain.flatMap(step(of:)) { return step }
            guard RiskGate.committingRoles.contains(info.role) else { continue }
            let known = [info.label] + (chain?.controls.first { ControlChain.buttonRoles.contains($0.role) }.map(names) ?? [])
            if known.contains(where: { RiskGate.operation(ofControl: $0, role: info.role) != nil }) { return press(known) }
            var inDialog = info
            inDialog.dialog = target.containerText
            if target.containerText != nil, RiskGate.confirmsWarning(inDialog, in: nil) != nil { return press(known) }
            if let step = await step(ofAnswering: known, element) { return step }
            if isReturn, chain == nil || chain?.end == .unread || !known.contains(where: AgentTaskStep.isName) { return .check(nil) }
        }
        return nil
    }

    // MARK: Text

    /// The characters that the Delete keys send.
    private static let deleting: Set<Unicode.Scalar> = ["\u{8}", "\u{7F}", "\u{F728}"]

    /// The field may have changed since the executor looked at it. One that doesn't say what it is may be a password field.
    private func stepOfEntering() async -> AgentTaskStep? {
        let field = await focusedField()
        if field.isPassword { return .password }
        return field.security == .unknown ? .typing : nil
    }

    private func step(ofTyping piece: String) async -> AgentTaskStep? {
        if let step = await stepOfEntering() { return step }
        if piece.unicodeScalars.contains(where: Self.deleting.contains), let step = await stepOfDeleting() { return step }
        // Without an answer the executor's own look at the field decides, as for any text.
        guard piece.contains(" "), let target = await keyTarget("space") else { return nil }
        return await step(ofPressing: "space", target)
    }
}
