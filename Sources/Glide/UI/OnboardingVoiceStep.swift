import AppKit
import Combine
import SwiftUI
import GlideCore

/// The three push-to-talk voice choices in Step 6 of the setup wizard (Preview 9, section A).
enum OnboardingVoiceChoice: String, CaseIterable, Identifiable, Sendable {
    /// On-Mac model (Parakeet, or keeps saved Cohere), local-only push-to-talk, asks only for Microphone.
    case localModel
    /// Apple Speech, separate Hyperglide consent then macOS Microphone + Speech Recognition; saves only after all three.
    case appleSpeech
    /// Stay with typing: asks for nothing, saves nothing.
    case typing

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .localModel: return "laptopcomputer"
        case .appleSpeech: return "waveform"
        case .typing: return "keyboard"
        }
    }

    var titleKey: String {
        switch self {
        case .localModel: return "onboarding.voice.choice.local.title"
        case .appleSpeech: return "onboarding.voice.choice.apple.title"
        case .typing: return "onboarding.voice.choice.typing.title"
        }
    }

    var subtitleKey: String {
        switch self {
        case .localModel: return "onboarding.voice.choice.local.subtitle"
        case .appleSpeech: return "onboarding.voice.choice.apple.subtitle"
        case .typing: return "onboarding.voice.choice.typing.subtitle"
        }
    }
}

/// Pure, testable state controller for Step 6 (Microphone) of the seven-step setup wizard.
///
/// Persistence rules:
/// - Selecting a radio row never writes settings, starts downloads, or asks macOS.
/// - Reopened wizard shows the current state:
///   - `localPushToTalk` on (with non-Apple engine) -> `.localModel` (preserves saved Cohere `.best`, never replaces with Parakeet)
///   - `localPushToTalk` off (or `.appleOnly`) AND `appleSpeechConsent == .granted` -> `.appleSpeech`
///   - otherwise -> `nil` (nothing selected)
///   and writes nothing unless the user consciously changes it.
/// - "Model na Macu" saves Parakeet (unless Cohere `.best` is already saved) and `localPushToTalk = true`
///   immediately on activation, even before download finishes, leaves `appleSpeechConsent` untouched,
///   starts background download, and requests only macOS Microphone.
/// - "Apple Speech" requires separate in-step Hyperglide consent (not confirmed by Return), then macOS Microphone,
///   then macOS Speech Recognition, and writes `appleSpeechConsent = .granted` and `voiceAccuracy = .appleOnly` ONLY
///   as the direct result of succeeding inside this step. Any macOS denial or leaving the step ends the wait;
///   polling System Settings NEVER commits consent or engine later.
/// - "Będę pisać" requests nothing and writes nothing.
@MainActor
final class OnboardingVoiceState: ObservableObject {
    let settings: AppSettings
    let permissions: UIPermissionMonitor
    let voiceModel: VoiceModelStore
    private let permissionsProvider: PermissionsProviding

    @Published var selectedChoice: OnboardingVoiceChoice?
    @Published private(set) var awaitingMacOSPrompt = false
    @Published private(set) var micDeniedNotice = false
    @Published private(set) var speechDeniedNotice = false

    private var requestGeneration: UInt64 = 0
    private var cancellables = Set<AnyCancellable>()

    init(
        settings: AppSettings,
        permissions: UIPermissionMonitor,
        permissionsProvider: PermissionsProviding,
        voiceModel: VoiceModelStore
    ) {
        self.settings = settings
        self.permissions = permissions
        self.permissionsProvider = permissionsProvider
        self.voiceModel = voiceModel
        self.selectedChoice = Self.detectSavedChoice(settings: settings)
        syncDenialNoticesFromCurrentState()

        permissions.$states
            .dropFirst()
            .sink { [weak self] nextStates in
                MainActor.assumeIsolated { self?.handlePermissionStateChange(nextStates) }
            }
            .store(in: &cancellables)
    }

    // MARK: - Saved choice detection (read-only)

    /// Reads the currently saved voice setup without writing anything.
    /// Reopened wizard:
    /// - `localPushToTalk` on (and non-Apple engine) -> `.localModel`
    /// - `localPushToTalk` off (or `.appleOnly`) and `appleSpeechConsent == .granted` -> `.appleSpeech`
    /// - otherwise -> `nil` (nothing selected)
    static func detectSavedChoice(settings: AppSettings) -> OnboardingVoiceChoice? {
        if settings.isOnboardingFinished {
            if settings.voiceAccuracy != .appleOnly && settings.localPushToTalk {
                return .localModel
            }
            if (settings.voiceAccuracy == .appleOnly || !settings.localPushToTalk),
               settings.appleSpeechConsent == .granted {
                return .appleSpeech
            }
            return nil
        }

        // First run (unfinished wizard): show only an explicitly made choice from earlier in this wizard run.
        if settings.voiceAccuracy != .appleOnly && settings.localPushToTalkWasChosen && settings.localPushToTalk {
            return .localModel
        }
        if settings.voiceAccuracy == .appleOnly && settings.appleSpeechConsent == .granted {
            return .appleSpeech
        }
        return nil
    }

    /// Preserves Cohere (`.best`) if already saved; otherwise uses `.parakeetV3`.
    var effectiveLocalModel: VoiceAccuracy {
        settings.voiceAccuracy == .best ? .best : .parakeetV3
    }

    /// True ONLY when local-model push-to-talk is genuinely persisted (`localPushToTalkWasChosen`),
    /// so neither the "voice stays on this Mac" promise nor "Next" appears while Apple Speech could still be used.
    var isLocalSaved: Bool {
        settings.voiceAccuracy != .appleOnly && settings.localPushToTalk && settings.localPushToTalkWasChosen
    }

    /// True ONLY when "Przy przytrzymaniu skrótu głos zostaje na Macu." may be displayed.
    var showsLocalStaysOnMacPromise: Bool {
        selectedChoice == .localModel && isLocalModelSupportedForCurrentLanguage && isLocalSaved
    }

    /// True when Apple Speech is already the active saved configuration.
    var isAppleSaved: Bool {
        guard settings.appleSpeechConsent == .granted else { return false }
        return settings.voiceAccuracy == .appleOnly || (!settings.localPushToTalk && settings.isOnboardingFinished)
    }

    var isLocalModelSupportedForCurrentLanguage: Bool {
        VoiceModelLanguages.language(forLocaleIdentifier: settings.speechLocale.identifier, model: effectiveLocalModel) != nil
    }

    var currentSpeechLanguageDisplayName: String {
        let localeID = settings.speechLocale.identifier
        let uiLocale = Locale(identifier: AppLocalization.shared.language == .polish ? "pl" : "en")
        let code = settings.speechLocale.language.languageCode?.identifier ?? ""
        let raw = (!code.isEmpty ? uiLocale.localizedString(forLanguageCode: code) : nil)
            ?? uiLocale.localizedString(forIdentifier: localeID)
            ?? localeID
        guard let first = raw.first else { return localeID }
        if AppLocalization.shared.language == .english {
            return first.uppercased() + raw.dropFirst()
        }
        return raw
    }

    var localModelStatus: VoiceModelState {
        VoiceModelChoiceRow.status(for: effectiveLocalModel, store: voiceModel)
    }

    var microphoneState: PermissionState { permissions.state(.microphone) }
    var speechRecognitionState: PermissionState { permissions.state(.speechRecognition) }

    /// True when the currently selected option is already active and its macOS permission(s) are granted,
    /// so the primary footer action is simply "Next" without modifying settings.
    var canAdvanceDirectly: Bool {
        switch selectedChoice {
        case nil:
            return false
        case .typing:
            return true
        case .localModel:
            return isLocalModelSupportedForCurrentLanguage && isLocalSaved && microphoneState == .granted
        case .appleSpeech:
            return isAppleSaved && microphoneState == .granted && speechRecognitionState == .granted
        }
    }

    /// True when the inline Hyperglide Apple Speech consent card should be shown for `.appleSpeech`.
    var needsAppleHyperglideConsent: Bool {
        guard selectedChoice == .appleSpeech else { return false }
        guard !awaitingMacOSPrompt, !micDeniedNotice, !speechDeniedNotice else { return false }
        return settings.appleSpeechConsent != .granted
    }

    /// True when the wizard has confirmed voice access for the active selection.
    var showsConfirmedVoiceBanner: Bool {
        switch selectedChoice {
        case .localModel:
            return isLocalModelSupportedForCurrentLanguage && isLocalSaved && microphoneState == .granted
        case .appleSpeech:
            return isAppleSaved && microphoneState == .granted && speechRecognitionState == .granted
        case .typing, nil:
            return false
        }
    }

    // MARK: - Lifecycle

    func windowWillOpen() {
        cancelInFlightPrompt()
        selectedChoice = Self.detectSavedChoice(settings: settings)
        syncDenialNoticesFromCurrentState()
    }

    /// Called when leaving Step 6 (Back, Next, Skip, or closing the window): ends any pending macOS wait.
    func leaveStep() {
        cancelInFlightPrompt()
    }

    func cleanupOnWindowClose() {
        cancelInFlightPrompt()
    }

    private func cancelInFlightPrompt() {
        requestGeneration &+= 1
        awaitingMacOSPrompt = false
    }

    // MARK: - User selection (never saves or prompts)

    func select(_ choice: OnboardingVoiceChoice) {
        if choice == .localModel && !isLocalModelSupportedForCurrentLanguage {
            return
        }
        guard selectedChoice != choice else { return }
        cancelInFlightPrompt()
        selectedChoice = choice
        syncDenialNoticesFromCurrentState()
    }

    // MARK: - Local model activation

    /// Persists the local model engine (keeping saved Cohere `.best`, otherwise `.parakeetV3`) and
    /// `localPushToTalk = true` (`localPushToTalkWasChosen == true`) without touching `appleSpeechConsent`.
    private func persistLocalModelChoice() {
        let targetModel = effectiveLocalModel
        if settings.voiceAccuracy != targetModel {
            settings.voiceAccuracy = targetModel
        }
        if !settings.localPushToTalk || !settings.localPushToTalkWasChosen {
            settings.localPushToTalk = true
        }
    }

    /// Consciously activates "Model na Macu":
    /// - Always saves `localPushToTalk = true` (`localPushToTalkWasChosen == true`) and the local engine
    ///   (preserving saved Cohere `.best`, otherwise `.parakeetV3`) immediately, even before download finishes.
    /// - Starts loading or downloading the target local model (Parakeet or Cohere when missing).
    /// - Leaves `appleSpeechConsent` untouched.
    /// - Requests ONLY macOS Microphone permission (never Speech Recognition).
    @discardableResult
    func activateLocalModel() -> Task<Void, Never>? {
        guard isLocalModelSupportedForCurrentLanguage, !awaitingMacOSPrompt else { return nil }
        selectedChoice = .localModel
        speechDeniedNotice = false

        persistLocalModelChoice()
        let targetModel = effectiveLocalModel
        voiceModel.select(targetModel)
        if !voiceModel.isReady && !voiceModel.state.isBusy {
            voiceModel.prepare(allowDownload: true)
        }

        permissions.refresh()
        if permissions.state(.microphone) == .granted {
            micDeniedNotice = false
            return nil
        }

        requestGeneration &+= 1
        let token = requestGeneration
        awaitingMacOSPrompt = true
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.permissionsProvider.request(.microphone)
            self.permissions.refresh()
            guard self.requestGeneration == token else { return }
            self.awaitingMacOSPrompt = false
            self.micDeniedNotice = (result != .granted)
        }
    }

    /// Starts or retries download/load for the effective local model and persists the local choice.
    func startOrRetryLocalDownload() {
        guard isLocalModelSupportedForCurrentLanguage else { return }
        persistLocalModelChoice()
        let target = effectiveLocalModel
        voiceModel.select(target)
        voiceModel.prepare(allowDownload: true)
    }

    // MARK: - Apple Speech activation (Hyperglide consent -> macOS mic -> macOS speech -> save)

    /// User explicitly accepted Hyperglide's separate Apple Speech consent (click or Space, never Return).
    /// Nothing is written to `AppSettings` yet: macOS Microphone and Speech Recognition are requested in order,
    /// and `appleSpeechConsent = .granted` + `voiceAccuracy = .appleOnly` are written ONLY if all three succeed
    /// directly within this step. Any denial or leaving the step ends the wait and writes nothing.
    @discardableResult
    func acceptAppleHyperglideConsentAndRequestMacOS() -> Task<Void, Never>? {
        guard !awaitingMacOSPrompt else { return nil }
        selectedChoice = .appleSpeech
        micDeniedNotice = false
        speechDeniedNotice = false
        return runAppleMacOSPrompts()
    }

    /// User clicked "Not now" on Hyperglide's Apple Speech consent card: writes nothing.
    func declineAppleHyperglideConsent() {
        cancelInFlightPrompt()
        micDeniedNotice = false
        speechDeniedNotice = false
        selectedChoice = nil
    }

    /// Continues Apple Speech when Hyperglide consent was ALREADY saved earlier and the user clicks
    /// the explicit action button inside Step 6.
    @discardableResult
    func continueAppleSpeechPermissionFlow() -> Task<Void, Never>? {
        guard selectedChoice == .appleSpeech, !awaitingMacOSPrompt else { return nil }
        guard settings.appleSpeechConsent == .granted else { return nil }
        micDeniedNotice = false
        speechDeniedNotice = false
        return runAppleMacOSPrompts()
    }

    private func runAppleMacOSPrompts() -> Task<Void, Never> {
        requestGeneration &+= 1
        let token = requestGeneration
        awaitingMacOSPrompt = true

        return Task { @MainActor [weak self] in
            guard let self else { return }

            var mic = self.permissionsProvider.state(.microphone)
            if mic != .granted {
                mic = await self.permissionsProvider.request(.microphone)
                self.permissions.refresh()
                guard self.requestGeneration == token else { return }
            }

            guard mic == .granted else {
                self.awaitingMacOSPrompt = false
                self.micDeniedNotice = true
                self.speechDeniedNotice = false
                // Denial ends the wait immediately; write NOTHING to AppSettings.
                return
            }

            var speech = self.permissionsProvider.state(.speechRecognition)
            if speech != .granted {
                speech = await self.permissionsProvider.request(.speechRecognition)
                self.permissions.refresh()
                guard self.requestGeneration == token else { return }
            }

            guard speech == .granted else {
                self.awaitingMacOSPrompt = false
                self.micDeniedNotice = false
                self.speechDeniedNotice = true
                // Denial ends the wait immediately; write NOTHING to AppSettings.
                return
            }

            // Direct success inside Step 6: write exact two keys from the table.
            self.commitAppleSpeechSettingsIfNeeded()
            self.awaitingMacOSPrompt = false
            self.micDeniedNotice = false
            self.speechDeniedNotice = false
        }
    }

    private func commitAppleSpeechSettingsIfNeeded() {
        if settings.appleSpeechConsent != .granted {
            settings.setAppleSpeechConsent(.granted)
        }
        if settings.voiceAccuracy != .appleOnly {
            settings.voiceAccuracy = .appleOnly
        }
    }

    func openSystemSettingsForDeniedPermission() {
        if speechDeniedNotice && microphoneState == .granted {
            permissions.openSystemSettings(.speechRecognition)
        } else {
            permissions.openSystemSettings(.microphone)
        }
    }

    // MARK: - Permission polling sync (read-only UI refresh; NEVER writes settings)

    private func handlePermissionStateChange(_ updatedStates: [PermissionKind: PermissionState]) {
        let mic = updatedStates[.microphone] ?? .notDetermined
        let speech = updatedStates[.speechRecognition] ?? .notDetermined

        switch selectedChoice {
        case .localModel:
            if mic == .granted {
                micDeniedNotice = false
            } else if isLocalSaved && mic == .denied {
                micDeniedNotice = true
            }

        case .appleSpeech:
            guard !awaitingMacOSPrompt else { return }
            // Never write consent or voiceAccuracy from polling. Only clear stale denial notices.
            if mic == .granted && micDeniedNotice {
                micDeniedNotice = false
            }
            if speech == .granted && speechDeniedNotice {
                speechDeniedNotice = false
            }
            if isAppleSaved {
                syncDenialNoticesFromCurrentState(mic: mic, speech: speech)
            }

        case .typing, nil:
            break
        }
    }

    private func syncDenialNoticesFromCurrentState(mic: PermissionState? = nil, speech: PermissionState? = nil) {
        let mic = mic ?? permissions.state(.microphone)
        let speech = speech ?? permissions.state(.speechRecognition)
        switch selectedChoice {
        case .localModel:
            micDeniedNotice = isLocalSaved && mic == .denied
            speechDeniedNotice = false
        case .appleSpeech:
            if isAppleSaved {
                micDeniedNotice = mic == .denied
                speechDeniedNotice = mic == .granted && speech == .denied
            } else {
                micDeniedNotice = false
                speechDeniedNotice = false
            }
        case .typing, nil:
            micDeniedNotice = false
            speechDeniedNotice = false
        }
    }
}

// MARK: - Step 6 View

/// Step 6 of 7: choose how to speak when holding the shortcut (on-Mac model, Apple Speech, or typing).
struct OnboardingVoiceStepView: View {
    @ObservedObject var voice: OnboardingVoiceState
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var voiceModel: VoiceModelStore
    let pager: OnboardingPager
    let hotKeyName: String

    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = OnboardingRedraws.count()
        VStack(alignment: .leading, spacing: 14) {
            voiceScene
                .padding(.bottom, 2)

            OnboardingHeading(
                page: .microphone,
                title: l10n.tr("onboarding.microphone.title"),
                detail: l10n.tr("onboarding.voice.detail")
            )

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(OnboardingVoiceChoice.allCases.enumerated()), id: \.element.id) { index, choice in
                    if index > 0 {
                        Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
                    }
                    choiceRow(choice)
                }
            }
            .background(SettingsCardBackground())
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onMoveCommand(perform: moveChoice)

            statusBanner

            Text(l10n.tr("onboarding.voice.footnote"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    // MARK: - Scene (matches accepted mockup)

    private var voiceScene: some View {
        let isVoiceReady = voice.showsConfirmedVoiceBanner
        return GeometryReader { geometry in
            let scale = min(1.0, geometry.size.width / 504.0)
            ZStack(alignment: .top) {
                AppearanceWallpaper(colors: settings.appearance.colors)
                MenuBarSample(scale: 0.78 * scale)
                    .frame(width: geometry.size.width, height: 27)
                OrbView(style: settings.appearance, state: .idle, size: 46)
                    .position(x: geometry.size.width / 2, y: 50)

                HStack(spacing: 8) {
                    Image(systemName: isVoiceReady ? "mic.fill" : "keyboard")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isVoiceReady ? Color.uiSoft : SettingsTheme.inkSecondary)
                        .accessibilityHidden(true)
                    Text(l10n.tr("onboarding.voice.scene.sample"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                }
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(OrbSurfaceFill(shape: Capsule()))
                .offset(y: 88)

                HStack(spacing: 7) {
                    SettingsKeycap(text: hotKeyName)
                    Text(l10n.tr("onboarding.voice.scene.hold"))
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.ink.opacity(0.84))
                }
                .offset(y: 136)
            }
        }
        .frame(height: 168)
        .environment(\.colorScheme, .dark)
        .environment(\.look, settings.appearance)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.07)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.tr("onboarding.microphone.title"))
    }

    // MARK: - Choice rows

    @ViewBuilder
    private func choiceRow(_ choice: OnboardingVoiceChoice) -> some View {
        let disabled = (choice == .localModel && !voice.isLocalModelSupportedForCurrentLanguage)
        let isSelected = voice.selectedChoice == choice && !disabled
        let rightSubtitle: String = {
            if choice == .localModel && voice.effectiveLocalModel == .best {
                return l10n.tr("onboarding.voice.choice.local.subtitle_cohere")
            }
            return l10n.tr(choice.subtitleKey)
        }()

        VStack(alignment: .leading, spacing: 0) {
            OnboardingVoiceRadioButton(
                title: l10n.tr(choice.titleKey),
                subtitle: rightSubtitle,
                symbol: choice.symbol,
                isSelected: isSelected,
                isDisabled: disabled
            ) {
                withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
                    voice.select(choice)
                }
            }

            if disabled {
                // Single crisp notice outside the disabled control (no repeated language, no double-dimming).
                Text(l10n.format("onboarding.voice.choice.local.unsupported", voice.currentSpeechLanguageDisplayName))
                    .font(.system(size: 12))
                    .foregroundStyle(Color.uiNotice)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 46)
                    .padding(.trailing, 14)
                    .padding(.bottom, 10)
            } else if isSelected {
                choiceDetail(choice)
                    .padding(.leading, 46)
                    .padding(.trailing, 14)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -4)))
            }
        }
    }

    @ViewBuilder
    private func choiceDetail(_ choice: OnboardingVoiceChoice) -> some View {
        switch choice {
        case .localModel:
            localModelDetail
        case .appleSpeech:
            appleSpeechDetail
        case .typing:
            Text(l10n.tr("onboarding.voice.choice.typing.detail"))
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var localModelDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.tr(voice.showsLocalStaysOnMacPromise
                         ? "onboarding.voice.choice.local.privacy"
                         : "onboarding.voice.choice.local.preview"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            if voice.effectiveLocalModel != .best {
                Text(l10n.tr("onboarding.voice.choice.local.detail"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if voice.awaitingMacOSPrompt {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.tr("onboarding.voice.status.asking"))
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            } else {
                localModelProgressRow
            }
        }
    }

    @ViewBuilder
    private var localModelProgressRow: some View {
        switch voice.localModelStatus {
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 5) {
                let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
                Text(l10n.format("voice.model.state.downloading", String(percent)))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(SettingsTheme.ink)
                ProgressView(value: min(max(fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(Color.uiAccent)
            }
        case .preparing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l10n.tr("voice.model.detail.preparing"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.ink)
            }
        case .ready:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(l10n.tr("onboarding.voice.status.ready_local"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.ink)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                SettingsFieldError(message)
                Button(l10n.tr("onboarding.voice.status.retry")) {
                    voice.startOrRetryLocalDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        case .notDownloaded:
            if voice.isLocalSaved && voice.microphoneState == .granted {
                Button(l10n.tr("onboarding.voice.choice.local.action_download")) {
                    voice.startOrRetryLocalDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        case .notLoaded:
            if voice.isLocalSaved {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(l10n.tr("voice.model.detail.installed"))
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            }
        }
    }

    @ViewBuilder
    private var appleSpeechDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.tr("onboarding.voice.choice.apple.privacy"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)

            if voice.awaitingMacOSPrompt {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.tr("onboarding.voice.status.asking"))
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            } else if voice.needsAppleHyperglideConsent {
                appleConsentCard
            } else if !voice.showsConfirmedVoiceBanner && !voice.micDeniedNotice && !voice.speechDeniedNotice {
                Text(l10n.tr("onboarding.voice.choice.apple.detail"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Separate Hyperglide consent card for Apple Speech: names recipient in `Color.uiNotice`,
    /// never confirmed by Return (click or Space only), respects the 0.4 s post-step settle window.
    private var appleConsentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsBadgePill(text: l10n.tr("onboarding.voice.apple_consent.badge"), tone: .warning)
            Text(l10n.tr("onboarding.voice.apple_consent.title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(l10n.tr("onboarding.voice.apple_consent.body"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(l10n.tr("onboarding.voice.apple_consent.decline")) {
                    voice.declineAppleHyperglideConsent()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(l10n.tr("onboarding.voice.apple_consent.allow")) {
                    guard pager.acceptsPrimaryAction() else { return }
                    voice.acceptAppleHyperglideConsentAndRequestMacOS()
                }
                .prominentAccentButton()
                .controlSize(.small)
            }
            Text(l10n.tr("onboarding.voice.apple_consent.no_return"))
                .font(.system(size: 11))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsTheme.well)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.uiNotice.opacity(0.35), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr("onboarding.voice.apple_consent.title"))
    }

    // MARK: - Status banners (matching accepted mockup states)

    @ViewBuilder
    private var statusBanner: some View {
        if voice.showsConfirmedVoiceBanner {
            let detail: String = {
                if voice.selectedChoice == .appleSpeech {
                    return l10n.tr("onboarding.voice.status.ready_apple")
                }
                switch voice.localModelStatus {
                case .ready:
                    return l10n.tr("onboarding.voice.status.mic_confirmed")
                case .downloading:
                    return l10n.tr("onboarding.voice.status.mic_ready_downloading")
                case .preparing, .notLoaded:
                    return l10n.tr("onboarding.voice.status.mic_ready_preparing")
                case .notDownloaded:
                    return l10n.tr("onboarding.voice.status.mic_ready_not_downloaded")
                case .failed:
                    return l10n.tr("onboarding.voice.status.mic_ready_failed")
                }
            }()
            voiceStatusCard(
                symbol: "checkmark.circle.fill",
                symbolColor: .green,
                title: l10n.tr("onboarding.voice.status.ready_title"),
                detail: detail
            )
        } else if voice.micDeniedNotice {
            voiceStatusCard(
                symbol: "mic.slash.fill",
                symbolColor: SettingsTheme.inkSecondary,
                title: l10n.tr("onboarding.voice.status.mic_denied_title"),
                detail: l10n.tr("onboarding.voice.status.mic_denied_detail")
            )
        } else if voice.speechDeniedNotice {
            voiceStatusCard(
                symbol: "info.circle.fill",
                symbolColor: SettingsTheme.inkSecondary,
                title: l10n.tr("onboarding.voice.status.speech_denied_title"),
                detail: l10n.tr("onboarding.voice.status.speech_denied_detail")
            )
        }
    }

    private func voiceStatusCard(
        symbol: String,
        symbolColor: Color,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(symbolColor)
                .frame(width: 20, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsTheme.well)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SettingsTheme.hairline, lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
    }

    // MARK: - Keyboard navigation

    private func moveChoice(_ direction: MoveCommandDirection) {
        let enabled = OnboardingVoiceChoice.allCases.filter {
            !($0 == .localModel && !voice.isLocalModelSupportedForCurrentLanguage)
        }
        guard !enabled.isEmpty else { return }
        let delta: Int = switch direction {
        case .up, .left: -1
        case .down, .right: 1
        @unknown default: 0
        }
        guard delta != 0 else { return }
        if let current = voice.selectedChoice, let index = enabled.firstIndex(of: current) {
            let next = (index + delta + enabled.count) % enabled.count
            withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
                voice.select(enabled[next])
            }
        } else {
            let target = delta > 0 ? enabled[0] : enabled[enabled.count - 1]
            withAnimation(reduceMotion ? nil : AppearanceMotion.choice) {
                voice.select(target)
            }
        }
    }
}

private struct OnboardingVoiceRadioButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let isSelected: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    if isSelected {
                        Circle()
                            .fill(Color.uiAccent)
                            .frame(width: 16, height: 16)
                        Circle()
                            .fill(Color.uiOnAccent)
                            .frame(width: 6, height: 6)
                    } else {
                        Circle()
                            .strokeBorder(Color.white.opacity(isDisabled ? 0.2 : 0.4), lineWidth: 1.5)
                            .frame(width: 16, height: 16)
                    }
                }
                .accessibilityHidden(true)

                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isDisabled ? SettingsTheme.inkTertiary : SettingsTheme.inkSecondary)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isDisabled ? SettingsTheme.inkSecondary : SettingsTheme.ink)

                Spacer(minLength: 8)

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(isDisabled ? SettingsTheme.inkTertiary : SettingsTheme.inkSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 45)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered && !isDisabled ? SettingsTheme.rowHover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(subtitle)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) {
            if !isDisabled { action() }
        }
    }
}

/// Footer actions for Step 6 (Microphone), enforcing `pager.acceptsPrimaryAction()` (0.4 s cooldown + repeat guard).
struct OnboardingVoiceFooterActions: View {
    let pager: OnboardingPager
    @ObservedObject var voice: OnboardingVoiceState
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var voiceModel: VoiceModelStore
    let onSkip: () -> Void
    let onNext: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var primaryActionRole: String {
        if voice.canAdvanceDirectly {
            return "mic.next"
        } else if voice.selectedChoice == .localModel {
            if voice.micDeniedNotice { return "mic.open_settings" }
            if voice.microphoneState != .granted { return "mic.local_request" }
            return voice.localModelStatus == .notDownloaded ? "mic.local_download" : "mic.local_use"
        } else if voice.selectedChoice == .appleSpeech {
            if voice.micDeniedNotice || voice.speechDeniedNotice { return "mic.open_settings" }
            if !voice.needsAppleHyperglideConsent && voice.settings.appleSpeechConsent == .granted {
                return "mic.apple_continue"
            }
            return "mic.apple_disabled"
        } else {
            return "mic.disabled"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            if !voice.canAdvanceDirectly {
                Button(l10n.tr("onboarding.look.skip"), action: onSkip)
                    .buttonStyle(.borderless)
            }
            primaryButton
        }
        .onAppear { pager.notePrimaryActionRole(primaryActionRole) }
        .onChange(of: primaryActionRole) { _, role in pager.notePrimaryActionRole(role) }
    }

    @ViewBuilder
    private var primaryButton: some View {
        if voice.canAdvanceDirectly {
            Button {
                if pager.acceptsPrimaryAction() { onNext() }
            } label: {
                Text(l10n.tr("onboarding.look.next")).frame(minWidth: 64)
            }
            .prominentAccentButton()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        } else if voice.selectedChoice == .localModel {
            if voice.micDeniedNotice {
                Button {
                    if pager.acceptsPrimaryAction() { voice.openSystemSettingsForDeniedPermission() }
                } label: {
                    Text(l10n.tr("onboarding.voice.status.open_settings")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
            } else {
                let labelKey: String = {
                    if voice.microphoneState != .granted { return "onboarding.voice.choice.local.action" }
                    return voice.localModelStatus == .notDownloaded
                        ? "onboarding.voice.choice.local.action_download"
                        : "onboarding.voice.choice.local.action_use"
                }()
                Button {
                    if pager.acceptsPrimaryAction() { voice.activateLocalModel() }
                } label: {
                    Text(l10n.tr(labelKey)).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
                .disabled(voice.awaitingMacOSPrompt || !voice.isLocalModelSupportedForCurrentLanguage)
                .keyboardShortcut(.defaultAction)
            }
        } else if voice.selectedChoice == .appleSpeech {
            if voice.micDeniedNotice || voice.speechDeniedNotice {
                Button {
                    if pager.acceptsPrimaryAction() { voice.openSystemSettingsForDeniedPermission() }
                } label: {
                    Text(l10n.tr("onboarding.voice.status.open_settings")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
            } else if !voice.needsAppleHyperglideConsent && voice.settings.appleSpeechConsent == .granted {
                Button {
                    if pager.acceptsPrimaryAction() { voice.continueAppleSpeechPermissionFlow() }
                } label: {
                    Text(l10n.tr("onboarding.voice.choice.local.action")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
                .disabled(voice.awaitingMacOSPrompt)
            } else {
                // Waiting on the separate Hyperglide consent card: Return must never grant Apple Speech consent.
                Button(action: {}) {
                    Text(l10n.tr("onboarding.look.next")).frame(minWidth: 64)
                }
                .prominentAccentButton()
                .controlSize(.large)
                .disabled(true)
            }
        } else {
            Button(action: {}) {
                Text(l10n.tr("onboarding.look.next")).frame(minWidth: 64)
            }
            .prominentAccentButton()
            .controlSize(.large)
            .disabled(true)
        }
    }
}
