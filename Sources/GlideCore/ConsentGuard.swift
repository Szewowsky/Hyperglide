import CryptoKit
import Foundation

/// What kind of operation a user consent covers.
public enum ConsentOperation: String, Sendable, Equatable, CaseIterable {
    case click
    case drag
    case scroll
    case type
    case set
    case key
    case open
    case send
    case publish
    case pay
    case delete
    case submit
    case password
    case shortcut

    public var localizedTitle: String {
        switch self {
        case .click: return L10n.tr("risk.consent.op.click")
        case .drag: return L10n.tr("risk.consent.op.drag")
        case .scroll: return L10n.tr("risk.consent.op.scroll")
        case .type: return L10n.tr("risk.consent.op.type")
        case .set: return L10n.tr("risk.consent.op.set")
        case .key: return L10n.tr("risk.consent.op.key")
        case .open: return L10n.tr("risk.consent.op.open")
        case .send: return L10n.tr("risk.consent.op.send")
        case .publish: return L10n.tr("risk.consent.op.publish")
        case .pay: return L10n.tr("risk.consent.op.pay")
        case .delete: return L10n.tr("risk.consent.op.delete")
        case .submit: return L10n.tr("risk.consent.op.submit")
        case .password: return L10n.tr("risk.consent.op.password")
        case .shortcut: return L10n.tr("risk.consent.op.shortcut")
        }
    }
}

/// Semantic category of a significant field captured for exact-effect consent.
public enum ConsentFieldKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case recipient
    case amount
    case subject
    case content
    case file
    /// The next three come only from the section of one operation (`OperationSection`).
    case attachment
    /// What is deleted.
    case object
    /// How much of it, or how finally.
    case extent
    case other

    var sortOrder: Int {
        switch self {
        case .recipient, .object: return 0
        case .amount, .extent: return 1
        case .subject: return 2
        case .content: return 3
        case .file, .attachment: return 4
        case .other: return 5
        }
    }

    public var localizedLabel: String {
        switch self {
        case .recipient: return L10n.tr("risk.consent.field.recipient")
        case .amount: return L10n.tr("risk.consent.field.amount")
        case .subject: return L10n.tr("risk.consent.field.subject")
        case .content: return L10n.tr("risk.consent.field.content")
        case .file: return L10n.tr("risk.consent.field.file")
        case .attachment: return L10n.tr("risk.consent.field.attachment")
        case .object: return L10n.tr("risk.consent.field.object")
        case .extent: return L10n.tr("risk.consent.field.extent")
        case .other: return L10n.tr("risk.consent.field.other")
        }
    }
}

/// One significant field (or summary line) bound to a one-shot consent.
///
/// Raw values are never stored for sensitive fields (only a salted SHA-256 digest is retained),
/// and `description`/`debugDescription` always redact values so logs and crash dumps cannot leak them.
public struct ConsentField: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var kind: ConsentFieldKind
    /// Human-readable field label (cleaned for display, max 60 characters).
    public var label: String
    /// Whether the field holds sensitive input (password, PIN, CVV, OTP, card number, token, etc.).
    public var isSensitive: Bool
    /// Whether the value was reliably read. `false` fails verification closed.
    public var isReadable: Bool
    /// Salted SHA-256 digest of the exact raw value (empty only when unreadable).
    public var valueDigest: Data
    /// Safe text to display to the user in the confirmation card; always `nil` when sensitive or unreadable.
    public var displayValue: String?

    public init(kind: ConsentFieldKind, label: String, isSensitive: Bool, isReadable: Bool,
                valueDigest: Data, displayValue: String?) {
        self.kind = kind
        self.label = ObservationFormatter.clean(label, max: 60)
        self.isSensitive = isSensitive
        self.isReadable = isReadable
        self.valueDigest = valueDigest
        self.displayValue = (isSensitive || !isReadable) ? nil : displayValue
    }

    public static func make(kind: ConsentFieldKind, label: String, rawValue: String?,
                            isSensitive: Bool, isReadable: Bool, salt: Data) -> ConsentField {
        guard isReadable, let rawValue else {
            return ConsentField(kind: kind, label: label, isSensitive: isSensitive, isReadable: false,
                                valueDigest: Data(), displayValue: nil)
        }
        let digest = ConsentGuard.digest(rawValue, salt: salt)
        let shown: String? = isSensitive ? nil : rawValue
        return ConsentField(kind: kind, label: label, isSensitive: isSensitive, isReadable: true,
                            valueDigest: digest, displayValue: shown)
    }

    public func matches(_ other: ConsentField) -> Bool {
        guard isReadable, other.isReadable else { return false }
        return kind == other.kind
            && label == other.label
            && isSensitive == other.isSensitive
            && valueDigest == other.valueDigest
    }

    public var description: String {
        "ConsentField(kind: \(kind.rawValue), sensitive: \(isSensitive), readable: \(isReadable))"
    }

    public var debugDescription: String { description }
}

/// Live identity of the target application, window/sheet, and UI element.
public struct ConsentTargetIdentity: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var appName: String
    public var bundleID: String?
    public var pid: Int32
    public var windowTitle: String?
    /// The title before it is shortened for the question: two chats may differ only at the end. Compared, never shown.
    var fullWindowTitle: String?
    /// Opaque identity token distinguishing windows/sheets that share a title.
    public var windowIdentity: String?
    public var elementRole: String?
    public var elementID: Int?
    /// Live element label (cleaned, invisible characters removed).
    public var elementLabel: String?
    /// Optional `AXIdentifier` distinguishing identical buttons in different rows or cards.
    public var elementIdentifier: String?
    /// Opaque identity token distinguishing two identical elements on screen.
    public var elementIdentityKey: String?

    public init(appName: String, bundleID: String? = nil, pid: Int32, windowTitle: String? = nil,
                windowIdentity: String? = nil, elementRole: String? = nil, elementID: Int? = nil,
                elementLabel: String? = nil, elementIdentifier: String? = nil,
                elementIdentityKey: String? = nil) {
        self.appName = ObservationFormatter.clean(appName, max: 60)
        self.bundleID = bundleID?.lowercased()
        self.pid = pid
        self.windowTitle = windowTitle.map { ObservationFormatter.clean($0, max: 80) }
        fullWindowTitle = windowTitle.map { ObservationFormatter.clean($0, max: 4_000) }
        self.windowIdentity = windowIdentity
        self.elementRole = elementRole
        self.elementID = elementID
        self.elementLabel = elementLabel.map { ObservationFormatter.clean($0, max: 60) }
        self.elementIdentifier = elementIdentifier
        self.elementIdentityKey = elementIdentityKey
    }

    public func matches(_ other: ConsentTargetIdentity) -> Bool {
        guard pid == other.pid,
              appName == other.appName,
              bundleID == other.bundleID,
              windowTitle == other.windowTitle,
              fullWindowTitle == other.fullWindowTitle,
              windowIdentity == other.windowIdentity,
              elementRole == other.elementRole,
              elementID == other.elementID,
              elementLabel == other.elementLabel,
              elementIdentifier == other.elementIdentifier,
              elementIdentityKey == other.elementIdentityKey else {
            return false
        }
        return true
    }

    public var description: String {
        "ConsentTargetIdentity(bundle: \(bundleID ?? "?"), pid: \(pid), role: \(elementRole ?? "?"), hasWindowID: \(windowIdentity != nil), hasElementID: \(elementIdentityKey != nil))"
    }

    public var debugDescription: String { description }
}

/// The web chat a Return would send in: its host and conversation for the question, and digests of the full addresses
/// of the page and the frames around the focused field, of that field's labels and of the conversation's heading.
public struct ConsentChatPage: Sendable, Equatable {
    public let host: String
    /// The focus is surely in the chat's message field (`FocusedPage.isMessageField`).
    public let isMessageField: Bool
    /// The heading of the open conversation, or a label of the message field that names it. Nil when neither does.
    public let conversation: String?
    let addressDigest: Data
    let labelDigest: Data?
    let headingDigest: Data?
    /// The words of a heading that may name the conversation, so not of "Messages" or "WhatsApp", which stay in every chat.
    private let headingWords: [String]
    /// A label of the message field, such as "Message Jan", has the heading's words.
    private let isNamedInLabel: Bool

    /// `urls`: the pages around the focused field, the innermost first. Nil when none of them is a web chat.
    public init?(urls: [URL], isMessageField: Bool, labels: [String] = [], heading: String? = nil, salt: Data) {
        guard let host = urls.first(where: KnownApps.isBrowserChat)?.host else { return nil }
        self.host = host.lowercased()
        self.isMessageField = isMessageField
        func digest(_ text: String) -> Data? { text.isEmpty ? nil : ConsentGuard.digest(text, salt: salt) }
        let heading = heading.map(Self.withoutCounts) ?? ""
        let labels = labels.map(Self.withoutCounts).filter { !$0.isEmpty }
        let siteWords = Set(host.lowercased().split(separator: ".").map(String.init))
        let words = Self.wordsAndNumbers(heading)
        let mayName = RiskGate.words(heading).contains { !Self.plainWords.contains($0) && !Self.sectionWords.contains($0) && !siteWords.contains($0) }
        headingWords = mayName ? words : []
        isNamedInLabel = mayName && labels.contains { label in
            Self.wordsAndNumbers(label).filter { !Self.plainWords.contains($0) } == words.filter { !Self.plainWords.contains($0) }
        }
        conversation = (mayName ? heading : labels.first(where: Self.namesConversation))
            .map { ObservationFormatter.clean($0, max: 80) }
        addressDigest = ConsentGuard.digest(urls.map(\.absoluteString).joined(separator: "\n"), salt: salt)
        labelDigest = digest(labels.joined(separator: "\n"))
        headingDigest = digest(heading)
    }

    /// What was seen at the question must be there again, and the same. Something that shows up only later is no change.
    func matches(_ later: ConsentChatPage) -> Bool {
        host == later.host && isMessageField == later.isMessageField && addressDigest == later.addressDigest
            && (labelDigest == nil || labelDigest == later.labelDigest)
            && (headingDigest == nil || headingDigest == later.headingDigest)
    }

    /// The heading surely names the conversation, because the window title or the message field does so too. Only then
    /// may the title change (a chat's title often announces a new message); any other heading is a guess.
    func isNamed(inTitle title: String?) -> Bool {
        guard !headingWords.isEmpty else { return false }
        // Only the title's first part: "Jan | Messenger" names Jan, "Anna - Team chat" under the heading "Team" doesn't.
        let first = title.map(Self.withoutCounts)?.components(separatedBy: CharacterSet(charactersIn: "|•·–—")).first?
            .components(separatedBy: " - ").first
        return isNamedInLabel || first.map(Self.wordsAndNumbers) == headingWords
    }

    /// "Projekt 1" and "Projekt 2" are two chats.
    private static func wordsAndNumbers(_ text: String) -> [String] {
        ConsentGuard.foldPolishAndLower(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// "(1) Jan" is the same conversation as "Jan". "Projekt (1)" is not "Projekt (2)": a number at the end may be a name's.
    static func withoutCounts(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*[(\[]\d+\+?[)\]]\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The words of labels such as "Type a message" or "Napisz wiadomość", which say nothing about the conversation.
    private static let plainWords: Set<String> = [
        "type", "write", "enter", "send", "start", "a", "an", "the", "your", "new", "unencrypted", "encrypted", "message", "messages",
        "text", "chat", "reply", "here", "compose", "composer", "input", "field", "box", "to", "in", "this", "conversation", "aa",
        "wpisz", "napisz", "wyslij", "wprowadz", "nowa", "swoja", "wiadomosc", "wiadomosci", "tekst", "czat", "odpowiedz", "tutaj",
        "tu", "pole", "do", "w", "na", "tej", "rozmowie", "tresc",
    ]

    /// The words of headings such as "All chats", "Czaty" or "Direct messages", which name a part of the page.
    private static let sectionWords: Set<String> = [
        "all", "and", "chats", "conversations", "direct", "dm", "dms", "inbox", "unread", "recent", "requests", "archived", "archive",
        "thread", "threads", "channel", "channels", "home", "activity", "web", "app", "beta", "primary", "other", "focused",
        "private", "i", "wszystkie", "czaty", "rozmowy", "rozmowa", "konwersacje", "konwersacja", "bezposrednie", "prywatne", "odebrane", "skrzynka",
        "odbiorcza", "nieprzeczytane", "ostatnie", "prosby", "archiwum", "zarchiwizowane", "watek", "watki", "kanal", "kanaly", "glowna",
        "aktywnosc", "inne", "messenger", "whatsapp", "discord", "slack", "teams", "microsoft", "google", "telegram", "linkedin",
        "instagram", "facebook", "twitter", "x", "gemini", "chatgpt", "claude",
    ]

    private static func namesConversation(_ label: String) -> Bool {
        RiskGate.words(label).contains { !plainWords.contains($0) }
    }
}

/// Complete live snapshot bound to a single user approval.
///
/// Any change in operation, app/window/element identity, warning dialog text, or any significant field
/// (recipient, amount, subject, content, etc.) invalidates approval — even if the button label is identical.
public struct ConsentSnapshot: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var operation: ConsentOperation
    /// Safe display detail for the user (never contains sensitive content; nil when redacted).
    public var operationDetail: String?
    /// Salted SHA-256 digest of the exact operation payload (URL, path, shortcut, typed/set text, etc.).
    public var operationDigest: Data
    public var target: ConsentTargetIdentity
    /// Significant fields sorted deterministically.
    public var fields: [ConsentField]
    /// Cleaned warning text of the active dialog/sheet, if any.
    public var dialogWarning: String?
    /// Salted SHA-256 digest of the full dialog warning text.
    public var dialogDigest: Data?
    /// Per-approval random salt reused only when re-reading the same action for verification.
    public var salt: Data
    /// False if a bounded read timed out or truncated before capturing all fields.
    public var isComplete: Bool
    /// True when triggered by a risky action (send, publish, pay, delete, shell, password, guarded shortcut).
    public var isRisky: Bool
    /// Set only for a send in a known web chat. Such a page is too large to read whole and changes with every
    /// new message, so in its message field an incomplete read asks with a warning, and only what tells where the
    /// message goes and what it says is compared (`matchesChat`). Any other field keeps the strict rules.
    public var chatPage: ConsentChatPage?
    /// The window's contents were deliberately not read, and `notes` say so: a line that a key or text runs or pastes in a
    /// terminal (its scrollback is never read), or a Return in a browser that reports no focused element. The app, the window,
    /// the focused element (or that there is none) and what Hyperglide itself typed are compared.
    public var leavesWindowUnread: Bool
    /// Goes with `leavesWindowUnread`: the window title, less an unread count, has to stay too.
    public var comparesTitle: Bool
    /// Finished lines for the question about what is known or wasn't checked. Only shown, never compared.
    public var notes: [String]
    /// The target is in a sheet, a dialog, an alert or a popover. Only for how the question is answered (`ConsentAnswer`),
    /// never compared, and not read again for the check after the yes.
    public var isInDialog: Bool
    /// Only one section of the window was read, whole (`SectionRead`), and the question says so. For a Return.
    public internal(set) var section: ConsentSection?
    /// Only the section around the button was read, but that to its end (`OperationSection`). The question says so, and the
    /// check after the yes reads the section again. Compared as strictly as a window that was read whole.
    public var coversOnlySection: Bool

    public init(operation: ConsentOperation, operationDetail: String? = nil, rawOperationPayload: String = "",
                target: ConsentTargetIdentity, fields: [ConsentField] = [], dialogWarning: String? = nil,
                rawDialogWarning: String? = nil, salt: Data, isComplete: Bool = true, isRisky: Bool = true,
                chatPage: ConsentChatPage? = nil, leavesWindowUnread: Bool = false, comparesTitle: Bool = false,
                notes: [String] = [], isInDialog: Bool = false, coversOnlySection: Bool = false) {
        self.operation = operation
        self.operationDetail = operationDetail.map { ObservationFormatter.clean($0, max: 120) }
        self.operationDigest = ConsentGuard.digest("\(operation.rawValue)|\(rawOperationPayload)", salt: salt)
        self.target = target
        // Preserve the order of identically labelled fields so swapping their values invalidates consent.
        self.fields = fields.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
        let cleanedWarning = dialogWarning.map { ObservationFormatter.clean($0, max: 120) }
        self.dialogWarning = cleanedWarning
        if let rawWarning = rawDialogWarning ?? dialogWarning, !rawWarning.isEmpty {
            self.dialogDigest = ConsentGuard.digest(rawWarning, salt: salt)
        } else {
            self.dialogDigest = nil
        }
        self.salt = salt
        self.isComplete = isComplete
        self.isRisky = isRisky
        self.chatPage = chatPage
        self.leavesWindowUnread = leavesWindowUnread
        self.comparesTitle = comparesTitle
        self.notes = notes
        self.isInDialog = isInDialog
        self.coversOnlySection = coversOnlySection
    }

    private var isChatMessage: Bool { chatPage?.isMessageField == true && operation == .send }

    /// True when verification cannot rely on this snapshot (incomplete read or any unreadable field).
    /// A message in a web chat and a line in a terminal may be incomplete, but an unreadable field still counts.
    public var isUnverifiable: Bool {
        guard !fields.contains(where: { !$0.isReadable }) else { return true }
        if isChatMessage || leavesWindowUnread { return target.windowIdentity == nil || target.elementIdentityKey == nil }
        guard isComplete else { return true }
        // `SectionRead` has already refused whatever lacks a name, a message, an attachment or a line.
        if section != nil { return target.windowIdentity == nil || target.elementIdentityKey == nil }
        func has(_ kind: ConsentFieldKind) -> Bool {
            fields.contains { $0.kind == kind && $0.displayValue?.isEmpty == false }
        }
        switch operation {
        case .pay: return !has(.amount) || !has(.recipient)
        case .send: return !has(.recipient) || !has(.content)
        case .publish: return !has(.content)
        case .delete: return coversOnlySection && (!has(.object) || !has(.extent))
        default: return false
        }
    }

    public func matches(_ other: ConsentSnapshot) -> Bool {
        guard !isUnverifiable, !other.isUnverifiable, coversOnlySection == other.coversOnlySection else { return false }
        if isChatMessage || other.isChatMessage { return matchesChat(other) }
        if leavesWindowUnread || other.leavesWindowUnread { return matchesUnreadWindow(other) }
        guard operation == other.operation,
              section == other.section,
              isSameChatPage(as: other),
              operationDigest == other.operationDigest,
              target.matches(other.target),
              dialogDigest == other.dialogDigest,
              fields.count == other.fields.count else {
            return false
        }
        return zip(fields, other.fields).allSatisfy { $0.matches($1) }
    }

    private func isSameChatPage(as other: ConsentSnapshot) -> Bool {
        guard let chatPage, let later = other.chatPage else { return chatPage == nil && other.chatPage == nil }
        return chatPage.matches(later)
    }

    /// The same target. The window title is left out: it counts unread messages, or names a terminal's running command.
    private func hasSameTarget(as other: ConsentSnapshot) -> Bool {
        var sameTitle = other.target
        sameTitle.windowTitle = target.windowTitle
        sameTitle.fullWindowTitle = target.fullWindowTitle
        return operation == other.operation && operationDigest == other.operationDigest && target.matches(sameTitle)
            && dialogDigest == other.dialogDigest
    }

    /// The same app, window, page, conversation and focused field, the same recipient fields and the same message.
    /// Whatever else is new on the page doesn't count.
    private func matchesChat(_ other: ConsentSnapshot) -> Bool {
        guard hasSameTarget(as: other), isSameChatPage(as: other) else { return false }
        if chatPage?.isNamed(inTitle: target.fullWindowTitle) != true {
            // No heading names the conversation, so the window title has to stay, less the unread count. A label that seems
            // to name it is only shown: whether it really does is a guess.
            func title(_ snapshot: ConsentSnapshot) -> String { ConsentChatPage.withoutCounts(snapshot.target.fullWindowTitle ?? "") }
            guard title(self) == title(other) else { return false }
        }
        func hasButton(_ fields: [ConsentField]) -> Bool { fields.contains { $0.label == ConsentGuard.defaultButtonLabel } }
        func messageParts(_ fields: [ConsentField]) -> Int { fields.filter { $0.kind == .content }.count }
        guard hasButton(fields) == hasButton(other.fields), messageParts(fields) == messageParts(other.fields) else { return false }
        return fields.allSatisfy { field in other.fields.contains(where: field.matches) }
            && other.fields.allSatisfy { field in field.kind != .recipient || fields.contains(where: field.matches) }
    }

    private func matchesUnreadWindow(_ other: ConsentSnapshot) -> Bool {
        func title(_ snapshot: ConsentSnapshot) -> String { ConsentChatPage.withoutCounts(snapshot.target.fullWindowTitle ?? "") }
        guard comparesTitle == other.comparesTitle, !comparesTitle || title(self) == title(other) else { return false }
        return leavesWindowUnread == other.leavesWindowUnread && hasSameTarget(as: other) && fields.count == other.fields.count
            && zip(fields, other.fields).allSatisfy { $0.matches($1) }
    }

    public var description: String {
        "ConsentSnapshot(op: \(operation.rawValue), risky: \(isRisky), complete: \(isComplete), fields: \(fields.count))"
    }

    public var debugDescription: String { description }
}

/// Non-sensitive reason why a consent-protected action stopped without retrying.
public enum ConsentStopReason: String, Sendable, Equatable, CaseIterable {
    case changed
    case unverifiable
    case expired
    /// macOS doesn't let Hyperglide ask Finder which files are selected.
    case finder
    /// The text would have gone into a password field: no approval allows that.
    case password

    public var localizationKey: String {
        "risk.consent.stopped_\(rawValue)"
    }

    public var safeMessage: String {
        L10n.tr(localizationKey)
    }
}

/// Outcome of reading the live target and significant fields for consent capture or re-verification.
public enum ConsentReadResult: Sendable {
    case verified(ConsentSnapshot)
    case unverifiable(ConsentStopReason)
}

/// Pure helpers for building, verifying, formatting, and redacting exact-effect consents.
public enum ConsentGuard {
    /// The label of the field that stands for the window's default button.
    public static let defaultButtonLabel = "default-button"

    /// Generates a fresh 32-byte salt for one consent attempt.
    public static func newSalt() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// Salted SHA-256 digest of a UTF-8 string.
    public static func digest(_ value: String, salt: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: salt)
        var length = UInt64(value.utf8.count).bigEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(value.utf8))
        return Data(hasher.finalize())
    }

    private static let polishFoldMap: [Character: Character] = [
        "ą": "a", "ć": "c", "ę": "e", "ł": "l", "ń": "n", "ó": "o", "ś": "s", "ź": "z", "ż": "z",
        "Ą": "a", "Ć": "c", "Ę": "e", "Ł": "l", "Ń": "n", "Ó": "o", "Ś": "s", "Ź": "z", "Ż": "z",
    ]

    /// Removes invisible format characters, folds Polish diacritics, and lowercases.
    public static func foldPolishAndLower(_ text: String) -> String {
        let visible = text.unicodeScalars.filter { $0.properties.generalCategory != .format }
        var result = String()
        result.reserveCapacity(text.utf8.count)
        for ch in String(String.UnicodeScalarView(visible)) {
            if let mapped = polishFoldMap[ch] {
                result.append(mapped)
            } else {
                result.append(contentsOf: String(ch).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased())
            }
        }
        return result
    }

    /// Whether an action requires confirmation under the current risk and `confirmEveryChange` settings.
    public static func shouldConfirm(action: Action, isRisky: Bool, confirmEveryChange: Bool) -> Bool {
        isRisky || (confirmEveryChange && action.isExternalChange)
    }

    /// Verifies a live re-read against an approved snapshot before the side effect happens.
    /// Returns `nil` when safe to execute, or the non-sensitive stop reason.
    public static func verify(approved: ConsentSnapshot, live: ConsentReadResult,
                              approvedAt: TimeInterval, now: TimeInterval,
                              window: TimeInterval = 15) -> ConsentStopReason? {
        guard now >= approvedAt, now - approvedAt < window else {
            return .expired
        }
        switch live {
        case .unverifiable(let reason):
            return reason
        case .verified(let current):
            if approved.isUnverifiable || current.isUnverifiable {
                return .unverifiable
            }
            return approved.matches(current) ? nil : .changed
        }
    }

    /// Safe, localized, non-sensitive stop message for both user display and controller handling.
    public static func stopMessage(for reason: ConsentStopReason) -> String {
        reason.safeMessage
    }

    /// Recognizes a consent stop message in either English or Polish so the agent loop never retries it.
    public static func isConsentStop(_ message: String) -> Bool {
        // A second line may say how much text had already gone in.
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        guard !trimmed.isEmpty else { return false }
        for reason in ConsentStopReason.allCases {
            for language in ResolvedInterfaceLanguage.allCases {
                let candidate = L10n.tr(reason.localizationKey, language: language)
                if trimmed == candidate { return true }
            }
        }
        return false
    }

    // MARK: - Field Classification & Redaction

    private static let sensitiveTerms: [String] = [
        "password", "passcode", "pin", "cvv", "cvc", "csc", "otp", "2fa", "mfa",
        "token", "secret", "api key", "apikey", "private key", "card number", "credit card",
        "debit card", "haslo", "hasla", "kod sms", "kod blik", "blik", "kod weryfikacyjny",
        "sekret", "klucz api", "klucz prywatny", "numer karty", "nr karty", "pesel", "kod dostepu",
        "verification code", "security code", "one time code", "recovery key", "seed phrase",
    ]

    private static let recipientTerms: [String] = [
        "to", "recipient", "recipients", "cc", "bcc", "email", "e-mail", "mail", "address",
        "phone", "mobile", "contact", "channel", "dm", "user", "username", "handle",
        "receiver", "payee", "beneficiary", "account", "iban", "destination", "send to", "share with",
        "do", "odbiorca", "odbiorcy", "adresat", "dw", "udw", "adres", "telefon", "nr telefonu",
        "numer telefonu", "kontakt", "kanal", "uzytkownik", "odbierajacy", "beneficjent",
        "rachunek", "konto", "nr konta", "numer konta", "odbiorca przelewu", "wyslij do", "udostepnij dla",
    ]

    private static let amountTerms: [String] = [
        "amount", "total", "price", "sum", "cost", "subtotal", "payment", "value",
        "fee", "tax", "tip", "charge", "transfer", "balance", "currency",
        "order total", "grand total", "you pay", "to pay",
        "kwota", "suma", "razem", "lacznie", "cena", "koszt", "wartosc", "platnosc",
        "do zaplaty", "przelew", "oplata", "podatek", "napiwek", "waluta", "saldo",
        "kwota przelewu", "calosc", "naleznosc",
    ]

    private static let subjectTerms: [String] = [
        "subject", "title", "topic", "headline", "heading",
        "temat", "tytul", "tytul przelewu", "naglowek",
    ]

    private static let contentTerms: [String] = [
        "message", "body", "content", "comment", "post", "reply", "text", "note",
        "description", "compose", "draft", "reason", "memo", "caption", "tweet", "details",
        "wiadomosc", "tresc", "komentarz", "odpowiedz", "tekst", "notatka", "opis", "wpis",
        "uwagi", "uzasadnienie", "szczegoly", "powod",
    ]

    private static func matchesAnyTerm(_ foldedLabel: String, terms: [String]) -> Bool {
        let words = foldedLabel.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
        guard !words.isEmpty else { return false }
        let joined = words.joined(separator: " ")
        return terms.contains { term in
            if term.contains(" ") {
                return joined == term || joined.hasPrefix(term + " ") || joined.hasSuffix(" " + term)
                    || joined.contains(" " + term + " ")
            }
            return words.contains(term)
        }
    }

    /// Labels of password fields only. PINs, card data and one-time codes are sensitive, not passwords.
    private static let passwordTerms: [String] = [
        "password", "passcode", "passphrase", "pass phrase", "pass word", "pass code", "passwd", "pwd",
        "passwordconfirmation", "passwordconfirm", "passwordfield", "passwordinput",
        "haslo", "hasla", "haslu", "haslem", "hasle", "hasel", "haslom", "haslami", "haslach",
    ]
    /// Words that also count at the end of a longer one ("newpassword", "confirmhasla").
    private static let passwordEndings = ["password", "passcode", "passphrase", "passwd", "pwd", "haslo", "hasla"]
    /// Names of one-time codes that contain a password word. They are codes, with the rules codes have.
    private static let oneTimeCodeNames: Set<String> = [
        "one time password", "one time passcode", "one time pass code", "onetime password", "onetime passcode",
        "onetimepassword", "onetimepasscode", "otp password", "otp passcode", "sms password", "sms passcode",
        "haslo jednorazowe", "hasla jednorazowe", "hasla jednorazowego", "haslem jednorazowym", "jednorazowe haslo",
        "jednorazowego hasla", "haslo sms", "hasla sms", "haslo z sms", "hasla z sms", "sms haslo",
    ]

    /// Whether a field's label names a password. The model may never enter text there, with or without
    /// approval; the other sensitive labels (`isSensitiveLabel`) keep their own rules. Only a label that is
    /// nothing but the name of a one-time code (`isOneTimeCodeLabel`) is exempt; any other mention of a password counts.
    public static func isPasswordLabel(_ label: String) -> Bool {
        guard !isOneTimeCodeLabel(label) else { return false }
        // As written, and with "loginPassword" and "password2" split into words.
        return [label, splittingCompounds(label)].map(paddedWords).contains { words in
            passwordTerms.contains { words.contains(" \($0) ") }
                || words.split(separator: " ").contains { word in passwordEndings.contains { word.hasSuffix($0) } }
        }
    }

    /// What may stand around the name of a one-time code: an instruction before it and its length after it.
    /// Nothing else, so a label that says anything more about a password is a password field.
    private static let codeInstruction = #"^(?:wpisz|podaj|wprowadz|enter|type|provide) (?:(?:your|the|swoj|swoje) )?"#
    private static let codeLength = #" (?:\([0-9]{1,2}[ -](?:cyfry?|digits?)\)|[0-9]{1,2}[ -](?:cyfry?|digits?))$"#

    /// Whether the whole label is the name of a one-time code that has a password word in it ("one-time
    /// password", "Wpisz hasło SMS (6 cyfr):"). Other punctuation, a line break or any further word makes it
    /// something else.
    private static func isOneTimeCodeLabel(_ label: String) -> Bool {
        var name = foldPolishAndLower(label).trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = name.last, last == ":" || last == "*" || last == " " { name.removeLast() }
        for addition in [codeInstruction, codeLength] {
            name = name.replacingOccurrences(of: addition, with: "", options: .regularExpression)
        }
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" }),
              !name.contains(" -"), !name.contains("- ") else { return false }
        return oneTimeCodeNames.contains(name.split { !$0.isLetter && !$0.isNumber }.joined(separator: " "))
    }

    /// Whether a field with this label follows the rules for PINs, cards and codes: every sensitive label,
    /// and every name `isPasswordLabel` lets through as a one-time code.
    public static func hasCodeRules(_ label: String) -> Bool {
        isSensitiveLabel(label) || isOneTimeCodeLabel(label)
    }

    /// The label's words, folded, with single spaces and one at each end.
    private static func paddedWords(_ text: String) -> String {
        " " + foldPolishAndLower(text).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
    }

    private static func splittingCompounds(_ text: String) -> String {
        var result = ""
        var previous: Character?
        for character in text {
            if let previous, (previous.isLowercase && character.isUppercase)
                || (previous.isLetter && character.isNumber) || (previous.isNumber && character.isLetter) {
                result.append(" ")
            }
            result.append(character)
            previous = character
        }
        return result
    }

    public static func isSensitiveLabel(_ label: String) -> Bool {
        let folded = foldPolishAndLower(label)
        guard !folded.isEmpty else { return false }
        return matchesAnyTerm(folded, terms: sensitiveTerms)
    }

    public static func classifyField(label: String, role: String, subrole: String?) -> (kind: ConsentFieldKind, isSensitive: Bool) {
        let secureRole = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let sensitive = secureRole || isSensitiveLabel(label)
        let folded = foldPolishAndLower(label)
        if matchesAnyTerm(folded, terms: recipientTerms) { return (.recipient, sensitive) }
        if matchesAnyTerm(folded, terms: amountTerms) { return (.amount, sensitive) }
        if matchesAnyTerm(folded, terms: subjectTerms) { return (.subject, sensitive) }
        if matchesAnyTerm(folded, terms: contentTerms) { return (.content, sensitive) }
        return (.other, sensitive)
    }

    /// Whether a focused field is a sensitive one by its kind or by any of its labels.
    public static func isSensitiveField(role: String?, subrole: String?, labels: [String]) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
            || labels.contains { hasCodeRules($0) || isPasswordLabel($0) }
    }

    // MARK: - What a message or a terminal line would carry

    /// The message a Return or a paste would send in a web chat: the text in the field and the text about to be pasted, as
    /// two things. `draft` is nil when the field couldn't be read. A sensitive field stops the send.
    public static func chatMessage(draft: String?, isSensitiveField: Bool, pasted: String?, replacesDraft: Bool,
                                   salt: Data) -> (fields: [ConsentField], notes: [String]) {
        func content(_ label: String, _ text: String) -> ConsentField {
            .make(kind: .content, label: label, rawValue: text, isSensitive: false, isReadable: true, salt: salt)
        }
        if isSensitiveField {
            return ([.make(kind: .content, label: "", rawValue: nil, isSensitive: true, isReadable: false, salt: salt)], [])
        }
        // The line break of a Return alone says nothing.
        let pasted = pasted.flatMap { $0.allSatisfy(\.isNewline) ? nil : $0 }
        var fields: [ConsentField] = []
        var notes: [String] = []
        if !replacesDraft {
            // Web editors fill an empty field with invisible characters.
            if let draft, !ObservationFormatter.clean(draft, max: 1).isEmpty {
                fields.append(content(pasted == nil ? "" : L10n.tr("risk.consent.message.in_field"), draft))
            } else {
                notes.append(L10n.tr(draft == nil ? "risk.consent.note.message_unreadable" : "risk.consent.note.message_empty"))
            }
        }
        if let pasted { fields.append(content(L10n.tr("risk.consent.message.to_paste"), pasted)) }
        return (fields, notes)
    }

    /// `text` on one line for a question, with line breaks and other invisible characters made visible. A long text loses its
    /// middle: the end of a command matters as much as its beginning.
    public static func preview(_ text: String, max: Int = 200) -> String {
        var shown = ""
        // Far more than is shown, without going through megabytes from the clipboard.
        let limit = max * 4
        let source = shortened(text, keeping: limit)
        for character in source {
            if character == "\n" || character == "\r" || character == "\r\n" { shown += " ⏎ "; continue }
            if character == "\t" { shown += "⇥"; continue }
            for scalar in character.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator:
                    shown += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                default: shown.unicodeScalars.append(scalar)
                }
            }
        }
        guard shown.count > max else { return shown }
        return String(shown.prefix(max * 2 / 3)) + " … " + String(shown.suffix(max / 3))
    }

    /// The first and last `count` characters of a text that has more than both.
    private static func shortened(_ text: String, keeping count: Int) -> String {
        guard text.count > count * 2 else { return text }
        return String(text.prefix(count)) + "…" + String(text.suffix(count))
    }

    private static let secretPatterns = [
        #"(?i)\b(?:authorization\s*[:=]|bearer\s+\S|x-token\s*[:=])"#,
        #"-----BEGIN [A-Z ]*PRIVATE KEY"#, #"\b(sk|pk|rk|ghp|gho|ghs|ghu|glpat|xox[abprs]|hf|npm)[-_][A-Za-z0-9_-]{12,}"#,
        #"\bgithub_pat_\w{12,}"#, #"\bAKIA[0-9A-Z]{12,}"#, #"\bAIza[A-Za-z0-9_-]{20,}"#, #"\beyJ[A-Za-z0-9_-]{10,}\."#,
    ]

    /// Unlike a link label, text about to be entered is displayed without stripping URL credentials.
    public static func hidesInput(_ text: String) -> Bool {
        // Never show an unchecked middle when the secret scan is bounded.
        text.count > 20_000 || containsCredentials(text)
    }

    public static func containsCredentials(_ text: String) -> Bool {
        looksSecret(text)
            || text.range(of: #"://[^/\s:@]*:[^/\s@]+@"#, options: .regularExpression) != nil
            || text.range(of: #"(?i)(?:^|\s)--(?:pass|password|token|access-token|auth-token|client-secret|api-key)\s+"#, options: .regularExpression) != nil
            || text.range(of: #"(?i)(?:^|\s)(?:(?:-u|--user)(?:\s+|=)\S+:|sshpass\s+-p)"#, options: .regularExpression) != nil
    }

    /// Whether `text` may be a password, key or token: it has the form of a known one, names one before a `:` or `=`, or is
    /// a single word that mixes letters with digits and is no path or address. A wrong yes only hides the preview.
    public static func looksSecret(_ text: String) -> Bool {
        let text = shortened(text, keeping: 10_000)
        if secretPatterns.contains(where: { text.range(of: $0, options: .regularExpression) != nil }) { return true }
        for line in text.split(whereSeparator: \.isNewline) {
            // A command may set several variables. Check all names before the last assignment.
            guard let sign = line.lastIndex(where: { $0 == ":" || $0 == "=" }) else { continue }
            let name = splittingCompounds(String(line[..<sign])).replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            if isSensitiveLabel(name) || isPasswordLabel(name) { return true }
        }
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return word.count >= 8 && !word.contains(where: { $0.isWhitespace || $0 == "/" })
            && word.contains(where: \.isLetter) && word.contains(where: \.isNumber)
    }

    private static let emailPattern = #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
    private static let currencyPattern = #"(?:[$€£]\s*\d{1,3}(?:[ ,.\x{00A0}]\d{3})*(?:[.,]\d{1,2})?|\d{1,3}(?:[ ,.\x{00A0}]\d{3})*(?:[.,]\d{1,2})?\s*(?:PLN|EUR|USD|GBP|CHF|zł|zl|€|\$|£))"#

    private static let emailRegex = try? NSRegularExpression(pattern: emailPattern)
    private static let currencyRegex = try? NSRegularExpression(pattern: currencyPattern, options: [.caseInsensitive])

    /// Extracts significant fields from static texts (key-value lines, all emails, all currency amounts).
    /// Sensitive key-value lines are redacted (`isSensitive = true`, `displayValue = nil`).
    public static func extractStaticFields(from texts: [String], salt: Data) -> [ConsentField] {
        var fields: [ConsentField] = []
        var seen = Set<String>()

        func addUnique(_ field: ConsentField, dedupeKey: String) {
            if seen.insert(dedupeKey).inserted {
                fields.append(field)
            }
        }

        for raw in texts {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            var sensitiveLine = false
            // Key-value summary line ("To: alice@example.com", "Do zapłaty: 199,00 zł", "Kwota: 50 PLN")
            if let colon = cleaned.firstIndex(of: ":") {
                let rawKey = String(cleaned[..<colon]).trimmingCharacters(in: .whitespaces)
                let rawValue = String(cleaned[cleaned.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !rawKey.isEmpty, rawKey.count <= 40, !rawValue.isEmpty {
                    let classification = classifyField(label: rawKey, role: "AXStaticText", subrole: nil)
                    if classification.kind != .other || classification.isSensitive {
                        let field = ConsentField.make(kind: classification.kind, label: rawKey, rawValue: rawValue,
                                                      isSensitive: classification.isSensitive, isReadable: true, salt: salt)
                        addUnique(field, dedupeKey: "kv:\(classification.kind.rawValue):\(foldPolishAndLower(rawKey)):\(field.valueDigest.base64EncodedString())")
                        sensitiveLine = classification.isSensitive
                    }
                }
            }
            if sensitiveLine { continue }
            let fullRange = NSRange(cleaned.startIndex..., in: cleaned)
            // All email addresses on the line
            if let emailRegex {
                for match in emailRegex.matches(in: cleaned, range: fullRange) {
                    guard let range = Range(match.range, in: cleaned) else { continue }
                    let email = String(cleaned[range])
                    let field = ConsentField.make(kind: .recipient, label: "", rawValue: email,
                                                  isSensitive: false, isReadable: true, salt: salt)
                    addUnique(field, dedupeKey: "email:\(field.valueDigest.base64EncodedString())")
                }
            }
            // All currency amounts on the line
            if let currencyRegex {
                for match in currencyRegex.matches(in: cleaned, range: fullRange) {
                    guard let range = Range(match.range, in: cleaned) else { continue }
                    let amount = String(cleaned[range]).trimmingCharacters(in: .whitespaces)
                    let field = ConsentField.make(kind: .amount, label: "", rawValue: amount,
                                                  isSensitive: false, isReadable: true, salt: salt)
                    addUnique(field, dedupeKey: "amount:\(field.valueDigest.base64EncodedString())")
                }
            }
        }
        return fields
    }

    /// True when the screen observation carries concrete form data (recipient, amount, subject,
    /// content, email, currency amount, or warning dialog text) that a model-written `confirm`
    /// must never gloss over.
    public static func hasSignificantContext(in screen: ScreenObservation) -> Bool {
        for element in screen.elements {
            if element.dialog != nil { return true }
            if element.isTextInput {
                let hasValue = !(element.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let classification = classifyField(label: element.label, role: element.role, subrole: element.subrole)
                if element.isSecure || classification.isSensitive { return true }
                if hasValue && (classification.kind != .other || element.role == "AXTextArea" || element.role == "AXTextField") {
                    return true
                }
            }
            if element.role == "AXStaticText" || element.role == "AXHeading" {
                let combined = [element.label, element.value ?? ""].joined(separator: " ")
                if !extractStaticFields(from: [combined], salt: Data()).isEmpty { return true }
            }
        }
        return false
    }

    // MARK: - Formatting

    /// Invisible non-Cf scalars that can carry hidden payloads or blank spoofing.
    private static let invisibleNonFormatScalars: Set<UInt32> = [
        0x034F, // Combining Grapheme Joiner
        0x115F, 0x1160, 0x3164, 0xFFA0, // Hangul / halfwidth fillers
        0x180B, 0x180C, 0x180D, 0x180E, 0x180F, // Mongolian variation selectors / vowel separator
        0x2800, // Braille Pattern Blank
    ]

    /// Invisible scalars stripped silently when appearing singly (and outside a run of 3+ invisibles).
    private static let silentStripScalars: Set<UInt32> = [
        0x00AD, // Soft hyphen
        0x200B, // Zero-width space
        0x2060, // Word joiner
        0xFEFF, // BOM / ZWNBSP
        0x200E, // LRM
        0x200F, // RLM
        0x061C, // Arabic Letter Mark
    ]

    /// Non-ASCII emoji scalar that can host a variation selector or participate in an emoji ZWJ sequence.
    private static func isEmojiHostScalar(_ s: Unicode.Scalar) -> Bool {
        s.properties.isEmoji && s.value >= 0x00A9
    }

    private static func isASCIIKeycapBase(_ s: Unicode.Scalar) -> Bool {
        (0x0030...0x0039).contains(s.value) || s.value == 0x0023 || s.value == 0x002A
    }

    /// Letters and combining marks of Arabic, Syriac, and Indic joining scripts that legitimately use ZWNJ/ZWJ.
    private static func isArabicOrIndicScriptScalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        let inScriptBlock = (0x0600...0x06FF).contains(v) && v != 0x061C
            || (0x0700...0x077F).contains(v)
            || (0x08A0...0x08FF).contains(v)
            || (0x0900...0x0DFF).contains(v) // Devanagari..Sinhala
            || (0x1000...0x109F).contains(v) // Myanmar
            || (0x1780...0x17FF).contains(v) // Khmer
            || (0xA8E0...0xA8FF).contains(v)
            || (0xFB50...0xFDFF).contains(v)
            || (0xFE70...0xFEFE).contains(v)
        guard inScriptBlock else { return false }
        switch s.properties.generalCategory {
        case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    /// Returns total scalar count of a valid UTS #51 emoji subdivision flag starting at `index`
    /// (`U+1F3F4` + 2..6 lowercase ASCII tag chars `[0-9a-z]` + `U+E007F`), or `nil`.
    private static func validSubdivisionFlagLength(in scalars: [Unicode.Scalar], from index: Int) -> Int? {
        guard scalars[index].value == 0x1F3F4 else { return nil }
        var j = index + 1
        var tagCount = 0
        while j < scalars.count, tagCount < 6 {
            let v = scalars[j].value
            if (0xE0030...0xE0039).contains(v) || (0xE0061...0xE007A).contains(v) {
                tagCount += 1
                j += 1
            } else {
                break
            }
        }
        guard tagCount >= 2, j < scalars.count, scalars[j].value == 0xE007F else { return nil }
        return (j - index) + 1
    }

    /// Sanitizes display text with explicit, testable Unicode rules so legitimate emoji and scripts stay intact
    /// while bidi spoofing, variation-selector/tag smuggling, and runs of invisible characters are stripped and warned:
    /// - (a) Kept untouched without warning: U+200D and U+FE0F/U+FE0E in valid emoji sequences, valid emoji subdivision
    ///       flag tag sequences, and U+200C/U+200D between Arabic/Indic script letters or combining marks.
    /// - (b) Stripped silently without warning: single soft hyphen (U+00AD), U+200B, U+2060, U+FEFF, U+200E, U+200F, U+061C.
    /// - (c) Stripped WITH warning: bidi controls (U+202A–202E, U+2066–2069), tag chars (U+E0000–E007F) outside a valid
    ///       flag, variation selectors (U+E0100–E01EF or misplaced U+FE00–FE0F), U+034F/U+180B–180F/U+2800/fillers,
    ///       other Cf/control chars, repeated soft hyphens, and any run of 3 or more consecutive invisible chars.
    /// Verification digests still hash the raw value.
    public static func sanitizeDisplay(_ text: String, preserveNewlines: Bool) -> (text: String, removedHidden: Bool) {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var warn = false
        let scalars = Array(text.unicodeScalars)
        var i = 0
        var consecutiveInvisible = 0
        var lastEmittedWasEmoji = false
        var lastEmittedWasVS = false
        var lastInvisibleWasSoftHyphen = false

        while i < scalars.count {
            let s = scalars[i]
            let v = s.value

            // (a) Valid emoji subdivision flag sequence (e.g. 🏴󠁧󠁢󠁥󠁮󠁧󠁿)
            if let flagLen = validSubdivisionFlagLength(in: scalars, from: i) {
                for k in 0..<flagLen { out.append(scalars[i + k]) }
                consecutiveInvisible = 0
                lastEmittedWasEmoji = true
                lastEmittedWasVS = false
                lastInvisibleWasSoftHyphen = false
                i += flagLen
                continue
            }

            // Standard line breaks and tabs
            if v == 0x0D { // \r or \r\n
                if i + 1 < scalars.count && scalars[i + 1].value == 0x0A { i += 1 }
                out.append(preserveNewlines ? Unicode.Scalar(0x0A)! : Unicode.Scalar(0x20)!)
                consecutiveInvisible = 0
                lastEmittedWasEmoji = false
                lastEmittedWasVS = false
                lastInvisibleWasSoftHyphen = false
                i += 1
                continue
            }
            if v == 0x0A || v == 0x09 {
                out.append(preserveNewlines ? s : Unicode.Scalar(0x20)!)
                consecutiveInvisible = 0
                lastEmittedWasEmoji = false
                lastEmittedWasVS = false
                lastInvisibleWasSoftHyphen = false
                i += 1
                continue
            }
            // Control/Unicode line separators become whitespace (never glue adjacent words together) and warn.
            if v == 0x0B || v == 0x0C || v == 0x85 || v == 0x2028 || v == 0x2029 {
                warn = true
                out.append(preserveNewlines ? Unicode.Scalar(0x0A)! : Unicode.Scalar(0x20)!)
                consecutiveInvisible = 0
                lastEmittedWasEmoji = false
                lastEmittedWasVS = false
                lastInvisibleWasSoftHyphen = false
                i += 1
                continue
            }

            let prevEmitted = consecutiveInvisible == 0 ? out.last : nil
            let nextScalar = (i + 1 < scalars.count) ? scalars[i + 1] : nil

            // (a) Single U+FE0F / U+FE0E after a valid emoji scalar or keycap sequence
            if (v == 0xFE0F || v == 0xFE0E), consecutiveInvisible == 0, !lastEmittedWasVS {
                let validEmojiVS = lastEmittedWasEmoji
                let validKeycapVS = prevEmitted.map(isASCIIKeycapBase) == true && nextScalar?.value == 0x20E3
                if validEmojiVS || validKeycapVS {
                    out.append(s)
                    lastEmittedWasVS = true
                    lastInvisibleWasSoftHyphen = false
                    i += 1
                    continue
                }
            }

            // (a) U+200D (ZWJ) in valid emoji ZWJ sequence or between Arabic/Indic script scalars
            if v == 0x200D, consecutiveInvisible == 0, let next = nextScalar {
                let validEmojiZWJ = lastEmittedWasEmoji && isEmojiHostScalar(next)
                let validScriptZWJ = prevEmitted.map(isArabicOrIndicScriptScalar) == true && isArabicOrIndicScriptScalar(next)
                if validEmojiZWJ || validScriptZWJ {
                    out.append(s)
                    lastEmittedWasVS = false
                    lastInvisibleWasSoftHyphen = false
                    i += 1
                    continue
                }
            }

            // (a) U+200C (ZWNJ) between Arabic/Indic script scalars
            if v == 0x200C, consecutiveInvisible == 0,
               let prev = prevEmitted, let next = nextScalar,
               isArabicOrIndicScriptScalar(prev), isArabicOrIndicScriptScalar(next) {
                out.append(s)
                lastEmittedWasVS = false
                lastInvisibleWasSoftHyphen = false
                i += 1
                continue
            }

            // (b) Silently stripped invisibles (unless repeated soft hyphen or run of 3+ invisibles)
            if silentStripScalars.contains(v) {
                consecutiveInvisible += 1
                if (v == 0x00AD && lastInvisibleWasSoftHyphen) || consecutiveInvisible >= 3 {
                    warn = true
                }
                lastInvisibleWasSoftHyphen = (v == 0x00AD)
                i += 1
                continue
            }

            // (c) Suspicious invisibles, bidi overrides/isolates, stray tags/variation selectors, other Cf/control
            let isBidiControl = (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
            let isTagScalar = (0xE0000...0xE007F).contains(v)
            let isVariationSelector = (0xFE00...0xFE0F).contains(v) || (0xE0100...0xE01EF).contains(v)
            let cat = s.properties.generalCategory
            if isBidiControl || isTagScalar || isVariationSelector || invisibleNonFormatScalars.contains(v)
                || cat == .format || cat == .control {
                consecutiveInvisible += 1
                warn = true
                lastInvisibleWasSoftHyphen = false
                i += 1
                continue
            }

            // Normal visible scalar
            out.append(s)
            consecutiveInvisible = 0
            lastEmittedWasEmoji = isEmojiHostScalar(s)
            lastEmittedWasVS = false
            lastInvisibleWasSoftHyphen = false
            i += 1
        }
        return (String(out), warn)
    }

    private static func strippingSelectedCount(_ detail: String, count: Int) -> String {
        for language in [ResolvedInterfaceLanguage.polish, .english] {
            let suffix = L10n.format("risk.consent.selected_items", language: language, "", String(count))
            if !suffix.isEmpty, detail.hasSuffix(suffix) {
                return String(detail.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return detail
    }

    /// Builds a safe, structured confirmation prompt directly from `snapshot` (never parsed from text).
    /// Sensitive values are masked, hidden/bidi characters are stripped from display values (with a warning),
    /// and no snapshot, salt, or verification digest is carried into UI.
    public static func prompt(for snapshot: ConsentSnapshot) -> ConsentPrompt {
        let isChatMessageSend = snapshot.operation == .send
            && (snapshot.chatPage?.isMessageField == true || snapshot.section?.surface == .chat)
        let fileFields = snapshot.fields.filter { $0.kind == .file }
        let isFileDeletion = snapshot.operation == .delete && !fileFields.isEmpty
        let contentIsAction: Bool = switch snapshot.operation {
        case .send, .type, .set, .publish: true
        case .click, .drag, .scroll, .key, .open, .pay, .delete, .submit, .password, .shortcut: false
        }
        var hadHidden = false
        func clean(_ raw: String, preserveNewlines: Bool = false) -> String {
            let result = sanitizeDisplay(raw, preserveNewlines: preserveNewlines)
            if result.removedHidden { hadHidden = true }
            return result.text
        }

        let title: String
        if isChatMessageSend {
            title = L10n.tr("risk.consent.header.send_message")
        } else if isFileDeletion {
            if fileFields.count == 1, let shown = fileFields[0].displayValue, !fileFields[0].isSensitive {
                let split = ConsentFileDisplay.split(clean(shown))
                title = split.name.isEmpty
                    ? L10n.plural("risk.consent.header.trash_many", fileFields.count)
                    : L10n.format("risk.consent.header.trash_one", split.name)
            } else {
                title = L10n.plural("risk.consent.header.trash_many", fileFields.count)
            }
        } else {
            title = L10n.format("risk.consent.header", snapshot.operation.localizedTitle)
        }
        var items: [ConsentPrompt.Item] = []
        let cleanedDetail: String? = snapshot.operationDetail.flatMap { rawDetail in
            guard !rawDetail.isEmpty else { return nil }
            let base = isFileDeletion ? strippingSelectedCount(rawDetail, count: fileFields.count) : rawDetail
            let detail = clean(base)
            return detail.isEmpty ? nil : detail
        }
        if let detail = cleanedDetail {
            items.append(ConsentPrompt.Item(
                role: .detail,
                label: L10n.tr("risk.consent.label.detail"),
                value: detail,
                flatLine: L10n.format("risk.consent.line.detail", detail)
            ))
        }
        let appName = clean(snapshot.target.appName)
        items.append(ConsentPrompt.Item(
            role: .app,
            label: L10n.tr("risk.consent.label.app"),
            value: appName,
            flatLine: L10n.format("risk.consent.line.app", appName)
        ))
        if let chatPage = snapshot.chatPage {
            let host = clean(chatPage.host)
            items.append(ConsentPrompt.Item(
                role: .site,
                label: L10n.tr("risk.consent.label.site"),
                value: host,
                flatLine: L10n.format("risk.consent.line.site", host)
            ))
            if let rawConversation = chatPage.conversation {
                let conversation = clean(rawConversation)
                let quoted = L10n.format("risk.consent.quoted", conversation)
                items.append(ConsentPrompt.Item(
                    role: .conversation,
                    label: L10n.tr("risk.consent.label.conversation"),
                    value: quoted,
                    flatLine: L10n.format("risk.consent.line.conversation", conversation)
                ))
            } else {
                let unknown = L10n.tr("risk.consent.line.conversation_unknown")
                items.append(ConsentPrompt.Item(
                    role: .conversationUnknown,
                    label: "",
                    value: unknown,
                    flatLine: unknown
                ))
            }
        }
        if let section = snapshot.section {
            let name = clean(section.name)
            let isChat = section.surface == .chat
            items.append(ConsentPrompt.Item(
                role: .conversation,
                label: L10n.tr(isChat ? "risk.consent.label.conversation" : "risk.consent.label.session"),
                value: L10n.format("risk.consent.quoted", name),
                flatLine: L10n.format(isChat ? "risk.consent.line.conversation" : "risk.consent.line.session", name)
            ))
        }
        let windowName = snapshot.target.windowTitle.flatMap { $0.isEmpty ? nil : $0 }
        if let rawWindow = windowName {
            let cleanedWindow = clean(rawWindow)
            let quoted = L10n.format("risk.consent.quoted", cleanedWindow)
            items.append(ConsentPrompt.Item(
                role: .window,
                label: L10n.tr("risk.consent.label.window"),
                value: quoted,
                flatLine: L10n.format("risk.consent.line.window", cleanedWindow)
            ))
        } else if snapshot.target.windowIdentity != nil {
            let unnamed = L10n.tr("risk.consent.unnamed_window")
            items.append(ConsentPrompt.Item(
                role: .window,
                label: L10n.tr("risk.consent.label.window"),
                value: unnamed,
                flatLine: L10n.format("risk.consent.line.window", unnamed)
            ))
        }
        let hasConversation = snapshot.chatPage?.conversation.map { !$0.isEmpty } ?? false
        let hasIdentifyingField = snapshot.fields.contains {
            $0.kind != .other && !$0.isSensitive && ($0.displayValue?.isEmpty == false)
        }
        let hasContextBesidesElement = cleanedDetail != nil || hasConversation || hasIdentifyingField
        if let rawLabel = snapshot.target.elementLabel, !rawLabel.isEmpty {
            let label = clean(rawLabel)
            let quoted = L10n.format("risk.consent.quoted", label)
            items.append(ConsentPrompt.Item(
                role: .element,
                label: L10n.tr("risk.consent.label.element"),
                value: quoted,
                flatLine: L10n.format("risk.consent.line.element", quoted)
            ))
        } else if snapshot.target.elementRole != nil, !hasContextBesidesElement {
            let unnamed = L10n.tr("risk.consent.unnamed_element")
            items.append(ConsentPrompt.Item(
                role: .element,
                label: L10n.tr("risk.consent.label.element"),
                value: unnamed,
                flatLine: L10n.format("risk.consent.line.element", unnamed)
            ))
        }
        for field in snapshot.fields {
            let rawValueText: String
            if field.isSensitive {
                rawValueText = L10n.tr("risk.consent.redacted")
            } else if let shown = field.displayValue {
                rawValueText = clean(shown, preserveNewlines: field.kind == .content)
            } else {
                rawValueText = L10n.tr("risk.consent.redacted")
            }
            if snapshot.section != nil, field.kind == .file {
                let label = ConsentFieldKind.attachment.localizedLabel
                items.append(ConsentPrompt.Item(role: .field(.other), label: label, value: rawValueText,
                                                flatLine: L10n.format("risk.consent.line.field", label, rawValueText)))
                continue
            }
            if snapshot.coversOnlySection, field.kind == .other, field.label.isEmpty {
                // A text of the section that nobody knows is no field.
                let label = L10n.tr("risk.consent.label.other")
                items.append(ConsentPrompt.Item(role: .field(.other), label: label, value: rawValueText,
                                                flatLine: L10n.format("risk.consent.line.field", label, rawValueText)))
                continue
            }
            let cleanedSublabel = field.label.isEmpty ? nil : clean(field.label)
            let flatLine: String
            if let cleanedSublabel, !cleanedSublabel.isEmpty {
                flatLine = L10n.format("risk.consent.line.field_labeled", field.kind.localizedLabel, cleanedSublabel, rawValueText)
            } else {
                flatLine = L10n.format("risk.consent.line.field", field.kind.localizedLabel, rawValueText)
            }
            items.append(ConsentPrompt.Item(
                role: .field(field.kind),
                label: field.kind.localizedLabel,
                sublabel: cleanedSublabel,
                value: rawValueText,
                flatLine: flatLine
            ))
        }
        if let rawWarning = snapshot.dialogWarning, !rawWarning.isEmpty {
            let warning = clean(rawWarning)
            let flat = L10n.format("risk.consent.line.warning", warning)
            items.append(ConsentPrompt.Item(
                role: .dialogWarning,
                label: "",
                value: flat,
                flatLine: flat
            ))
        }
        let coversSection = snapshot.section != nil || snapshot.coversOnlySection
        if coversSection || (snapshot.chatPage != nil && !snapshot.isComplete) {
            let text = L10n.tr(coversSection ? "risk.consent.line.section_only" : "risk.consent.line.incomplete")
            items.append(ConsentPrompt.Item(
                role: .incompleteWarning,
                label: "",
                value: text,
                flatLine: text
            ))
        }
        if hadHidden {
            let text = L10n.tr("risk.consent.line.hidden_chars")
            items.append(ConsentPrompt.Item(
                role: .hiddenCharsWarning,
                label: "",
                value: text,
                flatLine: text
            ))
        }
        for rawNote in snapshot.notes {
            let note = clean(rawNote)
            let warning = rawNote == L10n.tr("risk.consent.note.terminal_unknown")
                || rawNote == L10n.tr("risk.consent.note.terminal_rest")
                || rawNote == L10n.tr("risk.consent.note.clipboard_lines")
                || rawNote == L10n.tr("risk.consent.note.clipboard_other_types")
            items.append(ConsentPrompt.Item(
                role: warning ? .incompleteWarning : .note,
                label: "",
                value: note,
                flatLine: note
            ))
        }
        return ConsentPrompt(
            title: title,
            items: items,
            isChatMessageSend: isChatMessageSend,
            contentIsAction: contentIsAction,
            isFileDeletion: isFileDeletion
        )
    }

    /// Builds a structured PL/EN confirmation prompt for the user showing operation, app/window/element
    /// identity, warning text, and significant fields (with sensitive values redacted).
    public static func formatPrompt(for snapshot: ConsentSnapshot) -> String {
        prompt(for: snapshot).flatText
    }
}

/// Who wrote a confirmation question shown in the command bar.
/// `.model` is used exclusively for model-initiated `confirm` actions; app-verified prompts and local commands use `.app`.
public enum ConsentSource: Sendable, Equatable {
    case app
    case model
}

/// Safe, structured display data built directly from a `ConsentSnapshot` (never parsed from text).
/// Carries only localized labels and masked display values — never raw secrets, salts, or verification digests.
public struct ConsentPrompt: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Role: Sendable, Equatable {
        case conversation
        case conversationUnknown
        case site
        case app
        case detail
        case element
        case window
        case field(ConsentFieldKind)
        case dialogWarning
        case incompleteWarning
        case hiddenCharsWarning
        case note
    }

    public struct Item: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        public var role: Role
        public var label: String
        public var sublabel: String?
        public var value: String
        public var flatLine: String

        public init(role: Role, label: String, sublabel: String? = nil, value: String, flatLine: String) {
            self.role = role
            self.label = label
            self.sublabel = sublabel
            self.value = value
            self.flatLine = flatLine
        }

        /// Display label combining `label` and optional `sublabel` (e.g. "Treść (już w polu)").
        public var displayLabel: String {
            guard let sublabel, !sublabel.isEmpty else { return label }
            return "\(label) (\(sublabel))"
        }

        public var description: String { "ConsentPrompt.Item(role: \(role))" }
        public var debugDescription: String { description }
    }

    public var title: String
    public var items: [Item]
    /// True only when sending a message in a known web chat message field (where technical detail is "Shortcut return").
    public var isChatMessageSend: Bool
    /// True when the field content itself is what is being typed, set, sent, or published.
    public var contentIsAction: Bool
    /// True when deleting one or more named files (e.g. moving selected Finder items to Trash).
    public var isFileDeletion: Bool

    public init(
        title: String,
        items: [Item],
        isChatMessageSend: Bool = false,
        contentIsAction: Bool = false,
        isFileDeletion: Bool = false
    ) {
        self.title = title
        self.items = items
        self.isChatMessageSend = isChatMessageSend
        self.contentIsAction = contentIsAction
        self.isFileDeletion = isFileDeletion
    }

    /// Flat multi-line prompt built strictly from `title` and `items` so structured and flat views never diverge.
    public var flatText: String {
        ([title] + items.map(\.flatLine)).joined(separator: "\n")
    }

    public var description: String {
        "ConsentPrompt(items: \(items.count), chatMessage: \(isChatMessageSend), contentIsAction: \(contentIsAction), fileDeletion: \(isFileDeletion))"
    }

    public var debugDescription: String { description }
}

/// Display-only split of a sanitized file path for confirmation cards.
/// Never alters the full path stored in `ConsentPrompt.Item.value` or `flatText`.
public struct ConsentFileDisplay: Sendable, Equatable {
    public let fullPath: String
    public let name: String
    public let folder: String?

    public init(fullPath: String, name: String, folder: String?) {
        self.fullPath = fullPath
        self.name = name
        self.folder = folder
    }

    /// Splits a file path into its display name and optional shortened parent folder (`~` for home).
    public static func split(_ path: String, homeDirectory: String = NSHomeDirectory()) -> ConsentFileDisplay {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard normalized.contains("/") else {
            return ConsentFileDisplay(fullPath: path, name: normalized, folder: nil)
        }
        let ns = normalized as NSString
        let name = ns.lastPathComponent
        let parent = ns.deletingLastPathComponent
        let shortenedParent = shortenHome(parent, homeDirectory: homeDirectory)
        return ConsentFileDisplay(
            fullPath: path,
            name: name.isEmpty ? normalized : name,
            folder: shortenedParent.isEmpty ? nil : shortenedParent
        )
    }

    /// Replaces `homeDirectory` prefix with `~` only on a path boundary.
    public static func shortenHome(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        var home = homeDirectory
        while home.count > 1 && home.hasSuffix("/") {
            home.removeLast()
        }
        guard home.count > 1 else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    /// Returns the shared shortened folder when every item has the exact same non-empty folder.
    public static func commonFolder(for items: [ConsentFileDisplay]) -> String? {
        guard let first = items.first?.folder, !first.isEmpty else { return nil }
        return items.allSatisfy { $0.folder == first } ? first : nil
    }
}

public extension Action {
    /// True for actions that can change external application state or trigger side effects.
    /// Used when `confirmEveryChange` is enabled. Pure cursor hover (`move`), annotations,
    /// `say`, `wait`, `look`, `done` and `confirm` itself are not external changes.
    var isExternalChange: Bool {
        switch self {
        case .click, .drag, .scroll, .type, .set, .key, .open:
            return true
        case .move, .wait, .look, .say, .annotate, .clearAnnotations, .confirm, .done:
            return false
        }
    }
}
