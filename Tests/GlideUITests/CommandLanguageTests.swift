import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The interface language chooses the phrases that are shown. What is recognized, and what the user changed, stays.
@MainActor
final class CommandLanguageTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        AppLocalization.shared.resetToSystem()
        super.tearDown()
    }

    private func makeSettings(_ aliases: [CommandAlias] = []) throws -> (AppSettings, UserDefaults) {
        let suite = "app.glide.tests.command-language.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        if !aliases.isEmpty { defaults.set(try JSONEncoder().encode(aliases), forKey: "commandAliases") }
        return (AppSettings(defaults: defaults, preferredLanguages: ["en-US"]), defaults)
    }

    private func command(_ input: String, _ settings: AppSettings) -> LocalCommand? {
        guard case .text(let text) = settings.commandRequest(for: input) else { return nil }
        return LocalCommand.recognize(text)
    }

    func testTheSheetFollowsTheInterfaceLanguageAtOnce() throws {
        let (settings, _) = try makeSettings()
        let marker = try XCTUnwrap(SettingsCommandCatalog.basicEntry(id: "marker"))
        var copied: [String] = []
        let clipboard = SettingsCommandClipboard { copied.append($0) }
        for (language, phrase) in [(InterfaceLanguage.system, "Add a marker"), (.polish, "Dodaj marker"), (.english, "Add a marker")] {
            settings.interfaceLanguage = language
            XCTAssertEqual(marker.phrase, phrase)
            XCTAssertEqual(CommandAlias(phrase: "Moment", targetID: "marker").title, phrase)
            clipboard.copy(marker)
            XCTAssertEqual(copied.last, phrase)
            // Either language can be tested; the answer is in the interface language.
            for said in ["Dodaj marker", "Add a marker", "postaw znacznik"] {
                XCTAssertEqual(settings.commandPreview(for: said), phrase, said)
            }
        }
        XCTAssertFalse(SettingsCommandCatalog.targets.contains { $0.phrase.contains { "ąćęłńóśźż".contains($0) } })
        XCTAssertFalse(L10n.tr("local_cmd.msg.help").contains { "ąćęłńóśźż".contains($0) })
        // The system language: Polish shows Polish, any other English.
        for (preferred, phrase) in [("pl-PL", "Dodaj marker"), ("de-DE", "Add a marker")] {
            AppLocalization.shared.setSelection(.system, preferredLanguages: [preferred])
            XCTAssertEqual(marker.phrase, phrase, preferred)
        }
    }

    /// Every phrase a message tells the user to say is a command, in the language of that message.
    func testHintsNameRealCommands() throws {
        let keys = ["notes.empty.example1", "notes.empty.example2", "notes.empty.example3", "notes.empty.example4", "notes.feedback.saved",
                    "notes.error.position", "notes.error.empty", "notes.error.no_selection", "notes.error.no_clipboard",
                    "notes.error.text_only", "settings.behavior.drawings_footer", "mic_check.prompt",
                    "ss.error.app_not_running", "ss.error.no_response", "ss.error.interrupted"]
        for language in ResolvedInterfaceLanguage.allCases {
            L10n.setSelection(language == .polish ? .polish : .english)
            let quoted = try NSRegularExpression(pattern: "[„“]([^”]+)”")
            var count = 0
            for key in keys {
                let text = L10n.tr(key)
                for match in quoted.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    let phrase = String(text[try XCTUnwrap(Range(match.range(at: 1), in: text))])
                    guard phrase != "%@" else { continue }
                    count += 1
                    let command = LocalCommand.recognize(phrase.replacingOccurrences(of: "…", with: ": x"))
                    if key == "notes.error.empty" {
                        XCTAssertEqual(CommandFamily.owner(of: phrase), .note, phrase)
                    } else {
                        XCTAssertNotNil(command.flatMap(CommandFamily.init) ?? (command == .screenStudio(.openControls) ? .status : nil),
                                        "\(key): \(phrase)")
                    }
                }
            }
            XCTAssertGreaterThanOrEqual(count, keys.count)

            let hints = [LocalCommandRouter.Messages.shelfPasteHelp(scope: nil, position: 2),
                         LocalCommandRouter.Messages.shelfPasteHelp(scope: nil, position: 2, newThread: true),
                         LocalCommandRouter.Messages.shelfPasteHelp(scope: .images, position: 2, newThread: true),
                         LocalCommandRouter.Messages.shelfPasteHelp(scope: .texts, position: 2),
                         try XCTUnwrap(FieldPasteError.t3Hint(for: .paste(2, content: .imageWithCaption, scope: .images)).errorDescription)]
            for hint in hints {
                for match in quoted.matches(in: hint, range: NSRange(hint.startIndex..., in: hint)) {
                    let phrase = String(hint[try XCTUnwrap(Range(match.range(at: 1), in: hint))])
                    guard phrase.contains("2") else { continue } // “tekst”, “screen” and “wpis” alone.
                    XCTAssertEqual(LocalCommand.recognize(phrase).flatMap(CommandFamily.init), .shelfT3, phrase)
                }
            }
            XCTAssertEqual(LocalCommandRouter.Messages.shelfPasteHelp(scope: .texts, position: 2).contains("Wklej"), language == .polish)
        }
    }

    func testOwnPhrasesReplacementsAndSwitchesSurviveALanguageChange() throws {
        let (settings, defaults) = try makeSettings()
        settings.interfaceLanguage = .polish
        settings.saveAlias(CommandAlias(phrase: "Mocniej", targetID: "effort"))
        settings.saveAlias(CommandAlias(phrase: "Streść", targetID: CommandAlias.agent, instruction: "Streść ten ekran"))
        XCTAssertTrue(settings.setBuiltinPhrase("Mój znacznik", for: "marker"))
        XCTAssertTrue(settings.setBuiltinPhrase("Moja notatka", for: "note"))
        XCTAssertTrue(settings.disableCommand(.model))
        let aliases = settings.commandAliases
        let saved = defaults.data(forKey: "commandAliases")

        for language in [InterfaceLanguage.english, .system, .polish] {
            settings.interfaceLanguage = language
            XCTAssertEqual(settings.commandAliases, aliases)
            XCTAssertEqual(defaults.data(forKey: "commandAliases"), saved)
            XCTAssertEqual(settings.disabledCommands, [.model])
            XCTAssertEqual(command("Mocniej", settings), .glide(.effort("high")))
            XCTAssertEqual(command("Mój znacznik", settings), .screenStudio(.marker))
            XCTAssertEqual(command("Moja notatka: Kup „mikrofon”", settings), .glide(.note(.save(.text, "Kup „mikrofon”"))))
            XCTAssertEqual(settings.commandRequest(for: "Streść"), .text("Streść ten ekran"))
            // Off in both languages, in every phrasing.
            for off in ["Przełącz na Opusa", "Switch to Opus", "Use Sonnet"] {
                XCTAssertEqual(settings.commandRequest(for: off), .refused(L10n.tr("alias.disabled.message")), off)
            }
            // The replaced default stops in both languages; other phrasings keep working in both.
            for old in ["Dodaj marker", "Add a marker", "Zapisz na półce: x", "Save to the Shelf: x"] {
                XCTAssertEqual(settings.commandRequest(for: old), .refused(L10n.tr("alias.replaced.builtin_message")), old)
            }
            for other in ["Postaw znacznik", "Place a marker"] { XCTAssertEqual(command(other, settings), .screenStudio(.marker), other) }
        }
    }

    func testEveryCommandIsOffInBothLanguages() throws {
        let (settings, _) = try makeSettings()
        for entry in SettingsCommandCatalog.targets {
            guard let family = entry.family, family.canBeDisabled else { continue }
            XCTAssertTrue(settings.disableCommand(family))
            for wording in [entry.polish, entry.english] {
                let said = wording.copyText + entry.dictation
                XCTAssertEqual(settings.commandRequest(for: said), .refused(L10n.tr("alias.disabled.message")), said)
            }
            XCTAssertTrue(settings.enableCommand(family))
        }
    }

    /// Phrases from before the English commands keep their meaning. A new one can't be taken from a command.
    func testASavedPhraseWinsOverAnEnglishCommandAndANewOneIsRefused() throws {
        let (settings, _) = try makeSettings([
            CommandAlias(phrase: "New thread", targetID: CommandAlias.agent, instruction: "Napisz nowy wątek na X"),
            CommandAlias(phrase: "Show the Shelf", targetID: "hideBar"),
            CommandAlias(phrase: "Add a marker", targetID: "marker", replacesBuiltin: true),
        ])
        for language in [InterfaceLanguage.polish, .english] {
            settings.interfaceLanguage = language
            XCTAssertEqual(settings.commandRequest(for: "New thread"), .text("Napisz nowy wątek na X"))
            XCTAssertTrue(settings.isAssistantShortcut("New thread"))
            XCTAssertEqual(command("Show the Shelf", settings), .glide(.hideBar))
            XCTAssertEqual(command("Add a marker", settings), .screenStudio(.marker))
            XCTAssertEqual(settings.commandRequest(for: "Dodaj marker"), .refused(L10n.tr("alias.replaced.builtin_message")))
            for (phrase, target) in [("Hide the bar", "show"), ("Clear drawings", "show"), ("Stop recording", "show"),
                                     ("Ukryj pasek", "show"), ("Type", "note"), ("Save", "draftT3"), ("Save to", "draftT3"),
                                     ("Type in T3", "note"), ("Save to the Shelf quickly", "draftT3")] {
                XCTAssertNotNil(settings.problem(for: CommandAlias(phrase: phrase, targetID: target)), phrase)
            }
            XCTAssertNil(settings.problem(for: CommandAlias(phrase: "Bookmark this", targetID: "marker")))
            XCTAssertNil(settings.problem(for: CommandAlias(phrase: "Quick note", targetID: "note")))
        }
        // A command that is off gives its English phrase away too, and asks for it back.
        XCTAssertTrue(settings.disableCommand(.hideBar))
        settings.saveAlias(CommandAlias(phrase: "Hide the bar", targetID: "clearDrawings"))
        XCTAssertEqual(command("Hide the bar", settings), .glide(.clearDrawings))
        XCTAssertEqual(settings.conflicts(enabling: .hideBar).map(\.phrase), ["Hide the bar"])
        XCTAssertFalse(settings.enableCommand(.hideBar))
    }

    /// The same questions before anything runs, and the phrases behind Glide's own buttons in either language.
    func testRouterAsksTheSameAndRunsTheButtonsInBothLanguages() async throws {
        let (settings, _) = try makeSettings()
        settings.confirmEveryChange = true
        var questions: [String] = []
        var notes: [NoteCommand] = []
        var ran: [String] = []
        let router = LocalCommandRouter(
            settings: settings, confirm: { questions.append($0); return false }, hideBar: { ran.append("hide") }, openSettings: {},
            clearDrawings: {}, setRecording: { _ in ran.append("record") }, setConversation: { _ in }, feedback: { _, _ in },
            actions: LocalCommandActions(
                openT3: { _, _ in ran.append("t3"); return "" },
                screenStudio: { command, approve in try await approve?(); ran.append("\(command)"); return "" },
                note: { command, _ in notes.append(command); return "" }))
        for language in [InterfaceLanguage.polish, .english] {
            settings.interfaceLanguage = language
            for (polish, english) in [("Rozpocznij nagrywanie", "Start recording"), ("Zakończ nagrywanie", "Stop recording"),
                                      ("Dodaj marker", "Add a marker"), ("Otwórz T3 Code", "Open T3 Code"),
                                      ("Wpisz w T3 Code: x", "Type in T3 Code: x")] {
                var asked: [[String]] = []
                for phrase in [polish, english] {
                    questions = []
                    XCTAssertTrue(router.handle(phrase, agentBusy: false), phrase)
                    await router.currentTask?.value
                    XCTAssertEqual(questions.count, 1, phrase)
                    asked.append(questions)
                }
                XCTAssertEqual(asked[0], asked[1], english)
            }
            XCTAssertTrue(ran.isEmpty, "\(ran)")

            notes = []
            for request in ["Wklej screen z półki do nowego wątku w T3 Code", "Pokaż półkę"] { // `AppDelegate.wireLocalCommands`
                XCTAssertTrue(router.handle(request, agentBusy: false), request)
                await router.currentTask?.value
            }
            XCTAssertEqual(notes, [.draftT3(newThread: true, content: .image), .show])
        }
        // Refused while the agent works, as in Polish.
        for phrase in ["Start recording", "Switch to Opus", "Paste image 4 into T3 Code", "Show the Shelf"] {
            XCTAssertTrue(router.handle(phrase, agentBusy: true), phrase)
            XCTAssertFalse(router.isBusy, phrase)
        }
    }
}
