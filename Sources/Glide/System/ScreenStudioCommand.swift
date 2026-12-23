import Foundation

/// A spoken Screen Studio recording command.
///
/// `parse(_:)` accepts only short, whole utterances from a fixed list of Polish phrases (with the usual
/// speech-to-text variants: no diacritics, punctuation, a trailing "proszę", "w Screen Studio"). A phrase
/// inside a longer sentence, a negated phrase or a quoted phrase never matches, so dictated text that only
/// mentions recording cannot start or stop it. Bare words such as "tak", "stop" or "start" never match.
enum ScreenStudioCommand: Equatable, Sendable, CaseIterable {
    case start
    case pause
    case resume
    case marker
    case finish
    case status
    case openControls

    /// Longest utterance considered at all. Commands are a few words; anything longer is dictation.
    static let maxUtteranceLength = 80

    /// The command spoken in `text`, or nil when `text` is not exactly one of the known phrases.
    static func parse(_ text: String) -> ScreenStudioCommand? {
        guard text.count <= maxUtteranceLength else { return nil }
        // A quoted phrase is being talked about, not said as a command.
        if text.contains(where: { quoteCharacters.contains($0) }) { return nil }

        var words = normalizedWords(text)
        guard !words.isEmpty, words.count <= 8 else { return nil }
        // Negations and quoting words anywhere disqualify the utterance.
        if words.contains(where: { disqualifyingWords.contains($0) }) { return nil }

        // Politeness around the command: "proszę zakończ nagrywanie", "dodaj marker proszę".
        if words.first == "prosze" { words.removeFirst() }
        if words.last == "prosze" { words.removeLast() }
        if words.last == "teraz" { words.removeLast() }
        guard !words.isEmpty else { return nil }

        let phrase = words.joined(separator: " ")
        if let command = phrases[phrase] { return command }

        // "… w Screen Studio" / "Screen Studio, …" around a recording command.
        var trimmed = words
        if trimmed.starts(with: ["screen", "studio"]) { trimmed.removeFirst(2) }
        if trimmed.count >= 3, Array(trimmed.suffix(3)) == ["w", "screen", "studio"] {
            trimmed.removeLast(3)
        } else if trimmed.count >= 2, Array(trimmed.suffix(2)) == ["screen", "studio"] {
            trimmed.removeLast(2)
        }
        guard trimmed.count < words.count, !trimmed.isEmpty else { return nil }
        return phrases[trimmed.joined(separator: " ")]
    }

    // MARK: - Normalization

    private static let quoteCharacters: Set<Character> = [
        "\"", "'", "`", "„", "”", "“", "‟", "«", "»", "‹", "›", "‘", "’", "‚",
    ]

    private static let disqualifyingWords: Set<String> = [
        "nie", "nigdy", "cytat", "cytuje", "cudzyslow", "cudzyslowie", "napisz", "wpisz", "powiedz",
    ]

    private static let foldMap: [Character: Character] = [
        "ą": "a", "ć": "c", "ę": "e", "ł": "l", "ń": "n", "ó": "o", "ś": "s", "ź": "z", "ż": "z",
    ]

    /// Lowercased words without Polish diacritics or punctuation, with the usual STT spellings of
    /// "Screen Studio" mapped to "screen studio".
    static func normalizedWords(_ text: String) -> [String] {
        let lowered = text.lowercased(with: Locale(identifier: "pl_PL"))
        var folded = ""
        folded.reserveCapacity(lowered.count)
        for character in lowered {
            if let replacement = foldMap[character] {
                folded.append(replacement)
            } else if character.isLetter || character.isNumber {
                folded.append(character)
            } else {
                folded.append(" ")
            }
        }
        // Remaining diacritics from other languages (é, ü) fold the same way.
        folded = folded.folding(options: [.diacriticInsensitive], locale: Locale(identifier: "pl_PL"))

        var words: [String] = []
        for word in folded.split(separator: " ") {
            switch word {
            case "screenstudio", "skrinstudio":
                words.append(contentsOf: ["screen", "studio"])
            case "skrin", "skryn", "scrin", "skreen":
                words.append("screen")
            case "studiu", "studia", "studiem":
                words.append("studio")
            default:
                words.append(String(word))
            }
        }
        return words
    }

    // MARK: - Phrases

    /// Exact normalized phrases. Ambiguous "zatrzymaj nagrywanie" (stop/pause) maps to pause: it is the
    /// reversible one, and the spoken feedback says what happened.
    static let phrases: [String: ScreenStudioCommand] = {
        var table: [String: ScreenStudioCommand] = [:]
        func add(_ command: ScreenStudioCommand, _ list: [String]) {
            for phrase in list { table[phrase] = command }
        }
        add(.start, [
            "rozpocznij nagrywanie", "rozpocznij nagrywanie ekranu", "rozpocznij nagranie",
            "zacznij nagrywanie", "zacznij nagrywanie ekranu", "zacznij nagrywac", "zacznij nagranie",
            "wlacz nagrywanie", "wlacz nagrywanie ekranu", "uruchom nagrywanie",
            "start nagrywania", "start nagrywanie", "nagrywaj ekran",
        ])
        add(.pause, [
            "wstrzymaj nagrywanie", "wstrzymaj nagranie", "zatrzymaj nagrywanie",
            "pauza nagrywania", "pauza nagrywanie", "pauzuj nagrywanie", "zapauzuj nagrywanie",
        ])
        add(.resume, [
            "wznow nagrywanie", "wznow nagranie", "wznow nagrywanie ekranu",
            "kontynuuj nagrywanie", "odpauzuj nagrywanie", "wznowienie nagrywania",
        ])
        add(.marker, [
            "dodaj marker", "dodaj markera", "dodaj marker tutaj", "dodaj marker tu", "dodaj marter",
            "postaw marker", "postaw marker tutaj", "wstaw marker",
            "dodaj znacznik", "postaw znacznik", "wstaw znacznik",
        ])
        add(.finish, [
            "zakoncz nagrywanie", "zakoncz nagranie", "zakoncz nagrywanie ekranu",
            "skoncz nagrywanie", "koniec nagrywania", "wylacz nagrywanie",
            "stop nagrywania", "stop nagrywanie",
        ])
        add(.status, [
            "status nagrywania", "stan nagrywania", "jaki jest status nagrywania", "jaki jest stan nagrywania",
            "czy nagrywam", "czy nagrywanie trwa", "status screen studio",
        ])
        add(.openControls, [
            "pokaz panel screen studio", "otworz panel screen studio", "pokaz screen studio",
            "otworz screen studio", "pokaz panel nagrywania", "otworz panel nagrywania",
            "pokaz kontrolki screen studio", "pokaz panel nagrywania screen studio",
        ])
        return table
    }()
}
