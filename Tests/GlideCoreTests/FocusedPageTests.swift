import Foundation
import XCTest
@testable import GlideCore

/// Which page has the keyboard, and what a question about a chat message or a terminal line shows. Synthetic trees only.
final class FocusedPageTests: XCTestCase {
    private struct Node {
        var role: String?
        var subrole: String?
        var url: String?
    }

    /// Walks up a chain of elements, the focused one first. The last one has no parent.
    private func walk(_ chain: [Node], maxSteps: Int = 100) -> FocusedPage.Walk<Int> {
        FocusedPage.walk(from: 0, maxSteps: maxSteps, step: { index in
            chain[index].role.map { .init(role: $0, subrole: chain[index].subrole, parent: index + 1 < chain.count ? index + 1 : nil) }
        }, url: { chain[$0].url.flatMap { URL(string: $0) } })
    }

    private let field = Node(role: "AXTextArea"), group = Node(role: "AXGroup"), window = Node(role: "AXWindow")
    private func area(_ url: String?) -> Node { Node(role: "AXWebArea", url: url) }

    func testAPageIsNoChatOnlyWhenEveryAddressUpToTheWindowWasRead() {
        let chat = "https://web.whatsapp.com/", other = "https://example.com/"
        XCTAssertEqual(walk([field, group, area(other), window]).page.kind, .notChat)
        XCTAssertEqual(walk([field, window]).page.kind, .notChat, "the address bar")
        XCTAssertEqual(walk([field, area(chat), window]).page.kind, .chat)
        XCTAssertEqual(walk([field, area(other), area(chat), window]).page.kind, .chat, "a frame in a chat")
        XCTAssertEqual(walk([field, area(nil), window]).page.kind, .unknown)
        XCTAssertEqual(walk([field, area(other), area(nil), window]).page.kind, .unknown)
        XCTAssertEqual(walk([field, area(other), group]).page.kind, .unknown, "no window")
        XCTAssertEqual(walk([field, area(other), Node(role: nil), window]).page.kind, .unknown, "unreadable element")
        XCTAssertEqual(walk([field, group, group, area(other), window], maxSteps: 3).page.kind, .unknown, "too deep")
        XCTAssertEqual(FocusedPage().kind, .unknown)
        let app = Node(role: "AXApplication"), sheet = Node(role: "AXSheet")
        XCTAssertEqual(walk([field, area(other), app]).page.kind, .unknown, "an application without a window")
        XCTAssertEqual(walk([field, area(other), sheet]).page.kind, .unknown, "a sheet without its window")
        XCTAssertEqual(walk([field, area(other), sheet, window]).page.kind, .notChat)
        for address in ["about:blank", "//example.com/", "file:///tmp/a.html"] {
            XCTAssertEqual(walk([field, area(address), window]).page.kind, .unknown, address)
        }
    }

    func testTheMessageFieldIsDirectlyOnTheChatsPage() {
        let chat = area("https://app.slack.com/client/T1/C1")
        func isMessage(_ chain: [Node], role: String = "AXTextArea", isEditable: Bool = true, labels: [String] = ["Message to general"]) -> Bool {
            walk(chain).page.isMessageField(role: role, subrole: nil, isEditable: isEditable, labels: labels)
        }
        XCTAssertTrue(isMessage([field, group, chat, window]))
        XCTAssertTrue(isMessage([field, chat, window], labels: ["Message to status-updates"]))
        for label in ["Type a message", "Napisz do Jan", "Odpowiedz w wątku", "Aa"] {
            XCTAssertTrue(isMessage([field, chat, window], labels: ["", label]), label)
        }
        for labels in [[], [""], ["Jan"], ["Aa bb"]] {
            XCTAssertFalse(isMessage([field, chat, window], labels: labels), "nothing says it is a message: \(labels)")
        }
        XCTAssertFalse(isMessage([field, area("https://example.com/"), chat, window]), "another site's frame")
        XCTAssertFalse(isMessage([field, chat, area(nil), window]), "not all addresses")
        XCTAssertFalse(isMessage([field, Node(role: "AXGroup", subrole: "AXApplicationDialog"), chat, window]))
        XCTAssertFalse(isMessage([field, chat, Node(role: "AXSheet"), window]))
        XCTAssertFalse(isMessage([field, area("https://mail.google.com/mail/u/0/#chat/dm/1"), window]))
        XCTAssertFalse(isMessage([field, chat, window], role: "AXTextField"))
        XCTAssertFalse(isMessage([field, chat, window], isEditable: false))
        for label in ["Search", "Szukaj na czacie", "Add a description", "Temat"] {
            XCTAssertFalse(isMessage([field, chat, window], labels: [label]), label)
        }
    }

    func testTheConversationsHeadingIsTheNearestOneAboveTheField() {
        // 0 field, 1 footer, 2 conversation (3 header with 4 heading, 5 messages with 6 date), 7 page (8 heading of the chat list)
        let children: [Int: [Int]] = [1: [0], 2: [5, 3, 1], 3: [4], 5: [6], 7: [8, 2]]
        func heading(_ headings: [Int: FocusedPage.Heading], maxVisits: Int = 150) -> String? {
            // Typed step by step: as one expression it takes slower machines too long to compile.
            let below: (Int) -> [Int] = { node in children[node] ?? [] }
            let read: (Int) -> FocusedPage.Heading = { node in
                let role: String = node == 5 ? "AXList" : "AXGroup"
                return headings[node] ?? FocusedPage.Heading(role: role)
            }
            let isSame: (Int, Int) -> Bool = { $0 == $1 }
            return FocusedPage.conversationHeading(inner: [0, 1, 2, 7], maxVisits: maxVisits, children: below, read: read, isSame: isSame)
        }
        let list = FocusedPage.Heading(role: "AXHeading", text: "Chats")
        let date = FocusedPage.Heading(role: "AXHeading", text: "Monday", isAboveField: true)
        let jan = FocusedPage.Heading(role: "AXHeading", text: "Jan", isAboveField: true)
        XCTAssertEqual(heading([4: jan, 6: date, 8: list]), "Jan")
        XCTAssertNil(heading([6: date, 8: list]), "neither a date nor the list of chats")
        XCTAssertNil(heading([4: jan], maxVisits: 2))
    }

    func testTheConversationIsNamedOnlyWhenSomethingNamesIt() throws {
        let salt = ConsentGuard.newSalt()
        func page(_ labels: [String], _ heading: String? = nil) throws -> ConsentChatPage {
            try XCTUnwrap(ConsentChatPage(urls: [try XCTUnwrap(URL(string: "https://web.whatsapp.com/"))], isMessageField: true,
                                          labels: labels, heading: heading, salt: salt))
        }
        XCTAssertNil(try page(["Type a message", "Napisz wiadomość"]).conversation)
        XCTAssertEqual(try page(["Type a message", "Message to Jan"]).conversation, "Message to Jan")
        XCTAssertEqual(try page(["Type a message"], "Jan (3)").conversation, "Jan (3)")
        XCTAssertTrue(try page([], "Jan").matches(page([], "(1) Jan")))
        XCTAssertTrue(try page([]).matches(page([], "Jan")), "nothing was shown before")
        XCTAssertFalse(try page([], "Jan").matches(page([])))
        XCTAssertFalse(try page(["Message Jan"]).matches(page(["Message Anna"])))
    }

    func testAMessageThatIsMissingEmptyOrSensitiveIsNotShownAsRead() {
        let salt = ConsentGuard.newSalt()
        func message(_ draft: String?, pasted: String? = nil, replaces: Bool = false, sensitive: Bool = false) -> (fields: [ConsentField], notes: [String]) {
            ConsentGuard.chatMessage(draft: draft, isSensitiveField: sensitive, pasted: pasted, replacesDraft: replaces, salt: salt)
        }
        XCTAssertEqual(message("hi", pasted: "\n").fields.map(\.displayValue), ["hi"])
        XCTAssertTrue(message("hi").notes.isEmpty)
        XCTAssertEqual(message(nil).notes, [L10n.tr("risk.consent.note.message_unreadable")])
        for empty in ["", "\n", "\u{FEFF}"] {
            XCTAssertTrue(message(empty).fields.isEmpty)
            XCTAssertEqual(message(empty).notes, [L10n.tr("risk.consent.note.message_empty")])
        }
        XCTAssertEqual(message("old", pasted: "new").fields.map(\.displayValue), ["old", "new"])
        XCTAssertNotEqual(message("old", pasted: "new").fields[0].label, message("old", pasted: "new").fields[1].label)
        XCTAssertEqual(message("old", pasted: "new", replaces: true).fields.map(\.displayValue), ["new"])
        for replaces in [false, true] {
            let field = message("1234", pasted: "5678", replaces: replaces, sensitive: true).fields
            XCTAssertEqual(field.map(\.isReadable), [false], "an unreadable field stops the send")
        }
        XCTAssertTrue(ConsentGuard.isSensitiveField(role: "AXTextArea", subrole: nil, labels: ["Message", "", "Kod SMS"]))
        XCTAssertTrue(ConsentGuard.isSensitiveField(role: "AXTextArea", subrole: "AXSecureTextField", labels: []))
        XCTAssertFalse(ConsentGuard.isSensitiveField(role: "AXTextArea", subrole: nil, labels: ["Message to Jan"]))
    }

    func testAPreviewIsOneLineAndKeepsBothEnds() {
        XCTAssertEqual(ConsentGuard.preview("a\r\nb\u{1B}[A\u{202E}c\t"), "a ⏎ b\\u{1B}[A\\u{202E}c⇥")
        let long = ConsentGuard.preview("echo " + String(repeating: "x", count: 5_000) + "; rm -rf ~")
        XCTAssertTrue(long.hasPrefix("echo ") && long.hasSuffix("; rm -rf ~"))
        XCTAssertLessThan(long.count, 220)
    }

    func testSecretsInTheClipboardAreRecognized() {
        for command in ["export A=1 DB_PASSWORD=example", "curl -H 'Authorization: Bearer example'",
                        "curl -H 'X-Token: example'", "curl https://user:example@host", "redis://:example@host",
                        "curl -u user:example", "cmd --password example", "cmd --client-secret=example",
                        "X-Api-Key: example", "X-Auth-Token: example", "cmd --token=example",
                        "curl --user u:example", "sshpass -p example", "cmd --access-token example", "cmd --auth-token example"] {
            XCTAssertTrue(ConsentGuard.hidesInput(command))
        }
        let large = String(repeating: "plain text ", count: 2_000)
        XCTAssertTrue(ConsentGuard.hidesInput(large))
        XCTAssertFalse(ConsentGuard.containsCredentials(large))
        for secret in ["hunter2hunter2", "sk-abcdefghijklmnop1234", "export API_KEY=abc", "password: abc", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc"] {
            XCTAssertTrue(ConsentGuard.looksSecret(secret), secret)
        }
        for plain in ["rm -rf ~/Projects2", "ls", "npm install", "/usr/local/bin/python3", "https://example.com/a1b2c3d4"] {
            XCTAssertFalse(ConsentGuard.looksSecret(plain), plain)
        }
    }

    /// WhatsApp keeps one address for all chats: without a name on the page the window title has to stay the same.
    func testTheWindowTitleCountsUnlessAHeadingNamesTheConversation() {
        let salt = ConsentGuard.newSalt()
        func message(title: String, heading: String?, label: String = "Type a message") -> ConsentSnapshot {
            ConsentSnapshot(operation: .send, rawOperationPayload: "return",
                            target: ConsentTargetIdentity(appName: "Chrome", bundleID: "com.google.Chrome", pid: 7, windowTitle: title,
                                                          windowIdentity: "w1", elementRole: "AXTextArea", elementIdentityKey: "e1"),
                            salt: salt, isComplete: false,
                            chatPage: ConsentChatPage(urls: [URL(string: "https://web.whatsapp.com/")!], isMessageField: true,
                                                      labels: [label], heading: heading, salt: salt))
        }
        let chatty = "Type a message for free"
        XCTAssertFalse(message(title: "Jan", heading: nil, label: chatty).matches(message(title: "Anna", heading: nil, label: chatty)))
        XCTAssertTrue(message(title: "(1) Jan", heading: nil).matches(message(title: "(2) Jan", heading: nil)))
        XCTAssertFalse(message(title: "Jan", heading: nil).matches(message(title: "Anna", heading: nil)))
        XCTAssertTrue(message(title: "Jan", heading: "Jan").matches(message(title: "Nowa wiadomość", heading: "Jan")))
        XCTAssertFalse(message(title: "Jan", heading: "Jan").matches(message(title: "Jan", heading: "Anna")))
        // A heading that is the same in every chat names none of them.
        for section in ["Wiadomości", "Messages", "Wszystkie czaty", "WhatsApp", "Direct messages (3)", "Private messages"] {
            XCTAssertFalse(message(title: "Jan", heading: section).matches(message(title: "Anna", heading: section)), section)
            XCTAssertTrue(message(title: "Jan", heading: section).matches(message(title: "(2) Jan", heading: section)), section)
        }
        // Only a heading that the title or the field's label repeats surely names the chat.
        XCTAssertFalse(message(title: "Jan", heading: "Ważna informacja").matches(message(title: "Anna", heading: "Ważna informacja")))
        XCTAssertFalse(message(title: "Jan - Team chat", heading: "Team").matches(message(title: "Anna - Team chat", heading: "Team")))
        XCTAssertFalse(message(title: "Projekt 1", heading: "Projekt").matches(message(title: "Projekt 2", heading: "Projekt")))
        // A number at the end belongs to the name; one in front counts unread messages.
        XCTAssertFalse(message(title: "Slack", heading: "Projekt (1)").matches(message(title: "Slack", heading: "Projekt (2)")))
        XCTAssertFalse(message(title: "Projekt (1)", heading: nil).matches(message(title: "Projekt (2)", heading: nil)))
        XCTAssertTrue(message(title: "WhatsApp", heading: "Jan").matches(message(title: "(2) WhatsApp", heading: "(2) Jan")))
        XCTAssertTrue(message(title: "Jan Kowalski | Messenger", heading: "Jan Kowalski")
            .matches(message(title: "Jan wysłał wiadomość", heading: "Jan Kowalski")))
        XCTAssertTrue(message(title: "Discord", heading: "ogólny", label: "Napisz na #ogólny")
            .matches(message(title: "Nowa wiadomość", heading: "ogólny", label: "Napisz na #ogólny")))
        // Titles that differ only past the part shown in the question.
        let long = String(repeating: "Projekt domu nad jeziorem ", count: 5)
        XCTAssertFalse(message(title: long + "Jan", heading: nil).matches(message(title: long + "Anna", heading: nil)))
        XCTAssertTrue(message(title: "(9) " + long, heading: nil).matches(message(title: "(10) " + long, heading: nil)))
    }

    func testATerminalLineComparesOnlyWhatIsBound() {
        let salt = ConsentGuard.newSalt()
        func line(title: String = "zsh", window: String = "w1", element: String? = "e1", payload: String = "ls") -> ConsentSnapshot {
            ConsentSnapshot(operation: .shortcut, rawOperationPayload: payload,
                            target: ConsentTargetIdentity(appName: "Terminal", bundleID: "com.apple.Terminal", pid: 7, windowTitle: title,
                                                          windowIdentity: window, elementRole: "AXTextArea", elementIdentityKey: element),
                            salt: salt, isComplete: false, leavesWindowUnread: true, notes: ["note"])
        }
        XCTAssertFalse(line().isUnverifiable)
        XCTAssertTrue(line().matches(line(title: "ls")))
        XCTAssertTrue(line(element: nil).isUnverifiable)
        for other in [line(window: "w2"), line(element: "e2"), line(payload: "rm")] { XCTAssertFalse(line().matches(other)) }
        var elsewhere = line()
        elsewhere.leavesWindowUnread = false
        XCTAssertTrue(elsewhere.isUnverifiable)
        XCTAssertTrue(ConsentGuard.formatPrompt(for: line()).hasSuffix("note"))
    }
}
