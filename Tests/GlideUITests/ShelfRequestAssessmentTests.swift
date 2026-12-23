import XCTest
@testable import Glide

/// The two tables of D1a, row by row.
@MainActor
final class ShelfRequestAssessmentTests: XCTestCase {
    private typealias Reason = ShelfRequestAssessment.HardReason

    private func assess(_ text: String, isFromAssistantShortcut: Bool = false) -> ShelfRequestAssessment {
        GlideVoiceCommand.assessShelfRequest(text, isFromAssistantShortcut: isFromAssistantShortcut)
    }

    /// Exactly these hard reasons, so none of them follows from a neighbouring row.
    private func assertReasons(_ cases: [(String, Set<Reason>)], file: StaticString = #filePath, line: UInt = #line) {
        for (text, reasons) in cases {
            let assessment = assess(text)
            XCTAssertEqual(assessment.hardReasons, reasons, text, file: file, line: line)
            XCTAssertFalse(assessment.allowsInterpretation, text, file: file, line: line)
        }
    }

    private func assertUnqualified(_ texts: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in texts {
            XCTAssertEqual(assess(text), .init(isQualified: false, hardReasons: []), text, file: file, line: line)
        }
    }

    private func assertAllowed(_ texts: [String], file: StaticString = #filePath, line: UInt = #line) {
        for text in texts {
            let assessment = assess(text)
            XCTAssertEqual(assessment, .init(isQualified: true, hardReasons: []), text, file: file, line: line)
            XCTAssertTrue(assessment.allowsInterpretation, text, file: file, line: line)
        }
    }

    // MARK: Qualified request

    func testQualifiedRequestsOfTheThreeOperations() {
        assertAllowed([
            "Weź, proszę, wklej screen jeden z półki",
            "Dobra, słuchaj, wklej mi drugi zrzut ekranu z mojej półki",
            "Czy możesz mi wkleić tekst 2 z półki do T3 Code?",
            "Chciałbym skopiować ostatni wpis z półki",
            "Możesz wyświetlić obraz numer trzy z pułki",
            "No to weź pokaż zdjęcie z półki",
            "Hej Hyperglide, chcę zaznaczyć notatkę z półki",
            "Półka, wklej screen 2",
            "Drugi screen z półki wklej do te trzy kod",
            "Weź w klej screen 2 z opisem z półki do nowego wątku w T3",
            "Weź, proszę, przenieś wpis 3 z półką",
        ])
    }

    /// The lists are written out here, so that a word added to or dropped from the constant is noticed.
    func testEveryListedVerbFormQualifiesAfterAnIntroduction() {
        let paste: Set<String> = ["wklej", "wkleic", "wklei", "wklejaj", "wstaw", "wstawic", "wrzuc", "wrzucic", "przenies",
                                  "przeniesc", "zalacz", "zalaczyc", "dolacz", "dolaczyc"]
        let copy: Set<String> = ["skopiuj", "skopiowac", "kopiuj", "kopiowac", "pobierz", "pobrac"]
        let show: Set<String> = ["pokaz", "pokazac", "pokazuj", "wyswietl", "wyswietlic", "wyswietlaj", "otworz", "otworzyc",
                                 "otwieraj", "wybierz", "wybrac", "zaznacz", "zaznaczyc"]
        let introductions = ["no to", "no", "okej", "ok", "dobra", "czy mozesz", "mozesz", "wez", "prosze", "sluchaj", "chce",
                             "chcialbym", "chcialabym", "hej", "hyperglide"]
        let forms = GlideVoiceCommand.shelfRequestForms
        XCTAssertEqual(forms.paste, paste)
        XCTAssertEqual(forms.copy, copy)
        XCTAssertEqual(forms.show, show)
        XCTAssertEqual(forms.introductions.map { $0.joined(separator: " ") }, introductions)
        for verb in paste.union(copy).union(show) {
            XCTAssertTrue(assess("Weź, proszę, \(verb) screen 2 z półki").allowsInterpretation, verb)
        }
        for introduction in introductions {
            XCTAssertTrue(assess("\(introduction) wklej screen 2 z półki").allowsInterpretation, introduction)
        }
        for verb in ["wez", "zapisz", "napisz", "wkleje", "przygotuj"] {
            XCTAssertFalse(assess("Weź, proszę, \(verb) screen 2 z półki").isQualified, verb)
        }
    }

    func testOnlyAClosedNamingOfTheShelfIsASource() {
        assertAllowed(["Wklej screen 2 z półki", "Wklej screen 2 z mojej półki", "Wklej screen z wykresem z tej półki",
                       "Półka, wklej screen 2", "Okej, półka, weź wklej screen 2", "Przenieś wpis 3 z półką"])
        assertUnqualified(["Pokaż obraz zatytułowany Półka", "Wklej tekst o mojej półce, Półka",
                           "Pokaż zdjęcie z półką", "Pokaż zdjęcie z półką sklepową", "Pokaż zdjęcie 2 z półką sklepową",
                           "Pokaż zdjęcie z półki sklepowej", "Wklej screen 2 z półki, zapisz plik"])
    }

    func testMissingShelfEntryOrOperationAndConflictingSourcesDoNotQualify() {
        assertUnqualified([
            "Skopiuj tekst ze schowka, Półka",
            "Półka, wklej tekst ze schowka",
            "Wklej tekst z półki, ten ze schowka",
            "Weź, proszę, wklej screen jeden",
            "Weź, proszę, wklej screen 4 do Safari",
            "Weź, proszę, wklej to z półki",
            "Weź, proszę, pokaż półkę",
            "Weź screen 2 z półki",
            "Zapisz screen 2 z półki",
            "- wklej screen 2 z półki",
            "Półka, wklej tekst z pliku",
            "Półka, wklej tekst z maila",
            "Półka, skopiuj screen z pulpitu",
            "Wklej tekst z pliku z półki",
        ])
        // Since ticket 38 the grammar has a hint for this future form; the request still does not qualify.
        XCTAssertFalse(assess("Wkleję screen 2 z półki").isQualified)
        XCTAssertFalse(assess("Wkleję screen 2 z półki").allowsInterpretation)
    }

    func testTextFromAnAssistantShortcutNeverQualifies() {
        let text = "Weź, proszę, wklej screen jeden z półki"
        XCTAssertTrue(assess(text).isQualified)
        XCTAssertEqual(assess(text, isFromAssistantShortcut: true), .init(isQualified: false, hardReasons: []))
    }

    // MARK: Hard reasons

    func testNegationIsAHardReason() {
        assertReasons([("Nie wklejaj screena 4 z półki", [.negation]),
                       ("Weź, proszę, nie wklejaj screena 4 z półki", [.negation]),
                       ("Nie wklejaj screena 4 z półki bez wysyłania", [.negation]),
                       ("Weź, proszę, wklej screen 1 z półki bez opisu", [.negation])])
    }

    func testClosingWithoutSendingIsNoNegation() {
        assertAllowed(["Weź, proszę, wklej screen 1 z półki bez wysyłania", "Wklej screen 4 z półki do T3 bez wysyłania",
                       "Weź, proszę, wklej screen 1 z półki, ale nie wysyłaj tego",
                       "Weź, proszę, wklej screen 1 z półki i nic nie wysyłaj"])
    }

    func testSendingIsAHardReason() {
        assertReasons([("Weź, proszę, wklej screen 4 z półki do T3 i wyślij", [.sending, .secondAction]),
                       ("Wklej screen 4 z półki i naciśnij Enter", [.sending, .secondAction])])
    }

    func testUnusableNumberIsAHardReason() {
        assertReasons([
            ("Weź, proszę, wklej screen -4 z półki", [.unusableNumber]),
            ("Weź, proszę, wklej screen minus cztery z półki", [.unusableNumber]),
            ("Weź, proszę, wklej screen 0 z półki", [.unusableNumber]),
            ("Weź, proszę, wklej zerowy screen z półki", [.unusableNumber]),
            ("Weź, proszę, wklej screen 2,5 z półki", [.unusableNumber]),
            ("Weź, proszę, wklej drugi screen 3 z półki", [.unusableNumber]),
        ])
    }

    func testFractionInWordsIsAnUnusableNumber() {
        assertReasons([
            ("Weź, proszę, wklej pół screena z półki", [.unusableNumber]),
            ("Weź, proszę, wklej półtora screena z półki", [.unusableNumber]),
            ("Weź, proszę, wklej półtorej strony, tekst z półki", [.unusableNumber]),
            ("Weź, proszę, wklej ćwierć tekstu z półki", [.unusableNumber]),
            ("Weź, proszę, wklej połowę tekstu z półki", [.unusableNumber]),
            ("Weź, proszę, wklej jedną drugą screena z półki", [.unusableNumber]),
        ])
        assertAllowed(["Weź, proszę, wklej jedną notatkę z półki", "Weź, proszę, wklej drugą notatkę z półki"])
    }

    func testQuoteOrColonIsAHardReason() {
        assertReasons([("Zapisz na półce: kup mikrofon", [.quoteOrColon, .ontoShelf]),
                       ("Weź, proszę, wklej „screen 2” z półki", [.quoteOrColon]),
                       ("Weź, proszę, wklej screen: 2 z półki", [.quoteOrColon])])
    }

    func testSeveralEntriesAreAHardReason() {
        assertReasons([("Weź, proszę, wklej screen 1 i tekst 2 z półki", [.severalEntries, .unusableNumber]),
                       ("Weź, proszę, wklej tekst i obraz z półki", [.severalEntries]),
                       ("Weź, proszę, wklej te trzy screeny z półki", [.severalEntries]),
                       ("Weź, proszę, wklej screen 1 oraz 2 z półki", [.unusableNumber])])
    }

    /// On purpose: “zdjęcia” and “notatki” may be the genitive of one entry, but the word alone can't tell.
    func testAmbiguousPluralCountsAsSeveralEntries() {
        assertReasons([("Weź, proszę, wklej zdjęcia z półki", [.severalEntries]),
                       ("Weź, proszę, wklej notatki z półki", [.severalEntries]),
                       ("Weź, proszę, pokaż tekst notatki 2 z półki", [.severalEntries])])
        assertAllowed(["Weź, proszę, wklej zdjęcie z półki", "Weź, proszę, wklej notatkę 2 z półki"])
    }

    func testHintsOfTheGrammarAreAHardReason() {
        XCTAssertEqual(GlideVoiceCommand.parse("Wklej tekst do T3"), .clarifyPasteSource)
        XCTAssertEqual(GlideVoiceCommand.parse("Zapisz notatkę"), .clarifyNote)
        XCTAssertEqual(GlideVoiceCommand.parse("Wklej pierwszy"), .clarifyShelfPaste(scope: nil, position: 1))
        assertReasons([("Wklej tekst do T3", [.grammarHint]), ("Zapisz notatkę", [.grammarHint]),
                       ("Wklej pierwszy", [.grammarHint])])
    }

    func testMisheardShelfIsAHardReason() {
        assertReasons([("Wklej screen spółki", [.misheardShelf]), ("Weź, proszę, wklej screen spółki", [.misheardShelf])])
    }

    func testOtherDestinationIsAHardReason() {
        assertReasons([("Weź ostatni wpis z półki i wklej do Safari", [.otherDestination]),
                       ("Weź, proszę, wklej screen 2 z półki w Notatkach", [.otherDestination]),
                       ("Półka, wklej screen 2 do Safari", [.otherDestination]),
                       ("Weź, proszę, wklej screen 2 z półki pod wiadomością Ani", [.otherDestination]),
                       ("Weź, proszę, wklej screen 2 z półki we Firefoxie", [.otherDestination]),
                       ("Weź, proszę, wklej screen 2 z półki w to okno", [.otherDestination]),
                       ("Weź, proszę, wklej screen 2 z półki tutaj w Safari", [.otherDestination])])
    }

    func testTheCurrentPlaceAndT3AreNoOtherDestination() {
        assertAllowed(["Weź, proszę, wklej screen 2 z półki w to pole", "Półka, wklej screen 2 w tym polu",
                       "Weź, proszę, wklej screen 2 z półki tutaj", "Weź, proszę, wklej tu screen 2 z półki",
                       "Półka, wklej screen 2 do T3 Code", "Weź, wklej po prostu screen 2 z półki"])
    }

    func testDirectionOntoTheShelfIsAHardReason() {
        assertReasons([("Wrzuć ten screen na półkę", [.ontoShelf]),
                       ("Weź, proszę, pokaż drugi wpis na półce", [.ontoShelf]),
                       ("Weź, proszę, przenieś ten tekst do półki", [.ontoShelf])])
    }

    func testQuestionsAndSubordinateClausesExceptPoliteRequests() {
        assertReasons(["Jak", "Gdzie", "Dlaczego", "Czemu", "Kiedy", "Czy mogę", "Czy da się", "No to jak"].map {
            ("\($0) wkleić tekst z półki?", [.questionOrClause])
        })
        assertReasons([("Wkleić screen 2 z półki?", [.questionOrClause]),
                       ("Słuchaj, skopiować tekst z półki?", [.questionOrClause]),
                       ("Wklej screen? 2 z półki", [.questionOrClause]),
                       ("Możesz wkleić screen 2 z półki? Teraz", [.questionOrClause])])
        assertAllowed(["Czy możesz wkleić screen 2 z półki?", "Możesz wkleić screen 2 z półki?",
                       "Słuchaj, czy możesz skopiować tekst z półki?!"])
        assertReasons([("Pokaż mi, jak wkleić tekst 2 z półki", [.questionOrClause]),
                       ("Pokaż mi, gdzie wkleić tekst 2 z półki", [.questionOrClause]),
                       ("Napisz Ani, że ma wkleić screen 2 z półki", [.questionOrClause]),
                       ("Chcę, żeby wkleić screen 2 z półki", [.questionOrClause])])
    }

    func testNewThreadWithoutT3IsAHardReason() {
        assertReasons([("Wklej screen 2 z półki do nowego wątku", [.newThreadWithoutT3])])
        XCTAssertTrue(assess("Weź, proszę, wklej screen 2 z półki do nowego wątku w T3").allowsInterpretation)
    }

    func testSecondActionIsAHardReasonExceptTakeAndPaste() {
        assertReasons([("Napisz podsumowanie i wklej screen 2 z półki", [.secondAction]),
                       ("Weź, proszę, wklej screen 2 z półki i zapisz plik", [.secondAction]),
                       ("Weź, proszę, wklej screen 2 z półki, potem zapisz plik", [.secondAction]),
                       ("Weź, proszę, wklej screen 2 z półki, następnie zapisz plik", [.secondAction]),
                       ("Weź, proszę, pokaż screen 2 z półki i wklej", [.secondAction])])
        for text in ["Weź screen 2 z półki i wklej", "Skopiuj 2. wpis z półki i wklej go do T3 Code",
                     "Weź screen 2 i opis z półki i wklej"] {
            XCTAssertTrue(assess(text).allowsInterpretation, text)
        }
    }

    func testOnlyTheCaptionOfTheSameEntryMayFollowAConnector() {
        assertReasons([("Wklej screen 2 z półki i opis zapisz osobno", [.secondAction]),
                       ("Wklej screen 2 i opis z półki zapisz osobno", [.secondAction]),
                       ("Wklej screen 2 z półki i jego opis przetłumacz", [.secondAction]),
                       ("Wklej screen 2 z półki plus opis przetłumacz", [.secondAction]),
                       ("Wklej screen 2 z półki i z niego przygotuj raport", [.secondAction]),
                       ("Wklej screen 2 z półki oraz zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki po czym zapisz plik", [.secondAction]),
                       ("Weź screen 2 z półki i wklej raport", [.secondAction]),
                       ("Skopiuj screen 2 z półki i wklej go tutaj, potem zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki i", [.secondAction])])
        assertAllowed(["Wklej screen 2 z półki i opis", "Wklej screen 2 z półki oraz jego opis do T3",
                       "Wklej screen 2 plus opis z półki", "Weź screen 2 z półki oraz wklej go tutaj",
                       "Weź i wklej screen 2 z półki"])
    }

    // MARK: What follows the recognized command

    func testAnActionWithoutAConnectorIsASecondAction() {
        assertReasons([("Wklej screen 2 z półki tutaj, zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki tutaj, skopiuj go", [.secondAction]),
                       ("Weź i wklej screen 2 z półki tutaj, zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki tutaj. Zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki tutaj; raport gotowy", [.secondAction]),
                       ("Wklej z półki screen 2. Zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki tutaj zapisz plik", [.secondAction]),
                       ("Wklej screen 2 z półki tutaj skopiuj go", [.secondAction]),
                       ("Wklej screen 2 zapisz plik z półki", [.secondAction]),
                       ("Skopiuj i wklej screen 2 z półki tutaj, pokaż go", [.secondAction]),
                       ("Weź screen 2 z półki i wklej go tutaj, zapisz plik", [.secondAction])])
    }

    func testKnownContinuationAfterAPauseIsTheSameCommand() {
        assertAllowed(["Wklej screen 2 z półki, tutaj", "Wklej screen 2 z półki tutaj, z opisem",
                       "Wklej screen 2 z półki, do T3 Code", "Wklej screen 2 z półki tutaj, proszę",
                       "Wklej screen 2 z półki tutaj, bez wysyłania", "Wklej, proszę, 2. screen z półki",
                       "Półka, wklej screen 2, tutaj", "Weź screen 2 z półki, wklej go tutaj",
                       "Skopiuj i wklej screen 2 z półki", "Wklej z półki screen 2."])
    }

    func testFreeDescriptionOfTheEntryStillQualifies() {
        assertAllowed(["Wklej screen z wykresem z półki", "Wklej screen o sprzedaży z półki",
                       "Wklej z półki screen z mapą Krakowa", "Pokaż tekst z ładnym cytatem z mojej półki",
                       "Wklej screen z wykresem za marzec z półki"])
    }

    func testCurrentPlaceMustEndTheDestination() {
        assertReasons([("Wklej screen 2 z półki w to pole Safari", [.otherDestination]),
                       ("Wklej screen 2 z półki tutaj Safari", [.otherDestination]),
                       ("Półka, wklej w to pole Safari screen 2", [.otherDestination]),
                       ("Wklej screen 2 z półki w Hyperglide", [.otherDestination]),
                       ("Wklej screen 2 z półki za tydzień", [.otherDestination])])
        assertAllowed(["Wklej screen 2 z półki w to pole z opisem", "Półka, wklej w to pole screen 2",
                       "Wklej screen 2 z półki Hyperglide"])
    }

    func testFinalAuditCasesStopTheInterpretation() {
        var cases: [(String, Reason)] = ["obróć", "skróć", "oceń", "porównaj"].map {
            ("Wklej screen 2 \($0) raport z półki", .secondAction)
        }
        // A second sentence before the entry is named never reaches the interpretation (it does not qualify).
        XCTAssertFalse(assess("Wklej z półki. Obróć screen 2.").allowsInterpretation)
        cases += [("Wklej screen 2 z półki w to pole Hyperglide", .otherDestination),
                  ("Wklej screen 2 z półki tutaj z wysyłką", .sending),
                  ("Wklej screen 2 z półki tutaj z wysłaniem", .sending),
                  ("Wklej screen 2 z półki tutaj z automatyczną wysyłką", .sending),
                  ("Wklej screen 2 z półki tutaj. Z wysyłką.", .sending)]
        for (text, reason) in cases {
            XCTAssertTrue(assess(text).hardReasons.contains(reason), text)
            XCTAssertFalse(assess(text).allowsInterpretation, text)
        }
        assertAllowed(["Wklej screen 2 z półki Hyperglide"])
    }

    func testOtherWaysOfSendingAreAHardReason() {
        assertReasons(["nadaj wiadomość", "wciśnij Return", "naciśnij klawisz return", "prześlij", "wyślij", "send",
                       "zatwierdź"].map { ("Wklej screen 2 z półki tutaj, \($0)", [.sending, .secondAction]) })
        assertReasons([("Wklej screen 2 z półki ⏎", [.sending])])
    }

    func testChoiceAfterAPoliteRequestIsAQuestion() {
        assertReasons([("Czy możesz wkleić screen 2 z półki tutaj, czy lepiej poczekać?", [.questionOrClause, .secondAction]),
                       ("Czy możesz wkleić screen 2 z półki czy lepiej nie?", [.questionOrClause, .negation])])
        assertAllowed(["Czy możesz wkleić screen 2 z półki tutaj?"])
    }

    func testFractionWithAnyDenominatorIsAnUnusableNumber() {
        assertReasons(["jedną setną", "jedną dziesiątą", "dwie trzecie", "trzy czwarte", "pięć setnych", "jedną trzydziestą",
                       "setną część"].map { ("Wklej \($0) tekstu z półki", [.unusableNumber]) })
    }

    func testOtherVerbIsAHardReason() {
        assertReasons(["Usuń", "Skasuj", "Wyczyść", "Edytuj", "Przeczytaj", "Zamknij", "Cofnij", "Możesz skasować"].map {
            ("\($0) wpis 2 z półki", [.otherVerb])
        })
    }
}
