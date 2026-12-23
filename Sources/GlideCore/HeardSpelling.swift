import Foundation

/// Polish command words that speech recognition wrote as they sound: “pokasz pułkę” for “pokaż półkę”.
///
/// Only spellings of the same sound count: ó/u, rz/ż, ch/h, ą/on and ę/en before a stop, a voiced consonant that loses its
/// voice at the end of a word or before a voiceless one, and w or rz after a voiceless one (“otfusz”). “Pukasz” and “pokażę”
/// sound different, so they stay. It is tried only after the words as written meant nothing; the grammars stay the only judges
/// of what a command is.
public enum HeardSpelling {
    /// `text` with every misspelled command word spelled right and everything between the words kept, or nil when there is
    /// none. The words keep their number and order. It also touches dictated words, so read only the command from it.
    public static func corrected(_ text: String) -> String? {
        var result = "", word = "", hasChanged = false
        func endWord() {
            let command = commandWord(soundingLike: word)
            hasChanged = hasChanged || command != nil
            result += command ?? word
            word = ""
        }
        for character in text {
            if character.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) {
                word.append(character)
            } else {
                endWord()
                result.append(character)
            }
        }
        endWord()
        return hasChanged ? result : nil
    }

    /// Neither a question nor a quotation: in those the words are left as written.
    public static func isPlain(_ text: some StringProtocol) -> Bool {
        !text.unicodeScalars.contains { $0 == "?" || $0 == "？" || $0 == "`" || $0.properties.isQuotationMark }
    }

    private static func commandWord(soundingLike heard: String) -> String? {
        let word = heard.lowercased().precomposedStringWithCanonicalMapping
        guard !word.isEmpty else { return nil }
        // Written without any Polish letter, a word may have lost them.
        guard word.allSatisfy(\.isASCII) else {
            return wordsBySound[sound(word)].flatMap { folded($0) == folded(word) ? nil : $0 }
        }
        return knownWords.contains(word) ? nil : wordsByFoldedSound[folded(sound(word))]
    }

    // MARK: - Sound

    private static let digraphs = ["ch": "h", "rz": "ż", "sz": "sz", "cz": "cz", "dz": "dz", "dź": "dź", "dż": "dż"]
    private static let devoiced = [
        "b": "p", "d": "t", "g": "k", "w": "f", "z": "s", "ź": "ś", "ż": "sz", "dz": "c", "dź": "ć", "dż": "cz",
    ]
    private static let voiceless: Set<String> = ["p", "t", "k", "f", "s", "ś", "sz", "c", "ć", "cz", "h"]
    private static let stops: Set<String> = ["t", "d", "k", "g", "c", "dz", "ć", "dź", "cz", "dż"]

    /// The same for every spelling of one pronunciation. `word` is lowercase.
    static func sound(_ word: String) -> String {
        let letters = Array(word)
        var sounds: [String] = []
        var index = 0
        while index < letters.count {
            if index + 1 < letters.count, let one = digraphs[String(letters[index...(index + 1)])] {
                sounds.append(one)
                index += 2
            } else {
                sounds.append(letters[index] == "ó" ? "u" : String(letters[index]))
                index += 1
            }
        }
        for index in sounds.indices.dropFirst() where ["w", "ż"].contains(sounds[index]) && voiceless.contains(sounds[index - 1]) {
            sounds[index] = devoiced[sounds[index]]!
        }
        for index in sounds.indices.reversed() {
            let next = index + 1 < sounds.count ? sounds[index + 1] : nil
            if let quiet = devoiced[sounds[index]], next.map(voiceless.contains) ?? true { sounds[index] = quiet }
            guard let vowel = ["ą": "o", "ę": "e"][sounds[index]] else { continue }
            if let next {
                if stops.contains(next) { sounds[index] = vowel + "n" } else if ["p", "b"].contains(next) { sounds[index] = vowel + "m" }
            } else if vowel == "e" {
                sounds[index] = vowel
            }
        }
        return sounds.joined()
    }

    /// Without Polish letters, as the grammars compare words.
    static func folded(_ word: String) -> String {
        word.replacingOccurrences(of: "ł", with: "l").folding(options: .diacriticInsensitive, locale: Locale(identifier: "pl_PL"))
    }

    // MARK: - Words

    private static let knownWords = Set(words.map(folded))
    private static let wordsBySound = Dictionary(words.map { (sound($0), $0) }, uniquingKeysWith: { first, _ in first })
    private static let wordsByFoldedSound = Dictionary(words.map { (folded(sound($0)), $0) }, uniquingKeysWith: { first, _ in first })

    /// The words of the Polish commands (`GlideVoiceCommand`, `ScreenStudioCommand`, `InstantCommands`), spelled right.
    /// A new command needs its words here; a test compares them with the catalog and the phrase tables. The negations
    /// are here too, so that “bes” still refuses.
    static let words: [String] = """
        nie bez niech nigdy anuluj odwołaj przestań zostaw stop zamiast
        a i z ze w we na do od po o u dla nad pod przed przez za oraz plus lub albo ale potem następnie czy jak jest są co mam
        mi mnie się go ja to tam tu tutaj teraz ten ta te tej tego tym mój moja moje mojej nasz nasza nasze naszej jego jaki jakie
        proszę hej no okej ok dobra możesz razem wraz jako raz

        półka półkę półki półce okno zawartość wpis wpisu tekst tekstu element notatka notatkę notatki notatek notatkach
        screen screena screenshot zrzut ekran ekranu obraz obrazek zdjęcie grafikę opis opisem podpis podpisem załącznik
        zaznaczenie zaznaczony schowek schowka schowaj numer nr
        zapisz zapisać dodaj wrzuć odłóż wklej wkleić wstaw przenieś załącz dołącz skopiuj kopiuj skopiować weź pobierz
        wybierz zaznacz zaznaczyć pokaż pokazać wyświetl wyświetlić otwórz otworzyć utwórz wyślij wysyłaj wysyłania

        nowy nowa nowe nowego nowym obecnego obecnym obecna bieżącego bieżącym bieżąca aktywna wątek wątku
        code kod beta trzy hyperglide ustawienia prompt wiadomość nim
        przygotuj wpisz napisz odpal odpalić uruchom uruchomić włącz włączyć przełącz przełączyć przejdź przejść wróć

        ukryj zwiń pasek paska wyczyść usuń skasuj zresetuj resetuj adnotacje rysunki
        rozmowa rozmowę rozmowy rozmów czatu historia historię konwersacje rozpocznij zakończ wyłącz zacznij zacznijmy
        zaczynamy nowo zrób stwórz daj
        komendy komend polecenia głosowe głosowa pomoc lista

        nagrywanie nagrywania nagranie nagrywać nagrywaj nagrywam start uruchom studio
        wstrzymaj zatrzymaj pauza pauzuj zapauzuj odpauzuj wznów wznowienie kontynuuj
        marker markera znacznik postaw skończ koniec status stan trwa panel kontrolki

        zmień model modelu ustaw wracaj powrót użyj astra astrę astry sonnet sonneta opus opusa haiku codex claude
        analizy analizę wideo dźwięku obrazu audio
        effort poziom wysiłek wysiłku rozumowanie rozumowania myślenie myślenia zwiększ zmniejsz przestaw
        niski niska niskie nisko mały mała małe lekki minimalny minimalne minimum średni średnia średnie średniej średnio
        umiarkowany normalny standardowy wysoki wysoka wysokie wysoko duży głęboki bardzo ekstra ultra persistent ciągły
        maks max maksymalny maksymalna maksymalne maksimum

        cofnij cofnąć ponów ponowić wszystko całość znajdź szukaj wyszukaj znaleźć powiększ przybliż powiększyć przybliżyć
        pomniejsz oddal pomniejszyć oddalić widok karta kartę karty zakładka zakładkę zakładki zamknij zamknąć zamknięta
        zamknięcie ponownie przywróć następna następnej kolejna poprzednia poprzedniej wcześniejsza
        odśwież odświeżyć przeładuj przeładować strona stronę strony wstecz przodu naprzód dalej idź
        jeszcze więcej trochę odrobinę kawałek lekko mocno dużo szybko dół dołu górę góry przewiń przewinąć zjedź
        wejdź wejść aplikację

        wszystkie wszystkich ustawień ustawienie preferencje preferencji plik pliki pliku plików folder foldery folderu
        folderów katalog katalogu kart okna okien link linki linków stron dokument dokumenty dokumentu dokumentów efekt efekty
        efektów tryb trybu maila nowej następny następne następnego kolejny kolejne kolejnego kolejnej poprzedni poprzednie
        poprzedniego ostatniej pierwszej gdzie kiedy

        ostatni ostatnia ostatnie ostatniego drugi druga drugie drugiego trzeci trzecia trzecie trzeciego
        zero jeden dwa cztery pięć sześć siedem osiem dziewięć dziesięć jedenaście dwanaście trzynaście czternaście
        piętnaście szesnaście siedemnaście osiemnaście dziewiętnaście dwadzieścia
        """.split(whereSeparator: \.isWhitespace).map(String.init) + [
            "zerow", "najnowsz", "pierwsz", "czwart", "piąt", "szóst", "siódm", "ósm", "dziewiąt", "dziesiąt", "jedenast",
            "dwunast", "trzynast", "czternast", "piętnast", "szesnast", "siedemnast", "osiemnast", "dziewiętnast", "dwudziest",
        ].flatMap { stem in ["y", "a", "e", "ego"].map { stem + $0 } }
}
