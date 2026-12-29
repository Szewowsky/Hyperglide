import ApplicationServices
import GlideCore

/// A key with its modifiers as the event carries them: the physical key, whatever the layout calls it.
struct KeyStroke: Hashable {
    let code: CGKeyCode
    let modifiers: Set<KeyModifier>

    init(code: CGKeyCode, modifiers: Set<KeyModifier>) {
        self.code = code == 76 ? 36 : code // Enter on the keypad does what Return does.
        self.modifiers = modifiers
    }

    init(_ combo: HotKeyCombo) {
        var held: Set<KeyModifier> = []
        if combo.modifiers.contains(.command) { held.insert(.command) }
        if combo.modifiers.contains(.shift) { held.insert(.shift) }
        if combo.modifiers.contains(.option) { held.insert(.option) }
        if combo.modifiers.contains(.control) { held.insert(.control) }
        self.init(code: CGKeyCode(truncatingIfNeeded: combo.keyCode), modifiers: held)
    }
}

/// The menus of an app as macOS reports them: every item, also in submenus and the ones that show only while ⌥ or ⇧ is held.
struct AppMenu: Equatable {
    struct Item: Equatable {
        /// What it says: its title and description, or else the text in it. Empty when it can't be told.
        var names: [String]
        /// The items its submenu hangs from, the outermost first. Whoever chooses this one has chosen them, too.
        var parents: [[String]] = []
        /// What it does, when the app says so ("copy:").
        var action: String?
        var shortcut: Shortcut?
    }

    /// As in the attributes `AXMenuItemCmd…`: a character or a key that has none, and modifiers in which 0 is ⌘ alone.
    struct Shortcut: Equatable {
        var character: String?
        var virtualKey: Int?
        var glyph: Int?
        var modifiers = 0
    }

    var items: [Item] = []
    /// Everything was read. An empty answer is none.
    var isWhole = false
}

/// What a click on an element sets off: the element and everything it is in, the innermost first.
struct ControlChain: Equatable {
    static let menuItemRoles: Set<String> = [kAXMenuItemRole, kAXMenuBarItemRole]
    static let buttonRoles = RiskGate.committingRoles.subtracting(menuItemRoles).union([kAXPopUpButtonRole])

    static func isReadable(_ name: String) -> Bool {
        name.unicodeScalars.contains { ![.format, .control, .privateUse, .spaceSeparator, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    struct Control: Equatable {
        var role: String
        var subrole: String?
        /// Title and description, plus hints for the button that gets the click.
        var names: [String] = []
        /// What is written in a button or menu item without a title or description.
        var texts: [String] = []
        var action: String?
        var shortcut: AppMenu.Shortcut?
    }

    enum End {
        /// A window, a page or the menu bar: nothing around it counts.
        case top
        /// The app names nothing around the last one, which is no window. It may have been left out.
        case loose
        /// The app didn't answer.
        case unread
    }

    var controls: [Control] = []
    var end = End.top
    /// What was found at a point, to tell whose it is. Nil for a chain that starts at a known element.
    var hit: LiveKeyCheck.ElementHandle?
    /// Set only when it starts with the Calculator's AC (`CalculatorReset`), in the app's main window, an ordinary one without a sheet.
    var allClear: AllClear?

    struct AllClear: Equatable {
        var name: String
        var window: LiveKeyCheck.ElementHandle
    }
}

extension AppMenu.Shortcut {
    /// The keys that call the item on a layout, nil when that can't be told. A character that needs ⇧ counts with and without it:
    /// "⌘+" is often called with ⌘=.
    @MainActor
    func strokes(_ keyCode: @MainActor (KeyCombo) -> (code: CGKeyCode, addShift: Bool)?) -> Set<KeyStroke>? {
        var held: Set<KeyModifier> = modifiers & 8 == 0 ? [.command] : []
        if modifiers & 1 != 0 { held.insert(.shift) }
        if modifiers & 2 != 0 { held.insert(.option) }
        if modifiers & 4 != 0 { held.insert(.control) }
        if modifiers >= 16 { held.insert(.function) } // The header knows no more; newer shortcuts have the globe key.
        var result: Set<KeyStroke> = []
        let named = character.flatMap { Self.keys[$0] } ?? glyph.flatMap { Self.glyphs[$0] } ?? []
        for name in named { KeyCodes.keyCode(for: name).map { _ = result.insert(KeyStroke(code: $0, modifiers: held)) } }
        if let virtualKey, virtualKey > 0 { result.insert(KeyStroke(code: CGKeyCode(truncatingIfNeeded: virtualKey), modifiers: held)) }
        if named.isEmpty, let character, let key = keyCode(KeyCombo(modifiers: Array(held), key: character.lowercased())) {
            result.insert(KeyStroke(code: key.code, modifiers: held))
            if key.addShift { result.insert(KeyStroke(code: key.code, modifiers: held.union([.shift]))) }
        }
        return result.isEmpty ? nil : result
    }

    /// The keys without a character of their own, as `NSMenuItem.keyEquivalent` has them. 0x7F stands for either Delete.
    private static let keys: [String: [String]] = {
        var keys = ["\u{3}": ["return"], "\r": ["return"], "\n": ["return"], "\t": ["tab"], "\u{19}": ["tab"], "\u{1B}": ["escape"], " ": ["space"],
                    "\u{8}": ["delete"], "\u{7F}": ["delete", "forwarddelete"], "\u{F728}": ["forwarddelete"],
                    "\u{F700}": ["up"], "\u{F701}": ["down"], "\u{F702}": ["left"], "\u{F703}": ["right"],
                    "\u{F729}": ["home"], "\u{F72B}": ["end"], "\u{F72C}": ["pageup"], "\u{F72D}": ["pagedown"], "\u{F746}": ["help"]]
        for (sign, key) in KeyCodes.aliases where sign.count == 1 && !sign.unicodeScalars.allSatisfy(\.isASCII) { keys[sign] = [key] } // "⌫", "↩"
        for n in 1...20 { keys[String(UnicodeScalar(0xF703 + UInt32(n))!)] = ["f\(n)"] }
        return keys
    }()

    /// The key signs of `Menus.h` (`kMenu…Glyph`).
    private static let glyphs: [Int: [String]] = {
        var glyphs = [0x02: ["tab"], 0x03: ["tab"], 0x04: ["return"], 0x09: ["space"], 0x0A: ["forwarddelete"], 0x0B: ["return"], 0x0C: ["return"],
                      0x0D: ["return"], 0x10: ["down"], 0x17: ["delete"], 0x18: ["left"], 0x19: ["up"], 0x1A: ["right"], 0x1B: ["escape"],
                      0x62: ["pageup"], 0x64: ["left"], 0x65: ["right"], 0x66: ["home"], 0x67: ["help"], 0x68: ["up"], 0x69: ["end"],
                      0x6A: ["down"], 0x6B: ["pagedown"]]
        for n in 1...12 { glyphs[0x6E + n] = ["f\(n)"] }
        for n in 13...15 { glyphs[0x7A + n] = ["f\(n)"] }
        for n in 16...19 { glyphs[0x7F + n] = ["f\(n)"] }
        return glyphs
    }()
}

// MARK: - Reading

extension ActuationAX {
    /// For all menus of an app, and for one chain. What isn't read by then counts as unread.
    private static let menuBudget: UInt64 = 400_000_000
    private static let menuTimeout: Float = 0.1
    private static let maxMenuDepth = 12
    private static let maxContentReads = 40
    private static let chainTops: Set<String> = [kAXMenuBarRole, kAXWindowRole, kAXApplicationRole, "AXWebArea"]
    private static let namedByContent = ControlChain.buttonRoles.union(ControlChain.menuItemRoles)

    private static func budget() -> () -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + menuBudget
        return { DispatchTime.now().uptimeNanoseconds >= deadline }
    }

    @MainActor
    static func menu(of pid: pid_t) async -> AppMenu {
        await Task.detached(priority: .userInitiated) {
            readMenu(of: AXUIElementCreateApplication(pid), using: .live(timeout: menuTimeout), isSpent: budget())
        }.value
    }

    @MainActor
    static func controls(from element: AXUIElement, app: pid_t?) async -> ControlChain {
        nonisolated(unsafe) let element = element
        return await Task.detached(priority: .userInitiated) {
            readControls(from: element, app: app, using: .live(timeout: queryTimeout), isSpent: budget())
        }.value
    }

    /// Nil when nothing says what is there. Under one of Hyperglide's own windows, `app` is asked.
    @MainActor
    static func controls(at point: CGPoint, app: pid_t?) async -> ControlChain? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> ControlChain? in
            let isSpent = budget()
            var hit: AXUIElement?
            func ask(_ root: AXUIElement) -> AXError {
                hit = nil
                guard !isSpent() else { return .cannotComplete }
                AXUIElementSetMessagingTimeout(root, queryTimeout)
                return AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit)
            }
            var answer = ask(AXUIElementCreateSystemWide())
            guard !isSpent() else { return ControlChain(end: .unread) }
            if answer == .success, let found = hit, pid(of: found) == ownPID {
                guard let app, app > 0, app != ownPID else { return ControlChain(end: .unread) }
                answer = ask(AXUIElementCreateApplication(app))
            }
            guard let hit, answer == .success else { return controlsWithoutHit(answer) }
            var chain = readControls(from: hit, app: app, using: .live(timeout: queryTimeout), isSpent: isSpent)
            chain.hit = .init(hit)
            return chain
        }.value
    }

    static func controlsWithoutHit(_ status: AXError) -> ControlChain? {
        [.success, .noValue].contains(status) ? nil : ControlChain(end: .unread)
    }

    /// Every element in the menu bar is looked into, whatever it is: an item may be in a container nobody has heard of.
    static func readMenu(of app: AXUIElement, using reader: FieldReader, isSpent: () -> Bool) -> AppMenu {
        let read = reader.asking(only: [reader.process(app)])
        guard !isSpent(), let bar = axElement(read.value(app, kAXMenuBarAttribute).value) else { return AppMenu() }
        var menu = AppMenu(isWhole: true)
        var waiting: [(element: AXUIElement, parents: [[String]])] = [(bar, [])]
        while let (element, parents) = waiting.popLast() {
            guard !isSpent() else { menu.isWhole = false; break }
            guard parents.count < maxMenuDepth, let node = controlNode(element, readingMenu: true, using: read, isSpent: isSpent) else {
                menu.isWhole = false
                continue
            }
            var below = parents
            let names = node.control.names + node.control.texts
            if node.control.role == kAXMenuItemRole {
                menu.items.append(.init(names: names, parents: parents, action: node.control.action, shortcut: node.control.shortcut))
            }
            if ControlChain.menuItemRoles.contains(node.control.role) { below.append(names) }
            // Nobody has filled it, or nobody says what is in it.
            if node.children.isEmpty, [kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuRole].contains(node.control.role) { menu.isWhole = false }
            waiting += node.children.map { ($0, below) }
        }
        return menu
    }

    /// Only `element`'s own app is read, and `app`, whose window a file panel is in. A name from anybody else in the chain leaves it unread.
    static func readControls(from element: AXUIElement, app: pid_t? = nil, using reader: FieldReader, isSpent: () -> Bool) -> ControlChain {
        let read = reader.asking(only: [reader.process(element), app])
        var chain = ControlChain()
        var labels: [[AnyObject]] = []
        var foundButton = false
        var next: AXUIElement? = element
        while let element = next {
            guard !isSpent(), let node = controlNode(element, titlesOnly: foundButton, using: read, isSpent: isSpent) else {
                chain.end = .unread
                return chain
            }
            if chainTops.contains(node.control.role) {
                if let name = CalculatorReset.name(of: chain.controls, labels: labels), isMainWindow(element, node.control, using: read, isSpent: isSpent) {
                    chain.allClear = .init(name: name, window: .init(element))
                }
                return chain
            }
            // The first named button gets the click. Above it only the buttons' own titles count.
            if ControlChain.buttonRoles.contains(node.control.role), !node.control.names.isEmpty || !node.control.texts.isEmpty {
                foundButton = true
            }
            chain.controls.append(node.control)
            labels.append(node.labels)
            next = node.parent
        }
        chain.end = .loose
        return chain
    }

    /// An ordinary main window with nothing open on it. False when any of it couldn't be read.
    private static func isMainWindow(_ window: AXUIElement, _ control: ControlChain.Control, using read: FieldReader, isSpent: () -> Bool) -> Bool {
        guard control.role == kAXWindowRole, control.subrole == kAXStandardWindowSubrole, !isSpent(),
              let list = values(window, [kAXMainAttribute, kAXModalAttribute, kAXChildrenAttribute], using: read),
              list[0] as? Bool == true, list[1] === kCFBooleanFalse,
              let children = childElements(list[2]), !children.isEmpty else { return false }
        return children.allSatisfy { child in
            guard !isSpent(), let kind = values(child, [kAXRoleAttribute, kAXSubroleAttribute], using: read), let role = kind[0] as? String,
                  kind[1] is String || isNothing(kind[1]) else { return false }
            return ElementLayers.layer(role: role, subrole: kind[1] as? String) == nil
        }
    }

    private static let controlAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute,
        axIdentifierAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute, kAXMenuItemCmdGlyphAttribute,
        kAXMenuItemCmdModifiersAttribute, kAXParentAttribute,
    ]

    /// Nil when it couldn't be read, its parent or the name of a button included.
    private static func controlNode(_ element: AXUIElement, readingMenu: Bool = false, titlesOnly: Bool = false, using read: FieldReader,
                                    isSpent: () -> Bool)
        -> (control: ControlChain.Control, labels: [AnyObject], parent: AXUIElement?, children: [AXUIElement])? {
        let attributes = titlesOnly ? controlAttributes : controlAttributes + [kAXChildrenAttribute]
        guard let list = values(element, attributes, using: read), let role = list[0] as? String,
              list[1] is String || isNothing(list[1]) else { return nil }
        let parent = axElement(list[11])
        guard parent != nil || isNothing(list[11]) else { return nil }
        var control = ControlChain.Control(role: role, subrole: list[1] as? String, names: texts(list[2...3]), action: list[6] as? String)
        // A field can fail to describe itself (Notes) without hiding the button around it.
        guard readingMenu || namedByContent.contains(role) else { return (control, Array(list[2...5]), parent, []) }
        guard !list.contains(where: isFatalAXError), let children = titlesOnly ? [] : childElements(list[12]) else { return nil }
        if !titlesOnly, control.names.isEmpty, namedByContent.contains(role) {
            guard let content = content(of: children, using: read, isSpent: isSpent) else { return nil }
            control.texts = content
        }
        if !titlesOnly, control.names.isEmpty || (!readingMenu && ControlChain.buttonRoles.contains(role)) {
            control.names += texts(list[4...5])
        }
        let character = (list[7] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let virtualKey = (list[8] as? Int).flatMap { $0 > 0 ? $0 : nil }, glyph = (list[9] as? Int).flatMap { $0 > 0 ? $0 : nil }
        if character != nil || virtualKey != nil || glyph != nil {
            control.shortcut = .init(character: character, virtualKey: virtualKey, glyph: glyph, modifiers: list[10] as? Int ?? 0)
        }
        return (control, Array(list[2...5]), parent, children)
    }

    /// Every text in an element, however deep. A button in it has a name of its own, which counts here only when there is no other.
    /// Nil when any of it couldn't be read, or when there is too much in it.
    private static func content(of first: [AXUIElement], using read: FieldReader, isSpent: () -> Bool) -> [String]? {
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute]
        var waiting = first.map { (element: $0, isInButton: false) }
        var own: [String] = [], ofButtons: [String] = [], reads = 0
        while reads < waiting.count {
            let (child, isInside) = waiting[reads]
            guard waiting.count <= maxContentReads, !isSpent(), let list = values(child, attributes, using: read),
                  !list.contains(where: isFatalAXError), let role = list[0] as? String else { return nil }
            reads += 1
            if role == kAXMenuRole { continue } // what it opens
            let isInButton = isInside || namedByContent.contains(role)
            if isInButton { ofButtons += texts(list[1...3]) } else { own += texts(list[1...3]) }
            guard let below = childElements(list[4]) else { return nil }
            waiting += below.map { ($0, isInButton) }
        }
        return own.isEmpty ? ofButtons : own
    }

    /// Nil when they couldn't be read, any of them included.
    static func childElements(_ value: AnyObject) -> [AXUIElement]? {
        guard let list = value as? [AnyObject] else { return isNothing(value) ? [] : nil }
        let children = list.compactMap(axElement)
        return children.count == list.count ? children : nil
    }

    private static func values(_ element: AXUIElement, _ attributes: [String], using read: FieldReader) -> [AnyObject]? {
        let answer = read.values(element, attributes)
        guard answer.status == .success, answer.values.count == attributes.count else { return nil }
        return answer.values
    }

    private static func texts(_ values: ArraySlice<AnyObject>) -> [String] {
        values.compactMap { $0 as? String }.filter(ControlChain.isReadable)
    }

    /// The app says that there is none. Any other answer than a value leaves it open.
    static func isNothing(_ value: AnyObject) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        var error = AXError.success
        return AXValueGetValue(value as! AXValue, .axError, &error) && [.noValue, .attributeUnsupported].contains(error)
    }
}
