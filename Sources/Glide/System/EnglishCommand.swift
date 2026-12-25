import Foundation
import GlideCore

/// The local commands of `GlideVoiceCommand` and `ScreenStudioCommand` said in English, whatever the interface language.
///
/// Only a whole utterance counts, so a negated, quoted or longer sentence stays with the model. Where an English sentence
/// could as well be a task for the model, it is one: “write in T3 Code …” is a command only with a colon or a pause.
enum EnglishCommand {
    /// The local command `text` is, or nil. With `tolerant` off an unclear paste isn't refused with a hint.
    static func parse(_ text: String, tolerant: Bool = true) -> LocalCommand? {
        let original = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = GlideVoiceCommand.tokenize(original)
        guard tokens.first?.range.lowerBound == original.startIndex else { return nil }
        if let command = saving(tokens, original) ?? draftForT3(tokens, original) { return command }

        // “don’t” and “what’s” hold no quotation.
        let plain = original.replacingOccurrences(of: #"(?<=\p{L})['’](?=\p{L})"#, with: "", options: .regularExpression)
        guard isPlain(plain) else { return nil }
        let words = ProductName.canonicalized(GlideVoiceCommand.tokenize(plain).map(\.normalized)).joined(separator: " ")
            .replacingOccurrences(of: "\(courtesy)$", with: "", options: .regularExpression)
        let phrase = words.replacingOccurrences(of: "^\(wake)\(polite)", with: "", options: .regularExpression)
        let bare = phrase.replacingOccurrences(of: #"\b(?:the|a|an|my) "#, with: "", options: .regularExpression)
        if let command = questions[bare] { return command }
        if matches(phrase, "^\(request)(?:show (?:me )?(?:the |my )?|open (?:the |my ))\(shelfName)$"),
           !original.contains("?") || matches(phrase, "^(?:can|could) you ") {
            return .glide(.note(.show))
        }
        guard !original.contains("?") else { return nil }
        // Before the name is dropped as the one Glide is called by.
        if matches(words, "^\(wake)\(polite)(?:(?:open|show) )?(?:the )?hyperglide settings$") { return .settings }
        if let command = phrases[bare] ?? recording(bare) { return command }
        if let model = model(phrase) { return .glide(.selectModel(model)) }
        if let level = effort(phrase) { return .glide(.effort(level)) }
        if matches(phrase, "^(?:open|launch|show|switch to|go to) \(t3)$") { return .glide(.openT3) }
        return shelf(phrase, original: original, tolerant: tolerant).map(LocalCommand.glide)
    }

    /// A phrase of the user's own that takes dictation and starts with `words` would turn into one of these commands, or
    /// swallow one, when the next word is said. A command in `disabled` gives its phrases away.
    static func conflictsWithDictation(_ words: [String], disabled: Set<CommandFamily> = []) -> Bool {
        let phrase = words.joined(separator: " ")
        return ["", " shelf", " the shelf", " to the shelf", " code", " t3 code", " in t3 code"].contains {
            // Only dictation allows a colon.
            guard let family = parse("\(phrase)\($0): x", tolerant: false).flatMap(CommandFamily.init) else { return false }
            return !disabled.contains(family)
        }
    }

    // MARK: - Vocabulary

    private static let productName = "(?:" + ProductName.spokenForms.sorted { $0.count > $1.count }.joined(separator: "|") + ")"
    private static let wake = "(?:(?:(?:hey|ok|okay) )?\(productName) )?"
    private static let polite = "(?:please )?"
    private static let courtesy = "(?:(?: right)? now)?(?: please)?"
    private static let request = "(?:(?:can|could) you (?:please )?)?"
    private static let shelfName = "(?:\(productName) )?shelf"
    private static let t3 = "(?:t ?3|(?:t|tee) three)(?: ?code)?(?: beta)?"

    /// Without articles.
    private static let phrases: [String: LocalCommand] = {
        var table: [String: LocalCommand] = [:]
        func add(_ command: LocalCommand, _ list: [String]) { for phrase in list { table[phrase] = command } }
        add(.help, ["show commands", "show voice commands", "show me commands", "list commands", "list voice commands", "voice commands"])
        add(.glide(.hideBar), ["hide bar", "hide command bar", "hide hyperglide bar"])
        for verb in ["clear", "remove", "erase"] {
            add(.glide(.clearDrawings), ["\(verb) annotations", "\(verb) drawings"])
        }
        for noun in ["thread", "conversation"] {
            add(.glide(.newConversation), ["new \(noun)", "start new \(noun)", "open new \(noun)", "clear \(noun)"])
        }
        add(.glide(.conversation(true)), ["turn on conversation mode", "start conversation mode"])
        add(.glide(.conversation(false)), ["turn off conversation mode", "end conversation mode", "stop conversation mode"])
        add(.glide(.standby(true)), ["turn on standby", "turn on standby mode", "enable standby", "start standby"])
        add(.glide(.standby(false)), ["turn off standby", "turn off standby mode", "disable standby", "stop standby"])
        for (verbs, on) in [(["start", "begin"], true), (["end", "stop", "finish"], false)] {
            for verb in verbs {
                add(.glide(.conversation(on)), ["\(verb) conversation", "\(verb) conversation with hyperglide"])
            }
        }
        return table
    }()

    /// The only commands that are questions. They change nothing.
    private static let questions: [String: LocalCommand] = {
        var table: [String: LocalCommand] = ["what can i say": .help, "what are commands": .help, "what are voice commands": .help]
        for phrase in ["recording status", "show recording status", "what is recording status", "whats recording status",
                       "am i recording", "am i still recording", "are we recording", "is it recording", "screen studio status"] {
            table[phrase] = .screenStudio(.status)
        }
        return table
    }()

    private static func recording(_ phrase: String) -> LocalCommand? {
        let words = phrase.replacingOccurrences(of: "^screen studio | in screen studio$", with: "", options: .regularExpression)
        let object = "(?:screen )?recording"
        let commands: [(String, ScreenStudioCommand)] = [
            ("(?:start|begin) (?:\(object)|recording screen)", .start),
            ("pause \(object)", .pause),
            ("(?:resume|continue|unpause) \(object)", .resume),
            ("(?:stop|finish|end) \(object)", .finish),
            ("(?:add|place|drop) marker(?: here)?", .marker),
            ("(?:open|show) (?:screen studio|recording) (?:panel|controls)", .openControls),
        ]
        return (commands.first { matches(words, "^\($0.0)$") } ?? commands.first { matches(phrase, "^\($0.0)$") })
            .map { .screenStudio($0.1) }
    }

    // MARK: - Model and effort

    private static func model(_ phrase: String) -> String? {
        let verb = "^(?:(?:switch|change)(?: back)? to|go back to|(?:switch|change|set) (?:the )?model to|use) "
        guard let range = phrase.range(of: verb, options: .regularExpression) else { return nil }
        return GlideVoiceCommand.exactModelTargets[String(phrase[range.upperBound...])]
    }

    private static let effortLevels: [String: String] = [
        "low": "low", "medium": "medium", "high": "high", "extra high": "xhigh", "x high": "xhigh", "xhigh": "xhigh",
        "very high": "xhigh", "ultra": "ultra", "persistent": "persistent", "max": "max", "maximum": "max",
    ]

    private static func effort(_ phrase: String) -> String? {
        let noun = "(?:(?:reasoning|thinking)(?: effort)?|effort)(?: level)?"
        for frame in ["^(?:set|change|switch|raise|increase|lower|reduce) (?:the |my )?\(noun) to ", "^\(noun) (?:to )?"] {
            guard let range = phrase.range(of: frame, options: .regularExpression) else { continue }
            return effortLevels[String(phrase[range.upperBound...])]
        }
        guard let range = phrase.range(of: " \(noun)$", options: .regularExpression) else { return nil }
        return effortLevels[phrase[..<range.lowerBound].replacingOccurrences(of: "^use ", with: "", options: .regularExpression)]
    }

    // MARK: - Dictation

    /// What `pattern` matches at the start of the utterance and the rest in the user's own words. Nil when the matched
    /// words are quoted or already hold a colon.
    private static func head(_ pattern: String, _ tokens: [GlideVoiceCommand.Token],
                             _ original: String) -> (phrase: String, tail: Substring)? {
        let words = tokens.map(\.normalized).joined(separator: " ")
        guard let range = words.range(of: "^\(wake)\(polite)(?:\(pattern))(?= |$)", options: .regularExpression) else { return nil }
        let end = tokens[words[range].split(separator: " ").count - 1].range.upperBound
        guard isPlain(original[..<end]) else { return nil }
        let tail = original[end...]
        // “…, please” is no dictation.
        let isCourtesy = !tail.contains(where: { ":?".contains($0) }) && matches(String(words[range.upperBound...]), "^\(courtesy)$")
        return (String(words[range]), isCourtesy ? "" : tail)
    }

    /// The dictated words, empty without any. Nil when they may as well be the rest of a sentence for the model: only
    /// after `marksItself` they need no colon or pause, and never when they go on with “and …” or “from …”.
    private static func payload(_ tail: Substring, marksItself: Bool) -> String? {
        let text = GlideVoiceCommand.cleanDraftPayload(tail)
        guard GlideVoiceCommand.hasPayloadContent(text) else { return tail.contains("?") ? nil : "" }
        let mark = tail.drop(while: \.isWhitespace).first, first = GlideVoiceCommand.tokenize(text).first?.normalized ?? ""
        if mark == ":" { return text }
        // Speech recognition writes a comma also where the sentence goes on: “…, then open Safari”.
        if let mark, ",.-–—".contains(mark) { return ["and", "or", "but", "then"].contains(first) ? nil : text }
        return marksItself && !connectors.contains(first) ? text : nil
    }

    private static let connectors: Set<String> = [
        "and", "or", "but", "then", "so", "in", "on", "at", "of", "for", "from", "with", "to", "when", "if", "that", "which",
    ]

    private static func saving(_ tokens: [GlideVoiceCommand.Token], _ original: String) -> LocalCommand? {
        let verb = "(?:save|add|put) "
        let shelf = " ?(?:to|on|onto|in) (?:the |my )?\(shelfName)"
        let kinds: [(String, ClipNote.Kind)] = [
            ("(?:(?:the |my |this |a )?(?:screen|screenshot|screen shot)|this)", .screen),
            ("(?:the |my |this )?(?:selection|selected text)", .selection),
            ("(?:the |my )?clipboard(?: contents)?", .clipboard),
        ]
        for (noun, kind) in kinds {
            guard let said = head(verb + noun + shelf + "(?: with (?:a |the |this )?(?:caption|note|description))?",
                                  tokens, original) else { continue }
            let hasCaption = !matches(said.phrase, "shelf$")
            guard hasCaption || !GlideVoiceCommand.hasPayloadContent(String(said.tail))
                    || said.tail.drop(while: \.isWhitespace).hasPrefix(":"),
                  let caption = payload(said.tail, marksItself: true) else { return nil }
            return .glide(.note(.save(kind, caption)))
        }
        guard let said = head(verb + "(?:(?:a |the |this |new )*(?:note|text|entry))?" + shelf, tokens, original),
              let text = payload(said.tail, marksItself: matches(said.phrase, #"\bsave "#)) else { return nil }
        return .glide(text.isEmpty ? .clarifyNote : .note(.save(.text, text)))
    }

    private static func draftForT3(_ tokens: [GlideVoiceCommand.Token], _ original: String) -> LocalCommand? {
        let write = "(?:type|write|enter|draft|prepare)(?: (?:a |the |this )?(?:prompt|text|message|draft))?"
        let pattern = "(?:\(write) (?:in|into|in to) \(t3)(?: without sending(?: it)?)?|(?:open|launch) \(t3) and (?:type|write)(?: there)?)"
        guard let said = head(pattern, tokens, original),
              // “T3” alone may be the start of another name.
              let draft = payload(said.tail, marksItself: matches(said.phrase, #"\btype\b.*code"#)), !draft.isEmpty
        else { return nil }
        return .glide(.draftT3(draft))
    }

    // MARK: - Shelf

    /// Takes words off the start of a phrase.
    private struct Reader {
        var rest: Substring

        mutating func take(_ pattern: String) -> String? {
            guard let range = rest.range(of: "^(?:\(pattern))(?= |$)", options: .regularExpression), !range.isEmpty else { return nil }
            let taken = String(rest[range])
            rest = rest[range.upperBound...].drop { $0 == " " }
            return taken
        }
    }

    private struct Entry {
        var content: NoteCommand.Content
        var scope: NoteCommand.PositionScope
        /// 0 for a number no entry can have.
        var position: Int?
        var isNewest: Bool
    }

    private static let ordinals = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth",
        "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth",
    ]
    private static let cardinals = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen",
        "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty",
    ]
    private static let newest = "last|latest|newest|most recent"
    private static let ordinal = "(?:" + ordinals.joined(separator: "|") + "|\(newest))"
    private static let caption = "(?:with|and) (?:its |the |a )?caption"
    private static let source = "from (?:the |my )?\(shelfName)"
    private static let newThread = "(?:a |the )?new thread in \(t3)|(?:a |the )?new \(t3) (?:thread|draft)|\(t3) in a new thread"
    private static let currentThread = "(?:the |this )?current thread in \(t3)|(?:the )?current \(t3) thread|\(t3) in the current thread"

    private static func position(_ word: String) -> Int {
        if let index = ordinals.firstIndex(of: word) { return index + 1 }
        if let number = cardinals.firstIndex(of: word) { return number }
        if matches(word, "^(?:\(newest))$") { return 1 }
        return Int(word.replacingOccurrences(of: "(?:st|nd|rd|th)$", with: "", options: .regularExpression)) ?? 0
    }

    private static func entry(_ reader: inout Reader) -> Entry? {
        var next = reader
        _ = next.take("the|my")
        let before = next.take(#"\#(ordinal)|\d+(?:\.\d+)?(?:st|nd|rd|th)?"#)
        let noun: (NoteCommand.Content, NoteCommand.PositionScope)
        if next.take("image|picture|photo|screenshot|screen shot|screen") != nil {
            noun = (.image, .images)
        } else if next.take("text(?: entry)?") != nil {
            noun = (.text, .texts)
        } else if next.take("entry|item") != nil {
            noun = (.entry, .all)
        } else {
            return nil
        }
        let after = next.take(#"(?:number |no )?(?:\d+(?:\.\d+)?|"# + cardinals.joined(separator: "|") + ")")?
            .split(separator: " ").last.map(String.init)
        reader = next
        let number = before != nil && after != nil ? 0 : (before ?? after).map(position)
        return Entry(content: noun.0, scope: number == nil ? .all : noun.1, position: number,
                     isNewest: before.map { matches($0, "^(?:\(newest))$") } ?? false)
    }

    private static func shelf(_ phrase: String, original: String, tolerant: Bool) -> GlideVoiceCommand? {
        var reader = Reader(rest: phrase[...])
        guard let verb = reader.take("paste|insert|put|drop|attach|copy|show(?: me)?|open|select") else { return nil }
        let afterVerb = reader
        var entry = entry(&reader)
        if entry?.position != nil, GlideVoiceCommand.hasNegativeShelfNumber(original) { entry?.position = 0 }
        let unclear: GlideVoiceCommand? = tolerant ? .clarifyShelfTransfer : nil

        switch verb {
        case "copy":
            guard let entry, reader.take(source) != nil, reader.rest.isEmpty else { break }
            guard let position = entry.position, position > 0 else { return unclear }
            if entry.isNewest, entry.content == .entry { return .note(.copyLatest) }
            return .note(.copyEntry(position, content: entry.content, scope: entry.scope))
        case "show", "show me", "open", "select":
            guard let entry, let position = entry.position, reader.take("(?:from|on|in) (?:the |my )?\(shelfName)") != nil,
                  reader.rest.isEmpty else { return nil }
            return position > 0 ? .note(.select(position, content: entry.content, scope: entry.scope)) : unclear
        default:
            if let command = paste(entry, &reader, onlyT3: verb != "paste", unclear: unclear) { return command }
            if tolerant, verb == "paste", entry == nil, let hint = unnamedEntry(afterVerb) { return hint }
        }
        // The model can't read the Shelf, so a sentence about taking something from it is refused here.
        return matches(phrase, "^(?:paste|insert|attach|copy) (?:.+ )?\(source)(?: (?:and|then|into|to|with|without)\\b.*)?$") ? unclear : nil
    }

    private static func paste(_ entry: Entry?, _ reader: inout Reader, onlyT3: Bool,
                              unclear: GlideVoiceCommand?) -> GlideVoiceCommand? {
        var hasCaption = reader.take(caption) != nil
        var isFromShelf = reader.take(source) != nil
        hasCaption = reader.take(caption) != nil || hasCaption
        var thread: String?
        var beforeThread = reader
        if beforeThread.take("in to|into|in|to") != nil {
            for (name, pattern) in [("new", newThread), ("current", currentThread), ("any", t3)]
            where thread == nil && beforeThread.take(pattern) != nil {
                thread = name
                reader = beforeThread
            }
        } else {
            _ = reader.take("here")
        }
        isFromShelf = reader.take(source) != nil || isFromShelf
        hasCaption = reader.take(caption) != nil || hasCaption
        _ = reader.take("without sending(?: it)?|(?:and |but )?(?:dont|do not) send(?: it)?")

        // “… into T3 and send it” would otherwise reach the model.
        guard reader.rest.isEmpty else { return thread != nil && entry?.position != nil ? unclear : nil }
        guard thread != nil || !onlyT3 else { return nil }
        guard let entry else {
            guard isFromShelf, thread != nil, !hasCaption else { return isFromShelf ? unclear : nil }
            return .note(.draftT3(newThread: thread == "new", activeT3Only: thread == "current"))
        }
        if hasCaption, entry.content == .text { return isFromShelf || thread != nil ? unclear : nil }
        let content = hasCaption ? .imageWithCaption : entry.content
        guard let position = entry.position else {
            guard thread != nil else { return isFromShelf ? unclear : nil }
            guard isFromShelf else {
                // The Shelf or the clipboard?
                return unclear == nil || entry.content == .image || hasCaption ? unclear : .clarifyPasteSource
            }
            return .note(.draftT3(newThread: thread == "new", content: content, activeT3Only: thread == "current"))
        }
        guard position > 0 else { return unclear }
        guard let thread else { return .note(.paste(position, content: content, scope: entry.scope)) }
        return .note(.draftT3(newThread: thread == "new", position: position, content: content, scope: entry.scope,
                              activeT3Only: thread == "current" || (thread == "any" && !isFromShelf)))
    }

    /// “Paste the second one”: refused with the phrases that say which.
    private static func unnamedEntry(_ afterVerb: Reader) -> GlideVoiceCommand? {
        var reader = afterVerb
        _ = reader.take("the|my")
        guard let word = reader.take(ordinal) else { return nil }
        _ = reader.take("one")
        let place = String(reader.rest)
        guard place.isEmpty || matches(place, "^(?:in to|into|in|to) (?:\(newThread)|\(currentThread)|\(t3))$") else { return nil }
        return .clarifyShelfPaste(scope: nil, position: position(word), newThread: matches(place, #"\bnew\b"#))
    }

    // MARK: - Text

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// No quotation, no colon and nothing like a file name or an address (“image 2.png”, “image-2”).
    private static func isPlain(_ text: some StringProtocol) -> Bool {
        !CommandAlias.containsQuotes(text) && !text.contains(":")
            && text.range(of: #"[_/\\@]|\p{L}[.\-]\w|\d-\w|\d\.\p{L}"#, options: .regularExpression) == nil
    }
}
