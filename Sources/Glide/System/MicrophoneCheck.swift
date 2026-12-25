import AVFoundation
import Foundation
import GlideCore

/// A six-second, local-only diagnostic. It has no reference to the executor or the live recognizer.
@MainActor
final class MicrophoneCheck: ObservableObject {
    static let shared = MicrophoneCheck()
    enum Phase { case idle, starting, recording, decoding }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var level: Float = 0
    @Published private(set) var message = ""
    /// Called before acquiring audio hardware so the microphone arbiter preempts standby.
    /// Returns a release closure invoked once capture ends (or nil when no arbiter is attached).
    var onClaimMicrophone: (@MainActor () -> (@MainActor () -> Void))?
    private var engine: AVAudioEngine?
    private var recorder: UtteranceRecorder?
    private var releaseMicrophone: (@MainActor () -> Void)?
    private var work: Task<Void, Never>?
    private var generation = 0
    private var peak: Float = 0

    func start(settings: AppSettings, model: VoiceModelStore) {
        guard phase == .idle, !model.capturing else { return }
        cancel()
        let token = generation
        phase = .starting
        releaseMicrophone = onClaimMicrophone?()
        work = Task {
            let status = await SystemAuthorization.requestMicrophone()
            guard token == generation, !model.capturing else {
                if token == generation { releaseClaim() }
                return
            }
            guard status == .authorized else {
                releaseClaim()
                message = L10n.tr("mic_check.denied")
                phase = .idle
                return
            }
            do {
                HeldMicrophone.queue.sync {} // Wait for any closing standby/PTT hardware before opening.
                let audio = UtteranceRecorder()
                let sink = SpeechAudioSink(recorder: audio, levelHandler: Self.meter(self, token: token))
                let input = try SpeechListener.openInput(uid: settings.voiceInputDeviceUID, sink: sink)
                engine = input
                recorder = audio
                let deviceID = input.inputNode.auAudioUnit.deviceID
                let name = AudioInputDevices.availableInputDevices().first { $0.deviceID == deviceID }?.name
                message = L10n.format("mic_check.prompt", name ?? L10n.tr("mic_check.fallback_name"))
                phase = .recording
                try await Task.sleep(for: .seconds(6))
                if generation == token { finish(settings: settings, model: model) }
            } catch {
                guard token == generation else { return }
                cancel()
                message = error.localizedDescription
            }
        }
    }

    private nonisolated static func meter(_ owner: MicrophoneCheck, token: Int) -> @Sendable (Float) -> Void {
        { [weak owner] value in
            MainActor.assumeIsolated {
                guard let owner, owner.generation == token, owner.phase == .recording else { return }
                owner.level = value
                owner.peak = max(value, owner.peak)
            }
        }
    }

    func finish(settings: AppSettings, model: VoiceModelStore) {
        guard phase == .recording else { return }
        let audio = recorder?.takeUtterance()
        let detected = peak > 0.06
        cancel()
        guard detected else {
            message = L10n.tr("mic_check.no_signal")
            return
        }
        guard let language = settings.voiceModelLanguage, model.isReady, let audio, !audio.isEmpty else {
            message = L10n.tr("mic_check.works_no_model")
            return
        }
        phase = .decoding
        message = L10n.tr("mic_check.decoding")
        let token = generation
        work = Task {
            let result = await model.transcribe(audio, language: language, timeout: .seconds(5))
            guard token == generation else { return }
            message = Self.summary(result, settings: settings)
            phase = .idle
            work = nil
        }
    }

    static func summary(_ outcome: ModelTranscriptOutcome, settings: AppSettings) -> String {
        guard case let .text(raw) = outcome, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L10n.tr("mic_check.unrecognized")
        }
        return L10n.format("mic_check.summary", raw, settings.commandPreview(for: raw))
    }

    func cancel() {
        generation &+= 1
        work?.cancel()
        work = nil
        if let engine { SpeechListener.closeInput(engine) }
        engine = nil
        recorder = nil
        releaseClaim()
        message = ""
        level = 0
        peak = 0
        phase = .idle
    }

    private func releaseClaim() {
        let release = releaseMicrophone
        releaseMicrophone = nil
        release?()
    }
}
