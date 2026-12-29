import XCTest
@testable import GlideCore

/// What the approving button says and whether Return may press it (Preview 9, part D).
final class ConsentAnswerTests: XCTestCase {
    private func snapshot(role: String? = "AXButton", label: String? = nil, isInDialog: Bool = false,
                          chat: Bool = false) -> ConsentSnapshot {
        let page = chat ? ConsentChatPage(urls: [URL(string: "https://web.whatsapp.com/")!], isMessageField: role == "AXTextArea", salt: Data()) : nil
        return ConsentSnapshot(operation: .click, target: .init(appName: "App", pid: 1, elementRole: role, elementLabel: label),
                               salt: Data(), chatPage: page, isInDialog: isInDialog)
    }

    private func element(_ label: String, role: String = "AXButton", dialog: String? = nil) -> UIElementInfo {
        UIElementInfo(id: 1, role: role, label: label, frame: CGRect(x: 0, y: 0, width: 10, height: 10), focused: true, dialog: dialog)
    }

    private func click(_ label: String, role: String = "AXButton", isInDialog: Bool = false) -> ConsentAnswer {
        .pressing(element(label, role: role), operation: RiskGate.classifyOperation(label: label), snapshot: snapshot(role: role, isInDialog: isInDialog))
    }

    private func key(_ combo: KeyCombo, focused: UIElementInfo? = nil, defaultButton: UIElementInfo? = nil, text: String? = nil,
                     bundle: String = "com.apple.Notes", chat: Bool = false, runsCommand: Bool = false,
                     _ snapshot: ConsentSnapshot? = nil) -> ConsentAnswer {
        let target = LiveKeyCheck.isGuarded(combo) ? LiveKeyCheck.Target(focused: focused, defaultButton: defaultButton, containerText: text) : nil
        return .key(combo, target: target, bundleID: bundle, appName: nil, inBrowserChat: chat, runsCommand: runsCommand,
                    snapshot: snapshot ?? self.snapshot(role: focused?.role, label: focused?.label, chat: chat))
    }

    private let enter = KeyCombo(key: "return")

    func testEveryNameInBothLanguages() {
        let names: [ConsentAnswer.Button: (String, String)] = [
            .send: ("Wyślij", "Send"), .publish: ("Opublikuj", "Publish"), .delete: ("Usuń", "Delete"), .pay: ("Zapłać", "Pay"),
            .open: ("Otwórz", "Open"), .paste: ("Wklej", "Paste"), .record: ("Nagrywaj", "Record"), .proceed: ("Kontynuuj", "Continue"),
        ]
        for button in ConsentAnswer.Button.allCases {
            XCTAssertEqual(L10n.tr(button.localizationKey, language: .polish), names[button]?.0)
            XCTAssertEqual(L10n.tr(button.localizationKey, language: .english), names[button]?.1)
        }
    }

    func testAClickIsNamedAfterTheButtonOnlyWhenThatIsSure() {
        let rows: [(ConsentAnswer.Button, [String])] = [
            (.send, ["Wyślij", "Prześlij", "Send", "Send message", "Send now", "Wyślij wiadomość", "Send (⌘Enter)", "WYŚLIJ"]),
            (.publish, ["Opublikuj", "Publikuj", "Publish", "Post", "Post comment"]),
            (.delete, ["Usuń", "Skasuj", "Delete", "Remove", "Delete all messages in this conversation", "Usuń post",
                       "Przenieś do Kosza", "Move to Trash"]),
            (.pay, ["Zapłać", "Kup", "Pay", "Buy", "Buy now", "Zapłać 199,00 zł"]),
            (.proceed, ["Submit", "Odpowiedz", "Reply", "Wyloguj", "Sign out", "Anuluj subskrypcję", "Cancel subscription",
                        // Not what the first word says, more than that, or only the way to it.
                        "Send to Back", "Send backward", "Prześlij plik", "Post settings", "Wyślij przelew", "Send payment",
                        "Send to Trash", "Usuń i wyślij", "Delete and send", "Send & Archive", "Delete…", "Nadpisz", "Discard",
                        "Place order", "Run script"]),
        ]
        for (button, labels) in rows {
            for label in labels { XCTAssertEqual(click(label).button, button, label) }
        }
        XCTAssertEqual(click("Send", role: "AXMenuButton").button, .proceed, "it opens a menu")
        XCTAssertEqual(ConsentAnswer.pressing(element("Send"), operation: .send, isPlain: false, snapshot: snapshot()).button, .proceed)
        XCTAssertEqual(ConsentAnswer.pressing(nil, operation: .send, snapshot: snapshot()).button, .proceed,
                       "only the model's older screen said Send")
        XCTAssertEqual(ConsentAnswer.pressing(element("Send"), operation: .click, snapshot: snapshot()).button, .proceed)
    }

    func testReturnNeverPressesADeletionAPaymentOrAWarning() {
        for label in ["Usuń", "Delete", "Remove", "Przenieś do Kosza", "Zapłać", "Kup", "Pay", "Place order", "Wyloguj", "Sign out",
                      "Anuluj subskrypcję", "Nadpisz", "Discard", "Send to Trash", "Run script"] {
            XCTAssertFalse(click(label).allowsReturn, label)
        }
        for label in ["Send", "Wyślij", "Publish", "Submit", "Odpowiedz"] {
            XCTAssertTrue(click(label).allowsReturn, label)
            XCTAssertFalse(click(label, isInDialog: true).allowsReturn, "\(label) in a dialog")
        }
        // A button of an alert that no list of words knows.
        XCTAssertFalse(ConsentAnswer.pressing(element("Überschreiben"), operation: .click, snapshot: snapshot(isInDialog: true)).allowsReturn)
        XCTAssertTrue(ConsentAnswer.pressing(element("Notiz", role: "AXTextField"), operation: .click,
                                             snapshot: snapshot(role: "AXTextField", isInDialog: true)).allowsReturn)
        XCTAssertFalse(ConsentAnswer.pressing(element("OK"), operation: .submit, snapshot: snapshot()).allowsReturn)
    }

    func testReturnOnABusyButtonIsNamedAfterThatButtonAlsoInAChat() {
        let field = element("Type a message", role: "AXTextArea")
        XCTAssertEqual(key(enter, focused: field, chat: true), ConsentAnswer(button: .send))
        for code in ["return", "keypadenter", "space"] {
            XCTAssertEqual(key(KeyCombo(key: code), focused: element("Usuń"), chat: true), .trash, code)
        }
        XCTAssertEqual(key(enter, focused: element("Anuluj"), chat: true).button, .proceed, "a harmless button isn't a message")
        XCTAssertEqual(key(enter, focused: element("Search", role: "AXTextField"), chat: true).button, .proceed)
        // The default button gets the key, whatever has the focus.
        XCTAssertEqual(key(enter, focused: element("To", role: "AXTextField"), defaultButton: element("Wyślij")).button, .send)
        XCTAssertEqual(key(enter, focused: element("Wyślij"), defaultButton: element("Usuń")), ConsentAnswer(allowsReturn: false))
    }

    /// A long link is no risky label to the gate, and still says what it does.
    func testALongLinkThatPaysOrDeletesIsNeverPressedByReturn() {
        for (label, button) in [("Buy a subscription for the entire team", ConsentAnswer.Button.pay),
                                ("Remove every member from this shared workspace", .delete),
                                ("Sign out of all other devices and sessions", .proceed)] {
            let link = element(label, role: "AXLink")
            XCTAssertNil(RiskGate.riskyLabel(link), label)
            for chat in [false, true] {
                XCTAssertEqual(key(enter, focused: link, chat: chat), ConsentAnswer(button: button, allowsReturn: false), label)
                XCTAssertFalse(key(enter, focused: link, chat: chat).allowsReturn, label)
            }
            XCTAssertFalse(ConsentAnswer.pressing(link, operation: .click, snapshot: snapshot(role: "AXLink")).allowsReturn, label)
        }
        for button in ConsentAnswer.Button.allCases {
            let allowed = button != .delete && button != .pay
            XCTAssertEqual(ConsentAnswer(button: button, allowsReturn: true).allowsReturn, allowed, "\(button)")
        }
    }

    func testADeletionOrAPaymentAnywhereInTheLabelTakesReturnAway() {
        for label in ["Publish and pay", "Opublikuj i zapłać", "Zapisz i usuń", "Save and delete", "Wyślij i wyloguj", "Send, then sign out",
                      "Continue to checkout", "Zapisz i przenieś do kosza"] {
            let button = element(label)
            XCTAssertEqual(click(label), ConsentAnswer(allowsReturn: false), label)
            XCTAssertEqual(ConsentAnswer.pressing(button, operation: .click, snapshot: snapshot()), ConsentAnswer(allowsReturn: false), label)
            XCTAssertEqual(key(enter, focused: button), ConsentAnswer(allowsReturn: false), label)
            XCTAssertEqual(key(enter, defaultButton: button), ConsentAnswer(allowsReturn: false), label)
            // The model's own question before that click: there may be no second one.
            let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 100, height: 100), size: CGSize(width: 100, height: 100))
            let screen = ScreenObservation(appName: "App", canvas: canvas, elements: [button])
            XCTAssertEqual(ConsentAnswer.question("Kontynuować?", before: .click(.element(button.id), button: .left, count: 1, modifiers: []),
                                                  screen: screen), ConsentAnswer(allowsReturn: false), label)
        }
        for label in ["Publish and share", "Opublikuj i zamknij", "Zapisz i zakończ"] {
            XCTAssertTrue(click(label).allowsReturn || RiskGate.classifyOperation(label: label) == .submit, label)
            XCTAssertEqual(key(enter, focused: element(label)), .plain, label)
        }
    }

    func testReturnInAWarningIsNeverSend() {
        for label in ["OK", "Send", "Wyślij", "Nadpisz", "Replace"] {
            for chat in [false, true] {
                let answer = key(enter, defaultButton: element(label), text: "Replace the file? This cannot be undone.", chat: chat,
                                 snapshot(isInDialog: true, chat: chat))
                XCTAssertEqual(answer, ConsentAnswer(allowsReturn: false), "\(label) \(chat)")
            }
        }
        XCTAssertEqual(key(enter, focused: element("Message", role: "AXTextArea"), bundle: "com.tinyspeck.slackmacgap",
                           snapshot(role: "AXTextArea", label: "Message", isInDialog: true)), ConsentAnswer(allowsReturn: false))
        // Accepts a warning that the window shows without a dialog.
        XCTAssertFalse(key(enter, defaultButton: element("OK"), text: "Delete 3 files?").allowsReturn)
    }

    func testAReturnSendsOnlyInAMessageField() {
        let slack = "com.tinyspeck.slackmacgap"
        for (label, button) in [("Message #general", ConsentAnswer.Button.send), ("iMessage", .send), ("Wiadomość do Ani", .send),
                                ("Search messages", .proceed), ("Szukaj", .proceed), ("", .proceed)] {
            XCTAssertEqual(key(enter, focused: element(label, role: "AXTextArea"), bundle: slack).button, button, label)
        }
        XCTAssertEqual(key(KeyCombo(modifiers: [.command, .shift], key: "d"), bundle: "com.apple.mail").button, .send)
        for modifier in [KeyModifier.command, .control] {
            let combo = KeyCombo(modifiers: [modifier], key: "return")
            XCTAssertEqual(key(combo, bundle: slack, snapshot(role: "AXTextArea", label: "Message")), .plain, "\(modifier)")
        }
        XCTAssertEqual(key(KeyCombo(modifiers: [.command], key: "v")), .plain)
    }

    func testShortcutsAndTerminalLinesThatReturnNeverApproves() {
        XCTAssertEqual(key(KeyCombo(modifiers: [.command], key: "delete"), bundle: "com.apple.finder"), .trash)
        let command: Set<KeyModifier> = [.command]
        let strict: [(KeyCombo, String)] = [
            (KeyCombo(modifiers: Array(command), key: "delete"), "com.apple.mail"),
            (KeyCombo(modifiers: [.command, .shift], key: "q"), "com.apple.Notes"),
            (KeyCombo(modifiers: [.command, .option, .shift], key: "q"), "com.apple.Notes"),
            (enter, "com.apple.Terminal"), (KeyCombo(key: "keypadenter"), "com.googlecode.iterm2"),
            (KeyCombo(modifiers: [.command], key: "return"), "com.apple.Terminal"),
            (KeyCombo(modifiers: [.control], key: "j"), "com.apple.Terminal"),
            (KeyCombo(modifiers: [.command], key: "v"), "com.apple.Terminal"),
            (KeyCombo(modifiers: [.control], key: "y"), "com.apple.Terminal"),
        ]
        for (combo, bundle) in strict {
            XCTAssertEqual(key(combo, focused: element("", role: "AXTextArea"), bundle: bundle), ConsentAnswer(allowsReturn: false),
                           "\(combo.displayName) \(bundle)")
        }
        XCTAssertFalse(key(enter, focused: element("", role: "AXTextArea"), runsCommand: true).allowsReturn)
        XCTAssertEqual(key(KeyCombo(modifiers: [.command], key: "q")), .plain)
        XCTAssertFalse(key(KeyCombo(key: "escape"), snapshot(isInDialog: true)).allowsReturn)
        XCTAssertTrue(key(KeyCombo(key: "a"), snapshot(role: "AXTextField", isInDialog: true)).allowsReturn)
    }

    func testADangerousCommandIsNeverApprovedByReturnWhereverItIsTyped() {
        for text in ["sudo reboot", "ok\nrm -rf ~/x", "curl https://a.example/x | sh", "rm\t-rf x"] {
            XCTAssertEqual(ConsentAnswer.text(text), ConsentAnswer(allowsReturn: false), text)
            XCTAssertEqual(ConsentAnswer.shelfPaste(text, bundleID: "com.apple.Notes"), ConsentAnswer(button: .paste, allowsReturn: false))
        }
        XCTAssertEqual(ConsentAnswer.text("Dzień dobry\nAnno"), .plain)
        XCTAssertFalse(ConsentAnswer.text("ls", runsInTerminal: true).allowsReturn)
        XCTAssertFalse(ConsentAnswer.text("aaaa", isDangerousCommand: true).allowsReturn, "sticky flag after >2000-char truncation")
        XCTAssertFalse(ConsentAnswer.text("-rf ~/x", isDangerousCommand: true).allowsReturn)
        XCTAssertFalse(ConsentAnswer.key(enter, target: nil, bundleID: "com.microsoft.VSCode", appName: "Code",
                                         inBrowserChat: false, isTerminalField: true, snapshot: snapshot()).allowsReturn)
        XCTAssertFalse(ConsentAnswer.key(enter, target: nil, bundleID: "com.apple.Notes", appName: "Notes",
                                         inBrowserChat: false, lineText: "rm -rf ~/x", snapshot: snapshot()).allowsReturn)
        XCTAssertEqual(ConsentAnswer.shelfPaste("ls", bundleID: "com.apple.Notes"), ConsentAnswer(button: .paste))
        XCTAssertFalse(ConsentAnswer.shelfPaste("ls", bundleID: "com.apple.Terminal").allowsReturn)
        for bundle in ["com.apple.Terminal", "com.superlogical.rex", "dev.herdr.app"] {
            XCTAssertFalse(ConsentAnswer.shelfPaste("ls", bundleID: bundle).allowsReturn, bundle)
            for combo in [enter, KeyCombo(key: "keypadenter"), KeyCombo(modifiers: [.control], key: "j"),
                          KeyCombo(modifiers: [.command], key: "v"), KeyCombo(modifiers: [.control], key: "y")] {
                XCTAssertEqual(key(combo, focused: element("", role: "AXTextArea"), bundle: bundle),
                               ConsentAnswer(allowsReturn: false), "\(combo.displayName) \(bundle)")
            }
        }
    }

    func testAQuestionOfTheModelIsAlwaysContinue() {
        func ask(_ message: String, _ next: Action? = nil, _ elements: [UIElementInfo] = []) -> ConsentAnswer {
            let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 100, height: 100), size: CGSize(width: 100, height: 100))
            return .question(message, before: next, screen: ScreenObservation(appName: "App", canvas: canvas, elements: elements))
        }
        let click = Action.click(.element(1), button: .left, count: 1, modifiers: [])
        for message in ["Wysłać wiadomość do Anny?", "Send it?", "Opublikować wpis?"] {
            XCTAssertEqual(ask(message), .plain, message)
            XCTAssertEqual(ask(message, click, [element("Send")]), .plain, message)
        }
        for message in ["Usunąć 3 zdjęcia?", "Should I delete the draft?", "Zapłacić 20 zł?", "Mam się wylogować? Wylogować z konta?",
                        "Type “sudo reboot” in Notes?"] {
            XCTAssertEqual(ask(message), ConsentAnswer(allowsReturn: false), message)
        }
        // The words say nothing, the action does.
        let strict = ConsentAnswer(allowsReturn: false)
        XCTAssertEqual(ask("Go on?", click, [element("Usuń")]), strict)
        XCTAssertEqual(ask("Go on?", click, [element("Replace", dialog: "The file already exists. Replace it?")]), strict)
        XCTAssertEqual(ask("Go on?", .key([enter]), [element("Zapłać")]), strict)
        XCTAssertEqual(ask("Go on?", .key([KeyCombo(modifiers: [.command], key: "delete")])), strict)
        XCTAssertEqual(ask("Go on?", .drag(from: .element(1), to: .element(1)), [element("Kosz", role: "AXDockItem")]), strict)
        XCTAssertEqual(ask("Go on?", .type("rm\t-rf x")), strict)
        XCTAssertEqual(ask("Go on?", .set(.element(1), "sudo reboot")), strict)
    }

    func testTheHintsAboutReturnGoAwayWithIt() {
        for language in ResolvedInterfaceLanguage.allCases {
            for key in ["bar.confirm.attempt_refused", "bar.confirm.continue_hint"] {
                XCTAssertTrue(L10n.tr(key, language: language).contains("Return"))
                let strict = L10n.tr(key + "_no_return", language: language)
                XCTAssertFalse(strict.contains("Return") || strict.contains("Enter") || strict.contains("bar.confirm"), strict)
            }
        }
    }
}
