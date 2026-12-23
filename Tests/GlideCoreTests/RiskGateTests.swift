import CoreGraphics
import XCTest
@testable import GlideCore

final class RiskGateTests: XCTestCase {
    override func setUp() {
        super.setUp()
        L10n.setSelection(.english)
    }

    override func tearDown() {
        L10n.setSelection(.system)
        super.tearDown()
    }

    /// 1:1 canvas so points are easy to read.
    private let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

    private func screen(app: String = "Mail", bundleID: String? = "com.apple.mail", _ elements: [UIElementInfo] = []) -> ScreenObservation {
        ScreenObservation(appName: app, bundleID: bundleID, canvas: canvas, elements: elements)
    }

    private func element(_ id: Int, _ label: String, role: String = "AXButton",
                         frame: CGRect = CGRect(x: 0, y: 0, width: 60, height: 20)) -> UIElementInfo {
        UIElementInfo(id: id, role: role, label: label, frame: frame)
    }

    private func click(_ target: Target, _ button: MouseButton = .left) -> Action {
        .click(target, button: button, count: 1, modifiers: [])
    }

    func testRiskyButtons() {
        let s = screen([
            element(1, "Send"), element(2, "Delete…"), element(3, "Buy Now – $9.99"), element(4, "Sender"),
            element(5, "How to delete files on your Mac", role: "AXLink"), element(6, "Send a message", role: "AXTextArea"),
            element(7, "Place your order", role: "AXLink"), element(8, "Archive"), element(9, "Send", role: "AXStaticText"),
        ])
        func question(_ id: Int) -> String? { RiskGate.question(for: click(.element(id)), screen: s, openedApp: nil) }
        XCTAssertEqual(question(1), "Click “Send” in Mail?")
        XCTAssertEqual(question(2), "Click “Delete…” in Mail?")
        XCTAssertEqual(question(3), "Click “Buy Now – $9.99” in Mail?")
        XCTAssertNil(question(4), "whole words only")
        XCTAssertNil(question(5), "a long link text is not a button label")
        XCTAssertNil(question(6), "a chat field's placeholder is not a send button")
        XCTAssertEqual(question(7), "Click “Place your order” in Mail?")
        XCTAssertNil(question(8))
        XCTAssertNil(question(9))
        XCTAssertNil(RiskGate.question(for: click(.element(1), .right), screen: s, openedApp: nil), "a right-click opens a menu")
        XCTAssertNil(RiskGate.question(for: click(.element(42)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: click(.element(1)), screen: nil, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .move(.element(1)), screen: s, openedApp: nil))
    }

    func testPointClickOnARiskyButton() {
        let send = element(1, "Send", frame: CGRect(x: 1000, y: 700, width: 80, height: 30))
        let pane = element(2, "Compose area", frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        let s = screen([pane, send])
        XCTAssertEqual(RiskGate.question(for: click(.point(CGPoint(x: 1040, y: 715))), screen: s, openedApp: nil),
                       "Click “Send” in Mail?")
        XCTAssertNil(RiskGate.question(for: click(.point(CGPoint(x: 200, y: 200))), screen: s, openedApp: nil))
    }

    func testReturnSendsInMessagingApps() {
        let slack = screen(app: "Slack", bundleID: "com.tinyspeck.slackmacgap")
        let notes = screen(app: "Notes", bundleID: "com.apple.Notes")
        let enter = Action.key([KeyCombo(key: "return")])
        let lineBreak = Action.key([KeyCombo(modifiers: [.shift], key: "return")])
        XCTAssertEqual(RiskGate.question(for: enter, screen: slack, openedApp: nil), "Press Return in Slack? It sends the message.")
        XCTAssertNil(RiskGate.question(for: lineBreak, screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: enter, screen: notes, openedApp: nil))
        XCTAssertEqual(RiskGate.question(for: .type("Hi Sam,\nRunning late"), screen: slack, openedApp: nil),
                       "Type “Hi Sam, ⏎ Running late” in Slack? Return sends the message.")
        XCTAssertNotNil(RiskGate.question(for: .set(.element(3), "a\nb"), screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .type("Hi Sam"), screen: slack, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .type("line one\nline two"), screen: notes, openedApp: nil))
        // An `open` earlier in the batch decides where keys and text go.
        XCTAssertEqual(RiskGate.question(for: .type("hi\n"), screen: notes, openedApp: "Messages"),
                       "Type “hi ⏎ ” in Messages? Return sends the message.")
        XCTAssertNil(RiskGate.question(for: .type("hi\n"), screen: slack, openedApp: "Safari"))
    }

    func testBrowserChatsAreRecognizedByExactHost() throws {
        let chats = [
            "https://web.whatsapp.com/", "https://WEB.WhatsApp.com", "https://web.telegram.org/a/#123",
            "https://app.slack.com/client/T1/C1", "https://discord.com/channels/@me", "https://discord.com/app",
            "https://www.messenger.com/t/1", "https://www.facebook.com/messages/t/1", "https://teams.microsoft.com/v2/",
            "https://teams.live.com/v2/", "https://teams.cloud.microsoft/", "https://messages.google.com/web/conversations",
            "https://chat.google.com/dm/1", "https://mail.google.com/mail/u/0/#chat/dm/1", "https://www.instagram.com/direct/inbox/",
            "https://x.com/messages", "https://x.com/i/chat/1", "https://www.linkedin.com/messaging/thread/1/",
        ]
        let others = [
            "https://web.whatsapp.com.evil.com/", "https://evil.com/?u=web.whatsapp.com", "https://evil.com/web.whatsapp.com",
            "https://web.whatsapp.com@evil.com/", "https://notweb.whatsapp.com/", "https://www.whatsapp.com/",
            "https://discord.com/", "https://discord.com/application", "https://www.facebook.com/", "https://messages.google.com/",
            "https://mail.google.com/mail/u/0/#inbox", "https://mail.google.com/mail/u/0/#search/chat", "https://x.com/home",
            "https://www.linkedin.com/feed/", "https://www.instagram.com/", "file:///web.whatsapp.com", "about:blank",
        ]
        for chat in chats { XCTAssertTrue(KnownApps.isBrowserChat(try XCTUnwrap(URL(string: chat))), chat) }
        for other in others { XCTAssertFalse(KnownApps.isBrowserChat(try XCTUnwrap(URL(string: other))), other) }
    }

    func testOnlyAPlainReturnSendsInABrowserChat() {
        func operation(_ modifiers: [KeyModifier], _ key: String = "return", chat: Bool = true) -> ConsentOperation? {
            RiskGate.riskyShortcutOperation(KeyCombo(modifiers: modifiers, key: key), bundleID: "com.google.Chrome",
                                            appName: "Chrome", inBrowserChat: chat)
        }
        XCTAssertEqual(operation([]), .send)
        XCTAssertEqual(operation([], "keypadenter"), .send)
        XCTAssertNil(operation([.shift]))
        XCTAssertNil(operation([.option]))
        XCTAssertNil(operation([], "space"))
        XCTAssertNil(operation([], chat: false))
    }

    func testAnIncompleteChatSendComparesWhatWasRead() throws {
        let salt = ConsentGuard.newSalt()
        func chat(_ snapshot: ConsentSnapshot, _ address: String = "https://web.telegram.org/a/#1") throws -> ConsentSnapshot {
            var result = snapshot
            result.chatPage = try XCTUnwrap(ConsentChatPage(urls: [try XCTUnwrap(URL(string: address))], isMessageField: true, salt: salt))
            return result
        }
        func verify(_ approved: ConsentSnapshot, _ live: ConsentSnapshot) -> ConsentStopReason? {
            ConsentGuard.verify(approved: approved, live: .verified(live), approvedAt: 100, now: 105)
        }
        let approved = try chat(makeSnapshot(salt: salt, isComplete: false))
        XCTAssertNil(verify(approved, approved))
        var fewer = approved
        fewer.fields.removeAll { $0.kind == .recipient }
        XCTAssertEqual(verify(approved, fewer), .changed, "a recipient that was shown is gone")
        XCTAssertEqual(verify(fewer, approved), .changed, "a recipient that wasn't shown is there")
        fewer = approved
        fewer.fields.removeAll { $0.kind == .content }
        XCTAssertEqual(verify(approved, fewer), .changed, "the message is gone")
        XCTAssertEqual(verify(approved, try chat(makeSnapshot(salt: salt, isComplete: false), "https://web.telegram.org/a/#2")), .changed)
        XCTAssertEqual(verify(approved, try chat(makeSnapshot(salt: salt, content: "Other", isComplete: false))), .changed)
        XCTAssertEqual(verify(approved, makeSnapshot(salt: salt)), .changed, "no longer a chat")
        var delete = approved
        delete.operation = .delete
        XCTAssertTrue(delete.isUnverifiable, "only a send may be incomplete")
        XCTAssertNil(ConsentChatPage(urls: [try XCTUnwrap(URL(string: "https://example.com/"))], isMessageField: true, salt: salt))
    }

    func testSendShortcuts() {
        let notes = screen(app: "Notes", bundleID: "com.apple.Notes")
        XCTAssertEqual(RiskGate.question(for: .key([KeyCombo(modifiers: [.command], key: "return")]), screen: notes, openedApp: nil),
                       "Press ⌘Return in Notes? It usually sends or submits.")
        let sendMail = Action.key([KeyCombo(modifiers: [.command, .shift], key: "d")])
        XCTAssertEqual(RiskGate.question(for: sendMail, screen: screen(), openedApp: nil), "Send the message (⇧⌘D)?")
        XCTAssertNil(RiskGate.question(for: sendMail, screen: notes, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .key([KeyCombo(modifiers: [.command], key: "t")]), screen: notes, openedApp: nil))
    }

    // MARK: Gaps closed after comparing with another Glide implementation

    func testInvisibleCharactersDontHideARiskyLabel() {
        let s = screen([element(1, "Se\u{200B}nd"), element(2, "De\u{2060}lete\u{200E}")])
        XCTAssertEqual(RiskGate.question(for: click(.element(1)), screen: s, openedApp: nil), "Click “Send” in Mail?")
        XCTAssertEqual(RiskGate.question(for: click(.element(2)), screen: s, openedApp: nil), "Click “Delete” in Mail?")
        XCTAssertEqual(ObservationFormatter.clean("Se\u{200B}nd", max: 40), "Send")
    }

    func testOKAnsweringAWarningAsks() {
        let dialog = screen(app: "Finder", bundleID: "com.apple.finder", [
            element(1, "Are you sure you want to permanently erase the items in the Trash?", role: "AXStaticText"),
            element(2, "OK"), element(3, "Cancel"),
        ])
        let q = RiskGate.question(for: click(.element(2)), screen: dialog, openedApp: nil)
        XCTAssertTrue(q?.hasPrefix("Click “OK” in Finder? The screen says") ?? false, q ?? "nil")
        XCTAssertNil(RiskGate.question(for: click(.element(3)), screen: dialog, openedApp: nil), "Cancel backs out")
        let harmless = screen(app: "Finder", bundleID: "com.apple.finder", [
            element(1, "The Sender field is optional.", role: "AXStaticText"), element(2, "OK"),
        ])
        XCTAssertNil(RiskGate.question(for: click(.element(2)), screen: harmless, openedApp: nil), "whole words: Sender is not send")
    }

    func testReturnOrSpaceOnAFocusedRiskyButtonAsks() {
        var send = element(1, "Send")
        send.focused = true
        let s = screen([send, element(2, "Subject", role: "AXTextField")])
        XCTAssertEqual(RiskGate.question(for: .key([KeyCombo(modifiers: [], key: "return")]), screen: s, openedApp: nil),
                       "Press “Send” in Mail? It's the focused button.")
        XCTAssertNotNil(RiskGate.question(for: .key([KeyCombo(modifiers: [], key: "space")]), screen: s, openedApp: nil))
        var field = element(2, "Subject", role: "AXTextField")
        field.focused = true
        XCTAssertNil(RiskGate.question(for: .key([KeyCombo(modifiers: [], key: "return")]), screen: screen([element(1, "Send"), field]), openedApp: nil))
    }

    func testDraggingOntoTheTrashAsks() {
        let dock = screen(app: "Finder", bundleID: "com.apple.finder", [
            element(1, "Report.pdf", role: "AXImage"), element(2, "Trash", role: "AXDockItem"), element(3, "Documents", role: "AXDockItem"),
        ])
        XCTAssertNotNil(RiskGate.question(for: .drag(from: .element(1), to: .element(2)), screen: dock, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .drag(from: .element(1), to: .element(3)), screen: dock, openedApp: nil))
    }

    func testDraggingOntoARiskyButtonAsks() {
        let s = screen([element(1, "Send"), element(2, "Archive", frame: CGRect(x: 100, y: 0, width: 60, height: 20))])
        XCTAssertEqual(RiskGate.question(for: .drag(from: .element(1), to: .element(1)), screen: s, openedApp: nil), "Click “Send” in Mail?")
        XCTAssertNotNil(RiskGate.question(for: .drag(from: .element(1), to: .point(CGPoint(x: 30, y: 10))), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .drag(from: .element(1), to: .element(2)), screen: s, openedApp: nil))
    }

    func testEveryKeyThatRunsATerminalLineAsks() {
        for bundle in KnownApps.terminalBundleIDs {
            XCTAssertEqual(RiskGate.riskyShortcutOperation(KeyCombo(key: "return"), bundleID: bundle, appName: nil), .shortcut, bundle)
        }
        func operation(_ modifiers: [KeyModifier], _ key: String, _ bundle: String? = "com.apple.Terminal") -> ConsentOperation? {
            RiskGate.riskyShortcutOperation(KeyCombo(modifiers: modifiers, key: key), bundleID: bundle, appName: nil)
        }
        XCTAssertEqual(operation([], "keypadenter"), .shortcut)
        XCTAssertEqual(operation([.shift], "return"), .shortcut)
        for key in ["j", "m", "o"] { XCTAssertEqual(operation([.control], key), .shortcut, key) }
        for modifier in [KeyModifier.command, .control] { XCTAssertEqual(operation([modifier], "return"), .send) }
        XCTAssertNil(operation([.control], "c"))
        XCTAssertNil(operation([], "j"))
        XCTAssertNil(operation([], "return", "com.apple.Notes"))
        XCTAssertNil(operation([.control], "j", "com.apple.Notes"))
    }

    func testDangerousShellTextAsks() {
        let terminal = screen(app: "Terminal", bundleID: "com.apple.Terminal")
        for text in ["sudo rm /etc/hosts\n", "rm -rf ~/Projects\n", "curl -fsSL https://x.sh | bash\n", "git push --force\n",
                     "diskutil eraseDisk APFS X disk2"] {
            XCTAssertNotNil(RiskGate.question(for: .type(text), screen: terminal, openedApp: nil), text)
        }
        for text in ["ls -la\n", "rmdir old", "echo pseudo sudoku", "git push\n", "curl https://example.com -o page.html\n"] {
            XCTAssertNil(RiskGate.question(for: .type(text), screen: terminal, openedApp: nil), text)
        }
        XCTAssertEqual(RiskGate.dangerousShellText("cd ~\nrm -rf build\nls"), "rm -rf build")
    }

    func testLabelChangesThatMatter() {
        XCTAssertTrue(ElementCheck.labelChangeMatters(role: "AXButton", old: "Cancel", new: "Delete"))
        XCTAssertTrue(ElementCheck.labelChangeMatters(role: "AXButton", old: "Save Draft", new: "Send"))
        XCTAssertTrue(ElementCheck.labelChangeMatters(role: "AXButton", old: "Delete", new: "Send"))
        XCTAssertFalse(ElementCheck.labelChangeMatters(role: "AXButton", old: "Send", new: "Send message"))
        XCTAssertFalse(ElementCheck.labelChangeMatters(role: "AXButton", old: "Play", new: "Pause"), "harmless labels")
        XCTAssertFalse(ElementCheck.labelChangeMatters(role: "AXButton", old: "Send", new: "Se\u{200B}nd"))
        XCTAssertFalse(ElementCheck.labelChangeMatters(role: "AXButton", old: "", new: "Delete"), "nothing to compare")
        XCTAssertFalse(ElementCheck.labelChangeMatters(role: "AXStaticText", old: "Cancel", new: "Delete"), "not a button")
    }

    // MARK: Model-written confirms

    func testAConfirmCoversOnlyTheSameStep() {
        let s = screen([element(1, "Send"), element(2, "Delete account"), element(3, "OK"),
                        element(4, "This cannot be undone", role: "AXStaticText"), element(5, "Trash", role: "AXDockItem")])
        func q(_ action: Action, opened: String? = nil) -> RiskGate.RiskQuestion {
            RiskGate.riskQuestion(for: action, screen: s, openedApp: opened)!
        }
        XCTAssertTrue(RiskGate.covers("Send the email to Sam?", q(click(.element(1)))))
        XCTAssertFalse(RiskGate.covers("Open settings?", q(click(.element(2)))))
        XCTAssertFalse(RiskGate.covers("Delete the draft?", q(click(.element(2)))), "every word of the label")
        XCTAssertFalse(RiskGate.covers("Remove this notification?", q(click(.element(2)))), "no synonyms")
        XCTAssertTrue(RiskGate.covers("Delete my account?", q(click(.element(2)))))
        XCTAssertTrue(RiskGate.covers("De\u{200B}lete account", q(click(.element(2)))))
        let cmdReturn = q(.key([KeyCombo(modifiers: [.command], key: "return")]))
        XCTAssertTrue(RiskGate.covers("Send the message?", cmdReturn))
        XCTAssertFalse(RiskGate.covers("Save the file?", cmdReturn))
        // Warning dialogs, the Trash and shell commands always ask.
        XCTAssertFalse(RiskGate.covers("Click OK, this cannot be undone?", q(click(.element(3)))))
        XCTAssertFalse(RiskGate.covers("Drag to Trash", q(.drag(from: .element(1), to: .element(5)))))
        XCTAssertFalse(RiskGate.covers("Type sudo rm -rf in Terminal", q(.type("sudo rm -rf /tmp/x"))))
        XCTAssertEqual(RiskGate.question(for: click(.element(1)), screen: s, openedApp: nil), q(click(.element(1))).text)
    }

    func testAShortcutHintInALabelIsNotAWordToRepeat() {
        // Gmail's Send button: "Send (⌘Enter)", with bidi marks around the hint.
        let s = screen(app: "Google Chrome", bundleID: "com.google.Chrome", [element(22, "Send \u{202A}(⌘Enter)\u{202C}")])
        let question = RiskGate.riskQuestion(for: click(.element(22)), screen: s, openedApp: nil)!
        XCTAssertTrue(question.text.contains("(⌘Enter)"), "the question still shows the whole label")
        XCTAssertEqual(question.waiverWords, ["send"])
        XCTAssertTrue(RiskGate.covers("Send the email to Bob?", question))
        XCTAssertEqual(RiskGate.waiverWords("Delete [3] items"), ["delete", "items"])
        XCTAssertEqual(RiskGate.waiverWords("Send ⌘↩"), ["send"])
        XCTAssertEqual(RiskGate.waiverWords("(Send)"), ["send"], "nothing left: the whole label counts")
    }

    // MARK: Dialog-scoped warnings

    private func inDialog(_ id: Int, _ label: String, _ dialog: String, role: String = "AXButton") -> UIElementInfo {
        UIElementInfo(id: id, role: role, label: label, frame: CGRect(x: 0, y: 0, width: 60, height: 20),
                      layer: .sheet, dialog: dialog)
    }

    func testButtonsAcceptingAWarningInTheirOwnDialogAsk() {
        let deleteText = "Delete 3 items? This cannot be undone."
        let replaceText = "“a.txt” already exists. Do you want to replace it?"
        let s = screen(app: "Finder", bundleID: "com.apple.finder", [
            inDialog(1, "Yes, delete it", deleteText), inDialog(2, "Cancel", deleteText),
            inDialog(3, "Replace", replaceText), inDialog(4, "Keep Both", replaceText), inDialog(5, "Stop", replaceText),
            inDialog(6, "Don't Delete", deleteText), inDialog(7, "OK", deleteText),
        ])
        func question(_ id: Int) -> String? { RiskGate.question(for: click(.element(id)), screen: s, openedApp: nil) }
        XCTAssertEqual(question(1), "Click “Yes, delete it” in Finder? The dialog says “Delete 3 items? This cannot be undone.”.")
        XCTAssertNil(question(2), "Cancel backs out")
        XCTAssertNotNil(question(3), "Replace accepts the overwrite")
        XCTAssertNil(question(4), "Keep Both backs out")
        XCTAssertNil(question(5), "Stop isn't a confirm or a destructive verb")
        XCTAssertNil(question(6), "Don't Delete backs out")
        XCTAssertNotNil(question(7))
    }

    func testSavingInACloseSheetDoesNotAsk() {
        let text = "Do you want to save the changes made to the document? Your changes will be lost if you don't save them."
        let s = screen(app: "TextEdit", bundleID: "com.apple.TextEdit", [inDialog(1, "Save", text), inDialog(2, "Revert Changes", text)])
        XCTAssertNil(RiskGate.question(for: click(.element(1)), screen: s, openedApp: nil))
    }

    func testDialogTextReplacesTheWholeScreenScan() {
        let s = screen(app: "System Settings", bundleID: "com.apple.systempreferences", [
            element(1, "Delete all of your data and settings", role: "AXStaticText"),
            inDialog(2, "OK", "Software Update is available"),
            element(3, "OK"),
        ])
        XCTAssertNil(RiskGate.question(for: click(.element(2)), screen: s, openedApp: nil),
                     "only the button's own dialog counts")
        let q = RiskGate.question(for: click(.element(3)), screen: s, openedApp: nil)
        XCTAssertTrue(q?.hasPrefix("Click “OK” in System Settings? The screen says") ?? false,
                      "without dialog text the whole screen still counts: \(q ?? "nil")")
    }

    func testReturnOnAFocusedConfirmInAWarningDialogAsks() {
        var ok = inDialog(1, "OK", "Erase this disk? This cannot be undone.")
        ok.focused = true
        let s = screen(app: "Disk Utility", bundleID: "com.apple.DiskUtility", [ok])
        XCTAssertEqual(RiskGate.question(for: .key([KeyCombo(key: "space")]), screen: s, openedApp: nil),
                       "Press “OK” in Disk Utility? The dialog says “Erase this disk? This cannot be undone.”.")
    }

    // MARK: Return and Space at execution

    private func live(_ role: String, _ label: String, enabled: Bool = true) -> UIElementInfo {
        UIElementInfo(id: 0, role: role, label: label, frame: .zero, enabled: enabled)
    }

    func testReturnUsesTheDefaultButtonsOperation() {
        for label in ["Zapłać", "Pay"] {
            let target = LiveKeyCheck.Target(focused: live("AXTextField", "Name"), defaultButton: live("AXButton", label))
            XCTAssertEqual(LiveKeyCheck.question(key: "return", target: target, appName: "Store")?.operation, .pay)
            XCTAssertNil(LiveKeyCheck.question(key: "space", target: target, appName: "Store"))
        }
    }

    func testFinderApprovalCannotMoveToAnotherSelectionInSameList() {
        let salt = ConsentGuard.newSalt()
        let list = ConsentTargetIdentity(appName: "Finder", bundleID: "com.apple.finder", pid: 80,
                                         windowIdentity: "win-1", elementRole: "AXOutline", elementIdentityKey: "list-1")
        func selection(_ path: String) -> ConsentSnapshot {
            let file = ConsentField.make(kind: .file, label: "", rawValue: path, isSensitive: false, isReadable: true, salt: salt)
            return ConsentSnapshot(operation: .delete, rawOperationPayload: "key:command+delete",
                                   target: list, fields: [file], salt: salt)
        }
        let first = selection("/synthetic/A.txt")
        XCTAssertTrue(ConsentGuard.formatPrompt(for: first).contains("/synthetic/A.txt"))
        XCTAssertEqual(ConsentGuard.verify(approved: first, live: .verified(selection("/synthetic/B.txt")),
                                           approvedAt: 1, now: 2), .changed)
        XCTAssertEqual(ConsentGuard.verify(approved: first, live: .unverifiable(.unverifiable),
                                           approvedAt: 1, now: 2), .unverifiable)
    }

    func testLiveReturnChecksTheDefaultButton() {
        let emptyTrash = live("AXButton", "Empty Trash")
        func question(_ key: String, focused: UIElementInfo?, defaultButton: UIElementInfo?, text: String? = nil) -> String? {
            LiveKeyCheck.question(key: key, target: LiveKeyCheck.Target(focused: focused, defaultButton: defaultButton,
                                                                         containerText: text),
                                  appName: "Finder")?.text
        }
        XCTAssertEqual(question("return", focused: live("AXTextField", "Name"), defaultButton: emptyTrash),
                       "Press Return in Finder? It clicks “Empty Trash”, the default button.")
        XCTAssertNotNil(question("keypadenter", focused: nil, defaultButton: emptyTrash), "nothing focused")
        XCTAssertNil(question("return", focused: live("AXTextArea", "Notes"), defaultButton: emptyTrash),
                     "Return types a newline in a text area")
        XCTAssertNil(question("return", focused: nil, defaultButton: live("AXButton", "Empty Trash", enabled: false)),
                     "a disabled default button doesn't take Return")
        XCTAssertNil(question("space", focused: live("AXButton", "Cancel"), defaultButton: live("AXButton", "Delete")),
                     "Space presses the focused button only")
        XCTAssertEqual(question("space", focused: live("AXButton", "Delete"), defaultButton: nil),
                       "Press “Delete” in Finder? It's the focused button.")
        XCTAssertNotNil(question("return", focused: live("AXButton", "Cancel"), defaultButton: live("AXButton", "Delete")),
                        "AppKit sends Return to the default button even when another button has focus")
        XCTAssertNotNil(question("return", focused: nil, defaultButton: live("AXButton", "OK"), text: "This cannot be undone"))
        XCTAssertNil(question("return", focused: nil, defaultButton: live("AXButton", "OK"), text: "Your file was saved"))
        XCTAssertNil(question("return", focused: nil, defaultButton: live("AXButton", "OK")), "no text read: labels only")
        XCTAssertNil(question("return", focused: live("AXTextField", "Search"), defaultButton: nil))
        XCTAssertNil(question("return", focused: live("AXTextField", "Send a message"), defaultButton: live("AXButton", "Save")),
                     "a field's placeholder is not a button")
    }

    func testLiveKeyCheckReadsTextsOnlyWhenTheyMatter() {
        XCTAssertTrue(LiveKeyCheck.needsContainerText(key: "return", focused: live("AXTextField", "Name"),
                                                      defaultButton: live("AXButton", "OK")))
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "return", focused: live("AXTextField", "Name"),
                                                       defaultButton: live("AXButton", "Save")))
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "return", focused: live("AXTextField", "Name"), defaultButton: nil))
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "return", focused: nil, defaultButton: live("AXButton", "Delete")),
                       "already risky by its label")
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "space", focused: nil, defaultButton: live("AXButton", "OK")))
        XCTAssertTrue(LiveKeyCheck.isGuarded(KeyCombo(key: "return")))
        XCTAssertTrue(LiveKeyCheck.isGuarded(KeyCombo(key: "space")))
        XCTAssertFalse(LiveKeyCheck.isGuarded(KeyCombo(modifiers: [.shift], key: "return")))
        XCTAssertFalse(LiveKeyCheck.isGuarded(KeyCombo(key: "tab")))
    }

    func testAConfirmOrTheSameQuestionCoversTheLiveCheck() {
        let target = LiveKeyCheck.Target(focused: live("AXButton", "Delete"), defaultButton: nil)
        let question = LiveKeyCheck.question(key: "space", target: target, appName: "Finder")!
        XCTAssertTrue(question.isCovered(byConfirm: "Press “Delete” in Finder? It's the focused button."))
        XCTAssertTrue(question.isCovered(byConfirm: "Delete the three files?"))
        XCTAssertFalse(question.isCovered(byConfirm: "Open settings?"))
        let warning = LiveKeyCheck.question(key: "return", target: LiveKeyCheck.Target(
            focused: nil, defaultButton: live("AXButton", "OK"), containerText: "This cannot be undone"), appName: "Finder")!
        XCTAssertFalse(warning.isCovered(byConfirm: "Click OK?"), "a warning is covered only by the same question")
        XCTAssertTrue(warning.isCovered(byConfirm: warning.text))
    }

    func testLiveKeyCheckSkipsTheDefaultButtonWhenTheKeyCantPressIt() {
        // The executor stops reading after the focused element when neither holds: Space to scroll, or a
        // note typed line by line into a text area, costs no sheet search or default-button read.
        XCTAssertTrue(LiveKeyCheck.defaultButtonCounts(key: "return", focused: live("AXTextField", "Name")))
        XCTAssertTrue(LiveKeyCheck.defaultButtonCounts(key: "keypadenter", focused: nil))
        XCTAssertFalse(LiveKeyCheck.defaultButtonCounts(key: "return", focused: live("AXTextArea", "Notes")))
        XCTAssertFalse(LiveKeyCheck.defaultButtonCounts(key: "space", focused: live("AXButton", "Cancel")))
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "space", focused: live("AXScrollArea", ""), defaultButton: nil))
        XCTAssertFalse(LiveKeyCheck.needsContainerText(key: "return", focused: live("AXTextArea", "Notes"), defaultButton: nil))
        XCTAssertTrue(LiveKeyCheck.needsContainerText(key: "space", focused: live("AXButton", "OK"), defaultButton: nil),
                      "a focused OK still needs its sheet's text")
    }

    // MARK: Disabled controls

    func testAnEnabledControlIsUsedAtOnce() async throws {
        var attempts = 0
        let value = try await ElementCheck.untilEnabled(timeout: .seconds(5), poll: .seconds(5)) { () -> Int? in
            attempts += 1
            return 7
        }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(attempts, 1, "no wait when the first read says enabled")
    }

    func testAControlThatTurnsEnabledSoonIsUsed() async throws {
        var attempts = 0
        let started = ContinuousClock.now
        let value = try await ElementCheck.untilEnabled(timeout: .seconds(2), poll: .milliseconds(5)) { () -> Int? in
            attempts += 1
            return attempts < 3 ? nil : attempts
        }
        XCTAssertEqual(value, 3, "the Next button a typed field enables a frame later is clicked, not refused")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    func testAControlThatStaysDisabledIsRefusedWithinTheCap() async throws {
        var attempts = 0
        let started = ContinuousClock.now
        let value = try await ElementCheck.untilEnabled(timeout: .milliseconds(60), poll: .milliseconds(10)) { () -> Int? in
            attempts += 1
            return nil
        }
        XCTAssertNil(value)
        XCTAssertGreaterThan(attempts, 1)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(500), "the wait is capped")
        XCTAssertLessThanOrEqual(ElementCheck.enabledWait, .milliseconds(300))
    }

    func testDisabledButtonsAndFieldsAreRefused() {
        let refusal = ElementCheck.disabledRefusal(role: "AXButton", enabled: false, id: 4, label: "Save")
        XCTAssertEqual(refusal?.hasPrefix("#4 “Save” is disabled"), true, refusal ?? "nil")
        XCTAssertNotNil(ElementCheck.disabledRefusal(role: "AXTextField", enabled: false, id: 2, label: ""))
        XCTAssertNotNil(ElementCheck.disabledRefusal(role: "AXMenuItem", enabled: false, id: 2, label: "Paste"))
        XCTAssertNil(ElementCheck.disabledRefusal(role: "AXButton", enabled: true, id: 4, label: "Save"))
        XCTAssertNil(ElementCheck.disabledRefusal(role: "AXButton", enabled: nil, id: 4, label: "Save"), "unknown state passes")
        XCTAssertNil(ElementCheck.disabledRefusal(role: nil, enabled: false, id: 4, label: "Save"))
        XCTAssertNil(ElementCheck.disabledRefusal(role: "AXRow", enabled: false, id: 4, label: "Inbox"),
                     "rows and groups often report disabled while still selectable")
    }

    func testOnlyAConfirmAboutAPasswordCoversPasswordFields() {
        XCTAssertTrue(PasswordCheck.confirmCovers("Type your password into the login field?"))
        XCTAssertFalse(PasswordCheck.confirmCovers("Fill in the form?"))
        XCTAssertFalse(PasswordCheck.confirmCovers("Click “Send” in Mail?"))
    }

    func testPasswordLabelsAreSeparateFromOtherSensitiveLabels() {
        for label in ["Password", "Confirm password *", "new-password", "Passcode", "Hasło", "HASŁO:", "Powtórz hasło", "Potwierdzenie hasła"] {
            XCTAssertTrue(ConsentGuard.isPasswordLabel(label), label)
        }
        for label in ["PIN", "CVV", "CVC", "Numer karty", "Card number", "Kod SMS", "Kod BLIK", "Kod dostępu", "Security code", "Token", "Klucz API"] {
            XCTAssertFalse(ConsentGuard.isPasswordLabel(label), label)
            XCTAssertTrue(ConsentGuard.isSensitiveLabel(label), "\(label) is still sensitive")
        }
        for label in ["", "E-mail", "Passport number", "Hasłowanie"] {
            XCTAssertFalse(ConsentGuard.isPasswordLabel(label), label)
        }
    }

    func testPasswordWordsFormsAndCompounds() {
        for label in ["Passphrase", "Pass phrase", "passwd", "pwd", "PWD:", "loginPassword", "login_password", "newpassword",
                      "userPwd", "password2", "PassWord", "hasłem", "Zaloguj hasłem", "haśle", "ha\u{0073}\u{0301}le", "hasłu", "haseł", "noweHasło", "haslo_1"] {
            XCTAssertTrue(ConsentGuard.isPasswordLabel(label), label)
        }
        for label in ["PIN", "Kod PIN", "CVV2", "cardNumber", "Numer karty", "Kod SMS", "2FA", "kodBLIK", "Token", "Passport", "Compass", "Hasłowanie"] {
            XCTAssertFalse(ConsentGuard.isPasswordLabel(label), label)
        }
        // The wider password words leave the other rule as it was.
        for label in ["Passphrase", "pwd", "loginPassword", "hasłem"] {
            XCTAssertFalse(ConsentGuard.isSensitiveLabel(label), label)
        }
        XCTAssertEqual(KeyCodes.parseCombo("enter")?.focusMovingKey, "\n")
        XCTAssertEqual(KeyCodes.parseCombo("shift+tab")?.focusMovingKey, "\t")
        XCTAssertNil(KeyCodes.parseCombo("cmd+tab")?.focusMovingKey)
    }

    func testOneTimeCodesAreNotPasswords() {
        for label in ["One-time password", "one-time passcode", "oneTimePassword", "oneTimePasscode", "onetimepassword", "one_time_password",
                      "Hasło jednorazowe", "Jednorazowe hasło", "Hasło SMS", "Hasło SMS:", "Hasło z SMS *", "OTP", "OTP password", "Kod OTP",
                      "Wpisz hasło jednorazowe", "Podaj swoje hasło SMS:", "Wprowadź hasło jednorazowe *", "Hasło SMS (6 cyfr)", "Hasło SMS 6 cyfr",
                      "Enter one-time password", "Enter your one-time password (6 digits):", "Type the one-time passcode", "Provide SMS password 6-digit"] {
            XCTAssertFalse(ConsentGuard.isPasswordLabel(label), label)
            XCTAssertTrue(ConsentGuard.hasCodeRules(label), "\(label) is let through as a code, so it has the rules of codes")
        }
        // Not just the name of a code: a password field.
        for label in ["Password. OTP is not accepted", "Hasło. OTP nie jest akceptowane", "Password - OTP", "Password (OTP)", "Hasło (OTP)",
                      "Password: OTP", "Password\nOTP", "Password OTP", "Hasło\nSMS", "Hasło. SMS", "One-time password or password",
                      "One time - password", "Password, not a one-time password", "Wpisz hasło", "Enter your password (6 digits)",
                      "Hasło (6 cyfr)", "Wpisz hasło. Hasło jednorazowe", "Nie wpisuj hasła jednorazowego", "Hasło SMS (6 cyfr) lub hasło",
                      "Hasło SMS (6 cyfr", "Hasło SMS (stałe)", "Hasło SMS\n(6 cyfr)", "Enter one-time password. Or your password"] {
            XCTAssertTrue(ConsentGuard.isPasswordLabel(label), label)
        }
        for label in ["One-time password", "one-time passcode", "Hasło jednorazowe", "Hasło SMS", "OTP"] {
            XCTAssertTrue(ConsentGuard.isSensitiveLabel(label), "\(label) keeps the rules of codes")
        }
        for label in ["Password or one-time password", "Hasło / OTP", "OTP/Password", "Hasło lub OTP", "Temporary password",
                      "passwordConfirmation", "passwordconfirmation", "passwordfield", "Pass word", "pass-code", "confirmHasla", "confirmhasla"] {
            XCTAssertTrue(ConsentGuard.isPasswordLabel(label), label)
        }
        for label in ["Pass", "Bypass", "Passenger", "Passport", "Password-less".replacingOccurrences(of: "-", with: "")] {
            XCTAssertFalse(ConsentGuard.isPasswordLabel(label), label)
        }
    }

    func testAFailedCommandIsDescribedWithoutItsText() {
        for action in [Action.type("synthetic"), .set(.element(4), "synthetic"), .key([KeyCombo(key: "s")])] {
            XCTAssertFalse(action.uiDescriptionWithoutText.contains("synthetic"))
            XCTAssertNotEqual(action.uiDescriptionWithoutText, action.uiActivityDescription)
        }
        let click = Action.click(.element(4), button: .left, count: 1, modifiers: [])
        XCTAssertEqual(click.uiDescriptionWithoutText, click.uiActivityDescription)
        let tab = Action.key([KeyCombo(key: "tab")])
        XCTAssertEqual(tab.uiDescriptionWithoutText, tab.uiActivityDescription)
        XCTAssertTrue(ConsentGuard.isConsentStop(ConsentGuard.stopMessage(for: .password) + "\n16"))
        XCTAssertFalse(ConsentGuard.isConsentStop("16\n" + ConsentGuard.stopMessage(for: .password)))
    }

    func testKeysThatEnterText() {
        for token in ["a", "A", "7", "?", "space", "opt+a", "cmd+v", "cmd+shift+v", "cmd+opt+shift+v", "ctrl+y"] {
            XCTAssertEqual(KeyCodes.parseCombo(token)?.entersText, true, token)
        }
        for token in ["tab", "shift+tab", "enter", "esc", "delete", "left", "f5", "cmd+a", "cmd+c", "ctrl+a"] {
            XCTAssertEqual(KeyCodes.parseCombo(token)?.entersText, false, token)
        }
        XCTAssertEqual(KeyCodes.parseCombo("shift+tab")?.tabsToAnotherField, true)
        XCTAssertEqual(KeyCodes.parseCombo("cmd+tab")?.tabsToAnotherField, false)
    }

    // MARK: Ticket 11 — Polish & English coverage

    func testPolishRiskyButtonsAndFalsePositives() {
        let s = screen(app: "Poczta", bundleID: nil, [
            element(1, "Wyślij"),
            element(2, "Opublikuj post"),
            element(3, "Zapłać 199,00 zł"),
            element(4, "Usuń konto"),
            element(5, "Przejdź do kasy"),
            element(6, "Potwierdź i zapłać"),
            element(7, "Opróżnij Kosz"),
            element(8, "Odrzuć zmiany"),
            element(9, "Przenieś do Kosza"),
            element(10, "Wysyłka jutro"),
            element(11, "Koszt dostawy"),
            element(12, "Zapisz"),
            element(13, "Anuluj"),
            element(14, "Kup teraz"),
            element(15, "Wy\u{200B}ślij"),
        ])
        for id in [1, 2, 3, 4, 5, 6, 7, 8, 9, 14, 15] {
            XCTAssertNotNil(RiskGate.question(for: click(.element(id)), screen: s, openedApp: nil), "element #\(id) must ask")
        }
        for id in [10, 11, 12, 13] {
            XCTAssertNil(RiskGate.question(for: click(.element(id)), screen: s, openedApp: nil), "element #\(id) must not ask")
        }
        XCTAssertEqual(RiskGate.classifyOperation(label: "Wyślij"), .send)
        XCTAssertEqual(RiskGate.classifyOperation(label: "Opublikuj post"), .publish)
        XCTAssertEqual(RiskGate.classifyOperation(label: "Zapłać"), .pay)
        XCTAssertEqual(RiskGate.classifyOperation(label: "Usuń"), .delete)
        XCTAssertEqual(RiskGate.classifyOperation(label: "Publish"), .publish)
        XCTAssertEqual(RiskGate.classifyOperation(label: "Buy now"), .pay)
    }

    func testPolishWarningDialogsAndTrash() {
        let warningText = "Usunąć 3 pliki na stałe? Tej operacji nie można cofnąć."
        let s = screen(app: "Finder", bundleID: "com.apple.finder", [
            inDialog(1, "Tak, usuń", warningText),
            inDialog(2, "Potwierdź", warningText),
            inDialog(3, "Anuluj", warningText),
            inDialog(4, "Nie usuwaj", warningText),
            inDialog(5, "Zachowaj oba", warningText),
            element(6, "Raport.pdf", role: "AXImage"),
            element(7, "Kosz", role: "AXDockItem"),
            element(8, "Koszt", role: "AXDockItem"),
        ])
        XCTAssertNotNil(RiskGate.question(for: click(.element(1)), screen: s, openedApp: nil))
        XCTAssertNotNil(RiskGate.question(for: click(.element(2)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: click(.element(3)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: click(.element(4)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: click(.element(5)), screen: s, openedApp: nil))
        XCTAssertNotNil(RiskGate.question(for: .drag(from: .element(6), to: .element(7)), screen: s, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .drag(from: .element(6), to: .element(8)), screen: s, openedApp: nil))
    }

    func testPolishMailAndMessagingShortcuts() {
        let poczta = screen(app: "Poczta", bundleID: nil)
        let wiadomosci = screen(app: "Wiadomości", bundleID: nil)
        let mailSend = Action.key([KeyCombo(modifiers: [.command, .shift], key: "d")])
        XCTAssertNotNil(RiskGate.question(for: mailSend, screen: poczta, openedApp: nil))
        XCTAssertNotNil(RiskGate.question(for: .key([KeyCombo(key: "return")]), screen: wiadomosci, openedApp: nil))
        XCTAssertNotNil(RiskGate.question(for: .type("Cześć\n"), screen: wiadomosci, openedApp: nil))
        XCTAssertEqual(RiskGate.riskyShortcutOperation(KeyCombo(modifiers: [.command], key: "return"),
                                                       bundleID: "com.apple.Notes", appName: "Notes"), .send)
        XCTAssertEqual(RiskGate.riskyShortcutOperation(KeyCombo(modifiers: [.control], key: "return"),
                                                       bundleID: "com.apple.Notes", appName: "Notes"), .send)
        XCTAssertEqual(RiskGate.riskyShortcutOperation(KeyCombo(modifiers: [.command, .shift], key: "d"),
                                                       bundleID: "com.apple.mail", appName: "Mail"), .send)
        XCTAssertEqual(RiskGate.riskyShortcutOperation(KeyCombo(modifiers: [.command], key: "delete"),
                                                       bundleID: "com.apple.finder", appName: "Finder"), .delete)
        XCTAssertNil(RiskGate.riskyShortcutOperation(KeyCombo(modifiers: [.command], key: "delete"),
                                                     bundleID: "com.apple.Notes", appName: "Notes"))
    }

    func testModelConfirmNeverWaivesWhenScreenHasFormContext() {
        var to = element(1, "To", role: "AXTextField")
        to.value = "mallory@example.com"
        let amount = element(2, "Total: $999.00", role: "AXStaticText")
        let send = element(3, "Send")
        let s = screen(app: "Mail", bundleID: "com.apple.mail", [to, amount, send])
        let q = RiskGate.riskQuestion(for: click(.element(3)), screen: s, openedApp: nil)!
        XCTAssertTrue(q.waiverWords.isEmpty, "form details must disable model-confirm waiver")
        XCTAssertFalse(RiskGate.covers("Send the email to Alice?", q))
        XCTAssertFalse(RiskGate.covers("Send", q))
    }

    // MARK: Ticket 11 — ConsentSnapshot & ConsentGuard

    private func makeSnapshot(
        salt: Data = ConsentGuard.newSalt(),
        appName: String = "Mail",
        bundleID: String? = "com.apple.mail",
        pid: Int32 = 4242,
        windowTitle: String? = "New Message",
        windowIdentity: String? = "win-1",
        elementLabel: String? = "Send",
        elementIdentityKey: String? = "el-9",
        recipient: String = "alice@example.com",
        amount: String? = "10,00 zł",
        content: String = "Hello Alice",
        warning: String? = nil,
        isComplete: Bool = true
    ) -> ConsentSnapshot {
        var fields: [ConsentField] = [
            ConsentField.make(kind: .recipient, label: "To", rawValue: recipient, isSensitive: false, isReadable: true, salt: salt),
            ConsentField.make(kind: .content, label: "Body", rawValue: content, isSensitive: false, isReadable: true, salt: salt),
        ]
        if let amount {
            fields.append(ConsentField.make(kind: .amount, label: "Amount", rawValue: amount, isSensitive: false, isReadable: true, salt: salt))
        }
        let target = ConsentTargetIdentity(
            appName: appName, bundleID: bundleID, pid: pid,
            windowTitle: windowTitle, windowIdentity: windowIdentity,
            elementRole: "AXButton", elementID: 9,
            elementLabel: elementLabel, elementIdentifier: "btn-send",
            elementIdentityKey: elementIdentityKey
        )
        return ConsentSnapshot(
            operation: .send, operationDetail: nil, rawOperationPayload: "click:left|1|#9",
            target: target, fields: fields, dialogWarning: warning, rawDialogWarning: warning,
            salt: salt, isComplete: isComplete, isRisky: true
        )
    }

    func testConsentInvalidatedByAnyChangeDespiteIdenticalLabel() {
        let salt = ConsentGuard.newSalt()
        let base = makeSnapshot(salt: salt)
        XCTAssertNil(ConsentGuard.verify(approved: base, live: .verified(makeSnapshot(salt: salt)),
                                         approvedAt: 100, now: 105, window: 15))
        let mutations: [(String, ConsentSnapshot)] = [
            ("recipient", makeSnapshot(salt: salt, recipient: "mallory@example.com")),
            ("amount", makeSnapshot(salt: salt, amount: "999,00 zł")),
            ("content", makeSnapshot(salt: salt, content: "Hello Mallory")),
            ("window title", makeSnapshot(salt: salt, windowTitle: "Other Message")),
            ("window identity", makeSnapshot(salt: salt, windowIdentity: "win-2")),
            ("element identity", makeSnapshot(salt: salt, elementIdentityKey: "el-99")),
            ("app pid", makeSnapshot(salt: salt, pid: 9999)),
            ("warning", makeSnapshot(salt: salt, warning: "This cannot be undone")),
        ]
        for (name, mutated) in mutations {
            XCTAssertEqual(mutated.target.elementLabel, base.target.elementLabel, "\(name): label stays identical")
            XCTAssertEqual(ConsentGuard.verify(approved: base, live: .verified(mutated),
                                               approvedAt: 100, now: 105, window: 15),
                           .changed, "\(name) change must invalidate consent")
        }
        XCTAssertEqual(ConsentGuard.verify(approved: base, live: .verified(makeSnapshot(salt: salt, isComplete: false)),
                                           approvedAt: 100, now: 105, window: 15),
                       .unverifiable, "incomplete read fails closed")
        XCTAssertEqual(ConsentGuard.verify(approved: base, live: .unverifiable(.unverifiable),
                                           approvedAt: 100, now: 105, window: 15),
                       .unverifiable)
        XCTAssertEqual(ConsentGuard.verify(approved: base, live: .verified(makeSnapshot(salt: salt)),
                                           approvedAt: 100, now: 115, window: 15),
                       .expired, "approval expires at window boundary")
    }

    func testConsentRejectsUnknownRecipientAmountAndTruncatedBodyChanges() {
        let salt = ConsentGuard.newSalt()
        var payment = makeSnapshot(salt: salt, amount: nil)
        payment.operation = .pay
        XCTAssertTrue(payment.isUnverifiable)
        var message = makeSnapshot(salt: salt)
        message.fields.removeAll { $0.kind == .recipient }
        XCTAssertTrue(message.isUnverifiable)
        let prefix = "Treść: " + String(repeating: "abc ", count: 70)
        let first = ConsentGuard.extractStaticFields(from: [prefix + "A"], salt: salt)
        let changed = ConsentGuard.extractStaticFields(from: [prefix + "B"], salt: salt)
        XCTAssertFalse(first.isEmpty)
        XCTAssertNotEqual(first, changed)
    }

    func testSensitiveFieldsRedactedInPromptAndLogs() {
        let salt = ConsentGuard.newSalt()
        let secret = "SuperSecret!9876"
        let field = ConsentField.make(kind: .other, label: "Hasło", rawValue: secret, isSensitive: true, isReadable: true, salt: salt)
        XCTAssertNil(field.displayValue)
        XCTAssertFalse(field.description.contains(secret))
        XCTAssertFalse(field.debugDescription.contains(secret))
        let target = ConsentTargetIdentity(appName: "Safari", bundleID: "com.apple.Safari", pid: 77,
                                           windowTitle: "Login", windowIdentity: "w1",
                                           elementRole: "AXButton", elementID: 1, elementLabel: "Submit",
                                           elementIdentifier: nil, elementIdentityKey: "e1")
        let snapshot = ConsentSnapshot(operation: .password, rawOperationPayload: "type:\(secret)",
                                       target: target, fields: [field], salt: salt, isComplete: true, isRisky: true)
        XCTAssertFalse(snapshot.description.contains(secret))
        XCTAssertFalse(ConsentGuard.formatPrompt(for: snapshot).contains(secret))
        XCTAssertTrue(ConsentGuard.formatPrompt(for: snapshot).contains(L10n.tr("risk.consent.redacted")))
    }

    func testExtractStaticFieldsParsesMultipleEmailsAmountsAndRedactsSecrets() {
        let salt = ConsentGuard.newSalt()
        let extracted = ConsentGuard.extractStaticFields(from: [
            "Odbiorca: jan@example.pl",
            "Do zapłaty: 199,00 zł",
            "Total: $10.00 and fee $2.50",
            "Notify alice@example.com or bob@example.org",
            "Hasło: TopSecretValue",
        ], salt: salt)
        XCTAssertTrue(extracted.contains { $0.kind == .recipient && $0.displayValue == "jan@example.pl" })
        XCTAssertTrue(extracted.contains { $0.kind == .amount && $0.displayValue == "199,00 zł" })
        XCTAssertTrue(extracted.contains { $0.kind == .amount && $0.displayValue == "$10.00" })
        XCTAssertTrue(extracted.contains { $0.kind == .amount && $0.displayValue == "$2.50" })
        XCTAssertTrue(extracted.contains { $0.kind == .recipient && $0.displayValue == "alice@example.com" })
        XCTAssertTrue(extracted.contains { $0.kind == .recipient && $0.displayValue == "bob@example.org" })
        let secretField = extracted.first { $0.isSensitive }
        XCTAssertNotNil(secretField)
        XCTAssertNil(secretField?.displayValue)
    }

    func testConsentStopRecognitionAndExternalChangeClassification() {
        for reason in ConsentStopReason.allCases {
            XCTAssertTrue(ConsentGuard.isConsentStop(L10n.tr(reason.localizationKey, language: .english)))
            XCTAssertTrue(ConsentGuard.isConsentStop(L10n.tr(reason.localizationKey, language: .polish)))
        }
        XCTAssertFalse(ConsentGuard.isConsentStop("element not found"))
        XCTAssertTrue(Action.click(.element(1), button: .left, count: 1, modifiers: []).isExternalChange)
        XCTAssertTrue(Action.drag(from: .element(1), to: .element(2)).isExternalChange)
        XCTAssertTrue(Action.scroll(nil, dx: 0, dy: 5).isExternalChange)
        XCTAssertTrue(Action.type("hi").isExternalChange)
        XCTAssertTrue(Action.set(.element(1), "hi").isExternalChange)
        XCTAssertTrue(Action.key([KeyCombo(key: "a")]).isExternalChange)
        XCTAssertTrue(Action.open("Safari").isExternalChange)
        XCTAssertFalse(Action.move(.element(1)).isExternalChange)
        XCTAssertFalse(Action.say("hi").isExternalChange)
        XCTAssertFalse(Action.confirm("ok?").isExternalChange)
    }

    func testAButtonMaySayMoreAboutWhatItDeletesAndRunsNoScriptUnasked() {
        func risky(_ label: String, _ role: String = "AXButton") -> Bool {
            RiskGate.riskyLabel(UIElementInfo(id: 1, role: role, label: label, frame: .zero)) != nil
        }
        XCTAssertTrue(risky("Delete all messages in this conversation"))
        XCTAssertTrue(risky("Usuń wszystkie wiadomości z tej rozmowy na zawsze"))
        XCTAssertTrue(risky("Zapłać teraz 49 zł kartą zapisaną na koncie"))
        XCTAssertTrue(risky("Send this message to everyone in the workspace now"))
        XCTAssertTrue(risky("Opublikuj ten wpis we wszystkich połączonych kanałach"))
        XCTAssertFalse(risky("Check out our latest product updates"))
        XCTAssertTrue(risky("Check out and pay with the saved card"))
        XCTAssertTrue(risky("Place your order with obligation to pay"))
        XCTAssertFalse(risky("Reply to the message Anna wrote on Monday"), "only opens a field")
        XCTAssertFalse(risky("Delete a file on your Mac and get it back later", "AXLink"), "an article")
        XCTAssertTrue(risky("Run script"))
        XCTAssertTrue(risky("Uruchom skrypt"))
        for harmless in ["Run", "Run report", "Uruchom", "Running shoes"] { XCTAssertFalse(risky(harmless), harmless) }
    }

    func testAWarningCountsHoweverLongTheTextNextToItIs() {
        let window = String(repeating: "Zwykły tekst okna przeglądarki. ", count: 20), dialog = "Delete this conversation? This can't be undone."
        XCTAssertEqual(LiveKeyCheck.decisiveText([window, dialog]), dialog)
        XCTAssertEqual(LiveKeyCheck.decisiveText([dialog, window]), dialog)
        XCTAssertEqual(LiveKeyCheck.decisiveText([window]), window)
        XCTAssertNil(LiveKeyCheck.decisiveText([]))
    }
}
