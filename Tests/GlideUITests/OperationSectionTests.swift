import GlideCore
import XCTest

/// The rules of the bounded read behind Send, Delete and Buy (Preview 11, §2), on made-up windows with a made-up clock.
final class OperationSectionTests: XCTestCase {
    private typealias Section = OperationSection
    private let operations: [ConsentOperation] = [.send, .delete, .pay]

    /// The refusal after `change`, nil when the section could be read.
    private func refusal(_ operation: ConsentOperation, _ change: (SectionWindow) -> Void = { _ in }) -> Section.Refusal? {
        let window = SectionWindow(operation)
        change(window)
        if case let .failure(refusal) = window.read(operation) { return refusal }
        return nil
    }

    private func check(_ expected: Section.Refusal?, _ operation: ConsentOperation, _ message: String = "", line: UInt = #line,
                       _ change: (SectionWindow) -> Void) {
        XCTAssertEqual(refusal(operation, change), expected, "\(operation) \(message)", line: line)
    }

    func testABigWindowWithASmallCompleteSectionIsRead() {
        XCTAssertEqual(Section.Limits().nanoseconds, 600_000_000)
        XCTAssertEqual(Section.Limits().elements, 120)
        XCTAssertEqual(Section.operations, Set(operations))
        for operation in operations {
            for polish in [true, false] {
                let window = SectionWindow(operation, polish: polish)
                XCTAssertGreaterThan(window.elements.count, 400)
                guard case let .success(reading) = window.read(operation) else { return XCTFail("\(operation)") }
                XCTAssertEqual(reading.button, SectionWindow.button(operation, polish: polish))
                XCTAssertFalse(reading.hasNoAttachments)
                XCTAssertLessThanOrEqual(window.asked.count, 13)
                XCTAssertEqual(window.asked.count, Set(window.asked).count, "every element once")
                XCTAssertEqual(window.visits, window.asked.count)
                let printed = "\(reading) \(String(reflecting: reading))"
                for text in SectionWindow.shown(operation, polish: polish) { XCTAssertFalse(printed.contains(text)) }
            }
        }
        for operation in ConsentOperation.allCases where !operations.contains(operation) {
            XCTAssertEqual(refusal(.send, { _ in }), nil)
            guard case .failure(.otherButton) = SectionWindow(.send).read(operation) else { return XCTFail("\(operation)") }
        }
    }

    func testTheElementLimitIsSharedByTheSectionAndWhatIsAroundIt() {
        func files(_ count: Int) -> (SectionWindow) -> Void {
            { window in for index in 1..<count { window.add("file-\(index)", "AXStaticText", in: "files", value: .text("\(index).pdf"), part: .attachment) } }
        }
        // Twelve elements besides the attachments.
        check(nil, .send, "exactly 120", files(108))
        check(.elementLimit, .send, "the section fits, its neighbours don't", files(109))
        check(.elementLimit, .send, "in the section", files(300))
        check(.elementLimit, .send, "beside the section") { window in
            for index in 0..<200 { window.add("row-\(index)", "AXGroup", in: "page") }
        }
        check(.elementLimit, .send, "the layer is the 121st") { window in
            files(108)(window)
            window.add("dialog", "AXDialog", in: nil)
            window.tops = ["dialog"]
        }
        let window = SectionWindow(.send)
        files(300)(window)
        _ = window.read(.send)
        XCTAssertEqual(window.asked.count, 120)
    }

    /// Looking for a layer is no free look: each element it goes through counts, and so does the time.
    func testTheSearchForLayersAloneRunsIntoTheLimits() {
        for operation in operations {
            let long = SectionWindow(operation)
            // The app doesn't say whether a layer is in the 400 messages.
            long.elements["history"]?.historyHasLayers = nil
            guard case .failure(.elementLimit) = long.read(operation) else { return XCTFail("\(operation)") }
            XCTAssertEqual(long.asked.count, 120)
            XCTAssertEqual(long.visits, 120)
            XCTAssertGreaterThan(long.asked.filter { $0.hasPrefix("old-") }.count, 100, "\(operation): in the search itself")

            check(.timeLimit, operation, "slow messages") { window in
                window.elements["history"]?.historyHasLayers = nil
                for index in 0..<400 { window.costs["old-\(index)"] = 20 }
            }
            check(.elementLimit, operation, "the app has many windows") { window in
                window.tops = (0..<200).map { "top-\($0)" }
                for id in window.tops ?? [] { window.add(id, "AXWindow", in: nil) }
            }
            check(.timeLimit, operation, "slow windows") { window in
                window.tops = (0..<6).map { "top-\($0)" }
                for id in window.tops ?? [] { window.add(id, "AXWindow", in: nil); window.costs[id] = 100 }
            }

            func short(_ window: SectionWindow) {
                window.elements["history"]?.historyHasLayers = nil
                window.elements["history"]?.children.removeLast(380)
            }
            let searched = SectionWindow(operation), told = SectionWindow(operation)
            short(searched)
            guard case .success = searched.read(operation), case .success = told.read(operation) else { return XCTFail("\(operation)") }
            XCTAssertEqual(searched.visits, told.visits + 20)
            check(.layer, operation, "found by the search") { short($0); $0.add("x", "AXDialog", in: "old-3"); $0.elements["history"]?.historyHasLayers = nil }
            check(.cutContainer, operation, "a cut history that is searched") { short($0); $0.elements["history"]?.listsAllChildren = false }
            check(.elementError, operation, "a silent message") { short($0); $0.silent = ["old-3"] }
        }
    }

    func testABudgetIsNeverSetBack() throws {
        for operation in operations {
            let window = SectionWindow(operation), budget = window.budget()
            let first = try window.read(operation, within: budget).get(), visits = budget.visits
            _ = try window.read(operation, within: budget).get()
            XCTAssertEqual(budget.visits, visits * 2)
            func snapshot(_ budget: Section.Budget, pid: Int32 = 4242) -> ConsentSnapshot? {
                Section.snapshot(of: first, within: budget, app: (pid, "Test", nil), rawOperationPayload: "click", salt: ConsentGuard.newSalt())
            }
            XCTAssertNotNil(snapshot(budget))
            var ticks: UInt64 = 0
            var timed = false
            let boundary = Section.Budget {
                defer { if timed { ticks += 600_000_000 } }
                return ticks
            }
            let reading = try window.read(operation, within: boundary).get()
            timed = true
            XCTAssertNil(Section.snapshot(of: reading, within: boundary, app: (4242, "Test", nil),
                                          rawOperationPayload: "click", salt: ConsentGuard.newSalt()))
            XCTAssertNil(snapshot(window.budget()), "a reading of another attempt")
            XCTAssertNil(snapshot(budget, pid: 7), "another app")
            window.time += 600_000_000
            XCTAssertNil(snapshot(budget), "too late")
            // What the reader took to find the button.
            let late = window.budget()
            window.time += 590_000_000
            guard case .failure(.timeLimit) = window.read(operation, within: late) else { return XCTFail("\(operation)") }
            let used = window.budget()
            for _ in 0..<118 { try used.countVisit() }
            guard case .failure(.elementLimit) = window.read(operation, within: used) else { return XCTFail("\(operation)") }
            XCTAssertEqual(used.visits, 120)
        }
    }

    func testTheTimeLimitIsSharedAndCountsAnAnswerThatCameLate() {
        for operation in operations {
            // One long wait in the section, around it, for the layers and for the top: each alone is under the limit.
            check(.timeLimit, operation, "together") { $0.costs = ["button": 200, "heading": 200]; $0.topsCost = 100; $0.topCost = 100 }
            check(.timeLimit, operation, "section") { $0.costs = ["button": 600] }
            check(.timeLimit, operation, "late and empty") { $0.costs = ["button": 600]; $0.silent = ["button"] }
            check(.timeLimit, operation, "neighbour") { $0.costs = ["history": 600] }
            check(.timeLimit, operation, "layers") { $0.topsCost = 600 }
            check(.timeLimit, operation, "top") { $0.topCost = 600 }
        }
        // 13 elements and the layers take 28 ms.
        check(.timeLimit, .send, "600 ms is too much") { $0.topCost = 572 }
        check(nil, .send) { $0.topCost = 571 }
    }

    func testAnyLayerStopsWhereverItIsInTheTree() {
        for operation in operations {
            for (role, subrole) in [("AXSheet", nil), ("AXDialog", nil), ("AXPopover", nil), ("AXMenu", nil),
                                    ("AXGroup", "AXApplicationDialog"), ("AXGroup", "AXApplicationAlertDialog")] as [(String, String?)] {
                for parent in ["window", "page", "form", "history", "old-7"] {
                    check(.layer, operation, "\(role) \(subrole ?? "") in \(parent)") { $0.add("layer", role, in: parent, subrole: subrole) }
                }
            }
            check(.layer, operation, "the button's own window is a dialog") { $0.elements["window"]?.subrole = "AXDialog" }
            check(.unknownLayers, operation) { $0.tops = nil }
            check(.layer, operation, "an open menu of the app") { $0.add("menu", "AXMenu", in: nil); $0.tops = ["menu"] }
            check(.elementError, operation, "a window that doesn't answer") { $0.tops = ["gone"] }
            check(nil, operation, "another ordinary window") { $0.add("other", "AXWindow", in: nil); $0.tops = ["other"] }
            check(.layer, operation, "modal without a dialog subrole") {
                $0.add("other", "AXWindow", in: nil); $0.elements["other"]?.isModal = true; $0.tops = ["other"]
            }
            check(.unknownLayers, operation, "unknown modality") { $0.elements["window"]?.isModal = nil }
            check(.unknownLayers, operation, "a top without a window role still needs an answer") {
                $0.add("other", "AXGroup", in: nil); $0.tops = ["other"]
            }
            check(.warning, operation, "an alert in the section") { $0.add("alert", "AXGroup", in: "form", subrole: "AXApplicationAlert") }
            check(.warning, operation, "an alert beside it") { $0.add("alert", "AXGroup", in: "page", subrole: "AXApplicationAlert") }
        }
    }

    func testTheTopmostElementHasToBeTheButtonOrInIt() {
        for operation in operations {
            check(nil, operation) { $0.top = "icon" }
            check(.unknownTop, operation) { $0.top = nil }
            check(.covered, operation, "a toast") { $0.add("toast", "AXGroup", in: "page"); $0.top = "toast" }
            check(.covered, operation, "the form") { $0.top = "form" }
            check(.covered, operation, "the window") { $0.top = "window" }
            check(.elementError, operation, "an element nobody knows") { $0.top = "gone" }
            check(.elementError, operation, "it says it is in the button, the button doesn't") {
                $0.elements["loose"] = .init(role: "AXImage", parent: "button")
                $0.top = "loose"
            }
        }
    }

    func testAnUnclearTreeStops() {
        for operation in operations {
            for id in ["window", "page", "heading", "history", "form", "button", "icon"] {
                check(.elementError, operation, "\(id) is silent") { $0.silent = [id] }
            }
            check(.elementError, operation, "no role") { $0.elements["icon"]?.role = "" }
            check(.elementError, operation, "the way to the window breaks") { $0.elements["page"]?.parent = nil }
            check(.elementError, operation, "a circle") { $0.elements["page"]?.parent = "form"; $0.elements["button"]?.children.append("page") }
            check(.elementError, operation, "another parent") { $0.elements["icon"]?.parent = "form" }
            check(.elementError, operation, "a neighbour of another parent") { $0.elements["heading"]?.parent = "form" }
            check(.elementError, operation, "listed twice") { $0.elements["form"]?.children.append("icon") }
            for id in ["window", "page", "form", "icon"] {
                check(.cutContainer, operation, "\(id) is cut") { $0.elements[id]?.listsAllChildren = false }
            }
            check(.noSection, operation) { $0.elements["form"]?.isSection = false }
            check(.ambiguousSection, operation, "one in it") { $0.add("inner", "AXGroup", in: "form", isSection: true) }
            check(.ambiguousSection, operation, "one around it") { $0.elements["page"]?.isSection = true }
            check(.ambiguousSection, operation, "a value beside it") {
                $0.add("more", "AXStaticText", in: "page", value: .text("Ewa"), part: .recipient)
            }
            check(.ambiguousSection, operation, "a field beside it") { $0.add("bcc", "AXTextField", in: "page", label: "UDW") }
            check(nil, operation, "the page's search") { $0.add("search", "AXTextField", in: "page", label: "Szukaj") }
        }
    }

    func testTheButtonHasToDoWhatIsAskedAbout() {
        for operation in operations {
            let other = operation == .delete ? "Wyślij" : "Usuń"
            for label in [other, "Dalej", ""] { check(.otherButton, operation, label) { $0.elements["button"]?.label = label } }
            check(.otherButton, operation, "disabled") { $0.elements["button"]?.isEnabled = false }
            check(.otherButton, operation, "a text") { $0.elements["button"]?.role = "AXStaticText" }
        }
    }

    func testEveryNeededValueHasToBeThereOnceAndWhole() {
        for operation in operations {
            for id in SectionWindow.required(operation) {
                check(.missingPart, operation, "no \(id)") { $0.remove(id) }
                check(.missingPart, operation, "empty \(id)") { $0.set(id, " \u{200B}\n") }
                check(.unclearValue, operation, "cut \(id)") { $0.elements[id]?.value = .cut }
                check(.unclearValue, operation, "unreadable \(id)") { $0.elements[id]?.value = .unreadable }
                check(.unclearValue, operation, "hidden characters in \(id)") { $0.set(id, "x\u{202E}y") }
                check(.ambiguousPart, operation, "two of \(id)") { window in
                    let part = window.elements[id]?.part
                    window.add("second", "AXStaticText", in: "form", value: .text("PLN"), part: part)
                }
            }
        }
        check(.missingPart, .send, "no recipient") { $0.remove("to"); $0.remove("cc") }
        check(.missingPart, .send, "the attachments aren't known") { $0.remove("files"); $0.remove("file-0") }
        check(.ambiguousPart, .send, "an attachment elsewhere") { $0.add("x", "AXStaticText", in: "form", value: .text("x.pdf"), part: .attachment) }
        check(.ambiguousPart, .send, "an unknown line in the list") { $0.add("x", "AXStaticText", in: "files", value: .text("+ 3")) }
        check(.unclearValue, .send, "an attachment without a name") { $0.set("file-0", "") }
        check(nil, .send, "a message may end like this") { $0.set("message", "No cóż…") }
        for (operation, id) in [(ConsentOperation.send, "to"), (.send, "file-0"), (.delete, "object"), (.delete, "extent"), (.pay, "payee")] {
            for name in ["Bardzo długa naz…", "Bardzo dł...zwa"] { check(.unclearValue, operation, "\(id) \(name)") { $0.set(id, name) } }
        }
        // One invisible character is enough to make a name another one.
        for (operation, id) in [(ConsentOperation.send, "to"), (.send, "cc"), (.send, "subject"), (.send, "file-0"), (.delete, "object"),
                                (.delete, "extent"), (.pay, "payee")] {
            for character in ["\u{200B}", "\u{200E}", "\u{2060}", "\u{00AD}"] {
                check(.unclearValue, operation, "\(id) with a hidden character") { window in
                    guard case let .text(text) = window.elements[id]?.value else { return XCTFail(id) }
                    window.set(id, String(text.prefix(3)) + character + text.dropFirst(3))
                }
            }
        }
        for operation in operations {
            check(.unclearValue, operation, "in the button") { $0.elements["button"]?.label.append("\u{200B}") }
            check(.unclearValue, operation, "in another text") { $0.add("x", "AXStaticText", in: "form", value: .text("ewa\u{200E}@example.test")) }
        }
        let empty = SectionWindow(.send)
        empty.remove("file-0")
        XCTAssertEqual(try? empty.read(.send).get().hasNoAttachments, true)
    }

    func testAnAmountIsOneNumberInOneCurrency() {
        let cases: [(amount: String, currency: String?, refusal: Section.Refusal?)] = [
            ("49,00 zł", nil, nil), ("1\u{00A0}249,00\u{00A0}PLN", nil, nil), ("€49.99", nil, nil), ("$49", nil, .ambiguousPart), ("49 $", nil, .ambiguousPart), ("49", "$", .ambiguousPart), ("49", "EUR", nil),
            ("49 zł", "PLN", nil), ("$49", "CAD", nil), ("$49 USD", nil, nil), ("1,234,567.89 USD", nil, nil), ("12345", "zł", nil),
            ("49,00", nil, .missingPart), ("49,00", " ", .missingPart), ("49 zł", "EUR", .ambiguousPart), ("$49", "EUR", .ambiguousPart), ("$49", "AED", .ambiguousPart),
            ("€49 PLN", nil, .ambiguousPart), ("49", "punktów", .unclearValue), ("49", "XQQ", .unclearValue), ("49 pkt", nil, .unclearValue),
            ("od 49 zł", nil, .unclearValue), ("49–99 zł", nil, .unclearValue), ("-49 zł", nil, .unclearValue), ("49 zł 99 zł", nil, .unclearValue),
            ("49 zł/mies.", nil, .unclearValue), ("bezpłatnie", nil, .unclearValue), ("4 9 zł", nil, .unclearValue),
        ]
        for (amount, currency, expected) in cases {
            check(expected, .pay, "\(amount) \(currency ?? "-")") { window in
                window.set("amount", amount)
                if let currency { window.set("currency", currency) } else { window.remove("currency") }
            }
        }
    }

    func testWhatTheReaderDoesNotKnowIsNeverLeftOutSilently() {
        for operation in operations {
            check(.protectedField, operation, "a password field") { $0.add("x", "AXTextField", in: "form", subrole: "AXSecureTextField", label: "Klucz") }
            check(.protectedField, operation, "a code") { $0.add("x", "AXTextField", in: "form", label: "Kod SMS") }
            check(.protectedField, operation, "a secret in a text") { $0.add("x", "AXStaticText", in: "form", value: .text("PIN: 1234")) }
            for label in ["UDW", "Kwota", "Treść"] {
                check(.ambiguousPart, operation, label) { $0.add("x", "AXTextField", in: "form", label: label, value: .text("coś")) }
                check(nil, operation, "empty \(label)") { $0.add("x", "AXTextField", in: "form", label: label) }
            }
            check(.unclearValue, operation, "a field without a name") { $0.add("x", "AXTextField", in: "form", value: .text("coś")) }
            check(.unclearValue, operation, "an unreadable text") { $0.add("x", "AXStaticText", in: "form", value: .unreadable) }
            check(nil, operation, "a known harmless field") { $0.add("x", "AXCheckBox", in: "form", label: "Zapisz kopię", value: .text("1")) }
        }
    }

    /// The texts of the question about `operation` after `change`, by kind.
    private func texts(_ operation: ConsentOperation, _ change: (SectionWindow) -> Void) throws -> [ConsentFieldKind: [String]] {
        let window = SectionWindow(operation), budget = window.budget()
        change(window)
        let snapshot = try XCTUnwrap(Section.snapshot(of: window.read(operation, within: budget).get(), within: budget, app: (4242, "Test", nil),
                                                      rawOperationPayload: "click", salt: ConsentGuard.newSalt()))
        return Dictionary(grouping: snapshot.fields, by: \.kind).mapValues { $0.map { [$0.label, $0.displayValue ?? "-"].filter { !$0.isEmpty }.joined(separator: ": ") } }
    }

    func testEveryOtherTextOfTheSectionIsTold() throws {
        for operation in operations {
            XCTAssertNil(try texts(operation, { _ in })[.other], "\(operation)")
            for text in ["miesięcznie", "monthly", "oraz wszystkie kopie", "and all copies", "ewa@example.test"] {
                for role in ["AXStaticText", "AXHeading", "AXGroup", "AXLink", "AXButton"] {
                    XCTAssertEqual(try texts(operation) { $0.add("x", role, in: "form", label: text) }[.other], [text], "\(operation) \(role)")
                }
                XCTAssertEqual(try texts(operation) { $0.add("x", "AXStaticText", in: "form", label: "Uwzględnij", value: .text(text)) }[.other],
                               ["Uwzględnij", text], "\(operation): the label and the value")
                XCTAssertEqual(try texts(operation) { $0.add("x", "AXTextField", in: "form", label: text) }[.other], [text], "\(operation): a field without a value")
                XCTAssertEqual(try texts(operation) { $0.add("x", "AXStaticText", in: "button", value: .text(text)) }[.other], [text], "\(operation): in the button")
                // A copy is not left out.
                XCTAssertEqual(try texts(operation) {
                    $0.add("x", "AXStaticText", in: "form", value: .text(text))
                    $0.add("y", "AXStaticText", in: "form", value: .text(text))
                }[.other], [text, text], "\(operation)")
            }
            for label in ["Do", "Kwota:", "Send to", "Do usunięcia", "Anuluj", "Cancel"] {
                XCTAssertNil(try texts(operation) { $0.add("x", "AXStaticText", in: "form", label: label) }[.other], "\(operation) \(label)")
            }
        }
        XCTAssertEqual(try texts(.pay) { $0.elements["amount"]?.label = "miesięcznie" }[.other], ["miesięcznie"], "the label of a value")
        XCTAssertEqual(try texts(.pay) { $0.elements["amount"]?.label = "Kwota" }[.other], nil)
        XCTAssertEqual(try texts(.send) { $0.elements["cc"]?.label = "Odbiorca (UDW)" }[.recipient], ["Do: anna@example.test", "Odbiorca (UDW): jan@example.test"])
        check(.unclearValue, .send, "a label the question would cut") { $0.elements["to"]?.label = String(repeating: "dla ", count: 20) }
    }

    /// The name of the button, of the window and of a heading say no more than the question does.
    func testTheNameOfSendAndBuyIsFromAClosedList() {
        for (operation, buttons) in [(ConsentOperation.send, SectionWindow.sendButtons), (.pay, SectionWindow.payButtons)] {
            for text in buttons.fits { check(nil, operation, text) { $0.nameAnna(operation); $0.elements["button"]?.label = text } }
            for text in buttons.others {
                XCTAssertNotNil(refusal(operation) { $0.nameAnna(operation); $0.elements["button"]?.label = text }, "\(operation) \(text)")
            }
        }
        for text in ["Forward to John", "to John", "dla Jana", "for John", "Reply to John"] {
            XCTAssertNotNil(refusal(.send) { $0.nameAnna(.send); $0.add("x", "AXStaticText", in: "button", value: .text(text)) }, "in the button: \(text)")
            XCTAssertNotNil(refusal(.send) { $0.nameAnna(.send); $0.set("button", text) }, "its value: \(text)")
        }
        check(nil, .send, "in the button") { $0.nameAnna(.send); $0.add("x", "AXStaticText", in: "button", value: .text("to Anna")) }
    }

    func testTitlesAndHeadingsFollowTheSameRule() {
        for (operation, others, own) in SectionWindow.titles {
            for text in others {
                for (place, change) in SectionWindow.titlePlaces(text) {
                    XCTAssertNotNil(refusal(operation) { $0.nameAnna(operation); change($0) }, "\(operation) \(text), \(place)")
                }
            }
            for text in own {
                check(nil, operation, "\(text), the window") { $0.nameAnna(operation); $0.elements["window"]?.label = text }
                check(nil, operation, "\(text), the window and the heading") {
                    $0.nameAnna(operation); $0.elements["window"]?.label = text; $0.elements["heading"]?.label = text
                }
            }
        }
    }

    func testTheLabelOfAFieldIsNoRecipientUnlessItNamesOne() {
        for id in ["message", "subject"] {
            for text in SectionWindow.messageFieldLabels { check(nil, .send, "\(text), \(id)") { $0.nameAnna(.send); $0.elements[id]?.label = text } }
            for text in SectionWindow.otherMessageFieldLabels {
                XCTAssertNotNil(refusal(.send) { $0.nameAnna(.send); $0.elements[id]?.label = text }, "\(text), \(id)")
            }
        }
        check(nil, .send, "the recipient") { $0.nameAnna(.send); $0.elements["to"]?.label = "Email address" }
        check(.ambiguousPart, .send, "no field stands in a button") { $0.nameAnna(.send); $0.add("x", "AXStaticText", in: "button", value: .text("Text message")) }
    }

    func testAWindowMayBeCalledLikeWhatIsDeletedOrTheSubject() {
        for (operation, name, own, others) in SectionWindow.namesLikeOperations {
            for (texts, isOwn) in [(own, true), (others, false)] {
                for text in texts {
                    for (place, change) in SectionWindow.titlePlaces(text).prefix(2) {
                        let refusal = refusal(operation) { $0.name(operation, name); change($0) }
                        XCTAssertEqual(refusal == nil, isOwn, "\(operation) \(name): \(text), \(place), \(String(describing: refusal))")
                    }
                }
            }
        }
        // In the section the same words may be what it does.
        check(.ambiguousPart, .send, "a heading of the section") { $0.name(.send, "Zamów catering"); $0.add("x", "AXHeading", in: "form", label: "Zamów catering") }
        // Without the name in the question the title is about something else.
        check(.ambiguousPart, .send, "another subject") { $0.nameAnna(.send); $0.elements["window"]?.label = "Zamów catering - Poczta" }
    }

    func testAStateIsKnownAndToldInWords() throws {
        for operation in operations {
            for parent in ["form", "page"] {
                for role in SectionWindow.stateRoles {
                    check(.unclearValue, operation, "\(role) in \(parent)") { $0.add("x", role, in: parent, label: "Kopia") }
                }
                check(.unclearValue, operation, "a list to type in, in \(parent)") { $0.add("x", "AXComboBox", in: parent, label: "Opcja") }
                check(.unclearValue, operation, "a box drawn by its subrole, in \(parent)") { $0.add("x", "AXButton", in: parent, subrole: "AXSwitch", label: "Kopia") }
            }
            for role in ["AXCheckBox", "AXSwitch", "AXRadioButton"] {
                for value in ["", "3", "?"] { check(.unclearValue, operation, "\(role) “\(value)”") { $0.add("x", role, in: "form", label: "Kopia", value: .text(value)) } }
            }
            check(.unclearValue, operation, "an empty list") { $0.add("x", "AXPopUpButton", in: "form", label: "Kopia", value: .text(" ")) }
        }
        defer { L10n.setSelection(.system) }
        for (language, words) in [(InterfaceLanguage.polish, ["zaznaczone", "niezaznaczone", "częściowo zaznaczone", "włączone", "wyłączone"]),
                                  (.english, ["selected", "not selected", "partly selected", "on", "off"])] {
            L10n.setSelection(language)
            for operation in operations {
                for (role, value, word) in [("AXCheckBox", "1", 0), ("AXCheckBox", "0", 1), ("AXCheckBox", "2", 2), ("AXRadioButton", "1", 0), ("AXRadioButton", "0", 1),
                                            ("AXSwitch", "1", 3), ("AXSwitch", "0", 4)] {
                    XCTAssertEqual(try texts(operation) { $0.add("x", role, in: "form", label: "Kopia", value: .text(value)) }[.other], ["Kopia: \(words[word])"], "\(operation) \(role) \(value)")
                }
                XCTAssertEqual(try texts(operation) { $0.add("x", "AXPopUpButton", in: "form", label: "Format", value: .text("Zwykły")) }[.other], ["Format: Zwykły"])
            }
        }
    }

    func testTabsAndHarmlessTextsBesideTheSectionDoNotStop() throws {
        L10n.setSelection(.polish)
        defer { L10n.setSelection(.system) }
        for operation in operations {
            for parent in ["window", "page"] {
                XCTAssertEqual(try texts(operation) {
                    $0.add("tab-0", "AXRadioButton", in: parent, subrole: "AXTabButton", label: "Ogólne", value: .text("1"))
                    $0.add("tab-1", "AXRadioButton", in: parent, subrole: "AXTabButton", label: "Historia", value: .text("0"))
                }[.other].map(Set.init), ["Obok: Ogólne: zaznaczone", "Obok: Historia: niezaznaczone"], "\(operation) \(parent)")
                for value in ["0", "1"] {
                    check(.unclearValue, operation, "another choice \(value)") { $0.add("x", "AXRadioButton", in: parent, label: "Kopia", value: .text(value)) }
                }
                check(.unclearValue, operation, "a tab without a state") { $0.add("x", "AXRadioButton", in: parent, subrole: "AXTabButton", label: "Ogólne") }
                check(.unclearValue, operation, "a tab without a name") { $0.add("x", "AXRadioButton", in: parent, subrole: "AXTabButton", value: .text("1")) }
                check(.ambiguousSection, operation, "a tab with a price") { $0.add("x", "AXRadioButton", in: parent, subrole: "AXTabButton", label: "49 zł", value: .text("0")) }
                for text in SectionWindow.harmlessNeighbours {
                    XCTAssertEqual(try? texts(operation) { $0.add("x", "AXStaticText", in: parent, label: text) }[.other], ["Obok: \(text)"], "\(operation) \(text)")
                }
                for text in SectionWindow.doubtfulNeighbours {
                    check(.ambiguousSection, operation, text) { $0.add("x", "AXStaticText", in: parent, label: text) }
                }
            }
        }
        for text in ["Zawartość", "Contents"] {
            func report(_ window: SectionWindow) { window.nameAnna(.delete) }
            XCTAssertEqual(try? texts(.delete) { report($0); $0.add("x", "AXHeading", in: "page", label: text) }[.other], ["Obok: \(text)"])
            check(nil, .delete, "\(text), the title, too") { report($0); $0.elements["window"]?.label = text; $0.elements["heading"]?.label = text }
            for (role, parent) in [("AXHeading", "form"), ("AXStaticText", "page"), ("AXButton", "page")] {
                check(.hiddenMore, .delete, "\(text) \(role) \(parent)") { report($0); $0.add("x", role, in: parent, label: text) }
            }
            check(.hiddenMore, .delete, "\(text), a chosen one") { report($0); $0.add("x", "AXCheckBox", in: "form", label: text, value: .text("1")) }
            check(.hiddenMore, .delete, "\(text) of something") { report($0); $0.add("x", "AXHeading", in: "page", label: text + " folderu Dąb") }
        }
    }

    func testAnyWarningStopsHoweverShortOrLate() {
        let warnings = ["Nieodwracalne", "Na stałe", "Nie można cofnąć", "Uwaga!", "Usunięcie", "Permanently", "Irreversible", "Cannot be undone",
                        "This can’t be undone.", "Warning", "Non-refundable", "Nie\u{00A0}można\ncofnąć", "Tej operacji nie można cofnąć."]
        let long = String(repeating: "Zwykły opis bez znaczenia. ", count: 12)
        XCTAssertGreaterThan(long.count, 200)
        for operation in operations {
            for warning in warnings {
                check(.warning, operation, warning) { $0.add("x", "AXStaticText", in: "form", value: .text(warning)) }
                check(.warning, operation, "late: \(warning)") { $0.add("x", "AXStaticText", in: "form", label: long + warning) }
                check(.warning, operation, "a label: \(warning)") { $0.add("x", "AXCheckBox", in: "form", label: warning, value: .text("0")) }
                check(.warning, operation, "in the button: \(warning)") { $0.add("x", "AXStaticText", in: "button", value: .text(warning)) }
                check(.warning, operation, "beside: \(warning)") { $0.add("x", "AXStaticText", in: "page", value: .text(warning)) }
                check(.warning, operation, "late beside: \(warning)") { $0.add("x", "AXStaticText", in: "page", value: .text(long + warning)) }
            }
            check(nil, operation, "long and harmless") { $0.add("x", "AXStaticText", in: "form", label: long) }
        }
    }

    func testMoreThanWhatIsListedStops() {
        for operation in operations {
            for role in ["AXButton", "AXMenuButton", "AXLink"] {
                for label in ["+3", "+3 odbiorców", "+3 recipients", "12", "Pokaż 4", "Show 2"] {
                    check(.hiddenMore, operation, "\(role) \(label)") { $0.add("x", role, in: "form", label: label) }
                }
            }
            for text in ["+3", "+3 odbiorców", "i 3 innych", "and 3 more", "3 more recipients", "więcej (3)"] {
                check(.hiddenMore, operation, text) { $0.add("x", "AXStaticText", in: "form", value: .text(text)) }
            }
            check(.hiddenMore, operation, "a number on the button itself") { $0.elements["button"]?.label += " 12" }
            check(.hiddenMore, operation, "a number in the button") { $0.add("x", "AXStaticText", in: "button", value: .text("3")) }
        }
        check(.hiddenMore, .send, "in the recipient") { $0.set("to", "Anna +3") }
        check(nil, .send, "a phone number") { $0.set("to", "+48 600 100 200") }
        check(nil, .pay, "the amount on the button") { $0.elements["button"]?.label = "Kup za 1\u{00A0}249,00 PLN" }
        check(.hiddenMore, .pay, "another amount on the button") { $0.elements["button"]?.label = "Kup za 9 249,00 PLN" }
        for (id, text) in [("x", "Dostawa: 10 EUR"), ("x", "€10"), ("x", "$10"), ("x", "Cena w euro"), ("payee", "Studio USD")] {
            check(.ambiguousPart, .pay, "another currency: \(text)") {
                if id == "x" { $0.add("x", "AXStaticText", in: "form", value: .text(text)) } else { $0.set(id, text) }
            }
        }
        check(nil, .pay, "a price in the same currency") { $0.add("x", "AXStaticText", in: "form", value: .text("Dostawa 10 zł")) }
        check(.ambiguousPart, .pay, "a currency in the label of the amount") { $0.elements["amount"]?.label = "EUR" }
    }

    func testAttachmentsAreCountedAndToldApart() {
        for (texts, isEmpty) in [(["3 pliki", "3 files", "Załączniki (3)", "Pokaż załączniki", "1 plik"], true), (["3 pliki", "Brak załączników", "Załączniki i 2 linki"], false)] {
            for text in texts {
                for inValue in [true, false] {
                    check(.hiddenMore, .send, "\(text) \(isEmpty)") { window in
                        if isEmpty { window.remove("file-0") }
                        if inValue { window.set("files", text) } else { window.elements["files"]?.label = text }
                    }
                }
            }
        }
        for text in ["Załączniki", "Załączniki (1)", "1 plik", "1 attachment"] { check(nil, .send, text) { $0.set("files", text) } }
        for text in ["Załączniki", "Brak załączników", "No attachments"] { check(nil, .send, text) { $0.remove("file-0"); $0.set("files", text) } }
        check(.unknownIdentity, .send, "no identity") { $0.elements["file-0"]?.identity = " " }
        check(.unknownIdentity, .send, "the same identity") {
            $0.add("file-1", "AXStaticText", in: "files", value: .text("b.pdf"), part: .attachment)
            $0.elements["file-1"]?.identity = "file-0"
        }
        check(nil, .send, "two of one name") { $0.add("file-1", "AXStaticText", in: "files", value: .text("raport.pdf"), part: .attachment) }
        for operation in operations {
            for id in ["window", "form", "button"] { check(.unknownIdentity, operation, id) { $0.elements[id]?.identity = "" } }
        }
    }

    func testCollapsedRecipientsAndAttachmentSummariesAreNotCompleteLists() {
        check(.hiddenMore, .send) { $0.elements["files"]?.expansion = .collapsed }
        check(.hiddenMore, .send) { $0.elements["files"]?.expansion = .unknown }
        check(nil, .send) { $0.elements["files"]?.expansion = .expanded }
        for text in ["Anna i trzech innych", "Anna and others", "Anna+3", "3+ odbiorców", "Pokaż wszystkich odbiorców", "Show all recipients"] {
            check(.hiddenMore, .send, text) { $0.set("to", text) }
            check(.hiddenMore, .send, text) { $0.add("x", "AXStaticText", in: "form", label: text) }
        }
        for text in ["3 załączniki", "Załączniki (3)", "3 files", "Attachments: 3", "3 pliki"] {
            check(.hiddenMore, .send, text) { $0.remove("file-0"); $0.add("x", "AXHeading", in: "form", label: text) }
            check(.hiddenMore, .send, text) { $0.set("file-0", text) }
        }
        check(.hiddenMore, .send) { $0.add("x", "AXButton", in: "form", label: "Załączniki") }
        check(.hiddenMore, .send) { $0.add("x", "AXStaticText", in: "form", label: "No attachments") }
        check(nil, .send) { $0.set("message", "3 pliki"); $0.set("subject", "Anna and others") }
        check(nil, .send) { $0.add("x", "AXHeading", in: "form", label: "1 attachment") }
    }

    func testWarningsInBothLanguagesStopInsideAndBesideTheSection() {
        check(.warning, .delete) { $0.elements["button"]?.label = "Delete permanently" }
        check(.warning, .send) { $0.add("x", "AXButton", in: "page", label: "Delete", value: .text("Cannot be undone")) }
        check(.warning, .pay) { $0.elements["window"]?.label = "Utracisz wszystkie dane" }
        for text in ["All files will be deleted", "Files will be removed", "Deletion is permanent", "Projekt zostanie trwale usunięty",
                     "Zostanie skasowany", "Utracisz wszystkie dane", "Tej operacji nie cofniesz", "You will lose access"] {
            for parent in ["form", "page"] {
                check(.warning, .delete, text) { $0.add("x", "AXStaticText", in: parent, label: text) }
            }
        }
    }

    func testAdjacentTotalsAndChangesOfScopeMakeTheSectionAmbiguous() throws {
        for text in ["Razem 1 249,00", "Do zapłaty 1 249,00", "Total 1,249.00", "Razem ¥5000", "¥5000", "500 JPY", "Łącznie", "1 249,00",
                     "Do Ewa", "To Alice", "miesięcznie", "monthly", "odnawia się", "renews", "oraz wszystkie kopie", "and all copies", "+3 odbiorców"] {
            check(.ambiguousSection, .pay, text) { $0.add("x", "AXStaticText", in: "page", value: .text(text)) }
        }
        for role in ["AXStepper", "AXIncrementor"] {
            check(.unclearValue, .pay, role) { $0.add("x", role, in: "page", value: .text("3")) }
        }
        XCTAssertEqual(try texts(.pay) {
            $0.add("label", "AXStaticText", in: "form", label: "Razem")
            $0.add("sum", "AXStaticText", in: "form", value: .text("1 249,00 zł"))
        }[.other], ["Razem", "1 249,00 zł"])
    }

    func testAdjacentCountsBillingAndHiddenSummariesCannotDisappear() {
        for parent in ["window", "page"] {
            for text in ["3 załączniki", "3 attachments", "3 pliki", "Files: 3"] {
                check(.ambiguousSection, .send, text) {
                    $0.remove("file-0")
                    $0.add("x", "AXStaticText", in: parent, label: text)
                }
            }
            for text in ["Ilość: 3", "3 szt.", "Qty 3", "1 249", "zł", "Łączna kwota 1249", "Grand total 1249",
                         "co miesiąc", "per month", "billed yearly"] {
                check(.ambiguousSection, .pay, text) { $0.add("x", "AXStaticText", in: parent, label: text) }
            }
            for text in ["All data will be erased", "Stracisz wszystkie dane", "Projekt się usunie", "Nie można tego odwrócić",
                         "Can't be recovered", "including backups"] {
                XCTAssertNotNil(refusal(.delete) { $0.add("x", "AXStaticText", in: parent, label: text) }, text)
            }
            for state in [Section.Expansion.collapsed, .unknown] {
                check(.hiddenMore, .pay) { $0.elements[parent]?.expansion = state }
                check(.hiddenMore, .pay) { $0.elements["heading"]?.expansion = state }
            }
        }
        check(.hiddenMore, .send) { $0.remove("file-0"); $0.add("x", "AXHeading", in: "form", label: "trzy załączniki") }
        for text in ["Anna and two more", "Anna i dwie osoby", "Anna i pozostali"] {
            check(.hiddenMore, .send, text) { $0.set("to", text) }
        }
        check(.hiddenMore, .delete) { $0.set("object", "3 pliki") }
        checkSummariesInPlaceOfNames()
        checkCountsNextToAnEmptyListOfAttachments()
        checkNamesThatOnlyLookLikeSummaries()
    }

    private func checkSummariesInPlaceOfNames() {
        for text in SectionWindow.recipientSummaries {
            check(.hiddenMore, .send, text) { $0.set("to", text) }
            check(.hiddenMore, .send, text) { $0.set("cc", text) }
            check(.hiddenMore, .pay, text) { $0.set("payee", text) }
        }
        // The same, split into the name and a text next to it, or in the label.
        for text in ["i dwie inne osoby", "& two more", "oraz trzech odbiorców", "and three people", "Odbiorcy (3)", "Recipients: 3"] {
            check(.hiddenMore, .send, text) { $0.add("x", "AXStaticText", in: "form", label: text) }
        }
        for label in ["Do (3)", "Odbiorcy (3)", "To: 3"] { check(.hiddenMore, .send, label) { $0.elements["to"]?.label = label } }
        for text in SectionWindow.itemSummaries {
            check(.hiddenMore, .delete, text) { $0.set("object", text) }
            check(.hiddenMore, .send, text) { $0.set("file-0", text) }
            check(.hiddenMore, .delete, "in the label: \(text)") { $0.elements["object"]?.label = text }
        }
        for label in ["Usuń trzy pliki", "Usuń projekt i dwa inne", "Delete three selected files"] {
            check(.hiddenMore, .delete, label) { $0.elements["button"]?.label = label }
        }
    }

    private func checkCountsNextToAnEmptyListOfAttachments() {
        let counts = ["3 zdjęcia", "trzy zdjęcia", "Zdjęcia (3)", "Zdjęcia: 3", "3 photos", "three photos", "Photos (3)", "1 photo", "jedno zdjęcie",
                      "3 dokumenty", "Dokumenty (3)", "dwa nowe dokumenty", "3 documents", "Documents: 3", "kilka zdjęć", "2 obrazy", "2 images", "3 zrzuty ekranu", "3 arkusze", "3 screenshots", "3 sheets"]
        for text in counts {
            for role in ["AXStaticText", "AXHeading"] {
                check(.hiddenMore, .send, text) { $0.remove("file-0"); $0.add("x", role, in: "form", label: text) }
            }
            for parent in ["window", "page"] {
                check(.ambiguousSection, .send, "\(text) in \(parent)") { $0.remove("file-0"); $0.add("x", "AXStaticText", in: parent, label: text) }
            }
        }
        for text in ["3 zdjęcia", "Photos (3)", "trzy pliki", "three documents"] {
            check(.hiddenMore, .send, "one is listed: \(text)") { $0.add("x", "AXHeading", in: "form", label: text) }
        }
        check(nil, .send, "the one that is listed") { $0.add("x", "AXHeading", in: "form", label: "1 zdjęcie") }
        // Known and strict: any button that names attachments stops, also when it only adds one.
        for label in ["Dodaj plik", "Attach files"] {
            check(.hiddenMore, .send, label) { $0.remove("file-0"); $0.add("x", "AXButton", in: "form", label: label) }
        }
    }

    private func checkNamesThatOnlyLookLikeSummaries() {
        for operation in operations {
            for parent in ["window", "page"] {
                for text in ["Odebrane (3)", "Inbox (3)", "Dzisiaj, 12 rozmów"] {
                    check(nil, operation, "\(text) in \(parent)") { $0.add("x", "AXStaticText", in: parent, label: text) }
                }
                // Beside a recipient it may be who else gets it.
                check(operation == .delete ? nil : .ambiguousSection, operation, "a team in \(parent)") {
                    $0.add("x", "AXStaticText", in: parent, label: "Zespół (12)")
                }
            }
        }
        for text in SectionWindow.recipientNames {
            check(nil, .send, text) { $0.set("to", text) }
            check(nil, .pay, text) { $0.set("payee", text) }
        }
        for text in SectionWindow.itemNames {
            // A file has no 12 files in it.
            // Nor does the name alone say that it is a project.
            check(nil, .delete, text) { $0.set("object", text); if text != "Projekt 12" { $0.set("extent", text.contains(".") ? "Ten plik, na stałe" : "Na stałe") } }
            check(nil, .send, text) { $0.set("file-0", text) }
        }
        check(nil, .send, "the message and its subject are the user's own words") { $0.set("message", "3 photos"); $0.set("subject", "Anna i dwie inne osoby") }
    }

    /// A complete name beside "i dwoje" or "Send to all" is not a complete list, in the section or beside it.
    func testATextOrButtonThatAddsRecipientsStops() {
        for operation in [ConsentOperation.send, .pay] {
            let id = operation == .send ? "to" : "payee"
            func anna(_ window: SectionWindow) { window.set(id, "Anna"); window.remove("cc") }
            check(nil, operation, "Anna alone", anna)
            for text in SectionWindow.looseRecipients {
                for role in ["AXStaticText", "AXHeading", "AXGroup", "AXImage", "AXLink"] {
                    check(.hiddenMore, operation, "\(text), \(role)") { anna($0); $0.add("x", role, in: "form", label: text) }
                }
                check(.hiddenMore, operation, "\(text), a value") { anna($0); $0.add("x", "AXStaticText", in: "form", value: .text(text)) }
                // A box named "All recipients" already stops as a second recipient.
                XCTAssertNotNil(refusal(operation) { anna($0); $0.add("x", "AXCheckBox", in: "form", label: text, value: .text("1")) }, "\(operation) \(text), a box")
                for parent in ["page", "window"] {
                    check(.ambiguousSection, operation, "\(text) in \(parent)") { anna($0); $0.add("x", "AXStaticText", in: parent, label: text) }
                }
            }
            for text in SectionWindow.widerRecipientButtons {
                for role in ["AXButton", "AXMenuButton", "AXLink"] {
                    check(.hiddenMore, operation, "\(text), \(role)") { anna($0); $0.add("x", role, in: "form", label: text) }
                    check(.ambiguousSection, operation, "\(text), \(role), beside") { anna($0); $0.add("x", role, in: "page", label: text) }
                }
            }
            for text in ["Zespół", "Team", "The whole team", "trzej klienci", "Three clients", "12 os.", "Klienci", "Anna i więcej", "Anna itd.", "Anna etc."] {
                check(.hiddenMore, operation, text) { $0.set(id, text) }
            }
            for text in ["I agree to the terms", "Dostęp do wszystkich kursów", "Access to all courses", "30 dni na zwrot", "14 days to return it",
                         "Zapisz i zamknij", "Zespół Brzoza", "+ Dodaj"] {
                for parent in ["form", "page"] { check(nil, operation, "\(text) in \(parent)") { anna($0); $0.add("x", "AXStaticText", in: parent, label: text) } }
            }
        }
        check(nil, .pay, "a price") { $0.add("x", "AXStaticText", in: "form", label: "10 zł") }
        for label in ["Wyślij do wszystkich", "Send to all"] { check(.hiddenMore, .send, label) { $0.elements["button"]?.label = label } }
        for label in ["Kup dla wszystkich", "Buy for everyone"] { check(.hiddenMore, .pay, label) { $0.elements["button"]?.label = label } }
    }

    func testATextOrButtonThatAddsToWhatIsDeletedStops() {
        func report(_ window: SectionWindow) { window.set("object", "raport.pdf"); window.set("extent", "Ten plik, na stałe") }
        check(nil, .delete, "the file alone", report)
        for text in SectionWindow.looseItems {
            for role in ["AXStaticText", "AXHeading", "AXGroup", "AXImage", "AXLink"] {
                check(.hiddenMore, .delete, "\(text), \(role)") { report($0); $0.add("x", role, in: "form", label: text) }
            }
            check(.hiddenMore, .delete, "\(text), a value") { report($0); $0.add("x", "AXStaticText", in: "form", value: .text(text)) }
            for parent in ["page", "window"] {
                check(.ambiguousSection, .delete, "\(text) in \(parent)") { report($0); $0.add("x", "AXStaticText", in: parent, label: text) }
            }
        }
        for text in SectionWindow.widerItemButtons {
            for role in ["AXButton", "AXMenuButton", "AXLink"] {
                check(.hiddenMore, .delete, "\(text), \(role)") { report($0); $0.add("x", role, in: "form", label: text) }
                check(.ambiguousSection, .delete, "\(text), \(role), beside") { report($0); $0.add("x", role, in: "page", label: text) }
            }
            check(.hiddenMore, .delete, "pressed: \(text)") { report($0); $0.elements["button"]?.label = text }
            check(.ambiguousSection, .delete, "in the title: \(text)") { report($0); $0.elements["window"]?.label = text; $0.elements["heading"]?.label = text }
        }
        for text in ["trzej klienci", "Three clients", "12 os.", "Zespół", "3 PDF-y", "raport.pdf itd.", "Zaznaczone", "Everything"] { check(.hiddenMore, .delete, text) { $0.set("object", text) } }
        for text in ["oraz wszystkie kopie", "and all copies", "30 dni w koszu", "Wybrany plik", "Selected file"] {
            check(nil, .delete, text) { report($0); $0.add("x", "AXStaticText", in: "form", label: text) }
        }
    }

    func testTheScopeStaysWithinTheOneThingThatIsNamed() {
        for object in ["raport.pdf", "Projekt Brzoza"] {
            for text in SectionWindow.widerExtents { check(.hiddenMore, .delete, "\(object): \(text)") { $0.set("object", object); $0.set("extent", text) } }
        }
        for text in ["Projekt i 12 plików, na stałe", "The project and 12 files, permanently"] {
            check(nil, .delete, text) { $0.set("extent", text) }
            check(.hiddenMore, .delete, "a file isn't a project: \(text)") { $0.set("object", "raport.pdf"); $0.set("extent", text) }
        }
        for text in ["Projekt Brzoza i 12 plików", "Projekt i wszystkie jego pliki", "The project and all of its files", "Projekt i wszystkie kopie", "Na stałe, po 30 dniach", "Permanently, after 30 days"] {
            check(nil, .delete, text) { $0.set("extent", text) }
        }
        for text in ["Ten plik, na stałe", "This file, permanently", "raport.pdf, na stałe", "Na stałe"] {
            check(nil, .delete, text) { $0.set("object", "raport.pdf"); $0.set("extent", text) }
        }
        check(nil, .delete, "the number is in its name") { $0.set("object", "Raport 12"); $0.set("extent", "Raport 12, na stałe") }
        for text in SectionWindow.widerFileExtents { check(.hiddenMore, .delete, "raport.pdf: \(text)") { $0.set("object", "raport.pdf"); $0.set("extent", text) } }
        for (object, extents) in SectionWindow.exactExtents {
            for text in extents { check(nil, .delete, "\(object): \(text)") { $0.set("object", object); $0.set("extent", text) } }
        }
        // What it is has to be in its name or its label. A photo or a note may be in the project that the scope names.
        for object in ["Zdjęcia 2024", "Raport", "Dokument 3", "Brzoza"] {
            for text in ["Projekt i 12 plików, na stałe", "Cały folder", "The whole project"] {
                check(.hiddenMore, .delete, "\(object): \(text)") { $0.set("object", object); $0.set("extent", text) }
            }
        }
        for (label, expected) in [("Projekt", nil), ("Project:", nil), ("Folder", .hiddenMore), ("Nazwa", .hiddenMore)] as [(String, Section.Refusal?)] {
            check(expected, .delete, "labelled \(label)") {
                $0.set("object", "Brzoza"); $0.elements["object"]?.label = label
                $0.set("extent", "Cały projekt, na stałe")
            }
        }
        check(.hiddenMore, .delete, "the label of the scope") { $0.elements["extent"]?.label = "Cały folder" }
        check(nil, .delete, "a plain label of the scope") { $0.elements["extent"]?.label = "Zakres" }
    }

    func testThePressedButtonNamesNothingButTheObject() {
        for (object, extent, fits, others) in SectionWindow.deleteButtons {
            func made(_ window: SectionWindow) { window.set("object", object); window.set("extent", extent) }
            for text in fits { check(nil, .delete, "\(object): \(text)") { made($0); $0.elements["button"]?.label = text } }
            for text in others {
                XCTAssertNotNil(refusal(.delete) { made($0); $0.elements["button"]?.label = text }, "\(object): \(text)")
            }
        }
        func report(_ window: SectionWindow) { window.set("object", "raport.pdf"); window.set("extent", "Ten plik") }
        for text in ["projekt", "Cały folder", "pliki", "konto", "umowa.docx", "files", "whole account"] {
            check(.hiddenMore, .delete, "in the button: \(text)") { report($0); $0.add("x", "AXStaticText", in: "button", value: .text(text)) }
            check(.hiddenMore, .delete, "its value: \(text)") { report($0); $0.set("button", text) }
        }
        check(nil, .delete, "in the button") { report($0); $0.add("x", "AXStaticText", in: "button", value: .text("plik")) }
    }

    /// It would be missing from the question, whatever is drawn there.
    func testARecipientWithoutATextStopsUnlessItIsAnEmptyField() {
        for operation in [ConsentOperation.send, .pay] {
            for role in ["AXImage", "AXGroup", "AXStaticText", "AXButton", "AXPopUpButton", "AXCheckBox"] {
                for value in [Section.Value.none, .text(""), .text(" \u{200B}")] {
                    XCTAssertNotNil(refusal(operation) { $0.add("x", role, in: "form", value: value, part: .recipient) }, "\(operation) \(role) \(value)")
                }
            }
        }
        check(.missingPart, .send, "drawn on the button") { $0.add("x", "AXImage", in: "button", part: .recipient) }
        check(.ambiguousPart, .send, "named on the button") { $0.add("x", "AXStaticText", in: "button", value: .text("Ewa"), part: .recipient) }
        for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
            for value in [Section.Value.none, .text("")] {
                check(nil, .send, "an empty copy, \(role)") { $0.elements["cc"]?.role = role; $0.elements["cc"]?.value = value }
                check(nil, .send, "one more empty field, \(role)") { $0.add("bcc", role, in: "form", label: "UDW", value: value, part: .recipient) }
                check(.missingPart, .send, "a picture in it, \(role)") {
                    $0.elements["cc"]?.role = role; $0.elements["cc"]?.value = value
                    $0.add("x", "AXImage", in: "cc")
                }
                check(nil, .send, "a name in it, \(role)") {
                    $0.elements["cc"]?.role = role; $0.elements["cc"]?.value = value
                    $0.add("x", "AXStaticText", in: "cc", value: .text("Ewa"), part: .recipient)
                }
            }
        }
    }

    func testARecipientOrObjectTheReaderDoesNotKnowStops() {
        for operation in [ConsentOperation.send, .pay] {
            for texts in SectionWindow.unknownRecipients {
                for role in ["AXStaticText", "AXGroup", "AXLink"] {
                    check(.hiddenMore, operation, "\(texts) \(role)") { window in
                        for (index, text) in texts.enumerated() { window.add("x-\(index)", role, in: "form", label: text) }
                    }
                }
            }
            check(.hiddenMore, operation, "in groups of their own") { window in
                for (index, text) in ["UDW", "Ewa"].enumerated() {
                    window.add("group-\(index)", "AXGroup", in: "form")
                    window.add("x-\(index)", "AXStaticText", in: "group-\(index)", value: .text(text))
                }
            }
            check(.hiddenMore, operation, "a label and a value") { $0.add("x", "AXStaticText", in: "form", label: "UDW", value: .text("Ewa")) }
            check(.hiddenMore, operation, "a chip") { $0.add("x", "AXStaticText", in: "form", label: "UDW"); $0.add("y", "AXButton", in: "form", label: "Ewa") }
            for text in SectionWindow.recipientsWithoutName {
                XCTAssertNotNil(refusal(operation) { $0.set(operation == .send ? "to" : "payee", text) }, "\(operation) \(text)")
            }
            check(nil, operation, "a label before a known recipient") {
                $0.add("x", "AXStaticText", in: "form", label: "Do")
                if operation == .send { $0.add("y", "AXStaticText", in: "form", value: .text("Ewa"), part: .recipient) }
            }
            for text in ["To-do list", "Do 10 MB", "Wysyłka do Polski"] { check(nil, operation, text) { $0.add("x", "AXStaticText", in: "form", label: text) } }
        }
        check(.hiddenMore, .send, "after an empty field") { window in
            window.add("bcc", "AXTextField", in: "form", label: "UDW", value: .text(""), part: .recipient)
            window.add("x", "AXStaticText", in: "form", value: .text("Ewa"))
        }
        for text in ["600100200", "Plus", "Oaza"] { check(nil, .send, text) { $0.set("to", text) } }
        for text in SectionWindow.objectsWithoutName {
            check(.hiddenMore, .delete, text) { $0.set("object", text); $0.set("extent", "Na stałe") }
            if text != "Projekty Brzoza i Dąb", !text.hasPrefix("Projekt ") { check(.hiddenMore, .send, text) { $0.set("file-0", text) } }
        }
        check(nil, .delete, "a year") { $0.set("object", "2024"); $0.set("extent", "Na stałe") }
        for texts in [["Do usunięcia: umowa.docx"], ["Do usunięcia", "umowa.docx"], ["Zakres: cały folder"], ["Zakres", "Cały folder"], ["To delete: contract.docx"], ["Scope", "The whole folder"]] {
            // "Do usunięcia: umowa.docx" already stops as a warning.
            XCTAssertNotNil(refusal(.delete) { window in
                for (index, text) in texts.enumerated() { window.add("x-\(index)", "AXStaticText", in: "form", label: text) }
            }, "\(texts)")
        }
    }

    /// The app may draw the badge as a group or a picture.
    func testALooseCountStopsNextToAnEmptyListWhateverItsRole() {
        for text in ["3", "(3)", "trzy", "three", "3 PDF-y", "PDF-y (3)", "3 PDFs", "PDFs: 3", "3 foldery"] {
            for role in ["AXGroup", "AXImage", "AXStaticText", "AXHeading", "AXLink", "AXCell"] {
                check(.hiddenMore, .send, "\(text), \(role)") { $0.remove("file-0"); $0.add("x", role, in: "form", label: text) }
                check(.hiddenMore, .send, "\(text), a value, \(role)") { $0.remove("file-0"); $0.add("x", role, in: "form", value: .text(text)) }
            }
        }
        for text in ["3", "(3)", "trzy", "three", "3 PDF-y", "3 PDFs"] {
            for role in ["AXGroup", "AXImage"] {
                check(.ambiguousSection, .send, "\(text), \(role), beside") { $0.remove("file-0"); $0.add("x", role, in: "page", label: text) }
            }
        }
        check(nil, .send, "the one that is listed") { $0.add("x", "AXHeading", in: "form", label: "1 PDF") }
        check(.hiddenMore, .send, "two files or two more people") {
            $0.add("file-1", "AXStaticText", in: "files", value: .text("b.pdf"), part: .attachment)
            $0.add("x", "AXStaticText", in: "form", label: "2")
        }
    }

    /// Complete names don't say that the list of them is complete, and nobody has to have written "and two more" anywhere.
    func testTheReaderHasToVouchForTheWholeList() {
        for operation in operations {
            XCTAssertFalse(Section.Element<String>(role: "AXGroup", isSection: true).listsEveryTarget)
            check(.hiddenMore, operation) { $0.elements["form"]?.listsEveryTarget = false }
            check(.hiddenMore, operation, "said by the wrong element") { window in
                for id in window.elements.keys { window.elements[id]?.listsEveryTarget = id != "form" }
            }
        }
    }

    /// Nothing the section says is left out only because the operation doesn't need it, or because the question cuts it.
    func testACurrencyWithoutAPaymentAndALongTitleAreTold() throws {
        for operation in [ConsentOperation.send, .delete] {
            XCTAssertEqual(try texts(operation) { $0.add("x", "AXStaticText", in: "form", value: .text("EUR"), part: .currency) }[.other], ["EUR"], "\(operation)")
            check(.warning, operation) { $0.add("x", "AXStaticText", in: "form", value: .text("Nieodwracalne"), part: .currency) }
        }
        XCTAssertNil(try texts(.pay) { _ in }[.other], "it is told with the amount")
        for polish in [true, false] {
            L10n.setSelection(polish ? .polish : .english)
            defer { L10n.setSelection(.system) }
            let nearby = L10n.tr("risk.consent.label.nearby")
            let long = String(repeating: "Projekt Brzoza ", count: 6) + "koniec"
            XCTAssertGreaterThan(long.count, 80)
            for operation in operations {
                XCTAssertEqual(try texts(operation) { $0.elements["window"]?.label = long; $0.remove("heading") }[.other], ["\(nearby): \(long)"], "\(operation)")
                XCTAssertEqual(try texts(operation) {
                    $0.elements["window"]?.label = long
                    $0.elements["page"]?.label = long
                    $0.elements["heading"]?.label = long
                }[.other], ["\(nearby): \(long)"], "\(operation): once")
                XCTAssertNil(try texts(operation) { $0.elements["window"]?.label = String(repeating: "a", count: 80); $0.remove("heading") }[.other], "\(operation): 80 fit")
                check(.unclearValue, operation, "hidden characters in a long title") { $0.elements["window"]?.label = long + "\u{200B}x" }
            }
        }
    }

    func testWhatStandsBesideTheSectionIsJudgedToo() {
        for operation in operations {
            for parent in ["window", "page"] {
                for text in ["49 zł", "Razem", "Razem: 49", "€49", "120 euro", "ewa@example.test", "ewa\u{200B}@example.test", "Do: Ewa", "Odbiorca"] {
                    check(.ambiguousSection, operation, "\(text) in \(parent)") { $0.add("x", "AXStaticText", in: parent, value: .text(text)) }
                }
                for text in ["PIN: 1234", "Hasło: tajne", "sk-abcdefghijklmnop123"] {
                    check(.protectedField, operation, "\(text) in \(parent)") { $0.add("x", "AXStaticText", in: parent, value: .text(text)) }
                }
                check(.protectedField, operation, "a password") { $0.add("x", "AXSecureTextField", in: parent) }
                check(.protectedField, operation, "a password, by its subrole") { $0.add("x", "AXTextField", in: parent, subrole: "AXSecureTextField", label: "Szukaj") }
                for value in [SectionWindow.Section.Value.text("coś"), .cut, .unreadable] {
                    for label in ["", "Notka", "Szukaj 2", "Search or type"] {
                        check(.unclearValue, operation, "\(value) in “\(label)” in \(parent)") { $0.add("x", "AXTextField", in: parent, label: label, value: value) }
                    }
                    check(.ambiguousSection, operation, "a search for a recipient") { $0.add("x", "AXTextField", in: parent, subrole: "AXSearchField", label: "Odbiorca", value: value) }
                    for label in ["Szukaj", "Szukaj…", "Search"] {
                        check(nil, operation, "\(value) in \(label)") { $0.add("x", "AXTextField", in: parent, label: label, value: value) }
                    }
                    check(nil, operation, "\(value) in a search field") { $0.add("x", "AXTextField", in: parent, subrole: "AXSearchField", value: value) }
                }
                check(.unclearValue, operation, "a cut text") { $0.add("x", "AXStaticText", in: parent, value: .cut) }
                check(.unclearValue, operation, "an unreadable group") { $0.add("x", "AXGroup", in: parent, value: .unreadable) }
                check(.unclearValue, operation, "a ticked box") { $0.add("x", "AXCheckBox", in: parent, label: "Kopia", value: .text("1")) }
                check(nil, operation, "an empty field") { $0.add("x", "AXTextField", in: parent, label: "Notka", value: .text("")) }
                check(nil, operation, "another button") { $0.add("x", "AXButton", in: parent, label: "Usuń") }
                check(nil, operation, "a harmless text") { $0.add("x", "AXStaticText", in: parent, value: .text("Dzisiaj, 12 rozmów")) }
            }
            check(.warning, operation, "deeper beside it") {
                $0.add("group", "AXGroup", in: "page")
                $0.add("x", "AXStaticText", in: "group", value: .text("Nie można cofnąć"))
            }
            check(.ambiguousSection, operation, "a price in the name of the page") { $0.elements["page"]?.label = "Razem 49 zł" }
            // The title of another operation isn't the one that was asked about.
            check(operation == .delete ? nil : .ambiguousPart, operation, "the page and the window have one title") {
                $0.elements["page"]?.label = "Usuń projekt"
                $0.elements["window"]?.label = "Usuń projekt - Test"
            }
            check(.unclearValue, operation, "the history itself") { $0.elements["history"]?.value = .cut }
        }
    }
}
