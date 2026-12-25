import Foundation
import GlideCore

/// Short, anchored Polish voice commands handled directly by Glide without invoking the AI model. `EnglishCommand` knows
/// the same ones in English.
///
/// Matches exact command phrases (tolerating Polish STT capitalization, punctuation, diacritics,
/// declensions, and common phonetic mishearings like "te trzy kod" / "T trzy Code"), respects
/// negation, avoids mid-sentence matching, and preserves original dictated text for `draftT3`.
enum GlideVoiceCommand: Equatable, Sendable {
    case selectModel(String)
    case effort(String)
    case openT3
    case draftT3(String)
    case note(NoteCommand)
    case clarifyNote, clarifyShelfTransfer
    /// A paste from the Shelf that is cut off or ambiguous: refused with the right phrase, nothing is guessed.
    /// `scope` is nil when the kind of the entry is unknown, `position` when the number is unusable. `newThread` keeps
    /// the destination the user named, so that the hint doesn't send them to the current draft.
    case clarifyShelfPaste(scope: NoteCommand.PositionScope?, position: Int?, newThread: Bool = false)
    /// “Wklej tekst do T3”: the Shelf, the clipboard or literal words. Refused with the ways to say which one.
    case clarifyPasteSource
    case hideBar
    case clearDrawings
    case newConversation
    /// Starts (true) or ends the hands-free conversation.
    case conversation(Bool)
    /// Turns wake-phrase standby on (true) or off (false).
    case standby(Bool)

    /// Parses `text` into a direct Glide voice command, or returns `nil` when the utterance
    /// is free-form, negated, or outside the exact command aliases so the model handles it normally.
    ///
    /// With `tolerant` off only the strict grammar counts: no mishearing is corrected and no incomplete paste is refused
    /// with a hint. The user's own shortcuts are checked against it (`CommandAlias`), so that they win over a guess.
    static func parse(_ text: String, tolerant: Bool = true) -> GlideVoiceCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let result = parseCanonical(trimmed, tolerant: tolerant)
        guard tolerant, !isQuestion(trimmed),
              result == nil || result == .clarifyShelfTransfer,
              let canonical = canonicalizedMisheardT3ShelfCommand(trimmed)
        else { return result }
        return parseCanonical(canonical, tolerant: true) ?? result
    }

    private static func parseCanonical(_ trimmed: String, tolerant: Bool) -> GlideVoiceCommand? {

        let tokens = tokenize(trimmed)
        guard let first = tokens.first, first.range.lowerBound == trimmed.startIndex else { return nil }

        let words = tokens.map(\.normalized)
        // A question (“Okej, wkleić pierwszy tekst?”) orders nothing: only the strict grammar may still match it.
        let tolerant = tolerant && !isQuestion(trimmed)
        // Only the Shelf grammar reads the corrected words. Dictation and notes below keep the user's own.
        let reading: ShelfReading = tolerant
            ? shelfReading(of: tokens, original: trimmed, mishearings: pasteVerbMishearings)
            : (tokens, trimmed)
        if let shelf = parseShelfTransfer(reading, tolerant: tolerant) { return shelf }
        if let draft = parseDraftT3(tokens: tokens, original: trimmed) {
            return .draftT3(draft)
        }
        if tolerant, let incomplete = parseIncompleteShelfPaste(tokens: tokens, original: trimmed) { return incomplete }

        if let note = parseNote(words, tokens: tokens, original: trimmed) { return note }
        if containsNegation(words) {
            return nil
        }

        // Every spoken form of the app's name counts as the one the phrase tables use.
        let named = ProductName.canonicalized(words)
        let phrase = named.joined(separator: " ")

        if hideBarPhrases.contains(phrase) {
            return .hideBar
        }
        if clearDrawingsPhrases.contains(phrase) {
            return .clearDrawings
        }
        if newConversationPhrases.contains(strippedPolitePhrase(named)) {
            return .newConversation
        }
        if let on = conversationPhrases[phrase] {
            return .conversation(on)
        }
        if let on = standbyPhrases[phrase] {
            return .standby(on)
        }
        if let model = parseSelectModel(phrase) {
            return .selectModel(model)
        }
        if let effort = parseEffort(phrase) {
            return .effort(effort)
        }
        if parseOpenT3(phrase) {
            return .openT3
        }
        return nil
    }

    // Keep the user's original punctuation and wording, including "nie" inside the note.
    private static func parseNote(_ words: [String], tokens: [Token], original: String) -> GlideVoiceCommand? {
        guard tokens.first?.range.lowerBound == original.startIndex else { return nil }
        let start = shelfWakePrefixCount(in: words, tokens: tokens, original: original)
        let request = words.dropFirst(start)
        switch strippedPolitePhrase(ProductName.canonicalized(words)) {
        case "pokaz schowek", "otworz schowek z notatkami":
            return .note(.show)
        default: break
        }

        // Match the destination before reading the payload. “Notatki Apple” inside a shelf entry is literal text.
        if let verb = request.first, ["zapisz", "dodaj", "wrzuc", "odloz"].contains(verb) {
            var rest = request.dropFirst()
            if rest.first == "mi" { rest = rest.dropFirst() }
            if let adj = rest.first, ["nowy", "nowa", "nowe"].contains(adj) { rest = rest.dropFirst() }
            if let noun = rest.first, ["wpis", "notatke", "tekst"].contains(noun) { rest = rest.dropFirst() }
            if shelfDestinations.contains(where: { rest.starts(with: $0) }) {
                var destEnd = rest.startIndex + 2
                destEnd += productNameTokenCount(in: words, tokens: tokens, original: original, at: destEnd, stopAtComma: true)
                let text = cleanDraftPayload(original[tokens[destEnd - 1].range.upperBound...])
                guard hasPayloadContent(text) else { return .clarifyNote }
                return .note(.save(.text, text))
            }
        }

        let commands: [([String], ClipNote.Kind)] = [
            (["zapisz", "zaznaczenie"], .selection), (["zapisz", "zaznaczony", "tekst"], .selection),
            (["zapisz", "schowek"], .clipboard), (["zapisz", "ze", "schowka"], .clipboard),
            (["zapisz", "to"], .screen), (["zapisz", "ten", "ekran"], .screen),
            (["zapisz", "zrzut", "ekranu"], .screen), (["zapisz", "screen"], .screen),
            (["zapisz", "ekran"], .screen)
        ]
        for (prefix, kind) in commands where request.starts(with: prefix) {
            var count = start + prefix.count
            let shelf = shelfDestinations.contains(where: { words.dropFirst(count).starts(with: $0) })
            if shelf {
                count += 2
                count += productNameTokenCount(in: words, tokens: tokens, original: original, at: count, stopAtComma: true)
            }
            let tail = original[tokens[count - 1].range.upperBound...]
            if words.count == count { return .note(.save(kind, "")) }
            if words.count >= count + 2, words[count] == "z",
               ["notatka", "notatku", "opisem"].contains(words[count + 1]) {
                count += 2
            } else if !tail.trimmingCharacters(in: .whitespaces).hasPrefix(":") {
                if shelf { return .clarifyNote }
                break
            }
            let payload = cleanDraftPayload(original[tokens[count - 1].range.upperBound...])
            return .note(.save(kind, hasPayloadContent(payload) ? payload : ""))
        }

        // Treat only the address as a destination, never an app name mentioned later in a draft.
        let head = request.prefix(4)
        guard let verb = request.first else { return nil }
        let saveVerbs: Set<String> = ["zapisuj", "zapisz", "dodawaj", "dodaj", "wrzucaj", "wrzuc", "odkladaj", "odloz"]
        if verb == "nie",
           request.prefix(5).contains(where: { shelfTargetWords.contains($0) })
               || (request.dropFirst().first.map({ saveVerbs.contains($0) }) == true
                   && request.prefix(7).contains(where: { shelfTargetWords.contains($0) })) {
            return .clarifyNote
        }
        guard ["zapisz", "dodaj", "pokaz", "otworz", "skopiuj", "notatka", "zrob", "utworz"].contains(verb)
        else { return nil }
        let target = request.dropFirst()
        if target.starts(with: ["notatki", "apple"]) || target.starts(with: ["w", "notatkach", "apple"])
            || target.starts(with: ["do", "notatek", "apple"]) {
            return nil
        }
        if head.contains(where: { ["notatka", "notatke", "notatki", "notatek", "notatkach"].contains($0) || shelfTargetWords.contains($0) }) {
            return .clarifyNote
        }
        return nil
    }

    // MARK: - Tokenization & Normalization

    struct Token {
        let range: Range<String.Index>
        let normalized: String
    }

    /// Splits `text` into normalized word tokens while keeping original `String.Index` ranges
    /// so `draftT3` can slice the dictated payload verbatim. Decimal separators between digits
    /// (e.g. "6.3", "6,3") stay inside one token normalized with `.`.
    static func tokenize(_ text: String) -> [Token] {
        var result: [Token] = []
        var tokenStart: String.Index?
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            let isDecimalSeparator = (ch == "." || ch == ",")
                && tokenStart != nil
                && isDigitBefore(index, in: text)
                && isDigitAfter(index, in: text)

            if isWordCharacter(ch) || isDecimalSeparator {
                if tokenStart == nil {
                    tokenStart = index
                }
            } else if let start = tokenStart {
                let slice = text[start..<index]
                result.append(Token(range: start..<index, normalized: normalizeToken(slice)))
                tokenStart = nil
            }
            index = text.index(after: index)
        }

        if let start = tokenStart {
            let slice = text[start..<text.endIndex]
            result.append(Token(range: start..<text.endIndex, normalized: normalizeToken(slice)))
        }
        return result
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    private static func isDigitBefore(_ index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return false }
        let prev = text[text.index(before: index)]
        return prev.isASCII && prev.isNumber
    }

    private static func isDigitAfter(_ index: String.Index, in text: String) -> Bool {
        let next = text.index(after: index)
        guard next < text.endIndex else { return false }
        let ch = text[next]
        return ch.isASCII && ch.isNumber
    }

    private static func normalizeToken(_ slice: Substring) -> String {
        let folded = String(slice)
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "Ł", with: "l")
            .replacingOccurrences(of: ",", with: ".")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pl_PL"))
        return folded.lowercased()
    }

    private static let negationTokens: Set<String> = [
        "nie", "bez", "anuluj", "odwolaj", "przestan", "zostaw", "niech", "nigdy", "stop"
    ]

    static func containsNegation(_ words: [String]) -> Bool {
        words.contains { negationTokens.contains($0) }
    }

    /// The utterance ends with a question mark, also inside “?!” or before a closing quote.
    private static func isQuestion(_ text: String) -> Bool {
        guard let last = text.lastIndex(where: { isWordCharacter($0) }) else { return false }
        return text[last...].contains { $0 == "?" || $0 == "？" }
    }

    // MARK: - Simple Commands

    static let hideBarPhrases: Set<String> = [
        "ukryj pasek",
        "ukryj pasek hyperglide",
        "schowaj pasek",
        "schowaj pasek hyperglide",
        "zwin pasek",
        "zwin pasek hyperglide",
    ]

    static let clearDrawingsPhrases: Set<String> = [
        "wyczysc adnotacje",
        "wyczysc adnotacje hyperglide",
        "usun adnotacje",
        "usun adnotacje hyperglide",
        "skasuj adnotacje",
        "skasuj adnotacje hyperglide",
        "wyczysc rysunki",
        "wyczysc rysunki hyperglide",
    ]

    static let conversationPhrases: [String: Bool] = {
        var phrases: [String: Bool] = [:]
        for (verb, on) in ["wlacz": true, "rozpocznij": true, "wylacz": false, "zakoncz": false] {
            phrases["\(verb) rozmowe"] = on
            phrases["\(verb) rozmowe z hyperglide"] = on
        }
        return phrases
    }()

    static let standbyPhrases: [String: Bool] = {
        var phrases: [String: Bool] = [:]
        for (verb, on) in ["wlacz": true, "uruchom": true, "wylacz": false, "zakoncz": false] {
            phrases["\(verb) czuwanie"] = on
            phrases["\(verb) czuwanie hyperglide"] = on
            phrases["\(verb) tryb czuwania"] = on
        }
        return phrases
    }()

    private static func strippedPolitePhrase(_ words: [String]) -> String {
        var slice = words[...]
        if slice.count > 1, slice.first == "prosze" { slice = slice.dropFirst() }
        if slice.count > 1, slice.last == "prosze" { slice = slice.dropLast() }
        return slice.joined(separator: " ")
    }

    static let newConversationPhrases: Set<String> = {
        var phrases: Set<String> = []
        let nameSuffixes = ["", " \(ProductName.spoken)", " z \(ProductName.spoken)"]

        for base in ["nowy watek", "nowy wontek", "nowy wotek"] {
            for suffix in nameSuffixes { phrases.insert(base + suffix) }
            for verb in ["otworz", "uruchom", "wlacz", "zacznij", "rozpocznij", "zrob", "utworz", "stworz", "daj"] {
                phrases.insert("\(verb) \(base)")
            }
        }
        phrases.formUnion(["przelacz na nowy watek", "przejdz na nowy watek", "przejdz do nowego watku"])

        for base in ["nowa rozmowa", "nowa rozmowe", "nowa rozmowo"] {
            for suffix in nameSuffixes { phrases.insert(base + suffix) }
        }
        for target in ["nowa rozmowa", "nowa rozmowe"] {
            for verb in ["otworz", "uruchom", "wlacz", "zacznij", "rozpocznij", "zrob"] {
                phrases.insert("\(verb) \(target)")
            }
        }

        for noun in ["historie", "historje", "historia", "historie rozmowy", "historie rozmow",
                     "historie czatu", "historie hyperglide", "historie z hyperglide", "historie paska",
                     "konwersacje", "rozmowe", "watek"] {
            for verb in ["wyczysc", "usun", "skasuj", "zresetuj", "resetuj"] {
                phrases.insert("\(verb) \(noun)")
            }
        }
        phrases.formUnion(["wyczysc historie rozmowy z hyperglide", "wyczysc historie rozmowy hyperglide"])

        for base in ["zacznij od nowa", "zacznijmy od nowa", "zaczynamy od nowa",
                     "zacznij rozmowe od nowa", "zacznij watek od nowa",
                     "zacznij od nowa rozmowe", "zacznij od nowa watek"] {
            for suffix in nameSuffixes { phrases.insert(base + suffix) }
        }

        return phrases
    }()

    // MARK: - Model Selection

    private static let modelVerbPrefixes: [String] = [
        "zmien model na ",
        "zmien model do ",
        "zmien model ",
        "zmien na ",
        "zmien do ",
        "przelacz model na ",
        "przelacz model do ",
        "przelacz sie na ",
        "przelacz na ",
        "przylacz na ",
        "przelacz do ",
        "ustaw model na ",
        "ustaw model ",
        "ustaw na ",
        "wroc do ",
        "wroc na ",
        "wracaj do ",
        "wracaj na ",
        "powrot do ",
        "wlacz model ",
        "wlacz ",
        "uruchom model ",
        "odpal model ",
        "wybierz model ",
        "wybierz ",
        "uzyj modelu ",
        "uzyj ",
    ]

    private static let astraSuffixes: [String] = [
        "",
        " do analizy wideo",
        " do analizy dzwieku",
        " do analizy audio",
        " do analizy obrazu",
        " do analizy wideo i dzwieku",
        " do analizy dzwieku i wideo",
        " do analizy wideo oraz dzwieku",
        " do analizy dzwieku oraz wideo",
        " do analizy wideo dzwieku",
        " do analizy dzwieku wideo",
        " do analizy wideo i audio",
        " do analizy audio i wideo",
        " do analizy wideo audio",
        " pod analize wideo",
        " pod analize dzwieku",
        " pod analize audio",
        " pod analize obrazu",
        " pod analize wideo i dzwieku",
        " pod analize dzwieku i wideo",
        " pod analize wideo oraz dzwieku",
        " pod analize dzwieku oraz wideo",
        " pod analize wideo dzwieku",
        " pod analize dzwieku wideo",
        " pod analize wideo i audio",
        " pod analize audio i wideo",
        " pod analize wideo audio",
    ]

    private static let astra63Bases: [String] = [
        "astra", "astre", "astry", "astro",
        "gpt 6.3 astra", "gpt 6.3 astre", "gpt 6.3 astry",
        "gpt 6 3 astra", "gpt 6 3 astre", "gpt 6 3 astry",
        "gpt6.3 astra", "gpt6.3 astre",
        "6.3 astra", "6.3 astre",
        "astra 6.3", "astre 6.3",
        "codex gpt 6.3 astra", "codex gpt 6.3 astre",
        "codex astra", "codex astre",
    ]

    static let exactModelTargets: [String: String] = {
        var map: [String: String] = [:]

        for base in astra63Bases {
            for suffix in astraSuffixes {
                map[base + suffix] = "codex/gpt-6.3-astra"
            }
        }

        // GPT-6.2 Sol and GPT-6.2 Astra require an explicit 6.2 qualifier.
        for sol in [
            "gpt 6.2 sol", "gpt 6.2 sola", "gpt 6.2 solowi",
            "gpt 6 2 sol", "gpt 6 2 sola",
            "gpt6.2 sol", "gpt6.2 sola",
            "6.2 sol", "6.2 sola",
            "sol 6.2", "sola 6.2",
            "codex gpt 6.2 sol", "codex gpt 6.2 sola",
        ] {
            map[sol] = "codex/gpt-6.2-sol"
        }

        for astra62 in [
            "gpt 6.2 astra", "gpt 6.2 astre", "gpt 6.2 astry",
            "gpt 6 2 astra", "gpt 6 2 astre", "gpt 6 2 astry",
            "gpt6.2 astra", "gpt6.2 astre",
            "6.2 astra", "6.2 astre",
            "astra 6.2", "astre 6.2",
            "codex gpt 6.2 astra", "codex gpt 6.2 astre",
        ] {
            map[astra62] = "codex/gpt-6.2-astra"
        }

        for sonnet in [
            "sonnet", "sonneta", "sonnetem", "sonnetu",
            "sonet", "soneta", "sonetem", "sonetu",
            "claude sonnet", "claude sonneta", "claude sonet", "claude soneta",
        ] {
            map[sonnet] = "sonnet"
        }

        for opus in [
            "opus", "opusa", "opusem", "opusie",
            "claude opus", "claude opusa",
        ] {
            map[opus] = "opus"
        }

        for haiku in [
            "haiku", "hajku",
            "claude haiku", "claude hajku",
        ] {
            map[haiku] = "haiku"
        }

        return map
    }()

    private static func parseSelectModel(_ phrase: String) -> String? {
        for prefix in modelVerbPrefixes where phrase.hasPrefix(prefix) {
            let target = String(phrase.dropFirst(prefix.count))
            if let modelID = exactModelTargets[target] {
                return modelID
            }
        }
        return nil
    }

    // MARK: - Effort

    private static let effortAliases: [String: String] = [
        "low": "low", "niski": "low", "niska": "low", "niskie": "low", "nisko": "low",
        "maly": "low", "mala": "low", "male": "low", "lekki": "low", "minimalny": "low", "minimum": "low", "minimalne": "low",
        "lo": "low", "lou": "low", "love": "low",
        "medium": "medium", "sredni": "medium", "srednia": "medium", "srednie": "medium",
        "sredniej": "medium", "srednio": "medium", "umiarkowany": "medium", "normalny": "medium", "standardowy": "medium",
        "high": "high", "wysoki": "high", "wysoka": "high", "wysokie": "high", "wysoko": "high",
        "duzy": "high", "gleboki": "high", "haj": "high", "hai": "high",
        "hik": "high", "hikch": "high", "hikach": "high", "hitch": "high",
        "xhigh": "xhigh", "x high": "xhigh", "extra high": "xhigh", "ekstra high": "xhigh",
        "bardzo wysoki": "xhigh", "bardzo wysoka": "xhigh", "bardzo wysokie": "xhigh",
        "ekstra wysoki": "xhigh", "ekstra haj": "xhigh", "extra haj": "xhigh",
        "x haj": "xhigh", "iks haj": "xhigh", "iks high": "xhigh",
        "ultra": "ultra", "persistent": "persistent", "ciagly": "persistent",
        "max": "max", "maks": "max", "maksymalny": "max", "maksymalna": "max",
        "maksymalne": "max", "maksimum": "max",
    ]

    private static let effortNouns: Set<String> = [
        "effort", "efort", "eford", "efford", "effortu", "efortu", "wysilek", "wysilku",
        "rozumowanie", "rozumowania", "myslenie", "myslenia", "reasoning"
    ]

    private static func parseEffort(_ phrase: String) -> String? {
        var parts = phrase.split(separator: " ").map(String.init)[...]
        if parts.first == "prosze" { parts = parts.dropFirst() }
        if parts.last == "prosze" { parts = parts.dropLast() }
        if parts.starts(with: ["zmienie", "fort"]) || parts.starts(with: ["zmienie", "fortna"]) {
            // Polish speech recognition sometimes splits “zmień effort” at the wrong syllable.
            parts = parts.dropFirst(2)
        } else {
            if let verb = parts.first, ["ustaw", "zmien", "wlacz", "przelacz", "przylacz", "zwieksz",
                                         "zwiekszy", "zmniejsz", "przestaw", "daj"].contains(verb) {
                parts = parts.dropFirst()
                if parts.first == "mi" || parts.first == "mnie" { parts = parts.dropFirst() }
            }
            if parts.first == "poziom" { parts = parts.dropFirst() }
            if let noun = parts.first, effortNouns.contains(noun) {
                parts = parts.dropFirst()
            } else if let noun = parts.last, effortNouns.contains(noun) {
                parts = parts.dropLast()
                if parts.last == "poziom" { parts = parts.dropLast() }
            } else {
                return nil
            }
        }
        if parts.first == "na" || parts.first == "do" { parts = parts.dropFirst() }
        if parts.first == "poziom" { parts = parts.dropFirst() }
        return effortAliases[parts.joined(separator: " ")]
    }

    /// The local decoder sometimes hears “efekt” (a video effect). Only an explicit effort
    /// request in the live transcript can disambiguate it, never a guess about an unrelated word.
    static func reconciledTranscript(apple: String, final: String) -> String {
        guard apple != final, final.count < 90, apple.count < 90,
              case .effort(let requested) = parse(apple) else { return final }
        var words = tokenize(final).map(\.normalized)
        guard !containsNegation(words), let i = words.firstIndex(of: "efekt") else { return final }
        words[i] = "effort"
        return parseEffort(words.joined(separator: " ")) == requested ? apple : final
    }

    // MARK: - T3 Code Open & Draft

    /// Normalized token sequences representing "T3 Code (Beta)" and common Polish STT forms.
    private static let t3AppTokenSequences: [[String]] = [
        ["t3", "code", "beta"],
        ["t3", "code"],
        ["t3", "kod", "beta"],
        ["t3", "kod"],
        ["t3code", "beta"],
        ["t3code"],
        ["t", "3", "code", "beta"],
        ["t", "3", "code"],
        ["t", "3", "kod", "beta"],
        ["t", "3", "kod"],
        ["t", "trzy", "code", "beta"],
        ["t", "trzy", "code"],
        ["t", "trzy", "kod", "beta"],
        ["t", "trzy", "kod"],
        ["te", "trzy", "code", "beta"],
        ["te", "trzy", "code"],
        ["te", "trzy", "kod", "beta"],
        ["te", "trzy", "kod"],
        ["te", "3", "code", "beta"],
        ["te", "3", "code"],
        ["te", "3", "kod", "beta"],
        ["te", "3", "kod"],
        ["t3", "beta"],
        ["t3"],
    ]

    private static let shelfDestinations: [[String]] = [
        ["na", "polce"], ["na", "polke"], ["do", "polki"],
        ["na", "pulce"], ["na", "pulke"], ["do", "pulki"],
    ]

    private static let shelfTargetWords: Set<String> = [
        "polce", "polke", "polki", "pulce", "pulke", "pulki"
    ]

    private static let shelfOrdinals = [
        "pierwszy", "drugi", "trzeci", "czwarty", "piaty", "szosty", "siodmy", "osmy", "dziewiaty", "dziesiaty",
        "jedenasty", "dwunasty", "trzynasty", "czternasty", "pietnasty", "szesnasty", "siedemnasty",
        "osiemnasty", "dziewietnasty", "dwudziesty"
    ]

    private static let shelfCardinals = [
        "zero", "jeden", "dwa", "trzy", "cztery", "piec", "szesc", "siedem", "osiem", "dziewiec", "dziesiec",
        "jedenascie", "dwanascie", "trzynascie", "czternascie", "pietnascie", "szesnascie", "siedemnascie",
        "osiemnascie", "dziewietnascie", "dwadziescia"
    ]

    private static let shelfCardinalsPattern = "(?:" + shelfCardinals.joined(separator: "|") + ")"
    private static let shelfNewThreadPattern = #"(?:do nowego watku|w nowym watku|w nowy watek)"#
    private static let shelfCurrentThreadPattern = #"(?:do (?:obecnego|biezacego) watku|w (?:obecnym|biezacym) watku)"#
    private static let shelfThreadPattern = "(?:" + shelfNewThreadPattern + "|" + shelfCurrentThreadPattern + ")"
    private static let shelfDestinationPattern = "(?:" + shelfThreadPattern + " (?:w )?t3|(?:do|w) t3(?: " + shelfThreadPattern + ")?)"
    private static let shortPastePrefix = #"^(?:wklej|wstaw) (?:mi )?(?:prosze )?(?:mi )?"#
    private static let shortTransferPrefix = #"^(?:wrzuc|przenies|zalacz|dolacz) (?:mi )?"#
    private static let shelfMoveVerbs: Set<String> = ["wklej", "wstaw", "wrzuc", "przenies", "zalacz", "dolacz"]
    /// What speech recognition makes of “wklej”, besides the split “w klej”.
    private static let pasteVerbMishearings: Set<String> = ["wklei", "wkleic", "wklejaj"]
    /// Words said before a paste command. Longer ones first.
    private static let shelfIntroductions: [[String]] = [["no", "to"], ["no"], ["okej"], ["ok"], ["dobra"]]
    private static let shelfSafeSuffixPattern = #"(?: bez wysylania| (?:ale |i )?(?:nic )?nie wysylaj(?: tego)?)?$"#
    private static let shelfSendVerbPattern = #"\b(?:wyslij|wysylaj|przeslij|przesylaj|opublikuj)\b"#
    private static let shelfT3NamePattern = #"(?:t3code|(?:te|t) ?(?:trzy|3)(?: (?:code|kod))?)(?: beta)?"#
    /// `shelfDestinationPattern` as spoken, before the name of T3 is normalized.
    private static let shelfSpokenDestinationPattern = "(?:" + shelfThreadPattern + " (?:w )?" + shelfT3NamePattern
        + "|(?:do|w) " + shelfT3NamePattern + "(?: " + shelfThreadPattern + ")?)"
    private static let shelfSendObjectPattern = "(?: (?:to|go|ja|teraz|od razu|wiadomosc))*"
    /// A closing “… i wyślij”, “… a następnie od razu to wyślij”, “… i wyślij go do T3”. T3 is the only destination.
    private static let shelfSendSuffixPattern =
        #"(?: (?:i|oraz|po czym|(?:i |a )?(?:potem|nastepnie|pozniej)))?(?: od razu)?(?: (?:to|go|ja))? "#
        + shelfSendVerbPattern + shelfSendObjectPattern + "(?: " + shelfSpokenDestinationPattern + ")?"
        + shelfSendObjectPattern + "(?: prosze)?$"
    private static let shelfExplicitT3DestinationPattern = #"\b((?:do|w) )(?:t3code|t3(?: (?:code|kod))?|t ?(?:trzy|3)(?: (?:code|kod))?|te ?3(?: (?:code|kod))?|te trzy (?:code|kod|beta))(?: beta)?\b"#
    private static let shelfBareTeTrzyDestinationPattern = #"\b((?:do|w) )te trzy(?=$| (?:bez wysylania|(?:ale |i )?(?:nic )?nie wysylaj|(?:razem |wraz )?z (?:jego |tym )?opisem|(?:i|plus) (?:jego )?opis|opis|do nowego watku|w nowym watku|w nowy watek|do (?:obecnego|biezacego) watku|w (?:obecnym|biezacym) watku|i |oraz |a potem |od razu |wyslij|wysylaj|przeslij|przesylaj|opublikuj|screen|skrin|zrzut|obraz|zdjecie|grafike|wpis|tekst|\d))"#
    private static let shelfRequestVerbPattern = #"^(?:nie )?(?:polka|wybierz|zaznacz|skopiuj|kopiuj|wez|pobierz|wklej|wklejaj|przenies|wstaw|wrzuc|zalacz|dolacz|otworz|otwieraj|utworz|wyslij|pokaz|pokazuj|wyswietl|wyswietlaj|usun|skasuj|wyczysc|zamknij|ukryj|schowaj|przeczytaj|odczytaj|edytuj|cofnij|mozesz|czy mozesz) "#
    private static let spokenProductTokenSequences: [[String]] = ProductName.spokenForms
        .map { $0.split(separator: " ").map(String.init) }
        .sorted { $0.count > $1.count }
    private static let polishOrdinalSuffixes: Set<String> = [
        "szy", "sza", "sze", "szego", "wszy", "gi", "ga", "gie", "giego",
        "ci", "cia", "cie", "ciego", "ty", "ta", "te", "tego", "my", "ma", "me", "mego",
        "wy", "wa", "we", "wego",
    ]
    private static let shelfImagePattern = #"\b(?:screen(?:a|shot|shota)?|skrin(?:a)?|zrzut(?: ekranu)?|obraz(?:ek)?|zdjecie|grafike)\b"#
    private static let shelfImageTokenRegex = #"^(?:screen(?:a|shot|shota)?|skrin(?:a)?|zrzut|obraz(?:ek)?|zdjecie|grafike)$"#
    private static let shelfAnyNumberedNounPattern = #"\b(?:screen(?:a|u|shot|shota)?|skrin(?:a)?|zrzut(?:u)?(?: ekranu)?|obraz(?:ek|ka)?|zdjeci[ea]|grafik[ei]|wpis(?:u)?|tekst(?:u)?)\b"#

    static func hasPayloadContent(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    private static func productNameTokenCount(
        in words: [String],
        tokens: [Token],
        original: String,
        at index: Int,
        stopAtComma: Bool
    ) -> Int {
        guard index < words.count else { return 0 }
        if index > 0 {
            let gap = original[tokens[index - 1].range.upperBound..<tokens[index].range.lowerBound]
            if gap.contains(":") || (stopAtComma && gap.contains(",")) { return 0 }
        }
        let rest = words[index...]
        return spokenProductTokenSequences.first(where: { rest.starts(with: $0) })?.count ?? 0
    }

    private static func shelfWakePrefixCount(in words: [String], tokens: [Token], original: String) -> Int {
        var index = 0
        if index < words.count, words[index] == "hej" {
            index += 1
        }
        if index > 0, index < words.count,
           original[tokens[index - 1].range.upperBound..<tokens[index].range.lowerBound].contains(":") {
            return 0
        }
        if index + 1 < words.count, words[index] == "hyper", words[index + 1] == "hyperglide" {
            index += 2
        } else {
            index += productNameTokenCount(in: words, tokens: tokens, original: original, at: index, stopAtComma: false)
        }
        if index < words.count, words[index] == "prosze",
           index == 0 || !original[tokens[index - 1].range.upperBound..<tokens[index].range.lowerBound].contains(":") {
            index += 1
        }
        if index > 0, index < words.count,
           original[tokens[index - 1].range.upperBound..<tokens[index].range.lowerBound].contains(":") {
            return 0
        }
        return index
    }

    private static func collapseHyphenatedOrdinals(words: [String], tokens: [Token], original: String) -> [String] {
        var result: [String] = []
        var i = 0
        while i < words.count {
            if i + 1 < words.count,
               isNumericOrDecimalToken(words[i]),
               polishOrdinalSuffixes.contains(words[i + 1]),
               original[tokens[i].range.upperBound..<tokens[i + 1].range.lowerBound] == "-" {
                result.append(words[i])
                i += 2
            } else {
                result.append(words[i])
                i += 1
            }
        }
        return result
    }

    private static func matchesExplicitT3Destination(_ body: String, allowSendSuffix: Bool = false) -> Bool {
        let suffix = allowSendSuffix ? #"\b"# : shelfSafeSuffixPattern
        return body.range(of: #"^(?:wpis|tekst) "# + shelfDestinationPattern + suffix, options: .regularExpression) != nil
            || body.range(of: #"^"# + shelfDestinationPattern + #" (?:wpis|tekst)"# + suffix, options: .regularExpression) != nil
    }

    private static func shelfCardinalPosition(_ word: String) -> Int? {
        shelfCardinals.firstIndex(of: word)
    }

    private static func isNumericOrDecimalToken(_ word: String) -> Bool {
        guard !word.isEmpty else { return false }
        let hasDigit = word.contains { $0.isASCII && $0.isNumber }
        return hasDigit && word.allSatisfy { ($0.isASCII && $0.isNumber) || $0 == "." }
    }

    private static func isShelfNumberToken(_ word: String) -> Bool {
        isNumericOrDecimalToken(word) || shelfCardinalPosition(word) != nil || shelfOrdinalPosition(word) != nil
    }

    private enum ShelfPositionParse {
        case none
        case valid(Int, range: ClosedRange<Int>)
        case invalid
    }

    /// Parses an explicit entry position before or after a normalized shelf noun (`wpis`/`tekst`/etc.).
    /// Supports ordinals before/after, digits before/after, bare cardinals after, and `nr`/`numer` + number word/digit.
    /// Rejects zero, decimals, integer overflow, missing number after `nr`/`numer`, and double positions.
    private static func parseShelfPosition(in parts: [String], nounIndex noun: Int) -> ShelfPositionParse {
        var beforePos: Int?
        var beforeRange: ClosedRange<Int>?
        if noun > 0 {
            let prev = parts[noun - 1]
            if let ordinal = shelfOrdinalPosition(prev) {
                beforePos = ordinal
                beforeRange = (noun - 1)...noun
            } else if isNumericOrDecimalToken(prev) {
                guard let number = Int(prev) else { return .invalid }
                beforePos = number
                beforeRange = (noun - 1)...noun
            }
        }

        var afterPos: Int?
        var afterRange: ClosedRange<Int>?
        if parts.indices.contains(noun + 1) {
            let next = parts[noun + 1]
            if ["numer", "nr"].contains(next) {
                guard parts.indices.contains(noun + 2) else { return .invalid }
                let valueToken = parts[noun + 2]
                if let number = Int(valueToken) {
                    afterPos = number
                } else if let cardinal = shelfCardinalPosition(valueToken) {
                    afterPos = cardinal
                } else if let ordinal = shelfOrdinalPosition(valueToken) {
                    afterPos = ordinal
                } else {
                    return .invalid
                }
                afterRange = noun...(noun + 2)
            } else if isNumericOrDecimalToken(next) {
                guard let number = Int(next) else { return .invalid }
                afterPos = number
                afterRange = noun...(noun + 1)
            } else if let cardinal = shelfCardinalPosition(next) {
                afterPos = cardinal
                afterRange = noun...(noun + 1)
            } else if let ordinal = shelfOrdinalPosition(next) {
                afterPos = ordinal
                afterRange = noun...(noun + 1)
            }
        }

        if beforePos != nil && afterPos != nil { return .invalid }
        if let position = beforePos, let range = beforeRange {
            return position > 0 ? .valid(position, range: range) : .invalid
        }
        if let position = afterPos, let range = afterRange {
            return position > 0 ? .valid(position, range: range) : .invalid
        }
        return .none
    }

    private static func normalizeShelfRequestPrefix(_ words: [String]) -> String {
        strippedPolitePhrase(ProductName.canonicalized(words))
            .replacingOccurrences(of: #"\bhyper hyperglide\b"#, with: "hyperglide", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:hej )?(?:hyperglide )?(?:prosze )?"#, with: "", options: .regularExpression)
    }

    private static func normalizeShelfT3Destinations(_ normalized: String, allowBareTeTrzy: Bool) -> String {
        if allowBareTeTrzy {
            return normalized.replacingOccurrences(
                of: #"\b"# + shelfT3NamePattern + #"\b"#,
                with: "t3", options: .regularExpression)
        }
        return normalized
            .replacingOccurrences(of: shelfExplicitT3DestinationPattern, with: "$1t3", options: .regularExpression)
            .replacingOccurrences(of: shelfBareTeTrzyDestinationPattern, with: "$1t3", options: .regularExpression)
    }

    private static func isFilenameNumberToken(at index: Int, in tokens: [Token], original: String) -> Bool {
        let token = tokens[index]
        if token.range.lowerBound > original.startIndex {
            let prevIdx = original.index(before: token.range.lowerBound)
            let prev = original[prevIdx]
            if prev == "_" || prev == "/" || prev == "\\" { return true }
            if prev == "-", prevIdx > original.startIndex,
               isWordCharacter(original[original.index(before: prevIdx)]) {
                return true
            }
        }
        if token.range.upperBound < original.endIndex {
            let next = original[token.range.upperBound]
            if next == "_" || next == "/" || next == "\\" { return true }
            if next == "." {
                let afterDot = original.index(after: token.range.upperBound)
                if afterDot < original.endIndex, original[afterDot].isLetter {
                    return true
                }
            }
        }
        return false
    }

    private static func isFilenameBoundaryToken(at index: Int, in tokens: [Token], original: String) -> Bool {
        let token = tokens[index]
        if token.range.lowerBound > original.startIndex {
            let prev = original[original.index(before: token.range.lowerBound)]
            if prev == "-" || prev == "_" || prev == "/" || prev == "\\" { return true }
        }
        if token.range.upperBound < original.endIndex {
            let next = original[token.range.upperBound]
            if next == "_" || next == "/" || next == "\\" { return true }
            if next == "." {
                let afterDot = original.index(after: token.range.upperBound)
                if afterDot < original.endIndex, original[afterDot].isLetter { return true }
            }
        }
        return false
    }

    private static func hasFilenameAdjacentToShelfNoun(tokens: [Token], original: String) -> Bool {
        let nouns: Set<String> = ["wpis", "tekst", "tekstu", "element", "notatke"]
        return tokens.indices.contains { i in
            guard isShelfNounToken(at: i, in: tokens, allowEntryNoun: true, entryNouns: nouns) else { return false }
            if isFilenameBoundaryToken(at: i, in: tokens, original: original) { return true }
            if i + 1 < tokens.count, tokens[i + 1].normalized.first?.isNumber == true,
               isFilenameNumberToken(at: i + 1, in: tokens, original: original) {
                return true
            }
            if i > 0, tokens[i - 1].normalized.first?.isNumber == true,
               isFilenameNumberToken(at: i - 1, in: tokens, original: original) {
                return true
            }
            if i + 2 < tokens.count, ["nr", "numer"].contains(tokens[i + 1].normalized),
               tokens[i + 2].normalized.first?.isNumber == true,
               isFilenameNumberToken(at: i + 2, in: tokens, original: original) {
                return true
            }
            return false
        }
    }

    private static func shelfOrdinalPosition(_ word: String) -> Int? {
        if ["zerowy", "zerowa", "zerowe", "zerowego"].contains(word) {
            return 0
        }
        if ["ostatni", "ostatnia", "ostatnie", "ostatniego",
            "najnowszy", "najnowsza", "najnowsze", "najnowszego"].contains(word) {
            return 1
        }
        for (index, base) in shelfOrdinals.enumerated() {
            if word == base { return index + 1 }
            if base == "drugi" {
                if ["druga", "drugie", "drugiego"].contains(word) { return index + 1 }
            } else if base == "trzeci" {
                if ["trzecia", "trzecie", "trzeciego"].contains(word) { return index + 1 }
            } else {
                let stem = String(base.dropLast())
                if word == stem + "a" || word == stem + "e" || word == stem + "ego" { return index + 1 }
            }
        }
        return nil
    }

    private static func hasPlusCaptionToken(tokens: [Token], original: String, allowEntryNoun: Bool) -> Bool {
        let entryNouns: Set<String> = ["wpis", "element", "notatke"]
        return tokens.indices.dropLast().contains { i in
            let first = tokens[i], second = tokens[i + 1]
            guard ["opis", "podpis"].contains(second.normalized),
                  original[first.range.upperBound..<second.range.lowerBound].trimmingCharacters(in: .whitespaces) == "+" else {
                return false
            }
            if isShelfNounToken(at: i, in: tokens, allowEntryNoun: allowEntryNoun, entryNouns: entryNouns) {
                return true
            }
            // Handle "<noun> <num> + opis" and "<noun> nr|numer <num> + opis"
            if isShelfNumberToken(first.normalized) {
                if i >= 1, isShelfNounToken(at: i - 1, in: tokens, allowEntryNoun: allowEntryNoun, entryNouns: entryNouns) {
                    return true
                }
                if i >= 2, ["nr", "numer"].contains(tokens[i - 1].normalized),
                   isShelfNounToken(at: i - 2, in: tokens, allowEntryNoun: allowEntryNoun, entryNouns: entryNouns) {
                    return true
                }
            }
            return false
        }
    }

    private static func isShelfNounToken(at index: Int, in tokens: [Token], allowEntryNoun: Bool, entryNouns: Set<String>) -> Bool {
        let word = tokens[index].normalized
        if word == "ekranu" {
            return index > 0 && tokens[index - 1].normalized == "zrzut"
        }
        if word.range(of: shelfImageTokenRegex, options: .regularExpression) != nil {
            return true
        }
        return allowEntryNoun && entryNouns.contains(word)
    }

    /// Consumes an explicit caption phrase attached to a position-collapsed image or entry noun.
    /// Returns the rewritten string when a caption phrase was matched, or nil otherwise.
    private static func consumeCaptionSlot(in normalized: String, tokens: [Token], original: String, allowEntryNoun: Bool) -> String? {
        let hasPlusCaption = hasPlusCaptionToken(tokens: tokens, original: original, allowEntryNoun: allowEntryNoun)
        let captionPhrase = #"(?:(?:razem |wraz )?z (?:jego |tym )?(?:opisem|podpisem)|(?:i|plus) (?:jego )?(?:opis|podpis))"#
        var captionSlots: [(pattern: String, template: String)] = [
            (#"\b(?:opis|podpis) i wpis\b"#, "wpis"),
            (#"\b(wpis|element|notatke) "# + captionPhrase + #"\b"#, "$1"),
            (#"\b(polki(?: hyperglide)?) "# + captionPhrase + #"\b"#, "$1"),
            (#"\b(t3) "# + captionPhrase + #"(?=(?: bez wysylania| (?:ale |i )?(?:nic )?nie wysylaj(?: tego)?)?$)"#, "$1"),
        ]
        if hasPlusCaption {
            captionSlots.append((#"\b(wpis|element|notatke) (?:opis|podpis)\b"#, "$1"))
        }
        for slot in captionSlots {
            if let range = normalized.range(of: slot.pattern, options: .regularExpression) {
                return normalized.replacingOccurrences(
                    of: slot.pattern,
                    with: slot.template,
                    options: .regularExpression,
                    range: range
                )
            }
        }
        return nil
    }

    private static func hasQuotedShelfArgument(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isQuotationMark || $0 == "`" }
    }

    static func hasNegativeShelfNumber(_ text: String) -> Bool {
        text.range(of: #"[\p{Pd}−﹣－]\s*\d"#, options: .regularExpression) != nil
    }

    /// An utterance as the Shelf grammar reads it: `tokens` index into `text`.
    private typealias ShelfReading = (tokens: [Token], text: String)

    /// Corrects clear mishearings of a paste command for the Shelf grammar only: an introduction (“okej, …”) is dropped,
    /// a misheard verb becomes “wklej” and “text” becomes “tekst”. An utterance with a colon or quotes, a negated one and
    /// words dictated to T3 stay as they were said.
    private static func shelfReading(of tokens: [Token], original: String, mishearings: Set<String>) -> ShelfReading {
        let unchanged: ShelfReading = (tokens, original)
        guard !original.contains(":"), !hasQuotedShelfArgument(original) else { return unchanged }
        var reading = unchanged
        let introduction = shelfIntroductions.first { tokens.map(\.normalized).starts(with: $0) }?.count ?? 0
        if introduction > 0 {
            guard tokens.count > introduction else { return unchanged }
            let text = String(original[tokens[introduction].range.lowerBound...])
            reading = (tokenize(text), text)
        }

        let words = reading.tokens.map(\.normalized)
        let verb = shelfWakePrefixCount(in: words, tokens: reading.tokens, original: reading.text)
        guard verb < words.count else { return unchanged }
        if mishearings.contains(words[verb]) {
            reading.tokens[verb] = Token(range: reading.tokens[verb].range, normalized: "wklej")
        } else if words[verb...].starts(with: ["w", "klej"]) {
            let range = reading.tokens[verb].range.lowerBound..<reading.tokens[verb + 1].range.upperBound
            reading.tokens.replaceSubrange(verb...(verb + 1), with: [Token(range: range, normalized: "wklej")])
        } else if introduction > 0, !shelfMoveVerbs.contains(words[verb]) {
            return unchanged
        }

        guard words.contains(where: { $0 == "text" || $0 == "textu" }), !negationTokens.contains(words[verb]),
              words.contains(where: { shelfTargetWords.contains($0) })
                || parseDraftT3(tokens: reading.tokens, original: reading.text) == nil
        else { return reading }
        let heard = reading.tokens
        for (index, token) in heard.enumerated() where token.normalized == "text" || token.normalized == "textu" {
            // “Wrzuć text na półkę” saves a note, which owns its words.
            let next = heard[(index + 1)...].map(\.normalized)
            if words[verb] == "wrzuc", shelfDestinations.contains(where: { next.starts(with: $0) }) { continue }
            reading.tokens[index] = Token(range: token.range, normalized: token.normalized == "text" ? "tekst" : "tekstu")
        }
        return reading
    }

    private static func parseShelfTransfer(_ reading: ShelfReading, tolerant: Bool) -> GlideVoiceCommand? {
        let words = reading.tokens.map(\.normalized)
        return shelfRequest(words, tokens: reading.tokens, original: reading.text, tolerant: tolerant)
            ?? parseShortShelfToT3(words, tokens: reading.tokens, original: reading.text, tolerant: tolerant)
    }

    /// Drops a closing request to send, which a paste never does, so that the words before it choose the hint.
    /// A T3 named only there (“… teks i wyślij go do T3”) stays as the destination.
    private static func withoutSendRequest(_ reading: ShelfReading) -> ShelfReading {
        let words = reading.tokens.map(\.normalized).joined(separator: " ")
        guard let request = words.range(of: shelfSendSuffixPattern, options: .regularExpression) else { return reading }
        func tokenCount(before index: String.Index) -> Int { words[..<index].split(separator: " ").count }
        let kept = tokenCount(before: request.lowerBound)
        guard kept > 0, reading.tokens[kept - 1].normalized != "nie" else { return reading }
        var tokens = Array(reading.tokens.prefix(kept))
        if words[..<request.lowerBound].range(of: shelfSpokenDestinationPattern, options: .regularExpression) == nil,
           let target = words.range(of: shelfSpokenDestinationPattern, options: .regularExpression, range: request) {
            tokens += reading.tokens[tokenCount(before: target.lowerBound)..<tokenCount(before: target.upperBound)]
        }
        return (tokens, reading.text)
    }

    /// Recognizes a whole utterance that is almost a numbered paste: cut off (“wklej pierwszy”, “… teks”), ambiguous
    /// (“… pierwsze teksty”, “… jeden tekst”, “… pierwszą notatkę”), announced (“wkleję pierwszy tekst”) or without
    /// a source (“wklej tekst do T3”), also when it ends with “i wyślij” or “i wyślij go do T3”.
    /// It is only refused with a hint. Any other word, such as another destination, leaves it to the model.
    private static func parseIncompleteShelfPaste(tokens: [Token], original: String) -> GlideVoiceCommand? {
        guard !original.contains(":"), !hasQuotedShelfArgument(original) else { return nil }
        let reading = withoutSendRequest(
            shelfReading(of: tokens, original: original, mishearings: pasteVerbMishearings.union(["wkleje"]))
        )
        // Only a whole matched utterance is refused below, so a new thread named anywhere in it is its destination.
        let newThread = tokens.map(\.normalized).joined(separator: " ")
            .range(of: shelfNewThreadPattern, options: .regularExpression) != nil
        if tokens.contains(where: { $0.normalized == "wkleje" }) {
            switch parseShelfTransfer(reading, tolerant: true) {
            case .note(.draftT3(_, let position?, _, let scope, _)), .note(.paste(let position, _, let scope)):
                return .clarifyShelfPaste(scope: scope, position: position, newThread: newThread)
            default: break
            }
        }
        if hasFilenameAdjacentToShelfNoun(tokens: reading.tokens, original: reading.text) { return nil }

        let words = collapseHyphenatedOrdinals(words: reading.tokens.map(\.normalized), tokens: reading.tokens,
                                               original: reading.text)
        let normalized = normalizeShelfT3Destinations(normalizeShelfRequestPrefix(words), allowBareTeTrzy: false)
        guard let prefix = normalized.range(of: shortPastePrefix, options: .regularExpression) else { return nil }
        let tail = "(?: (?:tutaj|tu|teraz))?(?: " + shelfDestinationPattern + ")?" + shelfSafeSuffixPattern
        let parts = normalized[prefix.upperBound...]
            .replacingOccurrences(of: tail, with: "", options: .regularExpression)
            .components(separatedBy: " ")

        if parts.count == 1, ["tekst", "tekstu", "teks", "wpis"].contains(parts[0]),
           normalized.range(of: " " + shelfDestinationPattern + shelfSafeSuffixPattern, options: .regularExpression) != nil {
            return .clarifyPasteSource
        }

        func hint(_ scope: NoteCommand.PositionScope?, _ position: Int?) -> GlideVoiceCommand {
            let usable = position.map { $0 > 0 } == true && !hasNegativeShelfNumber(original)
            return .clarifyShelfPaste(scope: scope, position: usable ? position : nil, newThread: newThread)
        }
        if parts.count == 1, let position = shelfOrdinalPosition(parts[0]) { return hint(nil, position) }
        guard let noun = parts.firstIndex(where: { ["tekst", "teks", "teksty", "notatke"].contains($0) }),
              parts.indices.allSatisfy({ $0 == noun || isShelfNumberToken(parts[$0]) || ["nr", "numer"].contains(parts[$0]) })
        else { return nil }
        let scope: NoteCommand.PositionScope = parts[noun] == "notatke" ? .all : .texts
        switch parseShelfPosition(in: parts, nounIndex: noun) {
        case .valid(let position, _): return hint(scope, position)
        case .invalid: return hint(scope, nil)
        case .none: return parts.first == "jeden" ? hint(scope, 1) : nil // “Wklej tekst” has no number to refuse.
        }
    }

    /// Replaces a numbered noun with `noun`, when `tolerant` along with a “here” or “now” said right after it.
    private static func collapseNumberedNoun(in parts: inout [String], range: ClosedRange<Int>, to noun: String,
                                             tolerant: Bool) {
        var end = range.upperBound
        if tolerant, parts.indices.contains(end + 1), ["tutaj", "tu", "teraz"].contains(parts[end + 1]) { end += 1 }
        parts.replaceSubrange(range.lowerBound...end, with: [noun])
    }

    /// Recognizes shortened shelf-to-T3 commands with an explicit entry number, with optional
    /// `do T3 [Code]` / `do te trzy [kod]` and optional explicit new-thread destination. Without any destination
    /// the result is `paste`, with one `draftT3`.
    /// Leaves plain "wklej", filenames, colon dictation, quotes, foreign destinations and unnumbered phrases untouched.
    private static func parseShortShelfToT3(_ words: [String], tokens: [Token], original: String,
                                            tolerant: Bool) -> GlideVoiceCommand? {
        guard tokens.first?.range.lowerBound == original.startIndex, tokens.count >= 3 else { return nil }
        guard !original.contains(":") else { return nil }
        if hasFilenameAdjacentToShelfNoun(tokens: tokens, original: original) { return nil }

        let base = normalizeShelfRequestPrefix(
            collapseHyphenatedOrdinals(words: words, tokens: tokens, original: original)
        )
        let normalized = normalizeShelfT3Destinations(base, allowBareTeTrzy: false)
        let hasT3Target = normalized.range(of: #"\b(?:do|w) t3\b"#, options: .regularExpression) != nil
            || normalized.range(of: #"^(?:nie )?(?:otworz|utworz) nowy watek w t3\b"#, options: .regularExpression) != nil

        let hasQuotes = hasQuotedShelfArgument(original)
        if hasQuotes && !hasT3Target { return nil }

        let isDraftPrefix = normalized.range(of: #"^(?:wklej|wstaw|wrzuc) (?:w|do) t3\b"#, options: .regularExpression) != nil
        var body: String
        var isNegatedOrForeignVerb = false
        var isOpenNewThread = false
        if let prefixRange = normalized.range(of: shortPastePrefix, options: .regularExpression) {
            body = String(normalized[prefixRange.upperBound...])
        } else if hasT3Target {
            if let openRange = normalized.range(of: #"^(?:otworz|utworz) nowy watek w t3 i (?:wklej|zalacz) (?:tam )?"#,
                                                options: .regularExpression) {
                body = String(normalized[openRange.upperBound...])
                isOpenNewThread = true
            } else if let actionRange = normalized.range(of: shortTransferPrefix,
                                                          options: .regularExpression) {
                body = String(normalized[actionRange.upperBound...])
            } else if normalized.range(of: #"^(?:nie |bez wklejania |anuluj |odwolaj )"#, options: .regularExpression) != nil {
                body = normalized
                isNegatedOrForeignVerb = true
            } else {
                return nil
            }
        } else {
            return nil
        }

        // Leave freeform prose like "wklej w t3 popraw testy" (no colon) to draftT3.
        if isDraftPrefix {
            let afterT3 = normalized.replacingOccurrences(
                of: #"^(?:wklej|wstaw|wrzuc) (?:w|do) t3(?: "# + shelfThreadPattern + #")? "#,
                with: "", options: .regularExpression
            )
            if afterT3 == normalized { return nil }
            let firstAfterT3 = afterT3.split(separator: " ").first.map(String.init) ?? ""
            let startsWithShelfLike = firstAfterT3 == "nie"
                || shelfOrdinalPosition(firstAfterT3) != nil
                || isNumericOrDecimalToken(firstAfterT3)
                || firstAfterT3.range(of: shelfAnyNumberedNounPattern, options: .regularExpression) != nil
            if !startsWithShelfLike { return nil }
        }

        let clarifyIfExplicitT3 = { () -> GlideVoiceCommand? in
            guard hasT3Target else { return nil }
            let hasNumberedNoun = normalized.range(of: shelfAnyNumberedNounPattern, options: .regularExpression) != nil
            let hasNumberCue = normalized.range(of: #"\b(?:\d+|nr|numer|"# + shelfCardinalsPattern + #")\b"#,
                                                options: .regularExpression) != nil
                || normalized.split(separator: " ").contains { shelfOrdinalPosition(String($0)) != nil }
            return (hasNumberedNoun && hasNumberCue) ? .clarifyShelfTransfer : nil
        }

        if hasQuotes || isNegatedOrForeignVerb {
            return clarifyIfExplicitT3()
        }

        // A second noun after a send verb must not change which Shelf item the user requested.
        let send = body.range(of: shelfSendVerbPattern, options: .regularExpression)
        let argument = body[..<(send?.lowerBound ?? body.endIndex)]
        let hasImageWord = argument.range(of: shelfImagePattern, options: .regularExpression) != nil
        let hasTextWord = argument.split(separator: " ").contains { $0 == "tekst" || $0 == "tekstu" }
        if hasImageWord && hasTextWord { return clarifyIfExplicitT3() }

        var content: NoteCommand.Content = hasImageWord ? .image : (hasTextWord ? .text : .entry)
        if hasImageWord {
            body = body.replacingOccurrences(of: shelfImagePattern, with: "wpis", options: .regularExpression)
        }
        var parts = body.components(separatedBy: " ")
        guard let noun = parts.firstIndex(where: { $0 == "wpis" || $0 == "tekst" || $0 == "tekstu" }) else {
            return clarifyIfExplicitT3()
        }
        let targetNoun = parts[noun] == "tekstu" ? "tekst" : parts[noun]
        let hasNegativePosition = hasNegativeShelfNumber(original)

        let position: Int
        switch parseShelfPosition(in: parts, nounIndex: noun) {
        case .valid(let value, let range):
            position = value
            collapseNumberedNoun(in: &parts, range: range, to: targetNoun, tolerant: tolerant)
        case .invalid:
            return .clarifyShelfTransfer
        case .none:
            guard hasT3Target, hasImageWord, !isOpenNewThread else { return nil }
            if let updated = consumeCaptionSlot(in: body, tokens: tokens, original: original, allowEntryNoun: false) {
                body = updated
            }
            let isAmbiguousImage = matchesExplicitT3Destination(body)
                || (send != nil && matchesExplicitT3Destination(body, allowSendSuffix: true))
            return isAmbiguousImage ? .clarifyShelfTransfer : nil
        }
        body = parts.joined(separator: " ")
        if hasNegativePosition { return .clarifyShelfTransfer }

        if !hasTextWord,
           let updated = consumeCaptionSlot(in: body, tokens: tokens, original: original, allowEntryNoun: !hasImageWord) {
            body = updated
            content = .imageWithCaption
        }

        let isShortSafe = !hasT3Target && !isOpenNewThread
            && body.range(of: #"^(?:wpis|tekst)"# + shelfSafeSuffixPattern, options: .regularExpression) != nil
        let isExplicitT3Safe = isOpenNewThread
            ? body.range(of: #"^(?:wpis|tekst)"# + shelfSafeSuffixPattern, options: .regularExpression) != nil
            : hasT3Target && matchesExplicitT3Destination(body)

        if isShortSafe || isExplicitT3Safe {
            let create = isOpenNewThread
                || body.range(of: shelfNewThreadPattern, options: .regularExpression) != nil
            let scope: NoteCommand.PositionScope = hasImageWord ? .images : (hasTextWord ? .texts : .all)
            if isShortSafe { return .note(.paste(position, content: content, scope: scope)) }
            return .note(.draftT3(newThread: create, position: position, content: content,
                                  scope: scope, activeT3Only: !create))
        }

        if hasT3Target { return .clarifyShelfTransfer }
        if send != nil && (body.hasPrefix("wpis ") || body.hasPrefix("tekst ")) {
            return .clarifyShelfTransfer
        }
        return nil
    }

    // Keep spelling corrections local to commands. Never rewrite a dictated note or T3 prompt.
    private static func shelfRequest(_ words: [String], tokens: [Token], original: String,
                                     tolerant: Bool) -> GlideVoiceCommand? {
        guard tokens.first?.range.lowerBound == original.startIndex else { return nil }
        var normalized = normalizeShelfRequestPrefix(words)
        // “z półki” and “spółki” sound alike. Only a complete, explicit shelf command can read private text.
        if words.contains(where: { ["spolki", "spulki"].contains($0) }), !original.contains(":") {
            let hasDirectSpoken = normalized.range(of: #"^(?:nie )?(?:wklej|wstaw|wrzuc|skopiuj) (?:z )?sp[ou]lki\b"#, options: .regularExpression) != nil
            let hasVerbAndShelfNoun = normalized.range(of: shelfRequestVerbPattern, options: .regularExpression) != nil
                && (normalized.range(of: shelfImagePattern, options: .regularExpression) != nil
                    || normalized.split(separator: " ").contains { ["wpis", "wpisu", "tekst", "tekstu", "element", "notatke"].contains(String($0)) })
            if hasDirectSpoken || hasVerbAndShelfNoun {
                return .clarifyShelfTransfer
            }
        }
        guard words.contains(where: { ["polka", "polke", "polki", "polce", "pulka", "pulke", "pulki", "pulce"].contains($0) })
        else { return nil }

        normalized = normalized.replacingOccurrences(of: #"\bpul(k[aei]|ce)\b"#, with: "pol$1", options: .regularExpression)
        let show = #"(?:pokaz|otworz|wyswietl|(?:czy )?mozesz (?:mi )?(?:pokazac|otworzyc|wyswietlic)) "#
        let shelf = #"(?:(?:moja|moje|nasza|nasze|te|ta) )?(?:polke|polka|okno polki|zawartosc polki|co (?:jest|mam) na polce)"#
        let app = #"(?: (?:w )?hyperglide)?"#
        if normalized.range(of: "^" + show + #"(?:mi )?(?:prosze )?"# + shelf + app + "$", options: .regularExpression) != nil {
            return .note(.show)
        }
        if normalized == "skopiuj ostatni wpis z polki" || normalized == "skopiuj ostatni wpis z polki hyperglide" {
            return .note(.copyLatest)
        }
        // Unrecognized shelf requests stay local. The save parser and explicit dictation own their payloads.
        guard normalized.range(of: shelfRequestVerbPattern, options: .regularExpression) != nil else { return nil }
        if normalized.range(of: #"^wrzuc (?:(?:mi|nowy|wpis|notatke|tekst) )*(?:na pol[ck]e|do polki)\b"#,
                            options: .regularExpression) != nil {
            return nil
        }
        // A bare “te trzy” only denotes T3 in this anchored transfer, never in ordinary dictation.
        normalized = normalizeShelfT3Destinations(normalized, allowBareTeTrzy: true)
        if normalized == "polka do t3" { return .note(.draftT3(newThread: false)) }
        if let draft = parseDraftT3(tokens: tokens, original: original) {
            let before = original.prefix(original.count - draft.count)
            let verb = normalized.split(separator: " ").first ?? ""
            if before.contains(":") || !["wklej", "wstaw", "wrzuc"].contains(verb) { return nil }
        }
        var content: NoteCommand.Content
        let hasImageWord = normalized.range(of: shelfImagePattern, options: .regularExpression) != nil
        let hasTextWord = normalized.split(separator: " ").contains("tekst")
        if hasImageWord && hasTextWord { return .clarifyShelfTransfer }
        if hasImageWord {
            content = .image
            normalized = normalized.replacingOccurrences(of: shelfImagePattern, with: "wpis", options: .regularExpression)
                .replacingOccurrences(of: " jako zalacznik", with: "")
        } else {
            content = hasTextWord ? .text : .entry
        }
        if hasNegativeShelfNumber(original) || hasQuotedShelfArgument(original) { return .clarifyShelfTransfer }
        // A position is read only beside the entry noun, never from the digit in T3.
        var position: Int?
        var parts = normalized.components(separatedBy: " ")
        if let noun = parts.firstIndex(where: { ["wpis", "tekst", "element", "notatke"].contains($0) }) {
            switch parseShelfPosition(in: parts, nounIndex: noun) {
            case .valid(let value, let range):
                position = value
                collapseNumberedNoun(in: &parts, range: range, to: "wpis", tolerant: tolerant)
                normalized = parts.joined(separator: " ")
            case .invalid:
                return .clarifyShelfTransfer
            case .none:
                break
            }
        }
        // Only an explicit caption request sends caption together with the image; otherwise image always goes alone.
        if !hasTextWord,
           normalized.split(separator: " ").contains(where: { ["wpis", "element", "notatke"].contains(String($0)) }),
           let updated = consumeCaptionSlot(in: normalized, tokens: tokens, original: original, allowEntryNoun: !hasImageWord) {
            normalized = updated
            content = .imageWithCaption
        }
        let scope: NoteCommand.PositionScope = position == nil ? .all : (hasImageWord ? .images : (hasTextWord ? .texts : .all))
        let source = #"(?:wpis |tekst )?z (?:(?:mojej|tej|naszej) )?polki(?: hyperglide)?"#
        if let position {
            if normalized.range(of: #"^(?:wybierz|zaznacz|pokaz|otworz) (?:mi )?wpis (?:z polki|na polce)(?: hyperglide)?$"#, options: .regularExpression) != nil {
                return .note(.select(position, content: content, scope: scope))
            }
            if content != .imageWithCaption,
               normalized.range(of: #"^skopiuj (?:mi )?wpis z polki(?: hyperglide)?$"#, options: .regularExpression) != nil {
                return .note(.copyEntry(position, content: content, scope: scope))
            }
        }
        let action = #"(?:wklej|wstaw|wrzuc|przenies|zalacz|dolacz) (?:mi )?"#
        let copy = #"(?:skopiuj|wez|pobierz) "# + source + #" (?:i )?(?:wklej|wstaw|wrzuc|zalacz) (?:go |ja |to )?(?:tam )?"#
        let open = #"(?:otworz|utworz) nowy watek w t3 i (?:wklej|zalacz) (?:tam )?"# + source
        let pattern = "^(" + action + source + " " + shelfDestinationPattern + "|" + copy + shelfDestinationPattern
            + "|" + action + shelfDestinationPattern + " " + source + "|" + open + ")" + shelfSafeSuffixPattern
        if normalized.range(of: pattern, options: .regularExpression) != nil {
            let current = normalized.range(of: shelfCurrentThreadPattern, options: .regularExpression) != nil
            let create = normalized.range(of: shelfNewThreadPattern, options: .regularExpression) != nil || normalized.contains("nowy watek")
            return .note(.draftT3(newThread: create, position: position, content: content,
                                  scope: scope, activeT3Only: current))
        }
        // “Wklej tekst 1 z półki” names no destination, like the short form without the Shelf.
        if let position, normalized.range(of: shortPastePrefix + source + shelfSafeSuffixPattern, options: .regularExpression) != nil {
            return .note(.paste(position, content: content, scope: scope))
        }
        return .clarifyShelfTransfer
    }

    private static let openT3Verbs: [[String]] = [
        ["otworz"],
        ["odpal"],
        ["uruchom"],
        ["wlacz"],
        ["pokaz"],
        ["przelacz", "na"],
        ["przejdz", "do"],
        ["wroc", "do"],
    ]

    private static func parseOpenT3(_ phrase: String) -> Bool {
        for verb in openT3Verbs {
            let verbPrefix = verb.joined(separator: " ") + " "
            guard phrase.hasPrefix(verbPrefix) else { continue }
            let target = String(phrase.dropFirst(verbPrefix.count))
            if t3AppTokenSequences.contains(where: { $0.joined(separator: " ") == target }) {
                return true
            }
        }
        return false
    }

    private static let draftT3Prefixes: [[String]] = {
        var patterns: [[String]] = []
        let prepVerbs = ["przygotuj", "wpisz", "wstaw", "napisz", "wrzuc", "wklej"]
        let prepositions = ["w", "do"]
        let tailLabels: [[String]] = [["prompt"], ["tekst"], ["wiadomosc"], []]

        for verb in prepVerbs {
            for prep in prepositions {
                for app in t3AppTokenSequences {
                    for label in tailLabels {
                        patterns.append([verb, prep] + app + label)
                    }
                }
            }
        }

        // "przygotuj prompt w T3 Code ..."
        for app in t3AppTokenSequences {
            patterns.append(["przygotuj", "prompt", "w"] + app)
            patterns.append(["przygotuj", "prompt", "do"] + app)
        }

        // "otwórz/odpal/uruchom/włącz T3 Code [i] wpisz/przygotuj/napisz/wstaw [tam|w nim] [prompt|tekst]: ..."
        let openVerbs = ["otworz", "odpal", "uruchom", "wlacz"]
        let connectors: [[String]] = [["i"], []]
        let writeVerbs = ["wpisz", "przygotuj", "napisz", "wstaw"]
        let optionalPlaces: [[String]] = [["tam"], ["w", "nim"], []]

        for openVerb in openVerbs {
            for app in t3AppTokenSequences {
                for conn in connectors {
                    for writeVerb in writeVerbs {
                        for place in optionalPlaces {
                            for label in tailLabels {
                                patterns.append([openVerb] + app + conn + [writeVerb] + place + label)
                            }
                        }
                    }
                }
            }
        }

        // Longest prefix wins so optional "prompt" / "beta" / "tam" tokens are consumed as part of the command.
        return patterns.sorted { $0.count > $1.count }
    }()

    private static func parseDraftT3(tokens: [Token], original: String) -> String? {
        let words = tokens.map(\.normalized)
        for prefix in draftT3Prefixes {
            guard words.count >= prefix.count else { continue }
            guard Array(words.prefix(prefix.count)) == prefix else { continue }
            if original[tokens[0].range.lowerBound..<tokens[prefix.count - 1].range.upperBound].contains(":") {
                continue
            }

            var consumed = prefix.count
            if words.count >= consumed + 2,
               words[consumed] == "bez", words[consumed + 1] == "wysylania",
               !original[tokens[consumed - 1].range.upperBound..<tokens[consumed + 1].range.upperBound].contains(":") {
                consumed += 2
            }

            let endOfPrefix = tokens[consumed - 1].range.upperBound
            let rawTail = original[endOfPrefix...]
            let payload = cleanDraftPayload(rawTail)
            return payload.isEmpty ? nil : payload
        }
        return nil
    }

    // A phrase taking dictation must not turn into a different action when the user adds a word. Strict grammar only: the
    // user's own phrase wins over a corrected mishearing. A command in `disabled` gives its prefixes away.
    static func conflictsWithPayloadCommandPrefix(_ words: [String], disabled: Set<CommandFamily> = []) -> Bool {
        if !disabled.contains(.draftT3),
           draftT3Prefixes.contains(where: { $0.starts(with: words) || words.starts(with: $0) }) { return true }
        guard !disabled.contains(.shelfT3) else { return false }
        let phrase = normalizeShelfRequestPrefix(words)
        guard [shortPastePrefix, shortTransferPrefix].contains(where: {
            (phrase + " ").range(of: $0, options: .regularExpression) != nil
        }) else { return false }

        // Probe both “screen 4 do T3” and “do T3 screen 4” with the actual grammar.
        for suffix in ["", " screen 1", " tekst", " 1", " do T3", " tekst do T3", " 1 do T3", " screen 1 do T3"] {
            let input = phrase + suffix
            let tokens = tokenize(input)
            switch parseShortShelfToT3(tokens.map(\.normalized), tokens: tokens, original: input, tolerant: false) {
            case .note(.draftT3), .note(.paste): return true
            default: break
            }
        }
        return false
    }

    /// Strips leading command-separator punctuation (`:`, `,`, `-`, `—`, `–`) and outer whitespace
    /// while preserving all dictated wording, casing, Polish diacritics, and inner punctuation.
    static func cleanDraftPayload(_ tail: Substring) -> String {
        // Dictation often inserts a full stop after the command. Keep ".git" and similar payloads intact.
        if tail.hasPrefix(". ") { return String(tail.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let separatorScalars = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ":,-–—"))
        var start = tail.startIndex
        while start < tail.endIndex,
              tail[start].unicodeScalars.allSatisfy({ separatorScalars.contains($0) }) {
            start = tail.index(after: start)
        }
        return String(tail[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Whitelisted Misheard T3 Destination

    /// Closed list of non-word mishearings of "Code" accepted only in the standalone whitelist path below.
    private static let shelfMisheardCodeWords: Set<String> = ["kold", "kolt", "koud"]
    private static let shelfMisheardCodeWordPattern = "(?:" + shelfMisheardCodeWords.sorted().joined(separator: "|") + ")"

    private static let shelfWhitelistOrdinalPattern: String = {
        var forms: [String] = ["ostatni", "ostatnia", "ostatnie", "ostatniego",
                               "najnowszy", "najnowsza", "najnowsze", "najnowszego"]
        for base in shelfOrdinals {
            forms.append(base)
            if base == "drugi" {
                forms += ["druga", "drugie", "drugiego"]
            } else if base == "trzeci" {
                forms += ["trzecia", "trzecie", "trzeciego"]
            } else {
                let stem = String(base.dropLast())
                forms += [stem + "a", stem + "e", stem + "ego"]
            }
        }
        return "(?:" + forms.joined(separator: "|") + ")"
    }()

    private static let shelfWhitelistNumberPattern = #"(?:[1-9]\d*|"# + shelfCardinals.dropFirst().joined(separator: "|") + #")"#
    private static let shelfWhitelistOrdinalOrDigitPattern = #"(?:[1-9]\d*|"# + shelfWhitelistOrdinalPattern + #")"#
    private static let shelfWhitelistImageNounPattern = #"(?:screen(?:a|shot|shota)?|skrin(?:a)?|zrzut(?: ekranu)?|obraz(?:ek)?|zdjecie|grafike)"#
    private static let shelfWhitelistEntryNounPattern = #"(?:wpis|"# + shelfWhitelistImageNounPattern + #")"#
    private static let shelfWhitelistTextNounPattern = #"(?:tekst|tekstu)"#
    private static let shelfWhitelistCaptionPattern = #"(?:(?:razem |wraz )?z (?:jego |tym )?(?:opisem|podpisem)|(?:i|plus) (?:jego )?(?:opis|podpis))"#
    private static let shelfWhitelistSourcePattern = #"(?: z (?:(?:mojej|tej|naszej) )?p[ou]lki(?: hyperglide)?)"#
    private static let shelfWhitelistIntroPattern = #"(?:(?:no to|no|okej|ok|dobra) )?(?:hej )?(?:hyperglide )?(?:prosze )?"#
    private static let shelfWhitelistVerbPattern = #"(?:wklej|wstaw) (?:mi )?(?:prosze )?(?:mi )?"#
    private static let shelfWhitelistDestinationPattern =
        #"(?:(?:do|w) (?:t3|t ?(?:trzy|3)|te ?(?:trzy|3)) "# + shelfMisheardCodeWordPattern + #"(?: beta)?"#
        + #"|(?:dot3|dote ?3|dote trzy)(?: (?:code|kod|"# + shelfMisheardCodeWordPattern + #"))?(?: beta)?)"#
    private static let shelfWhitelistSafeTailPattern = #"(?: bez wysylania| (?:ale |i )?(?:nic )?nie wysylaj(?: tego)?)?(?: prosze)?$"#

    /// Single anchored whitelist covering the whole normalized utterance:
    /// [polite intro] + wklej|wstaw + numbered entry [+ optional caption (image/entry only)] [+ optional z półki] [+ optional thread] + tolerant T3 target + [safe tail].
    /// Capture group 1 is the exact tolerant T3 destination slice to replace with "do T3 Code" / "w T3 Code".
    private static let shelfWhitelistPattern: String = {
        func positionFor(_ noun: String) -> String {
            "(?:" + shelfWhitelistOrdinalOrDigitPattern + " " + noun
                + "|" + noun + " (?:(?:nr|numer) )?" + shelfWhitelistNumberPattern
                + "|" + noun + " " + shelfWhitelistOrdinalPattern + ")"
        }
        let entryWithOptionalCaption = "(?:" + positionFor(shelfWhitelistEntryNounPattern)
            + "(?: " + shelfWhitelistCaptionPattern + ")?"
            + "|" + positionFor(shelfWhitelistTextNounPattern) + ")"
        // Only the new-thread form: a current-thread phrase with a misheard name keeps the base result.
        let optionalThread = "(?: " + shelfNewThreadPattern + ")?"
        return "^" + shelfWhitelistIntroPattern + shelfWhitelistVerbPattern
            + entryWithOptionalCaption
            + "(?:" + shelfWhitelistSourcePattern + ")?"
            + optionalThread
            + " (" + shelfWhitelistDestinationPattern + ")"
            + shelfWhitelistSafeTailPattern
    }()

    private static let shelfWhitelistRegex = try? NSRegularExpression(pattern: shelfWhitelistPattern)

    /// Rewrites only a whitelisted misheard T3 Code destination to its canonical form ("do T3 Code" / "w T3 Code").
    /// Returns `nil` for every utterance outside the anchored pattern so the base parser result stands unchanged.
    private static func canonicalizedMisheardT3ShelfCommand(_ trimmed: String) -> String? {
        // A question mark anywhere, not only at the end, keeps the base result: "…kołd? Bez wysyłania." is a question.
        guard !trimmed.contains(":"), !trimmed.contains("?"), !hasQuotedShelfArgument(trimmed), !hasNegativeShelfNumber(trimmed)
        else { return nil }
        let tokens = tokenize(trimmed)
        guard let first = tokens.first, first.range.lowerBound == trimmed.startIndex else { return nil }
        guard !hasFilenameAdjacentToShelfNoun(tokens: tokens, original: trimmed) else { return nil }
        let words = tokens.map(\.normalized)
        guard words.contains(where: { shelfMisheardCodeWords.contains($0) || $0 == "dote" || $0 == "dote3" || $0 == "dot3" })
        else { return nil }
        let joined = words.joined(separator: " ")
        guard let regex = shelfWhitelistRegex,
              let match = regex.firstMatch(in: joined, range: NSRange(joined.startIndex..., in: joined)),
              let groupRange = Range(match.range(at: 1), in: joined)
        else { return nil }
        let startIdx = joined[..<groupRange.lowerBound].split(separator: " ").count
        let wordCount = joined[groupRange].split(separator: " ").count
        guard wordCount > 0, startIdx + wordCount <= tokens.count else { return nil }
        let replaceRange = tokens[startIdx].range.lowerBound..<tokens[startIdx + wordCount - 1].range.upperBound
        let replacement = joined[groupRange].hasPrefix("w ") ? "w T3 Code" : "do T3 Code"
        return trimmed.replacingCharacters(in: replaceRange, with: replacement)
    }
}

// MARK: - Requests the model may interpret (spec 2026-12-22, D1a)

/// How a sentence about the Shelf reads in the two tables of D1a. It never changes what `GlideVoiceCommand.parse` returns.
struct ShelfRequestAssessment: Equatable, Sendable {
    /// One row of the second table each. Any of them rules an interpretation out.
    enum HardReason: CaseIterable, Sendable {
        case negation
        /// “… i wyślij”, Enter.
        case sending
        /// Zero, negative, a fraction (also in words) or two numbers.
        case unusableNumber
        case quoteOrColon
        /// Two entries at once, also an image and a text.
        case severalEntries
        /// The grammar answers with `clarifyPasteSource`, `clarifyNote` or `clarifyShelfPaste`.
        case grammarHint
        /// “spółki” heard for “z półki”.
        case misheardShelf
        /// From the Shelf to a destination other than T3 Code or the field the user works in.
        case otherDestination
        /// Onto the Shelf, not from it.
        case ontoShelf
        /// A question (also by its mark alone, except “Możesz …?”) or a subordinate clause.
        case questionOrClause
        case newThreadWithoutT3
        case secondAction
        /// Delete, clear, edit, read, close or undo.
        case otherVerb
    }

    /// Every condition of the first table holds.
    let isQualified: Bool
    let hardReasons: Set<HardReason>

    var allowsInterpretation: Bool { isQualified && hardReasons.isEmpty }
}

extension GlideVoiceCommand {
    /// Normalized word forms (`tokenize`) that decide whether a sentence asks for one of the three Shelf operations.
    struct ShelfRequestForms: Sendable {
        let paste: Set<String>
        let copy: Set<String>
        let show: Set<String>
        /// Said before the verb and skipped. Longer ones first.
        let introductions: [[String]]

        var operations: Set<String> { paste.union(copy).union(show) }
    }

    /// The one closed list of these forms. The infinitives follow “możesz” and “chcę”; “weź” is an introduction, not a copy.
    static let shelfRequestForms = ShelfRequestForms(
        paste: ["wklej", "wkleic", "wklei", "wklejaj", "wstaw", "wstawic", "wrzuc", "wrzucic", "przenies", "przeniesc",
                "zalacz", "zalaczyc", "dolacz", "dolaczyc"],
        copy: ["skopiuj", "skopiowac", "kopiuj", "kopiowac", "pobierz", "pobrac"],
        show: ["pokaz", "pokazac", "pokazuj", "wyswietl", "wyswietlic", "wyswietlaj", "otworz", "otworzyc", "otwieraj",
               "wybierz", "wybrac", "zaznacz", "zaznaczyc"],
        introductions: shelfIntroductions + [
            ["czy", "mozesz"], ["mozesz"], ["wez"], ["prosze"], ["sluchaj"], ["chce"], ["chcialbym"], ["chcialabym"],
            ["hej"], ["hyperglide"],
        ]
    )

    private static let shelfEntryNouns: Set<String> = [
        "screen", "screena", "screenu", "screenshot", "screenshota", "skrin", "skrina", "zrzut", "zrzutu",
        "obraz", "obrazu", "obrazek", "obrazka", "zdjecie", "tekst", "tekstu", "text", "textu", "wpis", "wpisu",
        "notatka", "notatke",
    ]
    /// Several entries at once. “zdjęcia” and “notatki” may also be the genitive of one (“treść notatki 2”): which one is
    /// meant can't be told from the word, so on purpose they count as several and are refused.
    private static let shelfPluralNouns: Set<String> = [
        "screeny", "screenshoty", "skriny", "zrzuty", "obrazy", "obrazki", "zdjecia", "teksty", "wpisy", "notatki",
    ]
    /// Words that may stand before the first verb (“Drugi screen z półki wklej do T3”), besides nouns and numbers. Any
    /// other word there may be a verb itself, so the sentence doesn't qualify.
    private static let shelfNonVerbWords: Set<String> = [
        "mi", "i", "oraz", "plus", "z", "do", "w", "ten", "ta", "tego", "tej", "mojej", "naszej", "polki", "polka", "ekranu",
        "nr", "numer", "opis", "podpis", "opisem", "podpisem", "jego", "t3", "nowy", "nowego", "nowym", "watek", "watku",
        "tu", "tutaj", "teraz",
    ]
    /// The other place an entry could come from. With it in the sentence the source is unclear.
    private static let clipboardWords: Set<String> = [
        "schowek", "schowka", "schowku", "schowkiem", "schowkowi", "clipboard", "clipboardu",
    ]
    private static let shelfDestinationPrepositions: Set<String> = [
        "do", "w", "we", "na", "pod", "nad", "po", "przy", "przed", "za", "obok", "kolo", "miedzy", "pomiedzy", "ku", "u", "dla",
        "ponizej", "powyzej", "wewnatrz",
    ]
    /// What may follow the word “półka” when it means the Shelf, besides nouns, numbers, introductions and operations.
    /// Another word (“z półki sklepowej”) may describe a different shelf.
    private static let wordsAfterShelfSource: Set<String> = shelfDestinationPrepositions.union([
        "i", "oraz", "plus", "a", "potem", "nastepnie", "pozniej", "mi", "ten", "z", "razem", "wraz", "tu", "tutaj", "teraz", "t3",
    ])
    private static let shelfFractionWords: Set<String> = [
        "minus", "pol", "poltora", "poltorej", "polowa", "polowe", "polowy", "polowke", "cwierc", "cwierci", "cwiartka", "cwiartke",
    ]
    private static let shelfOtherVerbs: Set<String> = [
        "usun", "usunac", "skasuj", "skasowac", "wyczysc", "wyczyscic", "edytuj", "edytowac", "przeczytaj", "przeczytac",
        "zamknij", "zamknac", "cofnij", "cofnac",
    ]
    private static let shelfQuestionOpenings: [[String]] = [
        ["jak"], ["gdzie"], ["dlaczego"], ["czemu"], ["kiedy"], ["czy", "moge"], ["czy", "da", "sie"],
    ]
    private static let shelfSendingPattern =
        shelfSendVerbPattern + #"|\b(?:wyslac|wysylac|przeslac|przesylac|opublikowac|nadaj|nadac|poslij|poslac|send|submit"#
        + #"|zatwierdz|zatwierdzic|wysylka|wysylki|wysylke|wyslaniem|wysylaniem|przeslaniem|(?:enter|return)(?:a|em)?)\b"#
    private static let ontoShelfPattern =
        #"(?:na|do) (?:(?:moja|moje|mojej|te|tej|nasza|nasze|naszej) )?(?:polke|polce|polki)\b"#
    /// The place where the user works now, the only one besides T3 Code that is no other destination.
    private static let shelfCurrentPlacePattern = "(?:w to pole|w tym polu|tutaj|tu)"
    /// “z wykresem za marzec” describes the entry. “za tydzień” may tell when to act, so only months count.
    private static let shelfMonthPattern = "za (?:styczen|luty|marzec|kwiecien|maj|czerwiec|lipiec|sierpien|wrzesien"
        + "|pazdziernik|listopad|grudzien)"
    private static let shelfDestinationPrepositionPattern: String =
        "(?:" + shelfDestinationPrepositions.sorted().joined(separator: "|") + ")"
    /// Any preposition of a place counts, unless what follows is known. “po prostu” and “po czym” name no place.
    private static let shelfOtherDestinationPattern: String = {
        let known = #"(?:\#(shelfThreadPattern)|(?:do|w) t3|\#(shelfCurrentPlacePattern)|po prostu|po czym|\#(shelfMonthPattern))\b"#
        return #"\b(?!\#(known)|\#(ontoShelfPattern))\#(shelfDestinationPrepositionPattern) \w"#
    }()
    private static let shelfConnectorPattern = "(?:i|oraz|plus|a|potem|nastepnie|pozniej|po czym)"
    /// Words that add no action to the one before them: the source, T3 Code or the current place.
    private static let shelfKnownPlacePattern: String = {
        let source = "z (?:(?:mojej|tej|naszej) )?polki(?: hyperglide)?"
        return "(?:\(source)|\(shelfDestinationPattern)|\(shelfCurrentPlacePattern)|teraz)"
    }()
    /// After a connector: the caption of the same entry and nothing else until the end or the next connector.
    private static let shelfCaptionTailPattern: String = {
        let caption = "(?:z (?:jego )?(?:opisem|podpisem)|(?:jego )?(?:opis|podpis))"
        return #"^\#(caption)(?: \#(shelfKnownPlacePattern)\b)*(?:$| \#(shelfConnectorPattern)\b)"#
    }()
    /// After “weź/skopiuj <entry> i wklej”: that entry again and a place. Another destination has its own hard reason.
    private static let shelfPastePairTailPattern: String = {
        let same = "(?:mi|go|ja|je|to|tam|prosze|z (?:jego )?(?:opisem|podpisem)|\(shelfKnownPlacePattern))"
        return #"^(?: \#(same)\b)*(?:$| \#(shelfConnectorPattern)\b| \#(shelfOtherDestinationPattern))"#
    }()

    /// Units that may follow the operation, each matched at the start of the remaining words (`reasonsAfterOperation`).
    private static let shelfPlaceUnitPattern = "^" + shelfCurrentPlacePattern + "(?= |$)"
    private static let shelfAnchorUnitPattern: String = {
        let source = "z (?:(?:mojej|tej|naszej) )?(?:polki|polka)(?: hyperglide)?"
        return "^(?:\(source)|\(shelfDestinationPattern)|\(shelfThreadPattern))(?= |$)"
    }()
    private static let shelfFillerUnitPattern: String = {
        let caption = "(?:razem |wraz )?z (?:jego |tym )?(?:opisem|podpisem)"
        return "^(?:prosze|mi|ten|teraz|nr|numer|po prostu|\(caption)|\(shelfMonthPattern))(?= |$)"
    }()
    /// Common orders that are none of the three operations. The endings are those of an imperative (“zapisz”, “kliknij”,
    /// “przygotuj”); the listed words have no such ending.
    private static let shelfOrderPattern = #"^(?:\w+(?:pisz|nij|uj)|dodaj|podaj|oddaj|nagraj|odczytaj|czekaj|poczekaj|zrob|zmien"#
        + "|zamien|popraw|sprawdz|znajdz|stworz|utworz|uruchom|odpal|wlacz|wylacz|przelacz|przesun|przetlumacz|streszcz"
        + "|powiedz|zadzwon|przejdz|wroc|odloz|schowaj|ukryj|obroc|skroc|ocen|porownaj|usun|policz|powieksz|pomniejsz"
        + "|zmniejsz|wyczysc)$"
    /// The denominator of a fraction, by the endings of an ordinal: “setną”, “trzecich”, “czwarte”, “dwudziestej”.
    private static let shelfDenominatorPattern =
        #"^(?:drug(?:a|ie|iej|ich)|trzeci(?:a|e|ej|ch)|(?:czwart|piat|szost|siodm|osm|dziewiat"#
        + #"|\w*(?:dziesiat|nast|dziest|setn|tysieczn|milionow))(?:a|e|ej|ych))$"#

    private static func isShelfNonVerb(_ word: String) -> Bool {
        shelfNonVerbWords.contains(word) || shelfEntryNouns.contains(word) || shelfPluralNouns.contains(word)
            || isShelfNumberToken(word)
    }

    /// Tells whether `text` is a qualified request and which hard reasons it has (D1a). `isFromAssistantShortcut`: the text
    /// is the expansion of the user's own shortcut to the assistant (`AppSettings.isAssistantShortcut`).
    static func assessShelfRequest(_ text: String, isFromAssistantShortcut: Bool) -> ShelfRequestAssessment {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenize(original)
        let collapsed = collapseHyphenatedOrdinals(words: tokens.map(\.normalized), tokens: tokens, original: original)
        let phrase = shelfRequestPhrase(collapsed)
        // “… bez wysyłania” at the end only repeats what always holds, so it is no negation.
        .replacingOccurrences(of: shelfSafeSuffixPattern, with: "", options: .regularExpression)
        let words = phrase.split(separator: " ").map(String.init)
        let isFromShelf = namesShelfAsSource(words) && !namesOtherSource(tokens, original: original)

        let isQualified = !isFromAssistantShortcut
            && tokens.first?.range.lowerBound == original.startIndex
            && isFromShelf
            && words.contains { shelfEntryNouns.contains($0) }
            && firstVerbIsShelfOperation(words)

        var reasons: Set<ShelfRequestAssessment.HardReason> = []
        if containsNegation(words) { reasons.insert(.negation) }
        if matches(phrase, shelfSendingPattern) || original.contains(where: { "⏎↵↩".contains($0) }) { reasons.insert(.sending) }
        if hasUnusableNumber(words) || hasNegativeShelfNumber(original) { reasons.insert(.unusableNumber) }
        if original.contains(":") || hasQuotedShelfArgument(original) { reasons.insert(.quoteOrColon) }
        if words.filter({ shelfEntryNouns.contains($0) }).count > 1
            || words.contains(where: { shelfPluralNouns.contains($0) }) { reasons.insert(.severalEntries) }
        switch parse(text) {
        case .clarifyPasteSource?, .clarifyNote?, .clarifyShelfPaste?: reasons.insert(.grammarHint)
        default: break
        }
        if words.contains(where: { ["spolki", "spulki"].contains($0) }) { reasons.insert(.misheardShelf) }
        if isFromShelf, matches(phrase, shelfOtherDestinationPattern) { reasons.insert(.otherDestination) }
        if matches(phrase, #"\b"# + ontoShelfPattern) { reasons.insert(.ontoShelf) }
        if isUnpoliteQuestion(original, words: words) || isQuestionOrClause(words) { reasons.insert(.questionOrClause) }
        if matches(phrase, #"\bnow(?:y|ego|ym) wat(?:ek|ku)\b"#), !words.contains("t3") {
            reasons.insert(.newThreadWithoutT3)
        }
        // “screen 1 i tekst 2” is refused as such; it asks for no other action.
        let hasMoreEntries = !reasons.isDisjoint(with: [.severalEntries, .unusableNumber])
        if words.indices.contains(where: { startsSecondAction(at: $0, in: words, hasMoreEntries: hasMoreEntries) }) {
            reasons.insert(.secondAction)
        }
        if isFromShelf {
            reasons.formUnion(reasonsAfterOperation(in: words, boundaries: shelfBoundaries(tokens, original: original),
                                                    descriptions: instrumentalWords(tokens, original: original)))
        }
        if words.contains(where: { shelfOtherVerbs.contains($0) }) { reasons.insert(.otherVerb) }
        return ShelfRequestAssessment(isQualified: isQualified, hardReasons: reasons)
    }

    /// The words with the wake phrase dropped and the Shelf, “wklej” and T3 spelled one way.
    private static func shelfRequestPhrase(_ words: [String]) -> String {
        normalizeShelfT3Destinations(
            normalizeShelfRequestPrefix(words)
                .replacingOccurrences(of: #"\bpul(k[aei]|ce)\b"#, with: "pol$1", options: .regularExpression)
                .replacingOccurrences(of: #"\bw klej\b"#, with: "wklej", options: .regularExpression),
            allowBareTeTrzy: true
        )
    }

    /// The indices, in the words of `shelfRequestPhrase`, before which the user paused: a comma, a full stop, a semicolon
    /// and the like. The dot of an ordinal (“2. wpis”) is no pause.
    private static func shelfBoundaries(_ tokens: [Token], original: String) -> Set<Int> {
        var boundaries: Set<Int> = []
        for index in tokens.indices.dropFirst() {
            let previous = tokens[index - 1], next = tokens[index].normalized
            let gap = original[previous.range.upperBound..<tokens[index].range.lowerBound]
            guard gap.contains(where: { ",.;!…—–()\n".contains($0) }) || gap.contains(" - ") else { continue }
            if gap.hasPrefix("."), isNumericOrDecimalToken(previous.normalized),
               shelfEntryNouns.contains(next) || shelfPluralNouns.contains(next) { continue }
            // The words before the pause, counted after the same rewriting. The last one only keeps “proszę” in place.
            let before = Array(tokens[..<index])
            let words = collapseHyphenatedOrdinals(words: before.map(\.normalized), tokens: before, original: original) + ["x"]
            boundaries.insert(shelfRequestPhrase(words).split(separator: " ").count - 1)
        }
        return boundaries
    }

    /// “z wykresem”, “z mapą”: the instrumental describes the entry, while the genitive (“z pliku”) names a source. The
    /// endings are read before diacritics are dropped, because “mapą” and “maila” would look alike.
    private static func isInstrumental(_ token: Token, original: String) -> Bool {
        let word = original[token.range].lowercased().precomposedStringWithCanonicalMapping
        return word.count > 2 && ["em", "ą", "ami", "ymi", "imi", "ym", "im"].contains { word.hasSuffix($0) }
    }

    private static func instrumentalWords(_ tokens: [Token], original: String) -> Set<String> {
        Set(tokens.filter { isInstrumental($0, original: original) }.map(\.normalized))
    }

    /// “z” or “ze” before anything but the Shelf and a description of the entry: the source is another one, or unclear.
    private static func namesOtherSource(_ tokens: [Token], original: String) -> Bool {
        tokens.indices.contains { index in
            guard ["z", "ze"].contains(tokens[index].normalized) else { return false }
            var next = index + 1
            if next + 1 < tokens.count, ["mojej", "tej", "naszej", "jego", "tym"].contains(tokens[next].normalized) { next += 1 }
            guard next < tokens.count else { return true }
            return !["polki", "polka", "pulki", "pulka"].contains(tokens[next].normalized)
                && !isInstrumental(tokens[next], original: original)
        }
    }

    /// Reads what follows the first operation. Until the source, a place or a pause the entry may be described freely
    /// (“screen o sprzedaży”), only not with another order. After it every word must belong to a known continuation: the
    /// source, a place, the caption or “z” with a description. `descriptions` are the words in the instrumental.
    private static func reasonsAfterOperation(in words: [String], boundaries: Set<Int>,
                                              descriptions: Set<String>) -> Set<ShelfRequestAssessment.HardReason> {
        let operations = shelfRequestForms.operations
        func isEntry(_ word: String) -> Bool { shelfEntryNouns.contains(word) || shelfPluralNouns.contains(word) }
        guard let operation = words.firstIndex(where: { operations.contains($0) }) else { return [] }
        var hasEntry = words[..<operation].contains(where: isEntry)
        var isClosed = false
        var hasSource = false // “Wklej z półki. Obróć screen 2”: a pause after the source ends the command too.
        var placeEnd: Int?
        var index = operation + 1
        while index < words.count {
            let word = words[index]
            let rest = words[index...].joined(separator: " ")
            func length(_ pattern: String) -> Int {
                rest.range(of: pattern, options: .regularExpression).map { rest[$0].split(separator: " ").count } ?? 0
            }
            if hasEntry || hasSource, boundaries.contains(index) { isClosed = true }

            if length("^" + shelfConnectorPattern + "(?= |$)") > 0 {
                // `startsSecondAction` checks everything after a connector. Only “skopiuj i wklej screen 2” goes on.
                guard !hasEntry, ["i", "oraz"].contains(word),
                      isTakeAndPaste(before: words[..<index], next: Array(words[(index + 1)...])),
                      let paste = words[(index + 1)...].firstIndex(where: { operations.contains($0) }) else { return [] }
                index = paste + 1
                continue
            }
            // Each of these is a hard reason already, and what follows belongs to it.
            if negationTokens.contains(word) { return [] }
            if ["jak", "gdzie", "ze", "zeby"].contains(word),
               words[(index + 1)...].contains(where: { operations.contains($0) }) { return [] }

            let place = length(shelfPlaceUnitPattern)
            if place > 0 {
                index += place
                // “wklej tu drugi screen”: before the entry only a named field must stand alone.
                if hasEntry || word == "w" { placeEnd = index }
                if hasEntry { isClosed = true }
                continue
            }
            let anchor = length(shelfAnchorUnitPattern)
            if anchor > 0 {
                index += anchor
                hasSource = true
                if hasEntry { isClosed = true }
                continue
            }
            let filler = length(shelfFillerUnitPattern)
            if filler > 0 {
                index += filler
                continue
            }
            if isEntry(word) || isShelfNumberToken(word) {
                hasEntry = hasEntry || isEntry(word)
                index += 1
                continue
            }
            if ["z", "ze"].contains(word) {
                let described = words[(index + 1)...].prefix { descriptions.contains($0) }.count
                if described > 0 {
                    index += described + 1
                    continue
                }
            }
            if shelfDestinationPrepositions.contains(word) { // Another destination, or cut off before it was named.
                return index + 1 == words.count ? [.otherDestination] : []
            }
            if operations.contains(word) || matches(word, shelfOrderPattern) { return [.secondAction] }
            if index == placeEnd, !boundaries.contains(index) { return [.otherDestination] } // “w to pole Safari”
            if isClosed { return [.secondAction] }
            index += 1
        }
        return []
    }

    private static func matches(_ phrase: String, _ pattern: String) -> Bool {
        phrase.range(of: pattern, options: .regularExpression) != nil
    }

    /// The number of words of the introduction at `index`, 0 without one.
    private static func shelfIntroductionLength(at index: Int, in words: [String]) -> Int {
        shelfRequestForms.introductions.first { words[index...].starts(with: $0) }?.count ?? 0
    }

    /// The index of the first word after the introductions.
    private static func shelfRequestStart(in words: [String]) -> Int {
        var start = 0
        while start < words.count {
            let introduction = shelfIntroductionLength(at: start, in: words)
            guard introduction > 0 else { break }
            start += introduction
        }
        return start
    }

    /// The Shelf is named as the source in one of three ways: “z [mojej] półki”, its mishearing “z półką” right after the
    /// number of an entry (“wpis 3 z półką”, never “zdjęcie z półką”), or “Półka, wklej …” at the start.
    private static func namesShelfAsSource(_ words: [String]) -> Bool {
        guard !words.contains(where: { clipboardWords.contains($0) }) else { return false }
        let forms = shelfRequestForms
        let start = shelfRequestStart(in: words)
        if start + 1 < words.count, words[start] == "polka",
           forms.operations.contains(words[start + 1]) || shelfIntroductionLength(at: start + 1, in: words) > 0 {
            return true
        }
        return words.indices.contains { index in
            let isGenitive = words[index] == "polki"
            guard isGenitive || words[index] == "polka" else { return false }
            var source = index - 1
            if isGenitive, source > 0, ["mojej", "tej", "naszej"].contains(words[source]) { source -= 1 }
            guard source >= 0, words[source] == "z",
                  isGenitive || (source > 0 && isShelfNumberToken(words[source - 1])) else { return false }
            guard index + 1 < words.count else { return true }
            let next = words[index + 1]
            return wordsAfterShelfSource.contains(next) || shelfEntryNouns.contains(next) || shelfPluralNouns.contains(next)
                || isShelfNumberToken(next) || forms.operations.contains(next)
                || shelfIntroductionLength(at: index + 1, in: words) > 0
        }
    }

    private static func firstVerbIsShelfOperation(_ words: [String]) -> Bool {
        var index = 0
        while index < words.count {
            if shelfRequestForms.operations.contains(words[index]) { return true }
            let introduction = shelfIntroductionLength(at: index, in: words)
            guard introduction > 0 || isShelfNonVerb(words[index]) else { return false }
            index += max(introduction, 1)
        }
        return false
    }

    private static func hasUnusableNumber(_ words: [String]) -> Bool {
        let numbers = words.filter(isShelfNumberToken)
        // “jedna druga”, “dwie trzecie”: these forms are no position on their own.
        let feminine = words.filter { ["jedna", "jedno", "dwie"].contains($0) }
        // “jedną setną”, “dziesiątą część”: a counted ordinal is a denominator, also one too high for a position.
        let hasDenominator = words.indices.dropLast().contains { index in
            let next = words[index + 1]
            let isCount = ["jedna", "jedno", "dwie"].contains(words[index]) || isNumericOrDecimalToken(words[index])
                || shelfCardinalPosition(words[index]) != nil
            return isCount && matches(next, shelfDenominatorPattern)
                || ["czesc", "czesci"].contains(next) && matches(words[index], shelfDenominatorPattern)
        }
        return hasDenominator || numbers.count + feminine.count > 1 || words.contains { shelfFractionWords.contains($0) }
            || numbers.contains { (Int($0) ?? shelfCardinalPosition($0) ?? shelfOrdinalPosition($0) ?? 0) == 0 }
    }

    /// A question mark anywhere, except the one closing “Czy możesz …?” or “Możesz …?”.
    private static func isUnpoliteQuestion(_ original: String, words: [String]) -> Bool {
        guard let mark = original.firstIndex(where: { $0 == "?" || $0 == "？" }) else { return false }
        let isPolite = words[..<shelfRequestStart(in: words)].contains("mozesz")
        return !isPolite || original[mark...].contains { isWordCharacter($0) }
    }

    private static func isQuestionOrClause(_ words: [String]) -> Bool {
        let start = shelfRequestStart(in: words)
        if shelfQuestionOpenings.contains(where: { words[start...].starts(with: $0) }) { return true }
        // A polite “czy możesz” is an introduction. Any other “czy” asks or offers a choice (“…, czy lepiej poczekać?”).
        if words[start...].contains("czy") { return true }
        guard let operation = words.lastIndex(where: { shelfRequestForms.operations.contains($0) }) else { return false }
        // “że” is normalized to “ze”. The preposition “ze” is never needed before the verb of a request.
        return words[..<operation].contains { ["jak", "gdzie", "ze", "zeby"].contains($0) }
    }

    /// The word at `index` connects something to the request. Only two complete constructions are the same action: the
    /// caption of the entry (`shelfCaptionTailPattern`) and “weź/skopiuj … i wklej”. Everything else is a second one.
    private static func startsSecondAction(at index: Int, in words: [String], hasMoreEntries: Bool) -> Bool {
        let phrase = words[index...].joined(separator: " ")
        guard let connector = phrase.range(of: "^" + shelfConnectorPattern + #"\b"#, options: .regularExpression) else {
            return false
        }
        let next = phrase[connector.upperBound...].split(separator: " ").map(String.init)
        if matches(next.joined(separator: " "), shelfCaptionTailPattern) { return false }
        if ["i", "oraz"].contains(words[index]), isTakeAndPaste(before: words[..<index], next: next) { return false }
        guard hasMoreEntries, let word = next.first else { return true }
        return !(shelfEntryNouns.contains(word) || shelfPluralNouns.contains(word) || isShelfNumberToken(word))
    }

    /// “Weź screen 2 z półki” + “wklej [go] [tutaj]”, or “weź” + “wklej screen 2 z półki”.
    private static func isTakeAndPaste(before: ArraySlice<String>, next: [String]) -> Bool {
        let forms = shelfRequestForms
        let rest = next.drop { ["mi", "prosze"].contains($0) }
        guard let verb = rest.first, forms.paste.contains(verb),
              before.contains(where: { $0 == "wez" || forms.copy.contains($0) }),
              before.allSatisfy({ word in
                  forms.copy.contains(word) || isShelfNonVerb(word) || forms.introductions.contains { $0.contains(word) }
              }) else { return false }
        guard before.contains(where: { isShelfNonVerb($0) }) else { return true }
        return matches(rest.dropFirst().map { " " + $0 }.joined(), shelfPastePairTailPattern)
    }
}

// MARK: - What the model's answer has to agree with (spec 2026-12-22, D1)

/// What a qualified request says by itself, read without the model. The answer is compared with it, so that neither a caption
/// nor a mistake of the model changes the command, the destination or the entry.
struct ShelfRequestFacts: Equatable, Sendable {
    enum Operation: Sendable {
        case paste, copy, show

        /// The group of commands it belongs to in Settings.
        var family: CommandFamily {
            switch self {
            case .paste: return .shelfT3
            case .copy: return .recall
            case .show: return .show
            }
        }
    }

    enum Destination: Sendable { case here, t3, t3New }

    let operation: Operation
    /// Which entries the noun allows, and the list its number counts.
    let scope: NoteCommand.PositionScope
    /// Nil when the sentence names no number; “ostatni” is 1.
    let number: Int?
    let destination: Destination
    /// “do obecnego wątku w T3”: only the T3 Code already in front.
    let isCurrentThread: Bool
    let hasCaption: Bool
}

extension GlideVoiceCommand {
    private static let shelfImageNouns: Set<String> = [
        "screen", "screena", "screenu", "screenshot", "screenshota", "skrin", "skrina", "zrzut", "zrzutu",
        "obraz", "obrazu", "obrazek", "obrazka", "zdjecie",
    ]
    private static let shelfTextNouns: Set<String> = ["tekst", "tekstu", "text", "textu"]
    private static let shelfCaptionWords: Set<String> = ["opis", "opisu", "opisem", "podpis", "podpisu", "podpisem"]
    /// Words that point at an entry in a way that can't be checked: numbers in forms `isShelfNumberToken` doesn't read and
    /// places relative to another entry. “drugi od końca” would even pass for the second one.
    private static let shelfUncheckedPositionPattern: String = {
        let endings = "(?:y|i|a|e|ego|iego|emu|iemu|ym|im|ej|iej|ych|ich|ymi|imi)"
        let forms: [String] = [
            "(?:pierwsz|drug|trzec|czwart|piat|szost|siodm|osm|dziewiat|dziesiat|ostatn|najnowsz|setn)" + endings,
            "jedn(?:a|o|e|ego|emu|ym|ej|ych)",
            "dwie|dwoch|dwom|dwoma|trzech|trzem|trzema|czterech|czterem|czterema",
            "pieciu|szesciu|siedmiu|osmiu|dziewieciu|dziesieciu",
            "(?:jedyn|dwoj|troj|czwor|piat|szost|siodem|osem|dziewiat|dziesiat)k(?:a|e|i|o|ie)",
            #"\w+(?:nascie|nast\w*|dziesci|dziesiat|dziest\w*)"#,
            "sto|dwiescie|trzysta|czterysta|(?:piec|szesc|siedem|osiem|dziewiec)set",
            #"tysi[ae]c\w*"#,
            #"(?:przedostatni|poprzedni|kolejn|nastepn|najstarsz|starsz|nowsz|najswiezsz|wczesniejsz|pozniejsz|srodkow)\w*"#,
            "ostatnio|konca|koncu|poczatku|para|pare|kilka|oba|obie|wszystkie|wszystko",
        ]
        return "^(?:" + forms.joined(separator: "|") + ")$"
    }()

    private static let shelfCaptionUnitPattern = "^(?:(?:razem |wraz )?z (?:jego |tym )?(?:opisem|podpisem)"
        + "|(?:i|oraz|plus) (?:jego )?(?:opis|podpis))(?= |$)"

    /// The closed list of what may come right after a numbered entry: nothing, the source, a destination, the current place,
    /// the caption, “proszę” or “z” with a description. Anything else may count something other than entries.
    private static func mayFollowShelfNumber(_ next: [String], descriptions: Set<String>) -> Bool {
        let rest = Array(next.drop { $0 == "prosze" })
        guard let first = rest.first else { return true }
        if ["z", "ze"].contains(first), rest.count > 1, descriptions.contains(rest[1]) { return true }
        let phrase = rest.joined(separator: " ")
        return [shelfAnchorUnitPattern, shelfPlaceUnitPattern, shelfCaptionUnitPattern].contains { matches(phrase, $0) }
    }

    /// The facts of a request `assessShelfRequest` allows. Nil when one of them is unclear: then no answer could be checked,
    /// so the model isn't asked.
    static func shelfRequestFacts(_ text: String) -> ShelfRequestFacts? {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenize(original)
        let phrase = shelfRequestPhrase(collapseHyphenatedOrdinals(words: tokens.map(\.normalized), tokens: tokens, original: original))
            .replacingOccurrences(of: shelfSafeSuffixPattern, with: "", options: .regularExpression)
        let words = phrase.split(separator: " ").map(String.init)
        // The digit of T3 is no position.
        let said = words.filter { $0 != "t3" }

        let forms = shelfRequestForms
        let operation: ShelfRequestFacts.Operation
        let pastes = said.contains { forms.paste.contains($0) }
        let copies = said.contains { forms.copy.contains($0) }
        let shows = said.contains { forms.show.contains($0) }
        switch (pastes, copies, shows) {
        case (true, _, false): operation = .paste // “skopiuj … i wklej” is one paste.
        case (false, true, false): operation = .copy
        case (false, false, true): operation = .show
        default: return nil
        }

        let nouns = said.filter { shelfEntryNouns.contains($0) }
        guard nouns.count == 1, let noun = nouns.first else { return nil }
        let scope: NoteCommand.PositionScope = shelfImageNouns.contains(noun) ? .images
            : shelfTextNouns.contains(noun) ? .texts : .all

        let numbers = said.filter(isShelfNumberToken)
        guard numbers.count <= 1, !said.contains(where: { word in
            !isShelfNumberToken(word) && (word.contains(where: \.isNumber) || matches(word, shelfUncheckedPositionPattern))
        }) else { return nil }
        // Only a number beside the noun names the entry. In “screen z wykresem 2” it belongs to the description: what it means
        // is unclear, and it must not pass for the user's own choice of an entry.
        var parts = words
        if let screen = parts.firstIndex(where: { ["zrzut", "zrzutu"].contains($0) }), parts.indices.contains(screen + 1),
           parts[screen + 1] == "ekranu" { parts.remove(at: screen + 1) }
        guard let nounIndex = parts.firstIndex(of: noun) else { return nil }
        let number: Int?
        switch parseShelfPosition(in: parts, nounIndex: nounIndex) {
        case .valid(let position, let range):
            // “screen 2 razy”, “screen 2 kopie”: standing beside the noun doesn't make it the number of an entry.
            guard mayFollowShelfNumber(Array(parts[(range.upperBound + 1)...]),
                                       descriptions: instrumentalWords(tokens, original: original)) else { return nil }
            number = position
        case .none where numbers.isEmpty: number = nil
        case .none, .invalid: return nil
        }

        let hasCaption = said.contains { shelfCaptionWords.contains($0) }
        let isNewThread = matches(phrase, #"\bnow(?:y|ego|ym) wat(?:ek|ku)\b"#)
        let isCurrentThread = matches(phrase, #"\b"# + shelfCurrentThreadPattern + #"\b"#)
        let destination: ShelfRequestFacts.Destination
        if words.contains("t3") {
            // Only as the place to paste into (“do T3”), not as what the entry is about.
            guard operation == .paste, matches(phrase, #"\b"# + shelfDestinationPattern + #"\b"#),
                  !(isNewThread && isCurrentThread) else { return nil }
            destination = isNewThread ? .t3New : .t3
        } else {
            // A thread without T3 is no field the user works in.
            guard !said.contains("watek"), !said.contains("watku") else { return nil }
            destination = .here
        }
        // Copying takes no caption, and no answer could say that it was asked for.
        if operation == .copy, hasCaption { return nil }
        return ShelfRequestFacts(operation: operation, scope: scope, number: number, destination: destination,
                                 isCurrentThread: isCurrentThread, hasCaption: hasCaption)
    }
}
