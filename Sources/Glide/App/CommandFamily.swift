import Foundation
import GlideCore

/// One local action together with every way of saying it: “Przełącz na Astrę” and “Wróć do Sonneta” both change the
/// model, “dodaj marker” and “postaw znacznik” both add a marker. It is what Settings → Commands turns off and on.
///
/// The raw values are saved in the preferences (`AppSettings.disabledCommands`). Never rename them.
enum CommandFamily: String, CaseIterable, Identifiable, Sendable {
    case model, effort
    case saveScreen, note, quote, paste, recall, shelfT3, show
    case openT3, draftT3
    case start, marker, pause, resume, finish, status
    case openSettings, newConversation, startConversation, endConversation, hideBar, clearDrawings, help

    var id: String { rawValue }

    /// What stops something always works, also under its other phrasings (“zatrzymaj nagrywanie”, “stop nagrywania”,
    /// “wyłącz rozmowę”). Stop and cancel themselves are no catalog commands: nothing here can reach them.
    var canBeDisabled: Bool {
        switch self {
        case .pause, .finish, .endConversation: return false
        default: return true
        }
    }

    /// The family `command` belongs to. Nil for the refusals of an unclear command and for the Screen Studio panel,
    /// which has no entry in the catalog: they can't be turned off.
    init?(_ command: LocalCommand) {
        switch command {
        case .help: self = .help
        case .settings: self = .openSettings
        case .glide(let command):
            switch command {
            case .selectModel: self = .model
            case .effort: self = .effort
            case .openT3: self = .openT3
            case .draftT3: self = .draftT3
            case .note(let note): self = Self.family(of: note)
            // These hints name the exact paste to say, which would be turned off too.
            case .clarifyShelfPaste, .clarifyPasteSource: self = .shelfT3
            case .clarifyNote, .clarifyShelfTransfer: return nil
            case .hideBar: self = .hideBar
            case .clearDrawings: self = .clearDrawings
            case .newConversation: self = .newConversation
            case .conversation(let on): self = on ? .startConversation : .endConversation
            case .standby: return nil
            }
        case .screenStudio(let command):
            switch command {
            case .start: self = .start
            case .marker: self = .marker
            case .pause: self = .pause
            case .resume: self = .resume
            case .finish: self = .finish
            case .status: self = .status
            case .openControls: return nil
            }
        }
    }

    private static func family(of note: NoteCommand) -> CommandFamily {
        switch note {
        case .save(.screen, _): return .saveScreen
        case .save(.text, _): return .note
        case .save(.selection, _): return .quote
        case .save(.clipboard, _): return .paste
        case .show, .select: return .show
        case .copyLatest, .copyEntry: return .recall
        case .draftT3, .paste: return .shelfT3
        }
    }

    /// The family `text` belongs to, also for a command that takes dictated words said without them (“Zapisz na półce”,
    /// “Wpisz w T3 Code”), which the parser alone refuses or leaves to the model.
    static func owner(of text: String, strict: Bool = false) -> CommandFamily? {
        if let command = LocalCommand.recognize(text, strict: strict), command != .glide(.clarifyNote) {
            return CommandFamily(command)
        }
        if let command = LocalCommand.recognize(text + ": x", strict: strict) {
            switch command {
            case .glide(.draftT3), .glide(.note(.save)): return CommandFamily(command)
            default: break
            }
        }
        // A closing colon hides a short paste from the parser (“Wklej pierwszy tekst:”). Only the exact phrase counts.
        var words = text[...]
        while let last = words.last, last == ":" || last.isWhitespace { words.removeLast() }
        guard words.last != text.last, let command = LocalCommand.recognize(String(words), strict: true) else { return nil }
        return CommandFamily(command)
    }

    /// The family a hint for the unclear command `text` sends the user to. While it is off, the hint would be useless.
    static func suggested(for text: String) -> CommandFamily? {
        switch LocalCommand.recognize(text) {
        case .glide(.clarifyNote)?: return .note
        case .glide(.clarifyShelfTransfer)?: return .shelfT3
        default: return nil
        }
    }
}
