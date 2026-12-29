import ApplicationServices
import Carbon
import GlideCore

/// Gate 2 of a task from an agent: commands, shortcuts and names that lead out of the task's app or to the clipboard.
/// The only place that decides about them.
///
/// Asked before the risk control at the start of a command and again right before each event.
@MainActor
struct TaskCommandGate {
    /// What is read from the Mac for each decision.
    struct System {
        var menu: @MainActor (pid_t) async -> AppMenu
        var controls: @MainActor (AXUIElement, _ app: pid_t?) async -> ControlChain
        /// Nil when nothing says what is at the point. The task's app is asked under Hyperglide's own windows.
        var controlsAt: @MainActor (CGPoint, _ app: pid_t?) async -> ControlChain?
        /// The shortcuts of macOS that are on; nil when they couldn't be read.
        var shortcuts: @MainActor () -> Set<KeyStroke>?
        /// The key that is pressed for a shortcut on the current layout, and whether ⇧ is added to it.
        var keyCode: @MainActor (KeyCombo) -> (code: CGKeyCode, addShift: Bool)?
        /// Where windows on the level of menus are. Suggestions under a field may be among them.
        var menuWindows: @MainActor () -> [CGRect]

        @MainActor
        func isMenuOpen(in app: pid_t?) async -> Bool {
            for frame in menuWindows() {
                guard let chain = await controlsAt(CGPoint(x: frame.midX, y: frame.midY), app) else { return true }
                if chain.end != .top || chain.controls.contains(where: { $0.role == "AXMenu" || ControlChain.menuItemRoles.contains($0.role) }) { return true }
            }
            return false
        }
    }

    let run: AgentRun
    let env: ActuationConsentEnvironment
    let system: System
    /// Hyperglide's own global shortcuts.
    let ownShortcuts: @MainActor () -> Set<KeyStroke>
    /// Where a target is now; nil when it is gone.
    let locate: @MainActor (Target) -> (point: CGPoint, element: ResolvedElement?)?

    /// Decided by what is about to happen, whichever command brings it about.
    func refusal(of request: TaskGateRequest) async -> TaskGateRefusal? {
        if case .click(_, button: .middle, count: _, modifiers: _) = request.action { return .clipboard }
        switch request.moment {
        case .start: return await refusal(atStartOf: request.action)
        case .open(let target): return run.app.isNamed(target) ? nil : .outsideApp
        case .click(let point), .dragStart(let point), .drop(let point):
            guard case .click = request.moment, let target = Self.clicked(by: request.action) else { return await refusal(ofClickAt: point) }
            return await refusal(ofClickAt: point, named: locate(target)?.element, holding: Self.held(in: request.action))
        case .press(let element): return refusal(of: await system.controls(element, run.placePID))
        case .keys(let combos): return await refusal(of: combos)
        case .text(let piece):
            if await isMenuOpen() { return .unreadableItem }
            return piece.contains(" ") ? await refusal(ofPressing: "space") : nil
        case .move, .scroll, .focus: return nil
        }
    }

    /// The last look at the keys, after everything that has to be waited for: the shortcuts and the layout as they are now.
    func refusalNow(of request: TaskGateRequest) -> TaskGateRefusal? {
        guard case .keys(let combos) = request.moment else { return nil }
        return refusal(of: combos, in: run.menu?.value ?? AppMenu())
    }

    private func refusal(atStartOf action: Action) async -> TaskGateRefusal? {
        switch action {
        case .open(let target):
            return run.app.isNamed(target) ? nil : .outsideApp
        case .click(let target, _, _, let modifiers):
            return await refusal(ofClickOn: target, holding: modifiers)
        case let .drag(from, to): // pressed and released on the same button, it is a click on it
            if let refusal = await refusal(ofClickOn: from) { return refusal }
            return await refusal(ofClickOn: to)
        case .set(let target, _):
            if let refusal = await refusal(ofClickOn: target) { return refusal } // when the field can't be focused otherwise
            return await refusal(of: [KeyCombo(modifiers: [.command], key: "a")]) // how it replaces the text
        case .type(let text):
            if await isMenuOpen() { return .unreadableItem }
            var keys: [KeyCombo] = []
            if text.contains(where: \.isNewline) { keys.append(KeyCombo(key: "return")) }
            if text.contains("\t") { keys.append(KeyCombo(key: "tab")) }
            if !keys.isEmpty, let refusal = await refusal(of: keys) { return refusal }
            return text.contains(" ") ? await refusal(ofPressing: "space") : nil
        case .key(let combos):
            return await refusal(of: combos)
        case .move, .scroll, .wait, .look, .say, .annotate, .clearAnnotations, .confirm, .done:
            return nil
        }
    }

    // MARK: Shortcuts

    private func refusal(of combos: [KeyCombo]) async -> TaskGateRefusal? {
        let menu = await readMenu(for: combos.first.flatMap(stroke))
        let pressing = combos.map(LiveKeyCheck.activatingKey)
        // It chooses the marked item, and nothing says which one that is.
        if pressing.contains(where: { $0 != nil }), await isMenuOpen() { return .unreadableItem }
        // What a later one presses shows only when it is its turn.
        if let key = pressing.first ?? nil, let refusal = await refusal(ofPressing: key) { return refusal }
        return refusal(of: combos, in: menu)
    }

    /// Without any waiting.
    private func refusal(of combos: [KeyCombo], in menu: AppMenu) -> TaskGateRefusal? {
        let shortcuts = system.shortcuts()
        for stroke in combos.compactMap(stroke) { // The executor refuses a key that isn't there.
            if let refusal = refusal(of: stroke, systemShortcuts: shortcuts) ?? refusal(of: stroke, in: menu, systemShortcuts: shortcuts) { return refusal }
        }
        return nil
    }

    private func stroke(_ combo: KeyCombo) -> KeyStroke? {
        system.keyCode(combo).map { KeyStroke(code: $0.code, modifiers: Set(combo.modifiers).union($0.addShift ? [.shift] : [])) }
    }

    private func readMenu(for key: KeyStroke?) async -> AppMenu {
        if let key, let menu = run.menu, menu.key == key { return menu.value }
        var menu = AppMenu()
        if let front = env.frontmostApp(), front.pid > 0, run.placePID == nil || front.pid == run.placePID,
           front.bundleID?.lowercased() == run.app.bundleID.lowercased() {
            menu = await system.menu(front.pid)
        }
        run.menu = (key, menu)
        return menu
    }

    /// Shortcuts that never pass, whatever the app does with them. Compared by the key that is pressed.
    private func refusal(of stroke: KeyStroke, systemShortcuts: Set<KeyStroke>?) -> TaskGateRefusal? {
        let held = stroke.modifiers
        func presses(_ keys: String...) -> Bool {
            keys.contains { system.keyCode(KeyCombo(modifiers: Array(held), key: $0))?.code == stroke.code }
        }
        if held.contains(.function) { return .systemShortcut }
        if held.contains(.command) {
            if presses("c", "x", "v") { return .clipboard }
            if presses("q", "tab") || held.contains(.option) && presses("escape") { return .systemShortcut }
            if held.isSubset(of: [.command, .option]), presses("h", "m") { return .systemShortcut }
            if held == [.command], presses("`") { return nil } // the app's next window, also when macOS has it in its list
        } else if held == [.control], presses("y") { // `KeyCombo.pastes`
            return .clipboard
        }
        if ownShortcuts().contains(stroke) { return .systemShortcut }
        guard let systemShortcuts else {
            let isFunctionKey = (1...20).contains { KeyCodes.keyCode(for: "f\($0)") == stroke.code }
            return held.isSubset(of: [.shift]) && !isFunctionKey ? nil : .systemShortcut
        }
        return systemShortcuts.contains(stroke) ? .systemShortcut : nil
    }

    /// A shortcut counts as the menu items it belongs to.
    private func refusal(of stroke: KeyStroke, in menu: AppMenu, systemShortcuts: Set<KeyStroke>?) -> TaskGateRefusal? {
        var isKnown = false, isWhole = menu.isWhole
        for item in menu.items {
            guard let shortcut = item.shortcut else { continue }
            guard let strokes = shortcut.strokes(system.keyCode) else { isWhole = false; continue }
            guard strokes.contains(stroke) else { continue }
            isKnown = true
            if let refusal = refusal(of: item, systemShortcuts: systemShortcuts) { return refusal }
        }
        guard !isKnown, !isWhole, !stroke.modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        let isAllowed = stroke.modifiers == [.command] && ["w", "`"].contains { self.stroke(KeyCombo(modifiers: [.command], key: $0)) == stroke }
        return isAllowed ? nil : .unknownShortcut
    }

    /// An item counts as what it says, what it does, the submenus it is in, and its shortcut.
    private func refusal(of item: AppMenu.Item, systemShortcuts: Set<KeyStroke>?) -> TaskGateRefusal? {
        for (depth, names) in (item.parents + [item.names]).enumerated() {
            guard names.contains(where: ControlChain.isReadable) else { return .unreadableItem }
            for name in names {
                if let refusal = refusal(ofName: name, role: "AXMenuItem", isSubmenu: depth < item.parents.count) { return refusal }
            }
        }
        if let action = item.action?.lowercased(), action == "copy:" || action == "cut:" || action.hasPrefix("paste") { return .clipboard }
        guard let shortcut = item.shortcut else { return nil }
        guard let strokes = shortcut.strokes(system.keyCode) else { return .unreadableItem }
        return strokes.lazy.compactMap { refusal(of: $0, systemShortcuts: systemShortcuts) }.first
    }

    // MARK: Clicks

    private static func clicked(by action: Action) -> Target? {
        switch action {
        case .click(let target, _, _, _), .set(let target, _): return target
        default: return nil
        }
    }

    private static func held(in action: Action) -> [KeyModifier] {
        if case .click(_, _, _, let modifiers) = action { return modifiers }
        return []
    }

    private func refusal(ofClickOn target: Target, holding modifiers: [KeyModifier] = []) async -> TaskGateRefusal? {
        guard let place = locate(target) else { return nil } // The executor says that it is gone.
        return await refusal(ofClickAt: place.point, named: place.element, holding: modifiers)
    }

    /// What the command has named, and what is really at the point.
    private func refusal(ofClickAt point: CGPoint, named: ResolvedElement? = nil, holding modifiers: [KeyModifier] = []) async -> TaskGateRefusal? {
        if let named {
            if ControlChain.buttonRoles.contains(named.info.role),
               let refusal = refusal(ofName: named.info.label, role: named.info.role) { return refusal }
            if let element = named.axElement {
                if let refusal = refusal(of: await system.controls(element, run.placePID), holding: modifiers) { return refusal }
            } else if ControlChain.menuItemRoles.contains(named.info.role) {
                return .unreadableItem
            }
        }
        let chain = await system.controlsAt(point, run.placePID)
        if chain?.end != .top, system.menuWindows().contains(where: { $0.contains(point) }) { return .unreadableItem }
        guard let chain else { return nil }
        return refusal(of: chain, holding: modifiers)
    }

    private func refusal(of chain: ControlChain, holding modifiers: [KeyModifier] = []) -> TaskGateRefusal? {
        guard chain.end != .unread else { return .unreadableItem }
        let items = chain.controls.filter { ControlChain.menuItemRoles.contains($0.role) }
        if !items.isEmpty || chain.controls.contains(where: { $0.role == "AXMenu" }) {
            // With a key held down an item may turn into another one, and one without its menu bar or window may have lost a submenu.
            guard let item = items.first, chain.end == .top, modifiers.isEmpty else { return .unreadableItem }
            func names(_ control: ControlChain.Control) -> [String] { control.names + control.texts }
            let whole = AppMenu.Item(names: names(item), parents: items.dropFirst().reversed().map(names), action: item.action, shortcut: item.shortcut)
            if let refusal = refusal(of: whole, systemShortcuts: system.shortcuts()) { return refusal }
        }
        for control in chain.controls {
            if control.subrole == "AXMinimizeButton" { return .outsideApp }
            guard ControlChain.buttonRoles.contains(control.role) else { continue }
            for name in control.names + control.texts {
                if let refusal = refusal(ofName: name, role: control.role) { return refusal }
            }
        }
        return nil
    }

    // MARK: Keys that press

    /// What Return or Space would press: the focused button, or the default one.
    private func refusal(ofPressing key: String) async -> TaskGateRefusal? {
        guard let target = await env.keyTarget(key) else { return nil } // The executor stops there.
        for info in LiveKeyCheck.pressed(key: key, target: target) {
            if info.role == "AXMenuItem" { return .unreadableItem }
            if let refusal = refusal(ofName: info.label, role: info.role) { return refusal }
        }
        if target.pressesDefault(key) {
            guard let element = target.defaultElement else { return .unreadableItem }
            if let refusal = refusal(of: await system.controls(element, run.placePID)) { return refusal }
        }
        guard target.focused != nil else { return nil }
        guard let element = await env.focusedField().element else { return .unreadableItem }
        return refusal(of: await system.controls(element, run.placePID))
    }

    private func isMenuOpen() async -> Bool { await system.isMenuOpen(in: run.placePID) }

    // MARK: Names

    private static let clipboardNames = [["kopiuj"], ["skopiuj"], ["copy"], ["wklej"], ["paste"]]
    private static let clipboardWords: Set<String> = ["clipboard", "schowek", "schowka", "schowkowi", "schowkiem", "schowku",
                                                      "schowki", "schowkow", "schowkom", "schowkami", "schowkach"]
    private static let cutNames = [["wytnij"], ["cut"]]
    private static let otherAppNames = [
        ["otworz", "w"], ["otworz", "za", "pomoca"], ["pokaz", "w", "finderze"], ["udostepnij"], ["uslugi"],
        ["open", "with"], ["open", "in"], ["show", "in", "finder"], ["reveal", "in", "finder"], ["share"], ["services"],
    ]
    private static let leavingNames: Set<String> = ["zakoncz", "ukryj", "minimalizuj", "quit", "hide", "minimize"]
    private static let allOfThem = [[], ["inne"], ["wszystkie"], ["others"], ["all"]]

    /// By how it begins, in whole words, whatever the case and the accents. The clipboard counts anywhere in it.
    private func refusal(ofName name: String, role: String, isSubmenu: Bool = false) -> TaskGateRefusal? {
        let words = RiskGate.words(name), isInMenu = ControlChain.menuItemRoles.contains(role)
        func begins(_ phrases: [[String]]) -> Bool { phrases.contains { words.starts(with: $0) } }
        if begins(Self.clipboardNames) || isInMenu && begins(Self.cutNames)
            || !Self.clipboardWords.isDisjoint(with: words) { return .clipboard }
        if begins(Self.otherAppNames), isSubmenu || !Self.isPublication(name, role: role) { return .outsideApp }
        if isInMenu, let first = words.first, Self.leavingNames.contains(first) {
            let rest = Array(words.dropFirst())
            if (Self.allOfThem + ([run.app.name] + run.app.otherNames).map(RiskGate.words)).contains(rest) { return .outsideApp }
        }
        return nil
    }

    /// "Udostępnij post" publishes. Gate 3 knows it by the same rule and by the same names, a hint included, and ends the task there.
    private static func isPublication(_ name: String, role: String) -> Bool { RiskGate.operation(ofControl: name, role: role) == .publish }
}

// MARK: - The Mac

extension TaskCommandGate.System {
    @MainActor static let live = Self(
        menu: { await ActuationAX.menu(of: $0) },
        controls: { await ActuationAX.controls(from: $0, app: $1) },
        controlsAt: { await ActuationAX.controls(at: $0, app: $1) },
        shortcuts: {
            var list: Unmanaged<CFArray>?
            guard CopySymbolicHotKeys(&list) == noErr, let list = list?.takeRetainedValue() as NSArray? as? [[String: Any]], !list.isEmpty else { return nil }
            return TaskCommandGate.shortcuts(in: list)
        },
        keyCode: { combo in
            ActuationKeyboardLayout.shared.refreshIfNeeded()
            return ActuationKeyboardLayout.shared.keyCode(for: combo)
        },
        menuWindows: {
            let level = Int(CGWindowLevelForKey(.popUpMenuWindow)), own = ProcessInfo.processInfo.processIdentifier
            return ScreenWindow.all().filter { $0.layer == level && $0.alpha > 0 && $0.pid != own }.map(\.frame)
        }
    )
}

extension TaskCommandGate {
    /// The shortcuts that are on in the answer of `CopySymbolicHotKeys`. The names are those of `CarbonEvents.h`.
    static func shortcuts(in list: [[String: Any]]) -> Set<KeyStroke> {
        var result: Set<KeyStroke> = []
        for entry in list {
            guard entry["kHISymbolicHotKeyEnabled"] as? Bool == true, let code = entry["kHISymbolicHotKeyCode"] as? Int, (0..<0xFFFF).contains(code),
                  let flags = entry["kHISymbolicHotKeyModifiers"] as? Int else { continue }
            var modifiers: Set<KeyModifier> = []
            if flags & cmdKey != 0 { modifiers.insert(.command) }
            if flags & shiftKey != 0 { modifiers.insert(.shift) }
            if flags & optionKey != 0 { modifiers.insert(.option) }
            if flags & controlKey != 0 { modifiers.insert(.control) }
            // Arrows and F keys carry the flag of fn by themselves.
            if flags & Int(kEventKeyModifierFnMask) != 0, !keysWithFn.contains(CGKeyCode(code)) { modifiers.insert(.function) }
            result.insert(KeyStroke(code: CGKeyCode(code), modifiers: modifiers))
        }
        return result
    }

    private static let keysWithFn = Set((["left", "right", "up", "down", "home", "end", "pageup", "pagedown", "forwarddelete", "help"]
        + (1...20).map { "f\($0)" }).compactMap(KeyCodes.keyCode))
}
