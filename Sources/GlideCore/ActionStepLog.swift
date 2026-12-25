import Foundation

/// What kind of action step the executor performed or attempted.
public enum ActionStepKind: String, Sendable, Equatable, CaseIterable {
    case click
    case doubleClick = "double_click"
    case tripleClick = "triple_click"
    case rightClick = "right_click"
    case middleClick = "middle_click"
    case move
    case drag
    case scroll
    case type
    case set
    case key
    case open
    case wait
    case say
    case annotate
    case clearAnnotations = "clear_annotations"
    case confirm
}

/// Final outcome of one executed, refused, or interrupted step.
public enum ActionStepOutcome: String, Sendable, Equatable, CaseIterable {
    /// Completed normally.
    case succeeded
    /// Refused or errored before completing.
    case failed
    /// Interrupted after sending something to the system, or timed out during freeze.
    case unknown
    /// Stopped before sending anything to the system (e.g. confirmation dismissed by freeze or declined).
    case notExecuted = "not_executed"

    /// Neutral English label for the successor handoff prompt.
    public var englishLabel: String {
        switch self {
        case .succeeded: return "succeeded"
        case .failed: return "failed"
        case .unknown: return "outcome unknown"
        case .notExecuted: return "not executed"
        }
    }
}

public extension ConsentOperation {
    /// Outward, destructive, or warning-confirming operations whose unknown outcome must stop
    /// automatic handoff before anything is sent to a successor model (Preview 10, spec A step 7).
    var isHandoffCritical: Bool {
        switch self {
        case .send, .publish, .pay, .delete, .submit: return true
        default: return false
        }
    }
}

/// One privacy-redacted entry in a task's action step log.
///
/// Never stores typed text, plain character keys, clipboard contents, URL query/fragment/credentials,
/// local file paths, password-field labels, field values masquerading as labels, or `#id` numbers.
public struct ActionStepRecord: Sendable, Equatable {
    public var kind: ActionStepKind
    /// Human-readable, privacy-sanitized target (e.g. "Send", "Title", "⌘S", "https://example.com/inbox"),
    /// or nil when generic or redacted. Never contains element `#id` numbers.
    public var target: String?
    /// True when `target` is the safe name of a text input field (formatted as `field "Title"`).
    public var targetIsField: Bool
    /// True when `target` is already a generic role/category phrase (such as "password field" or "local file")
    /// that should not be wrapped in quotes.
    public var targetIsGeneric: Bool
    public var outcome: ActionStepOutcome
    /// Set only when the executor's own risk/consent logic classified this step as `.send`, `.publish`,
    /// `.pay`, or `.delete` (never from model prose).
    public var consentOperation: ConsentOperation?

    public init(kind: ActionStepKind, target: String? = nil, targetIsField: Bool = false,
                targetIsGeneric: Bool = false, outcome: ActionStepOutcome,
                consentOperation: ConsentOperation? = nil) {
        self.kind = kind
        self.target = target.flatMap { value in
            let cleaned = ObservationFormatter.clean(value, max: 120)
            return cleaned.isEmpty ? nil : cleaned
        }
        self.targetIsField = targetIsField
        self.targetIsGeneric = targetIsGeneric
        self.outcome = outcome
        self.consentOperation = consentOperation?.isHandoffCritical == true ? consentOperation : nil
    }

    /// True when a send, publish, purchase, or delete step ended with an unknown outcome.
    public var hasUnknownCriticalOutcome: Bool {
        outcome == .unknown && (consentOperation?.isHandoffCritical ?? false)
    }

    /// Neutral English description of this step for the successor model (always English, no `#id` numbers).
    public var englishSummaryLine: String {
        let actionPhrase = formattedActionPhrase()
        let operationTag = consentOperation.map { " [\($0.rawValue)]" } ?? ""
        return "\(actionPhrase)\(operationTag) (\(outcome.englishLabel))"
    }

    private func formattedActionPhrase() -> String {
        func displayTarget() -> String? {
            guard let target, !target.isEmpty else { return nil }
            if targetIsGeneric { return target }
            if targetIsField { return "field \"\(target)\"" }
            return "\"\(target)\""
        }

        switch kind {
        case .click:
            return displayTarget().map { "Clicked \($0)" } ?? "Clicked element"
        case .doubleClick:
            return displayTarget().map { "Double-clicked \($0)" } ?? "Double-clicked element"
        case .tripleClick:
            return displayTarget().map { "Triple-clicked \($0)" } ?? "Triple-clicked element"
        case .rightClick:
            return displayTarget().map { "Right-clicked \($0)" } ?? "Right-clicked element"
        case .middleClick:
            return displayTarget().map { "Middle-clicked \($0)" } ?? "Middle-clicked element"
        case .move:
            return displayTarget().map { "Moved pointer to \($0)" } ?? "Moved pointer"
        case .drag:
            if let target, !target.isEmpty {
                if targetIsGeneric { return "Dragged item to \(target)" }
                if targetIsField { return "Dragged item to field \"\(target)\"" }
                return "Dragged item to \"\(target)\""
            }
            return "Dragged item"
        case .scroll:
            return target.map { "Scrolled \($0)" } ?? "Scrolled"
        case .type:
            if let target, !target.isEmpty {
                if targetIsGeneric { return "Typed text into \(target)" }
                return "Typed text into field \"\(target)\""
            }
            return "Typed text"
        case .set:
            if let target, !target.isEmpty {
                if targetIsGeneric { return "Set text in \(target)" }
                return "Set text in field \"\(target)\""
            }
            return "Set text in field"
        case .key:
            if let target, !target.isEmpty {
                return "Pressed \(target)"
            }
            return "Pressed keys"
        case .open:
            if let target, !target.isEmpty {
                if targetIsGeneric { return "Opened \(target)" }
                return "Opened \"\(target)\""
            }
            return "Opened target"
        case .wait:
            return "Waited"
        case .say:
            return "Displayed message to user"
        case .annotate:
            return "Drew annotation on screen"
        case .clearAnnotations:
            return "Cleared screen annotations"
        case .confirm:
            return "Requested user confirmation"
        }
    }
}

/// Bounded in-memory log of steps taken during the current task.
///
/// Keeps at most `maxEntries` (40) entries while ensuring that an unknown outcome for a
/// send, publish, purchase, or delete operation is never silently evicted.
public struct ActionStepLog: Sendable, Equatable {
    public static let maxEntries = 40

    public private(set) var entries: [ActionStepRecord] = []
    /// Number of older non-critical entries trimmed past `maxEntries`.
    public private(set) var omittedCount: Int = 0
    /// Number of unknown critical entries trimmed if more than `maxEntries` critical unknowns ever occurred,
    /// guaranteeing `hasUnknownCriticalOutcome` can never silently flip back to false.
    public private(set) var overflowedUnknownCriticalCount: Int = 0

    public init() {}

    public var isEmpty: Bool {
        entries.isEmpty && omittedCount == 0 && overflowedUnknownCriticalCount == 0
    }

    /// All retained entries whose outcome is `.unknown` for a send, publish, purchase, or delete.
    public var unknownCriticalSteps: [ActionStepRecord] {
        entries.filter(\.hasUnknownCriticalOutcome)
    }

    /// True when at least one send, publish, purchase, or delete step in this task has an unknown outcome.
    public var hasUnknownCriticalOutcome: Bool {
        overflowedUnknownCriticalCount > 0 || entries.contains(where: \.hasUnknownCriticalOutcome)
    }

    /// Appends `record`, evicting the oldest non-critical entry when the cap is exceeded.
    public mutating func record(_ record: ActionStepRecord) {
        entries.append(record)
        while entries.count > Self.maxEntries {
            if let index = entries.firstIndex(where: { !$0.hasUnknownCriticalOutcome }) {
                entries.remove(at: index)
                omittedCount += 1
            } else {
                // Every entry is an unknown critical step; preserve the fact via the overflow counter.
                entries.removeFirst()
                overflowedUnknownCriticalCount += 1
            }
        }
    }

    /// Clears all entries for a brand-new task. Never called by `freeze()`.
    public mutating func reset() {
        entries.removeAll()
        omittedCount = 0
        overflowedUnknownCriticalCount = 0
    }

    /// Neutral English bullet list for the successor model (no element numbers).
    /// Omits `.confirm` entries so the successor never mistakes a prior confirmation for carried-over approval.
    /// Returns an empty string when no steps remain to report.
    public func formattedForSuccessor() -> String {
        let visible = entries.filter { $0.kind != .confirm }
        guard !visible.isEmpty || omittedCount > 0 || overflowedUnknownCriticalCount > 0 else {
            return ""
        }
        var lines: [String] = []
        if omittedCount > 0 {
            lines.append("Earlier steps omitted: \(omittedCount)")
        }
        if overflowedUnknownCriticalCount > 0 {
            lines.append("Additional critical steps with unknown outcome: \(overflowedUnknownCriticalCount)")
        }
        for entry in visible {
            lines.append("- \(entry.englishSummaryLine)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Pure privacy sanitizer for `ActionStepRecord` targets, URLs, paths, keys, and UI labels.
public enum ActionStepSanitizer {
    /// Sanitized representation of a UI element target.
    public struct TargetDisplay: Sendable, Equatable {
        public var text: String?
        public var isField: Bool
        public var isGeneric: Bool

        public init(text: String?, isField: Bool = false, isGeneric: Bool = false) {
            self.text = text
            self.isField = isField
            self.isGeneric = isGeneric
        }
    }

    /// Controls whose labels represent UI chrome rather than user documents or field contents.
    private static let safeControlRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuItem", "AXMenuBarItem", "AXMenuButton",
        "AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider", "AXTab", "AXDockItem",
        "AXLink", "AXDisclosureTriangle", "AXToolbar", "AXIncrementor", "AXStepper",
    ]

    /// Safe non-character key names allowed in step logs even without Command/Control modifiers.
    private static let safeNonCharacterKeys: [String: String] = [
        "return": "Return",
        "keypadenter": "Enter",
        "tab": "Tab",
        "escape": "Escape",
        "delete": "Delete",
        "forwarddelete": "Forward Delete",
        "left": "Left",
        "right": "Right",
        "up": "Up",
        "down": "Down",
        "home": "Home",
        "end": "End",
        "pageup": "Page Up",
        "pagedown": "Page Down",
        "help": "Help",
        "capslock": "Caps Lock",
        "volumeup": "Volume Up",
        "volumedown": "Volume Down",
        "mute": "Mute",
    ]

    private static let maxTextFieldLabelLength = 48
    private static let maxControlLabelLength = 60

    /// Produces a privacy-safe target description for an element (never `#id`, never password/sensitive labels,
    /// never a label that contains or repeats the field's value, never secrets or raw file paths).
    public static func elementTarget(
        role: String?,
        subrole: String? = nil,
        label: String? = nil,
        value: String? = nil,
        isSecure: Bool = false,
        isUnknownSecurity: Bool = false,
        extraLabels: [String] = [],
        knownValues: [String] = [],
        allowTextInputLabel: Bool = true
    ) -> TargetDisplay {
        let isTextInput = role.map(UIElementInfo.textInputRoles.contains) == true || subrole == "AXSearchField"
        let allLabels = ([label].compactMap { $0 } + extraLabels).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        // Password and secure fields never expose any label text.
        let isPassword = isSecure
            || role == "AXSecureTextField"
            || subrole == "AXSecureTextField"
            || (isTextInput && allLabels.contains(where: ConsentGuard.isPasswordLabel))
            || (!isTextInput && role == nil && allLabels.contains(where: ConsentGuard.isPasswordLabel))
        if isPassword {
            return TargetDisplay(text: "password field", isField: true, isGeneric: true)
        }

        // Unknown-security text fields may be password fields: never expose their label.
        if isUnknownSecurity {
            return TargetDisplay(text: isTextInput ? "text field" : genericRoleName(role: role, subrole: subrole),
                                 isField: isTextInput, isGeneric: true)
        }

        // Sensitive code/PIN/card fields never expose their label.
        if allLabels.contains(where: { ConsentGuard.hasCodeRules($0) || ConsentGuard.isSensitiveLabel($0) }) {
            return TargetDisplay(text: isTextInput ? "sensitive field" : genericRoleName(role: role, subrole: subrole),
                                 isField: isTextInput, isGeneric: true)
        }

        // Content-bearing roles (rows, cells, static text, images, web areas) often carry document text or filenames.
        let roleAllowsLabel = isTextInput ? allowTextInputLabel : (role.map(safeControlRoles.contains) ?? false)
        guard roleAllowsLabel else {
            return TargetDisplay(text: genericRoleName(role: role, subrole: subrole), isField: isTextInput, isGeneric: true)
        }

        // Collect all known values that must never appear inside the reported label.
        var forbiddenValues: [String] = []
        if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            forbiddenValues.append(value)
        }
        for known in knownValues where !known.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            forbiddenValues.append(known)
        }

        guard let rawCandidate = allLabels.first else {
            return TargetDisplay(text: genericRoleName(role: role, subrole: subrole), isField: isTextInput, isGeneric: true)
        }

        // Reject raw multi-line labels on text inputs (almost always field contents used as label).
        if isTextInput, rawCandidate.contains(where: \.isNewline) {
            return TargetDisplay(text: "text field", isField: true, isGeneric: true)
        }

        // Reject labels that look like local file paths.
        if looksLikeFilePath(rawCandidate) {
            return TargetDisplay(text: isTextInput ? "text field" : "local file", isField: isTextInput, isGeneric: true)
        }

        let cleaned = ObservationFormatter.clean(rawCandidate, max: isTextInput ? maxTextFieldLabelLength + 1 : maxControlLabelLength)
        guard !cleaned.isEmpty else {
            return TargetDisplay(text: genericRoleName(role: role, subrole: subrole), isField: isTextInput, isGeneric: true)
        }

        // On text inputs, very long labels or labels containing emails/URLs are typically field values, not labels.
        if isTextInput {
            if cleaned.count > maxTextFieldLabelLength
                || rawCandidate.count > maxTextFieldLabelLength
                || cleaned.contains("@")
                || cleaned.contains("://")
                || looksLikeURLWithQueryOrFragment(rawCandidate) {
                return TargetDisplay(text: "text field", isField: true, isGeneric: true)
            }
        }

        // Reject labels that look like passwords, API keys, or tokens.
        if ConsentGuard.looksSecret(rawCandidate) || ConsentGuard.looksSecret(cleaned) {
            return TargetDisplay(text: isTextInput ? "text field" : genericRoleName(role: role, subrole: subrole),
                                 isField: isTextInput, isGeneric: true)
        }

        // Reject labels that equal or contain a known field value (field text masquerading as label).
        if labelOverlapsAnyValue(cleaned, rawLabel: rawCandidate, values: forbiddenValues) {
            return TargetDisplay(text: isTextInput ? "text field" : genericRoleName(role: role, subrole: subrole),
                                 isField: isTextInput, isGeneric: true)
        }

        // If a control label (e.g. a link) is or contains a URL, strip credentials, query, and fragment.
        if !isTextInput, looksLikeExplicitWebURL(rawCandidate) || looksLikeURLWithQueryOrFragment(rawCandidate) {
            if !rawCandidate.contains(" ") {
                let safeURL = sanitizeOpenTarget(rawCandidate).text
                return TargetDisplay(text: safeURL, isField: false, isGeneric: true)
            }
            let scrubbed = scrubEmbeddedURLs(in: rawCandidate)
            let cleanScrubbed = ObservationFormatter.clean(scrubbed, max: maxControlLabelLength)
            return TargetDisplay(text: cleanScrubbed.isEmpty ? genericRoleName(role: role, subrole: subrole) : cleanScrubbed,
                                 isField: false, isGeneric: false)
        }

        return TargetDisplay(text: cleaned, isField: isTextInput, isGeneric: false)
    }

    private static func scrubEmbeddedURLs(in text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false).map { part -> String in
            let token = String(part)
            if looksLikeFilePath(token) { return "local file" }
            if looksLikeExplicitWebURL(token) { return stripWebURLSecrets(token) }
            if let scheme = explicitNonWebScheme(in: token) { return "\(scheme) link" }
            if looksLikeURLWithQueryOrFragment(token) {
                return sanitizeOpenTarget(token).text ?? ""
            }
            return token
        }.joined(separator: " ")
    }

    /// Formats a `drag` target: the dragged source is always generic so filenames and dragged text never leak;
    /// the destination keeps its safe control name when applicable (e.g. `"Trash"` or `"Send"`).
    public static func dragTarget(fromRole: String?, to: TargetDisplay) -> String {
        let source = dragSourceDescription(role: fromRole)
        guard let dest = to.text, !dest.isEmpty else {
            return "\(source) to destination"
        }
        let formattedDest: String
        if to.isGeneric {
            formattedDest = dest
        } else if to.isField {
            formattedDest = "field \"\(dest)\""
        } else {
            formattedDest = "\"\(dest)\""
        }
        return "\(source) to \(formattedDest)"
    }

    /// Formats a `scroll` direction and optional sanitized target.
    public static func scrollTarget(dx: Int, dy: Int, target: TargetDisplay?) -> String {
        let direction: String
        if dy > 0 { direction = "down" }
        else if dy < 0 { direction = "up" }
        else if dx > 0 { direction = "right" }
        else if dx < 0 { direction = "left" }
        else { direction = "page" }

        guard let target, let text = target.text, !text.isEmpty else { return direction }
        if target.isGeneric { return "\(direction) in \(text)" }
        if target.isField { return "\(direction) in field \"\(text)\"" }
        return "\(direction) in \"\(text)\""
    }

    /// Sanitizes an `open` target (app name, web URL, custom URL scheme, or local file path).
    ///
    /// - Local file paths (`/...`, `~/...`, `file://...`, bare filenames like `secret.pdf`) become `"local file"`.
    /// - Web URLs keep scheme/host/port/path while stripping user, password, `?query`, and `#fragment` (even with spaces).
    /// - Non-web URL schemes (`mailto:`, `sms:`, `tel:`, `slack://`, etc.) always become `"<scheme> link"` (even with spaces).
    /// - Any doubtful string containing `?`, `#`, `:`, `/`, `@`, or `\` falls back to `"target"`.
    /// - Plain app names are kept after cleaning unless they look secret.
    public static func sanitizeOpenTarget(_ raw: String) -> TargetDisplay {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`“”‘’")))
        guard !trimmed.isEmpty else { return TargetDisplay(text: nil, isGeneric: true) }

        if looksLikeFilePath(trimmed) {
            return TargetDisplay(text: "local file", isGeneric: true)
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            let safe = stripWebURLSecrets(trimmed)
            return TargetDisplay(text: safe.isEmpty ? "target" : safe, isGeneric: true)
        }

        if let scheme = explicitNonWebScheme(in: trimmed) {
            return TargetDisplay(text: "\(scheme) link", isGeneric: true)
        }

        if let bareSafe = sanitizeBareDomainOrHostURL(trimmed) {
            return TargetDisplay(text: bareSafe, isGeneric: true)
        }

        // Fail closed on any doubtful URL-like or path-like punctuation, or secret-looking string.
        if trimmed.contains(where: { "?#:/@\\".contains($0) }) || ConsentGuard.looksSecret(trimmed) {
            return TargetDisplay(text: "target", isGeneric: true)
        }

        let cleaned = ObservationFormatter.clean(trimmed, max: maxControlLabelLength)
        return TargetDisplay(text: cleaned.isEmpty ? nil : cleaned, isGeneric: false)
    }

    /// Strips username, password, `?query`, and `#fragment` from a web URL string (even malformed ones or with spaces).
    public static func stripWebURLSecrets(_ raw: String) -> String {
        // First strip fragment and query manually so malformed URLs and URLs with spaces never leak them.
        var base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = base.firstIndex(of: "#") { base = String(base[..<hash]) }
        if let query = base.firstIndex(of: "?") { base = String(base[..<query]) }

        if var components = URLComponents(string: base),
           let scheme = components.scheme?.lowercased(),
           let host = components.host, !host.isEmpty {
            components.scheme = scheme
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            if let reconstructed = components.string, !reconstructed.isEmpty {
                var clean = reconstructed
                if let hash = clean.firstIndex(of: "#") { clean = String(clean[..<hash]) }
                if let query = clean.firstIndex(of: "?") { clean = String(clean[..<query]) }
                return ObservationFormatter.clean(clean, max: 120)
            }
        }

        // Fallback for malformed URLs that URLComponents rejects: strip `userinfo@` in authority and validate host.
        if let schemeEnd = base.range(of: "://") {
            let schemePrefix = String(base[..<schemeEnd.lowerBound]).lowercased() + "://"
            let remainder = String(base[schemeEnd.upperBound...])
            let authorityEnd = remainder.firstIndex(of: "/") ?? remainder.endIndex
            let authority = String(remainder[..<authorityEnd])
            let path = String(remainder[authorityEnd...])
            let safeAuthority: String
            if let at = authority.lastIndex(of: "@") {
                safeAuthority = String(authority[authority.index(after: at)...])
            } else {
                safeAuthority = authority
            }
            guard !safeAuthority.isEmpty else { return "" }
            return ObservationFormatter.clean(schemePrefix + safeAuthority + path, max: 120)
        }

        return ""
    }

    /// Sanitizes a `key` sequence: preserves shortcuts (e.g. `⌘S`, `⌘V`, `⇧⌘D`) and navigation/control keys
    /// (e.g. `Return`, `Escape`, `Tab`), while redacting every plain character key (and any unknown key name).
    /// Returns `nil` when only character keys were pressed (so the record formats as `"Pressed keys"`).
    public static func sanitizeKeys(_ combos: [KeyCombo]) -> String? {
        guard !combos.isEmpty else { return nil }
        var tokens: [String] = []
        var sawOnlyRedacted = true

        for combo in combos {
            if let safe = safeKeyDisplay(combo) {
                sawOnlyRedacted = false
                tokens.append(safe)
            } else if tokens.last != "keys" {
                tokens.append("keys")
            }
        }
        guard !sawOnlyRedacted else { return nil }
        return tokens.joined(separator: ", ")
    }

    // MARK: - Private helpers

    private static func safeKeyDisplay(_ combo: KeyCombo) -> String? {
        let key = combo.key.lowercased()
        let hasShortcutModifier = combo.modifiers.contains(.command) || combo.modifiers.contains(.control)

        // Plain characters (and Shift/Option characters) are always redacted.
        if combo.typesCharacter { return nil }

        // Named non-character key (Return, Tab, Escape, Delete, arrows, F1..F20).
        if let named = safeNonCharacterKeyName(key) {
            return formatKeyDisplay(modifiers: combo.modifiers, keyName: named, repeatCount: combo.repeatCount)
        }

        // Shortcuts with Command or Control and a known key code (e.g. ⌘S, ⌘V, ⌃C, ⌘1).
        if hasShortcutModifier, KeyCodes.codes[key] != nil {
            let keyLabel = key.count == 1 ? key.uppercased() : key
            return formatKeyDisplay(modifiers: combo.modifiers, keyName: keyLabel, repeatCount: combo.repeatCount)
        }

        // Unknown key name or anything else: redact so arbitrary strings can never leak.
        return nil
    }

    private static func safeNonCharacterKeyName(_ key: String) -> String? {
        if let named = safeNonCharacterKeys[key] { return named }
        if key.hasPrefix("f"), let num = Int(key.dropFirst()), (1...20).contains(num) {
            return "F\(num)"
        }
        return nil
    }

    private static func formatKeyDisplay(modifiers: [KeyModifier], keyName: String, repeatCount: Int) -> String {
        // Canonical macOS modifier order: ⌃ ⌥ ⇧ ⌘
        var prefix = ""
        if modifiers.contains(.function) { prefix += "fn " }
        if modifiers.contains(.control) { prefix += "⌃" }
        if modifiers.contains(.option) { prefix += "⌥" }
        if modifiers.contains(.shift) { prefix += "⇧" }
        if modifiers.contains(.command) { prefix += "⌘" }
        let base = prefix + keyName
        return repeatCount > 1 ? "\(base)×\(repeatCount)" : base
    }

    private static func genericRoleName(role: String?, subrole: String?) -> String? {
        guard let role, !role.isEmpty else { return nil }
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return "password field" }
        if UIElementInfo.textInputRoles.contains(role) || subrole == "AXSearchField" { return "text field" }
        return ObservationFormatter.roleName(role, subrole: subrole)
    }

    private static func dragSourceDescription(role: String?) -> String {
        guard let role, !role.isEmpty else { return "item" }
        if role == "AXSecureTextField" { return "password field" }
        if UIElementInfo.textInputRoles.contains(role) { return "text field" }
        if role == "AXSlider" || role == "AXValueIndicator" { return "slider" }
        return "item"
    }

    private static func labelOverlapsAnyValue(_ cleanedLabel: String, rawLabel: String, values: [String]) -> Bool {
        let strippedEllipsis: String?
        if cleanedLabel.hasSuffix("…") {
            strippedEllipsis = String(cleanedLabel.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if cleanedLabel.hasSuffix("...") {
            strippedEllipsis = String(cleanedLabel.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            strippedEllipsis = nil
        }

        for rawValue in values {
            let cleanedValue = ObservationFormatter.clean(rawValue, max: 500)
            guard !cleanedValue.isEmpty else { continue }
            if cleanedLabel.caseInsensitiveCompare(cleanedValue) == .orderedSame
                || rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(rawValue.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
                return true
            }
            if cleanedValue.count >= 3,
               (cleanedLabel.localizedCaseInsensitiveContains(cleanedValue)
                || rawLabel.localizedCaseInsensitiveContains(rawValue.trimmingCharacters(in: .whitespacesAndNewlines))) {
                return true
            }
            if let core = strippedEllipsis, core.count >= 3, cleanedValue.localizedCaseInsensitiveContains(core) {
                return true
            }
        }
        return false
    }

    private static func looksLikeFilePath(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.hasPrefix("file:") || text.hasPrefix("/") || text.hasPrefix("~/")
            || text == "~" || text.hasPrefix("./") || text.hasPrefix("../") || text.contains("\\") {
            return true
        }
        let beforeQuery = String(text.prefix { $0 != "?" && $0 != "#" })
        if !beforeQuery.contains("://"), FileNameCheck.looksLikeFileName(beforeQuery) {
            return true
        }
        return false
    }

    private static func looksLikeExplicitWebURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static func looksLikeURLWithQueryOrFragment(_ text: String) -> Bool {
        text.contains("?") || text.contains("#") || text.contains("://")
    }

    /// Schemes that always identify a link (never bare `user:pass@host` credentials).
    private static let linkOnlySchemes: Set<String> = [
        "mailto", "sms", "tel", "facetime", "facetime-audio", "callto", "sip", "sips",
    ]

    /// Returns the lowercased scheme name for non-http(s) explicit URLs (e.g. `mailto:`, `sms:`, `tel:`, `slack://`),
    /// even when the remainder contains spaces or `%20`. Excludes `host:port` and `user:pass@host`.
    private static func explicitNonWebScheme(in text: String) -> String? {
        guard let colon = text.firstIndex(of: ":"), colon > text.startIndex else { return nil }
        let prefix = String(text[..<colon])
        let afterColon = text[text.index(after: colon)...]
        guard let first = prefix.first, first.isASCII && first.isLetter,
              prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") }) else {
            return nil
        }
        let lower = prefix.lowercased()
        if lower == "http" || lower == "https" || lower == "file" { return nil }
        // `localhost:8080` or `example.com:8443/path` is host:port, not a URL scheme.
        if prefix.contains(".") || lower == "localhost",
           let portStart = afterColon.first, portStart.isASCII && portStart.isNumber {
            return nil
        }
        // `user:pass@example.com/path` (without `://` and not a link-only scheme) is bare userinfo, not a scheme.
        if !afterColon.hasPrefix("//"), !linkOnlySchemes.contains(lower),
           let at = afterColon.firstIndex(of: "@") {
            let beforeAt = afterColon[..<at]
            let afterAt = afterColon[afterColon.index(after: at)...]
            let hostPart = afterAt.prefix { $0 != "/" && $0 != "?" && $0 != "#" && !$0.isWhitespace }
            if !beforeAt.contains("/"), !beforeAt.contains("?"), !beforeAt.contains("#"),
               !beforeAt.contains(where: \.isWhitespace), hostPart.contains(".") {
                return nil
            }
        }
        return lower
    }

    /// Recognizes a bare domain or `host:port` URL (optionally with `user:pass@`, path, `?query`, `#fragment`,
    /// even when query/fragment contain spaces) and returns the sanitized host+path, or nil when doubtful.
    private static func sanitizeBareDomainOrHostURL(_ text: String) -> String? {
        // Strip query and fragment first so spaces inside them don't stop domain recognition.
        var head = text
        if let hash = head.firstIndex(of: "#") { head = String(head[..<hash]) }
        if let query = head.firstIndex(of: "?") { head = String(head[..<query]) }
        guard !head.isEmpty else { return nil }

        // Separate authority from path; authority itself must not contain whitespace.
        let slashIndex = head.firstIndex(of: "/")
        let authority = String(slashIndex.map { head[..<$0] } ?? head[...])
        let path = slashIndex.map { String(head[$0...]) } ?? ""
        guard !authority.isEmpty, !authority.contains(where: \.isWhitespace) else { return nil }

        // Strip `userinfo@` from authority when present.
        let hostPort: String
        if let at = authority.lastIndex(of: "@") {
            hostPort = String(authority[authority.index(after: at)...])
        } else {
            hostPort = authority
        }
        guard !hostPort.isEmpty else { return nil }

        // Split optional `:port`.
        let host: String
        if let colon = hostPort.lastIndex(of: ":") {
            let port = hostPort[hostPort.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            host = String(hostPort[..<colon])
        } else {
            host = hostPort
        }
        guard isValidBareHost(host, hasPort: hostPort.contains(":")) else { return nil }

        // A bare URL whose path itself contains spaces is ambiguous (e.g. prose after a domain): fail closed.
        guard !path.contains(where: \.isWhitespace) else { return nil }

        let stripped = stripWebURLSecrets("https://\(head)")
        guard stripped.hasPrefix("https://") else { return nil }
        let result = String(stripped.dropFirst("https://".count))
        return result.isEmpty ? nil : result
    }

    private static func isValidBareHost(_ host: String, hasPort: Bool) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" { return hasPort }
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }),
              let tld = parts.last, tld.count >= 2, tld.count <= 10,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        // Exclude reverse-DNS bundle IDs like `com.apple.Safari` unless they carry an explicit port or path/query.
        if !hasPort, parts.count >= 3, ["com", "org", "net", "io", "app", "dev", "me", "co"].contains(String(parts[0])) {
            return false
        }
        return true
    }
}
