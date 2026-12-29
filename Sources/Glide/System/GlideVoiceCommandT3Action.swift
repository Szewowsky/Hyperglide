import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import GlideCore

/// Errors thrown by `T3VoiceAction`.
enum T3VoiceActionError: LocalizedError, Equatable {
    case appNotFound(bundleID: String, fallbackPath: String)
    case launchFailed(String)
    case newDraftUnconfirmed, shelfFieldUnavailable, shelfInsertionUnverified, attachmentUnverified
    case imageAttachedCaptionSkipped, imageAttachedCaptionUnverified

    var errorDescription: String? {
        switch self {
        case .attachmentUnverified: return L10n.tr("t3.shelf.image_unverified")
        case .imageAttachedCaptionSkipped: return L10n.tr("t3.shelf.image_attached_caption_skipped")
        case .imageAttachedCaptionUnverified: return L10n.tr("t3.shelf.image_attached_caption_unverified")
        case .newDraftUnconfirmed: return L10n.tr("t3.shelf.new_unconfirmed")
        case .shelfFieldUnavailable: return L10n.tr("t3.shelf.unavailable")
        case .shelfInsertionUnverified: return L10n.tr("t3.shelf.unverified")
        case let .appNotFound(bundleID, fallbackPath):
            return L10n.format("t3.error.not_found", bundleID, fallbackPath)
        case let .launchFailed(reason):
            return L10n.format("t3.error.launch_failed", reason)
        }
    }
}

/// Safe metadata read from the single currently focused AX element in T3 Code.
/// Never stores or returns the field's text content.
struct T3FocusedFieldMetadata: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var title: String?
    var description: String?
    var placeholder: String?
    var domIdentifier: String?
    var domClasses: [String] = []
    var isEnabled: Bool?
    var isValueSettable: Bool?
    var isSecure: Bool = false
    /// UTF-16 length from `AXNumberOfCharacters`, when exposed.
    var characterCount: Int?
    /// Boolean-only emptiness signal when `AXNumberOfCharacters` is unavailable (never holds text).
    var hasNonEmptyValue: Bool?
}

/// Classification of T3 Code's active UI focus before preparing a voice draft.
enum T3FieldAssessment: Equatable, Sendable {
    case confirmedEmptyPrompt
    case nonEmptyField
    case unsafeOrOtherField(reason: String)
    case uncertain
}

/// Conservative classifier requiring positive confirmation of an empty T3 prompt field.
enum T3PromptFieldClassifier {
    private static let editableRoles: Set<String> = ["AXTextArea", "AXTextField"]

    private static let securityTokens: Set<String> = [
        "password", "passcode", "haslo", "secret", "token", "apikey", "klucz",
    ]
    private static let securityBigrams: [(String, String)] = [("api", "key")]

    private static let terminalTokens: Set<String> = [
        "terminal", "xterm", "pty", "shell", "zsh", "bash", "console", "konsola",
    ]
    private static let terminalBigrams: [(String, String)] = [("command", "line")]

    private static let otherFieldTokens: Set<String> = [
        "search", "szukaj", "wyszukaj", "filter", "filtr", "find", "znajdz",
        "branch", "galaz", "commit", "rename", "url", "path", "sciezka",
        "settings", "ustawienia", "login", "email",
    ]
    private static let otherFieldBigrams: [(String, String)] = [
        ("zmien", "nazwe"),
        ("model", "picker"),
        ("wybierz", "model"),
        ("select", "model"),
    ]

    /// Answer fields of a question form in T3 Code (e.g. "Pytanie 1/2", "Type your answer"). They often carry
    /// generic composer cues such as "reply", "odpowiedz" or "wpisz", so these cues must win over prompt cues.
    /// Matched on metadata only (labels, placeholder, DOM id/classes), never on the field's text.
    private static let answerFieldTokens: Set<String> = [
        "question", "questions", "questionnaire", "answer", "answers", "quiz", "survey",
        "pytanie", "pytania", "pytan", "pytaniu", "odpowiedzi", "ankieta", "ankiety",
    ]
    private static let answerFieldBigrams: [(String, String)] = [
        ("twoja", "odpowiedz"),
        ("wpisz", "odpowiedz"),
        ("napisz", "odpowiedz"),
        ("wlasna", "odpowiedz"),
        ("inna", "odpowiedz"),
    ]

    private static let promptTokens: Set<String> = [
        "prompt", "message", "wiadomosc", "ask", "zapytaj", "chat", "composer",
        "followup", "reply", "odpowiedz", "wpisz", "napisz",
    ]
    private static let promptBigrams: [(String, String)] = [("follow", "up")]

    // T3's empty contenteditable exposes one line break via Accessibility.
    static func isEmptyEditorLine(_ metadata: T3FocusedFieldMetadata, value: @autoclosure () -> String?) -> Bool {
        guard metadata.role == "AXTextArea", metadata.characterCount == 1,
              assess(metadata) == .nonEmptyField else { return false }
        return value() == "\n"
    }

    /// Emptiness of a value read without `AXNumberOfCharacters`: "" anywhere, plus T3's single line break
    /// in its `AXTextArea` editor. A space or any other character is content.
    static func isEmptyValue(_ text: String, role: String?) -> Bool {
        text.isEmpty || (role == "AXTextArea" && text == "\n")
    }

    /// The value is read only for a non-secure field without a character count that already qualifies as an
    /// enabled, writable prompt apart from its emptiness. Rejected or uncertain fields are never read.
    static func shouldProbeValue(_ metadata: T3FocusedFieldMetadata) -> Bool {
        guard !metadata.isSecure, metadata.characterCount == nil, metadata.hasNonEmptyValue == nil else { return false }
        var probe = metadata
        probe.hasNonEmptyValue = false
        return assess(probe) == .confirmedEmptyPrompt
    }

    /// Strict check on every read right before a write: confirmed prompt, explicitly writable, and empty either by
    /// count (`0`) or, without a count, by the boolean signal (`false`). Anything unknown refuses.
    static func isConfirmedEmptyWritable(_ metadata: T3FocusedFieldMetadata?) -> Bool {
        guard let metadata, assess(metadata) == .confirmedEmptyPrompt, metadata.isValueSettable == true else { return false }
        if let count = metadata.characterCount { return count == 0 }
        return metadata.hasNonEmptyValue == false
    }

    /// The pinned recipient keeps its kind: a different role, subrole or DOM id means another element took its place.
    static func isSameFieldKind(pinned: T3FocusedFieldMetadata, current: T3FocusedFieldMetadata) -> Bool {
        pinned.role != nil && pinned.role == current.role && pinned.subrole == current.subrole
            && pinned.domIdentifier == current.domIdentifier && !current.isSecure
    }

    /// Names an answer field of a question form, whatever its role.
    static func isAnswerField(_ metadata: T3FocusedFieldMetadata) -> Bool {
        matches(tokenizedMetadata(from: metadata), singletons: answerFieldTokens, bigrams: answerFieldBigrams)
    }

    /// Names a terminal, also one inside an editor.
    static func isTerminal(_ metadata: T3FocusedFieldMetadata) -> Bool {
        matches(tokenizedMetadata(from: metadata), singletons: terminalTokens, bigrams: terminalBigrams)
    }

    /// Names a field where a message is written.
    static func isPrompt(_ metadata: T3FocusedFieldMetadata) -> Bool {
        matches(tokenizedMetadata(from: metadata), singletons: promptTokens, bigrams: promptBigrams)
    }

    static func isSearch(_ metadata: T3FocusedFieldMetadata) -> Bool {
        matches(tokenizedMetadata(from: metadata), singletons: ["search", "szukaj", "wyszukaj", "filter", "filtr", "find", "znajdz"], bigrams: [])
    }

    /// The label of an open file in VS Code ends with its editor group. Its chat is built from the same editor, so without the
    /// group nothing says that it is code.
    static func isCodeEditor(_ metadata: T3FocusedFieldMetadata) -> Bool {
        matches(tokenizedMetadata(from: metadata), singletons: [], bigrams: [("editor", "group"), ("grupa", "edytorow")])
    }

    static func isImageRemovalLabel(_ label: String) -> Bool {
        ["remove image", "usuń image", "usuń obraz", "usuń zdjęcie"].contains { label.lowercased().hasPrefix($0) }
    }

    static func assess(_ metadata: T3FocusedFieldMetadata?) -> T3FieldAssessment {
        guard let metadata else { return .uncertain }

        if metadata.isSecure || metadata.subrole == (kAXSecureTextFieldSubrole as String) {
            return .unsafeOrOtherField(reason: L10n.tr("t3.field.confidential"))
        }

        let tokens = tokenizedMetadata(from: metadata)

        if matches(tokens, singletons: securityTokens, bigrams: securityBigrams) {
            return .unsafeOrOtherField(reason: L10n.tr("t3.field.confidential"))
        }
        if matches(tokens, singletons: terminalTokens, bigrams: terminalBigrams) {
            return .unsafeOrOtherField(reason: L10n.tr("t3.field.terminal"))
        }
        // Checked before prompt cues: an answer field with "Reply"/"Odpowiedz"/"Wpisz" is still not the composer.
        if matches(tokens, singletons: answerFieldTokens, bigrams: answerFieldBigrams) {
            return .unsafeOrOtherField(reason: L10n.tr("t3.field.answer"))
        }
        if metadata.subrole == (kAXSearchFieldSubrole as String)
            || matches(tokens, singletons: otherFieldTokens, bigrams: otherFieldBigrams) {
            return .unsafeOrOtherField(reason: L10n.tr("t3.field.other"))
        }

        guard let role = metadata.role, editableRoles.contains(role) else {
            return .uncertain
        }
        guard metadata.isEnabled != false, metadata.isValueSettable != false else {
            return .uncertain
        }
        guard matches(tokens, singletons: promptTokens, bigrams: promptBigrams) else {
            return .uncertain
        }

        if let count = metadata.characterCount {
            return count == 0 ? .confirmedEmptyPrompt : .nonEmptyField
        }
        if let hasNonEmpty = metadata.hasNonEmptyValue {
            return hasNonEmpty ? .nonEmptyField : .confirmedEmptyPrompt
        }
        return .uncertain
    }

    private static func tokenizedMetadata(from metadata: T3FocusedFieldMetadata) -> [String] {
        let parts: [String?] = [
            metadata.role,
            metadata.subrole,
            metadata.title,
            metadata.description,
            metadata.placeholder,
            metadata.domIdentifier,
            metadata.domClasses.joined(separator: " "),
        ]
        let combined = parts
            .compactMap { $0 }
            .joined(separator: " ")
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "Ł", with: "l")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pl_PL"))
            .lowercased()

        return combined
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    private static func matches(_ tokens: [String], singletons: Set<String>, bigrams: [(String, String)]) -> Bool {
        if tokens.contains(where: { singletons.contains($0) }) {
            return true
        }
        guard tokens.count >= 2 else { return false }
        for idx in 0..<(tokens.count - 1) {
            if bigrams.contains(where: { $0.0 == tokens[idx] && $0.1 == tokens[idx + 1] }) {
                return true
            }
        }
        return false
    }
}

/// Finds the image-remove buttons of the composer. A failed Accessibility call is never taken for “no attachment”.
enum T3AttachmentScan {
    struct Unreadable: Error {}

    /// The value of one Accessibility read, nil when the element has no such attribute. Throws when the call itself
    /// failed, which says nothing about the element.
    static func checked<Value>(_ status: AXError, _ value: Value?) throws -> Value? {
        switch status {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw Unreadable()
        }
    }

    /// The remove buttons two levels under `root`, or nil when they can't be told: `root` has no readable children, or
    /// some element couldn't be read and no button was found elsewhere. A found button counts even then: a known
    /// attachment must refuse a write also where an unknown count is let through.
    static func removeButtons<Node>(under root: Node, children: (Node) throws -> [Node],
                                    isRemoveButton: (Node) throws -> Bool) -> [Node]? {
        guard let groups = try? children(root), !groups.isEmpty else { return nil }
        var found: [Node] = []
        var unreadable = false
        for group in groups.prefix(12) {
            guard let nodes = try? children(group) else {
                unreadable = true
                continue
            }
            for node in nodes.prefix(24) {
                do {
                    if try isRemoveButton(node) { found.append(node) }
                } catch {
                    unreadable = true
                }
            }
        }
        return found.isEmpty && unreadable ? nil : found
    }
}

/// Reads a field's metadata, one question after another. No question starts once `mayAsk` says no: what it would have
/// told stays unknown.
enum T3FieldScan {
    static func metadata(mayAsk: () -> Bool, attributes: () -> T3FocusedFieldMetadata?, isValueSettable: () -> Bool?,
                         value: () -> String?) -> T3FocusedFieldMetadata {
        guard mayAsk(), var meta = attributes() else { return T3FocusedFieldMetadata() }
        if mayAsk() { meta.isValueSettable = isValueSettable() }
        if T3PromptFieldClassifier.isEmptyEditorLine(meta, value: mayAsk() ? value() : nil) { meta.characterCount = 0 }
        // Never inspect AXValue on secure fields or on a field the metadata rules out or leaves uncertain (answer
        // form, terminal, search...); only derive the emptiness boolean when characterCount is absent.
        if T3PromptFieldClassifier.shouldProbeValue(meta), mayAsk(), let text = value() {
            meta.hasNonEmptyValue = !T3PromptFieldClassifier.isEmptyValue(text, role: meta.role)
        }
        return meta
    }
}

/// Finds the page shown in a window without the focused element.
enum T3PageScan {
    static let maxDepth = 10
    static let maxNodes = 80

    /// The shallowest web area under `window`, so that a page embedded in T3's own is never taken for it. Nil when there
    /// is none within the limits or an element on the way couldn't be read: the page is then unknown, not guessed.
    static func webArea<Node>(under window: Node, role: (Node) throws -> String?,
                              children: (Node) throws -> [Node]) -> Node? {
        var level = [window]
        var remaining = maxNodes
        for _ in 0..<maxDepth {
            guard !level.isEmpty, level.count <= remaining else { return nil }
            remaining -= level.count
            do {
                for node in level {
                    if try role(node) == "AXWebArea" { return node }
                }
                var next: [Node] = []
                for node in level { next += try children(node) }
                level = next
            } catch {
                return nil
            }
        }
        return nil
    }
}

/// One-time `AXManualAccessibility` switch per T3 process, shared by the asynchronous focus probe and the
/// synchronous active-recipient read. A failed switch is attempted again on the next call.
struct T3ManualAXPreparation {
    private(set) var prepared = Set<pid_t>()

    /// `true` when this call must switch the tree on (first call for `pid`, or after a failure).
    mutating func begin(pid: pid_t) -> Bool { prepared.insert(pid).inserted }

    mutating func failed(pid: pid_t) { prepared.remove(pid) }

    /// Synchronous variant: no sleep, no other thread. Returns `true` only when the tree was switched on just now.
    mutating func prepareSynchronously(pid: pid_t, enable: (pid_t) -> Bool) -> Bool {
        guard begin(pid: pid) else { return false }
        if enable(pid) { return true }
        failed(pid: pid)
        return false
    }
}

/// Abstracts workspace, AX focus inspection, paste, and clipboard access so `T3VoiceAction`
/// can be verified cleanly in unit tests without touching the live T3 Code app.
@MainActor
protocol T3VoiceEnvironment {
    var osVersion: PermissionOSVersion { get }
    var hasAccessibilityPermission: Bool { get }
    func isAppControlDenied(pid: pid_t) async -> Bool
    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool)
    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool
    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata?
    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool
    func copyToClipboard(_ text: String) -> Bool
}

extension T3VoiceEnvironment {
    var osVersion: PermissionOSVersion { .current }
    var hasAccessibilityPermission: Bool { true }
    func isAppControlDenied(pid: pid_t) async -> Bool { false }
}

/// Snapshot of the active T3 Code recipient used to verify that app, focus, draft/document,
/// emptiness, and attachment count stay unchanged across asynchronous shelf-transfer steps.
struct T3ShelfRecipient: Equatable, Sendable {
    var pid: pid_t
    var isFrontmost: Bool
    var draftID: String?
    /// Canonical web document identifier (checked even when `newThread == false` to catch thread switches).
    /// `activeT3Recipient()` reads it from T3's window when the focused element doesn't give it.
    var documentID: String?
    /// Logical identity of the focused composer element.
    var fieldID: String?
    var field: T3FocusedFieldMetadata?
    /// Number of image-remove buttons in the composer (`nil` when uninspectable).
    var attachmentCount: Int?
    /// T3's front window, set by `activeT3Recipient()`, `inspectShelfRecipient` and `CommandTargetReader`. It is known even
    /// while the focused element is not. `shelfDraft` compares it only with `pinsWindow`.
    var windowNumber: Int?
}

/// What one look at the T3 Code already in front says about its message field.
enum T3ActiveRecipientRead: Equatable, Sendable {
    /// The empty message field, with its identity.
    case ready(T3ShelfRecipient)
    /// T3 is in front but doesn't say yet which field has the focus: the bar still has the keyboard, or the
    /// accessibility tree was just switched on. Carries what is known, for the next look to match.
    case unreadable(T3ShelfRecipient)
    /// T3 is not in front, or a readable field is not the empty message field.
    case refused
}

/// The look at T3 taken when a short command was submitted, with the user's input counted until then.
struct T3SubmittedLook: Equatable, Sendable {
    var read: T3ActiveRecipientRead
    var userInputs: UInt32
}

/// Outcome of writing the caption after an image attachment is already confirmed in the draft.
enum T3ShelfCaptionResult: Equatable, Sendable {
    case verified
    case targetChanged
    case unverified
}

/// Images use a temporary paste only for a verified destination. No clipboard fallback.
@MainActor
protocol T3ShelfEnvironment: T3VoiceEnvironment {
    /// The focused recipient of the T3 already in front, without launching or activating it. `nil` ONLY when T3 is not
    /// in front (or the task is cancelled); what can't be read of a T3 in front stays `nil` inside the recipient.
    func activeT3Recipient() -> T3ShelfRecipient?
    /// A running count of clicks (any button), key presses and scrolls in any app. Only a change between two calls
    /// means something: the user may have moved to another conversation in between.
    func userInputCount() -> UInt32
    func openNewDraft(pid: pid_t) async -> String?
    func inspectShelfRecipient(pid: pid_t, draftID: String?) async -> T3ShelfRecipient?
    func insertShelfText(_ text: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion?) async -> Bool
    func insertShelfImage(_ png: Data, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async throws -> Bool
    func insertShelfCaption(_ caption: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async -> T3ShelfCaptionResult
}

/// Opens or activates T3 Code (Beta) (`com.t3tools.t3code`) and optionally prepares a voice draft
/// for manual review/sending — never pressing Enter or sending the draft.
@MainActor
enum T3VoiceAction {
    static let bundleID = "com.t3tools.t3code"
    static let fallbackAppPath = "/Applications/T3 Code (Beta).app"

    private static let frontmostTimeout: TimeInterval = 2.5

    /// How long a T3 in front may take to say which field has the focus, and the pause between two looks.
    private static let activeFocusWait: Duration = .milliseconds(500)
    private static let activeFocusPoll: Duration = .milliseconds(50)
    /// The most looks taken in that time, whatever the clock says.
    private static let activeFocusLooks = 10

    /// Roles that hold a field but are not one. Chromium names one of them as focused while its window doesn't have the
    /// keyboard or its tree is still being built. Their titles (of a page or a window) say nothing about the field.
    private static let containerRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXWebArea", "AXGroup", "AXScrollArea", "AXUnknown",
    ]
    /// The containers whose description may repeat that title.
    private static let pageRoles: Set<String> = ["AXApplication", "AXWindow", "AXWebArea"]

    static func activeShelfRecipient(environment supplied: T3ShelfEnvironment? = nil) -> T3ShelfRecipient? {
        guard case .ready(let recipient) = readActiveShelfRecipient(environment: supplied) else { return nil }
        return recipient
    }

    /// One look, without waiting.
    static func readActiveShelfRecipient(environment supplied: T3ShelfEnvironment? = nil) -> T3ActiveRecipientRead {
        let environment = supplied ?? LiveT3VoiceEnvironment.shared
        guard !Task.isCancelled, let recipient = environment.activeT3Recipient(), recipient.isFrontmost else {
            return .refused
        }
        if isValidEmptyRecipient(recipient, expectedPID: recipient.pid, expectedDraftID: nil,
                                 requireZeroAttachments: true),
           hasConcreteIdentity(recipient) {
            return .ready(recipient)
        }
        return isUnreadable(recipient) ? .unreadable(recipient) : .refused
    }

    /// Which T3 a command was given over, for `CommandTarget`: the document and the message field as they are now. Pins,
    /// prepares and activates nothing, so it can be asked at any moment and off the main thread, also while another command
    /// writes. It decides nothing about a paste: that is up to `submittedLook`, and only the submit starts the count of the
    /// user's input. Before each question `mayAsk` says whether anyone still waits for the answer.
    nonisolated static func identifyRecipient(pid: pid_t, field: AXUIElement?, mayAsk: @escaping () -> Bool) -> T3ShelfRecipient {
        LiveT3VoiceEnvironment.identify(pid: pid, field: field, mayAsk: mayAsk)
    }

    /// See `T3ShelfEnvironment.userInputCount`.
    static func userInputCount(_ source: CGEventSourceStateID) -> UInt32 {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        return types.reduce(UInt32(0)) { count, type in
            count &+ CGEventSource.counterForEventType(source, eventType: type)
        }
    }

    /// The look for `settledShelfRecipient`, taken when a short command is submitted. The input is counted first, so
    /// that anything done during the look itself counts as done after it.
    static func submittedLook(environment supplied: T3ShelfEnvironment? = nil) -> T3SubmittedLook {
        let environment = supplied ?? LiveT3VoiceEnvironment.shared
        let userInputs = environment.userInputCount()
        return T3SubmittedLook(read: readActiveShelfRecipient(environment: environment), userInputs: userInputs)
    }

    /// The recipient for a short command, from the look taken when it was submitted. Only an unreadable T3 whose window
    /// and document were both known then is looked at again, for up to `activeFocusWait` and `activeFocusLooks`: the first
    /// readable answer decides, and it must come from the same process, window and document. As a second safeguard any
    /// input of the user since the submit refuses: they may have opened another conversation. Never activates T3.
    static func settledShelfRecipient(
        _ submitted: T3SubmittedLook, environment supplied: T3ShelfEnvironment? = nil,
        now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) async throws -> T3ShelfRecipient {
        let environment = supplied ?? LiveT3VoiceEnvironment.shared
        let known: T3ShelfRecipient
        switch submitted.read {
        case .ready(let recipient): return recipient
        case .refused: throw T3VoiceActionError.shelfFieldUnavailable
        case .unreadable(let recipient): known = recipient
        }
        // Without its window and document nothing tells later that it is still the same conversation. T3 may switch it
        // on its own, so a document first seen in a later look is never accepted.
        guard known.windowNumber != nil, known.documentID?.isEmpty == false else {
            throw T3VoiceActionError.shelfFieldUnavailable
        }
        let deadline = now() + activeFocusWait
        for look in 1...activeFocusLooks {
            if look > 1 { try await Task.sleep(for: activeFocusPoll) }
            try Task.checkCancellation()
            // Before the look: one that would start too late is not taken.
            guard now() < deadline else { break }
            let read = readActiveShelfRecipient(environment: environment)
            try Task.checkCancellation()
            // And after it: a look may hang on T3, and its late answer doesn't count.
            guard now() < deadline else { break }
            guard environment.userInputCount() == submitted.userInputs else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            switch read {
            case .ready(let recipient):
                guard isSameTarget(recipient, as: known) else { throw T3VoiceActionError.shelfFieldUnavailable }
                return recipient
            case .unreadable(let recipient):
                guard isSameTarget(recipient, as: known) else { throw T3VoiceActionError.shelfFieldUnavailable }
            case .refused:
                throw T3VoiceActionError.shelfFieldUnavailable
            }
        }
        throw T3VoiceActionError.shelfFieldUnavailable
    }

    /// Nothing readable rules the field out, and what is missing may still come: the element, its role, whether a
    /// message field is empty, or what surrounds an empty one. Known obstacles come first: a label that names an answer
    /// field refuses also while the role is missing.
    private static func isUnreadable(_ recipient: T3ShelfRecipient) -> Bool {
        if let count = recipient.attachmentCount, count > 0 { return false }
        guard let field = recipient.field else { return true }
        if field.isSecure || field.subrole == (kAXSecureTextFieldSubrole as String) { return false }
        if let role = field.role, containerRoles.contains(role) {
            var labels = field
            labels.title = nil
            if pageRoles.contains(role) { labels.description = nil }
            return !T3PromptFieldClassifier.isAnswerField(labels)
        }
        if field.hasNonEmptyValue == true || (field.characterCount ?? 0) > 0 { return false }
        switch T3PromptFieldClassifier.assess(field) {
        case .unsafeOrOtherField, .nonEmptyField:
            return false
        case .confirmedEmptyPrompt:
            return !hasConcreteIdentity(recipient) || recipient.attachmentCount == nil
        case .uncertain:
            // The second: a message field by its label, only its emptiness is not known yet.
            return field.role == nil || T3PromptFieldClassifier.shouldProbeValue(field)
        }
    }

    /// The same process and window, both known, and the document of `known`. Only an unreadable look may come without a
    /// document: a ready one always has it (`hasConcreteIdentity`).
    private static func isSameTarget(_ current: T3ShelfRecipient, as known: T3ShelfRecipient) -> Bool {
        guard current.pid == known.pid,
              let window = current.windowNumber, window == known.windowNumber else { return false }
        return current.documentID == nil || current.documentID == known.documentID
    }

    static func shelfDraft(from archive: NoteArchive, newThread: Bool, position: Int = 1,
                           expected: NoteArchive.ResolvedEntry? = nil, content: NoteCommand.Content = .entry,
                           scope: NoteCommand.PositionScope = .all,
                           initialRecipient: T3ShelfRecipient? = nil, pinsWindow: Bool = false,
                           environment supplied: T3ShelfEnvironment? = nil,
                           approveInsertion: (@MainActor () async throws -> Void)? = nil) async throws -> String {
        let environment = supplied ?? LiveT3VoiceEnvironment.shared
        try Task.checkCancellation()
        guard environment.hasAccessibilityPermission else {
            throw PermissionMissingError(.accessibility(appName: nil))
        }
        if let initialRecipient, environment.osVersion.hasPerAppAccessibilityScope,
           await environment.isAppControlDenied(pid: initialRecipient.pid) {
            throw PermissionMissingError(.accessibility(appName: "T3 Code"))
        }
        if newThread && initialRecipient != nil { throw T3VoiceActionError.shelfFieldUnavailable }
        // The user had seconds to open another window while the model answered (`NoteShelf.preparePaste`).
        if pinsWindow, initialRecipient?.windowNumber == nil { throw T3VoiceActionError.shelfFieldUnavailable }
        let resolved = try await archive.resolvedEntry(at: position, content: content, scope: scope)
        let note = resolved.note
        if let expected, resolved != expected { throw NoteError.unreadable }
        let text = note.quote.isEmpty ? note.caption : note.quote
        var png: Data?
        var captionToInsert: String?
        if note.hasImage {
            if content == .imageWithCaption {
                // Only the entry's own saved caption counts (never quote), checked before activating T3.
                captionToInsert = note.caption
            }
            guard let data = try? await archive.image(for: note.id), data.count <= 16_000_000,
                  let bitmap = NSBitmapImageRep(data: data), bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0,
                  bitmap.pixelsWide <= 8192, bitmap.pixelsHigh <= 8192,
                  bitmap.pixelsWide * bitmap.pixelsHigh <= 16_000_000,
                  let encoded = bitmap.representation(using: .png, properties: [:]) else { throw NoteError.missingImage }
            png = encoded
        } else {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError.empty }
        }
        try Task.checkCancellation()
        let draftID: String?
        let initial: T3ShelfRecipient
        if let initialRecipient {
            draftID = nil
            initial = initialRecipient
        } else {
            let launch = try await environment.openOrActivateT3()
            try Task.checkCancellation()
            if environment.osVersion.hasPerAppAccessibilityScope,
               await environment.isAppControlDenied(pid: launch.pid) {
                throw PermissionMissingError(.accessibility(appName: "T3 Code"))
            }
            if !launch.isFrontmost {
                guard await environment.waitUntilFrontmost(pid: launch.pid, timeout: frontmostTimeout) else {
                    throw T3VoiceActionError.shelfFieldUnavailable
                }
                try Task.checkCancellation()
            }
            if newThread {
                guard let id = await environment.openNewDraft(pid: launch.pid), !id.isEmpty else {
                    throw T3VoiceActionError.newDraftUnconfirmed
                }
                try Task.checkCancellation()
                draftID = id
            } else {
                draftID = nil
            }
            guard let found = await environment.inspectShelfRecipient(pid: launch.pid, draftID: draftID),
                  isValidEmptyRecipient(found, expectedPID: launch.pid, expectedDraftID: draftID,
                                        requireZeroAttachments: png != nil),
                  approveInsertion == nil || hasConcreteIdentity(found) else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            initial = found
            try Task.checkCancellation()
        }
        if let approveInsertion {
            guard try await archive.resolvedEntry(at: position, content: content, scope: scope) == resolved else {
                throw NoteError.unreadable
            }
            try Task.checkCancellation()
            try await approveInsertion()
            try Task.checkCancellation()
        }
        let expectedAttachments: Int? = png != nil || initialRecipient != nil ? 0 : (approveInsertion != nil ? initial.attachmentCount : nil)
        guard let confirmed = await environment.inspectShelfRecipient(pid: initial.pid, draftID: draftID),
              matchesRecipient(confirmed, initial: initial, expectedAttachmentCount: expectedAttachments, pinsWindow: pinsWindow) else {
            throw T3VoiceActionError.shelfFieldUnavailable
        }
        try Task.checkCancellation()
        let insertion = try await archive.prepareInsertion(resolved)
        try Task.checkCancellation()
        if let png {
            guard try await environment.insertShelfImage(png, pid: initial.pid, draftID: draftID, insertion: insertion) else {
                throw T3VoiceActionError.attachmentUnverified
            }
            try Task.checkCancellation()
            guard let caption = captionToInsert else {
                guard let afterImage = await environment.inspectShelfRecipient(pid: initial.pid, draftID: draftID),
                      matchesRecipient(afterImage, initial: initial, expectedAttachmentCount: 1, pinsWindow: pinsWindow) else {
                    throw T3VoiceActionError.attachmentUnverified
                }
                return L10n.tr("t3.shelf.image_ready")
            }
            // The image is already confirmed in the draft. Any later failure never retries or undoes it.
            guard let afterImage = await environment.inspectShelfRecipient(pid: initial.pid, draftID: draftID),
                  matchesRecipient(afterImage, initial: initial, expectedAttachmentCount: 1, pinsWindow: pinsWindow) else {
                throw T3VoiceActionError.imageAttachedCaptionSkipped
            }
            try Task.checkCancellation()
            guard let beforeCaption = await environment.inspectShelfRecipient(pid: initial.pid, draftID: draftID),
                  matchesRecipient(beforeCaption, initial: initial, expectedAttachmentCount: 1, pinsWindow: pinsWindow) else {
                throw T3VoiceActionError.imageAttachedCaptionSkipped
            }
            try Task.checkCancellation()
            guard let captionInsertion = try? await archive.prepareInsertion(resolved) else {
                throw T3VoiceActionError.imageAttachedCaptionSkipped
            }
            try Task.checkCancellation()
            switch await environment.insertShelfCaption(caption, pid: initial.pid, draftID: draftID, insertion: captionInsertion) {
            case .verified:
                return L10n.tr("t3.shelf.image_caption_ready")
            case .targetChanged:
                throw T3VoiceActionError.imageAttachedCaptionSkipped
            case .unverified:
                throw T3VoiceActionError.imageAttachedCaptionUnverified
            }
        }
        guard await environment.insertShelfText(text, pid: initial.pid, draftID: draftID, insertion: insertion) else {
            throw T3VoiceActionError.shelfInsertionUnverified
        }
        return L10n.tr("t3.shelf.ready")
    }

    /// Strict text check after insertion: length alone never confirms the right caption without a stray Enter.
    nonisolated static func isExactShelfTextMatch(actual: String?, expected: String) -> Bool {
        guard !expected.isEmpty, let actual else { return false }
        return actual == expected
    }

    private static func hasConcreteIdentity(_ recipient: T3ShelfRecipient) -> Bool {
        guard let documentID = recipient.documentID, !documentID.isEmpty,
              let fieldID = recipient.fieldID, !fieldID.isEmpty else { return false }
        return true
    }

    private static func isValidEmptyRecipient(
        _ recipient: T3ShelfRecipient,
        expectedPID: pid_t,
        expectedDraftID: String?,
        requireZeroAttachments: Bool
    ) -> Bool {
        guard recipient.isFrontmost,
              recipient.pid == expectedPID,
              T3PromptFieldClassifier.assess(recipient.field) == .confirmedEmptyPrompt,
              recipient.field?.isValueSettable != false else { return false }
        if let expectedDraftID, recipient.draftID != expectedDraftID { return false }
        if requireZeroAttachments {
            guard recipient.attachmentCount == 0 else { return false }
        } else if let count = recipient.attachmentCount, count > 0 {
            return false
        }
        return true
    }

    private static func matchesRecipient(
        _ current: T3ShelfRecipient,
        initial: T3ShelfRecipient,
        expectedAttachmentCount: Int?,
        pinsWindow: Bool = false
    ) -> Bool {
        if pinsWindow {
            guard let window = initial.windowNumber, current.windowNumber == window else { return false }
        }
        guard current.isFrontmost,
              current.pid == initial.pid,
              current.draftID == initial.draftID,
              current.documentID == initial.documentID,
              current.fieldID == initial.fieldID,
              T3PromptFieldClassifier.assess(current.field) == .confirmedEmptyPrompt,
              current.field?.isValueSettable != false else { return false }
        if let expectedAttachmentCount {
            return current.attachmentCount == expectedAttachmentCount
        }
        if let count = current.attachmentCount, count > 0 { return false }
        return true
    }

    /// The desktop client's web area exposes either a path or a hash route. Never accept a conversation URL.
    nonisolated static func draftID(in url: URL) -> String? {
        let route = url.fragment?.hasPrefix("/") == true ? url.fragment ?? "" : url.path
        let parts = route.prefix(while: { $0 != "?" }).split(separator: "/")
        guard parts.count == 2, parts[0] == "draft", !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }

    nonisolated static func newDraftID(from previous: URL, to current: URL) -> String? {
        guard previous.scheme == current.scheme, previous.host == current.host, previous.port == current.port,
              let id = draftID(in: current), id != draftID(in: previous) else { return nil }
        return id
    }

    /// Opens T3 Code (Beta), or activates it and prepares `draft` safely when non-empty.
    static func open(draft: String?,
                     approveInsertion: (@MainActor () async throws -> Void)? = nil) async throws -> String {
        try await open(draft: draft, environment: LiveT3VoiceEnvironment.shared, approveInsertion: approveInsertion)
    }

    /// Testable entry point using a supplied `T3VoiceEnvironment`.
    ///
    /// Cancelling the calling task (Stop, a mode change) withdraws the right to act: the action throws
    /// `CancellationError` before its next effect. It never activates or launches T3 Code, pastes, or falls
    /// back to the clipboard afterwards, even when a slow step (launch, focus, inspection) answers late.
    /// An effect that already completed is not undone and is reported as such.
    ///
    /// When `approveInsertion` is supplied for a non-empty draft, clipboard fallback is disabled:
    /// the environment must conform to `T3ShelfEnvironment`, the empty recipient is verified before and
    /// after approval, and text is inserted directly without touching the clipboard.
    static func open(draft: String?,
                     environment: T3VoiceEnvironment,
                     approveInsertion: (@MainActor () async throws -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        let rawDraft = draft?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedDraft = (rawDraft?.isEmpty == false) ? rawDraft : nil
        if cleanedDraft != nil, !environment.hasAccessibilityPermission {
            throw PermissionMissingError(.accessibility(appName: nil))
        }
        let approvedShelfEnvironment: T3ShelfEnvironment?
        if approveInsertion != nil, cleanedDraft != nil {
            guard let shelf = environment as? T3ShelfEnvironment else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            approvedShelfEnvironment = shelf
        } else {
            approvedShelfEnvironment = nil
        }

        let launch = try await environment.openOrActivateT3()
        try Task.checkCancellation()
        let isFrontmost: Bool
        if launch.isFrontmost {
            isFrontmost = true
        } else {
            isFrontmost = await environment.waitUntilFrontmost(pid: launch.pid, timeout: frontmostTimeout)
            try Task.checkCancellation()
        }

        guard let cleanedDraft else {
            return isFrontmost
                ? L10n.tr("t3.msg.activated")
                : L10n.tr("t3.msg.launched")
        }

        if environment.osVersion.hasPerAppAccessibilityScope,
           await environment.isAppControlDenied(pid: launch.pid) {
            throw PermissionMissingError(.accessibility(appName: "T3 Code"))
        }

        if let approveInsertion, let shelfEnvironment = approvedShelfEnvironment {
            guard isFrontmost else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            guard let initial = await shelfEnvironment.inspectShelfRecipient(pid: launch.pid, draftID: nil),
                  isValidEmptyRecipient(initial, expectedPID: launch.pid, expectedDraftID: nil,
                                        requireZeroAttachments: false),
                  hasConcreteIdentity(initial) else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            try Task.checkCancellation()
            try await approveInsertion()
            try Task.checkCancellation()
            guard let confirmed = await shelfEnvironment.inspectShelfRecipient(pid: launch.pid, draftID: nil),
                  matchesRecipient(confirmed, initial: initial, expectedAttachmentCount: initial.attachmentCount) else {
                throw T3VoiceActionError.shelfFieldUnavailable
            }
            try Task.checkCancellation()
            guard await shelfEnvironment.insertShelfText(cleanedDraft, pid: launch.pid, draftID: nil, insertion: nil) else {
                throw T3VoiceActionError.shelfInsertionUnverified
            }
            return L10n.tr("t3.msg.draft_ready")
        }

        guard isFrontmost else {
            return try clipboardFallbackMessage(
                prefix: L10n.tr("t3.msg.not_frontmost"),
                draft: cleanedDraft,
                environment: environment
            )
        }

        let metadata = await environment.inspectFocusedField(pid: launch.pid)
        try Task.checkCancellation()
        switch T3PromptFieldClassifier.assess(metadata) {
        case .confirmedEmptyPrompt:
            if await environment.pasteIntoConfirmedEmptyPrompt(cleanedDraft, pid: launch.pid) {
                return L10n.tr("t3.msg.draft_ready")
            }
            return try clipboardFallbackMessage(
                prefix: L10n.tr("t3.msg.paste_unverified"),
                draft: cleanedDraft,
                environment: environment
            )

        case .nonEmptyField:
            return try clipboardFallbackMessage(
                prefix: L10n.tr("t3.msg.non_empty"),
                draft: cleanedDraft,
                environment: environment
            )

        case let .unsafeOrOtherField(reason):
            return try clipboardFallbackMessage(
                prefix: L10n.format("t3.msg.unsafe_field", reason),
                draft: cleanedDraft,
                environment: environment
            )

        case .uncertain:
            return try clipboardFallbackMessage(
                prefix: L10n.tr("t3.msg.uncertain_field"),
                draft: cleanedDraft,
                environment: environment
            )
        }
    }

    /// The clipboard fallback is an effect too: a cancelled task never reaches it.
    private static func clipboardFallbackMessage(
        prefix: String,
        draft: String,
        environment: T3VoiceEnvironment
    ) throws -> String {
        try Task.checkCancellation()
        if environment.copyToClipboard(draft) {
            return L10n.format("t3.msg.clipboard_ok", prefix)
        }
        return L10n.format("t3.msg.clipboard_fail", prefix)
    }
}

/// Clipboard steps of the live paste, on a supplied pasteboard so tests can use a private one.
@MainActor
enum T3DraftClipboard {
    static func canReplace(_ board: NSPasteboard) -> Bool {
        let blocked = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"]
        return !blocked.contains { board.types?.contains(.init($0)) == true }
    }

    /// A copy of every item on `pasteboard`, to give back after the draft was pasted.
    static func snapshot(of pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            let copy = NSPasteboardItem()
            var hasData = false
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                    hasData = true
                }
            }
            return hasData ? copy : nil
        }
    }

    /// Puts `items` back only while the pasteboard is still in the `expected` state: never over newer content.
    @discardableResult
    static func restore(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard, ifChangeCount expected: Int) -> Bool {
        giveBack(items, to: pasteboard, ifChangeCount: expected) != .leftAlone
    }

    enum Return: Equatable {
        case done
        /// Something newer is there.
        case leftAlone
        /// The pasteboard was emptied, but didn't take `items`.
        case failed
    }

    /// `restore` that also tells whether the items really are back.
    static func giveBack(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard, ifChangeCount expected: Int) -> Return {
        guard pasteboard.changeCount == expected else { return .leftAlone }
        pasteboard.clearContents()
        return items.isEmpty || pasteboard.writeObjects(items) ? .done : .failed
    }

    /// Writes `text`; with `expected`, only while the pasteboard is still in that state.
    static func copy(_ text: String, to pasteboard: NSPasteboard, onlyIfChangeCount expected: Int?) -> Bool {
        guard canReplace(pasteboard) else { return false }
        if let expected, pasteboard.changeCount != expected { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

// MARK: - Live macOS Environment

@MainActor
private final class LiveT3VoiceEnvironment: T3ShelfEnvironment {
    static let shared = LiveT3VoiceEnvironment()

    var osVersion: PermissionOSVersion { .current }
    var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }
    func isAppControlDenied(pid: pid_t) async -> Bool {
        await ActuationAX.appControlDeniedAsync(pid: pid, osVersion: osVersion)
    }

    private nonisolated static let queryTimeout: Float = 0.3
    private static let manualAXSettle: Duration = .milliseconds(60)
    private static let frontmostPoll: Duration = .milliseconds(50)
    private static let pasteVerifyTimeout: TimeInterval = 1.5
    private static let pasteRestoreGrace: Duration = .milliseconds(100)
    private static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private struct ShelfAnchor {
        let id: UUID
        let pid: pid_t
        let field: AXUIElement
        let documentURL: URL?
        let draftID: String?
        /// Metadata only (never text) pinned with the field, to catch a different element in its place.
        let kind: T3FocusedFieldMetadata
    }

    private var axPreparation = T3ManualAXPreparation()
    private var shelfAnchor: ShelfAnchor?
    private var attachedButton: AXUIElement?
    /// Set while a short command works on the T3 already in front: there an unknown number of attachments also refuses
    /// the write of a text. Full commands let it through.
    private var requiresKnownAttachments = false
    /// Set by an unverified paste: the clipboard fallback that follows may replace the clipboard only
    /// while it is still in this state, never content the user copied in the meantime.
    private var fallbackChangeCount: Int?

    func activeT3Recipient() -> T3ShelfRecipient? {
        fallbackChangeCount = nil
        shelfAnchor = nil
        attachedButton = nil
        requiresKnownAttachments = true
        guard !Task.isCancelled,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              !frontmost.isTerminated,
              frontmost.bundleIdentifier == T3VoiceAction.bundleID else {
            return nil
        }
        let pid = frontmost.processIdentifier
        // A cold T3 has not exposed its tree yet: switch it on synchronously (same AX call as the focus probe),
        // without activating anything, sleeping or leaving the main thread. PID, document and field are pinned
        // below in the same synchronous pass. If the tree is not ready yet, the recipient comes back without them, and
        // `settledShelfRecipient` looks again only when the document at least was found in the window.
        _ = axPreparation.prepareSynchronously(pid: pid, enable: Self.enableManualAccessibility(pid:))
        // `nil` when T3 lost the front meanwhile: a refusal, never “look again”.
        guard var recipient = readShelfRecipient(pid: pid, draftID: nil) else { return nil }
        // The field stays unidentified, so this never makes the recipient ready: it only pins the conversation.
        if recipient.documentID == nil { recipient.documentID = Self.windowDocument(pid: pid)?.absoluteString }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        recipient.windowNumber = CommandTargetReader.frontWindowNumber(pid: pid)
        return recipient
    }

    /// See `T3VoiceAction.identifyRecipient`. The field and the document come without a `fieldID` and an attachment count:
    /// those belong to a pinned recipient. Whether T3 is in front is for the caller to say.
    nonisolated static func identify(pid: pid_t, field: AXUIElement?, mayAsk: @escaping () -> Bool) -> T3ShelfRecipient {
        var recipient = T3ShelfRecipient(pid: pid, isFrontmost: false)
        if let field { recipient.field = fieldMetadata(of: field, mayAsk: mayAsk) }
        if let url = field.flatMap({ webDocument($0, mayAsk: mayAsk) }) ?? windowDocument(pid: pid, mayAsk: mayAsk) {
            recipient.documentID = url.absoluteString
            recipient.draftID = T3VoiceAction.draftID(in: url)
        }
        return recipient
    }

    /// Counters of the window server, read without any permission. Key autorepeat is not counted, and the Return that
    /// submitted the command was counted before the bar got it.
    func userInputCount() -> UInt32 { T3VoiceAction.userInputCount(.combinedSessionState) }

    private nonisolated static func enableManualAccessibility(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        return AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    func openOrActivateT3() async throws -> (pid: pid_t, isFrontmost: Bool) {
        fallbackChangeCount = nil
        shelfAnchor = nil
        attachedButton = nil
        requiresKnownAttachments = false
        // Neither activates nor launches T3 Code for a task that lost the right to act.
        try Task.checkCancellation()
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: T3VoiceAction.bundleID)
            .first(where: { !$0.isTerminated }) {
            let activated = running.activate(options: [])
            if !activated, let appURL = running.bundleURL ?? resolveAppURL() {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier
            return (running.processIdentifier, front)
        }

        guard let appURL = resolveAppURL() else {
            throw T3VoiceActionError.appNotFound(
                bundleID: T3VoiceAction.bundleID,
                fallbackPath: T3VoiceAction.fallbackAppPath
            )
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
            return (app.processIdentifier, front)
        } catch {
            throw T3VoiceActionError.launchFailed(error.localizedDescription)
        }
    }

    func waitUntilFrontmost(pid: pid_t, timeout: TimeInterval) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if Task.isCancelled { return false }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            try? await Task.sleep(for: Self.frontmostPoll)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    func inspectFocusedField(pid: pid_t) async -> T3FocusedFieldMetadata? {
        // A cancelled task does not switch on T3 Code's accessibility tree (`nil` reads as uncertain).
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return nil
        }

        if axPreparation.begin(pid: pid) {
            let enabled = await Task.detached(priority: .userInitiated) { () -> Bool in
                Self.enableManualAccessibility(pid: pid)
            }.value
            if enabled {
                try? await Task.sleep(for: Self.manualAXSettle)
            } else {
                axPreparation.failed(pid: pid)
            }
        }

        return await Task.detached(priority: .userInitiated) { () -> T3FocusedFieldMetadata? in
            Self.focusedElement(pid: pid).map(Self.readMetadata)
        }.value
    }

    private nonisolated static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        return elementAttribute(app, kAXFocusedUIElementAttribute)
    }

    private nonisolated static func elementAttribute(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    // Only the web area containing the focused field counts. A sidebar draft link proves nothing.
    // `mayAsk`: for a `CommandTargetReading`, which nobody may want any more and which must not hang on any element.
    private nonisolated static func webDocument(_ element: AXUIElement, mayAsk: (() -> Bool)? = nil) -> URL? {
        var current = element
        for _ in 0..<40 {
            if let mayAsk {
                guard mayAsk() else { return nil }
                AXUIElementSetMessagingTimeout(current, queryTimeout)
            }
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &role) == .success else { return nil }
            if let mayAsk, !mayAsk() { return nil }
            if role as? String == "AXWebArea" { return pageURL(of: current) }
            guard let parent = elementAttribute(current, kAXParentAttribute) else { return nil }
            current = parent
        }
        return nil
    }

    private nonisolated static func pageURL(of webArea: AXUIElement) -> URL? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(webArea, kAXURLAttribute as CFString, &value) == .success else { return nil }
        return (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
    }

    /// The document of T3's window, for when the focused element doesn't lead to one. The main window stands in while the
    /// bar has the keyboard. Read by the same `pageURL` as `webDocument`, so the two compare equal for the same page.
    private nonisolated static func windowDocument(pid: pid_t, mayAsk: (() -> Bool)? = nil) -> URL? {
        if let mayAsk, !mayAsk() { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        guard let window = elementAttribute(app, kAXFocusedWindowAttribute)
                ?? (mayAsk?() == false ? nil : elementAttribute(app, kAXMainWindowAttribute)) else { return nil }
        func read(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
            if let mayAsk, !mayAsk() { throw CancellationError() }
            // The first call without an answer ends the search, so a hung T3 costs one timeout.
            AXUIElementSetMessagingTimeout(node, queryTimeout)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, key as CFString, &value)
            return try T3AttachmentScan.checked(status, value)
        }
        let page = T3PageScan.webArea(under: window, role: { node in
            try read(node, kAXRoleAttribute) as? String
        }, children: { node in
            try read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
        })
        if let mayAsk, !mayAsk() { return nil }
        return page.flatMap { pageURL(of: $0) }
    }

    private nonisolated static func matchesAnchor(field: AXUIElement, anchor: ShelfAnchor?, draftID: String?) -> Bool {
        guard let anchor, CFEqual(field, anchor.field) else { return false }
        let currentURL = webDocument(field)
        if currentURL != anchor.documentURL { return false }
        if let draftID {
            guard let currentURL, T3VoiceAction.draftID(in: currentURL) == draftID else { return false }
        } else if anchor.draftID != nil {
            return false
        }
        return true
    }

    private nonisolated static func textValue(of element: AXUIElement) -> String? {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           subroleRef as? String == (kAXSecureTextFieldSubrole as String) {
            return nil
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    func openNewDraft(pid: pid_t) async -> String? {
        shelfAnchor = nil
        attachedButton = nil
        // Enable the Electron accessibility tree before checking the transition.
        _ = await inspectFocusedField(pid: pid)
        guard let field = Self.focusedElement(pid: pid), let before = Self.webDocument(field),
              let window = Self.elementAttribute(field, kAXWindowAttribute),
              !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        // New thread in the current project. Command-Shift-O opens the project picker.
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: false) else { return nil }
        down.flags = [.maskCommand, .maskShift]
        up.flags = down.flags
        down.postToPid(pid)
        up.postToPid(pid)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: Self.frontmostPoll)
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            guard let current = Self.focusedElement(pid: pid) else { continue }
            guard let focusedWindow = Self.elementAttribute(current, kAXWindowAttribute),
                  CFEqual(focusedWindow, window) else { return nil }
            guard let url = Self.webDocument(current), url != before else { continue }
            guard let id = T3VoiceAction.newDraftID(from: before, to: url) else { return nil }
            let kind = Self.readMetadata(of: current)
            guard T3PromptFieldClassifier.assess(kind) == .confirmedEmptyPrompt else { continue }
            shelfAnchor = ShelfAnchor(id: UUID(), pid: pid, field: current, documentURL: url, draftID: id, kind: kind)
            return id
        }
        return nil
    }

    func inspectShelfRecipient(pid: pid_t, draftID: String?) async -> T3ShelfRecipient? {
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return nil
        }
        _ = await inspectFocusedField(pid: pid)
        var recipient = currentShelfRecipient(pid: pid, draftID: draftID)
        recipient?.windowNumber = CommandTargetReader.frontWindowNumber(pid: pid)
        return recipient
    }

    /// A recipient whose focused element and document were both read, or nil.
    private func currentShelfRecipient(pid: pid_t, draftID: String?) -> T3ShelfRecipient? {
        guard let recipient = readShelfRecipient(pid: pid, draftID: draftID), recipient.documentID != nil else { return nil }
        return recipient
    }

    /// `nil` when T3 is not in front, the task is cancelled or the pinned field was replaced. A focused element or
    /// document that can't be read leaves the rest of the recipient empty, and nothing is pinned.
    private func readShelfRecipient(pid: pid_t, draftID: String?) -> T3ShelfRecipient? {
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return nil
        }
        guard let field = Self.focusedElement(pid: pid) else { return T3ShelfRecipient(pid: pid, isFrontmost: true) }
        let meta = Self.readMetadata(of: field)
        guard let url = Self.webDocument(field) else { return T3ShelfRecipient(pid: pid, isFrontmost: true, field: meta) }
        let currentDraftID = T3VoiceAction.draftID(in: url)
        let attachments = imageCount(near: field)
        let fieldID: String
        if let anchor = shelfAnchor {
            guard anchor.pid == pid, Self.matchesAnchor(field: field, anchor: anchor, draftID: draftID),
                  T3PromptFieldClassifier.isSameFieldKind(pinned: anchor.kind, current: meta) else { return nil }
            fieldID = anchor.id.uuidString
        } else {
            let newAnchor = ShelfAnchor(id: UUID(), pid: pid, field: field, documentURL: url, draftID: draftID, kind: meta)
            if T3PromptFieldClassifier.assess(meta) == .confirmedEmptyPrompt,
               draftID == nil || currentDraftID == draftID {
                shelfAnchor = newAnchor
            }
            fieldID = newAnchor.id.uuidString
        }
        return T3ShelfRecipient(
            pid: pid,
            isFrontmost: true,
            draftID: currentDraftID,
            documentID: url.absoluteString,
            fieldID: fieldID,
            field: meta,
            attachmentCount: attachments
        )
    }

    /// Both reads use the same strict rule (`isConfirmedEmptyWritable`) and the pinned field kind.
    private func verifiedShelfField(pid: pid_t, draftID: String?, expectedAttachments: Int? = nil) -> (field: AXUIElement, role: String?)? {
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let field = Self.focusedElement(pid: pid) else { return nil }
        guard let anchor = shelfAnchor, anchor.pid == pid,
              Self.matchesAnchor(field: field, anchor: anchor, draftID: draftID) else { return nil }
        let meta = Self.readMetadata(of: field)
        guard T3PromptFieldClassifier.isConfirmedEmptyWritable(meta),
              T3PromptFieldClassifier.isSameFieldKind(pinned: anchor.kind, current: meta) else { return nil }
        if let expectedAttachments {
            guard imageCount(near: field) == expectedAttachments else { return nil }
        } else {
            let count = imageCount(near: field)
            guard count == 0 || (count == nil && !requiresKnownAttachments) else { return nil }
        }
        guard let current = Self.focusedElement(pid: pid), CFEqual(current, field) else { return nil }
        let recheck = Self.readMetadata(of: field)
        guard T3PromptFieldClassifier.isConfirmedEmptyWritable(recheck),
              T3PromptFieldClassifier.isSameFieldKind(pinned: anchor.kind, current: recheck), !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return (field, meta.role)
    }

    func insertShelfText(_ text: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion?) async -> Bool {
        guard let field = verifiedShelfField(pid: pid, draftID: draftID)?.field, !Task.isCancelled else { return false }
        let write = { AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success }
        guard insertion?.perform(write) ?? write() else { return false }
        try? await Task.sleep(for: Self.manualAXSettle)
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focusedElement(pid: pid), CFEqual(current, field),
              Self.matchesAnchor(field: current, anchor: shelfAnchor, draftID: draftID),
              T3VoiceAction.isExactShelfTextMatch(actual: Self.textValue(of: current), expected: text) else { return false }
        return imageCount(near: current).map({ $0 == 0 }) ?? true
    }

    func insertShelfCaption(_ caption: String, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async -> T3ShelfCaptionResult {
        guard let verified = verifiedShelfField(pid: pid, draftID: draftID, expectedAttachments: 1),
              let beforeValue = Self.textValue(of: verified.field),
              T3PromptFieldClassifier.isEmptyValue(beforeValue, role: verified.role),
              !Task.isCancelled else {
            return .targetChanged
        }
        let field = verified.field
        var result = T3ShelfCaptionResult.targetChanged
        guard insertion.perform({
            result = .unverified
            return AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, caption as CFString) == .success
        }) else { return result }
        try? await Task.sleep(for: Self.manualAXSettle)
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focusedElement(pid: pid), CFEqual(current, field),
              Self.matchesAnchor(field: current, anchor: shelfAnchor, draftID: draftID),
              imageCount(near: current) == 1,
              T3VoiceAction.isExactShelfTextMatch(actual: Self.textValue(of: current), expected: caption) else {
            return .unverified
        }
        return .verified
    }

    // Limit the check to the composer so historical images in the conversation never count. `nil` when it can't be told.
    private func imageCount(near field: AXUIElement) -> Int? {
        guard let buttons = Self.imageButtons(near: field) else { return nil }
        if let attachedButton, buttons.count != 1 || !CFEqual(buttons[0], attachedButton) { return nil }
        return buttons.count
    }

    private static func imageButtons(near field: AXUIElement) -> [AXUIElement]? {
        var root = field
        for _ in 0..<3 {
            guard let parent = elementAttribute(root, kAXParentAttribute) else { return nil }
            root = parent
        }
        func read(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, key as CFString, &value)
            return try T3AttachmentScan.checked(status, value)
        }
        return T3AttachmentScan.removeButtons(under: root, children: { node in
            guard let value = try read(node, kAXChildrenAttribute) else { return [] }
            guard let nodes = value as? [AXUIElement] else { throw T3AttachmentScan.Unreadable() }
            return nodes
        }, isRemoveButton: { button in
            guard let role = try read(button, kAXRoleAttribute) as? String, role == kAXButtonRole else { return false }
            var failure: Error?
            for key in [kAXDescriptionAttribute, kAXTitleAttribute] {
                do {
                    if let label = try read(button, key) as? String, T3PromptFieldClassifier.isImageRemovalLabel(label) {
                        return true
                    }
                } catch {
                    failure = error
                }
            }
            if let failure { throw failure }
            return false
        })
    }

    func insertShelfImage(_ png: Data, pid: pid_t, draftID: String?, insertion: NoteArchive.Insertion) async throws -> Bool {
        guard let field = verifiedShelfField(pid: pid, draftID: draftID, expectedAttachments: 0)?.field,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { throw T3VoiceActionError.shelfFieldUnavailable }
        down.flags = .maskCommand
        up.flags = .maskCommand
        try await T3ShelfPaste.withImage(png, on: .general, ready: {
            // Same strict check as before ⌘V is chosen: pinned element, document, kind (role, not a question form),
            // writable, empty, no attachment.
            guard let current = self.verifiedShelfField(pid: pid, draftID: draftID, expectedAttachments: 0)?.field else { return false }
            return CFEqual(field, current)
        }, paste: {
            guard insertion.perform({
                down.postToPid(pid)
                up.postToPid(pid)
                return true
            }) else { throw NoteError.unreadable }
        })
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let current = Self.focusedElement(pid: pid), CFEqual(current, field),
              Self.matchesAnchor(field: current, anchor: shelfAnchor, draftID: draftID),
              let buttons = Self.imageButtons(near: current), buttons.count == 1 else { return false }
        attachedButton = buttons[0]
        return true
    }

    func pasteIntoConfirmedEmptyPrompt(_ draft: String, pid: pid_t) async -> Bool {
        fallbackChangeCount = nil
        // Check the recipient again after the asynchronous Accessibility probe.
        guard !Task.isCancelled,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        guard let field = Self.focusedElement(pid: pid) else { return false }
        let document = Self.webDocument(field)
        let recheck = await inspectFocusedField(pid: pid)
        // Last check before the effect: no suspension point follows until ⌘V is posted.
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              T3PromptFieldClassifier.assess(recheck) == .confirmedEmptyPrompt else { return false }

        let pasteboard = NSPasteboard.general
        let version = pasteboard.changeCount
        fallbackChangeCount = version
        guard T3DraftClipboard.canReplace(pasteboard),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
        let previousItems = T3DraftClipboard.snapshot(of: pasteboard)
        let transientItem = NSPasteboardItem()
        transientItem.setString(draft, forType: .string)
        transientItem.setData(Data(), forType: Self.transientPasteboardType)

        guard pasteboard.changeCount == version else { return false }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([transientItem]) else {
            T3DraftClipboard.restore(previousItems, to: pasteboard, ifChangeCount: pasteboard.changeCount)
            return false
        }
        let changeCount = pasteboard.changeCount

        guard let current = Self.focusedElement(pid: pid), CFEqual(current, field),
              Self.webDocument(current) == document,
              T3PromptFieldClassifier.assess(Self.readMetadata(of: current)) == .confirmedEmptyPrompt,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              !Task.isCancelled, pasteboard.changeCount == changeCount else {
            T3DraftClipboard.restore(previousItems, to: pasteboard, ifChangeCount: changeCount)
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        // Let T3 consume the posted paste even if Stop arrives before the clipboard can be restored.
        let inserted = await Task { @MainActor in
            let deadline = ProcessInfo.processInfo.systemUptime + Self.pasteVerifyTimeout
            while ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(for: Self.frontmostPoll)
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                   let focused = Self.focusedElement(pid: pid), CFEqual(focused, field),
                   Self.webDocument(focused) == document, Self.textValue(of: focused) == draft { return true }
            }
            return false
        }.value

        if inserted {
            try? await Task.sleep(for: Self.pasteRestoreGrace)
            T3DraftClipboard.restore(previousItems, to: pasteboard, ifChangeCount: changeCount)
            return true
        }

        // Unverified, and the check is over: give the user's clipboard back before returning, unless
        // something newer replaced the draft in the meantime.
        let restored = T3DraftClipboard.restore(previousItems, to: pasteboard, ifChangeCount: changeCount)
        // No clipboard fallback follows a cancel.
        guard !Task.isCancelled else { return false }
        // The caller's single clipboard fallback may replace only what was just restored; our own stale
        // count never matches again, so content the user copied meanwhile stays.
        fallbackChangeCount = restored ? pasteboard.changeCount : changeCount
        return false
    }

    func copyToClipboard(_ text: String) -> Bool {
        defer { fallbackChangeCount = nil }
        return T3DraftClipboard.copy(text, to: .general, onlyIfChangeCount: fallbackChangeCount)
    }

    // MARK: - Helpers

    private func resolveAppURL() -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: T3VoiceAction.bundleID) {
            return url
        }
        if FileManager.default.fileExists(atPath: T3VoiceAction.fallbackAppPath) {
            return URL(fileURLWithPath: T3VoiceAction.fallbackAppPath)
        }
        return nil
    }

    private nonisolated static func readMetadata(of element: AXUIElement) -> T3FocusedFieldMetadata {
        fieldMetadata(of: element, mayAsk: { true })
    }

    private nonisolated static func fieldMetadata(of element: AXUIElement, mayAsk: () -> Bool) -> T3FocusedFieldMetadata {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        return T3FieldScan.metadata(mayAsk: mayAsk, attributes: {
            attributeMetadata(of: element)
        }, isValueSettable: {
            isAttributeSettable(element, kAXValueAttribute as CFString)
        }, value: {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        })
    }

    /// What one question tells, or nil without an answer.
    private nonisolated static func attributeMetadata(of element: AXUIElement) -> T3FocusedFieldMetadata? {
        let attributes = [
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXPlaceholderValueAttribute,
            "AXDOMIdentifier",
            "AXDOMClassList",
            kAXEnabledAttribute,
            kAXNumberOfCharactersAttribute,
        ] as CFArray

        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &valuesRef) == .success,
              let values = valuesRef as? [AnyObject],
              values.count == 9 else {
            return nil
        }

        let subrole = values[1] as? String
        return T3FocusedFieldMetadata(
            role: values[0] as? String,
            subrole: subrole,
            title: values[2] as? String,
            description: values[3] as? String,
            placeholder: values[4] as? String,
            domIdentifier: values[5] as? String,
            domClasses: stringList(from: values[6]),
            isEnabled: boolValue(values[7]),
            isSecure: subrole == (kAXSecureTextFieldSubrole as String),
            characterCount: (values[8] as? NSNumber)?.intValue
        )
    }

    private nonisolated static func isAttributeSettable(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success else { return nil }
        return settable.boolValue
    }

    private nonisolated static func boolValue(_ object: AnyObject) -> Bool? {
        guard CFGetTypeID(object) == CFBooleanGetTypeID() else { return nil }
        return (object as! Bool)
    }

    private nonisolated static func stringList(from object: AnyObject) -> [String] {
        if let array = object as? [String] { return array }
        if let single = object as? String {
            return single.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        }
        return []
    }

}

@MainActor
enum T3ShelfPaste {
    static func withImage(_ png: Data, on board: NSPasteboard, ready: () -> Bool, paste: () throws -> Void) async throws {
        let version = board.changeCount
        guard T3DraftClipboard.canReplace(board) else { throw NoteError.restricted }
        let formats = board.pasteboardItems?.map { Set($0.types) } ?? []
        let saved = T3DraftClipboard.snapshot(of: board)
        let item = NSPasteboardItem()
        guard formats == saved.map({ Set($0.types) }), board.changeCount == version,
              item.setData(png, forType: .png),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { throw NoteError.copy }
        try Task.checkCancellation()
        board.clearContents()
        let written = board.writeObjects([item])
        let stamp = board.changeCount
        defer { T3DraftClipboard.restore(saved, to: board, ifChangeCount: stamp) }
        guard written else { throw NoteError.copy }
        // The AX check runs first; the clipboard is re-read after it, right before ⌘V: still our single PNG item.
        guard ready(), !Task.isCancelled, board.changeCount == stamp, holdsOnly(png, board) else {
            throw T3VoiceActionError.shelfFieldUnavailable
        }
        try paste()
        // Once posted, give T3 time to consume the image even if the request is cancelled.
        await Task { try? await Task.sleep(for: .milliseconds(1200)) }.value
    }

    static func holdsOnly(_ png: Data, _ board: NSPasteboard) -> Bool {
        board.pasteboardItems?.count == 1 && board.data(forType: .png) == png
    }
}
