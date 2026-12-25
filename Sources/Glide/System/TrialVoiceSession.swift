import AVFoundation
import Combine
import Foundation
import GlideCore
import Speech

/// Dependencies for `TrialVoiceSession`. Tests substitute every closure so no test ever touches
/// a real microphone, macOS permission prompt, Speech framework, or model download.
@MainActor
struct TrialVoiceEnvironment {
    var openMicrophone: (_ uid: String, _ sink: SpeechAudioSink) throws -> any OpenMicrophone
    var makeAppleRecognizer: (Locale) async throws -> LiveSpeechEngine
    var makeRecorder: () -> UtteranceRecorder
    var transcribeLocal: (_ samples: [Float], _ language: String) async -> ModelTranscriptOutcome
    var checkMicrophoneAllowed: () -> Bool
    var checkSpeechRecognitionAllowed: () -> Bool
    var cancelMicrophoneCheck: () -> Void = { MicrophoneCheck.shared.cancel() }
    var routeRestartDelay: Duration = .milliseconds(300)
    /// The model on the Mac keeps the last `maxSeconds` only: a second to spare, or speech from the very start is lost.
    var maxRecordingDuration: Duration = .seconds(UtteranceAudioWindow.maxSeconds - 1)

    static func live(voiceModel: VoiceModelStore) -> TrialVoiceEnvironment {
        TrialVoiceEnvironment(
            openMicrophone: { uid, sink in
                HeldMicrophone.queue.sync {} // Wait for any closing standby/PTT hardware before opening.
                return try EngineMicrophone(uid: uid, sink: sink, stillWanted: { true })
            },
            makeAppleRecognizer: { locale in
                try await SpeechEnvironment.live.makeRecognizer(locale)
            },
            makeRecorder: { UtteranceRecorder() },
            transcribeLocal: { [weak voiceModel] samples, language in
                guard let voiceModel else { return .notReady }
                return await voiceModel.transcribe(samples, language: language, timeout: .seconds(5))
            },
            checkMicrophoneAllowed: {
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            },
            checkSpeechRecognitionAllowed: {
                SFSpeechRecognizer.authorizationStatus() == .authorized
            },
            cancelMicrophoneCheck: {
                MicrophoneCheck.shared.cancel()
            },
            routeRestartDelay: .milliseconds(300)
        )
    }
}

/// Isolated voice capture session exclusively for Step 7 (Trial) of the setup wizard, modeled on
/// `MicrophoneCheck`: owns its own audio input, recorder, and (when Apple Speech is chosen with consent)
/// its own recognizer instance. It has NO reference to the command bar, `LocalCommandRouter`,
/// `SpeechListener`, `AgentController`, or any AI model. Every callback checks `generation`.
@MainActor
final class TrialVoiceSession: ObservableObject {
    enum Phase: Equatable, Sendable {
        case idle
        case recording
        case decoding
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var liveTranscript = ""

    /// Delivered exclusively to the Step 7 trial field/evaluator; never to the bar or agent.
    var onTranscript: ((String) -> Void)?
    /// Delivered exclusively to the Step 7 UI.
    var onError: ((String) -> Void)?

    private enum Tuning {
        static let routeRestartAttempts = 4
        static let minimumSpeechSeconds = 0.2
    }

    private let settings: AppSettings
    private let voiceModel: VoiceModelStore
    private let environment: TrialVoiceEnvironment

    private var generation: UInt64 = 0
    private var activeEngine: OnboardingTrialVoiceEngine?
    private var activeLanguage: String?
    private var heardSpeech = false
    private var microphone: (any OpenMicrophone)?
    private var audioSink: SpeechAudioSink?
    private var recorder: UtteranceRecorder?
    private var recognizer: LiveSpeechEngine?
    private var setupTask: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var routeRestartTask: Task<Void, Never>?
    private var maxDurationTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    nonisolated(unsafe) private var configObserver: NSObjectProtocol?

    var isMicrophoneOpen: Bool { microphone != nil }
    var hasActiveMaxDurationTimerForTesting: Bool { maxDurationTask != nil }

    init(
        settings: AppSettings,
        voiceModel: VoiceModelStore,
        environment: TrialVoiceEnvironment? = nil
    ) {
        self.settings = settings
        self.voiceModel = voiceModel
        self.environment = environment ?? .live(voiceModel: voiceModel)

        // Cancel immediately if consent is revoked or voice settings change mid-capture.
        settings.$appleSpeechConsent
            .dropFirst()
            .sink { [weak self] consent in
                MainActor.assumeIsolated {
                    guard let self, self.phase != .idle, self.activeEngine == .appleSpeech, consent != .granted else { return }
                    self.cancel()
                }
            }
            .store(in: &cancellables)

        Publishers.Merge3(
            settings.$voiceLocale.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$voiceAccuracy.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$voiceInputDeviceUID.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase != .idle else { return }
                self.cancel()
            }
        }
        .store(in: &cancellables)
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        let mic = microphone
        let sink = audioSink
        let rec = recorder
        let engine = recognizer
        let model = voiceModel
        let wasCapturing = (mic != nil)
        setupTask?.cancel()
        decodeTask?.cancel()
        routeRestartTask?.cancel()
        maxDurationTask?.cancel()
        sink?.close()
        mic?.close()
        rec?.erase()
        if engine != nil || wasCapturing {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    engine?.onText = nil
                    engine?.onFailure = nil
                    engine?.end()
                    if wasCapturing { model.capturing = false }
                }
            } else {
                Task { @MainActor in
                    engine?.onText = nil
                    engine?.onFailure = nil
                    engine?.end()
                    if wasCapturing { model.capturing = false }
                }
            }
        }
    }

    /// Starts recording immediately on press (no hold threshold). If a previous capture or decode is still
    /// running, it is cancelled first so two fast holds can never overlap or leave a microphone open.
    func press(engine: OnboardingTrialVoiceEngine) {
        cancelInternal()
        environment.cancelMicrophoneCheck()

        switch engine {
        case .localModel:
            guard settings.voiceAccuracy != .appleOnly,
                  let language = settings.voiceModelLanguage,
                  environment.checkMicrophoneAllowed(),
                  VoiceModelChoiceRow.status(for: settings.voiceAccuracy, store: voiceModel) == .ready
                      || voiceModel.isLoaded(settings.voiceAccuracy) else {
                return
            }
            generation &+= 1
            let token = generation
            let rec = environment.makeRecorder()
            let sink = SpeechAudioSink(
                recorder: rec,
                maxInitialNoiseFloor: SpeechListener.heldNoiseFloor,
                levelHandler: Self.makeLevelHandler(owner: self, token: token)
            )
            do {
                let opened = try environment.openMicrophone(settings.voiceInputDeviceUID, sink)
                microphone = opened
                audioSink = sink
                recorder = rec
                activeEngine = .localModel
                activeLanguage = language
                heardSpeech = false
                voiceModel.capturing = true
                liveTranscript = ""
                level = 0
                phase = .recording
                observeRouteChange(for: opened, token: token)
                startMaxDurationTimer(token: token)
            } catch {
                sink.close()
                rec.erase()
                onError?(error.localizedDescription)
            }

        case .appleSpeech:
            // Strictly requires explicit Hyperglide consent + macOS mic + macOS speech recognition.
            guard settings.appleSpeechConsent == .granted,
                  environment.checkMicrophoneAllowed(),
                  environment.checkSpeechRecognitionAllowed() else {
                return
            }
            generation &+= 1
            let token = generation
            let sink = SpeechAudioSink(
                recorder: nil,
                maxInitialNoiseFloor: SpeechListener.heldNoiseFloor,
                levelHandler: Self.makeLevelHandler(owner: self, token: token)
            )
            do {
                let opened = try environment.openMicrophone(settings.voiceInputDeviceUID, sink)
                microphone = opened
                audioSink = sink
                activeEngine = .appleSpeech
                activeLanguage = nil
                heardSpeech = false
                voiceModel.capturing = true
                liveTranscript = ""
                level = 0
                phase = .recording
                observeRouteChange(for: opened, token: token)
                startMaxDurationTimer(token: token)
            } catch {
                sink.close()
                onError?(error.localizedDescription)
                return
            }

            let locale = settings.speechLocale
            let makeRecognizer = environment.makeAppleRecognizer
            setupTask = Task { @MainActor [weak self] in
                do {
                    let apple = try await makeRecognizer(locale)
                    guard let self,
                          self.generation == token,
                          self.phase == .recording,
                          !Task.isCancelled,
                          self.settings.appleSpeechConsent == .granted else {
                        apple.end()
                        return
                    }
                    self.recognizer = apple
                    apple.onText = { [weak self] text in
                        guard let self, self.generation == token, self.phase == .recording else { return }
                        self.liveTranscript = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    apple.onFailure = { [weak self] message in
                        guard let self, self.generation == token, self.phase == .recording else { return }
                        self.cancelInternal()
                        self.onError?(message)
                    }
                    if let currentSink = self.audioSink {
                        apple.attach(currentSink)
                    }
                } catch {
                    guard let self, self.generation == token, self.phase == .recording, !Task.isCancelled else { return }
                    self.cancelInternal()
                    self.onError?(error.localizedDescription)
                }
            }
        }
    }

    /// Ends recording immediately (closing the microphone synchronously) and delivers or decodes the speech.
    func release() {
        guard phase == .recording else { return }

        let token = generation
        let engine = activeEngine
        let language = activeLanguage
        let appleText = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let hadVoice = heardSpeech || (audioSink?.hasMeaningfulSpeech ?? false) || (recorder?.hasDetectedVoice ?? false)
        let utteranceDuration = recorder?.utteranceSeconds ?? 0
        let audio = recorder?.takeUtterance()

        setupTask?.cancel()
        setupTask = nil
        routeRestartTask?.cancel()
        routeRestartTask = nil
        maxDurationTask?.cancel()
        maxDurationTask = nil
        closeAudioAndRecognizer()
        level = 0

        switch engine {
        case .appleSpeech:
            // Bump generation so an in-flight async recognizer setup cannot attach after release.
            generation &+= 1
            activeEngine = nil
            activeLanguage = nil
            heardSpeech = false
            liveTranscript = ""
            phase = .idle
            if !appleText.isEmpty {
                onTranscript?(appleText)
            } else {
                onError?(L10n.tr("onboarding.trial.voice_error.no_speech"))
            }

        case .localModel:
            guard let language else {
                generation &+= 1
                activeEngine = nil
                activeLanguage = nil
                heardSpeech = false
                liveTranscript = ""
                phase = .idle
                return
            }
            if audio == nil && utteranceDuration > UtteranceAudioWindow.maxSeconds {
                generation &+= 1
                activeEngine = nil
                activeLanguage = nil
                heardSpeech = false
                liveTranscript = ""
                phase = .idle
                onError?(L10n.tr("speech.error.local_failure"))
                return
            }
            guard hadVoice,
                  let audio,
                  Double(audio.count) / Double(UtteranceRecorder.sampleRate) >= Tuning.minimumSpeechSeconds else {
                generation &+= 1
                activeEngine = nil
                activeLanguage = nil
                heardSpeech = false
                liveTranscript = ""
                phase = .idle
                onError?(L10n.tr("onboarding.trial.voice_error.no_speech"))
                return
            }
            phase = .decoding
            let transcribe = environment.transcribeLocal
            decodeTask = Task { @MainActor [weak self] in
                let outcome = await transcribe(audio, language)
                guard let self, self.generation == token, self.phase == .decoding, !Task.isCancelled else { return }
                self.decodeTask = nil
                self.activeEngine = nil
                self.activeLanguage = nil
                self.heardSpeech = false
                self.liveTranscript = ""
                self.phase = .idle
                switch outcome {
                case .text(let raw):
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        self.onTranscript?(trimmed)
                    } else {
                        self.onError?(L10n.tr("onboarding.trial.voice_error.no_speech"))
                    }
                case .failed, .notReady, .timedOut, .audioUnavailable:
                    self.onError?(L10n.tr("speech.error.local_failure"))
                }
            }

        case nil:
            generation &+= 1
            heardSpeech = false
            liveTranscript = ""
            phase = .idle
        }
    }

    /// Cancels any active recording or pending decode immediately, closes the microphone,
    /// and invalidates every in-flight callback so nothing can arrive afterwards.
    func cancel() {
        cancelInternal()
    }

    private func cancelInternal() {
        generation &+= 1
        setupTask?.cancel()
        setupTask = nil
        decodeTask?.cancel()
        decodeTask = nil
        routeRestartTask?.cancel()
        routeRestartTask = nil
        maxDurationTask?.cancel()
        maxDurationTask = nil
        closeAudioAndRecognizer()
        activeEngine = nil
        activeLanguage = nil
        heardSpeech = false
        liveTranscript = ""
        level = 0
        phase = .idle
    }

    private func closeAudioAndRecognizer() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        audioSink?.close()
        audioSink = nil
        microphone?.close()
        microphone = nil
        voiceModel.capturing = false
        recognizer?.onText = nil
        recognizer?.onFailure = nil
        recognizer?.end()
        recognizer = nil
        recorder?.erase()
        recorder = nil
    }

    private func startMaxDurationTimer(token: UInt64) {
        maxDurationTask?.cancel()
        let limit = environment.maxRecordingDuration
        maxDurationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit, tolerance: .zero) // by default it may be 2 s late
            guard let self, !Task.isCancelled, self.generation == token, self.phase == .recording else { return }
            self.maxDurationTask = nil
            self.release()
        }
    }

    private func observeRouteChange(for mic: any OpenMicrophone, token: UInt64) {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: mic.notificationSource,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == token, self.phase == .recording else { return }
                self.restartAudioEngine(attempt: 1, token: token)
            }
        }
    }

    /// Reopens the microphone on the new audio input while preserving `generation`, `recorder`, and
    /// Apple `recognizer` (matching `SpeechListener`: up to 4 attempts before reporting a route-change error).
    private func restartAudioEngine(attempt: Int, token: UInt64) {
        routeRestartTask?.cancel()
        routeRestartTask = nil
        guard generation == token, phase == .recording else { return }
        if activeEngine == .appleSpeech && settings.appleSpeechConsent != .granted {
            cancelInternal()
            return
        }

        heardSpeech = heardSpeech || (audioSink?.hasMeaningfulSpeech ?? false)
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        audioSink?.close()
        audioSink = nil
        microphone?.close()
        microphone = nil

        let sink = SpeechAudioSink(
            recorder: activeEngine == .localModel ? recorder : nil,
            maxInitialNoiseFloor: SpeechListener.heldNoiseFloor,
            levelHandler: Self.makeLevelHandler(owner: self, token: token)
        )
        do {
            let opened = try environment.openMicrophone(settings.voiceInputDeviceUID, sink)
            microphone = opened
            audioSink = sink
            voiceModel.capturing = true
            observeRouteChange(for: opened, token: token)
            if activeEngine == .appleSpeech {
                recognizer?.attach(sink)
            }
        } catch {
            sink.close()
            guard attempt < Tuning.routeRestartAttempts else {
                cancelInternal()
                onError?(L10n.tr("onboarding.trial.voice_error.route_changed"))
                return
            }
            let delay = environment.routeRestartDelay
            routeRestartTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, self.generation == token, self.phase == .recording else { return }
                self.restartAudioEngine(attempt: attempt + 1, token: token)
            }
        }
    }

    private nonisolated static func makeLevelHandler(
        owner: TrialVoiceSession,
        token: UInt64
    ) -> @Sendable (Float) -> Void {
        { [weak owner] value in
            MainActor.assumeIsolated {
                guard let owner, owner.generation == token, owner.phase == .recording else { return }
                owner.level = value
            }
        }
    }
}

// MARK: - Single Shortcut & Voice Entry Gate

/// Single entry gate placed right in front of the global shortcut, ⌘D, and bar microphone in `AppDelegate`.
/// When Step 7 (Trial) is open, presses and releases go exclusively to the isolated `TrialVoiceSession` and
/// the shared `PushToTalkStateMachine` never receives either event. Keys held across entering or leaving
/// Step 7 cancel the active capture immediately and swallow the physical release for both sides so the very
/// next press always works normally.
@MainActor
final class TrialShortcutGate {
    enum KeyOwner: Equatable, Sendable {
        case none
        case bar
        case trial
        case swallowed
    }

    private var rawTrialOpen = false
    private(set) var keyOwner: KeyOwner = .none

    /// Live check that the Step 7 wizard window is actually visible on screen.
    /// Nil in isolated unit tests without a window; wired by `OnboardingWindowController` in live runs.
    var isTrialWindowVisible: (@MainActor () -> Bool)?

    var onBarPress: @MainActor () -> Void
    var onBarRelease: @MainActor () -> Void
    /// Cancels any active bar recording/conversation, stops TTS, and resets bar PTT key state cleanly.
    var onCancelBarCaptureAndResetPTT: @MainActor () -> Void
    var onTrialPress: @MainActor () -> Void
    var onTrialRelease: @MainActor () -> Void
    var onTrialCancel: @MainActor () -> Void

    init(
        onBarPress: @escaping @MainActor () -> Void = {},
        onBarRelease: @escaping @MainActor () -> Void = {},
        onCancelBarCaptureAndResetPTT: @escaping @MainActor () -> Void = {},
        onTrialPress: @escaping @MainActor () -> Void = {},
        onTrialRelease: @escaping @MainActor () -> Void = {},
        onTrialCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.onBarPress = onBarPress
        self.onBarRelease = onBarRelease
        self.onCancelBarCaptureAndResetPTT = onCancelBarCaptureAndResetPTT
        self.onTrialPress = onTrialPress
        self.onTrialRelease = onTrialRelease
        self.onTrialCancel = onTrialCancel
    }

    /// True ONLY when Step 7 (Trial) is open AND its window is actually visible.
    var isTrialOpen: Bool {
        rawTrialOpen && (isTrialWindowVisible?() ?? true)
    }

    /// True while Step 7 (Trial) is really visible: blocks ⌘D and the bar microphone button.
    var blocksBarVoice: Bool { isTrialOpen }

    func trialDidOpen() {
        guard !rawTrialOpen else { return }
        rawTrialOpen = true
        onCancelBarCaptureAndResetPTT()
        if keyOwner == .bar {
            keyOwner = .swallowed
        }
    }

    func trialDidClose() {
        guard rawTrialOpen else { return }
        rawTrialOpen = false
        onTrialCancel()
        if keyOwner == .trial {
            keyOwner = .swallowed
        }
    }

    func hotKeyPressed() {
        if rawTrialOpen && !(isTrialWindowVisible?() ?? true) {
            trialDidClose()
        }
        if isTrialOpen {
            keyOwner = .trial
            onTrialPress()
        } else {
            keyOwner = .bar
            onBarPress()
        }
    }

    func hotKeyReleased() {
        switch keyOwner {
        case .bar:
            keyOwner = .none
            onBarRelease()
        case .trial:
            keyOwner = .none
            onTrialRelease()
        case .swallowed:
            keyOwner = .none
        case .none:
            // Stray release with no matching press: never leak into the active side.
            break
        }
    }

    /// Full reset on system sleep, shortcut reconfiguration, or app shutdown.
    /// Callers in `AppDelegate` reset bar PTT directly; this only clears gate and trial state.
    func resetAll() {
        keyOwner = .none
        onTrialCancel()
    }
}

// MARK: - Unified Microphone Status Indicator

/// Single source of truth for whether any Hyperglide microphone (command bar, setup trial, standby,
/// or Settings microphone check) is live. Combines all sources into one `isListening` stream for
/// `StatusItemController` so the menu bar icon always shows an open microphone, even with the orb hidden.
@MainActor
final class ActiveMicrophoneIndicator {
    @Published private(set) var isListening = false

    private var barListening = false
    private var trialListening = false
    private var standbyListening = false
    private var microphoneCheckListening = false
    private var barCancellable: AnyCancellable?
    private var trialCancellable: AnyCancellable?
    private var standbyCancellable: AnyCancellable?
    private var microphoneCheckCancellable: AnyCancellable?

    func observeBar(_ publisher: AnyPublisher<Bool, Never>) {
        barCancellable = publisher
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.barListening = active
                    self.publish()
                }
            }
    }

    func observeTrial(_ publisher: AnyPublisher<Bool, Never>?) {
        trialCancellable?.cancel()
        trialCancellable = nil
        guard let publisher else {
            trialListening = false
            publish()
            return
        }
        trialCancellable = publisher
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.trialListening = active
                    self.publish()
                }
            }
    }

    func observeStandby(_ publisher: AnyPublisher<Bool, Never>?) {
        standbyCancellable?.cancel()
        standbyCancellable = nil
        guard let publisher else {
            standbyListening = false
            publish()
            return
        }
        standbyCancellable = publisher
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.standbyListening = active
                    self.publish()
                }
            }
    }

    func observeMicrophoneCheck(_ publisher: AnyPublisher<Bool, Never>?) {
        microphoneCheckCancellable?.cancel()
        microphoneCheckCancellable = nil
        guard let publisher else {
            microphoneCheckListening = false
            publish()
            return
        }
        microphoneCheckCancellable = publisher
            .removeDuplicates()
            .sink { [weak self] active in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.microphoneCheckListening = active
                    self.publish()
                }
            }
    }

    private func publish() {
        let next = barListening || trialListening || standbyListening || microphoneCheckListening
        if isListening != next {
            isListening = next
        }
    }
}
