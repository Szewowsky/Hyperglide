import Foundation

// Ticket 10 of Preview 11: the rules and the words of the probe. Test code only. Nothing in the app reads it, and
// no form gets a profile from it: everything here was measured on a form this repo made up.

/// The three fields the first skill fills.
enum ProbeField: String, CaseIterable {
    case title, tags, thumbnail
}

/// When something happened, counted from the edit.
enum ProbeMoment: Hashable {
    case onChange
    case afterChange(seconds: Int)
    case onLeave
    case afterLeave(seconds: Int)
    case onManualSave
    /// Not once while the probe watched. This is not proof that it never happens.
    case notSeen

    var words: String {
        switch self {
        case .onChange: return "przy zmianie"
        case .afterChange(let seconds): return "\(seconds) s po zmianie"
        case .onLeave: return "po opuszczeniu pola"
        case .afterLeave(let seconds): return "\(seconds) s po opuszczeniu"
        case .onManualSave: return "przy ręcznym zapisie"
        case .notSeen: return "nie zaobserwowano"
        }
    }
}

enum ProbeSaveMode: String {
    case manual = "ręczny", automatic = "automatyczny", unknown = "nieznany"
}

/// A difference between two looks at the form, named without the text that changed.
enum ProbeChange: String, CaseIterable {
    case counter = "licznik znaków", tagList = "lista tagów", fileChosen = "nazwa stanu pliku", preview = "podgląd miniatury"
    case saveEnabled = "„Zapisz” aktywne", undoEnabled = "„Cofnij zmiany” aktywne"
    case saveDisabled = "„Zapisz” nieaktywne", undoDisabled = "„Cofnij zmiany” nieaktywne"
    case saved = "sygnał „Zapisano”", notSaved = "sygnał „Nie zapisano”"
    case other = "inna zmiana"

    /// What an edit may change in a form that saves by hand. Any other change stops the work.
    static let expectedAfterEdit: [ProbeField: Set<ProbeChange>] = [
        .title: [.counter, .saveEnabled, .undoEnabled],
        .tags: [.tagList, .saveEnabled, .undoEnabled],
        .thumbnail: [.fileChosen, .preview, .saveEnabled, .undoEnabled],
    ]

    static func mayGoOn(after changes: Set<ProbeChange>, of field: ProbeField) -> Bool {
        changes.isSubset(of: expectedAfterEdit[field] ?? [])
    }
}

// MARK: - What can be seen

/// One control or text of the form, as something outside the page could see it. The role comes from the page's markup;
/// what macOS accessibility reports for a real browser is not measured here.
struct ProbeElement: Decodable, Hashable {
    let section: String
    let role: String
    let type: String
    let name: String
    let enabled: Bool
    let text: String
    var entries: [String]? = nil
}

struct ProbeView: Decodable {
    let scheme: String
    let path: String
    let elements: [ProbeElement]
}

/// The fixed labels, whole and in both languages.
enum ProbeLabels {
    static let fields: [ProbeField: Set<String>] = [
        .title: ["Tytuł", "Title"], .tags: ["Tagi", "Tags"], .thumbnail: ["Miniatura", "Thumbnail"],
    ]
    static let roles: [ProbeField: String] = [.title: "textbox", .tags: "textbox", .thumbnail: "button"]
    static let context: Set<String> = ["Film i kanał", "Video and channel"]
    static let filmID: Set<String> = ["Identyfikator filmu", "Video ID"]
    static let channel: Set<String> = ["Kanał", "Channel"]
    static let account = ["Konto: ", "Account: "]
    static let counter: Set<String> = ["Licznik znaków", "Character count"]
    static let tagList: Set<String> = ["Dodane tagi", "Added tags"]
    static let file: Set<String> = ["Plik miniatury", "Thumbnail file"]
    static let preview: Set<String> = ["Podgląd miniatury", "Thumbnail preview"]
    static let save: Set<String> = ["Zapisz", "Save"]
    static let undo: Set<String> = ["Cofnij zmiany", "Undo changes"]
    static let state: Set<String> = ["Stan zapisu", "Save status"]
    static let saved: Set<String> = ["Zapisano", "Saved"]
    static let notSaved: Set<String> = ["Nie zapisano", "Not saved"]

    /// Only letter case, spaces and the Unicode form are evened out. The whole name is compared, never a part of it.
    static func normalized(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func matches(_ name: String, _ labels: Set<String>) -> Bool {
        labels.contains { normalized($0) == normalized(name) }
    }
}

extension ProbeView {
    /// The one control for a field. None or two: the step is the user's.
    func control(for field: ProbeField) -> ProbeElement? {
        let found = elements.filter {
            $0.role == ProbeLabels.roles[field] && !ProbeLabels.matches($0.section, ProbeLabels.context)
                && ProbeLabels.matches($0.name, ProbeLabels.fields[field] ?? [])
        }
        return found.count == 1 ? found[0] : nil
    }

    /// What tells one form from another before anything is changed: where the page comes from, and its sections, roles
    /// and fixed names. Without the film, the channel and any value.
    var fingerprint: Set<String> {
        var parts = path.split(separator: "/").map(String.init)
        if parts.count == 3 { parts[1] = "*" }
        var result: Set<String> = ["\(scheme):/\(parts.joined(separator: "/"))"]
        for element in elements where !ProbeLabels.matches(element.section, ProbeLabels.context) {
            result.insert([element.section, element.role, element.type, element.name, element.enabled ? "on" : "off"]
                .joined(separator: "|"))
        }
        return result
    }

    /// The differences an edit made. Anything without a name of its own is `.other`, so that it stops the work.
    func changes(since before: ProbeView) -> Set<ProbeChange> {
        var result: Set<ProbeChange> = []
        if path != before.path || scheme != before.scheme { result.insert(.other) }
        for element in Set(elements).symmetricDifference(before.elements) {
            // The old half of a changed element says nothing more than the new half.
            let isNew = elements.contains(element)
            let replaced = !isNew && elements.contains { $0.role == element.role && $0.name == element.name && $0.section == element.section }
            if replaced { continue }
            result.formUnion(Self.change(element, isNew: isNew))
        }
        return result
    }

    private static func change(_ element: ProbeElement, isNew: Bool) -> Set<ProbeChange> {
        guard isNew else { return [.other] }
        func named(_ labels: Set<String>) -> Bool { ProbeLabels.matches(element.name, labels) }
        switch element.role {
        case "note" where named(ProbeLabels.counter): return [.counter]
        case "note" where named(ProbeLabels.file): return [.fileChosen]
        case "img" where named(ProbeLabels.preview): return [.preview]
        case "list" where named(ProbeLabels.tagList): return [.tagList]
        case "button" where named(ProbeLabels.save): return [element.enabled ? .saveEnabled : .saveDisabled]
        case "button" where named(ProbeLabels.undo): return [element.enabled ? .undoEnabled : .undoDisabled]
        case "status" where named(ProbeLabels.state):
            if ProbeLabels.matches(element.text, ProbeLabels.saved) { return [.saved] }
            if ProbeLabels.matches(element.text, ProbeLabels.notSaved) { return [.notSaved] }
            return [.other]
        default: return [.other]
        }
    }
}

// MARK: - Which film and channel

enum ProbeIdentity: Equatable {
    case known(film: String, channel: String)
    /// The address and the panel name two different films.
    case conflict
    /// The user has to unfold the panel first.
    case missingChannel
    case missingFilm

    var words: String {
        switch self {
        case .known: return "film i kanał znane"
        case .conflict: return "sprzeczne, stop"
        case .missingChannel: return "brak kanału, „Odsłoń”"
        case .missingFilm: return "brak filmu, „Odsłoń”"
        }
    }
}

extension ProbeView {
    var identity: ProbeIdentity {
        let context = elements.filter { ProbeLabels.matches($0.section, ProbeLabels.context) }
        func texts(_ labels: Set<String>) -> Set<String> {
            Set(context.filter { $0.role == "note" && ProbeLabels.matches($0.name, labels) }.map(\.text).filter { !$0.isEmpty })
        }
        let parts = path.split(separator: "/").map(String.init)
        var films = texts(ProbeLabels.filmID)
        if parts.count == 3, parts[0] == "video", parts[2] == "edit" { films.insert(parts[1]) }
        var channels = texts(ProbeLabels.channel)
        for element in context where element.role == "button" {
            for prefix in ProbeLabels.account where element.name.hasPrefix(prefix) {
                let channel = element.name.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !channel.isEmpty { channels.insert(channel) }
            }
        }
        if films.count > 1 || channels.count > 1 { return .conflict }
        guard let film = films.first else { return .missingFilm }
        guard let channel = channels.first else { return .missingChannel }
        return .known(film: film, channel: channel)
    }
}

// MARK: - The verdict

/// What one run on one field showed.
struct ProbeMeasurement {
    let field: ProbeField
    /// The value, or the bytes of the file, were first sent anywhere.
    let left: ProbeMoment
    /// The other side first accepted a save with the field in it.
    let saved: ProbeMoment
    /// The page first read the bytes of the file. Nil for text.
    let read: ProbeMoment?
    /// The view after the edit and the wait, before Save.
    let changesBeforeSave: Set<ProbeChange>
    let changesAfterSave: Set<ProbeChange>

    var mode: ProbeSaveMode {
        switch saved {
        case .notSeen: return .unknown
        case .onManualSave: return .manual
        case .onChange, .afterChange, .onLeave, .afterLeave: return .automatic
        }
    }
}

/// The measured forms, each under what could be seen of it before an edit.
struct ProbeCatalogue {
    /// Where a measurement was made. A form of our own never stands in for the real one.
    enum Evidence { case localForm, realStudio }

    struct Entry {
        let fingerprint: Set<String>
        let evidence: Evidence
        let measurement: ProbeMeasurement
    }

    var entries: [Entry] = []

    /// How a field of the form in front saves. Every measurement of a form that looks the same must agree, including inconclusive runs.
    func mode(of field: ProbeField, on fingerprint: Set<String>, accepting evidence: Set<Evidence>) -> ProbeSaveMode {
        let modes = Set(entries.filter {
            $0.fingerprint == fingerprint && $0.measurement.field == field && evidence.contains($0.evidence)
        }.map(\.measurement.mode))
        return modes.count == 1 ? modes.first ?? .unknown : .unknown
    }
}

// MARK: - The file sheet

/// What has to be known about an open file sheet before a file may be given to it. Nil: could not be read.
struct ProbeSheet {
    enum Owner { case sameProcess, verifiedSystemService, onlyNamedLikeTheService }

    var owner: Owner
    var parentIsOurWindow: Bool?
    var picksAFile: Bool?
    var ourTabIsInFront: Bool?
    /// It opened after the click of this very step, and no other choice is waiting.
    var followsOurClick: Bool?

    /// Every fact has to be known and true, also when the sheet belongs to the same process.
    var mayReceiveTheFile: Bool {
        owner != .onlyNamedLikeTheService
            && [parentIsOurWindow, picksAFile, ourTabIsInFront, followsOurClick].allSatisfy { $0 == true }
    }
}
