import Foundation
import GlideCore

/// A phrase expands once. The result goes through the same parser and approvals as typed input.
struct CommandAlias: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var phrase = ""
    var targetID = "effort"
    var instruction = ""
    /// When true, replaces the default catalog phrase of `targetID` (an entry in `SettingsCommandCatalog.allEntries`)
    /// rather than adding a second alias. Optional so legacy JSON without this key decodes cleanly.
    var replacesBuiltin: Bool? = nil

    static let agent = "agent"
    var isBuiltinReplacement: Bool { replacesBuiltin == true }
    var target: SettingsCommandEntry? { SettingsCommandCatalog.targets.first { $0.id == targetID } }
    var acceptsText: Bool { target.map(\.acceptsText) ?? false }
    var title: String { target?.phrase ?? instruction }
    var displayPhrase: String {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed + (acceptsText ? "…" : "")
    }
    var copyText: String {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        return acceptsText ? "\(trimmed): " : trimmed
    }

    /// The built-in command this replacement belongs to is one of `families`. While that command is off, its replacement
    /// is only kept for later: it runs nothing and takes no phrase.
    func isReplacement(in families: Set<CommandFamily>) -> Bool {
        guard isBuiltinReplacement, !families.isEmpty, let family = target?.family else { return false }
        return families.contains(family)
    }

    /// A replaced phrase of a command that stops something, from hand-edited or older preferences. It does nothing: the
    /// command keeps its own phrase (`problem`), and this one takes no phrase from others.
    var isIgnored: Bool { isBuiltinReplacement && target?.family?.canBeDisabled == false }

    private var words: [String] { GlideVoiceCommand.tokenize(phrase).map(\.normalized) }

    static func containsQuotes(_ text: some StringProtocol) -> Bool {
        text.unicodeScalars.contains { $0.properties.isQuotationMark || $0 == "`" }
    }

    private static let reservedWords: Set<String> = [
        "stop", "anuluj", "cancel", "przerwij", "not", "never",
    ]

    private static let reservedWholePhrases: Set<String> = [
        "tak", "ok", "okej", "yes", "no", "potwierdzam", "zatwierdz",
        "anuluj", "stop", "cancel", "przerwij", "zatrzymaj",
    ]

    private func conflictsWithCatalogPhrase(_ key: [String], disabled: Set<CommandFamily>, english: Bool) -> Bool {
        SettingsCommandCatalog.allEntries.contains { entry in
            if let family = entry.family, disabled.contains(family) { return false }
            return (english ? [entry.polish, entry.english] : [entry.polish]).contains { wording in
                let entryWords = GlideVoiceCommand.tokenize(wording.copyText).map(\.normalized)
                if entryWords == key { return true }
                if acceptsText && entryWords.starts(with: key) { return true }
                if entry.acceptsText && key.starts(with: entryWords) { return true }
                return false
            }
        }
    }

    /// An assistant prompt that is a command itself, on or off, also misheard or without its dictation, or one of the
    /// user's own phrases. Expanded, it would run something or reach the model although its command is off.
    private func isLocalInstruction(_ text: String, among aliases: [CommandAlias]) -> Bool {
        // Tolerant, as the router reads the expanded text: a misheard command would still run locally.
        if LocalCommand.recognize(text) != nil || CommandFamily.owner(of: text) != nil { return true }
        // A prompt about a file may open with its path. Where skills can be started, `submitToAgent` still refuses it.
        if SkillInvocationParser.isSkillCommand(text, startsSkills: false) { return true }
        let now = Date()
        if InstantCommands.actions(for: text, frontmostBundleID: "com.apple.Safari",
                                   lastScroll: (at: now, dy: 1), now: now, tolerant: true) != nil { return true }
        // Another phrase of the user counts only where the router would read it: from the first character. A prompt
        // that opens with a dash or a quote is plain text for the model.
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = GlideVoiceCommand.tokenize(said)
        guard tokens.first?.range.lowerBound == said.startIndex else { return false }
        return aliases.contains { $0.id != id && !$0.isIgnored && $0.isSaid(in: said, tokens: tokens) }
    }

    /// Why this phrase can't be used, or nil. The phrases of the built-in commands in `disabled` are free.
    /// `checksInstruction` off tells whether a local command as the assistant prompt is the only problem. `isSaved`: the
    /// phrase is already the user's. The English commands came later, so they never take it back; a new phrase must avoid them.
    func problem(among aliases: [CommandAlias], disabled: Set<CommandFamily> = [],
                 checksInstruction: Bool = true, isSaved: Bool = false) -> String? {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = GlideVoiceCommand.tokenize(trimmed)
        let key = tokens.map(\.normalized)
        guard !key.isEmpty, trimmed.count <= 80, key.joined().count >= 3 else {
            return L10n.tr("alias.problem.length")
        }
        guard tokens.first?.range.lowerBound == trimmed.startIndex,
              !Self.containsQuotes(trimmed),
              !GlideVoiceCommand.containsNegation(key),
              !key.contains(where: { Self.reservedWords.contains($0) }),
              !Self.reservedWholePhrases.contains(key.joined(separator: " "))
        else { return L10n.tr("alias.problem.ambiguous") }
        if isBuiltinReplacement {
            guard SettingsCommandCatalog.basicEntry(id: targetID) != nil else {
                return L10n.tr("alias.problem.invalid_target")
            }
            if isIgnored { return L10n.tr("alias.problem.always_on") }
        } else if targetID == Self.agent {
            let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 1200 else { return L10n.tr("alias.problem.instruction") }
            if checksInstruction, isLocalInstruction(text, among: aliases) { return L10n.tr("alias.problem.local_target") }
        } else if target == nil {
            return L10n.tr("alias.problem.invalid_target")
        }
        let now = Date()
        // A phrase of a command that is off never gets as far as the instant commands (“Otwórz T3 Code” opens no app).
        let isFreed = !disabled.isEmpty
            && CommandFamily.owner(of: trimmed, strict: true).map { disabled.contains($0) } == true
        guard isFreed || (LocalCommand.recognize(trimmed, strict: true, english: !isSaved) == nil
                && InstantCommands.actions(for: trimmed, frontmostBundleID: "com.apple.Safari",
                                           lastScroll: (at: now, dy: 1), now: now) == nil),
              !conflictsWithCatalogPhrase(key, disabled: disabled, english: !isSaved)
        else { return L10n.tr("alias.problem.builtin") }
        if acceptsText {
            guard key != ["otworz"], key != ["wpisz"],
                  !GlideVoiceCommand.conflictsWithPayloadCommandPrefix(key, disabled: disabled),
                  isSaved || !EnglishCommand.conflictsWithDictation(key, disabled: disabled),
                  InstantCommands.actions(for: "\(trimmed) Safari", frontmostBundleID: "com.apple.Safari") == nil
            else { return L10n.tr("alias.problem.builtin") }
        }
        if aliases.contains(where: { other in
            guard other.id != id, !other.isIgnored, !other.isReplacement(in: disabled) else { return false }
            if isBuiltinReplacement, other.isBuiltinReplacement, other.targetID == targetID { return false }
            return other.words == key
                || (other.acceptsText && key.starts(with: other.words))
                || (acceptsText && other.words.starts(with: key))
        }) { return L10n.tr("alias.problem.conflict") }
        return nil
    }

    /// `text` starts with this phrase, or is exactly it when nothing is dictated after it. Unlike `expansion` it also
    /// holds for a missing dictation.
    func isSaid(in text: String, tokens: [GlideVoiceCommand.Token]) -> Bool {
        let key = words
        guard !key.isEmpty, tokens.count >= key.count, acceptsText || tokens.count == key.count,
              tokens.prefix(key.count).map(\.normalized) == key else { return false }
        return !Self.containsQuotes(acceptsText ? text[..<tokens[key.count - 1].range.upperBound] : text[...])
    }

    func expansion(for text: String, tokens: [GlideVoiceCommand.Token]) -> String? {
        let key = words
        guard !key.isEmpty, tokens.count >= key.count,
              tokens.prefix(key.count).map(\.normalized) == key else { return nil }
        if acceptsText, let target {
            let prefixEnd = tokens[key.count - 1].range.upperBound
            guard !Self.containsQuotes(text[text.startIndex..<prefixEnd]) else { return nil }
            let tail = GlideVoiceCommand.cleanDraftPayload(text[prefixEnd...])
            guard !tail.isEmpty, tail != "." else { return nil }
            let expanded = target.copyText + tail
            guard let recognized = LocalCommand.recognize(expanded), target.matchesAction(recognized) else { return nil }
            return expanded
        }
        guard tokens.count == key.count, !Self.containsQuotes(text) else { return nil }
        if targetID == Self.agent { return instruction.trimmingCharacters(in: .whitespacesAndNewlines) }
        return target?.copyText
    }
}

extension AppSettings {
    /// Additional user aliases and custom assistant prompts (excludes inline built-in phrase replacements).
    var additionalAliases: [CommandAlias] {
        commandAliases.filter { !$0.isBuiltinReplacement }
    }

    /// Stored built-in phrase replacement for a basic catalog command, if customized.
    func builtinReplacement(for targetID: String) -> CommandAlias? {
        commandAliases.first { $0.isBuiltinReplacement && $0.targetID == targetID && !$0.isIgnored }
    }

    /// Saves or updates the custom replacement phrase for a built-in basic command.
    @discardableResult
    func setBuiltinPhrase(_ phrase: String, for targetID: String) -> Bool {
        let existingID = builtinReplacement(for: targetID)?.id ?? UUID()
        let replacement = CommandAlias(
            id: existingID,
            phrase: phrase,
            targetID: targetID,
            instruction: "",
            replacesBuiltin: true
        )
        // A command that is off keeps its phrase until it is turned on again.
        guard !replacement.isReplacement(in: disabledCommands), problem(for: replacement) == nil else { return false }
        saveAlias(replacement)
        return true
    }

    /// Restores the original built-in phrase for `targetID`, keeping any additional aliases intact.
    func restoreBuiltinCommand(targetID: String) {
        commandAliases.removeAll { $0.isBuiltinReplacement && $0.targetID == targetID }
    }

    /// True when `input` matches the exact default phrase, Polish or English, of a basic command the user replaced.
    /// Checked on the raw utterance before `expandedCommand` so the old default phrase stops locally
    /// (without model or side effects), while the new phrase, phrasing variants, and aliases keep working.
    func isReplacedBuiltin(_ input: String) -> Bool {
        replacedBuiltinEntry(for: input) != nil
    }

    func replacedBuiltinEntry(for input: String) -> (entry: SettingsCommandEntry, replacement: CommandAlias)? {
        let replacements = commandAliases.filter { $0.isBuiltinReplacement && !$0.isReplacement(in: disabledCommands) }
        guard !replacements.isEmpty else { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let tokens = GlideVoiceCommand.tokenize(text)
        guard let first = tokens.first, first.range.lowerBound == text.startIndex else { return nil }
        guard let recognized = LocalCommand.recognize(text) else { return nil }
        // The user's own phrase may be a default in the other language (“Add a marker” instead of “Dodaj marker”).
        if case .expansion? = ownPhrase(in: input) { return nil }
        // Heard as it sounds, the default phrase is still the default phrase.
        let heard = LocalCommand.recognize(text, strict: true) == nil ? HeardSpelling.corrected(text) : nil
        let words = heard.map { GlideVoiceCommand.tokenize($0).map(\.normalized) } ?? tokens.map(\.normalized)
        for replacement in replacements {
            guard let entry = SettingsCommandCatalog.basicEntry(id: replacement.targetID) else { continue }
            guard entry.matchesAction(recognized), savedProblem(for: replacement) == nil else { continue }
            for wording in [entry.polish, entry.english] {
                let defaultWords = GlideVoiceCommand.tokenize(wording.copyText).map(\.normalized)
                guard !defaultWords.isEmpty, words.starts(with: defaultWords) else { continue }
                if entry.acceptsText {
                    let prefixEnd = tokens[defaultWords.count - 1].range.upperBound
                    guard !CommandAlias.containsQuotes(text[text.startIndex..<prefixEnd]) else { continue }
                } else {
                    guard words.count == defaultWords.count, !CommandAlias.containsQuotes(text) else { continue }
                }
                return (entry, replacement)
            }
        }
        return nil
    }

    func expandedCommand(_ input: String) -> String {
        if case .expansion(let text)? = ownPhrase(in: input) { return text }
        return input
    }

    /// What a submitted request comes to: a message to show, with nothing run or sent, or the text to route.
    enum CommandRequest: Equatable {
        case refused(String)
        case text(String)
    }

    /// The one way from submitted words to the router and the model.
    func commandRequest(for input: String) -> CommandRequest {
        if let refusal = localRefusal(for: input) { return .refused(refusal) }
        return .text(expandedCommand(input))
    }

    /// `commandRequest(for: input)` gives the prompt of the user's own shortcut to the assistant, not the user's words.
    func isAssistantShortcut(_ input: String) -> Bool {
        guard case .expansion? = ownPhrase(in: input) else { return false }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = GlideVoiceCommand.tokenize(text)
        // The same first match as in `ownPhrase`.
        return commandAliases.first {
            !$0.isReplacement(in: disabledCommands) && $0.expansion(for: text, tokens: tokens) != nil && savedProblem(for: $0) == nil
        }?.targetID == CommandAlias.agent
    }

    /// What a phrase the user saved means.
    private enum OwnPhrase {
        /// May equal the input: a phrase of a command that is off, given back to the same command.
        case expansion(String)
        /// A saved assistant shortcut whose prompt is a command itself. Checked each time, not only when saved: older
        /// preferences may hold one.
        case localInstruction
        /// The phrase waits for dictated words, and without them a tolerant reading would run something else.
        case missingText
        /// The replaced phrase of a command that is off.
        case off(CommandFamily)
    }

    /// The meaning of the user's own phrase in `input`, or nil without one. It loses only to the strict grammar of the
    /// commands that are on, never to a corrected mishearing or a hint, also while its command is off. An English command
    /// takes no phrase that is already saved.
    private func ownPhrase(in input: String) -> OwnPhrase? {
        guard !commandAliases.isEmpty else { return nil }
        let isStrict = LocalCommand.recognize(input, strict: true, english: false) != nil
        if isStrict {
            guard !disabledCommands.isEmpty, let owner = CommandFamily.owner(of: input, strict: true),
                  disabledCommands.contains(owner) else { return nil }
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = GlideVoiceCommand.tokenize(text)
        guard tokens.first?.range.lowerBound == text.startIndex else { return nil }
        for alias in commandAliases where !alias.isReplacement(in: disabledCommands) {
            guard let expansion = alias.expansion(for: text, tokens: tokens) else { continue }
            if savedProblem(for: alias) == nil { return .expansion(expansion) }
            if alias.targetID == CommandAlias.agent, alias.problem(among: commandAliases, disabled: disabledCommands,
                                                                   checksInstruction: false, isSaved: true) == nil {
                return .localInstruction
            }
        }
        let said = commandAliases.filter { $0.isSaid(in: text, tokens: tokens) }
        for alias in said where alias.isReplacement(in: disabledCommands) {
            // “Stop” in damaged preferences means nothing.
            guard let family = alias.target?.family,
                  alias.problem(among: [], disabled: disabledCommands, isSaved: true) == nil else { continue }
            return .off(family)
        }
        if !isStrict, said.contains(where: { $0.acceptsText && savedProblem(for: $0) == nil }),
           LocalCommand.recognize(text) != nil { return .missingText }
        return nil
    }

    /// Why `alias` can't be used with the saved phrases and the commands that are off now, or nil.
    func problem(for alias: CommandAlias) -> String? {
        alias.problem(among: commandAliases, disabled: disabledCommands)
    }

    /// Why the saved `alias` doesn't run, or nil.
    private func savedProblem(for alias: CommandAlias) -> String? {
        alias.problem(among: commandAliases, disabled: disabledCommands, isSaved: true)
    }

    func saveAlias(_ alias: CommandAlias) {
        guard problem(for: alias) == nil else { return }
        var copy = alias
        copy.phrase = alias.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.replacesBuiltin = copy.isBuiltinReplacement ? true : nil
        if copy.targetID != CommandAlias.agent { copy.instruction = "" }
        if copy.isBuiltinReplacement {
            if let index = commandAliases.firstIndex(where: { $0.id == copy.id || ($0.isBuiltinReplacement && $0.targetID == copy.targetID) }) {
                commandAliases[index] = copy
                commandAliases.removeAll { $0.id != copy.id && $0.isBuiltinReplacement && $0.targetID == copy.targetID }
            } else {
                commandAliases.append(copy)
            }
            return
        }
        if let index = commandAliases.firstIndex(where: { $0.id == alias.id }) {
            commandAliases[index] = copy
        } else {
            commandAliases.append(copy)
        }
    }

    /// Live preview inside the built-in command phrase editor, without mutating saved settings.
    func builtinReplacementPreview(for candidate: CommandAlias) -> String? {
        guard candidate.isBuiltinReplacement,
              problem(for: candidate) == nil,
              let entry = SettingsCommandCatalog.basicEntry(id: candidate.targetID) else { return nil }
        if case .glide(.effort(let level)) = entry.expected {
            if effortOptions.contains(level) {
                return L10n.format("alias.preview.effort", LocalCommandRouter.effortLabel(level))
            }
            return L10n.format("alias.preview.effort_unsupported", effortOptions.joined(separator: ", "))
        }
        if entry.needsConfirmation {
            return L10n.format("alias.preview.requires_confirmation", candidate.displayPhrase)
        }
        let trimmed = candidate.phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        return entry.acceptsText
            ? L10n.format("settings.commands.builtin_editor.preview_tail", trimmed)
            : L10n.format("settings.commands.builtin_editor.preview_exact", trimmed)
    }

    /// Recognition only. No actions, model request, screen or clipboard access.
    func commandPreview(for input: String) -> String {
        if disabledCommand(for: input) != nil { return L10n.tr("alias.preview.disabled") }
        if let refusal = ownPhraseRefusal(for: input) { return refusal }
        if let replaced = replacedBuiltinEntry(for: input) {
            return L10n.format("alias.preview.replaced_builtin", replaced.replacement.displayPhrase)
        }
        let text = expandedCommand(input)
        guard let command = LocalCommand.recognize(text) else {
            return text == input ? L10n.tr("alias.preview.assistant") : L10n.format("alias.preview.expanded_assistant", text)
        }
        if command == .glide(.clarifyShelfTransfer) { return L10n.tr("notes.transfer_help") }
        if case .glide(.clarifyShelfPaste(let scope, let position, let newThread)) = command {
            return LocalCommandRouter.Messages.shelfPasteHelp(scope: scope, position: position, newThread: newThread)
        }
        if command == .glide(.clarifyPasteSource) { return L10n.tr("notes.paste_source_help") }
        if command == .glide(.clarifyNote) { return L10n.tr("notes.clarify") }
        if case .glide(.effort(let level)) = command {
            if effortOptions.contains(level) { return L10n.format("alias.preview.effort", LocalCommandRouter.effortLabel(level)) }
            return L10n.format("alias.preview.effort_unsupported", effortOptions.joined(separator: ", "))
        }
        // The same action, whether or not its destination was named: both show the phrase that comes first in the sheet.
        if let entry = SettingsCommandCatalog.allEntries.first(where: {
            $0.expected.withDestination == command.withDestination
        }) {
            return entry.needsConfirmation
                ? L10n.format("alias.preview.requires_confirmation", entry.phrase)
                : entry.phrase
        }
        return L10n.format("alias.preview.local", text)
    }
}

// MARK: - Turning built-in commands off and on

extension AppSettings {
    /// The command that is off and that `input` asks for in any of its phrasings, its replaced phrase included, or that
    /// a hint would tell the user to say. Nil when the user's own shortcut gave the phrase another meaning. Checked on
    /// the raw words, before `expandedCommand`: a shortcut to a command that is off keeps running it.
    func disabledCommand(for input: String) -> CommandFamily? {
        guard !disabledCommands.isEmpty else { return nil }
        // The exact phrase the user saved comes before any tolerant reading of the same words.
        switch ownPhrase(in: input) {
        case .off(let family)?: return family
        case .some: return nil
        case .none: break
        }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let family = CommandFamily.owner(of: text) ?? CommandFamily.suggested(for: text),
              disabledCommands.contains(family) else { return nil }
        return family
    }

    /// `input` is refused only as an unclear paste from the Shelf, while it asks for another operation of the Shelf that is
    /// on: the model may still tell which (spec 2026-12-22, D1). Only for running a command: the preview in Settings knows
    /// nothing of the model.
    private func mayInterpret(_ input: String) -> Bool {
        if case .some = ownPhrase(in: input) { return false }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canInterpretShelfRequests, LocalCommand.recognize(text) == .glide(.clarifyShelfTransfer),
              GlideVoiceCommand.assessShelfRequest(text, isFromAssistantShortcut: false).allowsInterpretation,
              let facts = GlideVoiceCommand.shelfRequestFacts(text) else { return false }
        return !disabledCommands.contains(facts.operation.family)
    }

    /// Why the user's own phrase in `input` runs nothing although its command is on, or nil.
    private func ownPhraseRefusal(for input: String) -> String? {
        switch ownPhrase(in: input) {
        case .localInstruction?: return L10n.tr("alias.local_instruction.message")
        case .missingText?: return L10n.tr("alias.missing_text.message")
        default: return nil
        }
    }

    /// What to say instead of running `input` or sending it to the model: its command is off, its phrase was replaced or
    /// the user's own phrase can't run.
    func localRefusal(for input: String) -> String? {
        if disabledCommand(for: input) != nil, !mayInterpret(input) { return L10n.tr("alias.disabled.message") }
        if let refusal = ownPhraseRefusal(for: input) { return refusal }
        return isReplacedBuiltin(input) ? L10n.tr("alias.replaced.builtin_message") : nil
    }

    /// Turns `family` off with all its phrasings. Its replaced phrase is kept for later and additional shortcuts to it
    /// keep working. False for a command that stops something.
    @discardableResult
    func disableCommand(_ family: CommandFamily) -> Bool {
        guard family.canBeDisabled else { return false }
        setDisabledCommands(disabledCommands.union([family]))
        return true
    }

    /// The user's phrases that would stop working if `family` came back: shortcuts and replacements that took one of its
    /// phrases meanwhile, and its own replacement when that phrase now belongs to another built-in command.
    func conflicts(enabling family: CommandFamily) -> [CommandAlias] {
        guard disabledCommands.contains(family) else { return [] }
        let after = disabledCommands.subtracting([family])
        let taken = commandAliases.filter {
            !$0.isReplacement(in: disabledCommands) && problem(for: $0) == nil
                && $0.problem(among: commandAliases, disabled: after) != nil
        }
        let kept = commandAliases.filter { alias in !taken.contains { $0.id == alias.id } }
        return taken + kept.filter { $0.isReplacement(in: [family]) && $0.problem(among: kept, disabled: after) != nil }
    }

    /// Turns `family` on again. Refused, changing nothing, unless `removing` is exactly what it conflicts with now: the
    /// user has seen those phrases and gave them up.
    @discardableResult
    func enableCommand(_ family: CommandFamily, removing: [CommandAlias] = []) -> Bool {
        let ids = Set(removing.map(\.id))
        guard ids == Set(conflicts(enabling: family).map(\.id)) else { return false }
        if !ids.isEmpty { commandAliases.removeAll { ids.contains($0.id) } }
        setDisabledCommands(disabledCommands.subtracting([family]))
        return true
    }

    /// A built-in command is off or has another phrase.
    var hasChangedBuiltins: Bool { !disabledCommands.isEmpty || commandAliases.contains(where: \.isBuiltinReplacement) }

    /// The user's shortcuts that would stop working with every built-in command back to its default.
    func conflictsRestoringDefaults() -> [CommandAlias] {
        let shortcuts = additionalAliases
        return shortcuts.filter { problem(for: $0) == nil && $0.problem(among: shortcuts) != nil }
    }

    /// Turns every built-in command on with its default phrase and keeps the user's shortcuts. Refused like
    /// `enableCommand` unless `removing` is exactly what conflicts now.
    @discardableResult
    func restoreDefaultCommands(removing: [CommandAlias] = []) -> Bool {
        let ids = Set(removing.map(\.id))
        guard ids == Set(conflictsRestoringDefaults().map(\.id)) else { return false }
        commandAliases.removeAll { $0.isBuiltinReplacement || ids.contains($0.id) }
        setDisabledCommands([])
        return true
    }
}
