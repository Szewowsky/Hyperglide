import Foundation

// Pure decisions behind voice input: which engine's text is sent, how long to wait for it, which
// languages the on-device model covers, and which stretch of recorded audio an utterance is.
// The engines themselves (Apple's Speech framework, Cohere Transcribe through FluidAudio) live in the app.

/// The legacy "best" value remains the Cohere option for existing installations.
public enum VoiceAccuracy: String, CaseIterable, Identifiable, Sendable {
    /// Cohere Transcribe 2.0 Nano on this Mac rewrites each finished utterance; Apple's text is the fallback.
    case best
    case parakeetV3
    /// Apple's speech recognition only (no model download).
    case appleOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .best: return "Cohere Transcribe 2 Nano"
        case .parakeetV3: return "Parakeet TDT v3"
        case .appleOnly: return "Apple Speech"
        }
    }

    public var downloadSize: String? {
        switch self {
        case .best: return L10n.tr("voice.model.size.best")
        case .parakeetV3: return L10n.tr("voice.model.size.parakeet")
        case .appleOnly: return nil
        }
    }
}

/// The languages of the on-device final-text model, and which one to ask for.
public enum VoiceModelLanguages {
    /// ISO 639-1 codes Cohere Transcribe 2.0 Nano transcribes.
    public static let supported: Set<String> = [
        "en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "ko", "vi",
    ]
    public static let parakeet: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
        "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"
    ]

    /// The model's language for a speech locale identifier ("en-IN", "pt_BR", "zh-Hans-CN",
    /// "en_IN@rg=inzzzz"), or nil when the model doesn't cover it (Apple's text is used then).
    public static func language(forLocaleIdentifier identifier: String, model: VoiceAccuracy = .best) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = trimmed.prefix { $0 != "-" && $0 != "_" && $0 != "@" }.lowercased()
        switch model {
        case .appleOnly: return nil
        case .best: return supported.contains(code) ? code : nil
        case .parakeetV3: return parakeet.contains(code) ? code : nil
        }
    }
}

/// What came of asking the on-device model for an utterance's text.
public enum ModelTranscriptOutcome: Equatable, Sendable {
    case text(String)
    /// Downloading, compiling or warming up.
    case notReady
    /// No answer within `FinalTranscriptDecision.deadline`.
    case timedOut
    /// The utterance's audio is longer than the model's window or partly gone from the buffer.
    case audioUnavailable
    case failed(String)
}

/// Availability of the dedicated Parakeet standby lane, independent of the dictation model (`VoiceAccuracy`).
public enum StandbyModelStatus: Equatable, Sendable {
    case ready
    case notLoaded
    case notDownloaded
    case downloading(Double)
    case preparing
    case unsupportedLanguage(String)
    case failed(String)
}

/// Result of asking the dedicated Parakeet standby lane to transcribe audio.
/// Missing model and unsupported language are explicit outcomes: standby never falls back to another model or Apple Speech.
public enum StandbyTranscriptOutcome: Equatable, Sendable {
    case text(String)
    case modelNotDownloaded
    case modelNotReady
    case unsupportedLanguage(String)
    case timedOut
    case audioUnavailable
    case failed(String)
}

/// Which text an utterance is sent with.
public enum FinalTranscriptSource: Equatable, Sendable {
    case model
    case apple
}

/// Picks the text a finished utterance is sent with: the on-device model's when it answered in time
/// with something plausible, otherwise Apple's.
public enum FinalTranscriptDecision {
    /// Longest wait for the model after the user paused; Apple's text is sent after that.
    public static let deadline: Duration = .milliseconds(800)
    /// More words per second of audio than anyone speaks means the decoder looped.
    static let maxWordsPerSecond = 7.0

    public struct Choice: Equatable, Sendable {
        public let text: String
        public let source: FinalTranscriptSource
        /// Why the model's text wasn't used (nil when it was).
        public let fallbackReason: String?
    }

    /// - Parameters:
    ///   - apple: Apple's text for the utterance (what the user saw while speaking).
    ///   - model: The on-device model's outcome.
    ///   - audioSeconds: Length of the audio the model transcribed.
    public static func choose(apple: String, model: ModelTranscriptOutcome, audioSeconds: Double) -> Choice {
        let appleText = apple.trimmingCharacters(in: .whitespacesAndNewlines)
        switch model {
        case .text(let raw):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let reason = implausibility(of: text, apple: appleText, audioSeconds: audioSeconds) {
                return Choice(text: appleText, source: .apple, fallbackReason: reason)
            }
            return Choice(text: text, source: .model, fallbackReason: nil)
        case .notReady:
            return Choice(text: appleText, source: .apple, fallbackReason: "model not ready")
        case .timedOut:
            return Choice(text: appleText, source: .apple, fallbackReason: "model too slow")
        case .audioUnavailable:
            return Choice(text: appleText, source: .apple, fallbackReason: "audio unavailable")
        case .failed(let message):
            return Choice(text: appleText, source: .apple, fallbackReason: "model failed: \(message)")
        }
    }

    /// Why `text` looks like a decoding failure rather than what was said, or nil when it looks fine.
    public static func implausibility(of text: String, apple: String, audioSeconds: Double) -> String? {
        let words = TranscriptWords.split(text)
        guard !words.isEmpty else { return "empty" }
        if let repeated = longestRepeatRun(words), repeated >= 4 { return "repeated words" }
        if hasRepeatedPhrase(words) { return "repeated phrase" }
        let seconds = max(audioSeconds, 0.5)
        if Double(words.count) / seconds > maxWordsPerSecond { return "too many words for the audio" }
        let appleCount = TranscriptWords.split(apple).count
        if appleCount >= 4, words.count > appleCount * 3 + 4 { return "much longer than Apple's text" }
        // The clean transcript drops fillers and repeats, but never two thirds of a command.
        if appleCount >= 6, words.count * 3 < appleCount { return "much shorter than Apple's text" }
        return nil
    }

    /// The longest run of one word repeated back to back ("no no no no" → 4), nil for no words.
    static func longestRepeatRun(_ words: [String]) -> Int? {
        guard var previous = words.first else { return nil }
        var run = 1
        var longest = 1
        for word in words.dropFirst() {
            run = word == previous ? run + 1 : 1
            longest = max(longest, run)
            previous = word
        }
        return longest
    }

    /// A phrase of 2...6 words repeated three or more times back to back ("I'm sorry. I'm sorry. I'm sorry.").
    static func hasRepeatedPhrase(_ words: [String]) -> Bool {
        for length in 2...6 where words.count >= length * 3 {
            var start = 0
            while start + length * 3 <= words.count {
                let phrase = words[start..<(start + length)]
                var copies = 1
                var next = start + length
                while next + length <= words.count, words[next..<(next + length)] == phrase {
                    copies += 1
                    next += length
                }
                if copies >= 3 { return true }
                start += 1
            }
        }
        return false
    }
}

/// Splits transcripts into comparable words: lowercased, punctuation removed (apostrophes inside
/// words kept), abbreviations with periods joined ("p.m." → "pm").
public enum TranscriptWords {
    public static func split(_ text: String) -> [String] {
        // Hyphens and slashes separate words ("follow-up" → "follow up").
        let spaced = String(text.lowercased().replacingOccurrences(of: "’", with: "'")
            .map { $0 == "-" || $0 == "/" ? " " : $0 })
        return spaced.split(whereSeparator: { $0.isWhitespace }).compactMap { token in
            let kept = String(token.filter { $0.isLetter || $0.isNumber || $0 == "'" })
            let word = kept.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            return word.isEmpty ? nil : word
        }
    }
}

/// Word error rate for comparing engines (`--transcribe-bench`).
public enum WordErrorRate {
    /// Number words spelled out by some engines and written as digits by others.
    private static let numbers: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12",
        "thirteen": "13", "fourteen": "14", "fifteen": "15", "sixteen": "16", "seventeen": "17",
        "eighteen": "18", "nineteen": "19", "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
    ]

    /// Words for scoring: `TranscriptWords.split` with number words as digits.
    public static func normalizedWords(_ text: String) -> [String] {
        TranscriptWords.split(text).map { numbers[$0] ?? $0 }
    }

    /// Substitutions + deletions + insertions turning `reference` into `hypothesis`.
    public static func editDistance(_ reference: [String], _ hypothesis: [String]) -> Int {
        guard !reference.isEmpty else { return hypothesis.count }
        guard !hypothesis.isEmpty else { return reference.count }
        var previous = Array(0...hypothesis.count)
        var current = [Int](repeating: 0, count: hypothesis.count + 1)
        for i in 1...reference.count {
            current[0] = i
            for j in 1...hypothesis.count {
                let substitution = previous[j - 1] + (reference[i - 1] == hypothesis[j - 1] ? 0 : 1)
                let deletion = previous[j] + 1
                let insertion = current[j - 1] + 1
                current[j] = min(substitution, deletion, insertion)
            }
            swap(&previous, &current)
        }
        return previous[hypothesis.count]
    }

    /// Errors and reference length after normalization.
    public static func counts(reference: String, hypothesis: String) -> (errors: Int, words: Int) {
        let ref = normalizedWords(reference)
        let hyp = normalizedWords(hypothesis)
        return (editDistance(ref, hyp), ref.count)
    }

    /// Errors per reference word (0 = perfect; can exceed 1 with many insertions).
    public static func rate(reference: String, hypothesis: String) -> Double {
        let result = counts(reference: reference, hypothesis: hypothesis)
        guard result.words > 0 else { return result.errors == 0 ? 0 : 1 }
        return Double(result.errors) / Double(result.words)
    }
}

/// The most recent stretch of 16 kHz mono audio, kept so a finished utterance can be transcribed again.
/// Positions are absolute sample indices since the recording started. Not thread-safe.
public struct AudioRing: Sendable {
    public let capacity: Int
    /// Samples appended since creation.
    public private(set) var totalWritten: Int64 = 0
    private(set) var storage: [Float]
    /// Where the next sample goes in `storage`.
    private var head = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = [Float](repeating: 0, count: capacity)
    }

    /// The oldest absolute position still held.
    public var oldestAvailable: Int64 { max(0, totalWritten - Int64(capacity)) }

    public mutating func append<C: Collection>(_ samples: C) where C.Element == Float {
        for sample in samples.suffix(capacity) {
            storage[head] = sample
            head = (head + 1) % capacity
        }
        totalWritten += Int64(samples.count)
    }

    /// Erases what was recorded and starts over at position 0, in the same memory.
    public mutating func clear() {
        // Writing starts at index 0, so only this much was ever touched.
        let used = Int(min(totalWritten, Int64(capacity)))
        storage.withUnsafeMutableBufferPointer { $0[..<used].update(repeating: 0) }
        head = 0
        totalWritten = 0
    }

    /// True when any slot in memory holds a non-zero sample.
    public var containsNonZeroSamples: Bool {
        storage.contains { $0 != 0 }
    }

    /// Samples in `range` (absolute positions), or nil if any of it is no longer (or not yet) held.
    public func samples(in range: Range<Int64>) -> [Float]? {
        guard range.lowerBound >= oldestAvailable, range.upperBound <= totalWritten else { return nil }
        let count = Int(range.count)
        guard count > 0 else { return [] }
        // `head` holds absolute position `totalWritten`; walk back from there.
        let back = Int(totalWritten - range.lowerBound)
        var index = ((head - back) % capacity + capacity) % capacity
        var result = [Float]()
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(storage[index])
            index = (index + 1) % capacity
        }
        return result
    }
}

/// Which recorded samples belong to a finished utterance.
public enum UtteranceAudioWindow {
    /// The model's window (Cohere Transcribe takes up to 35 s per call).
    public static let maxSeconds = 35.0
    /// Audio kept before the first sample loud enough to count as speech. Generous: in a noisy room the
    /// level detector can miss the first, softer words (with 0.3 s, "Remind me" was cut from a command
    /// in the 5 dB SNR test set), while silence the model sees costs no time (it always gets a 35 s window).
    public static let preRollSeconds = 2.0

    public enum Selection: Equatable, Sendable {
        case samples(Range<Int64>)
        /// The utterance is longer than the window, or its start is gone from the buffer.
        case unavailable
    }

    /// - Parameters:
    ///   - utteranceStart: Position where this utterance began (the previous commit or the start of listening).
    ///   - firstVoice: Position of the first sample since then that sounded like speech, if any did.
    ///   - end: Current position (the commit).
    ///   - oldestAvailable: The oldest position the buffer still holds.
    public static func select(utteranceStart: Int64, firstVoice: Int64?, end: Int64, oldestAvailable: Int64,
                              sampleRate: Int, preRollSeconds: Double = UtteranceAudioWindow.preRollSeconds) -> Selection {
        let maxSamples = Int64(maxSeconds * Double(sampleRate))
        let preRoll = Int64(preRollSeconds * Double(sampleRate))
        guard end > utteranceStart else { return .unavailable }
        // The earliest sample the model can get: held in the buffer and within one window of the end.
        let earliest = max(utteranceStart, oldestAvailable, end - maxSamples)
        var start = earliest
        if let firstVoice {
            // Silence the user left before speaking is skipped, keeping `preRollSeconds` before the speech.
            start = max(earliest, firstVoice - preRoll)
            // The speech began before what the model can get: it's too long, or already dropped.
            guard firstVoice >= start else { return .unavailable }
        }
        // Without detected speech (quiet speech), the words are at the end, before the pause.
        guard end > start else { return .unavailable }
        return .samples(start..<end)
    }
}

/// State of the on-device voice model, as Settings shows it.
public enum VoiceModelState: Equatable, Sendable {
    case notDownloaded
    /// On disk, loads the first time voice is used.
    case notLoaded
    /// 0...1 of the download.
    case downloading(Double)
    /// Loading and compiling for the Neural Engine (once; can take minutes the first time).
    case preparing
    case ready
    case failed(String)

    public var statusText: String {
        switch self {
        case .notDownloaded: return L10n.tr("voice.model.state.not_downloaded")
        case .notLoaded: return L10n.tr("voice.model.state.not_loaded")
        case .downloading(let fraction):
            let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
            return L10n.format("voice.model.state.downloading", String(percent))
        case .preparing: return L10n.tr("voice.model.state.preparing")
        case .ready: return L10n.tr("voice.model.state.ready")
        case .failed(let message): return message
        }
    }

    public var isBusy: Bool {
        switch self {
        case .downloading, .preparing: return true
        default: return false
        }
    }

    /// FluidAudio's repo download reports the download phase as 0...0.5 (compiling would be the rest).
    public static func downloadFraction(fromRepoProgress fraction: Double) -> Double {
        min(max(fraction / 0.5, 0), 1)
    }
}

/// Runs `operation` and returns its result, or nil if it hasn't finished after `timeout`. The operation is
/// not waited for after the timeout (work that ignores cancellation, like a Core ML prediction, runs on).
/// - Parameter sleep: Waits for the timeout (tests).
public func firstResult<T: Sendable>(within timeout: Duration,
                                     _ operation: @escaping @Sendable () async -> T,
                                     sleep: @escaping @Sendable (Duration) async throws -> Void = {
                                         try await Task.sleep(for: $0)
                                     }) async -> T? {
    let gate = OnceGate<T?>()
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        gate.install(continuation)
        let work = Task {
            let value = await operation()
            gate.resume(with: value)
        }
        Task {
            try? await sleep(timeout)
            if gate.resume(with: nil) { work.cancel() }
        }
    }
}

/// Resumes a continuation exactly once, from whichever side gets there first.
private final class OnceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var pending: T?
    private var done = false

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let pending {
            lock.unlock()
            continuation.resume(returning: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// True if this call delivered the value.
    @discardableResult
    func resume(with value: T) -> Bool {
        lock.lock()
        guard !done else {
            lock.unlock()
            return false
        }
        done = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { pending = value }
        lock.unlock()
        continuation?.resume(returning: value)
        return true
    }
}
