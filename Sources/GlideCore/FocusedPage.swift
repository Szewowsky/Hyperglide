import Foundation

/// The web pages around the focused element, as far as they could be read.
public struct FocusedPage: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case chat
        case notChat
        /// The walk broke off, or a page didn't tell its address: it may be a chat.
        case unknown
    }

    /// The addresses that were read, the innermost page (a frame) first.
    public var urls: [URL]
    /// The walk reached the window and every page on the way told its address.
    public var isComplete: Bool
    /// The focus is in a sheet, a dialog or a popover, of the browser or of a page.
    public var isInDialog: Bool

    public init(urls: [URL] = [], isComplete: Bool = false, isInDialog: Bool = false) {
        self.urls = urls
        self.isComplete = isComplete
        self.isInDialog = isInDialog
    }

    public var kind: Kind {
        if urls.contains(where: KnownApps.isBrowserChat) { return .chat }
        return isComplete ? .notChat : .unknown
    }

    // MARK: Reading

    /// One element on the way from the focus to the window.
    public struct Step<Node> {
        public var role: String?
        public var subrole: String?
        public var parent: Node?

        public init(role: String?, subrole: String? = nil, parent: Node?) {
            self.role = role
            self.subrole = subrole
            self.parent = parent
        }
    }

    public struct Walk<Node> {
        public var page = FocusedPage()
        /// The web areas, the innermost first.
        public var areas: [Node] = []
        /// From the focused element up to the innermost web area, both included.
        public var inner: [Node] = []
    }

    private static let dialogRoles: Set<String> = ["AXSheet", "AXDialog", "AXPopover"]
    private static let dialogSubroles: Set<String> = ["AXApplicationDialog", "AXApplicationAlertDialog"]

    /// Climbs from the focused element to the window. `step` gives nil for an element that can't be read (or when the
    /// time is up), `url` nil for an address that can't. A chat's message field sits deep, hence the high limit.
    public static func walk<Node>(from start: Node, maxSteps: Int = 100, step: (Node) -> Step<Node>?,
                                  url: (Node) -> URL?) -> Walk<Node> {
        var walk = Walk<Node>()
        var allAddressesRead = true
        var current = start
        for _ in 0..<maxSteps {
            guard let now = step(current), let role = now.role else { return walk }
            if walk.areas.isEmpty { walk.inner.append(current) }
            if dialogRoles.contains(role) || now.subrole.map(dialogSubroles.contains) == true { walk.page.isInDialog = true }
            if role == "AXWebArea" {
                walk.areas.append(current)
                // Without a scheme and a host it doesn't tell which site this is.
                if let address = url(current), address.scheme?.isEmpty == false, address.host?.isEmpty == false { walk.page.urls.append(address) } else { allAddressesRead = false }
            }
            if role == "AXWindow" {
                walk.page.isComplete = allAddressesRead
                return walk
            }
            guard role != "AXApplication", let parent = now.parent else { return walk }
            current = parent
        }
        return walk
    }

    // MARK: The message field

    private static let messageWords: Set<String> = ["message", "wiadomosc", "reply", "odpowiedz"]
    /// One of these has to be in a label, or the label is Messenger's "Aa".
    private static let messageFieldWords = messageWords.union(["messages", "wiadomosci", "napisz"])
    /// Fields of a chat page that take several lines and are no message.
    private static let otherFieldWords: Set<String> = [
        "search", "find", "filter", "subject", "title", "topic", "description", "caption", "status", "note", "name", "about",
        "szukaj", "wyszukaj", "wyszukiwanie", "wyszukiwania", "filtruj", "temat", "tytul", "opis", "podpis", "notatka", "nazwa",
    ]

    /// Whether the focused element surely is the message field of a chat: an editable multi-line text field directly on
    /// the chat's page whose label speaks of a message. A field without such a label, a single-line field, a frame of another site, a dialog, a Gmail window for a new message or
    /// a field with another name keeps the strict rules.
    public func isMessageField(role: String?, subrole: String?, isEditable: Bool, labels: [String]) -> Bool {
        guard isComplete, !isInDialog, let page = urls.first, KnownApps.isBrowserChat(page),
              page.host?.lowercased() != "mail.google.com", // its chats are frames of chat.google.com
              role == "AXTextArea", subrole != "AXSearchField", isEditable else { return false }
        return Self.nameMessageField(labels)
    }

    /// The same in a messaging app of its own, as far as its focused field tells. In doubt no.
    public static func isMessageField(role: String?, label: String?) -> Bool {
        guard role == "AXTextArea" || role == "AXTextField", let label else { return false }
        return nameMessageField([label]) || RiskGate.words(label) == ["imessage"]
    }

    private static func nameMessageField(_ labels: [String]) -> Bool {
        let labels = labels.map(RiskGate.words)
        guard labels.contains(where: { $0 == ["aa"] || $0.contains(where: messageFieldWords.contains) }) else { return false }
        return !labels.contains { words in
            guard let first = words.first, !messageWords.contains(first) else { return false }
            return words.prefix(3).contains(where: otherFieldWords.contains)
        }
    }

    // MARK: The conversation

    /// What a search for the conversation's heading needs to know about an element.
    public struct Heading {
        public var role: String?
        public var subrole: String?
        public var text: String?
        /// Above the message field and not beside it, where the list of chats is.
        public var isAboveField: Bool

        public init(role: String?, subrole: String? = nil, text: String? = nil, isAboveField: Bool = false) {
            self.role = role
            self.subrole = subrole
            self.text = text
            self.isAboveField = isAboveField
        }
    }

    /// Lists of messages: their headings are dates or parts of messages.
    private static let messageListRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXGrid"]

    /// The heading above the message field in the smallest part of the page that has one. `inner` is `Walk.inner`.
    /// Nil when there is none among the first `maxVisits` elements.
    public static func conversationHeading<Node>(inner: [Node], maxVisits: Int = 150, children: (Node) -> [Node],
                                                 read: (Node) -> Heading?, isSame: (Node, Node) -> Bool) -> String? {
        var visits = 0
        func search(_ node: Node) -> String? {
            guard visits < maxVisits else { return nil }
            visits += 1
            guard let element = read(node) else { return nil }
            if element.role == "AXHeading" {
                let text = element.text.map { ObservationFormatter.clean($0, max: 200) } ?? ""
                return element.isAboveField && !text.isEmpty ? text : nil
            }
            if element.role.map(messageListRoles.contains) == true || element.subrole == "AXApplicationLog" { return nil }
            for child in children(node) {
                if let found = search(child) { return found }
            }
            return nil
        }
        for (below, container) in zip(inner, inner.dropFirst()) {
            for child in children(container) where !isSame(child, below) {
                if let found = search(child) { return found }
            }
            guard visits < maxVisits else { return nil }
        }
        return nil
    }
}
