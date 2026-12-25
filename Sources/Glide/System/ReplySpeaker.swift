import AVFoundation
import Combine

/// Abstraction over `AVSpeechSynthesizer` so tests can verify speaking start/finish/cancel
/// callbacks deterministically without touching system audio output.
@MainActor
protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }
    var onDidFinish: ((ObjectIdentifier) -> Void)? { get set }
    var onDidCancel: ((ObjectIdentifier) -> Void)? { get set }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
}

@MainActor
private final class SystemSpeechSynthesizer: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    var onDidFinish: ((ObjectIdentifier) -> Void)?
    var onDidCancel: ((ObjectIdentifier) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }
    var isPaused: Bool { synthesizer.isPaused }

    func speak(_ utterance: AVSpeechUtterance) {
        synthesizer.speak(utterance)
    }

    @discardableResult
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        synthesizer.stopSpeaking(at: boundary)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDidFinish?(id) }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onDidCancel?(id) }
        }
    }
}

/// Reads the agent's replies aloud when "Speak replies" is on.
///
/// Uses the best installed (non-novelty) voice for the voice locale, or the system language
/// when none is set. Honors the user's Spoken Content / VoiceOver voice and rate when an
/// assistive technology is active. Reports start and end of speech (including after `stop()`)
/// so standby keeps the microphone closed while Hyperglide speaks and for 0.5 s afterward.
@MainActor
final class ReplySpeaker {
    private let settings: AppSettings
    private let synthesizer: SpeechSynthesizing
    private var cachedVoice: (language: String, voice: AVSpeechSynthesisVoice?)?
    private var activeUtteranceID: ObjectIdentifier?
    private var subscriptions: Set<AnyCancellable> = []

    /// Called on speaking state transitions (`true` right before speech begins, `false` when it finishes or is stopped).
    var onSpeakingChanged: ((Bool) -> Void)?
    /// True from immediately before `speak(_:)` starts until the active utterance finishes or `stop()` is called.
    private(set) var isSpeakingNow = false

    init(settings: AppSettings, synthesizer: SpeechSynthesizing? = nil) {
        self.settings = settings
        self.synthesizer = synthesizer ?? SystemSpeechSynthesizer()
        self.synthesizer.onDidFinish = { [weak self] id in
            self?.handleUtteranceEnded(id)
        }
        self.synthesizer.onDidCancel = { [weak self] id in
            self?.handleUtteranceEnded(id)
        }

        // Turning the setting off silences a reply that is already playing.
        settings.$speakReplies
            .removeDuplicates()
            .sink { [weak self] enabled in
                if !enabled { self?.stop() }
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cachedVoice = nil }
            .store(in: &subscriptions)
    }

    var isSpeaking: Bool { isSpeakingNow || synthesizer.isSpeaking }

    /// Speaks `text`, cutting off anything still being spoken. Does nothing when replies are muted.
    func speak(_ text: String) {
        guard settings.speakReplies else { return }
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }

        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = voice(for: speechLanguage)
        // A touch quicker than the default: replies are short status lines.
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.1)
        utterance.prefersAssistiveTechnologySettings = true

        // Replace `activeUtteranceID` before stopping any previous utterance so the old utterance's
        // late `didCancel` callback is ignored and standby never sees a false "not speaking" gap.
        activeUtteranceID = ObjectIdentifier(utterance)
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        setSpeaking(true)
        synthesizer.speak(utterance)
    }

    func stop() {
        let wasActive = activeUtteranceID != nil || isSpeakingNow || synthesizer.isSpeaking || synthesizer.isPaused
        activeUtteranceID = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if wasActive {
            setSpeaking(false)
        }
    }

    private func handleUtteranceEnded(_ id: ObjectIdentifier) {
        guard id == activeUtteranceID else { return }
        activeUtteranceID = nil
        setSpeaking(false)
    }

    private func setSpeaking(_ speaking: Bool) {
        guard speaking != isSpeakingNow else { return }
        isSpeakingNow = speaking
        onSpeakingChanged?(speaking)
    }

    // MARK: - Voice selection

    /// BCP-47 language for speech: the voice locale setting, or the system language.
    private var speechLanguage: String {
        let identifier = settings.voiceLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty
            ? AVSpeechSynthesisVoice.currentLanguageCode()
            : identifier.replacingOccurrences(of: "_", with: "-")
    }

    /// The highest-quality installed voice for `language` (exact match first, then the same
    /// base language), skipping novelty and personal voices. Cached per language.
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cachedVoice, cachedVoice.language == language { return cachedVoice.voice }

        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let baseLanguage = Self.baseLanguage(of: language)
        let exact = voices.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
        let candidates = exact.isEmpty ? voices.filter { Self.baseLanguage(of: $0.language) == baseLanguage } : exact
        let best = candidates.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)

        cachedVoice = (language, best)
        return best
    }

    private static func baseLanguage(of identifier: String) -> String {
        (identifier.split(separator: "-").first.map(String.init) ?? identifier).lowercased()
    }
}
