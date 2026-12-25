import Foundation

/// Externally visible phase of the standby engine (used by UI and microphone coordination in later tickets).
public enum StandbyPhase: Equatable, Sendable {
    case off
    /// Waiting in silence or checking a speech prefix for the wake phrase ("Czuwam").
    case watching
    /// Wake phrase matched; listening for the rest of the command or waiting up to 8 s after wake-only ("Słucham").
    case listeningCommand
}

/// Events emitted by `StandbyEngine`.
public enum StandbyEvent: Equatable, Sendable {
    case phaseChanged(StandbyPhase)
    /// Only the wake phrase was spoken ("Hej Hyperglide"); waiting up to 8 s for the command.
    case wakeOnlyDetected
    /// Complete command ready for downstream routing.
    case command(String)
    /// Command exceeded 30 s and was dropped.
    case tooLong
    /// 8 s elapsed after wake-only with no command.
    case followUpTimedOut
}

/// Controls how much work the audio tap performs in each standby sub-state.
public enum StandbyCaptureMode: Equatable, Sendable {
    /// Standby is off: drop all incoming buffers without recording, pre-rolling, resampling, or notifying.
    case off
    /// Measure level only and keep a 0.5 s raw pre-roll ring; resampling and 20 Hz UI updates are off.
    /// When `notifyActivity` is true (during the 8 s follow-up window), silent buffers still notify the engine
    /// so audio-time deadlines advance deterministically without running the resampler.
    case silent(notifyActivity: Bool)
    /// Resample and buffer audio into the 35 s utterance recorder.
    case capturing(emitLevels: Bool)
    /// Non-wake speech is still talking: measure level only (no resampling, no 20 Hz UI updates) until >= 0.5 s of silence.
    case draining
}

/// Point-in-time view of the audio stream driven by `SpeechAudioSink` and `UtteranceRecorder`.
public struct StandbyAudioSnapshot: Equatable, Sendable {
    /// Cumulative audio duration received on the open stream (audio-counted, independent of wall clock).
    public var streamSeconds: TimeInterval
    /// Count of 50 ms windows classified as speech since the stream opened.
    public var voicedWindows: Int
    /// Cumulative speech duration since the stream opened.
    public var voicedSeconds: TimeInterval
    /// Trailing quiet audio since the last voiced window (`.infinity` before any voice).
    public var silenceSeconds: TimeInterval
    /// Audio duration recorded in the current utterance since its first voiced sample (nil when none).
    public var secondsSinceFirstVoice: TimeInterval?
    /// Total duration currently buffered in the utterance recorder.
    public var utteranceSeconds: TimeInterval

    public init(streamSeconds: TimeInterval = 0,
                voicedWindows: Int = 0,
                voicedSeconds: TimeInterval = 0,
                silenceSeconds: TimeInterval = .infinity,
                secondsSinceFirstVoice: TimeInterval? = nil,
                utteranceSeconds: TimeInterval = 0) {
        self.streamSeconds = streamSeconds
        self.voicedWindows = voicedWindows
        self.voicedSeconds = voicedSeconds
        self.silenceSeconds = silenceSeconds
        self.secondsSinceFirstVoice = secondsSinceFirstVoice
        self.utteranceSeconds = utteranceSeconds
    }
}

/// Audio buffer and capture-mode control used by `StandbyEngine`.
@MainActor
public protocol StandbyAudioControlling: AnyObject {
    var audioSnapshot: StandbyAudioSnapshot { get }
    func setCaptureMode(_ mode: StandbyCaptureMode)
    /// Zeroes all stored audio samples (both the 35 s ring and the 0.5 s pre-roll) while keeping the open stream alive.
    func clearSamples()
    /// Returns the prefix slice starting up to `preRollSeconds` before `firstVoice`, capped at `maxSeconds` (< 2.0 s).
    func prefixSamples(preRollSeconds: TimeInterval, maxSeconds: TimeInterval) -> [Float]?
    /// Returns the current utterance audio (up to 35 s, with `preRollSeconds` before `firstVoice`) without clearing it.
    func peekUtteranceSamples(preRollSeconds: TimeInterval) -> [Float]?
}

/// Dedicated Parakeet transcription lane used by `StandbyEngine` (never Apple Speech, never Cohere).
@MainActor
public protocol StandbyTranscribing: AnyObject {
    func transcribeForStandby(_ samples: [Float], localeIdentifier: String, timeout: Duration) async -> StandbyTranscriptOutcome
}

/// Tunable thresholds of the standby state machine.
public struct StandbyConfig: Equatable, Sendable {
    /// Rolling raw pre-roll kept during silence so initial soft consonants ("H" in "Hej") are not clipped.
    public var preRollSeconds: TimeInterval = 0.5
    /// Speech duration after first detected voice before running the prefix check.
    public var prefixAfterVoiceSeconds: TimeInterval = 1.45
    /// Pre-roll included in the prefix slice; `prefixPreRollSeconds + prefixAfterVoiceSeconds` stays within 1.5...1.8 s.
    public var prefixPreRollSeconds: TimeInterval = 0.30
    /// Pre-roll included in full utterance slices, aligned with `prefixPreRollSeconds` so both decodes start on the same frame.
    public var utterancePreRollSeconds: TimeInterval = 0.30
    /// Audio left out at the start when the same slice is read once more after an almost-heard wake phrase.
    public var rereadSkipSeconds: TimeInterval = 0.15
    /// Hard cap on prefix audio passed to Parakeet (strictly < 2.0 s to avoid FluidAudio's 5x empty-decode retry loop).
    public var maxPrefixSeconds: TimeInterval = 1.8
    /// Shorter voiced bursts (key clicks, thuds) are discarded without invoking the model.
    public var minimumSpeechSeconds: TimeInterval = UtteranceEnd.shortestSpeech
    /// Minimum quiet after a rejected utterance before reading a new prefix.
    public var nonWakeSilenceSeconds: TimeInterval = 0.5
    /// Window to speak a command after saying only the wake phrase.
    public var followUpTimeoutSeconds: TimeInterval = 8.0
    /// Hard limit on command length; longer utterances abort with `.tooLong`.
    public var maxCommandSeconds: TimeInterval = 30.0
    /// Timeout for a single Parakeet decode call.
    public var decodeTimeout: Duration = .seconds(4)
    /// Tolerance for floating-point summation of 50 ms audio windows.
    public var silenceRounding: TimeInterval = 0.001

    public init() {}
}

/// Pure standby state machine (no AppKit, no AVFoundation, injected clock).
///
/// Guarantees:
/// - In silence, only audio level is measured; resampling and 20 Hz UI level updates remain off.
/// - One recognition runs at a time, with no queue.
/// - Prefix checks stay strictly below 2.0 s (1.5-1.8 s) and short utterances are padded past 0.3 s.
/// - One-breath commands transcribe the full utterance and re-verify the wake phrase before emitting.
/// - A reading that almost has the wake phrase (`WakePhrase.isAlmost`) is repeated once, on slightly shorter audio.
///   Only a reading with the whole phrase wakes standby or lets a command through.
/// - Wake-only opens an 8 s follow-up window; utterances over 30 s abort with `.tooLong`.
/// - All recorded samples are zeroed after every utterance, stop, and interruption.
@MainActor
public final class StandbyEngine {
    public typealias Clock = @Sendable () -> TimeInterval
    public typealias Sleeper = @MainActor (TimeInterval) async -> Void

    /// The beginning of an utterance as it was read when it matched the wake phrase.
    private struct HeardPrefix: Equatable {
        let text: String
        /// Speech up to the end of the audio that was read.
        let voicedWindows: Int
    }

    private enum CommandMode: Equatable {
        case oneBreath(HeardPrefix)
        case followUp(startedAt: TimeInterval, startedStreamSeconds: TimeInterval)
    }

    private struct PendingUnfinished: Equatable {
        let text: String
        let voicedWindows: Int
    }

    private enum InternalState: Equatable {
        case off
        case watchingSilent
        case collectingPrefix(voicedBefore: TimeInterval)
        case drainingNonWake
        case capturingCommand(mode: CommandMode, voicedBefore: TimeInterval, pendingUnfinished: PendingUnfinished?)
        case awaitingFollowUp(startedAt: TimeInterval, startedStreamSeconds: TimeInterval)
    }

    public var config: StandbyConfig
    public var onEvent: ((StandbyEvent) -> Void)?
    /// Called at the exact start of a voiced utterance (entering prefix collection or follow-up command capture)
    /// so callers can bind the utterance to whichever confirmation/consent question was open at that moment.
    public var onUtteranceBegan: (() -> Void)?

    public private(set) var phase: StandbyPhase = .off
    /// True while a single Parakeet transcription is currently executing.
    public private(set) var isDecoding = false
    /// Diagnostic counter of Parakeet decode invocations (contains no spoken text).
    public private(set) var decodeCount = 0

    private let audio: StandbyAudioControlling
    private let transcriber: StandbyTranscribing
    private let now: Clock
    private let sleep: Sleeper

    private var state: InternalState = .off
    private var localeIdentifier: String = "pl-PL"
    /// Incremented on stop, interrupt, or abort so late decodes and timers are ignored.
    private var generation: UInt64 = 0
    private var baselineVoicedWindows = 0
    private var baselineVoicedSeconds: TimeInterval = 0
    private var activeDecodeTask: Task<Void, Never>?
    private var followUpTimerTask: Task<Void, Never>?

    public init(audio: StandbyAudioControlling,
                transcriber: StandbyTranscribing,
                config: StandbyConfig = StandbyConfig(),
                now: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
                sleep: @escaping Sleeper = { try? await Task.sleep(for: .seconds($0)) }) {
        self.audio = audio
        self.transcriber = transcriber
        self.config = config
        self.now = now
        self.sleep = sleep
    }

    /// Starts standby watching for `localeIdentifier`. Switches mode first, then zeroes any leftover samples.
    public func start(localeIdentifier: String) {
        self.localeIdentifier = localeIdentifier
        cancelWork()
        syncBaseline(from: audio.audioSnapshot)
        state = .watchingSilent
        audio.setCaptureMode(.silent(notifyActivity: false))
        audio.clearSamples()
        setPhase(.watching)
    }

    /// Stops standby completely, invalidates any in-flight decode, switches sink to `.off`, and zeroes all audio buffers.
    public func stop() {
        cancelWork()
        audio.setCaptureMode(.off)
        audio.clearSamples()
        state = .off
        setPhase(.off)
    }

    /// Resets an in-progress utterance or interruption (e.g. pause/lock/mic handoff): invalidates any
    /// in-flight decode, switches out of capture mode, zeroes all audio buffers, and returns to silent watching
    /// so a fresh wake phrase is required.
    public func interrupt() {
        guard state != .off else { return }
        cancelWork()
        syncBaseline(from: audio.audioSnapshot)
        state = .watchingSilent
        audio.setCaptureMode(.silent(notifyActivity: false))
        audio.clearSamples()
        setPhase(.watching)
    }

    /// Updates the locale used for subsequent decodes (takes effect immediately for new decodes).
    public func setLocaleIdentifier(_ localeIdentifier: String) {
        self.localeIdentifier = localeIdentifier
    }

    /// Called when audio activity updates on the open stream.
    public func handleAudioActivity() {
        evaluateCurrentState()
    }

    /// Called on clock ticks (primarily for deterministic fake-clock tests of the 8 s follow-up window).
    public func tick() {
        evaluateCurrentState()
    }

    /// Awaits any currently running decode task (for deterministic test harnesses).
    public func waitForActiveDecode() async {
        // A reading can start another one.
        while let task = activeDecodeTask { await task.value }
    }

    // MARK: - State transitions

    private func evaluateCurrentState() {
        let snapshot = audio.audioSnapshot
        let rounding = config.silenceRounding

        switch state {
        case .off:
            return

        case .watchingSilent:
            guard snapshot.voicedWindows > baselineVoicedWindows else { return }
            let voicedBefore = baselineVoicedSeconds
            state = .collectingPrefix(voicedBefore: voicedBefore)
            audio.setCaptureMode(.capturing(emitLevels: false))
            onUtteranceBegan?()
            evaluateCurrentState()

        case .collectingPrefix(let voicedBefore):
            guard !isDecoding else { return }
            let utteranceVoiced = max(0, snapshot.voicedSeconds - voicedBefore)

            // Discard brief non-speech spikes (clicks/thuds) once quiet returns without invoking the model.
            if snapshot.silenceSeconds >= config.nonWakeSilenceSeconds - rounding,
               utteranceVoiced < config.minimumSpeechSeconds {
                returnToSilentWatching(snapshot: snapshot)
                return
            }

            let sinceFirst = snapshot.secondsSinceFirstVoice ?? 0
            let prefixWindowFull = sinceFirst >= config.prefixAfterVoiceSeconds - rounding
            let speechFinishedEarly = snapshot.silenceSeconds >= config.nonWakeSilenceSeconds - rounding
            guard utteranceVoiced >= config.minimumSpeechSeconds,
                  prefixWindowFull || speechFinishedEarly else { return }

            guard let rawPrefix = audio.prefixSamples(preRollSeconds: config.prefixPreRollSeconds,
                                                      maxSeconds: config.maxPrefixSeconds),
                  !rawPrefix.isEmpty else {
                if speechFinishedEarly {
                    returnToSilentWatching(snapshot: snapshot)
                }
                return
            }

            let prepared = StandbyAudioPadding.preparePrefix(rawPrefix, maxSeconds: config.maxPrefixSeconds)
            startPrefixDecode(samples: prepared, voicedBefore: voicedBefore, voicedWindows: snapshot.voicedWindows)

        case .drainingNonWake:
            if snapshot.silenceSeconds >= config.nonWakeSilenceSeconds - rounding {
                returnToSilentWatching(snapshot: snapshot)
            }

        case .capturingCommand(let mode, let voicedBefore, let pendingUnfinished):
            let duration = snapshot.secondsSinceFirstVoice ?? snapshot.utteranceSeconds
            if duration > config.maxCommandSeconds {
                abortTooLong(snapshot: snapshot)
                return
            }
            guard !isDecoding else { return }

            if let pending = pendingUnfinished {
                if snapshot.voicedWindows != pending.voicedWindows {
                    // The user resumed speaking after an open ending ("i", "ale", ...); keep capturing.
                    state = .capturingCommand(mode: mode, voicedBefore: voicedBefore, pendingUnfinished: nil)
                } else if snapshot.silenceSeconds >= UtteranceEnd.unfinishedSilence - rounding {
                    // Full unfinished silence passed without new words: commit the decoded text.
                    finishCommand(text: pending.text, mode: mode)
                }
                return
            }

            guard snapshot.silenceSeconds >= UtteranceEnd.silence - rounding else { return }
            let utteranceVoiced = max(0, snapshot.voicedSeconds - voicedBefore)
            guard utteranceVoiced >= config.minimumSpeechSeconds else {
                // Nothing meaningful was spoken (e.g. a brief click/thud).
                // During the 8 s follow-up window, return to waiting with whatever time remains.
                if case .followUp(let startedAt, let startedStreamSeconds) = mode {
                    syncBaseline(from: snapshot)
                    resumeFollowUpIfTimeRemains(
                        startedAt: startedAt,
                        startedStreamSeconds: startedStreamSeconds,
                        snapshot: snapshot
                    )
                    audio.clearSamples()
                } else {
                    returnToSilentWatching(snapshot: snapshot)
                }
                return
            }

            guard let rawUtterance = audio.peekUtteranceSamples(preRollSeconds: config.utterancePreRollSeconds),
                  !rawUtterance.isEmpty else {
                if case .followUp(let startedAt, let startedStreamSeconds) = mode {
                    syncBaseline(from: snapshot)
                    resumeFollowUpIfTimeRemains(
                        startedAt: startedAt,
                        startedStreamSeconds: startedStreamSeconds,
                        snapshot: snapshot
                    )
                    audio.clearSamples()
                } else {
                    returnToSilentWatching(snapshot: snapshot)
                }
                return
            }

            let prepared = StandbyAudioPadding.padIfNeeded(rawUtterance)
            startCommandDecode(samples: prepared, mode: mode, voicedBefore: voicedBefore,
                               voicedWindowsAtDecode: snapshot.voicedWindows)

        case .awaitingFollowUp(let startedAt, let startedStreamSeconds):
            if snapshot.voicedWindows > baselineVoicedWindows {
                followUpTimerTask?.cancel()
                followUpTimerTask = nil
                let voicedBefore = baselineVoicedSeconds
                state = .capturingCommand(
                    mode: .followUp(startedAt: startedAt, startedStreamSeconds: startedStreamSeconds),
                    voicedBefore: voicedBefore,
                    pendingUnfinished: nil
                )
                audio.setCaptureMode(.capturing(emitLevels: true))
                onUtteranceBegan?()
                evaluateCurrentState()
                return
            }

            let elapsedWall = now() - startedAt
            let elapsedStream = snapshot.streamSeconds - startedStreamSeconds
            if elapsedWall >= config.followUpTimeoutSeconds - rounding
                || elapsedStream >= config.followUpTimeoutSeconds - rounding {
                followUpTimerTask?.cancel()
                followUpTimerTask = nil
                returnToSilentWatching(snapshot: snapshot)
                onEvent?(.followUpTimedOut)
            }
        }
    }

    // MARK: - Single-flight decoding

    private func startPrefixDecode(samples: [Float], voicedBefore: TimeInterval, voicedWindows: Int,
                                   isReread: Bool = false) {
        let token = generation
        let locale = localeIdentifier
        let timeout = config.decodeTimeout
        isDecoding = true
        decodeCount += 1

        activeDecodeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.transcriber.transcribeForStandby(samples, localeIdentifier: locale, timeout: timeout)
            guard self.generation == token else { return }
            self.isDecoding = false
            self.activeDecodeTask = nil
            guard case .collectingPrefix = self.state else { return }

            guard case .text(let raw) = outcome else {
                self.rejectNonWake()
                return
            }
            if WakePhrase.match(raw, isCutOff: true) != .none {
                let prefix = HeardPrefix(text: raw, voicedWindows: voicedWindows)
                self.state = .capturingCommand(mode: .oneBreath(prefix), voicedBefore: voicedBefore, pendingUnfinished: nil)
                self.audio.setCaptureMode(.capturing(emitLevels: true))
                self.setPhase(.listeningCommand)
                self.evaluateCurrentState()
            } else if !isReread, WakePhrase.isAlmost(raw) {
                self.startPrefixDecode(samples: self.audioForReread(samples), voicedBefore: voicedBefore,
                                       voicedWindows: voicedWindows, isReread: true)
            } else {
                self.rejectNonWake()
            }
        }
    }

    private func audioForReread(_ samples: [Float]) -> [Float] {
        Array(samples.dropFirst(Int(config.rereadSkipSeconds * Double(StandbyAudioPadding.sampleRate))))
    }

    private func startCommandDecode(samples: [Float], mode: CommandMode, voicedBefore: TimeInterval,
                                    voicedWindowsAtDecode: Int, isReread: Bool = false) {
        let token = generation
        let locale = localeIdentifier
        let timeout = config.decodeTimeout
        let audioSeconds = Double(samples.count) / Double(StandbyAudioPadding.sampleRate)
        isDecoding = true
        decodeCount += 1

        activeDecodeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.transcriber.transcribeForStandby(samples, localeIdentifier: locale, timeout: timeout)
            guard self.generation == token else { return }
            self.isDecoding = false
            self.activeDecodeTask = nil
            guard case .capturingCommand = self.state else { return }

            let snapshot = self.audio.audioSnapshot
            if (snapshot.secondsSinceFirstVoice ?? snapshot.utteranceSeconds) > self.config.maxCommandSeconds {
                self.abortTooLong(snapshot: snapshot)
                return
            }

            // New speech arrived while the model was decoding: discard this partial result and keep capturing.
            if snapshot.voicedWindows != voicedWindowsAtDecode {
                self.evaluateCurrentState()
                return
            }

            guard case .text(let raw) = outcome else {
                self.rejectToWatching(snapshot: snapshot)
                return
            }

            var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if case .oneBreath(let prefix) = mode, WakePhrase.match(trimmed) == .none,
               WakePhrase.isAlmost(trimmed, wasHeard: true) {
                if prefix.voicedWindows == voicedWindowsAtDecode {
                    // Nothing was said after the audio that already matched: this was a second reading of the same words.
                    trimmed = prefix.text.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if !isReread {
                    self.startCommandDecode(samples: self.audioForReread(samples), mode: mode, voicedBefore: voicedBefore,
                                            voicedWindowsAtDecode: voicedWindowsAtDecode, isReread: true)
                    return
                }
            }
            guard !trimmed.isEmpty,
                  FinalTranscriptDecision.implausibility(of: trimmed, apple: "", audioSeconds: audioSeconds) == nil else {
                self.rejectToWatching(snapshot: snapshot)
                return
            }

            let required = UtteranceEnd.required(live: "", decoded: trimmed)
            if required.reason == .conjunction,
               snapshot.silenceSeconds < required.silence - self.config.silenceRounding {
                self.state = .capturingCommand(
                    mode: mode,
                    voicedBefore: voicedBefore,
                    pendingUnfinished: PendingUnfinished(text: trimmed, voicedWindows: voicedWindowsAtDecode)
                )
                return
            }

            self.finishCommand(text: trimmed, mode: mode)
        }
    }

    private func finishCommand(text: String, mode: CommandMode) {
        let snapshot = audio.audioSnapshot
        syncBaseline(from: snapshot)

        switch mode {
        case .oneBreath:
            // Re-verify the wake phrase on the full utterance: a prefix match that turned into narration or mismatch is dropped.
            switch WakePhrase.match(text) {
            case .command(let commandText):
                state = .watchingSilent
                audio.setCaptureMode(.silent(notifyActivity: false))
                audio.clearSamples()
                setPhase(.watching)
                onEvent?(.command(commandText))
            case .wakeOnly:
                enterFollowUp(snapshot: snapshot)
                audio.clearSamples()
                onEvent?(.wakeOnlyDetected)
            case .none:
                enterWatchingOrDraining(snapshot: snapshot)
                audio.clearSamples()
                setPhase(.watching)
            }

        case .followUp:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                enterWatchingOrDraining(snapshot: snapshot)
                audio.clearSamples()
                setPhase(.watching)
                return
            }
            switch WakePhrase.match(trimmed) {
            case .wakeOnly:
                // User repeated only the wake phrase: restart the 8 s window.
                enterFollowUp(snapshot: snapshot)
                audio.clearSamples()
                onEvent?(.wakeOnlyDetected)
            case .command(let stripped):
                state = .watchingSilent
                audio.setCaptureMode(.silent(notifyActivity: false))
                audio.clearSamples()
                setPhase(.watching)
                onEvent?(.command(stripped))
            case .none:
                state = .watchingSilent
                audio.setCaptureMode(.silent(notifyActivity: false))
                audio.clearSamples()
                setPhase(.watching)
                onEvent?(.command(trimmed))
            }
        }
    }

    // MARK: - Helpers

    private func enterFollowUp(snapshot: StandbyAudioSnapshot) {
        followUpTimerTask?.cancel()
        let startedAt = now()
        scheduleFollowUpWait(
            startedAt: startedAt,
            startedStreamSeconds: snapshot.streamSeconds,
            remainingWallSeconds: config.followUpTimeoutSeconds
        )
    }

    private func resumeFollowUpIfTimeRemains(
        startedAt: TimeInterval,
        startedStreamSeconds: TimeInterval,
        snapshot: StandbyAudioSnapshot
    ) {
        let rounding = config.silenceRounding
        let elapsedWall = now() - startedAt
        let elapsedStream = snapshot.streamSeconds - startedStreamSeconds
        if elapsedWall >= config.followUpTimeoutSeconds - rounding
            || elapsedStream >= config.followUpTimeoutSeconds - rounding {
            returnToSilentWatching(snapshot: snapshot)
            onEvent?(.followUpTimedOut)
            return
        }
        let remainingWall = max(0, config.followUpTimeoutSeconds - elapsedWall)
        scheduleFollowUpWait(
            startedAt: startedAt,
            startedStreamSeconds: startedStreamSeconds,
            remainingWallSeconds: remainingWall
        )
    }

    private func scheduleFollowUpWait(
        startedAt: TimeInterval,
        startedStreamSeconds: TimeInterval,
        remainingWallSeconds: TimeInterval
    ) {
        followUpTimerTask?.cancel()
        state = .awaitingFollowUp(startedAt: startedAt, startedStreamSeconds: startedStreamSeconds)
        audio.setCaptureMode(.silent(notifyActivity: true))
        setPhase(.listeningCommand)

        let token = generation
        let sleeper = self.sleep
        followUpTimerTask = Task { @MainActor [weak self] in
            await sleeper(remainingWallSeconds)
            guard let self, self.generation == token else { return }
            self.evaluateCurrentState()
        }
    }

    private func rejectNonWake() {
        let snapshot = audio.audioSnapshot
        enterWatchingOrDraining(snapshot: snapshot)
        audio.clearSamples()
        setPhase(.watching)
    }

    private func rejectToWatching(snapshot: StandbyAudioSnapshot) {
        enterWatchingOrDraining(snapshot: snapshot)
        audio.clearSamples()
        setPhase(.watching)
    }

    private func abortTooLong(snapshot: StandbyAudioSnapshot) {
        cancelWork()
        enterWatchingOrDraining(snapshot: snapshot)
        audio.clearSamples()
        setPhase(.watching)
        onEvent?(.tooLong)
    }

    private func enterWatchingOrDraining(snapshot: StandbyAudioSnapshot) {
        syncBaseline(from: snapshot)
        if snapshot.silenceSeconds >= config.nonWakeSilenceSeconds - config.silenceRounding {
            state = .watchingSilent
            audio.setCaptureMode(.silent(notifyActivity: false))
        } else {
            state = .drainingNonWake
            audio.setCaptureMode(.draining)
        }
    }

    private func returnToSilentWatching(snapshot: StandbyAudioSnapshot) {
        syncBaseline(from: snapshot)
        state = .watchingSilent
        audio.setCaptureMode(.silent(notifyActivity: false))
        audio.clearSamples()
        setPhase(.watching)
    }

    private func syncBaseline(from snapshot: StandbyAudioSnapshot) {
        baselineVoicedWindows = snapshot.voicedWindows
        baselineVoicedSeconds = snapshot.voicedSeconds
    }

    private func cancelWork() {
        generation &+= 1
        activeDecodeTask?.cancel()
        activeDecodeTask = nil
        followUpTimerTask?.cancel()
        followUpTimerTask = nil
        isDecoding = false
    }

    private func setPhase(_ newPhase: StandbyPhase) {
        guard newPhase != phase else { return }
        phase = newPhase
        onEvent?(.phaseChanged(newPhase))
    }
}
