import Foundation

// The rules behind the private review of a skill (Preview 11, spec v6 §3). Nothing here reads a window, changes one or
// talks to a model: it gets one finished local reading and says which steps are the user's and which may be Hyperglide's.

// MARK: - Roles and labels

/// The first dictionary of fields. A name alone gives no right to change anything.
public enum SkillFieldRole: String, CaseIterable, Codable, Sendable {
    case title, tags, thumbnail, description, search

    public enum Kind: String, Sendable { case text, tags, image }

    public var kind: Kind {
        switch self {
        case .title, .description, .search: return .text
        case .tags: return .tags
        case .thumbnail: return .image
        }
    }

    /// The fixed labels in Polish and English, always compared whole.
    public var labels: [String] {
        switch self {
        case .title: return ["Tytuł", "Title"]
        case .tags: return ["Tagi", "Tags"]
        case .thumbnail: return ["Miniatura", "Thumbnail"]
        case .description: return ["Opis", "Description"]
        case .search: return ["Szukaj", "Search"]
        }
    }

    public init?(label: String) {
        guard let role = Self.allCases.first(where: { SkillLabel.matches(label, $0.labels) }) else { return nil }
        self = role
    }
}

public enum SkillLabel {
    /// Only letter case, spaces and the Unicode form are evened out.
    public static func normalized(_ name: String) -> String {
        name.lowercased().precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func matches(_ name: String, _ labels: [String]) -> Bool {
        let name = normalized(name)
        return labels.contains { normalized($0) == name }
    }
}

// MARK: - What was read

/// The protocol, host and port of a page.
public struct SkillPageSource: Hashable, Codable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int?

    public init(scheme: String, host: String, port: Int? = nil) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port ?? ["https": 443, "http": 80][scheme.lowercased()]
    }

    public var display: String { "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "") }
}

/// One local reading of the one window the user pointed to.
public struct SkillWindowReading: Equatable, Sendable {
    public enum Value: Hashable, Sendable {
        case none
        case text(String)
        case tags([String])
        /// It wasn't read to the end, or gave no answer.
        case cut, unreadable

        /// By bytes: two spellings of the same letter are two values.
        func isSame(as other: Value) -> Bool {
            switch (self, other) {
            case (.text(let a), .text(let b)): return a.utf8.elementsEqual(b.utf8)
            case (.tags(let a), .tags(let b)): return a.elementsEqual(b) { $0.utf8.elementsEqual($1.utf8) }
            default: return self == other
            }
        }
    }

    public struct Element: Equatable, Sendable {
        public var section: String
        public var role: String
        public var type: String
        public var name: String
        public var isEnabled: Bool
        public var value: Value
        /// Where a link leads. Nil when it is no link, or its address can't be read.
        public var address: String?

        public init(section: String, role: String, type: String = "", name: String, isEnabled: Bool = true, value: Value = .none,
                    address: String? = nil) {
            self.section = section
            self.role = role
            self.type = type
            self.name = name
            self.isEnabled = isEnabled
            self.value = value
            self.address = address
        }

        func isSame(as other: Element) -> Bool { self == other && value.isSame(as: other.value) }
    }

    public var windowIdentity: String
    public var appName: String
    public var bundleID: String
    public var appVersion: String
    /// Nil outside a browser.
    public var source: SkillPageSource?
    public var path: String
    public var elements: [Element]
    /// Everything in the window was read, layers included.
    public var isComplete: Bool
    /// What appeared after the previous reading of this window and is gone again, such as a short "Saved". Nil when nobody
    /// watched in between. No field is changed without a watch.
    public var passed: [Element]?

    var hasUnreadableValues: Bool {
        elements.contains { $0.value == .cut || $0.value == .unreadable }
    }

    public init(windowIdentity: String, appName: String, bundleID: String, appVersion: String, source: SkillPageSource? = nil,
                path: String = "", elements: [Element], isComplete: Bool = true, passed: [Element]? = nil) {
        self.windowIdentity = windowIdentity
        self.appName = appName
        self.bundleID = bundleID
        self.appVersion = appVersion
        self.source = source
        self.path = path
        self.elements = elements
        self.isComplete = isComplete
        self.passed = passed
    }

    var pathParts: [String] { Self.parts(of: path) }

    static func parts(of path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
    }
}

// MARK: - Known forms

/// One control that was measured to only move from one known form to another. Nothing else may ever be pressed.
public struct SkillNavigation: Hashable, Codable, Sendable {
    /// The forms it stands in and leads to, by their ids.
    public let from: String
    public let to: String
    public let section: String
    public let role: String
    public let name: String

    public init(from: String, to: String, section: String, role: String, name: String) {
        self.from = from
        self.to = to
        self.section = section
        self.role = role
        self.name = name
    }

    static let roles: Set<String> = ["tab", "disclosure", "button", "link"]
    /// These finish something in every form, so a measurement that says otherwise is not believed.
    static let finalLabels = ["Zapisz", "Save", "Opublikuj", "Publish", "Gotowe", "Done", "Zastosuj", "Apply",
                              "Utwórz", "Create", "Aktualizuj", "Update"]

    /// By the label and the role alone, before any window is looked at.
    var isHarmlessByName: Bool {
        guard Self.roles.contains(role), !SkillLabel.normalized(name).isEmpty,
              !name.unicodeScalars.contains(where: SkillDocument.isInvisibleOrControl) else { return false }
        let words = RiskGate.words(name)
        let final = Set(Self.finalLabels.flatMap(RiskGate.words))
        return !words.isEmpty && final.isDisjoint(with: words)
            && words.indices.allSatisfy { index in
                let label = words[index...].prefix(5).joined(separator: " ")
                return RiskGate.riskyLabel(UIElementInfo(id: 0, role: "AXButton", label: label, frame: .zero)) == nil
            }
    }

    func isSameControl(as other: SkillNavigation) -> Bool {
        to == other.to && section == other.section && role == other.role && name == other.name
    }
}

/// How one measured form looks before an edit, and how each of its fields saves. A form nobody measured has no profile.
public struct SkillFormProfile: Equatable, Sendable {
    /// Where it was measured. A form of our own never stands in for a real one.
    public enum Evidence: Sendable { case localForm, realApp }
    public enum SaveMode: Sendable { case manual, automatic, unknown }

    public enum Place: Equatable, Sendable {
        /// `path`: the parts of the address, `*` for any one of them and `{film}` for the film.
        case page(SkillPageSource, path: [String])
        case app(version: String)
    }

    public struct Field: Equatable, Sendable {
        public var section: [String]
        public var role: String
        public var type: String
        public var save: SaveMode
        /// Nothing of the field leaves the computer before the user saves.
        public var staysUntilSave: Bool
        /// The counter that follows this field. Its name stands in `Target.counters` too.
        public var counter: Counter?
        /// The id of this form as it was measured with a file chosen here. Nil: the user picks the file.
        public var withFile: String?

        public init(section: [String], role: String, type: String = "", save: SaveMode, staysUntilSave: Bool, counter: Counter? = nil, withFile: String? = nil) {
            self.section = section
            self.role = role
            self.type = type
            self.save = save
            self.staysUntilSave = staysUntilSave
            self.counter = counter
            self.withFile = withFile
        }
    }

    /// A note such as "15/100" in the section of its field, and what it was measured to count.
    public struct Counter: Equatable, Sendable {
        public enum Unit: Sendable { case characters, scalars, utf16 }

        public var name: [String]
        public var unit: Unit

        public init(name: [String], unit: Unit) {
            self.name = name
            self.unit = unit
        }

        func count(_ text: String) -> Int {
            switch unit {
            case .characters: return text.count
            case .scalars: return text.unicodeScalars.count
            case .utf16: return text.utf16.count
            }
        }
    }

    /// A button that was measured off and that any unsaved change turns on, such as Save or Undo.
    public struct UnsavedButton: Equatable, Sendable {
        public var section: [String]
        public var name: [String]

        public init(section: [String], name: [String]) {
            self.section = section
            self.name = name
        }
    }

    /// Only the named identity controls may vary within this section.
    public struct Target: Equatable, Sendable {
        public var section: [String]
        public var film: [String]
        public var channel: [String]
        /// Beginnings of the account button's name, before the channel.
        public var account: [String]
        public var disclosure: [String]
        /// Exact labels of the measured character counter, whose numerator follows the title.
        public var counters: [String]
        public var tagLists: [String]

        public init(section: [String], film: [String], channel: [String], account: [String] = [],
                    disclosure: [String] = [], counters: [String] = [], tagLists: [String] = []) {
            self.section = section
            self.film = film
            self.channel = channel
            self.account = account
            self.disclosure = disclosure
            self.counters = counters
            self.tagLists = tagLists
        }
    }

    /// Fixed notices are part of the measured form. Editable values belong to the review.
    public struct Feature: Hashable, Sendable {
        let section, role, type, name: String
        let isEnabled: Bool
        let fixedValue: SkillWindowReading.Value?
    }

    public let id: String
    public let evidence: Evidence
    public let bundleID: String
    public let place: Place
    public let target: Target
    public let fields: [SkillFieldRole: Field]
    public let otherFieldsSave: SaveMode
    public let look: [Feature: Int]
    /// What was measured to only move around, from this form.
    public let navigation: [SkillNavigation]
    /// Together with the counter and the list of a field, all that an edit may change besides the field itself.
    public let unsaved: [UnsavedButton]
    /// Measured right after a file was chosen here. That is an unsaved change by itself, so those buttons are on.
    public let holdsFile: Bool
    private let measuredWhole: Bool

    /// `measured`: a complete reading of the form before any edit, or with `holdsFile` right after a file was chosen.
    public init(id: String, evidence: Evidence, place: Place, target: Target, fields: [SkillFieldRole: Field],
                otherFieldsSave: SaveMode, navigation: [SkillNavigation] = [], unsaved: [UnsavedButton] = [], holdsFile: Bool = false,
                measured: SkillWindowReading) {
        self.id = id
        self.evidence = evidence
        bundleID = measured.bundleID
        measuredWhole = measured.isComplete && !measured.hasUnreadableValues && Self.tagsAgree(in: measured, target: target, field: fields[.tags])
            && (unsaved.isEmpty || Self.unsavedState(measured, unsaved) == holdsFile)
        self.place = place
        self.target = target
        self.fields = fields
        self.otherFieldsSave = otherFieldsSave
        self.navigation = navigation
        self.unsaved = unsaved
        self.holdsFile = holdsFile
        look = Self.look(of: measured, without: target)
    }

    private static func tagsAgree(in reading: SkillWindowReading, target: Target, field: Field?) -> Bool {
        guard !target.tagLists.isEmpty else { return true }
        let lists = reading.elements.filter { $0.role == "list" && SkillLabel.matches($0.name, target.tagLists) }
        guard let field else { return lists.isEmpty }
        let fields = reading.elements.filter { $0.role == field.role && SkillLabel.matches($0.name, SkillFieldRole.tags.labels) }
        guard lists.count == 1, let list = lists.first, fields.count == 1, let editor = fields.first,
              SkillLabel.matches(list.section, field.section), SkillLabel.matches(editor.section, [list.section]),
              case .tags(let visible) = list.value, case .tags(let current) = editor.value else { return false }
        return visible.map { Array($0.utf8) } == current.map { Array($0.utf8) }
    }

    static func look(of reading: SkillWindowReading, without target: Target) -> [Feature: Int] {
        var result: [Feature: Int] = [:]
        for element in reading.elements {
            if SkillLabel.matches(element.section, target.section) {
                if element.role == "note", SkillLabel.matches(element.name, target.film + target.channel) { continue }
                if element.role == "button", SkillLabel.matches(element.name, target.disclosure)
                    || target.account.contains(where: { !$0.isEmpty && element.name.hasPrefix($0) }) { continue }
            }
            var fixed: SkillWindowReading.Value? = element.value
            if element.role == "textbox" || element.role == "tagfield"
                || (element.role == "list" && SkillLabel.matches(element.name, target.tagLists)) {
                fixed = nil
            } else if element.role == "note", SkillLabel.matches(element.name, target.counters),
                      case .text(let count) = element.value, count.range(of: #"^[0-9]+/[0-9]+$"#, options: .regularExpression) != nil {
                fixed = .text(String(count.drop(while: { $0.isNumber })))
            }
            result[Feature(section: SkillLabel.normalized(element.section), role: element.role, type: element.type,
                           name: SkillLabel.normalized(element.name), isEnabled: element.isEnabled,
                           fixedValue: fixed), default: 0] += 1
        }
        return result
    }

    private static func isUnsavedButton(_ element: SkillWindowReading.Element, _ unsaved: [UnsavedButton]) -> Bool {
        element.role == "button" && unsaved.contains { SkillLabel.matches(element.section, $0.section) && SkillLabel.matches(element.name, $0.name) }
    }

    private static func unsavedState(_ reading: SkillWindowReading, _ unsaved: [UnsavedButton]) -> Bool? {
        let states = Set(reading.elements.filter { isUnsavedButton($0, unsaved) }.map(\.isEnabled))
        return states.count == 1 ? states.first : nil
    }

    /// Whether the form says that something in it waits to be saved. Nil when it has no such button, or they disagree.
    func hasUnsavedEdit(_ reading: SkillWindowReading) -> Bool? { Self.unsavedState(reading, unsaved) }

    /// The look of the form, with the buttons of an unsaved change off, as they were measured. With a file they were measured on,
    /// so a form that shows a file and nothing left to save is another one.
    private func restingLook(of reading: SkillWindowReading) -> [Feature: Int] {
        guard !holdsFile, hasUnsavedEdit(reading) == true else { return Self.look(of: reading, without: target) }
        var resting = reading
        for index in resting.elements.indices where Self.isUnsavedButton(resting.elements[index], unsaved) { resting.elements[index].isEnabled = false }
        return Self.look(of: resting, without: target)
    }

    /// Without the buttons of an unsaved change, which any edit turns on.
    private var ownLook: [Feature: Int] {
        look.filter { feature, _ in
            !(feature.role == "button" && unsaved.contains { SkillLabel.matches(feature.section, $0.section) && SkillLabel.matches(feature.name, $0.name) })
        }
    }

    /// The control itself has to show that a file was chosen. Save going on could come from any other edit.
    func showsFile(against start: SkillFormProfile) -> Bool { ownLook != start.ownLook }

    /// Exactly this form, before an edit or with one that isn't saved.
    func isLook(of reading: SkillWindowReading) -> Bool { restingLook(of: reading) == look }

    func containsOnlyMeasuredElements(_ reading: SkillWindowReading) -> Bool {
        restingLook(of: reading).allSatisfy { $0.value <= look[$0.key, default: 0] }
    }

    /// The whole form as it has to stand after this edit: the field, what was measured to follow it, and nothing else.
    func reading(_ before: SkillWindowReading, after change: SkillFieldEdit.Change, of role: SkillFieldRole) -> SkillWindowReading? {
        guard let field = fields[role], let old = matchedField(role, in: before)?.value, let value = change.result(from: old) else { return nil }
        var after = before
        for (index, element) in before.elements.enumerated() {
            if element.role == field.role, SkillLabel.matches(element.name, role.labels) {
                after.elements[index].value = value
            } else if role == .tags, element.role == "list", SkillLabel.matches(element.name, target.tagLists) {
                after.elements[index].value = value
            } else if Self.isUnsavedButton(element, unsaved) {
                after.elements[index].isEnabled = true
            } else if let counter = field.counter, element.role == "note", SkillLabel.matches(element.name, counter.name),
                      SkillLabel.matches(element.section, field.section) {
                guard case .text(let text) = value, case .text(let shown) = element.value, let slash = shown.firstIndex(of: "/") else { return nil }
                after.elements[index].value = .text("\(counter.count(text))\(shown[slash...])")
            }
        }
        return after
    }

    func matchedField(_ role: SkillFieldRole, in reading: SkillWindowReading) -> SkillWindowReading.Element? {
        guard let field = fields[role] else { return nil }
        let matches = reading.elements.filter { $0.role == field.role && SkillLabel.matches($0.name, role.labels) }
        guard matches.count == 1, let match = matches.first, match.type == field.type,
              SkillLabel.matches(match.section, field.section) else { return nil }
        return match
    }

    func isPlace(of reading: SkillWindowReading) -> Bool {
        guard measuredWhole, !id.isEmpty, !bundleID.isEmpty, reading.bundleID == bundleID,
              Self.tagsAgree(in: reading, target: target, field: fields[.tags]) else { return false }
        switch place {
        case .app(let version): return !version.isEmpty && reading.source == nil && reading.appVersion == version
        case .page: return isPage(source: reading.source, path: reading.path)
        }
    }

    /// Whether this form stands at that address.
    func isPage(source found: SkillPageSource?, path address: String) -> Bool {
        switch place {
        case .app: return false
        case .page(let source, let path):
            let parts = SkillWindowReading.parts(of: address)
            guard found == source, !source.host.isEmpty, !source.scheme.isEmpty,
                  address.hasPrefix("/"), parts.count == path.count else { return false }
            return zip(path, parts).allSatisfy { pattern, part in
                guard !part.isEmpty, part != ".", part != ".." else { return false }
                if pattern == "*" || pattern == "{film}" {
                    return part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                        || (97...122).contains($0) || $0 == 45 || $0 == 95 }
                }
                return pattern == part
            }
        }
    }

    /// The film and the channel. More than one of either is a conflict.
    func names(in reading: SkillWindowReading) -> (films: Set<String>, channels: Set<String>) {
        let around = reading.elements.filter { SkillLabel.matches($0.section, target.section) }
        func texts(_ labels: [String]) -> Set<String> {
            Set(around.compactMap { element in
                guard SkillLabel.matches(element.name, labels), case .text(let text) = element.value else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            })
        }
        var films = texts(target.film), channels = texts(target.channel)
        if case .page(_, let path) = place, let index = path.firstIndex(of: "{film}"), reading.pathParts.indices.contains(index) {
            films.insert(reading.pathParts[index])
        }
        for element in around {
            for prefix in target.account where element.name.hasPrefix(prefix) {
                let channel = element.name.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !channel.isEmpty { channels.insert(channel) }
            }
        }
        return (films, channels)
    }
}

public struct SkillFormCatalogue: Sendable {
    public var profiles: [SkillFormProfile]
    public var accepting: Set<SkillFormProfile.Evidence>

    public init(profiles: [SkillFormProfile], accepting: Set<SkillFormProfile.Evidence>) {
        self.profiles = profiles
        self.accepting = accepting
    }

    /// Empty until a real form is measured with the user's consent (ticket 10). Until then every edit is the user's.
    public static let production = SkillFormCatalogue(profiles: [], accepting: [.realApp])

    enum Match {
        case known(SkillFormProfile)
        /// Everything that is there belongs to a known form, but some of it is missing.
        case folded(SkillFormProfile)
        /// `near`: the known form in the same place it looks most like. It only helps to name what is wrong.
        case unknown(near: SkillFormProfile?)
    }

    func match(_ reading: SkillWindowReading) -> Match {
        let near = profiles.filter { accepting.contains($0.evidence) && $0.isPlace(of: reading) }
        let same = near.filter { $0.isLook(of: reading) }
        if let first = same.first {
            // Forms that look the same must also save and lead the same, or nothing is known about this one.
            return same.allSatisfy { $0.fields == first.fields && $0.target == first.target && $0.otherFieldsSave == first.otherFieldsSave
                && $0.unsaved == first.unsaved && $0.holdsFile == first.holdsFile && $0.navigation.elementsEqual(first.navigation) { $0.isSameControl(as: $1) } }
                ? .known(first) : .unknown(near: first)
        }
        let folded = near.first { $0.containsOnlyMeasuredElements(reading) }
        if let folded { return .folded(folded) }
        func shared(_ profile: SkillFormProfile) -> Int {
            SkillFormProfile.look(of: reading, without: profile.target).reduce(0) { $0 + min($1.value, profile.look[$1.key, default: 0]) }
        }
        return .unknown(near: near.max { shared($0) < shared($1) })
    }

    /// The one accepted form with this id.
    func profile(_ id: String) -> SkillFormProfile? {
        let found = profiles.filter { accepting.contains($0.evidence) && $0.id == id }
        return found.count == 1 ? found[0] : nil
    }

    /// The form that comes after a picture was chosen in this one. Nil: only the user picks the file.
    func formWithFile(from start: SkillFormProfile) -> SkillFormProfile? {
        guard profile(start.id) != nil, start.savesOnlyByHand, let field = start.fields[.thumbnail], field.role == "button", field.staysUntilSave,
              let id = field.withFile, id != start.id, let next = profile(id), next.savesOnlyByHand, next.isSamePlace(as: start),
              !start.holdsFile, next.holdsFile, next.place == start.place, next.unsaved == start.unsaved,
              next.showsFile(against: start), start.offersThumbnail(field) else { return nil }
        return next
    }

    /// Every measured way around, from the form in front onwards. Only between forms that save nothing by themselves.
    func ways(from start: SkillFormProfile) -> [SkillNavigation] {
        guard profile(start.id) != nil, start.savesOnlyByHand else { return [] }
        var result: [SkillNavigation] = [], seen = [start.id], waiting = [start]
        while !waiting.isEmpty {
            let form = waiting.removeFirst()
            for way in form.navigation {
                guard way.from == form.id, way.to != form.id, way.isHarmlessByName, form.offers(way), !result.contains(way),
                      let next = profile(way.to), next.savesOnlyByHand, next.isSamePlace(as: start) else { continue }
                if case .page(_, let path) = next.place, path.contains("*") { continue }
                result.append(way)
                if !seen.contains(next.id) {
                    seen.append(next.id)
                    waiting.append(next)
                }
            }
        }
        return result
    }
}

private extension SkillFormProfile {
    var savesOnlyByHand: Bool { measuredWhole && otherFieldsSave == .manual && fields.values.allSatisfy { $0.save == .manual } }

    /// The same app, and in a browser the same protocol, host and port.
    func isSamePlace(as other: SkillFormProfile) -> Bool {
        guard bundleID == other.bundleID, target == other.target else { return false }
        switch (place, other.place) {
        case (.app(let a), .app(let b)): return a == b
        case (.page(let a, _), .page(let b, _)): return a == b
        default: return false
        }
    }

    func offersThumbnail(_ field: Field) -> Bool {
        let same = look.filter { $0.key.role == field.role && SkillLabel.matches($0.key.name, SkillFieldRole.thumbnail.labels) }
        guard same.count == 1, let (control, count) = same.first else { return false }
        return count == 1 && SkillLabel.matches(control.section, field.section) && control.type == field.type && control.isEnabled
            && SkillLabel.normalized(control.type) != "submit"
    }

    /// The control was there once, enabled, and submits nothing.
    func offers(_ way: SkillNavigation) -> Bool {
        let same = look.filter { $0.key.role == way.role && $0.key.name == SkillLabel.normalized(way.name) }
        guard same.count == 1, let (control, count) = same.first else { return false }
        return count == 1 && control.section == SkillLabel.normalized(way.section) && control.isEnabled && SkillLabel.normalized(control.type) != "submit"
    }
}

// MARK: - The request

/// What the user, or an agent on their behalf, asks for. Shown word for word and treated as data, never as an order.
public struct SkillReviewRequest: Equatable, Codable, Sendable {
    public enum Origin: Equatable, Codable, Sendable {
        case library
        /// A draft that isn't saved.
        case draft
        case agent(name: String)

        public var isAgent: Bool {
            if case .agent = self { return true }
            return false
        }
    }

    public struct Argument: Equatable, Codable, Sendable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// The goal and the arguments together. More is refused whole, never cut.
    public static let maxBytes = 4096

    public let origin: Origin
    public var goal: String
    public let arguments: [Argument]

    public init(origin: Origin = .library, goal: String = "", arguments: [Argument] = []) {
        self.origin = origin
        self.goal = goal
        self.arguments = arguments
    }

    public var byteCount: Int { arguments.reduce(goal.utf8.count) { $0 + $1.name.utf8.count + $1.value.utf8.count } }
    public var isTooLong: Bool { byteCount > Self.maxBytes }
}

/// The AI that would get the skill after a start.
public struct SkillRecipient: Equatable, Codable, Sendable {
    public let provider: String
    public let model: String
    /// Tells two accounts with the same names apart, so an OK for one never counts for the other. Never shown or sent.
    public let account: String?

    public init(provider: String, model: String, account: String? = nil) {
        self.provider = provider
        self.model = model
        self.account = account
    }
}

public enum SkillTagsChoice: String, CaseIterable, Codable, Sendable {
    case add, replace

    /// An empty result never removes anything, so `replace` with nothing new keeps the old list.
    public func result(old: [String], new: [String]) -> [String] {
        guard !new.isEmpty else { return old }
        return self == .replace ? new : old + new.filter { !old.contains($0) }
    }
}

// MARK: - The plan

/// Why Hyperglide may not edit this form at all.
public enum SkillReviewBlocker: Hashable, Codable, Sendable {
    case incompleteRead
    case wrongApp
    case unknownForm
    case otherFieldMaySave
    /// The fields that are asked for and not there. Empty when another part of the form is folded.
    case foldedForm([SkillFieldRole])
    case missingFilm, missingChannel
    /// The address and the panel disagree.
    case targetConflict
    /// Another film, channel, page or app than at the first check.
    case targetChanged
    case ambiguousField(SkillFieldRole)
    case unknownField(SkillFieldRole)
    case savesItself(SkillFieldRole)
    case unknownSave(SkillFieldRole)
    case sendsBeforeSave(SkillFieldRole)
    case unreadableValue(SkillFieldRole)

    public var role: SkillFieldRole? {
        switch self {
        case .ambiguousField(let role), .unknownField(let role), .savesItself(let role), .unknownSave(let role),
             .sendsBeforeSave(let role), .unreadableValue(let role): return role
        default: return nil
        }
    }
}

/// What a review is about. A part stays nil until it was seen once.
public struct SkillReviewTarget: Equatable, Codable, Sendable {
    public var bundleID: String
    public var source: SkillPageSource?
    public var path: String
    public var film: String?
    public var channel: String?

    func contradicts(_ earlier: SkillReviewTarget) -> Bool {
        func differ(_ a: String?, _ b: String?) -> Bool { a != nil && b != nil && a != b }
        return bundleID != earlier.bundleID || source != earlier.source || path != earlier.path
            || differ(film, earlier.film) || differ(channel, earlier.channel)
    }

    /// This target with the parts that were seen only earlier.
    public func filled(from earlier: SkillReviewTarget) -> SkillReviewTarget {
        SkillReviewTarget(bundleID: bundleID, source: source, path: path, film: film ?? earlier.film, channel: channel ?? earlier.channel)
    }
}

/// Everything the private review shows after one check. `digest` changes with any part of it, so a start can be tied to
/// exactly what the user saw.
public struct SkillReviewPlan: Equatable, Sendable {
    public enum Owner: String, Codable, Sendable { case user, hyperglide }

    public enum Shown: Equatable, Codable, Sendable {
        /// Not read, or not something to show.
        case unknown
        case text(String)
        case tags([String])
        case image(SkillImageRecord)

        public var isEmpty: Bool {
            switch self {
            case .unknown, .image: return false
            case .text(let text): return text.isEmpty
            case .tags(let tags): return tags.isEmpty
            }
        }

        /// By bytes: two spellings of the same letter are two values.
        func isSame(as other: Shown) -> Bool {
            switch (self, other) {
            case (.text(let a), .text(let b)): return a.utf8.elementsEqual(b.utf8)
            case (.tags(let a), .tags(let b)): return a.map { Array($0.utf8) } == b.map { Array($0.utf8) }
            case (.image(let a), .image(let b)): return a == b
            default: return false
            }
        }
    }

    public enum Reason: Equatable, Codable, Sendable {
        case noData, chooseTags, pickFile, sendsFile, sendsText, unknownData, unsafeText, lastStep, unchanged
        /// The value is known and safe, but this version of Hyperglide types nothing in a run.
        case typeYourself
        /// Hyperglide gives the form a private copy of the approved picture.
        case givesFile
        case blocked(SkillReviewBlocker)
    }

    public struct Step: Equatable, Codable, Sendable {
        public enum Subject: Equatable, Codable, Sendable {
            /// A control that only moves around the form.
            case navigation(SkillNavigation)
            case field(SkillFieldRole)
            /// Data named by the skill that is not in the dictionary.
            case other(String)
            case finish
        }

        public let subject: Subject
        public let owner: Owner
        public let reason: Reason?
        public let now: Shown
        /// Nil: the step has no value to put in.
        public let after: Shown?
        public fileprivate(set) var fieldLocation: String?

        public var navigation: SkillNavigation? {
            if case .navigation(let way) = subject { return way }
            return nil
        }
    }

    public let skillName: String
    public let revision: Int
    public let skillDigest: String
    public let request: SkillReviewRequest
    public let recipient: SkillRecipient
    public let windowIdentity: String
    public let appName: String
    public let appVersion: String
    public let target: SkillReviewTarget
    public let formID: String?
    public let blockers: [SkillReviewBlocker]
    public let steps: [Step]
    public let digest: String

    public var needsTagsChoice: Bool { steps.contains { $0.reason == .chooseTags } }
    /// The fields Hyperglide would really change.
    public var changedByHyperglide: [Step] { steps.filter { $0.owner == .hyperglide && $0.reason != .unchanged && $0.navigation == nil } }
    /// The only controls a run may press.
    public var navigation: [SkillNavigation] { steps.compactMap(\.navigation) }
    /// The only values a run may put in, and only in the form of this review. The model knows the role and the number, never the value.
    /// A picture is none of them: it goes only through its own command.
    public var materials: [Material] {
        let first = navigation.count + 1
        return changedByHyperglide.filter { $0.subject != .field(.thumbnail) }.enumerated().compactMap { index, step in
            guard case .field(let role) = step.subject, let value = step.after, value != .unknown, !value.isEmpty else { return nil }
            return Material(role: role, number: first + index, value: value)
        }
    }
    /// The only picture a run may give to the form.
    public var attachment: SkillImageRecord? {
        for step in steps where step.subject == .field(.thumbnail) && step.owner == .hyperglide {
            if case .image(let record) = step.after { return record }
        }
        return nil
    }
    /// Something is left for Hyperglide.
    public var hasWork: Bool { !navigation.isEmpty || !materials.isEmpty || attachment != nil }
    /// The review is complete and there is something to do.
    public var canStart: Bool { blockers.isEmpty && !needsTagsChoice && hasWork }

    public struct Material: Equatable, Sendable {
        public let role: SkillFieldRole
        /// Counted on from the controls, so no number means two things.
        public let number: Int
        public let value: Shown
    }

    public var publicSummary: SkillPublicSummary {
        let source: SkillPublicSummary.Source
        switch request.origin {
        case .library: source = .library
        case .draft: source = .draft
        case .agent: source = .agent
        }
        return SkillPublicSummary(source: source, materials: steps.filter { $0.after != nil }.count)
    }

    /// Fields whose value in the window was known before and is another one now.
    public func fieldsChanged(since earlier: SkillReviewPlan) -> [SkillFieldRole] {
        steps.compactMap { step in
            guard case .field(let role) = step.subject, step.now != .unknown,
                  let old = earlier.steps.first(where: { $0.subject == step.subject }), old.now != .unknown,
                  !old.now.isSame(as: step.now) else { return nil }
            return role
        }
    }

    // MARK: Making one

    /// `data`: what the user typed for each role. `bound`: the target of the earlier checks of the same review.
    /// `fillsFields`: whether a run could type the values. If not, those steps are the user's.
    /// `image`: the picture the user chose here. `givesFiles`: whether a run could give it to a file sheet.
    public init(skill: SkillRevisionRecord, request: SkillReviewRequest, recipient: SkillRecipient, reading: SkillWindowReading,
                bound: SkillReviewTarget?, data: [SkillFieldRole: String], tagsChoice: SkillTagsChoice?, catalogue: SkillFormCatalogue,
                fillsFields: Bool = true, image: SkillImageRecord? = nil, givesFiles: Bool = false) {
        let needs = Self.needs(of: skill.assignments)
        let form = Form(reading: reading, needs: needs.roles, filled: Set(data.filter { !Self.isBlank($0) }.keys),
                        apps: skill.assignments.apps, bound: bound, catalogue: catalogue)
        let ways = form.blockers.isEmpty ? form.profile.map(catalogue.ways) ?? [] : []
        var steps = ways.map {
            Step(subject: .navigation($0), owner: .hyperglide, reason: nil, now: .unknown, after: nil, fieldLocation: $0.section + " → " + $0.name)
        }
        let canGive = givesFiles && form.profile.flatMap(catalogue.formWithFile) != nil
        steps += needs.roles.map {
            $0.kind == .image ? form.imageStep($0, image: image, canGive: canGive)
                : form.step($0, text: data[$0] ?? "", tagsChoice: tagsChoice, fillsFields: fillsFields)
        }
        steps += needs.others.map { Step(subject: .other($0), owner: .user, reason: .unknownData, now: .unknown, after: nil) }
        steps.append(Step(subject: .finish, owner: .user, reason: .lastStep, now: .unknown, after: nil))

        skillName = skill.skillName
        revision = skill.revision
        skillDigest = skill.combinedDigest
        self.request = request
        self.recipient = recipient
        windowIdentity = reading.windowIdentity
        appName = reading.appName
        appVersion = reading.appVersion
        target = form.target
        formID = form.profile?.id
        blockers = form.blockers
        self.steps = steps
        digest = Bound(skillName: skillName, revision: revision, skillDigest: skillDigest, request: request, recipient: recipient,
                       windowIdentity: windowIdentity, appName: appName, appVersion: appVersion, target: target,
                       data: Dictionary(uniqueKeysWithValues: data.map { ($0.key.rawValue, $0.value) }), tagsChoice: tagsChoice,
                       formID: formID, blockers: blockers, steps: steps).digest
    }

    /// The roles a skill asks for, in its own order, and the rest of what it names.
    public static func needs(of assignments: SkillLocalAssignments) -> (roles: [SkillFieldRole], others: [String]) {
        var roles: [SkillFieldRole] = [], others: [String] = []
        for name in assignments.requiredData {
            if let role = SkillFieldRole(label: name) {
                if !roles.contains(role) { roles.append(role) }
            } else {
                others.append(name)
            }
        }
        return (roles, others)
    }

    private static func isBlank(_ entry: (key: SkillFieldRole, value: String)) -> Bool {
        entry.key.kind == .tags ? SkillLocalAssignments.parseList(entry.value).isEmpty
            : entry.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct Bound: Encodable {
        var version = "skill-review-v1"
        let skillName: String, revision: Int, skillDigest: String
        let request: SkillReviewRequest, recipient: SkillRecipient
        let windowIdentity: String, appName: String, appVersion: String
        let target: SkillReviewTarget, data: [String: String], tagsChoice: SkillTagsChoice?, formID: String?
        let blockers: [SkillReviewBlocker], steps: [Step]

        var digest: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            // Strings, numbers and enums only: encoding them can't fail.
            return SkillFolderManifest.sha256Hex(try! encoder.encode(self))
        }
    }

    /// The form in front, matched against the known ones.
    private struct Form {
        let reading: SkillWindowReading
        let profile: SkillFormProfile?
        let target: SkillReviewTarget
        let blockers: [SkillReviewBlocker]

        init(reading: SkillWindowReading, needs: [SkillFieldRole], filled: Set<SkillFieldRole>, apps: [String],
             bound: SkillReviewTarget?, catalogue: SkillFormCatalogue) {
            var found: [SkillReviewBlocker] = []
            if !reading.isComplete || reading.windowIdentity.isEmpty || reading.hasUnreadableValues { found.append(.incompleteRead) }
            if !apps.isEmpty, !SkillLabel.matches(reading.appName, apps), !SkillLabel.matches(reading.bundleID, apps) { found.append(.wrongApp) }

            /// By the whole label and the role, wherever they stand in the window.
            func controls(_ role: SkillFieldRole, _ field: SkillFormProfile.Field) -> [SkillWindowReading.Element] {
                reading.elements.filter { $0.role == field.role && SkillLabel.matches($0.name, role.labels) }
            }

            let known: SkillFormProfile?, near: SkillFormProfile?
            switch catalogue.match(reading) {
            case .known(let profile):
                (known, near) = (profile, profile)
            case .folded(let profile):
                (known, near) = (nil, profile)
                found.append(.foldedForm(needs.filter { role in profile.fields[role].map { controls(role, $0).isEmpty } ?? false }))
            case .unknown(let profile):
                (known, near) = (nil, profile)
                if reading.isComplete { found.append(.unknownForm) }
            }

            var seen = SkillReviewTarget(bundleID: reading.bundleID, source: reading.source, path: reading.path)
            if let near {
                let names = near.names(in: reading)
                if names.films.count > 1 || names.channels.count > 1 {
                    found.append(.targetConflict)
                } else {
                    seen.film = names.films.first
                    seen.channel = names.channels.first
                    if !found.contains(.unknownForm) {
                        if seen.film == nil { found.append(.missingFilm) }
                        if seen.channel == nil { found.append(.missingChannel) }
                    }
                }
            }
            if let bound, seen.contradicts(bound) { found.append(.targetChanged) }

            for role in needs {
                let matches = near?.fields[role].map { controls(role, $0) } ?? []
                if matches.count > 1 { found.append(.ambiguousField(role)) }
                guard let known, matches.count <= 1 else { continue }
                guard let field = known.fields[role], let control = matches.first, control.isEnabled, control.type == field.type,
                      SkillLabel.matches(control.section, field.section) else {
                    found.append(.unknownField(role))
                    continue
                }
                guard filled.contains(role), role.kind != .image else { continue }
                if Self.shown(control, role) == .unknown { found.append(.unreadableValue(role)) }
                if !field.staysUntilSave { found.append(.sendsBeforeSave(role)) }
            }
            if let known {
                if known.otherFieldsSave != .manual { found.append(.otherFieldMaySave) }
                // One field that saves itself may take the others with it, so it counts also when nobody asked for it.
                for role in SkillFieldRole.allCases {
                    switch known.fields[role]?.save {
                    case .automatic: found.append(.savesItself(role))
                    case .unknown: found.append(.unknownSave(role))
                    case .manual, nil: break
                    }
                }
            }
            self.reading = reading
            profile = known
            target = seen
            blockers = found
        }

        static func shown(_ element: SkillWindowReading.Element, _ role: SkillFieldRole) -> Shown {
            switch (role.kind, element.value) {
            case (.text, .text(let text)): return .text(text)
            case (.tags, .tags(let tags)): return .tags(tags)
            default: return .unknown
            }
        }

        func step(_ role: SkillFieldRole, text: String, tagsChoice: SkillTagsChoice?, fillsFields: Bool) -> Step {
            let control = profile?.matchedField(role, in: reading)
            let now = control.map { Self.shown($0, role) } ?? .unknown
            func step(_ owner: Owner, _ reason: Reason?, after: Shown? = nil) -> Step {
                Step(subject: .field(role), owner: owner, reason: reason, now: now, after: after,
                     fieldLocation: control.map { $0.section + " → " + $0.name })
            }
            let sendsEarly = profile?.fields[role]?.staysUntilSave == false
            guard !SkillReviewPlan.isBlank((role, text)) else { return step(.user, sendsEarly ? .sendsText : .noData) }

            let after: Shown
            if role.kind == .tags {
                let new = SkillLocalAssignments.parseList(text)
                // Without the old list nobody can say what the field would hold in the end.
                guard case .tags(let old) = now, old.isEmpty || tagsChoice != nil else {
                    return step(.user, blocker(for: role).map(Reason.blocked) ?? .chooseTags, after: .unknown)
                }
                after = .tags((tagsChoice ?? .add).result(old: old, new: new))
            } else {
                after = .text(text)
            }
            if Self.isUnsafe(after, role) { return step(.user, .unsafeText, after: after) }
            if let blocker = blocker(for: role) { return step(.user, .blocked(blocker), after: after) }
            if now.isSame(as: after) { return step(fillsFields ? .hyperglide : .user, .unchanged, after: after) }
            return fillsFields ? step(.hyperglide, nil, after: after) : step(.user, .typeYourself, after: after)
        }

        /// A page that sends the file before the user saves gets it only from the user.
        func imageStep(_ role: SkillFieldRole, image: SkillImageRecord?, canGive: Bool) -> Step {
            let control = profile?.matchedField(role, in: reading)
            func step(_ owner: Owner, _ reason: Reason) -> Step {
                Step(subject: .field(role), owner: owner, reason: reason, now: .unknown, after: image.map(Shown.image),
                     fieldLocation: control.map { $0.section + " → " + $0.name })
            }
            if profile?.fields[role]?.staysUntilSave == false { return step(.user, .sendsFile) }
            guard image != nil else { return step(.user, .pickFile) }
            if let blocker = blocker(for: role) { return step(.user, .blocked(blocker)) }
            return canGive && control != nil ? step(.hyperglide, .givesFile) : step(.user, .pickFile)
        }

        /// Any reason stops every edit. The field's own reason says more than the first one.
        private func blocker(for role: SkillFieldRole) -> SkillReviewBlocker? {
            blockers.first { $0.role == role } ?? blockers.first
        }

        /// A control character could work as a key: a line break confirms many one-line fields.
        private static func isUnsafe(_ value: Shown, _ role: SkillFieldRole) -> Bool {
            let texts: [String]
            switch value {
            case .unknown, .image: texts = []
            case .text(let text): texts = [text]
            case .tags(let tags): texts = tags
            }
            return texts.joined().unicodeScalars.contains {
                switch $0.properties.generalCategory {
                case .control: return !(role == .description && $0 == "\n")
                case .lineSeparator, .paragraphSeparator: return true
                default: return false
                }
            }
        }
    }
}

/// All that may stand on a card a recorder can see: a fixed name, the kind of source and a number.
public struct SkillPublicSummary: Equatable, Sendable {
    public enum Source: Sendable { case library, draft, agent }

    public let source: Source
    public let materials: Int

    public init(source: Source, materials: Int) {
        self.source = source
        self.materials = materials
    }

    public var text: String {
        switch source {
        case .library: return L10n.format("skills.review.public.library", String(materials))
        case .draft: return L10n.format("skills.review.public.draft", String(materials))
        case .agent: return L10n.format("skills.review.public.agent", String(materials))
        }
    }
}
