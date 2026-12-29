import XCTest
@testable import GlideCore

/// Preview 11, trial 5 on made-up windows with a made-up clock. The trees show the rules, not how T3 Code, Claude or VS Code
/// really build their windows. No app is started and nothing is read from the screen.
final class WindowReadProbeTests: XCTestCase {
    private typealias Probe = WindowReadProbe

    /// A window made of numbered elements. Every read costs `cost` milliseconds.
    private final class Window {
        var elements: [String: Probe.Element<String>] = [:]
        var silent: Set<String> = []
        var costs: [String: UInt64] = [:]
        var cost: UInt64 = 2
        var topCost: UInt64 = 2
        var top: String? = "field"
        var time: UInt64 = 5_000_000_000
        var asked: [String] = []

        func add(_ id: String, _ role: String, in parent: String?, subrole: String? = nil, isForm: Bool = false,
                 part: (kind: Probe.Part, value: Probe.Value)? = nil) {
            elements[id] = .init(role: role, subrole: subrole, parent: parent, isForm: isForm, part: part)
            if let parent { elements[parent]?.children.append(id) }
        }

        func run(_ surface: Probe.Surface) -> Probe.Report {
            Probe.run(surface: surface, field: "field", now: { self.time }, read: { id in
                self.asked.append(id)
                self.time += (self.costs[id] ?? self.cost) * 1_000_000
                return self.silent.contains(id) ? nil : self.elements[id]
            }, topmost: {
                self.time += self.topCost * 1_000_000
                return self.top
            })
        }
    }

    /// `flat`: the messages stand right beside the form, not in a list of their own.
    private func chat(messages: Int = 5, flat: Bool = false, attachments: Int = 1) -> Window {
        let window = Window()
        window.add("window", "AXWindow", in: nil)
        window.add("page", "AXWebArea", in: "window")
        window.add("heading", "AXHeading", in: "page", part: (.conversation, .whole))
        window.add("history", "AXList", in: "page")
        for index in 0..<messages { window.add("message-\(index)", "AXGroup", in: flat ? "page" : "history") }
        window.add("form", "AXGroup", in: "page", isForm: true)
        window.add("field", "AXTextArea", in: "form", part: (.message, .whole))
        window.add("files", "AXList", in: "form", part: (.attachments, .whole))
        for index in 0..<attachments { window.add("file-\(index)", "AXGroup", in: "files") }
        window.add("send", "AXButton", in: "form")
        return window
    }

    private func terminal(rows: Int = 5, line: Probe.Value? = .whole, session: Bool = true) -> Window {
        let window = Window()
        window.add("window", "AXWindow", in: nil)
        window.add("page", "AXWebArea", in: "window")
        window.add("editor", "AXGroup", in: "page")
        window.add("panel", "AXGroup", in: "page", isForm: true)
        window.add("tab", "AXTab", in: "panel", part: session ? (.session, .whole) : nil)
        window.add("screen", "AXGroup", in: "panel")
        for index in 0..<rows { window.add("row-\(index)", "AXStaticText", in: "screen") }
        window.add("line", "AXStaticText", in: "screen", part: line.map { (.line, $0) })
        window.add("field", "AXTextArea", in: "panel")
        return window
    }

    private func check(_ report: Probe.Report, _ reason: Probe.Reason, _ place: Probe.Place, _ message: String = "",
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(report.stop, Probe.Stop(reason, place), message, file: file, line: line)
    }

    func testTheLimitsAreThoseOfTheQuestion() {
        XCTAssertEqual(Probe.Limits().nanoseconds, 600_000_000)
        XCTAssertEqual(Probe.Limits().elements, 120)
    }

    func testACompleteReadCountsEveryElementOnce() {
        let window = chat(), report = window.run(.chat)
        XCTAssertNil(report.stop)
        XCTAssertEqual(report.parts, [.conversation: .available, .message: .available, .attachments: .available])
        XCTAssertEqual(report.elements, 9, "the window, the page, its heading and history, and the five of the form")
        XCTAssertEqual(window.asked.count, Set(window.asked).count)
        XCTAssertEqual(report.milliseconds, 20, "nine reads and the look at the top")
    }

    func testAnElementWithoutAnAnswerIsToldFromTheLimitsAndByItsPlace() {
        for (id, place) in [("field", Probe.Place.insideForm), ("send", .insideForm), ("form", .undetermined),
                            ("page", .outsideForm), ("history", .outsideForm)] {
            let window = chat()
            window.silent = [id]
            check(window.run(.chat), .elementError, place, id)
        }
        let window = chat()
        window.add("sheet", "AXSheet", in: "window")
        window.add("sheet-text", "AXStaticText", in: "sheet")
        window.silent = ["sheet-text"]
        check(window.run(.chat), .elementError, .overlay)
    }

    func testTheElementLimitIsSharedByTheFormWhatIsAroundItAndTheLayers() {
        // Eight elements besides the attachments.
        XCTAssertNil(chat(attachments: 112).run(.chat).stop, "exactly 120")
        check(chat(attachments: 113).run(.chat), .elementLimit, .outsideForm, "the form fits, its neighbours don't")
        check(chat(attachments: 200).run(.chat), .elementLimit, .insideForm)
        XCTAssertEqual(chat(attachments: 200).run(.chat).elements, 120)
        check(chat(messages: 200, flat: true).run(.chat), .elementLimit, .outsideForm)

        let layered = chat(attachments: 60)
        layered.add("sheet", "AXSheet", in: "window")
        for index in 0..<60 { layered.add("sheet-\(index)", "AXStaticText", in: "sheet") }
        let report = layered.run(.chat)
        check(report, .elementLimit, .overlay, "the count isn't started again for a layer")
        XCTAssertEqual(report.elements, 120)
    }

    func testTheTimeLimitIsSharedTooAndCountsAReadThatEndedLate() {
        let form = chat(attachments: 20)
        form.cost = 50
        let slow = form.run(.chat)
        check(slow, .timeLimit, .insideForm)
        XCTAssertEqual(slow.milliseconds, 600)
        XCTAssertEqual(slow.elements, 12)

        let page = chat()
        page.costs = ["history": 700]
        check(page.run(.chat), .timeLimit, .outsideForm)
        page.silent = ["history"]
        check(page.run(.chat), .timeLimit, .outsideForm, "no answer after the limit is a matter of time")

        let layered = chat()
        layered.add("sheet", "AXSheet", in: "window")
        layered.add("sheet-text", "AXStaticText", in: "sheet")
        layered.costs = ["sheet-text": 100, "form": 520]
        check(layered.run(.chat), .timeLimit, .overlay)
        layered.costs = ["sheet": 100, "form": 520]
        check(layered.run(.chat), .timeLimit, .outsideForm, "until it answers in time, nothing says that it is a layer")

        let top = chat()
        top.topCost = 582
        check(top.run(.chat), .timeLimit, .overlay, "600 ms is too much")
        top.topCost = 581
        XCTAssertNil(top.run(.chat).stop)
    }

    func testALayerAboveTheFormStopsACompleteRead() {
        for (role, subrole) in [("AXSheet", nil), ("AXPopover", nil), ("AXMenu", nil), ("AXGroup", "AXApplicationDialog")] as [(String, String?)] {
            for parent in ["window", "page", "form"] {
                let window = chat()
                window.add("layer", role, in: parent, subrole: subrole)
                check(window.run(.chat), .layer, .overlay, "\(role) in \(parent)")
            }
        }
        let dialog = chat()
        dialog.elements["window"]?.subrole = "AXDialog"
        check(dialog.run(.chat), .layer, .overlay, "the form is in a dialog")
    }

    func testTheTopOfTheFieldHasToBeTheField() {
        let covered = chat()
        covered.add("banner", "AXGroup", in: "history")
        covered.top = "banner"
        check(covered.run(.chat), .covered, .overlay, "something in a neighbour that wasn't entered")
        covered.top = "form"
        check(covered.run(.chat), .covered, .overlay)
        covered.top = nil
        check(covered.run(.chat), .unknownTop, .overlay, "no frame or no answer")
        let inner = chat()
        inner.add("text", "AXStaticText", in: "field")
        inner.top = "text"
        XCTAssertNil(inner.run(.chat).stop)
    }

    func testABrokenTreeStops() {
        let formless = chat()
        formless.elements["form"]?.isForm = false
        check(formless.run(.chat), .noForm, .undetermined)
        for (id, place) in [("form", Probe.Place.insideForm), ("page", .outsideForm)] {
            let cut = chat()
            cut.elements[id]?.listsAllChildren = false
            check(cut.run(.chat), .cutContainer, place)
        }
        let orphan = chat()
        orphan.elements["page"]?.parent = nil
        check(orphan.run(.chat), .elementError, .outsideForm, "no way to the window")
        let loop = chat()
        loop.elements["page"]?.parent = "field"
        check(loop.run(.chat), .elementError, .outsideForm)
        let stranger = chat()
        stranger.elements["form"]?.children = ["files", "send"]
        check(stranger.run(.chat), .elementError, .insideForm, "the form doesn't know the field")
        let secret = chat()
        secret.add("password", "AXTextField", in: "form", subrole: "AXSecureTextField")
        check(secret.run(.chat), .protectedField, .insideForm)
    }

    func testInconsistentParentAndChildReportsNeverCountAsComplete() {
        let detached = chat()
        detached.elements["page"]?.children.removeAll { $0 == "form" }
        check(detached.run(.chat), .elementError, .outsideForm)
        let foreign = chat()
        foreign.elements["files"]?.parent = "history"
        check(foreign.run(.chat), .elementError, .insideForm)
        let cycle = chat()
        cycle.elements["files"]?.children.append("form")
        check(cycle.run(.chat), .elementError, .insideForm)
        let hidden = chat()
        hidden.add("sheet", "AXSheet", in: "history")
        hidden.top = "sheet"
        check(hidden.run(.chat), .layer, .overlay)
    }

    func testAPartThatIsMissingCutOrDoubledStopsACompleteRead() {
        let unnamed = chat()
        unnamed.elements["heading"]?.part = nil
        unnamed.add("title", "AXHeading", in: "history", part: (.conversation, .whole))
        let report = unnamed.run(.chat)
        check(report, .missingPart, .undetermined, "a name inside a neighbour isn't looked for")
        XCTAssertEqual(report.parts[.conversation], .notFound)

        for (value, availability) in [(Probe.Value.cut, Probe.Availability.cut), (.unreadable, .unreadable)] {
            let window = chat()
            window.elements["field"]?.part = (.message, value)
            let report = window.run(.chat)
            check(report, .missingPart, .insideForm)
            XCTAssertEqual(report.parts[.message], availability)
        }

        let files = chat()
        files.elements["files"]?.part = nil
        files.elements["history"]?.part = (.attachments, .whole)
        XCTAssertEqual(files.run(.chat).parts[.attachments], .notFound, "files of an older message are not those being sent")

        let two = chat()
        two.elements["page"]?.part = (.conversation, .whole)
        XCTAssertEqual(two.run(.chat).parts[.conversation], .ambiguous)
        check(two.run(.chat), .missingPart, .undetermined)
    }

    func testATerminalReportsItsSessionAndLineOnly() {
        let whole = terminal().run(.terminal)
        XCTAssertNil(whole.stop)
        XCTAssertEqual(whole.parts, [.session: .available, .line: .available])
        let cut = terminal(line: .cut).run(.terminal)
        check(cut, .missingPart, .insideForm)
        XCTAssertEqual(cut.parts, [.session: .available, .line: .cut])
        XCTAssertEqual(terminal(session: false).run(.terminal).parts, [.session: .notFound, .line: .available])
        let long = terminal(rows: 300).run(.terminal)
        check(long, .elementLimit, .insideForm)
        XCTAssertEqual(long.parts, [.session: .available, .line: .notChecked])
    }

    func testAReportHoldsNothingOfTheWindow() {
        let window = chat()
        window.add("sekret-example", "sekret-rola", in: "form", subrole: "sekret-podrola")
        window.silent = ["sekret-example"]
        let line = window.run(.chat).line(app: .t3Code, length: .short)
        XCTAssertEqual(line, "app=t3Code surface=chat length=short result=stop reason=elementError place=insideForm ms=14 elements=7"
            + " conversation=notChecked message=available attachments=available")
    }

    /// Expected probe summary counts across the synthetic window matrix.
    func testTheTableOfTheReport() {
        let rows: [(Probe.App, Probe.Length, Probe.Surface, Window)] = Probe.App.allCases.flatMap { app in
            [(app, .short, .chat, chat()), (app, .long, .chat, chat(messages: 400)), (app, .long, .chat, chat(messages: 400, flat: true))]
        } + [(.vsCode, .short, .terminal, terminal()), (.vsCode, .long, .terminal, terminal(rows: 400))]
        let lines = rows.map { $0.3.run($0.2).line(app: $0.0, length: $0.1) }
        lines.forEach { print("PROBE \($0)") }
        XCTAssertEqual(lines.filter { $0.contains("result=complete") }.count, 7)
        XCTAssertEqual(lines.filter { $0.contains("reason=elementLimit place=outsideForm") }.count, 3)
        XCTAssertEqual(lines.filter { $0.contains("reason=elementLimit place=insideForm") }.count, 1)
    }
}
