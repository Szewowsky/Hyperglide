import Foundation

/// The bounded read behind a question about Send, Delete or Buy in a window that is too big to be read whole (Preview 11, §2).
/// It reads the one form or section around the button to its end and shows its exact effect, or refuses. In any doubt it refuses,
/// and a refusal never becomes a question. `SectionRead` does the same for a Return.
///
/// It has no access to the screen: a reader describes the elements. The app has no such reader yet
/// (`ActuationConsentEnvironment.readOperationSection`), so there a window that can't be read whole still stops the action.
public enum OperationSection {
    /// The same as for `SectionRead`: 600 ms and 120 different elements.
    public typealias Limits = WindowReadProbe.Limits

    public static let operations: Set<ConsentOperation> = [.send, .delete, .pay]

    /// One limit for one attempt: the window's and the button's identity, the section, what is around it, the layers and the top.
    /// The executor starts it before the reader gets to look for the button. Nothing sets it back.
    public final class Budget {
        private let limits = Limits()
        private let now: () -> UInt64
        private let start: UInt64
        fileprivate let id = UUID()
        /// Every element that was asked, the one that failed included.
        public private(set) var visits = 0

        public init(now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
            self.now = now
            start = now()
        }

        public var isSpent: Bool { now() - start >= limits.nanoseconds }

        fileprivate func checkTime() throws {
            if isSpent { throw Refusal.timeLimit }
        }

        /// For what the reader itself has to ask before the read, such as what is under the point.
        public func countVisit() throws {
            try checkTime()
            guard visits < limits.elements else { throw Refusal.elementLimit }
            visits += 1
        }
    }

    /// What an element says about the operation. Only the reader can know it. A field it doesn't know is never guessed to be one.
    public enum Part: String, Sendable, CaseIterable {
        case recipient, subject, content
        /// The list of attachments, there also when it is empty, and one attachment, directly in it.
        case attachments, attachment
        /// What is deleted, and how much of it or how finally.
        case object, extent
        case amount
        /// Only when the amount itself doesn't say it.
        case currency
    }

    public enum Value: Equatable, Sendable {
        /// The element has none.
        case none
        case text(String)
        /// There is more of it than the app told.
        case cut
        case unreadable
    }

    public enum Expansion: Sendable { case fixed, expanded, collapsed, unknown }

    public struct Element<Node> {
        /// Opaque, and the same for the same element at the next read. The window, the section, the button and every attachment
        /// need one.
        public var identity: String
        public var role: String
        public var subrole: String?
        /// The title of a window, the label of a field or a button, the text of a static text.
        public var label: String
        public var value: Value
        public var isEnabled: Bool
        /// A plain AXWindow may still be modal. Its reader must supply an answer.
        public var isModal: Bool?
        public var expansion: Expansion
        public var parent: Node?
        public var children: [Node]
        public var listsAllChildren: Bool
        /// The form or section of one operation.
        public var isSection: Bool
        /// Earlier messages or a long list beside the section. What they say is not judged.
        public var isHistory: Bool
        /// For a history: whether the app itself says, in one answer, that no layer is in it. Then it stays closed. With nil it is
        /// searched to its end on the same budget. A reader that would have to go through the elements to know gives nil.
        public var historyHasLayers: Bool?
        public var part: Part?
        /// For recipients, objects and attachments the reader must distinguish complete names from a summary.
        public var namesAreComplete = false
        /// Only for the section: the reader made sure, from the app's own list and not from the texts it saw, that every recipient,
        /// object and attachment of the operation is an element with its part. Complete names of some don't say that they are all.
        public var listsEveryTarget = false

        public init(identity: String = "", role: String, subrole: String? = nil, label: String = "", value: Value = .none,
                    isEnabled: Bool = true, parent: Node? = nil, children: [Node] = [], listsAllChildren: Bool = true,
                    isSection: Bool = false, isHistory: Bool = false, historyHasLayers: Bool? = nil, part: Part? = nil,
                    isModal: Bool? = nil, expansion: Expansion = .unknown) {
            self.identity = identity
            self.role = role
            self.subrole = subrole
            self.label = label
            self.value = value
            self.isEnabled = isEnabled
            self.isModal = isModal
            self.expansion = expansion
            self.parent = parent
            self.children = children
            self.listsAllChildren = listsAllChildren
            self.isSection = isSection
            self.isHistory = isHistory
            self.historyHasLayers = historyHasLayers
            self.part = part
        }
    }

    /// How the elements of a window are read. Every nil means that there was no sure answer, and stops the read.
    public struct Source<Node: Hashable> {
        var button: Node
        var pid: Int32
        var read: (Node) -> Element<Node>?
        var otherTops: () -> [Node]?
        var topmost: () -> Node?

        /// - Parameters:
        ///   - button: What the click presses.
        ///   - pid: The process the button belongs to.
        ///   - otherTops: What the app has open outside the tree of this window: its menus, popovers and other windows, as it lists
        ///     them, not judged. Each is then asked like any other element. Layers in the window itself are found by the read.
        ///   - topmost: The topmost element where the click will land.
        public init(button: Node, pid: Int32, read: @escaping (Node) -> Element<Node>?, otherTops: @escaping () -> [Node]?,
                    topmost: @escaping () -> Node?) {
            self.button = button
            self.pid = pid
            self.read = read
            self.otherTops = otherTops
            self.topmost = topmost
        }
    }

    /// Why there is nothing to ask about. Fixed words only.
    public enum Refusal: String, Error, Sendable, CaseIterable {
        case timeLimit, elementLimit
        /// An element gave no answer, or its place in the tree isn't clear.
        case elementError
        case cutContainer
        case noSection
        /// Another section is in this one or around it, or a value stands beside it: whose it is can't be told.
        case ambiguousSection
        /// The button doesn't do what the question would be about, or is disabled.
        case otherButton
        /// A password, a code or a secret.
        case protectedField
        /// An alert or a text that warns of something the question wouldn't say.
        case warning
        case layer
        case unknownLayers
        case covered
        case unknownTop
        /// A value is cut, unreadable, in a field nobody knows, or has hidden characters.
        case unclearValue
        /// "+3", a collapsed list, a button with a number: there is more than the section lists.
        case hiddenMore
        /// The window, the section, the button or an attachment can't be told from another of the same name.
        case unknownIdentity
        case missingPart
        case ambiguousPart
    }

    /// A section that was read to its end, with nothing above it and all that its operation needs. Only `read` makes one.
    public struct Reading: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate struct Shown: Sendable {
            var kind: ConsentFieldKind
            var label: String
            var text: String
            /// A heading that only says "Contents". Of what is another matter, and it is told.
            var isPlainHeading = false
        }

        public let operation: ConsentOperation
        public let button: String
        public let pid: Int32
        /// The attachments could be read and there are none.
        public let hasNoAttachments: Bool
        fileprivate let shown: [Shown]
        /// Everything the section says, to notice any change. Only a salted digest of it is kept.
        fileprivate let transcript: String
        fileprivate let windowTitle: String
        fileprivate let windowIdentity: String
        fileprivate let buttonRole: String
        fileprivate let buttonIdentity: String
        fileprivate let budget: UUID

        public var description: String { "OperationSection.Reading(operation: \(operation.rawValue), values: \(shown.count))" }
        public var debugDescription: String { description }
    }

    public static func read<Node: Hashable>(_ operation: ConsentOperation, from source: Source<Node>, within budget: Budget) -> Result<Reading, Refusal> {
        var walk = Walk(operation: operation, source: source, budget: budget)
        do { return .success(try walk.run()) } catch { return .failure(error as? Refusal ?? .elementError) }
    }

    /// The question about the section alone. Nil when the reading was made on another budget than the one of this attempt, or the
    /// budget is spent by now.
    public static func snapshot(of reading: Reading, within budget: Budget, app: (pid: Int32, name: String, bundleID: String?),
                                operationDetail: String? = nil, rawOperationPayload: String, elementID: Int? = nil,
                                salt: Data) -> ConsentSnapshot? {
        guard reading.budget == budget.id, reading.pid == app.pid, !budget.isSpent else { return nil }
        let snapshot = ConsentSnapshot(
            operation: reading.operation,
            operationDetail: operationDetail,
            rawOperationPayload: rawOperationPayload + "|section|" + reading.transcript,
            target: ConsentTargetIdentity(
                appName: app.name, bundleID: app.bundleID, pid: app.pid, windowTitle: reading.windowTitle,
                windowIdentity: reading.windowIdentity, elementRole: reading.buttonRole, elementID: elementID,
                elementLabel: reading.button, elementIdentityKey: reading.buttonIdentity
            ),
            fields: reading.shown.map {
                .make(kind: $0.kind, label: $0.label, rawValue: $0.text, isSensitive: false, isReadable: true, salt: salt)
            },
            salt: salt,
            notes: reading.hasNoAttachments ? [L10n.tr("risk.consent.note.no_attachments")] : [],
            coversOnlySection: true
        )
        return budget.isSpent ? nil : snapshot
    }

    // MARK: - Reading

    private static let fieldRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSecureTextField", "AXSearchField", "AXComboBox", "AXPopUpButton",
        "AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle", "AXDateField", "AXSlider", "AXIncrementor", "AXStepper",
    ]
    private static let switchRoles: Set<String> = ["AXSwitch", "AXToggle"]

    /// Fields that may stay empty and say so.
    private static let textFieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]

    private static func isField<Node>(_ element: Element<Node>) -> Bool { fieldRoles.contains(element.role) || hasState(element) }

    private static func isSwitch<Node>(_ element: Element<Node>) -> Bool {
        switchRoles.contains(element.role) || element.subrole.map(switchRoles.contains) == true
    }

    /// A box, a choice or a switch. Its value is no text.
    private static func hasState<Node>(_ element: Element<Node>) -> Bool {
        isSwitch(element) || element.role == "AXCheckBox" || element.role == "AXRadioButton"
    }

    /// The tab of a window. A radio button without this subrole is a choice, which may change the operation.
    private static func isTab<Node>(_ element: Element<Node>) -> Bool { element.role == "AXRadioButton" && element.subrole == "AXTabButton" }

    /// The state in the words of the question, nil when it isn't known.
    private static func state<Node>(of element: Element<Node>) -> String? {
        guard hasState(element), case let .text(value) = element.value else { return nil }
        switch (value, isSwitch(element)) {
        case ("1", true): return L10n.tr("risk.consent.state.on")
        case ("0", true): return L10n.tr("risk.consent.state.off")
        case ("1", false): return L10n.tr("risk.consent.state.selected")
        case ("0", false): return L10n.tr("risk.consent.state.not_selected")
        case ("2", false): return L10n.tr("risk.consent.state.partly_selected")
        default: return nil
        }
    }

    /// Only a field for text may be empty. Anything that is chosen or set has a value, also when the app doesn't tell it.
    private static func hasUnknownState<Node>(_ element: Element<Node>) -> Bool {
        if hasState(element) { return state(of: element) == nil }
        if element.role == "AXComboBox" { return element.part == nil && element.value == .none }
        guard fieldRoles.contains(element.role), !textFieldRoles.contains(element.role), element.role != "AXSecureTextField" else { return false }
        return text(of: element).isBlank
    }

    /// An element of the section and where it stands.
    private struct Placed<Node> {
        var node: Node
        var element: Element<Node>
        var parent: Element<Node>?
        var isInButton: Bool
    }

    private struct Walk<Node: Hashable> {
        let operation: ConsentOperation
        let source: Source<Node>
        let budget: Budget
        var known: [Node: Element<Node>] = [:]
        /// Where the tree was read, to notice an element that stands in two places.
        var placed: Set<Node> = []
        var nearby: [Reading.Shown] = []
        /// Titles and texts beside the section, those included that are not told again next to the title of the window.
        var headings: [String] = []

        init(operation: ConsentOperation, source: Source<Node>, budget: Budget) {
            self.operation = operation
            self.source = source
            self.budget = budget
        }

        /// An element counts once, however many times the way leads through it. No element may be a layer: the button isn't in
        /// one, and nothing may be above it.
        mutating func ask(_ node: Node) throws -> Element<Node> {
            try budget.checkTime()
            if let element = known[node] { return element }
            try budget.countVisit()
            let answer = source.read(node)
            try budget.checkTime()
            guard let answer, !answer.role.isEmpty else { throw Refusal.elementError }
            known[node] = answer
            if ElementLayers.layer(role: answer.role, subrole: answer.subrole) != nil { throw Refusal.layer }
            if answer.isModal == true { throw Refusal.layer }
            if answer.role == "AXWindow", answer.isModal == nil { throw Refusal.unknownLayers }
            if answer.subrole == "AXApplicationAlert" { throw Refusal.warning }
            return answer
        }

        mutating func run() throws -> Reading {
            guard operations.contains(operation) else { throw Refusal.otherButton }
            let (chain, index) = try climb()
            let section = try readSection(chain[index])
            try readSurroundings(chain: chain, section: index)
            guard let tops = source.otherTops() else { throw Refusal.unknownLayers }
            try budget.checkTime()
            for top in tops {
                guard try ask(top).isModal == false else { throw Refusal.unknownLayers }
            }
            try checkTop()
            let reading = try reading(of: section, window: ask(chain[chain.count - 1]))
            try budget.checkTime()
            return reading
        }

        /// The way from the button to the window, and where in it the section is.
        mutating func climb() throws -> (chain: [Node], section: Int) {
            var chain: [Node] = [], sections: [Int] = [], current = source.button
            while true {
                guard !chain.contains(current) else { throw Refusal.elementError }
                let element = try ask(current)
                if element.isSection { sections.append(chain.count) }
                if let below = chain.last, !element.children.contains(below) {
                    throw element.listsAllChildren ? Refusal.elementError : .cutContainer
                }
                chain.append(current)
                if element.role == "AXWindow" { break }
                guard let parent = element.parent else { throw Refusal.elementError }
                current = parent
            }
            guard let section = sections.first, section > 0 else { throw Refusal.noSection }
            // An outer form may add a recipient or a price that this one doesn't show.
            guard sections.count == 1 else { throw Refusal.ambiguousSection }
            return (chain, section)
        }

        /// Every element of the section, in the order the app lists them.
        mutating func readSection(_ section: Node) throws -> [Placed<Node>] {
            var found: [Placed<Node>] = []
            var queue = [(section, Optional<Node>.none, false)], head = 0
            placed.insert(section)
            while head < queue.count {
                let (node, parent, parentIsInButton) = queue[head]
                head += 1
                let element = try ask(node)
                if let parent {
                    guard element.parent == parent else { throw Refusal.elementError }
                    guard !element.isSection else { throw Refusal.ambiguousSection }
                }
                if OperationSection.isField(element) || element.subrole == "AXSecureTextField" { try checkIsNoSecret(element) }
                guard element.value != .cut, element.value != .unreadable, !OperationSection.hasUnknownState(element) else { throw Refusal.unclearValue }
                guard element.expansion == .fixed || element.expansion == .expanded else { throw Refusal.hiddenMore }
                guard element.listsAllChildren else { throw Refusal.cutContainer }
                guard parent != nil || element.listsEveryTarget else { throw Refusal.hiddenMore }
                if let part = element.part, [.recipient, .object, .attachments, .attachment].contains(part),
                   !element.namesAreComplete { throw Refusal.hiddenMore }
                let isInButton = parentIsInButton || node == source.button
                found.append(.init(node: node, element: element, parent: parent.flatMap { known[$0] }, isInButton: isInButton))
                for child in element.children {
                    guard placed.insert(child).inserted else { throw Refusal.elementError }
                    queue.append((child, node, isInButton))
                }
            }
            return found
        }

        /// The elements above the section and all that is beside them, to the end, because a dialog may be anywhere in it. Only a
        /// history that surely has no layer stays closed.
        mutating func readSurroundings(chain: [Node], section: Int) throws {
            let title = try ask(chain[chain.count - 1]).label
            // The question shows only the beginning of a long title, and a text that repeats the title is not told again below.
            if chain.count > section + 1, ObservationFormatter.clean(title, max: .max) != ObservationFormatter.clean(title, max: 80) {
                try checkIsWhole(title, isName: false)
                nearby.append(.init(kind: .other, label: L10n.tr("risk.consent.label.nearby"), text: title))
            }
            for index in chain.indices.dropFirst(section + 1) {
                let container = try ask(chain[index])
                try checkNeighbour(container, title: title)
                guard container.listsAllChildren else { throw Refusal.cutContainer }
                guard placed.insert(chain[index]).inserted else { throw Refusal.elementError }
                for child in container.children where child != chain[index - 1] { try readNeighbour(child, parent: chain[index], title: title) }
            }
        }

        mutating func readNeighbour(_ root: Node, parent: Node, title: String) throws {
            var queue = [(root, parent, false)], head = 0
            while head < queue.count {
                let (node, parent, isInHistory) = queue[head]
                head += 1
                guard placed.insert(node).inserted else { throw Refusal.elementError }
                let element = try ask(node)
                guard element.parent == parent else { throw Refusal.elementError }
                if !isInHistory { try checkNeighbour(element, title: title) }
                if element.isHistory, let hasLayers = element.historyHasLayers {
                    guard !hasLayers else { throw Refusal.layer }
                    continue
                }
                guard element.listsAllChildren else { throw Refusal.cutContainer }
                queue += element.children.map { ($0, node, isInHistory || element.isHistory) }
            }
        }

        /// A value of the operation beside its section means that the section isn't all of it. So may a field with something
        /// nobody knows. `title`: the window's title, which the question shows; a page may be called the same.
        mutating func checkNeighbour(_ element: Element<Node>, title: String) throws {
            guard element.part == nil else { throw Refusal.ambiguousSection }
            if !element.isHistory, element.expansion == .collapsed || element.expansion == .unknown { throw Refusal.hiddenMore }
            let isField = OperationSection.isField(element) || element.subrole == "AXSearchField" || element.subrole == "AXSecureTextField"
            let isTab = OperationSection.isTab(element)
            if isField {
                try checkIsNoSecret(element)
                if OperationSection.isSearch(element) { return }
                guard ConsentGuard.classifyField(label: element.label, role: element.role, subrole: element.subrole).kind == .other
                else { throw Refusal.ambiguousSection }
            }
            guard element.value != .cut, element.value != .unreadable else { throw Refusal.unclearValue }
            if element.isHistory, element.historyHasLayers == false, element.value == .none { return }
            guard !OperationSection.hasUnknownState(element), !isTab || !element.label.isBlank else { throw Refusal.unclearValue }
            if isField, !isTab, case let .text(text) = element.value, !text.isBlank { throw Refusal.unclearValue }
            let isButton = RiskGate.committingRoles.contains(element.role)
            for raw in isTab ? [element.label] : OperationSection.texts(of: element) {
                // An invisible character must not hide an address.
                let text = ObservationFormatter.clean(raw, max: .max)
                let name = OperationSection.normalized(text)
                if neutralLabels.contains(name) { continue }
                guard isButton || !valueLabels.contains(name) else { throw Refusal.ambiguousSection }
                try checkSecret(text)
                if operation == .send, RiskGate.words(text).contains(where: attachmentWords.contains) || OperationSection.countsFiles(text) {
                    throw Refusal.ambiguousSection
                }
                guard ConsentGuard.extractStaticFields(from: [text], salt: Data()).isEmpty,
                      !OperationSection.speaksOfMore(text), !OperationSection.mayAffectOperation(text) else { throw Refusal.ambiguousSection }
                // "Delete" beside the section is another button, not a warning.
                let isTitle = raw == element.label && title.contains(raw) && isTitleOfAction(element)
                if !isTitle, raw != element.label || !isButton || !isPlainAction(element), RiskGate.warnsAnywhere(text) { throw Refusal.warning }
                // "Delete all" or "(3)" is one, but it may tell of more than the section names.
                guard !OperationSection.isBareCount(text), !OperationSection.addsTargets(text, to: operation, isBeside: true)
                else { throw Refusal.ambiguousSection }
                let isPlainHeading = headingRoles.contains(element.role) && contentsNames.contains(name)
                if !isButton, !isPlainHeading { headings.append(raw) }
                // Which tab is open belongs to the answer.
                let state = isTab ? OperationSection.state(of: element) : nil
                if state == nil, isTitle || raw == title { continue }
                try checkIsWhole(raw, isName: false)
                nearby.append(.init(kind: .other, label: L10n.tr("risk.consent.label.nearby"), text: state.map { "\(raw): \($0)" } ?? raw,
                                    isPlainHeading: isPlainHeading))
            }
        }

        /// The topmost element has to be the button or something in it.
        mutating func checkTop() throws {
            let top = source.topmost()
            try budget.checkTime()
            guard var current = top else { throw Refusal.unknownTop }
            var seen: Set<Node> = []
            while current != source.button {
                guard seen.insert(current).inserted else { throw Refusal.elementError }
                let element = try ask(current)
                guard element.role != "AXWindow", let parent = element.parent else { throw Refusal.covered }
                guard try ask(parent).children.contains(current) else { throw Refusal.elementError }
                current = parent
            }
        }

        func checkIsNoSecret(_ element: Element<Node>) throws {
            if ConsentGuard.isSensitiveField(role: element.role, subrole: element.subrole, labels: [element.label]) { throw Refusal.protectedField }
        }

        func checkSecret(_ text: String) throws {
            guard !ConsentGuard.hidesInput(text), !ConsentGuard.extractStaticFields(from: [text], salt: Data()).contains(where: \.isSensitive)
            else { throw Refusal.protectedField }
        }

        func isPlainAction(_ element: Element<Node>) -> Bool {
            RiskGate.isOrdinaryButton(role: element.role, label: element.label)
        }

        func isTitleOfAction(_ element: Element<Node>) -> Bool {
            let words = RiskGate.words(element.label)
            return words.count <= 4 && ["usun", "delete", "wyslij", "send", "kup", "buy"].contains(words.first ?? "")
                && !RiskGate.warnsAnywhere(words.dropFirst().joined(separator: " "))
        }

        // MARK: What the operation needs

        func reading(of section: [Placed<Node>], window: Element<Node>) throws -> Reading {
            guard let button = known[source.button], button.isEnabled,
                  let label = RiskGate.riskyLabel(UIElementInfo(id: 0, role: button.role, subrole: button.subrole, label: button.label, frame: .zero)),
                  RiskGate.classifyOperation(label: label) == operation else { throw Refusal.otherButton }

            func all(_ part: Part) -> [Element<Node>] { section.map(\.element).filter { $0.part == part } }
            func only(_ part: Part) throws -> Element<Node> {
                let found = all(part)
                guard let first = found.first else { throw Refusal.missingPart }
                guard found.count == 1 else { throw Refusal.ambiguousPart }
                guard !text(of: first).isBlank else { throw Refusal.missingPart }
                return first
            }

            var amount: (text: String, currency: String)?
            switch operation {
            case .send:
                guard all(.recipient).contains(where: { !text(of: $0).isBlank }) else { throw Refusal.missingPart }
                _ = try only(.content)
            case .delete:
                _ = try only(.object)
                _ = try only(.extent)
            default:
                _ = try only(.recipient)
                let currencies = all(.currency)
                guard currencies.count <= 1 else { throw Refusal.ambiguousPart }
                amount = try OperationSection.amount(text(of: only(.amount)), currency: currencies.first.map(text(of:)))
            }
            try checkAttachments(in: section, isNeeded: operation == .send)
            for identity in [window.identity, button.identity, section.first?.element.identity ?? ""] where identity.isBlank {
                throw Refusal.unknownIdentity
            }

            var shown: [Reading.Shown] = []
            let object = operation == .delete ? try only(.object) : nil
            let named = object.map { Named(text(of: $0), label: $0.label) }
            let action = operation == .delete ? nil
                : ActionName(operation, recipients: all(.recipient).map { text(of: $0) }, amount: amount?.text)
            for item in section { shown += try self.shown(item, button: button, amount: amount?.text, object: named, action: action) }
            if let named {
                let extent = try only(.extent), value = text(of: extent)
                guard named.isAll(of: value, as: .scope), extent.label.isBlank || extent.label == value
                        || valueLabels.contains(OperationSection.normalized(extent.label)) || named.isAll(of: extent.label, as: .scope)
                else { throw Refusal.hiddenMore }
                // A checked option or a neighbouring heading may contradict the declared scope.
                for field in shown + nearby where field.kind == .other && !field.isPlainHeading {
                    for text in [field.label, field.text] where OperationSection.has(scopeCue, text) {
                        guard named.isAll(of: text, as: .scope) || named.isAll(of: text, as: .button) else { throw Refusal.hiddenMore }
                    }
                }
            }
            // An app names its window after what is open in it: the note "Kup mleko" that is deleted, or the subject "Zamów catering".
            // Beside the section exactly that name, which the question shows, is no other operation. Whom or what it names is still judged.
            let names = (all(.object) + all(.subject)).map { OperationSection.titleParts(OperationSection.visible(text(of: $0))) }.filter { !$0.isEmpty }
            for (raw, isBeside) in headings.map({ ($0, true) }) + section.flatMap(titles(in:)).map({ ($0, false) }) {
                let text = OperationSection.visible(raw)
                var parts = OperationSection.titleParts(text)
                for name in names where isBeside {
                    if let start = parts.indices.first(where: { parts[$0...].starts(with: name) }) { parts.removeSubrange(start..<start + name.count) }
                }
                guard parts.allSatisfy({ [operation, .submit].contains(RiskGate.classifyOperation(label: $0)) }) else { throw Refusal.ambiguousPart }
                guard named?.agrees(with: text) != false else { throw Refusal.hiddenMore }
                guard action?.agrees(with: text) != false else { throw Refusal.ambiguousPart }
            }
            try checkNoNameFollowsALabel(section)
            if let currency = amount?.currency {
                for text in section.flatMap({ OperationSection.texts(of: $0.element) }) {
                    guard OperationSection.currencies(in: text).allSatisfy({ $0 == currency || $0 == "$" && dollarCodes.contains(currency) })
                    else { throw Refusal.ambiguousPart }
                }
            }
            return Reading(operation: operation, button: button.label, pid: source.pid,
                           hasNoAttachments: operation == .send && all(.attachment).isEmpty, shown: shown + nearby,
                           transcript: transcript(of: section.map(\.element)), windowTitle: window.label, windowIdentity: window.identity,
                           buttonRole: button.role, buttonIdentity: button.identity, budget: budget.id)
        }

        /// Texts of the section that may name the operation as a title does.
        func titles(in item: Placed<Node>) -> [String] {
            let element = item.element
            guard !item.isInButton, !RiskGate.committingRoles.contains(element.role) else { return [] }
            let isLabelOnly = element.part != nil || OperationSection.hasState(element)
            if element.part != nil, element.label == text(of: element) { return [] }
            return (isLabelOnly ? [element.label] : OperationSection.texts(of: element)).filter { !valueLabels.contains(OperationSection.normalized($0)) }
        }

        /// One list, each line of it an attachment that can be told from the others, and nothing that speaks of more of them.
        func checkAttachments(in section: [Placed<Node>], isNeeded: Bool) throws {
            let lists = section.map(\.element).filter { $0.part == .attachments }
            guard lists.count <= 1 else { throw Refusal.ambiguousPart }
            guard !isNeeded || lists.count == 1 else { throw Refusal.missingPart }
            var identities: Set<String> = []
            for item in section where item.element.part == .attachment || item.parent?.part == .attachments {
                // A line in the list that isn't known as an attachment may be one more.
                guard item.element.part == .attachment, item.parent?.part == .attachments else { throw Refusal.ambiguousPart }
                guard !text(of: item.element).isBlank else { throw Refusal.unclearValue }
                guard !item.element.identity.isBlank, identities.insert(item.element.identity).inserted else { throw Refusal.unknownIdentity }
            }
            // A collapsed list says "3 files" and lists none.
            for text in lists.flatMap(OperationSection.texts(of:)) {
                try checkIsWhole(text, isName: false)
                let numbers = text.split { !$0.isNumber }.map(String.init), words = RiskGate.words(text).joined(separator: " ")
                let isName = words.isEmpty || attachmentWords.contains(words), saysNone = noAttachments.contains(words)
                guard numbers.isEmpty || numbers == [String(identities.count)], isName || saysNone && identities.isEmpty
                else { throw Refusal.hiddenMore }
            }
            guard isNeeded else { return }
            // Some apps put a collapsed count in a heading next to the list or in place of a file.
            for item in section where item.element.part != .content && item.element.part != .subject && item.element.part != .attachments {
                for text in OperationSection.texts(of: item.element) {
                    // A count may be a separate node next to the heading, also a group or a picture. "2" may as well be two more people.
                    if item.element.part == nil, OperationSection.isBareCount(text) || identities.count != 1 && text.isOne,
                       !isState(text, of: item.element) { throw Refusal.hiddenMore }
                    // "3 zdjęcia" in place of a file or next to an empty list. Only the number of what is listed may stand there.
                    if OperationSection.countsFiles(text), item.element.part == .attachment || identities.isEmpty
                        || text.split(whereSeparator: { !$0.isNumber }).map(String.init) != [String(identities.count)] { throw Refusal.hiddenMore }
                    let words = RiskGate.words(text)
                    guard words.contains(where: attachmentWords.contains) else { continue }
                    if identities.isEmpty, !attachmentWords.contains(words.joined(separator: " ")),
                       !noAttachments.contains(words.joined(separator: " ")) { throw Refusal.hiddenMore }
                    let numbers = text.split { !$0.isNumber }.map(String.init)
                    if !numbers.isEmpty, numbers != [String(identities.count)] || item.element.part == .attachment { throw Refusal.hiddenMore }
                    if noAttachments.contains(words.joined(separator: " ")), !identities.isEmpty { throw Refusal.hiddenMore }
                    if RiskGate.committingRoles.contains(item.element.role), item.element.expansion != .expanded { throw Refusal.hiddenMore }
                }
            }
        }

        /// "UDW" and then "Ewa", with no part: a recipient or an object the reader doesn't know as one. Alone the label isn't told, so
        /// the question would say "Ewa" and not what about her. In the order of the tree, over what says nothing.
        func checkNoNameFollowsALabel(_ section: [Placed<Node>]) throws {
            let items = Dictionary(section.map { ($0.node, $0) }, uniquingKeysWith: { first, _ in first })
            let labels = operation == .delete ? objectLabels : operation == .send ? recipientLabels.union(attachmentWords) : recipientLabels
            var waits = false, stack = section.prefix(1).map(\.node)
            while let node = stack.popLast() {
                guard let item = items[node] else { throw Refusal.elementError }
                let element = item.element
                stack += element.children.reversed()
                if item.isInButton || element.part != nil && !text(of: element).isBlank {
                    waits = false
                    continue
                }
                // An empty field takes the place of the name, unless it is itself called "UDW".
                let isEmptyField = OperationSection.isField(element) && text(of: element).isBlank
                for text in OperationSection.texts(of: element) {
                    let name = OperationSection.normalized(text)
                    if labels.contains(name) {
                        waits = true
                    } else if isEmptyField || valueLabels.contains(name) {
                        waits = false
                    } else if waits, !neutralLabels.contains(name) {
                        throw Refusal.hiddenMore
                    }
                }
            }
        }

        /// Checkboxes and the like use numbers for their own state.
        func isState(_ text: String, of element: Element<Node>) -> Bool { OperationSection.isField(element) && text != element.label }

        /// What the question says about one element. Every text that isn't a known label is told, or stops.
        func shown(_ item: Placed<Node>, button: Element<Node>, amount: String?, object: Named?, action: ActionName?) throws -> [Reading.Shown] {
            let element = item.element, value = text(of: element)
            // An embedded object can stand for text the reader did not obtain.
            guard !value.unicodeScalars.contains("\u{FFFC}"), !element.label.unicodeScalars.contains("\u{FFFC}") else { throw Refusal.unclearValue }
            // A recipient drawn as a picture or left without a text would not be in the question. Only a field may be empty.
            if element.part == .recipient, value.isBlank || valueLabels.contains(OperationSection.normalized(value)) {
                guard value.isBlank, textFieldRoles.contains(element.role), element.children.allSatisfy({ known[$0]?.part == .recipient })
                else { throw Refusal.missingPart }
            }
            // The question would tell it as a text of the button.
            if item.isInButton, let part = element.part, [.recipient, .object, .extent].contains(part) { throw Refusal.ambiguousPart }
            if item.isInButton { return try shownInButton(item, button: button, amount: amount, object: object, action: action) }
            if element.part == .attachments { return [] }
            let isField = OperationSection.isField(element)
            var shown: [Reading.Shown] = []
            /// The label of a value: a known one, or a text like any other.
            func label() throws -> String {
                let label = element.label
                guard !label.isBlank, !valueLabels.contains(OperationSection.normalized(label)) else {
                    try checkIsWhole(label, isName: false)
                    return label
                }
                try checkText(label)
                // The question cuts a longer one.
                guard ObservationFormatter.clean(label, max: .max).count <= 60 else { throw Refusal.unclearValue }
                return label
            }
            if let part = element.part {
                let isLabel = !element.label.isBlank && element.label != value
                if part == .content {
                    guard !ConsentGuard.sanitizeDisplay(value, preserveNewlines: true).removedHidden else { throw Refusal.unclearValue }
                } else if !value.isBlank {
                    try checkIsWhole(value, isName: part != .subject)
                    if [.recipient, .object, .attachment].contains(part), OperationSection.speaksOfMore(value) { throw Refusal.hiddenMore }
                    // "Anna i dwie osoby" or "3 zdjęcia" can be read whole and still doesn't say who or what. Neither may the label.
                    let all = OperationSection.texts(of: element)
                    if part == .recipient, all.contains(where: OperationSection.countsRecipients) { throw Refusal.hiddenMore }
                    if part == .recipient || part == .object, all.contains(where: OperationSection.isUnnamedGroup) { throw Refusal.hiddenMore }
                    if part == .object || part == .attachment, all.contains(where: OperationSection.countsItems) { throw Refusal.hiddenMore }
                    if [.recipient, .object, .attachment].contains(part), OperationSection.isNoName(value, of: part) { throw Refusal.hiddenMore }
                }
                if let kind = part.kind, !value.isBlank {
                    // "Odbiorca (UDW)" is another recipient than "Odbiorca (Do)". The other parts are there only once.
                    shown.append(.init(kind: kind, label: part == .recipient && isLabel ? try label() : "",
                                       text: part == .amount ? amount ?? value : value))
                    if part == .recipient { return shown }
                }
                // Only a payment tells it with the amount.
                if part == .currency, operation != .pay, !value.isBlank {
                    try checkText(value)
                    shown.append(.init(kind: .other, label: "", text: value))
                }
                if isLabel, !valueLabels.contains(OperationSection.normalized(element.label)) {
                    shown.append(.init(kind: .other, label: "", text: try label()))
                }
                return shown
            }
            if isField, !value.isBlank {
                // A recipient or a price the reader doesn't know as one would be missing from the question.
                guard !element.label.isBlank else { throw Refusal.unclearValue }
                if OperationSection.isBareCount(element.label) { throw Refusal.hiddenMore }
                guard ConsentGuard.classifyField(label: element.label, role: element.role, subrole: element.subrole).kind == .other
                else { throw Refusal.ambiguousPart }
                let state = OperationSection.state(of: element)
                if state == nil { try checkText(value) }
                return [.init(kind: .other, label: try label(), text: state ?? value)]
            }
            let isButton = RiskGate.committingRoles.contains(element.role)
            for text in OperationSection.texts(of: element) {
                try checkIsWhole(text, isName: false)
                let name = OperationSection.normalized(text)
                if operation == .pay, totalLabels.contains(name) {
                    shown.append(.init(kind: .other, label: "", text: text))
                    continue
                }
                if valueLabels.contains(name) || neutralLabels.contains(name) { continue }
                // "+3 odbiorców" and any other number on a button stand for something that isn't listed.
                if isButton, text.contains(where: \.isNumber) { throw Refusal.hiddenMore }
                if OperationSection.isBareCount(text), !isState(text, of: element) { throw Refusal.hiddenMore }
                try checkText(text, mayWarn: isButton && text == element.label && isPlainAction(element))
                shown.append(.init(kind: .other, label: "", text: text))
            }
            return shown
        }

        /// The question shows the button's name. A number on it has to be the amount, and a name the recipient or the object.
        func shownInButton(_ item: Placed<Node>, button: Element<Node>, amount: String?, object: Named?, action: ActionName?) throws -> [Reading.Shown] {
            var shown: [Reading.Shown] = []
            for text in OperationSection.texts(of: item.element) {
                try checkIsWhole(text, isName: false)
                var rest = ObservationFormatter.clean(text, max: .max)
                if let amount { rest = rest.replacingOccurrences(of: ObservationFormatter.clean(amount, max: .max), with: "") }
                guard !rest.contains(where: \.isNumber), !OperationSection.speaksOfMore(rest), !OperationSection.countsItems(rest),
                      !OperationSection.isBareCount(rest), !OperationSection.addsTargets(rest, to: operation) else { throw Refusal.hiddenMore }
                guard ObservationFormatter.clean(button.label, max: .max).count <= 60 else { throw Refusal.unclearValue }
                if text == button.label {
                    // "Usuń projekt" doesn't delete only the file that the section names.
                    guard object?.isAll(of: text, as: .button) != false else { throw Refusal.hiddenMore }
                    if action?.isAll(of: text, as: .button) == true { continue }
                    guard isPlainAction(button) else { throw Refusal.warning }
                    guard action == nil else { throw Refusal.ambiguousPart }
                    continue
                }
                if let action, action.isCue(text, inButton: true) {
                    guard action.isAll(of: text, as: .inButton) else { throw Refusal.ambiguousPart }
                    shown.append(.init(kind: .other, label: "", text: text))
                    continue
                }
                try checkText(text, mayWarn: OperationSection.normalized(button.label).contains(OperationSection.normalized(text)))
                if let object, OperationSection.has(anyThing, text), !object.isAll(of: text, as: .button), !object.isAll(of: text, as: .scope) {
                    throw Refusal.hiddenMore
                }
                shown.append(.init(kind: .other, label: "", text: text))
            }
            return shown
        }

        func checkText(_ text: String, mayWarn: Bool = false) throws {
            try checkIsWhole(text, isName: false)
            try checkSecret(text)
            if OperationSection.speaksOfMore(text) { throw Refusal.hiddenMore }
            if !mayWarn, RiskGate.warnsAnywhere(text) { throw Refusal.warning }
            if OperationSection.addsTargets(text, to: operation) || OperationSection.labelsATarget(text, of: operation) { throw Refusal.hiddenMore }
        }

        /// The question must show the very text that is there: not one invisible character less, and no name that ends in "…".
        func checkIsWhole(_ text: String, isName: Bool) throws {
            let raw = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            guard ConsentGuard.sanitizeDisplay(raw, preserveNewlines: true).text.unicodeScalars.elementsEqual(raw.unicodeScalars)
            else { throw Refusal.unclearValue }
            guard !isName || !(text.contains("…") || text.contains("...")) else { throw Refusal.unclearValue }
        }

        func transcript(of section: [Element<Node>]) -> String {
            section.flatMap { element -> [String] in
                var value = ""
                if case let .text(text) = element.value { value = "=" + text }
                return [element.identity, element.role, element.subrole ?? "", element.label, value, element.part?.rawValue ?? "",
                        element.isEnabled ? "1" : "0", String(element.children.count)]
            }.map { "\($0.utf8.count):\($0)" }.joined()
        }
    }

    // MARK: - Texts

    /// A field is known by its value, and a text or a name also by its label when it has no value.
    private static func text<Node>(of element: Element<Node>) -> String {
        if case let .text(text) = element.value, !text.isBlank || isField(element) { return text }
        return isField(element) ? "" : element.label
    }

    /// Everything an element says, the label and the value when they differ.
    private static func texts<Node>(of element: Element<Node>) -> [String] {
        var texts = [element.label]
        if case let .text(text) = element.value, text != element.label { texts.append(text) }
        return texts.filter { !$0.isBlank }
    }

    /// Exact names of the values an operation has. Alone they say nothing, so they are neither told nor taken for a warning.
    private static let valueLabels: Set<String> = [
        "do", "dw", "udw", "odbiorca", "odbiorcy", "adresat", "wyslij do", "to", "cc", "bcc", "recipient", "recipients", "send to", "payee",
        "sprzedawca", "seller", "merchant", "temat", "tytul", "subject", "title", "tresc", "wiadomosc", "message", "body",
        "zalacznik", "zalaczniki", "attachment", "attachments", "do usuniecia", "to delete", "zakres", "scope",
        "kwota", "cena", "razem", "suma", "do zaplaty", "amount", "price", "total", "to pay", "waluta", "currency",
    ]
    /// Those of them after which a recipient or an object follows.
    private static let recipientLabels: Set<String> = [
        "do", "dw", "udw", "odbiorca", "odbiorcy", "adresat", "wyslij do", "to", "cc", "bcc", "recipient", "recipients", "send to", "payee",
        "sprzedawca", "seller", "merchant",
    ]
    private static let objectLabels: Set<String> = ["do usuniecia", "to delete", "zakres", "scope"]
    private static let neutralLabels: Set<String> = ["anuluj", "zamknij", "wstecz", "wroc", "cancel", "close", "back"]
    private static let searchLabels: Set<String> = ["szukaj", "wyszukaj", "wyszukiwanie", "wyszukiwarka", "znajdz", "search", "find"]
    private static let attachmentWords: Set<String> = ["zalacznik", "zalaczniki", "zalacznikow", "plik", "pliki", "plikow",
                                                       "attachment", "attachments", "file", "files"]
    private static let noAttachments: Set<String> = ["brak zalacznikow", "brak plikow", "no attachments", "no files"]
    private static let totalLabels: Set<String> = ["razem", "lacznie", "suma", "do zaplaty", "total", "to pay"]

    /// Names of a list of tasks. "To" and "do" are no recipient there.
    private static let taskNames: Set<String> = ["to do", "to-do", "todo", "do zrobienia"]
    private static let contentsNames: Set<String> = ["zawartosc", "contents"]
    private static let headingRoles: Set<String> = ["AXHeading", "AXWindow", "AXWebArea"]

    /// A whole date or a size with its unit is no price: "24.12.2026", "1.25 MB". "12.30" may be one.
    private static func withoutDatesAndSizes(_ text: String) -> String {
        replace(#"(?<![\d.,])\d{1,4}(?:[.,]\d{1,3})? ?(?:kb|mb|gb|tb)\b"#, " ",
                in: replace(#"(?<![\d.,])(?:0?[1-9]|[12]\d|3[01])\.(?:0?[1-9]|1[0-2])\.(?:19|20)\d{2}(?!\d|[.,]\d)"#, " ", in: text))
    }

    private static func mayAffectOperation(_ text: String) -> Bool {
        let name = normalized(text)
        if taskNames.contains(name) { return false }
        if name.range(of: #"^(?:do|dw|udw|odbiorc\p{L}*|adresat|to|cc|bcc|recipient\p{L}*|payee|razem|lacznie|suma|kwota|cena|total|amount|price|to pay|zalacznik\p{L}*|attachments?)\b"#,
                      options: .regularExpression) != nil { return true }
        if name.range(of: #"\b(?:ilosc|liczba sztuk|szt|qty|quantity|co miesiac|co rok|miesiecznie|rocznie|odnawia sie|per (?:month|year)|monthly|yearly|annually|renews|recurring|wszystkie kopie|all copies|including backups)\b"#,
                      options: .regularExpression) != nil { return true }
        if ConsentGuard.classifyField(label: name, role: "AXStaticText", subrole: nil).kind == .amount { return true }
        return name.unicodeScalars.contains { $0.properties.generalCategory == .currencySymbol }
            || !currencies(in: text).isEmpty || withoutDatesAndSizes(name).range(of: #"^\s*\d[\d\s.,]*$|\d[.,]\d{2}\b"#, options: .regularExpression) != nil
    }

    private static func normalized(_ text: String) -> String {
        ConsentGuard.foldPolishAndLower(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " :*….\n"))
    }

    /// Surely a search: named exactly so, or a search field without a name. What is typed there goes nowhere with the operation.
    private static func isSearch<Node>(_ element: Element<Node>) -> Bool {
        guard ["AXTextField", "AXSearchField", "AXComboBox"].contains(element.role) else { return false }
        return searchLabels.contains(normalized(element.label))
            || element.label.isBlank && (element.role == "AXSearchField" || element.subrole == "AXSearchField")
    }

    /// Numbers in words, folded like the texts they are looked for in. Not "ten": in Polish it is "this one".
    private static let numberWords = [
        "jeden|jedn(?:a|o|ego|ej|ym)|dwa|dwaj|dwie|dwoch|dwom|dwoma|dwu|dwoje|dwojga|trzy|trzej|trzech|trzem|trzema|troje|trojga",
        "cztery|czterej|czterech|czterem|czterema|czworo|czworga|piec|pieciu|szesc|szesciu|siedem|siedmiu|osiem|osmiu|dziewiec|dziewieciu",
        "dziesiec|dziesieciu|(?:piec|szesc|siedm|osm|dziewiec|dziesiec)ior(?:o|ga)",
        #"\p{L}+nascie|\p{L}+nastu|\p{L}+dziescia|\p{L}+dziesci|\p{L}+dziestu|\p{L}+dziesiat|\p{L}+dziesieciu"#,
        #"sto|stu|dwiescie|trzysta|czterysta|(?:piec|szesc|siedem|osiem|dziewiec)set|tysiac\p{L}*|kilk(?:a|u|oro|orga)|pare|paru|wiel[eu]"#,
        "oba|obie|obaj|oboje|obojga|obu|obydwa|obydwie|obydwoje|both",
        "one|two|three|four|five|six|seven|eight|nine|eleven|twelve|(?:thir|four|fif|six|seven|eigh|nine)teen",
        "(?:twen|thir|for|fif|six|seven|eigh|nine)ty|hundreds?|thousands?|dozens?|couple|several|multiple|many|few",
    ].joined(separator: "|")
    private static let number = #"(?:\d+\+?|(?:"# + numberWords + #")\b)"#

    private static let fileForms = #"plik\p{L}*|zalacznik\p{L}*|zdjec\p{L}*|fotk\p{L}*|fotek|fotografi\p{L}*|obraz\p{L}*|dokument\p{L}*|film\p{L}*|nagran\p{L}*|umow\p{L}*|faktur\p{L}*|zrzut\p{L}*|arkusz\p{L}*|(?:pdf|docx?|xlsx?|pptx?|csv|jpe?g|png|gif|heic|zip|mp3|mp4)\p{L}*|contracts?|invoices?|screenshots?|sheets?|files?|attachments?|photos?|pictures?|images?|documents?|docs?|videos?|recordings?"#
    private static let filePlurals = "pliki|plikow|zalaczniki|zalacznikow|zdjecia|zdjec|fotki|fotek|fotografie|fotografii|obrazy|obrazow|obrazki|obrazkow|dokumenty|dokumentow|filmy|filmow|nagrania|nagran|umowy|umow|faktury|faktur|zrzuty|zrzutow|arkusze|arkuszy|pdf-?y|pdf-?ow|pdfs|contracts|invoices|screenshots|sheets|files|attachments|photos|pictures|images|documents|docs|videos|recordings"
    private static let thingForms = #"folder\p{L}*|katalog\p{L}*|element\p{L}*|pozycj\p{L}*|wiadomosc\p{L}*|mail\p{L}*|projekt\p{L}*|notat\p{L}*|wpis\p{L}*|obiekt\p{L}*|rozmow\p{L}*|raport\p{L}*|prezentacj\p{L}*|zadan\p{L}*|items?|reports?|presentations?|tasks?|messages?|emails?|projects?|notes?|entry|entries|objects?|records?|chats?|conversations?"#
    private static let thingPlurals = "foldery|folderow|katalogi|katalogow|elementy|elementow|pozycje|wiadomosci|maile|maili|projekty|projektow|notatki|notatek|wpisy|wpisow|obiekty|obiektow|rozmowy|rozmow|raporty|raportow|prezentacje|zadania|folders|reports|presentations|tasks|items|messages|mails|emails|projects|notes|entries|objects|records|chats|conversations"
    private static let peopleForms = #"osob\p{L}*|os|ludzi\p{L}*|ludzie|odbiorc\p{L}*|adresat\p{L}*|uczestni\p{L}*|czlonk\p{L}*|uzytkowni\p{L}*|znajom\p{L}*|kontakt\p{L}*|gosc\p{L}*|klien\p{L}*|abonen\p{L}*|subskryben\p{L}*|obserwujac\p{L}*|pracowni\p{L}*|wspolpracowni\p{L}*|koleg\p{L}*|kolez\p{L}*|grup\p{L}*|zespol\p{L}*|recipients?|addressees?|people|persons?|contacts?|members?|users?|participants?|attendees?|invitees?|guests?|friends?|clients?|customers?|subscribers?|followers?|employees?|colleagues?|coworkers?|teammates?|groups?|teams?"#
    private static let selectionWords = #"zaznaczon\p{L}*|wybran\p{L}*|selected|chosen"#

    /// "3 pliki", "trzy zaznaczone pliki", "Files: 3", "Pliki (3)", "Documents 3". "Dokument (3)" and "Zdjęcia 2024" are names.
    private static func counts(_ forms: String, plurals: String) -> [String] {
        [
            #"\b"# + number + #"\s+(?:\p{L}+\s+){0,2}(?:"# + forms + #")\b"#,
            #"\bten\s+(?:\p{L}+\s+){0,2}(?:"# + plurals + #")\b"#,
            #"\b(?:"# + plurals + #")(?:\s+(?:"# + selectionWords + #"|do usuniecia|to delete))*\s*[:(\[]\s*(?:"# + number + #"|ten\b)"#,
            #"\b(?:"# + plurals + #")[\s–—-]+(?!(?:19|20)\d\d\s*$)"# + number + #"\s*$"#,
        ]
    }

    private static let detachedCount = regex([#"^\s*[\[(]?\s*"# + number + #"\s*[\])]?\s*$"#])
    /// "wraz z", "&": a text that begins like this goes on with a list. "I agree" doesn't, and copies are told as they are.
    private static let addition = regex([
        #"^\W*(?:i(?!\s+(?:agree|accept|confirm|consent|acknowledge|authorize|understand|have|am|want|would|will)\b|['’])|oraz|and|plus|a takze|jak rowniez|wraz ze?|razem ze?|along with|together with|as well as)\b(?!\s+kopie\b)"#,
        #"^\s*(?:&|…|\.\.\.)"#,
        #"^\W*(?:itd|itp|etc)\b"#,
        #"^\s*\+\s*(?!(?:dodaj|nowy|nowa|nowe|utworz|add|new|create)\b)\p{L}"#,
    ])
    /// A team without a name of its own. "Zespół 12" and "Zespół (Kraków)" have one.
    private static let unnamedGroup: NSRegularExpression? = {
        let group = #"(?:(?:caly|cala|calego|calej|calym|nasz|nasza|naszego|naszej|the|whole|entire|our|my)\s+)*(?:zespol|zespolu|zespolem|grupa|grupy|dzial|dzialu|klienci|klientow|pracownicy|pracownikow|uczestnicy|czlonkowie|team|group|department|clients|customers|employees|participants|members)"#
        return regex([#"^\W*"# + group + #"\W*(?:[(\[:]\s*"# + number + #".*)?$"#, #"\b(?:do|dla|to|for|with|z|ze)\s+"# + group + #"\W*$"#])
    }()

    /// What stands for more people than are named: "Anna i dwoje", "Anna & 2", "12 os.", "Send to all".
    private static let peopleCounts = [
        #"(?:\b(?:i|oraz|and|plus)\b|[&+])\s*(?:"# + number + #"|ten\b)\s+\p{L}+"#,
        #"(?:\b(?:i|oraz|and|plus)\b|[&+])\s*(?:\d{1,3}|(?:"# + numberWords + #"|ten)\b)\s*$"#,
        #"\b(?:"# + number + #"|ten)\s+(?:\p{L}+\s+){0,2}(?:"# + peopleForms + #")\b"#,
        #"\bi (?:\d+ )?in\.|\bet al\b"#,
        #"\b(?:wszyscy|wszystkim|pozostal\p{L}*|reszt\p{L}*|everyone|everybody|others|the rest)\b"#,
        #"\b(?:do|dla|to|for|reply)\s+(?:all|wszystkich|"# + selectionWords + #")(?!\s+\p{L})"#,
        #"\b(?:all|wszystkie|wszystkich|"# + selectionWords + #")\s+(?:\p{L}+\s+)?(?:"# + peopleForms + #")\b"#,
        #"^\W*(?:(?:wyslij|kup|send|buy)\s+)?(?:all|everything|wszystko|wszystkie|wszystkich|"# + selectionWords + #")\W*$"#,
        #"^\W*(?:wyslij|kup|send|buy)\s+"# + number + #"\s*$"#,
        #"\b(?:"# + selectionWords + #")\W{0,3}"# + number,
        #"\b"# + number + #"\s+(?:"# + selectionWords + #")\b"#,
    ]
    /// The same without a word for people: "Zespół (12)", "Team: 12", "12 anything". A phone number is longer.
    private static let anyCounts = [
        #"^\s*\d+\s+(?:[\p{L}-]+\s+){0,2}[\p{L}-]+[.]?\s*$"#,
        #"[(\[]\s*"# + number + #"\s+\p{L}+[.]?\s*[)\]]"#,
        #"[(\[]\s*(?:\d{1,4}\+?|\d{1,3}[\s.,]\d{3}|(?:"# + numberWords + #"|ten)\b)\s*[)\]]\s*(?:$|[,;<])"#,
        #":\s*(?:\d{1,4}|(?:"# + numberWords + #"|ten)\b)\s*$"#,
    ]
    private static let recipientCounts = regex(peopleCounts + anyCounts + [#"\b(?:all|selected|chosen|zaznaczon\p{L}*|wybran\p{L}*)\b"#])
    private static let morePeople = regex(peopleCounts)
    private static let anyCount = regex(anyCounts)
    private static let fileCounts = regex(counts(fileForms, plurals: filePlurals))
    private static let itemCounts = regex(counts(fileForms + "|" + thingForms + "|" + peopleForms, plurals: filePlurals + "|" + thingPlurals) + [
        #"\b(?:wszystkie|wszystkich|all|"# + selectionWords + #")\s+(?:\p{L}+\s+)?(?:"# + filePlurals + "|" + thingPlurals + #")\b"#,
        #"\b(?:"# + selectionWords + #")\W{0,3}"# + number,
        #"\b"# + number + #"\s+(?:"# + selectionWords + #")\b"#,
        #"^\W*(?:wszyst\p{L}*|all|everything|"# + selectionWords + #")\W*$"#,
        // Any other one or two words after a number, when that is all there is.
        #"^\s*\d+\s+(?:[\p{L}-]+\s+)?[\p{L}-]+[.]?\s*(?:$|[,(])"#,
    ])
    /// "Delete all", "Usuń zaznaczone". One "selected file" is the one that is named.
    private static let everyItem = regex([
        #"\b(?:wszyst\p{L}*|all|everything|selection|reszt\p{L}*|the rest|zaznaczon(?:e|o|ych|ym|ymi)|wybran(?:e|o|ych|ymi))\b"#,
        #"\b(?:selected|chosen)\b(?!\s+(?:file|folder|project|item|document|photo|picture|image|video|message|note)\b)"#,
        #"^\W*(?:usun|delete)\s+"# + number + #"\s*$"#,
    ])

    /// "3 photos.zip" is one file.
    private static let fileName = regex([#"^(?!.*(?:\b(?:i|oraz|and|plus)\b|[+&]))[^,;:/\n]+\.(?:\p{L}[\p{L}\d]{1,4}|7z|3gp)\s*$"#])

    /// "+3", "i 3 innych", "3 more recipients", "dwie inne osoby". A phone number and "12 files" are no such thing.
    private static let more = regex([
        #"\b(?:and (?:\p{L}+ )?more|i (?:\p{L}+ )?wiecej|i \p{L}+ osob\p{L}*|pozostal\p{L}*)\b"#,
        #"\S\s+(?:itd|itp|etc)\b"#,
        #"\b(?:innych|inni|others|pokaz (?:wszyst\p{L}*|wiecej)|show (?:all|more))\b"#,
        #"(?:\p{L}\+\d+|\b\d+\+(?=\s|$))"#,
        #"(?:^|[\s(,;])\+\s?\d{1,3}(?=\s*(?:$|[^\d\s(.,/-]))"#,
        #"\d+\s+(?:\p{L}+\s+)?(?:wiecej|innych|inne|inni|kolejnych|kolejne|pozostal\p{L}*|dalszych|odbiorc\p{L}*|osob\p{L}*|more|others?|additional|recipients?|people)\b"#,
        // "One or more" is what a form asks for.
        #"\b(?:"# + numberWords + #")\s+(?!(?:or|lub|albo)\b)(?:\p{L}+\s+)?(?:wiecej|innych|inne|inni|inna|kolejnych|kolejne|dalszych|odbiorc\p{L}*|osob\p{L}*|more|others?|additional|recipients?|people)\b"#,
        #"\bten\s+(?:\p{L}+\s+)?(?:more|others|additional|recipients|people)\b"#,
        #"\b(?:wiecej|jeszcze|more|others)\W*(?:\d+|(?:"# + numberWords + #")\b)"#,
        #"\b(?:odbiorcy|odbiorcow|adresaci|osoby|recipients|people)\s*[:(\[]\s*"# + number,
    ])

    private static func regex(_ patterns: [String]) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: patterns.map { "(?:\($0))" }.joined(separator: "|"))
    }

    /// Folded, and "plik(i)" or "file(s)" as one word. A pattern that couldn't be made finds everything, so nothing is asked.
    private static func has(_ pattern: NSRegularExpression?, _ text: String) -> Bool {
        guard let pattern else { return true }
        let folded = ConsentGuard.foldPolishAndLower(text).replacingOccurrences(of: #"(\p{L})\((s|i|ow)\)"#, with: "$1$2", options: .regularExpression)
        return pattern.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil
    }

    private static func speaksOfMore(_ text: String) -> Bool { has(more, text) }
    private static func countsRecipients(_ text: String) -> Bool { has(recipientCounts, text) }
    private static func isFileName(_ text: String) -> Bool { fileName != nil && has(fileName, text) }
    private static func isFieldName(_ text: String) -> Bool { fieldNames != nil && has(fieldNames, text) }
    private static func countsFiles(_ text: String) -> Bool { has(fileCounts, text) && !isFileName(text) }
    private static func countsItems(_ text: String) -> Bool { has(itemCounts, text) && !isFileName(text) }
    private static func isUnnamedGroup(_ text: String) -> Bool { has(unnamedGroup, text) }
    /// "3", "(3)" or "trzy" and nothing else. One is the one that is named.
    private static func isBareCount(_ text: String) -> Bool { !text.isOne && has(detachedCount, text) }

    /// Folded, without lengths of time ("30 dni") and with "all copies" as one word: neither is another recipient or object.
    private static func plain(_ text: String) -> String {
        replace(#"(?:\b(?:po|przez|za|after|for|within|in)\s+)?\b"# + number + #"\s+(?:dni\p{L}*|dzien|godz|godzin\p{L}*|min|minut\p{L}*|tygodni\p{L}*|miesiac\p{L}*|miesiec\p{L}*|lat|lata|days?|hours?|minutes?|weeks?|months?|years?)\b"#, "",
                in: replace(#"\b(?:wszystki\p{L}*\s+kopi\p{L}*|all\s+copies)\b"#, "kopie", in: ConsentGuard.foldPolishAndLower(text)))
    }

    private static func replace(_ pattern: String, _ replacement: String, in text: String) -> String {
        text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }

    /// Whether a text or a button that is nobody's name may stand for more recipients or objects than the section names. The words
    /// can't be complete, so they come on top of `listsEveryTarget` and never in place of it.
    private static func addsTargets(_ raw: String, to operation: ConsentOperation, isBeside: Bool = false) -> Bool {
        var text = plain(raw)
        if has(addition, text) { return true }
        if operation == .delete {
            // A heading of a list of chats, such as "Dzisiaj, 12 rozmów".
            if isBeside { text = replace(#"^\s*(?:dzisiaj|dzis|wczoraj|today|yesterday)\s*,\s*\d+\s+(?:rozmow\p{L}*|chats?|conversations?)\s*$"#, "", in: text) }
            return has(everyItem, text) || countsItems(text) || !isBeside && (isUnnamedGroup(text) || has(anyCount, text))
        }
        if isUnnamedGroup(text) || has(morePeople, text) { return true }
        // Beside the section "Odebrane (3)" is no count of people. In it a number of files or a price is judged on its own.
        if isBeside || operation == .send && countsFiles(text) || operation == .pay && !currencies(in: raw).isEmpty { return false }
        return has(anyCount, text)
    }

    /// "UDW: ewa@example.test", "Do Ewa", "Zakres: cały folder": a value of the operation in a text the reader doesn't know as one.
    private static func labelsATarget(_ text: String, of operation: ConsentOperation) -> Bool {
        let labels = operation == .delete ? "do usunięcia|do usuniecia|to delete|zakres|scope|obiekt|object"
            : "do|dw|udw|odbiorc[ay]|adresat|adresaci|wyślij do|wyslij do|to|cc|bcc|recipients?|send to|payee|sprzedawca|seller|merchant"
        var pattern = #"(?m)^\s*(?i:"# + labels + #")(?:\s+\([^)\n]*\))?(?:\s*:|\s+[–—-]\s)\s*\S"#
        if operation != .delete { pattern += #"|^\s*(?i:do|dw|udw|to|cc|bcc)\s+(?:\p{Lu}\p{Ll}|\S+@)"# }
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static let onlyNumber = regex([#"^\W*(?:"# + number + #"|ten)\W*$"#])
    private static let anyThing = regex([#"\b(?:"# + fileForms + "|" + thingForms + "|" + peopleForms
        + #"|kont(?:o|a|em|u)?|album\p{L}*|repozytori\p{L}*|bibliote\p{L}*|kolekcj\p{L}*|notatnik\p{L}*|czat\p{L}*|dysk\p{L}*|accounts?|albums?|repositor\p{L}*|director\p{L}*|librar\p{L}*|collections?|notebooks?|workspaces?|drives?|disks?)\b"#])

    /// "dwoje", "3", "i Jan", "raport.pdf i umowa.docx" where one name has to be. A long number may be a phone or an account, and
    /// "2024" a folder. A project may be called "Brzoza i Dąb", but no file goes on after its ending.
    private static func isNoName(_ text: String, of part: Part) -> Bool {
        let digits = text.filter(\.isNumber).count
        let isNumberName = part == .recipient ? digits >= 5 : text.range(of: #"^\s*(?:19|20)\d\d\s*$"#, options: .regularExpression) != nil
        if !isNumberName, has(onlyNumber, text) { return true }
        // "Plus" is a company.
        let goesOn = #"^\W*(?:(?i:i|oraz|and|a także|jak również|wraz ze?|razem ze?|along with|together with|as well as)\s+\S|plus\s)|^\s*(?:&|…|\.\.\.)|^\s*\+\s*\p{L}"#
        if text.range(of: goesOn, options: .regularExpression) != nil { return true }
        guard part != .recipient else { return false }
        let joint = #"(?:\s+(?:i|oraz|and|plus)\s+|\s*[,;&+]\s*|\s+/\s+)"#
        if text.range(of: #"(?i)\.(?:\p{L}[\p{L}\d]{1,4}|7z|3gp)"# + joint + #"\S"#, options: .regularExpression) != nil { return true }
        let nouns = kinds.flatMap(\.nouns).map(\.name).joined(separator: "|")
        let several = "projekty|foldery|katalogi|albumy|pliki|dokumenty|notatki|projects|folders|directories|albums|files|documents|notes"
        return part == .object && text.range(of: #"(?i)^\s*(?:(?:"# + nouns + #")\b.+"# + joint + "(?:" + nouns + #")\b|(?:"# + several + #")\b.+"# + joint + #"\S)"#,
                                             options: .regularExpression) != nil
    }

    /// On one line, with every letter as one character.
    private static func tidy(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Without what nobody sees, which could split a word that means something.
    private static func visible(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && $0.properties.generalCategory != .format }))
    }

    /// "Usuń plik - Test" is what the window is for and the name of the app.
    private static func titleParts(_ title: String) -> [String] {
        replace(#" [-–—|·•] "#, "\n", in: tidy(title)).split(separator: "\n").map(String.init)
    }

    // MARK: - What is sent or paid

    /// What a button or a title may say of a message or a payment: the verb, "message" or the order, the amount and a recipient that
    /// the section names, each exactly so. The list is closed: "Send John" or "Wyślij Janowi" is no such text, whatever the word is.
    private struct ActionName {
        enum Use { case button, inButton, title }

        private static let recipientMark = "\u{E000}", amountMark = "\u{E001}"
        private let operation: ConsentOperation
        private let recipients: [String]
        private let amount: String

        init(_ operation: ConsentOperation, recipients: [String], amount: String?) {
            self.operation = operation
            self.recipients = recipients.map(OperationSection.tidy).filter { !$0.isEmpty }
            self.amount = OperationSection.tidy(amount ?? "")
        }

        func isAll(of text: String, as use: Use) -> Bool {
            let text = OperationSection.tidy(text)
            guard !text.isEmpty, text.count <= 400, !text.contains(Self.recipientMark), !text.contains(Self.amountMark) else { return false }
            func replacing(_ name: String, with mark: String, in text: String) -> String? {
                guard !name.isEmpty, let range = text.range(of: name, options: .backwards) else { return nil }
                return text.replacingCharacters(in: range, with: mark)
            }
            var forms = [text]
            forms += forms.compactMap { replacing(amount, with: Self.amountMark, in: $0) }
            forms += forms.flatMap { form in recipients.compactMap { replacing($0, with: Self.recipientMark, in: form) } }
            // "Buy now" and "Send message now" name nobody and no amount.
            let now = "(?: (?:teraz|now))?", pattern = #"\A"# + start(use) + now + tail + now + #"[ .…!?]*\z"#
            return forms.contains { (" " + ConsentGuard.foldPolishAndLower($0)).range(of: pattern, options: .regularExpression) != nil }
        }

        private func start(_ use: Use) -> String {
            let verbs = "(?: (?:" + RiskGate.phrases(of: operation).map { $0.joined(separator: " ") }.joined(separator: "|") + "))"
            switch use {
            case .button: return verbs
            case .inButton: return verbs + "?"
            case .title: return "(?:" + verbs + "|(?: (?:nowa|nowy|new))? (?:" + (operation == .send ? "wiadomosc|message|e-?mail" : "platnosc|payment|przelew|transfer|zamowienie|order|wplata|donation") + "))"
            }
        }

        private var tail: String {
            let to = "(?: (?:do|dla|to|for):?)"
            if operation == .send { return "(?: (?:the |this |te )?(?:message|wiadomosc))?(?:" + to + "? " + Self.recipientMark + ")?" }
            let order = "(?: (?:za |for )?(?:the |this |your |to )?(?:order|zamowienie))?"
            let sum = "(?::?(?: (?:za|for|-|–))? " + Self.amountMark + ")", recipient = "(?:" + to + " " + Self.recipientMark + ")"
            return order + "(?:" + sum + "?" + recipient + "?|" + recipient + sum + ")"
        }

        /// Whether a text speaks of sending or paying, or names somebody it goes to. One that only stands there is told as it is.
        func isCue(_ text: String, inButton: Bool = false) -> Bool {
            if OperationSection.has(operation == .send ? sendCue : payCue, text) || inButton && OperationSection.has(towards, text) { return true }
            // Every beginning by which the button itself is known, so the two lists can't differ.
            if RiskGate.classifyOperation(label: text) == operation || OperationSection.has(meantFor, text) { return true }
            let tidy = OperationSection.tidy(text)
            // In a button nothing is the name of a field.
            if operation == .send, inButton || !OperationSection.isFieldName(text),
               OperationSection.has(writesTo, text) || tidy.range(of: messageToName, options: .regularExpression) != nil { return true }
            return tidy.range(of: namesSomebody, options: .regularExpression) != nil
        }

        /// Whether a title or a heading says nothing else than the section.
        func agrees(with title: String) -> Bool {
            if isAll(of: title, as: .title) { return true }
            return OperationSection.titleParts(title).enumerated().allSatisfy { index, part in
                // "Forward - to John"
                !(isCue(part) || index > 0 && OperationSection.has(towards, part)) || isAll(of: part, as: index > 0 && OperationSection.has(towards, part) ? .inButton : .title)
            }
        }
    }

    private static let sendCue = regex([#"^\W*(?:wyslij|wyslac|przeslij|przeslac|przekaz|nadaj|odpowiedz|odpisz|send|submit|reply|forward)\b"#])
    /// "Message John", "Odpowiadasz Janowi"
    private static let writesTo = regex([#"^\W*(?:message|e-?mail|text|dm|messaging|emailing|texting|replying|writing|sending|forwarding|odpowiada(?:sz|m|j|nie)|odpisuj\p{L}*|odpisywanie|pisz|piszesz|napisz|wysyla(?:sz|m|j|nie)|przesyla(?:sz|m|j|nie))\s+\S"#])
    /// "Wiadomość Janowi", "New message @john". Without a capital letter it may be any kind of message.
    private static let messageToName = #"^\W*(?:(?i:now[ay]|new)\s+)?(?i:wiadomo[śs][ćc]|message|e-?mail)\s+["'„“«(]?(?:\p{Lu}|\S*@)"#
    /// "Message Body", "Text message", "Napisz wiadomość…", "Email subject": the whole text only names a field or what is written in it.
    /// The list is closed, so with any other word, such as a name, it is no such text.
    private static let fieldNames: NSRegularExpression? = {
        let end = #"(?:\s+\((?:optional|required|opcjonalnie|wymagane)\))?[\s:*….]*$"#
        return regex([
            #"^\s*(?:(?:new|your|nowa|nowy|twoja|twoj)\s+)?(?:message|e-?mail|text|wiadomosc)(?:\s+(?:message|e-?mail|text|body|contents?|subject|title|line|field|box|editor|address|draft|window|tekstowa|robocza))*"# + end,
            #"^\s*(?:napisz|pisz|piszesz|writing)\s+(?:(?:a|an|the|your|new|nowa|nowy|swoja|swoj|te|ten|tutaj|tu)\s+)*(?:wiadomosc|odpowiedz|tresc|tekst|message|reply|text|e-?mail|mail)(?:\s+(?:tutaj|tu|here))?"# + end,
        ])
    }()
    /// "Zamówienie dla Jana", "New message to @john": a name in any form after the word for what is sent or paid.
    private static let meantFor = regex([#"^\W*(?:(?:nowa|nowy|nowe|new|your|twoja|twoje|twoj)\s+)?(?:wiadomosc|message|e-?mail|mail|odpowiedz|reply|zamowienie|order|wplata|platnosc|payment|przelew|transfer|darowizna|donation)\s*:?\s+(?:do|dla|to|for)\b\W*\S"#])
    private static let payCue = regex([#"^\W*(?:kup|kupic|kupuj|kupuje|zaplac|zaplacic|plac|place|oplac|oplacic|przelej|przelac|wplac|wplacic|buy|purchase|pay|transfer)\b"#])
    private static let towards = regex([#"^\W*(?:do|dla|to|for|via|przez)\b(?!\W*$)"#])
    /// "New message to John", "Please forward to John", "Przelew do Jana". Without a capital letter it may be any sentence.
    private static let namesSomebody = #"\b(?i:wy[śs][łl]\p{L}*|wysy[łl]a(?:j|sz|n)\p{L}*|prze[śs][łl]\p{L}*|przesy[łl]a(?:j|sz|n)\p{L}*|przeka[żz]\p{L}*|odpowied\p{L}*|odpis\p{L}*|wiadomo[śs]\p{L}*|e-?mail\p{L}*|kup\p{L}*|zap[łl]a[ćc]\p{L}*|p[łl]atno[śs]\p{L}*|przelew\p{L}*|przel(?:ej|ać|ac)|send\p{L}*|sent|forward\p{L}*|repl(?:y|ies|ying)|messag\p{L}*|buy\p{L}*|pay\p{L}*|purchas\p{L}*|transfer\p{L}*):?\s+(?:\S+\s+){0,4}?(?i:do|dla|to|for):?\s+(?:\p{Lu}|\S+@|\+?\d{5,})"#

    // MARK: - What is deleted

    private static let scopeCue = regex([#"\b(?:caly|cala|cale|calego|calej|zawartosc\p{L}*|whole|entire|contents?)\b"#])

    /// How a word is used: the forms that may stand before it, and "its".
    private enum Grammar {
        case masculine, feminine, neuter, english

        var its: String { self == .english ? "its" : self == .feminine ? "jej" : "jego" }

        func these(accusative: Bool) -> String {
            switch self {
            case .masculine: return "ten|cały|ten cały|wybrany|zaznaczony"
            case .feminine: return accusative ? "tę|całą|tę całą|wybraną|zaznaczoną" : "ta|cała|ta cała|wybrana|zaznaczona"
            case .neuter: return "to|całe|to całe|wybrane|zaznaczone"
            case .english: return "this|the|whole|entire|this whole|the whole|this entire|the entire|selected|the selected"
            }
        }
    }

    /// One kind of thing, in the words that name exactly one of it. Folding would make "kolekcję" and "kolekcje" the same.
    private struct Kind {
        var nouns: [(name: String, accusative: String, grammar: Grammar)]
        /// "Projekt i 12 plików" is one project with what is in it. A file has nothing in it.
        var holdsFiles = false

        init(_ polish: [(String, String, Grammar)], _ english: [String], holdsFiles: Bool = false) {
            nouns = polish.map { ($0.0, $0.1, $0.2) } + english.map { ($0, $0, .english) }
            self.holdsFiles = holdsFiles
        }
    }

    private static let file = Kind([("plik", "plik", .masculine), ("dokument", "dokument", .masculine)], ["file", "document"])
    private static let kinds = [
        file,
        Kind([("projekt", "projekt", .masculine)], ["project"], holdsFiles: true),
        Kind([("folder", "folder", .masculine), ("katalog", "katalog", .masculine)], ["folder", "directory"], holdsFiles: true),
        Kind([("album", "album", .masculine)], ["album"], holdsFiles: true),
        Kind([("repozytorium", "repozytorium", .neuter)], ["repository"], holdsFiles: true),
        Kind([("biblioteka", "bibliotekę", .feminine)], ["library"], holdsFiles: true),
        Kind([("kolekcja", "kolekcję", .feminine)], ["collection"], holdsFiles: true),
        Kind([("notatnik", "notatnik", .masculine)], ["notebook"], holdsFiles: true),
        Kind([], ["workspace"], holdsFiles: true),
        Kind([("notatka", "notatkę", .feminine)], ["note"]),
        Kind([("wiadomość", "wiadomość", .feminine)], ["message"]),
        Kind([("rozmowa", "rozmowę", .feminine), ("czat", "czat", .masculine)], ["conversation", "chat"]),
        Kind([("zdjęcie", "zdjęcie", .neuter)], ["photo", "picture"]),
        Kind([("nagranie", "nagranie", .neuter), ("film", "film", .masculine)], ["recording", "video"]),
        Kind([("zadanie", "zadanie", .neuter)], ["task"]),
        Kind([("raport", "raport", .masculine)], ["report"]),
        Kind([("konto", "konto", .neuter)], ["account"]),
    ]

    /// The one object that is deleted, and which texts say it and nothing else. The list of them is closed: a word that isn't in it,
    /// another name, another kind of thing or more than one of them is no such text.
    private struct Named {
        enum Use { case scope, button }

        private var name: String
        /// "Brzoza" of "Projekt Brzoza".
        private var ownName: String?
        /// Known from the ending of a file, the label or the first word. Without it only the name and "this item" say the object.
        private var kind: Kind?

        init(_ value: String, label: String) {
            name = OperationSection.tidy(value)
            func index(_ word: String) -> Int? { kinds.firstIndex { $0.nouns.contains { $0.name == word } } }
            let first = String(name.prefix { $0 != " " }), named = index(first.lowercased())
            let labelled = label == value ? nil : index(OperationSection.tidy(label).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " :")))
            if OperationSection.isFileName(name) {
                // A folder called "raport.pdf" can't be told from the folder the file is in.
                kind = labelled.map { kinds[$0].holdsFiles ? nil : kinds[$0] } ?? file
            } else if let index = labelled ?? named {
                kind = kinds[index]
                if index == named, name.count > first.count { ownName = String(name.dropFirst(first.count + 1)) }
            }
        }

        /// The name has to be written exactly so, everything else in any case.
        func isAll(of text: String, as use: Use) -> Bool {
            let text = OperationSection.tidy(text), marks = ["\u{E000}", "\u{E001}"]
            guard !name.isEmpty, text.count <= name.count + 200, !marks.contains(where: text.contains) else { return false }
            var forms = [text]
            for (name, mark) in zip([name, ownName ?? ""], marks) {
                if !name.isEmpty, let range = text.range(of: name) { forms.append(text.replacingCharacters(in: range, with: mark)) }
            }
            let pattern = #"\A(?:"# + (use == .scope ? scope : button) + #")\z"#
            return forms.contains { $0.lowercased().range(of: pattern, options: .regularExpression) != nil }
        }

        /// Whether a title or a heading deletes this object and nothing else, or doesn't speak of deleting or of a whole.
        func agrees(with title: String) -> Bool {
            func isOwn(_ text: String) -> Bool { isAll(of: text, as: .button) || isAll(of: text, as: .scope) }
            if isOwn(title) { return true }
            var isBare = false
            for part in OperationSection.titleParts(title) {
                let words = RiskGate.words(part)
                let deletes = RiskGate.classifyOperation(label: part) == .delete || words.count > 1 && ["usuwanie", "kasowanie"].contains(words[0])
                guard !(deletes || OperationSection.has(scopeCue, part) || isBare && OperationSection.has(anyThing, part)) || isOwn(part) else { return false }
                // "Usuń - folder Dąb"
                isBare = isBare || deletes && words.count == 1
            }
            return true
        }

        /// "ten plik", "cały projekt Brzoza", "„raport.pdf”".
        private func thing(accusative: Bool) -> String {
            func quoted(_ mark: String) -> String { #"["'„“«»]?"# + mark + #"["'”“«»]?"# }
            let nouns = (kind?.nouns ?? []).map {
                "(?:(?:" + $0.grammar.these(accusative: accusative) + ") )?" + (accusative ? $0.accusative : $0.name)
            }
            let ofKind = nouns.isEmpty ? [] : ["(?:" + nouns.joined(separator: "|") + ")(?: " + quoted("[\u{E000}\u{E001}]") + ")?"]
            return "(?:" + (ofKind + [quoted("\u{E000}"), "(?:ten |cały |wybrany |zaznaczony )element", "(?:this |the |selected |the selected )item"])
                .joined(separator: "|") + ")"
        }

        private var scope: String {
            let its = "(?:" + (kind.map { Array(Set($0.nouns.map(\.grammar.its))) } ?? ["jego", "jej", "its"]).joined(separator: "|") + ")"
            let copies = "(?:,? (?:i|oraz|and) (?:wszystkie (?:" + its + " )?kopie|" + its + " (?:wszystkie )?kopie|all (?:of )?(?:its )?copies|its copies))?"
            return "(?:" + thing(accusative: false) + (kind?.holdsFiles == true ? contents(its: its) : "") + copies + "(?:(?:,| [–—-])? " + Self.endings + ")?|"
                + Self.endings + #")\.?"#
        }

        /// ", 12 plików i 3 podfoldery", "z całą zawartością", "and all of its files". Without a number or "its" they may be any files.
        private func contents(its: String) -> String {
            let count = #"(?:\d{1,3}(?:[ .,]\d{3})+|\d{1,6})"#
            let polish = "(?:plik(?:i|ów|ami)?|podfolder(?:y|ów|ami)?|podkatalog(?:i|ów|ami)?|element(?:y|ów|ami)?|dokument(?:y|ów|ami)?|zdję(?:cie|cia|ć|ciami)"
                + "|notat(?:ka|ki|ek|kami)|wiadomoś(?:ć|ci|ciami)|zada(?:nie|nia|ń|niami)|wpis(?:y|ów|ami)?|nagra(?:nie|nia|ń|niami)|film(?:y|ów|ami)?"
                + "|obraz(?:y|ów|ami)?|raport(?:y|ów|ami)?|pozycj(?:a|e|i|ami))"
            let english = "(?:files?|subfolders?|subdirector(?:y|ies)|items?|documents?|photos?|pictures?|images?|videos?|recordings?|notes?|messages?|tasks?"
                + "|entry|entries|records?|reports?)"
            let parts = [
                count + " (?:" + its + " )?(?:" + polish + "|" + english + ")",
                "(?:" + its + " (?:wszystkie |wszystkimi )?|(?:wszystkie |wszystkimi )" + its + " )" + polish,
                "(?:cała |całą )?(?:" + its + " )?(?:cała |całą )?zawartoś(?:ć|cią)",
                "(?:all (?:of )?)?its (?:" + count + " )?(?:" + english + "|contents?)",
            ].joined(separator: "|")
            return "(?:(?:,? (?:i|oraz|z|ze|wraz ze?|razem ze?|and|with|along with|together with) |, |: )(?:" + parts + "))*"
        }

        /// How finally and when.
        private static let endings: String = {
            let units = "dni|dniach|dniu|dzień|godzin(?:ę|y|ie|ach)?|minut(?:ę|y|ach)?|tydzień|tygodni(?:u|e|ach)?|miesi(?:ąc|ące|ącu|ącach|ęcy)"
                + "|days?|hours?|minutes?|weeks?|months?"
            let one = "(?:na stałe|trwale|na zawsze|bezpowrotnie|nieodwracalnie|od razu|natychmiast|teraz|do kosza|permanently|forever|irreversibly|immediately"
                + #"|right away|now|to (?:the )?(?:trash|bin)|(?:po|za|w ciągu|after|in|within) \d{1,4} (?:"# + units + "))"
            return one + "(?:(?:,? (?:i|and) |, | )" + one + ")*"
        }()

        private var button: String {
            let thing = thing(accusative: true)
            return #"[^\p{L}\p{N}+&]*(?:(?:tak|yes), )?(?:"#
                + "(?:usuń|usunąć|skasuj|skasować|wykasuj|wymaż|odrzuć|odrzucić|porzuć|delete|remove|erase|discard|destroy)(?: " + thing + ")?(?:(?:,| [–—-])? "
                + Self.endings + ")?|(?:(?:przenieś|wrzuć) (?:" + thing + " )?)?do kosza|move (?:" + thing + " )?to (?:the )?(?:trash|bin))[ .…!?]*"
        }
    }

    // MARK: - Amounts

    private static let currencySymbols = ["zł": "PLN", "zl": "PLN", "€": "EUR", "£": "GBP", "$": "$"]
    private static let currencyWords = [
        "zl": "PLN", "pln": "PLN", "zloty": "PLN", "zlote": "PLN", "zlotych": "PLN", "eur": "EUR", "euro": "EUR", "gbp": "GBP",
        "usd": "USD", "chf": "CHF", "dolar": "$", "dolary": "$", "dolarow": "$", "dollar": "$", "dollars": "$",
    ]
    private static let currencyCodes = Set(Locale.commonISOCurrencyCodes)
    /// The currencies "$" may stand for, when one of them is named beside it.
    private static let dollarCodes: Set<String> = ["USD", "CAD", "AUD", "NZD", "SGD", "HKD", "TWD"]
    private static let amountPattern = try? NSRegularExpression(
        pattern: #"^([^\d\s.,+\-−–]{1,3})?\s*((?:\d{1,3}(?:[ .,\x{00A0}\x{202F}]\d{3})+|\d+)(?:[.,]\d{1,2})?)\s*([^\d\s.,+\-−–]{1,3})?$"#)

    /// The amount as the question shows it, and its currency. Otherwise a refusal: it has to be one number in one currency, without
    /// a range, a sum of several or a sign. "$" alone is the sign of many dollars.
    static func amount(_ text: String, currency: String?) throws -> (text: String, currency: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = amountPattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { throw Refusal.unclearValue }
        func code(_ name: String) throws -> String {
            guard let code = currencySymbols[name.lowercased()] ?? (currencyCodes.contains(name) ? name : nil) else { throw Refusal.unclearValue }
            return code
        }
        let inText = [1, 3].compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        let beside = currency?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let codes = try Set((inText + (beside.isEmpty ? [] : [beside])).map(code))
        guard !codes.isEmpty else { throw Refusal.missingPart }
        let named = codes.subtracting(["$"])
        guard named.count == 1, let name = named.first, !codes.contains("$") || dollarCodes.contains(name) else { throw Refusal.ambiguousPart }
        return (beside.isEmpty || inText.contains(beside) ? text : text + " " + beside, name)
    }

    /// Every currency a text names, "$" for any dollar.
    private static func currencies(in text: String) -> Set<String> {
        var found = Set(text.compactMap { ["€": "EUR", "£": "GBP", "$": "$"][$0] })
        for word in text.split(whereSeparator: { !$0.isLetter }).map(String.init) {
            if let code = currencyWords[ConsentGuard.foldPolishAndLower(word)] ?? (currencyCodes.contains(word) ? word : nil) { found.insert(code) }
        }
        return found
    }
}

private extension OperationSection.Part {
    /// How the question names it. Nil for what is shown as a part of something else.
    var kind: ConsentFieldKind? {
        switch self {
        case .recipient: return .recipient
        case .subject: return .subject
        case .content: return .content
        case .attachment: return .attachment
        case .object: return .object
        case .extent: return .extent
        case .amount: return .amount
        case .attachments, .currency: return nil
        }
    }
}

private extension String {
    var isOne: Bool { trimmingCharacters(in: .whitespacesAndNewlines) == "1" }
    var isBlank: Bool { ObservationFormatter.clean(self, max: 1).isEmpty }
}
