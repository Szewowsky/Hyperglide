import AVFoundation
import Foundation
import GlideCore

/// Connects `SpeechAudioSink` and `UtteranceRecorder` to `StandbyEngine` and `VoiceModelStore`'s dedicated
/// Parakeet lane. Does not open or own hardware microphones (ticket 10 handles microphone ownership) and does
/// not dispatch commands to the agent or UI (ticket 12 handles routing and confirmation prompts).
///
/// Separate from `VoiceModelStore.capturing` and `PerfTrace`: standby silence and rejected non-wake speech
/// never mark dictation as active and never write spoken text or trace rows.
@MainActor
final class StandbySession: StandbyAudioControlling {
    let recorder: UtteranceRecorder
    let voiceModel: VoiceModelStore
    let engine: StandbyEngine

    /// Separate standby active flag (independent of `VoiceModelStore.capturing`).
    private(set) var isActive = false
    private(set) var audioSink: SpeechAudioSink?
    private var reservationToken: UUID?
    private var currentCaptureMode: StandbyCaptureMode = .off
    /// The utterance's audio was given to the model. What sounds from then on is no part of it, though its audio is erased too.
    private var wasRead = false

    var phase: StandbyPhase { engine.phase }
    var onEvent: ((StandbyEvent) -> Void)? {
        get { engine.onEvent }
        set { engine.onEvent = newValue }
    }
    var onUtteranceBegan: (() -> Void)? {
        get { engine.onUtteranceBegan }
        set { engine.onUtteranceBegan = newValue }
    }

    private let bridge = StandbyAudioBridge()

    init(voiceModel: VoiceModelStore,
         recorder: UtteranceRecorder = UtteranceRecorder(),
         transcriber: StandbyTranscribing? = nil,
         config: StandbyConfig = StandbyConfig(),
         now: @escaping StandbyEngine.Clock = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping StandbyEngine.Sleeper = { try? await Task.sleep(for: .seconds($0)) }) {
        self.voiceModel = voiceModel
        self.recorder = recorder
        self.engine = StandbyEngine(audio: bridge,
                                    transcriber: transcriber ?? voiceModel,
                                    config: config,
                                    now: now,
                                    sleep: sleep)
        self.bridge.owner = self
    }

    /// Attaches an externally created standby `SpeechAudioSink` (used by microphone ownership in ticket 10 and tests).
    func attachSink(_ sink: SpeechAudioSink) {
        audioSink?.close()
        sink.setStandbyCaptureMode(currentCaptureMode)
        audioSink = sink
    }

    /// Creates and binds a standby-configured `SpeechAudioSink` backed by this session's `UtteranceRecorder`.
    /// Does not open any microphone; ticket 10 or recording tests feed buffers into the returned sink.
    func makeAudioSink(maxInitialNoiseFloor: Float = 1,
                       now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       deliverActivitySynchronously: Bool = false,
                       levelHandler: @escaping @Sendable (Float) -> Void = { _ in }) -> SpeechAudioSink {
        audioSink?.close()
        let sink = SpeechAudioSink(
            recorder: recorder,
            maxInitialNoiseFloor: maxInitialNoiseFloor,
            perf: PerfTrace(isEnabled: { false }),
            now: now,
            standbyPreRollSeconds: engine.config.preRollSeconds,
            deliverActivitySynchronously: deliverActivitySynchronously,
            activityHandler: Self.activityHandler(for: self),
            levelHandler: levelHandler
        )
        sink.setStandbyCaptureMode(currentCaptureMode)
        audioSink = sink
        return sink
    }

    /// Checks explicit Parakeet availability for `localeIdentifier`, reserves Parakeet, and starts watching
    /// when ready. Returns the current `StandbyModelStatus`: `.ready` means standby is now actively watching;
    /// `.notDownloaded`, `.notLoaded`, `.unsupportedLanguage`, etc. are reported explicitly without fallback.
    @discardableResult
    func start(localeIdentifier: String, prepareIfInstalled: Bool = false) -> StandbyModelStatus {
        let status = voiceModel.standbyStatus(forLocaleIdentifier: localeIdentifier)
        switch status {
        case .unsupportedLanguage, .notDownloaded, .failed:
            return status
        case .notLoaded:
            ensureReservation()
            if prepareIfInstalled {
                voiceModel.prepareParakeetForStandby(allowDownload: false)
                return voiceModel.standbyStatus(forLocaleIdentifier: localeIdentifier)
            }
            return status
        case .downloading, .preparing:
            ensureReservation()
            return status
        case .ready:
            ensureReservation()
            isActive = true
            engine.start(localeIdentifier: localeIdentifier)
            return .ready
        }
    }

    /// Stops standby watching, zeroes all audio buffers (without invalidating a shared sink until closed),
    /// and releases the Parakeet reservation.
    func stop() {
        isActive = false
        engine.stop()
        clearSamples()
        if let token = reservationToken {
            reservationToken = nil
            voiceModel.releaseParakeetForStandby(token)
        }
    }

    /// Interrupts an in-progress utterance (e.g. pause, lock, microphone handoff): invalidates any in-flight
    /// decode, zeroes all audio buffers, and requires a fresh wake phrase when audio resumes.
    func interrupt() {
        engine.interrupt()
        clearSamples()
    }

    /// Suppresses voice detection briefly while the wake-only cue tone plays so speaker bleed cannot trigger capture.
    func suppressAudioForCue(duration: TimeInterval = 0.25) {
        audioSink?.suppressStandbyVoice(for: duration)
    }

    func setLocaleIdentifier(_ localeIdentifier: String) {
        engine.setLocaleIdentifier(localeIdentifier)
    }

    func tick() {
        engine.tick()
    }

    func waitForActiveDecode() async {
        await engine.waitForActiveDecode()
    }

    // MARK: - StandbyAudioControlling

    var audioSnapshot: StandbyAudioSnapshot {
        let activity = audioSink?.activity ?? SpeechAudioSink.Activity()
        return StandbyAudioSnapshot(
            streamSeconds: activity.totalSeconds,
            voicedWindows: activity.voicedWindows,
            voicedSeconds: activity.voicedSeconds,
            silenceSeconds: activity.silence,
            secondsSinceFirstVoice: recorder.secondsSinceFirstVoice,
            utteranceSeconds: recorder.utteranceSeconds
        )
    }

    func setCaptureMode(_ mode: StandbyCaptureMode) {
        currentCaptureMode = mode
        audioSink?.setStandbyCaptureMode(mode)
    }

    func clearSamples() {
        recorder.clearSamples()
        audioSink?.clearStandbyPreRoll()
        // After the wake phrase alone a click may end what the engine took for the command, while a sentence that began softly
        // before it goes on. Then only a pause ends that sentence (`utteranceBeganBeforeMark`).
        if !wasRead, phase != .listeningCommand { audioSink?.forgetSounds() }
        wasRead = false
    }

    /// Whether the utterance that has just begun may have begun before the sink's `mark()`. After the wake phrase alone nobody
    /// would notice a lost beginning, so then only a pause tells one sentence from another.
    var utteranceBeganBeforeMark: Bool {
        audioSink?.voiceBeganBeforeMark(preRoll: phase == .listeningCommand ? .infinity : engine.config.preRollSeconds) ?? false
    }

    func prefixSamples(preRollSeconds: TimeInterval, maxSeconds: TimeInterval) -> [Float]? {
        recorder.prefixSamples(preRollSeconds: preRollSeconds, maxSeconds: maxSeconds)
    }

    func peekUtteranceSamples(preRollSeconds: TimeInterval) -> [Float]? {
        audioSink?.forgetWords()
        wasRead = true
        return recorder.peekUtterance(preRollSeconds: preRollSeconds)
    }

    // MARK: - Private

    private func ensureReservation() {
        guard reservationToken == nil else { return }
        reservationToken = voiceModel.reserveParakeetForStandby()
    }

    private func handleActivity() {
        engine.handleAudioActivity()
    }

    nonisolated private static func activityHandler(for session: StandbySession) -> @Sendable () -> Void {
        { [weak session] in
            MainActor.assumeIsolated { session?.handleActivity() }
        }
    }
}

@MainActor
private final class StandbyAudioBridge: StandbyAudioControlling {
    weak var owner: StandbySession?

    var audioSnapshot: StandbyAudioSnapshot {
        owner?.audioSnapshot ?? StandbyAudioSnapshot()
    }

    func setCaptureMode(_ mode: StandbyCaptureMode) {
        owner?.setCaptureMode(mode)
    }

    func clearSamples() {
        owner?.clearSamples()
    }

    func prefixSamples(preRollSeconds: TimeInterval, maxSeconds: TimeInterval) -> [Float]? {
        owner?.prefixSamples(preRollSeconds: preRollSeconds, maxSeconds: maxSeconds)
    }

    func peekUtteranceSamples(preRollSeconds: TimeInterval) -> [Float]? {
        owner?.peekUtteranceSamples(preRollSeconds: preRollSeconds)
    }
}
