import AppKit
import Combine
import SwiftUI
import GlideCore

/// Outcome of the public skill start consent card shown on the command bar (spec v6 §8).
enum SkillStartCardOutcome: Equatable {
    case approved
    case declined
    case expired
    case busy
}

/// The floating command bar: a non-activating panel that takes typing without making
/// Glide the active app, so the user's frontmost app stays frontmost. Also the agent
/// loop's `AgentUI`.
@MainActor
final class CommandPanelController: PanelPresenting {
    weak var delegate: PanelDelegate?

    /// Internal so tests can check what the bar shows; only the controller changes it.
    let model: CommandPanelModel
    /// Where the bar reads and writes the reasoning level (the model goes through the delegate).
    private let settings: AppSettings
    private let defaults: UserDefaults
    private let studioMode: GlideStudioMode
    private let keys: APIKeyStore
    /// Codex's account as the menu and the connection read it (local state only: never a request).
    private let codexAccounts: CodexAccountTracker
    let meter = CommandPanelVoiceMeter()
    private let pointer = CommandBarPointer()
    private let panel: CommandPanelWindow
    private let host: CommandPanelHostingView
    private var subscriptions: Set<AnyCancellable> = []
    /// `--panel-snapshot` (and tests): never read or write the saved anchor, never visible on the desktop,
    /// never takes the keyboard.
    private let isSnapshotMode: Bool

    /// Content height reported by SwiftUI; the panel's top edge stays put as it changes.
    private var contentHeight: CGFloat = CommandPanelView.restingSize.height
    private var layoutScheduled = false
    private var shrinkTask: Task<Void, Never>?
    /// The screen the bar is laid out on while visible (picked by show() and by a drag).
    private var layoutScreen: NSScreen?
    /// The panel is fading out; it is ordered out when the fade ends unless shown again.
    private var isHiding = false
    private var presentationGeneration = 0
    /// Suppresses intermediate `model.$surface` capture changes while a transition enforces strict ordering.
    private var isTransitioningCaptureContent = false
    /// Invalidates deferred `.none -> .readOnly` reveals if content, visibility, or consent changes before commit.
    private var captureRevealGeneration = 0
    /// Cancellation handle for the currently scheduled `.none -> .readOnly` reveal, if any.
    private var pendingCaptureRevealCancel: (() -> Void)?
    /// When a decision card last went away (`uptime`): its rows may still be fading in a bar hidden and shown right after.
    private var decisionClearedUptime: TimeInterval?
    /// Tracks active IME marked-text composition in the field editor so B2 hides before marked text draws.
    private var isComposingFieldText = false
    /// The user is dragging the bar (a synchronous drag loop): layout waits so the bar isn't yanked back.
    private var isDragging = false

    private var confirmContinuation: CheckedContinuation<Bool, Never>?
    private var confirmToken: UUID?
    private var wasKeyBeforeConfirm = false
    private var confirmShownUptime: TimeInterval?
    private var confirmTimeoutTask: Task<Void, Never>?
    private var escapeArming = CommandBarEscapeArming()
    private var escapeDisarmTask: Task<Void, Never>?
    /// Ends the click-through that lets the agent's clicks reach the app under the panel.
    private var clickThroughTask: Task<Void, Never>?
    /// Hover is ignored until then (the agent's pointer is moving).
    private var hoverSuppressedUntil: TimeInterval = 0

    private var pendingActivity: String?
    private var activityTask: Task<Void, Never>?
    private var lastActivityUptime: TimeInterval = 0
    private var collapseTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var newThreadNoticeTask: Task<Void, Never>?
    /// Set when a submitted prompt is blocked and preserved while opening AI setup, so `handleReturn`
    /// does not immediately yield focus back to the previous app.
    private var skipNextReturnResign = false
    /// Words put back into an empty field because a connection that is gone never got them (`instructionNotSent`),
    /// until the user edits the field: they belong to that connection, so the next change of connection takes them
    /// away again. Words kept for AI setup (`preserveDraftIfEmpty`) and the user's own drafts never are.
    private var restoredForPreviousConnection: String?
    /// The connection (provider, server, key and account revisions; never a secret) those words were put back under: if
    /// it changes again before they are edited, Return doesn't send them to it.
    private var restoredConnection: ConnectionIdentity?

    /// When the card asking about Apple Speech came up (`uptime`), while it is up.
    private var appleSpeechShownUptime: TimeInterval?
    private var standbyConsentShownUptime: TimeInterval?
    private var standbyConsentTimeoutTask: Task<Void, Never>?
    private var standbyConsentCallbacks: (onTurnOn: () -> Void, onDownload: () -> Void, onCancel: (Bool) -> Void)?
    /// Active public skill start consent card on the command bar (spec v6 §8).
    private var skillStartContinuation: CheckedContinuation<SkillStartCardOutcome, Never>?
    private var skillStartToken: UUID?
    private var skillStartShownUptime: TimeInterval?
    private var skillStartTimeoutTask: Task<Void, Never>?
    private var wasKeyBeforeSkillStart = false
    /// Verified skill candidates loaded for the local `/` filter in the bar.
    private var loadedSkillCandidates: [SkillSlashCandidate] = []
    private var skillLoadGeneration = 0
    private var skillLoadTask: Task<Void, Never>?
    private(set) var skillLaunchGeneration = 0
    private(set) var isVerifyingSkill = false

    func cancelSkillLaunch() {
        skillLaunchGeneration &+= 1
        isVerifyingSkill = false
    }

    func beginSkillLaunch() -> Int {
        cancelSkillLaunch()
        isVerifyingSkill = true
        return skillLaunchGeneration
    }

    func finishSkillLaunch(_ generation: Int) {
        if generation == skillLaunchGeneration { isVerifyingSkill = false }
    }
    /// Whether the skill launcher/review pipeline is configured (false in production until real readers exist).
    var isSkillLauncherEnabled: @MainActor () -> Bool = { false }
    /// Loads verified skills for the local `/` dropdown. Never triggers a model call.
    var skillCandidatesProvider: @MainActor () async -> [SkillSlashCandidate]? = { nil }
    /// Intercepts slash Enter and row click through `SkillCommandGate` while a skill works or waits for a decision.
    var skillInputGate: @MainActor (_ input: String, _ source: InputSource) -> SkillCommandGate.Answer = { _, _ in .pass }
    /// Opens the single private review path when the user picks a verified skill from `/` or presses Enter on one.
    /// Returns true if the review opened (so the bar may clear the input); false keeps the input intact.
    var onSkillSelectedFromSlash: (@MainActor (_ candidate: SkillSlashCandidate, _ args: String, _ rawInput: String, _ isStillCurrent: @escaping @MainActor () -> Bool) async -> Bool)?
    /// Monotonic counter incremented every time any question card is shown or hidden.
    /// Captured at standby utterance start so a question appearing and disappearing mid-utterance
    /// still invalidates the transcript even when both start and end tokens are nil.
    private(set) var questionChangeCounter: UInt64 = 0
    /// Active handover card continuation and timing guards (0.4 s from show AND 0.4 s from becoming ready).
    private var handoverContinuation: CheckedContinuation<HandoverChoice, Never>?
    private var handoverToken: UUID? {
        didSet { if handoverToken != oldValue { onHandoverCardChange(handoverToken) } }
    }
    /// The plan-limit card opened (its identifier) or closed (nil).
    var onHandoverCardChange: (UUID?) -> Void = { _ in }
    /// The limit is over: nobody stands in anymore.
    var onSubstitutionExpired: () -> Void = {}
    private var wasKeyBeforeHandover = false
    private var handoverShownUptime: TimeInterval?
    private var handoverReadyUptime: TimeInterval?
    private var handoverCountdownTask: Task<Void, Never>?
    private var handoverTimeoutSeconds: TimeInterval = 60
    /// Single timer clearing `model.activeSubstitution` once `resetsAt + 1 min` passes (no polling).
    private var substitutionExpiryTask: Task<Void, Never>?
    private var pendingHandoverErrorKind: CommandBarErrorKind?
    private var pendingBothFailedInfo: (primaryReason: String, successorReason: String,
                                        limitedProvider: LimitedProvider?, resetsAt: Date?,
                                        resetDateIsTrusted: Bool)?
    private var pendingHandoverDecline: (successorName: String, reason: HandoverDeclineReason)?
    private var suppressAutoShowForHandoverDecline = false
    /// Posts VoiceOver announcements for end-of-task handover outcomes. Tests replace it.
    var postAnnouncement: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    /// Wall clock for substitution expiry and card date formatting. Tests replace it.
    var nowDate: @MainActor () -> Date = { Date() }
    /// Sleeps for handover countdown bucket transitions. Tests replace it.
    var sleepForHandoverCountdown: @MainActor (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }
    /// "Użyj tylko modelu na Macu" on the Apple Speech card, after `.denied` was saved. The app sets up the on-Mac
    /// push-to-talk or opens the voice settings; it never downloads by itself, listens or runs anything again.
    var onUseLocalSpeech: () -> Void = {}
    /// The bar is about to take the keyboard from the app in front (the shortcut, a click in the visible bar): the last
    /// moment to see where the user worked. Not called while the bar already has it.
    var onWillTakeKeyboard: () -> Void = {}
    /// The keyboard went back to the app in front, or a click in the bar didn't take it after all.
    var onLostKeyboard: () -> Void = {}
    /// `onWillTakeKeyboard` was called for the keyboard the bar has or is about to get.
    private var toldAboutKeyboard = false
    private var keyboardCheck: Task<Void, Never>?
    /// Where the orb stands, while it is on: the bar opens under it instead of covering it.
    var orbFrame: () -> CGRect? = { nil }
    /// The orb's bubble shows an answer that comes while the bar is hidden, so the bar doesn't come back with it.
    var showsReplyElsewhere: () -> Bool = { false }
    /// What was said is taken off the screen: a new conversation, or another account or server.
    var onConversationCleared: () -> Void = {}
    /// The bar appeared, went away or changed its place or size.
    var onBarChanged: () -> Void = {}
    /// A task or local command stopped because a macOS permission is missing or an app refused control.
    var onMissingPermission: ((_ requirement: PermissionRequirement, _ instruction: String?) -> Void)?
    /// User clicked the primary button ("Turn on", "Open System Settings", or "Reopen") on the bar's notice.
    var onPermissionPrimaryAction: ((CommandBarPermissionNotice) -> Void)?
    /// User clicked the secondary button (e.g. "Turn on" alongside "Reopen") on the bar's notice.
    var onPermissionSecondaryAction: ((CommandBarPermissionNotice) -> Void)?
    /// User clicked "Not now" on the bar's missing-permission notice.
    var onPermissionNotNow: ((PermissionRequirement) -> Void)?
    /// Live permission lookup used once on bar show and keyboard focus to clear stale notices (no timers).
    var isPermissionGranted: ((PermissionKind) -> Bool)?
    /// The event that pressed a decision control (action confirmation or Apple Speech consent). Tests replace it.
    var currentInputEvent: @MainActor () -> NSEvent? = { NSApp?.currentEvent }
    var isVoiceOverRunning: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    /// Seconds since boot, the clock of `NSEvent.timestamp`. Tests replace it.
    var uptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// A Return or click this soon after a decision card appears was already on its way: it doesn't approve.
    static let confirmReturnDelay: TimeInterval = 0.4
    /// How long a confirmation card stays open for the user to read before expiring as declined (issue 11).
    static let confirmTimeout: TimeInterval = 60
    /// Per-controller confirmation timeout; tests may adjust.
    var confirmationTimeout: TimeInterval = CommandPanelController.confirmTimeout
    /// Sleeps for the confirmation timeout; tests replace this to trigger expiry deterministically without waiting.
    var sleepForConfirmationTimeout: @MainActor (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }
    /// Fixed delay before a `.none -> .readOnly` reveal on a visible window or decision card, counted from the
    /// last content change. Must exceed every content/panel transition so old rows cannot leak into capture:
    /// `CommandPanelView` surface spring (`response: 0.34`, `dampingFraction: 0.9`, settles in ~0.7-0.85 s),
    /// `CommandBarTiming.shrinkDelay` (`0.36` s), `snapToAnchor` (`0.28` s), `HybridCommandBar` and
    /// `CommandBarHeadline` (`0.18` s), and panel show/hide fades (`0.12`-`0.14` s), plus scheduling slack.
    static let captureRevealDelay: TimeInterval = 1.0
    /// Schedules a deferred `.none -> .readOnly` reveal after `delay` seconds and returns a cancellation handle.
    /// Tests replace this to verify the real deferred path deterministically without waiting.
    var scheduleCaptureReveal: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { delay, action in
        let task = Task { @MainActor in
            // In steps, each counted once the previous one has run: old rows don't fade while the main thread stands still.
            for _ in 0..<5 {
                do { try await Task.sleep(for: .seconds(delay / 5)) } catch { return }
            }
            action()
        }
        return { task.cancel() }
    }
    /// How long the panel stays click-through after the agent's pointer arrives under it.
    static let clickThroughSlack: TimeInterval = 0.6
    /// Minimum interval between window shadow invalidations while a reply streams.
    static let streamingShadowInterval: TimeInterval = 0.1
    private var lastShadowInvalidationUptime: TimeInterval = -.infinity
    private var shadowNeedsInvalidation = false
    /// Tests hook this to count real shadow invalidations without mocking AppKit.
    var onShadowInvalidatedForTesting: (() -> Void)?

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(settings: AppSettings, offscreen: Bool = CommandLine.arguments.contains("--panel-snapshot"),
         voiceModel: VoiceModelStore? = nil, keys: APIKeyStore? = nil,
         studioMode: GlideStudioMode? = nil, codexAccounts: CodexAccountTracker = .shared,
         defaults: UserDefaults = .standard) {
        isSnapshotMode = offscreen
        self.codexAccounts = codexAccounts
        self.settings = settings
        self.defaults = defaults
        let resolvedStudio = studioMode ?? .shared
        self.studioMode = resolvedStudio
        let resolvedKeys: APIKeyStore
        if let keys {
            resolvedKeys = keys
        } else if offscreen {
            let isolated = APIKeyStore(
                allowsEnvironment: false,
                environment: { [:] },
                address: { [weak settings] in settings?.keyAddress(for: $0) }
            )
            isolated.usesKeychain = false
            resolvedKeys = isolated
        } else {
            resolvedKeys = .shared
        }
        self.keys = resolvedKeys
        model = CommandPanelModel(modelID: settings.barModelID)
        let saved = offscreen ? nil
            : defaults.string(forKey: CommandBarAnchor.defaultsKey).flatMap(CommandBarAnchor.init(rawValue:))
        model.anchor = saved ?? .center
        model.hotKeyName = settings.hotKey.displayName
        model.pushToTalk = settings.pushToTalk
        model.hybridBar = settings.hybridBar
        let size = CommandPanelView.restingSize
        panel = CommandPanelWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        host = CommandPanelHostingView(rootView: CommandPanelView(model: model, meter: meter, pointer: pointer))
        configurePanel()
        wireModel()

        settings.$model
            .combineLatest(settings.$aiActivationState, settings.$activeAgentModelOverride)
            .sink { [weak self] id, activationState, override in
                guard let self else { return }
                let effective = activationState == .activated ? (override ?? id) : AppSettings.unselectedModelID
                self.setModel(effective)
            }
            .store(in: &subscriptions)

        settings.$hotKey
            .map(\.displayName)
            .removeDuplicates()
            .sink { [weak self] name in self?.model.hotKeyName = name }
            .store(in: &subscriptions)

        settings.$pushToTalk
            .removeDuplicates()
            .sink { [weak self] enabled in self?.model.pushToTalk = enabled }
            .store(in: &subscriptions)

        // The quiet after which words really go out: automatic silence needs a ready model for the language.
        settings.$voiceCommitMode.combineLatest(settings.$voiceCommitPause)
            .combineLatest(settings.$voiceLocale.combineLatest(settings.$voiceAccuracy),
                           (voiceModel ?? .shared).$state)
            .map { commit, voice, state -> Double in
                let locale = voice.0.isEmpty ? Locale.current.identifier : voice.0
                let covered = VoiceModelLanguages.language(forLocaleIdentifier: locale, model: voice.1) != nil
                return commit.0 == .auto && covered && state == .ready ? UtteranceEnd.silence : commit.1
            }
            .removeDuplicates()
            .sink { [weak self] pause in self?.model.voicePause = pause }
            .store(in: &subscriptions)

        settings.$hybridBar.removeDuplicates().dropFirst().sink { [weak self] enabled in
            guard let self else { return }
            self.model.historyExpanded = false
            self.model.showsEffortDial = false
            self.model.hybridBar = enabled
            self.applyCaptureVisibility(contentChanged: true)
            self.scheduleLayout()
        }.store(in: &subscriptions)

        resolvedStudio.$showCommandBarInCapture
            .removeDuplicates()
            .sink { [weak self] allowed in
                self?.applyCaptureVisibility(barAllowed: allowed)
            }
            .store(in: &subscriptions)

        resolvedStudio.$showConfirmationInCapture
            .removeDuplicates()
            .sink { [weak self] allowed in
                self?.applyCaptureVisibility(confirmationAllowed: allowed)
            }
            .store(in: &subscriptions)

        resolvedStudio.isActivePublisher
            .sink { [weak self] active in
                self?.updateConfirmationCaptureIndicator(studioActive: active)
            }
            .store(in: &subscriptions)

        // The model menu lists what the list of connections lists: rebuild it when the model, its activation, a
        // key, a base URL, a provider's visibility or saved state, a remembered model or the interface language
        // changes. @Published fires before the value is stored, so read it on the next tick. A CLI installed meanwhile
        // has no publisher: the bar looks again when it is shown and when the app becomes active (`refreshModelSections`).
        refreshModelSections()
        Publishers.MergeMany(
            settings.$model.map { _ in () }.eraseToAnyPublisher(),
            settings.$aiActivationState.map { _ in () }.eraseToAnyPublisher(),
            settings.$checkingModelID.map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.map { _ in () }.eraseToAnyPublisher(),
            resolvedKeys.$revision.map { _ in () }.eraseToAnyPublisher(),
            settings.providerListChanges,
            AppLocalization.shared.$revision.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            // A Codex account checked, signed out or ended without any saved setting changing (posted from any thread).
            NotificationCenter.default.publisher(for: CodexAccountTracker.didChange, object: codexAccounts)
                .map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.refreshModelSections() }
        .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    // Hidden, the bar looks again when shown.
                    guard let self, self.isVisible else { return }
                    self.refreshModelSections()
                }
            }
            .store(in: &subscriptions)

        // A model picked from either bar, Settings or a command is being checked: synchronously, so a Return in the
        // same turn as the pick already waits (`isCheckingModel` also reads the settings themselves).
        settings.$checkingModelID
            .removeDuplicates()
            .sink { [weak self] id in self?.modelCheckChanged(id) }
            .store(in: &subscriptions)

        // The level pill follows the model and the level, wherever they change (the bar, Settings).
        refreshEffort()
        settings.modelAndEffortChanges
            .sink { [weak self] in self?.refreshEffort() }
            .store(in: &subscriptions)

        // The layout pass reads the latest surface and its measured height.
        model.$surface
            .removeDuplicates()
            .sink { [weak self] surface in
                guard let self else { return }
                if !self.isTransitioningCaptureContent {
                    self.applyCaptureVisibility(surface: surface, contentChanged: true)
                }
                self.scheduleLayout()
            }
            .store(in: &subscriptions)

        // Private bar content shown on the action confirmation card (draft, listening, live transcript)
        // must hide the window immediately when bar capture is off, and re-enter the reveal gate once cleared.
        model.$input
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] input in
                guard let self, !self.isTransitioningCaptureContent else { return }
                self.updateSkillSlashForInput(input)
                self.applyCaptureVisibility(input: input, contentChanged: self.isDecisionVisible() && input.isEmpty)
            }
            .store(in: &subscriptions)

        model.$isListening
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] listening in
                guard let self, !self.isTransitioningCaptureContent else { return }
                self.applyCaptureVisibility(isListening: listening, contentChanged: self.isDecisionVisible() && !listening)
            }
            .store(in: &subscriptions)

        model.$liveTranscript
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] transcript in
                guard let self, !self.isTransitioningCaptureContent else { return }
                let cleared = transcript?.isEmpty ?? true
                self.applyCaptureVisibility(liveTranscript: .some(transcript), contentChanged: self.isDecisionVisible() && cleared)
            }
            .store(in: &subscriptions)

        model.$settlingTranscript
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] transcript in
                guard let self, !self.isTransitioningCaptureContent else { return }
                self.applyCaptureVisibility(settlingTranscript: .some(transcript), contentChanged: true)
            }
            .store(in: &subscriptions)

        model.$skillSlash
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, !self.isTransitioningCaptureContent else { return }
                self.applyCaptureVisibility(contentChanged: true)
            }
            .store(in: &subscriptions)

        // The answer for Apple Speech changed anywhere (Settings revoked or granted it, another card answered it): the
        // card on show asked about the old state. Synchronous, so a click in the same turn finds no card.
        settings.$appleSpeechConsent
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.cancelAppleSpeechConsent() }
            .store(in: &subscriptions)

        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.publisher(for: name, object: panel)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.keyboardMoved()
                        // While fading out the bar keeps its look (the keyboard already went back).
                        guard let self, !self.isHiding, self.model.panelIsKey != self.panel.isKeyWindow else { return }
                        self.model.panelIsKey = self.panel.isKeyWindow
                    }
                }
                .store(in: &subscriptions)
        }

        NotificationCenter.default.publisher(for: UIAgentPointer.willMoveNotification)
            .sink { [weak self] note in
                guard let move = UIAgentPointer.move(from: note) else { return }
                MainActor.assumeIsolated { self?.agentPointerWillMove(to: move.point, duration: move.duration) }
            }
            .store(in: &subscriptions)

        // A display was added, removed or rearranged, or the menu bar / Dock moved: put the bar back at its
        // anchor on a screen that still exists (it could otherwise stay off screen or under the menu bar).
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }
            .store(in: &subscriptions)

        UIActivation.startTracking()
    }

    var panelWindowForTesting: NSWindow { panel }
    var panelSharingTypeForTesting: NSWindow.SharingType { panel.sharingType }

    var onPanelSharingTypeChangeForTesting: ((NSWindow.SharingType) -> Void)? {
        get { panel.onSharingTypeChanged }
        set { panel.onSharingTypeChanged = newValue }
    }

    func setPresentationMode(_ active: Bool) {
        applyCaptureVisibility(studioActive: active || studioMode.isActive)
    }

    private func isDecisionVisible(surface: CommandBarSurface? = nil) -> Bool {
        hasPendingConfirmation || model.confirmation != nil || model.appleSpeechRequestID != nil
            || model.standbyConsentCard != nil || model.skillStartCard != nil
            || model.handoverOffer != nil || (surface ?? model.surface) == .confirming
    }

    /// True while the bar shows or holds a local `/` skill filter, suggestions, or explicit skill command
    /// (in the input field, live transcript, or settling transcript). Always hidden from capture per §8.
    private func hasPrivateSkillSlashContent(input: String? = nil,
                                             liveTranscript: String?? = nil,
                                             settlingTranscript: String?? = nil) -> Bool {
        if model.skillSlash.isVisible || model.skillSlash.notice != nil {
            return true
        }
        let currentInput = input ?? model.input
        if containsPrivateSkillCommand(currentInput) {
            return true
        }
        if let live = liveTranscript ?? model.liveTranscript, containsPrivateSkillCommand(live) {
            return true
        }
        if let settling = settlingTranscript ?? model.settlingTranscript, containsPrivateSkillCommand(settling) {
            return true
        }
        return false
    }

    private func containsPrivateSkillCommand(_ text: String) -> Bool {
        !text.isEmpty && SkillInvocationParser.isSkillCommand(text, startsSkills: isSkillLauncherEnabled())
    }

    /// True while the action confirmation card's steer row holds or is receiving private bar text
    /// (draft, live listening, live transcript, or uncommitted IME marked text).
    private func hasPrivateBarContentOnConfirmation(input: String? = nil,
                                                    isListening: Bool? = nil,
                                                    liveTranscript: String?? = nil,
                                                    isComposingText: Bool? = nil) -> Bool {
        let currentInput = input ?? model.input
        let listening = isListening ?? model.isListening
        let transcript = liveTranscript ?? model.liveTranscript
        let composing = isComposingText ?? (isComposingFieldText || panel.isComposingText)
        return !currentInput.isEmpty || listening || !(transcript?.isEmpty ?? true) || composing
    }

    private func targetSharingType(forDecision decision: Bool,
                                   isAppleSpeech: Bool? = nil,
                                   isHandover: Bool? = nil,
                                   barAllowed: Bool? = nil,
                                   confirmationAllowed: Bool? = nil,
                                   input: String? = nil,
                                   isListening: Bool? = nil,
                                   liveTranscript: String?? = nil,
                                   settlingTranscript: String?? = nil,
                                   isComposingText: Bool? = nil) -> NSWindow.SharingType {
        let effectiveBarAllowed = barAllowed ?? studioMode.showCommandBarInCapture
        let effectiveConfirmationAllowed = confirmationAllowed ?? studioMode.showConfirmationInCapture
        let privateSkill = hasPrivateSkillSlashContent(input: input, liveTranscript: liveTranscript, settlingTranscript: settlingTranscript)
        if decision {
            guard effectiveConfirmationAllowed else { return .none }
            let fieldlessDecision = isAppleSpeech ?? (model.appleSpeechRequestID != nil || model.standbyConsentCard != nil || model.skillStartCard != nil)
            let handover = isHandover ?? (model.handoverOffer != nil)
            if !fieldlessDecision && privateSkill { return .none }
            if !fieldlessDecision,
               !effectiveBarAllowed,
               hasPrivateBarContentOnConfirmation(input: input,
                                                  isListening: isListening,
                                                  liveTranscript: liveTranscript,
                                                  isComposingText: isComposingText) {
                return .none
            }
            _ = handover
            return .readOnly
        }
        // Skill `/` suggestions, names, and explicit skill commands are always hidden from capture,
        // even when the bar itself is shown (spec v6 §8).
        if privateSkill {
            return .none
        }
        return effectiveBarAllowed ? .readOnly : .none
    }

    private func cancelPendingCaptureReveal() {
        captureRevealGeneration += 1
        pendingCaptureRevealCancel?()
        pendingCaptureRevealCancel = nil
    }

    /// Hides the panel from capture immediately and cancels any pending reveal. Always called before
    /// content changes whenever either the outgoing or incoming surface is excluded from capture.
    private func hidePanelFromCaptureImmediately() {
        cancelPendingCaptureReveal()
        if panel.sharingType != .none {
            panel.sharingType = .none
        }
    }

    /// Single gate for every capture-visibility change.
    /// - Going to `.none` is always immediate.
    /// - Going `.none -> .readOnly` is immediate only for a regular bar whose window is off screen, unless a
    ///   decision card has just gone: the bar can be shown again before its rows are gone.
    /// - For a visible window or any decision card (confirmation or Apple Speech), `.none -> .readOnly`
    ///   waits `captureRevealDelay` from the last content change, then runs layout/display/flush and
    ///   re-checks current consents and state. Waiting reduces the risk of exposing old animated frames
    ///   on macOS (best effort; capture behavior remains under macOS and recorder control).
    private func applyCaptureVisibility(barAllowed: Bool? = nil,
                                        confirmationAllowed: Bool? = nil,
                                        studioActive: Bool? = nil,
                                        surface: CommandBarSurface? = nil,
                                        input: String? = nil,
                                        isListening: Bool? = nil,
                                        liveTranscript: String?? = nil,
                                        settlingTranscript: String?? = nil,
                                        isComposingText: Bool? = nil,
                                        contentChanged: Bool = false) {
        let decision = isDecisionVisible(surface: surface)
        let target = targetSharingType(forDecision: decision,
                                       barAllowed: barAllowed,
                                       confirmationAllowed: confirmationAllowed,
                                       input: input,
                                       isListening: isListening,
                                       liveTranscript: liveTranscript,
                                       settlingTranscript: settlingTranscript,
                                       isComposingText: isComposingText)
        if target == .none {
            hidePanelFromCaptureImmediately()
        } else if isHiding {
            // Keep `.none` through the fade-out animation until `orderOut` finishes; never schedule mid-fade.
            cancelPendingCaptureReveal()
        } else if panel.sharingType == .readOnly {
            cancelPendingCaptureReveal()
        } else if !panel.isVisible && !decision && !isDecisionFading {
            cancelPendingCaptureReveal()
            panel.sharingType = .readOnly
        } else if contentChanged || pendingCaptureRevealCancel == nil {
            scheduleDeferredCaptureReveal()
        }
        updateConfirmationCaptureIndicator(barAllowed: barAllowed,
                                           confirmationAllowed: confirmationAllowed,
                                           studioActive: studioActive,
                                           input: input,
                                           isListening: isListening,
                                           liveTranscript: liveTranscript,
                                           settlingTranscript: settlingTranscript,
                                           isComposingText: isComposingText)
    }

    private var isDecisionFading: Bool {
        guard let decisionClearedUptime else { return false }
        return uptime() - decisionClearedUptime < Self.captureRevealDelay
    }

    private func scheduleDeferredCaptureReveal() {
        cancelPendingCaptureReveal()
        let generation = captureRevealGeneration
        pendingCaptureRevealCancel = scheduleCaptureReveal(Self.captureRevealDelay) { [weak self] in
            guard let self, self.captureRevealGeneration == generation else { return }
            self.pendingCaptureRevealCancel = nil
            self.commitDeferredCaptureReveal(generation: generation)
        }
    }

    private func commitDeferredCaptureReveal(generation: Int) {
        guard !isHiding else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()
        guard captureRevealGeneration == generation, !isHiding else { return }
        let target = targetSharingType(forDecision: isDecisionVisible())
        if target == .readOnly {
            if panel.sharingType != .readOnly {
                panel.sharingType = .readOnly
            }
        } else {
            hidePanelFromCaptureImmediately()
        }
        updateConfirmationCaptureIndicator()
    }

    private func handleMarkedTextChanged(_ composing: Bool) {
        guard isComposingFieldText != composing else { return }
        isComposingFieldText = composing
        applyCaptureVisibility(isComposingText: composing, contentChanged: isDecisionVisible() && !composing)
    }

    private func updateConfirmationCaptureIndicator(barAllowed: Bool? = nil,
                                                    confirmationAllowed: Bool? = nil,
                                                    studioActive: Bool? = nil,
                                                    input: String? = nil,
                                                    isListening: Bool? = nil,
                                                    liveTranscript: String?? = nil,
                                                    settlingTranscript: String?? = nil,
                                                    isComposingText: Bool? = nil) {
        let effectiveBarAllowed = barAllowed ?? studioMode.showCommandBarInCapture
        let effectiveConfirmationAllowed = confirmationAllowed ?? studioMode.showConfirmationInCapture
        let effectiveActive = studioActive ?? studioMode.isActive
        let hasConfirmation = confirmContinuation != nil || confirmToken != nil
        let target = targetSharingType(forDecision: true,
                                       isAppleSpeech: false,
                                       barAllowed: effectiveBarAllowed,
                                       confirmationAllowed: effectiveConfirmationAllowed,
                                       input: input,
                                       isListening: isListening,
                                       liveTranscript: liveTranscript,
                                       settlingTranscript: settlingTranscript,
                                       isComposingText: isComposingText)
        let isHiddenTarget = target == .none
        let showsPrivate = hasConfirmation
            && isHiddenTarget
            && (effectiveActive || effectiveBarAllowed || effectiveConfirmationAllowed)
        if model.confirmationPrivateInCapture != showsPrivate {
            model.confirmationPrivateInCapture = showsPrivate
        }
        let hasHandover = handoverContinuation != nil || handoverToken != nil || model.handoverOffer != nil
        let handoverTarget = targetSharingType(forDecision: true,
                                               isAppleSpeech: false,
                                               isHandover: true,
                                               barAllowed: effectiveBarAllowed,
                                               confirmationAllowed: effectiveConfirmationAllowed,
                                               input: input,
                                               isListening: isListening,
                                               liveTranscript: liveTranscript,
                                               settlingTranscript: settlingTranscript,
                                               isComposingText: isComposingText)
        let showsHandoverPrivate = hasHandover
            && handoverTarget == .none
            && (effectiveActive || effectiveBarAllowed || effectiveConfirmationAllowed)
        if model.handoverPrivateInCapture != showsHandoverPrivate {
            model.handoverPrivateInCapture = showsHandoverPrivate
        }
        let hasSkillStart = skillStartContinuation != nil || skillStartToken != nil || model.skillStartCard != nil
        let skillStartTarget = targetSharingType(forDecision: true,
                                                 isAppleSpeech: true,
                                                 barAllowed: effectiveBarAllowed,
                                                 confirmationAllowed: effectiveConfirmationAllowed,
                                                 input: input,
                                                 isListening: isListening,
                                                 liveTranscript: liveTranscript,
                                                 settlingTranscript: settlingTranscript,
                                                 isComposingText: isComposingText)
        let showsSkillStartPrivate = hasSkillStart
            && skillStartTarget == .none
            && (effectiveActive || effectiveBarAllowed || effectiveConfirmationAllowed)
        if model.skillStartCard != nil, model.skillStartCard?.privateInCapture != showsSkillStartPrivate {
            model.skillStartCard?.privateInCapture = showsSkillStartPrivate
        }
    }

    private func configurePanel() {
        applyCaptureVisibility()
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        // Drags are handled by the bar's empty areas (so a click without a drag can focus the field).
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.worksWhenModal = true
        panel.acceptsMouseMovedEvents = true

        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: CommandPanelView.restingSize)
        host.onHoverChange = { [weak self] hovered in self?.setHovered(hovered) }
        host.onPointerMove = { [weak self] location in
            guard let self, self.pointer.location != location else { return }
            self.pointer.location = location
        }
        host.hoverAllowed = { [weak self] in self?.hoverAllowed ?? false }
        panel.contentView = host

        panel.onEscape = { [weak self] in self?.handleEscape() }
        panel.onReturn = { [weak self] in self?.handleReturn() }
        panel.onConfirmationEvent = { [weak self] in self?.handleConfirmationEvent($0) ?? false }
        panel.onClickWithoutKeyboard = { [weak self] in self?.willTakeKeyboard() }
        panel.onToggleVoice = { [weak self] in self?.toggleVoiceFromKeyboard() }
        panel.onNewConversation = { [weak self] in self?.requestNewConversation() }
        panel.onSettings = { [weak self] in self?.model.onSettings() }
        panel.onWillInsertFieldText = { [weak self] in
            self?.applyCaptureVisibility(input: " ")
        }
        panel.onMarkedTextChanged = { [weak self] composing in
            self?.handleMarkedTextChanged(composing)
        }
    }

    private func wireModel() {
        model.onReturn = { [weak self] in self?.handleReturn() }
        model.onEscape = { [weak self] in self?.handleEscape() }
        model.onStop = { [weak self] in
            guard let self else { return }
            self.cancelSkillLaunch()
            // Stopping answers a pending confirmation with no (the task ends either way), and withdraws the Apple Speech
            // card (nothing saved: the answer stays undecided).
            if self.model.handoverOffer != nil && (self.model.isListening || self.model.clipStatus != nil) {
                self.delegate?.panelCancelledVoice()
            }
            self.resolveConfirmation(false, restoreFocus: false)
            self.cancelAppleSpeechConsent()
            self.cancelStandbyConsent()
            self.resolveSkillStartConsent(.declined, restoreFocus: false)
            self.resolveHandover(.stop, restoreFocus: false)
            self.delegate?.panelRequestedStop()
        }
        model.onToggleVoice = { [weak self] in self?.delegate?.panelToggledVoice() }
        // Cancelling a clip goes the way Esc does: the app ends whatever voice or clip is under way.
        model.onCancelClip = { [weak self] in self?.delegate?.panelCancelledVoice() }
        model.onNewConversation = { [weak self] in self?.requestNewConversation() }
        model.onSettings = { [weak self] in self?.delegate?.panelRequestedSettings() }
        model.onOpenAISetup = { [weak self] in self?.delegate?.panelRequestedAISetup() }
        model.onOpenAISetupTarget = { [weak self] target in self?.delegate?.panelRequestedAISetup(target: target) }
        model.onRetry = { [weak self] in
            // While a picked model is checked the error, its instruction and the field stay as they are.
            guard let self, !self.isCheckingModel, let instruction = self.model.retryInstruction else { return }
            self.model.errorDismissed = true
            self.model.errorKind = .standard
            self.model.stoppedHeadlineOverride = nil
            self.delegate?.panelSubmitted(instruction)
            self.resignKeyFocus()
        }
        model.onSelectModel = { [weak self] id in
            guard let self else { return }
            self.delegate?.panelSelectedModel(id)
            self.setModel(self.settings.barModelID)
            self.refocusAfterMenu()
        }
        model.onCancelModelSelection = { [weak self] in self?.cancelModelCheck() }
        model.onSelectEffort = { [weak self] level in
            guard let self else { return }
            // Not while a picked model is checked, a task or pause runs or a clip is under way: the pill stays as it was.
            guard !self.isCheckingModel, !self.model.phase.isBusy, self.model.clipStatus == nil,
                  self.settings.activationBusyProblem() == nil else {
                self.refreshEffort()
                self.refocusAfterMenu()
                return
            }
            // Stored at once: a task sent right after reads this level, with no debounce in between.
            self.settings.setReasoningEffort(level, for: self.model.modelID)
            self.refreshEffort()
            self.refocusAfterMenu()
        }
        model.onConfirm = { [weak self] approved in
            guard let self, let id = self.confirmToken else { return }
            self.answerConfirmation(id, approved: approved)
        }
        model.onConfirmAnswer = { [weak self] id, approved in
            self?.answerConfirmation(id, approved: approved)
        }
        model.onAppleSpeechAnswer = { [weak self] id, choice in self?.answerAppleSpeechConsent(id, choice: choice) }
        model.onStandbyConsentAnswer = { [weak self] id, choice in self?.answerStandbyConsent(id, choice: choice) }
        model.onSkillStartAnswer = { [weak self] id, approved in self?.answerSkillStartConsent(id, approved: approved) }
        model.onSkillSlashSelect = { [weak self] candidate in self?.selectSkillFromSlashRow(candidate) }
        model.onSkillSlashMove = { [weak self] delta in self?.moveSkillSlashSelection(by: delta) ?? false }
        model.onSkillSlashTab = { [weak self] in self?.autocompleteSkillSlash() ?? false }
        model.onHandoverAnswer = { [weak self] id, choice in self?.answerHandover(id, choice: choice) }
        model.onPermissionPrimaryAction = { [weak self] notice in self?.onPermissionPrimaryAction?(notice) }
        model.onPermissionSecondaryAction = { [weak self] notice in self?.onPermissionSecondaryAction?(notice) }
        model.onPermissionNotNow = { [weak self] requirement in self?.onPermissionNotNow?(requirement) }
        model.onContentHeightChange = { [weak self] height in self?.contentHeightChanged(height) }
        model.onReplyWritingEnded = { [weak self] in self?.flushPendingShadowIfNeeded() }
        // The X only hides the bar: a running task keeps going.
        model.onMinimize = { [weak self] in self?.hide() }
        model.onRowClicked = { [weak self] in
            guard let self else { return }
            self.endDrag()
            self.focusInput()
        }
        model.onDragStarted = { [weak self] in self?.isDragging = true }
        model.onDragEnded = { [weak self] in
            guard let self else { return }
            self.isDragging = false
            self.snapToAnchor()
        }
        // The field is created with the row that holds it (often just after focusInput asked for it).
        model.onFieldCreated = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.panel.isKeyWindow else { return }
                    self.focusField()
                }
            }
        }
        model.onTextEdited = { [weak self] in
            guard let self else { return }
            // Edited by the user (even back to the same words): the field is theirs now.
            self.restoredForPreviousConnection = nil
            guard self.model.surface == .error, !self.model.input.isEmpty else { return }
            self.model.errorDismissed = true
        }
    }

    // MARK: - PanelPresenting

    var isVisible: Bool { panel.isVisible && !isHiding }

    /// Where the bar is while it is on the screen.
    var barFrame: CGRect? { isVisible ? panel.frame : nil }

    /// The orb moved, came or went: the bar takes its place again.
    func orbMoved() {
        if isVisible { scheduleLayout() }
    }

    /// Stop outside the bar (the orb, the menu): listening or a clip ends the way Esc ends it, then the bar's own Stop.
    func stopFromOutside() {
        if model.isListening || model.clipStatus != nil { delegate?.panelCancelledVoice() }
        model.onStop()
    }

    /// A confirmation, handover card, Apple Speech card, Standby card, or Skill Start card is waiting for an answer
    /// (the shortcut then focuses the bar instead of hiding it, and nothing hides it by itself).
    var hasPendingConfirmation: Bool {
        confirmContinuation != nil || confirmToken != nil || model.appleSpeechRequestID != nil
            || model.standbyConsentCard != nil
            || skillStartContinuation != nil || skillStartToken != nil || model.skillStartCard != nil
            || handoverContinuation != nil || handoverToken != nil || model.handoverOffer != nil
    }

    /// The card asking whether the voice may go to Apple Speech is waiting (R6).
    var hasPendingAppleSpeechConsent: Bool { model.appleSpeechRequestID != nil }

    /// The first-enable Standby card is waiting (C1).
    var hasPendingStandbyConsent: Bool { model.standbyConsentCard != nil }

    /// The public skill start consent card is waiting on the bar (spec v6 §8).
    var hasPendingSkillStartConsent: Bool {
        skillStartContinuation != nil || skillStartToken != nil || model.skillStartCard != nil
    }

    /// The card asking whether another AI may finish a rate-limited task is waiting (Preview 10).
    var hasPendingHandover: Bool {
        confirmContinuation == nil && model.appleSpeechRequestID == nil
            && (handoverContinuation != nil || handoverToken != nil || model.handoverOffer != nil)
    }

    /// Identifies the single currently open question card (if any) so standby speech stays bound to it.
    func currentQuestionToken() -> StandbyQuestionToken? {
        if let id = model.confirmationID, confirmContinuation != nil || model.confirmation != nil {
            return StandbyQuestionToken(kind: .actionConfirmation, id: id)
        }
        if let id = handoverToken ?? model.handoverRequestID,
           handoverContinuation != nil || model.handoverOffer != nil {
            return StandbyQuestionToken(kind: .limitHandover, id: id)
        }
        if let id = model.appleSpeechRequestID {
            return StandbyQuestionToken(kind: .appleSpeechConsent, id: id)
        }
        if let id = model.standbyConsentCard?.id {
            return StandbyQuestionToken(kind: .standbyConsent, id: id)
        }
        if let id = skillStartToken ?? model.skillStartCard?.id,
           skillStartContinuation != nil || model.skillStartCard != nil {
            return StandbyQuestionToken(kind: .skillStartConsent, id: id)
        }
        return nil
    }

    /// Captures both the currently open question token and the monotonic question transition counter.
    func currentQuestionSnapshot() -> StandbyQuestionSnapshot {
        StandbyQuestionSnapshot(token: currentQuestionToken(), changeCount: questionChangeCounter)
    }

    private func noteQuestionVisibilityChanged() {
        cancelSkillLaunch()
        questionChangeCounter &+= 1
    }

    private static func isStandbyModelBusy(_ status: StandbyModelStatus) -> Bool {
        switch status {
        case .downloading, .preparing: return true
        default: return false
        }
    }

    /// Declines ONLY the specific open question matching `token` (called from standby voice refusal).
    func declineQuestion(token: StandbyQuestionToken) {
        guard currentQuestionToken() == token else { return }
        switch token.kind {
        case .actionConfirmation:
            resolveConfirmation(false)
        case .limitHandover:
            resolveHandover(.stop)
        case .appleSpeechConsent:
            cancelAppleSpeechConsent()
        case .standbyConsent:
            cancelStandbyConsent(cancelDownload: true)
        case .skillStartConsent:
            resolveSkillStartConsent(.declined)
        }
    }

    /// Shows "Zatwierdź kliknięciem" / "Approve with a click" on the matching open question card without approving or sending anything.
    func showVoiceApproveByClick(token: StandbyQuestionToken) {
        guard currentQuestionToken() == token else { return }
        let message = L10n.tr("standby.approve_by_click")
        switch token.kind {
        case .actionConfirmation:
            model.confirmationVoiceRefusal = message
        case .limitHandover:
            model.handoverNotice = .approveByClick
        case .appleSpeechConsent:
            model.appleSpeechVoiceRefusal = message
        case .standbyConsent:
            model.standbyConsentCard?.voiceRefusal = message
        case .skillStartConsent:
            model.skillStartCard?.voiceRefusal = message
        }
    }

    func show() {
        showPanel(checkPermissionNotice: true)
    }

    private func showPanel(checkPermissionNotice: Bool) {
        pruneExpiredSubstitution()
        if checkPermissionNotice {
            clearPermissionNoticeIfNowGranted()
        }
        if isVisible { return }
        presentationGeneration += 1
        refreshModelSections()
        let wasOnScreen = panel.isVisible
        isHiding = false
        applyCaptureVisibility()
        // Shown again mid-fade: the key state was frozen for the fade.
        if !isSnapshotMode, model.panelIsKey != panel.isKeyWindow { model.panelIsKey = panel.isKeyWindow }
        if !wasOnScreen {
            layoutScreen = Self.screenWithMouse()
            applyFrame(targetFrame())
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        if !model.isOnScreen { model.isOnScreen = true }
        defer { onBarChanged() }
        if isSnapshotMode {
            // Rendered with cacheDisplay: never visible on the desktop, never in the way of a click.
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            return
        }
        // Clicks were off while fading out; keep them off only while the agent's pointer is passing through.
        panel.ignoresMouseEvents = clickThroughTask != nil
        let reduce = reduceMotion
        if !reduce && !wasOnScreen { model.presentScale = 0.97 }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduce ? 0.1 : 0.12
            context.timingFunction = CAMediaTimingFunction(name: reduce ? .linear : .easeOut)
            panel.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            // The shadow was taken from the content at 97% scale: take it again at full size.
            MainActor.assumeIsolated { self?.invalidateShadowNow() }
        }
        if reduce {
            model.presentScale = 1
        } else {
            withAnimation(.easeOut(duration: 0.14)) { model.presentScale = 1 }
        }
    }

    func hide() {
        model.historyExpanded = false
        model.showsEffortDial = false
        clearNewThreadNotice()
        // If fading out, mark `isHiding` before clearing any decision card so the reveal gate keeps `.none`
        // through the fade-out animation until `orderOut` completes.
        let willFadeOut = panel.isVisible && !isHiding
        if willFadeOut {
            isHiding = true
            cancelPendingCaptureReveal()
        }
        resolveConfirmation(false, restoreFocus: false)
        cancelAppleSpeechConsent()
        // A download started on the standby card goes on, but the card closes: a question left open behind a hidden bar would
        // keep the shortcut from listening. "Turn on standby" shows the card again with the progress.
        cancelStandbyConsent(cancelDownload: false)
        resolveSkillStartConsent(.declined, restoreFocus: false)
        if model.handoverOffer != nil {
            suppressAutoShowForHandoverDecline = true
            resolveHandover(.stop, restoreFocus: false)
        } else {
            resolveHandover(.stop, restoreFocus: false)
        }
        // Hiding ends listening and a clip being recorded; a clip already sent keeps going and its
        // description brings the bar back.
        if model.isListening || model.clipStatus?.isCapturing == true {
            delegate?.panelCancelledVoice()
        }
        guard willFadeOut else {
            if !panel.isVisible { applyCaptureVisibility() }
            return
        }
        defer { onBarChanged() }
        if isSnapshotMode {
            model.panelIsKey = false
            lostKeyboard()
        } else if panel.isKeyWindow {
            // Give the keyboard back now, not after the fade: keys typed meanwhile belong to the user's
            // app, never to the fading field (a Return there would submit the draft).
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        model.autoShown = false
        model.isHovered = false
        pointer.location = nil
        meter.reset()
        // A click on the fading bar would make it key again (and take the keyboard) just before it goes.
        if !isSnapshotMode { panel.ignoresMouseEvents = true }
        presentationGeneration += 1
        let generation = presentationGeneration
        let reduce = reduceMotion
        if !reduce { withAnimation(.easeIn(duration: 0.12)) { model.presentScale = 0.98 } }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduce ? 0.1 : 0.12
            context.timingFunction = CAMediaTimingFunction(name: reduce ? .linear : .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == generation else { return }
                self.isHiding = false
                self.panel.orderOut(nil)
                self.applyCaptureVisibility()
                self.panel.alphaValue = 1
                self.model.presentScale = 1
                if self.model.panelIsKey { self.model.panelIsKey = false }
                if self.model.isOnScreen { self.model.isOnScreen = false }
            }
        }
    }

    /// Hides the panel if it has keyboard focus; otherwise shows it (if needed) and focuses it. A pending
    /// confirmation is never hidden this way (hiding would decline it): the bar is focused instead.
    func toggle() {
        if !hasPendingConfirmation && isVisible && isKey { hide() } else { focusInput() }
    }

    var hasKeyboard: Bool { isKey }

    /// Whether the bar has the keyboard (simulated in snapshot mode, which never takes it).
    private var isKey: Bool { isSnapshotMode ? model.panelIsKey : panel.isKeyWindow }

    func focusInput() {
        clearPermissionNoticeIfNowGranted()
        if !isKey { willTakeKeyboard() }
        showPanel(checkPermissionNotice: false)
        // The user opened it: it no longer hides by itself when Finished collapses.
        model.autoShown = false
        if isSnapshotMode {
            // Never take the keyboard while rendering snapshots: keys meant for another app would land here.
            model.panelIsKey = true
            return
        }
        // makeKeyAndOrderFront on a non-activating panel takes keyboard focus without activating Glide.
        panel.makeKeyAndOrderFront(nil)
        // The SwiftUI text field is created on first layout; force it, and retry once if still absent.
        panel.contentView?.layoutSubtreeIfNeeded()
        if !focusField() {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { _ = self?.focusField() }
            }
        }
    }

    private func willTakeKeyboard() {
        toldAboutKeyboard = true
        onWillTakeKeyboard()
        // A click doesn't always give the bar the keyboard (`becomesKeyOnlyIfNeeded`), and then nothing says it was lost.
        keyboardCheck?.cancel()
        keyboardCheck = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, !self.isKey else { return }
            self.lostKeyboard()
        }
    }

    private func lostKeyboard() {
        toldAboutKeyboard = false
        onLostKeyboard()
    }

    /// The bar got the keyboard or lost it. Got it on a way that wasn't announced: late, but better than an older place.
    private func keyboardMoved() {
        if !panel.isKeyWindow {
            lostKeyboard()
        } else {
            clearPermissionNoticeIfNowGranted()
            if !toldAboutKeyboard {
                willTakeKeyboard()
            }
        }
    }

    /// Puts the caret at the end of the text field. Returns false if the field doesn't exist yet.
    @discardableResult
    private func focusField() -> Bool {
        guard let field = model.textField, field.window === panel, panel.isVisible else { return false }
        if model.confirmationFocus != nil { model.confirmationFocus = nil }
        if panel.firstResponder !== field.currentEditor() {
            panel.makeFirstResponder(field)
        }
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
        return true
    }

    /// Gives keyboard focus back to the frontmost app without hiding the panel, before the agent
    /// acts there: synthetic keystrokes go to whichever window is key. Also hands activation back
    /// if Glide itself is active (after Settings, onboarding or launch).
    func resignKeyFocus() {
        if isSnapshotMode {
            model.panelIsKey = false
            lostKeyboard()
            return
        }
        if panel.isKeyWindow, panel.isVisible {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        UIActivation.yieldToPreviousApp()
    }

    func setListening(_ listening: Bool) {
        setListening(listening, pushToTalk: false)
    }

    func setListening(_ listening: Bool, pushToTalk: Bool) {
        let compact = listening && pushToTalk
        if model.isPushToTalkSession != compact {
            model.isPushToTalkSession = compact
            scheduleLayout()
        }
        if listening { model.showsEffortDial = false }
        if model.isListening != listening { model.isListening = listening }
        if !listening { meter.reset() }
    }

    func setVoiceLevel(_ level: Float) {
        // ~20 updates a second: none while the bar is minimized (nothing would show them).
        guard model.isListening, isVisible else { return }
        meter.update(level)
    }

    func setLiveTranscript(_ text: String?) {
        let value = text.flatMap { $0.isEmpty ? nil : $0 }
        if model.liveTranscript != value { model.liveTranscript = value }
        if value != nil { clearSettlingTranscript() }
    }

    /// Rebuilds the model menu from local state (`modelMenuSections`: CLI files only, no process, no request,
    /// no activation); assigns only a menu that changed.
    private func refreshModelSections() {
        let sections = settings.modelMenuSections(keys: keys, codexStatus: { [codexAccounts] in codexAccounts.snapshot.status })
        if model.modelSections != sections { model.modelSections = sections }
    }

    func setModel(_ modelID: String) {
        if model.modelID != modelID { model.modelID = modelID }
        refreshEffort()
    }

    // MARK: - Model check

    /// A picked model is still being checked: nothing is sent, Try Again waits, Escape gives the check up. Reads the
    /// settings too, so a Return in the same run loop turn as the pick waits even before the bar was told.
    var isCheckingModel: Bool { model.checkingModelID != nil || settings.checkingModelID != nil }

    /// While a picked model is checked nothing goes out: `text` (typed, dictated or a transcript) stays in the field
    /// instead, unless a newer draft is there. Returns false, changing nothing, when no model is being checked.
    @discardableResult
    func holdDraftWhileCheckingModel(_ text: String) -> Bool {
        guard isCheckingModel else { return false }
        preserveDraftIfEmpty(text)
        return true
    }

    private func modelCheckChanged(_ id: String?) {
        guard model.checkingModelID != id else { return }
        model.checkingModelID = id
        // "Checking…", Cancel and then the model or a repair hint change the toolbar and the card, in a conversation too.
        scheduleLayout()
    }

    private func cancelModelCheck() {
        settings.cancelModelSelection()
        modelCheckChanged(settings.checkingModelID)
        setModel(settings.barModelID)
        refocusAfterMenu()
    }

    /// The level pill's options and value for the model the bar shows.
    private func refreshEffort() {
        guard !model.modelID.isEmpty else {
            if !model.effortOptions.isEmpty { model.effortOptions = [] }
            if !model.effort.isEmpty { model.effort = "" }
            return
        }
        let options = settings.effortOptions(for: model.modelID)
        let level = settings.reasoningEffort(for: model.modelID)
        if model.effortOptions != options { model.effortOptions = options }
        if model.effort != level { model.effort = level }
    }

    /// After a pick from the model or level menu the caret goes back to the end of the draft (never a
    /// selection that the next key would replace), if the bar still has the keyboard.
    private func refocusAfterMenu() {
        guard !isSnapshotMode else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.panel.isKeyWindow else { return }
                _ = self.focusField()
            }
        }
    }

    func setSetupHint(_ text: String?) {
        setSetupHint(text, actionTitle: nil, action: nil)
    }

    /// An action that opens the AI settings.
    func setSetupHint(_ text: String?, actionTitle: String?, action: (() -> Void)?) {
        setSetupHint(text, actionTitle: actionTitle, actionHintKey: Self.opensAISettingsHintKey, action: action)
    }

    nonisolated static let opensAISettingsHintKey = "bar.hint.choose_ai.a11y_hint"

    /// - Parameter actionHintKey: localization key of what the action does, for VoiceOver.
    func setSetupHint(_ text: String?, actionTitle: String?, actionHintKey: String, action: (() -> Void)?) {
        let value = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let title = value == nil ? nil : actionTitle.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        let changed = model.setupHint != value || model.setupHintActionTitle != title
        if model.setupHint != value { model.setupHint = value }
        if model.setupHintActionTitle != title { model.setupHintActionTitle = title }
        let hintKey = title == nil ? nil : actionHintKey
        if model.setupHintActionHintKey != hintKey { model.setupHintActionHintKey = hintKey }
        model.onSetupHintAction = title == nil ? nil : action
        // A repair hint can come or go without a change of surface (in a conversation, after a model check).
        if changed { scheduleLayout() }
    }

    /// Shows the one-sentence missing-permission notice in the bar, preserving the stopped command in the input field.
    func showPermissionNotice(_ notice: CommandBarPermissionNotice, preserveInstruction instruction: String?) {
        clearNewThreadNotice()
        collapseTask?.cancel()
        collapseTask = nil
        model.outcome = nil
        model.errorDismissed = true
        if let instruction {
            preserveDraftIfEmpty(instruction)
        }
        model.permissionNotice = notice
        showPanel(checkPermissionNotice: false)
        scheduleLayout()
    }

    /// Single-shot check (zero timers) called on bar show and keyboard focus: clears a stale notice when
    /// macOS now reports the permission granted. Never clears per-app denial on 27.3+ because overall
    /// `AXIsProcessTrusted()` proves nothing about a specific app's scope.
    func clearPermissionNoticeIfNowGranted() {
        guard let notice = model.permissionNotice, let isPermissionGranted else { return }
        if case .accessibility(let appName) = notice.requirement,
           let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }
        if isPermissionGranted(notice.kind) {
            clearPermissionNotice()
        }
    }

    func clearPermissionNotice() {
        guard model.permissionNotice != nil else { return }
        model.permissionNotice = nil
        scheduleLayout()
    }

    func clearPermissionNotice(ifMatching kind: PermissionKind) {
        guard model.permissionNotice?.kind == kind else { return }
        model.permissionNotice = nil
        scheduleLayout()
    }

    func agentMissingPermission(_ requirement: PermissionRequirement, instruction: String?) {
        onMissingPermission?(requirement, instruction)
    }

    func preserveDraftIfEmpty(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        skipNextReturnResign = true
        if model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.input = trimmed
            // Kept for setup (AI skipped, a missing key) or a check: they stay until the user sends them again.
            restoredForPreviousConnection = nil
        }
    }

    /// Words a connection that is gone never got (`AgentUI.agentInstructionNotSent`) go back into an empty field, for
    /// the user to send on their own; a newer draft wins. Until the user edits them, the next change of connection
    /// (`connectionChanged`) takes them away again: they are never offered to yet another account.
    func instructionNotSent(_ instruction: String) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.input = trimmed
        restoredForPreviousConnection = trimmed
        restoredConnection = currentConnection()
    }

    /// The connection a task would be held with now, as the agent reads it.
    private func currentConnection() -> ConnectionIdentity? {
        settings.agentSettings(keys: keys, codexAccounts: codexAccounts).connection
    }


    /// Words the recognizer committed. Idle: they show dimmed until the task starts. Busy: they steer the
    /// task, so they join the conversation as a follow-up.
    func voiceCommitted(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if model.phase.isBusy {
            model.append(.user, trimmed, isSteer: true)
            return
        }
        beginVoiceTranscribing(preview: trimmed)
    }

    func beginVoiceTranscribing(preview: String) {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.phase.isBusy else { return }
        model.settlingTranscript = trimmed
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(CommandBarTiming.settleTimeout)) } catch { return }
            self?.model.settlingTranscript = nil
        }
    }

    func clearVoiceTranscribing() {
        clearSettlingTranscript()
    }

    // MARK: - Astra clips

    /// The clip row while a clip is prepared, recorded or analyzed (nil once it ends). It stays until the
    /// clip ends, however long the analysis takes, and never touches the microphone's state.
    func setClipStatus(_ status: CommandBarClipStatus?) {
        if model.clipStatus != status { model.clipStatus = status }
        if status != nil { clearSettlingTranscript() }
    }

    /// Shows an Astra clip's description like a finished task's reply: on the Finished surface (or in the
    /// conversation while the bar is focused), with time to read it before it collapses. `autoShown`: the
    /// clip opened the bar, so it hides again once the description collapses. Display only: the text is
    /// never put in the field, sent to the agent or offered as an instruction to run again.
    func showClipResult(_ text: String, autoShown: Bool) {
        showResult(text, outcome: .described, autoShown: autoShown)
    }

    func showLocalFeedback(_ text: String, error: Bool) {
        clearSettlingTranscript()
        // A successful Hide or Start must not bring the dismissed bar back.
        guard !text.isEmpty, (isVisible || error), !hasPendingConfirmation else { return }
        if model.phase.isBusy {
            agentActivity(text)
        } else if error {
            show()
            agentError(text)
        } else {
            showResult(text, outcome: .local, autoShown: false)
        }
    }

    private func showResult(_ text: String, outcome: CommandBarOutcome, autoShown: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !model.phase.isBusy else { return }
        if model.permissionNotice != nil { model.permissionNotice = nil }
        if model.clipStatus != nil { model.clipStatus = nil }
        clearSettlingTranscript()
        model.append(.agent, trimmed, source: outcome)
        model.outcome = outcome
        let wasVisible = isVisible
        show()
        if !wasVisible || autoShown { model.autoShown = true }
        startCollapseTimer()
    }

    /// The user asked to stop the running task: it ends as Stopped rather than Done.
    func noteStopRequested() {
        model.stopRequested = true
    }

    private func clearSettlingTranscript() {
        settleTask?.cancel()
        settleTask = nil
        if model.settlingTranscript != nil { model.settlingTranscript = nil }
    }

    // MARK: - AgentUI

    func agentPhaseChanged(_ phase: AgentPhase) {
        let wasBusy = model.phase.isBusy
        if case .error = phase, model.phase != phase {
            // The agent reports the error message just before switching to `.error`: that message ended the task.
            model.taskErrorID = model.messages.last.flatMap { $0.role == .error ? $0.id : nil }
        }
        if model.phase != phase { model.phase = phase }
        if phase.isBusy {
            model.stoppedHeadlineOverride = nil
            pendingHandoverDecline = nil
            suppressAutoShowForHandoverDecline = false
            clearSettlingTranscript()
        } else {
            activityTask?.cancel()
            activityTask = nil
            pendingActivity = nil
            if model.activity != nil { model.activity = nil }
            if model.stopRequested {
                // Stopped by a double Escape the app's monitor saw first: the panel's own second press is
                // still coming and must not hide the bar. The arming lapses within the second.
                if model.escapeArmed { model.escapeArmed = false }
            } else {
                disarmEscape()
            }
        }
        if !phase.isBusy, let decline = pendingHandoverDecline {
            pendingHandoverDecline = nil
            let suppressed = suppressAutoShowForHandoverDecline
            suppressAutoShowForHandoverDecline = false
            model.outcome = .stopped
            let seconds = String(Int(handoverTimeoutSeconds))
            let headline = decline.reason == .noAnswer
                ? L10n.format("limit.stopped_no_answer", seconds, decline.successorName)
                : L10n.format("limit.stopped", decline.successorName)
            model.stoppedHeadlineOverride = headline
            postAnnouncement(headline)
            if !suppressed && !isVisible {
                model.autoShown = true
                show()
            }
            startCollapseTimer()
            return
        }
        guard wasBusy, !phase.isBusy else { return }
        if case .error = phase {
            // A task-ending error comes back on screen by itself, then collapses again.
            if !isVisible {
                model.autoShown = true
                show()
                startCollapseTimer()
            }
            return
        }
        model.outcome = model.stopRequested ? .stopped : .done
        if !isVisible && model.latestReply != nil && !model.stopRequested && !showsReplyElsewhere() {
            // The task's final reply comes back on screen by itself (never with the keyboard).
            model.autoShown = true
            show()
        }
        startCollapseTimer()
    }

    func agentActivity(_ text: String?) {
        // Headlines change at most every 0.25 s, so quick steps don't flicker.
        pendingActivity = text
        let now = ProcessInfo.processInfo.systemUptime
        let wait = lastActivityUptime + CommandBarTiming.headlineMinInterval - now
        if wait <= 0 {
            flushActivity()
        } else if activityTask == nil {
            activityTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                self?.flushActivity()
            }
        }
    }

    private func flushActivity() {
        activityTask = nil
        lastActivityUptime = ProcessInfo.processInfo.systemUptime
        if model.activity != pendingActivity { model.activity = pendingActivity }
    }

    func agentSaying(_ text: String?) {
        model.showReplyPreview(text, joinReply: model.phase.isBusy)
    }

    func agentSaid(_ text: String) {
        model.append(.agent, text, joinReply: model.phase.isBusy)
        // A reply that arrives after the task ended: show it if minimized.
        if !model.phase.isBusy, model.outcome != nil, !isVisible, !showsReplyElsewhere() {
            model.autoShown = true
            show()
            startCollapseTimer()
        }
    }

    func agentError(_ text: String) {
        if let kind = pendingHandoverErrorKind {
            pendingHandoverErrorKind = nil
            switch kind {
            case .bothFailed:
                let info = pendingBothFailedInfo
                pendingBothFailedInfo = nil
                model.errorKind = .bothFailed
                let detail: String
                if let info {
                    let primaryLine: String
                    if let limitedProvider = info.limitedProvider {
                        primaryLine = HandoverLimitFormatting.exhaustedReason(
                            for: limitedProvider,
                            resetsAt: info.resetsAt,
                            resetDateIsTrusted: info.resetDateIsTrusted,
                            now: nowDate(),
                            language: L10n.currentLanguage
                        )
                    } else {
                        primaryLine = info.primaryReason
                    }
                    detail = "\(primaryLine)\n\(info.successorReason)"
                } else {
                    detail = text
                }
                model.append(.error, detail)
                postAnnouncement("\(L10n.tr("bar.headline.error_task")). \(detail)")
            case let .unknownCritical(operations, successorName):
                model.errorKind = .unknownCritical(operations: operations, successorName: successorName)
                let detail = L10n.format("limit.check.detail", successorName)
                model.append(.error, detail)
                let headline = HandoverLimitFormatting.unknownCriticalHeadline(for: operations,
                                                                               language: L10n.currentLanguage)
                postAnnouncement("\(headline). \(detail)")
            case .limitNoSuccessor:
                model.errorKind = .limitNoSuccessor
                model.append(.error, text)
                postAnnouncement("\(L10n.tr("bar.headline.error_task")). \(text)")
            case .standard:
                model.errorKind = .standard
                model.append(.error, text)
            }
            return
        }
        model.errorKind = .standard
        model.append(.error, text)
    }

    func agentDismissConfirmation() {
        resolveConfirmation(false, restoreFocus: false)
    }

    func agentConfirm(_ question: String) async -> Bool {
        await agentConfirm(question, answer: .plain, prompt: nil, source: .app)
    }

    func agentConfirm(_ question: String, answer: ConsentAnswer) async -> Bool {
        await agentConfirm(question, answer: answer, prompt: nil, source: .app)
    }

    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?) async -> Bool {
        await agentConfirm(question, answer: answer, prompt: prompt, source: .app)
    }

    func agentConfirm(_ question: String, answer: ConsentAnswer, prompt: ConsentPrompt?, source: ConsentSource) async -> Bool {
        if Task.isCancelled { return false }
        // Hide BEFORE clearing a previous card or showing a new question whenever either surface is excluded.
        let decisionTarget = targetSharingType(forDecision: true, isAppleSpeech: false)
        let barTarget = targetSharingType(forDecision: false)
        if decisionTarget == .none || barTarget == .none {
            hidePanelFromCaptureImmediately()
        }
        // A newer confirmation supersedes (declines) any pending one and inherits its focus state.
        let wasKey = confirmContinuation != nil ? wasKeyBeforeConfirm : (isVisible && isKey)
        isTransitioningCaptureContent = true
        resolveConfirmation(false, restoreFocus: false, forReplacement: true)
        // One card at a time: the question replaces the Apple Speech, Standby, or Skill Start card.
        cancelAppleSpeechConsent(forReplacement: true)
        cancelStandbyConsent(forReplacement: true)
        resolveSkillStartConsent(.declined, restoreFocus: false, forReplacement: true)
        resolveHandover(.stop, restoreFocus: false, forReplacement: true)
        let token = UUID()
        let shownAt = uptime()
        confirmToken = token
        wasKeyBeforeConfirm = wasKey
        confirmShownUptime = shownAt
        model.confirmationID = token
        noteQuestionVisibilityChanged()
        if model.confirmationAttemptRefused { model.confirmationAttemptRefused = false }
        if model.confirmationVoiceRefusal != nil { model.confirmationVoiceRefusal = nil }
        model.confirmationAnswer = answer
        model.confirmationPrompt = prompt
        model.confirmationSource = source
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.confirmation = question
        }
        isTransitioningCaptureContent = false
        applyCaptureVisibility(contentChanged: true)
        // Never grab the keyboard to ask: keys the user meant for another app (a Return included)
        // would land on the card. It is answered with a deliberate click/Space, or a fresh Return / Escape
        // once the user has focused the panel themselves.
        if wasKey { focusInput() } else { show() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, confirmToken == token else {
                    if confirmToken == token {
                        resolveConfirmation(false, restoreFocus: false)
                    }
                    continuation.resume(returning: false)
                    return
                }
                confirmContinuation = continuation
                let timeout = max(0, confirmationTimeout)
                let sleep = sleepForConfirmationTimeout
                confirmTimeoutTask = Task { @MainActor [weak self] in
                    do { try await sleep(timeout) } catch { return }
                    guard let self, self.confirmToken == token else { return }
                    self.expireConfirmation(id: token)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.confirmToken == token else { return }
                self.resolveConfirmation(false)
            }
        }
    }

    func agentMetrics(_ metrics: TurnMetrics) {
        model.metrics = metrics
    }

    func clearConversation() {
        collapseTask?.cancel()
        model.resetConversation(instruction: nil)
        model.outcome = nil
        model.taskErrorID = nil
        model.metrics = nil
        clearSettlingTranscript()
        onConversationCleared()
        showNewThreadNotice()
        refocusAfterMenu()
    }

    /// The connection behind the conversation is gone (another account or server): nothing said there stays on show
    /// or is offered again, only `unsent` words that never reached it. The user's draft, words kept for setup and the
    /// notes stay; words the previous change put back (`instructionNotSent`) and nobody edited since go.
    func connectionChanged(unsent: String?) {
        resolveConfirmation(false, restoreFocus: false)
        resolveHandover(.stop, restoreFocus: false)
        if let restored = restoredForPreviousConnection {
            restoredForPreviousConnection = nil
            if model.input == restored { model.input = "" }
        }
        clearConversation()
        if let unsent { model.append(.user, unsent) }
    }

    private func requestNewConversation() {
        guard !hasPendingConfirmation else { return }
        guard !model.phase.isBusy else {
            agentActivity(LocalCommandRouter.Messages.busyNewConversation)
            return
        }
        delegate?.panelRequestedNewConversation()
    }

    private func showNewThreadNotice() {
        newThreadNoticeTask?.cancel()
        model.newThreadNotice = true
        newThreadNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            guard let self else { return }
            self.newThreadNoticeTask = nil
            if self.model.newThreadNotice { self.model.newThreadNotice = false }
        }
    }

    private func clearNewThreadNotice() {
        newThreadNoticeTask?.cancel()
        newThreadNoticeTask = nil
        if model.newThreadNotice { model.newThreadNotice = false }
    }

    func agentTaskStarted(_ instruction: String) {
        clearNewThreadNotice()
        if model.permissionNotice != nil { model.permissionNotice = nil }
        if !model.phase.isBusy { model.taskDragged = false }
        model.historyExpanded = false
        model.showsEffortDial = false
        // A failed instant command retries through the model while the same task is still active.
        if !model.phase.isBusy || model.messages.last?.role != .user || model.messages.last?.text != instruction {
            model.append(.user, instruction)
        }
        activityTask?.cancel()
        activityTask = nil
        pendingActivity = nil
        model.activity = nil
        model.metrics = nil
        model.outcome = nil
        model.stopRequested = false
        model.errorDismissed = false
        model.errorKind = .standard
        model.stoppedHeadlineOverride = nil
        pendingHandoverErrorKind = nil
        pendingBothFailedInfo = nil
        pendingHandoverDecline = nil
        suppressAutoShowForHandoverDecline = false
        disarmEscape()
        clearSettlingTranscript()
        model.taskStartedAt = Date()
        // A bar that is on screen when a task starts is the user's (it came back for the last task, then
        // they used it): it must not hide itself when this task's Finished state collapses.
        model.autoShown = false
        collapseTask?.cancel()
        collapseTask = nil
        // Typed or spoken, the task acts in the user's app: the keyboard must not stay in the panel.
        resignKeyFocus()
    }

    // MARK: - Finished

    /// Collapses Finished after max(8 s, words / 3.5 s), at most 30 s, counting only while the bar is
    /// neither hovered nor focused. A bar that came back by itself hides again.
    private func startCollapseTimer() {
        collapseTask?.cancel()
        collapseTask = Task { @MainActor [weak self] in
            var elapsed: TimeInterval = 0
            let tick: TimeInterval = 0.25
            while true {
                do { try await Task.sleep(for: .seconds(tick)) } catch { return }
                guard let self else { return }
                // A bar that came back by itself never hides a pending decision card under the user's eyes.
                if self.model.isListening || self.model.historyExpanded || self.model.showsEffortDial
                    || self.hasPendingConfirmation { elapsed = 0 }
                else if !(self.model.isHovered || self.model.panelIsKey) { elapsed += tick }
                // Reading time for what is on show: the error's message, otherwise the final reply.
                let shown = self.model.surface == .error ? self.model.newestError?.text : self.model.latestReply?.text
                let words = CommandBarTiming.wordCount(shown)
                if elapsed >= CommandBarTiming.collapseDelay(words: words) { break }
            }
            guard let self else { return }
            self.collapseTask = nil
            if self.model.outcome != nil { self.model.outcome = nil }
            if self.model.autoShown {
                self.model.autoShown = false
                self.hide()
            }
        }
    }

    // MARK: - Keys

    private func handleReturn() {
        let text = model.input.trimmingCharacters(in: .whitespacesAndNewlines)
        // The Apple Speech, Standby, and Skill Start cards have no field: Return never allows, declines or sends.
        if model.appleSpeechRequestID != nil { return }
        if model.standbyConsentCard != nil {
            model.standbyConsentCard?.attemptRefused = true
            return
        }
        if model.skillStartCard != nil {
            model.skillStartCard?.attemptRefused = true
            return
        }
        // The handover card has no field: Return NEVER approves. Only an unmodified Return on focused Stop stops.
        if model.handoverOffer != nil {
            let rawEvent = currentInputEvent()
            if let rawEvent, UISyntheticInputFilter.isSynthetic(rawEvent) {
                if model.handoverNotice != .attemptRefused { model.handoverNotice = .attemptRefused }
                return
            }
            if model.handoverFocus == .stop,
               let rawEvent,
               rawEvent.type == .keyDown,
               (rawEvent.keyCode == 36 || rawEvent.keyCode == 76),
               rawEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               !rawEvent.isARepeat {
                resolveHandover(.stop)
                return
            }
            if model.handoverNotice != .attemptRefused { model.handoverNotice = .attemptRefused }
            return
        }
        if confirmContinuation != nil {
            let rawEvent = currentInputEvent()
            if let rawEvent, UISyntheticInputFilter.isSynthetic(rawEvent) {
                if !model.confirmationAttemptRefused { model.confirmationAttemptRefused = true }
                return
            }
            guard text.isEmpty else {
                guard !containsPrivateSkillCommand(model.input) else {
                    model.confirmationAttemptRefused = true
                    return
                }
                // Typed words answer the card as a steer, never as a yes: decline it, then send them.
                model.input = ""
                resolveConfirmation(false, restoreFocus: false)
                if model.phase.isBusy { model.append(.user, text, isSteer: true) }
                delegate?.panelSubmitted(text)
                resignKeyFocus()
                return
            }
            // On Cancel, Return can only mean Cancel.
            if model.confirmationFocus == .cancel, model.input.isEmpty {
                resolveConfirmation(false)
                return
            }
            // Only an empty field approves (whitespace is just cleared).
            guard model.input.isEmpty else {
                model.input = ""
                return
            }
            let now = uptime()
            if let shownAt = confirmShownUptime,
               ActionConfirmationInput.isExpired(shownAt: shownAt, now: now, timeout: confirmationTimeout) {
                if let token = confirmToken { expireConfirmation(id: token) } else { resolveConfirmation(false) }
                return
            }
            guard model.confirmationAnswer.allowsReturn,
                  isVisible,
                  isKey,
                  model.surface == .confirming,
                  model.appleSpeechRequestID == nil,
                  let shownAt = confirmShownUptime,
                  ActionConfirmationInput.admitsReturn(
                      rawEvent.map(ActionConfirmationInput.init(event:)),
                      shownAt: shownAt,
                      now: now,
                      minimumAge: Self.confirmReturnDelay,
                      timeout: confirmationTimeout
                  ) else {
                if !model.confirmationAttemptRefused { model.confirmationAttemptRefused = true }
                return
            }
            resolveConfirmation(true)
            return
        }
        // A picked model is still being checked: Return and Send keep the words in the field (and the keyboard).
        guard !isCheckingModel else { return }
        guard !text.isEmpty else { return }
        // Local `/` skill command: handled before alias expansion and model submission, never losing `input` on refusal.
        if isSkillLauncherEnabled(), SkillInvocationParser.isSlashInput(model.input) {
            handleSkillSlashReturn()
            return
        }
        // Words put back for the user and not edited since, while the key, account or server changed again: they never
        // go to that one (the agent would only learn of the change once the task started). They go, as with
        // `connectionChanged`, and the bar says why.
        if let restored = restoredForPreviousConnection, model.input == restored,
           !ConnectionIdentity.continues(restoredConnection, currentConnection()) {
            restoredForPreviousConnection = nil
            model.input = ""
            model.append(.error, L10n.tr("agent.error.connection_changed"))
            return
        }
        skipNextReturnResign = false
        restoredForPreviousConnection = nil
        model.input = ""
        // A steer joins the conversation right away (the agent reads it at its next step).
        if model.phase.isBusy, !containsPrivateSkillCommand(text) { model.append(.user, text, isSteer: true) }
        model.errorDismissed = true
        if model.permissionNotice != nil { model.permissionNotice = nil }
        delegate?.panelSubmitted(text)
        // The agent acts in the user's app next (a steer included): hand the keyboard back unless AI setup opened.
        if skipNextReturnResign {
            skipNextReturnResign = false
        } else {
            resignKeyFocus()
        }
    }

    /// Escape (see `CommandBarEscapeArming.handlePress`): declines a pending confirmation; two presses within
    /// 1 s stop a busy task (the first shows "Esc again to stop"); clears the field; dismisses an error; on an
    /// idle bar, hides it.
    private func handleEscape() {
        if let rawEvent = currentInputEvent(), UISyntheticInputFilter.isSynthetic(rawEvent) {
            return
        }
        if model.showsEffortDial && !hasPendingConfirmation {
            model.showsEffortDial = false
            refocusAfterMenu()
            return
        }
        // The Apple Speech or Standby card closes without an answer: nothing is saved, microphone stays closed.
        if model.appleSpeechRequestID != nil {
            cancelAppleSpeechConsent()
            return
        }
        if model.standbyConsentCard != nil {
            cancelStandbyConsent(cancelDownload: true)
            return
        }
        if model.skillStartCard != nil {
            resolveSkillStartConsent(.declined)
            return
        }
        // The handover card stops immediately on Escape (nothing goes to the successor), and ends any active recording.
        if model.handoverOffer != nil {
            if model.isListening || model.clipStatus != nil {
                delegate?.panelCancelledVoice()
            }
            resolveHandover(.stop)
            return
        }
        // Dismiss the local `/` skill list WITHOUT losing `model.input`.
        if confirmContinuation == nil, model.isShowingSkillSlash {
            dismissSkillSlashList(byEscape: true)
            return
        }
        // A confirmation is answered first. Then the microphone goes off: a model check may have started by itself
        // (`CodexStartupCheck`), so it must never take the Escape meant for listening.
        if confirmContinuation == nil, model.isListening || model.clipStatus != nil {
            delegate?.panelCancelledVoice()
            return
        }
        // Escape gives up the model check and nothing else (the field stays).
        if confirmContinuation == nil, isCheckingModel {
            cancelModelCheck()
            return
        }
        if model.usesHybridCard && model.historyExpanded {
            model.historyExpanded = false
            return
        }
        let result = escapeArming.handlePress(at: uptime(),
                                              confirming: confirmContinuation != nil,
                                              busy: model.phase.isBusy,
                                              hasInput: !model.input.isEmpty,
                                              showsError: model.surface == .error)
        if result.declineConfirmation {
            resolveConfirmation(false)
            return
        }
        if result.stopTask {
            disarmEscape()
            delegate?.panelRequestedStop()
            return
        }
        if result.consumedByStop {
            disarmEscape()
            return
        }
        if result.armStop {
            model.escapeArmed = true
            escapeDisarmTask?.cancel()
            escapeDisarmTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(CommandBarEscapeArming.window)) } catch { return }
                self?.disarmEscape()
            }
        }
        if result.clearInput {
            model.input = ""
        } else if model.permissionNotice != nil {
            clearPermissionNotice()
        } else if result.dismissError {
            model.errorDismissed = true
        } else if result.hide {
            hide()
        }
    }

    private func disarmEscape() {
        escapeDisarmTask?.cancel()
        escapeDisarmTask = nil
        escapeArming.reset()
        if model.escapeArmed { model.escapeArmed = false }
    }

    /// ⌘D switches between voice and typing; the draft stays in the field either way.
    private func toggleVoiceFromKeyboard() {
        let wasListening = model.isListening
        model.onToggleVoice()
        guard wasListening else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { _ = self?.focusField() }
        }
    }

    /// The global shortcut: ⌘D from any app. The bar comes up without the keyboard, so typing in the user's
    /// app goes on. A question waiting for an answer covers the listening state, so nothing starts under it.
    func toggleConversation() {
        guard model.isListening || !hasPendingConfirmation else { return }
        show()
        toggleVoiceFromKeyboard()
    }

    /// Tab, Space, Return and Escape for the card's buttons. Any other event goes its usual way.
    private func handleConfirmationEvent(_ event: NSEvent) -> Bool {
        if model.handoverOffer != nil, let id = handoverToken, isKey, model.surface == .confirming {
            return handleHandoverEvent(event, id: id)
        }
        if model.skillStartCard != nil, let id = skillStartToken, isKey, model.surface == .confirming {
            return handleSkillStartEvent(event, id: id)
        }
        guard confirmContinuation != nil, let id = confirmToken, isKey, model.surface == .confirming else { return false }
        if event.type == .leftMouseDown, model.confirmationFocus != nil { model.confirmationFocus = nil }
        guard event.type == .keyDown, model.input.isEmpty, !panel.isComposingText,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        if event.keyCode == 48 {
            moveConfirmationFocus(back: event.modifierFlags.contains(.shift))
            return true
        }
        guard let button = model.confirmationFocus else { return false }
        switch event.keyCode {
        case 49: answerConfirmation(id, approved: button == .approve)
        case 36, 76: handleReturn()
        case 53: handleEscape()
        default: return false
        }
        return true
    }

    /// The field, Cancel, the approving button, and around again.
    private func moveConfirmationFocus(back: Bool) {
        let stops: [ConfirmationButton?] = [nil] + ConfirmationButton.allCases
        let now = stops.firstIndex(of: model.confirmationFocus) ?? 0
        let next = stops[(now + (back ? stops.count - 1 : 1)) % stops.count]
        if next == nil {
            focusField()
        } else {
            // The field must not take a Space meant for the button.
            panel.makeFirstResponder(nil)
        }
        model.confirmationFocus = next
    }

    /// Answers the confirmation card matching `id`.
    /// - An answer for a previous or withdrawn card changes nothing.
    /// - Declining always works immediately unless driven by synthetic agent input.
    /// - Approving requires the current visible card, within its 60 s reading window, and conscious human input
    ///   (fresh click, fresh Space, or VoiceOver press after `confirmReturnDelay`). An expired card resolves as declined.
    private func answerConfirmation(_ id: UUID, approved: Bool) {
        guard confirmContinuation != nil, confirmToken == id else { return }
        let rawEvent = currentInputEvent()
        if let rawEvent, UISyntheticInputFilter.isSynthetic(rawEvent) {
            if approved, !model.confirmationAttemptRefused { model.confirmationAttemptRefused = true }
            return
        }
        guard approved else {
            resolveConfirmation(false)
            return
        }
        let now = uptime()
        if let shownAt = confirmShownUptime,
           ActionConfirmationInput.isExpired(shownAt: shownAt, now: now, timeout: confirmationTimeout) {
            expireConfirmation(id: id)
            return
        }
        guard isVisible,
              model.surface == .confirming,
              model.appleSpeechRequestID == nil,
              let shownAt = confirmShownUptime,
              ActionConfirmationInput.admitsButton(
                  rawEvent.map(ActionConfirmationInput.init(event:)),
                  shownAt: shownAt,
                  now: now,
                  voiceOver: isVoiceOverRunning(),
                  minimumAge: Self.confirmReturnDelay,
                  timeout: confirmationTimeout
              ) else {
            if !model.confirmationAttemptRefused { model.confirmationAttemptRefused = true }
            return
        }
        resolveConfirmation(true)
    }

    private func expireConfirmation(id: UUID) {
        guard confirmToken == id else { return }
        resolveConfirmation(false)
    }

    /// Resumes the pending `agentConfirm`. With `restoreFocus`, hands the keyboard back to the
    /// frontmost app after an approval (the agent acts there next), or after a decline if the
    /// panel only became key to answer.
    private func resolveConfirmation(_ approved: Bool, restoreFocus: Bool = true,
                                     forReplacement: Bool = false) {
        confirmTimeoutTask?.cancel()
        confirmTimeoutTask = nil
        let continuation = confirmContinuation
        let hadConfirmation = continuation != nil || confirmToken != nil || model.confirmation != nil
        let hasAppleSpeech = model.appleSpeechRequestID != nil
        if !forReplacement, hadConfirmation {
            let nextTarget = targetSharingType(forDecision: hasAppleSpeech, isAppleSpeech: hasAppleSpeech)
            // Hide BEFORE clearing the confirmation card so ordinary content is never exposed while `.readOnly`.
            if nextTarget == .none {
                hidePanelFromCaptureImmediately()
            }
            isTransitioningCaptureContent = true
        }
        if hadConfirmation {
            decisionClearedUptime = uptime()
            noteQuestionVisibilityChanged()
        }
        confirmContinuation = nil
        confirmToken = nil
        confirmShownUptime = nil
        if model.confirmationID != nil { model.confirmationID = nil }
        if model.confirmationAttemptRefused { model.confirmationAttemptRefused = false }
        if model.confirmationVoiceRefusal != nil { model.confirmationVoiceRefusal = nil }
        if model.confirmation != nil { model.confirmation = nil }
        if model.confirmationPrompt != nil { model.confirmationPrompt = nil }
        if model.confirmationSource != .app { model.confirmationSource = .app }
        if model.confirmationFocus != nil { model.confirmationFocus = nil }
        if model.confirmationAnswer != .plain { model.confirmationAnswer = .plain }
        if !forReplacement {
            if hadConfirmation {
                isTransitioningCaptureContent = false
                applyCaptureVisibility(contentChanged: true)
            } else {
                applyCaptureVisibility()
            }
        }
        guard let continuation else { return }
        continuation.resume(returning: approved)
        if restoreFocus && (approved || !wasKeyBeforeConfirm) { resignKeyFocus() }
    }

    /// Tab, Space, Return, and Escape on the handover card. No text field exists, so Return never approves.
    private func handleHandoverEvent(_ event: NSEvent, id: UUID) -> Bool {
        if event.type == .leftMouseDown, model.handoverFocus != nil { model.handoverFocus = nil }
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if event.keyCode == 48, mods.isEmpty {
            moveHandoverFocus(back: event.modifierFlags.contains(.shift))
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            handleReturn()
            return true
        }
        if event.keyCode == 53, mods.isEmpty {
            handleEscape()
            return true
        }
        if event.keyCode == 49, mods.isEmpty {
            guard !event.isARepeat, let button = model.handoverFocus else { return true }
            switch button {
            case .stop: answerHandover(id, choice: .stop)
            case .untilReset: answerHandover(id, choice: .untilReset)
            case .thisTask: answerHandover(id, choice: .thisTaskOnly)
            }
            return true
        }
        // Keep Cmd shortcuts (e.g. Cmd+Q, Cmd+,) working; swallow plain typing so nothing leaks.
        return mods.isEmpty
    }

    /// Cycles Tab focus across enabled handover buttons (`stop`, `untilReset`, `thisTask`).
    private func moveHandoverFocus(back: Bool) {
        let isReady = model.handoverOffer?.readiness == .ready
        let stops: [HandoverButton] = isReady ? [.stop, .untilReset, .thisTask] : [.stop]
        let next: HandoverButton
        if let current = model.handoverFocus, let index = stops.firstIndex(of: current) {
            next = stops[(index + (back ? stops.count - 1 : 1)) % stops.count]
        } else {
            next = back ? stops[stops.count - 1] : stops[0]
        }
        model.handoverFocus = next
    }

    // MARK: - Plan-limit handover card (Preview 10)

    func agentAskHandover(_ offer: HandoverOffer) async -> HandoverChoice {
        if Task.isCancelled { return .stop }
        let decisionTarget = targetSharingType(forDecision: true, isAppleSpeech: false, isHandover: true)
        let barTarget = targetSharingType(forDecision: false)
        if decisionTarget == .none || barTarget == .none {
            hidePanelFromCaptureImmediately()
        }
        let wasKey = handoverContinuation != nil ? wasKeyBeforeHandover : (confirmContinuation != nil ? wasKeyBeforeConfirm : (isVisible && isKey))
        isTransitioningCaptureContent = true
        resolveConfirmation(false, restoreFocus: false, forReplacement: true)
        cancelAppleSpeechConsent(forReplacement: true)
        cancelStandbyConsent(forReplacement: true)
        resolveSkillStartConsent(.declined, restoreFocus: false, forReplacement: true)
        resolveHandover(.stop, restoreFocus: false, forReplacement: true)

        let token = UUID()
        let shownAt = uptime()
        handoverToken = token
        wasKeyBeforeHandover = wasKey
        handoverShownUptime = shownAt
        handoverReadyUptime = (offer.readiness == .ready) ? shownAt : nil
        handoverTimeoutSeconds = max(1, offer.timeoutSeconds)
        model.handoverRequestID = token
        noteQuestionVisibilityChanged()
        model.handoverNotice = .none
        model.handoverFocus = nil
        model.handoverShownAtDate = nowDate()
        model.handoverCountdownBucket = HandoverLimitFormatting.countdownBucket(
            remainingSeconds: handoverTimeoutSeconds,
            timeoutSeconds: handoverTimeoutSeconds
        )
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.handoverOffer = offer
        }
        isTransitioningCaptureContent = false
        applyCaptureVisibility(contentChanged: true)
        startHandoverCountdown(token: token, timeoutSeconds: handoverTimeoutSeconds)
        if wasKey { focusInput() } else { show() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, handoverToken == token else {
                    if handoverToken == token {
                        resolveHandover(.stop, restoreFocus: false)
                    }
                    continuation.resume(returning: .stop)
                    return
                }
                handoverContinuation = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.handoverToken == token else { return }
                self.resolveHandover(.stop, restoreFocus: false)
            }
        }
    }

    func agentHandoverReadinessChanged(_ state: HandoverReadinessState) {
        guard var offer = model.handoverOffer else { return }
        let wasReady = offer.readiness == .ready
        offer.readiness = state
        model.handoverOffer = offer
        switch state {
        case .ready:
            if !wasReady {
                handoverReadyUptime = uptime()
            }
        case .checking, .failed:
            handoverReadyUptime = nil
            if model.handoverFocus == .untilReset || model.handoverFocus == .thisTask {
                model.handoverFocus = nil
            }
        }
    }

    func agentHandoverStatus(_ notice: HandoverNotice) {
        switch notice {
        case .finishingCurrentStep:
            agentActivity(L10n.tr("limit.activity.finishing_step"))
        case let .takingOver(successor):
            agentActivity(L10n.format("limit.activity.taking_over", successor.providerName))
            model.appendHandoverLine(successorName: successor.providerName)
        case .chooseOnCard:
            if model.handoverOffer != nil {
                model.handoverNotice = .chooseOnCard
            }
        case let .readinessFailed(reason):
            if var offer = model.handoverOffer {
                offer.readiness = .failed(reason)
                model.handoverOffer = offer
                handoverReadyUptime = nil
                if model.handoverFocus == .untilReset || model.handoverFocus == .thisTask {
                    model.handoverFocus = nil
                }
            }
        case let .unknownCriticalOutcome(operations, successor):
            pendingHandoverErrorKind = .unknownCritical(operations: operations, successorName: successor.providerName)
        case let .declined(successor, reason):
            pendingHandoverDecline = (successor.providerName, reason)
        case let .bothFailed(primaryReason, successorReason, limitedProvider, resetsAt, resetDateIsTrusted):
            pendingHandoverErrorKind = .bothFailed
            pendingBothFailedInfo = (primaryReason, successorReason, limitedProvider, resetsAt, resetDateIsTrusted)
        case .limitReachedNoSuccessor:
            pendingHandoverErrorKind = .limitNoSuccessor
        }
    }

    func agentHandoverSubstitutionChanged(_ substitution: HandoverSubstitution?) {
        substitutionExpiryTask?.cancel()
        substitutionExpiryTask = nil
        if let substitution,
           substitution.scope == .untilReset,
           nowDate() >= substitution.resetsAt.addingTimeInterval(AgentHandoverStore.returnBufferInterval) {
            if model.activeSubstitution != nil { model.activeSubstitution = nil }
            return
        }
        if model.activeSubstitution != substitution {
            model.activeSubstitution = substitution
        }
        if let substitution, substitution.scope == .untilReset {
            scheduleSubstitutionExpiry(for: substitution)
        }
    }

    /// Withdraws the open handover card as `.stop` (e.g. Escape from outside, Stop, hiding).
    func cancelHandover() {
        resolveHandover(.stop)
    }

    /// Clears `model.activeSubstitution` once `resetsAt + 1 min` has passed.
    func pruneExpiredSubstitution() {
        guard let sub = model.activeSubstitution, sub.scope == .untilReset else { return }
        if nowDate() >= sub.resetsAt.addingTimeInterval(AgentHandoverStore.returnBufferInterval) {
            substitutionExpiryTask?.cancel()
            substitutionExpiryTask = nil
            model.activeSubstitution = nil
            onSubstitutionExpired()
        }
    }

    private func scheduleSubstitutionExpiry(for substitution: HandoverSubstitution) {
        let expiresAt = substitution.resetsAt.addingTimeInterval(AgentHandoverStore.returnBufferInterval)
        let delay = max(0, expiresAt.timeIntervalSince(nowDate()))
        substitutionExpiryTask?.cancel()
        substitutionExpiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.pruneExpiredSubstitution()
        }
    }

    private func startHandoverCountdown(token: UUID, timeoutSeconds: TimeInterval) {
        handoverCountdownTask?.cancel()
        let sleep = sleepForHandoverCountdown
        handoverCountdownTask = Task { @MainActor [weak self] in
            while let self, self.handoverToken == token, let shownAt = self.handoverShownUptime {
                let remaining = max(0, timeoutSeconds - (self.uptime() - shownAt))
                let bucket = HandoverLimitFormatting.countdownBucket(remainingSeconds: remaining,
                                                                     timeoutSeconds: timeoutSeconds)
                if self.model.handoverCountdownBucket != bucket {
                    self.model.handoverCountdownBucket = bucket
                }
                guard let wait = HandoverLimitFormatting.delayUntilNextBucket(remainingSeconds: remaining,
                                                                              timeoutSeconds: timeoutSeconds) else {
                    return
                }
                do { try await sleep(wait) } catch { return }
            }
        }
    }

    private func answerHandover(_ id: UUID, choice: HandoverChoice) {
        guard handoverContinuation != nil, handoverToken == id else { return }
        let rawEvent = currentInputEvent()
        if let rawEvent, UISyntheticInputFilter.isSynthetic(rawEvent) {
            if choice != .stop, model.handoverNotice != .attemptRefused {
                model.handoverNotice = .attemptRefused
            }
            return
        }
        guard choice != .stop else {
            resolveHandover(.stop)
            return
        }
        guard isVisible,
              model.surface == .confirming,
              model.handoverOffer?.readiness == .ready,
              let shownAt = handoverShownUptime,
              let readyAt = handoverReadyUptime else {
            if model.handoverNotice != .attemptRefused { model.handoverNotice = .attemptRefused }
            return
        }
        let now = uptime()
        if now - shownAt >= handoverTimeoutSeconds {
            resolveHandover(.stop)
            return
        }
        let input = rawEvent.map(DeliberateDecisionInput.init(event:))
        let voiceOver = isVoiceOverRunning()
        // Double 0.4 s guard: counted from card appearance AND again from when the approval buttons became active.
        let passedShowGuard = DeliberateDecisionInput.admits(input, shownAt: shownAt, now: now,
                                                             voiceOver: voiceOver, minimumAge: Self.confirmReturnDelay)
        let passedReadyGuard = DeliberateDecisionInput.admits(input, shownAt: readyAt, now: now,
                                                              voiceOver: voiceOver, minimumAge: Self.confirmReturnDelay)
        guard passedShowGuard && passedReadyGuard else {
            if model.handoverNotice != .attemptRefused { model.handoverNotice = .attemptRefused }
            return
        }
        resolveHandover(choice)
    }

    private func resolveHandover(_ choice: HandoverChoice, restoreFocus: Bool = true,
                                 forReplacement: Bool = false) {
        handoverCountdownTask?.cancel()
        handoverCountdownTask = nil
        let continuation = handoverContinuation
        let hadHandover = continuation != nil || handoverToken != nil || model.handoverOffer != nil
        let otherDecision = confirmContinuation != nil || model.appleSpeechRequestID != nil
        if !forReplacement, hadHandover {
            if targetSharingType(forDecision: otherDecision, isAppleSpeech: model.appleSpeechRequestID != nil) == .none {
                hidePanelFromCaptureImmediately()
            }
            isTransitioningCaptureContent = true
        }
        if hadHandover {
            decisionClearedUptime = uptime()
            noteQuestionVisibilityChanged()
        }
        handoverContinuation = nil
        handoverToken = nil
        handoverShownUptime = nil
        handoverReadyUptime = nil
        if model.handoverRequestID != nil { model.handoverRequestID = nil }
        if model.handoverNotice != .none { model.handoverNotice = .none }
        if model.handoverFocus != nil { model.handoverFocus = nil }
        if model.handoverOffer != nil { model.handoverOffer = nil }
        if !forReplacement {
            if hadHandover {
                isTransitioningCaptureContent = false
                applyCaptureVisibility(contentChanged: true)
            } else {
                applyCaptureVisibility()
            }
        }
        guard let continuation else { return }
        continuation.resume(returning: choice)
        if restoreFocus && (choice != .stop || !wasKeyBeforeHandover) { resignKeyFocus() }
    }

    // MARK: - Apple Speech consent (R6)

    /// Asks whether the voice may go to Apple Speech, on the card in the confirmation's place (classic and hybrid bar),
    /// without taking the keyboard. The app calls it before the first attempt that could send audio off this Mac, with
    /// nothing listening yet; this never starts or resumes listening. Only a deliberate press on one of the card's
    /// buttons saves an answer (`answerAppleSpeechConsent`).
    ///
    /// One card at a time, and this one never pushes another aside: while a confirmation waits, nothing
    /// is asked (that card keeps its answer, and nothing is approved or declined by this call). A card that already asks
    /// keeps its id and its timing (a repeated shortcut doesn't make it newer).
    /// - Parameter afterDenial: the user asked to decide again (Settings, the bar's own hint) after declining. Without it
    ///   a saved `.denied` is final: the attempt gets no card.
    /// - Returns: the card's id; nil when nothing is asked: already `.granted`, `.denied` without `afterDenial`, or
    ///   another card waits.
    @discardableResult
    func requestAppleSpeechConsent(afterDenial: Bool = false) -> UUID? {
        switch settings.appleSpeechConsent {
        case .granted:
            cancelAppleSpeechConsent()
            return nil
        case .denied where !afterDenial:
            return nil
        case .denied, .undecided:
            break
        }
        if let id = model.appleSpeechRequestID { return id }
        guard confirmContinuation == nil, handoverContinuation == nil,
              skillStartContinuation == nil, model.skillStartCard == nil else { return nil }
        let wasKey = isVisible && isKey
        let id = UUID()
        let decisionTarget = targetSharingType(forDecision: true, isAppleSpeech: true)
        let barTarget = targetSharingType(forDecision: false)
        if decisionTarget == .none || barTarget == .none {
            hidePanelFromCaptureImmediately()
        }
        isTransitioningCaptureContent = true
        appleSpeechShownUptime = uptime()
        if model.appleSpeechAttemptRefused { model.appleSpeechAttemptRefused = false }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.appleSpeechRequestID = id
        }
        noteQuestionVisibilityChanged()
        isTransitioningCaptureContent = false
        applyCaptureVisibility(contentChanged: true)
        if wasKey { focusInput() } else { show() }
        return id
    }

    /// Withdraws the Apple Speech card, if any, saving nothing (the answer stays as it was). Escape, Stop, hiding the bar,
    /// another card and any change of the answer elsewhere do it too.
    func cancelAppleSpeechConsent(forReplacement: Bool = false) {
        let hadCard = model.appleSpeechRequestID != nil
        let hasConfirmation = confirmContinuation != nil || confirmToken != nil || model.confirmation != nil
        if !forReplacement, hadCard, targetSharingType(forDecision: hasConfirmation, isAppleSpeech: false) == .none {
            hidePanelFromCaptureImmediately()
        }
        if !forReplacement, hadCard {
            isTransitioningCaptureContent = true
        }
        if hadCard {
            decisionClearedUptime = uptime()
            noteQuestionVisibilityChanged()
        }
        appleSpeechShownUptime = nil
        if model.appleSpeechAttemptRefused { model.appleSpeechAttemptRefused = false }
        if model.appleSpeechVoiceRefusal != nil { model.appleSpeechVoiceRefusal = nil }
        if model.appleSpeechRequestID != nil { model.appleSpeechRequestID = nil }
        guard !forReplacement else { return }
        if hadCard {
            isTransitioningCaptureContent = false
            applyCaptureVisibility(contentChanged: true)
        } else {
            applyCaptureVisibility()
        }
    }

    private func admitsDeliberateInput(cardShownAt: TimeInterval?) -> Bool {
        DeliberateDecisionInput.admits(currentInputEvent().map(DeliberateDecisionInput.init(event:)),
                                       shownAt: cardShownAt, now: uptime(), voiceOver: isVoiceOverRunning(),
                                       minimumAge: Self.confirmReturnDelay)
    }

    /// The card's buttons. An answer for another (earlier, withdrawn) card changes nothing. Every answer saves a setting,
    /// so each needs the card on screen and a deliberate press (`admitsDeliberateInput`); any other press keeps the card
    /// up and saves nothing. No answer listens, repeats an earlier instruction, sends the draft or starts a task.
    private func answerAppleSpeechConsent(_ id: UUID, choice: AppleSpeechChoice) {
        guard model.appleSpeechRequestID == id else { return }
        guard isVisible, model.surface == .confirming, confirmContinuation == nil,
              admitsDeliberateInput(cardShownAt: appleSpeechShownUptime) else {
            if !model.appleSpeechAttemptRefused { model.appleSpeechAttemptRefused = true }
            return
        }
        cancelAppleSpeechConsent()
        switch choice {
        case .allow:
            settings.setAppleSpeechConsent(.granted)
            // Settings without preferences (a draft) save nothing: then there is nothing to tell.
            guard settings.appleSpeechConsent == .granted else { return }
            showAppleSpeechAllowedHint()
        case .type:
            settings.setAppleSpeechConsent(.denied)
            // The user chose typing: the caret goes to the end of the kept draft.
            focusInput()
        case .localOnly:
            settings.setAppleSpeechConsent(.denied)
            onUseLocalSpeech()
        }
    }

    /// After "Zezwól": the attempt that asked is not resumed, so the user starts a new one. Shown like local feedback (a
    /// headline while a task runs); the draft stays.
    private func showAppleSpeechAllowedHint() {
        let text = L10n.tr("speech.consent.allowed_hint")
        if model.phase.isBusy {
            agentActivity(text)
        } else {
            showResult(text, outcome: .local, autoShown: false)
        }
    }

    /// Shows the first-enable Standby card in the confirmation's place (classic and hybrid bar),
    /// without taking keyboard focus unless already key and without opening the microphone.
    /// Return never approves; only a deliberate click or Space on "Turn on" after 0.4 s opens the microphone.
    /// Expires after 60 s as "Not now", paused while the model is downloading or preparing.
    @discardableResult
    func requestStandbyConsent(
        modelStatus: StandbyModelStatus,
        unsupportedLanguageName: String?,
        downloadSize: String,
        onTurnOn: @escaping () -> Void,
        onDownload: @escaping () -> Void,
        onCancel: @escaping (_ cancelDownload: Bool) -> Void = { _ in }
    ) -> UUID? {
        if let existing = model.standbyConsentCard {
            standbyConsentCallbacks = (onTurnOn, onDownload, onCancel)
            updateStandbyConsentModelStatus(modelStatus, unsupportedLanguageName: unsupportedLanguageName)
            show()
            return existing.id
        }
        guard confirmContinuation == nil, model.appleSpeechRequestID == nil,
              skillStartContinuation == nil, model.skillStartCard == nil,
              handoverContinuation == nil, model.handoverOffer == nil else { return nil }
        let wasKey = isVisible && isKey
        let id = UUID()
        let decisionTarget = targetSharingType(forDecision: true, isAppleSpeech: true)
        let barTarget = targetSharingType(forDecision: false)
        if decisionTarget == .none || barTarget == .none {
            hidePanelFromCaptureImmediately()
        }
        isTransitioningCaptureContent = true
        standbyConsentShownUptime = uptime()
        standbyConsentCallbacks = (onTurnOn, onDownload, onCancel)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.standbyConsentCard = StandbyConsentCard(
                id: id,
                modelStatus: modelStatus,
                unsupportedLanguageName: unsupportedLanguageName,
                downloadSize: downloadSize
            )
        }
        noteQuestionVisibilityChanged()
        isTransitioningCaptureContent = false
        applyCaptureVisibility(contentChanged: true)
        if wasKey { focusInput() } else { show() }
        if !Self.isStandbyModelBusy(modelStatus) {
            scheduleStandbyConsentTimeout(id: id)
        } else {
            standbyConsentTimeoutTask?.cancel()
            standbyConsentTimeoutTask = nil
        }
        return id
    }

    /// Updates the model download/load status shown on an open Standby consent card without enabling standby
    /// automatically when a download finishes. Suspends the 60 s timeout while downloading/preparing and
    /// starts a fresh 60 s timeout once the model becomes ready or fails.
    func updateStandbyConsentModelStatus(_ status: StandbyModelStatus, unsupportedLanguageName: String?) {
        guard let card = model.standbyConsentCard else { return }
        let wasBusy = Self.isStandbyModelBusy(card.modelStatus)
        let nowBusy = Self.isStandbyModelBusy(status)
        model.standbyConsentCard?.modelStatus = status
        model.standbyConsentCard?.unsupportedLanguageName = unsupportedLanguageName
        if nowBusy {
            standbyConsentTimeoutTask?.cancel()
            standbyConsentTimeoutTask = nil
        } else if wasBusy {
            standbyConsentShownUptime = uptime()
            scheduleStandbyConsentTimeout(id: card.id)
        }
    }

    /// Withdraws the Standby consent card. Only explicit "Not now" (`cancelDownload: true`) aborts a running download.
    func cancelStandbyConsent(forReplacement: Bool = false, cancelDownload: Bool = false) {
        standbyConsentTimeoutTask?.cancel()
        standbyConsentTimeoutTask = nil
        let hadCard = model.standbyConsentCard != nil
        let callbacks = standbyConsentCallbacks
        standbyConsentCallbacks = nil
        let hasOtherDecision = confirmContinuation != nil || confirmToken != nil || model.confirmation != nil
            || model.appleSpeechRequestID != nil
        if !forReplacement, hadCard,
           targetSharingType(forDecision: hasOtherDecision, isAppleSpeech: model.appleSpeechRequestID != nil) == .none {
            hidePanelFromCaptureImmediately()
        }
        if !forReplacement, hadCard {
            isTransitioningCaptureContent = true
        }
        if hadCard {
            decisionClearedUptime = uptime()
            noteQuestionVisibilityChanged()
        }
        standbyConsentShownUptime = nil
        if model.standbyConsentCard != nil { model.standbyConsentCard = nil }
        if hadCard { callbacks?.onCancel(cancelDownload) }
        guard !forReplacement else { return }
        if hadCard {
            isTransitioningCaptureContent = false
            applyCaptureVisibility(contentChanged: true)
        } else {
            applyCaptureVisibility()
        }
    }

    private func scheduleStandbyConsentTimeout(id: UUID) {
        standbyConsentTimeoutTask?.cancel()
        let timeout = max(0, confirmationTimeout)
        let sleep = sleepForConfirmationTimeout
        standbyConsentTimeoutTask = Task { @MainActor [weak self] in
            do { try await sleep(timeout) } catch { return }
            guard let self, !Task.isCancelled, let card = self.model.standbyConsentCard, card.id == id else { return }
            guard !Self.isStandbyModelBusy(card.modelStatus) else { return }
            self.cancelStandbyConsent(cancelDownload: false)
        }
    }

    private func answerStandbyConsent(_ id: UUID, choice: StandbyConsentChoice) {
        guard let card = model.standbyConsentCard, card.id == id else { return }
        if choice == .notNow {
            cancelStandbyConsent(cancelDownload: true)
            return
        }
        guard isVisible, model.surface == .confirming, confirmContinuation == nil, model.appleSpeechRequestID == nil,
              admitsDeliberateInput(cardShownAt: standbyConsentShownUptime) else {
            model.standbyConsentCard?.attemptRefused = true
            return
        }
        switch choice {
        case .notNow:
            break
        case .downloadModel:
            standbyConsentCallbacks?.onDownload()
        case .turnOn:
            guard card.unsupportedLanguageName == nil,
                  card.modelStatus == .ready || card.modelStatus == .notLoaded else { return }
            let onTurnOn = standbyConsentCallbacks?.onTurnOn
            standbyConsentCallbacks = nil
            standbyConsentTimeoutTask?.cancel()
            standbyConsentTimeoutTask = nil
            cancelStandbyConsent(cancelDownload: false)
            onTurnOn?()
        }
    }

    // MARK: - Skill Start Consent Card (§8) & Local `/` Slash Picker (Preview 11, ticket 14)

    /// Shows the public skill start consent card on the command bar (spec v6 §8).
    /// Hidden from external capture by default (`sharingType = .none`). Even when capturing questions is allowed,
    /// displays only fixed action name, source type, and material count — never names, arguments, secrets, or values.
    /// Never replaces another open question card: refuses immediately with `.declined`.
    /// - Parameter opensReview: asks only whether to open the review of a start that an agent asked for.
    func askSkillStartConsent(summary: SkillPublicSummary, opensReview: Bool = false) async -> SkillStartCardOutcome {
        if Task.isCancelled { return .declined }
        guard !hasPendingConfirmation else { return .busy }
        let decisionTarget = targetSharingType(forDecision: true, isAppleSpeech: true)
        let barTarget = targetSharingType(forDecision: false)
        if decisionTarget == .none || barTarget == .none || hasPrivateSkillSlashContent() {
            hidePanelFromCaptureImmediately()
        }
        let wasKey = isVisible && isKey
        isTransitioningCaptureContent = true
        dismissSkillSlashList(byEscape: false)

        let token = UUID()
        let shownAt = uptime()
        skillStartToken = token
        wasKeyBeforeSkillStart = wasKey
        skillStartShownUptime = shownAt
        model.skillStartFocus = nil
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.skillStartCard = SkillStartConsentCard(id: token, summary: summary, opensReview: opensReview)
        }
        noteQuestionVisibilityChanged()
        isTransitioningCaptureContent = false
        applyCaptureVisibility(contentChanged: true)
        if wasKey { focusInput() } else { show() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, skillStartToken == token else {
                    if skillStartToken == token {
                        resolveSkillStartConsent(.declined, restoreFocus: false)
                    }
                    continuation.resume(returning: .declined)
                    return
                }
                skillStartContinuation = continuation
                let timeout = max(0, confirmationTimeout)
                let sleep = sleepForConfirmationTimeout
                skillStartTimeoutTask = Task { @MainActor [weak self] in
                    do { try await sleep(timeout) } catch { return }
                    guard let self, !Task.isCancelled, self.skillStartToken == token else { return }
                    self.resolveSkillStartConsent(.expired)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.skillStartToken == token else { return }
                self.resolveSkillStartConsent(.declined, restoreFocus: false)
            }
        }
    }

    /// Withdraws any pending skill start card immediately as `.declined`.
    func cancelSkillStartConsent(forReplacement: Bool = false) {
        resolveSkillStartConsent(.declined, restoreFocus: false, forReplacement: forReplacement)
    }

    /// Tab, Space, Return, and Escape on the skill start consent card. Return NEVER approves.
    private func handleSkillStartEvent(_ event: NSEvent, id: UUID) -> Bool {
        if event.type == .leftMouseDown, model.skillStartFocus != nil { model.skillStartFocus = nil }
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if event.keyCode == 48, mods.isEmpty {
            moveSkillStartFocus(back: event.modifierFlags.contains(.shift))
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            handleReturn()
            return true
        }
        if event.keyCode == 53, mods.isEmpty {
            handleEscape()
            return true
        }
        if event.keyCode == 49, mods.isEmpty {
            guard !event.isARepeat, let button = model.skillStartFocus else { return true }
            answerSkillStartConsent(id, approved: button == .start)
            return true
        }
        // Keep Cmd shortcuts (Cmd+Q, Cmd+,) working; swallow plain typing on this fieldless card.
        return mods.isEmpty
    }

    private func moveSkillStartFocus(back: Bool) {
        let stops = SkillStartConsentButton.allCases
        let next: SkillStartConsentButton
        if let current = model.skillStartFocus, let index = stops.firstIndex(of: current) {
            next = stops[(index + (back ? stops.count - 1 : 1)) % stops.count]
        } else {
            next = back ? stops[stops.count - 1] : stops[0]
        }
        model.skillStartFocus = next
    }

    private func answerSkillStartConsent(_ id: UUID, approved: Bool) {
        guard skillStartContinuation != nil || model.skillStartCard != nil,
              skillStartToken == id || model.skillStartCard?.id == id else { return }
        let rawEvent = currentInputEvent()
        if let rawEvent, UISyntheticInputFilter.isSynthetic(rawEvent) {
            if approved, model.skillStartCard != nil { model.skillStartCard?.attemptRefused = true }
            return
        }
        guard approved else {
            resolveSkillStartConsent(.declined)
            return
        }
        let now = uptime()
        if let shownAt = skillStartShownUptime,
           ActionConfirmationInput.isExpired(shownAt: shownAt, now: now, timeout: confirmationTimeout) {
            resolveSkillStartConsent(.expired)
            return
        }
        guard isVisible,
              model.surface == .confirming,
              confirmContinuation == nil,
              model.appleSpeechRequestID == nil,
              model.standbyConsentCard == nil,
              model.handoverOffer == nil,
              let shownAt = skillStartShownUptime,
              DeliberateDecisionInput.admits(
                  rawEvent.map(DeliberateDecisionInput.init(event:)),
                  shownAt: shownAt,
                  now: now,
                  voiceOver: isVoiceOverRunning(),
                  minimumAge: Self.confirmReturnDelay
              ) else {
            model.skillStartCard?.attemptRefused = true
            return
        }
        resolveSkillStartConsent(.approved)
    }

    private func resolveSkillStartConsent(_ outcome: SkillStartCardOutcome,
                                          restoreFocus: Bool = true,
                                          forReplacement: Bool = false) {
        skillStartTimeoutTask?.cancel()
        skillStartTimeoutTask = nil
        let continuation = skillStartContinuation
        let hadCard = continuation != nil || skillStartToken != nil || model.skillStartCard != nil
        let otherDecision = confirmContinuation != nil || model.appleSpeechRequestID != nil
            || model.standbyConsentCard != nil || model.handoverOffer != nil
        if !forReplacement, hadCard,
           targetSharingType(forDecision: otherDecision, isAppleSpeech: model.appleSpeechRequestID != nil || model.standbyConsentCard != nil) == .none {
            hidePanelFromCaptureImmediately()
        }
        if !forReplacement, hadCard {
            isTransitioningCaptureContent = true
        }
        if hadCard {
            decisionClearedUptime = uptime()
            noteQuestionVisibilityChanged()
        }
        skillStartContinuation = nil
        skillStartToken = nil
        skillStartShownUptime = nil
        if model.skillStartFocus != nil { model.skillStartFocus = nil }
        if model.skillStartCard != nil { model.skillStartCard = nil }
        if !forReplacement {
            if hadCard {
                isTransitioningCaptureContent = false
                applyCaptureVisibility(contentChanged: true)
            } else {
                applyCaptureVisibility()
            }
        }
        guard let continuation else { return }
        continuation.resume(returning: outcome)
        if restoreFocus && (outcome == .approved || !wasKeyBeforeSkillStart) { resignKeyFocus() }
    }

    // MARK: - Local `/` skill list

    /// Refreshes verified skill candidates from the store for the local `/` picker.
    func refreshSkillCandidatesNow() async {
        skillLoadGeneration += 1
        let gen = skillLoadGeneration
        guard isSkillLauncherEnabled(), let loaded = await skillCandidatesProvider() else {
            if gen == skillLoadGeneration { loadedSkillCandidates = [] }
            return
        }
        guard gen == skillLoadGeneration,
              isSkillLauncherEnabled(),
              !hasPendingConfirmation,
              SkillInvocationParser.isSlashInput(model.input),
              !model.skillSlash.isDismissedByEscape else {
            if gen == skillLoadGeneration { loadedSkillCandidates = loaded }
            return
        }
        loadedSkillCandidates = loaded
        applySkillSlashFilter(for: model.input)
    }

    private func updateSkillSlashForInput(_ input: String) {
        cancelSkillLaunch()
        if containsPrivateSkillCommand(input) {
            hidePanelFromCaptureImmediately()
        }
        guard isSkillLauncherEnabled(), !hasPendingConfirmation, SkillInvocationParser.isSlashInput(input) else {
            if model.skillSlash.isVisible || model.skillSlash.isDismissedByEscape || model.skillSlash.notice != nil {
                hidePanelFromCaptureImmediately()
                model.skillSlash = SkillSlashListState()
            }
            return
        }
        let wasVisible = model.skillSlash.isVisible
        if !wasVisible {
            // A previous opening may have shown a revision that is no longer approved.
            loadedSkillCandidates = []
            skillLoadTask?.cancel()
            skillLoadTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                await self?.refreshSkillCandidatesNow()
                if !Task.isCancelled { self?.skillLoadTask = nil }
            }
        }
        model.skillSlash.isDismissedByEscape = false
        applySkillSlashFilter(for: input)
    }

    private func applySkillSlashFilter(for input: String) {
        guard let parts = SkillInvocationParser.slashTokenAndArgs(in: input) else {
            model.skillSlash = SkillSlashListState()
            return
        }
        let nameToken = parts.namePart
        // Hide immediately before drawing skill names/descriptions.
        hidePanelFromCaptureImmediately()
        var next = SkillSlashListState()
        next.isVisible = true
        if SkillInvocationParser.looksLikePath(nameToken) {
            next.items = []
            next.notice = Self.describeSkillRefusal(.path)
        } else {
            let filtered = SkillInvocationParser.filter(loadedSkillCandidates, forInput: input)
            let hasExactMatch = filtered.contains { $0.name.lowercased() == nameToken.lowercased() }
            if !hasExactMatch && SkillInvocationParser.isShelfReference(nameToken) {
                next.items = []
                next.notice = Self.describeSkillRefusal(.shelfReference)
            } else {
                next.items = filtered
                // Default highlight is NOT an explicit selection (`selectedIndex == nil`).
                // Preserve selection only when the user already picked an item that remains visible.
                if let current = model.skillSlash.selectedItem,
                   let keptIndex = filtered.firstIndex(where: { $0.name == current.name }) {
                    next.selectedIndex = keptIndex
                } else {
                    next.selectedIndex = nil
                }
                if filtered.isEmpty && !nameToken.isEmpty {
                    next.notice = Self.describeSkillRefusal(.unknown(nameToken))
                }
            }
        }
        model.skillSlash = next
    }

    func dismissSkillSlashList(byEscape: Bool) {
        cancelSkillLaunch()
        guard model.skillSlash.isVisible || model.skillSlash.notice != nil || model.skillSlash.isDismissedByEscape != byEscape else { return }
        // Hide before mutating view contents if private content is still present or transitioning.
        if hasPrivateSkillSlashContent() {
            hidePanelFromCaptureImmediately()
        }
        let previousTransition = isTransitioningCaptureContent
        isTransitioningCaptureContent = true
        var next = model.skillSlash
        next.isVisible = false
        next.selectedIndex = nil
        next.notice = nil
        next.isDismissedByEscape = byEscape
        model.skillSlash = next
        isTransitioningCaptureContent = previousTransition
        if !previousTransition {
            applyCaptureVisibility(contentChanged: true)
        }
    }

    /// Moves the explicit selection in the local `/` list without altering `model.input`.
    @discardableResult
    func moveSkillSlashSelection(by delta: Int) -> Bool {
        guard model.isShowingSkillSlash, !model.skillSlash.items.isEmpty else { return false }
        let count = model.skillSlash.items.count
        let nextIndex: Int
        if let current = model.skillSlash.selectedIndex {
            nextIndex = max(0, min(count - 1, current + delta))
        } else {
            nextIndex = delta >= 0 ? 0 : count - 1
        }
        if model.skillSlash.selectedIndex != nextIndex {
            model.skillSlash.notice = nil
            model.skillSlash.selectedIndex = nextIndex
        }
        return true
    }

    /// Autocompletes the selected (or first) skill's `/name ` while keeping trailing arguments verbatim.
    @discardableResult
    func autocompleteSkillSlash() -> Bool {
        guard model.isShowingSkillSlash, !model.skillSlash.items.isEmpty else { return false }
        guard let target = model.skillSlash.selectedItem ?? model.skillSlash.items.first else { return false }
        let completed = SkillInvocationParser.autocomplete(target, in: model.input)
        model.input = completed
        dismissSkillSlashList(byEscape: false)
        if let field = model.textField, let editor = field.currentEditor() {
            let afterName = completed.firstIndex(where: { $0.isWhitespace })
                .map { completed.distance(from: completed.startIndex, to: completed.index(after: $0)) }
                ?? completed.count
            editor.selectedRange = NSRange(location: min(afterName, field.stringValue.count), length: 0)
        }
        return true
    }

    private func interceptSlashWithSkillGate(_ rawInput: String) -> Bool {
        let answer = skillInputGate(rawInput, .typed)
        guard answer != .pass else { return false }
        hidePanelFromCaptureImmediately()
        model.input = ""
        dismissSkillSlashList(byEscape: false)
        if answer == .held {
            showLocalFeedback(L10n.tr("skills.run.bar_paused"), error: false)
        }
        resignKeyFocus()
        return true
    }

    private func selectSkillFromSlashRow(_ candidate: SkillSlashCandidate) {
        let currentInput = model.input
        let rawInput = currentInput.trimmingCharacters(in: .whitespacesAndNewlines) == "/" ? "/\(candidate.name)" : currentInput
        if interceptSlashWithSkillGate(rawInput) { return }
        guard model.isShowingSkillSlash, model.skillSlash.items.contains(where: { $0.isSameRevision(as: candidate) }),
              let parts = SkillInvocationParser.slashTokenAndArgs(in: currentInput) else { return }
        openSkillFromSlash(candidate, args: parts.args, rawInput: currentInput)
    }

    private func handleSkillSlashReturn() {
        let rawInput = model.input
        if interceptSlashWithSkillGate(rawInput) { return }
        // Return may arrive in the same event loop turn as a pasted command.
        if let loading = skillLoadTask {
            let generation = beginSkillLaunch()
            Task { @MainActor [weak self] in
                await loading.value
                guard let self, skillLaunchGeneration == generation else { return }
                finishSkillLaunch(generation)
                guard !loading.isCancelled, !hasPendingConfirmation, model.input.utf8.elementsEqual(rawInput.utf8) else { return }
                handleSkillSlashReturn()
            }
            return
        }
        // Default highlight is NOT a selection: only an explicit arrow pick is passed here.
        let selected = model.isShowingSkillSlash ? model.skillSlash.selectedItem : nil
        let resolution = SkillInvocationParser.resolve(rawInput, candidates: loadedSkillCandidates, selectedFromList: selected)
        switch resolution {
        case .notSkillCommand:
            return
        case .selected(let candidate, let args):
            openSkillFromSlash(candidate, args: args, rawInput: rawInput)
        case .refused(let refusal):
            // Keep `model.input` intact on every refusal (path, Shelf ref, typo, ambiguous, question, too long).
            hidePanelFromCaptureImmediately()
            var next = model.skillSlash
            next.isVisible = true
            next.isDismissedByEscape = false
            next.notice = Self.describeSkillRefusal(refusal)
            model.skillSlash = next
        }
    }

    private func openSkillFromSlash(_ candidate: SkillSlashCandidate, args: String, rawInput: String) {
        guard let handler = onSkillSelectedFromSlash else {
            hidePanelFromCaptureImmediately()
            var next = model.skillSlash
            next.isVisible = true
            next.notice = Self.describeSkillRefusal(.unavailable)
            model.skillSlash = next
            return
        }
        let launchGen = beginSkillLaunch()
        let isStillCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.skillLaunchGeneration == launchGen
                && self.model.input.utf8.elementsEqual(rawInput.utf8)
                && !self.hasPendingConfirmation
        }
        Task { @MainActor [weak self] in
            defer { self?.finishSkillLaunch(launchGen) }
            guard isStillCurrent() else { return }
            let opened = await handler(candidate, args, rawInput, isStillCurrent)
            guard let self, isStillCurrent() else { return }
            if opened {
                self.hidePanelFromCaptureImmediately()
                self.model.input = ""
                self.dismissSkillSlashList(byEscape: false)
                self.resignKeyFocus()
            }
        }
    }

    /// Refusal texts never echo private skill names, user input, or matching candidate lists.
    static func describeSkillRefusal(_ refusal: SkillInvocationRefusal) -> String {
        switch refusal {
        case .path:
            return L10n.tr("skills.slash.error.path")
        case .shelfReference:
            return L10n.tr("skills.slash.error.shelf")
        case .questionNotAllowed:
            return L10n.tr("skills.slash.error.question")
        case .unknown(let name):
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.tr("skills.slash.error.empty")
            }
            return L10n.tr("skills.slash.error.unknown")
        case .ambiguous:
            return L10n.tr("skills.slash.error.ambiguous")
        case .aliasNotAllowed:
            return L10n.tr("skills.slash.error.alias")
        case .unavailable:
            return L10n.tr("skills.slash.error.unavailable")
        case .busy:
            return L10n.tr("skills.run.not_started.busy")
        case .changed:
            return L10n.tr("skills.run.not_started.changed")
        case .tooLong(let bytes, let limit):
            return L10n.format("skills.review.status.too_long", String(bytes), String(limit))
        }
    }

    // MARK: - Hover

    private var hoverAllowed: Bool {
        isVisible && !panel.ignoresMouseEvents && ProcessInfo.processInfo.systemUptime >= hoverSuppressedUntil
    }

    private func setHovered(_ hovered: Bool) {
        let value = hovered && hoverAllowed
        if model.isHovered != value { model.isHovered = value }
    }

    // MARK: - Agent pointer

    /// The agent's pointer is heading for `point` (Quartz). Screenshots and the element list leave
    /// the panel out, so a target under it is fair game: let clicks fall through to the app below
    /// until shortly after the pointer gets there. Hover is suspended meanwhile.
    private func agentPointerWillMove(to point: CGPoint, duration: TimeInterval) {
        hoverSuppressedUntil = ProcessInfo.processInfo.systemUptime + CommandBarTiming.hoverSuppression
        host.cancelHover()
        if model.isHovered { model.isHovered = false }
        guard panel.isVisible,
              ScreenGeometry.quartzRect(fromCocoa: panel.frame).insetBy(dx: -4, dy: -4).contains(point) else { return }
        panel.ignoresMouseEvents = true
        clickThroughTask?.cancel()
        let hold = max(0, duration) + Self.clickThroughSlack
        clickThroughTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(hold)) } catch { return }
            guard let self else { return }
            self.clickThroughTask = nil
            if !self.isHiding { self.panel.ignoresMouseEvents = false }
        }
    }

    // MARK: - Geometry

    private func contentHeightChanged(_ height: CGFloat) {
        let rounded = max(CommandPanelView.minimumHeight(for: model.surface), ceil(height))
        guard abs(rounded - contentHeight) > 0.5 else { return }
        contentHeight = rounded
        scheduleLayout()
    }

    /// Lays the window out after the current SwiftUI pass (and after @Published values are stored).
    private func scheduleLayout() {
        guard !layoutScheduled else { return }
        layoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.layoutScheduled = false
                self.layoutWindow()
            }
        }
    }

    /// Grows the window at once (the content animates inside it); shrinks it once the content has settled.
    private func layoutWindow() {
        // Mid-drag the frame belongs to the user; the drop lays the bar out (snapToAnchor or endDrag).
        guard panel.isVisible, !isDragging else { return }
        let target = targetFrame()
        shrinkTask?.cancel()
        shrinkTask = nil
        if reduceMotion {
            applyFrame(target)
        } else {
            let visible = layoutVisibleFrame()
            let plan = CommandBarLayout.plan(current: panel.frame.size, target: target.size)
            let immediate = model.displayAnchor.frame(size: plan.immediate, in: visible)
            if !immediate.equalTo(panel.frame) { applyFrame(immediate) }
        }
        // Once the content has settled: the exact frame (a shrink waits until now), then the shadow. The
        // window shadow follows the content's shape only when invalidated, so a grow (applied before the
        // content animates into it) needs this second pass too, or the shadow keeps the old, smaller shape.
        let settle = reduceMotion ? 0.05 : CommandBarTiming.shrinkDelay
        shrinkTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(settle)) } catch { return }
            guard let self, self.panel.isVisible, !self.isDragging else { return }
            self.shrinkTask = nil
            let settled = self.targetFrame()
            if settled.equalTo(self.panel.frame) {
                self.invalidateShadowNow()
            } else {
                self.applyFrame(settled, forceShadow: true)
            }
        }
    }

    /// The bar's frame for the current surface and content height at the anchor.
    private func targetFrame() -> NSRect {
        let visible = layoutVisibleFrame()
        // A click on Stop must not first focus and move the floating task back to the typing position.
        panel.becomesKeyOnlyIfNeeded = model.compactTask || (model.usesHybridCard && model.surface == .finished)
        let maxWidth = max(CommandPanelView.restingSize.width, visible.width - 2 * CommandBarAnchor.sideInset)
        if model.maxWidth != maxWidth { model.maxWidth = maxWidth }
        let width = model.width
        let maxHeight = (visible.height * CommandPanelView.maxHeightFraction).rounded(.down)
        if model.maxCardHeight != maxHeight { model.maxCardHeight = maxHeight }
        let minimum = model.voiceSize?.height ?? CommandPanelView.minimumHeight(for: model.surface)
        let height = min(max(contentHeight, minimum), maxHeight)
        return model.displayAnchor.frame(size: CGSize(width: width, height: height), in: visible)
    }

    private func layoutVisibleFrame() -> NSRect {
        let screen = layoutScreen.flatMap { screen in NSScreen.screens.contains(screen) ? screen : nil }
            ?? Self.screenWithMouse()
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return OrbPlacement.barArea(visible, orb: orbFrame(), anchor: model.displayAnchor)
    }

    private static func screenWithMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func invalidateShadowNow() {
        shadowNeedsInvalidation = false
        lastShadowInvalidationUptime = uptime()
        panel.invalidateShadow()
        onShadowInvalidatedForTesting?()
    }

    private func invalidateShadowIfDue() {
        if model.isWritingReply, uptime() - lastShadowInvalidationUptime < Self.streamingShadowInterval {
            shadowNeedsInvalidation = true
            return
        }
        invalidateShadowNow()
    }

    private func flushPendingShadowIfNeeded() {
        guard shadowNeedsInvalidation, !model.isWritingReply else { return }
        invalidateShadowNow()
    }

    private func applyFrame(_ frame: NSRect, forceShadow: Bool = false) {
        panel.setFrame(frame, display: true)
        if forceShadow { invalidateShadowNow() } else { invalidateShadowIfDue() }
        onBarChanged()
    }

    func applyFrameForTesting(_ frame: NSRect) { applyFrame(frame) }
    func layoutWindowForTesting() { layoutWindow() }

    /// A press on the bar that didn't move it: lay out whatever changed while the button was down.
    private func endDrag() {
        guard isDragging else { return }
        isDragging = false
        scheduleLayout()
    }

    /// The screen configuration changed: re-anchor on the bar's screen, or on the pointer's if it is gone.
    private func screensChanged() {
        guard panel.isVisible, !isSnapshotMode else { return }
        if let screen = layoutScreen, !NSScreen.screens.contains(screen) { layoutScreen = nil }
        if layoutScreen == nil {
            let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            layoutScreen = NSScreen.screens.first { $0.frame.contains(center) } ?? Self.screenWithMouse()
        }
        shrinkTask?.cancel()
        shrinkTask = nil
        guard !isDragging else { return }
        applyFrame(targetFrame())
    }

    /// After a drag: the screen under the bar's center, and the third of it the bar was dropped in.
    private func snapToAnchor() {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? panel.screen ?? Self.screenWithMouse()
        guard let screen else { return }
        layoutScreen = screen
        if model.compactTask { model.taskDragged = true }
        model.anchor = CommandBarAnchor.nearest(midX: center.x, in: screen.visibleFrame)
        shrinkTask?.cancel()
        shrinkTask = nil
        let target = targetFrame()
        if reduceMotion {
            applyFrame(target)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.28
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                panel.animator().setFrame(target, display: true)
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    self?.invalidateShadowNow()
                    self?.onBarChanged()
                }
            }
        }
        if !isSnapshotMode {
            defaults.set(model.anchor.rawValue, forKey: CommandBarAnchor.defaultsKey)
        }
    }

    // MARK: - Debug (`--panel-snapshot`)

    /// Renders the panel's content over a backdrop to a PNG and describes its geometry.
    func debugSnapshot(to url: URL) -> String {
        guard let view = panel.contentView else { return "no content view" }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no bitmap" }
        view.cacheDisplay(in: view.bounds, to: rep)
        let size = view.bounds.size
        let dark = NSApp.effectiveAppearance.uiIsDark
        let colors = dark
            ? [NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1), NSColor(srgbRed: 0.22, green: 0.18, blue: 0.20, alpha: 1)]
            : [NSColor(srgbRed: 0.36, green: 0.42, blue: 0.52, alpha: 1), NSColor(srgbRed: 0.80, green: 0.70, blue: 0.62, alpha: 1)]
        let image = NSImage(size: size)
        image.lockFocus()
        NSGradient(colors: colors)?.draw(in: NSRect(origin: .zero, size: size), angle: -60)
        rep.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver,
                 fraction: 1, respectFlipped: false, hints: nil)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let flattened = NSBitmapImageRep(data: tiff),
              let png = flattened.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
            return "could not write \(url.path)"
        }
        return "window \(panel.frame) visible \(layoutVisibleFrame()) surface \(model.surface) contentHeight \(contentHeight) sheet \(model.hasDetails) key \(model.panelIsKey)"
    }

    /// Tests: no layout pass is waiting (none scheduled, no delayed shrink) and the window is as wide as its surface,
    /// so its frame is the one the content settled on. Read-only.
    var debugLayoutSettled: Bool {
        !layoutScheduled && shrinkTask == nil && abs(panel.frame.width - model.width) < 0.5
    }

    func debugSetHovered(_ hovered: Bool) {
        model.isHovered = hovered
    }

    /// Moves the bar to an anchor without saving it.
    func debugSetAnchor(_ anchor: CommandBarAnchor) {
        model.anchor = anchor
        layoutScreen = panel.screen ?? layoutScreen
        applyFrame(targetFrame())
    }

    func debugDeclineConfirmation() {
        resolveConfirmation(false)
    }

    func debugSendEvent(_ event: NSEvent) { panel.sendEvent(event) }

    func debugKeyEquivalent(_ event: NSEvent) -> Bool {
        panel.performKeyEquivalent(with: event)
    }

    /// Types `text` as the user would (it is theirs from then on).
    func debugSetInput(_ text: String) {
        restoredForPreviousConnection = nil
        model.input = text
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { _ = self?.focusField() }
        }
    }

    /// Back to a fresh, idle, resting bar.
    func debugReset() {
        resolveConfirmation(false, restoreFocus: false)
        cancelAppleSpeechConsent()
        cancelStandbyConsent(cancelDownload: true)
        if model.handoverOffer != nil {
            suppressAutoShowForHandoverDecline = true
            resolveHandover(.stop, restoreFocus: false)
        } else {
            resolveHandover(.stop, restoreFocus: false)
        }
        substitutionExpiryTask?.cancel()
        substitutionExpiryTask = nil
        model.activeSubstitution = nil
        model.errorKind = .standard
        model.stoppedHeadlineOverride = nil
        pendingHandoverErrorKind = nil
        pendingBothFailedInfo = nil
        pendingHandoverDecline = nil
        suppressAutoShowForHandoverDecline = false
        collapseTask?.cancel()
        collapseTask = nil
        clearSettlingTranscript()
        disarmEscape()
        setListening(false)
        setLiveTranscript(nil)
        setSetupHint(nil)
        restoredForPreviousConnection = nil
        model.input = ""
        model.phase = .idle
        model.activity = nil
        pendingActivity = nil
        model.metrics = nil
        model.resetConversation(instruction: nil)
        clearNewThreadNotice()
        model.taskErrorID = nil
        model.outcome = nil
        model.stopRequested = false
        model.errorDismissed = false
        model.errorKind = .standard
        model.stoppedHeadlineOverride = nil
        pendingHandoverErrorKind = nil
        pendingBothFailedInfo = nil
        pendingHandoverDecline = nil
        suppressAutoShowForHandoverDecline = false
        model.isHovered = false
        model.autoShown = false
        model.taskStartedAt = nil
        model.taskDragged = false
        model.anchor = .center
        modelCheckChanged(settings.checkingModelID)
    }
}

/// Buttons (Stop, Continue, Cancel…) act on the first click even while the panel isn't key, which is
/// most of the time while the agent works. Tracks the pointer itself (active always, so it works while
/// the panel isn't key and Glide isn't active) for hover: the minimize X and control highlights.
private final class CommandPanelHostingView: NSHostingView<CommandPanelView> {
    var onHoverChange: ((Bool) -> Void)?
    var onPointerMove: ((CGPoint?) -> Void)?
    var hoverAllowed: () -> Bool = { true }
    private var hoverArea: NSTrackingArea?
    private var dwellTask: Task<Void, Never>?
    private var isInside = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !Self.isSynthetic(event) else { return }
        isInside = true
        pointerMoved(event)
        beginDwell()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !Self.isSynthetic(event) else { return }
        if !isInside {
            isInside = true
            beginDwell()
        }
        pointerMoved(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isInside = false
        cancelHover()
    }

    /// Clears hover now (the pointer left, or the agent's pointer is about to move).
    func cancelHover() {
        dwellTask?.cancel()
        dwellTask = nil
        onPointerMove?(nil)
        onHoverChange?(false)
        isInside = false
    }

    private func beginDwell() {
        dwellTask?.cancel()
        dwellTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(CommandBarTiming.hoverDwell)) } catch { return }
            guard let self, self.isInside else { return }
            self.dwellTask = nil
            self.onHoverChange?(self.hoverAllowed())
        }
    }

    private func pointerMoved(_ event: NSEvent) {
        guard hoverAllowed() else {
            onPointerMove?(nil)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        onPointerMove?(CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y))
    }

    /// Events Glide posted itself (the agent's pointer) never count as hover.
    private static func isSynthetic(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
    }
}

/// Borderless, non-activating, key-capable panel.
private final class CommandPanelWindow: NSPanel {
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?
    /// Keys and clicks while a confirmation waits; true when it took the event.
    var onConfirmationEvent: ((NSEvent) -> Bool)?
    var onToggleVoice: (() -> Void)?
    var onNewConversation: (() -> Void)?
    var onSettings: (() -> Void)?
    /// A click of the user that is about to give the bar the keyboard.
    var onClickWithoutKeyboard: (() -> Void)?
    /// Fired before the field editor inserts non-empty text into storage (before any frame draws it).
    var onWillInsertFieldText: (() -> Void)?
    /// Fired when the field editor enters or leaves IME marked-text composition.
    var onMarkedTextChanged: ((Bool) -> Void)?
    /// Fired whenever `sharingType` actually changes (used to verify transition ordering in tests).
    var onSharingTypeChanged: ((NSWindow.SharingType) -> Void)?

    override var sharingType: NSWindow.SharingType {
        didSet {
            if sharingType != oldValue {
                onSharingTypeChanged?(sharingType)
            }
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// The field editor draws Glide's caret and selection (not the system accent) and reports incoming text/IME early.
    private lazy var accentFieldEditor: CommandPanelFieldEditor = {
        let editor = CommandPanelFieldEditor()
        editor.isFieldEditor = true
        editor.onWillInsertText = { [weak self] in self?.onWillInsertFieldText?() }
        editor.onMarkedTextChanged = { [weak self] composing in self?.onMarkedTextChanged?(composing) }
        return editor
    }()

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        if object is NSTextField {
            // Set each time: the look may have changed since the last edit.
            let accent = NSColor(AppearanceStore.current.colors.accent(dark: true))
            accentFieldEditor.insertionPointColor = accent
            accentFieldEditor.selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.34)]
            return accentFieldEditor
        }
        return super.fieldEditor(createFlag, for: object)
    }

    /// The agent's own keystrokes and clicks never reach the panel (they could otherwise type an
    /// instruction into it, submit it as a steer, stop the task or answer a confirmation).
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        if event.type == .leftMouseDown, !isKeyWindow { onClickWithoutKeyboard?() }
        if onConfirmationEvent?(event) == true { return }
        super.sendEvent(event)
    }

    /// An input method has unfinished text in the field.
    var isComposingText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() ?? false }

    /// Escape when the text field isn't first responder (NSPanel would otherwise close).
    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func keyDown(with event: NSEvent) {
        // Return / keypad Enter when the text field isn't first responder.
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturn?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if UISyntheticInputFilter.isSynthetic(event) { return true }
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers == "," {
            if !event.isARepeat { onSettings?() }
            return true
        }
        // ⌘D: voice ⇄ typing.
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "d" {
            if !event.isARepeat { onToggleVoice?() }
            return true
        }
        // ⌘K: new thread.
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "k" {
            if !event.isARepeat { onNewConversation?() }
            return true
        }
        // ⌘Q: user quit (asks only when settings failed to save).
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "q",
           let onQuit = UIQuitAction.handler {
            if !event.isARepeat { onQuit() }
            return true
        }
        if super.performKeyEquivalent(with: event) { return true }
        return UIEditingShortcuts.perform(event)
    }
}

/// Field editor for `CommandPanelTextField`: notifies the panel before text or IME marked text enters storage.
private final class CommandPanelFieldEditor: NSTextView {
    var onWillInsertText: (() -> Void)?
    var onMarkedTextChanged: ((Bool) -> Void)?

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        let allowed = super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        if allowed, let replacementString, !replacementString.isEmpty {
            onWillInsertText?()
        }
        return allowed
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let hasIncoming: Bool
        if let text = string as? String {
            hasIncoming = !text.isEmpty
        } else if let attributed = string as? NSAttributedString {
            hasIncoming = attributed.length > 0
        } else {
            hasIncoming = false
        }
        if hasIncoming {
            onMarkedTextChanged?(true)
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChanged?(hasMarkedText())
    }

    override func didChangeText() {
        super.didChangeText()
        onMarkedTextChanged?(hasMarkedText())
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onMarkedTextChanged?(hasMarkedText())
        }
        return resigned
    }
}
