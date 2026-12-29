import XCTest
@testable import GlideCore

/// The steps on the card: only what was done, in Hyperglide's language, without anything typed, any address or path.
@MainActor
final class AgentTaskStepsTests: XCTestCase {
    private let notes = TaskApp(bundleID: "com.apple.Notes", name: "Notatki", otherNames: ["Notes"])

    override func tearDown() async throws { L10n.setSelection(.system) }

    private func element(_ role: String, _ label: String, value: String? = nil, subrole: String? = nil) -> UIElementInfo {
        UIElementInfo(id: 1, role: role, subrole: subrole, label: label, value: value, frame: .zero)
    }

    private func screen(_ element: UIElementInfo) -> ScreenObservation {
        ScreenObservation(appName: "Notatki", canvas: Canvas(displayFrame: CGRect(x: 0, y: 0, width: 800, height: 600), size: CGSize(width: 800, height: 600)), elements: [element])
    }

    private func click(_ target: Target = .element(1), _ button: MouseButton = .left, _ count: Int = 1) -> Action {
        .click(target, button: button, count: count, modifiers: [])
    }

    private func task(_ actions: [(Action, UIElementInfo?)], outcome: ActionStepOutcome = .succeeded) -> AgentTask {
        var task = AgentTask(app: notes)
        for (action, element) in actions {
            task.willDo(action, on: element.map(screen))
            task.didDo(ActionStepRecord(kind: .click, outcome: outcome))
        }
        return task
    }

    private func texts(_ task: AgentTask, _ language: ResolvedInterfaceLanguage = .polish) -> [String] { task.steps.map { $0.text(in: language) } }
    private func click(on element: UIElementInfo, typed: [String] = []) -> String? {
        texts(task(typed.map { (.type($0), nil) } + [(click(), element)])).last
    }

    func testWhatIsSaidInBothLanguages() {
        let button = element("AXButton", "Eksportuj"), row = element("AXRow", "Plan odcinka"), field = element("AXTextField", "Tytuł", value: "x")
        let expected: [(Action, UIElementInfo?, String, String)] = [
            (.open("notes"), nil, "Otwieram Notatki", "Opening Notatki"), (.open("Mail"), nil, "Otwieram aplikację", "Opening the app"),
            (click(), button, "Klikam „Eksportuj”", "Clicking “Eksportuj”"), (click(), element("AXMenuItem", "Plik"), "Klikam „Plik”", "Clicking “Plik”"),
            (click(), row, "Klikam „Plan odcinka”", "Clicking “Plan odcinka”"), (click(), element("AXCell", "Marta Lis"), "Klikam „Marta Lis”", "Clicking “Marta Lis”"),
            (click(), element("AXRow", ""), "Klikam pozycję listy", "Clicking a list item"),
            (click(), field, "Klikam pole tekstowe", "Clicking a text field"), (click(), element("AXStaticText", "Treść dokumentu"), "Klikam element", "Clicking an element"),
            (click(.point(.zero)), button, "Klikam element", "Clicking an element"), (click(.element(9)), button, "Klikam element", "Clicking an element"),
            (click(.element(1), .left, 2), row, "Klikam dwukrotnie „Plan odcinka”", "Double-clicking “Plan odcinka”"),
            (click(.element(1), .left, 3), field, "Klikam trzykrotnie pole tekstowe", "Triple-clicking a text field"),
            (click(.element(1), .right), row, "Klikam prawym przyciskiem „Plan odcinka”", "Right-clicking “Plan odcinka”"),
            (click(.element(1), .middle), row, "Klikam środkowym przyciskiem „Plan odcinka”", "Middle-clicking “Plan odcinka”"),
            (.type("TAJNE"), nil, "Wpisuję tekst", "Typing text"), (.set(.element(1), "TAJNE"), field, "Wpisuję tekst", "Typing text"),
            (.key([KeyCombo(modifiers: [.command], key: "r")]), nil, "Naciskam ⌘R", "Pressing ⌘R"),
            (.key([KeyCombo(key: "h"), KeyCombo(key: "a")]), nil, "Naciskam klawisze", "Pressing keys"),
            (.key([KeyCombo(key: "q"), KeyCombo(key: "return")]), nil, "Naciskam Return", "Pressing Return"),
            (.scroll(nil, dx: 0, dy: 3), nil, "Przewijam w dół", "Scrolling down"), (.scroll(.element(1), dx: 0, dy: -3), row, "Przewijam w górę", "Scrolling up"),
            (.scroll(nil, dx: 3, dy: 0), nil, "Przewijam w prawo", "Scrolling right"), (.scroll(nil, dx: -3, dy: 0), nil, "Przewijam w lewo", "Scrolling left"),
            (.move(.element(1)), button, "Przesuwam kursor", "Moving the pointer"), (.drag(from: .element(1), to: .point(.zero)), row, "Przeciągam element", "Dragging an item"),
            (.wait(milliseconds: 5), nil, "Czekam", "Waiting"),
        ]
        for (action, element, polish, english) in expected {
            let task = task([(action, element)])
            XCTAssertEqual(texts(task), [polish], action.shortDescription)
            XCTAssertEqual(texts(task, .english), [english], action.shortDescription)
        }
    }

    func testWordsDrawingsAndEndsAreNoSteps() {
        let none: [Action] = [.say("TAJNE"), .confirm("TAJNE"), .done, .look(screenshot: true), .clearAnnotations]
        XCTAssertEqual(texts(task(none.map { ($0, nil) })), [])
    }

    func testOnlyWhatWasDoneCounts() {
        let button = element("AXButton", "Dalej")
        for (outcome, expected) in [(ActionStepOutcome.succeeded, ["Klikam „Dalej”"]), (.unknown, ["Próbuję kliknąć"]), (.failed, []), (.notExecuted, [])] {
            XCTAssertEqual(texts(task([(click(), button)], outcome: outcome)), expected, outcome.rawValue)
        }
        // A step that was only announced doesn't lend its name to the next one.
        var task = AgentTask(app: notes)
        task.willDo(click(), on: screen(button))
        task.didDo(ActionStepRecord(kind: .click, outcome: .failed))
        task.didDo(ActionStepRecord(kind: .click, outcome: .succeeded))
        XCTAssertEqual(task.steps, [])
        task.end(.done, changed: .no)
        task.willDo(click(), on: screen(button))
        task.didDo(ActionStepRecord(kind: .click, outcome: .succeeded))
        task.didOpenApp()
        XCTAssertEqual(task.steps, [], "nothing after the end")
    }

    /// Two of five keys, the first click of a double one: what was announced isn't what went out.
    func testOfAStepThatStoppedHalfwayOnlyTheKindIsTold() {
        let button = element("AXButton", "Dalej")
        let expected: [(Action, String, String)] = [
            (click(.element(1), .left, 2), "Próbuję kliknąć", "Trying to click"), (click(.element(1), .right), "Próbuję kliknąć", "Trying to click"),
            (.key([KeyCombo(key: "down", repeatCount: 5)]), "Próbuję nacisnąć klawisze", "Trying to press keys"),
            (.key([KeyCombo(key: "tab"), KeyCombo(modifiers: [.command], key: "s")]), "Próbuję nacisnąć klawisze", "Trying to press keys"),
            (.type("TAJNE"), "Próbuję wpisać tekst", "Trying to type text"), (.set(.element(1), "TAJNE"), "Próbuję wpisać tekst", "Trying to type text"),
            (.scroll(nil, dx: 0, dy: 3), "Próbuję przewinąć", "Trying to scroll"), (.move(.element(1)), "Próbuję przesunąć kursor", "Trying to move the pointer"),
            (.drag(from: .element(1), to: .element(1)), "Próbuję przeciągnąć element", "Trying to drag an item"),
            (.open("Notes"), "Próbuję otworzyć aplikację", "Trying to open the app"), (.wait(milliseconds: 5), "Próbuję poczekać", "Trying to wait"),
        ]
        for (action, polish, english) in expected {
            let task = task([(action, button)], outcome: .unknown)
            XCTAssertEqual(texts(task), [polish])
            XCTAssertEqual(texts(task, .english), [english])
        }
    }

    func testTheLastFortyOfAtMost120Characters() {
        let long = String(repeating: "Bardzo długa nazwa ", count: 30)
        let task = task((0..<45).map { (click(), element("AXRow", $0 == 44 ? long : "Ujęcie \($0)")) })
        XCTAssertEqual(task.steps.count, 40)
        XCTAssertEqual(texts(task).first, "Klikam „Ujęcie 5”")
        for language in ResolvedInterfaceLanguage.allCases { XCTAssertTrue(texts(task, language).allSatisfy { $0.count <= 120 }) }
        XCTAssertTrue(texts(task).last!.hasSuffix("…”"), texts(task).last!)
        let app = AgentTask.withOpenedApp(TaskApp(bundleID: "x", name: long))
        XCTAssertTrue(app.steps.allSatisfy { $0.text(in: .polish).count <= 120 })
        let keys = Array(repeating: KeyCombo(modifiers: [.command, .shift], key: "pagedown"), count: 60)
        XCTAssertTrue(texts(self.task([(.key(keys), nil)])).allSatisfy { $0.count <= 120 })
    }

    func testANameWithAnAddressOrAPathIsLeftOut() {
        let bad = ["https://example.com/inbox?token=TAJNE", "Otwórz https://zly.example", "example.com", "Strona www.przykład.pl i reszta", "mapy.example.com:8080/x",
                   "192.168.1.10", "localhost:3000", "marta@example.com", "mailto:marta", "tel:+48123456789", "/Users/someone/TAJNE", "Zapisz w ~/Dokumenty",
                   "Dokumenty/Umowy", #"C:\Users\TAJNE"#, "file:///tmp/a", "exam\u{200B}ple.com", "https:／／example．com", "a\u{2215}b\u{2215}c", "umowa.pdf",
                   "Serwer ::1", "fe80::1%en0", "[2001:db8::8a2e:370:7334]:8080", "2001:0db8:85a3:0000:0000:8a2e:0370:7334", "Serwer 2001：db8：：1", "a\u{2236}\u{2236}1", "::", "192。168。1。10",
                   String(repeating: "Bardzo długa nazwa ", count: 8) + "https://example.com"]
        for label in bad {
            XCTAssertEqual(click(on: element("AXButton", label)), "Klikam element", label)
            XCTAssertEqual(click(on: element("AXLink", label)), "Klikam element", label)
            XCTAssertEqual(click(on: element("AXRow", label)), "Klikam pozycję listy", label)
        }
        for label in ["Plan odcinka", "Dziś, 14:20", "Nagranie 01:14:20", "Wersja 2.0", "Koniec.", "Marta Lis: hej", "Nr 1.2.3", "Eksportuj…", "50% (kopia)"] {
            XCTAssertEqual(click(on: element("AXRow", label)), "Klikam „\(label)”", label)
        }
    }

    func testWhatWasTypedNeverComesBackAsAName() {
        let typed = "Hasło do sejfu 7391\nDruga linia"
        for label in ["Hasło do sejfu 7391", "Szukaj: hasło do sejfu 7391", "Hasło do sejfu…", "Hasło do sej", "Druga linia, dziś 14:20"] {
            XCTAssertEqual(click(on: element("AXRow", label), typed: [typed]), "Klikam pozycję listy", label)
        }
        XCTAssertEqual(click(on: element("AXButton", "Szukaj: Druga linia"), typed: [typed]), "Klikam element")
        XCTAssertEqual(click(on: element("AXRow", "Marta Lis"), typed: [typed]), "Klikam „Marta Lis”")
        // Letter by letter, as keys.
        let keys = Action.key(["s", "e", "j", "f", "space", "7"].map { KeyCombo(key: $0) })
        XCTAssertEqual(texts(task([(keys, nil), (click(), element("AXRow", "Sejf 7 i inne"))])).last, "Klikam pozycję listy")
        let letters = ["s", "e", "j", "f"].map { (Action.key([KeyCombo(key: $0)]), UIElementInfo?.none) }
        XCTAssertEqual(texts(task(letters + [(click(), element("AXRow", "Sejf"))])).last, "Klikam pozycję listy")
    }

    /// Neither text contains the other: the app shows only a part and adds its own.
    func testAPartOfWhatWasTypedIsNoNameEither() {
        let typed = "Projekt Bursztyn poufny\nKod 73, spotkanie z Żanetą w Łodzi"
        for label in ["Projekt Bursztyn · dziś", "Bursztyn", "dziś: BURSZTYN", "Bursz…", "Bursz", "O Bursztynie", "Projek", "Ulubiony projekt", "Wątek 73", "zaneta", "Lodz, Łodzi", "Ｂｕｒｓｚｔｙｎ", "Bur\u{200B}sztyn", "poufny?"] {
            for (role, expected) in [("AXRow", "Klikam pozycję listy"), ("AXCell", "Klikam pozycję listy"), ("AXButton", "Klikam element"), ("AXMenuItem", "Klikam element"), ("AXLink", "Klikam element")] {
                XCTAssertEqual(click(on: element(role, label), typed: [typed]), expected, "\(role) \(label)")
            }
        }
        for label in ["Eksportuj", "Marta Lis", "Nowa notatka", "Wątek 12"] {
            for role in ["AXRow", "AXButton"] { XCTAssertEqual(click(on: element(role, label), typed: [typed]), "Klikam „\(label)”", "\(role) \(label)") }
        }
        // Typed in pieces, long ago, and in a script without spaces.
        let pieces = ["Bur", "szt", "yn"] + (0..<300).map { "x\($0)" }
        XCTAssertEqual(click(on: element("AXButton", "Bursztyn"), typed: pieces), "Klikam element")
        XCTAssertEqual(click(on: element("AXRow", "秘密の計画・今日"), typed: ["東京の秘密計画"]), "Klikam pozycję listy")
    }

    /// An app groups a number its own way, cuts it off, or spells a code with dashes.
    func testWhatWasTypedIsKnownInAnotherShape() {
        for (typed, labels) in [
            ("AB CD", ["AB CD · dziś"]),
            ("48123456789", ["Tel. +48 123 456 789", "48-12-34-567", "123.456", "…6789", "481…", "Nr 48"]), ("7391", ["739", "73…", "73 91", "Kod: 7-3-9-1", "Sejf 7391"]),
            ("7 3 9 1", ["7391", "Kod 739"]), ("AB12-CD34", ["AB 12 CD 34", "ab12cd34", "AB12…"]), ("Bursztyn", ["Bur…", "B-u-r-s-z-t-y-n", "Bur-sztyn"]), ("!!##$$", ["!!##$$", "Hasz: !!##$$"]),
        ] {
            for label in labels {
                for (role, expected) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
                    XCTAssertEqual(click(on: element(role, label), typed: [typed]), expected, "\(typed): \(role) \(label)")
                }
            }
            XCTAssertEqual(click(on: element("AXRow", "Marta Lis"), typed: [typed]), "Klikam „Marta Lis”", typed)
        }
    }

    func testShortCodesStayHiddenAcrossKeystrokesAndSeparators() {
        let letters = ["a", "b", "c", "d"].map { (Action.key([KeyCombo(key: $0)]), UIElementInfo?.none) }
        for (role, expected) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            for (typed, label) in [
                (["AB ", "CD"], "AB CD · dziś"), (["Jo", "Li"], "Jo Li"),
                (["AB CD"], "AB-CD"), (["AB CD"], "ABCD"), (["AB CD EF poufne"], "AB CD… · dziś"),
            ] {
                XCTAssertEqual(click(on: element(role, label), typed: typed), expected, "\(role) \(label)")
                XCTAssertEqual(click(on: element(role, "Marta Lis"), typed: typed), "Klikam „Marta Lis”")
            }
            XCTAssertEqual(texts(task(letters + [(click(), element(role, "AB CD · dziś"))])).last, expected, role)
        }
    }

    /// Too short for any part of it to be told from a word. All of it is still what was typed.
    func testAShortTextIsHiddenWholeHoweverItIsSpelled() {
        let keys = ["a", "b", "space", "c"].map { (Action.key([KeyCombo(key: $0)]), UIElementInfo?.none) }
        for (role, expected) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            for label in ["AB-C", "ABC", "ab c", "A·B·C", "AB-C · dziś", "AB C · dziś", "ABC · dziś", "Szukaj AB C", "Kod: ab-c (1)"] {
                for typed in [["AB C"], ["AB", " C"], ["AB ", "C"], ["AB C\nreszta notatki"], ["Wstęp", "AB C", "Dalszy ciąg"], ["Wstęp", "AB", " C", "Dalszy ciąg"]] {
                    XCTAssertEqual(click(on: element(role, label), typed: typed), expected, "\(typed): \(role) \(label)")
                }
                XCTAssertEqual(texts(task(keys + [(click(), element(role, label))])).last, expected, "keys: \(role) \(label)")
            }
            XCTAssertEqual(texts(task(keys + [(click(), element(role, "Marta Lis · dziś"))])).last, expected, role)
            XCTAssertEqual(click(on: element(role, "Marta Lis · dziś"), typed: ["AB", " C"]), "Klikam „Marta Lis · dziś”", role)
            // Nothing tells such a name from the code with something added.
            XCTAssertEqual(click(on: element(role, "Abc Nowak"), typed: ["AB C"]), expected)
            for (typed, labels) in [
                (["AB", " C"], ["AB-D", "ABCD", "ABCD · dziś", "Cab", "Klub AB", "Lab C", "Zapisz w iCloud", "OK", "Marta Lis"]),
                (["w"], ["Zapisz w iCloud", "W toku"]), (["do"], ["Wróć do listy", "Dom"]), (["OK"], ["OK, dalej", "Rok 1"]),
            ] {
                for label in labels { XCTAssertEqual(click(on: element(role, label), typed: typed), "Klikam „\(label)”", "\(typed): \(role) \(label)") }
            }
            for word in ["w", "OK"] { XCTAssertEqual(click(on: element(role, word), typed: [word]), expected, "all of the name") }
        }
    }

    private func keys(_ line: String) -> (Action, UIElementInfo?) {
        (.key(line.split(separator: " ").map { KeyCodes.parseCombo(String($0))! }), nil)
    }

    /// The physical keys for `a s d f` can type `фыва`. The card doesn't know the keyboard layout.
    func testNothingIsNamedAfterAKeyWhoseCharacterIsUnknown() {
        func name(_ before: [(Action, UIElementInfo?)], _ role: String, _ label: String) -> String? { texts(task(before + [(click(), element(role, label))])).last }
        for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            for (typed, label) in [
                ([keys("a s d f")], "фыва"), ([keys("a s"), keys("d f")], "фыва · dziś"),
                ([keys("cmd+s A*2 shift+s")], "ФФЫ"), ([keys("w")], "ц"), ([keys("shift+w")], "Ц"),
                ([keys("W"), (.set(.element(1), "tekst"), nil)], "Ц"), ([keys("cmd+1 w")], "ц"),
                ([keys("a b shift+1 c d")], "AB!CD · dziś"), ([keys("a b"), keys("shift+1"), keys("c d")], "AB!CD · dziś"),
                ([(.type("ab"), nil), keys("!"), (.type("cd"), nil)], "AB!CD · dziś"), ([keys("shift+a shift+b @ c d*2")], "ab@cdd"),
                ([keys("opt+l o opt+x")], "Łoź"), ([keys("w opt+shift+a s")], "WĄs · 1"), ([keys("a b 2 c")], "aběc"), ([keys("a [ b")], "Szukaj aüb"),
                ([keys("a fn+e b")], "aéb"), ([keys("a cmd+s shift+7 b")], "a&b"),
            ] as [([(Action, UIElementInfo?)], String)] {
                XCTAssertEqual(name(typed, role, label), unnamed, "\(role) \(label)")
                XCTAssertEqual(name(typed, role, "Marta Lis"), unnamed, "nobody can tell")
            }
            for line in ["cmd+1", "ctrl+opt+2", "cmd+shift+4", "return tab down*3 f5"] {
                XCTAssertEqual(name([keys(line)], role, "Zapisz w iCloud"), "Klikam „Zapisz w iCloud”", "\(line): \(role)")
            }
            for entry in [Action.type("w"), .set(.element(1), "w")] {
                let before = [(entry, UIElementInfo?.none), keys("cmd+s cmd+r ctrl+opt+2")]
                XCTAssertEqual(name(before, role, "w"), unnamed)
                XCTAssertEqual(name(before, role, "Zapisz w iCloud"), "Klikam „Zapisz w iCloud”")
            }
            // The steps before it keep their names.
            XCTAssertEqual(texts(task([(click(), element(role, "Marta Lis")), keys("shift+1")])).first, "Klikam „Marta Lis”")
        }
        // Nothing of it stays after the end, and nothing says which key it was.
        var ended = task([keys("a shift+1")])
        XCTAssertTrue(ended.typedUnknown)
        ended.end(.done, changed: .yes)
        XCTAssertFalse(ended.typedUnknown)
    }

    func testEditedTextNeverReturnsAsAName() {
        for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            for (start, edit, insertion) in [
                ("ABX", "delete", "CD"), ("ABXX", "backspace*2", "CD"), ("ABX", "ctrl+h", "CD"),
                ("ABX", "shift+left", "CD"), ("ABX", "left forwarddelete", "CD"), ("ABX", "left ctrl+d", "CD"),
                ("AB X", "opt+delete delete", "CD"), ("ABX", "shift+delete", "CD"), ("AD", "left", "BC"),
                ("AD", "ctrl+b", "BC"), ("CD", "cmd+left", "AB"), ("CD", "home", "AB"),
            ] {
                let before = [(Action.type(start), UIElementInfo?.none), keys(edit), (.type(insertion), nil)]
                for label in ["ABCD", "ABCD · dziś"] {
                    XCTAssertEqual(texts(task(before + [(click(), element(role, label))])).last, unnamed, "\(edit): \(role) \(label)")
                }
            }
            for move in [keys("left*2"), (click(), element("AXTextArea", "")), (click(.point(.zero)), nil),
                         (.drag(from: .point(.zero), to: .point(CGPoint(x: 10, y: 0))), nil)] {
                let steps = task([(.set(.element(1), "ACD"), nil), move, (.wait(milliseconds: 1), nil), (.type("B"), nil),
                                  (click(), element(role, "ABCD")), (click(), element(role, "Marta Lis"))])
                XCTAssertEqual(texts(steps).suffix(2), [unnamed, unnamed])
            }
        }
    }

    /// The executor presses Tab for `\t`, so one text fills two fields. Other control characters may work as keys, too.
    func testTextWithATabOrAnEditingCharacterNeverReturnsAsAName() {
        XCTAssertEqual(ActionParser.parse(line: #"type "AB C\tXY""#), .action(.type("AB C\tXY")))
        for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            func names(after texts: [String], _ label: String) -> [String] {
                let entries: [(String) -> Action] = [{ .type($0) }, { .set(.element(1), $0) }]
                return entries.map { entry in self.texts(task(texts.map { (entry($0), nil) } + [(click(), element(role, label))])).last ?? "" }
            }
            for (typed, label) in [
                (["AB C\tXY"], "AB C · dziś"), (["XY\tAB C"], "AB C · dziś"), (["AB C\t\tXY"], "AB C · dziś"), (["XY\tAB C\tZ"], "ABC · dziś"),
                (["AB", " C\tXY"], "AB C · dziś"), (["XY\tAB", " C"], "AB C · dziś"), (["AB C\tXY", "AB C\tXY"], "AB C · dziś"),
                (["Wstęp\nAB C\tXY"], "AB C · dziś"), (["AB C\t"], "AB C · dziś"),
                (["ABX\u{8}C"], "ABC · dziś"), (["ABX\u{7F}C"], "ABC · dziś"), (["AC\u{F702}B"], "ABC · dziś"), (["AXBC\u{1B}"], "ABC · dziś"),
            ] {
                XCTAssertEqual(names(after: typed, label), [unnamed, unnamed], "\(typed.map(\.debugDescription)): \(role)")
                XCTAssertEqual(names(after: typed, "Marta Lis"), [unnamed, unnamed], "nobody can tell")
            }
            // Lines are known one by one.
            for typed in ["AB C\nXY", "XY\r\nAB C", "XY\rAB C\n"] {
                XCTAssertEqual(names(after: [typed], "AB C · dziś"), [unnamed, unnamed], typed.debugDescription)
                XCTAssertEqual(names(after: [typed], "Marta Lis"), ["Klikam „Marta Lis”", "Klikam „Marta Lis”"], typed.debugDescription)
            }
            for shortcut in ["cmd+v", "ctrl+y"] {
                XCTAssertEqual(texts(task([keys(shortcut), (click(), element(role, "Marta Lis"))])).last, unnamed, "\(shortcut) puts in unknown text")
            }
        }
        var ended = task([(click(), element("AXButton", "Dalej")), (.type("AB C\tXY"), nil)])
        XCTAssertEqual(texts(ended), ["Klikam „Dalej”", "Wpisuję tekst"])
        XCTAssertTrue(ended.typedUnknown)
        XCTAssertTrue(ended.typed.isEmpty)
        ended.end(.done, changed: .yes)
        XCTAssertFalse(ended.typedUnknown)
    }

    func testTypingAfterClickingInContentNeverRevealsTheEditedText() {
        for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            for child in ["AXStaticText", "AXHeading", "AXImage", "AXRow", "AXButton"] {
                let edited = task([(.type("ABEF"), nil), (click(), element(child, "ABEF")), (.type("CD"), nil),
                                   (click(), element(role, "ABCDEF")), (click(), element(role, "ABCDEF · dziś"))])
                XCTAssertEqual(texts(edited).suffix(2), [unnamed, unnamed], "\(child) → \(role)")
            }
        }
    }

    func testUndoFromAMenuKeepsItsOwnNameAndHidesTheResult() {
        for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
            let edited = task([(.type("AB"), nil), (.type("X"), nil), (click(), element("AXMenuItem", "Cofnij")),
                               (.type("CD"), nil), (click(), element(role, "ABCD"))])
            XCTAssertEqual(texts(edited).suffix(3), ["Klikam „Cofnij”", "Wpisuję tekst", unnamed], role)
        }
    }

    func testListNamesAreStillFilteredUntilTypingResumes() {
        var browsing = task([(.type("TAJNE"), nil), (click(), element("AXRow", "TAJNE, dziś")), (click(), element("AXRow", "Marta Lis"))])
        XCTAssertEqual(texts(browsing), ["Wpisuję tekst", "Klikam pozycję listy", "Klikam „Marta Lis”"])
        XCTAssertTrue(browsing.clickedAfterTyping)
        browsing.end(.done, changed: .yes)
        XCTAssertEqual(browsing.typed, [])
        XCTAssertFalse(browsing.clickedAfterTyping)
        XCTAssertFalse(browsing.typedUnknown)
    }

    func testClickStillCountsAfterItLeavesTheCard() {
        let before = [(Action.type("AB"), UIElementInfo?.none), (click(), element("AXRow", "Marta Lis"))]
        let waits = Array(repeating: (Action.wait(milliseconds: 1), UIElementInfo?.none), count: AgentTask.stepLimit)
        let resumed = task(before + waits + [(.set(.element(1), "CD"), nil), (click(), element("AXButton", "Dalej"))])
        XCTAssertEqual(texts(resumed).last, "Klikam element")
        XCTAssertTrue(resumed.typed.isEmpty)
    }

    func testReturnAndTabHideNamesOnlyAfterTyping() {
        for key in ["return", "tab"] {
            for (role, unnamed) in [("AXRow", "Klikam pozycję listy"), ("AXButton", "Klikam element")] {
                let named = (click(), Optional(element(role, "Marta Lis")))
                XCTAssertEqual(texts(task([keys(key), named])).last, "Klikam „Marta Lis”", key)
                XCTAssertEqual(texts(task([(.type("Plan"), nil), keys(key), named])).last, unnamed, key)
            }
        }
    }

    func testEditingKeepsTheActionAndEarlierNamesUntilTheTaskEnds() {
        var edited = task([(click(), element("AXButton", "Dalej")), (.type("ABX"), nil), keys("delete"),
                           (.type("CD"), nil), (click(), element("AXRow", "ABCD"))])
        let expected = ["Klikam „Dalej”", "Wpisuję tekst", "Naciskam Delete", "Wpisuję tekst", "Klikam pozycję listy"]
        XCTAssertEqual(texts(edited), expected)
        XCTAssertTrue(edited.typedUnknown)
        edited.end(.because(.stopped), changed: .yes)
        XCTAssertEqual(texts(edited), expected)
        XCTAssertFalse(edited.typedUnknown)
        XCTAssertTrue(edited.typed.isEmpty)
        XCTAssertEqual(click(on: element("AXRow", "ABCD")), "Klikam „ABCD”")
    }

    /// The registry keeps an ended task for a day.
    func testNothingTypedStaysAfterTheEnd() {
        for outside in [true, false] {
            var task = task([(click(), element("AXButton", "Dalej")), (.type("TAJNE"), nil)])
            task.willDo(.set(.element(1), "TAJNE"), on: nil)
            XCTAssertTrue(String(reflecting: task).contains("TAJNE"))
            task.end(outside ? .because(.stopped) : .done, changed: .yes, words: outside ? nil : "Gotowe")
            XCTAssertEqual(task.typed, [])
            XCTAssertNil(task.next)
            task.willDo(.type("TAJNE"), on: nil)
            XCTAssertFalse(String(reflecting: task).contains("TAJNE"))
            XCTAssertEqual(texts(task), ["Klikam „Dalej”", "Wpisuję tekst"])
        }
    }

    func testAFieldOfAnyKindAndASecretStayUnnamed() {
        for element in [element("AXSecureTextField", "Hasło"), element("AXTextField", "Notatka o Marcie", value: "Notatka o Marcie"), element("AXComboBox", "Wybór"),
                        element("AXGroup", "Szukaj", subrole: "AXSearchField")] {
            XCTAssertEqual(click(on: element), "Klikam pole tekstowe", element.role)
        }
        XCTAssertEqual(click(on: element("AXRow", "sk-ant-api03-Zx9Qw8Er7Ty6Ui5Op4As3Df2Gh1Jk0")), "Klikam pozycję listy")
    }

    /// Text from the screen can't start a line, hide or turn what stands beside it.
    func testANameIsCleaned() {
        XCTAssertEqual(click(on: element("AXRow", "Plan\n\u{202E}odcinka\u{200B}\t2")), "Klikam „Plan odcinka 2”")
        XCTAssertEqual(click(on: element("AXRow", "<img src=x onerror=alert(1)>")), "Klikam „‹img src=x onerror=alert(1)>”")
    }

    // MARK: From the loop

    func testTheLoopKeepsTheStepsOfAnAgentsTaskOnly() async {
        let session = MockSession(), executor = MockExecutor(), ui = MockUI(), perception = MockPerception()
        let settings = AgentSettings(model: "sonnet", screenshotPolicy: .never, settleDelayMs: 0)
        let controller = AgentController(session: session, perception: perception, executor: executor, ui: ui, settings: { settings })
        var ended: AgentTask?
        controller.onAgentTaskEnd = { ended = $0 }
        func done(_ action: Action, _ outcome: ActionStepOutcome) {
            controller.executorWillPerform(action, description: "TAJNE")
            controller.executorDidRecordStep(ActionStepRecord(kind: .type, outcome: outcome))
        }
        XCTAssertTrue(controller.startAgentTask("zadanie", app: notes, prepare: { nil }))
        await waitUntil("first message") { session.sent.count == 1 }
        done(.type("TAJNE"), .succeeded)
        done(.open("Mail"), .failed)
        done(.key([KeyCombo(modifiers: [.command], key: "n")]), .unknown)
        XCTAssertEqual(controller.agentTask.map { texts($0) }, ["Otwieram Notatki", "Wpisuję tekst", "Próbuję nacisnąć klawisze"])
        controller.endAgentTask(.stopped)
        XCTAssertEqual(ended.map { texts($0) }, ["Otwieram Notatki", "Wpisuję tekst", "Próbuję nacisnąć klawisze"], "and they go with the result")
        XCTAssertNil(controller.agentTask)
        controller.submit("moje", source: .typed)
        done(.type("moje"), .succeeded)
        XCTAssertNil(controller.agentTask)
        controller.stop()
    }
}

private extension AgentTask {
    static func withOpenedApp(_ app: TaskApp) -> AgentTask {
        var task = AgentTask(app: app)
        task.didOpenApp()
        return task
    }
}
