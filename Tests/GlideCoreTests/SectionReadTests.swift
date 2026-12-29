import XCTest
@testable import GlideCore

/// Preview 11, ticket 03: the bounded read on made-up windows with a made-up clock. No app is started and nothing is read from the screen.
final class SectionReadTests: XCTestCase {
    private typealias Read = SectionRead

    private final class Window {
        var elements: [String: Read.Element<String>] = [:]
        var silent: Set<String> = []
        var cost: UInt64 = 2
        var top: String? = "field"
        var tops: [String]? = []
        var time: UInt64 = 5_000_000_000
        var asked: [String] = []
        var points: [CGPoint] = []
        var screens = [CGRect(x: 0, y: 0, width: 1000, height: 800)]

        func add(_ id: String, _ role: String, in parent: String?, _ change: (inout Read.Element<String>) -> Void = { _ in }) {
            var element = Read.Element<String>(identity: "id-\(id)", role: role, parent: parent)
            if role == "AXWindow" { element.isModal = false }
            change(&element)
            elements[id] = element
            if let parent { elements[parent]?.children.append(id) }
        }

        func budget() -> Read.Budget { Read.Budget(now: { self.time }) }

        func run(_ surface: Read.Surface = .chat, within budget: Read.Budget? = nil) -> Result<Read.Contents, Read.Stop> {
            Read.run(surface: surface, field: "field", screens: screens, within: budget ?? self.budget(), read: { id in
                self.asked.append(id)
                self.time += self.cost * 1_000_000
                return self.silent.contains(id) ? nil : self.elements[id]
            }, otherTops: { self.tops }, topmost: {
                self.points.append($0)
                return self.top
            })
        }

        func stop(_ surface: Read.Surface = .chat) -> Read.Stop? {
            if case let .failure(stop) = run(surface) { return stop }
            return nil
        }
    }

    private func chat(history: Int = 400, files: [String] = ["raport.pdf"]) -> Window {
        let window = Window()
        window.add("window", "AXWindow", in: nil) {
            $0.label = "T3 Code"
            $0.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        }
        window.add("page", "AXWebArea", in: "window")
        window.add("heading", "AXHeading", in: "page") { $0.part = (.conversation, .text("Plan", identity: "thread-1")) }
        window.add("history", "AXList", in: "page") {
            $0.isHistory = true
            $0.historyHasLayers = false
        }
        for index in 0..<history { window.add("old-\(index)", "AXGroup", in: "history") }
        window.add("section", "AXGroup", in: "page") { $0.isSection = true }
        window.add("field", "AXTextArea", in: "section") {
            $0.label = "Message"
            $0.frame = CGRect(x: 100, y: 600, width: 600, height: 60)
            $0.part = (.message, .text("Pierwsza\nDruga"))
        }
        let attachments = files.enumerated().map { Read.Attachment(name: $0.element, identity: "file-\($0.offset)") }
        window.add("files", "AXList", in: "section") { $0.part = (.attachments, .list(attachments)) }
        window.add("send", "AXButton", in: "section") { $0.label = "Send" }
        return window
    }

    private func terminal(rows: Int = 5) -> Window {
        let window = Window()
        window.add("window", "AXWindow", in: nil) { $0.frame = CGRect(x: 0, y: 0, width: 900, height: 700) }
        window.add("page", "AXWebArea", in: "window")
        window.add("section", "AXGroup", in: "page") { $0.isSection = true }
        window.add("tab", "AXTab", in: "section") { $0.part = (.session, .text("zsh", identity: "7")) }
        window.add("screen", "AXGroup", in: "section")
        for index in 0..<rows {
            window.add("row-\(index)", "AXStaticText", in: "screen") {
                $0.isHistory = true
                $0.label = "Permanently deleted"
            }
        }
        window.add("line", "AXStaticText", in: "screen") { $0.part = (.line, .text("git push")) }
        window.add("field", "AXTextArea", in: "section") { $0.frame = CGRect(x: 10, y: 500, width: 5, height: 15) }
        return window
    }

    func testABigWindowWithASmallWholeSectionIsReadWithoutItsHistory() throws {
        let window = chat()
        let contents = try window.run().get()
        XCTAssertEqual(contents.name, "Plan")
        XCTAssertEqual(contents.nameIdentity, "thread-1")
        XCTAssertEqual(contents.text, "Pierwsza\nDruga", "all of it, not the last line")
        XCTAssertEqual(contents.attachments.map(\.name), ["raport.pdf"])
        XCTAssertEqual([contents.windowIdentity, contents.sectionIdentity, contents.fieldIdentity], ["id-window", "id-section", "id-field"])
        XCTAssertFalse(window.asked.contains { $0.hasPrefix("old-") })
        XCTAssertEqual(window.asked.count, Set(window.asked).count, "an element is asked once")
        XCTAssertEqual(window.points, [CGPoint(x: 400, y: 630)])

        let line = try terminal().run(.terminal).get()
        XCTAssertEqual([line.name, line.nameIdentity, line.text], ["zsh", "7", "git push"], "what the terminal printed is no warning")
    }

    func testOneLimitCoversTheSectionItsNeighboursAndTheTop() {
        XCTAssertNil(terminal(rows: 113).stop(.terminal), "exactly 120")
        XCTAssertEqual(terminal(rows: 114).stop(.terminal), .elementLimit)

        let sidebar = chat()
        for index in 0..<120 { sidebar.add("side-\(index)", "AXRow", in: "page") }
        XCTAssertEqual(sidebar.stop(), .elementLimit, "beside the section")

        // Eight elements and the top; the last answer has to come before 600 ms.
        let slow = chat()
        slow.cost = 74
        XCTAssertNil(slow.stop())
        slow.cost = 75
        XCTAssertEqual(slow.stop(), .timeLimit)
    }

    func testSeparateWindowsShareTheLimitAndRequireKnownModality() {
        let window = chat()
        window.tops = nil
        XCTAssertEqual(window.stop(), .uncheckedLayers)
        window.add("other", "AXWindow", in: nil)
        window.tops = ["other"]
        XCTAssertNil(window.stop())
        window.elements["other"]?.isModal = nil
        XCTAssertEqual(window.stop(), .uncheckedLayers)
        window.elements["other"]?.isModal = true
        XCTAssertEqual(window.stop(), .layer)
        let full = terminal(rows: 113)
        full.add("other", "AXWindow", in: nil)
        full.tops = ["other"]
        XCTAssertEqual(full.stop(.terminal), .elementLimit)
    }

    func testALayerAnywhereAboveOrBesideTheSectionStops() {
        for (role, subrole) in [("AXSheet", nil), ("AXPopover", nil), ("AXMenu", nil), ("AXGroup", "AXApplicationDialog"),
                                ("AXGroup", "AXApplicationAlertDialog")] as [(String, String?)] {
            for parent in ["window", "page", "section", "toolbar", "files", "field"] {
                let window = chat()
                window.add("toolbar", "AXGroup", in: "page")
                window.add("layer", role, in: parent) { $0.subrole = subrole }
                XCTAssertEqual(window.stop(), .layer, "\(role) \(subrole ?? "") in \(parent)")
            }
        }
        let window = chat()
        window.elements["history"]?.historyHasLayers = nil
        XCTAssertEqual(window.stop(), .uncheckedLayers, "nobody knows what lies in the unread list")
        window.elements["history"]?.historyHasLayers = true
        XCTAssertEqual(window.stop(), .layer)
    }

    func testTheFieldHasToBeOnTopInTheMiddleOfItsVisiblePart() {
        let window = chat()
        window.elements["field"]?.frame = CGRect(x: 100, y: 600, width: 600, height: 300)
        window.screens = [CGRect(x: 0, y: 0, width: 300, height: 800), CGRect(x: 300, y: 0, width: 700, height: 680)]
        XCTAssertNil(window.stop())
        XCTAssertEqual(window.points, [CGPoint(x: 500, y: 640)], "the larger part, cut by the window and the screen")

        window.add("text", "AXStaticText", in: "field")
        window.top = "text"
        XCTAssertNil(window.stop(), "its own text")
        for (top, stop) in [(nil, .unknownTop), ("send", .covered), ("page", .covered)] as [(String?, Read.Stop)] {
            window.top = top
            XCTAssertEqual(window.stop(), stop)
        }
        for frame in [nil, .zero, CGRect(x: 100, y: 600, width: 0, height: 60), CGRect(x: 100, y: 750, width: 600, height: 40),
                      .null] as [CGRect?] {
            let window = chat()
            window.elements["field"]?.frame = frame
            XCTAssertEqual(window.stop(), .noFrame, "\(String(describing: frame))")
            XCTAssertTrue(window.points.isEmpty)
        }
        let off = chat()
        off.screens = []
        XCTAssertEqual(off.stop(), .noFrame)
    }

    func testAMissingCutOrDoubledPartStops() {
        let cases: [(String, (Window) -> Void)] = [
            ("no conversation", { $0.elements["heading"]?.part = nil }),
            ("name without identity", { $0.elements["heading"]?.part = (.conversation, .text("Plan")) }),
            ("a conversation without a name", { $0.elements["heading"]?.part = (.conversation, .text(" ")) }),
            ("two conversations", { $0.add("other", "AXHeading", in: "page") { $0.part = (.conversation, .text("Plan")) } }),
            ("a cut message", { $0.elements["field"]?.part = (.message, .cut) }),
            ("the message of another field", {
                $0.elements["field"]?.part = nil
                $0.add("second", "AXTextArea", in: "section") { $0.part = (.message, .text("Inna")) }
            }),
            ("unknown attachments", { $0.elements["files"]?.part = nil }),
            ("unreadable attachments", { $0.elements["files"]?.part = (.attachments, .unreadable) }),
            ("an attachment without a name", { $0.elements["files"]?.part = (.attachments, .list([.init(name: "", identity: "1")])) }),
            ("an attachment without an ID", { $0.elements["files"]?.part = (.attachments, .list([.init(name: "a.png", identity: "")])) }),
        ]
        for (name, change) in cases {
            let window = chat()
            change(window)
            XCTAssertEqual(window.stop(), .missingPart, name)
        }
        for part in ["tab", "line"] {
            let window = terminal()
            window.elements[part]?.part = nil
            XCTAssertEqual(window.stop(.terminal), .missingPart, part)
        }
        let cut = terminal()
        cut.elements["line"]?.part = (.line, .cut)
        XCTAssertEqual(cut.stop(.terminal), .missingPart)
        let anonymous = terminal()
        anonymous.elements["tab"]?.part = (.session, .text("zsh"))
        XCTAssertEqual(anonymous.stop(.terminal), .missingPart)
    }

    func testLateWarningsStopReturnOnlyOutsideTheMessage() {
        for warning in ["Nie można cofnąć", "Cannot be undone"] {
            let text = String(repeating: "abc ", count: 60) + warning
            let window = chat()
            window.add("body", "AXStaticText", in: "field") { $0.label = text }
            XCTAssertNil(window.stop())
            window.add("alert", "AXHeading", in: "section") { $0.label = text }
            XCTAssertEqual(window.stop(), .warning)
        }
    }

    func testAWarningStopsInWhateverFormItTakes() {
        for text in ["Plik zostanie zastąpiony", "Zmiany zostaną odrzucone", "Zmiany przepadną", "Historia zostanie wyczyszczona",
                     "This will replace your draft", "You will be charged", "All files will be erased", "Your changes will be overwritten",
                     "To usunie pliki", "Kopia po usunięciu przepada",
                     "Zmiany zostaną nadpisane", "Stracisz zmiany", "Pliki zostaną usunięte", "Changes will be discarded", "Ta opcja usuwa pliki",
                     "You are losing changes", "The file will be replaced", "Wymazanie dysku", "Dane zostaną utracone", "Nie można cofnąć"] {
            XCTAssertTrue(RiskGate.warnsAnywhere(text), text)
            XCTAssertTrue(RiskGate.warnsAnywhere(String(repeating: "abc ", count: 60) + text), text)
        }
        for text in ["Strach ma wielkie oczy", "Overview", "Close", "Loose ends", "Napis", "Odpowiedź gotowa", "strace"] {
            XCTAssertFalse(RiskGate.warnsAnywhere(text), text)
        }
    }

    func testAWarningStopsOnAnyElementInOrBesideTheSection() {
        let warnings = ["All files will be erased", "Stracisz zmiany"]
        for warning in warnings {
            for role in ["AXGroup", "AXCheckBox", "AXStaticText", "AXRow", "AXTab", "AXImage", "AXTextField", "AXButton", "AXLink"] {
                for parent in ["window", "page", "section", "files", "heading"] {
                    let window = chat()
                    window.add("said", role, in: parent) { $0.label = warning }
                    XCTAssertEqual(window.stop(), .warning, "\(role) in \(parent): \(warning)")
                }
            }
            for id in ["page", "section", "files", "send", "heading", "field"] {
                let window = chat()
                window.elements[id]?.label = warning
                XCTAssertEqual(window.stop(), .warning, "\(id): \(warning)")
            }
        }
        let checkBox = chat()
        checkBox.add("option", "AXCheckBox", in: "section") { $0.label = "Usuń pliki po wysłaniu" }
        XCTAssertEqual(checkBox.stop(), .warning, "no button that only names what it does")
    }

    func testOwnTextNamesAndOrdinaryButtonsAreNoWarnings() throws {
        let name = "Usuń stare pliki na stałe", file = "permanently deleted.pdf"
        let window = chat(files: ["raport.pdf", file])
        window.elements["window"]?.label = name + " - T3 Code"
        window.elements["page"]?.label = name
        window.elements["heading"]?.label = name
        window.elements["heading"]?.part = (.conversation, .text(name, identity: "thread-1"))
        window.add("title", "AXStaticText", in: "heading") { $0.label = " " + name }
        window.elements["field"]?.part = (.message, .text("Stracisz zmiany\nusuń"))
        window.elements["field"]?.label = "Stracisz zmiany"
        window.add("line", "AXStaticText", in: "field") { $0.label = "Stracisz zmiany" }
        window.add("chip", "AXGroup", in: "files") { $0.label = file }
        for (index, label) in ["Usuń", "Remove attachment", "Usuń \(file)", "\(file), remove", "Cofnij", "Cofnij wysłanie obrazu",
                               "Odrzuć", "Replace", "Przywróć", "Restore", "Recover"].enumerated() {
            window.add("button-\(index)", "AXButton", in: index < 4 ? "files" : "section") { $0.label = label }
        }
        XCTAssertEqual(try window.run().get().attachments.map(\.name), ["raport.pdf", file])

        for label in ["Usuń, tego nie można cofnąć", "Remove permanently", "This can't be undone", "Usuń wszystko na stałe", "Cannot undo"] {
            let window = chat(files: ["a", file])
            window.add("button", "AXButton", in: "files") { $0.label = label }
            XCTAssertEqual(window.stop(), .warning, label)
        }
        // The name of a file inside a sentence doesn't make the sentence harmless.
        let sentence = chat(files: ["delete"])
        sentence.add("note", "AXStaticText", in: "files") { $0.label = "This will delete everything" }
        XCTAssertEqual(sentence.stop(), .warning)
        let line = terminal()
        line.elements["line"]?.label = "Your changes will be overwritten"
        line.add("part", "AXStaticText", in: "line") { $0.label = "Your changes will be overwritten" }
        XCTAssertNil(line.stop(.terminal), "what the terminal printed")
    }

    /// The titles of threads say nothing about the message, as long as the list is known as one and surely holds no layer.
    func testAClosedListOfThreadsIsNoWarningButOneBesideItIs() {
        func window(isHistory: Bool, hasLayers: Bool?) -> Window {
            let window = chat()
            window.add("threads", "AXList", in: "page") {
                $0.label = "Usunięte rozmowy"
                $0.isHistory = isHistory
                $0.historyHasLayers = hasLayers
            }
            for index in 0..<200 { window.add("thread-\(index)", "AXRow", in: "threads") { $0.label = "Usuń stare pliki, zmiany zostaną nadpisane" } }
            return window
        }
        let closed = window(isHistory: true, hasLayers: false)
        XCTAssertNil(closed.stop())
        XCTAssertFalse(closed.asked.contains { $0.hasPrefix("thread-") })
        XCTAssertEqual(window(isHistory: true, hasLayers: nil).stop(), .uncheckedLayers)
        XCTAssertEqual(window(isHistory: true, hasLayers: true).stop(), .layer)
        XCTAssertEqual(window(isHistory: false, hasLayers: false).stop(), .elementLimit, "a list nobody knows is read")
        closed.add("note", "AXGroup", in: "page") { $0.label = "Zmiany zostaną nadpisane" }
        XCTAssertEqual(closed.stop(), .warning)
    }

    func testWhateverElseIsOpenHasToSayThatItIsNotModal() {
        for role in ["AXWindow", "AXUnknown", "AXGroup", "AXPanel"] {
            for (isModal, stop) in [(nil, .uncheckedLayers), (true, .layer), (false, nil)] as [(Bool?, Read.Stop?)] {
                let window = chat()
                window.add("other", role, in: nil) { $0.isModal = isModal }
                window.tops = ["other"]
                XCTAssertEqual(window.stop(), stop, "\(role) \(String(describing: isModal))")
            }
        }
        let nameless = chat()
        nameless.add("other", "", in: nil) { $0.isModal = false }
        nameless.tops = ["other"]
        XCTAssertEqual(nameless.stop(), .elementError)
    }

    func testTheReadGoesOnWithTheBudgetItIsGiven() throws {
        let window = terminal(rows: 112) // 119 elements
        let budget = window.budget()
        try budget.countVisit()
        XCTAssertTrue(try window.run(.terminal, within: budget).get().isRead(within: budget))
        XCTAssertEqual(budget.visits, 120)
        XCTAssertThrowsError(try budget.countVisit()) { XCTAssertEqual($0 as? Read.Stop, .elementLimit) }
        let tooMany = window.budget()
        for _ in 0..<2 { try tooMany.countVisit() }
        XCTAssertEqual(window.run(.terminal, within: tooMany), .failure(.elementLimit))

        let late = chat()
        let started = late.budget()
        late.time += 590_000_000
        XCTAssertEqual(late.run(within: started), .failure(.timeLimit))
        let own = try chat().run().get()
        XCTAssertFalse(own.isRead(within: started))
    }

    func testABrokenTreeAWarningOrASensitiveFieldStops() {
        let cases: [(String, Read.Stop, (Window) -> Void)] = [
            ("no answer in the section", .elementError, { $0.silent = ["send"] }),
            ("no answer beside it", .elementError, { $0.silent = ["heading"] }),
            ("no section", .noSection, { $0.elements["section"]?.isSection = false }),
            ("a cut section", .cutContainer, { $0.elements["section"]?.listsAllChildren = false }),
            ("a cut page", .cutContainer, { $0.elements["page"]?.listsAllChildren = false }),
            ("no way to the window", .elementError, { $0.elements["page"]?.parent = nil }),
            ("a parent that doesn't know the field", .elementError, { $0.elements["section"]?.children.removeAll { $0 == "field" } }),
            ("a child of someone else", .elementError, { $0.elements["send"]?.parent = "page" }),
            ("a warning", .warning, { $0.add("text", "AXStaticText", in: "section") { $0.label = "This cannot be undone" } }),
            ("a warning beside the section", .warning, { $0.add("text", "AXStaticText", in: "page") { $0.label = "Files will be removed" } }),
            ("a code beside the section", .sensitiveField, { $0.add("code", "AXTextField", in: "page") { $0.label = "Kod SMS" } }),
            ("an alert on the page", .warning, { $0.add("text", "AXGroup", in: "page") { $0.subrole = "AXApplicationAlert" } }),
            ("a code field", .sensitiveField, { $0.add("code", "AXTextField", in: "section") { $0.label = "Kod SMS" } }),
        ]
        for (name, stop, change) in cases {
            let window = chat()
            change(window)
            XCTAssertEqual(window.stop(), stop, name)
        }
    }

    func testTheQuestionShowsEverythingInBothLanguagesAndIsBoundToIt() throws {
        defer { L10n.setSelection(.system) }
        let salt = ConsentGuard.newSalt()
        func snapshot(_ window: Window, _ surface: Read.Surface = .chat, pasted: String? = nil) throws -> ConsentSnapshot {
            try XCTUnwrap(ConsentSnapshot(section: window.run(surface).get(), surface: surface, app: (42, "T3 Code", "com.t3tools.t3code"),
                                          operation: surface == .chat ? .send : .shortcut, operationDetail: nil, rawOperationPayload: "key",
                                          pasted: pasted, salt: salt))
        }
        for (language, warning, file, none) in [
            (InterfaceLanguage.polish, "Sprawdzono tylko wskazany fragment okna.", "Załącznik: raport.pdf", "Wiadomość nie ma załączników."),
            (.english, "Only the indicated part of the window was checked.", "Attachment: raport.pdf", "The message has no attachments."),
        ] {
            L10n.setSelection(language)
            let prompt = ConsentGuard.prompt(for: try snapshot(chat()))
            XCTAssertTrue(prompt.isChatMessageSend)
            XCTAssertEqual(prompt.items.filter { $0.role == .incompleteWarning }.map(\.value), [warning])
            for text in ["Plan", "Pierwsza\nDruga", file] { XCTAssertTrue(prompt.flatText.contains(text), text) }
            XCTAssertFalse(prompt.flatText.contains(none))
            XCTAssertTrue(ConsentGuard.prompt(for: try snapshot(chat(files: []))).flatText.contains(none))
            let line = ConsentGuard.prompt(for: try snapshot(terminal(), .terminal)).flatText
            for text in ["zsh", "git push", warning] { XCTAssertTrue(line.contains(text), text) }
        }

        let approved = try snapshot(chat())
        XCTAssertFalse(approved.isUnverifiable)
        XCTAssertTrue(approved.matches(try snapshot(chat(history: 401))), "a new message in the history is no change")
        let changes: [(String, (Window) -> Void)] = [
            ("message", { $0.elements["field"]?.part = (.message, .text("Pierwsza\nTrzecia")) }),
            ("same filename, new attachment", {
                $0.elements["files"]?.part = (.attachments, .list([.init(name: "raport.pdf", identity: "new")]))
            }),
            ("a conversation of the same name", { $0.elements["heading"]?.part = (.conversation, .text("Plan", identity: "thread-2")) }),
            ("section", { $0.elements["section"]?.identity = "new" }),
            ("field", { $0.elements["field"]?.identity = "new" }),
            ("window", { $0.elements["window"]?.identity = "new" }),
        ]
        for (name, change) in changes {
            let window = chat()
            change(window)
            XCTAssertFalse(approved.matches(try snapshot(window)), name)
        }
        let empty = chat()
        empty.elements["field"]?.part = (.message, .text("\n"))
        let contents = try empty.run().get()
        XCTAssertNil(ConsentSnapshot(section: contents, surface: .chat, app: (42, "T3 Code", nil), operation: .send, operationDetail: nil,
                                     rawOperationPayload: "key", salt: salt), "nothing to show, nothing to ask")
    }
}
