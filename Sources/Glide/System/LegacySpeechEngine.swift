import AVFoundation
import Foundation
import GlideCore
import Speech

/// Live words from `SFSpeechRecognizer`, used before macOS 26 and when SpeechAnalyzer has no model
/// for the language.
///
/// Each `SFSpeechAudioBufferRecognitionRequest` is fed by the listener's audio tap. Recognition
/// tasks are replaced transparently (keeping the words heard so far) when a task ends on its own,
/// fails with a recoverable error, or nears the ~1 minute per-task limit.
///
/// Whether recognition must stay on this Mac is decided once, when the engine is made: required when the recognizer
/// can do it, else left to the recognizer, which may then use Apple's servers. Restarts, a new microphone, rotations,
/// the next utterance and failures never lift the requirement.
@MainActor
final class LegacySpeechEngine: LiveSpeechEngine {
    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private enum Tuning {
        /// Look for a quiet moment to replace the task after this long...
        static let rotationAfter: TimeInterval = 50
        /// ...and replace it regardless after this long (the service caps tasks at about a minute).
        static let forcedRotationAfter: TimeInterval = 57
        /// A task that fails this soon without producing any text counts as a rapid failure.
        static let rapidFailureWindow: TimeInterval = 1.0
        /// After this many rapid failures in a row, give up and report the error.
        static let maxRapidFailures = 4
        /// Speech energy this recent means the user is mid-word.
        static let voiceHoldWindow: TimeInterval = 0.25
    }

    private let recognizer: SFSpeechRecognizer
    private weak var sink: SpeechAudioSink?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    // nonisolated(unsafe) only so `deinit` can cancel it; all other access is on the main actor.
    nonisolated(unsafe) private var task: SFSpeechRecognitionTask?
    private var running = false

    /// Identifies the current recognition task. Bumped whenever a task is replaced or recognition
    /// ends, so late callbacks from abandoned tasks are ignored.
    private var generation = 0
    /// Every request of this engine requires recognition on this Mac. When false, none does and the recognizer may use
    /// Apple's servers. Fixed at creation: no failure lifts the requirement.
    private let onDeviceOnly: Bool
    private var taskStartedAt: TimeInterval = 0
    private var taskHasResult = false
    private var rapidFailures = 0

    /// Words from earlier tasks in this utterance (kept across transparent restarts).
    private var carriedText = ""
    /// The current task's latest transcription.
    private var taskText = ""

    private var rotationTimer: Task<Void, Never>?
    private var restartTimer: Task<Void, Never>?

    /// - Parameter carriedText: Words already heard in this utterance (when taking over from another engine).
    init(recognizer: SFSpeechRecognizer, carriedText: String = "") {
        self.recognizer = recognizer
        self.carriedText = carriedText
        onDeviceOnly = recognizer.supportsOnDeviceRecognition
    }

    deinit {
        // The recognition task would otherwise run on until the service times it out.
        task?.cancel()
    }

    /// The recognizer for the speech locale, else US English; throws if neither is available.
    static func makeRecognizer(locale: Locale) throws -> SFSpeechRecognizer {
        let candidates = [SFSpeechRecognizer(locale: locale), SFSpeechRecognizer(locale: Locale(identifier: "en-US"))]
        if let recognizer = candidates.compactMap({ $0 }).first(where: \.isAvailable) {
            return recognizer
        }
        let language = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
        throw SpeechListenerError.recognizerUnavailable(language: language)
    }

    /// Words of the local commands in the language being recognized. Any language but Polish gets the English ones.
    nonisolated static func contextualStrings(for locale: Locale) -> [String] {
        let names = [Brand.name, "Glide", "T3 Code", "Screen Studio", "Sonnet", "Astra", "effort"]
        guard locale.language.languageCode?.identifier == "pl" else {
            return names + ["Show the Shelf", "Hyperglide Shelf", "from the Shelf", "Paste the latest text entry", "Paste the second entry",
                            "Paste image", "with its caption", "into T3 Code", "reasoning effort"]
        }
        return names + ["Pokaż półkę", "Półka Hyperglide", "Wklej z półki", "Wklej pierwszy tekst", "Wklej drugi wpis",
                        "Wklej screen", "z opisem", "do T3 Code", "effort na high", "effort na medium", "effort na low",
                        "poziom rozumowania"]
    }

    // MARK: - LiveSpeechEngine

    func attach(_ sink: SpeechAudioSink) {
        self.sink = sink
        if running {
            // The audio format may have changed; give recognition a fresh request in the new format.
            carryOverAndRestartTask()
        } else {
            running = true
            beginRecognitionTask()
        }
    }

    func startNextUtterance() {
        carriedText = ""
        taskText = ""
        beginRecognitionTask()
    }

    /// Abandons the utterance: no further audio, and the task is cancelled rather than told the audio ended
    /// (`endAudio`), which would have it finish recognizing what it has, possibly on Apple's servers, for nobody.
    func end() {
        running = false
        generation &+= 1
        rotationTimer?.cancel()
        restartTimer?.cancel()
        rotationTimer = nil
        restartTimer = nil
        sink?.setConsumer(nil)
        task?.cancel()
        request = nil
        task = nil
    }

    // MARK: - Recognition tasks

    /// Replaces the current recognition task with a fresh one fed by the running tap.
    private func beginRecognitionTask() {
        restartTimer?.cancel()
        restartTimer = nil
        rotationTimer?.cancel()
        rotationTimer = nil
        guard running else { return }
        // Apple honours `requiresOnDeviceRecognition` only while the recognizer supports it: checked before every
        // task (start, rotation, retry, next utterance, new microphone), before any audio is pointed at it.
        guard Self.mayBeginTask(onDeviceOnly: onDeviceOnly,
                                supportsOnDevice: recognizer.supportsOnDeviceRecognition) else {
            stopWithoutOnDeviceSupport()
            return
        }

        generation &+= 1
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDeviceOnly
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = Self.contextualStrings(for: recognizer.locale)

        let previousRequest = self.request
        let previousTask = self.task
        // Point the tap at the new request before tearing down the old one so no audio is dropped.
        sink?.setConsumer(Self.consumer(feeding: request))
        self.request = request
        self.task = recognizer.recognitionTask(with: request,
                                               resultHandler: Self.resultHandler(for: self, generation: generation))
        previousRequest?.endAudio()
        previousTask?.cancel()

        taskText = ""
        taskStartedAt = ProcessInfo.processInfo.systemUptime
        taskHasResult = false
        scheduleRotation()
    }

    /// Whether a new task may begin. Recognition that had to stay on this Mac never goes on once the recognizer no
    /// longer supports that: the request's requirement would then be ignored and the audio could reach Apple's servers.
    nonisolated static func mayBeginTask(onDeviceOnly: Bool, supportsOnDevice: Bool) -> Bool {
        !onDeviceOnly || supportsOnDevice
    }

    /// Ends recognition with an error, no new task and no other target: the current task gets no more audio and is
    /// cancelled, not finished (`endAudio`).
    private func stopWithoutOnDeviceSupport() {
        running = false
        generation &+= 1
        sink?.setConsumer(nil)
        task?.cancel()
        request = nil
        task = nil
        let language = Locale.current.localizedString(forIdentifier: recognizer.locale.identifier)
            ?? recognizer.locale.identifier
        onFailure?(SpeechListenerError.recognizerUnavailable(language: language).localizedDescription)
    }

    /// Starts a new task without committing: what was heard so far is kept and prefixed to the
    /// new task's text, so the restart is invisible to the user.
    private func carryOverAndRestartTask() {
        carriedText = utteranceText
        taskText = ""
        beginRecognitionTask()
    }

    private var utteranceText: String {
        if carriedText.isEmpty { return taskText }
        if taskText.isEmpty { return carriedText }
        return carriedText + " " + taskText
    }

    private func handleRecognition(generation: Int, text: String?, isFinal: Bool, failure: SpeechTaskFailure?) {
        guard running, generation == self.generation else { return }
        if let text {
            taskHasResult = true
            rapidFailures = 0
            taskText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            onText?(utteranceText)
            guard running, generation == self.generation else { return } // The callback may have changed things.
        }
        if isFinal {
            carryOverAndRestartTask()
        } else if let failure {
            handleTaskFailure(failure)
        }
    }

    private func handleTaskFailure(_ failure: SpeechTaskFailure) {
        let age = ProcessInfo.processInfo.systemUptime - taskStartedAt
        if !taskHasResult && age < Tuning.rapidFailureWindow {
            rapidFailures += 1
        } else {
            rapidFailures = 0
        }

        guard Self.shouldRestart(after: failure, onDeviceOnly: onDeviceOnly, rapidFailures: rapidFailures,
                                 authorized: SFSpeechRecognizer.authorizationStatus() == .authorized,
                                 recognizerAvailable: recognizer.isAvailable) else {
            onFailure?(L10n.format("speech.error.stopped", failure.message))
            return
        }

        // Recoverable (no speech for a while, a dropped connection, ...): restart, keeping the
        // words heard so far, and back off a little if failures keep coming.
        carriedText = utteranceText
        taskText = ""
        let delay = Double(max(0, rapidFailures - 1)) * 0.25
        guard delay > 0 else {
            beginRecognitionTask()
            return
        }
        sink?.setConsumer(nil)
        restartTimer?.cancel()
        restartTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.beginRecognitionTask()
        }
    }

    /// Whether a failed task is followed by a new one with the same `onDeviceOnly`, keeping the words heard so far;
    /// false ends recognition with the error. When this Mac's model is missing or broken, recognition that must stay
    /// on this Mac ends: it is never retried without that requirement.
    nonisolated static func shouldRestart(after failure: SpeechTaskFailure, onDeviceOnly: Bool, rapidFailures: Int,
                                          authorized: Bool, recognizerAvailable: Bool) -> Bool {
        if failure.isFatal || rapidFailures >= Tuning.maxRapidFailures || !authorized || !recognizerAvailable {
            return false
        }
        return !(onDeviceOnly && failure.isOnDeviceModelProblem)
    }

    // MARK: - Rotation

    /// Replaces the task before the service's per-task limit, preferably while the user is quiet
    /// so no words are cut; forced shortly before the limit.
    private func scheduleRotation() {
        rotationTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.rotationAfter))
            while !Task.isCancelled {
                guard let rotate = self?.shouldRotateTask else { return }
                if rotate {
                    self?.carryOverAndRestartTask()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// A forced rotation can drop the last fraction of a second of audio the old task hadn't
    /// transcribed yet, which is why a quiet moment is preferred.
    private var shouldRotateTask: Bool {
        let age = ProcessInfo.processInfo.systemUptime - taskStartedAt
        let hearingSpeech = sink?.heardVoice(within: Tuning.voiceHoldWindow) ?? false
        return age >= Tuning.forcedRotationAfter || (utteranceText.isEmpty && !hearingSpeech)
    }

    // MARK: - Callback factories
    //
    // Built in nonisolated contexts so the closures don't inherit main-actor isolation: the tap
    // runs on an audio thread, and recognition results arrive on the recognizer's queue.

    nonisolated private static func consumer(feeding request: SFSpeechAudioBufferRecognitionRequest) -> SpeechAudioSink.Consumer {
        nonisolated(unsafe) let request = request
        return { buffer in request.append(buffer) }
    }

    nonisolated private static func resultHandler(
        for engine: LegacySpeechEngine, generation: Int
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak engine] result, error in
            guard let engine else { return }
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { SpeechTaskFailure($0 as NSError) }
            let deliver: @MainActor @Sendable () -> Void = {
                engine.handleRecognition(generation: generation, text: text, isFinal: isFinal, failure: failure)
            }
            // The recognizer's queue is the main queue by default; avoid an extra hop when it is.
            if Thread.isMainThread {
                MainActor.assumeIsolated(deliver)
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated(deliver) }
            }
        }
    }
}

/// A recognition error reduced to plain values that can cross threads.
struct SpeechTaskFailure: Sendable {
    let domain: String
    let code: Int
    let message: String

    init(_ error: NSError) {
        domain = error.domain
        code = error.code
        message = error.localizedDescription
    }

    /// Siri and Dictation are turned off in System Settings; retrying can't help.
    var isFatal: Bool { domain == "kLSRErrorDomain" && code == 201 }

    /// The on-device speech model is missing or failed to load; server recognition may still work.
    var isOnDeviceModelProblem: Bool { domain == "kLSRErrorDomain" && (code == 102 || code == 300) }
}
