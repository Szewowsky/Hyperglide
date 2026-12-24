import AppKit
import Combine
import SwiftUI
import GlideCore

// MARK: - Trial Voice Engine Readiness

enum OnboardingTrialVoiceEngine: Equatable, Sendable {
    case localModel
    case appleSpeech
}

/// Whether speaking is ready in Step 7 (Trial). Speaking is enabled only when the selected engine is ready;
/// meanwhile the step shows progress/download/error and keeps the typing field usable.
enum OnboardingTrialVoiceAvailability: Equatable, Sendable {
    case ready(OnboardingTrialVoiceEngine)
    case downloading(Double)
    case preparing
    case notDownloaded
    case failed(String)
    case unavailable

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var readyEngine: OnboardingTrialVoiceEngine? {
        if case .ready(let engine) = self { return engine }
        return nil
    }

    @MainActor
    static func resolve(
        settings: AppSettings,
        micState: PermissionState,
        speechState: PermissionState,
        voiceModel: VoiceModelStore
    ) -> OnboardingTrialVoiceAvailability {
        let modelStatus = VoiceModelChoiceRow.status(for: settings.voiceAccuracy, store: voiceModel)
        let isLocalLoaded = voiceModel.isLoaded(settings.voiceAccuracy)
        return resolve(
            voiceAccuracy: settings.voiceAccuracy,
            localPushToTalk: settings.localPushToTalk,
            localPushToTalkWasChosen: settings.localPushToTalkWasChosen,
            appleSpeechConsent: settings.appleSpeechConsent,
            hasLocalLanguage: settings.voiceModelLanguage != nil,
            micState: micState,
            speechState: speechState,
            modelStatus: modelStatus,
            isLocalLoaded: isLocalLoaded
        )
    }

    static func resolve(
        voiceAccuracy: VoiceAccuracy,
        localPushToTalk: Bool,
        localPushToTalkWasChosen: Bool,
        appleSpeechConsent: AppleSpeechConsent,
        hasLocalLanguage: Bool,
        micState: PermissionState,
        speechState: PermissionState,
        modelStatus: VoiceModelState,
        isLocalLoaded: Bool
    ) -> OnboardingTrialVoiceAvailability {
        if voiceAccuracy == .appleOnly {
            if appleSpeechConsent == .granted && micState == .granted && speechState == .granted {
                return .ready(.appleSpeech)
            }
            return .unavailable
        }

        if localPushToTalkWasChosen && localPushToTalk {
            guard hasLocalLanguage, micState == .granted else { return .unavailable }
            if modelStatus == .ready || isLocalLoaded {
                return .ready(.localModel)
            }
            switch modelStatus {
            case .downloading(let fraction): return .downloading(fraction)
            case .preparing, .notLoaded: return .preparing
            case .failed(let message): return .failed(message)
            case .notDownloaded: return .notDownloaded
            case .ready: return .ready(.localModel)
            }
        }

        // Profiles where neither option was explicitly toggled (e.g. upgraded default local model or Apple consent).
        if localPushToTalk && hasLocalLanguage && micState == .granted && (modelStatus == .ready || isLocalLoaded) {
            return .ready(.localModel)
        }
        if appleSpeechConsent == .granted && micState == .granted && speechState == .granted {
            return .ready(.appleSpeech)
        }
        return .unavailable
    }
}

// MARK: - Trial Command Evaluation (pure, real LocalCommand.recognize + user-aware catalog, zero AI, zero side effects)

struct OnboardingTrialCommandItem: Identifiable, Equatable {
    let id: String
    let phrase: String
    let detail: String
}

struct OnboardingTrialCommandGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let systemImage: String
    let items: [OnboardingTrialCommandItem]
}

enum OnboardingTrialOutcome: Equatable {
    /// "Pokaż komendy" / "Show commands" (any `.help` command): shows the user's real active command catalog inside the step.
    case commandsList([OnboardingTrialCommandGroup])
    /// Any other recognized `LocalCommand`: does NOT execute; informs user it works after closing this window.
    case worksAfterClosing(input: String, command: LocalCommand)
    /// A customized/disabled command refused by `AppSettings.commandRequest`.
    case refused(String)
    /// Anything unrecognized: NEVER goes to AI or Shelf interpretation.
    case unrecognized(input: String)

    var isSuccess: Bool {
        switch self {
        case .commandsList, .worksAfterClosing: return true
        case .refused, .unrecognized: return false
        }
    }
}

enum OnboardingTrialEvaluator {
    /// Caps quoted user text in trial result cards so huge pastes never blow up window height.
    static let maxDisplayedQuoteCharacters = 120

    static func displayQuote(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxDisplayedQuoteCharacters else { return singleLine }
        return String(singleLine.prefix(maxDisplayedQuoteCharacters)) + "…"
    }

    /// Wizard-only group priority: Shelf first, then models & reasoning, then all remaining groups
    /// in their original catalog order (Settings > Commands and LocalCommand recognition stay untouched).
    private static let wizardGroupPriority: [String: Int] = [
        "notes": 0,
        "model": 1,
    ]

    /// Builds the real command catalog respecting user-disabled commands and customized phrases,
    /// ordered for Step 7 with Shelf first and Models & reasoning second.
    @MainActor
    static func activeCatalogGroups(
        for settings: AppSettings,
        baseGroups: [SettingsCommandGroup] = SettingsCommandCatalog.groups
    ) -> [OnboardingTrialCommandGroup] {
        let reordered = baseGroups.enumerated().sorted { lhs, rhs in
            let lPriority = wizardGroupPriority[lhs.element.id] ?? (wizardGroupPriority.count + lhs.offset)
            let rPriority = wizardGroupPriority[rhs.element.id] ?? (wizardGroupPriority.count + rhs.offset)
            return lPriority < rPriority
        }.map(\.element)

        return reordered.compactMap { group in
            let items: [OnboardingTrialCommandItem] = group.entries.compactMap { entry in
                if let family = entry.family, settings.disabledCommands.contains(family) {
                    return nil
                }
                let phrase = settings.builtinReplacement(for: entry.id)?.displayPhrase ?? entry.phrase
                return OnboardingTrialCommandItem(id: entry.id, phrase: phrase, detail: entry.detail)
            }
            guard !items.isEmpty else { return nil }
            return OnboardingTrialCommandGroup(
                id: group.id,
                title: group.title,
                systemImage: group.systemImage,
                items: items
            )
        }
    }

    /// Evaluates `rawText` with the real local command recognizer (`LocalCommand.recognize`) and catalog,
    /// without executing any action, calling any AI model, or invoking Shelf interpretation.
    @MainActor
    static func evaluate(
        _ rawText: String,
        settings: AppSettings,
        baseGroups: [SettingsCommandGroup] = SettingsCommandCatalog.groups
    ) -> OnboardingTrialOutcome? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        switch settings.commandRequest(for: trimmed) {
        case .refused(let message):
            return .refused(message)
        case .text(let expanded):
            guard let command = LocalCommand.recognize(expanded) else {
                return .unrecognized(input: trimmed)
            }
            if command == .help {
                return .commandsList(activeCatalogGroups(for: settings, baseGroups: baseGroups))
            }
            if command.isShelfPasteHint || command == .glide(.clarifyNote) || command == .glide(.clarifyShelfTransfer) {
                return .unrecognized(input: trimmed)
            }
            return .worksAfterClosing(input: trimmed, command: command)
        }
    }
}

// MARK: - Hold-to-Speak Pointer Gesture State

/// Tracks a physical mouse press-and-hold gesture independently of voice session state so that
/// cancelling via Esc or a speech error while the pointer is still held NEVER restarts recording on jitter;
/// a fresh press after release (`ended`) is required.
struct TrialHoldGestureTracker: Equatable, Sendable {
    private(set) var isPointerDown = false
    private(set) var cancelledDuringHold = false

    /// Returns true ONLY on the initial press transition; jitter while held returns false.
    mutating func changed() -> Bool {
        guard !isPointerDown else { return false }
        isPointerDown = true
        cancelledDuringHold = false
        return true
    }

    /// Esc or error during hold: remembers that the current physical hold was cancelled.
    mutating func markCancelled() {
        if isPointerDown {
            cancelledDuringHold = true
        }
    }

    /// Returns true if the hold ended normally (should commit/release voice), false if already cancelled.
    mutating func ended() -> Bool {
        let shouldRelease = isPointerDown && !cancelledDuringHold
        isPointerDown = false
        cancelledDuringHold = false
        return shouldRelease
    }
}

// MARK: - Trial State

@MainActor
final class OnboardingTrialState: ObservableObject {
    let settings: AppSettings
    let permissions: UIPermissionMonitor
    let voiceModel: VoiceModelStore
    let voiceSession: TrialVoiceSession

    enum VoiceTrigger: Equatable, Sendable {
        case shortcut
        case pointer
        case keyboard
    }

    @Published var inputText = ""
    @Published private(set) var outcome: OnboardingTrialOutcome?
    @Published private(set) var voiceError: String?
    @Published private(set) var orbCelebration = false
    /// Incremented whenever keyboard focus should return to the trial input field (open on Step 7, post-voice, fill).
    @Published private(set) var focusFieldRevision: UInt64 = 0
    @Published private(set) var gestureTracker = TrialHoldGestureTracker()
    /// How the current voice session was started, so losing window focus cancels keyboard-toggled capture
    /// while leaving a held global shortcut intact as long as the window remains visible.
    @Published private(set) var activeVoiceTrigger: VoiceTrigger?

    /// Optional hook to stop TTS or check Astra clip before opening the trial microphone.
    var onWillBeginVoiceCapture: (() -> Bool)?

    private var celebrationTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(
        settings: AppSettings,
        permissions: UIPermissionMonitor,
        voiceModel: VoiceModelStore,
        voiceSession: TrialVoiceSession? = nil
    ) {
        self.settings = settings
        self.permissions = permissions
        self.voiceModel = voiceModel
        let session = voiceSession ?? TrialVoiceSession(settings: settings, voiceModel: voiceModel)
        self.voiceSession = session

        session.onTranscript = { [weak self] text in
            guard let self else { return }
            self.submit(text)
            self.requestFieldFocus()
        }
        session.onError = { [weak self] message in
            guard let self else { return }
            self.gestureTracker.markCancelled()
            self.voiceError = message
            self.announceForVoiceOver("\(L10n.tr("onboarding.trial.voice_error.title")). \(message)")
            self.requestFieldFocus()
        }

        // Forward session state updates to keep SwiftUI views in sync with recording/decoding/level/liveTranscript.
        session.objectWillChange
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
            .store(in: &cancellables)

        session.$phase
            .sink { [weak self] nextPhase in
                MainActor.assumeIsolated {
                    if nextPhase == .idle {
                        self?.activeVoiceTrigger = nil
                    }
                }
            }
            .store(in: &cancellables)
    }

    var voiceAvailability: OnboardingTrialVoiceAvailability {
        OnboardingTrialVoiceAvailability.resolve(
            settings: settings,
            micState: permissions.state(.microphone),
            speechState: permissions.state(.speechRecognition),
            voiceModel: voiceModel
        )
    }

    var voicePhase: TrialVoiceSession.Phase { voiceSession.phase }
    var liveTranscript: String { voiceSession.liveTranscript }
    var voiceLevel: Float { voiceSession.level }
    var isVoiceActive: Bool { voiceSession.phase != .idle }
    var hasSucceeded: Bool { outcome?.isSuccess ?? false }

    var trimmedInput: String {
        inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSend: Bool {
        !trimmedInput.isEmpty && !isVoiceActive
    }

    var orbState: OrbState {
        switch voiceSession.phase {
        case .recording:
            return .listening(level: Double(voiceSession.level))
        case .decoding:
            return .thinking
        case .idle:
            return orbCelebration ? .done : .idle
        }
    }

    func requestFieldFocus() {
        focusFieldRevision &+= 1
    }

    /// Loads an already-downloaded on-Mac model when entering Step 7 without ever triggering a download.
    func prepareInstalledLocalModelIfNeeded() {
        guard settings.voiceAccuracy != .appleOnly,
              settings.localPushToTalk,
              settings.voiceModelLanguage != nil,
              permissions.state(.microphone) == .granted else { return }
        if VoiceModelChoiceRow.status(for: settings.voiceAccuracy, store: voiceModel) == .notLoaded {
            voiceModel.select(settings.voiceAccuracy)
            voiceModel.prepare(allowDownload: false)
        }
    }

    func startOrRetryLocalModelDownload() {
        guard settings.voiceAccuracy != .appleOnly else { return }
        voiceModel.select(settings.voiceAccuracy)
        voiceModel.prepare(allowDownload: true)
    }

    func submitCurrentInput() {
        submit(inputText)
    }

    func submit(_ text: String) {
        guard let evaluated = OnboardingTrialEvaluator.evaluate(text, settings: settings) else { return }
        voiceError = nil
        inputText = ""
        outcome = evaluated
        if evaluated.isSuccess {
            triggerOrbCelebration()
        } else {
            cancelOrbCelebration()
        }
        announceOutcomeForVoiceOver(evaluated)
    }

    func fillSampleCommand() {
        voiceError = nil
        outcome = nil
        cancelOrbCelebration()
        inputText = L10n.tr("onboarding.trial.sample_command")
        requestFieldFocus()
    }

    // MARK: - Voice triggers (shortcut, pointer hold button, keyboard toggle, Esc)

    func pressVoice(trigger: VoiceTrigger = .shortcut) {
        guard let engine = voiceAvailability.readyEngine else { return }
        if let allow = onWillBeginVoiceCapture, !allow() { return }
        voiceError = nil
        voiceSession.press(engine: engine)
        activeVoiceTrigger = (voiceSession.phase != .idle) ? trigger : nil
    }

    func releaseVoice() {
        voiceSession.release()
        if voiceSession.phase == .idle {
            activeVoiceTrigger = nil
        }
    }

    /// Pointer drag gesture changed: only the first press starts recording; jitter after Esc/error is ignored.
    func pointerHoldChanged() {
        guard gestureTracker.changed() else { return }
        pressVoice(trigger: .pointer)
    }

    /// Pointer drag gesture ended: releases only if not already cancelled by Esc/error during this hold.
    func pointerHoldEnded() {
        guard gestureTracker.ended() else { return }
        releaseVoice()
    }

    /// Keyboard Space / VoiceOver activation toggles listening so speaking works without a mouse.
    func toggleVoiceFromKeyboard() {
        guard voiceAvailability.isReady else { return }
        if voiceSession.phase == .recording {
            releaseVoice()
        } else if voiceSession.phase == .decoding {
            cancelVoiceFromEscape()
        } else {
            pressVoice(trigger: .keyboard)
        }
    }

    /// Closes the microphone a key or VoiceOver opened when the wizard loses key focus, without interrupting a global
    /// shortcut held from another app while the window stays visible. What was said before is still written.
    func cancelKeyboardVoiceIfActive() {
        guard activeVoiceTrigger == .keyboard, voiceSession.phase == .recording else { return }
        activeVoiceTrigger = nil
        voiceSession.cancel()
    }

    /// Stops microphone / cancels decode without closing the wizard window.
    func cancelVoiceFromEscape() {
        gestureTracker.markCancelled()
        activeVoiceTrigger = nil
        voiceSession.cancel()
        requestFieldFocus()
    }

    func resetForWindowOpen() {
        gestureTracker = TrialHoldGestureTracker()
        activeVoiceTrigger = nil
        voiceSession.cancel()
        voiceError = nil
        outcome = nil
        inputText = ""
        cancelOrbCelebration()
    }

    func resetForDeactivation() {
        gestureTracker = TrialHoldGestureTracker()
        activeVoiceTrigger = nil
        voiceSession.cancel()
        cancelOrbCelebration()
    }

    // MARK: - Private helpers

    private func announceOutcomeForVoiceOver(_ outcome: OnboardingTrialOutcome) {
        switch outcome {
        case .commandsList:
            announceForVoiceOver(L10n.tr("onboarding.trial.result.commands_title"))
        case .worksAfterClosing:
            announceForVoiceOver(L10n.tr("onboarding.trial.result.after_close"))
        case .refused(let message):
            announceForVoiceOver(message)
        case .unrecognized(let input):
            let quote = OnboardingTrialEvaluator.displayQuote(input)
            announceForVoiceOver(
                "\(L10n.format("onboarding.trial.result.unrecognized_title", quote)) \(L10n.tr("onboarding.trial.result.unrecognized_detail"))"
            )
        }
    }

    private func announceForVoiceOver(_ text: String) {
        guard !text.isEmpty else { return }
        AccessibilityNotification.Announcement(text).post()
    }

    private func triggerOrbCelebration() {
        celebrationTask?.cancel()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            orbCelebration = false
            return
        }
        orbCelebration = true
        celebrationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            self?.orbCelebration = false
        }
    }

    private func cancelOrbCelebration() {
        celebrationTask?.cancel()
        celebrationTask = nil
        orbCelebration = false
    }
}

// MARK: - Step 7 View

/// Step 7 of 7: live command trial using `LocalCommand.recognize` and `SettingsCommandCatalog` (no AI, no permissions).
struct OnboardingTrialStepView: View {
    @ObservedObject var trial: OnboardingTrialState
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var voiceModel: VoiceModelStore
    let hotKeyName: String
    let isCurrent: Bool

    @FocusState private var fieldFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var availability: OnboardingTrialVoiceAvailability {
        trial.voiceAvailability
    }

    var body: some View {
        let _ = OnboardingRedraws.count()
        VStack(alignment: .leading, spacing: 14) {
            trialScene
                .padding(.bottom, 2)

            if !trial.hasSucceeded {
                OnboardingHeading(
                    page: .trial,
                    title: l10n.tr(availability.isReady ? "onboarding.trial.title.voice" : "onboarding.trial.title.type"),
                    detail: l10n.tr("onboarding.trial.detail"),
                    highlightedSuffix: l10n.tr("onboarding.trial.sample_command")
                )

                engineStatusBanner
            }

            if let voiceError = trial.voiceError {
                voiceErrorBanner(voiceError)
            }

            if let outcome = trial.outcome {
                outcomeCard(outcome)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
            }
        }
        .onAppear {
            if isCurrent {
                trial.prepareInstalledLocalModelIfNeeded()
                DispatchQueue.main.async { fieldFocused = true }
            }
        }
        .onChange(of: isCurrent) { _, active in
            if active {
                trial.prepareInstalledLocalModelIfNeeded()
                DispatchQueue.main.async { fieldFocused = true }
            }
        }
        .onChange(of: trial.focusFieldRevision) { _, _ in
            if isCurrent {
                DispatchQueue.main.async { fieldFocused = true }
            }
        }
    }

    // MARK: - Scene with live trial bar (matches accepted mockup)

    private var trialScene: some View {
        GeometryReader { geometry in
            let scale = min(1.0, geometry.size.width / 504.0)
            ZStack(alignment: .top) {
                AppearanceWallpaper(colors: settings.appearance.colors)
                    .accessibilityHidden(true)
                MenuBarSample(scale: 0.78 * scale)
                    .frame(width: geometry.size.width, height: 27)
                    .accessibilityHidden(true)
                OrbView(style: settings.appearance, state: trial.orbState, size: 46)
                    .position(x: geometry.size.width / 2, y: 60)
                    .accessibilityHidden(true)

                trialBar
                    .padding(.horizontal, 28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 18)
            }
        }
        .frame(height: 168)
        .environment(\.colorScheme, .dark)
        .environment(\.look, settings.appearance)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
    }

    private var trialBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.uiAccent)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            ZStack(alignment: .leading) {
                if trial.voicePhase == .recording {
                    Text(trial.liveTranscript.isEmpty
                         ? l10n.tr("onboarding.trial.placeholder.listening")
                         : trial.liveTranscript)
                        .font(.system(size: 15))
                        .foregroundStyle(trial.liveTranscript.isEmpty ? SettingsTheme.inkSecondary : SettingsTheme.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if trial.voicePhase == .decoding {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(l10n.tr("onboarding.trial.placeholder.transcribing"))
                            .font(.system(size: 14))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField(
                        l10n.tr(availability.isReady ? "onboarding.trial.placeholder.voice" : "onboarding.trial.placeholder.type"),
                        text: $trial.inputText
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(SettingsTheme.ink)
                    .focused($fieldFocused)
                    .onSubmit {
                        trial.submitCurrentInput()
                    }
                    .accessibilityLabel(l10n.tr(availability.isReady ? "onboarding.trial.title.voice" : "onboarding.trial.title.type"))
                }
            }
            .frame(height: 34)

            if availability.isReady {
                TrialHoldMicButton(trial: trial, hotKeyName: hotKeyName)
            }

            Button {
                trial.submitCurrentInput()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(trial.canSend ? Color(red: 0.05, green: 0.07, blue: 0.12) : SettingsTheme.inkSecondary)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle().fill(trial.canSend ? Color.white : Color.white.opacity(0.09))
                    )
            }
            .buttonStyle(.plain)
            .disabled(!trial.canSend)
            .accessibilityLabel(l10n.tr("onboarding.trial.send.a11y"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 9)
        .frame(height: 50)
        .background(
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(white: 0.122), Color(white: 0.063)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(fieldFocused ? Color.white.opacity(0.65) : Color.white.opacity(0.17), lineWidth: fieldFocused ? 1.5 : 0.75)
        )
    }

    // MARK: - Engine readiness banner

    @ViewBuilder
    private var engineStatusBanner: some View {
        switch availability {
        case .ready:
            HStack(spacing: 6) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.uiSoft)
                    .accessibilityHidden(true)
                Text(l10n.format("onboarding.trial.mic_button.hint", hotKeyName))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 2)

        case .downloading(let fraction):
            let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.format("onboarding.trial.engine.downloading", String(percent)))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(SettingsTheme.ink)
                ProgressView(value: min(max(fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(Color.uiAccent)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(SettingsCardBackground())

        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l10n.tr("onboarding.trial.engine.preparing"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.ink)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())

        case .notDownloaded:
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.uiSoft)
                    .accessibilityHidden(true)
                Text(l10n.tr("onboarding.trial.engine.not_downloaded"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(l10n.tr("onboarding.trial.engine.download")) {
                    trial.startOrRetryLocalModelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(SettingsCardBackground())

        case .failed(let message):
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.tr("onboarding.trial.engine.failed"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(l10n.tr("onboarding.trial.engine.retry")) {
                    trial.startOrRetryLocalModelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(SettingsCardBackground())

        case .unavailable:
            EmptyView()
        }
    }

    private func voiceErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.red)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr("onboarding.trial.voice_error.title"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }

    // MARK: - Outcome card

    @ViewBuilder
    private func outcomeCard(_ outcome: OnboardingTrialOutcome) -> some View {
        switch outcome {
        case .commandsList(let groups):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(l10n.tr("onboarding.trial.result.commands_title"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)
                }

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Image(systemName: group.systemImage)
                                        .font(.system(size: 10, weight: .medium))
                                        .accessibilityHidden(true)
                                    Text(group.title.uppercased())
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .tracking(0.6)
                                }
                                .foregroundStyle(SettingsTheme.inkSecondary)

                                ForEach(group.items) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(item.phrase)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(SettingsTheme.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 8)
                                        Text(item.detail)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(SettingsTheme.inkSecondary)
                                            .multilineTextAlignment(.trailing)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.vertical, 1)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
                .scrollIndicators(.visible)
                .frame(maxHeight: 210)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())

        case .worksAfterClosing(let input, _):
            let quote = OnboardingTrialEvaluator.displayQuote(input)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.uiSoft)
                        .accessibilityHidden(true)
                    Text(l10n.tr("onboarding.trial.result.after_close"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)
                }
                Text(l10n.tr("onboarding.trial.result.after_close_hint"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(l10n.format("settings.commands.quoted_phrase", quote))
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .lineLimit(2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())

        case .refused(let message):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())

        case .unrecognized(let input):
            let quote = OnboardingTrialEvaluator.displayQuote(input)
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.format("onboarding.trial.result.unrecognized_title", quote))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Text(l10n.tr("onboarding.trial.result.unrecognized_detail"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(l10n.tr("onboarding.trial.result.fill_command")) {
                    trial.fillSampleCommand()
                    fieldFocused = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsCardBackground())
        }
    }
}

/// Hold-to-speak microphone button inside Step 7:
/// - Pointer press-and-hold uses `TrialHoldGestureTracker` (Esc/error during hold ignores jitter until release + fresh press).
/// - Tab-focusable with Space key + VoiceOver action (full keyboard access without a mouse).
private struct TrialHoldMicButton: View {
    @ObservedObject var trial: OnboardingTrialState
    let hotKeyName: String
    @FocusState private var isFocused: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let active = trial.voicePhase == .recording
        Image(systemName: "mic.fill")
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(active ? Color.uiOnAccent : SettingsTheme.ink)
            .frame(width: 32, height: 32)
            .background(
                Circle().fill(active ? Color.uiAccent : Color.white.opacity(0.11))
            )
            .overlay(
                Circle().strokeBorder(isFocused ? Color.uiAccent : Color.clear, lineWidth: 2)
            )
            .contentShape(Circle())
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(.space) {
                trial.toggleVoiceFromKeyboard()
                return .handled
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        trial.pointerHoldChanged()
                    }
                    .onEnded { _ in
                        trial.pointerHoldEnded()
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(l10n.tr("onboarding.trial.mic_button.a11y"))
            .accessibilityHint(l10n.format("onboarding.trial.mic_button.hint", hotKeyName))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) {
                trial.toggleVoiceFromKeyboard()
            }
    }
}

/// Footer actions for Step 7 (Trial), enforcing `pager.acceptsPrimaryAction()` (0.4 s cooldown on step and
/// button-meaning changes + repeat/double-click guard).
struct OnboardingTrialFooterActions: View {
    let pager: OnboardingPager
    @ObservedObject var trial: OnboardingTrialState
    let onSkip: () -> Void
    let onFinish: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var primaryActionRole: String {
        (trial.hasSucceeded && trial.trimmedInput.isEmpty) ? "trial.finish" : "trial.send"
    }

    var body: some View {
        HStack(spacing: 12) {
            if trial.hasSucceeded && trial.trimmedInput.isEmpty {
                Button {
                    if pager.acceptsPrimaryAction() { onFinish() }
                } label: {
                    Text(l10n.tr("onboarding.trial.finish")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
            } else {
                Button(l10n.tr("onboarding.look.skip")) {
                    if pager.acceptsFinish() { onSkip() }
                }
                .buttonStyle(.borderless)
                Button {
                    if pager.acceptsPrimaryAction() {
                        trial.submitCurrentInput()
                        pager.notePrimaryActionRole(primaryActionRole)
                    }
                } label: {
                    Text(l10n.tr("onboarding.trial.send")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
                .disabled(!trial.canSend)
            }
        }
        .onAppear { pager.notePrimaryActionRole(primaryActionRole) }
        .onChange(of: primaryActionRole) { _, role in pager.notePrimaryActionRole(role) }
    }
}
