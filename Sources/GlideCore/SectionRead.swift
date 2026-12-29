import CoreGraphics
import Foundation

/// The bounded read behind a question about a Return in a chat or an embedded terminal: the whole section around the focused field,
/// every layer that may lie over it, and what is on top at the field. It either brings back everything the question has to show or
/// stops, and a stop means no question and no key. `WindowReadProbe` only measures; this one never lets a doubt through.
public enum SectionRead {
    public typealias Surface = WindowReadProbe.Surface
    public typealias Part = WindowReadProbe.Part
    /// 600 ms and 120 different elements, layers included.
    public typealias Limits = WindowReadProbe.Limits

    /// One limit for one attempt, as in `OperationSection.Budget`: the looks at the focused field and at what the key would press
    /// count, too, with every element they ask. The executor starts it before the first of them. Nothing sets it back.
    public final class Budget {
        private let limits: Limits
        private let now: () -> UInt64
        private let start: UInt64
        fileprivate let id = UUID()
        /// Every element that was asked, the one that failed included.
        public private(set) var visits = 0
        private var refusedVisit = false

        public init(limits: Limits = Limits(), now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
            self.limits = limits
            self.now = now
            start = now()
        }

        private var isLate: Bool { now() - start >= limits.nanoseconds }
        /// Stays true after an element too many was asked for: whatever was being read then is not whole.
        public var isSpent: Bool { refusedVisit || isLate }

        fileprivate func checkTime() throws(Stop) {
            if isLate { throw .timeLimit }
        }

        /// Also for what is asked outside the read, such as which field has the focus.
        public func countVisit() throws(Stop) {
            try checkTime()
            guard visits < limits.elements else {
                refusedVisit = true
                throw .elementLimit
            }
            visits += 1
        }
    }

    /// One app and one kind of field. Only variants confirmed on the real app may be read (`ActuationConsentEnvironment.sectionVariants`).
    public struct Variant: Hashable, Sendable {
        public var bundleID: String
        public var surface: Surface

        public init(bundleID: String, surface: Surface) {
            self.bundleID = bundleID
            self.surface = surface
        }
    }

    public enum Stop: Error, Equatable, Sendable {
        case timeLimit, elementLimit
        /// An element gave no answer, or it and its parent don't name each other.
        case elementError
        case cutContainer, noSection, sensitiveField
        /// A sheet, dialog, popover or menu, in the section or beside it on any level up to the window.
        case layer
        /// A list was left unread, and nothing says that no layer is in it.
        case uncheckedLayers
        case warning
        /// No visible part of the field is known.
        case noFrame
        case covered, unknownTop
        /// Something the question has to show is missing, cut, unreadable or there twice.
        case missingPart
    }

    public struct Attachment: Equatable, Sendable {
        public let name: String
        public let identity: String

        public init(name: String, identity: String) {
            self.name = name
            self.identity = identity
        }
    }

    public enum Value: Equatable, Sendable {
        /// `identity` tells apart two conversations or sessions of the same name.
        case text(String, identity: String = "")
        /// All attachments, none for an empty list.
        case list([Attachment])
        case cut, unreadable
    }

    public struct Element<Node> {
        /// Opaque, and the same for the same element at the next read.
        public var identity: String
        public var role: String
        public var subrole: String?
        /// A window, and whatever else the app has open outside this one, needs an answer.
        public var isModal: Bool?
        /// The title of a window, the text of a static text, and what any other element calls itself.
        public var label: String
        /// On the screen. Nil when it couldn't be read.
        public var frame: CGRect?
        public var parent: Node?
        public var children: [Node]
        public var listsAllChildren: Bool
        /// The form of the message or the panel of the terminal. The nearest one around the field counts.
        public var isSection: Bool
        /// Earlier messages or the list of threads. Outside the section they are not read and not shown, and neither what they say
        /// nor what the list is called ("Deleted threads") is a warning.
        public var isHistory: Bool
        /// For a history: whether the app says that no layer and no alert is in it. Nil, for nobody knows, stops.
        public var historyHasLayers: Bool?
        public var part: (kind: Part, value: Value)?

        public init(identity: String, role: String, subrole: String? = nil, label: String = "", frame: CGRect? = nil,
                    parent: Node? = nil, children: [Node] = [], listsAllChildren: Bool = true, isSection: Bool = false,
                    isHistory: Bool = false, historyHasLayers: Bool? = nil, part: (kind: Part, value: Value)? = nil) {
            self.identity = identity
            self.role = role
            self.subrole = subrole
            self.label = label
            self.frame = frame
            self.parent = parent
            self.children = children
            self.listsAllChildren = listsAllChildren
            self.isSection = isSection
            self.isHistory = isHistory
            self.historyHasLayers = historyHasLayers
            self.part = part
        }
    }

    /// Everything the question shows and the yes is bound to.
    public struct Contents: Equatable, Sendable {
        /// The conversation or the terminal session.
        public var name: String
        public var nameIdentity: String
        /// The whole message or the whole command line, as it stands in the field.
        public var text: String
        public var attachments: [Attachment]
        public var windowTitle: String
        public var windowIdentity: String
        public var sectionIdentity: String
        public var fieldIdentity: String
        public var fieldRole: String
        public var fieldLabel: String
        fileprivate var budget: UUID

        /// False for a read that had a limit of its own.
        public func isRead(within budget: Budget) -> Bool { self.budget == budget.id }
    }

    /// `screens`: the frames of all displays. `topmost` gives nil when it can't be told what is on top at a point.
    public static func run<Node: Hashable>(
        surface: Surface, field: Node, screens: [CGRect], within budget: Budget,
        read: @escaping (Node) -> Element<Node>?, otherTops: () -> [Node]?, topmost: (CGPoint) -> Node?
    ) -> Result<Contents, Stop> {
        var walk = Walk(surface: surface, budget: budget, read: read)
        do { return .success(try walk.run(from: field, screens: screens, otherTops: otherTops, topmost: topmost)) } catch { return .failure(error) }
    }

    private struct Walk<Node: Hashable> {
        let surface: Surface
        let budget: Budget
        let read: (Node) -> Element<Node>?
        var known: [Node: Element<Node>] = [:]
        var found: [Part: [(value: Value, node: Node)]] = [:]
        /// What has to be free of warnings. Judged at the end, when the names the question shows are known.
        var said: [(role: String, label: String)] = []

        init(surface: Surface, budget: Budget, read: @escaping (Node) -> Element<Node>?) {
            self.surface = surface
            self.budget = budget
            self.read = read
        }

        /// Every element is asked once and counts once.
        mutating func ask(_ node: Node) throws(Stop) -> Element<Node> {
            try budget.checkTime()
            if let element = known[node] { return element }
            try budget.countVisit()
            let answer = read(node)
            try budget.checkTime()
            guard let answer, !answer.role.isEmpty else { throw .elementError }
            known[node] = answer
            if ElementLayers.layer(role: answer.role, subrole: answer.subrole) != nil { throw .layer }
            if answer.isModal == true { throw .layer }
            if answer.role == "AXWindow", answer.isModal == nil { throw .uncheckedLayers }
            if answer.subrole == "AXApplicationAlert" { throw .warning }
            return answer
        }

        mutating func run(from field: Node, screens: [CGRect], otherTops: () -> [Node]?, topmost: (CGPoint) -> Node?) throws(Stop) -> Contents {
            let (chain, section) = try climb(from: field)
            try readAll(under: chain[section], parent: nil, isSection: true, field: field)
            for index in chain.indices.dropFirst(section + 1) {
                let parent = try ask(chain[index])
                note(parent, chain[index], isInSection: false)
                said.append((parent.role, parent.label))
                guard parent.listsAllChildren else { throw .cutContainer }
                for child in parent.children where child != chain[index - 1] {
                    try readAll(under: child, parent: chain[index], isSection: false, field: field)
                }
            }
            guard let tops = otherTops() else { throw .uncheckedLayers }
            // Whatever it calls itself, it may take the Return, unless the app says that it isn't modal.
            for top in tops {
                guard try ask(top).isModal != nil else { throw .uncheckedLayers }
            }
            let window = try ask(chain[chain.count - 1])
            try checkWarnings(windowTitle: window.label)
            try checkTop(is: field, window: window, screens: screens, topmost: topmost)
            let contents = try contents(field: field, section: ask(chain[section]), window: window)
            try budget.checkTime()
            return contents
        }

        /// The question can't show a warning, so none may be there. No warnings are the names it shows (the conversation, an
        /// attachment, the window) and ordinary buttons: "Delete" is one, "Delete, this can't be undone" isn't.
        func checkWarnings(windowTitle: String) throws(Stop) {
            func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
            var names: Set<String> = [], files: [String] = []
            for part in [Part.conversation, .session, .attachments] {
                for item in found[part] ?? [] {
                    if case let .text(name, _) = item.value { names.insert(trimmed(name)) }
                    if case let .list(list) = item.value { files += list.map { trimmed($0.name) } }
                }
            }
            names.formUnion(files)
            for (role, label) in said {
                let text = trimmed(label)
                guard !text.isEmpty, !names.contains(text), RiskGate.warnsAnywhere(text) else { continue }
                if ["AXWindow", "AXWebArea"].contains(role), windowTitle.contains(text) { continue }
                guard RiskGate.isOrdinaryButton(role: role, label: Self.without(files, text)) else { throw .warning }
            }
        }

        /// "Delete raport.pdf" is a Delete button, whatever the file is called.
        static func without(_ files: [String], _ label: String) -> String {
            func isApart(_ character: Character?) -> Bool { character.map { !$0.isLetter && !$0.isNumber } ?? false }
            for file in files where !file.isEmpty {
                if label.hasSuffix(file), isApart(label.dropLast(file.count).last) { return String(label.dropLast(file.count)) }
                if label.hasPrefix(file), isApart(label.dropFirst(file.count).first) { return String(label.dropFirst(file.count)) }
            }
            return label
        }

        /// The way from the field to the window, and where in it the nearest section is.
        mutating func climb(from field: Node) throws(Stop) -> (chain: [Node], section: Int) {
            var chain: [Node] = [], section: Int?
            var current = field
            while true {
                guard !chain.contains(current) else { throw .elementError }
                let element = try ask(current)
                chain.append(current)
                if element.isSection, section == nil { section = chain.count - 1 }
                if element.role == "AXWindow" { break }
                guard let parent = element.parent else { throw .elementError }
                current = parent
            }
            guard let section else { throw .noSection }
            for index in chain.indices.dropFirst() {
                let parent = try ask(chain[index])
                guard parent.children.contains(chain[index - 1]) else { throw parent.listsAllChildren ? .elementError : .cutContainer }
            }
            return (chain, section)
        }

        /// To the last element. Only a history outside the section is left closed, and only when it surely holds no layer.
        mutating func readAll(under root: Node, parent: Node?, isSection: Bool, field: Node) throws(Stop) {
            // `isContent`: what the user or the terminal wrote. Its words are shown, not judged.
            var queue: [(node: Node, parent: Node?, isContent: Bool)] = [(root, parent, false)], head = 0
            var seen: Set<Node> = [root]
            while head < queue.count {
                let (node, parent, isInContent) = queue[head]
                head += 1
                let element = try ask(node)
                if let parent, element.parent != parent { throw .elementError }
                if !isSection, element.isHistory {
                    guard element.historyHasLayers == false else { throw element.historyHasLayers == nil ? .uncheckedLayers : .layer }
                    continue
                }
                note(element, node, isInSection: isSection)
                let isOwnText = element.part?.kind == .message || element.part?.kind == .line || node == field
                let isContent = isInContent || isOwnText || element.isHistory
                if ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].contains(element.role),
                   ConsentGuard.isSensitiveField(role: element.role, subrole: element.subrole, labels: [element.label]) {
                    throw .sensitiveField
                }
                if !isContent || (node == field && !isInContent && !isText(of: element, element.label)) {
                    said.append((element.role, element.label))
                }
                guard element.listsAllChildren else { throw .cutContainer }
                for child in element.children {
                    guard seen.insert(child).inserted else { throw .elementError }
                    queue.append((child, node, isContent))
                }
            }
        }

        /// The name of a field is judged, its text isn't.
        func isText(of element: Element<Node>, _ label: String) -> Bool {
            guard case let .text(text, _)? = element.part?.value else { return false }
            return text.contains(label)
        }

        mutating func note(_ element: Element<Node>, _ node: Node, isInSection: Bool) {
            guard let part = element.part, isInSection || part.kind.mayStandOutside else { return }
            found[part.kind, default: []].append((part.value, node))
        }

        /// In the middle of what is visible of the field, the topmost element has to be the field or something in it.
        mutating func checkTop(is field: Node, window: Element<Node>, screens: [CGRect], topmost: (CGPoint) -> Node?) throws(Stop) {
            guard let frame = try ask(field).frame, let windowFrame = window.frame else { throw .noFrame }
            var visible = CGRect.zero
            for screen in screens {
                let part = frame.intersection(windowFrame).intersection(screen)
                guard !part.isNull, !part.isInfinite, part.width >= 1, part.height >= 1 else { continue }
                if part.width * part.height > visible.width * visible.height { visible = part }
            }
            guard !visible.isEmpty else { throw .noFrame }
            let top = topmost(CGPoint(x: visible.midX, y: visible.midY))
            try budget.checkTime()
            guard var current = top else { throw .unknownTop }
            var seen: Set<Node> = []
            while current != field {
                guard seen.insert(current).inserted else { throw .elementError }
                let element = try ask(current)
                guard element.role != "AXWindow", let parent = element.parent else { throw .covered }
                guard try ask(parent).children.contains(current) else { throw .elementError }
                current = parent
            }
        }

        func contents(field: Node, section: Element<Node>, window: Element<Node>) throws(Stop) -> Contents {
            func only(_ part: Part) throws(Stop) -> (value: Value, node: Node) {
                guard let values = found[part], values.count == 1 else { throw .missingPart }
                return values[0]
            }
            guard let target = known[field], !target.identity.isEmpty, !window.identity.isEmpty, !section.identity.isEmpty,
                  case let .text(name, nameIdentity) = try only(surface == .chat ? .conversation : .session).value,
                  !ObservationFormatter.clean(name, max: 1).isEmpty,
                  !ObservationFormatter.clean(nameIdentity, max: 1).isEmpty else { throw .missingPart }
            let text: String
            var attachments: [Attachment] = []
            switch surface {
            case .chat:
                let message = try only(.message)
                // Another field of the section is not what Return sends.
                guard message.node == field, case let .text(value, _) = message.value,
                      case let .list(files) = try only(.attachments).value,
                      files.allSatisfy({ !ObservationFormatter.clean($0.name, max: 1).isEmpty &&
                          !ObservationFormatter.clean($0.identity, max: 1).isEmpty }),
                      Set(files.map(\.identity)).count == files.count else { throw .missingPart }
                text = value
                attachments = files
            case .terminal:
                guard case let .text(value, _) = try only(.line).value else { throw .missingPart }
                guard !ConsentGuard.hidesInput(value) else { throw .sensitiveField }
                text = value
            }
            return Contents(name: name, nameIdentity: nameIdentity, text: text, attachments: attachments, windowTitle: window.label,
                            windowIdentity: window.identity, sectionIdentity: section.identity, fieldIdentity: target.identity,
                            fieldRole: target.role, fieldLabel: target.label, budget: budget.id)
        }
    }
}

/// What a question about one section of a window is bound to besides its fields.
public struct ConsentSection: Sendable, Equatable {
    public let surface: SectionRead.Surface
    /// The conversation or the terminal session, shown in the question.
    public let name: String
    let digest: Data
}

extension ConsentSnapshot {
    /// The question about a Return, or a paste with a line break, in one section. Nil when it would have no text to show.
    /// `pasted`: text that goes in with this yes. `replacesText`: it takes the place of what is in the field.
    public init?(section contents: SectionRead.Contents, surface: SectionRead.Surface, app: (pid: Int32, name: String, bundleID: String?),
                 operation: ConsentOperation, operationDetail: String?, rawOperationPayload: String, pasted: String? = nil,
                 replacesText: Bool = false, notes: [String] = [], salt: Data) {
        func field(_ kind: ConsentFieldKind, _ label: String, _ text: String) -> ConsentField {
            .make(kind: kind, label: label, rawValue: text, isSensitive: false, isReadable: true, salt: salt)
        }
        func hasText(_ text: String) -> Bool { !ObservationFormatter.clean(text, max: 1).isEmpty }
        var fields: [ConsentField] = []
        if !replacesText, hasText(contents.text) {
            fields.append(field(.content, pasted == nil ? "" : L10n.tr("risk.consent.message.in_field"), contents.text))
        }
        if let pasted, hasText(pasted) { fields.append(field(.content, L10n.tr("risk.consent.message.to_paste"), pasted)) }
        guard !fields.isEmpty else { return nil }
        fields += contents.attachments.map { field(.file, "", $0.name) }
        self.init(
            operation: operation, operationDetail: operationDetail, rawOperationPayload: rawOperationPayload,
            target: ConsentTargetIdentity(
                appName: app.name, bundleID: app.bundleID, pid: app.pid, windowTitle: contents.windowTitle,
                windowIdentity: contents.windowIdentity, elementRole: contents.fieldRole, elementLabel: contents.fieldLabel,
                elementIdentityKey: contents.fieldIdentity
            ),
            fields: fields, salt: salt,
            notes: (surface == .chat && contents.attachments.isEmpty ? [L10n.tr("risk.consent.note.no_attachments")] : []) + notes
        )
        // The draft is bound as it is, also when it is blank or about to be replaced.
        let bound = [contents.name, contents.nameIdentity, contents.sectionIdentity, contents.text]
            + contents.attachments.map(\.identity)
        section = ConsentSection(surface: surface, name: contents.name,
                                 digest: ConsentGuard.digest(bound.map { "\($0.utf8.count):\($0)" }.joined(), salt: salt))
    }
}
