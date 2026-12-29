import ApplicationServices
import GlideCore

/// What a plain Return does in the focused field of T3 Code, Claude and VS Code. These apps hold chats, terminals and code in one
/// window, so the field decides, never the app.
enum ReturnField: Equatable {
    /// Return sends the message.
    case chat
    /// Return runs the line.
    case terminal
    /// Return breaks the line, as before.
    case codeEditor
    /// A search field, or a button or a row, which `LiveKeyCheck` judges.
    case other
    /// Nobody can tell: no Return.
    case unknown

    static let vsCode = "com.microsoft.VSCode"
    /// Exactly these builds, no Insiders or other variants.
    static let apps: Set<String> = ["com.t3tools.t3code", "com.anthropic.claudefordesktop", vsCode]
    /// VS Code joins when its bundle and the names of its fields have been checked on an installed copy. Until then it keeps the
    /// rules of Preview 10.
    static let liveApps = apps.subtracting([vsCode])

    var surface: SectionRead.Surface? {
        switch self {
        case .chat: return .chat
        case .terminal: return .terminal
        case .codeEditor, .other, .unknown: return nil
        }
    }

    private static let textRoles: Set<String> = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole]
    private static let controlRoles = RiskGate.committingRoles.union(RiskGate.menuOpenerRoles)
        .union([kAXCheckBoxRole, kAXRadioButtonRole, kAXRowRole, kAXCellRole, kAXOutlineRole, kAXTableRole, kAXDisclosureTriangleRole])

    /// By the names of the field and of its web element, never by its text. `metadata` is nil when they couldn't be read.
    static func classify(_ metadata: T3FocusedFieldMetadata?, security: ActuationAX.FieldSecurity, bundleID: String) -> ReturnField {
        guard let metadata, let role = metadata.role else { return .unknown }
        if controlRoles.contains(role) { return .other }
        guard textRoles.contains(role), security == .notSecure, !metadata.isSecure,
              !ConsentGuard.isSensitiveField(role: role, subrole: metadata.subrole, labels: [metadata.description ?? ""]) else { return .unknown }
        if T3PromptFieldClassifier.isTerminal(metadata) {
            return T3PromptFieldClassifier.isPrompt(metadata) || T3PromptFieldClassifier.isAnswerField(metadata) ? .unknown : .terminal
        }
        if metadata.subrole == kAXSearchFieldSubrole { return .other }
        if bundleID == vsCode, role == kAXTextAreaRole, T3PromptFieldClassifier.isCodeEditor(metadata) { return .codeEditor }
        // The answer to an agent's question is sent, too, but the question isn't part of what could be shown.
        if T3PromptFieldClassifier.isAnswerField(metadata) { return .unknown }
        if T3PromptFieldClassifier.isPrompt(metadata) { return .chat }
        return T3PromptFieldClassifier.isSearch(metadata) ? .other : .unknown
    }

    /// Nil outside these apps, where nothing changes.
    static func live(_ field: ActuationAX.FocusedField, bundleID: String?) async -> ReturnField? {
        guard let bundleID, liveApps.contains(bundleID) else { return nil }
        guard field.element != nil else { return .unknown }
        return await Task.detached(priority: .userInitiated) {
            read(field, bundleID: bundleID, using: .live(timeout: ActuationAX.queryTimeout))
        }.value
    }

    static func read(_ field: ActuationAX.FocusedField, bundleID: String, using read: ActuationAX.FieldReader) -> ReturnField? {
        guard liveApps.contains(bundleID) else { return nil }
        guard let element = field.element else { return .unknown }
        let metadata = FieldPaste.fieldNames(role: field.role, labels: field.labels) { attribute in
            let answer = read.value(element, attribute)
            return try T3AttachmentScan.checked(answer.status, answer.value)
        }
        return classify(metadata, security: field.security, bundleID: bundleID)
    }
}
