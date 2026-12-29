import Foundation

/// Preview 11, trial 5: how much of a big window a bounded read can show. It only measures. Nothing in the app calls it, and no
/// answer of it lets an action through. The reader passes no text, only what kind of thing an element is and whether its value
/// could be read, so a report can't hold any.
public enum WindowReadProbe {
    public enum App: String, Sendable, CaseIterable { case t3Code, claude, vsCode }
    public enum Length: String, Sendable, CaseIterable { case short, long }

    public enum Surface: String, Sendable {
        case chat, terminal

        /// Everything a question about Return would have to show.
        public var parts: [Part] {
            switch self {
            case .chat: return [.conversation, .message, .attachments]
            case .terminal: return [.session, .line]
            }
        }
    }

    public enum Part: String, Sendable {
        case conversation, message, attachments, session, line

        /// What names the target may stand around the form. What is sent has to be in it.
        var mayStandOutside: Bool { self == .conversation || self == .session }
    }

    /// Whether the value of a part could be read, without the value.
    public enum Value: Sendable { case whole, cut, unreadable }

    public enum Availability: String, Sendable {
        case available, cut, unreadable, ambiguous
        /// Everything was read and it wasn't there.
        case notFound
        /// The read stopped before it was met.
        case notChecked
    }

    public enum Reason: String, Sendable {
        case timeLimit, elementLimit
        /// An element gave no answer, or the way from the field to the window broke.
        case elementError
        /// An element didn't list all its children.
        case cutContainer
        case noForm
        case protectedField
        /// A sheet, dialog, popover or menu around or above the form.
        case layer
        /// Something else is on top at the point of action.
        case covered
        /// What is on top there couldn't be told, also when the field has no visible frame.
        case unknownTop
        /// All was read, but a part is missing, cut or not the only one.
        case missingPart
    }

    public enum Place: String, Sendable {
        case insideForm, outsideForm, overlay
        /// The form wasn't known yet, or a part was found nowhere.
        case undetermined
    }

    public struct Stop: Error, Equatable, Sendable {
        public var reason: Reason
        public var place: Place

        public init(_ reason: Reason, _ place: Place) {
            self.reason = reason
            self.place = place
        }
    }

    /// One limit for the whole read, overlays included. The same numbers as `ActuationAX.consentBudget` and `maxConsentVisits`.
    public struct Limits: Sendable {
        public var nanoseconds: UInt64
        public var elements: Int

        public init(nanoseconds: UInt64 = 600_000_000, elements: Int = 120) {
            self.nanoseconds = nanoseconds
            self.elements = elements
        }
    }

    public struct Element<Node> {
        public var role: String
        public var subrole: String?
        public var parent: Node?
        public var children: [Node]
        public var listsAllChildren: Bool
        /// The form or section of the operation. The nearest one around the field counts.
        public var isForm: Bool
        public var part: (kind: Part, value: Value)?

        public init(role: String, subrole: String? = nil, parent: Node? = nil, children: [Node] = [], listsAllChildren: Bool = true,
                    isForm: Bool = false, part: (kind: Part, value: Value)? = nil) {
            self.role = role
            self.subrole = subrole
            self.parent = parent
            self.children = children
            self.listsAllChildren = listsAllChildren
            self.isForm = isForm
            self.part = part
        }
    }

    public struct Report: Equatable, Sendable {
        public var surface: Surface
        /// Nil only when every part was read whole and nothing is above the form.
        public var stop: Stop?
        public var milliseconds: Int
        /// Different elements that were asked, the one that failed included.
        public var elements: Int
        public var parts: [Part: Availability]

        /// Fixed words and numbers only.
        public func line(app: App, length: Length) -> String {
            (["app=\(app.rawValue)", "surface=\(surface.rawValue)", "length=\(length.rawValue)",
              "result=\(stop == nil ? "complete" : "stop")", "reason=\(stop?.reason.rawValue ?? "none")",
              "place=\(stop?.place.rawValue ?? "none")", "ms=\(milliseconds)", "elements=\(elements)"]
                + surface.parts.map { "\($0.rawValue)=\((parts[$0] ?? .notChecked).rawValue)" }).joined(separator: " ")
        }
    }

    /// Reads from the field up to the window, then the whole form, then the layers beside it on every level, and last what is on
    /// top at the point of action. `read` gives nil for an element without an answer, `topmost` nil when it can't be told.
    public static func run<Node: Hashable>(
        surface: Surface, field: Node, limits: Limits = Limits(),
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        read: @escaping (Node) -> Element<Node>?, topmost: () -> Node?
    ) -> Report {
        var walk = Walk(surface: surface, limits: limits, now: now, read: read)
        var stop: Stop?
        do { try walk.run(from: field, topmost: topmost) } catch { stop = error as? Stop ?? Stop(.elementError, .undetermined) }
        return Report(surface: surface, stop: stop, milliseconds: Int(walk.elapsed / 1_000_000), elements: walk.visits,
                      parts: walk.availability)
    }

    private struct Walk<Node: Hashable> {
        let surface: Surface
        let limits: Limits
        let now: () -> UInt64
        let read: (Node) -> Element<Node>?
        let start: UInt64
        var visits = 0
        var known: [Node: Element<Node>] = [:]
        var found: [Part: [(value: Value, place: Place)]] = [:]
        var hasReadAll = false

        init(surface: Surface, limits: Limits, now: @escaping () -> UInt64, read: @escaping (Node) -> Element<Node>?) {
            self.surface = surface
            self.limits = limits
            self.now = now
            self.read = read
            start = now()
        }

        var elapsed: UInt64 { now() - start }

        var availability: [Part: Availability] {
            Dictionary(uniqueKeysWithValues: surface.parts.map { part in
                let values = found[part] ?? []
                guard let first = values.first else { return (part, hasReadAll ? .notFound : .notChecked) }
                guard values.count == 1 else { return (part, .ambiguous) }
                switch first.value {
                case .whole: return (part, .available)
                case .cut: return (part, .cut)
                case .unreadable: return (part, .unreadable)
                }
            })
        }

        func checkTime(_ place: Place) throws {
            if elapsed >= limits.nanoseconds { throw Stop(.timeLimit, place) }
        }

        /// An element counts once, however many times the way leads through it.
        mutating func ask(_ node: Node, _ place: Place) throws -> Element<Node> {
            try checkTime(place)
            if let element = known[node] { return element }
            guard visits < limits.elements else { throw Stop(.elementLimit, place) }
            visits += 1
            let answer = read(node)
            // A read that ended too late is a matter of time, also when it brought nothing.
            try checkTime(place)
            guard let answer else { throw Stop(.elementError, place) }
            known[node] = answer
            return answer
        }

        func isLayer(_ element: Element<Node>) -> Bool { ElementLayers.layer(role: element.role, subrole: element.subrole) != nil }

        mutating func note(_ element: Element<Node>, _ place: Place) {
            guard let part = element.part, place == .insideForm || part.kind.mayStandOutside else { return }
            found[part.kind, default: []].append((part.value, place))
        }

        mutating func run(from field: Node, topmost: () -> Node?) throws {
            let (chain, form) = try climb(from: field)
            try readForm(chain[form])
            try readSurroundings(chain: chain, form: form)
            hasReadAll = true
            try checkTop(is: field, topmost: topmost)
            for part in surface.parts where availability[part] != .available {
                let places = found[part] ?? []
                throw Stop(.missingPart, places.count == 1 ? places[0].place : .undetermined)
            }
        }

        /// The way from the field to the window, and where in it the nearest form is.
        mutating func climb(from field: Node) throws -> (chain: [Node], form: Int) {
            var chain: [Node] = [], form: Int?
            var current = field
            while true {
                let place: Place = chain.isEmpty ? .insideForm : form == nil ? .undetermined : .outsideForm
                guard !chain.contains(current) else { throw Stop(.elementError, place) }
                let element = try ask(current, place)
                chain.append(current)
                if isLayer(element) { throw Stop(.layer, .overlay) }
                if element.isForm, form == nil { form = chain.count - 1 }
                if element.role == "AXWindow" { break }
                guard let parent = element.parent else { throw Stop(.elementError, place) }
                current = parent
            }
            guard let form else { throw Stop(.noForm, .undetermined) }
            for index in chain.indices.dropFirst() {
                let place: Place = index <= form ? .insideForm : .outsideForm
                let parent = try ask(chain[index], place)
                guard parent.children.contains(chain[index - 1]) else {
                    throw Stop(parent.listsAllChildren ? .elementError : .cutContainer, place)
                }
            }
            return (chain, form)
        }

        /// The whole form; a layer in it is read to its end, too, and then stops.
        mutating func readForm(_ form: Node) throws {
            var queue = [(form, Optional<Node>.none)], head = 0, seen: Set<Node> = [form]
            while head < queue.count {
                let (node, parent) = queue[head]
                head += 1
                let element = try ask(node, .insideForm)
                if let parent, element.parent != parent { throw Stop(.elementError, .insideForm) }
                if isLayer(element) { try readLayer(node) }
                if element.role == "AXSecureTextField" || element.subrole == "AXSecureTextField" {
                    throw Stop(.protectedField, .insideForm)
                }
                note(element, .insideForm)
                guard element.listsAllChildren else { throw Stop(.cutContainer, .insideForm) }
                for child in element.children {
                    guard seen.insert(child).inserted else { throw Stop(.elementError, .insideForm) }
                    queue.append((child, node))
                }
            }
        }

        /// The elements above the form and their children, which is where sheets and dialogs of the page and the window are. What
        /// is in an ordinary neighbour (the history of a chat) is not entered: `topmost` tells whether it covers the field.
        mutating func readSurroundings(chain: [Node], form: Int) throws {
            for index in chain.indices.dropFirst(form + 1) {
                let parent = try ask(chain[index], .outsideForm)
                note(parent, .outsideForm)
                guard parent.listsAllChildren else { throw Stop(.cutContainer, .outsideForm) }
                for child in parent.children where child != chain[index - 1] {
                    let element = try ask(child, .outsideForm)
                    if isLayer(element) { try readLayer(child) }
                    guard element.parent == chain[index] else { throw Stop(.elementError, .outsideForm) }
                    note(element, .outsideForm)
                }
            }
        }

        /// Always stops: with the problem met in the layer, or because there is one.
        mutating func readLayer(_ layer: Node) throws {
            var queue = [layer], head = 0, seen: Set<Node> = [layer]
            while head < queue.count {
                let element = try ask(queue[head], .overlay)
                head += 1
                guard element.listsAllChildren else { throw Stop(.cutContainer, .overlay) }
                queue += element.children.filter { seen.insert($0).inserted }
            }
            throw Stop(.layer, .overlay)
        }

        /// The topmost element has to be the field or something in it.
        mutating func checkTop(is field: Node, topmost: () -> Node?) throws {
            try checkTime(.overlay)
            let top = topmost()
            try checkTime(.overlay)
            guard var current = top else { throw Stop(.unknownTop, .overlay) }
            var seen: Set<Node> = []
            while current != field {
                guard seen.insert(current).inserted else { throw Stop(.elementError, .overlay) }
                let element = try ask(current, .overlay)
                if isLayer(element) { throw Stop(.layer, .overlay) }
                guard element.role != "AXWindow", let parent = element.parent else { throw Stop(.covered, .overlay) }
                guard try ask(parent, .overlay).children.contains(current) else { throw Stop(.elementError, .overlay) }
                current = parent
            }
        }
    }
}
