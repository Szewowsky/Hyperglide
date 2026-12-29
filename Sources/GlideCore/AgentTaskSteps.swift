import Foundation

/// One thing done in a task from an agent, as the card tells it. It holds what was done and the name of what it was done to, never
/// what was typed. The words come only when the card asks, in the language Hyperglide has then.
struct AgentTaskCardStep: Sendable, Equatable {
    enum Object: Sendable, Equatable {
        /// A button, a menu item or an item of a list.
        case named(String)
        case listItem, textField, element
    }

    enum What: Sendable, Equatable {
        case click(ActionStepKind, Object)
        /// nil: only characters, which the card never shows.
        case keys(String?)
        case scroll(String)
        /// The task's app by its name; nil: something else.
        case open(String?)
        case type, move, drag, wait
        /// Begun, and nobody knows how much of it was done. Only the kind: no name, no number, no keys, because the rest may never
        /// have gone out.
        case tried(Kind)
    }

    enum Kind: String, Sendable { case click, keys, scroll, open, type, move, drag, wait }

    let what: What

    private init(_ what: What) { self.what = what }

    /// The same step when it stopped halfway, or when macOS didn't say whether it worked.
    var tried: AgentTaskCardStep {
        let kind: Kind = switch what {
        case .click: .click
        case .keys: .keys
        case .scroll: .scroll
        case .open: .open
        case .type: .type
        case .move: .move
        case .drag: .drag
        case .wait: .wait
        case .tried(let kind): kind
        }
        return AgentTaskCardStep(.tried(kind))
    }

    /// In characters.
    static let textLimit = 120
    private static let keyPrefix = "task.step."

    /// nil for what is no step: words for the user, drawings and the ways to end a task. `typed` nil: nobody knows what was typed.
    init?(_ action: Action, element: UIElementInfo?, app: TaskApp, typed: [String]?) {
        switch action {
        case let .click(_, button, count, _):
            let kind: ActionStepKind = switch button {
            case .right: .rightClick
            case .middle: .middleClick
            case .left: count == 2 ? .doubleClick : count > 2 ? .tripleClick : .click
            }
            what = .click(kind, Self.object(element, typed: typed))
        case .type, .set: what = .type
        case .key(let combos):
            // One by one: the names of the shown ones, and nothing about the characters between them.
            let shown = combos.filter { !$0.typesCharacter }.compactMap { ActionStepSanitizer.sanitizeKeys([$0]) }
            what = .keys(shown.isEmpty ? nil : ObservationFormatter.clean(shown.joined(separator: ", "), max: 80))
        case let .scroll(_, dx, dy): what = .scroll(dy > 0 ? "down" : dy < 0 ? "up" : dx < 0 ? "left" : "right")
        case .open(let target): what = .open(app.isNamed(target) ? app.name : nil)
        case .move: what = .move
        case .drag: what = .drag
        case .wait: what = .wait
        case .look, .say, .annotate, .clearAnnotations, .confirm, .done: return nil
        }
    }

    /// Hyperglide itself opened the task's app.
    init(opened app: TaskApp) { what = .open(app.name) }

    private static func object(_ element: UIElementInfo?, typed: [String]?) -> Object {
        guard let element else { return .element }
        if element.isTextInput { return .textField }
        if let typed, let name = ActionStepSanitizer.nameForCard(element, typed: typed) { return .named(name) }
        return ActionStepSanitizer.isListItem(element) ? .listItem : .element
    }

    func text(in language: ResolvedInterfaceLanguage) -> String {
        func tr(_ key: String) -> String { L10n.tr(Self.keyPrefix + key, language: language) }
        func format(_ key: String, _ value: String) -> String { L10n.format(Self.keyPrefix + key, language: language, value) }
        let text: String
        switch what {
        case let .click(kind, object):
            let name: String = switch object {
            case .named(let name): format("named", name)
            case .listItem: tr("list_item")
            case .textField: tr("text_field")
            case .element: tr("element")
            }
            text = format(kind.rawValue, name)
        case .keys(let keys): text = keys.map { format("keys", $0) } ?? tr("keys.hidden")
        case .scroll(let direction): text = tr("scroll.\(direction)")
        case .open(let app): text = app.map { format("open", ObservationFormatter.clean($0, max: 80)) } ?? tr("open.other")
        case .type: text = tr("type")
        case .move: text = tr("move")
        case .drag: text = tr("drag")
        case .wait: text = tr("wait")
        case .tried(let kind): text = tr("tried.\(kind.rawValue)")
        }
        return ObservationFormatter.clean(text, max: Self.textLimit)
    }
}

extension AgentTask {
    /// How many of the last ones the card shows.
    static let stepLimit = ActionStepLog.maxEntries

    /// `action` is about to be done to something on `screen`. It becomes a step only once the executor says that it was done.
    mutating func willDo(_ action: Action, on screen: ScreenObservation?) {
        guard isRunning else { return }
        var element: UIElementInfo?
        if case .click(.element(let id), _, _, _) = action {
            element = screen?.elements.first { $0.id == id }
        }
        next = AgentTaskCardStep(action, element: element, app: app, typed: typedUnknown ? nil : typed)
        note(typedIn: action, element: element)
    }

    /// Refused and failed before anything went out is no step. Of what stopped halfway only the kind is told.
    mutating func didDo(_ record: ActionStepRecord) {
        defer { next = nil }
        guard isRunning, let next else { return }
        switch record.outcome {
        case .succeeded: add(next)
        case .unknown: add(next.tried)
        case .failed, .notExecuted: break
        }
    }

    mutating func didOpenApp() {
        guard isRunning else { return }
        add(AgentTaskCardStep(opened: app))
    }

    private mutating func add(_ step: AgentTaskCardStep) {
        steps.append(step)
        if steps.count > Self.stepLimit { steps.removeFirst(steps.count - Self.stepLimit) }
    }

    /// An app may show it again: as the title of the note, or as a suggestion.
    private mutating func note(typedIn action: Action, element: UIElementInfo?) {
        guard !typedUnknown else { return }
        switch action {
        case .type(let text), .set(_, let text):
            if clickedAfterTyping || Self.pressesKeys(text) { typedUnknown = true }
            else if !text.isEmpty { typed.append(text) }
        case .key(let combos):
            typedUnknown = combos.contains { $0.makesTextUnknown(afterTyping: !typed.isEmpty) }
        case .click where !typed.isEmpty:
            // A click can edit the text itself (Undo) or move the caret through a child of an editor.
            clickedAfterTyping = true
            typedUnknown = element.map(ActionStepSanitizer.isListItem) != true
        case .drag:
            typedUnknown = !typed.isEmpty
        default: return
        }
        if typedUnknown { typed = [] }
    }

    /// Whether `text` does more than put in characters: the executor presses Tab for `\t`, so the rest goes to another field, and an app may
    /// take the other control characters and those of the arrows and Forward Delete (U+F700-F747) as keys. Line breaks only part the lines.
    private static func pressesKeys(_ text: String) -> Bool {
        text.contains("\t") || RiskGate.hasControlCharacters(text) || text.unicodeScalars.contains { (0xF700...0xF747).contains($0.value) }
    }
}

private extension KeyCombo {
    /// Even a letter may fall back to a physical key. After moving the caret, the next insertion needn't be at the end.
    func makesTextUnknown(afterTyping: Bool) -> Bool {
        if entersText || key == "delete" || key == "forwarddelete" { return true }
        if modifiers.contains(.control), ["d", "h", "i", "j", "k", "m", "o", "t", "u", "w"].contains(key) { return true }
        guard afterTyping else { return false }
        if focusMovingKey != nil || ["left", "right", "up", "down", "home", "end", "pageup", "pagedown"].contains(key) { return true }
        if modifiers.contains(.control), ["a", "b", "e", "f", "n", "p", "v"].contains(key) { return true }
        return modifiers.contains(.command) && ["a", "g", "l", "x", "y", "z"].contains(key)
    }
}

extension ActionStepSanitizer {
    static func isListItem(_ element: UIElementInfo) -> Bool { ["AXRow", "AXOutlineRow", "AXCell"].contains(element.role) }

    /// The name of a button, a menu item or an item of a list, for the card. nil when there is none to show: a field, other content,
    /// a secret, what the model typed, and any name with an address or a path in it.
    static func nameForCard(_ element: UIElementInfo, typed: [String]) -> String? {
        let isListItem = isListItem(element)
        // The rules for the label of a button, also for an item of a list. The log for a successor leaves the latter out.
        let shown = elementTarget(role: isListItem ? "AXButton" : element.role, subrole: element.subrole, label: element.label,
                                  value: isListItem ? nil : element.value, isSecure: element.isSecure,
                                  knownValues: typed.flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) })
        guard !shown.isGeneric, !shown.isField, let name = shown.text, !holdsAddressOrPath(element.label),
              !holdsPart(of: typed, in: element.label) else { return nil }
        return name
    }

    /// Whether `label` repeats any part of what was typed: a word, or a piece of one. An app shows a note by its first words, cuts them
    /// short and puts a date behind them, so neither text has to contain the other.
    static func holdsPart(of typed: [String], in label: String) -> Bool {
        guard !typed.isEmpty else { return false }
        // Also as one text: the model may type a word in pieces, or letter by letter.
        let whole = typed.joined(), written = Set((typed + [whole]).flatMap(words)), shown = words(label)
        // The same without what stands between: an app groups a number its own way, and spells a code with dashes.
        let letters = words(whole).joined(), digits = letters.filter(\.isNumber)
        if sharesRun(of: 3, shown.joined().filter(\.isNumber), digits) || sharesRun(of: 4, shown.joined(), letters) { return true }
        if holdsWhole(of: typed, in: shown) { return true }
        return shown.contains { word in
            let isDense = word.unicodeScalars.contains(where: hasNoSpaces)
            if written.contains(word), word.count >= 3 || isDense { return true }
            // A number may be cut off anywhere, a word after its first letters.
            if word.contains(where: \.isNumber), written.contains(where: { $0.contains(word) || $0.contains(where: \.isNumber) && word.contains($0) }) { return true }
            if word.count == 3, written.contains(where: { $0.hasPrefix(word) }) { return true }
            // Long enough to be the same word in another form ("Projekt", "projektu"), short enough for one that was cut off.
            let length = isDense ? 2 : 4
            return written.contains { sharesRun(of: length, word, $0) }
        }
    }

    /// Whether whole words of `label` are all of a line that was typed, also in several pieces. For what is too short for `sharesRun`:
    /// three characters anywhere in the label, one or two only as the whole of it, since those are ordinary words as well.
    private static func holdsWhole(of typed: [String], in label: [String]) -> Bool {
        let length = min(3, label.reduce(0) { $0 + $1.count })
        guard length > 0 else { return false }
        let lines = typed.flatMap { $0.split(whereSeparator: \.isNewline) }.map { words(String($0)).joined() }
        return !runs(of: length, in: label).isDisjoint(with: runs(of: length, in: lines))
    }

    /// Pieces that follow each other and have exactly `length` characters together.
    private static func runs(of length: Int, in pieces: [String]) -> Set<String> {
        let pieces = pieces.filter { !$0.isEmpty }
        return Set(pieces.indices.compactMap { start in
            var run = ""
            for piece in pieces[start...] {
                run += piece
                if run.count >= length { break }
            }
            return run.count == length ? run : nil
        })
    }

    private static func sharesRun(of length: Int, _ one: String, _ other: String) -> Bool {
        let letters = Array(one)
        guard letters.count >= length, other.count >= length else { return false }
        return (0...(letters.count - length)).contains { other.contains(String(letters[$0..<($0 + length)])) }
    }

    /// Letters and digits only, the same whatever the case, the accents and the width.
    private static func words(_ text: String) -> [String] {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !SkillDocument.isInvisibleOrControl($0) || $0.properties.isWhitespace }))
            .precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "ł", with: "l")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Scripts that write words together: Thai to Burmese, Khmer, Chinese and Japanese, Korean.
    private static func hasNoSpaces(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x109F, 0x1780...0x17FF, 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0x20000...0x3FFFF: return true
        default: return false
        }
    }

    /// Anywhere in the text. Rather too often than too seldom: a step without a name is still a step.
    static func holdsAddressOrPath(_ label: String) -> Bool {
        // Without invisible characters, and with the wide forms of `/`, `.` and `:` as the usual ones.
        let text = ObservationFormatter.clean(label, max: .max).precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "[\u{2236}\u{A789}]", with: ":", options: .regularExpression)
        if text.unicodeScalars.contains(where: { ["/", "\\", "@", "\u{2044}", "\u{2215}", "\u{29F8}"].contains($0) }) { return true }
        return text.range(of: addressPattern, options: .regularExpression) != nil
    }

    /// `example.com`, `192.168.1.1`, `localhost`, `scheme:something`, and IPv6: `::1`, or more colons than a time of day has.
    private static let addressPattern = #"[\p{L}\p{N}][.\u3002][\p{L}][\p{L}\p{N}-]+|\b\d{1,3}([.\u3002]\d{1,3}){3}\b|::|\b([0-9a-f]{1,4}:){3,}[0-9a-f]|\blocalhost\b|\b[a-z][a-z0-9+.-]*:[^\s]"#
}
