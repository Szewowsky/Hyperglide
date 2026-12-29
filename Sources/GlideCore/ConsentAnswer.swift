import Foundation

/// How a question before an action may be approved: what its button says and whether Return may press it.
///
/// The name says what will really happen, judged from the live screen and never from words the model wrote. In doubt it is
/// Continue. Whether Return counts is a rule of its own, whatever the button says: no deletion or payment, no answer to a
/// warning, nothing that runs or pastes in a terminal and no dangerous command goes out on a reflex.
public struct ConsentAnswer: Sendable, Equatable {
    public enum Button: String, Sendable, Equatable, CaseIterable {
        case send, publish, delete, pay, open, paste, record
        /// Continue.
        case proceed

        public var localizationKey: String { self == .proceed ? "bar.confirm.continue" : "bar.confirm.\(rawValue)" }
    }

    public let button: Button
    /// False: only a click, or Space on the button itself. Always false for a button called Delete or Pay.
    public let allowsReturn: Bool

    public init(button: Button = .proceed, allowsReturn: Bool = true) {
        self.button = button
        self.allowsReturn = allowsReturn && button != .delete && button != .pay
    }

    public static let plain = ConsentAnswer()
    /// An app, an address or a document. A file that runs code is `opening(runsCode:)`.
    public static let open = ConsentAnswer(button: .open)
    public static func opening(runsCode: Bool) -> ConsentAnswer { runsCode ? ConsentAnswer(allowsReturn: false) : .open }
    public static let trash = ConsentAnswer(button: .delete, allowsReturn: false)

    // MARK: Actions

    /// A click on `element`, or a drag that ends on it. Nil when it isn't known for sure what is there.
    /// `isPlain`: the left button without modifiers.
    public static func pressing(_ element: UIElementInfo?, operation: ConsentOperation, isPlain: Bool = true,
                                snapshot: ConsentSnapshot) -> ConsentAnswer {
        var name = Button.proceed
        var allowsReturn = !neverByReturn.contains(operation)
        let seen = snapshot.target.elementLabel ?? ""
        if let element {
            // The question itself describes the button, too. When that is another one, neither name is sure.
            if isPlain, let named = button(for: element), named.matches(operation), seen.isEmpty || button(forLabel: seen) == named {
                name = named
            }
            if deletesOrPays(element) { allowsReturn = false }
        }
        // Nothing tells a warning from any other dialog reliably, so no button of one is pressed by Return.
        let role = element?.role ?? snapshot.target.elementRole
        if role.map(RiskGate.committingRoles.contains) == true, snapshot.isInDialog || deletesOrPays(label: seen) { allowsReturn = false }
        return ConsentAnswer(button: name, allowsReturn: allowsReturn)
    }

    /// One key. `target` is what a Return or Space would press (`LiveKeyCheck`), nil for other keys. `runsCommand`: it ends a
    /// text with a dangerous command (or an uncertain line with a command word). `isTerminalField`: the focused field itself is
    /// recognized as an embedded terminal (`FieldPaste.isTerminalField`). `lineText`: the full composed line when known.
    public static func key(_ combo: KeyCombo, target: LiveKeyCheck.Target?, bundleID: String?, appName: String?,
                           inBrowserChat: Bool, runsCommand: Bool = false, isTerminalField: Bool = false,
                           lineText: String? = nil, snapshot: ConsentSnapshot) -> ConsentAnswer {
        let operation = RiskGate.riskyShortcutOperation(combo, bundleID: bundleID, appName: appName, inBrowserChat: inBrowserChat)
        let modifiers = Set(combo.modifiers)
        let isTerminalLine = (RiskGate.isTerminal(bundleID: bundleID) || isTerminalField) && RiskGate.wouldRunOrPaste(combo)
        let hasDangerousCommand = runsCommand || (lineText.flatMap(RiskGate.dangerousShellText) != nil)
        let logsOut = combo.key == "q" && modifiers.isSuperset(of: [.command, .shift])
        let deletes = operation == .delete || (combo.key == "delete" && modifiers.contains(.command))
        let answersDialog = snapshot.isInDialog && (!combo.typesCharacter || combo.key == "space")
        let allowsReturn = !(hasDangerousCommand || isTerminalLine || logsOut || deletes || answersDialog)

        let key = LiveKeyCheck.activatingKey(of: combo) ?? combo.key
        let pressed = target.map { LiveKeyCheck.pressed(key: key, target: $0) } ?? []
        guard pressed.isEmpty else {
            // The button decides, also in a chat. Two buttons with different names are a doubt.
            let questions = target.map { LiveKeyCheck.questions(key: key, target: $0, appName: "", asksAboutGrants: true) } ?? []
            let isStrict = questions.contains { neverByReturn.contains($0.operation) } || pressed.contains(where: deletesOrPays)
            let names = Set(pressed.map { button(for: $0) })
            let name = names.count == 1 ? names.first ?? nil : nil
            return ConsentAnswer(button: name == .send && snapshot.isInDialog ? .proceed : name ?? .proceed,
                                 allowsReturn: allowsReturn && !isStrict)
        }
        var name = Button.proceed
        switch operation {
        case _ where snapshot.isInDialog:
            break
        case .delete:
            name = .delete
        case .send where combo.key == "d": // ⇧⌘D in Mail
            name = .send
        case .send where modifiers.isDisjoint(with: [.command, .control]):
            let isMessage = inBrowserChat ? snapshot.chatPage?.isMessageField == true
                : FocusedPage.isMessageField(role: snapshot.target.elementRole, label: snapshot.target.elementLabel)
            if isMessage { name = .send }
        default:
            break
        }
        return ConsentAnswer(button: name, allowsReturn: allowsReturn)
    }

    /// Text that is typed, pasted or set. That alone sends nothing: the Return after it is asked about on its own.
    /// `runsInTerminal`: this yes also lets it be pasted, or a line of it run, in a terminal.
    /// `isDangerousCommand`: true when the full logical line already triggered shell-command risk (including after
    /// truncation past 2000 characters or on an uncertain line), even if `text` alone no longer matches.
    public static func text(_ text: String, runsInTerminal: Bool = false, isDangerousCommand: Bool = false) -> ConsentAnswer {
        ConsentAnswer(allowsReturn: !runsInTerminal && !isDangerousCommand && RiskGate.dangerousShellText(text) == nil)
    }

    /// The user's own command that pastes an entry of the Shelf.
    public static func shelfPaste(_ text: String, bundleID: String?) -> ConsentAnswer {
        ConsentAnswer(button: .paste, allowsReturn: self.text(text, runsInTerminal: RiskGate.isTerminal(bundleID: bundleID)).allowsReturn)
    }

    /// A question that isn't about one checked target: the model's own, or the gate's from an earlier look at the screen.
    /// Always Continue. Its words, and the action it was asked for, may only make it stricter. `runsInTerminal`: what follows
    /// may be pasted, or run a line, in a terminal.
    public static func question(_ message: String, before next: Action?, screen: ScreenObservation?,
                                runsInTerminal: Bool = false) -> ConsentAnswer {
        // A command is quoted there, and a quote is no beginning of a command.
        let unquoted = message.replacingOccurrences(of: #"["'`“”„‘’]"#, with: " ", options: .regularExpression)
        return ConsentAnswer(allowsReturn: !runsInTerminal && !RiskGate.mentionsDeletionOrPayment(message) && RiskGate.dangerousShellText(unquoted) == nil
            && !(next.map { needsClick($0, screen: screen) } ?? false))
    }

    // MARK: Rules

    /// `.submit` stands for accepting a warning and for running a script or a command. A button called Submit is a `.send`.
    private static let neverByReturn: Set<ConsentOperation> = [.delete, .pay, .submit]

    /// By the whole label ("Publish and pay"), also of a long link that is no risky label to the gate.
    private static func deletesOrPays(_ element: UIElementInfo) -> Bool {
        RiskGate.isTrash(element.label) || (RiskGate.committingRoles.contains(element.role) && deletesOrPays(label: element.label))
    }

    private static func deletesOrPays(label: String) -> Bool {
        RiskGate.isTrash(label) || RiskGate.mentionsDeletionOrPayment(label)
    }

    private static func needsClick(_ action: Action, screen: ScreenObservation?) -> Bool {
        func isStrict(_ element: UIElementInfo?) -> Bool {
            guard let element else { return false }
            if deletesOrPays(element) { return true }
            if let label = RiskGate.riskyLabel(element) { return neverByReturn.contains(RiskGate.classifyOperation(label: label)) }
            return RiskGate.confirmsWarning(element, in: screen) != nil
        }
        switch action {
        case let .type(text), let .set(_, text):
            return RiskGate.dangerousShellText(text) != nil
        case let .click(target, _, _, _):
            return isStrict(screen.flatMap { RiskGate.element(at: target, in: $0) })
        case let .drag(_, to):
            let landing = screen.flatMap { RiskGate.element(at: to, in: $0, roles: nil) }
            return isStrict(landing) || landing.map { RiskGate.isTrash($0.label) } == true
        case let .key(combos):
            return combos.contains { $0.key == "delete" && $0.modifiers.contains(.command) }
                || (combos.contains(where: LiveKeyCheck.isGuarded) && isStrict(screen?.elements.first(where: \.focused)))
        default:
            return false
        }
    }

    // MARK: Names

    /// What pressing `element` does, by its label. Nil in doubt.
    private static func button(for element: UIElementInfo) -> Button? {
        // Pressing one of these only opens a menu.
        guard RiskGate.committingRoles.contains(element.role), !element.isTextInput,
              !RiskGate.menuOpenerRoles.contains(element.role) else { return nil }
        return button(forLabel: element.label)
    }

    private static let deleteVerbs: Set<String> = ["delete", "remove", "usun", "skasuj"]
    private static let payVerbs: Set<String> = ["pay", "buy", "zaplac", "kup"]
    private static let publishVerbs: Set<String> = ["publish", "publikuj", "opublikuj"]
    private static let sendVerbs: Set<String> = ["send", "wyslij", "przeslij"]
    private static let trashPhrases = [["move", "to", "trash"], ["move", "to", "bin"], ["przenies", "do", "kosza"], ["wrzuc", "do", "kosza"]]
    /// "Send to Back" moves a shape, "Prześlij plik" uploads a file and "Post settings" opens a page, so these verbs may only
    /// be followed by words that leave no doubt.
    private static let plainObjects: Set<String> = [
        "message", "email", "e", "mail", "reply", "comment", "now", "it", "anyway",
        "wiadomosc", "maila", "odpowiedz", "komentarz", "teraz",
    ]
    /// The label names a second thing that happens, too.
    private static let conjunctions: Set<String> = ["and", "or", "then", "i", "oraz", "lub", "albo", "potem"]

    /// The name for a button with this label, or nil when it doesn't surely say one of these things.
    public static func button(forLabel label: String) -> Button? {
        let label = RiskGate.withoutHints(label).trimmingCharacters(in: .whitespacesAndNewlines)
        // "Delete…" asks further questions first.
        guard !label.hasSuffix("…"), !label.hasSuffix("..."), !label.contains(where: { "&+/".contains($0) }) else { return nil }
        let words = RiskGate.words(label)
        guard let verb = words.first, conjunctions.isDisjoint(with: words) else { return nil }
        if deleteVerbs.contains(verb) || trashPhrases.contains(words) { return .delete }
        if payVerbs.contains(verb) { return .pay }
        if publishVerbs.contains(verb) { return .publish }
        guard plainObjects.isSuperset(of: words.dropFirst()) else { return nil }
        if sendVerbs.contains(verb) { return .send }
        return verb == "post" ? .publish : nil
    }
}

private extension ConsentAnswer.Button {
    /// The gate judged the same thing.
    func matches(_ operation: ConsentOperation) -> Bool { rawValue == operation.rawValue }
}
