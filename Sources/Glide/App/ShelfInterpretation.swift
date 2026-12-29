import Foundation
import GlideCore

/// The Shelf as one interpretation sees it, read once.
struct ShelfContents: Equatable, Sendable {
    /// From the newest, complete: an unreadable entry could shift the numbers.
    let entries: [ClipNote]
    /// The highlighted row while the Shelf is open.
    let selectedID: UUID?
}

/// One way to a model that is ready now, and the connection it was made for.
struct ShelfInterpretationChannel {
    let interpreter: any ShelfInterpreting
    /// The conditions for asking still hold and the model, address, key and account are the ones asked with. The router
    /// checks it right before every request and again before an answer counts.
    let isCurrent: @MainActor () -> Bool
    /// What else to say after a failure, besides the hint.
    var explanation: @MainActor (ShelfInterpretationFailure) -> String? = { _ in nil }
}

/// What `LocalCommandRouter` needs to have a request interpreted. Tests pass stand-ins.
struct ShelfInterpretationSource {
    /// How long one interpretation may take, the reading of the Shelf included. The specification starts at 5 s and allows
    /// at most 10 s for every way to a model. To be measured in the manual trial (“do pomiaru w próbie ręcznej”).
    static let timeLimit: Duration = .seconds(5)

    var contents: @MainActor () async throws -> ShelfContents
    /// Nil while there is no model to ask or something forbids it: then everything stays as without interpretation.
    var channel: @MainActor () -> ShelfInterpretationChannel?
    var timeLimit: Duration = ShelfInterpretationSource.timeLimit
    /// How long to wait for the reading of the place where the user worked, as `FieldPasteEnvironment.placeLimit`.
    var placeLimit: Duration = .milliseconds(1500)
    /// The clock of the time limit.
    var now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    var makeRef: @MainActor () -> String = { ShelfListEntry.makeRef() }
}

/// One request and everything its answer is checked against: the list as it was sent and the facts of the sentence.
struct ShelfInterpretationPlan {
    struct Answer: Equatable {
        let command: NoteCommand
        /// The entry the command was made for. Nil only for opening the Shelf.
        let entry: ClipNote?
        /// Set when only the model picked the entry out of several that fit the sentence: names that entry for the question
        /// that has to be asked before anything is pasted or copied.
        var choice: String?
    }

    let request: ShelfInterpretationRequest
    private let facts: ShelfRequestFacts
    private let rows: [String: NoteArchive.ResolvedEntry]
    private let selectedID: UUID?
    /// Neither the sentence nor the highlighted row says which entry, and several fit. Counted on the whole Shelf, also past
    /// the entries that were sent.
    private let isOpenChoice: Bool

    /// Nil when no entry of the list could be the right answer. Then nothing is sent.
    init?(utterance: String, facts: ShelfRequestFacts, contents: ShelfContents, makeRef: () -> String = ShelfListEntry.makeRef) {
        var rows: [String: NoteArchive.ResolvedEntry] = [:]
        var list: [ShelfListEntry] = []
        for row in NoteArchive.numbered(contents.entries).prefix(ShelfInterpretationRequest.maxEntries) {
            var ref = makeRef()
            while rows[ref] != nil { ref = makeRef() }
            rows[ref] = row
            let note = row.note
            list.append(ShelfListEntry(
                ref: ref, position: row.position, typePosition: row.typePosition, hasImage: note.hasImage,
                kind: Self.kind(of: note), source: note.source,
                // The whole text of a note is in the same field, so it is read for a screen alone.
                caption: note.kind == .screen ? note.caption : nil,
                isSelected: note.id == contents.selectedID))
        }
        self.facts = facts
        self.rows = rows
        selectedID = contents.selectedID
        isOpenChoice = facts.number == nil && contents.selectedID == nil
            && contents.entries.filter { !$0.isFromAgent && Self.fits($0, facts) }.count > 1
        guard let request = ShelfInterpretationRequest(utterance: utterance, entries: list) else { return nil }
        self.request = request
        guard rows.values.contains(where: { isAsked($0) }) else { return nil }
    }

    private static func kind(of note: ClipNote) -> ShelfListEntry.Kind {
        switch note.kind {
        case .screen: return .screen
        case .selection: return .selection
        case .clipboard: return .clipboard
        case .text: return .text
        }
    }

    /// The command of a complete reply, or nil when anything about it differs from what the user asked for.
    func answer(to reply: String) -> Answer? {
        switch ShelfInterpretationReply.parse(reply) {
        case .paste(let ref, let destination, let withCaption)?:
            guard facts.operation == .paste, withCaption == facts.hasCaption, let row = asked(ref) else { return nil }
            let content: NoteCommand.Content = withCaption ? .imageWithCaption : row.note.hasImage ? .image : .text
            let command: NoteCommand
            switch (destination, facts.destination) {
            case (.here, .here):
                command = .paste(row.position, content: content)
            case (.t3, .t3), (.t3New, .t3New):
                command = .draftT3(newThread: destination == .t3New, position: row.position, content: content,
                                   activeT3Only: facts.isCurrentThread)
            default:
                return nil
            }
            return Answer(command: command, entry: row.note, choice: choice(of: row))
        case .copy(let ref)?:
            guard facts.operation == .copy, let row = asked(ref) else { return nil }
            return Answer(command: .copyEntry(row.position), entry: row.note, choice: choice(of: row))
        case .show(let ref?)?:
            guard facts.operation == .show, let row = asked(ref) else { return nil }
            // Highlighting a row needs no question, also when the model picked it.
            return Answer(command: .select(row.position), entry: row.note)
        case .show(.none)?:
            // Without the entry that the number or the highlighted row names it would be another answer.
            return facts.operation == .show && facts.number == nil && selectedID == nil ? Answer(command: .show, entry: nil) : nil
        case .nothing?, nil:
            return nil
        }
    }

    private func asked(_ ref: String) -> NoteArchive.ResolvedEntry? {
        rows[ref].flatMap { isAsked($0) ? $0 : nil }
    }

    /// “Model wybrał wpis nr 5 (screen nr 3): Zrzut ekranu, „Okładka odcinka”.” The caption is shown to the user here and
    /// goes nowhere.
    private func choice(of row: NoteArchive.ResolvedEntry) -> String? {
        guard isOpenChoice else { return nil }
        let note = row.note
        let number = L10n.format(note.hasImage ? "local_change.shelf.position_image" : "local_change.shelf.position_text",
                                 String(row.position), String(row.typePosition))
        guard note.hasImage, !note.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L10n.format("shelf.interpret.chosen", number, note.kind.name)
        }
        return L10n.format("shelf.interpret.chosen_caption", number, note.kind.name, note.title)
    }

    private static func fits(_ note: ClipNote, _ facts: ShelfRequestFacts) -> Bool {
        facts.scope.includes(note) && (!facts.hasCaption || note.hasImage)
    }

    /// The noun, the number and, without a number, the highlighted row all allow this entry.
    private func isAsked(_ row: NoteArchive.ResolvedEntry) -> Bool {
        guard Self.fits(row.note, facts) else { return false }
        if let number = facts.number { return number == (facts.scope == .all ? row.position : row.typePosition) }
        return selectedID == nil || row.note.id == selectedID
    }
}

extension CommandFamily {
    /// The three groups an interpretation can end in. With all of them off nothing is ever sent.
    static let shelfInterpretation: Set<CommandFamily> = [.shelfT3, .recall, .show]
}

extension AppSettings {
    /// The switch is on, AI is active, no plan-limit substitution is running, and there is a way to ask its model.
    /// Ticket 43 adds Codex and OpenCode here and in `shelfInterpretationChannel`; until then they never get the list.
    var canInterpretShelfRequests: Bool {
        guard modelInterpretsCommands, isAIActivated, !isAgentSubstituted else { return false }
        if apiPreset == nil { return true }
        guard let preset = apiPreset else { return false }
        return HTTPShelfInterpreter.supports(preset.backend)
    }

    /// The way to the active model, or nil when it can't be asked now. `isReady` holds the app's own conditions: no task, no
    /// question waiting and the same check of the account and consent as before a task (`ModelStartGate`).
    func shelfInterpretationChannel(keys: APIKeyStore, urlSession: URLSession, effortStore: ReasoningEffortStore = .standard,
                                    claudeInterpreter: ClaudeShelfInterpreter? = nil,
                                    isReady: @escaping @MainActor () -> Bool) -> ShelfInterpretationChannel? {
        guard canInterpretShelfRequests, isReady() else { return nil }
        // Claude CLI (ticket 42): disposable one-shot process with standby owned by `claudeInterpreter`.
        if apiPreset == nil {
            guard let claudeInterpreter, let sameAccount = claudeInterpreter.captureAccountCheck() else { return nil }
            let model = model, path = claudePath
            let connection = agentSettings(forModel: model, keys: keys).connection
            let isCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self, self.canInterpretShelfRequests, self.apiPreset == nil, isReady(),
                      self.model == model, self.claudePath == path,
                      self.agentSettings(forModel: model, keys: keys).connection == connection,
                      sameAccount() else { return false }
                return true
            }
            return ShelfInterpretationChannel(interpreter: claudeInterpreter, isCurrent: isCurrent)
        }
        let configuredModel = model
        guard let config = try? requestAPIConfig(forModel: configuredModel, keys: keys) else { return nil }
        let connection = agentSettings(forModel: configuredModel, keys: keys).connection
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self, self.canInterpretShelfRequests, isReady(),
                  self.model == configuredModel,
                  self.agentSettings(forModel: configuredModel, keys: keys).connection == connection,
                  let now = try? self.requestAPIConfig(forModel: configuredModel, keys: keys) else { return false }
            return now.backend == config.backend && now.baseURL == config.baseURL && now.model == config.model
                && now.apiKey == config.apiKey
        }
        guard let interpreter = HTTPShelfInterpreter(config: config, urlSession: urlSession, effortStore: effortStore) else {
            return nil
        }
        return ShelfInterpretationChannel(interpreter: interpreter, isCurrent: isCurrent, explanation: { [weak self] failure in
            failure == .dataRetentionRequired ? self?.handleAnthropicDataRetentionRefusal(for: config) : nil
        })
    }
}
