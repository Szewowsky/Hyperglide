import Foundation

/// Identifies a specific open confirmation or consent question so a standby utterance stays bound
/// to the exact question that was on screen when the user started speaking.
public struct StandbyQuestionToken: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case actionConfirmation
        case appleSpeechConsent
        case standbyConsent
        case limitHandover
        case skillStartConsent
    }

    public let kind: Kind
    public let id: UUID

    public init(kind: Kind, id: UUID) {
        self.kind = kind
        self.id = id
    }
}

/// Snapshot of the currently open question and the monotonic counter of shown/hidden questions.
/// Capturing both at utterance start ensures that a question which appeared and vanished mid-utterance
/// still invalidates the utterance even though both start and end tokens are `nil`.
public struct StandbyQuestionSnapshot: Equatable, Sendable {
    public let token: StandbyQuestionToken?
    public let changeCount: UInt64

    public init(token: StandbyQuestionToken?, changeCount: UInt64 = 0) {
        self.token = token
        self.changeCount = changeCount
    }
}

/// Decision produced by `StandbyUtteranceRouter` BEFORE `submitToAgent`.
/// Guarantees that voice from standby can NEVER approve a question and that late transcripts
/// mismatched against a vanished or newly-appeared question are always discarded.
public enum StandbyRouteDecision: Equatable, Sendable {
    /// Always stops the running task (and declines any open question).
    case stopTask
    /// Declines the specific open question (without approving anything or sending text to the model).
    case declineQuestion(StandbyQuestionToken)
    /// Shows "Zatwierdź kliknięciem" / "Approve with a click"; the question stays open and nothing is sent.
    case showApproveByClick(StandbyQuestionToken)
    /// Hands the command to normal command routing (`LocalCommandRouter` -> `AgentController` with risk gates).
    case submitCommand(String)
    /// Drops the utterance completely (empty or question state changed between start and end of recognition).
    case discard
}

/// Pure routing rules for spoken commands emerging from standby after the wake phrase.
public enum StandbyUtteranceRouter {
    /// Routes `command` (already stripped of the wake phrase by `StandbyEngine`) before `submitToAgent`.
    ///
    /// Rules:
    /// 1. `"stop"` (and exact stop equivalents) ALWAYS stops the task.
    /// 2. If the open question changed between speech start (`questionAtStart`) and decode end (`questionAtEnd`),
    ///    the utterance is discarded so a late reply never becomes a command or steer and a pre-question phrase
    ///    never touches a question that appeared later.
    /// 3. When the same question remained open throughout: `"nie"`, `"anuluj"`, `"stop"`, English equivalents,
    ///    and common Parakeet mishearings of short `"nie"` decline it. Everything else (including `"tak"` / `"yes"`)
    ///    returns `.showApproveByClick`, keeping the question open and sending nothing anywhere.
    /// 4. With no open question at start or end, non-empty commands proceed to `.submitCommand`.
    public static func route(
        command rawCommand: String,
        localeIdentifier: String = "pl-PL",
        questionAtStart: StandbyQuestionToken?,
        questionAtEnd: StandbyQuestionToken?,
        questionChangeCountAtStart: UInt64 = 0,
        questionChangeCountAtEnd: UInt64 = 0
    ) -> StandbyRouteDecision {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .discard }

        let normalized = normalizePhrase(trimmed)
        if isStopPhrase(normalized) {
            return .stopTask
        }

        // Question identity and transition check: utterance belongs strictly to the exact question state
        // open when it started. Any question shown or hidden meanwhile invalidates the utterance,
        // even when both start and end tokens are nil.
        if questionAtStart != questionAtEnd || questionChangeCountAtStart != questionChangeCountAtEnd {
            return .discard
        }

        if let question = questionAtEnd {
            if isDeclinePhrase(normalized, localeIdentifier: localeIdentifier) {
                return .declineQuestion(question)
            }
            // Voice can NEVER approve a question; everything else stays on the card with a click reminder.
            return .showApproveByClick(question)
        }

        return .submitCommand(trimmed)
    }

    /// True for explicit task-stop phrases ("stop", "zatrzymaj", "zatrzymaj zadanie", "stop task", etc.).
    public static func isStopPhrase(_ normalized: String) -> Bool {
        stopPhrases.contains(normalized)
    }

    /// True for explicit refusal phrases and known Parakeet mishearings of short Polish "nie".
    public static func isDeclinePhrase(_ normalized: String, localeIdentifier: String = "pl-PL") -> Bool {
        if commonDeclinePhrases.contains(normalized) {
            return true
        }
        let isPolish = localeIdentifier.lowercased().hasPrefix("pl")
        if isPolish && polishShortNoMishearings.contains(normalized) {
            return true
        }
        return false
    }

    /// Lowercases, strips diacritics and Polish ł, and collapses non-alphanumeric separators to single spaces.
    public static func normalizePhrase(_ text: String) -> String {
        let folded = text
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "Ł", with: "l")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pl_PL"))
            .lowercased()
        let parts = folded.split { !$0.isLetter && !$0.isNumber }
        return parts.joined(separator: " ")
    }

    private static let stopPhrases: Set<String> = [
        "stop",
        "stop stop",
        "stop task",
        "stop it",
        "zatrzymaj",
        "zatrzymaj zadanie",
        "zatrzymaj to",
        "przerwij",
        "przerwij zadanie",
        "abort",
    ]

    private static let commonDeclinePhrases: Set<String> = [
        // Polish
        "nie", "niee", "nieee", "nie nie", "nie dziekuje", "nie chce", "nie rob", "nie rob tego",
        "nie wysylaj", "nie usuwaj", "nie potwierdzam", "nie zgadzam sie",
        "anuluj", "anuluj to", "anulowac", "odmow", "odmawiam", "rezygnuj", "rezygnuje", "wycofaj",
        // Common phonetic / Parakeet distortions of short "nie"
        "ni", "ny", "nye", "ne", "nea", "nien", "nieh", "je", "ie", "n",
        // English
        "no", "noo", "no no", "nope", "nah", "no thanks", "dont", "do not",
        "cancel", "cancel it", "decline", "deny", "reject", "never mind", "nevermind",
    ]

    /// In Polish calibration (ticket 09), a clipped short "nie" once decoded as "Yeah." / "Ye."
    /// Only treated as a decline when the active speech locale is Polish (never in English where "yeah" means yes).
    private static let polishShortNoMishearings: Set<String> = [
        "yeah", "yea", "ye",
    ]
}

// MARK: - Pause reason presentation helpers

extension StandbyPauseReason {
    /// Pause reasons that normally last less than two seconds (spoken replies or quick shortcut use).
    /// The orb label and VoiceOver wait 2 s before switching to "Standby paused" so normal replies do not flicker.
    public static let briefReasons: Set<StandbyPauseReason> = [.replySpeaking, .otherOwner]

    /// True when every active pause reason is brief (only speaking or another owner).
    public static func isBriefOnly(_ reasons: Set<StandbyPauseReason>) -> Bool {
        !reasons.isEmpty && reasons.isSubset(of: briefReasons)
    }

    /// Picks the single highest-priority user-facing reason to display in menus and Settings.
    public static func primary(in reasons: Set<StandbyPauseReason>) -> StandbyPauseReason? {
        let order: [StandbyPauseReason] = [
            .screenLocked,
            .systemAsleep,
            .displayAsleep,
            .sessionInactive,
            .sessionStateUnknown,
            .microphonePermissionMissing,
            .noInputDevice,
            .unsupportedLanguage,
            .modelLoading,
            .modelNotReady,
            .replySpeaking,
            .otherOwner,
        ]
        return order.first { reasons.contains($0) }
    }

    /// Localization key from the Ticket 11 copy table (`standby.reason.*`).
    public var localizationKey: String {
        switch self {
        case .screenLocked, .systemAsleep, .displayAsleep, .sessionInactive:
            return "standby.reason.away"
        case .sessionStateUnknown:
            return "standby.reason.unknown"
        case .microphonePermissionMissing:
            return "standby.reason.no_permission"
        case .noInputDevice:
            return "standby.reason.no_microphone"
        case .modelLoading:
            return "standby.reason.loading_model"
        case .modelNotReady:
            return "standby.reason.no_model"
        case .unsupportedLanguage:
            return "standby.reason.language"
        case .replySpeaking:
            return "standby.reason.speaking"
        case .otherOwner:
            return "standby.reason.microphone_taken"
        }
    }
}
