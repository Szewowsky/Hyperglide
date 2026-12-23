import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide
@testable import GlideCore

/// The Polish local commands written as they sound: “pokasz pułkę” is “pokaż półkę” (`HeardSpelling`).
@MainActor
final class HeardCommandTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        L10n.setSelection(.system)
        super.tearDown()
    }

    private func makeSettings() throws -> AppSettings {
        let suite = "app.glide.tests.heard-command.\(UUID().uuidString)"
        suites.append(suite)
        return AppSettings(defaults: try XCTUnwrap(InMemoryDefaults(suiteName: suite)), preferredLanguages: ["pl-PL"])
    }

    private func isUnclear(_ command: LocalCommand?) -> Bool {
        guard let command else { return true }
        return command.isShelfPasteHint || command == .glide(.clarifyNote) || command == .glide(.clarifyShelfTransfer)
    }

    // MARK: K1, K4

    func testEveryPhraseOfTheCatalogWorksInEverySpellingOfItsSound() {
        var count = 0
        for entry in SettingsCommandCatalog.targets {
            for spelling in SameSoundSpellings.ofPhrase(entry.polish.copyText) {
                count += 1
                XCTAssertEqual(LocalCommand.recognize(spelling + entry.dictation), entry.expected, "\(entry.id): \(spelling)")
            }
        }
        XCTAssertGreaterThan(count, 200)
    }

    /// Also the phrasings the catalog doesn't show. Every word of these tables has to be in `HeardSpelling`.
    func testThePhraseTablesWorkInEverySpellingOfTheirSound() {
        // Mishearings of their own, listed as such in the tables.
        let mishearings: Set<String> = ["wontek", "wotek", "rozmowo", "historje", "marter"]
        let proper = Dictionary(HeardSpelling.words.map { (HeardSpelling.folded($0), $0) }, uniquingKeysWith: { first, _ in first })
        let phrases = GlideVoiceCommand.hideBarPhrases.union(GlideVoiceCommand.clearDrawingsPhrases)
            .union(GlideVoiceCommand.newConversationPhrases).union(GlideVoiceCommand.conversationPhrases.keys)
            .union(ScreenStudioCommand.phrases.keys).union(LocalCommand.helpPhrases)
        for phrase in phrases {
            let words = phrase.split(separator: " ").map(String.init)
            guard mishearings.isDisjoint(with: words) else { continue }
            let missing = words.filter { proper[$0] == nil }
            guard missing.isEmpty else { XCTFail("no such word in HeardSpelling: \(missing)"); continue }
            let expected = LocalCommand.recognize(phrase, strict: true)
            XCTAssertNotNil(expected, phrase)
            for spelling in SameSoundSpellings.ofPhrase(words.map { proper[$0]! }.joined(separator: " ")) {
                XCTAssertEqual(LocalCommand.recognize(spelling), expected, "\(phrase): \(spelling)")
            }
        }
    }

    func testWhatWasHeardOnTheTrial() {
        let commands: [(String, String)] = [
            ("Pokasz pułkę.", "Pokaż półkę"), ("pokarz półke", "Pokaż półkę"), ("otfusz pułkę", "Otwórz półkę"),
            ("Otwurz T3 Code", "Otwórz T3 Code"), ("wyczyźć adnotacje", "Wyczyść adnotacje"), ("nowy wontek", "Nowy wątek"),
            ("Skopiój ostatni fpis s pułki", "Skopiuj ostatni wpis z półki"), ("Fklej czfarty skrin", "Wklej czwarty skrin"),
            ("fklej drógi screen bes wysyłania", "wklej drugi screen bez wysyłania"),
            ("Fklej screen s pułki do nowego wontku w T3 kot", "Wklej screen z półki do nowego wątku w T3 kod"),
        ]
        for (heard, proper) in commands {
            XCTAssertNotNil(LocalCommand.recognize(proper), proper)
            XCTAssertEqual(LocalCommand.recognize(heard), LocalCommand.recognize(proper), heard)
        }
    }

    /// No phrase of one command, in any spelling, is another command, and the instant commands stay with the agent.
    func testNoCommandTurnsIntoAnother() {
        for entry in SettingsCommandCatalog.targets {
            for text in [entry.polish.copyText + entry.dictation, entry.english.copyText + entry.dictation] {
                XCTAssertEqual(LocalCommand.recognize(text), entry.expected, text)
                XCTAssertEqual(LocalCommand.recognize(text, strict: true), entry.expected, text)
            }
            // English words written by Polish rules may stop being a command, never become another one.
            for spelling in SameSoundSpellings.ofPhrase(entry.english.copyText) {
                let command = LocalCommand.recognize(spelling + entry.dictation)
                XCTAssertTrue(isUnclear(command) || command == entry.expected, "\(entry.id): \(spelling) \(String(describing: command))")
            }
        }
        let proper = Dictionary(HeardSpelling.words.map { (HeardSpelling.folded($0), $0) }, uniquingKeysWith: { first, _ in first })
        let instant = [Array(InstantCommands.globalShortcuts.keys), Array(InstantCommands.tabShortcuts.keys),
                       Array(InstantCommands.browserShortcuts.keys), Array(InstantCommands.scrollCommands.keys)]
        for phrase in instant.flatMap({ $0 }) {
            let words = phrase.split(separator: " ").map { proper[String($0)] ?? String($0) }.joined(separator: " ")
            for spelling in [words] + SameSoundSpellings.ofPhrase(words) {
                XCTAssertNil(LocalCommand.recognize(spelling), spelling)
            }
        }
    }

    // MARK: K2

    func testOnlyTheSameSoundCounts() {
        // As before this tolerance: what the strict grammar and the earlier hints say about the same words.
        let unchanged: [(String, LocalCommand?)] = [
            ("pukasz półkę", nil), ("pokażę półkę", nil), ("pokaże półkę", nil), ("pokazałem półkę", nil), ("pokaż bułkę", nil),
            ("pokasz spółkę", nil), ("nie pokasz półki", .glide(.clarifyNote)), ("nie pokasz pułkę", .glide(.clarifyNote)),
            ("pokasz pułkę?", nil), ("Czy pokasz pułkę?", nil), ("„pokasz pułkę”", nil), ("pokasz „pułkę”", nil),
            ("Powiedział: pokasz pułkę", nil), ("pokasz pułkę z książkami w salonie", nil), ("jutro pokasz pułkę", nil),
            ("pokasz pułkę i otfusz Safari", nil), ("rospocznij nagrywanie jutro o ósmej", nil), ("nie rospocznij nagrywania", nil),
            ("wyczyźć adnotacje w dokumencie", nil), ("nie zakońcź rosmowy", nil), ("bes ukryj pasek", nil),
        ]
        for (text, expected) in unchanged { XCTAssertEqual(LocalCommand.recognize(text), expected, text) }
    }

    func testANegationNeverDisappears() {
        for entry in SettingsCommandCatalog.targets {
            for spelling in SameSoundSpellings.ofPhrase(entry.polish.copyText) {
                for negation in ["Nie ", "nigdy ", "Nieh ", "bes ", "pszestań, "] {
                    let command = LocalCommand.recognize(negation + spelling + entry.dictation)
                    XCTAssertTrue(isUnclear(command), "\(negation)\(spelling): \(String(describing: command))")
                }
            }
        }
        for word in ["nie", "bez", "niech", "nigdy", "anuluj", "odwołaj", "przestań", "zostaw", "stop"] {
            for spelling in SameSoundSpellings.of(word) + [word] {
                let words = GlideVoiceCommand.tokenize(HeardSpelling.corrected(spelling) ?? spelling).map(\.normalized)
                XCTAssertTrue(GlideVoiceCommand.containsNegation(words), spelling)
            }
        }
    }

    func testDictatedWordsStayExactlyAsHeard() {
        let dictated = ["pokasz pułkę, fpis nie bes „cytatu”?  Otfusz: T3 kot", "(kup) hleb", ".git i 6,3 pszecinki — „f”", "Pułk"]
        for words in dictated {
            for prefix in ["Zapiż na pułce: ", "zapirz na pułce ", "Dodaj na pulce, "] {
                XCTAssertEqual(LocalCommand.recognize(prefix + words), .glide(.note(.save(.text, words))), prefix + words)
            }
            XCTAssertEqual(LocalCommand.recognize("Zapisz ekran na pułce s opisem: " + words), .glide(.note(.save(.screen, words))), words)
            XCTAssertEqual(LocalCommand.recognize("Fpisz f T3 Code: " + words), .glide(.draftT3(words)), words)
            XCTAssertEqual(LocalCommand.recognize("otfusz T3 Code i fpisz tam " + words + "\n"), .glide(.draftT3(words)), words)
        }
        // A question or a quotation in the command itself.
        for text in ["Fpisz „w T3 Code” popraw testy", "Fpisz w T3 Code? popraw testy"] {
            XCTAssertNil(LocalCommand.recognize(text), text)
        }
    }

    /// A correction never reaches past the command: the model gets such a sentence whole, as before.
    func testDictationIsNeverCutByACorrection() {
        for text in ["Fpisz w T3. Kot śpi.", "Zapisz zrzót ekranu: s opisem produktu", "Fpisz w T3？ popraw kod", "Fpisz w T3? popraw kod"] {
            XCTAssertNil(LocalCommand.recognize(text), text)
        }
        XCTAssertEqual(LocalCommand.recognize("Fpisz w T3: Kot śpi."), .glide(.draftT3("Kot śpi.")))
        XCTAssertEqual(LocalCommand.recognize("Fpisz w T3. Popraw kod."), .glide(.draftT3("Popraw kod.")))
    }

    // MARK: K3

    func testTheUsersOwnPhraseWins() throws {
        let settings = try makeSettings()
        XCTAssertNil(LocalCommand.recognize("Pokasz pułkę", strict: true))
        let alias = CommandAlias(phrase: "Pokasz pułkę", targetID: CommandAlias.agent, instruction: "Znajdź tani regał")
        XCTAssertNil(settings.problem(for: alias))
        settings.saveAlias(alias)
        XCTAssertEqual(settings.commandRequest(for: "pokasz pułkę"), .text("Znajdź tani regał"))
        settings.disableCommand(.show)
        XCTAssertEqual(settings.commandRequest(for: "pokasz pułkę"), .text("Znajdź tani regał"))

        // A prompt that would run a command itself, now also one written as it sounds.
        for instruction in ["Pokasz komendy", "Fklej"] {
            XCTAssertEqual(settings.problem(for: CommandAlias(phrase: "Mój regał", targetID: CommandAlias.agent, instruction: instruction)),
                           L10n.tr("alias.problem.local_target"), instruction)
        }
    }

    func testACommandThatIsOffOrReplacedStaysSo() throws {
        L10n.setSelection(.polish)
        for entry in SettingsCommandCatalog.allEntries {
            let family = try XCTUnwrap(entry.family)
            let settings = try makeSettings()
            if family.canBeDisabled {
                settings.disableCommand(family)
                for spelling in SameSoundSpellings.ofPhrase(entry.polish.copyText) {
                    XCTAssertEqual(settings.commandRequest(for: spelling + entry.dictation), .refused(L10n.tr("alias.disabled.message")), spelling)
                }
            }
        }
        let settings = try makeSettings()
        XCTAssertTrue(settings.setBuiltinPhrase("Mój regał", for: "show"))
        XCTAssertEqual(settings.commandRequest(for: "Pokaż półkę"), .refused(L10n.tr("alias.replaced.builtin_message")))
        XCTAssertEqual(settings.commandRequest(for: "Pokasz pułkę"), .refused(L10n.tr("alias.replaced.builtin_message")))
        XCTAssertEqual(settings.commandRequest(for: "Mój regał"), .text("Pokaż półkę"))
    }
}
