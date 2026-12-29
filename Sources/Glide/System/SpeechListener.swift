import AVFoundation
import Combine
import Foundation
import GlideCore
import os
import Speech

/// Errors thrown by `SpeechListener.start()`.
enum SpeechListenerError: LocalizedError {
    case speechRecognitionDenied
    case speechRecognitionRestricted
    case microphoneDenied
    case microphoneRestricted
    case recognizerUnavailable(language: String)
    case speechModelUnavailable(language: String, detail: String)
    case noInputDevice
    case localModelNotReady
    case audioEngineFailed(String)
    /// Apple Speech would get the voice, and the user hasn't answered whether it may (R6). Nothing was asked of macOS.
    case appleSpeechConsentRequired
    /// Apple Speech would get the voice, and the user said no (R6). Nothing was asked of macOS.
    case appleSpeechDenied

    var errorDescription: String? {
        switch self {
        case .speechRecognitionDenied:
            return L10n.tr("speech.error.recognition_denied")
        case .speechRecognitionRestricted:
            return L10n.tr("speech.error.recognition_restricted")
        case .microphoneDenied:
            return L10n.tr("speech.error.mic_denied")
        case .microphoneRestricted:
            return L10n.tr("speech.error.mic_restricted")
        case .recognizerUnavailable(let language):
            return L10n.format("speech.error.recognizer_unavailable", language)
        case .speechModelUnavailable(let language, let detail):
            return L10n.format("speech.error.model_unavailable", language, detail)
        case .localModelNotReady:
            return L10n.tr("speech.error.local_not_ready")
        case .noInputDevice:
            return L10n.tr("speech.error.no_input")
        case .audioEngineFailed(let detail):
            return L10n.format("speech.error.engine_failed", detail)
        case .appleSpeechConsentRequired:
            return L10n.tr("speech.error.apple_consent_required")
        case .appleSpeechDenied:
            return L10n.tr("speech.error.apple_denied")
        }
    }
}

/// A source of live words for the current utterance. All calls and callbacks are on the main actor.
@MainActor
protocol LiveSpeechEngine: AnyObject {
    /// The current utterance's text so far (replaces the previous value).
    var onText: ((String) -> Void)? { get set }
    /// Recognition can't continue; listening stops with this message.
    var onFailure: ((String) -> Void)? { get set }
    /// Starts taking audio from `sink`. Called again with a new sink after the audio engine restarts.
    func attach(_ sink: SpeechAudioSink)
    /// The words so far were sent: start the next utterance with no text.
    func startNextUtterance()
    func end()
}

/// Live dictation that commits on short pauses (⌘D) or on release (a held shortcut).
///
/// One `AVAudioEngine` input tap runs for the whole listening session. Its audio feeds the live
/// recognizer (Apple's SpeechAnalyzer on macOS 26 and later, `SFSpeechRecognizer` before that or when
/// SpeechAnalyzer has no model for the language), whose words are reported through `onPartial` as they
/// arrive. When the user pauses, the utterance is committed and the recognizer starts on the next one
/// immediately, so the user can keep talking while Glide already works on the first part.
///
/// Two things can be a pause. With `VoiceCommitMode.auto` and a ready local model it is quiet at the microphone
/// (`UtteranceEnd`): the model transcribes ahead as soon as it gets quiet, and that text is sent if the quiet
/// lasts; a voice that returns first makes it worthless. Otherwise, and as the limit when it never gets quiet,
/// it is `AppSettings.voiceCommitPause` seconds without new words from Apple, which trail the audio.
///
/// With a local model the tap also keeps up to 35 s of audio. The selected engine
/// transcribes each finished utterance (`VoiceModelStore`) and that text goes
/// to `onUtterance`, unless the model isn't ready, takes longer than
/// `FinalTranscriptDecision.deadline`, or returns something implausible: then Apple's text does.
/// Utterances are delivered in the order they were spoken. Audio route changes restart the engine.
///
/// A held shortcut with a ready local model uses that model alone: no Apple recognizer is made. Its
/// microphone opens when the key goes down (`preRoll(for:allowed:)`) and closes at once if the press was a tap.
///
/// Apple Speech may send the voice off this Mac, so every session that uses it needs the user's answer first
/// (`AppSettings.appleSpeechConsent`, R6): without `.granted`, `start` throws before asking macOS for anything. A session
/// on the local model alone never needs it. Revoking the answer ends the session on the spot, drops the audio not yet
/// handed on and every utterance still waiting to be sent. A failing recognizer ends the session: no other engine
/// takes over, as one could send the audio to Apple's servers.
/// All callbacks run on the main actor.
@MainActor
final class SpeechListener: SpeechListening {

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onCommitEmpty: (() -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?
    /// Where the user works now, asked once for each utterance: when a hold starts listening, and in a conversation when its
    /// first words come. Those trail the voice, so the user may already be elsewhere. Transcripts arrive later still, when
    /// the next utterance may have begun.
    var targetForUtterance: ((SpeechListeningMode) -> CommandTargetReading?)?
    /// The target of the utterance being handed to `onUtterance`; nil outside that call.
    private(set) var deliveredTarget: CommandTargetReading?
    /// Which plan-limit card is open now: asked as an utterance begins, and by `handoverCardChanged` until a voice is heard in it.
    var cardForUtterance: (() -> HandoverVoiceGate.Stamp)?
    /// The card of the utterance being handed to `onUtterance`; nil outside that call.
    private(set) var deliveredCard: HandoverVoiceGate.Stamp?
    /// Which run of a skill is at work now: asked as an utterance begins, and after every buffer until somebody may be speaking.
    var skillForUtterance: (() -> SkillUtterance)?
    /// The current utterance's, and once listening has ended the last one's: what may be shown of its words depends on it.
    private(set) var utteranceSkill: SkillUtterance?
    /// The one of the utterance being handed to `onUtterance`; nil outside that call.
    private(set) var deliveredSkill: SkillUtterance?

    private(set) var isListening = false
    private var listeningMode: SpeechListeningMode = .continuous

    /// A room is quieter than this (-40 dBFS): anything louder from the first buffer on is the user, who
    /// may be talking before the microphone is up. Shared with the setup trial.
    static let heldNoiseFloor: Float = 0.2

    private enum Tuning {
        static let engineRestartAttempts = 4
        static let engineRestartDelay: Duration = .milliseconds(300)
        /// Lower bound for the commit pause, whatever the setting says.
        static let minimumCommitPause: TimeInterval = 0.25
        /// Speech energy this recent means the user is mid-word and the recognizer hasn't caught up.
        static let voiceHoldWindow: TimeInterval = 0.25
        /// Quiet is a sum of 50 ms windows, which floating point leaves a hair short of a round number.
        static let rounding: TimeInterval = 0.001
        /// A voice has to rise this far above the room (15 dB) for quiet to mean anything: closer to the noise, the
        /// softer half of every sentence passes for silence. The fixed pause decides then.
        static let clearVoice: Float = 0.3
        /// Longest a commit is held for audible speech, so steady background noise can't block it.
        static let maxCommitHold: TimeInterval = 1.2
        /// A hold without Apple's text to fall back on is transcribed in parts when it outgrows the model's
        /// window: cut at the first quiet moment after this many seconds...
        static let partAfter = 25.0
        /// ...and at this length regardless, before the recorder drops its beginning.
        static let partLimit = 32.0
        static let partCheckInterval: Duration = .milliseconds(250)
    }

    private let settings: AppSettings
    private let voiceModel: VoiceModelStore
    private let environment: SpeechEnvironment
    private var perf: PerfTrace { environment.perf }
    private let log = Logger(subsystem: "app.hyperglide", category: "speech")
    private var microphone: (any OpenMicrophone)?
    /// Open since the key press; `start` takes it over once the press turns out to be a hold.
    private var heldMicrophone: HeldMicrophone?

    private var recognizer: LiveSpeechEngine?
    private var audioSink: SpeechAudioSink?
    /// Speech was heard through an earlier sink of this session (the engine restarted since).
    private var heardSpeech = false
    /// The same for sounds that may have been soft words.
    private var heardSounds = false
    /// Records audio for the on-device model; nil when Apple's text is used anyway.
    private var recorder: UtteranceRecorder?
    /// The one `recorder` ever made: its 2 MB buffer is erased and used again.
    private lazy var sharedRecorder = environment.makeRecorder()
    /// The parts of a long local hold taken from the recorder so far, oldest first.
    private var heldParts: [Task<String?, Never>] = []
    private var partTimer: Task<Void, Never>?
    /// The on-device model's language for this session (nil: Apple's text).
    private var modelLanguage: String?
    /// The local models that failed to load (`VoiceModelState.failed`), each until it is ready. A hold meant for one is
    /// not handed to Apple instead (R6): a failure isn't a model that merely isn't ready yet. Kept here because the next
    /// `prepare()` replaces that state at once; per model, so switching to another that fails too forgets neither.
    private var failedLocalModels: Set<VoiceAccuracy> = []
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    /// Bumped by `start()` and `stop()` so an earlier `start()` still awaiting authorization gives up, and a recognizer
    /// connected before is not heard any more.
    private var startToken = 0
    /// The user's answer for Apple Speech as this listener last heard it. `$appleSpeechConsent` publishes before the
    /// setting changes, so within that moment this is newer than `settings.appleSpeechConsent`.
    private var appleSpeechConsent: AppleSpeechConsent
    /// Bumped only by `cancelPendingDeliveries()` so an explicitly cancelled PTT session does not emit late text.
    private var deliveryGeneration: UInt64 = 0

    /// The current utterance's text from the live recognizer.
    private var uncommittedText = ""
    private var lastDeliveredPartial = ""
    /// `uncommittedText` reduced to letters and digits; only changes here count as new speech.
    private var lastNormalizedText = ""
    /// The current utterance's target (`targetForUtterance`), and whether it is settled: it may be nil.
    private var utteranceTarget: CommandTargetReading?
    private var hasUtteranceTarget = false
    /// The current utterance's card (`cardForUtterance`), and the one from the moment the held microphone opened.
    private var utteranceCard: HandoverVoiceGate.Stamp?
    private var heldCard: HandoverVoiceGate.Stamp?
    private var heldSkill: SkillUtterance?
    /// Another run is at work, or none, since the utterance's: which one, and how much audio there was when that was noticed.
    private var skillChange: (to: SkillUtterance?, at: TimeInterval)?
    /// When Apple's newest words came: what sounded later isn't in them.
    private var lastWords = SpeechAudioSink.Sounds.Known()
    /// On `audioSink`'s audio time: when the utterance's first words came, and where its recording begins.
    private var firstWordsAt: TimeInterval?
    private var utteranceStart: TimeInterval = 0
    /// What an utterance keeps from when it was said until it is delivered.
    private struct Origin {
        var target: CommandTargetReading?
        var card: HandoverVoiceGate.Stamp?
        var skill: SkillUtterance?
    }
    private var utteranceOrigin: Origin { Origin(target: utteranceTarget, card: utteranceCard, skill: utteranceSkill) }

    /// The newest committed utterance still waiting for the on-device model; later ones wait for it.
    private var deliveryTail: Task<Void, Never>?

    private var commitTimer: Task<Void, Never>?

    /// The local model's text of the utterance so far, worked out while it is quiet.
    private struct EarlyTranscript {
        /// `SpeechAudioSink.Activity.voicedWindows` when its audio was taken: more since means it is incomplete.
        let voicedWindows: Int
        let audioSeconds: Double
        /// Where its audio ends. The next utterance begins there, not where this one is sent, and in this run.
        let end: TimeInterval
        let skill: SkillUtterance?
        var outcome: ModelTranscriptOutcome?
    }
    private var early: EarlyTranscript?
    /// One at a time; a decode that is no longer wanted still has to finish.
    private var isDecodingEarly = false
    /// `audioSink`'s voiced seconds before this utterance.
    private var voicedBeforeUtterance: TimeInterval = 0
    private var engineRestartTimer: Task<Void, Never>?

    init(settings: AppSettings, voiceModel: VoiceModelStore, environment: SpeechEnvironment? = nil) {
        self.settings = settings
        self.voiceModel = voiceModel
        self.environment = environment ?? .live
        appleSpeechConsent = settings.appleSpeechConsent

        // Synchronously, on the main actor where `setAppleSpeechConsent` publishes: nothing more may reach Apple once
        // that returns, so the change isn't put off to a later turn of the run loop.
        settings.$appleSpeechConsent
            .dropFirst()
            .sink { [weak self] consent in
                MainActor.assumeIsolated { self?.appleSpeechConsentChanged(to: consent) }
            }
            .store(in: &cancellables)

        // Not `dropFirst`: a model that failed before this listener existed counts too.
        voiceModel.$state
            .sink { [weak self] state in
                MainActor.assumeIsolated { self?.voiceModelStateChanged(to: state) }
            }
            .store(in: &cancellables)

        settings.$voiceInputDeviceUID
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isListening else { return }
                    self.restartAudioEngine(attempt: 1)
                }
            }
            .store(in: &cancellables)
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // MARK: - Apple Speech consent (R6)

    /// Apple Speech may be used now: only on the user's explicit yes, which neither setting has taken back.
    private var appleSpeechAllowed: Bool {
        appleSpeechConsent == .granted && settings.appleSpeechConsent == .granted
    }

    /// Throws unless Apple Speech may be used. Asks nobody.
    private func requireAppleSpeechConsent() throws {
        guard !appleSpeechAllowed else { return }
        if appleSpeechConsent == .denied || settings.appleSpeechConsent == .denied {
            throw SpeechListenerError.appleSpeechDenied
        }
        throw SpeechListenerError.appleSpeechConsentRequired
    }

    /// The yes for Apple Speech was taken back: end the session and a `start` still waiting (`stop` bumps
    /// `startToken`), and drop every utterance not sent yet, whatever engine heard it. A new session on the local
    /// model alone may start right after.
    private func appleSpeechConsentChanged(to consent: AppleSpeechConsent) {
        let previous = appleSpeechConsent
        appleSpeechConsent = consent
        guard previous == .granted, consent != .granted else { return }
        log.info("Voice: Apple Speech consent withdrawn, listening ended")
        stop()
        abandonPendingDeliveries()
    }

    /// Nothing queued is sent any more, and what is sent next doesn't wait for it.
    private func abandonPendingDeliveries() {
        deliveryGeneration &+= 1
        deliveryTail = nil
    }

    // MARK: - Held shortcut

    /// The microphone's part in a push-to-talk effect. With the key down (`scheduleHoldTimer`) it starts recording,
    /// if a hold would use the local model alone and `allowed`; a press that ends as a tap (`cancelHoldTimer`)
    /// erases that at once. `start` and `stop` see to the rest.
    func preRoll(for effect: PushToTalkEffect, allowed: Bool) {
        switch effect {
        case .scheduleHoldTimer:
            discardHeldMicrophone()
            guard allowed, !isListening, environment.microphoneAllowed(), MicrophoneCheck.shared.phase == .idle,
                  voiceModel.selection == settings.voiceAccuracy, (try? usesLocalModelAlone(.pushToTalk)) == true
            else { return }
            heldMicrophone = openHeldMicrophone()
        case .cancelHoldTimer:
            discardHeldMicrophone()
        case .togglePanel, .beginListening, .cancelListening, .commitListening:
            break
        }
    }

    private func openHeldMicrophone() -> HeldMicrophone {
        sharedRecorder.erase()
        heldCard = cardForUtterance?()
        heldSkill = skillForUtterance?()
        let sink = SpeechAudioSink(recorder: sharedRecorder, maxInitialNoiseFloor: Self.heldNoiseFloor, perf: perf,
                                   now: environment.now, pause: .infinity, activityHandler: Self.activityHandler(for: self), levelHandler: Self.levelHandler(for: self))
        if let existing = environment.takeRunningMicrophone?(settings.voiceInputDeviceUID, sink) {
            return HeldMicrophone(handedOff: existing, uid: settings.voiceInputDeviceUID, sink: sink)
        }
        return HeldMicrophone(uid: settings.voiceInputDeviceUID, sink: sink, perf: perf,
                              open: environment.openMicrophone)
    }

    private func discardHeldMicrophone() {
        guard let held = heldMicrophone else { return }
        heldMicrophone = nil
        held.close()
        sharedRecorder.erase()
    }

    /// Whether a session in `mode` does without Apple Speech. Throws when the user asked for that themselves
    /// and the model isn't ready, or when the model meant for the hold failed (chosen or by default): their voice
    /// must not go to Apple instead. A model that merely isn't ready, or a language it doesn't have, leaves Apple
    /// to the user's consent; so do `.appleOnly` and a conversation.
    private func usesLocalModelAlone(_ mode: SpeechListeningMode) throws -> Bool {
        guard mode == .pushToTalk, settings.localPushToTalk, settings.voiceAccuracy != .appleOnly else { return false }
        if settings.voiceModelLanguage != nil, voiceModel.isReady { return true }
        if settings.localPushToTalkWasChosen { throw SpeechListenerError.localModelNotReady }
        if settings.voiceModelLanguage != nil, failedLocalModels.contains(settings.voiceAccuracy) {
            throw SpeechListenerError.localModelNotReady
        }
        return false
    }

    private func voiceModelStateChanged(to state: VoiceModelState) {
        switch state {
        case .failed: failedLocalModels.insert(voiceModel.selection)
        case .ready: failedLocalModels.remove(voiceModel.selection)
        default: break
        }
    }

    // MARK: - SpeechListening

    /// Asks for Speech Recognition and Microphone access if the user hasn't decided yet, then
    /// starts listening. Throws `SpeechListenerError` if access is denied or no recognizer or
    /// microphone is available. Returns without listening if `stop()` (or another `start()`)
    /// was called while waiting for the user to answer a permission prompt.
    func start(mode: SpeechListeningMode = .continuous) async throws {
        guard !Task.isCancelled else { return } // Released before its turn: a newer press may own the microphone.
        if isListening { stop() }
        let start = perf.begin(.micStart)
        defer { perf.end(start) }
        startToken &+= 1
        let token = startToken
        listeningMode = mode

        MicrophoneCheck.shared.cancel()
        voiceModel.select(settings.voiceAccuracy)
        voiceModel.capturing = true
        defer {
            if token == startToken {
                voiceModel.capturing = isListening
                // However this ended, a microphone nobody listens to doesn't stay open.
                if !isListening { discardHeldMicrophone() }
            }
        }
        let modelLanguage = settings.voiceModelLanguage
        // Decided before `prepare()`, which may replace a failure with "preparing"; it is thrown after it, so a
        // failed model is still tried again.
        let route = Result { try usesLocalModelAlone(mode) }
        if modelLanguage != nil { voiceModel.prepare() }
        let localOnly = try route.get()
        // After every wait below: still this start, and Apple still allowed if it is used.
        func stillWanted() -> Bool { token == startToken && !Task.isCancelled && (localOnly || appleSpeechAllowed) }
        if !localOnly {
            discardHeldMicrophone()
            // Before any prompt, microphone or recognizer: Apple Speech gets nothing without the user's yes.
            try requireAppleSpeechConsent()
            switch await environment.requestSpeechRecognition() {
            case .authorized: break
            case .restricted: throw SpeechListenerError.speechRecognitionRestricted
            default: throw SpeechListenerError.speechRecognitionDenied
            }
        }
        guard stillWanted() else { return }
        switch await environment.requestMicrophone() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.microphoneRestricted
        default: throw SpeechListenerError.microphoneDenied
        }
        guard stillWanted(), !isListening else { return }

        let recognizer: LiveSpeechEngine?
        if localOnly {
            guard try await takeHeldMicrophone(token) else { return }
            utteranceCard = heldCard
            utteranceSkill = heldSkill
            skillChange = nil
            voicedBeforeUtterance = 0
            recognizer = nil
            recorder = sharedRecorder // Recording since the key went down.
            self.modelLanguage = modelLanguage
        } else {
            let apple = try await makeRecognizer(locale: settings.speechLocale)
            guard stillWanted(), !isListening else {
                apple.end()
                return
            }
            recognizer = apple
            recorder = modelLanguage == nil ? nil : sharedRecorder
            recorder?.erase()
            self.modelLanguage = modelLanguage
            utteranceCard = cardForUtterance?()
            utteranceSkill = skillForUtterance?()
            do {
                try startAudioEngine()
            } catch {
                closeMicrophone()
                apple.end()
                recorder?.erase()
                recorder = nil
                throw error
            }
            recorder?.restart()
        }

        self.recognizer = recognizer
        isListening = true
        if mode == .pushToTalk { noteUtteranceTarget() }
        observeConfigurationChanges()
        if let recognizer { connect(recognizer) }
        if localOnly {
            splitLongHold()
            // The input changed between the key press and now, before anyone was told.
            if microphone?.isRunning == false { restartAudioEngine(attempt: 1) }
        }
    }

    /// Makes the microphone opened at the key press (or a new one) this session's. False when the session was
    /// given up meanwhile.
    private func takeHeldMicrophone(_ token: Int) async throws -> Bool {
        if let held = heldMicrophone, held.uid != settings.voiceInputDeviceUID { discardHeldMicrophone() }
        let held = heldMicrophone ?? openHeldMicrophone()
        heldMicrophone = held
        let opened: any OpenMicrophone
        do {
            opened = try await held.opened()
        } catch {
            guard token == startToken, heldMicrophone === held else { return false }
            throw error
        }
        guard token == startToken, heldMicrophone === held, !Task.isCancelled else { return false }
        heldMicrophone = nil
        microphone = opened
        audioSink = held.sink
        return true
    }

    func stop() {
        startToken &+= 1
        voiceModel.capturing = false
        let wasListening = isListening
        isListening = false

        for timer in [commitTimer, engineRestartTimer, partTimer] { timer?.cancel() }
        commitTimer = nil
        engineRestartTimer = nil
        partTimer = nil

        discardHeldMicrophone()
        closeMicrophone(inBackground: listeningMode == .pushToTalk)
        // Late words or a late failure of this recognizer reach nobody (`connect` also checks `startToken`).
        recognizer?.onText = nil
        recognizer?.onFailure = nil
        recognizer?.end()
        recognizer = nil
        heardSpeech = false
        heardSounds = false
        // Parts nobody will send: `stopAndCommit` took its own before this.
        for part in heldParts { part.cancel() }
        heldParts = []
        recorder?.erase()
        recorder = nil

        let hadPartial = !lastDeliveredPartial.isEmpty
        resetTranscript()
        if wasListening || hadPartial {
            if hadPartial { onPartial?("") }
            onLevel?(0)
        }
    }

    /// Stops listening immediately and sends whatever was heard in the session as one utterance.
    @discardableResult
    func stopAndCommit() -> SpeechCommitResult {
        guard isListening else {
            stop()
            return .empty
        }
        perf.mark(.utteranceEnd)
        let pending = uncommittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMeaningfulSpeech = heardSpeech || audioSink?.hasMeaningfulSpeech ?? false
        let language = modelLanguage
        let shouldTryModelOnly = pending.isEmpty && hasMeaningfulSpeech && language != nil && voiceModel.isReady
        noteUtteranceTarget() // Apple heard no words, but the local model still may.
        let origin = utteranceOrigin
        let parts = heldParts
        heldParts = [] // Delivered below, so `stop` doesn't cancel them.
        let audio = (!pending.isEmpty || shouldTryModelOnly || !parts.isEmpty) ? recorder?.takeUtterance() : nil
        stop()

        if let language, !parts.isEmpty {
            deliverHold(parts, last: audio, language: language, origin: origin, trace: perf.utteranceEnded(perfMode))
            return .transcribing(preview: "")
        }
        if pending.isEmpty {
            guard let language,
                  let audio,
                  Double(audio.count) / Double(UtteranceRecorder.sampleRate) >= 0.2 else {
                return .empty
            }
            deliver(appleText: "", audio: audio, language: language, origin: origin, trace: perf.utteranceEnded(perfMode))
            return .transcribing(preview: "")
        }

        let trace = perf.utteranceEnded(perfMode)
        guard let language else {
            if deliveryTail == nil {
                emitUtterance(pending, generation: deliveryGeneration, origin: origin, trace: trace)
                return .committedSynchronously(pending)
            }
            deliver(appleText: pending, audio: nil, language: nil, origin: origin, trace: trace)
            return .transcribing(preview: pending)
        }

        deliver(appleText: pending, audio: audio, language: language, origin: origin, trace: trace)
        return .transcribing(preview: pending)
    }

    func cancelPendingDeliveries() {
        deliveryGeneration &+= 1
    }

    // MARK: - Setup

    private func makeRecognizer(locale: Locale) async throws -> LiveSpeechEngine {
        let setup = perf.begin(.recognizerSetup)
        defer { perf.end(setup) }
        return try await environment.makeRecognizer(locale)
    }

    /// Only this session hears `recognizer`: after `stop` or a newer `start`, even the same engine's words are ignored.
    private func connect(_ recognizer: LiveSpeechEngine) {
        let token = startToken
        recognizer.onText = { [weak self] text in
            guard let self, self.startToken == token else { return }
            self.recognized(text)
        }
        recognizer.onFailure = { [weak self] message in
            guard let self, self.startToken == token else { return }
            self.recognizerFailed(message)
        }
        if let audioSink { recognizer.attach(audioSink) }
    }

    /// The recognizer stopped: listening ends. No other engine takes over, as that one could send the audio to Apple's
    /// servers (R6); the user may try again, or type.
    private func recognizerFailed(_ message: String) {
        guard isListening else { return }
        log.error("Live recognition failed: \(message, privacy: .private)")
        fail(with: message)
    }

    /// Opens the selected input device with a fresh sink, on this thread.
    private func startAudioEngine() throws {
        closeMicrophone()
        HeldMicrophone.queue.sync {} // The last hold's microphone may still be closing.
        let start = perf.begin(.engineStart)
        defer { perf.end(start) }
        early = nil
        voicedBeforeUtterance = 0
        skillChange = nil
        lastWords = .init()
        firstWordsAt = uncommittedText.isEmpty ? nil : 0
        utteranceStart = 0
        let sink = SpeechAudioSink(recorder: recorder, perf: perf, now: environment.now,
                                   pause: listeningMode == .pushToTalk ? .infinity : UtteranceAudioWindow.preRollSeconds,
                                   activityHandler: Self.activityHandler(for: self),
                                   levelHandler: Self.levelHandler(for: self))
        microphone = try environment.openMicrophone(settings.voiceInputDeviceUID, sink, { true })
        audioSink = sink
    }

    private func observeConfigurationChanges() {
        guard let microphone else { return }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: microphone.notificationSource, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAudioEngine(attempt: 1) }
        }
    }

    /// The settings test and a real utterance use the exact same input and bus format.
    /// `stillWanted` is asked right before the microphone goes live; false throws `CancellationError`.
    /// When `requireExactDevice` is true and `uid` is non-empty, a disconnected device throws `.noInputDevice`
    /// instead of silently opening the system default microphone.
    nonisolated static func openInput(uid: String, sink: SpeechAudioSink,
                                      tapSwitch: AudioTapSwitch? = nil,
                                      requireExactDevice: Bool = false,
                                      stillWanted: () -> Bool = { true }) throws -> AVAudioEngine {
        let audioEngine = sink.timed(.engineCreate) { AVAudioEngine() }
        let input = sink.timed(.engineInput) { audioEngine.inputNode }
        try sink.timed(.engineDevice) {
            let trimmedUID = uid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUID.isEmpty else { return }
            guard let deviceID = AudioInputDevices.resolvedDeviceID(forUID: trimmedUID) else {
                if requireExactDevice {
                    throw SpeechListenerError.noInputDevice
                }
                return
            }
            do {
                try input.auAudioUnit.setDeviceID(deviceID)
            } catch {
                throw SpeechListenerError.audioEngineFailed(L10n.tr("speech.error.mic_select_failed"))
            }
        }
        try sink.timed(.engineTap) {
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechListenerError.noInputDevice }

            input.removeTap(onBus: 0)
            // nil format: tap in the bus's current format, which avoids a format-mismatch exception
            // if the device changes between reading the format and installing the tap.
            // A tap never delivers less than 100 ms at a time, whatever size is asked for.
            let block = tapSwitch.map(Self.tapBlock(feeding:)) ?? Self.tapBlock(feeding: sink)
            input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: block)
        }
        sink.timed(.enginePrepare) { audioEngine.prepare() }
        guard stillWanted() else {
            input.removeTap(onBus: 0)
            throw CancellationError()
        }
        do {
            try sink.timed(.engineRun) { try audioEngine.start() }
        } catch {
            input.removeTap(onBus: 0)
            audioEngine.reset()
            throw SpeechListenerError.audioEngineFailed(error.localizedDescription)
        }
        sink.microphoneRuns()
        return audioEngine
    }

    /// Nothing is captured once this returns. `inBackground`: the engine, which takes a while to stop, does so
    /// off the main thread.
    private func closeMicrophone(inBackground: Bool = false) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        audioSink?.close()
        audioSink = nil
        guard let microphone else { return }
        self.microphone = nil
        let perf = self.perf
        let stop = perf.begin(.micStop)
        if inBackground {
            HeldMicrophone.queue.async {
                microphone.close()
                perf.end(stop)
            }
        } else {
            microphone.close()
            perf.end(stop)
        }
    }

    nonisolated static func closeInput(_ engine: AVAudioEngine) {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.reset()
    }

    /// Handles `AVAudioEngineConfigurationChange` (input device or sample rate changed): the
    /// engine has stopped itself, so reinstall the tap for the new format and start again.
    private func restartAudioEngine(attempt: Int) {
        engineRestartTimer?.cancel()
        engineRestartTimer = nil
        guard isListening else { return }
        // A session with Apple Speech reopens the microphone only while Apple may still have its audio.
        guard recognizer == nil || appleSpeechAllowed else {
            stop()
            return
        }

        // Only of this utterance: what was sent already keeps nobody waiting for a pause.
        heardSpeech = heardSpeech || (audioSink?.activity.voicedSeconds ?? 0) - voicedBeforeUtterance >= UtteranceEnd.shortestSpeech
        heardSounds = heardSounds || audioSink?.activity.sounds.mayBeSpeech ?? false
        do {
            try startAudioEngine()
            observeConfigurationChanges()
            if let audioSink { recognizer?.attach(audioSink) }
        } catch {
            guard attempt < Tuning.engineRestartAttempts else {
                fail(with: Self.message(for: error))
                return
            }
            // Right after a route change the new device can briefly report no format; retry shortly.
            engineRestartTimer = Task { [weak self] in
                try? await Task.sleep(for: Tuning.engineRestartDelay)
                guard !Task.isCancelled else { return }
                self?.restartAudioEngine(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Live words

    private func recognized(_ text: String) {
        guard isListening else { return }
        let full = text.trimmingCharacters(in: .whitespacesAndNewlines)
        uncommittedText = full
        if full != lastDeliveredPartial {
            lastDeliveredPartial = full
            onPartial?(full)
        }
        // Punctuation and capitalization that the recognizer adds after the fact are not new
        // speech and must not push the commit back.
        let normalized = full.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalized != lastNormalizedText else { return }
        lastNormalizedText = normalized
        if let activity = audioSink?.activity {
            lastWords = .init(at: activity.totalSeconds, sounds: activity.sounds.total)
            if firstWordsAt == nil, !normalized.isEmpty { firstWordsAt = activity.totalSeconds }
        }
        guard listeningMode == .continuous else { return }
        if normalized.isEmpty {
            commitTimer?.cancel()
            commitTimer = nil
        } else {
            noteUtteranceTarget()
            scheduleCommit()
            commitIfQuiet()
        }
    }

    // MARK: - Commit

    /// A transcript is being worked out.
    var isWaitingForModel: Bool { deliveryTail != nil || isDecodingEarly }

    private var perfMode: PerfTrace.Mode { listeningMode == .pushToTalk ? .ptt : .conversation }

    private func scheduleCommit() {
        commitTimer?.cancel()
        let pause = max(Tuning.minimumCommitPause, settings.voiceCommitPause)
        let environment = self.environment
        commitTimer = Task { [weak self] in
            await environment.sleep(pause)
            // Live results lag the audio. If the microphone still hears speech, the user has
            // started the next words and committing now would cut them; wait for their words
            // (which reschedule this timer) or for real quiet.
            let holdUntil = environment.now() + Tuning.maxCommitHold
            while !Task.isCancelled, environment.now() < holdUntil, self?.mayStillBeSpeaking == true {
                await environment.sleep(0.08)
            }
            guard !Task.isCancelled else { return }
            self?.commitUncommittedText()
        }
    }

    /// With automatic silence the quiet has the first say; the fixed pause is for when there is none.
    private var mayStillBeSpeaking: Bool {
        guard endsOnQuiet, let audioSink else { return isHearingSpeech }
        return isDecodingEarly || audioSink.activity.silence < UtteranceEnd.required(live: uncommittedText).silence
    }

    private var isHearingSpeech: Bool {
        audioSink?.heardVoice(within: Tuning.voiceHoldWindow) ?? false
    }

    /// The user paused: send what they said and start listening for the next part right away.
    private func commitUncommittedText() {
        commitTimer = nil
        guard isListening else { return }
        let text = uncommittedText
        guard !text.isEmpty else { return }
        let trace = perf.utteranceEnded(perfMode, silence: audioSink?.silence, reason: .fixedPause)
        let voiced = audioSink?.activity.voicedSeconds ?? 0
        let audio = recorder?.takeUtterance()
        let origin = utteranceOrigin
        let next = skillAfterWords(known: lastWords)
        startNextUtterance(voicedBefore: voiced, from: next.at, skill: next.skill)
        deliver(appleText: text, audio: audio, language: modelLanguage, origin: origin, trace: trace)
    }

    /// Settles the current utterance's target, unless it is already known: a hold starts, or the words came.
    private func noteUtteranceTarget() {
        guard !hasUtteranceTarget else { return }
        hasUtteranceTarget = true
        utteranceTarget = targetForUtterance?(listeningMode)
    }

    /// The plan-limit card opened or closed. Words said before that keep the card they were said on; an utterance nobody has
    /// begun yet is said after it. The click that closes a card is too short to count as a voice.
    func handoverCardChanged() {
        guard isListening, uncommittedText.isEmpty, heldParts.isEmpty, !heardSpeech,
              (audioSink?.activity.voicedSeconds ?? 0) - voicedBeforeUtterance < UtteranceEnd.shortestSpeech else { return }
        utteranceCard = cardForUtterance?()
    }

    /// An utterance nobody has begun passes from one run to the next, but nothing recorded until then goes along: words too soft
    /// for a voice may be in the recording, and Apple may bring them later. So both begin anew here. If somebody may be speaking,
    /// however softly, the utterance stays with the run it began in: in a hold for good, in a conversation until a pause.
    private func noteSkillUntilVoice() {
        guard isListening, let audioSink else { return }
        let skill = skillForUtterance?()
        guard skill != utteranceSkill else {
            skillChange = nil
            return
        }
        if skillChange?.to != skill { skillChange = nil }
        let change = skillChange ?? (skill, audioSink.capturedSeconds)
        skillChange = change
        let activity = audioSink.activity
        // The pause after which a conversation goes on, measured on the new microphone.
        if listeningMode == .continuous, min(activity.totalSeconds, activity.sounds.stillness) >= UtteranceAudioWindow.preRollSeconds { heardSounds = false }
        guard uncommittedText.isEmpty, heldParts.isEmpty, !heardSpeech, !heardSounds,
              activity.voicedSeconds - voicedBeforeUtterance < UtteranceEnd.shortestSpeech,
              // All that was recorded before the change has been measured.
              activity.totalSeconds >= change.at else { return }
        // In a room that is never still a pause is one of the voice. Nothing has to begin anew then: all there is came after the change.
        if listeningMode == .continuous, utteranceStart >= change.at, activity.sounds.start >= change.at, activity.silence >= UtteranceAudioWindow.preRollSeconds {
            utteranceSkill = skill
            skillChange = nil
            return
        }
        guard activity.sounds.stillness > 0, !activity.sounds.mayBeSpeech else { return }
        recorder?.restart()
        recognizer?.startNextUtterance()
        voicedBeforeUtterance = activity.voicedSeconds
        utteranceStart = activity.totalSeconds
        audioSink.forgetSounds()
        utteranceSkill = skill
        skillChange = nil
    }

    /// The words so far were read: the run the next utterance begins in, and where. What sounded after them may be the beginning
    /// of the next sentence, which is lost to it. So the utterance stays with the run it is in until `noteSkillUntilVoice` finds
    /// a pause, unless the words just read were begun after that run: in a room that is never still each utterance would be
    /// refused for the one before it. What sounded before such words, also softer than a voice, was theirs or the room's.
    private func skillAfterWords(known: SpeechAudioSink.Sounds.Known? = nil) -> (skill: SkillUtterance?, at: TimeInterval) {
        guard let audioSink else { return (utteranceSkill, 0) }
        let activity = audioSink.forgetWords(known: known), now = activity.totalSeconds
        let skill = skillForUtterance?()
        guard let skillChange, skillChange.to == skill, now >= skillChange.at else { return (utteranceSkill, now) }
        // Words trail the voice: these may still have begun before the change. Without any yet the sounds alone don't tell, because
        // they are counted from the last voice and not from the beginning of the sentence. The time grows, so this holds nobody for good.
        let areLater = (firstWordsAt ?? now) >= skillChange.at + UtteranceAudioWindow.preRollSeconds
            && (firstWordsAt != nil || activity.sounds.start >= skillChange.at)
        let isFree = !heardBeforeThisMicrophone && (activity.sounds.seconds == 0 || areLater)
        return (isFree ? skill : utteranceSkill, now)
    }

    /// The utterance began on another microphone, whose meter heard what may have been soft words.
    private var heardBeforeThisMicrophone: Bool { heardSounds && utteranceStart == 0 }

    private func startNextUtterance(voicedBefore voiced: TimeInterval, from start: TimeInterval, skill: SkillUtterance?) {
        resetTranscript()
        utteranceCard = cardForUtterance?()
        utteranceSkill = skill
        heardSpeech = false
        heardSounds = heardBeforeThisMicrophone
        utteranceStart = start
        voicedBeforeUtterance = voiced
        audioSink?.forgetLoudest()
        recognizer?.startNextUtterance()
    }

    // MARK: - Commit on quiet

    private var endsOnQuiet: Bool {
        listeningMode == .continuous && settings.voiceCommitMode == .auto
            && recorder != nil && modelLanguage != nil && voiceModel.isReady
    }

    /// After every buffer, and when Apple's or the model's words arrive: decode ahead once it gets quiet, and send
    /// the utterance once it has been quiet long enough. Apple must have heard words too, so that a thud the model
    /// makes a word of isn't an instruction. If the model has no usable text, the fixed pause sends Apple's.
    private func commitIfQuiet() {
        guard isListening, endsOnQuiet, let audioSink, let recorder else { return }
        let activity = audioSink.activity
        if let early, early.voicedWindows != activity.voicedWindows { self.early = nil }
        guard activity.voicedSeconds - voicedBeforeUtterance >= UtteranceEnd.shortestSpeech,
              activity.loudest >= Tuning.clearVoice,
              activity.silence >= UtteranceEnd.decodeAfter - Tuning.rounding else { return }
        guard let early else {
            if !isDecodingEarly { decodeEarly(from: recorder, voicedWindows: activity.voicedWindows) }
            return
        }
        guard let outcome = early.outcome, !uncommittedText.isEmpty else { return }
        let choice = FinalTranscriptDecision.choose(apple: uncommittedText, model: outcome, audioSeconds: early.audioSeconds)
        guard choice.source == .model else { return }
        let end = UtteranceEnd.required(live: uncommittedText, decoded: choice.text)
        guard activity.silence >= end.silence - Tuning.rounding else { return }

        let text = GlideVoiceCommand.reconciledTranscript(apple: uncommittedText, final: choice.text)
        let trace = perf.utteranceEnded(perfMode, silence: audioSink.silence, reason: end.reason)
        perf.transcript(from: voiceModel.selection.rawValue, in: trace)
        recorder.endUtteranceAtPeek()
        let origin = utteranceOrigin
        startNextUtterance(voicedBefore: activity.voicedSeconds, from: early.end, skill: early.skill)
        deliver(appleText: text, audio: nil, language: nil, origin: origin, trace: trace) // Nothing left to ask the model.
    }

    private func decodeEarly(from recorder: UtteranceRecorder, voicedWindows: Int) {
        guard let language = modelLanguage else { return }
        let next = skillAfterWords()
        let audio = recorder.peekUtterance()
        early = EarlyTranscript(voicedWindows: voicedWindows,
                                audioSeconds: Double(audio?.count ?? 0) / Double(UtteranceRecorder.sampleRate),
                                end: next.at, skill: next.skill,
                                outcome: audio == nil ? .audioUnavailable : nil)
        guard let audio else { return }
        isDecodingEarly = true
        let token = startToken
        Task { [weak self, voiceModel] in
            // The session ended before this began (`stop` bumps `startToken`): its audio stays out of the model.
            guard let current = self?.startToken, current == token else {
                self?.isDecodingEarly = false
                return
            }
            let outcome = await voiceModel.transcribe(audio, language: language)
            guard let self else { return }
            self.isDecodingEarly = false
            // `early` is gone if the voice came back or the utterance was sent, and can't be another one:
            // none starts while this one is being decoded.
            if token == self.startToken { self.early?.outcome = outcome }
            self.commitIfQuiet()
        }
    }

    /// Sends a committed utterance: with Apple's text at once, or after asking the on-device model
    /// (at most `FinalTranscriptDecision.deadline`). Keeps the order utterances were spoken in.
    private func deliver(appleText: String, audio: [Float]?, language: String?, origin: Origin,
                         trace: PerfTrace.ID?) {
        let generation = deliveryGeneration
        guard let language else {
            if deliveryTail == nil {
                emitUtterance(appleText, generation: generation, origin: origin, trace: trace) // Nothing pending: send synchronously, as before.
            } else {
                enqueueDelivery(generation: generation, origin: origin, trace: trace) { appleText }
            }
            return
        }
        let seconds = Double(audio?.count ?? 0) / Double(UtteranceRecorder.sampleRate)
        let voiceModel = self.voiceModel
        let log = self.log
        let perf = self.perf
        enqueueDelivery(generation: generation, origin: origin, trace: trace) { [weak self] in
            let outcome: ModelTranscriptOutcome
            if let audio {
                let decode = perf.begin(.asrDecode, in: trace)
                outcome = await voiceModel.transcribe(audio, language: language,
                    timeout: appleText.isEmpty ? .seconds(4) : FinalTranscriptDecision.deadline)
                perf.end(decode)
            } else {
                outcome = .audioUnavailable
            }
            let choice = FinalTranscriptDecision.choose(apple: appleText, model: outcome, audioSeconds: seconds)
            perf.transcript(from: choice.fallbackReason == nil ? voiceModel.selection.rawValue : "apple", in: trace)
            if let reason = choice.fallbackReason {
                log.info("Voice: sent Apple's text (\(reason, privacy: .public))")
            }
            // A local-only hold has no Apple text to fall back on: say so instead of closing the bar silently.
            if appleText.isEmpty, Self.isLocalFailure(outcome) {
                self?.reportLocalFailure(generation: generation)
            }
            return GlideVoiceCommand.reconciledTranscript(apple: appleText, final: choice.text)
        }
    }

    // MARK: - Long local holds

    /// Takes a part off the recording whenever it nears the model's window, and transcribes it right away.
    private func splitLongHold() {
        partTimer = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Tuning.partCheckInterval)
                guard !Task.isCancelled, let self else { return }
                self.takePartIfLong()
            }
        }
    }

    private func takePartIfLong() {
        guard isListening, let recorder, let language = modelLanguage else { return }
        let seconds = recorder.utteranceSeconds
        guard seconds >= Tuning.partLimit || (seconds >= Tuning.partAfter && !isHearingSpeech) else { return }
        let audio = recorder.takeUtterance()
        // Cancelled by `stop` before it begins: the part is never handed to the model.
        heldParts.append(Task { [voiceModel] in
            guard !Task.isCancelled else { return nil }
            return await Self.transcribe(audio, language: language, with: voiceModel)
        })
    }

    /// The text of one part; "" when nothing was said in it, nil when it couldn't be transcribed.
    private static func transcribe(_ audio: [Float]?, language: String, with voiceModel: VoiceModelStore) async -> String? {
        guard let audio, case .text(let raw) = await voiceModel.transcribe(audio, language: language, timeout: .seconds(4))
        else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        let seconds = Double(audio.count) / Double(UtteranceRecorder.sampleRate)
        return FinalTranscriptDecision.implausibility(of: text, apple: "", audioSeconds: seconds) == nil ? text : nil
    }

    /// Sends all parts of a long hold as one utterance, or nothing if one is missing: an instruction with a hole
    /// in it could mean something else.
    private func deliverHold(_ parts: [Task<String?, Never>], last: [Float]?, language: String, origin: Origin,
                             trace: PerfTrace.ID?) {
        let voiceModel = self.voiceModel, perf = self.perf, log = self.log
        let generation = deliveryGeneration
        enqueueDelivery(generation: generation, origin: origin, trace: trace) { [weak self] in
            let decode = perf.begin(.asrDecode, in: trace)
            defer { perf.end(decode) }
            var texts: [String?] = []
            for (index, part) in parts.enumerated() {
                texts.append(await part.value)
                // Withdrawn meanwhile: parts not begun yet and the last stretch stay out of the model.
                guard generation == self?.deliveryGeneration else {
                    for later in parts[(index + 1)...] { later.cancel() }
                    return ""
                }
            }
            // Less than this after the last cut holds no word.
            if let last, Double(last.count) / Double(UtteranceRecorder.sampleRate) >= 0.2 {
                texts.append(await Self.transcribe(last, language: language, with: voiceModel))
            }
            perf.transcript(from: voiceModel.selection.rawValue, in: trace)
            let known = texts.compactMap { $0 }
            guard known.count == texts.count else {
                log.error("Voice: part of a long hold couldn't be transcribed")
                self?.reportLocalFailure(generation: generation)
                return ""
            }
            return known.filter { !$0.isEmpty }.joined(separator: " ")
        }
    }

    /// True when the model gave no transcript at all (as opposed to hearing nothing).
    static func isLocalFailure(_ outcome: ModelTranscriptOutcome) -> Bool {
        if case .text = outcome { return false }
        return true
    }

    static var localFailureMessage: String { L10n.tr("speech.error.local_failure") }

    private func reportLocalFailure(generation: UInt64) {
        guard generation == deliveryGeneration else { return }
        onError?(Self.localFailureMessage)
    }

    /// Works out an utterance's text (which may wait for the model) and sends it after every earlier one.
    private func enqueueDelivery(generation: UInt64, origin: Origin, trace: PerfTrace.ID?,
                                 _ text: @escaping @MainActor () async -> String) {
        let previous = deliveryTail
        let perf = self.perf
        let task = Task { @MainActor [weak self] in
            // Withdrawn before its turn (`cancelPendingDeliveries`, consent revoked): its audio stays out of the model.
            guard let current = self?.deliveryGeneration, current == generation else {
                perf.discard(trace)
                return
            }
            let final = await text()
            await previous?.value
            self?.emitUtterance(final, generation: generation, origin: origin, trace: trace)
        }
        deliveryTail = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.deliveryTail == task { self?.deliveryTail = nil }
        }
    }

    private func emitUtterance(_ text: String, generation: UInt64, origin: Origin, trace: PerfTrace.ID?) {
        guard generation == deliveryGeneration else {
            perf.discard(trace)
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            perf.discard(trace)
            onCommitEmpty?()
            return
        }
        perf.mark(.transcriptReady, in: trace)
        deliveredTarget = origin.target
        deliveredCard = origin.card
        deliveredSkill = origin.skill
        perf.deliver(trace) { onUtterance?(trimmed) }
        deliveredTarget = nil
        deliveredCard = nil
        deliveredSkill = nil
        // The panel clears the live words when an utterance arrives: show what's been said since.
        onPartial?(isListening ? lastDeliveredPartial : "")
    }

    private func resetTranscript() {
        commitTimer?.cancel()
        commitTimer = nil
        uncommittedText = ""
        lastDeliveredPartial = ""
        lastNormalizedText = ""
        firstWordsAt = nil
        utteranceTarget = nil
        hasUtteranceTarget = false
        early = nil
    }

    private func fail(with message: String) {
        stop()
        onError?(message)
    }

    private func deliverLevel(_ level: Float) {
        guard isListening else { return }
        onLevel?(level)
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Callback factories
    //
    // Built in nonisolated contexts so the closures don't inherit main-actor isolation: the tap
    // runs on an audio thread.

    nonisolated private static func tapBlock(feeding sink: SpeechAudioSink) -> AVAudioNodeTapBlock {
        { buffer, time in sink.consume(buffer, capturedAt: SpeechAudioSink.uptime(of: time)) }
    }

    nonisolated private static func tapBlock(feeding tapSwitch: AudioTapSwitch) -> AVAudioNodeTapBlock {
        { buffer, time in tapSwitch.consume(buffer, capturedAt: SpeechAudioSink.uptime(of: time)) }
    }

    nonisolated private static func activityHandler(for listener: SpeechListener) -> @Sendable () -> Void {
        { [weak listener] in
            // SpeechAudioSink always calls this on the main queue.
            MainActor.assumeIsolated {
                listener?.noteSkillUntilVoice()
                listener?.commitIfQuiet()
            }
        }
    }

    nonisolated private static func levelHandler(for listener: SpeechListener) -> @Sendable (Float) -> Void {
        { [weak listener] level in
            // SpeechAudioSink always calls this on the main queue.
            MainActor.assumeIsolated { listener?.deliverLevel(level) }
        }
    }
}
