import ApplicationServices
import GlideCore
import XCTest
@testable import Glide

/// Preview 11, ticket 03: the app's own reads of the focused field and of what Return would press, on the one limit of a bounded
/// attempt. The tree is made up. The handles are of processes that don't exist, and nothing is asked of any app.
final class SectionBudgetReadTests: XCTestCase {
    private final class Tree {
        static let app: pid_t = 900_001, field: pid_t = 900_002, window: pid_t = 900_003
        var attributes: [pid_t: [String: AnyObject]] = [:]
        var children: [pid_t: [pid_t]] = [:]
        /// Every element in the order it was asked, the repeated ones too.
        var asked: [pid_t] = []
        var nanoseconds: UInt64 = 0
        var cost: UInt64 = 0
        private var next: pid_t = 900_100

        static func handle(_ id: pid_t) -> AXUIElement { AXUIElementCreateApplication(id) }
        static func id(_ element: AXUIElement) -> pid_t {
            var id: pid_t = 0
            AXUIElementGetPid(element, &id)
            return id
        }

        /// A one-line message field in a window with a default button.
        init(button: String) {
            attributes[Self.app] = [kAXFocusedUIElementAttribute: Self.handle(Self.field)]
            attributes[Self.window] = [kAXRoleAttribute: "AXWindow" as NSString, kAXTitleAttribute: "Okno" as NSString]
            attributes[Self.field] = [kAXRoleAttribute: "AXTextField" as NSString, kAXDescriptionAttribute: "Message composer" as NSString,
                                      kAXEnabledAttribute: kCFBooleanTrue, kAXTopLevelUIElementAttribute: Self.handle(Self.window),
                                      kAXParentAttribute: Self.handle(Self.window)]
            children[Self.window] = [Self.field]
            setDefaultButton(add("AXButton", button, in: Self.window))
        }

        func setDefaultButton(_ id: pid_t) { attributes[Self.window]?[kAXDefaultButtonAttribute] = Self.handle(id) }

        @discardableResult
        func add(_ role: String, _ title: String = "", in parent: pid_t) -> pid_t {
            next += 1
            attributes[next] = [kAXRoleAttribute: role as NSString, kAXTitleAttribute: title as NSString, kAXParentAttribute: Self.handle(parent)]
            children[parent, default: []].append(next)
            return next
        }

        private func ask(_ element: AXUIElement) -> pid_t {
            let id = Self.id(element)
            asked.append(id)
            nanoseconds += cost
            return id
        }

        private func value(_ id: pid_t, _ attribute: String) -> AnyObject? {
            attribute == kAXChildrenAttribute ? children[id, default: []].map(Self.handle) as NSArray : attributes[id]?[attribute]
        }

        var reader: ActuationAX.FieldReader {
            var reader = ActuationAX.FieldReader(values: { element, names in
                let id = self.ask(element)
                return (.success, names.map { self.value(id, $0) ?? kCFNull })
            }, value: { element, name in
                let value = self.value(self.ask(element), name)
                return (value == nil ? .noValue : .success, value)
            })
            reader.children = { element, limit in Array(self.children[self.ask(element), default: []].prefix(limit)).map(Self.handle) }
            reader.focusedApp = { _ in Self.handle(Self.app) }
            return reader
        }

        func budget(elements: Int = 120) -> SectionRead.Budget { .init(limits: .init(elements: elements), now: { self.nanoseconds }) }

        func target(within budget: SectionRead.Budget?) -> LiveKeyCheck.Target? {
            ActuationAX.readKeyTarget(.init(frontmostPID: Self.app, ownPID: 1), key: "return", within: budget, using: reader)
        }

        func field(within budget: SectionRead.Budget) -> (field: ActuationAX.FocusedField, kind: ReturnField?)? {
            ActuationAX.readSectionField(.init(frontmostPID: Self.app, ownPID: 1), bundleID: "com.t3tools.t3code", within: budget) { _ in self.reader }
        }
    }

    /// The counted visits are the different elements that were really asked, and one element less isn't enough.
    private func assertNeeds(_ count: Int, _ name: String, tree: () -> Tree, read: (Tree, SectionRead.Budget) -> Bool,
                             file: StaticString = #filePath, line: UInt = #line) {
        let enough = tree(), budget = enough.budget(elements: count)
        XCTAssertTrue(read(enough, budget), name, file: file, line: line)
        XCTAssertEqual(Set(enough.asked).count, count, name, file: file, line: line)
        XCTAssertEqual(budget.visits, count, name, file: file, line: line)
        XCTAssertFalse(budget.isSpent, name, file: file, line: line)

        let short = tree(), less = short.budget(elements: count - 1)
        XCTAssertFalse(read(short, less), "\(name): one element too many", file: file, line: line)
        XCTAssertEqual(Set(short.asked).count, count - 1, "\(name): nothing is asked past the limit", file: file, line: line)
        XCTAssertTrue(less.isSpent, name, file: file, line: line)
    }

    func testEveryElementOfTheLookAtWhatReturnPressesCounts() {
        // The app, the field, the window and the button.
        assertNeeds(4, "Send", tree: { Tree(button: "Wyślij") }, read: { $0.target(within: $1)?.defaultButton?.label == "Wyślij" })
        // A sheet may be anywhere among the children of the window.
        assertNeeds(24, "children", tree: {
            let tree = Tree(button: "Wyślij")
            for _ in 0..<20 { tree.add("AXGroup", in: Tree.window) }
            return tree
        }, read: { $0.target(within: $1) != nil })
        // "OK" may accept a warning, so 60 elements of the window are read for its text: itself, its three children, 56 more.
        func texts() -> Tree {
            let tree = Tree(button: "OK")
            let group = tree.add("AXGroup", in: Tree.window)
            for _ in 0..<200 { tree.add("AXGroup", in: group) }
            return tree
        }
        assertNeeds(61, "texts", tree: texts, read: { $0.target(within: $1)?.containerText == "Okno" })
        // The way up from a field in a web dialog, and the text of that dialog.
        assertNeeds(7, "dialog", tree: {
            let tree = Tree(button: "OK")
            let page = tree.add("AXWebArea", in: Tree.window), dialog = tree.add("AXGroup", in: page)
            tree.attributes[dialog]?[kAXSubroleAttribute] = "AXApplicationDialog" as NSString
            let text = tree.add("AXStaticText", in: dialog)
            tree.attributes[text]?[kAXValueAttribute] = "Usuń na zawsze. Tego nie można cofnąć." as NSString
            tree.attributes[Tree.field]?[kAXParentAttribute] = Tree.handle(dialog)
            return tree
        }, read: { ($0.target(within: $1)?.containerText).map { $0.contains("Tego nie można cofnąć") } ?? false })
    }

    func testEveryElementOfTheLookAtTheFieldCounts() {
        assertNeeds(2, "the app and the field", tree: { Tree(button: "Wyślij") }, read: { $0.field(within: $1)?.kind == .chat })
        assertNeeds(3, "and its label", tree: {
            let tree = Tree(button: "Wyślij")
            let label = tree.add("AXStaticText", "Do zespołu", in: Tree.window)
            tree.attributes[Tree.field]?[kAXTitleUIElementAttribute] = Tree.handle(label)
            return tree
        }, read: { $0.field(within: $1)?.kind == .chat })
    }

    func testTheLooksShareOneTimeLimitAndHaveNoOther() {
        for isField in [false, true] {
            func read(_ tree: Tree, _ budget: SectionRead.Budget) -> Bool {
                isField ? tree.field(within: budget) != nil : tree.target(within: budget) != nil
            }
            let free = Tree(button: "OK")
            XCTAssertTrue(read(free, free.budget()))
            let reads = UInt64(free.asked.count)

            let inTime = Tree(button: "OK"), budget = inTime.budget()
            inTime.nanoseconds = 599_999_999 - reads // what came before in the same attempt
            inTime.cost = 1
            XCTAssertTrue(read(inTime, budget))

            let late = Tree(button: "OK"), spent = late.budget()
            late.nanoseconds = 600_000_000 - reads
            late.cost = 1
            XCTAssertFalse(read(late, spent), "the last read ends at 600 ms")

            let over = Tree(button: "OK"), gone = over.budget()
            over.nanoseconds = 600_000_000
            XCTAssertFalse(read(over, gone))
            XCTAssertEqual(over.asked, [], "nothing is asked after the limit")
        }
    }

    /// The section, both looks at the field and the default button, with the app's own reads, on one budget.
    func testTheSectionAndAllLooksTogetherStopAt120Elements() throws {
        func attempt(extra: Int) -> (isRead: Bool, visits: Int, asked: Int) {
            let tree = Tree(button: "OK"), budget = tree.budget()
            let group = tree.add("AXGroup", in: Tree.window)
            for _ in 0..<200 { tree.add("AXGroup", in: group) }
            var asked = 0
            func look(_ read: () -> Bool) -> Bool {
                tree.asked = []
                defer { asked += Set(tree.asked).count }
                return read()
            }
            var section: [String: SectionRead.Element<String>] = [
                "window": .init(identity: "w", role: "AXWindow", label: "Okno", frame: CGRect(x: 0, y: 0, width: 900, height: 700), children: ["form"]),
                "form": .init(identity: "s", role: "AXGroup", parent: "window", children: ["name", "field", "files"], isSection: true),
                "name": .init(identity: "n", role: "AXHeading", parent: "form", part: (.conversation, .text("Plan", identity: "thread-1"))),
                "field": .init(identity: "f", role: "AXTextField", frame: CGRect(x: 100, y: 600, width: 600, height: 60), parent: "form",
                               part: (.message, .text("Cześć"))),
                "files": .init(identity: "l", role: "AXList", parent: "form", part: (.attachments, .list([]))),
            ]
            section["window"]?.isModal = false
            for index in 0..<extra {
                section["extra-\(index)"] = .init(identity: "e\(index)", role: "AXGroup", parent: "form")
                section["form"]?.children.append("extra-\(index)")
            }
            guard look({ tree.field(within: budget)?.kind == .chat }) else { return (false, budget.visits, asked) }
            let contents = SectionRead.run(surface: .chat, field: "field", screens: [CGRect(x: 0, y: 0, width: 1280, height: 800)], within: budget,
                                           read: { asked += 1; return section[$0] }, otherTops: { [] }, topmost: { _ in "field" })
            guard case .success = contents, look({ tree.field(within: budget) != nil }), look({ tree.target(within: budget) != nil })
            else { return (false, budget.visits, asked) }
            return (!budget.isSpent, budget.visits, asked)
        }
        // 2 + 2 for the field, 61 for the button and its window, 5 of the section.
        let full = attempt(extra: 50)
        XCTAssertTrue(full.isRead)
        XCTAssertEqual(full.visits, 120)
        XCTAssertEqual(full.asked, 120)
        let over = attempt(extra: 51)
        XCTAssertFalse(over.isRead)
        XCTAssertEqual(over.asked, 120)
    }

    func testTwoDefaultButtonsOfTheSameNameAreNotTheSame() throws {
        for isBounded in [true, false] {
            let tree = Tree(button: "Wyślij")
            func target() throws -> LiveKeyCheck.Target { try XCTUnwrap(tree.target(within: isBounded ? tree.budget() : nil)) }
            let first = try target()
            XCTAssertTrue(try target().isSame(as: first))
            tree.setDefaultButton(tree.add("AXButton", "Wyślij", in: Tree.window))
            let other = try target()
            XCTAssertEqual(other.defaultButton, first.defaultButton, "nothing but the element differs")
            XCTAssertFalse(other.isSame(as: first))
        }
    }

    func testOutsideASectionTheReadHasNoLimitOfElements() {
        let tree = Tree(button: "Wyślij")
        for _ in 0..<118 { tree.add("AXGroup", in: Tree.window) }
        XCTAssertNotNil(tree.target(within: nil), "120 children, as before")
        XCTAssertNil(tree.target(within: tree.budget()))
    }
}
