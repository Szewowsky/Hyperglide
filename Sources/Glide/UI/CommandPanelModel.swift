import AppKit
import SwiftUI
import GlideCore

// MARK: - Surfaces, anchors and timing (pure logic, unit-tested)

/// Where the bar sits along the top of the screen. It grows away from its anchor, always downward.
enum CommandBarAnchor: String, CaseIterable {
    case leading, center, trailing

    /// The bar's top edge sits this far below the top of the visible frame.
    static let topInset: CGFloat = 8
    /// Leading and trailing bars sit this far from the side of the visible frame.
    static let sideInset: CGFloat = 12

    /// How the content is aligned inside the (possibly larger, mid-animation) window.
    var alignment: Alignment {
        switch self {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    /// The point the show / hide scale effect is anchored at (the top edge, on the anchor's side).
    var unitPoint: UnitPoint {
        switch self {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    /// The window frame (Cocoa coordinates) for a bar of `size` in `visible`.
    func frame(size: CGSize, in visible: CGRect) -> CGRect {
        let top = visible.maxY - Self.topInset
        let x: CGFloat
        switch self {
        case .leading: x = visible.minX + Self.sideInset
        case .center: x = (visible.midX - size.width / 2).rounded()
        case .trailing: x = visible.maxX - Self.sideInset - size.width
        }
        return CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    /// The anchor for a bar dropped with its center at `midX`: whichever third of `visible` holds it.
    static func nearest(midX: CGFloat, in visible: CGRect) -> CommandBarAnchor {
        guard visible.width > 0 else { return .center }
        let third = visible.width / 3
        if midX < visible.minX + third { return .leading }
        if midX >= visible.maxX - third { return .trailing }
        return .center
    }
}

/// What the bar is showing. Computed from the model's state with a fixed precedence.
enum CommandBarSurface: Equatable {
    case resting, typing, listening, transcribing, working, steering, confirming, error, finished, conversation
    /// An Astra clip is prepared, recorded or analyzed (its own row: the microphone isn't in use).
    case clip

    static let restingWidth: CGFloat = 220
    static let expandedWidth: CGFloat = 520

    var width: CGFloat { self == .resting ? Self.restingWidth : Self.expandedWidth }

    struct Inputs: Equatable {
        var confirming = false
        var listening = false
        var settling = false
        var busy = false
        var panelIsKey = false
        var hasInput = false
        var newestIsError = false
        var errorDismissed = false
        var messageCount = 0
        var hasOutcome = false
        /// An Astra clip is in progress.
        var clip = false
        /// A local result or clip can be the only message, even after its banner has collapsed.
        var hasStandaloneReply = false
        /// A missing macOS permission notice is shown below the field.
        var hasPermissionNotice = false
    }

    static func resolve(_ s: Inputs) -> CommandBarSurface {
        if s.confirming { return .confirming }
        if s.listening { return s.busy ? .steering : .listening }
        if s.clip { return .clip }
        if s.settling { return .transcribing }
        if s.busy { return (s.panelIsKey || s.hasInput) ? .steering : .working }
        if s.newestIsError && !s.errorDismissed { return .error }
        if s.panelIsKey { return s.messageCount > 1 || s.hasStandaloneReply ? .conversation : .typing }
        if s.hasOutcome { return .finished }
        if s.hasInput || s.hasPermissionNotice { return .typing }
        return .resting
    }
}

/// How a task that ended without an error ended.
enum CommandBarOutcome: Equatable {
    case done, stopped
    /// Not a task: an Astra clip's description, shown like a finished reply (read-only text, never run).
    case described, local
}

/// The Astra clip row: what is happening and how it ends, as two short lines (see `AstraClipPolicy`).
struct CommandBarClipStatus: Equatable {
    enum Stage: Equatable { case preparing, recording, analyzing }
    var stage: Stage
    var title: String
    var detail: String
    /// When recording started, for the elapsed counter.
    var startedAt: Date?

    /// The screen and the Mac's sound are being taken (hiding the bar then cancels the clip).
    var isCapturing: Bool { stage != .analyzing }
}

/// Two Escape presses within a second stop a busy task; the first one arms it.
struct CommandBarEscapeArming {
    static let window: TimeInterval = 1
    private(set) var armedAt: TimeInterval?

    /// Records a press at `now` (seconds). Returns true when it completes a double press.
    mutating func press(at now: TimeInterval) -> Bool {
        if let armedAt, now - armedAt < Self.window, now >= armedAt {
            self.armedAt = nil
            return true
        }
        armedAt = now
        return false
    }

    func isArmed(at now: TimeInterval) -> Bool {
        guard let armedAt else { return false }
        return now - armedAt < Self.window && now >= armedAt
    }

    mutating func reset() { armedAt = nil }

    /// What one Escape press in the bar does, in order: decline a pending confirmation; while busy, stop on
    /// the second press within 1 s (the first arms it, and still clears the field or dismisses an error);
    /// otherwise clear the field, dismiss an error, or hide an idle bar.
    ///
    /// A press that arrives while still armed after the task ended belongs to the double press that stopped
    /// it (the app's own double-Escape monitor sees the same key first and may already have stopped the
    /// task): it is consumed, so stopping never also hides the bar.
    mutating func handlePress(at now: TimeInterval, confirming: Bool, busy: Bool, hasInput: Bool,
                              showsError: Bool) -> CommandBarEscapeResult {
        var result = CommandBarEscapeResult()
        if confirming {
            result.declineConfirmation = true
            return result
        }
        if busy {
            if press(at: now) {
                result.stopTask = true
                return result
            }
            result.armStop = true
        } else if isArmed(at: now) {
            reset()
            result.consumedByStop = true
            return result
        }
        if hasInput {
            result.clearInput = true
        } else if showsError {
            result.dismissError = true
        } else if !busy {
            result.hide = true
        }
        return result
    }
}

/// The effects of one Escape press (see `CommandBarEscapeArming.handlePress`).
struct CommandBarEscapeResult: Equatable {
    var declineConfirmation = false
    var stopTask = false
    var armStop = false
    var consumedByStop = false
    var clearInput = false
    var dismissError = false
    var hide = false
}

enum CommandBarTiming {
    /// How long the Finished state stays before collapsing: at least 8 s, about 3.5 words a second, at most 30 s.
    static func collapseDelay(words: Int) -> TimeInterval {
        min(30, max(8, Double(words) / 3.5))
    }

    /// Activity headlines change at most this often.
    static let headlineMinInterval: TimeInterval = 0.25
    /// Hover needs the pointer to rest this long before the minimize X appears.
    static let hoverDwell: TimeInterval = 0.15
    /// Hover is ignored this long after the agent's pointer starts moving.
    static let hoverSuppression: TimeInterval = 0.6
    /// The window shrinks this long after the content, once the spring has settled.
    static let shrinkDelay: TimeInterval = 0.36
    /// A committed voice transcript shows this long at most before the task picks it up.
    static let settleTimeout: TimeInterval = 3

    static func wordCount(_ text: String?) -> Int {
        guard let text else { return 0 }
        return text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// "m:ss" for an elapsed time.
    static func elapsedText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Window sizing: grow at once, shrink once the content animation has settled.
enum CommandBarLayout {
    /// The size to apply right away (the union of current and target when either grows), and whether the
    /// exact target still has to be applied later.
    static func plan(current: CGSize, target: CGSize) -> (immediate: CGSize, needsDeferred: Bool) {
        let grows = target.width > current.width + 0.5 || target.height > current.height + 0.5
        let immediate = grows
            ? CGSize(width: max(current.width, target.width), height: max(current.height, target.height))
            : current
        let needsDeferred = abs(immediate.width - target.width) > 0.5 || abs(immediate.height - target.height) > 0.5
        return (immediate, needsDeferred)
    }
}

/// The voice waveform: 13 bars mirrored around the center bar.
enum CommandBarWaveform {
    static let barCount = 13
    static let center = 6
    static let historyLength = 7

    /// Bar heights (4…20 pt) for meter `history` (newest first).
    static func heights(history: [CGFloat]) -> [CGFloat] {
        (0..<barCount).map { index in
            let distance = abs(index - center)
            let sample = distance < history.count ? history[distance] : 0
            let d = CGFloat(distance) / CGFloat(center)
            return 4 + 16 * min(1, max(0, sample) * (1 - 0.5 * d * d))
        }
    }
}

extension CommandBarAnchor {
    static let defaultsKey = "CommandBarAnchor"
}

/// What pressed a decision control (Apple Speech consent or action confirmation button): only the operator's own click,
/// or Space on a focused button, a while after the card came up. Never Return or Enter (empty field or not), a held key,
/// voice or the agent's own input. VoiceOver presses through accessibility, with no event of its own: with VoiceOver on,
/// a press with no event, a system event or an older click counts once the card has been up a while, and so does a fresh
/// ⌃⌥Space (VoiceOver's own press key). A key (Return, Enter, any other) or a repeat never counts. In doubt: no.
struct DeliberateDecisionInput: Equatable {
    enum Kind: Equatable {
        case click
        /// Space without ⌘, ⌃ or ⌥ (the native way to press a focused button).
        case space
        /// ⌃⌥Space: VoiceOver's press, only while VoiceOver runs (otherwise it is the push-to-talk chord).
        case voiceOverSpace
        /// Any other key, Return and Enter included.
        case key
        /// Not a key or a left click (a pointer move, a system event).
        case other
    }

    var kind: Kind
    /// Seconds since boot, like `ProcessInfo.systemUptime`.
    var timestamp: TimeInterval
    var isRepeat = false
    var isSynthetic = false

    init(kind: Kind, timestamp: TimeInterval, isRepeat: Bool = false, isSynthetic: Bool = false) {
        self.kind = kind
        self.timestamp = timestamp
        self.isRepeat = isRepeat
        self.isSynthetic = isSynthetic
    }

    init(event: NSEvent) {
        timestamp = event.timestamp
        isSynthetic = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            kind = .click
        case .keyDown, .keyUp:
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if event.keyCode != 49 {
                kind = .key
            } else if modifiers.isEmpty {
                kind = .space
            } else {
                kind = modifiers == [.control, .option] ? .voiceOverSpace : .key
            }
            isRepeat = event.isARepeat
        case .flagsChanged:
            kind = .key
        default:
            kind = .other
        }
    }

    /// - Parameters:
    ///   - shownAt: when the decision card came up; nil for an always-present Settings button.
    ///   - minimumAge: a press sooner than this after the card came up was already on its way.
    static func admits(_ input: DeliberateDecisionInput?, shownAt: TimeInterval?, now: TimeInterval,
                       voiceOver: Bool, minimumAge: TimeInterval) -> Bool {
        if let shownAt, now - shownAt < minimumAge { return false }
        guard let input else { return voiceOver }
        if input.isSynthetic || input.isRepeat { return false }
        let age = now - input.timestamp
        guard age >= 0 else { return false }
        // The press is happening now (`NSApp.currentEvent` can be any older event), and not before or as the card came up.
        let pressedNow = age <= minimumAge && (shownAt.map { input.timestamp >= $0 + minimumAge } ?? true)
        switch input.kind {
        case .key: return false
        case .voiceOverSpace: return voiceOver && pressedNow
        case .other: return voiceOver
        case .click, .space:
            if pressedNow { return true }
            // With VoiceOver an older click or Space is only the last thing AppKit saw, unless it came in around or after
            // the card came up: then it is a stray.
            return voiceOver && age > minimumAge && (shownAt.map { input.timestamp < $0 - minimumAge } ?? true)
        }
    }
}

/// The three answers of the card asking whether the voice may go to Apple Speech (R6). Each needs a deliberate press on
/// its own button (`DeliberateDecisionInput.admits`): never Return, a repeat, Hyperglide's own input or voice alone.
enum AppleSpeechChoice: Equatable {
    /// Saves `.granted`. Nothing listens, runs again or goes to the model: the user starts a new attempt.
    case allow
    /// Saves `.denied` and puts the caret in the field; the draft stays.
    case type
    /// Saves `.denied` and hands over to the on-Mac model (`CommandPanelController.onUseLocalSpeech`), never a download.
    case localOnly
}

/// The three answers of the standby first-enable card (C1). Each action that enables standby or downloads a model
/// requires a deliberate click or Space on the button after the minimum age (`DeliberateDecisionInput.admits`).
enum StandbyConsentChoice: Equatable {
    case turnOn
    case notNow
    case downloadModel
}

/// Model state for the standby first-enable card shown on `.confirming` (classic and hybrid bar).
struct StandbyConsentCard: Equatable {
    let id: UUID
    var modelStatus: StandbyModelStatus
    var unsupportedLanguageName: String?
    var downloadSize: String
    var attemptRefused = false
    var voiceRefusal: String?
}

/// What answered an action-confirmation card (issue 11): only the operator's conscious input on the current card,
/// after it has been on screen long enough to read (`minimumAge`) and before its reading window (`timeout`) expires.
///
/// - Button (`admitsButton`): fresh left click, fresh non-repeat unmodified Space on a focused button, or VoiceOver's
///   accessibility press once the card has settled. Never Return/Enter, a repeat, Hyperglide's own synthetic input,
///   a stale/early event, or an answer after expiry.
/// - Keyboard Return (`admitsReturn`): only when the card is key and the steer field is empty, and only for a fresh,
///   non-repeat, unmodified Return or keypad Enter (`keyDown`) pressed after `shownAt + minimumAge` and before expiry.
///   Never a previously pressed or held Return, never stale, never `nil`, never synthetic.
struct ActionConfirmationInput: Equatable {
    enum Kind: Equatable {
        case click
        /// Space without ⌘, ⌃ or ⌥ (native press on a focused button).
        case space
        /// ⌃⌥Space: VoiceOver's press key, only while VoiceOver runs.
        case voiceOverSpace
        /// Unmodified Return (36) or keypad Enter (76) keyDown.
        case returnKey
        /// Any other key, modified Return/Space, Return keyUp, or flagsChanged.
        case otherKey
        /// Not a key or a left click.
        case other
    }

    var kind: Kind
    /// Seconds since boot, like `ProcessInfo.systemUptime`.
    var timestamp: TimeInterval
    var isRepeat = false
    var isSynthetic = false

    init(kind: Kind, timestamp: TimeInterval, isRepeat: Bool = false, isSynthetic: Bool = false) {
        self.kind = kind
        self.timestamp = timestamp
        self.isRepeat = isRepeat
        self.isSynthetic = isSynthetic
    }

    init(event: NSEvent) {
        timestamp = event.timestamp
        isSynthetic = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            kind = .click
        case .keyDown:
            let returnModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let spaceModifiers = event.modifierFlags.intersection([.command, .control, .option])
            isRepeat = event.isARepeat
            if event.keyCode == 36 || event.keyCode == 76 {
                kind = returnModifiers.isEmpty ? .returnKey : .otherKey
            } else if event.keyCode == 49 {
                if spaceModifiers.isEmpty {
                    kind = .space
                } else {
                    kind = spaceModifiers == [.control, .option] ? .voiceOverSpace : .otherKey
                }
            } else {
                kind = .otherKey
            }
        case .keyUp:
            let spaceModifiers = event.modifierFlags.intersection([.command, .control, .option])
            isRepeat = event.isARepeat
            if event.keyCode == 49 {
                if spaceModifiers.isEmpty {
                    kind = .space
                } else {
                    kind = spaceModifiers == [.control, .option] ? .voiceOverSpace : .otherKey
                }
            } else {
                kind = .otherKey
            }
        case .flagsChanged:
            kind = .otherKey
        default:
            kind = .other
        }
    }

    /// True once the reading window (`timeout`) has elapsed; expiry is always a decline.
    static func isExpired(shownAt: TimeInterval, now: TimeInterval, timeout: TimeInterval) -> Bool {
        now - shownAt >= timeout
    }

    /// Whether `input` may approve the current confirmation card via its Continue button.
    static func admitsButton(_ input: ActionConfirmationInput?, shownAt: TimeInterval, now: TimeInterval,
                             voiceOver: Bool, minimumAge: TimeInterval, timeout: TimeInterval) -> Bool {
        guard now >= shownAt, !isExpired(shownAt: shownAt, now: now, timeout: timeout) else { return false }
        let mapped = input.map { item -> DeliberateDecisionInput in
            let kind: DeliberateDecisionInput.Kind
            switch item.kind {
            case .click: kind = .click
            case .space: kind = .space
            case .voiceOverSpace: kind = .voiceOverSpace
            case .returnKey, .otherKey: kind = .key
            case .other: kind = .other
            }
            return DeliberateDecisionInput(kind: kind, timestamp: item.timestamp,
                                           isRepeat: item.isRepeat, isSynthetic: item.isSynthetic)
        }
        return DeliberateDecisionInput.admits(mapped, shownAt: shownAt, now: now,
                                              voiceOver: voiceOver, minimumAge: minimumAge)
    }

    /// Whether `input` may approve the current confirmation card via keyboard Return/Enter (panel key, empty field).
    static func admitsReturn(_ input: ActionConfirmationInput?, shownAt: TimeInterval, now: TimeInterval,
                             minimumAge: TimeInterval, timeout: TimeInterval) -> Bool {
        guard now >= shownAt,
              now - shownAt >= minimumAge,
              !isExpired(shownAt: shownAt, now: now, timeout: timeout),
              let input,
              input.kind == .returnKey,
              !input.isSynthetic,
              !input.isRepeat else { return false }
        let age = now - input.timestamp
        return age >= 0 && age <= minimumAge && input.timestamp >= shownAt + minimumAge
    }
}

// MARK: - Model

/// One-sentence notice shown in the command bar when a command stopped due to a missing macOS permission
/// or per-app control denial.
struct CommandBarPermissionNotice: Equatable, Sendable {
    enum PrimaryAction: Equatable, Sendable {
        /// Opens System Settings and shows the floating Permission Card.
        case turnOnWithCard
        /// Opens System Settings only (per-app denial on macOS 27.3+: no Permission Card).
        case openSystemSettingsOnly
        /// Relaunches Hyperglide so macOS refreshes cached Screen Recording status.
        case relaunch
    }

    var requirement: PermissionRequirement
    var message: String
    /// True when action buttons are offered; false when reminders for this permission
    /// were snoozed until the end of the day (the command still briefly states why it did not run).
    var showsActions: Bool
    var primaryAction: PrimaryAction = .turnOnWithCard
    var secondaryAction: PrimaryAction? = nil

    var kind: PermissionKind {
        switch requirement {
        case .screenRecording: return .screenRecording
        case .accessibility: return .accessibility
        }
    }

    var primaryButtonTitleKey: String {
        Self.titleKey(for: primaryAction)
    }

    var secondaryButtonTitleKey: String? {
        secondaryAction.map(Self.titleKey(for:))
    }

    private static func titleKey(for action: PrimaryAction) -> String {
        switch action {
        case .turnOnWithCard: return "permission.missing.action.turn_on"
        case .openSystemSettingsOnly: return "permission.action.open_settings"
        case .relaunch: return "permission.missing.action.reopen"
        }
    }
}

/// The confirmation card's buttons, in the order of Tab.
enum ConfirmationButton: CaseIterable, Hashable { case cancel, approve }

/// The skill start consent card's buttons, in the order of Tab (spec v6 §8).
enum SkillStartConsentButton: CaseIterable, Hashable { case cancel, start }

/// Model state for the skill start consent card shown on `.confirming` (classic and hybrid bar).
/// Strictly carries only `SkillPublicSummary` (fixed source type and material count): never skill names,
/// descriptions, targets, arguments, accounts, secrets, or field values (spec v6 §8).
struct SkillStartConsentCard: Equatable {
    let id: UUID
    let summary: SkillPublicSummary
    /// An agent asks. The card only leads to the private review and starts nothing.
    var opensReview = false
    var attemptRefused = false
    var voiceRefusal: String?
    var privateInCapture = false
}

/// State of the local `/` skill suggestion list in the command bar.
/// Only verified skills appear here; selecting or filtering never calls the model.
/// Default highlight is NOT an explicit selection (`selectedIndex == nil`); only arrows, Tab, or click select.
struct SkillSlashListState: Equatable {
    var items: [SkillSlashCandidate] = []
    var selectedIndex: Int? = nil
    var isVisible = false
    var isDismissedByEscape = false
    var notice: String?

    var selectedItem: SkillSlashCandidate? {
        guard isVisible, let selectedIndex, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }
}

/// The handover card's buttons, in the order of Tab.
enum HandoverButton: CaseIterable, Hashable { case stop, untilReset, thisTask }

/// Temporary inline notice shown in the handover card's reserved instruction slot.
enum HandoverCardNotice: Equatable {
    case none
    case chooseOnCard
    case attemptRefused
    case approveByClick
}

/// Visual presentation and button policy for the newest error card.
enum CommandBarErrorKind: Equatable {
    case standard
    /// Plan limit reached with no successor configured: offers "Choose who takes over" (prominent) and "Try again".
    case limitNoSuccessor
    /// Both primary and successor failed: two-line error body with "Settings…" and "Try again" (new connection).
    case bothFailed
    /// Critical action (send/publish/pay/delete/submit) had an unknown outcome: notice icon and NO buttons.
    case unknownCritical(operations: [ConsentOperation], successorName: String)
}

/// State behind the command panel's SwiftUI content. Owned and driven by `CommandPanelController`.
@MainActor
final class CommandPanelModel: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role: Equatable { case user, agent, error, handover }
        var id = UUID()
        let role: Role
        var text: String
        /// A follow-up instruction sent while the task was running.
        var isSteer = false
        /// Local feedback and clips have no corresponding question in the chat.
        var source: CommandBarOutcome?

        var sourceTitle: String {
            if role == .user { return L10n.tr("bar.message.you") }
            if role == .error { return L10n.tr("bar.message.error") }
            if role == .handover { return "" }
            return source == .described ? L10n.tr("bar.message.astra_clip") : "Hyperglide"
        }

        var displayText: String {
            source == .described && text.hasPrefix("Astra: ") ? String(text.dropFirst(7)) : text
        }

        func answers(_ previous: Message?) -> Bool {
            role != .user && role != .handover && source == nil && previous?.role == .user
        }
    }

    @Published var input = "" { didSet { refreshSurface() } }
    @Published var phase: AgentPhase = .idle { didSet { refreshSurface() } }
    @Published var isListening = false {
        didSet {
            if isListening { dismissFinishedRemoteTask() }
            refreshSurface()
        }
    }
    @Published var isPushToTalkSession = false
    @Published var liveTranscript: String?
    @Published var voicePause: Double = 0.7
    /// The conversation: complete messages only (see `shownMessages`).
    @Published private(set) var messages: [Message] = [] { didSet { refreshSurface() } }
    /// The reply the model is still writing. Never part of `messages`, so a reply that is given up halfway
    /// leaves nothing behind; the complete one takes over its place and id.
    @Published private var replyPreview: (message: Message, joinReply: Bool)? {
        didSet {
            if oldValue != nil && replyPreview == nil { onReplyWritingEnded?() }
        }
    }
    @Published var activity: String?
    /// The pending confirmation question, if any.
    @Published var confirmation: String? { didSet { refreshSurface() } }
    /// Safe structured fields built directly from `ConsentSnapshot`, nil for freeform/model questions.
    @Published var confirmationPrompt: ConsentPrompt?
    /// Explicit origin of the active confirmation question (`.model` only for model-initiated `confirm` actions).
    @Published var confirmationSource: ConsentSource = .app
    /// What the approving button says and whether Return may press it.
    @Published var confirmationAnswer = ConsentAnswer.plain
    /// The card's button the keyboard is on; nil while it is in the field. Tab moves it whatever macOS's keyboard navigation
    /// setting says, so it is the bar's own, not the system's focus.
    @Published var confirmationFocus: ConfirmationButton?
    /// Identity of the active confirmation card: an answer for an older or withdrawn card is ignored.
    @Published var confirmationID: UUID?
    /// The last approval attempt on the confirmation card was not conscious human input: the card stays and says so.
    @Published var confirmationAttemptRefused = false
    /// The confirmation card is actively shielded from screen capture while streaming/presentation mode is on.
    @Published var confirmationPrivateInCapture = false
    /// The panel has keyboard focus, so Return / Escape reach it (the confirm card shows those keys only then).
    @Published var panelIsKey = false {
        didSet {
            if !panelIsKey, confirmationFocus != nil { confirmationFocus = nil }
            if !panelIsKey, handoverFocus != nil { handoverFocus = nil }
            if !panelIsKey, skillStartFocus != nil { skillStartFocus = nil }
            refreshSurface()
        }
    }
    @Published var metrics: TurnMetrics?
    @Published var setupHint: String?
    @Published var setupHintActionTitle: String?
    /// Localization key of what the action does, for VoiceOver; translated where it is shown.
    @Published var setupHintActionHintKey: String?
    var onSetupHintAction: (() -> Void)?
    /// Missing macOS permission notice shown in the bar without opening Settings automatically.
    @Published var permissionNotice: CommandBarPermissionNotice? { didSet { refreshSurface() } }
    var onPermissionPrimaryAction: (CommandBarPermissionNotice) -> Void = { _ in }
    var onPermissionSecondaryAction: (CommandBarPermissionNotice) -> Void = { _ in }
    var onPermissionNotNow: (PermissionRequirement) -> Void = { _ in }
    @Published var modelID: String
    /// The model picked from a bar that is still being checked (mirrors `AppSettings.checkingModelID`); nil
    /// otherwise. Meanwhile nothing is sent, Try Again waits and the pill keeps the previous model.
    @Published var checkingModelID: String?

    /// The pointer has rested on the bar (minimize X shows in the glyph column).
    @Published var isHovered = false
    /// Words just committed by voice while idle, shown dimmed until the task picks them up.
    @Published var settlingTranscript: String? { didSet { refreshSurface() } }
    /// How the last task ended (Finished state); nil once it collapses.
    @Published var outcome: CommandBarOutcome? { didSet { refreshSurface() } }
    /// The Astra clip in progress, if any (its own row, never the microphone's).
    @Published var clipStatus: CommandBarClipStatus? {
        didSet {
            if clipStatus != nil { dismissFinishedRemoteTask() }
            refreshSurface()
        }
    }
    @Published var anchor: CommandBarAnchor = .center
    @Published var taskDragged = false
    /// One Escape was pressed while busy; a second within 1 s stops.
    @Published var escapeArmed = false
    /// The newest error was dismissed (typing, Try Again, Esc).
    @Published var errorDismissed = false { didSet { refreshSurface() } }
    @Published var taskStartedAt: Date?
    @Published var hotKeyName = ""
    @Published var pushToTalk = true
    @Published var hybridBar = false
    @Published var historyExpanded = false
    /// Brief confirmation shown in the bar after starting a new thread (never added to `messages`).
    @Published var newThreadNotice = false
    struct RemoteTask: Equatable {
        let app: String
        var state: AgentTaskState

        var title: String {
            switch state {
            case .running: L10n.format("task.bar.app", app)
            case .done: L10n.tr("task.orb.done")
            case .yourTurn: L10n.format("task.orb.your_turn", app)
            case .interrupted: L10n.tr("task.orb.interrupted")
            case .error: L10n.tr("task.orb.error")
            }
        }
    }

    @Published var remoteTask: RemoteTask? { didSet { refreshSurface() } }
    /// Remote access while it is on.
    @Published var remoteAccess: RemoteAccess.Status?
    var onTurnOffAccess: () -> Void = {}
    /// At the bottom, whatever else the bar shows. Only the wave of a held shortcut has no room for it, and the orb keeps it then.
    var showsAccess: Bool { remoteAccess != nil && !(isPushToTalkSession && voiceSize != nil) }
    /// How high the bar may be, without the row with remote access.
    var maxCardHeight: CGFloat {
        get { heightLimit - (showsAccess ? CommandBarAccessRow.height : 0) }
        set { if heightLimit != newValue { heightLimit = newValue } }
    }
    @Published private var heightLimit: CGFloat = .greatestFiniteMagnitude
    /// Scale for the show / hide animation.
    @Published var presentScale: CGFloat = 1
    /// The bar is on screen: looping animations (the acting arc, breathing ember, dots) only run then.
    @Published var isOnScreen = false
    /// The bar is never wider than the screen allows (visible width minus margins).
    @Published var maxWidth: CGFloat = .greatestFiniteMagnitude
    @Published private(set) var surface: CommandBarSurface = .resting

    // MARK: Apple Speech consent (R6)

    /// The card asking whether the voice may go to Apple Speech, before the first attempt that could send it off this
    /// Mac (or when the user asked again after declining). It takes the confirmation's place (the `.confirming`
    /// surface), one card at a time. Each request has its own id: an answer with another one is late.
    @Published var appleSpeechRequestID: UUID? { didSet { refreshSurface() } }
    /// The last press on one of the card's buttons was not a deliberate click or key: the card stays and may say so.
    @Published var appleSpeechAttemptRefused = false
    /// Voice attempt while Apple Speech card is open ("Zatwierdź kliknięciem" / "Approve with a click").
    @Published var appleSpeechVoiceRefusal: String?
    /// The card's three buttons only, with the card's `appleSpeechRequestID`. Never Return, never `onConfirm`.
    var onAppleSpeechAnswer: (UUID, AppleSpeechChoice) -> Void = { _, _ in }

    /// Voice attempt while an action confirmation card is open ("Zatwierdź kliknięciem" / "Approve with a click").
    @Published var confirmationVoiceRefusal: String?

    /// First-enable standby consent card (C1). Never persisted; microphone opens only after "Turn on".
    @Published var standbyConsentCard: StandbyConsentCard? { didSet { refreshSurface() } }
    var onStandbyConsentAnswer: (UUID, StandbyConsentChoice) -> Void = { _, _ in }

    // MARK: Skill start card (§8) and local `/` slash list (Preview 11, ticket 14)

    /// Public skill start consent card shown on `.confirming` (classic and hybrid bar).
    /// Hidden from capture by default; when capture of questions is allowed it shows only fixed action name,
    /// source type and material count — never names, arguments, secrets or field values.
    @Published var skillStartCard: SkillStartConsentCard? { didSet { refreshSurface() } }
    @Published var skillStartFocus: SkillStartConsentButton?
    var onSkillStartAnswer: (UUID, Bool) -> Void = { _, _ in }

    /// Local `/` filtered list of verified skills. Always hidden from capture (`sharingType = .none`).
    @Published var skillSlash = SkillSlashListState() { didSet { refreshSurface() } }
    var onSkillSlashSelect: (SkillSlashCandidate) -> Void = { _ in }
    var onSkillSlashMove: (Int) -> Bool = { _ in false }
    var onSkillSlashTab: () -> Bool = { false }
    var isShowingSkillSlash: Bool { skillSlash.isVisible && surface != .confirming }

    // MARK: Plan-limit handover (Preview 10)

    /// Active handover card offer (`.confirming` surface, no text field, Return never approves).
    @Published var handoverOffer: HandoverOffer? { didSet { refreshSurface() } }
    @Published var handoverRequestID: UUID? { didSet { refreshSurface() } }
    @Published var handoverNotice: HandoverCardNotice = .none
    @Published var handoverFocus: HandoverButton?
    /// Displayed countdown bucket (60, 50, 40, 30, 20, 10, or 0 for "under 10 s").
    @Published var handoverCountdownBucket: Int = 60
    @Published var handoverPrivateInCapture = false
    @Published var handoverShownAtDate: Date = Date()
    /// Active substitution shown in the bar footer and orb model card.
    @Published var activeSubstitution: HandoverSubstitution?
    /// Specific headline shown when a handover card was declined or timed out.
    @Published var stoppedHeadlineOverride: String?
    /// Presentation kind of the newest error message (no-successor button, both failed, or unknown critical outcome).
    @Published var errorKind: CommandBarErrorKind = .standard
    var onHandoverAnswer: (UUID, HandoverChoice) -> Void = { _, _ in }

    /// A stop was requested during the current task (it ends as Stopped, not Done).
    var stopRequested = false
    /// The bar appeared by itself while minimized; it hides again when Finished collapses.
    var autoShown = false

    /// Callbacks wired by the controller (all invoked on the main actor).
    var onReturn: () -> Void = {}
    var onEscape: () -> Void = {}
    var onStop: () -> Void = {}
    var onToggleVoice: () -> Void = {}
    var onNewConversation: () -> Void = {}
    var onOpenNotes: () -> Void = {}
    var onSettings: () -> Void = {}
    var onOpenAISetup: () -> Void = {}
    var onOpenAISetupTarget: (SettingsAITarget) -> Void = { _ in }
    var onSelectModel: (String) -> Void = { _ in }
    /// Gives up the model being checked (`checkingModelID`): the previous model and the draft stay.
    var onCancelModelSelection: () -> Void = {}
    var onSelectEffort: (String) -> Void = { _ in }
    var onConfirm: (Bool) -> Void = { _ in }
    /// The confirmation card's buttons, bound to the rendered `confirmationID`.
    var onConfirmAnswer: (UUID, Bool) -> Void = { _, _ in }
    var onRetry: () -> Void = {}
    var onContentHeightChange: (CGFloat) -> Void = { _ in }
    var onMinimize: () -> Void = {}
    var onRowClicked: () -> Void = {}
    var onDragStarted: () -> Void = {}
    var onDragEnded: () -> Void = {}
    var onTextEdited: () -> Void = {}
    var onFieldCreated: () -> Void = {}
    var onCancelClip: () -> Void = {}
    /// Called once when a streamed reply preview ends (committed, dropped or cleared).
    var onReplyWritingEnded: (() -> Void)?

    /// The live text field, so the controller can focus it.
    weak var textField: NSTextField?

    /// Older messages are dropped beyond this to keep the view cheap.
    private static let messageLimit = 200

    init(modelID: String) {
        self.modelID = modelID
    }

    func append(_ role: Message.Role, _ text: String, isSteer: Bool = false, joinReply: Bool = false, source: CommandBarOutcome? = nil) {
        // Cleared after the message is in, so the reply never blinks.
        defer { if role == .agent, replyPreview != nil { replyPreview = nil } }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if role == .error || source != nil { dismissFinishedRemoteTask() }
        var message = Message(role: role, text: trimmed, isSteer: isSteer, source: source)
        if role == .agent, let replyPreview { message.id = replyPreview.message.id }
        guard !Self.join(message, to: &messages, joinReply: joinReply) else { return }
        messages.append(message)
        if messages.count > Self.messageLimit {
            messages.removeFirst(messages.count - Self.messageLimit)
        }
        if role == .error { errorDismissed = false }
    }

    /// Appends a "Continuing with: <successor>" divider line to the conversation history.
    func appendHandoverLine(successorName: String) {
        let trimmed = successorName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if messages.last?.role == .handover && messages.last?.text == trimmed { return }
        messages.append(Message(role: .handover, text: trimmed))
        if messages.count > Self.messageLimit {
            messages.removeFirst(messages.count - Self.messageLimit)
        }
    }

    /// Formatted substitution text for the bar and orb model card, or nil once expired or inactive.
    func substitutionText(now: Date = Date()) -> String? {
        guard let activeSubstitution else { return nil }
        if activeSubstitution.scope == .untilReset,
           now >= activeSubstitution.resetsAt.addingTimeInterval(AgentHandoverStore.returnBufferInterval) {
            return nil
        }
        return HandoverLimitFormatting.substitutionText(activeSubstitution, now: now, language: L10n.currentLanguage)
    }

    /// Adds a reply to the one right before it, when a task says several things in a row.
    private static func join(_ message: Message, to messages: inout [Message], joinReply: Bool) -> Bool {
        guard joinReply, message.role == .agent, messages.last?.role == .agent else { return false }
        messages[messages.count - 1].text += "\n\n" + message.text
        return true
    }

    /// Shows the text so far of a reply that is still being written; nil takes it away again.
    func showReplyPreview(_ text: String?, joinReply: Bool) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            if replyPreview != nil { replyPreview = nil }
            return
        }
        var message = replyPreview?.message ?? Message(role: .agent, text: "")
        message.text = trimmed
        replyPreview = (message, joinReply)
    }

    var isWritingReply: Bool { replyPreview != nil }

    /// The conversation as the bar shows it: with the reply being written, laid out as it will be once complete.
    var shownMessages: [Message] {
        guard let replyPreview else { return messages }
        var shown = messages
        if !Self.join(replyPreview.message, to: &shown, joinReply: replyPreview.joinReply) { shown.append(replyPreview.message) }
        return shown
    }

    func dismissFinishedRemoteTask() {
        guard remoteTask != nil, !phase.isBusy else { return }
        resetConversation(instruction: nil)
        outcome = nil
    }

    func resetConversation(instruction: String?) {
        // Losing the connection clears the words before the loop reports whose task failed.
        if !phase.isBusy { remoteTask = nil }
        historyExpanded = false
        replyPreview = nil
        messages.removeAll()
        CommandPanelCommandText.clearCache()
        if let instruction { append(.user, instruction) }
    }

    /// The model menu: Claude Code, then each usable API provider (rebuilt by the controller when a
    /// key, base URL or the model changes).
    @Published var modelSections: [ModelMenuSection] = []
    /// The selected model's reasoning levels (`AppSettings.effortOptions`); empty = no level picker.
    @Published var effortOptions: [String] = []
    /// The selected model's level (`AppSettings.selectedEffort`).
    @Published var effort = ""
    @Published var showsEffortDial = false

    /// The composer's toolbar (model, level, microphone, send) shows under the field.
    var showsComposerToolbar: Bool {
        CommandBarComposer.showsToolbar(surface: surface, panelIsKey: panelIsKey, listening: isListening,
                                        busy: phase.isBusy)
    }

    /// Return or the send button would send something.
    var canSend: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var latencyText: String? {
        guard let metrics else { return nil }
        func seconds(_ ms: Int) -> String { L10n.format("bar.seconds_short", String(format: "%.1f", Double(ms) / 1000)) }
        if let ms = metrics.firstActionMs { return L10n.format("bar.latency.first_action", seconds(ms)) }
        if let ms = metrics.firstTokenMs { return L10n.format("bar.latency.first_token", seconds(ms)) }
        if let ms = metrics.turnMs { return L10n.format("bar.latency.turn", seconds(ms)) }
        return nil
    }

    /// The error message that ended the current task (set when the phase turns to `.error`). Other errors,
    /// shown while idle (voice, shortcut), get no Try Again.
    var taskErrorID: UUID?

    /// The instruction to run again from the error card: the task's instruction, while the task has just
    /// ended with an error that is still the newest message. Nil otherwise. (Steers sent during the task
    /// are not included: Try Again repeats the original instruction.)
    var retryInstruction: String? {
        guard remoteTask == nil, case .error = phase, let last = messages.last, last.role == .error, last.id == taskErrorID else { return nil }
        return messages.last(where: { $0.role == .user && !$0.isSteer })?.text
    }

    /// A new request must never appear to have the previous request's answer.
    var latestReply: Message? { shownMessages.last.flatMap { $0.role == .agent ? $0 : nil } }

    var voiceReply: Message? {
        if hybridBar && surface == .listening && isPushToTalkSession { return nil }
        if !errorDismissed, let error = newestError { return error }
        // A fresh hold starts small. Resuming a conversation brings its last answer back.
        if outcome != nil || (isListening && !isPushToTalkSession) { return latestReply }
        return nil
    }

    var pauseText: String {
        let locale = Locale(identifier: L10n.currentLanguage == .polish ? "pl_PL" : "en_US")
        return L10n.format("bar.seconds_short", voicePause.formatted(.number.locale(locale).precision(.fractionLength(0...2))))
    }

    /// The newest message when it is an error (the Error surface shows it).
    var newestError: Message? { shownMessages.last.flatMap { $0.role == .error ? $0 : nil } }

    /// The activity without element ids: `Click #12 “Send”` reads `Click “Send”`.
    var displayActivity: String? {
        guard let activity = activity?.trimmingCharacters(in: .whitespacesAndNewlines), !activity.isEmpty else { return nil }
        return Self.strippingElementIDs(activity)
    }

    static func strippingElementIDs(_ text: String) -> String {
        text.replacingOccurrences(of: #"#\d+\s*(?=“)"#, with: "", options: .regularExpression)
    }

    /// The row's headline and whether it is emphasized (primary, medium) or quiet (secondary, regular).
    var headline: (text: String, emphasized: Bool) {
        switch surface {
        case .confirming:
            return (L10n.tr("bar.headline.confirm"), true)
        case .error:
            if let remoteTask, remoteTask.state == .error { return (remoteTask.title, true) }
            if case let .unknownCritical(operations, _) = errorKind {
                return (HandoverLimitFormatting.unknownCriticalHeadline(for: operations, language: L10n.currentLanguage), true)
            }
            return (L10n.tr(newestError?.id == taskErrorID && taskErrorID != nil ? "bar.headline.error_task" : "bar.headline.error_attention"), true)
        case .finished:
            if let remoteTask {
                if remoteTask.state == .done, let question = messages.last(where: { $0.role == .user }) { return (question.text, false) }
                return (remoteTask.title, true)
            }
            switch outcome {
            case .stopped: return (stoppedHeadlineOverride ?? L10n.tr("bar.headline.stopped"), true)
            case .described: return (L10n.tr("bar.message.astra_clip"), true)
            case .local: return (Brand.name, true)
            default: return (latestReply == nil ? L10n.tr("bar.headline.done") : "Hyperglide", true)
            }
        case .clip:
            return (clipStatus?.title ?? "Astra", true)
        default:
            if phase == .paused { return (L10n.tr("bar.headline.paused"), false) }
            if let activity = displayActivity { return (activity, true) }
            return (L10n.tr(phase == .starting ? "bar.headline.starting" : "bar.headline.thinking"), false)
        }
    }

    /// Keep all task, permission, error and clip controls on their existing surfaces.
    var usesHybridCard: Bool {
        guard hybridBar else { return false }
        if permissionNotice != nil { return false }
        if let remoteTask, surface == .finished, remoteTask.state != .done { return false }
        switch surface {
        case .typing: return setupHint == nil
        case .finished, .conversation: return latestReply != nil && outcome != .stopped
        case .listening, .transcribing: return !isPushToTalkSession && newestError == nil
        default: return false
        }
    }

    var compactTask: Bool { remoteTask == nil && hybridBar && surface == .working && latestReply == nil }

    /// Parking a task must never change where the user placed the conversation.
    var displayAnchor: CommandBarAnchor { compactTask && !taskDragged ? .trailing : anchor }

    var taskLabel: String {
        if escapeArmed { return L10n.tr("bar.task_label.escape_armed") }
        if phase == .paused { return L10n.tr("bar.task_label.paused") }
        if let displayActivity { return displayActivity }
        switch phase {
        case .starting: return L10n.tr("bar.task_label.starting")
        case .thinking: return L10n.tr("bar.task_label.thinking")
        default: return L10n.tr("bar.task_label.working")
        }
    }

    var latestQuestion: Message? {
        let previous = shownMessages.dropLast().last
        return latestReply?.answers(previous) == true ? previous : nil
    }

    var showsHistory: Bool {
        if usesHybridCard { return historyExpanded && latestReply != nil }
        return surface == .conversation || (surface == .steering && panelIsKey && shownMessages.count > 1)
    }

    /// Whether anything shows below the rows.
    var sheetIsVisible: Bool {
        if usesHybridCard {
            return latestReply != nil
                || (setupHint != nil && !phase.isBusy && !isListening && confirmation == nil && clipStatus == nil)
        }
        switch surface {
        case .resting, .clip: return false
        case .listening, .transcribing: return voiceReply != nil
        case .typing: return permissionNotice != nil || setupHint != nil
        case .working: return latestReply != nil
        case .finished: return latestReply != nil || permissionNotice != nil || setupHint != nil
        case .steering: return showsHistory || latestReply != nil
        case .confirming, .conversation: return true
        case .error: return newestError != nil
        }
    }

    /// Kept for snapshot printing.
    var hasDetails: Bool { sheetIsVisible }

    var voiceSize: CGSize? {
        guard surface == .listening, !usesHybridCard else { return nil }
        if !isPushToTalkSession { return GlyphDictationView.size }
        return CGSize(width: voiceReply == nil ? VoicePill.size.width : GlyphDictationView.size.width,
                      height: VoicePill.size.height)
    }

    var width: CGFloat {
        if compactTask { return min(288, maxWidth) }
        let width = usesHybridCard ? 474 : (voiceSize?.width ?? surface.width)
        return min(showsAccess ? max(width, CommandBarAccessRow.leastWidth) : width, maxWidth)
    }

    private func refreshSurface() {
        let canSteer = remoteTask == nil || !phase.isBusy
        let next = CommandBarSurface.resolve(.init(
            confirming: confirmation != nil || appleSpeechRequestID != nil || standbyConsentCard != nil
                || skillStartCard != nil || handoverOffer != nil,
            listening: isListening,
            settling: settlingTranscript != nil,
            busy: phase.isBusy,
            panelIsKey: panelIsKey && canSteer,
            hasInput: !input.isEmpty && canSteer,
            newestIsError: messages.last?.role == .error,
            errorDismissed: errorDismissed,
            messageCount: messages.count,
            hasOutcome: outcome != nil,
            clip: clipStatus != nil,
            hasStandaloneReply: messages.count == 1 && latestReply != nil,
            hasPermissionNotice: permissionNotice != nil))
        guard next != surface else { return }
        surface = next
        // A disappearing toolbar can outlive its replacement during a resize.
        if showsEffortDial && !showsComposerToolbar && !(usesHybridCard && (next == .finished || next == .listening)) {
            showsEffortDial = false
        }
        if historyExpanded && !usesHybridCard { historyExpanded = false }
    }
}

/// The typing composer: a field over a toolbar with the model and reasoning pills, the microphone and send.
enum CommandBarComposer {
    static let toolbarHeight: CGFloat = 36

    /// The toolbar shows while the user can type a new task (typing, conversation, an error being answered)
    /// and nothing is running or listening: recording and working keep the bar a single compact row.
    static func showsToolbar(surface: CommandBarSurface, panelIsKey: Bool, listening: Bool, busy: Bool) -> Bool {
        guard !listening, !busy else { return false }
        switch surface {
        case .typing, .conversation: return true
        case .error: return panelIsKey
        default: return false
        }
    }

    /// The model pill's text: the model's own name ("Sonnet 5.5", "GPT-6.3 Astra"), without a trailing
    /// "-free" / ":free" (the menu and tooltip still say it is free).
    static func modelLabel(for id: String) -> String {
        var name = ModelChoice.displayName(for: id)
        for suffix in ["-free", ":free"] where name.count > suffix.count && name.lowercased().hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        return name
    }

    /// A menu row: the model's name, with Claude Code's speed hint ("Sonnet 5.5 · Balanced"); API models
    /// without a known name keep their full id, so two vendors' models never read the same.
    static func menuTitle(for choice: ModelChoice) -> String {
        if let tier = choice.tier { return "\(choice.displayName) · \(tier)" }
        return CodexReasoningCatalog.prettyName(model: ModelChoice.apiModel(for: choice.id)) ?? choice.menuTitle
    }

    /// An SF Symbol for the model's family (generic shapes, no logos).
    static func symbol(for id: String) -> String {
        if id == AppSettings.unselectedModelID { return "cpu" }
        guard let preset = ModelChoice.apiPreset(for: id) else { return "sparkle" }
        switch preset.backend {
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .openCode: return "curlybraces"
        default: return preset.isLocal ? "desktopcomputer" : "cloud"
        }
    }
}

/// Microphone level for the waveform, kept separate so ~20 Hz updates only redraw the waveform.
@MainActor
final class CommandPanelVoiceMeter: ObservableObject {
    @Published private(set) var level: CGFloat = 0
    /// Smoothed levels, newest first (one per bar distance from the center).
    @Published private(set) var history: [CGFloat] = Array(repeating: 0, count: CommandBarWaveform.historyLength)

    func update(_ raw: Float) {
        let clamped = CGFloat(min(max(raw, 0), 1))
        // Rise fast, fall a little slower, so the bars read as speech rather than flicker.
        let next = clamped > level ? clamped : level * 0.55 + clamped * 0.45
        if abs(next - level) > 0.01 || (next == 0 && level != 0) { level = next }
        var shifted = history
        shifted.insert(next, at: 0)
        shifted.removeLast(shifted.count - CommandBarWaveform.historyLength)
        if shifted != history { history = shifted }
    }

    func reset() {
        if level != 0 { level = 0 }
        if history.contains(where: { $0 != 0 }) {
            history = Array(repeating: 0, count: CommandBarWaveform.historyLength)
        }
    }
}

/// Where the pointer is over the bar (in the root's coordinate space), from the hosting view's own
/// tracking: the panel is rarely key and Glide rarely active, so SwiftUI hover alone misses it.
/// Separate from the model so pointer moves only redraw the controls that read it.
@MainActor
final class CommandBarPointer: ObservableObject {
    nonisolated static let space = "commandBar"
    @Published var location: CGPoint?
}

// MARK: - Command-like text

/// Splits text into plain and command-like runs: anything in backticks, plus a few known
/// Claude Code / npm commands, so they can be shown in selectable monospace.
enum CommandPanelCommandText {
    static let cacheLimit = 200

    private struct CacheKey: Hashable {
        let text: String
        let baseSize: CGFloat
    }

    private struct Cache {
        var entries: [CacheKey: AttributedString] = [:]
        var order: [CacheKey] = []

        mutating func get(_ key: CacheKey) -> AttributedString? {
            entries[key]
        }

        mutating func set(_ value: AttributedString, for key: CacheKey) {
            if entries[key] != nil {
                entries[key] = value
                return
            }
            if entries.count >= cacheLimit, !order.isEmpty {
                let oldest = order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            entries[key] = value
            order.append(key)
        }

        mutating func clear() {
            entries.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
        }
    }

    private static let commandPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bclaude (?:auth (?:login|logout|status)|login|logout|update|doctor|setup-token)\b|\bnpm (?:install|i) -g @anthropic-ai/claude-code\b"#)
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache = Cache()

    /// Parses backticks and known commands into selectable monospace runs.
    /// Pass `cached: true` only for finished text (never streaming chunks); cleared by `resetConversation`.
    static func attributed(_ text: String, baseSize: CGFloat, cached: Bool = false) -> AttributedString {
        guard cached else { return build(text, baseSize: baseSize) }
        let key = CacheKey(text: text, baseSize: baseSize)
        if let hit = cacheLock.withLock({ cache.get(key) }) { return hit }
        let built = build(text, baseSize: baseSize)
        cacheLock.withLock { cache.set(built, for: key) }
        return built
    }

    static func clearCache() {
        cacheLock.withLock { cache.clear() }
    }

    static var cachedCountForTesting: Int {
        cacheLock.withLock { cache.entries.count }
    }

    private static func build(_ text: String, baseSize: CGFloat) -> AttributedString {
        var result = AttributedString()
        for (index, part) in text.components(separatedBy: "`").enumerated() {
            if index % 2 == 1 {
                result += code(part, size: baseSize)
            } else {
                result += highlightingKnownCommands(in: part, size: baseSize)
            }
        }
        return result
    }

    private static func highlightingKnownCommands(in text: String, size: CGFloat) -> AttributedString {
        guard let regex = commandPattern else { return AttributedString(text) }
        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                result += AttributedString(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            result += code(ns.substring(with: match.range), size: size)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length { result += AttributedString(ns.substring(from: cursor)) }
        return result
    }

    private static func code(_ text: String, size: CGFloat) -> AttributedString {
        var run = AttributedString(text)
        run.font = .system(size: size - 0.5, design: .monospaced)
        run.backgroundColor = Color.primary.opacity(0.08)
        return run
    }
}
