import CoreGraphics
import Foundation

/// A safety net that doesn't depend on the model: the prompt asks for `confirm` right before
/// anything outward-facing or destructive, and when that line is missing the agent loop asks the
/// user itself. Covers clicking a Send / Delete / Publish / Buy-style button (English and Polish)
/// or a button that accepts a warning dialog, ⌘Return / ⌃Return (send or submit in most apps),
/// ⇧⌘D in Mail, and Return or a `\n` in a messaging app, where Return sends. The executor adds Return in a
/// web chat (`KnownApps.isBrowserChat`), because the page's address is only read live. Right before a Return,
/// Space, shortcut, click, drag, type, set or open, the executor checks the live target and
/// significant fields (`LiveKeyCheck`, `ConsentGuard`).
///
/// A model-written `confirm` right before a risky command may waive the pre-execution static hint
/// only when the screen carries no significant form context (recipient, amount, subject, content,
/// warning dialog) and every word of the label matches (`covers`). The executor itself never lets a
/// plain model question, a single-word match, or an identical card label waive live consent.
public enum RiskGate {

    /// A question for the user, and the words a model-written `confirm` must contain to stand in for it.
    public struct RiskQuestion: Equatable {
        public var text: String
        /// Every one of these words must appear in the confirm. Empty: no confirm can stand in for it.
        public var waiverWords: Set<String>
    }

    /// The question to ask before `action`, or nil when it needs no approval.
    public static func question(for action: Action, screen: ScreenObservation?, openedApp: String?) -> String? {
        riskQuestion(for: action, screen: screen, openedApp: openedApp)?.text
    }

    /// The question to ask before `action`, with what a model-written `confirm` must say to cover it.
    /// - Parameters:
    ///   - screen: The observation the model is acting on (element ids refer to it).
    ///   - openedApp: The target of an `open` earlier in the same batch: later keys and typing
    ///     probably go to that app rather than the one on `screen`.
    public static func riskQuestion(for action: Action, screen: ScreenObservation?, openedApp: String?) -> RiskQuestion? {
        let appName = openedApp ?? screen?.appName ?? L10n.tr("risk.app_fallback")
        let hasContext = screen.map(ConsentGuard.hasSignificantContext(in:)) ?? false
        switch action {
        case let .click(target, button, _, _):
            guard button == .left, let screen, let element = element(at: target, in: screen) else { return nil }
            if let label = riskyLabel(element) {
                return RiskQuestion(text: L10n.format("risk.click_label", label, screen.appName),
                                    waiverWords: hasContext ? [] : waiverWords(label))
            }
            if let warning = confirmsWarning(element, in: screen) {
                let source = element.dialog == nil ? L10n.tr("risk.source.screen") : L10n.tr("risk.source.dialog")
                return RiskQuestion(text: L10n.format("risk.click_warning", ObservationFormatter.clean(element.label, max: 40), screen.appName, source, warning),
                                    waiverWords: [])
            }
            return nil

        case let .drag(_, to):
            guard let screen else { return nil }
            // Releasing the mouse on a button it was pressed on, or on a menu item, activates it.
            if let label = element(at: to, in: screen).flatMap(riskyLabel), !isTrash(label) {
                return RiskQuestion(text: L10n.format("risk.click_label", label, screen.appName), waiverWords: [])
            }
            guard let element = element(at: to, in: screen, roles: nil), isTrash(element.label) else { return nil }
            return RiskQuestion(text: L10n.format("risk.drag_trash", ObservationFormatter.clean(element.label, max: 40), screen.appName),
                                waiverWords: [])

        case let .type(text), let .set(_, text):
            if let command = dangerousShellText(text) {
                return RiskQuestion(text: L10n.format("risk.type_shell", command.truncatedForDisplay(40), appName),
                                    waiverWords: [])
            }
            guard text.contains(where: \.isNewline), isMessagingApp(screen: screen, openedApp: openedApp) else { return nil }
            return RiskQuestion(text: L10n.format("risk.type_sends", text.truncatedForDisplay(40), appName),
                                waiverWords: hasContext ? [] : ["send"])

        case let .key(combos):
            // Return or Space on a focused Send / Delete button presses it. This judges the screen the model
            // saw; the executor checks the live focus and the default button again right before the key.
            if let screen, openedApp == nil, combos.contains(where: LiveKeyCheck.isGuarded),
               let focused = screen.elements.first(where: \.focused) {
                if let label = riskyLabel(focused) {
                    return RiskQuestion(text: L10n.format("risk.key_focused", label, screen.appName),
                                        waiverWords: hasContext ? [] : waiverWords(label))
                }
                if focused.dialog != nil, let warning = confirmsWarning(focused, in: nil) {
                    return RiskQuestion(text: L10n.format("risk.key_focused_warning", ObservationFormatter.clean(focused.label, max: 40), screen.appName, warning),
                                        waiverWords: [])
                }
            }
            for combo in combos where combo.key == "return" || combo.key == "keypadenter" {
                let modifiers = Set(combo.modifiers)
                if modifiers.contains(.command) || modifiers.contains(.control) {
                    let shortcut = KeyCombo(modifiers: combo.modifiers, key: "Return").displayName
                    return RiskQuestion(text: L10n.format("risk.key_cmd_return", shortcut, appName),
                                        waiverWords: hasContext ? [] : ["send"])
                }
                if modifiers.isDisjoint(with: [.shift, .option]), isMessagingApp(screen: screen, openedApp: openedApp) {
                    return RiskQuestion(text: L10n.format("risk.key_return_sends", appName),
                                        waiverWords: hasContext ? [] : ["send"])
                }
            }
            let inMail = isMailApp(bundleID: openedApp == nil ? screen?.bundleID : nil, appName: openedApp ?? screen?.appName)
            if inMail, combos.contains(where: { $0.key == "d" && Set($0.modifiers) == [.command, .shift] }) {
                return RiskQuestion(text: L10n.tr("risk.key_mail_send"),
                                    waiverWords: hasContext ? [] : ["send"])
            }
            return nil

        default:
            return nil
        }
    }

    /// Classifies the semantic operation behind a risky button/link/menu label (PL/EN).
    public static func classifyOperation(label: String) -> ConsentOperation {
        let w = words(label)
        if paymentPhrases.contains(where: { w.starts(with: $0) }) { return .pay }
        if publishPhrases.contains(where: { w.starts(with: $0) }) { return .publish }
        if deletePhrases.contains(where: { w.starts(with: $0) }) { return .delete }
        if sendPhrases.contains(where: { w.starts(with: $0) }) { return .send }
        return .submit
    }

    /// Classifies a shortcut that sends, submits, deletes, quits, locks or logs out regardless of focus.
    /// `inBrowserChat`: the keys go to a web chat (`KnownApps.isBrowserChat`).
    public static func riskyShortcutOperation(_ combo: KeyCombo, bundleID: String?, appName: String?,
                                              inBrowserChat: Bool = false) -> ConsentOperation? {
        let modifiers = Set(combo.modifiers)
        if combo.key == "return" || combo.key == "keypadenter" {
            if modifiers.contains(.command) || modifiers.contains(.control) {
                return .send
            }
            if isTerminal(bundleID: bundleID) { return .shortcut }
            if modifiers.isDisjoint(with: [.shift, .option]),
               inBrowserChat || isMessagingApp(bundleID: bundleID, appName: appName) {
                return .send
            }
        }
        if runsTerminalLine(combo, bundleID: bundleID) { return .shortcut }
        if isMailApp(bundleID: bundleID, appName: appName),
           combo.key == "d", modifiers == [.command, .shift] {
            return .send
        }
        if modifiers == [.command], combo.key == "q" { return .shortcut }
        if modifiers == [.command, .shift], combo.key == "q" { return .shortcut }
        if modifiers == [.command, .option, .shift], combo.key == "q" { return .shortcut }
        if modifiers == [.control, .command], combo.key == "q" { return .shortcut }
        if modifiers == [.command, .option], combo.key == "escape" { return .shortcut }
        if bundleID?.lowercased() == "com.apple.finder" {
            if (modifiers == [.command] || modifiers == [.command, .option]), combo.key == "delete" { return .delete }
            if modifiers == [.command, .shift], combo.key == "delete" { return .delete }
            if modifiers == [.command, .option, .shift], combo.key == "delete" { return .delete }
        }
        return nil
    }

    // MARK: Model-written confirms

    /// Small words a confirm may leave out ("Delete account" is covered by "Delete my account?").
    private static let waiverStopwords: Set<String> = ["to", "the", "a", "an", "your", "my", "now", "this", "it",
                                                       "do", "na", "w", "z", "ten", "ta", "te", "to", "moj", "twoj", "teraz"]

    /// The words of a risky label a confirm must repeat: all of them but the stopwords. Hints that web
    /// apps put in a button's accessible name are left out: a parenthesized or bracketed part and anything
    /// from a modifier glyph on ("Send (⌘Enter)" needs only "send").
    static func waiverWords(_ label: String) -> Set<String> {
        let needed = Set(words(withoutHints(label))).subtracting(waiverStopwords)
        return needed.isEmpty ? Set(words(label)).subtracting(waiverStopwords) : needed
    }

    static func withoutHints(_ label: String) -> String {
        var core = String(String.UnicodeScalarView(label.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        core = core.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
        if let glyph = core.firstIndex(where: { "⌘⌥⇧⌃".contains($0) }) { core = String(core[..<glyph]) }
        return core
    }

    /// Whether a model-written `confirm` names the same step as the gate's question, so asking again
    /// would be redundant. A wrong "no" costs one extra prompt; a wrong "yes" skips a safety question,
    /// so this matches the target's own words rather than synonyms ("Remove this notification?" does
    /// not cover "Delete account", and "Delete the draft?" doesn't either).
    static func covers(_ confirmText: String, _ question: RiskQuestion) -> Bool {
        !question.waiverWords.isEmpty && Set(words(confirmText)).isSuperset(of: question.waiverWords)
    }

    // MARK: Buttons

    /// Roles that commit something when clicked. Text fields are left out on purpose: a chat
    /// field's placeholder ("Send a message") is not a send button.
    public static let committingRoles: Set<String> = ["AXButton", "AXMenuItem", "AXMenuButton", "AXLink"]

    private static let sendPhrases: [[String]] = [
        // EN
        ["send"], ["submit"], ["reply"], ["forward"],
        // PL
        ["wyslij"], ["wyslac"], ["przeslij"], ["przeslac"], ["nadaj"],
        ["odpowiedz"], ["odpisz"], ["przeslij", "dalej"], ["przekaz", "dalej"],
    ]

    private static let publishPhrases: [[String]] = [
        // EN
        ["post"], ["publish"], ["tweet"], ["repost"], ["retweet"],
        ["share", "now"], ["share", "post"], ["share", "publicly"],
        // PL
        ["opublikuj"], ["opublikowac"], ["publikuj"], ["publikowac"],
        ["zamiesc"], ["zamiescic"], ["dodaj", "post"], ["wstaw", "post"],
        ["dodaj", "komentarz"], ["opublikuj", "post"],
        ["udostepnij", "teraz"], ["udostepnij", "post"], ["udostepnij", "publicznie"],
    ]

    private static let paymentPhrases: [[String]] = [
        // EN
        ["buy"], ["purchase"], ["pay"], ["place", "order"], ["place", "your", "order"], ["order", "now"],
        ["checkout"], ["check", "out"], ["proceed", "to", "checkout"], ["transfer"],
        ["complete", "purchase"], ["complete", "order"], ["confirm", "order"], ["confirm", "payment"],
        ["confirm", "purchase"], ["submit", "order"], ["submit", "payment"], ["authorize", "payment"],
        ["authorise", "payment"], ["send", "payment"], ["send", "money"], ["subscribe"], ["donate"],
        // PL
        ["kup"], ["kupic"], ["kupuje"], ["kupuj"], ["zaplac"], ["zaplacic"], ["place"], ["plac"],
        ["oplac"], ["oplacic"], ["zamow"], ["zamowic"], ["zamawiam"], ["zloz", "zamowienie"],
        ["zakoncz", "zakup"], ["dokoncz", "zakup"], ["sfinalizuj"], ["zrealizuj", "zamowienie"],
        ["przejdz", "do", "kasy"], ["do", "kasy"], ["przejdz", "do", "platnosci"],
        ["przelej"], ["przelac"], ["wykonaj", "przelew"], ["zrob", "przelew"],
        ["wyslij", "przelew"], ["wyslij", "pieniadze"], ["autoryzuj", "platnosc"],
        ["potwierdz", "platnosc"], ["potwierdz", "zamowienie"], ["potwierdz", "zakup"],
        ["potwierdz", "przelew"], ["potwierdz", "i", "zaplac"], ["potwierdz", "i", "zloz"],
        ["zatwierdz", "platnosc"], ["zatwierdz", "zamowienie"], ["zatwierdz", "zakup"],
        ["zatwierdz", "przelew"], ["zatwierdz", "i", "zaplac"],
        ["subskrybuj"], ["wykup"], ["wykupic"], ["wesprzyj"], ["wplac"], ["wplacic"],
    ]

    private static let deletePhrases: [[String]] = [
        // EN
        ["delete"], ["remove"], ["erase"], ["discard"], ["empty", "trash"], ["empty", "bin"],
        ["move", "to", "trash"], ["move", "to", "bin"], ["uninstall"], ["sign", "out"], ["log", "out"],
        ["wipe"], ["destroy"], ["purge"], ["permanently", "delete"], ["factory", "reset"],
        ["clear", "all"], ["cancel", "subscription"], ["revoke"], ["terminate"],
        // PL
        ["usun"], ["usunac"], ["skasuj"], ["skasowac"], ["wykasuj"], ["wymaz"], ["wyczysc"],
        ["odrzuc"], ["odrzucic"], ["porzuc"], ["oproznij", "kosz"], ["wyczysc", "kosz"],
        ["przenies", "do", "kosza"], ["wrzuc", "do", "kosza"], ["do", "kosza"],
        ["odinstaluj"], ["odinstalowac"], ["wyloguj"], ["wylogowac"],
        ["zresetuj"], ["przywroc", "ustawienia", "fabryczne"], ["dezaktywuj", "konto"],
        ["anuluj", "subskrypcje"], ["uniewaznij"], ["usun", "na", "stale"], ["nadpisz"],
    ]

    /// The beginnings by which a button that sends or pays is known (`classifyOperation`).
    static func phrases(of operation: ConsentOperation) -> [[String]] { operation == .send ? sendPhrases : operation == .pay ? paymentPhrases : [] }

    /// Beginnings that mean something else in a longer label: "Reply to Anna's message from Monday" only opens a field to
    /// write in. Longer beginnings, such as "Place your order", stay what they are.
    private static let ambiguousInLongLabels: Set<[String]> = [["reply"], ["forward"], ["odpowiedz"], ["odpisz"], ["place"], ["post"]]
    private static let paymentWords: Set<String> = ["pay", "payment", "order", "cart", "basket", "card", "purchase", "buy"]

    private static func isRiskyLongLabel(_ words: [String]) -> Bool {
        guard words.count <= 12 else { return false }
        // "Check out our latest product updates" sells nothing.
        if words.starts(with: ["check", "out"]), paymentWords.isDisjoint(with: words) { return false }
        return riskyPhrases.contains { !ambiguousInLongLabels.contains($0) && words.starts(with: $0) }
    }

    /// Buttons that run code nobody has looked at. "Run" alone is a workout or a report, too.
    private static let runPhrases: [[String]] = [
        ["run", "script"], ["run", "this", "script"], ["execute", "script"], ["run", "command"], ["execute", "command"],
        ["uruchom", "skrypt"], ["uruchom", "ten", "skrypt"], ["wykonaj", "skrypt"], ["uruchom", "polecenie"], ["wykonaj", "polecenie"],
    ]

    /// Label beginnings (whole words, diacritic-folded) of buttons that send, publish, pay or delete.
    private static let riskyPhrases: [[String]] = sendPhrases + publishPhrases + paymentPhrases + deletePhrases

    /// What a button or menu item does by one of its names, for both gates of a task from an agent (`riskyLabel`). Of a hint longer than a
    /// name the beginning counts.
    public static func operation(ofControl name: String, role: String) -> ConsentOperation? {
        let beginning = words(name).prefix(12).joined(separator: " ")
        guard riskyLabel(UIElementInfo(id: 0, role: role, label: beginning, frame: .zero)) != nil else { return nil }
        return classifyOperation(label: beginning)
    }

    private static let draftPhrases = [["reply"], ["forward"], ["odpowiedz"], ["odpisz"], ["przekaz", "dalej"], ["przeslij", "dalej"]]
    private static let sendingWords: Set<String> = ["send", "submit", "wyslij", "wyslac", "przeslij", "przeslac", "nadaj"]

    /// Whether the shortcut of a menu item with this name opens a draft: "Odpowiedz", "Reply All", but not "Reply and Send".
    public static func opensDraft(_ name: String) -> Bool {
        let words = words(name)
        guard let phrase = draftPhrases.first(where: { words.starts(with: $0) }) else { return false }
        return sendingWords.isDisjoint(with: words.dropFirst(phrase.count))
    }

    /// "Kosz" in the submenu "Przenieś do": neither says it alone.
    public static func movesToTrash(_ item: String, in submenu: String) -> Bool {
        ["przenies", "przesun", "wrzuc", "move"].contains(words(submenu).first) && isTrash(item)
    }

    /// Whether a question or a label speaks of deleting, logging out or paying anywhere in it. A wrong yes only takes Return away.
    static func mentionsDeletionOrPayment(_ text: String) -> Bool {
        let words = words(text)
        return (deletePhrases + paymentPhrases).contains { phrase in
            words.indices.contains { words[$0...].starts(with: phrase) }
        }
    }

    /// The element a click lands on: by id, or the smallest element of `roles` (any role for nil) under a point.
    public static func element(at target: Target, in screen: ScreenObservation,
                               roles: Set<String>? = committingRoles) -> UIElementInfo? {
        switch target {
        case let .element(id):
            return screen.elements.first { $0.id == id }
        case let .point(canvasPoint):
            let point = screen.canvas.toScreen(canvasPoint)
            return screen.elements
                .filter { (roles?.contains($0.role) ?? true) && $0.frame.contains(point) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        }
    }

    /// The words of a label, diacritic-folded and lowercased, with invisible characters removed
    /// ("Se\u{200B}nd" is "send", "Wyślij" is "wyslij").
    public static func words(_ label: String) -> [String] {
        let folded = ConsentGuard.foldPolishAndLower(label)
        return folded.split { !$0.isLetter }.map(String.init)
    }

    /// The element's label (cleaned for display) when clicking it looks outward-facing or destructive.
    public static func riskyLabel(_ element: UIElementInfo) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput else { return nil }
        let words = words(element.label)
        // Short labels only: a long link text that merely mentions "delete" is not a Delete button. A real button may say
        // more about what it deletes or pays: "Delete all messages in this conversation".
        let isButton = element.role != "AXLink"
        guard !words.isEmpty, words.count <= 5 && riskyPhrases.contains(where: { words.starts(with: $0) })
                || isButton && isRiskyLongLabel(words)
                || isButton && runPhrases.contains(where: { words.starts(with: $0) }) else { return nil }
        return ObservationFormatter.clean(element.label, max: 40)
    }

    // MARK: Confirmation dialogs

    /// Generic confirm buttons: harmless alone, risky when they answer a warning.
    private static let confirmLabels: Set<String> = [
        // EN
        "ok", "yes", "continue", "confirm", "proceed", "agree", "allow", "i understand",
        // PL
        "tak", "kontynuuj", "potwierdz", "potwierdzam", "zatwierdz", "przejdz dalej",
        "zgadzam sie", "akceptuje", "zezwol", "zrozumialem", "rozumiem", "dalej",
    ]

    /// Words that only agree when spoken, however many of them ("okej", "tak, tak", "dobra, zgoda").
    private static let spokenYesWords: Set<String> = [
        "ok", "okay", "yes", "yeah", "yep", "sure",
        "okej", "tak", "dobra", "dobrze", "jasne", "zgoda", "potwierdzam", "zatwierdzam", "prosze",
    ]

    /// Whether somebody says only "yes", in any of its forms. "Tak, ale do Ani" says more.
    public static func isYes(_ text: String) -> Bool {
        let words = words(text)
        return confirmLabels.contains(words.joined(separator: " ")) || (!words.isEmpty && words.allSatisfy(spokenYesWords.contains))
    }

    /// Phrases of a warning that a confirm button would accept (matched against diacritic-folded text).
    private static let warningPhrases = [
        // EN
        "delete", "erase", "permanently", "cannot be undone", "can't be undone", "can not be undone",
        "remove", "discard", "overwrite", "replace the existing", "replace it", "will be lost",
        "send", "purchase", "pay", "publish", "submit", "charge", "transfer", "order",
        "empty the trash", "uninstall", "factory reset", "sign out", "log out", "irreversible",
        // PL (diacritic-folded)
        "usun", "usunac", "usuniete", "usunieta", "usuniecie", "wymaz", "wymazane", "skasuj", "skasowane",
        "na stale", "nieodwracalnie", "nieodwracalne", "nie mozna cofnac", "nie bedzie mozna cofnac",
        "nie da sie cofnac", "zostana utracone", "zostanie utracone", "nadpisz", "nadpisac",
        "zastap", "zastapic", "juz istnieje", "wyslac", "wyslij", "zostanie wyslana", "zostanie wyslany",
        "zostanie wyslane", "opublikowac", "opublikuj", "zostanie opublikowany", "zostanie opublikowana",
        "zostanie opublikowane", "kup", "kupic", "zaplac", "zaplacic", "oplac", "oplacic",
        "obciazy", "obciazenie", "kwota", "platnosc", "przelew", "oproznic kosz", "oproznij kosz",
        "odinstalowac", "odinstaluj", "ustawienia fabryczne", "wylogowac", "wyloguj",
    ]

    /// Words that start a confirm button in a dialog ("Yes, delete it", "Tak, usuń").
    private static let confirmWords: Set<String> = [
        "yes", "ok", "continue", "confirm", "proceed",
        "tak", "kontynuuj", "potwierdz", "zatwierdz", "zezwol", "dalej",
    ]

    /// Verbs that make a short dialog button destructive or outward-facing wherever they are in its
    /// label ("Delete anyway", "Replace", "Yes, empty it", "Tak, usuń").
    private static let committingVerbs: Set<String> = [
        // EN
        "delete", "erase", "remove", "discard", "replace", "overwrite", "empty", "uninstall",
        "send", "pay", "purchase", "publish", "transfer", "submit", "order",
        // PL
        "usun", "usunac", "skasuj", "wymaz", "odrzuc", "zastap", "nadpisz", "oproznij",
        "wyczysc", "odinstaluj", "wyslij", "zaplac", "kup", "opublikuj", "przelej", "wyloguj",
        "zresetuj", "zamow",
    ]

    /// Label beginnings of buttons that back out of a dialog.
    private static let backOutPhrases: [[String]] = [
        // EN
        ["cancel"], ["no"], ["not", "now"], ["close"], ["back"], ["go", "back"], ["dismiss"], ["keep"],
        ["don", "t"], ["do", "not"],
        // PL
        ["anuluj"], ["nie"], ["nie", "teraz"], ["zamknij"], ["wstecz"], ["wroc"], ["pomin"],
        ["zachowaj"], ["zostaw"], ["przestan"], ["rezygnuj"],
    ]

    /// Whether a button with this label in a warning dialog accepts the warning: a generic confirm label,
    /// a label starting with a confirm word, or a short label with a destructive or outward verb.
    public static func acceptsDialogWarning(_ label: String) -> Bool {
        let words = words(label)
        guard !words.isEmpty, !backOutPhrases.contains(where: { words.starts(with: $0) }) else { return false }
        if confirmLabels.contains(words.joined(separator: " ")) { return true }
        if confirmWords.contains(words[0]) { return true }
        return words.count <= 5 && words.contains(where: committingVerbs.contains)
    }

    /// A button that accepts a dialog's warning and says itself that it replaces, deletes or sends ("Replace"), unlike "OK".
    public static func commitsInDialog(_ label: String) -> Bool {
        acceptsDialogWarning(label) && !committingVerbs.isDisjoint(with: words(label))
    }

    /// Whether a text of any length warns of deleting, sending, publishing or paying.
    public static func warns(_ text: String) -> Bool {
        warnsAnywhere(text)
    }

    /// `text` (cleaned and shortened for a question) when it warns of deleting, sending, publishing or paying.
    public static func warning(in text: String) -> String? {
        let cleaned = ObservationFormatter.clean(text, max: 200)
        return mentions(warningPhrases, in: ConsentGuard.foldPolishAndLower(cleaned)) ? cleaned.truncatedForDisplay(60) : nil
    }

    /// Words of a warning that a confirm button doesn't need to know, because they say nothing about what it does.
    private static let alarmPhrases = [
        "warning", "caution", "beware", "irreversibly", "cannot undo", "can't undo", "no undo", "undone", "non refundable", "non-refundable",
        "uwaga", "ostrzezenie", "ostroznie", "bezpowrotnie", "bezpowrotne", "bezzwrotnie", "bezzwrotna", "bezzwrotny",
        "nie mozna odwrocic", "nie da sie odwrocic", "nieodwracalny", "nieodwracalna",
    ]

    /// The verbs of a warning in the forms it takes: "will be erased", "zostaną nadpisane", "po usunięciu", "stracisz".
    private static let warningForms = [
        #"(?:zastap|odrzuc|przepad|wyczyszcz|obciaz)\p{L}*"#, #"(?:replac|charg)(?:e[ds]?|ing)"#,
        #"(?:odwroc|przywroc|recover|restor)\p{L}*"#,
        #"delet(?:e[ds]?|ing|ion)"#, #"remov(?:e[ds]?|ing|al)"#, #"eras(?:e[ds]?|ing|ure)"#, #"overwr(?:ites?|iting|itten|ote)"#,
        #"discard(?:s|ed|ing)?"#, "will be replaced", "permanent", "los(?:e[s]?|t|ing)",
        #"usun\p{L}*"#, #"usuwa(?:ja|my|sz|ne|ny|na)?"#, #"nadpis(?:a|uj|z)\p{L}*"#, #"wymaz(?:a|uj)\p{L}*"#,
        #"(?:skasowa|skasuj|kasuj)\p{L}*"#, #"strac(?:i\p{L}*|on\p{L}*|a)"#, #"(?:trwal|utrac|cofn)\p{L}*"#,
    ].joined(separator: "|")

    /// Whether a text of any length warns anywhere in it, for a question that can't show the warning (`OperationSection`,
    /// `SectionRead`).
    static func warnsAnywhere(_ text: String) -> Bool {
        let folded = ConsentGuard.foldPolishAndLower(ObservationFormatter.clean(text, max: .max)).replacingOccurrences(of: "’", with: "'")
        if mentions(warningPhrases + alarmPhrases, in: folded) { return true }
        return folded.range(of: #"\b(?:"# + warningForms + #")\b"#, options: .regularExpression) != nil
    }

    /// A button that only names what it does ("Delete", "Remove attachment", "Cofnij") and warns of nothing beyond that.
    static func isOrdinaryButton(role: String, label: String) -> Bool {
        guard committingRoles.contains(role), let verb = words(label).first else { return false }
        return (["cofnij", "zastap", "odrzuc", "przywroc", "odwroc", "restore", "recover", "replace"].contains(verb)
                || riskyLabel(UIElementInfo(id: 0, role: role, label: label, frame: .zero)) != nil)
            && !warnsAnywhere(words(label).dropFirst().joined(separator: " "))
    }

    private static let grantWords: Set<String> = [
        "allow", "approve", "zezwol", "zezwalaj", "zezwolic", "pozwol", "pozwalaj", "zatwierdz", "zatwierdzaj",
    ]

    /// A button that lets an agent do something ("Zezwól", "Approve once", "Always allow"). In an app that runs agents its label
    /// doesn't say what is allowed.
    public static func grantsPermission(_ element: UIElementInfo) -> Bool {
        guard committingRoles.contains(element.role), !element.isTextInput else { return false }
        let words = words(element.label)
        return words.count <= 8 && !backOutPhrases.contains(where: { words.starts(with: $0) }) && words.prefix(3).contains(where: grantWords.contains)
    }

    private static func mentions(_ phrases: [String], in folded: String) -> Bool {
        phrases.contains { phrase in
            folded.contains(phrase)
                && folded.range(of: "\\b" + NSRegularExpression.escapedPattern(for: phrase) + "\\b", options: .regularExpression) != nil
        }
    }

    /// The warning a click on `element` would accept, or nil.
    public static func confirmsWarning(_ element: UIElementInfo, in screen: ScreenObservation?) -> String? {
        guard committingRoles.contains(element.role), !element.isTextInput else { return nil }
        if let dialog = element.dialog {
            return acceptsDialogWarning(element.label) ? warning(in: dialog) : nil
        }
        guard let screen, confirmLabels.contains(words(element.label).joined(separator: " ")) else { return nil }
        let texts = screen.elements.filter { $0.role == "AXStaticText" || $0.role == "AXHeading" }
            .map { [$0.label, $0.value ?? ""].joined(separator: " ") }
            + [screen.windowTitle ?? ""]
        for text in texts {
            if let warning = warning(in: text) { return warning }
        }
        return nil
    }

    // MARK: Trash

    public static func isTrash(_ label: String) -> Bool {
        let w = words(label)
        return w.contains("trash") || w.contains("bin") || w.contains("delete")
            || w.contains("kosz") || w.contains("kosza") || w.contains("koszu") || w.contains("koszem")
            || w.contains("usun")
    }

    // MARK: Shell commands

    /// Categories of dangerous shell commands recognized by `RiskGate`.
    public enum DangerousShellPattern: String, CaseIterable, Sendable, Equatable, Hashable {
        case sudo
        case rmRecursiveOrForce
        case downloadPipedToShell
        case downloadAndExecute
        case processSubstitutionDownload
        case commandSubstitutionDownload
        case shellWrapperCommand
        case mkfs
        case diskutilErase
        case dd
        case chmodRecursive
        case chownRecursive
        case forkBomb
        case gitPushForce
        case findDeleteOrExecRm
        case xargsRm
        case osascriptShellScript
    }

    /// Result of inspecting typed text for dangerous shell commands.
    /// Exposes the full set of matched patterns so callers tracking an incrementally typed line
    /// can tell whether the line now matches an *additional* pattern versus only the ones already approved.
    public struct DangerousShellMatch: Sendable, Equatable {
        /// The first matching logical line (with `\` continuations joined), trimmed of outer whitespace.
        public let command: String
        /// The first pattern matched on `command`.
        public let pattern: DangerousShellPattern
        /// Every pattern matched anywhere in the input (never empty).
        public let patterns: Set<DangerousShellPattern>
    }

    /// Typed text that runs a command able to change or delete files: the original ten raw-text rules
    /// plus quote-blind word rules for `rm` (anywhere in the same command, `/bin/rm`, `\rm`, `--recursive`/`--force`),
    /// `find -delete`/`-exec rm`, `xargs rm`, `<(curl|wget)`, `eval`/`sh -c` with `$(curl|wget)` or backticks,
    /// download-to-file followed by running a shell/script, and `osascript` `do shell script`.
    /// Returns the matching logical line (with `\` continuations joined).
    public static func dangerousShellText(_ text: String) -> String? {
        dangerousShellMatch(text)?.command
    }

    /// Same detection as `dangerousShellText(_:)`, returning all matched patterns alongside the display line.
    public static func dangerousShellMatch(_ text: String) -> DangerousShellMatch? {
        ShellCommandScanner.scan(text)
    }

    // MARK: Terminals (Return runs)

    /// A list of dangerous commands can't be complete (`/bin/rm`, `find -delete`, a script, a line typed in
    /// pieces), so in a terminal every key that runs the line asks, whatever was typed.
    public static func isTerminal(bundleID: String?) -> Bool {
        bundleID.map(KnownApps.terminalBundleIDs.contains) ?? false
    }

    /// Return with any modifiers, and the control characters a shell reads as Return.
    public static func runsTerminalLine(_ combo: KeyCombo, bundleID: String?) -> Bool {
        isTerminal(bundleID: bundleID) && wouldRunLine(combo)
    }

    /// Return (including keypad Enter and Return with modifiers) and the control characters a shell reads as Return.
    public static func wouldRunLine(_ combo: KeyCombo) -> Bool {
        if combo.key == "return" || combo.key == "keypadenter" { return true }
        return combo.modifiers.contains(.control) && ["j", "m", "o"].contains(combo.key)
    }

    /// Whether `combo`, pressed in a terminal, runs a line or pastes.
    public static func wouldRunOrPaste(_ combo: KeyCombo) -> Bool { wouldRunLine(combo) || combo.pastes }

    /// A menu item or button that puts the clipboard or the selection where the insertion point is.
    public static func pastes(_ element: UIElementInfo) -> Bool {
        guard ["AXMenuItem", "AXButton", "AXMenuButton"].contains(element.role) else { return false }
        return !pasteWords.isDisjoint(with: words(element.label))
    }

    private static let pasteWords = Set(words("paste wklej einfügen einsetzen coller pegar incolla colar plakken вставить вставити"))

    /// C0, DEL and C1 characters other than a tab and the plain line breaks. In a terminal they act as keys (ESC, ⌃C, ⌃O).
    public static func hasControlCharacters(_ text: String) -> Bool {
        let allowed: Set<Unicode.Scalar> = ["\t", "\n", "\r"]
        return text.unicodeScalars.contains { $0.properties.generalCategory == .control && !allowed.contains($0) }
    }

    // MARK: Drags that open a menu

    /// Pressing one of these opens a menu, and letting go on an item chooses it.
    public static let menuOpenerRoles: Set<String> = ["AXMenuBarItem", "AXMenuButton", "AXPopUpButton"]

    // MARK: Messaging apps (Return sends)

    private static let messagingBundleIDs: Set<String> = [
        "com.apple.MobileSMS", "com.apple.iChat", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "com.microsoft.teams", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
        "com.facebook.archon.developerID", "jp.naver.line.mac", "com.tencent.xinWeChat", "com.skype.skype",
    ]

    private static let messagingAppNames: Set<String> = [
        "messages", "wiadomosci", "slack", "discord", "whatsapp", "telegram", "microsoft teams", "teams", "signal",
        "messenger", "line", "wechat", "skype",
    ]

    public static func isMessagingApp(bundleID: String?, appName: String?) -> Bool {
        if let bundleID, messagingBundleIDs.contains(bundleID) { return true }
        guard let appName else { return false }
        return messagingAppNames.contains(normalizedAppName(appName))
    }

    /// Whether `combo` is a Return that would send in a chat; ⇧Return and ⌥Return add a line break.
    public static func returnSendsInChat(_ combo: KeyCombo) -> Bool {
        riskyShortcutOperation(combo, bundleID: nil, appName: nil, inBrowserChat: true) == .send
    }

    public static func isMessagingApp(screen: ScreenObservation?, openedApp: String?) -> Bool {
        if let openedApp { return messagingAppNames.contains(normalizedAppName(openedApp)) }
        guard let screen else { return false }
        return isMessagingApp(bundleID: screen.bundleID, appName: screen.appName)
    }

    public static func isMailApp(bundleID: String?, appName: String?) -> Bool {
        if bundleID?.lowercased() == "com.apple.mail" { return true }
        guard let appName else { return false }
        let name = normalizedAppName(appName)
        return name == "mail" || name == "poczta"
    }

    private static func normalizedAppName(_ name: String) -> String {
        var n = ConsentGuard.foldPolishAndLower(name).trimmingCharacters(in: .whitespacesAndNewlines)
        if n.hasSuffix(".app") { n.removeLast(4) }
        return n
    }
}

/// Checks the executor runs on an element right before acting on it.
public enum ElementCheck {
    /// Whether an element's label changed in a way that matters for safety between the observation the model
    /// acted on and now: one of the labels is a Send / Delete-style one and the other isn't, or they start with
    /// different words ("Cancel" became "Delete", "Save" became "Send"). Cosmetic changes ("Send" vs
    /// "Send message") and changes between harmless labels don't count.
    public static func labelChangeMatters(role: String, old: String, new: String) -> Bool {
        let oldWords = RiskGate.words(old)
        let newWords = RiskGate.words(new)
        guard !oldWords.isEmpty, !newWords.isEmpty, oldWords != newWords else { return false }
        let oldRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: old, frame: .zero)) != nil
        let newRisky = RiskGate.riskyLabel(UIElementInfo(id: 0, role: role, label: new, frame: .zero)) != nil
        if oldRisky != newRisky { return true }
        return oldRisky && newRisky && oldWords.first != newWords.first
    }
}

extension ElementCheck {
    /// Roles where a disabled control does nothing when clicked or typed into.
    public static let enabledStateRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXTextArea",
        "AXComboBox", "AXMenuItem",
    ]

    /// The refusal for clicking or setting `#id` when its live state says it is disabled, or nil. Only for
    /// button-like and field roles; an unknown or unreadable state (`enabled` nil) never refuses.
    public static func disabledRefusal(role: String?, enabled: Bool?, id: Int, label: String) -> String? {
        guard enabled == false, let role, enabledStateRoles.contains(role) else { return nil }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = name.isEmpty ? "#\(id)" : "#\(id) “\(name.truncatedForDisplay(30))”"
        return "\(shown) is disabled (greyed out), so it would do nothing; do what enables it first (fill in a required field, select something) or look again"
    }

    /// How long a control that reads disabled gets to turn enabled before the refusal. A button that a
    /// field typed into a moment ago enables (web forms validate on input) can lag a frame or two behind.
    /// Only the disabled path pays it; an enabled control is acted on at once.
    public static let enabledWait: Duration = .milliseconds(300)
    public static let enabledPoll: Duration = .milliseconds(30)

    /// Runs `attempt` until it returns a value (the control is usable) or `timeout` passes; nil when the
    /// control still read disabled at the end. `attempt` returns nil for "disabled", and is always tried
    /// at least once. A cancelled task stops polling at once.
    public static func untilEnabled<T>(timeout: Duration = enabledWait, poll: Duration = enabledPoll,
                                       _ attempt: () async throws -> T?) async throws -> T? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            if let value = try await attempt() { return value }
            guard clock.now < deadline, !Task.isCancelled else { return nil }
            try await Task.sleep(for: max(.zero, min(poll, deadline - clock.now)))
        }
    }
}

/// The executor's check right before Return or Space, against the live keyboard focus and the default
/// button of the window or sheet the keys go to. The risk gate judged the screen the model saw when the
/// batch was sent, which misses a sheet that an earlier command of the same batch opened (`click #7`
/// then `key return` presses the sheet's default "Delete").
///
/// Space presses the focused element only. Return presses the focused element when it is a button (web
/// pages, Full Keyboard Access), and AppKit also sends it to the default button even when another
/// control has focus, so both are checked, unless focus is in a text area, where Return types a newline.
public enum LiveKeyCheck {

    /// Tells an element from another one of the same kind and name. Equal handles are the same element. Made from a value that
    /// never changes, such as an accessibility handle.
    public struct ElementHandle: Equatable, @unchecked Sendable {
        private let value: AnyHashable

        public init<Value: Hashable>(_ value: Value) { self.value = AnyHashable(value) }

        /// What it was made from.
        public var base: Any { value.base }
    }

    /// What a Return or Space would reach, read live.
    public struct Target: Sendable {
        /// The focused element (role, label, enabled), nil when nothing is focused.
        public var focused: UIElementInfo?
        /// The default button of the sheet or window the keys go to.
        public var defaultButton: UIElementInfo?
        /// The text of that sheet or window, nil when it wasn't read (see `needsContainerText`).
        public var containerText: String?
        /// Which elements these are. A reader gives one for every element it names.
        public var focusedHandle: ElementHandle?
        public var defaultButtonHandle: ElementHandle?

        /// The key would press the same buttons, not others of the same name, with the same warning around them. An element without
        /// a handle could be any, so it is never the same.
        public func isSame(as other: Target) -> Bool {
            func same(_ one: UIElementInfo?, _ two: UIElementInfo?, _ handle: ElementHandle?, _ otherHandle: ElementHandle?) -> Bool {
                guard let one, let two else { return one == nil && two == nil }
                return one.role == two.role && one.label == two.label && one.enabled == two.enabled && handle != nil && handle == otherHandle
            }
            return same(focused, other.focused, focusedHandle, other.focusedHandle)
                && same(defaultButton, other.defaultButton, defaultButtonHandle, other.defaultButtonHandle)
                && containerText == other.containerText
        }

        public init(focused: UIElementInfo?, defaultButton: UIElementInfo?, containerText: String? = nil,
                    focusedHandle: ElementHandle? = nil, defaultButtonHandle: ElementHandle? = nil) {
            self.focused = focused
            self.defaultButton = defaultButton
            self.containerText = containerText
            self.focusedHandle = focusedHandle
            self.defaultButtonHandle = defaultButtonHandle
        }
    }

    /// Of the texts around the keys, the one that warns. Each is judged on its own: joined, a long window would push a
    /// dialog's warning past the length that is looked at.
    public static func decisiveText(_ texts: [String]) -> String? {
        texts.first { RiskGate.warning(in: $0) != nil } ?? texts.first
    }

    /// A question for the user before the key, and which approvals already cover it.
    public struct Question: Equatable, Sendable {
        public let text: String
        public let operation: ConsentOperation
        let waiverWords: Set<String>

        /// Whether an approved `confirm` right before this key covers it: the same text (the risk gate
        /// already asked the same question), or a confirm naming the button (`RiskGate.covers`).
        public func isCovered(byConfirm confirm: String) -> Bool {
            confirm == text || RiskGate.covers(confirm, RiskGate.RiskQuestion(text: text, waiverWords: waiverWords))
        }
    }

    /// Fn alone does not rule out pressing a button or sending a message.
    public static func isGuarded(_ combo: KeyCombo) -> Bool {
        combo.modifiers.allSatisfy { $0 == .function } && ["return", "keypadenter", "space"].contains(combo.key)
    }

    /// What `combo` counts as for the button or menu item it reaches, whatever its modifiers: Return, keypad Enter or Space, and
    /// Return for ⌃J, ⌃M and ⌃O. Nil for any other key.
    public static func activatingKey(of combo: KeyCombo) -> String? {
        if ["return", "keypadenter", "space"].contains(combo.key) { return combo.key }
        return RiskGate.wouldRunLine(combo) ? "return" : nil
    }

    /// Whether `key` could press the window's or sheet's default button: Return and keypad Enter do,
    /// unless focus is in a text area (they type a newline there); Space never does. When false (and
    /// `needsContainerText` is false too) the executor skips reading the default button and the sheet.
    public static func defaultButtonCounts(key: String, focused: UIElementInfo?) -> Bool {
        (key == "return" || key == "keypadenter") && focused?.role != "AXTextArea"
    }

    /// The buttons `key` would press: the focused one, and for Return the default button too.
    private static func candidates(key: String, focused: UIElementInfo?,
                                   defaultButton: UIElementInfo?) -> [(element: UIElementInfo, isDefault: Bool)] {
        var result: [(UIElementInfo, Bool)] = []
        if let focused, RiskGate.committingRoles.contains(focused.role), !focused.isTextInput {
            result.append((focused, false))
        }
        if defaultButtonCounts(key: key, focused: focused), let defaultButton, defaultButton.enabled {
            result.append((defaultButton, true))
        }
        return result
    }

    /// Whether the container's text could change the answer: a button the key presses would accept a
    /// warning (`RiskGate.acceptsDialogWarning`) and isn't already risky by its own label. Saves reading
    /// texts for the common Return in a text field with no default button.
    public static func needsContainerText(key: String, focused: UIElementInfo?, defaultButton: UIElementInfo?) -> Bool {
        candidates(key: key, focused: focused, defaultButton: defaultButton).contains { candidate in
            RiskGate.riskyLabel(candidate.element) == nil && RiskGate.acceptsDialogWarning(candidate.element.label)
        }
    }

    /// The buttons `key` presses.
    public static func pressed(key: String, target: Target) -> [UIElementInfo] {
        candidates(key: key, focused: target.focused, defaultButton: target.defaultButton).map(\.element)
    }

    /// The question to ask before pressing `key` ("return", "keypadenter" or "space"), or nil. `asksAboutGrants`: also about a
    /// button that lets an agent do something, without any warning around it.
    public static func question(key: String, target: Target, appName: String, asksAboutGrants: Bool = false) -> Question? {
        questions(key: key, target: target, appName: appName, asksAboutGrants: asksAboutGrants).first
    }

    /// One for every button that needs it.
    static func questions(key: String, target: Target, appName: String, asksAboutGrants: Bool = false) -> [Question] {
        var result: [Question] = []
        for (element, isDefault) in candidates(key: key, focused: target.focused, defaultButton: target.defaultButton) {
            let label = ObservationFormatter.clean(element.label, max: 40)
            if let risky = RiskGate.riskyLabel(element) {
                let text = isDefault
                    ? L10n.format("risk.live_default", appName, risky)
                    : L10n.format("risk.key_focused", risky, appName)
                result.append(Question(text: text, operation: RiskGate.classifyOperation(label: risky), waiverWords: RiskGate.waiverWords(risky)))
                continue
            }
            var inDialog = element
            inDialog.dialog = target.containerText
            if target.containerText != nil, let warning = RiskGate.confirmsWarning(inDialog, in: nil) {
                let text = isDefault
                    ? L10n.format("risk.live_default_warning", appName, label, warning)
                    : L10n.format("risk.key_focused_warning", label, appName, warning)
                result.append(Question(text: text, operation: .submit, waiverWords: []))
            } else if asksAboutGrants, RiskGate.grantsPermission(element) {
                let text = isDefault ? L10n.format("risk.live_default", appName, label) : L10n.format("risk.key_focused", label, appName)
                result.append(Question(text: text, operation: .submit, waiverWords: []))
            }
        }
        return result
    }
}

/// Which approvals cover typing into a password field.
public enum PasswordCheck {
    /// Whether an approved `confirm` covers the executor's password-field prompt for the next command:
    /// only when it says it is about a password. The gate's own questions never do, and neither does a
    /// generic "Fill in the form?".
    public static func confirmCovers(_ message: String) -> Bool {
        let words = Set(RiskGate.words(message))
        return words.contains("password") || words.contains("passcode") || words.contains("passwords")
    }
}

/// Two-pass, quote-blind, linear-time shell scanner backing `RiskGate.dangerousShellMatch(_:)`.
/// Pass 1 runs the ten raw-text rules from 484f821 (linear pipe scanner instead of the quadratic
/// `curl|wget ... | sh` regex). Pass 2 treats quotes, backticks, parens, braces and `$(` as spaces
/// so quoting never hides a command.
private enum ShellCommandScanner {
    typealias Pattern = RiskGate.DangerousShellPattern
    typealias Match = RiskGate.DangerousShellMatch

    private static let legacyRegexes: [(NSRegularExpression, Pattern)] = [
        (#"(^|[\s;&|(])sudo\s"#, .sudo),
        (#"(^|[\s;&|(])rm\s+-[a-zA-Z]*[rf]"#, .rmRecursiveOrForce),
        (#"(^|[\s;&|(])mkfs"#, .mkfs),
        (#"diskutil\s+(erase|partition|zero)"#, .diskutilErase),
        (#"(^|[\s;&|(])dd\s+if="#, .dd),
        (#"chmod\s+-R\s"#, .chmodRecursive),
        (#"chown\s+-R\s"#, .chownRecursive),
        (#":\(\)\s*\{"#, .forkBomb),
        (#"git\s+push\s+(-f|--force)"#, .gitPushForce),
    ].compactMap { p, k in (try? NSRegularExpression(pattern: p)).map { ($0, k) } }

    private struct State {
        var patterns: Set<Pattern> = []
        var firstPattern: Pattern?
        var firstLine: String?
        mutating func record(_ p: Pattern, line: @autoclosure () -> String) {
            if firstPattern == nil { firstPattern = p; firstLine = line() }
            patterns.insert(p)
        }
    }

    static func scan(_ text: String) -> Match? {
        let raw = Array(text.utf8)
        guard !raw.isEmpty else { return nil }
        var state = State()
        let joined = joinContinuations(raw)
        if let off = legacyPipeOffset(raw) {
            state.record(.downloadPipedToShell, line: lineAt(off, in: raw))
        } else if joined.count != raw.count, let off = legacyPipeOffset(joined) { // `curl … \` and `| sh` on the next line
            state.record(.downloadPipedToShell, line: lineAt(off, in: joined))
        }
        let full = NSRange(text.startIndex..., in: text)
        for (rx, kind) in legacyRegexes {
            if let m = rx.firstMatch(in: text, range: full), let r = Range(m.range, in: text) {
                let s = text[r].firstIndex { !$0.isWhitespace } ?? r.lowerBound
                state.record(kind, line: rawLine(text, at: s))
            }
        }
        scanLines(joined, state: &state)
        // A backslash at the end of a comment joins nothing: what follows is a command of its own. A `#` in quotes is no
        // comment, though, so all readings count.
        if joined.count != raw.count {
            scanLines(raw, state: &state)
            let aware = joinContinuations(raw, exceptComments: true)
            if aware.count != joined.count { scanLines(aware, state: &state) }
        }
        guard let first = state.firstPattern, let line = state.firstLine else { return nil }
        return Match(command: line, pattern: first, patterns: state.patterns)
    }

    private static func scanLines(_ b: [UInt8], state: inout State) {
        var i = 0
        while i < b.count {
            var e = i
            while e < b.count && b[e] != 0x0A && b[e] != 0x0D { e += 1 }
            if e > i { scanLine(b[i..<e], state: &state) }
            i = (e < b.count && b[e] == 0x0D && e + 1 < b.count && b[e + 1] == 0x0A) ? e + 2 : e + 1
        }
    }

    /// Linear superset of `(curl|wget)[^\n|]*\|\s*(sudo\s+)?(ba|z)?sh\b`; returns pipe offset on match. Like there, a lone
    /// `\r` ends no line and every Unicode space counts as one.
    private static func legacyPipeOffset(_ b: [UInt8]) -> Int? {
        var sawDL = false, stage: UInt8 = 0, pipeOff = 0, i = 0
        while i < b.count {
            let c = b[i]
            if c == 0x7C {
                if sawDL { stage = 1; pipeOff = i }
                i += i + 1 < b.count && b[i + 1] == 0x26 ? 2 : 1 // `|&` pipes the errors too
                continue
            }
            if c == 0x0A { if stage == 0 { sawDL = false } else if stage == 2 { stage = 3 }; i += 1; continue }
            let space = c == 0x0D || isWS(c) ? 1 : (c < 0xC2 ? 0 : unicodeSpace(b[...], i))
            if space > 0 { if stage == 2 { stage = 3 }; i += space; continue }
            if stage == 1 || stage == 3 {
                if stage == 1 && hasWord(b, i, "sudo") { stage = 2; i += 4; continue }
                if hasWord(b, i, "bash") || hasWord(b, i, "zsh") || hasWord(b, i, "sh") { return pipeOff }
                stage = 0
            }
            if (c == 0x63 && hasPrefix(b, i, "curl")) || (c == 0x77 && hasPrefix(b, i, "wget")) { sawDL = true; i += 4; continue }
            i += 1
        }
        return nil
    }

    /// Joins the lines around an odd `\` before `\r\n`/`\n`/`\r` as a shell does: without a space.
    private static func joinContinuations(_ b: [UInt8], exceptComments: Bool = false) -> [UInt8] {
        var bs = 0, found = false
        for c in b {
            if c == 0x5C { bs += 1 }
            else if (c == 0x0A || c == 0x0D) && (bs & 1 == 1) { found = true; break }
            else { bs = 0 }
        }
        guard found else { return b }
        var out: [UInt8] = []; out.reserveCapacity(b.count)
        bs = 0; var i = 0, inComment = false
        while i < b.count {
            let c = b[i]
            if exceptComments {
                if c == 0x23, out.last.map({ isQBWS($0) || $0 == 0x0A || $0 == 0x0D || $0 == 0x3B }) ?? true { inComment = true }
                if (c == 0x0A || c == 0x0D), inComment { out.append(c); bs = 0; inComment = false; i += 1; continue }
            }
            if (c == 0x0A || c == 0x0D) && (bs & 1 == 1) {
                out.removeLast()
                i = (c == 0x0D && i + 1 < b.count && b[i + 1] == 0x0A) ? i + 2 : i + 1
                bs = 0; continue
            }
            out.append(c); bs = c == 0x5C ? bs + 1 : 0; i += 1
        }
        return out
    }

    private static func scanLine(_ line: ArraySlice<UInt8>, state: inout State) {
        let end = line.endIndex
        var i = line.startIndex, word: [UInt8] = []; word.reserveCapacity(32)
        var lineShell = false, lineProcSub = false, lineEvalC = false, lineCmdSub = false
        // `lineCurl`: a download was named earlier on the line; whatever is written to a file after it may be that download.
        var lineCurl = false, lineDL = false, lineShellC = false, lineHit = false, osa: UInt8 = 0
        var segStart = true, segWrapped = false, segTee = false, pendingRedir = false, segRm = false, segRmEnd = false
        var segFind = false, segFindExec = false, segXargs = false, segShell = false, segSudo = false
        var segDL: UInt8 = 0, segExpectFile = false, segWgetOut = false
        func lineText() -> String { String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces) }
        func hit(_ p: Pattern) { lineHit = true; state.record(p, line: lineText()) }

        while i < end {
            while i < end {
                let b = line[i]
                if isQBWS(b) {
                    if b == 0x60 && lineEvalC { lineCmdSub = true }
                    if b == 0x60 || b == 0x28 || b == 0x29 || b == 0x7B { segStart = true } // a command starts inside, or after `case x in x)`
                    i += 1
                } else if b == 0x24 && i + 1 < end && line[i + 1] == 0x28 { if lineEvalC { lineCmdSub = true }; segStart = true; i += 2 }
                else if b >= 0xC2, case let space = unicodeSpace(line, i), space > 0 { i += space }
                else { break }
            }
            guard i < end else { break }
            let b = line[i]
            if b == 0x3B || b == 0x7C || b == 0x26 {
                if b == 0x26 && i + 1 < end && line[i + 1] == 0x3E { pendingRedir = true; i += 2; continue }
                // `&` with no space on either side is as likely part of an address: the download it belongs to goes on.
                let inAddress = b == 0x26 && i > line.startIndex && i + 1 < end && line[i + 1] != 0x26 && line[i - 1] != 0x26
                    && !isQBWS(line[i - 1]) && !isQBWS(line[i + 1])
                if segDL == 2 && !segWgetOut { lineDL = true }
                segStart = true; segWrapped = false; segTee = false; pendingRedir = false; segRm = false; segRmEnd = false; segFind = false
                segFindExec = false; segXargs = false; segShell = false; segSudo = false
                if !inAddress { segDL = 0; segExpectFile = false; segWgetOut = false }
                i += 1; continue
            }
            if b == 0x3E {
                if i + 1 < end && line[i + 1] == 0x28 { // `>(command)`, also as the target of an earlier `>`
                    if lineCurl { lineDL = true } // also `curl … | tee >(sh)`
                    pendingRedir = false; segStart = true; i += 2; continue
                }
                i += (i + 1 < end && line[i + 1] == 0x3E) ? 2 : 1
                if i < end && line[i] == 0x26 {
                    i += 1; var fd = false
                    while i < end && (isDigit(line[i]) || line[i] == 0x2D) { fd = true; i += 1 }
                    if !fd { pendingRedir = true }
                } else { pendingRedir = true }
                continue
            }
            if b == 0x3C {
                if i + 1 < end && line[i + 1] == 0x28 { if lineShell { lineProcSub = true }; segStart = true; pendingRedir = false; i += 2 } else { i += 1 }
                continue
            }
            word.removeAll(keepingCapacity: true)
            while i < end {
                let c = line[i]
                if c == 0x5C && i + 1 < end
                    && (line[i + 1] == 0x5C || line[i + 1] == 0x3B || line[i + 1] == 0x26 || line[i + 1] == 0x7C) {
                    // `\;` of `find -exec` ends no command; in `\\;` the backslash escapes only the other one.
                    word.append(c); word.append(line[i + 1]); i += 2; continue
                }
                if isQBWS(c) || c == 0x3B || c == 0x7C || c == 0x26 || c == 0x3E || c == 0x3C
                    || (c == 0x24 && i + 1 < end && line[i + 1] == 0x28)
                    || (c >= 0xC2 && unicodeSpace(line, i) > 0) { break }
                word.append(c); i += 1
            }
            guard !word.isEmpty else { continue }
            let cmd = cmdSlice(word)
            if pendingRedir {
                pendingRedir = false
                if segDL != 0 || lineCurl { if isDiscard(word[...]) { if segDL == 2 { segWgetOut = true } } else { lineDL = true } }
                continue
            }
            if segExpectFile {
                segExpectFile = false
                if isDiscard(word[...]) { if segDL == 2 { segWgetOut = true } } else { lineDL = true }
            }
            // After `env`, `nice -n 5` or `X="a"` any later word may be the command: their options aren't parsed.
            let startsCommand = segStart || segWrapped
            if startsCommand {
                segWrapped = segWrapped || goesBeforeCommand(word, cmd: cmd)
                segStart = false
                if lineDL && (isAny(cmd, ["sh", "bash", "zsh", "source", ".", "chmod"]) || isExecPath(word[...])) {
                    hit(.downloadAndExecute)
                }
            }
            if segSudo { segSudo = false; hit(.sudo) }
            // `sudo` in quotes in the middle of a sentence, or in backticks, is a word. A shell runs it quoted all the same,
            // so where a command starts it counts.
            if eq(cmd, "sudo"), i < end {
                let next = line[i]
                segSudo = isWS(next) || next == 0x3E || next == 0x3C || (startsCommand && (next == 0x22 || next == 0x27))
                    || (next == 0x26 && i + 1 < end && line[i + 1] == 0x3E) || unicodeSpace(line, i) > 0
            }
            if cmd.count >= 4 && hasPrefixSlice(cmd, "mkfs") { hit(.mkfs) }
            if segRm && !segRmEnd {
                if eq(word[...], "--") { segRmEnd = true }
                else if isFlag(word, rmOnly: true) { hit(.rmRecursiveOrForce) }
            }
            if eq(cmd, "rm") { segRm = true }
            if segFind {
                if segFindExec { segFindExec = false; if eq(cmd, "rm") { hit(.findDeleteOrExecRm) } }
                else if eq(word[...], "-delete") { hit(.findDeleteOrExecRm) }
                else if isAny(word[...], ["-exec", "-execdir", "-ok", "-okdir"]) { segFindExec = true }
            } else if eq(cmd, "find") { segFind = true }
            if segTee, lineCurl, word[0] != 0x2D, !isDiscard(word[...]) { lineDL = true } else if eq(cmd, "tee") { segTee = true }
            if segXargs && eq(cmd, "rm") { hit(.xargsRm) } else if eq(cmd, "xargs") { segXargs = true }
            if isAny(cmd, ["bash", "zsh", "sh"]) { segShell = true; lineShell = true }
            else if eq(cmd, "source") || eq(cmd, ".") { lineShell = true }
            else if eq(cmd, "eval") { lineEvalC = true }
            else if segShell && isFlag(word, rmOnly: false) { lineEvalC = true; lineShellC = true }
            if eq(cmd, "curl") || eq(cmd, "wget") {
                segDL = eq(cmd, "curl") ? 1 : 2
                lineCurl = true
                segExpectFile = false; segWgetOut = false
                if lineProcSub { hit(.processSubstitutionDownload) }
                if lineCmdSub { hit(.commandSubstitutionDownload) }
            } else if segDL != 0 {
                dlFlag(word, isCurl: segDL == 1, expect: &segExpectFile, dl: &lineDL, out: &segWgetOut)
            }
            if osa > 0 {
                if eqLower(word, "do") { osa = 2 }
                else if osa == 2 && eqLower(word, "shell") { osa = 3 }
                else if osa == 3 && eqLower(word, "script") { hit(.osascriptShellScript); osa = 1 }
                else { osa = 1 }
            } else if eq(cmd, "osascript") { osa = 1 }
        }
        if lineShellC && lineHit { state.record(.shellWrapperCommand, line: lineText()) }
    }

    private static func dlFlag(_ w: [UInt8], isCurl: Bool, expect: inout Bool, dl: inout Bool, out: inout Bool) {
        let lf: StaticString = isCurl ? "--output" : "--output-document"
        let le: StaticString = isCurl ? "--output=" : "--output-document="
        if eq(w[...], lf) { expect = true; return }
        if hasPrefix(w, 0, le) {
            if isDiscard(w[le.utf8CodeUnitCount...]) { if !isCurl { out = true } } else { dl = true }; return
        }
        if isCurl && eq(w[...], "--remote-name") { dl = true; return }
        guard w.count >= 2 && w[0] == 0x2D && w[1] != 0x2D else { return }
        let tgt: UInt8 = isCurl ? 0x6F : 0x4F
        for k in 1..<w.count {
            if isCurl && w[k] == 0x4F { dl = true }
            if w[k] == tgt {
                if k + 1 < w.count { if isDiscard(w[(k + 1)...]) { if !isCurl { out = true } } else { dl = true } }
                else { expect = true }
                return
            }
        }
    }

    /// Whether the word after `word` may still be the command: assignments, shell keywords and programs that run another.
    private static func goesBeforeCommand(_ word: [UInt8], cmd: ArraySlice<UInt8>) -> Bool {
        if isAny(cmd, ["then", "do", "else", "elif", "if", "while", "until", "!", "time", "env", "command", "exec", "nohup",
                       "builtin", "nice", "xargs"]) { return true }
        guard let equals = word.firstIndex(of: 0x3D), equals > 0, !isDigit(word[0]) else { return false }
        return word[..<equals].allSatisfy(isWordChar)
    }

    private static func cmdSlice(_ w: [UInt8]) -> ArraySlice<UInt8> {
        var s = w.startIndex
        while s < w.endIndex && w[s] == 0x5C { s += 1 }
        let t = w[s...]
        guard !t.isEmpty else { return t }
        if t.count == 1 && t[t.startIndex] == 0x2E { return t }
        let lim = min(t.endIndex, t.startIndex + 32)
        if lim - t.startIndex >= 4 {
            for k in (t.startIndex + 1)..<(lim - 2) where t[k] == 0x3A && t[k + 1] == 0x2F && t[k + 2] == 0x2F { return w[0..<0] }
        }
        guard isExecPath(t), let sl = t.lastIndex(of: 0x2F), sl + 1 < t.endIndex else { return t }
        return t[(sl + 1)...]
    }

    private static func isExecPath(_ w: ArraySlice<UInt8>) -> Bool {
        guard let f = w.first else { return false }
        return f == 0x2F || (w.count >= 2 && (f == 0x2E || f == 0x7E) && w[w.startIndex + 1] == 0x2F)
    }
    private static func isDiscard(_ w: ArraySlice<UInt8>) -> Bool { eq(w, "-") || eq(w, "/dev/null") }
    private static func isFlag(_ t: [UInt8], rmOnly: Bool) -> Bool {
        if rmOnly && (eq(t[...], "--recursive") || eq(t[...], "--force")) { return true }
        guard t.count >= 2 && t.count <= 32 && t[0] == 0x2D && t[1] != 0x2D else { return false }
        return t[1...].allSatisfy(isAlpha) && t[1...].contains { rmOnly ? ($0 == 0x72 || $0 == 0x52 || $0 == 0x66) : ($0 == 0x63) }
    }
    private static func rawLine(_ text: String, at i: String.Index) -> String {
        let s = text[..<i].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let e = text[i...].firstIndex(where: \.isNewline) ?? text.endIndex
        return String(text[s..<e]).trimmingCharacters(in: .whitespaces)
    }
    private static func lineAt(_ off: Int, in b: [UInt8]) -> String {
        var s = min(off, b.count), e = s
        while s > 0 && b[s - 1] != 0x0A && b[s - 1] != 0x0D { s -= 1 }
        while e < b.count && b[e] != 0x0A && b[e] != 0x0D { e += 1 }
        return String(decoding: b[s..<e], as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
    private static func hasPrefixSlice(_ b: ArraySlice<UInt8>, _ s: StaticString) -> Bool {
        s.withUTF8Buffer { buf in
            guard b.count >= buf.count else { return false }
            var idx = b.startIndex
            for k in 0..<buf.count { if b[idx] != buf[k] { return false }; idx += 1 }
            return true
        }
    }
    private static func hasPrefix(_ b: [UInt8], _ i: Int, _ s: StaticString) -> Bool {
        s.withUTF8Buffer { buf in
            guard i + buf.count <= b.count else { return false }
            for k in 0..<buf.count where b[i + k] != buf[k] { return false }
            return true
        }
    }
    private static func hasWord(_ b: [UInt8], _ i: Int, _ s: StaticString) -> Bool {
        guard hasPrefix(b, i, s) else { return false }
        let a = i + s.utf8CodeUnitCount
        return a >= b.count || !isWordChar(b[a])
    }
    private static func eq(_ b: ArraySlice<UInt8>, _ s: StaticString) -> Bool {
        s.withUTF8Buffer { buf in
            guard b.count == buf.count else { return false }
            var idx = b.startIndex
            for k in 0..<buf.count { if b[idx] != buf[k] { return false }; idx += 1 }
            return true
        }
    }
    private static func isAny(_ b: ArraySlice<UInt8>, _ list: [StaticString]) -> Bool { list.contains { eq(b, $0) } }
    private static func eqLower(_ b: [UInt8], _ s: StaticString) -> Bool {
        s.withUTF8Buffer { buf in
            guard b.count == buf.count else { return false }
            for k in 0..<buf.count where ((b[k] >= 0x41 && b[k] <= 0x5A) ? b[k] + 32 : b[k]) != buf[k] { return false }
            return true
        }
    }
    /// Length in bytes of the space other than ASCII at `i`, as `\s` of a regular expression sees them; 0 for anything else.
    private static func unicodeSpace(_ b: ArraySlice<UInt8>, _ i: Int) -> Int {
        switch b[i] {
        case 0xC2: return i + 1 < b.endIndex && (b[i + 1] == 0xA0 || b[i + 1] == 0x85) ? 2 : 0
        case 0xE1, 0xE2, 0xE3:
            guard i + 2 < b.endIndex else { return 0 }
            switch (b[i], b[i + 1], b[i + 2]) {
            case (0xE1, 0x9A, 0x80), (0xE2, 0x80, 0x80...0x8A), (0xE2, 0x80, 0xA8), (0xE2, 0x80, 0xA9), (0xE2, 0x80, 0xAF),
                 (0xE2, 0x81, 0x9F), (0xE3, 0x80, 0x80): return 3
            default: return 0
            }
        default: return 0
        }
    }
    private static func isWS(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0B || c == 0x0C }
    private static func isQBWS(_ c: UInt8) -> Bool { isWS(c) || c == 0x27 || c == 0x22 || c == 0x60 || c == 0x28 || c == 0x29 || c == 0x7B || c == 0x7D }
    private static func isAlpha(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    private static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isWordChar(_ c: UInt8) -> Bool { isAlpha(c) || isDigit(c) || c == 0x5F }
}
