import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

@MainActor
final class SettingsCommandsTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            InMemoryDefaults().removePersistentDomain(forName: suite)
        }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "app.glide.tests.settings-commands.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// Every phrase in the cheat sheet is one the real parsers run locally, as the command it claims.
    func testEveryCheatSheetPhraseIsARealLocalCommand() {
        for entry in SettingsCommandCatalog.allEntries {
            XCTAssertEqual(LocalCommand.recognize(entry.sample), entry.expected,
                           "„\(entry.sample)” should parse as \(entry.expected)")
            if entry.copyText == entry.phrase {
                // What lands on the clipboard works as said.
                XCTAssertEqual(LocalCommand.recognize(entry.copyText), entry.expected,
                               "Copied „\(entry.copyText)” should parse as \(entry.expected)")
            } else {
                // A prefix for dictated text: the copy plus any words is the same command.
                XCTAssertTrue(entry.sample.hasPrefix(entry.copyText), "\(entry.id) copy text is not a prefix of its sample")
                XCTAssertTrue(entry.phrase.hasSuffix("…"), "\(entry.id) should show where the dictated text goes")
            }
        }
    }

    func testCheatSheetCoversTheRequestedCommandsInPolish() {
        usePolishInterface()
        let phrases = Set(SettingsCommandCatalog.allEntries.map(\.phrase))
        for phrase in [
            "Wklej screen z opisem z półki do nowego wątku w T3 Code",
            "Wklej drugi screen", "Wklej screen 4 do T3 Code",
            "Wklej drugi screen z opisem", "Wklej drugi wpis z opisem", "Wklej pierwszy tekst",
            "Zapisz na półce…", "Pokaż półkę", "Zapisz ekran na półce", "Zapisz zaznaczenie na półce",
            "Zapisz schowek na półce", "Skopiuj ostatni wpis z półki",
            "Przełącz na Astrę", "Wróć do Sonneta", "Ustaw poziom rozumowania na wysoki", "Otwórz T3 Code", "Wpisz w T3 Code: …",
            "Rozpocznij nagrywanie", "Dodaj marker", "Wstrzymaj nagrywanie", "Wznów nagrywanie",
            "Zakończ nagrywanie", "Włącz rozmowę", "Zakończ rozmowę", "Ukryj pasek", "Wyczyść adnotacje",
        ] {
            XCTAssertTrue(phrases.contains(phrase), "Missing „\(phrase)”")
        }
        let ids = SettingsCommandCatalog.allEntries.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Entry ids must be unique")
        XCTAssertFalse(SettingsCommandCatalog.groups.contains { $0.entries.isEmpty })
    }

    func testShelfAliasesKeepTheNumberingAndCaptionChoice() throws {
        usePolishInterface()
        for (target, phrase) in [
            ("shelfSecond", "Wklej drugi wpis z półki do T3"),
            ("shelfSecondImage", "Wklej drugi screen"),
            ("shelfFourthImageT3", "Wklej screen 4 do T3 Code"),
            ("shelfSecondImageCaption", "Wklej drugi screen z opisem"),
            ("shelfSecondEntryCaption", "Wklej drugi wpis z opisem"),
            ("shelfFirstText", "Wklej pierwszy tekst")
        ] {
            let alias = CommandAlias(phrase: "Materiał testowy", targetID: target)
            XCTAssertNil(alias.problem(among: []))
            let expansion = try XCTUnwrap(alias.expansion(for: alias.phrase, tokens: GlideVoiceCommand.tokenize(alias.phrase)))
            XCTAssertEqual(expansion, phrase)
            XCTAssertEqual(LocalCommand.recognize(expansion), alias.target?.expected)
        }
    }

    func testShelfFourthImageT3EntryMatchesSpec() throws {
        usePolishInterface()
        let notesGroup = try XCTUnwrap(SettingsCommandCatalog.groups.first { $0.id == "notes" })
        let entry = try XCTUnwrap(notesGroup.entries.first { $0.id == "shelfFourthImageT3" })
        XCTAssertEqual(entry.phrase, "Wklej screen 4 do T3 Code")
        XCTAssertEqual(entry.copyText, "Wklej screen 4 do T3 Code")
        XCTAssertEqual(
            entry.expected,
            .glide(.note(.draftT3(newThread: false, position: 4, content: .image, scope: .images, activeT3Only: true)))
        )
    }

    func testOnlyStartingARecordingAsksForConfirmation() {
        let confirming = SettingsCommandCatalog.allEntries.filter(\.needsConfirmation)
        XCTAssertEqual(confirming.map(\.expected), [.screenStudio(.start)])
    }

    func testAstraEntryUsesTheAppsAstraModelID() {
        let astra = SettingsCommandCatalog.allEntries.first { $0.id == "astra" }
        XCTAssertEqual(astra?.expected, .glide(.selectModel(AppSettings.astraClipModelID)))
    }

    /// A click copies the text and shows a short note; nothing else happens and the note clears itself.
    func testCopyWritesTextShowsToastAndClearsIt() async throws {
        usePolishInterface()
        var written: [String] = []
        let clipboard = SettingsCommandClipboard(toastDuration: .milliseconds(50)) { written.append($0) }
        let marker = try XCTUnwrap(SettingsCommandCatalog.allEntries.first { $0.id == "marker" })
        let draft = try XCTUnwrap(SettingsCommandCatalog.allEntries.first { $0.id == "draftT3" })

        clipboard.copy(marker)
        XCTAssertEqual(written, ["Dodaj marker"])
        XCTAssertEqual(clipboard.lastCopiedID, "marker")
        XCTAssertTrue(clipboard.toast?.contains("Skopiowano") ?? false)

        clipboard.copy(draft)
        XCTAssertEqual(written, ["Dodaj marker", "Wpisz w T3 Code: "])
        XCTAssertEqual(clipboard.lastCopiedID, "draftT3")

        try await eventually { clipboard.toast == nil }
        XCTAssertNil(clipboard.toast)
        XCTAssertNil(clipboard.lastCopiedID)
    }

    func testBasicCommandReplacementPersistsStopsOldExactPhraseAndRestoresDefault() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])

        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        XCTAssertEqual(settings.builtinReplacement(for: "marker")?.phrase, "Mój znacznik")
        XCTAssertTrue(settings.additionalAliases.isEmpty)

        // Persists across restart (fresh AppSettings over the same isolated defaults).
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(reloaded.builtinReplacement(for: "marker")?.phrase, "Mój znacznik")
        XCTAssertTrue(reloaded.isReplacedBuiltin("Dodaj marker"))
        XCTAssertTrue(reloaded.isReplacedBuiltin("dodaj marker!"))
        XCTAssertTrue(reloaded.isReplacedBuiltin("  DODAJ MARKER. "))
        XCTAssertEqual(
            reloaded.commandPreview(for: "Dodaj marker"),
            L10n.format("alias.preview.replaced_builtin", "Mój znacznik")
        )
        let refusalPL = L10n.tr("alias.replaced.builtin_message", language: .polish)
        let refusalEN = L10n.tr("alias.replaced.builtin_message", language: .english)
        XCTAssertFalse(refusalPL.isEmpty)
        XCTAssertFalse(refusalEN.isEmpty)
        XCTAssertFalse(refusalPL.contains("%@"))
        XCTAssertFalse(refusalEN.contains("%@"))

        // New phrase expands and resolves locally to the same built-in action.
        XCTAssertFalse(reloaded.isReplacedBuiltin("Mój znacznik"))
        XCTAssertEqual(reloaded.expandedCommand("Mój znacznik"), "Dodaj marker")
        XCTAssertEqual(reloaded.expandedCommand("MOJ ZNACZNIK!"), "Dodaj marker")
        XCTAssertEqual(LocalCommand.recognize(reloaded.expandedCommand("Mój znacznik")), .screenStudio(.marker))
        XCTAssertEqual(reloaded.commandPreview(for: "Mój znacznik"), "Dodaj marker")

        // Other Polish linguistic variants of the same command keep working.
        for variant in ["Dodaj znacznik", "Postaw marker", "Dodaj marker tutaj", "Proszę dodaj marker"] {
            XCTAssertFalse(reloaded.isReplacedBuiltin(variant), variant)
            XCTAssertEqual(LocalCommand.recognize(variant), .screenStudio(.marker), variant)
        }

        // Editing the same built-in command updates its replacement in place (no duplicate entry).
        XCTAssertTrue(reloaded.setBuiltinPhrase("Mój znacznik ujęcia", for: "marker"))
        XCTAssertEqual(reloaded.commandAliases.count, 1)
        XCTAssertEqual(reloaded.expandedCommand("Mój znacznik"), "Mój znacznik")
        XCTAssertEqual(reloaded.expandedCommand("Mój znacznik ujęcia"), "Dodaj marker")
        XCTAssertTrue(reloaded.isReplacedBuiltin("Dodaj marker"))

        // Restore default per command persists across restart.
        reloaded.restoreBuiltinCommand(targetID: "marker")
        let restored = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertNil(restored.builtinReplacement(for: "marker"))
        XCTAssertFalse(restored.isReplacedBuiltin("Dodaj marker"))
        XCTAssertEqual(restored.expandedCommand("Mój znacznik ujęcia"), "Mój znacznik ujęcia")
        XCTAssertEqual(LocalCommand.recognize("Dodaj marker"), .screenStudio(.marker))
        XCTAssertEqual(restored.commandPreview(for: "Dodaj marker"), "Dodaj marker")
    }

    func testLegacyAliasJSONRemainsCompatibleAndOldAdditionalAliasStillWorksWithReplacement() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let legacyJSON = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","phrase":"Stary skrót","targetID":"marker","instruction":""},
          {"id":"22222222-2222-2222-2222-222222222222","phrase":"Szybki opis","targetID":"agent","instruction":"Opisz ekran krótko"}
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "commandAliases")

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(settings.commandAliases.count, 2)
        XCTAssertEqual(settings.additionalAliases.count, 2)
        XCTAssertTrue(settings.commandAliases.allSatisfy { $0.replacesBuiltin == nil && !$0.isBuiltinReplacement })

        // Replace built-in "marker" while keeping the old additional alias and assistant alias intact.
        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        XCTAssertEqual(settings.additionalAliases.count, 2)

        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertTrue(reloaded.isReplacedBuiltin("Dodaj marker"))
        XCTAssertFalse(reloaded.isReplacedBuiltin("Stary skrót"))
        XCTAssertEqual(reloaded.expandedCommand("Stary skrót"), "Dodaj marker")
        XCTAssertEqual(LocalCommand.recognize(reloaded.expandedCommand("Stary skrót")), .screenStudio(.marker))
        XCTAssertEqual(reloaded.expandedCommand("Mój znacznik"), "Dodaj marker")
        XCTAssertEqual(reloaded.expandedCommand("Szybki opis"), "Opisz ekran krótko")

        // Restoring built-in removes only the replacement, never existing aliases.
        reloaded.restoreBuiltinCommand(targetID: "marker")
        let restored = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertEqual(restored.commandAliases.count, 2)
        XCTAssertEqual(restored.additionalAliases.map(\.phrase), ["Stary skrót", "Szybki opis"])
        XCTAssertFalse(restored.isReplacedBuiltin("Dodaj marker"))
        XCTAssertEqual(restored.expandedCommand("Stary skrót"), "Dodaj marker")
    }

    func testPayloadBuiltinReplacementPreservesDictatedTailAndProtectsSiblingCommands() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])

        XCTAssertTrue(settings.setBuiltinPhrase("Moja notatka", for: "note"))
        XCTAssertTrue(settings.setBuiltinPhrase("Szkic T3", for: "draftT3"))
        XCTAssertTrue(settings.setBuiltinPhrase("Zrzut ekranu", for: "saveScreen"))

        // Dictated payload stays verbatim (casing, punctuation, negations, quotes, leading dot).
        let noteInput = "Moja notatka: Nie usuwać końcówki! Zostaw .git i „cytat”."
        XCTAssertFalse(settings.isReplacedBuiltin(noteInput))
        let expandedNote = settings.expandedCommand(noteInput)
        XCTAssertEqual(expandedNote, "Zapisz na półce: Nie usuwać końcówki! Zostaw .git i „cytat”.")
        XCTAssertEqual(
            LocalCommand.recognize(expandedNote),
            .glide(.note(.save(.text, "Nie usuwać końcówki! Zostaw .git i „cytat”.")))
        )
        XCTAssertTrue(settings.isReplacedBuiltin("Zapisz na półce: tekst"))
        XCTAssertTrue(settings.isReplacedBuiltin("Zapisz na półce: „cytat”"))
        XCTAssertEqual(
            settings.commandPreview(for: "Zapisz na półce: tekst"),
            L10n.format("alias.preview.replaced_builtin", "Moja notatka…")
        )

        let draftInput = "Szkic T3: Popraw testy, nie wysyłaj zmian."
        XCTAssertFalse(settings.isReplacedBuiltin(draftInput))
        let expandedDraft = settings.expandedCommand(draftInput)
        XCTAssertEqual(expandedDraft, "Wpisz w T3 Code: Popraw testy, nie wysyłaj zmian.")
        XCTAssertEqual(LocalCommand.recognize(expandedDraft), .glide(.draftT3("Popraw testy, nie wysyłaj zmian.")))
        XCTAssertTrue(settings.isReplacedBuiltin("Wpisz w T3 Code: popraw testy"))
        XCTAssertFalse(settings.isReplacedBuiltin("Wpisz w T3 Code"))
        XCTAssertFalse(settings.isReplacedBuiltin("Wpisz w T3 Code: "))
        XCTAssertEqual(settings.expandedCommand("Szkic T3: "), "Szkic T3: ")
        XCTAssertEqual(settings.expandedCommand("Szkic T3."), "Szkic T3.")

        // Replacing "saveScreen" must not stop its longer sibling "annotateScreen".
        XCTAssertTrue(settings.isReplacedBuiltin("Zapisz ekran na półce"))
        XCTAssertFalse(settings.isReplacedBuiltin("Zapisz ekran na półce z opisem: dobry montaż"))
        XCTAssertEqual(
            LocalCommand.recognize("Zapisz ekran na półce z opisem: dobry montaż"),
            .glide(.note(.save(.screen, "dobry montaż")))
        )

        // Replacing "annotateScreen" and restoring "saveScreen" keeps "saveScreen" working.
        XCTAssertTrue(settings.setBuiltinPhrase("Klatka z opisem", for: "annotateScreen"))
        settings.restoreBuiltinCommand(targetID: "saveScreen")
        XCTAssertFalse(settings.isReplacedBuiltin("Zapisz ekran na półce"))
        XCTAssertTrue(settings.isReplacedBuiltin("Zapisz ekran na półce z opisem: dobry montaż"))
        XCTAssertEqual(
            LocalCommand.recognize(settings.expandedCommand("Klatka z opisem: Dobry kadr, nie tnij!")),
            .glide(.note(.save(.screen, "Dobry kadr, nie tnij!")))
        )
    }

    func testReplacementProtectsStopCancelNegationsQuotesEmptyAndCollisions() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])

        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        XCTAssertTrue(settings.setBuiltinPhrase("Tryb wideo", for: "astra"))
        settings.saveAlias(CommandAlias(phrase: "Pauza ujęcia", targetID: "pause"))
        let baseline = settings.commandAliases

        // Empty, Stop/Anuluj, negations, quotes, and competing sentences are never treated as replaced or expanded.
        for protected in [
            "", "   ", "...",
            "Stop", "stop", "Anuluj", "anuluj", "Cancel",
            "Nie dodaj marker", "Bez dodaj marker", "Nie przełącz na Astrę", "Nie mój znacznik",
            "„Dodaj marker”", "\"Dodaj marker\"", "'Dodaj marker'", "Przełącz na „Astrę”",
            "„Mój znacznik”", "Mój „znacznik”",
            "Dodaj marker i zapisz ekran", "Powiedz dodaj marker",
            "Mój znacznik i wyślij to", "Powiedz mój znacznik",
        ] {
            XCTAssertFalse(settings.isReplacedBuiltin(protected), protected)
            XCTAssertEqual(settings.expandedCommand(protected), protected, protected)
        }

        // Validation blocks empty, short, long, Stop/Anuluj, negations, quotes, built-ins, instant commands,
        // and conflicts with existing aliases or other replacements without mutating saved data.
        let forbidden: [String] = [
            "", "   ", "ab", String(repeating: "a", count: 81),
            "Stop", "Anuluj", "Cancel", "Przerwij", "Zatrzymaj",
            "Nie rób tego", "Bez dźwięku", "Tak", "OK", "Potwierdzam",
            "„Nowa fraza”", "\"Nowa fraza\"",
            "Dodaj marker", "Ukryj pasek", "Wpisz w T3 Code", "Wklej screen 4 do T3 Code",
            "Kopiuj", "Wklej", "Zapisz", "Nowa karta", "Odśwież stronę", "Przewiń w dół", "Otwórz Safari",
            "Pauza ujęcia", "Mój znacznik",
        ]
        for phrase in forbidden {
            XCTAssertFalse(settings.setBuiltinPhrase(phrase, for: "resume"), "Should reject „\(phrase)”")
        }

        // Payload command prefix conflicts and single open/write verbs are rejected too.
        for prefixConflict in ["Zapisz na", "Wpisz w T3", "Otwórz", "Wpisz", "Odpal"] {
            XCTAssertFalse(settings.setBuiltinPhrase(prefixConflict, for: "draftT3"), "Should reject „\(prefixConflict)”")
        }

        // Cannot assign a replaced built-in phrase or an active replacement phrase to another command.
        for phrase in ["Dodaj marker", "Mój znacznik"] {
            let redirect = CommandAlias(phrase: phrase, targetID: "hideBar")
            XCTAssertNotNil(redirect.problem(among: settings.commandAliases), phrase)
            settings.saveAlias(redirect)
        }

        // Replacement cannot target agent or non-basic effort entries.
        XCTAssertNotNil(
            CommandAlias(phrase: "Własna fraza", targetID: CommandAlias.agent, instruction: "Test", replacesBuiltin: true)
                .problem(among: settings.commandAliases)
        )
        XCTAssertNotNil(
            CommandAlias(phrase: "Własna fraza", targetID: "effort-low", replacesBuiltin: true)
                .problem(among: settings.commandAliases)
        )
        XCTAssertEqual(settings.commandAliases, baseline)
    }

    func testConfirmationAndClipboardStayIntactForReplacedRecordingCommand() async throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])

        XCTAssertTrue(settings.setBuiltinPhrase("Zaczynamy ujęcie", for: "start"))
        XCTAssertTrue(settings.isReplacedBuiltin("Rozpocznij nagrywanie"))
        XCTAssertEqual(
            settings.commandPreview(for: "Rozpocznij nagrywanie"),
            L10n.format("alias.preview.replaced_builtin", "Zaczynamy ujęcie")
        )
        XCTAssertFalse(settings.isReplacedBuiltin("Zaczynamy ujęcie"))
        XCTAssertEqual(settings.expandedCommand("Zaczynamy ujęcie"), "Rozpocznij nagrywanie")
        XCTAssertEqual(
            settings.commandPreview(for: "Zaczynamy ujęcie"),
            L10n.format("alias.preview.requires_confirmation", "Rozpocznij nagrywanie")
        )

        let startEntry = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "start"))
        let replacement = try XCTUnwrap(settings.builtinReplacement(for: "start"))
        let preview = try XCTUnwrap(settings.builtinReplacementPreview(for: replacement))
        XCTAssertEqual(preview, L10n.format("alias.preview.requires_confirmation", "Zaczynamy ujęcie"))

        // Clicking copy on a customized built-in copies the active custom phrase, not the stopped default.
        var copied: [String] = []
        let clipboard = SettingsCommandClipboard(toastDuration: .milliseconds(50)) { copied.append($0) }
        clipboard.copy(startEntry, phrase: replacement.displayPhrase, copyText: replacement.copyText)
        XCTAssertEqual(copied, ["Zaczynamy ujęcie"])

        // Running the expanded replacement still requires confirmation and executes nothing when declined.
        var prompts: [String] = []
        var screenStudioCalls: [ScreenStudioCommand] = []
        let keys = APIKeyStore(allowsEnvironment: false, environment: { [:] },
                               address: { [weak settings] in settings?.keyAddress(for: $0) })
        keys.usesKeychain = false
        let actions = LocalCommandActions(
            openT3: { _, _ in "" },
            screenStudio: { cmd, _ in
                screenStudioCalls.append(cmd)
                return ""
            },
            note: { _, _ in "" }
        )
        let router = LocalCommandRouter(
            settings: settings,
            confirm: { prompt in
                prompts.append(prompt)
                return false
            },
            hideBar: {},
            openSettings: {},
            clearDrawings: {},
            setRecording: { _ in },
            setConversation: { _ in },
            feedback: { _, _ in },
            actions: actions,
            keys: keys
        )
        XCTAssertTrue(router.handle(settings.expandedCommand("Zaczynamy ujęcie"), agentBusy: false))
        await router.currentTask?.value
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(screenStudioCalls.isEmpty)
    }

    func testCorruptPersistedReplacementDoesNotBlockOrHijackCommands() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let corrupt = [
            CommandAlias(phrase: "Stop", targetID: "marker", replacesBuiltin: true),
            CommandAlias(phrase: "Dodaj marker", targetID: "hideBar", replacesBuiltin: true),
        ]
        defaults.set(try JSONEncoder().encode(corrupt), forKey: "commandAliases")

        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertFalse(settings.isReplacedBuiltin("Dodaj marker"))
        XCTAssertFalse(settings.isReplacedBuiltin("Ukryj pasek"))
        XCTAssertEqual(settings.expandedCommand("Stop"), "Stop")
        XCTAssertEqual(settings.expandedCommand("Dodaj marker"), "Dodaj marker")
    }

    func testAliasValidationBlocksDraftT3PrefixesNumberedShelfScrollRepeatAndLeadingSymbols() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])

        for colliding in [
            "Napisz w T3 Code", "Napisz w T3", "Wstaw do T3 Code", "Przygotuj prompt w T3",
            "Wklej mi pierwszy", "Wstaw mi pierwszy", "Wklej mi pierwszy tekst:",
            "Wklej screen", "Wstaw screen", "Wklej screen nr", "Wklej pierwszy", "Wstaw pierwszy",
            "Przenieś pierwszy", "Załącz pierwszy", "Dołącz pierwszy", "Przenieś do T3 Code",
        ] {
            let alias = CommandAlias(phrase: colliding, targetID: "note")
            XCTAssertNotNil(alias.problem(among: []), "Should reject „\(colliding)”")
            settings.saveAlias(alias)
        }
        XCTAssertTrue(settings.commandAliases.isEmpty)

        // Valid custom phrases remain allowed.
        for (phrase, targetID) in [
            ("Moja notatka", "note"),
            ("Szkic T3", "draftT3"),
            ("Mój pomysł", "note"),
            ("Mój tekst", "note"),
            ("Wklej mój tekst", "note"),
            ("Przenieś pierwszy akapit", "note"),
            ("Projekt roboczy", "draftT3"),
        ] {
            let alias = CommandAlias(phrase: phrase, targetID: targetID)
            XCTAssertNil(alias.problem(among: []), "Should allow „\(phrase)”")
        }

        // Factory commands keep precedence even if colliding aliases were persisted.
        settings.commandAliases = [
            CommandAlias(phrase: "Napisz w T3 Code", targetID: "note"),
            CommandAlias(phrase: "Wklej mi pierwszy", targetID: "note"),
        ]
        XCTAssertEqual(settings.expandedCommand("Napisz w T3 Code popraw testy"), "Napisz w T3 Code popraw testy")
        XCTAssertEqual(LocalCommand.recognize("Napisz w T3 Code popraw testy"), .glide(.draftT3("popraw testy")))
        XCTAssertEqual(settings.expandedCommand("Wklej mi pierwszy tekst"), "Wklej mi pierwszy tekst")
        XCTAssertEqual(
            LocalCommand.recognize("Wklej mi pierwszy tekst"),
            .glide(.note(.paste(1, content: .text, scope: .texts)))
        )
        settings.commandAliases = []

        let repeatAlias = CommandAlias(phrase: "Jeszcze raz", targetID: "show")
        XCTAssertNotNil(repeatAlias.problem(among: []))
        settings.saveAlias(repeatAlias)
        XCTAssertTrue(settings.commandAliases.isEmpty)

        let badStart = CommandAlias(phrase: "!Mój kadr", targetID: "shelfFourthImageT3")
        XCTAssertNotNil(badStart.problem(among: []))
        settings.saveAlias(badStart)
        XCTAssertTrue(settings.commandAliases.isEmpty)

        XCTAssertTrue(settings.setBuiltinPhrase("Czwarty kadr", for: "shelfFourthImageT3"))
        XCTAssertTrue(settings.isReplacedBuiltin("Wklej screen 4 do T3 Code"))
        XCTAssertEqual(LocalCommand.recognize("Przenieś do T3 Code screen 4"), LocalCommand.recognize("Wklej screen 4 do T3 Code"))
        let expandedFourth = settings.expandedCommand("Czwarty kadr")
        XCTAssertEqual(expandedFourth, "Wklej screen 4 do T3 Code")
        XCTAssertEqual(
            LocalCommand.recognize(expandedFourth),
            .glide(.note(.draftT3(newThread: false, position: 4, content: .image, scope: .images, activeT3Only: true)))
        )
    }

    func testIncompleteShelfPastePreviewSaysTheRightPhraseInBothLanguages() throws {
        usePolishInterface()
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        XCTAssertEqual(settings.commandPreview(for: "Wklej pierwszy"),
                       "Nie wkleiłem. Powiedz „Wklej tekst 1”, „Wklej screen 1” albo „Wklej wpis 1”.")
        XCTAssertEqual(settings.commandPreview(for: "Wklej drugi teks"), "Nie wkleiłem. Powiedz „Wklej tekst 2”.")
        XCTAssertEqual(settings.commandPreview(for: "Wklej trzecią notatkę"), "Nie wkleiłem. Powiedz „Wklej wpis 3”.")
        XCTAssertEqual(settings.commandPreview(for: "Wkleję screen 4"), "Nie wkleiłem. Powiedz „Wklej screen 4”.")
        XCTAssertTrue(L10n.format("notes.paste_help.any", language: .english, "1", "1", "1").contains("“Paste entry 1”"))
        XCTAssertTrue(L10n.format("notes.paste_help.one", language: .english, "Wklej tekst 1").contains("“Wklej tekst 1”"))
        // Every phrase the hint tells the user to say is a real command.
        for phrase in ["Wklej tekst 1", "Wklej screen 1", "Wklej wpis 1"] {
            guard case .glide(.note(.paste)) = LocalCommand.recognize(phrase) else { return XCTFail(phrase) }
        }
    }

    /// The preview names the same phrase of the sheet whether or not the destination was said.
    func testPreviewOfAPasteIgnoresWhetherTheDestinationWasNamed() throws {
        usePolishInterface()
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        for (phrase, shown) in [
            ("Wklej screen 4", "Wklej screen 4 do T3 Code"), ("Wklej screen 4 do T3", "Wklej screen 4 do T3 Code"),
            ("Wklej screen 2", "Wklej drugi screen"), ("Wklej screen 2 do T3 Code", "Wklej drugi screen"),
        ] {
            XCTAssertEqual(settings.commandPreview(for: phrase), shown, phrase)
        }
    }

    /// The hint gives way to the user's own shortcut, additional or a replacement, also from saved settings.
    func testOwnShortcutWinsOverTheIncompleteShelfPasteHint() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.saveAlias(CommandAlias(phrase: "Wklej pierwszą notatkę", targetID: "shelfSecond"))
        XCTAssertTrue(settings.setBuiltinPhrase("Wklej pierwszy", for: "shelfFirstText"))
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        for current in [settings, reloaded] {
            XCTAssertEqual(current.expandedCommand("Wklej pierwszą notatkę"), "Wklej drugi wpis z półki do T3")
            XCTAssertEqual(current.expandedCommand("Wklej pierwszy."), "Wklej pierwszy tekst")
            XCTAssertEqual(current.expandedCommand("Wklej drugi"), "Wklej drugi")
        }
        // A misheard command is free for the user's own meaning, the canonical one is taken.
        XCTAssertNil(CommandAlias(phrase: "Wklei pierwszy tekst", targetID: "show").problem(among: []))
        XCTAssertNil(CommandAlias(phrase: "Wklei pierwszy", targetID: "note").problem(among: []))
        XCTAssertNotNil(CommandAlias(phrase: "Wklej pierwszy tekst", targetID: "show").problem(among: []))
        XCTAssertNotNil(CommandAlias(phrase: "Wklej pierwszy", targetID: "note").problem(among: []))
    }

    /// Shortcuts saved before misheard pastes were corrected keep their meaning; without them the correction works.
    func testSavedShortcutWinsOverACorrectedMishearingAfterReload() throws {
        let cases = [("Okej, wklej screen do T3", "shelfFourthImageT3", "Wklej screen 4 do T3 Code"),
                     ("Wklei pierwszy tekst", "shelfSecond", "Wklej drugi wpis z półki do T3"),
                     ("Wklej pierwszy tekst tutaj", "show", "Pokaż półkę")]
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        for (phrase, target, _) in cases {
            XCTAssertEqual(settings.expandedCommand(phrase), phrase)
            settings.saveAlias(CommandAlias(phrase: phrase, targetID: target))
        }
        settings.saveAlias(CommandAlias(phrase: "Dobra, wklej drugi", targetID: CommandAlias.agent, instruction: "Opisz ekran krótko"))
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        for (label, current) in [("saved", settings), ("reloaded", reloaded)] {
            XCTAssertEqual(current.commandAliases.count, 4, label)
            for (phrase, _, expansion) in cases {
                XCTAssertEqual(current.expandedCommand(phrase), expansion, "\(label): \(phrase)")
            }
            XCTAssertEqual(current.expandedCommand("Dobra, wklej drugi."), "Opisz ekran krótko", label)
            // The strict grammar still comes first.
            XCTAssertEqual(current.expandedCommand("Wklej pierwszy tekst"), "Wklej pierwszy tekst", label)
        }
        // Without a shortcut the same phrases are corrected or refused locally.
        XCTAssertEqual(LocalCommand.recognize("Okej, wklej screen do T3"), .glide(.clarifyShelfTransfer))
        for phrase in ["Wklei pierwszy tekst", "Wklej pierwszy tekst tutaj"] {
            XCTAssertEqual(LocalCommand.recognize(phrase), LocalCommand.recognize("Wklej pierwszy tekst"), phrase)
        }
    }

    /// The router reads the expanded instruction with its tolerance, so a misheard command would paste, not ask.
    func testAssistantShortcutCannotHoldAMisheardOrIncompleteLocalCommand() throws {
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        for instruction in ["Wklei pierwszy tekst", "Okej, wklej pierwszy text", "Wklej pierwszy teks", "Wklej tekst do T3",
                            "Wklej pierwszy tekst"] {
            let alias = CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: instruction)
            XCTAssertEqual(alias.problem(among: []), L10n.tr("alias.problem.local_target"), instruction)
            settings.saveAlias(alias)
            XCTAssertTrue(settings.commandAliases.isEmpty, instruction)
        }
        XCTAssertNil(CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent,
                                  instruction: "Opisz pierwszy tekst na ekranie").problem(among: []))
        // The phrase itself is still checked by the strict grammar.
        XCTAssertNil(CommandAlias(phrase: "Wklei pierwszy tekst", targetID: CommandAlias.agent,
                                  instruction: "Opisz ekran krótko").problem(among: []))
    }

    /// The short form pastes into the current draft: a command for a new thread is told the full one.
    func testIncompletePasteToANewThreadSuggestsTheFullPhraseInBothLanguages() throws {
        usePolishInterface()
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        let full = " z półki do nowego wątku w T3 Code"
        for (phrase, suggestion) in [
            ("Wklej drugi teks do nowego wątku w T3", "Wklej tekst 2" + full),
            ("Wklej trzecią notatkę do nowego wątku w T3", "Wklej wpis 3" + full),
            ("Wkleję screen 4 do nowego wątku w T3 Code", "Wklej screen 4" + full),
            ("Wklej drugi teks do T3", "Wklej tekst 2"),
        ] {
            XCTAssertEqual(settings.commandPreview(for: phrase), "Nie wkleiłem. Powiedz „\(suggestion)”.", phrase)
        }
        XCTAssertEqual(
            settings.commandPreview(for: "Wklej drugi do nowego wątku w T3"),
            "Nie wkleiłem. Powiedz „Wklej tekst 2\(full)”. Zamiast „tekst” możesz powiedzieć „screen” albo „wpis”."
        )
        let english = L10n.format("notes.paste_help.any_new_thread", language: .english, "2")
        XCTAssertTrue(english.hasPrefix("Nothing was pasted.") && english.contains("“Paste text 2 from the Shelf into a new T3 thread”"), english)
        // Every suggested phrase is a real command for a new thread.
        for (noun, content, scope) in [("tekst", .text, .texts), ("screen", .image, .images), ("wpis", .entry, .all)]
            as [(String, NoteCommand.Content, NoteCommand.PositionScope)] {
            XCTAssertEqual(LocalCommand.recognize("Wklej \(noun) 2" + full),
                           .glide(.note(.draftT3(newThread: true, position: 2, content: content, scope: scope))), noun)
        }
    }

    /// The preview must not promise that the assistant gets “wklej tekst do T3 Code”: it is refused locally.
    func testPreviewDoesNotSendTextToT3WithoutASourceToTheAssistant() throws {
        usePolishInterface()
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        let ordinary = settings.commandPreview(for: "co jest na ekranie")
        XCTAssertEqual(ordinary, L10n.tr("alias.preview.assistant"))
        for phrase in ["wklej tekst do t3 code", "wklej tekst do T3", "wklej wpis do T3 Code"] {
            let preview = settings.commandPreview(for: phrase)
            XCTAssertFalse(preview.isEmpty, phrase)
            XCTAssertNotEqual(preview, ordinary, phrase)
            XCTAssertNotEqual(preview, L10n.format("alias.preview.expanded_assistant", phrase), phrase)
        }
    }

    func testTextToT3WithoutASourceNamesBothSourcesInBothLanguages() throws {
        usePolishInterface()
        let settings = AppSettings(defaults: try makeDefaults(), preferredLanguages: ["pl-PL"])
        for phrase in ["wklej tekst do t3 code", "Wklej wpis do T3 Code", "Wklej tekst do T3 i wyślij"] {
            XCTAssertEqual(
                settings.commandPreview(for: phrase),
                "Nie wiem, skąd wziąć tekst. Z Półki: „Wklej pierwszy tekst z półki do T3”. "
                    + "Ze schowka: kliknij pole w T3 i naciśnij ⌘V. Niczego nie wklejono.",
                phrase
            )
        }
        let english = L10n.tr("notes.paste_source_help", language: .english)
        XCTAssertTrue(english.contains("“Paste the latest text entry from the Shelf into T3”"), english)
        XCTAssertTrue(english.contains("press ⌘V") && english.hasSuffix("Nothing was pasted."), english)
        XCTAssertEqual(LocalCommand.recognize("Wklej pierwszy tekst z półki do T3"),
                       .glide(.note(.draftT3(newThread: false, position: 1, content: .text, scope: .texts))))
    }

    /// Guard: the phrase as the user's additional shortcut keeps expanding, also from saved settings.
    func testOwnShortcutForTextToT3ExpandsToTheFirstTextAfterReload() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.saveAlias(CommandAlias(phrase: "wklej tekst do t3 code", targetID: "shelfFirstText"))
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        for (label, current) in [("saved", settings), ("reloaded", reloaded)] {
            XCTAssertEqual(current.additionalAliases.count, 1, label)
            XCTAssertEqual(current.expandedCommand("wklej tekst do t3 code"), "Wklej pierwszy tekst", label)
            XCTAssertEqual(current.expandedCommand("Wklej tekst do T3 Code."), "Wklej pierwszy tekst", label)
            XCTAssertEqual(current.commandPreview(for: "wklej tekst do t3 code"), "Wklej pierwszy tekst", label)
        }
    }

    /// Guard: the same phrase as the replacement of the built-in “Wklej pierwszy tekst”.
    func testReplacementPhraseForTextToT3ExpandsToTheFirstTextAfterReload() throws {
        let defaults = try makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        XCTAssertTrue(settings.setBuiltinPhrase("wklej tekst do t3 code", for: "shelfFirstText"))
        let reloaded = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        for (label, current) in [("saved", settings), ("reloaded", reloaded)] {
            XCTAssertEqual(current.builtinReplacement(for: "shelfFirstText")?.phrase, "wklej tekst do t3 code", label)
            XCTAssertTrue(current.isReplacedBuiltin("Wklej pierwszy tekst"), label)
            XCTAssertFalse(current.isReplacedBuiltin("wklej tekst do t3 code"), label)
            XCTAssertEqual(current.expandedCommand("wklej tekst do t3 code"), "Wklej pierwszy tekst", label)
            XCTAssertEqual(current.commandPreview(for: "wklej tekst do t3 code"), "Wklej pierwszy tekst", label)
        }
    }

    // MARK: Turning built-in commands off and on

    private func makeSettings(_ defaults: UserDefaults) -> AppSettings {
        AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
    }

    /// `phrase` ends locally as a command that is off, and the preview says the same.
    private func assertOff(_ settings: AppSettings, _ phrases: [String], _ label: String = "",
                           file: StaticString = #filePath, line: UInt = #line) {
        for phrase in phrases {
            XCTAssertEqual(settings.localRefusal(for: phrase), L10n.tr("alias.disabled.message"), "\(label) \(phrase)",
                           file: file, line: line)
            XCTAssertEqual(settings.commandPreview(for: phrase), L10n.tr("alias.preview.disabled"), "\(label) \(phrase)",
                           file: file, line: line)
        }
    }

    private func assertNotRefused(_ settings: AppSettings, _ phrases: [String], _ label: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        for phrase in phrases {
            XCTAssertNil(settings.localRefusal(for: phrase), "\(label) \(phrase)", file: file, line: line)
            XCTAssertNotEqual(settings.commandPreview(for: phrase), L10n.tr("alias.preview.disabled"), "\(label) \(phrase)",
                              file: file, line: line)
        }
    }

    /// One switch per command: nothing in the sheet is left without one and no command has two.
    func testEveryCatalogPhraseHasExactlyOneSwitch() {
        for group in SettingsCommandCatalog.groups {
            XCTAssertEqual(group.variants.flatMap(\.entries), group.entries, group.id)
        }
        let families = SettingsCommandCatalog.groups.flatMap(\.variants).map(\.family)
        XCTAssertEqual(families.count, Set(families).count, "a command is split between two switches")
        XCTAssertEqual(Set(families), Set(CommandFamily.allCases))
        XCTAssertEqual(Set(CommandFamily.allCases.filter { !$0.canBeDisabled }), [.pause, .finish, .endConversation])
    }

    func testDisabledCommandStopsEveryVariantLocallyAlsoAfterRestart() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        XCTAssertTrue(settings.disabledCommands.isEmpty)
        XCTAssertTrue(settings.disableCommand(.marker))
        XCTAssertEqual(defaults.stringArray(forKey: "disabledBuiltinCommands"), ["marker"])
        XCTAssertTrue(L10n.tr("alias.disabled.message").hasPrefix("Komenda wyłączona"))

        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            XCTAssertEqual(current.disabledCommands, [.marker], label)
            assertOff(current, ["Dodaj marker", "  DODAJ MARKER. ", "postaw znacznik!", "Dodaj marker tutaj",
                                "Proszę dodaj marker"], label)
            // Negation, quotes, dictation, longer sentences and other commands are not this command.
            assertNotRefused(current, ["Nie dodaj marker", "„Dodaj marker”", "Zapisz na półce: dodaj marker",
                                       "Powiedz dodaj marker", "Dodaj marker i zapisz ekran", "Wstrzymaj nagrywanie",
                                       "co jest na ekranie", ""], label)
        }

        XCTAssertTrue(settings.enableCommand(.marker))
        for current in [settings, makeSettings(defaults)] {
            XCTAssertTrue(current.disabledCommands.isEmpty)
            assertNotRefused(current, ["Dodaj marker", "postaw znacznik!"])
            XCTAssertEqual(current.commandPreview(for: "Dodaj marker"), "Dodaj marker")
        }
    }

    func testModelAndEffortTurnOffWithAllTheirVariantsButKeepOwnShortcuts() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        settings.saveAlias(CommandAlias(phrase: "Myśl mocniej", targetID: "effort"))
        let models = ["Przełącz na Astrę", "Zmień model na Astrę do analizy wideo", "Wróć do Sonneta", "Przełącz na Opusa",
                      "Przełącz na haiku", "Zmień model na GPT 6.2 Sol"]
        let efforts = ["Ustaw poziom rozumowania na wysoki", "Ustaw effort na niski", "Ustaw poziom rozumowania na maksymalny"]

        settings.disableCommand(.model)
        assertOff(settings, models)
        assertNotRefused(settings, efforts)
        settings.disableCommand(.effort)
        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            assertOff(current, models + efforts, label)
            // The user's own phrase is a separate, visible command of theirs.
            assertNotRefused(current, ["Myśl mocniej"], label)
            XCTAssertEqual(current.expandedCommand("Myśl mocniej"), "Ustaw poziom rozumowania na wysoki", label)
        }
    }

    /// Commands that take dictated words are off with and without them, and free their prefix for another action.
    func testDisabledDictationCommandsAndTheirFreedPrefix() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        let shortcut = CommandAlias(phrase: "Wpisz w T3 Code", targetID: "note")
        XCTAssertNotNil(settings.problem(for: shortcut), "taken while the command is on")

        settings.disableCommand(.note)
        settings.disableCommand(.draftT3)
        assertOff(settings, ["Zapisz na półce: kup mikrofon", "Zapisz na półce", "Dodaj do półki: kup mikrofon",
                             "Wpisz w T3 Code: popraw testy", "Wpisz w T3 Code", "Wklej do T3: tekst",
                             "Nie zapisuj na półce"]) // Its hint would say “Zapisz na półce…”.
        assertNotRefused(settings, ["Zapisz ekran na półce", "Zapisz w Notatkach Apple: test",
                                    "Wklej z półki do T3"])

        XCTAssertNil(settings.problem(for: shortcut))
        settings.saveAlias(shortcut)
        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            XCTAssertNil(current.localRefusal(for: "Wpisz w T3 Code: popraw testy"), label)
            XCTAssertEqual(current.expandedCommand("Wpisz w T3 Code: popraw testy"), "Zapisz na półce: popraw testy", label)
            // The other phrasings and the phrase without dictation stay off.
            assertOff(current, ["Napisz w T3 Code: popraw testy", "Wpisz w T3 Code"], label)
        }
    }

    /// A freed phrase works as the user's own, and turning the command on again needs their choice.
    func testEnablingACommandWhosePhraseWasTakenNeedsAChoice() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        let same = CommandAlias(phrase: "Dodaj marker", targetID: "hideBar")
        let variant = CommandAlias(phrase: "Postaw znacznik", targetID: "show")
        let unrelated = CommandAlias(phrase: "Myśl mocniej", targetID: "effort")
        XCTAssertNotNil(settings.problem(for: same), "taken while the command is on")
        settings.disableCommand(.marker)
        for alias in [same, variant, unrelated] {
            XCTAssertNil(settings.problem(for: alias), alias.phrase)
            settings.saveAlias(alias)
        }

        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            XCTAssertEqual(current.conflicts(enabling: .marker), [same, variant], label)
            // Refused without the choice, or for other phrases than the ones in conflict. Nothing changes.
            XCTAssertFalse(current.enableCommand(.marker), label)
            XCTAssertFalse(current.enableCommand(.marker, removing: [same]), label)
            XCTAssertFalse(current.enableCommand(.marker, removing: [same, variant, unrelated]), label)
            XCTAssertEqual(current.disabledCommands, [.marker], label)
            XCTAssertEqual(current.commandAliases, [same, variant, unrelated], label)
            XCTAssertEqual(current.expandedCommand("Dodaj marker."), "Ukryj pasek", label)
            XCTAssertEqual(current.commandPreview(for: "Dodaj marker"), "Ukryj pasek", label)
            XCTAssertEqual(current.expandedCommand("Postaw znacznik"), "Pokaż półkę", label)
            assertOff(current, ["Wstaw marker"], label)
        }

        XCTAssertTrue(settings.enableCommand(.marker, removing: settings.conflicts(enabling: .marker)))
        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            XCTAssertTrue(current.disabledCommands.isEmpty, label)
            XCTAssertEqual(current.commandAliases, [unrelated], label)
            XCTAssertEqual(current.expandedCommand("Dodaj marker"), "Dodaj marker", label)
            XCTAssertEqual(current.commandPreview(for: "Dodaj marker"), "Dodaj marker", label)
        }
    }

    /// A phrase that is only the beginning of a command, or that an instant command would open as an app.
    func testFreedPrefixesAndAppLikePhrasesConflictOnlyWhenTheCommandReturns() throws {
        let settings = makeSettings(try makeDefaults())
        for (family, phrase, target) in [
            (.draftT3, "Napisz w T3", "note"), (.shelfT3, "Wklej screen", "note"),
            (.openT3, "Otwórz T3 Code", "show"), (.model, "Przełącz na Opusa", "show"),
        ] as [(CommandFamily, String, String)] {
            let alias = CommandAlias(phrase: phrase, targetID: target)
            XCTAssertNotNil(settings.problem(for: alias), phrase)
            settings.disableCommand(family)
            XCTAssertNil(settings.problem(for: alias), phrase)
            settings.saveAlias(alias)
            XCTAssertEqual(settings.conflicts(enabling: family), [alias], phrase)
            XCTAssertTrue(settings.enableCommand(family, removing: [alias]), phrase)
            XCTAssertTrue(settings.commandAliases.isEmpty, phrase)
        }
        // Another command's phrase stays taken.
        settings.disableCommand(.marker)
        XCTAssertNotNil(settings.problem(for: CommandAlias(phrase: "Ukryj pasek", targetID: "show")))
        XCTAssertNotNil(settings.problem(for: CommandAlias(phrase: "Otwórz Safari", targetID: "show")))
    }

    /// The replaced phrase goes off with its command and comes back with it.
    func testReplacedPhraseIsKeptWhileItsCommandIsOff() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        XCTAssertTrue(settings.setBuiltinPhrase("Moja notatka", for: "note"))
        settings.disableCommand(.marker)
        settings.disableCommand(.note)
        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            assertOff(current, ["Mój znacznik", "moj znacznik!", "Dodaj marker", "Moja notatka: kup mikrofon", "Moja notatka"], label)
            assertNotRefused(current, ["Nie mój znacznik", "„Mój znacznik”", "Mój znacznik i wyślij to"], label)
            XCTAssertFalse(current.isReplacedBuiltin("Dodaj marker"), label)
            XCTAssertEqual(current.expandedCommand("Mój znacznik"), "Mój znacznik", label)
            XCTAssertFalse(current.setBuiltinPhrase("Inny znacznik", for: "marker"), label)
            XCTAssertEqual(current.builtinReplacement(for: "marker")?.phrase, "Mój znacznik", label)
        }

        // The replaced phrase can be given away too, and then conflicts.
        let shortcut = CommandAlias(phrase: "Mój znacznik", targetID: "show")
        XCTAssertNil(settings.problem(for: shortcut))
        settings.saveAlias(shortcut)
        XCTAssertEqual(settings.expandedCommand("Mój znacznik"), "Pokaż półkę")
        XCTAssertEqual(settings.conflicts(enabling: .marker), [shortcut])
        XCTAssertFalse(settings.enableCommand(.marker))
        XCTAssertTrue(settings.enableCommand(.marker, removing: [shortcut]))
        let restored = makeSettings(defaults)
        XCTAssertEqual(restored.expandedCommand("Mój znacznik"), "Dodaj marker")
        XCTAssertEqual(restored.localRefusal(for: "Dodaj marker"), L10n.tr("alias.replaced.builtin_message"))
        XCTAssertEqual(restored.disabledCommands, [.note])
    }

    /// A replacement of one command may take the phrase of another that is off. Whichever returns later conflicts.
    func testReplacementThatTookAFreedPhraseConflictsInEitherOrder() throws {
        let settings = makeSettings(try makeDefaults())
        settings.disableCommand(.hideBar)
        XCTAssertTrue(settings.setBuiltinPhrase("Ukryj pasek", for: "clearDrawings"))
        let replacement = try XCTUnwrap(settings.builtinReplacement(for: "clearDrawings"))
        XCTAssertEqual(settings.expandedCommand("Ukryj pasek"), "Wyczyść adnotacje")
        XCTAssertEqual(settings.conflicts(enabling: .hideBar), [replacement])

        settings.disableCommand(.clearDrawings)
        XCTAssertEqual(settings.conflicts(enabling: .hideBar), [], "the replacement is off as well")
        XCTAssertTrue(settings.enableCommand(.hideBar))
        XCTAssertEqual(settings.conflicts(enabling: .clearDrawings), [replacement])
        XCTAssertFalse(settings.enableCommand(.clearDrawings))
        XCTAssertTrue(settings.enableCommand(.clearDrawings, removing: [replacement]))
        XCTAssertNil(settings.localRefusal(for: "Wyczyść adnotacje"))
        XCTAssertEqual(settings.expandedCommand("Ukryj pasek"), "Ukryj pasek")
    }

    /// Stop, cancel and what stops a recording or listening can't be turned off, hidden by a shortcut or lost through
    /// damaged preferences.
    func testStoppingCommandsCannotBeTurnedOffOrTaken() throws {
        let defaults = try makeDefaults()
        defaults.set(["finish", "pause", "endConversation", "marker", "unknown"], forKey: "disabledBuiltinCommands")
        let settings = makeSettings(defaults)
        XCTAssertEqual(settings.disabledCommands, [.marker])
        for family in [CommandFamily.pause, .finish, .endConversation] {
            XCTAssertFalse(settings.disableCommand(family))
        }
        settings.setDisabledCommands(Set(CommandFamily.allCases))
        XCTAssertEqual(settings.disabledCommands, Set(CommandFamily.allCases).subtracting([.pause, .finish, .endConversation]))

        let stopping: [(String, LocalCommand)] = [
            ("Zakończ nagrywanie", .screenStudio(.finish)), ("Stop nagrywania", .screenStudio(.finish)),
            ("Zatrzymaj nagrywanie", .screenStudio(.pause)), ("Wstrzymaj nagrywanie", .screenStudio(.pause)),
            ("Zakończ rozmowę", .glide(.conversation(false))), ("Wyłącz rozmowę", .glide(.conversation(false))),
        ]
        for current in [settings, makeSettings(defaults)] {
            for (phrase, command) in stopping {
                XCTAssertNil(current.localRefusal(for: phrase), phrase)
                XCTAssertEqual(LocalCommand.recognize(current.expandedCommand(phrase)), command, phrase)
            }
            XCTAssertNil(current.localRefusal(for: "Stop"))
            XCTAssertNil(current.localRefusal(for: "Anuluj"))
            for phrase in stopping.map(\.0) + ["Stop", "Anuluj", "Zatrzymaj", "Przerwij", "Cancel"] {
                for target in ["show", "note"] {
                    XCTAssertNotNil(current.problem(for: CommandAlias(phrase: phrase, targetID: target)), phrase)
                }
            }
        }
    }

    func testRestoringDefaultsTurnsEverythingOnAndAsksAboutConflicts() throws {
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        XCTAssertFalse(settings.hasChangedBuiltins)
        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        settings.disableCommand(.hideBar)
        settings.disableCommand(.model)
        let kept = CommandAlias(phrase: "Myśl mocniej", targetID: "effort")
        let taken = CommandAlias(phrase: "Ukryj pasek", targetID: "show")
        settings.saveAlias(kept)
        settings.saveAlias(taken)
        XCTAssertTrue(settings.hasChangedBuiltins)

        XCTAssertEqual(settings.conflictsRestoringDefaults(), [taken])
        XCTAssertFalse(settings.restoreDefaultCommands())
        XCTAssertEqual(settings.disabledCommands, [.hideBar, .model])
        XCTAssertEqual(settings.commandAliases.count, 3)

        XCTAssertTrue(settings.restoreDefaultCommands(removing: [taken]))
        for current in [settings, makeSettings(defaults)] {
            XCTAssertFalse(current.hasChangedBuiltins)
            XCTAssertEqual(current.commandAliases, [kept])
            for phrase in ["Dodaj marker", "Ukryj pasek", "Przełącz na Astrę"] {
                XCTAssertNil(current.localRefusal(for: phrase), phrase)
                XCTAssertEqual(current.expandedCommand(phrase), phrase)
            }
        }
    }

    // MARK: Exact phrases of the user before tolerant readings

    /// “Wklei pierwszy tekst” is a paste only by correction. As the replaced phrase of the marker it adds the marker, and
    /// with the marker off it is refused. It never pastes.
    func testReplacedPhraseComesBeforeACorrectedMishearingAlsoWhileItsCommandIsOff() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        let phrase = "Wklei pierwszy tekst"
        XCTAssertFalse(settings.setBuiltinPhrase("Wklej pierwszy tekst", for: "marker"), "the exact command is taken")
        XCTAssertTrue(settings.setBuiltinPhrase(phrase, for: "marker"))

        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            assertNotRefused(current, [phrase, "Wkleić pierwszy tekst", "Wklej pierwszy tekst"], label)
            XCTAssertEqual(current.expandedCommand(phrase), "Dodaj marker", label)
            XCTAssertEqual(current.commandPreview(for: phrase), "Dodaj marker", label)
            XCTAssertTrue(current.isReplacedBuiltin("Dodaj marker"), label)
        }
        settings.disableCommand(.shelfT3)
        XCTAssertEqual(settings.commandRequest(for: phrase), .text("Dodaj marker"))
        XCTAssertTrue(settings.enableCommand(.shelfT3))

        settings.disableCommand(.marker)
        for (label, current) in [("saved", settings), ("reloaded", makeSettings(defaults))] {
            assertOff(current, [phrase, "wklei pierwszy tekst!", "Dodaj marker"], label)
            // The exact paste and its other mishearings still paste.
            assertNotRefused(current, ["Wklej pierwszy tekst", "Wkleić pierwszy tekst"], label)
            XCTAssertEqual(current.commandPreview(for: "Wklej pierwszy tekst"), "Wklej pierwszy tekst", label)
        }
    }

    /// The strict grammar of a command that is on wins over a kept phrase.
    func testExactCommandThatIsOnWinsOverAKeptPhrase() throws {
        let settings = makeSettings(try makeDefaults())
        settings.disableCommand(.shelfT3)
        XCTAssertTrue(settings.setBuiltinPhrase("Wklej pierwszy tekst", for: "marker"))
        settings.disableCommand(.marker)
        XCTAssertTrue(settings.enableCommand(.shelfT3))
        XCTAssertEqual(settings.commandRequest(for: "Wklej pierwszy tekst"), .text("Wklej pierwszy tekst"))
        XCTAssertEqual(settings.conflicts(enabling: .marker).map(\.targetID), ["marker"])
    }

    /// A phrase that waits for dictated words must not paste from the Shelf when they are missing.
    func testDictationPhraseWithoutItsWordsIsNotReadAsAMishearing() throws {
        usePolishInterface()
        let settings = makeSettings(try makeDefaults())
        XCTAssertTrue(settings.setBuiltinPhrase("Wklei pierwszy tekst", for: "note"))
        XCTAssertEqual(settings.localRefusal(for: "Wklei pierwszy tekst"), L10n.tr("alias.missing_text.message"))
        XCTAssertEqual(settings.commandPreview(for: "Wklei pierwszy tekst"), L10n.tr("alias.missing_text.message"))
        XCTAssertEqual(settings.commandRequest(for: "Wklei pierwszy tekst: plan"), .text("Zapisz na półce: plan"))
    }

    // MARK: Assistant shortcuts

    private let localInstructions = [
        "Wpisz w T3 Code", "Zapisz na półce", "Dodaj marker", "Wklej pierwszy tekst:", "Wklei pierwszy tekst", // Built-in.
        "Mój znacznik", "moj znacznik!", "Moja notatka: plan", "Szybki opis", // The user's own phrases.
        "Otwórz Safari", "Kopiuj", "Nowa karta", // Instant commands.
    ]

    private func savePhrasesForInstructions(_ settings: AppSettings) {
        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        settings.saveAlias(CommandAlias(phrase: "Moja notatka", targetID: "note"))
        settings.saveAlias(CommandAlias(phrase: "Szybki opis", targetID: CommandAlias.agent, instruction: "Opisz ekran krótko"))
    }

    func testAssistantShortcutCannotHoldAnyLocalCommandOnOrOff() throws {
        let settings = makeSettings(try makeDefaults())
        savePhrasesForInstructions(settings)
        XCTAssertEqual(settings.commandAliases.count, 3)
        for off in [[], [CommandFamily.marker, .draftT3, .note, .shelfT3]] {
            off.forEach { settings.disableCommand($0) }
            for instruction in localInstructions {
                let alias = CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: instruction)
                XCTAssertEqual(settings.problem(for: alias), L10n.tr("alias.problem.local_target"), "\(instruction) \(off)")
                settings.saveAlias(alias)
                XCTAssertEqual(settings.commandAliases.count, 3, instruction)
            }
            for instruction in ["Opisz marker na ekranie", "Moja prośba"] {
                XCTAssertNil(settings.problem(for: CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent,
                                                                instruction: instruction)), instruction)
            }
        }
    }

    /// Such a prompt worked before there were skills. What reads as a skill's name still can't hide in a shortcut.
    func testAssistantShortcutMayOpenWithAFilePath() throws {
        let settings = makeSettings(try makeDefaults())
        let task = "/Users/test/raport.pdf streść to"
        let alias = CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: task)
        XCTAssertNil(settings.problem(for: alias))
        settings.saveAlias(alias)
        XCTAssertEqual(settings.commandRequest(for: "Moja prośba"), .text(task))
        for instruction in ["/demo", "/demo to: tamto", "Uruchom skill demo"] {
            XCTAssertEqual(CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent, instruction: instruction).problem(among: []),
                           L10n.tr("alias.problem.local_target"), instruction)
        }
    }

    /// Saved before this check: the shortcut no longer expands and says why, with its command on or off.
    func testSavedAssistantShortcutHoldingALocalCommandIsRefused() throws {
        usePolishInterface()
        for instruction in localInstructions {
            let defaults = try makeDefaults()
            let settings = makeSettings(defaults)
            savePhrasesForInstructions(settings)
            settings.commandAliases.append(CommandAlias(phrase: "Moja prośba", targetID: CommandAlias.agent,
                                                        instruction: instruction))
            for off in [[], [CommandFamily.marker, .draftT3, .note, .shelfT3]] {
                off.forEach { settings.disableCommand($0) }
                for current in [settings, makeSettings(defaults)] {
                    XCTAssertEqual(current.commandRequest(for: "Moja prośba."),
                                   .refused(L10n.tr("alias.local_instruction.message")), "\(instruction) \(off)")
                    XCTAssertEqual(current.commandPreview(for: "Moja prośba"), L10n.tr("alias.local_instruction.message"),
                                   instruction)
                    XCTAssertEqual(current.commandRequest(for: "Szybki opis"), .text("Opisz ekran krótko"))
                    XCTAssertEqual(current.commandRequest(for: "Stop"), .text("Stop"))
                }
            }
        }
    }

    /// Two saved phrases sharing one id (edited preferences) are still two phrases: the assistant shortcut whose prompt
    /// is the kept phrase of a command that is off is refused, and nothing is rewritten by reading.
    func testSavedPhrasesSharingAnIDAreStillCheckedAgainstEachOther() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let json = """
        [
          {"id":"55555555-5555-5555-5555-555555555555","phrase":"Mój znacznik","targetID":"marker","instruction":"","replacesBuiltin":true},
          {"id":"55555555-5555-5555-5555-555555555555","phrase":"Moja prośba","targetID":"agent","instruction":"Mój znacznik"}
        ]
        """
        defaults.set(Data(json.utf8), forKey: "commandAliases")
        defaults.set(["marker"], forKey: "disabledBuiltinCommands")
        let settings = makeSettings(defaults)
        XCTAssertEqual(settings.commandAliases.count, 2)
        XCTAssertEqual(Set(settings.commandAliases.map(\.id)).count, 2)
        XCTAssertEqual(settings.commandAliases.first?.id.uuidString, "55555555-5555-5555-5555-555555555555")
        XCTAssertEqual(settings.commandRequest(for: "Moja prośba"), .refused(L10n.tr("alias.local_instruction.message")))
        XCTAssertEqual(settings.commandRequest(for: "Mój znacznik"), .refused(L10n.tr("alias.disabled.message")))
        XCTAssertEqual(defaults.data(forKey: "commandAliases"), Data(json.utf8))
    }

    /// A prompt for the assistant that opens with a dash is plain text, also when the words after the dash are one of
    /// the user's dictation phrases: the router would never read it as that phrase.
    func testAssistantPromptOpeningWithADashIsNotTakenForAnotherPhrase() throws {
        usePolishInterface()
        let settings = makeSettings(try makeDefaults())
        settings.saveAlias(CommandAlias(phrase: "Plan odcinka", targetID: "note"))
        let dashed = CommandAlias(phrase: "Szkic planu", targetID: CommandAlias.agent,
                                  instruction: "- Plan odcinka: ułóż trzy punkty")
        XCTAssertNil(settings.problem(for: dashed))
        settings.saveAlias(dashed)
        XCTAssertEqual(settings.commandRequest(for: "Szkic planu"), .text("- Plan odcinka: ułóż trzy punkty"))
        // Without the dash it is the dictation phrase itself, which stays refused.
        let plain = CommandAlias(phrase: "Drugi szkic", targetID: CommandAlias.agent,
                                 instruction: "Plan odcinka: ułóż trzy punkty")
        XCTAssertEqual(settings.problem(for: plain), L10n.tr("alias.problem.local_target"))
    }

    // MARK: Commands that stop something

    func testPhraseOfAStoppingCommandCannotBeReplaced() throws {
        let settings = makeSettings(try makeDefaults())
        for id in ["pause", "finish", "endConversation"] {
            XCTAssertFalse(settings.setBuiltinPhrase("Moja fraza", for: id), id)
            XCTAssertEqual(settings.problem(for: CommandAlias(phrase: "Moja fraza", targetID: id, replacesBuiltin: true)),
                           L10n.tr("alias.problem.always_on"), id)
        }
        XCTAssertTrue(settings.commandAliases.isEmpty)
        // An additional shortcut is allowed, and the command keeps its own phrase.
        settings.saveAlias(CommandAlias(phrase: "Moja fraza", targetID: "finish"))
        XCTAssertEqual(settings.commandRequest(for: "Moja fraza"), .text("Zakończ nagrywanie"))
        XCTAssertEqual(settings.commandRequest(for: "Zakończ nagrywanie"), .text("Zakończ nagrywanie"))
    }

    /// A replacement of a stopping command written into the preferences by hand is ignored, not deleted.
    func testInjectedReplacementOfAStoppingCommandIsIgnored() throws {
        usePolishInterface()
        let defaults = try makeDefaults()
        let json = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","phrase":"Fraza pierwsza","targetID":"finish","instruction":"","replacesBuiltin":true},
          {"id":"22222222-2222-2222-2222-222222222222","phrase":"Fraza druga","targetID":"pause","instruction":"","replacesBuiltin":true},
          {"id":"33333333-3333-3333-3333-333333333333","phrase":"Fraza trzecia","targetID":"endConversation","instruction":"","replacesBuiltin":true},
          {"id":"44444444-4444-4444-4444-444444444444","phrase":"Zakończ nagrywanie","targetID":"hideBar","instruction":""}
        ]
        """
        defaults.set(Data(json.utf8), forKey: "commandAliases")
        let settings = makeSettings(defaults)
        for (id, original, phrase) in [("finish", "Zakończ nagrywanie", "Fraza pierwsza"),
                                       ("pause", "Wstrzymaj nagrywanie", "Fraza druga"),
                                       ("endConversation", "Zakończ rozmowę", "Fraza trzecia")] {
            XCTAssertFalse(settings.isReplacedBuiltin(original), original)
            XCTAssertEqual(settings.commandRequest(for: original), .text(original))
            XCTAssertEqual(settings.commandPreview(for: original), original)
            XCTAssertNil(settings.builtinReplacement(for: id), id)
            XCTAssertEqual(settings.expandedCommand(phrase), phrase)
            // It holds no phrase either, and the command's own phrase stays taken.
            XCTAssertNil(settings.problem(for: CommandAlias(phrase: phrase, targetID: "show")), phrase)
            XCTAssertNotNil(settings.problem(for: CommandAlias(phrase: original, targetID: "show")), original)
        }
        XCTAssertEqual(settings.commandAliases.count, 4, "nothing is lost by reading")
        XCTAssertEqual(defaults.data(forKey: "commandAliases"), Data(json.utf8))
    }

    // MARK: Hints and choices

    /// A hint must not send the user to a command that is off.
    func testHintForACommandThatIsOffSaysItIsOff() throws {
        usePolishInterface()
        let settings = makeSettings(try makeDefaults())
        let notes = ["Zapisz notatkę", "Pokaż notatki"]
        let transfers = ["Wklej z półki do T3 i wyślij", "Nie wklejaj z półki do T3"]
        for phrase in notes { XCTAssertEqual(settings.commandPreview(for: phrase), L10n.tr("notes.clarify"), phrase) }
        for phrase in transfers { XCTAssertEqual(settings.commandPreview(for: phrase), L10n.tr("notes.transfer_help"), phrase) }

        settings.disableCommand(.note)
        assertOff(settings, notes)
        assertNotRefused(settings, transfers + ["Zapisz w Notatkach Apple: test"])
        XCTAssertTrue(settings.enableCommand(.note))
        settings.disableCommand(.shelfT3)
        assertOff(settings, transfers)
        assertNotRefused(settings, notes)
    }

    /// Both answers to “This phrase is taken”: keeping the command off changes nothing, the other deletes only the
    /// phrases shown.
    func testBothChoicesOfAPhraseConflict() throws {
        let defaults = try makeDefaults()
        let settings = makeSettings(defaults)
        let input = "Zapisz na półce: popraw testy"
        let taken = CommandAlias(phrase: "Zapisz na półce", targetID: "draftT3")
        let other = CommandAlias(phrase: "Myśl mocniej", targetID: "effort")
        settings.disableCommand(.note)
        settings.saveAlias(taken)
        settings.saveAlias(other)

        // “Zostaw wyłączoną”: the switch only asked.
        XCTAssertFalse(settings.enableCommand(.note))
        for current in [settings, makeSettings(defaults)] {
            XCTAssertEqual(current.disabledCommands, [.note])
            XCTAssertEqual(current.commandAliases, [taken, other])
            XCTAssertEqual(current.commandRequest(for: input), .text("Wpisz w T3 Code: popraw testy"))
        }

        // “Usuń i włącz”.
        XCTAssertTrue(settings.enableCommand(.note, removing: settings.conflicts(enabling: .note)))
        for current in [settings, makeSettings(defaults)] {
            XCTAssertTrue(current.disabledCommands.isEmpty)
            XCTAssertEqual(current.commandAliases, [other])
            XCTAssertEqual(current.commandRequest(for: input), .text(input))
        }
    }

    /// Preferences from before this switch: every command is on and no shortcut is lost, not even one that a later
    /// built-in command took over. Turning that command off gives the shortcut its phrase back.
    func testOlderPreferencesKeepEveryCommandOnAndEveryShortcut() throws {
        let defaults = try makeDefaults()
        let legacyJSON = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","phrase":"Stary skrót","targetID":"marker","instruction":""},
          {"id":"22222222-2222-2222-2222-222222222222","phrase":"Dodaj marker","targetID":"hideBar","instruction":""}
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "commandAliases")
        let settings = makeSettings(defaults)
        XCTAssertTrue(settings.disabledCommands.isEmpty)
        XCTAssertNil(defaults.object(forKey: "disabledBuiltinCommands"), "reading writes nothing")
        XCTAssertEqual(settings.commandAliases.map(\.phrase), ["Stary skrót", "Dodaj marker"])
        XCTAssertEqual(settings.expandedCommand("Stary skrót"), "Dodaj marker")
        XCTAssertEqual(settings.expandedCommand("Dodaj marker"), "Dodaj marker", "the built-in command wins")

        settings.disableCommand(.marker)
        let reloaded = makeSettings(defaults)
        XCTAssertEqual(reloaded.commandAliases, settings.commandAliases)
        XCTAssertEqual(reloaded.expandedCommand("Dodaj marker"), "Ukryj pasek")
        XCTAssertEqual(reloaded.expandedCommand("Stary skrót"), "Dodaj marker")
        XCTAssertEqual(reloaded.conflicts(enabling: .marker).map(\.phrase), ["Dodaj marker"])
    }
}
