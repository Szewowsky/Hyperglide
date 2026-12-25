import Foundation

/// Outcome of checking a transcript for the standby wake phrase ("Hej Hyperglide" / "Hey Hyperglide").
public enum WakePhraseMatch: Equatable, Sendable {
    /// No wake phrase at the beginning of the utterance, or the words after it talk about the app rather than commanding it.
    case none
    /// Only the wake phrase was spoken, with no command following it.
    case wakeOnly
    /// The wake phrase followed by the command text, trimmed of leading separators and preserving original wording.
    case command(String)
}

/// Pure wake-phrase matching for standby mode (Polish and English).
///
/// The wake phrase must appear at the very start of the utterance: bare "Hyperglide" without a greeting is rejected so
/// talking about the app on a stream or call does not wake it. Immediately following third-person verbs/copulas
/// ("ma", "jest", "to", "był", "działa", "is", "has", ...) also reject the utterance as narration about Hyperglide.
///
/// "Hyperglide" is not in the model's vocabulary, so it comes out spelled a little differently almost every time
/// ("super glida", "hyperlight", "typer glide"). The name is therefore compared by sound (`SoundDistance`) instead of
/// against a list of spellings, and real words that sound close are excluded by name. Limits and exclusions come from
/// the calibration recordings only.
public enum WakePhrase {
    public static let greetings: Set<String> = ["hej", "hey", "hei"]

    /// What the model writes when it loses the start of "Hej" / "Hey". Too common on their own, so the name after
    /// them has to be nearly exact (`exactNameLimit`).
    public static let weakGreetings: Set<String> = ["hy", "heich", "hai", "haj", "hay", "zej", "fej"]

    /// Greetings the model writes together with the start of the name ("Hejfy per glida", "Haife per gli da").
    private static let gluedGreetings = ["hej", "hey", "hei", "hai"]

    /// Full wake-phrase token sequences merged or split unusually on the calibration set only.
    public static let calibratedFullPhrases: [[String]] = [
        ["hejterglide"],
    ]

    /// Spellings further from the name than `nameLimit`, joined together (calibration set only). The last three are
    /// the way a Pole says it ("hajperglajd"), after the greeting.
    static let calibratedNames: Set<String> = ["hypeoflight", "highcouldglide", "hejpergla", "hejperglajek", "hejperglajekt"]

    /// Real words and phrases that sound close to "Hyperglide", as the start of the words joined together. They never
    /// wake standby and are never worth a second look.
    public static let soundAlikes: [String] = [
        "hyperlink", "hiperlink", "hyperlacz", "hiperlacz",
        "hyperloop", "hiperloop", "hyperlop", "hiperlop",
        "hyperlane", "hyperlapse", "hyperlike", "hyperlist",
        "hyperdriv", "hiperdriv", "hyperslid", "hyperrid",
        "hyperglyc", "hyperglic", "hyperglik", "hiperglik", "hypoglyc", "hipoglik", "hypergol",
        "hyperclip", "hyperklip", "hiperklip",
        "superglu", "superglad", "superglin", "superklej", "superklip", "superclip",
        "superlight", "superlite", "superblight", "superslid",
    ]

    /// Largest `SoundDistance` at which the words after "Hej" / "Hey" are the name.
    static let nameLimit = 1.5
    /// The same after a weak greeting.
    static let exactNameLimit = 0.5
    /// Up to here the name was probably said but not heard well: worth reading once more from another window.
    static let almostLimit = 2.8

    /// Short, explicit list of words immediately after the wake phrase that indicate talking *about* Hyperglide
    /// rather than issuing a command ("Hej, Hyperglide ma nową wersję", "Hey, Hyperglide is fast").
    /// Imperative or refusal words ("nie", "stop", "anuluj", "no", "cancel", "otwórz", "open", "can", "możesz")
    /// must never be placed here.
    public static let narrativeFollowingWords: Set<String> = [
        // Polish third-person copulas and descriptive verbs (both proper and diacritic-folded forms)
        "ma", "maja", "mial", "miala", "mialo",
        "jest", "sa", "to", "byl", "byla", "bylo", "bedzie",
        "dziala", "robi", "obsluguje", "wspiera", "kosztuje", "wyglada", "sie", "potrafi", "umie",
        // English third-person copulas and descriptive verbs
        "is", "isn't", "has", "hasn't", "had",
        "was", "wasn't", "were",
        "works", "worked", "does", "doesn't",
        "looks", "runs", "supports", "uses", "costs", "seems", "means",
        "will", "won't", "crashed",
        "and",
    ]

    /// Words that let a narrative word stand one place later: "nie działa", "mi się podoba". "To" does not count there:
    /// "nie, to źle" is a refusal.
    private static let narrativeLeadIns: Set<String> = ["nie", "mi"]

    /// Parts of the app that follow its name when the model drops the possessive: "Hyperglide's settings window looks
    /// clean" comes out as "Hyperglide settings window looks clean". With a narrative word soon after they are narration.
    private static let appParts: Set<String> = ["settings", "window", "menu", "icon", "new", "latest"]
    /// "Hyperglide can do that" talks about the app; "Hyperglide, can you ..." asks it.
    private static let askedAfterCan: Set<String> = ["you", "we", "i", "u"]

    /// True when `word` immediately following the wake phrase marks narration about the app rather than a command.
    public static func isNarrativeFollowingWord(_ word: String) -> Bool {
        let normalized = normalizeToken(word)
        guard !normalized.isEmpty else { return false }
        return narrativeFollowingWords.contains(normalized)
    }

    /// Checks whether `transcript` begins with "Hej/Hey Hyperglide" and separates any trailing command.
    /// - Parameter isCutOff: The audio stops in the middle of the sentence, so its last word may be half of another one
    ///   ("głoś..." reads as "było") and does not make it narration. The whole utterance is checked again anyway.
    public static func match(_ transcript: String, isCutOff: Bool = false) -> WakePhraseMatch {
        let tokens = tokenize(transcript)
        guard let matchedCount = matchedWakeTokenCount(in: tokens) else { return .none }

        let rest = trimLeadingSeparators(transcript[tokens[matchedCount - 1].range.upperBound...])
        let following = tokens[matchedCount...]
        guard !rest.isEmpty, !following.isEmpty else { return .wakeOnly }
        let trusted = isCutOff ? following.dropLast() : following
        return isNarrative(trusted, in: transcript) ? .none : .command(rest)
    }

    /// True when `transcript` starts like the wake phrase without being it: a greeting and something close to the name.
    /// It never wakes standby, it only says that the same audio is worth reading once more.
    /// - Parameter wasHeard: An earlier reading of the same audio had the whole phrase, so a greeting followed by any
    ///   garbled name counts, and so does the name with its greeting lost. Narration and real words never do.
    public static func isAlmost(_ transcript: String, wasHeard: Bool = false) -> Bool {
        let tokens = tokenize(transcript)
        guard matchedWakeTokenCount(in: tokens) == nil, let first = tokens.first?.normalized else { return false }
        let hasGreeting = greetings.contains(first) || gluedGreetings.contains(where: first.hasPrefix)
        guard let name = hasGreeting ? closestName(in: tokens) : name(in: tokens, from: 0, prefix: ""),
              !isNarrative(tokens[name.end...], in: transcript) else { return false }
        if hasGreeting { return wasHeard || name.distance <= almostLimit }
        return wasHeard && name.distance <= exactNameLimit
    }

    // MARK: - Helpers

    private struct Token {
        let normalized: String
        let range: Range<String.Index>
    }

    /// A stretch of words read as the name: how far it sounds from it and the index of the word after it.
    private struct Name {
        let distance: Double
        let end: Int
    }

    private static func matchedWakeTokenCount(in tokens: [Token]) -> Int? {
        for phrase in calibratedFullPhrases where tokens.count >= phrase.count {
            if zip(tokens, phrase).allSatisfy({ $0.normalized == $1 }) { return phrase.count }
        }
        guard let first = tokens.first else { return nil }
        if let name = closestName(in: tokens), name.distance <= nameLimit { return name.end }
        if weakGreetings.contains(first.normalized), let name = name(in: tokens, from: 1, prefix: ""),
           name.distance <= exactNameLimit {
            return name.end
        }
        return nil
    }

    /// The words after "Hej" / "Hey" that sound most like the name, or nil without a greeting or with a real word there.
    private static func closestName(in tokens: [Token]) -> Name? {
        guard let first = tokens.first?.normalized else { return nil }
        guard greetings.contains(first) else {
            guard let greeting = gluedGreetings.first(where: { first.hasPrefix($0) && first.count > $0.count }) else {
                return nil
            }
            return name(in: tokens, from: 1, prefix: String(first.dropFirst(greeting.count)))
        }
        let direct = name(in: tokens, from: 1, prefix: "")
        // "Hey, hey Hyperglide", "Hey, he hyperglide": the greeting is sometimes written twice.
        guard tokens.count > 2, greetings.contains(tokens[1].normalized) || ["he", "h"].contains(tokens[1].normalized),
              let repeated = name(in: tokens, from: 2, prefix: "") else { return direct }
        guard let direct else { return repeated }
        return repeated.distance < direct.distance ? repeated : direct
    }

    /// Joins `prefix` and up to three words from `start`. The first length close enough to be the name wins, so that it
    /// takes no word of the command ("hyperglay, co jest" is not "hyperglayco"); without one, the closest is returned.
    private static func name(in tokens: [Token], from start: Int, prefix: String) -> Name? {
        var best: Name?
        var joined = prefix
        for end in start...(start + 3) {
            if end > start {
                guard end <= tokens.count else { break }
                joined += tokens[end - 1].normalized
            }
            guard !joined.isEmpty else { continue }
            if soundAlikes.contains(where: joined.hasPrefix) { return nil }
            // "Hyperglide's new release": the app is being talked about.
            if joined.hasSuffix("'s") { continue }
            let distance = calibratedNames.contains(joined) ? 0 : SoundDistance.toName(joined)
            if distance < (best?.distance ?? .infinity) { best = Name(distance: distance, end: end) }
            if distance <= nameLimit { return best }
        }
        return best
    }

    private static func isNarrative(_ following: ArraySlice<Token>, in transcript: String) -> Bool {
        guard let first = following.first else { return false }
        if narrativeFollowingWords.contains(first.normalized) { return true }
        guard let second = following.dropFirst().first else { return false }
        if first.normalized == "can" { return !askedAfterCan.contains(second.normalized) }
        if appParts.contains(first.normalized) {
            return following.dropFirst().prefix(3).contains {
                $0.normalized != "to" && $0.normalized != "and" && narrativeFollowingWords.contains($0.normalized)
            }
        }
        guard narrativeLeadIns.contains(first.normalized),
              second.normalized != "to", narrativeFollowingWords.contains(second.normalized) else { return false }
        return transcript[first.range.upperBound..<second.range.lowerBound].allSatisfy(\.isWhitespace)
    }

    /// Splits text into word tokens while retaining each token's exact slice in `text`.
    /// Internal apostrophes are preserved so possessives/contractions ("Hyperglide's", "isn't") stay distinct.
    private static func tokenize(_ text: String) -> [Token] {
        var result: [Token] = []
        var tokenStart: String.Index?
        var index = text.startIndex

        func flush(end: String.Index) {
            guard let start = tokenStart else { return }
            tokenStart = nil
            var sliceStart = start
            var sliceEnd = end
            while sliceStart < sliceEnd && isApostrophe(text[sliceStart]) {
                sliceStart = text.index(after: sliceStart)
            }
            while sliceEnd > sliceStart && isApostrophe(text[text.index(before: sliceEnd)]) {
                sliceEnd = text.index(before: sliceEnd)
            }
            guard sliceStart < sliceEnd else { return }
            let normalized = normalizeToken(String(text[sliceStart..<sliceEnd]))
            if !normalized.isEmpty {
                result.append(Token(normalized: normalized, range: sliceStart..<sliceEnd))
            }
        }

        while index < text.endIndex {
            let ch = text[index]
            if isWordCharacter(ch) {
                if tokenStart == nil { tokenStart = index }
            } else {
                flush(end: index)
            }
            index = text.index(after: index)
        }
        flush(end: text.endIndex)
        return result
    }

    private static func isApostrophe(_ ch: Character) -> Bool {
        ch == "'" || ch == "\u{2019}"
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        if isApostrophe(ch) { return true }
        return ch.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    static func normalizeToken(_ token: String) -> String {
        let unified = token
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        return unified
            .replacingOccurrences(of: "ł", with: "l")
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "pl_PL"))
    }

    private static func trimLeadingSeparators(_ substring: Substring) -> String {
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ",.:;!?-–—"))
        var start = substring.startIndex
        while start < substring.endIndex {
            let scalars = substring[start].unicodeScalars
            if scalars.allSatisfy({ separators.contains($0) }) {
                start = substring.index(after: start)
            } else {
                break
            }
        }
        return String(substring[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// How far a heard word sounds from "Hyperglide": an edit distance over a rough phonetic spelling, in which sounds the
/// model mixes up (h/s/f/t, p/f/b, d/t/z/w, y/i/ay) cost little and everything else costs a whole letter.
enum SoundDistance {
    private static let name = Array("hiperglid")
    /// Diphthongs and letters written differently for the same sound, in the order they are replaced.
    private static let spellings: [(String, String)] = [
        ("'", ""), ("igh", "i"), ("ph", "f"), ("ck", "k"),
        ("ai", "i"), ("aj", "i"), ("ay", "i"), ("ei", "i"), ("ej", "i"), ("ey", "i"), ("y", "i"), ("w", "v"),
    ]
    private static let insertion = 0.8

    /// 0 for "hyperglide" and its Polish endings ("hyperglida", "hyperglidę"); about 1 per clearly different sound.
    /// `word`: lowercase, without diacritics or spaces.
    static func toName(_ word: String) -> Double {
        let letters = spelledBySound(word)
        return min(distance(of: letters), distance(of: withoutEnding(letters)))
    }

    private static func distance(of heard: [Character]) -> Double {
        var previous = [0.0]
        for sound in name { previous.append(previous[previous.count - 1] + omission(of: sound)) }
        for letter in heard {
            var row = [previous[0] + 1]
            for (index, sound) in name.enumerated() {
                row.append(min(previous[index] + replacement(of: sound, by: letter, at: index),
                               previous[index + 1] + insertion,
                               row[index] + omission(of: sound)))
            }
            previous = row
        }
        return previous[name.count]
    }

    private static func spelledBySound(_ word: String) -> [Character] {
        var text = word
        for (written, sound) in spellings { text = text.replacingOccurrences(of: written, with: sound) }
        return text.reduce(into: []) { letters, letter in
            if letters.last != letter { letters.append(letter) }
        }
    }

    /// The name has a silent "e" in English and changing endings in Polish: vowels after its last consonant say nothing.
    private static func withoutEnding(_ letters: [Character]) -> [Character] {
        var stem = letters
        while let last = stem.last, "aeiou".contains(last) { stem.removeLast() }
        guard let last = stem.last, "dtzscvbl".contains(last) else { return letters }
        return stem
    }

    /// "H" and "g" are weak and many accents do not pronounce "r" before a consonant.
    private static func omission(of sound: Character) -> Double {
        switch sound {
        case "g", "r": 0.5
        case "h": 0.6
        case "l": 2
        default: 1
        }
    }

    /// The "l" and the vowel after it carry the name: with other sounds there it is another word ("hyper video",
    /// "super glue", "super glad").
    private static func replacement(of sound: Character, by letter: Character, at index: Int) -> Double {
        if sound == letter { return 0 }
        if sound == "i", index > 1 { return letter == "e" ? 0.4 : 1.2 }
        switch (sound, letter) {
        case ("d", "t"): return 0.2
        case ("p", "f"), ("p", "b"), ("p", "v"), ("h", "f"): return 0.3
        case ("d", "z"), ("d", "s"), ("d", "c"), ("g", "k"), ("g", "b"), ("i", "e"), ("i", "u"),
             ("e", "o"), ("e", "a"), ("e", "i"): return 0.4
        case ("d", "v"), ("d", "b"), ("h", "s"), ("h", "c"), ("h", "t"): return 0.5
        case ("g", "d"), ("g", "t"), ("r", "d"): return 0.6
        case ("l", _): return 2
        default: return 1
        }
    }
}

/// Pads short audio slices with silence so FluidAudio's minimum-length guard (0.3 s) never rejects brief
/// utterances like "nie" or "stop", and caps prefix slices strictly below FluidAudio's 2.0 s empty-decode retry loop.
public enum StandbyAudioPadding {
    public static let sampleRate = 16_000
    /// Target minimum length after padding (0.5 s = 8,000 samples, safely above FluidAudio's 0.3 s minimum).
    public static let minimumPaddedSeconds: Double = 0.5
    /// Small leading silence prepended to very short slices so initial consonants ("n" in "nie") are not clipped.
    public static let shortLeadingSilenceSamples = 1_600 // 0.1 s
    /// FluidAudio triggers a 5x empty-decode retry ladder starting at 2.0 s; prefix slices stay strictly below it.
    public static let fluidAudioRetryThresholdSeconds: Double = 2.0

    public static var minimumPaddedSamples: Int {
        Int(minimumPaddedSeconds * Double(sampleRate))
    }

    /// Returns `samples` padded with silence to at least `minimumSamples` when non-empty and shorter.
    public static func padIfNeeded(_ samples: [Float], minimumSamples: Int = minimumPaddedSamples) -> [Float] {
        guard !samples.isEmpty, samples.count < minimumSamples else { return samples }
        let leading = min(shortLeadingSilenceSamples, max(0, (minimumSamples - samples.count) / 2))
        let trailing = minimumSamples - samples.count - leading
        var padded = [Float]()
        padded.reserveCapacity(minimumSamples)
        if leading > 0 { padded.append(contentsOf: repeatElement(Float(0), count: leading)) }
        padded.append(contentsOf: samples)
        if trailing > 0 { padded.append(contentsOf: repeatElement(Float(0), count: trailing)) }
        return padded
    }

    /// Caps a prefix slice to `maxSeconds` (clamped strictly below 2.0 s) and pads short slices if needed.
    public static func preparePrefix(_ samples: [Float], maxSeconds: Double = 1.8) -> [Float] {
        let safeMax = min(maxSeconds, fluidAudioRetryThresholdSeconds - 0.05)
        let cap = max(minimumPaddedSamples, Int((safeMax * Double(sampleRate)).rounded(.down)))
        let clipped = samples.count > cap ? Array(samples.prefix(cap)) : samples
        return padIfNeeded(clipped)
    }
}
