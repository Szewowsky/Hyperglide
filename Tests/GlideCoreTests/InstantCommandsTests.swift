import XCTest
@testable import GlideCore

final class InstantCommandsTests: XCTestCase {

    func testOpenSimpleNames() {
        XCTAssertEqual(InstantCommands.actions(for: "Open Safari."), [.open("Safari")])
        XCTAssertEqual(InstantCommands.actions(for: "please launch Visual Studio Code"), [.open("Visual Studio Code")])
        XCTAssertEqual(InstantCommands.actions(for: "switch to Slack"), [.open("Slack")])
        XCTAssertEqual(InstantCommands.actions(for: "go to github.com"), [.open("github.com")])
        XCTAssertEqual(InstantCommands.actions(for: "open https://example.com/a?b=1"), [.open("https://example.com/a?b=1")])
    }

    func testRequestsThatNeedTheModel() {
        for text in ["open the settings", "open Safari and search for cats", "open my last email", "go to settings",
                     "open a new folder in Finder", "send an email to Sam", "open", "scroll to the bottom", "open file.txt in Notes",
                     "delete this", "open Notes then write a list"] {
            XCTAssertNil(InstantCommands.actions(for: text), text)
        }
    }

    func testShortcutsGoToTheModelWhenGlideIsInFront() {
        for text in ["paste", "undo", "select all", "save", "new tab", "reload"] {
            XCTAssertNil(InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari", frontIsSelf: true), text)
        }
        XCTAssertEqual(InstantCommands.actions(for: "scroll down", frontIsSelf: true), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "open Safari", frontIsSelf: true), [.open("Safari")])
    }

    func testShortcutsAndScrolling() {
        XCTAssertNil(InstantCommands.actions(for: "New tab"), "unknown app: ⌘T may not mean a tab")
        XCTAssertEqual(InstantCommands.actions(for: "New tab", frontmostBundleID: "com.apple.Safari"),
                       [.key([KeyCombo(modifiers: [.command], key: "t")])])
        XCTAssertEqual(InstantCommands.actions(for: "undo please"), [.key([KeyCombo(modifiers: [.command], key: "z")])])
        XCTAssertEqual(InstantCommands.actions(for: "scroll down"), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "Scroll up a lot!"), [.scroll(nil, dx: 0, dy: -15)])
    }

    func testShortcutsDependOnTheFrontmostApp() {
        let cmd = { (key: String) -> [Action] in [.key([KeyCombo(modifiers: [.command], key: key)])] }
        let cases: [(String, String?, [Action]?)] = [
            ("refresh", "com.apple.mail", nil), // ⌘R is Reply in Mail
            ("refresh", "com.apple.dt.Xcode", nil), // and Run in Xcode
            ("refresh", nil, nil),
            ("refresh", "com.apple.Safari", cmd("r")),
            ("reload the page", "com.google.Chrome", cmd("r")),
            ("new tab", "com.apple.finder", cmd("t")),
            ("new tab", "com.apple.TextEdit", nil), // ⌘T is the Fonts panel
            ("new tab", "com.apple.mail", nil), // and never `open "tab"`
            ("close tab", "com.apple.Preview", nil), // ⌘W would close the window
            ("close tab", "com.googlecode.iterm2", cmd("w")),
            ("undo", nil, cmd("z")),
            ("copy", "com.apple.mail", cmd("c")),
            ("find", "com.apple.mail", cmd("f")),
            ("go back", "com.apple.Safari", cmd("[")),
            ("go back", "com.apple.dt.Xcode", nil), // ⌘[ outdents
            ("go forward", "org.mozilla.firefox", cmd("]")),
            ("go back to the inbox", "com.apple.Safari", nil),
        ]
        for (text, bundle, expected) in cases {
            XCTAssertEqual(InstantCommands.actions(for: text, frontmostBundleID: bundle), expected, "\(text) in \(bundle ?? "nil")")
        }
        XCTAssertTrue(KnownApps.tabbedBundleIDs.isSuperset(of: KnownApps.browserBundleIDs))
        // The one browser list, also used to load pages in the current tab (AppLauncher).
        XCTAssertEqual(KnownApps.browserBundleIDs, [
            "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
            "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox",
            "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "org.chromium.Chromium",
        ], "the same list AppLauncher had, so loading pages in the current tab is unchanged")
    }

    func testPageScrollsAndAgain() {
        XCTAssertEqual(InstantCommands.actions(for: "page down"), [.scroll(nil, dx: 0, dy: 25)])
        XCTAssertEqual(InstantCommands.actions(for: "Page up."), [.scroll(nil, dx: 0, dy: -25)])
        XCTAssertEqual(InstantCommands.actions(for: "scroll down a page"), [.scroll(nil, dx: 0, dy: 25)])
        let now = Date()
        let recent = (at: now.addingTimeInterval(-5), dy: -15)
        XCTAssertEqual(InstantCommands.actions(for: "again", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "more", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "a little more", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -7)])
        XCTAssertNil(InstantCommands.actions(for: "again", lastScroll: (now.addingTimeInterval(-20), 5), now: now), "too long ago")
        XCTAssertNil(InstantCommands.actions(for: "again"), "no scroll to repeat")
        XCTAssertEqual(InstantCommands.actions(for: "scroll down more"), [.scroll(nil, dx: 0, dy: 5)])
    }

    func testAppNotesInTheScreenBlock() {
        for id in ["com.superlogical.rex", "dev.herdr.app"] {
            XCTAssertEqual(AppNotes.note(forBundleID: id), AppNotes.note(forBundleID: "com.apple.Terminal"))
        }
        let safari = ScreenObservation(appName: "Safari", bundleID: "com.apple.Safari", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(safari).contains("app notes: ⌘L focuses the address bar"))
        AppNotes.custom = ["com.apple.Safari": "", "com.example.App": "Use the sidebar <b>"]
        defer { AppNotes.custom = [:] }
        XCTAssertFalse(ObservationFormatter.format(safari).contains("app notes:"), "an empty custom note hides the built-in one")
        let custom = ScreenObservation(appName: "App", bundleID: "com.example.App", canvas: .unknown, elements: [])
        XCTAssertTrue(ObservationFormatter.format(custom).contains("app notes: Use the sidebar ‹b>"), "cleaned like screen text")
        XCTAssertEqual(AppNotes.parse(Data(#"{"a": "b"}"#.utf8)), ["a": "b"])
        XCTAssertEqual(AppNotes.parse(Data("not json".utf8)), [:])
    }

    // MARK: - Polish commands (K1)

    func testPolishOpenVariantsAndAddresses() {
        let cases: [(String, [Action])] = [
            ("Otwórz Safari.", [.open("Safari")]),
            ("otworz Safari,", [.open("Safari")]),
            ("uruchom Visual Studio Code", [.open("Visual Studio Code")]),
            ("włącz Slack", [.open("Slack")]),
            ("odpal Terminal", [.open("Terminal")]),
            ("przełącz na Slack", [.open("Slack")]),
            ("proszę otwórz Safari", [.open("Safari")]),
            ("Otwórz Safari, proszę.", [.open("Safari")]),
            ("Hej Glide, uruchom Notes.", [.open("Notes")]),
            ("przejdź do github.com", [.open("github.com")]),
            ("wejdź na github.com", [.open("github.com")]),
            ("otwórz https://example.com/a?b=1", [.open("https://example.com/a?b=1")]),
            ("Otwórz Książki.", [.open("Książki")]),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(InstantCommands.actions(for: input), expected, input)
        }
    }

    /// A spoken file name must never become `https://<name>` (B05/B19): it goes to the model instead.
    func testFileNamesAreNotWebAddresses() {
        for text in ["Otwórz raport.pub", "Otwórz raport.pdf", "Otwórz README.md", "Otwórz main.swift", "otwórz zdjęcie.PNG",
                     "otwórz notatki.txt", "otwórz dane.json", "otwórz umowa.docx", "open budget.xlsx",
                     "przejdź do README.md", "wejdź na install.sh", "go to main.py", "open clip.mov", "otwórz paczka.zip"] {
            XCTAssertNil(InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari"), text)
        }
        let kept: [(String, [Action])] = [
            ("przejdź do github.com", [.open("github.com")]),
            ("otwórz https://readme.md", [.open("https://readme.md")]),
            ("wejdź na wp.pl", [.open("wp.pl")]),
            ("otwórz claude.ai", [.open("claude.ai")]),
            ("otwórz zoom.us", [.open("zoom.us")]),
            ("open Slack.app", [.open("Slack.app")]),
            ("otwórz /tmp/raport.pdf", [.open("/tmp/raport.pdf")]),
            ("otwórz ~/Documents/Raport.pdf", [.open("~/Documents/Raport.pdf")]),
        ]
        for (text, expected) in kept {
            XCTAssertEqual(InstantCommands.actions(for: text), expected, text)
        }
        XCTAssertTrue(FileNameCheck.looksLikeFileName("README.md"))
        XCTAssertFalse(FileNameCheck.looksLikeFileName("github.com/x/README.md"), "a file in a URL path")
        XCTAssertFalse(FileNameCheck.looksLikeFileName("https://readme.md"))
        XCTAssertFalse(FileNameCheck.looksLikeFileName("readme.md:8080"))
        XCTAssertFalse(FileNameCheck.looksLikeFileName(".md"))
    }

    /// "Otwórz nie Safari" is no plain request to open Safari: the model hears it whole.
    func testNegatedOpenNeedsTheModel() {
        for text in ["Otwórz nie Safari", "otwórz Safari nie Chrome", "uruchom nigdy Slack", "przełącz na nie Slack",
                     "otwórz zamiast Safari", "open not Safari", "launch never Slack", "open Safari instead"] {
            XCTAssertNil(InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari"), text)
        }
        XCTAssertEqual(InstantCommands.actions(for: "Otwórz Safari"), [.open("Safari")])
    }

    func testPolishGlobalShortcutsAndSelfGuard() {
        let cmd = { (mods: [KeyModifier], key: String) -> [Action] in
            [.key([KeyCombo(modifiers: mods, key: key)])]
        }
        let cases: [(String, [Action])] = [
            ("nowe okno", cmd([.command], "n")),
            ("otwórz nowe okno", cmd([.command], "n")),
            ("cofnij", cmd([.command], "z")),
            ("ponów", cmd([.command, .shift], "z")),
            ("ponow", cmd([.command, .shift], "z")),
            ("kopiuj", cmd([.command], "c")),
            ("skopiuj", cmd([.command], "c")),
            ("wklej", cmd([.command], "v")),
            ("wklej to", cmd([.command], "v")),
            ("zaznacz wszystko", cmd([.command], "a")),
            ("zapisz", cmd([.command], "s")),
            ("znajdź", cmd([.command], "f")),
            ("znajdz", cmd([.command], "f")),
            ("powiększ", cmd([.command], "=")),
            ("przybliż", cmd([.command], "=")),
            ("pomniejsz", cmd([.command], "-")),
            ("oddal", cmd([.command], "-")),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(InstantCommands.actions(for: input), expected, input)
            XCTAssertNil(InstantCommands.actions(for: input, frontmostBundleID: "com.apple.Safari", frontIsSelf: true),
                         "\(input) must go to model when Glide is in front")
        }
        XCTAssertEqual(InstantCommands.actions(for: "przewiń w dół", frontIsSelf: true), [.scroll(nil, dx: 0, dy: 5)])
        XCTAssertEqual(InstantCommands.actions(for: "otwórz Safari", frontIsSelf: true), [.open("Safari")])
        XCTAssertNil(InstantCommands.actions(for: "zapisz to"), "reserved for Glide NoteShelf")
    }

    func testPolishTabAndBrowserGates() {
        let cmd = { (mods: [KeyModifier], key: String) -> [Action] in
            [.key([KeyCombo(modifiers: mods, key: key)])]
        }
        let tabbedCases: [(String, String?, [Action]?)] = [
            ("nowa karta", nil, nil),
            ("nowa karta", "com.apple.mail", nil),
            ("nowa karta", "com.apple.TextEdit", nil),
            ("nowa karta", "com.apple.Safari", cmd([.command], "t")),
            ("otwórz nową kartę", "com.apple.Safari", cmd([.command], "t")),
            ("otworz nowa karte", "com.apple.finder", cmd([.command], "t")),
            ("zamknij kartę", "com.apple.Preview", nil),
            ("zamknij kartę", "com.googlecode.iterm2", cmd([.command], "w")),
            ("otwórz ponownie zamkniętą kartę", "com.apple.Safari", cmd([.command, .shift], "t")),
            ("przywróć zamkniętą kartę", "com.apple.mail", nil),
            ("następna karta", "com.google.Chrome", cmd([.command, .shift], "]")),
            ("poprzednia karta", "com.apple.Safari", cmd([.command, .shift], "[")),
            ("nowa karta", "com.apple.Safari", cmd([.command], "t")),
        ]
        for (input, bundle, expected) in tabbedCases {
            XCTAssertEqual(InstantCommands.actions(for: input, frontmostBundleID: bundle), expected,
                           "\(input) in \(bundle ?? "nil")")
        }

        let browserCases: [(String, String?, [Action]?)] = [
            ("odśwież", nil, nil),
            ("odśwież", "com.apple.mail", nil),
            ("odśwież", "com.apple.dt.Xcode", nil),
            ("odśwież", "com.apple.finder", nil),
            ("odśwież", "com.apple.Safari", cmd([.command], "r")),
            ("odswiez strone", "com.google.Chrome", cmd([.command], "r")),
            ("przeładuj", "com.apple.Safari", cmd([.command], "r")),
            ("przeladuj strone", "org.mozilla.firefox", cmd([.command], "r")),
            ("wróć", "com.apple.Safari", cmd([.command], "[")),
            ("wróć", "com.apple.dt.Xcode", nil),
            ("do przodu", "org.mozilla.firefox", cmd([.command], "]")),
            ("do przodu", "com.apple.finder", nil),
        ]
        for (input, bundle, expected) in browserCases {
            XCTAssertEqual(InstantCommands.actions(for: input, frontmostBundleID: bundle), expected,
                           "\(input) in \(bundle ?? "nil")")
        }
    }

    func testPolishScrollingAndRepeat() {
        let cases: [(String, Int)] = [
            ("przewiń w dół", 5),
            ("przewin w dol,", 5),
            ("na dół", 5),
            ("w dół", 5),
            ("przewiń w górę", -5),
            ("przewin do gory.", -5),
            ("do góry", -5),
            ("w górę", -5),
            ("przewiń trochę w dół", 2),
            ("przewiń odrobinę w górę", -2),
            ("przewiń dużo w dół", 15),
            ("przewiń mocno w górę", -15),
            ("strona w dół", 25),
            ("stronę w górę", -25),
        ]
        for (input, dy) in cases {
            XCTAssertEqual(InstantCommands.actions(for: input), [.scroll(nil, dx: 0, dy: dy)], input)
        }

        let now = Date()
        let recent = (at: now.addingTimeInterval(-5), dy: -15)
        XCTAssertEqual(InstantCommands.actions(for: "jeszcze", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "jeszcze raz", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "więcej", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -15)])
        XCTAssertEqual(InstantCommands.actions(for: "trochę więcej", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -7)])
        XCTAssertEqual(InstantCommands.actions(for: "jeszcze trochę", lastScroll: recent, now: now), [.scroll(nil, dx: 0, dy: -7)])
        XCTAssertNil(InstantCommands.actions(for: "jeszcze", lastScroll: (now.addingTimeInterval(-20), 5), now: now))
        XCTAssertNil(InstantCommands.actions(for: "jeszcze"))
    }

    func testPolishRequestsThatNeedTheModel() {
        let controls = [
            "otwórz Safari i znajdź przepis na pierogi",
            "cofnij ostatnią zmianę w dokumencie i zapisz",
            "czy mam nową kartę?",
            "efekt",
            "karta graficzna",
            "włącz efekt",
            "otwórz ustawienia",
            "przejdź do ustawień",
            "otwórz mój ostatni mail",
            "otwórz nowy folder w Finderze",
            "otwórz plik.txt w Notatkach",
            "przewiń na sam dół strony",
            "nie otwieraj Safari",
            "jak otworzyć nową kartę?",
            "zamknij wszystkie karty oprócz tej",
            "zapisz ten dokument jako PDF",
            "wklej to do notatki i popraw",
            "zapisz to",
        ]
        for text in controls {
            XCTAssertNil(InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari"), text)
        }
    }

    func testPolishMatchingLatencyMedianUnderOneMillisecond() {
        let samples = [
            "Otwórz Safari.", "uruchom Visual Studio Code", "nowa karta", "zamknij kartę",
            "przewiń w dół", "do góry", "cofnij", "ponów", "odśwież", "przeładuj",
            "kopiuj", "wklej", "zaznacz wszystko", "znajdź", "powiększ", "pomniejsz",
            "otwórz Safari i znajdź przepis na pierogi", "czy mam nową kartę?",
            "cofnij ostatnią zmianę w dokumencie i zapisz", "karta graficzna",
        ]
        // Warm up static tables once.
        _ = InstantCommands.actions(for: "otwórz Safari", frontmostBundleID: "com.apple.Safari")

        let iterations = 100
        var durationsNs: [UInt64] = []
        durationsNs.reserveCapacity(samples.count * iterations)
        for _ in 0..<iterations {
            for sample in samples {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = InstantCommands.actions(for: sample, frontmostBundleID: "com.apple.Safari")
                let end = DispatchTime.now().uptimeNanoseconds
                durationsNs.append(end &- start)
            }
        }
        durationsNs.sort()
        let medianMs = Double(durationsNs[durationsNs.count / 2]) / 1_000_000.0
        let p95Ms = Double(durationsNs[(durationsNs.count * 95) / 100]) / 1_000_000.0
        print(String(format: "InstantCommands PL latency: median=%.4f ms, p95=%.4f ms (n=%d)",
                     medianMs, p95Ms, durationsNs.count))
        XCTAssertLessThan(medianMs, 1.0, "Median matching latency must stay under 1 ms")
    }
}
