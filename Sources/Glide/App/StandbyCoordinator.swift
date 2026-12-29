import AVFoundation
import Combine
import Foundation
import GlideCore

/// Orchestrates C1 wake-phrase standby: first-enable disclosure card (once per app session, never
/// persisted), model download progress updates without auto-enabling, microphone permission request
/// on explicit "Turn on", wake-only cue with acoustic feedback suppression, question-bound utterance
/// routing BEFORE `submitToAgent`, and UI state sync.
@MainActor
final class StandbyCoordinator {
    let uiState: StandbyUIState

    /// True once the user explicitly clicked "Turn on" on the disclosure card during this app launch.
    /// In-memory only: resets to false on every app restart.
    private(set) var hasConfirmedInSession = false

    private let settings: AppSettings
    private let voiceModel: VoiceModelStore
    private let microphoneCoordinator: MicrophoneCoordinator
    private let panel: CommandPanelController
    private let microphoneAuthorizationStatus: @MainActor () -> AVAuthorizationStatus
    private let requestMicrophonePermission: @MainActor () async -> AVAuthorizationStatus
    private let playWakeCue: @MainActor () -> Void
    private let showNotice: @MainActor (String) -> Void
    private let stopTask: @MainActor () -> Void
    private let submitCommand: @MainActor (String) -> Void

    private var questionAtUtteranceStart: StandbyQuestionSnapshot?
    /// Which run of a skill is at work now, asked as an utterance begins.
    var skillForUtterance: (() -> SkillUtterance)?
    private var skillAtUtteranceStart: SkillUtterance?
    /// The run that ended last. Its end is marked in the audio, because a voice is learned of only after it was heard.
    private var endedSkill: SkillUtterance?
    /// The one of the command being handed to `submitCommand`; nil outside that call.
    private(set) var deliveredSkill: SkillUtterance?
    private var startedDownloadFromCard = false
    private var pendingOpenNotice = false
    private var activationGeneration: UInt64 = 0
    private var activationTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        settings: AppSettings,
        voiceModel: VoiceModelStore,
        microphoneCoordinator: MicrophoneCoordinator,
        panel: CommandPanelController,
        uiState: StandbyUIState? = nil,
        microphoneAuthorizationStatus: @escaping @MainActor () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .audio)
        },
        requestMicrophonePermission: @escaping @MainActor () async -> AVAuthorizationStatus = {
            await SystemAuthorization.requestMicrophone()
        },
        playWakeCue: @escaping @MainActor () -> Void = {},
        showNotice: @escaping @MainActor (String) -> Void = { _ in },
        stopTask: @escaping @MainActor () -> Void = {},
        submitCommand: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        let resolvedUIState = uiState ?? StandbyUIState()
        self.settings = settings
        self.voiceModel = voiceModel
        self.microphoneCoordinator = microphoneCoordinator
        self.panel = panel
        self.uiState = resolvedUIState
        self.microphoneAuthorizationStatus = microphoneAuthorizationStatus
        self.requestMicrophonePermission = requestMicrophonePermission
        self.playWakeCue = playWakeCue
        self.showNotice = showNotice
        self.stopTask = stopTask
        self.submitCommand = submitCommand

        resolvedUIState.onRequestToggle = { [weak self] on in
            self?.requestStandby(on)
        }

        microphoneCoordinator.standbySession.onUtteranceBegan = { [weak self] in
            self?.handleUtteranceBegan()
        }
        microphoneCoordinator.onStandbyEvent = { [weak self] event in
            self?.handleStandbyEvent(event)
        }

        SkillReviewModel.runIsOver
            .sink { [weak self] run in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.endedSkill = run
                    self.microphoneCoordinator.standbySession.audioSink?.mark()
                }
            }
            .store(in: &cancellables)

        // Keep `StandbyUIState` synchronized with `MicrophoneCoordinator`, and show the "On standby"
        // notice only once the hardware microphone actually opens.
        Publishers.CombineLatest4(
            microphoneCoordinator.$isStandbyEnabled,
            microphoneCoordinator.$isStandbyMicrophoneOpen,
            microphoneCoordinator.$standbyPhase,
            microphoneCoordinator.$standbyPauseReasons
        )
        .sink { [weak self] enabled, micOpen, phase, reasons in
            MainActor.assumeIsolated {
                guard let self else { return }
                let wasEnabled = self.uiState.isEnabled
                self.uiState.update(
                    enabled: enabled,
                    microphoneOpen: micOpen,
                    phase: phase,
                    pauseReasons: reasons
                )
                if !enabled && wasEnabled {
                    self.pendingOpenNotice = false
                } else if enabled && micOpen && self.pendingOpenNotice {
                    self.pendingOpenNotice = false
                    self.showNotice(L10n.tr("standby.turned_on"))
                }
            }
        }
        .store(in: &cancellables)

        // Update an open first-enable card live using the publisher's emitted values
        // (`@Published` emits before writing the stored property). Never auto-enables.
        voiceModel.$standbyState
            .dropFirst()
            .sink { [weak self] newState in
                MainActor.assumeIsolated {
                    self?.refreshOpenConsentCard(overrideStandbyState: newState)
                }
            }
            .store(in: &cancellables)

        voiceModel.$state
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshOpenConsentCard()
                }
            }
            .store(in: &cancellables)

        settings.$voiceLocale
            .dropFirst()
            .sink { [weak self] newVoiceLocale in
                MainActor.assumeIsolated {
                    self?.refreshOpenConsentCard(overrideVoiceLocale: newVoiceLocale)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - User entry points (commands, orb menu, status menu, Settings → Voice)

    /// Handles turning standby on or off from any UI surface or local command.
    /// Turning off always acts immediately without asking. Turning on for the first time in this app
    /// session (or when the model/language is unavailable) shows the disclosure card and keeps the
    /// microphone closed until the user clicks "Turn on".
    func requestStandby(_ on: Bool) {
        if !on {
            cancelPendingActivation()
            panel.cancelStandbyConsent(cancelDownload: true)
            if microphoneCoordinator.isStandbyEnabled {
                microphoneCoordinator.setStandbyEnabled(false)
                showNotice(L10n.tr("standby.turned_off"))
            }
            return
        }

        if microphoneCoordinator.isStandbyEnabled {
            if microphoneCoordinator.isStandbyMicrophoneOpen {
                showNotice(L10n.tr("standby.turned_on"))
            } else if let reason = uiState.localizedPauseReason {
                showNotice(L10n.format("menu.standby.paused", reason))
            }
            return
        }

        let localeID = settings.speechLocale.identifier
        let status = voiceModel.standbyStatus(forLocaleIdentifier: localeID)
        let unsupportedName = Self.unsupportedLanguageName(for: status, localeIdentifier: localeID)
        let modelMissing: Bool = {
            switch status {
            case .notDownloaded, .failed, .downloading, .preparing: return true
            case .ready, .notLoaded, .unsupportedLanguage: return false
            }
        }()

        if !hasConfirmedInSession || unsupportedName != nil || modelMissing {
            showConsentCard(status: status, unsupportedLanguageName: unsupportedName)
            return
        }

        activateStandbyNow()
    }

    /// Cancels an active standby command wait (e.g. during global Stop) without turning standby off.
    func interruptActiveCommand() {
        questionAtUtteranceStart = nil
        microphoneCoordinator.standbySession.interrupt()
    }

    /// App termination cleanup: cancels any in-flight permission activation and any model download started from the card.
    func shutdown() {
        cancelPendingActivation()
        if startedDownloadFromCard {
            startedDownloadFromCard = false
            voiceModel.cancelParakeetStandbyPreparation()
        }
        panel.cancelStandbyConsent(cancelDownload: true)
    }

    // MARK: - Consent card

    private func showConsentCard(status: StandbyModelStatus, unsupportedLanguageName: String?) {
        let size = VoiceAccuracy.parakeetV3.downloadSize ?? "483 MB"
        let id = panel.requestStandbyConsent(
            modelStatus: status,
            unsupportedLanguageName: unsupportedLanguageName,
            downloadSize: size,
            onTurnOn: { [weak self] in
                guard let self else { return }
                self.startedDownloadFromCard = false
                self.hasConfirmedInSession = true
                self.activateStandbyNow()
            },
            onDownload: { [weak self] in
                guard let self else { return }
                self.startedDownloadFromCard = true
                self.voiceModel.prepareParakeetForStandby(allowDownload: true)
                self.refreshOpenConsentCard()
            },
            onCancel: { [weak self] cancelDownload in
                guard let self else { return }
                if cancelDownload && self.startedDownloadFromCard {
                    self.startedDownloadFromCard = false
                    self.voiceModel.cancelParakeetStandbyPreparation()
                }
            }
        )
        if id == nil {
            let notice = L10n.tr("standby.card.another_question_open")
            showNotice(notice)
            uiState.announce(notice)
        }
    }

    private func refreshOpenConsentCard(
        overrideStandbyState: VoiceModelState? = nil,
        overrideVoiceLocale: String? = nil
    ) {
        guard panel.hasPendingStandbyConsent else { return }
        let localeID = overrideVoiceLocale.map { AppSettings.speechLocale(forVoiceLocale: $0).identifier }
            ?? settings.speechLocale.identifier
        let status = voiceModel.standbyStatus(
            forLocaleIdentifier: localeID,
            overrideStandbyState: overrideStandbyState
        )
        let unsupportedName = Self.unsupportedLanguageName(for: status, localeIdentifier: localeID)
        panel.updateStandbyConsentModelStatus(status, unsupportedLanguageName: unsupportedName)
    }

    private func activateStandbyNow() {
        cancelPendingActivation()
        let currentStatus = microphoneAuthorizationStatus()
        if currentStatus == .notDetermined {
            let token = activationGeneration
            let askPermission = requestMicrophonePermission
            activationTask = Task { @MainActor [weak self] in
                let auth = await askPermission()
                guard let self, !Task.isCancelled, self.activationGeneration == token else { return }
                self.activationTask = nil
                self.completeActivation(authorizationStatus: auth)
            }
            return
        }
        completeActivation(authorizationStatus: currentStatus)
    }

    private func completeActivation(authorizationStatus auth: AVAuthorizationStatus) {
        microphoneCoordinator.refreshMicrophonePermission()
        guard auth == .authorized else {
            // Keep microphone closed, record the pause reason, and tell the user explicitly why.
            pendingOpenNotice = false
            microphoneCoordinator.setStandbyEnabled(true)
            let reason = L10n.tr(StandbyPauseReason.microphonePermissionMissing.localizationKey)
            showNotice(L10n.format("menu.standby.paused", reason))
            return
        }

        pendingOpenNotice = true
        microphoneCoordinator.setStandbyEnabled(true)
        if microphoneCoordinator.isStandbyMicrophoneOpen {
            if pendingOpenNotice {
                pendingOpenNotice = false
                showNotice(L10n.tr("standby.turned_on"))
            }
        } else if let primary = StandbyPauseReason.primary(in: microphoneCoordinator.standbyPauseReasons) {
            showNotice(L10n.format("menu.standby.paused", L10n.tr(primary.localizationKey)))
        }
    }

    private func cancelPendingActivation() {
        activationGeneration &+= 1
        activationTask?.cancel()
        activationTask = nil
        pendingOpenNotice = false
    }

    // MARK: - Utterance routing (BEFORE submitToAgent)

    private func handleUtteranceBegan() {
        questionAtUtteranceStart = panel.currentQuestionSnapshot()
        let beganBefore = endedSkill != nil && microphoneCoordinator.standbySession.utteranceBeganBeforeMark
        skillAtUtteranceStart = beganBefore ? endedSkill : skillForUtterance?()
    }

    private func handleStandbyEvent(_ event: StandbyEvent) {
        switch event {
        case .phaseChanged:
            break
        case .wakeOnlyDetected:
            // Suppress standby voice detection during the cue tone so speaker bleed cannot trigger capture.
            microphoneCoordinator.standbySession.suppressAudioForCue(duration: 0.25)
            playWakeCue()
        case .tooLong:
            questionAtUtteranceStart = nil
            showNotice(L10n.tr("standby.too_long"))
        case .followUpTimedOut:
            questionAtUtteranceStart = nil
        case .command(let text):
            let started = questionAtUtteranceStart
            questionAtUtteranceStart = nil
            let ended = panel.currentQuestionSnapshot()
            let decision = StandbyUtteranceRouter.route(
                command: text,
                localeIdentifier: settings.speechLocale.identifier,
                questionAtStart: started?.token,
                questionAtEnd: ended.token,
                questionChangeCountAtStart: started?.changeCount ?? ended.changeCount,
                questionChangeCountAtEnd: ended.changeCount
            )
            // Said to a skill that is over by now. Neither the card that is open nor anybody else may take it for an answer.
            if decision != .stopTask, let token = ended.token, let now = skillForUtterance?(), skillAtUtteranceStart?.isLate(now) == true {
                panel.showVoiceApproveByClick(token: token)
                return
            }
            switch decision {
            case .stopTask:
                stopTask()
            case .declineQuestion(let token):
                panel.declineQuestion(token: token)
            case .showApproveByClick(let token):
                panel.showVoiceApproveByClick(token: token)
            case .submitCommand(let command):
                deliveredSkill = skillAtUtteranceStart
                submitCommand(command)
                deliveredSkill = nil
            case .discard:
                break
            }
        }
    }

    private static func unsupportedLanguageName(for status: StandbyModelStatus, localeIdentifier: String) -> String? {
        guard case .unsupportedLanguage = status else { return nil }
        let uiLocale = Locale(identifier: AppLocalization.shared.language == .polish ? "pl" : "en")
        return uiLocale.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier
    }
}
